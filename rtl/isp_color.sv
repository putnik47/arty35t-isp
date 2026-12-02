// Colour correction matrix + AE/AWB statistics + gamma LUT + RGB565 packing.
// Bit-exact with model/isp_model.py (docs/isp_spec.md, stages 4-7).
// Fixed-latency pipeline (3 stages); the whole pipeline stalls when the output is not taken.
module isp_color (
    input  logic          clk,
    input  logic          rst,
    input  logic [143:0]  cfg_ccm,             // 9 x signed Q5.10, row-major, element k at [16k +: 16]
    input  logic          lut_we,              // gamma table write port (CPU)
    input  logic [9:0]    lut_waddr,
    input  logic [7:0]    lut_wdata,

    input  logic          s_valid,
    output logic          s_ready,
    input  logic [29:0]   s_rgb,               // {R, G, B} linear 10-bit
    input  logic          s_sof, s_eol, s_eof,

    output logic          m_valid,
    input  logic          m_ready,
    output logic [15:0]   m_data,              // RGB565
    output logic          m_sof, m_eol,

    // statistics of the last complete frame
    output logic [15:0]   st_frames,           // increments when a new snapshot is ready
    output logic [31:0]   st_sum_y, st_sum_r, st_sum_g, st_sum_b,
    input  logic [5:0]    st_hist_addr,
    output logic [19:0]   st_hist_data
);
    logic en;
    assign en      = !m_valid || m_ready;
    assign s_ready = en;

    // ---- stage 1: nine products ----
    logic               v1, sof1, eol1, eof1;
    logic signed [26:0] p [3][3];
    always_ff @(posedge clk) begin
        if (rst) v1 <= 1'b0;
        else if (en) begin
            v1 <= s_valid;
            sof1 <= s_sof; eol1 <= s_eol; eof1 <= s_eof;
            for (int i = 0; i < 3; i++)
                for (int j = 0; j < 3; j++)
                    p[i][j] <= $signed(cfg_ccm[16 * (3 * i + j) +: 16]) *
                               $signed({1'b0, s_rgb[10 * (2 - j) +: 10]});
        end
    end

    // ---- stage 2: sum, round, clamp ----
    logic        v2, sof2, eol2, eof2;
    logic [9:0]  lin [3];
    always_ff @(posedge clk) begin
        if (rst) v2 <= 1'b0;
        else if (en) begin
            v2 <= v1;
            sof2 <= sof1; eol2 <= eol1; eof2 <= eof1;
            for (int i = 0; i < 3; i++) begin
                logic signed [28:0] acc;
                logic signed [18:0] sh;
                acc = 29'(p[i][0]) + 29'(p[i][1]) + 29'(p[i][2]) + 29'sd512;
                sh  = 19'(acc >>> 10);
                lin[i] <= (sh < 0) ? 10'd0 : (sh > 1023) ? 10'd1023 : sh[9:0];
            end
        end
    end

    // ---- stage 3: gamma LUT (three copies of one table, one read port each) ----
    logic       v3;
    logic [7:0] g8 [3];
    for (genvar k = 0; k < 3; k++) begin : g_lut
        logic [7:0] mem [1024];
        always_ff @(posedge clk) begin
            if (lut_we) mem[lut_waddr] <= lut_wdata;
            if (en) g8[k] <= mem[lin[k]];
        end
    end
    always_ff @(posedge clk) begin
        if (rst) v3 <= 1'b0;
        else if (en) begin
            v3 <= v2;
            m_sof <= sof2; m_eol <= eol2;
        end
    end
    assign m_valid = v3;
    assign m_data  = {g8[0][7:3], g8[1][7:2], g8[2][7:3]};

    // ---- statistics on the linear CCM output ----
    // A side pipeline: each pixel is captured when it leaves stage 2 (take), then counted one
    // clock later from registers, which keeps luma + bin select + counter increment out of one path.
    logic [11:0] y4;
    logic        take;
    assign y4   = 12'(lin[0]) + 12'({lin[1], 1'b0}) + 12'(lin[2]) + 12'd2;
    assign take = en && v2;

    logic        t_v, t_sof, t_eof;
    logic [9:0]  t_y, t_r, t_g, t_b;
    always_ff @(posedge clk) begin
        if (rst) t_v <= 1'b0;
        else begin
            t_v <= take;
            if (take) begin
                t_y <= y4[11:2];
                t_r <= lin[0]; t_g <= lin[1]; t_b <= lin[2];
                t_sof <= sof2; t_eof <= eof2;
            end
        end
    end

    logic [5:0]  bin;
    assign bin = t_y[9:4];

    logic [31:0] acc_y, acc_r, acc_g, acc_b;
    logic [31:0] nxt_y, nxt_r, nxt_g, nxt_b;
    assign nxt_y = (t_sof ? 32'd0 : acc_y) + 32'(t_y);
    assign nxt_r = (t_sof ? 32'd0 : acc_r) + 32'(t_r);
    assign nxt_g = (t_sof ? 32'd0 : acc_g) + 32'(t_g);
    assign nxt_b = (t_sof ? 32'd0 : acc_b) + 32'(t_b);

    logic [19:0] hist [64];
    logic [19:0] hist_snap [64];
    logic        snap_pend;

    always_ff @(posedge clk) begin
        if (rst) begin
            snap_pend <= 1'b0;
            st_frames <= '0;
        end else begin
            if (t_v) begin
                acc_y <= nxt_y; acc_r <= nxt_r; acc_g <= nxt_g; acc_b <= nxt_b;
                if (t_sof) begin
                    for (int b = 0; b < 64; b++) hist[b] <= (6'(b) == bin) ? 20'd1 : 20'd0;
                end else begin
                    hist[bin] <= hist[bin] + 1;
                end
                if (t_eof) begin
                    st_sum_y <= nxt_y; st_sum_r <= nxt_r; st_sum_g <= nxt_g; st_sum_b <= nxt_b;
                end
            end
            // copy the histogram one clock after the last pixel has been counted
            snap_pend <= t_v && t_eof;
            if (snap_pend) begin
                for (int b = 0; b < 64; b++) hist_snap[b] <= hist[b];
                st_frames <= st_frames + 1;
            end
        end
    end
    assign st_hist_data = hist_snap[st_hist_addr];
endmodule
