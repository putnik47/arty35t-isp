// Black level + white balance + bilinear RGGB demosaic, 1 pixel per clock.
// Bit-exact with model/isp_model.py (docs/isp_spec.md, stages 1-3).
//
// Input: RAW10 stream (s_sof on the first pixel of a frame; s_eol is only checked).
// The write side stores BLC+WB pixels into 4 line buffers (row y -> buffer y % 4).
// The read side is a raster scanner over output pixels: for output row oy it reads
// rows oy-1, oy, oy+1 (mirrored at the frame border) one column per clock and shifts
// them into a 3x3 window. A read is issued only when the writer has already stored
// everything it needs, so the two sides run decoupled. Each row takes W+1 read steps
// (the extra step produces the last pixel, whose right neighbour is mirrored), and the
// last row is produced after the input frame has ended (the "flush").
// The writer accepts a new frame only after the reader has finished the previous one.
module isp_demosaic #(
    parameter int AW = 10                       // max width 2**AW
) (
    input  logic          clk,
    input  logic          rst,
    input  logic [AW:0]   cfg_w,                // 2 .. 2**AW, even
    input  logic [AW:0]   cfg_h,                // 2 .. 2**AW, even
    input  logic [9:0]    cfg_bl,
    input  logic [11:0]   cfg_gain_r, cfg_gain_g, cfg_gain_b,   // Q4.8

    input  logic          s_valid,
    output logic          s_ready,
    input  logic [9:0]    s_data,
    input  logic          s_sof,
    input  logic          s_eol,

    output logic          m_valid,
    input  logic          m_ready,
    output logic [29:0]   m_rgb,                // {R, G, B}, 10 bit each
    output logic          m_sof, m_eol, m_eof,

    output logic          err_line              // sticky: s_eol not at column W-1
);
    // ---------------- write side: BLC + WB into line buffers ----------------
    logic          w_busy, r_busy;
    logic [AW:0]   wr_x, wr_y;                  // next pixel to be written
    logic [AW:0]   oy, rx;                      // reader scanner: output row, read step 0..W

    logic room;
    assign room    = 32'(wr_y) < 32'(oy) + 3;   // keeps rows oy-1 .. oy+2 in the 4 buffers
    assign s_ready = w_busy ? room : !r_busy;   // idle: wait for the reader, drop non-SOF pixels

    logic          acc_in, start, wr_en;
    logic [AW:0]   px, py;
    assign acc_in = s_valid && s_ready;
    assign start  = acc_in && !w_busy && s_sof;
    assign wr_en  = start || (acc_in && w_busy);
    assign px     = w_busy ? wr_x : '0;
    assign py     = w_busy ? wr_y : '0;

    // BLC and WB in two registered steps, so the input (often a FIFO's BRAM output) never
    // drives the multiplier directly:
    //   A: register the accepted pixel and its position
    //   B: register (max(raw - BL, 0) * gain + 128) — maps onto the DSP48 output register
    //   then clamp and write: the pixel is in the line buffer two clocks after it was accepted
    logic          a_we, b_we;
    logic [9:0]    a_data;
    logic [1:0]    a_slot, b_slot, a_col;
    logic [AW-1:0] a_addr, b_addr;
    logic [21:0]   b_prod;
    logic [9:0]    a_blc, wb;
    logic [11:0]   a_gain;
    always_ff @(posedge clk) begin
        if (rst) begin a_we <= 1'b0; b_we <= 1'b0; end
        else     begin a_we <= wr_en; b_we <= a_we; end
        a_data <= s_data;
        a_slot <= py[1:0];
        a_addr <= px[AW-1:0];
        a_col  <= (!py[0] && !px[0]) ? 2'd0 : (py[0] && px[0]) ? 2'd2 : 2'd1;
        b_prod <= a_blc * a_gain + 22'd128;
        b_slot <= a_slot;
        b_addr <= a_addr;
    end
    assign a_blc  = (a_data > cfg_bl) ? a_data - cfg_bl : 10'd0;
    assign a_gain = (a_col == 2'd0) ? cfg_gain_r : (a_col == 2'd2) ? cfg_gain_b : cfg_gain_g;
    assign wb     = (b_prod[21:8] > 14'd1023) ? 10'd1023 : b_prod[17:8];

    // ---------------- line buffers ----------------
    logic [AW-1:0] raddr;
    logic [9:0]    rd [4];
    logic          en;                          // whole read pipeline advances

    for (genvar i = 0; i < 4; i++) begin : g_lb
        logic [9:0] mem [2**AW];
        always_ff @(posedge clk) begin
            if (b_we && b_slot == 2'(i)) mem[b_addr] <= wb;
            if (en) rd[i] <= mem[raddr];
        end
    end

    // ---------------- read side ----------------
    // cm_x/cm_y: next pixel not yet in the line buffers = wr_x/wr_y two clocks late
    // (the clock the write pipeline commits). Reads are allowed only behind this point.
    logic [AW:0] cm1_x, cm1_y, cm_x, cm_y;
    always_ff @(posedge clk) begin
        if (rst || start) begin cm1_x <= '0; cm1_y <= '0; cm_x <= '0; cm_y <= '0; end
        else begin
            cm1_x <= wr_x;  cm1_y <= wr_y;
            cm_x  <= cm1_x; cm_y  <= cm1_y;
        end
    end

    logic [AW:0] r_need, c_need, up_row, dn_row;
    logic        avail, fire;
    assign r_need = (oy == cfg_h - 1) ? cfg_h - 1 : oy + 1;
    assign c_need = (rx >= cfg_w) ? cfg_w - 1 : rx;
    assign avail  = (cm_y > r_need) || (cm_y == r_need && cm_x > c_need);
    assign en     = !m_valid || m_ready;
    assign fire   = r_busy && avail && en;
    assign raddr  = c_need[AW-1:0];
    assign up_row = (oy == 0) ? 1 : oy - 1;
    assign dn_row = (oy == cfg_h - 1) ? cfg_h - 2 : oy + 1;

    always_ff @(posedge clk) begin
        if (rst) begin
            w_busy <= 1'b0; r_busy <= 1'b0;
            wr_x <= '0; wr_y <= '0; oy <= '0; rx <= '0;
            err_line <= 1'b0;
        end else begin
            if (start) begin
                w_busy <= 1'b1; r_busy <= 1'b1;
                wr_x <= 1; wr_y <= '0; oy <= '0; rx <= '0;
            end else if (acc_in && w_busy) begin
                if (s_eol != (wr_x == cfg_w - 1)) err_line <= 1'b1;
                if (wr_x == cfg_w - 1) begin
                    wr_x <= '0;
                    wr_y <= wr_y + 1;
                    if (wr_y == cfg_h - 1) w_busy <= 1'b0;
                end else begin
                    wr_x <= wr_x + 1;
                end
            end
            if (fire) begin
                if (rx == cfg_w) begin
                    rx <= '0;
                    if (oy == cfg_h - 1) r_busy <= 1'b0;
                    else                 oy <= oy + 1;
                end else begin
                    rx <= rx + 1;
                end
            end
        end
    end

    // stage 1: BRAM data arrives; shift into the 3x3 window
    logic          p1_valid, p2_valid;
    logic [AW:0]   p1_rx, p1_oy, p2_ox, p2_oy;
    logic [1:0]    p1_slot [3];
    logic [9:0]    win [3][3];                  // [row: up, mid, down][col: L, M, R]

    always_ff @(posedge clk) begin
        if (rst) begin
            p1_valid <= 1'b0;
            p2_valid <= 1'b0;
            m_valid  <= 1'b0;
        end else if (en) begin
            p1_valid   <= fire;
            p1_rx      <= rx;
            p1_oy      <= oy;
            p1_slot[0] <= up_row[1:0];
            p1_slot[1] <= oy[1:0];
            p1_slot[2] <= dn_row[1:0];

            p2_valid <= p1_valid && p1_rx != 0;
            if (p1_valid) begin
                p2_ox <= p1_rx - 1;
                p2_oy <= p1_oy;
                for (int k = 0; k < 3; k++) begin
                    win[k][0] <= win[k][1];
                    win[k][1] <= win[k][2];
                    win[k][2] <= rd[p1_slot[k]];
                end
            end

            m_valid <= p2_valid;
        end
    end

    // stage 2: interpolate (window holds columns ox-1, ox, ox+1; mirror at the edges)
    logic [9:0]  n, s, w, e, c, nw, ne, sw, se;
    logic [11:0] crs4, dg4;
    logic [10:0] hor2, ver2;
    logic [9:0]  crs, dg, hor, ver, R, G, B;
    logic        lft, rgt;
    assign lft = (p2_ox == 0);
    assign rgt = (p2_ox == cfg_w - 1);
    assign c   = win[1][1];
    assign n   = win[0][1];
    assign s   = win[2][1];
    assign w   = lft ? win[1][2] : win[1][0];
    assign e   = rgt ? win[1][0] : win[1][2];
    assign nw  = lft ? win[0][2] : win[0][0];
    assign ne  = rgt ? win[0][0] : win[0][2];
    assign sw  = lft ? win[2][2] : win[2][0];
    assign se  = rgt ? win[2][0] : win[2][2];

    assign crs4 = 12'(n) + 12'(s) + 12'(w) + 12'(e) + 12'd2;
    assign dg4  = 12'(nw) + 12'(ne) + 12'(sw) + 12'(se) + 12'd2;
    assign hor2   = 11'(w) + 11'(e) + 11'd1;
    assign ver2   = 11'(n) + 11'(s) + 11'd1;
    assign crs  = crs4[11:2];
    assign dg   = dg4[11:2];
    assign hor    = hor2[10:1];
    assign ver    = ver2[10:1];

    always_comb begin
        unique case ({p2_oy[0], p2_ox[0]})
            2'b00:   begin R = c;    G = crs; B = dg;  end   // R site
            2'b01:   begin R = hor;  G = c;     B = ver;   end   // G on R row
            2'b10:   begin R = ver;  G = c;     B = hor;   end   // G on B row
            default: begin R = dg; G = crs; B = c;     end   // B site
        endcase
    end

    always_ff @(posedge clk) begin
        if (en && p2_valid) begin
            m_rgb <= {R, G, B};
            m_sof <= (p2_oy == 0) && lft;
            m_eol <= rgt;
            m_eof <= rgt && (p2_oy == cfg_h - 1);
        end
    end
endmodule
