// Arty A7-35T top for stage 4a: moving test scene -> CSI-2 -> ISP -> UDP video over the on-board
// 10/100 PHY (MII). PHY clocking and reset as in github.com/putnik47/arty35t-eth.
// UART at 12 Mbaud: RAW10 frames from the laptop (host/send_uart.py).
// LEDs: LD4 heartbeat, LD5 PHY clock locked, LD6 toggles on every applied control write,
//       LD7 error (CSI-2 ECC/CRC, FIFO overflow, ISP line length, UDP line alignment).
module video_top (
    input  logic       CLK100MHZ,
    input  logic       ck_rst,               // red RESET button, active low
    output logic       eth_ref_clk,
    output logic       eth_rstn,
    input  logic       eth_rx_clk,
    input  logic       eth_rx_dv,
    input  logic [3:0] eth_rxd,
    input  logic       eth_tx_clk,
    output logic       eth_tx_en,
    output logic [3:0] eth_txd,
    input  logic       uart_txd_in,          // Digilent naming: data from the PC
    output logic       uart_rxd_out,         // data to the PC
    output logic [3:0] led
);
    logic clk25, locked, phy_rstn;
    clk_25m_gen u_clk25 (.clk_in100(CLK100MHZ), .clk_out25(clk25), .locked(locked));
    reset_gen   u_rst   (.clk(CLK100MHZ), .locked_in(locked), .rstn_out(phy_rstn));
    assign eth_ref_clk = clk25;
    assign eth_rstn    = phy_rstn;

    // system reset: PHY reset period or the button, synchronised
    logic [2:0] rs;
    always_ff @(posedge CLK100MHZ) rs <= {rs[1:0], !phy_rstn || !ck_rst};
    logic rst;
    assign rst = rs[2];

    logic        err, seen;
    logic [15:0] st_frames;
    logic [31:0] st_sum_y;
    video_core u_core (
        .clk(CLK100MHZ), .rst, .eth_tx_clk, .eth_rx_clk,
        .eth_tx_en, .eth_txd, .eth_rx_dv, .eth_rxd,
        .uart_rxd(uart_txd_in), .uart_txd(uart_rxd_out),
        .st_frames, .st_sum_y, .err_any(err), .ctrl_seen(seen)
    );

    logic [25:0] hb;
    always_ff @(posedge CLK100MHZ) hb <= hb + 1;
    logic err_hold;
    always_ff @(posedge CLK100MHZ) err_hold <= rst ? 1'b0 : (err_hold | err);
    assign led = {err_hold, seen, locked, hb[25]};
endmodule
