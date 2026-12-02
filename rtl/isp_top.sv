// ISP pipeline: RAW10 RGGB AXI-Stream in -> RGB565 AXI-Stream out, 1 pixel per clock.
//   tuser = start of frame (first pixel), tlast = end of line.
// Stages: black level, white balance, bilinear demosaic, 3x3 colour matrix, statistics, gamma.
// The reference is model/isp_model.py; the contract is docs/isp_spec.md.
module isp_top #(
    parameter int AW = 10
) (
    input  logic          clk,
    input  logic          rst,

    // configuration (static while a frame is processed)
    input  logic [AW:0]   cfg_w,
    input  logic [AW:0]   cfg_h,
    input  logic [9:0]    cfg_bl,
    input  logic [11:0]   cfg_gain_r, cfg_gain_g, cfg_gain_b,
    input  logic [143:0]  cfg_ccm,
    input  logic          lut_we,
    input  logic [9:0]    lut_waddr,
    input  logic [7:0]    lut_wdata,

    input  logic          s_axis_tvalid,
    output logic          s_axis_tready,
    input  logic [9:0]    s_axis_tdata,
    input  logic          s_axis_tuser,
    input  logic          s_axis_tlast,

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
    logic        d_valid, d_ready, d_sof, d_eol, d_eof;
    logic [29:0] d_rgb;

    isp_demosaic #(.AW(AW)) u_dm (
        .clk, .rst, .cfg_w, .cfg_h, .cfg_bl, .cfg_gain_r, .cfg_gain_g, .cfg_gain_b,
        .s_valid(s_axis_tvalid), .s_ready(s_axis_tready), .s_data(s_axis_tdata),
        .s_sof(s_axis_tuser), .s_eol(s_axis_tlast),
        .m_valid(d_valid), .m_ready(d_ready), .m_rgb(d_rgb),
        .m_sof(d_sof), .m_eol(d_eol), .m_eof(d_eof),
        .err_line
    );

    isp_color u_col (
        .clk, .rst, .cfg_ccm, .lut_we, .lut_waddr, .lut_wdata,
        .s_valid(d_valid), .s_ready(d_ready), .s_rgb(d_rgb),
        .s_sof(d_sof), .s_eol(d_eol), .s_eof(d_eof),
        .m_valid(m_axis_tvalid), .m_ready(m_axis_tready), .m_data(m_axis_tdata),
        .m_sof(m_axis_tuser), .m_eol(m_axis_tlast),
        .st_frames, .st_sum_y, .st_sum_r, .st_sum_g, .st_sum_b,
        .st_hist_addr, .st_hist_data
    );
endmodule
