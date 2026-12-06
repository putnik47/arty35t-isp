// The part that would sit next to a real sensor: CSI-2 bytes -> csi2_rx -> pix_fifo -> isp_top -> RGB565.
// The same receive path as csi2_isp_top, without the sensor emulator and the test ports.
module csi2_rx_isp #(
    parameter int AW = 10,
    parameter int FIFO_LG = 10
) (
    input  logic          clk,
    input  logic          rst,

    input  logic [AW:0]   cfg_w,
    input  logic [AW:0]   cfg_h,
    input  logic [1:0]    cfg_vc,
    input  logic [9:0]    cfg_bl,
    input  logic [11:0]   cfg_gain_r, cfg_gain_g, cfg_gain_b,
    input  logic [143:0]  cfg_ccm,
    input  logic          lut_we,
    input  logic [9:0]    lut_waddr,
    input  logic [7:0]    lut_wdata,

    input  logic          b_valid,
    input  logic [7:0]    b_data,
    input  logic          b_last,

    output logic          m_axis_tvalid,
    input  logic          m_axis_tready,
    output logic [15:0]   m_axis_tdata,
    output logic          m_axis_tuser,
    output logic          m_axis_tlast,

    output logic          line_done, line_crc_ok, frame_start, frame_end,
    output logic [15:0]   frame_no,
    output logic [15:0]   cnt_ecc_corr, cnt_ecc_err, cnt_crc_err, cnt_lines, cnt_frames,
    output logic          fifo_overflow,
    output logic [FIFO_LG:0] fifo_max_level,
    output logic [15:0]   st_frames,
    output logic [31:0]   st_sum_y, st_sum_r, st_sum_g, st_sum_b,
    input  logic [5:0]    st_hist_addr,
    output logic [19:0]   st_hist_data,
    output logic          err_line
);
    logic       p_valid, p_sof, p_eol;
    logic [9:0] p_data;
    csi2_rx u_rx (
        .clk, .rst, .cfg_vc,
        .s_valid(b_valid), .s_data(b_data), .s_last(b_last),
        .p_valid, .p_data, .p_sof, .p_eol,
        .line_done, .line_crc_ok, .frame_start, .frame_end, .frame_no,
        .cnt_ecc_corr, .cnt_ecc_err, .cnt_crc_err, .cnt_lines, .cnt_frames
    );

    logic        f_valid, f_ready;
    logic [11:0] f_data;
    pix_fifo #(.W(12), .LG(FIFO_LG)) u_fifo (
        .clk, .rst,
        .w_valid(p_valid), .w_data({p_sof, p_eol, p_data}),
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
