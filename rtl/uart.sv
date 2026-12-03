// 8N1 UART with a fractional baud rate: the bit clock is a phase accumulator, the same idea as the
// DDS in github.com/putnik47/dds_sin_uvm without the sine table. Every clock the accumulator adds
// FTW = BAUD / CLK_HZ * 2^32 (computed from the parameters, like K1 there); a carry out of the top
// bit is one bit time. 12 Mbaud from 100 MHz is 8.33 clocks per bit, which an integer counter
// cannot do; the FT2232H on the Arty produces 12 Mbaud exactly.

// Phase accumulator: tick on carry; 'restart' loads the phase (for the receiver: half a bit).
module baud_nco #(
    parameter longint CLK_HZ = 100_000_000,
    parameter longint BAUD   = 12_000_000
) (
    input  logic        clk,
    input  logic        restart,
    input  logic [31:0] restart_phase,
    output logic        tick
);
    localparam logic [31:0] FTW = 32'((BAUD * 64'h1_0000_0000 + CLK_HZ / 2) / CLK_HZ);
    logic [31:0] acc;
    logic [32:0] nxt;
    assign nxt  = {1'b0, acc} + {1'b0, FTW};
    assign tick = nxt[32] && !restart;
    always_ff @(posedge clk) acc <= restart ? restart_phase : nxt[31:0];
endmodule

module uart_rx #(
    parameter longint CLK_HZ = 100_000_000,
    parameter longint BAUD   = 12_000_000
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       rxd,
    output logic       valid,
    output logic [7:0] data,
    output logic       frame_err             // stop bit was 0 (sticky)
);
    localparam logic [31:0] FTW = 32'((BAUD * 64'h1_0000_0000 + CLK_HZ / 2) / CLK_HZ);
    // r lags rxd by the 3-flop synchroniser: start half a bit minus ~2 clocks before the carry,
    // so the first tick samples the middle of the start bit
    localparam logic [31:0] HALF = 32'h8000_0000 + 2 * FTW;

    logic [2:0] sync;
    logic       r;
    always_ff @(posedge clk) sync <= {sync[1:0], rxd};
    assign r = sync[2];

    logic       busy, start, tick;
    logic [3:0] bitn;
    logic [7:0] sh;
    assign start = !busy && !r;
    baud_nco #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) u_nco (.clk, .restart(start), .restart_phase(HALF), .tick);

    always_ff @(posedge clk) begin
        if (rst) begin
            busy <= 1'b0; valid <= 1'b0; frame_err <= 1'b0;
        end else begin
            valid <= 1'b0;
            if (start) begin
                busy <= 1'b1; bitn <= '0;
            end else if (busy && tick) begin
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
    parameter longint CLK_HZ = 100_000_000,
    parameter longint BAUD   = 12_000_000
) (
    input  logic       clk,
    input  logic       rst,
    input  logic       valid,
    output logic       ready,
    input  logic [7:0] data,
    output logic       txd
);
    logic [9:0] sh;
    logic [3:0] left;
    logic       go, tick;
    assign ready = (left == 0);
    assign go    = ready && valid;
    // the phase restarts with each byte, so the start bit is a full bit long
    baud_nco #(.CLK_HZ(CLK_HZ), .BAUD(BAUD)) u_nco (.clk, .restart(go), .restart_phase(32'd0), .tick);

    always_ff @(posedge clk) begin
        if (rst) begin
            txd <= 1'b1; left <= '0;
        end else if (go) begin
            txd  <= 1'b0;                                 // start bit begins now
            sh   <= {1'b1, 1'b1, data};                   // still to send: 8 data bits, stop
            left <= 4'd10;
        end else if (left != 0 && tick) begin
            // each tick ends the current bit: put out the next one (data, then stop); the step after
            // the stop bit only ends it, so the stop bit lasts a full bit time before 'ready'
            txd  <= sh[0];
            sh   <= {1'b1, sh[9:1]};
            left <= left - 1;
        end
    end
endmodule
