// From github.com/putnik47/arty35t-eth (unchanged).
`timescale 1ns / 1ps

// Держит eth_rstn в 0 не менее ~10 мс после того, как MMCM залочился,
// как того требует datasheet PHY при подаче питания/такта.
module reset_gen #(
    parameter integer HOLD_CYCLES = 1_050_000  // ~10.5 мс при 100 МГц
) (
    input  wire clk,
    input  wire locked_in,
    output reg  rstn_out = 1'b0
);

    reg [20:0] cnt = 0;

    always @(posedge clk) begin
        if (!locked_in) begin
            cnt      <= 0;
            rstn_out <= 1'b0;
        end else if (cnt < HOLD_CYCLES) begin
            cnt      <= cnt + 1'b1;
            rstn_out <= 1'b0;
        end else begin
            rstn_out <= 1'b1;
        end
    end

endmodule
