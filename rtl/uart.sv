// 8N1 UART, CPB clocks per bit (100 MHz / 25 = 4 Mbaud, which the FT2232H on the Arty also
// produces exactly: 12 MHz / 3). The receiver samples the middle of each bit.
module uart_rx #(
    parameter int CPB = 25
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       rxd,
    output logic       valid,
    output logic [7:0] data,
    output logic       frame_err             // stop bit was 0
);
    logic [2:0]  sync;
    logic        r;
    always_ff @(posedge clk) sync <= {sync[1:0], rxd};
    assign r = sync[2];

    logic        busy;
    logic [15:0] cnt;
    logic [3:0]  bitn;
    logic [7:0]  sh;
    always_ff @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0; valid <= 1'b0; frame_err <= 1'b0;
        end else begin
            valid <= 1'b0;
            if (!busy) begin
                // start edge; r lags rxd by the 3-flop synchroniser, so wait CPB/2 - 2 more
                // clocks to sample the middle of the start bit
                if (!r) begin busy <= 1'b1; cnt <= (CPB / 2 >= 2) ? 16'(CPB / 2 - 2) : '0; bitn <= '0; end
            end else if (cnt != 0) begin
                cnt <= cnt - 1;
            end else begin
                cnt <= 16'(CPB - 1);
                bitn <= bitn + 1;
                if (bitn == 0) begin
                    if (r) busy <= 1'b0;                 // glitch, not a start bit
                end else if (bitn <= 8) begin
                    sh <= {r, sh[7:1]};
                end else begin                           // stop bit
                    busy <= 1'b0;
                    if (r) begin valid <= 1'b1; data <= sh; end
                    else frame_err <= 1'b1;
                end
            end
        end
    end
endmodule

module uart_tx #(
    parameter int CPB = 25
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       valid,
    output logic       ready,
    input  logic [7:0] data,
    output logic       txd
);
    logic [9:0]  sh;
    logic [3:0]  left;
    logic [15:0] cnt;
    assign ready = (left == 0);
    always_ff @(posedge clk) begin
        if (rst) begin
            txd <= 1'b1; left <= '0;
        end else if (left == 0) begin
            // 10 bits, plus one more step so the stop bit lasts a full bit time before 'ready'
            if (valid) begin sh <= {1'b1, data, 1'b0}; left <= 4'd11; cnt <= '0; end
        end else if (cnt == 0) begin
            txd  <= sh[0];
            sh   <= {1'b1, sh[9:1]};
            cnt  <= 16'(CPB - 1);
            left <= left - 1;
        end else begin
            cnt <= cnt - 1;
        end
    end
endmodule
