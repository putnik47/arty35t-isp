// Video path for verification and, later, the board:
//   pixels -> csi2_tx (sensor emulator) -> byte stream -> csi2_rx -> pix_fifo -> isp_top -> RGB565
// The receiver input can be switched to an external byte source (inj_*) so a testbench can feed
// hand-made or corrupted packets.
module csi2_isp_top #(
    parameter int AW = 10,
    parameter int FIFO_LG = 10
) (
    input  logic          clk,
    input  logic          rst,

    input  logic [AW:0]   cfg_w,
    input  logic [AW:0]   cfg_h,
    input  logic [1:0]    cfg_vc,
    input  logic [15:0]   cfg_gap,
    input  logic [15:0]   cfg_vblank,
    input  logic [9:0]    cfg_bl,
    input  logic [11:0]   cfg_gain_r, cfg_gain_g, cfg_gain_b,
    input  logic [143:0]  cfg_ccm,
    input  logic          lut_we,
    input  logic [9:0]    lut_waddr,
    input  logic [7:0]    lut_wdata,

    // sensor emulator input (RAW10 pixels)
    input  logic          px_valid,
    output logic          px_ready,
    input  logic [9:0]    px_data,
    input  logic          px_sof,

    // CSI-2 byte stream: transmitter output (monitor) and injection into the receiver
    output logic          tx_valid,
    output logic [7:0]    tx_data,
    output logic          tx_last,
    input  logic          inj_sel,
    input  logic          inj_valid,
    input  logic [7:0]    inj_data,
    input  logic          inj_last,

    // receiver pixel output (monitor) and status
    output logic          rx_valid,
    output logic [9:0]    rx_data,
    output logic          rx_sof, rx_eol,
    output logic          rx_line_done, rx_line_crc_ok,
    output logic [15:0]   rx_frame_no,
    output logic [15:0]   cnt_ecc_corr, cnt_ecc_err, cnt_crc_err, cnt_lines, cnt_frames,
    output logic          fifo_overflow,
    output logic [FIFO_LG:0] fifo_max_level,

    // ISP output
    output logic          m_axis_tvalid,
    input  logic          m_axis_tready,
    output logic [15:0]   m_axis_tdata,
    output logic          m_axis_tuser,
    output logic          m_axis_tlast,
    output logic [15:0]   st_frames,
    output logic [31:0]   st_sum_y, st_sum_r, st_sum_g, st_sum_b,
    input  logic [5:0]    st_hist_addr,
    output logic [19:0]   st_hist_data,
    output logic          err_line
);
    csi2_tx #(.AW(AW)) u_tx (
        .clk, .rst, .cfg_vc, .cfg_w, .cfg_h, .cfg_gap, .cfg_vblank,
        .s_valid(px_valid), .s_ready(px_ready), .s_data(px_data), .s_sof(px_sof),
        .m_valid(tx_valid), .m_data(tx_data), .m_last(tx_last)
    );

    logic       b_valid, b_last;
    logic [7:0] b_data;
    assign b_valid = inj_sel ? inj_valid : tx_valid;
    assign b_data  = inj_sel ? inj_data  : tx_data;
    assign b_last  = inj_sel ? inj_last  : tx_last;

    logic fs, fe;
    csi2_rx u_rx (
        .clk, .rst, .cfg_vc,
        .s_valid(b_valid), .s_data(b_data), .s_last(b_last),
        .p_valid(rx_valid), .p_data(rx_data), .p_sof(rx_sof), .p_eol(rx_eol),
        .line_done(rx_line_done), .line_crc_ok(rx_line_crc_ok),
        .frame_start(fs), .frame_end(fe), .frame_no(rx_frame_no),
        .cnt_ecc_corr, .cnt_ecc_err, .cnt_crc_err, .cnt_lines, .cnt_frames
    );

    logic        f_valid, f_ready;
    logic [11:0] f_data;
    pix_fifo #(.W(12), .LG(FIFO_LG)) u_fifo (
        .clk, .rst,
        .w_valid(rx_valid), .w_data({rx_sof, rx_eol, rx_data}),
        .m_valid(f_valid), .m_ready(f_ready), .m_data(f_data),
        .overflow(fifo_overflow), .max_level(fifo_max_level)
    );

    isp_top #(.AW(AW)) u_isp (
        .clk, .rst, .cfg_w, .cfg_h, .cfg_bl, .cfg_gain_r, .cfg_gain_g, .cfg_gain_b, .cfg_ccm,
        .lut_we, .lut_waddr, .lut_wdata,
        .s_axis_tvalid(f_valid), .s_axis_tready(f_ready), .s_axis_tdata(f_data[9:0]),
        .s_axis_tuser(f_data[11]), .s_axis_tlast(f_data[10]),
        .m_axis_tvalid, .m_axis_tready, .m_axis_tdata, .m_axis_tuser, .m_axis_tlast,
        .st_frames, .st_sum_y, .st_sum_r, .st_sum_g, .st_sum_b,
        .st_hist_addr, .st_hist_data, .err_line
    );
endmodule
