// Place-and-route harnesses: the cores have hundreds of port bits, more than any package has pins.
// Inputs come from a shift register, outputs are captured into another one, so every core path is
// register to register and the design needs 6 pins. The core keeps its hierarchy, so its resources
// are reported without the harness. Used unchanged by Yosys/nextpnr and by Vivado.
module harness_io #(
    parameter int NI = 1, NO = 1
) (
    input  logic          clk, sin, sen, cap,
    output logic          sout,
    output logic [NI-1:0] to_core,
    input  logic [NO-1:0] from_core
);
    logic [NO-1:0] osr;
    always_ff @(posedge clk) begin
        if (sen) to_core <= {sin, to_core[NI-1:1]};
        osr <= cap ? from_core : {1'b0, osr[NO-1:1]};
    end
    assign sout = osr[0];
endmodule

module pnr_isp_top (input logic clk, rst, sin, sen, cap, output logic sout);
    localparam int NI = 251, NO = 185;
    logic [NI-1:0] i;
    logic [NO-1:0] o;
    harness_io #(.NI(NI), .NO(NO)) u_io (.clk, .sin, .sen, .cap, .sout, .to_core(i), .from_core(o));

    logic [10:0] w, h;
    logic [9:0]  bl, wa, px;
    logic [11:0] gr, gg, gb;
    logic [143:0] ccm;
    logic [7:0]  wd;
    logic [5:0]  ha;
    logic        we, v, u, l, rdy;
    assign {w, h, bl, gr, gg, gb, ccm, we, wa, wd, v, px, u, l, rdy, ha} = i;

    (* keep_hierarchy = "yes" *) isp_top core (
        .clk, .rst, .cfg_w(w), .cfg_h(h), .cfg_bl(bl), .cfg_gain_r(gr), .cfg_gain_g(gg), .cfg_gain_b(gb),
        .cfg_ccm(ccm), .lut_we(we), .lut_waddr(wa), .lut_wdata(wd),
        .s_axis_tvalid(v), .s_axis_tready(o[0]), .s_axis_tdata(px), .s_axis_tuser(u), .s_axis_tlast(l),
        .m_axis_tvalid(o[1]), .m_axis_tready(rdy), .m_axis_tdata(o[17:2]), .m_axis_tuser(o[18]), .m_axis_tlast(o[19]),
        .st_frames(o[35:20]), .st_sum_y(o[67:36]), .st_sum_r(o[99:68]), .st_sum_g(o[131:100]), .st_sum_b(o[163:132]),
        .st_hist_addr(ha), .st_hist_data(o[183:164]), .err_line(o[184]));
endmodule

module pnr_csi2_rx_isp (input logic clk, rst, sin, sen, cap, output logic sout);
    localparam int NI = 250, NO = 296;
    logic [NI-1:0] i;
    logic [NO-1:0] o;
    harness_io #(.NI(NI), .NO(NO)) u_io (.clk, .sin, .sen, .cap, .sout, .to_core(i), .from_core(o));

    logic [10:0] w, h;
    logic [1:0]  vc;
    logic [9:0]  bl, wa;
    logic [11:0] gr, gg, gb;
    logic [143:0] ccm;
    logic [7:0]  wd, b;
    logic [5:0]  ha;
    logic        we, v, l, rdy;
    assign {w, h, vc, bl, gr, gg, gb, ccm, we, wa, wd, v, b, l, rdy, ha} = i;

    (* keep_hierarchy = "yes" *) csi2_rx_isp core (
        .clk, .rst, .cfg_w(w), .cfg_h(h), .cfg_vc(vc), .cfg_bl(bl),
        .cfg_gain_r(gr), .cfg_gain_g(gg), .cfg_gain_b(gb),
        .cfg_ccm(ccm), .lut_we(we), .lut_waddr(wa), .lut_wdata(wd),
        .b_valid(v), .b_data(b), .b_last(l),
        .m_axis_tvalid(o[0]), .m_axis_tready(rdy), .m_axis_tdata(o[16:1]), .m_axis_tuser(o[17]), .m_axis_tlast(o[18]),
        .line_done(o[19]), .line_crc_ok(o[20]), .frame_start(o[21]), .frame_end(o[22]), .frame_no(o[38:23]),
        .cnt_ecc_corr(o[54:39]), .cnt_ecc_err(o[70:55]), .cnt_crc_err(o[86:71]), .cnt_lines(o[102:87]),
        .cnt_frames(o[118:103]), .fifo_overflow(o[119]), .fifo_max_level(o[130:120]),
        .st_frames(o[146:131]), .st_sum_y(o[178:147]), .st_sum_r(o[210:179]), .st_sum_g(o[242:211]),
        .st_sum_b(o[274:243]), .st_hist_addr(ha), .st_hist_data(o[294:275]), .err_line(o[295]));
endmodule
