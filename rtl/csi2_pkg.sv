// MIPI CSI-2 protocol helpers: header ECC and payload CRC (reference: model/csi2.py).
package csi2_pkg;
    /* verilator lint_off UNUSEDPARAM */
    localparam logic [5:0] DT_FS = 6'h00, DT_FE = 6'h01, DT_LS = 6'h02, DT_LE = 6'h03;
    /* verilator lint_on UNUSEDPARAM */
    localparam logic [5:0] DT_RAW10 = 6'h2B;

    // ECC parity masks over the 24 header bits D[23:0] = {WC[15:0], DI[7:0]} (generated from model/csi2.py)
    localparam logic [23:0] M0 = 24'hF12CB7;
    localparam logic [23:0] M1 = 24'hF2555B;
    localparam logic [23:0] M2 = 24'h749A6D;
    localparam logic [23:0] M3 = 24'hB8E38E;
    localparam logic [23:0] M4 = 24'hDF03F0;
    localparam logic [23:0] M5 = 24'hEFFC00;

    function automatic logic [5:0] ecc6(input logic [23:0] d);
        return {^(d & M5), ^(d & M4), ^(d & M3), ^(d & M2), ^(d & M1), ^(d & M0)};
    endfunction

    // one payload byte into the CRC: x^16 + x^12 + x^5 + 1, LSB first (reflected 0x8408)
    function automatic logic [15:0] crc16_byte(input logic [15:0] crc, input logic [7:0] b);
        logic [15:0] c;
        c = crc ^ {8'h00, b};
        for (int i = 0; i < 8; i++)
            c = c[0] ? (c >> 1) ^ 16'h8408 : (c >> 1);
        return c;
    endfunction
endpackage
