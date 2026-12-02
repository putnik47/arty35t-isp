// Dual-clock FIFO (Gray-coded pointers, 2-flop synchronisers), first-word-fall-through read.
// rd_level counts the words the reader can see (including the output register), so a consumer
// can wait for a whole packet before starting.
module async_fifo #(
    parameter int W  = 18,
    parameter int LG = 11
) (
    input  logic          wclk, wrst,
    input  logic          w_valid,
    output logic          w_ready,
    input  logic [W-1:0]  w_data,

    input  logic          rclk, rrst,
    output logic          r_valid,
    input  logic          r_ready,
    output logic [W-1:0]  r_data,
    output logic [LG:0]   rd_level
);
    logic [W-1:0] mem [2**LG];

    function automatic logic [LG:0] bin2gray(input logic [LG:0] b);
        return b ^ (b >> 1);
    endfunction
    function automatic logic [LG:0] gray2bin(input logic [LG:0] g);
        logic [LG:0] b;
        b[LG] = g[LG];
        for (int i = LG - 1; i >= 0; i--) b[i] = b[i + 1] ^ g[i];
        return b;
    endfunction

    // ---- write side ----
    logic [LG:0] wp, wp_g, rp_g_w1, rp_g_w2, rp_w;
    assign rp_w    = gray2bin(rp_g_w2);
    assign w_ready = (wp - rp_w) != (LG + 1)'(2**LG);
    always_ff @(posedge wclk) begin
        if (wrst) begin
            wp <= '0; wp_g <= '0; rp_g_w1 <= '0; rp_g_w2 <= '0;
        end else begin
            rp_g_w1 <= rp_g; rp_g_w2 <= rp_g_w1;
            if (w_valid && w_ready) begin
                wp   <= wp + 1;
                wp_g <= bin2gray(wp + 1);
            end
        end
    end
    always_ff @(posedge wclk)
        if (w_valid && w_ready) mem[wp[LG-1:0]] <= w_data;

    // ---- read side ----
    logic [LG:0] rp, rp_g, wp_g_r1, wp_g_r2, wp_r, avail;
    logic        take;
    assign wp_r  = gray2bin(wp_g_r2);
    assign avail = wp_r - rp;                          // words in memory, not yet read
    assign take  = (avail != 0) && (!r_valid || r_ready);
    assign rd_level = avail + (LG + 1)'(r_valid);
    always_ff @(posedge rclk) begin
        if (rrst) begin
            rp <= '0; rp_g <= '0; wp_g_r1 <= '0; wp_g_r2 <= '0; r_valid <= 1'b0;
        end else begin
            wp_g_r1 <= wp_g; wp_g_r2 <= wp_g_r1;
            if (take) begin
                rp   <= rp + 1;
                rp_g <= bin2gray(rp + 1);
                r_valid <= 1'b1;
            end else if (r_ready) begin
                r_valid <= 1'b0;
            end
        end
    end
    always_ff @(posedge rclk)
        if (take) r_data <= mem[rp[LG-1:0]];
endmodule
