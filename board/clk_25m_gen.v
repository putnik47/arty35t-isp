// From github.com/putnik47/arty35t-eth (unchanged).
`timescale 1ns / 1ps

// Генерирует чистые 25.000 МГц из системных 100 МГц для eth_ref_clk.
// VCO = 100 МГц * 10 = 1000 МГц (внутри диапазона 600..1200 МГц для -1),
// CLKOUT0 = 1000 МГц / 40 = 25 МГц, скважность 50%.
module clk_25m_gen (
    input  wire clk_in100,
    output wire clk_out25,
    output wire locked
);

    wire clkfb;
    wire clkfb_buf;
    wire clkout0;

    MMCME2_BASE #(
        .BANDWIDTH          ("OPTIMIZED"),
        .CLKIN1_PERIOD      (10.000),
        .DIVCLK_DIVIDE      (1),
        .CLKFBOUT_MULT_F    (10.000),
        .CLKOUT0_DIVIDE_F   (40.000),
        .CLKOUT0_DUTY_CYCLE (0.500),
        .STARTUP_WAIT       ("FALSE")
    ) u_mmcm (
        .CLKIN1   (clk_in100),
        .CLKFBIN  (clkfb_buf),
        .CLKFBOUT (clkfb),
        .CLKOUT0  (clkout0),
        .LOCKED   (locked),
        .PWRDWN   (1'b0),
        .RST      (1'b0)
    );

    BUFG u_bufg_fb  (.I(clkfb),   .O(clkfb_buf));
    BUFG u_bufg_out (.I(clkout0), .O(clk_out25));

endmodule
