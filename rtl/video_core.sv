// Stage 4a video path, no CPU:
//   pattern_gen (sensor) -> csi2_tx -> csi2_rx -> pix_fifo -> isp_top -> async_fifo -> udp_video_tx -> MII
//   eth_ctrl_rx (MII) -> register writes (white balance, black level, CCM, gamma, exposure, speed)
// Register map (16-bit address, 16-bit data), written by UDP packets to port 50001:
//   0x0000..2 gain R/G/B (Q4.8)   0x0003 black level   0x0010..18 CCM (Q5.10, row-major)
//   0x0020 exposure (Q8.8)        0x0021 scroll speed   0x0022 bit0 scene on, bit1 stream on
//   0x0023 source: 0 test scene, 1 frame buffer (set automatically by the first good UART frame)
//   0x0024 bit0: frame-synchronous output with the frame buffer (default on)
//   0x1000..13FF gamma LUT entry (8 bit)
// After reset the default registers and the default gamma table (1/2.2) are loaded.
// UART at UART_BAUD (12 Mbaud, the FT2232H maximum): RAW10 frames from the laptop, see frame_loader.sv.
// rst is used both by the reset synchronisers of the PHY clock domains (asynchronously) and
// synchronously in the system domain: intended.
/* verilator lint_off SYNCASYNCNET */
module video_core #(
    parameter int LINE_PERIOD = 13333,       // 100 MHz / (30 fps * 250 lines)
    parameter int VBLANK      = 10,
    parameter longint UART_BAUD = 12_000_000 // fractional baud generator, see uart.sv
) (
    input  logic        clk,                 // 100 MHz
    input  logic        rst,
    input  logic        eth_tx_clk,
    input  logic        eth_rx_clk,
    output logic        eth_tx_en,
    output logic [3:0]  eth_txd,
    input  logic        eth_rx_dv,
    input  logic [3:0]  eth_rxd,
    input  logic        uart_rxd,            // from the FT2232H (laptop -> board)
    output logic        uart_txd,

    output logic [15:0] st_frames,           // ISP statistics, for the status LEDs / later AE
    output logic [31:0] st_sum_y,
    output logic        err_any,
    output logic        ctrl_seen            // toggles on every applied register write
);
    localparam int W = 320, H = 240;
    `include "isp_defaults.svh"

    // ---- reset synchronisers for the PHY clock domains ----
    logic [2:0] trs, rrs;
    always_ff @(posedge eth_tx_clk or posedge rst) trs <= rst ? 3'b111 : {trs[1:0], 1'b0};
    always_ff @(posedge eth_rx_clk or posedge rst) rrs <= rst ? 3'b111 : {rrs[1:0], 1'b0};
    logic tx_rst, rx_rst;
    assign tx_rst = trs[2];
    assign rx_rst = rrs[2];

    // ---- registers ----
    logic [11:0]  gain_r, gain_g, gain_b;
    logic [9:0]   bl;
    logic [15:0]  ccm [9];
    logic [15:0]  exposure;
    logic [8:0]   speed;
    logic [1:0]   enables;
    logic         fb_sync;
    logic [16:0]  frame_base;                // where the loader wrote the frame it just finished
    logic         source;
    logic         fb_we, frame_ok, frame_half, fb_half;
    // triple buffering of 160x120 frames (3 x 19200 pixels): the loader always writes a buffer that
    // is neither the newest complete one (front) nor the one being read out (disp)
    logic [1:0]   front, disp, back;
    logic         fb_new;
    logic [16:0]  front_base, disp_base;
    function automatic logic [16:0] buf_base(input logic [1:0] i);
        return (i == 2'd0) ? 17'd0 : (i == 2'd1) ? 17'd19200 : 17'd38400;
    endfunction
    assign front_base = fb_half ? buf_base(front) : 17'd0;
    assign disp = (disp_base == 17'd19200) ? 2'd1 : (disp_base == 17'd38400) ? 2'd2 : 2'd0;
    assign back = (front != disp) ? 2'd3 - front - disp : ((front == 2'd2) ? 2'd0 : front + 1);
    logic [16:0]  fb_waddr;
    logic [9:0]   fb_wdata;
    logic         lut_we;
    logic [9:0]   lut_waddr;
    logic [7:0]   lut_wdata;

    logic         c_valid;
    logic [15:0]  c_addr, c_data;
    eth_ctrl_rx u_ctrl (
        .rx_clk(eth_rx_clk), .rx_rst, .rx_dv(eth_rx_dv), .rxd(eth_rxd),
        .clk, .rst, .w_valid(c_valid), .w_addr(c_addr), .w_data(c_data),
        .rx_ok(), .rx_bad_fcs()
    );

    logic [10:0] init_cnt;                   // 0..1023: loading the default gamma table
    logic        init_busy;
    assign init_busy = !init_cnt[10];

    always_ff @(posedge clk) begin
        if (rst) begin
            gain_r <= GAIN_R_DEFAULT; gain_g <= GAIN_G_DEFAULT; gain_b <= GAIN_B_DEFAULT;
            bl <= BL_DEFAULT;
            for (int i = 0; i < 9; i++) ccm[i] <= CCM_DEFAULT[i];
            exposure <= 16'd256; speed <= 9'd2; enables <= 2'b11; source <= 1'b0; fb_half <= 1'b0;
            front <= 2'd0; fb_new <= 1'b0; fb_sync <= 1'b1;
            init_cnt <= '0; lut_we <= 1'b0; ctrl_seen <= 1'b0;
        end else begin
            lut_we <= 1'b0;
            fb_new <= frame_ok;
            if (frame_ok) begin
                source  <= 1'b1;
                fb_half <= frame_half;
                // RAWQ: the buffer just written becomes the front
                front   <= !frame_half ? 2'd0 : (frame_base == 17'd19200) ? 2'd1 : (frame_base == 17'd38400) ? 2'd2 : 2'd0;
            end
            if (init_busy) begin
                lut_we <= 1'b1; lut_waddr <= init_cnt[9:0]; lut_wdata <= GAMMA_ROM[init_cnt[9:0]];
                init_cnt <= init_cnt + 1;
            end else if (c_valid) begin
                ctrl_seen <= ~ctrl_seen;
                if (c_addr[15:12] == 4'h1) begin
                    lut_we <= 1'b1; lut_waddr <= c_addr[9:0]; lut_wdata <= c_data[7:0];
                end else unique case (c_addr)
                    16'h0000: gain_r <= c_data[11:0];
                    16'h0001: gain_g <= c_data[11:0];
                    16'h0002: gain_b <= c_data[11:0];
                    16'h0003: bl <= c_data[9:0];
                    16'h0020: exposure <= c_data;
                    16'h0021: speed <= (c_data[8:0] < 9'd384) ? c_data[8:0] : 9'd0;
                    16'h0022: enables <= c_data[1:0];
                    16'h0023: source <= c_data[0];
                    16'h0024: fb_sync <= c_data[0];
                    default: if (c_addr >= 16'h0010 && c_addr <= 16'h0018) ccm[4'(c_addr - 16'h0010)] <= c_data;
                endcase
            end
        end
    end
    logic [143:0] ccm_flat;
    always_comb for (int i = 0; i < 9; i++) ccm_flat[16 * i +: 16] = ccm[i];

    // ---- UART: frames from the laptop ----
    logic       u_valid, t_valid, t_ready, u_ferr;
    logic [7:0] u_data, t_data;
    uart_rx #(.CLK_HZ(100_000_000), .BAUD(UART_BAUD)) u_urx (.clk, .rst, .rxd(uart_rxd), .valid(u_valid), .data(u_data), .frame_err(u_ferr));
    uart_tx #(.CLK_HZ(100_000_000), .BAUD(UART_BAUD)) u_utx (.clk, .rst, .valid(t_valid), .ready(t_ready), .data(t_data), .txd(uart_txd));
    frame_loader #(.NPIX(W * H)) u_load (
        .clk, .rst, .half_base(buf_base(back)), .rx_valid(u_valid), .rx_data(u_data), .tx_valid(t_valid), .tx_ready(t_ready), .tx_data(t_data),
        .fb_we, .fb_waddr, .fb_wdata, .frame_ok, .frame_half, .frame_base, .cnt_ok(), .cnt_bad()
    );

    // ---- sensor -> CSI-2 -> ISP ----
    logic        g_valid, g_ready, g_sof, g_eol;
    logic [9:0]  g_data;
    pattern_gen u_gen (
        .clk, .rst, .cfg_enable(enables[0] && !init_busy), .cfg_line_period(16'(LINE_PERIOD)),
        .cfg_vblank_lines(8'(VBLANK)), .cfg_speed(speed), .cfg_exposure(exposure),
        .cfg_source(source), .cfg_fb_half(fb_half), .cfg_fb_base(front_base), .cfg_fb_sync(fb_sync),
        .fb_new, .fb_we, .fb_waddr, .fb_wdata, .cur_base(disp_base),
        .m_valid(g_valid), .m_ready(g_ready), .m_data(g_data), .m_sof(g_sof), .m_eol(g_eol),
        .frame_count()
    );

    logic        v_valid, v_ready, v_sof, v_eol, fifo_ovf, isp_err, rx_err;
    logic [15:0] v_data, cnt_ecc_err, cnt_crc_err;
    logic [31:0] sr, sg, sb;
    logic [19:0] hd;
    csi2_isp_top #(.AW(10), .FIFO_LG(10)) u_path (
        .clk, .rst,
        .cfg_w(11'(W)), .cfg_h(11'(H)), .cfg_vc(2'd0), .cfg_gap(16'd8), .cfg_vblank(16'd64),
        .cfg_bl(bl), .cfg_gain_r(gain_r), .cfg_gain_g(gain_g), .cfg_gain_b(gain_b), .cfg_ccm(ccm_flat),
        .lut_we, .lut_waddr, .lut_wdata,
        .px_valid(g_valid), .px_ready(g_ready), .px_data(g_data), .px_sof(g_sof),
        .tx_valid(), .tx_data(), .tx_last(),
        .inj_sel(1'b0), .inj_valid(1'b0), .inj_data(8'h00), .inj_last(1'b0),
        .rx_valid(), .rx_data(), .rx_sof(), .rx_eol(), .rx_line_done(), .rx_line_crc_ok(), .rx_frame_no(),
        .cnt_ecc_corr(), .cnt_ecc_err, .cnt_crc_err, .cnt_lines(), .cnt_frames(),
        .fifo_overflow(fifo_ovf), .fifo_max_level(),
        .m_axis_tvalid(v_valid), .m_axis_tready(v_ready), .m_axis_tdata(v_data),
        .m_axis_tuser(v_sof), .m_axis_tlast(v_eol),
        .st_frames, .st_sum_y, .st_sum_r(sr), .st_sum_g(sg), .st_sum_b(sb),
        .st_hist_addr(6'd0), .st_hist_data(hd), .err_line(isp_err)
    );
    assign rx_err = (cnt_ecc_err != 0) || (cnt_crc_err != 0);

    // ---- 100 MHz -> 25 MHz, UDP ----
    logic        f_valid, f_ready;
    logic [17:0] f_data;
    logic [11:0] f_level;
    async_fifo #(.W(18), .LG(11)) u_cdc (
        .wclk(clk), .wrst(rst), .w_valid(v_valid), .w_ready(v_ready), .w_data({v_sof, v_eol, v_data}),
        .rclk(eth_tx_clk), .rrst(tx_rst), .r_valid(f_valid), .r_ready(f_ready), .r_data(f_data),
        .rd_level(f_level)
    );

    logic tx_align;
    udp_video_tx u_udp (
        .clk(eth_tx_clk), .rst(tx_rst), .cfg_enable(enables[1]), .cfg_w(11'(W)), .cfg_h(11'(H)),
        .f_valid, .f_ready, .f_data, .f_level,
        .tx_en(eth_tx_en), .txd(eth_txd), .packets(), .frames(), .err_align(tx_align)
    );

    assign err_any = fifo_ovf || isp_err || rx_err || tx_align;
endmodule
