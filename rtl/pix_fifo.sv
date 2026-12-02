// Pixel FIFO between the CSI-2 receiver (no flow control) and the ISP (AXI-Stream).
// The write side cannot be stalled: when the FIFO is full the pixel is dropped and the sticky
// overflow flag is set, so a downstream that is too slow is reported instead of silently
// corrupting the frame. First-word-fall-through read through an output register.
module pix_fifo #(
    parameter int W  = 12,
    parameter int LG = 10                    // depth 2**LG
) (
    input  logic          clk,
    input  logic          rst,
    input  logic          w_valid,
    input  logic [W-1:0]  w_data,
    output logic          m_valid,
    input  logic          m_ready,
    output logic [W-1:0]  m_data,
    output logic          overflow,          // sticky
    output logic [LG:0]   max_level          // high-water mark, for sizing
);
    logic [W-1:0] mem [2**LG];
    logic [LG:0]  wp, rp, level;
    logic         full, take;
    assign level = wp - rp;
    assign full  = level == (LG + 1)'(2**LG);
    assign take  = (level != 0) && (!m_valid || m_ready);

    always_ff @(posedge clk) begin
        if (w_valid && !full) mem[wp[LG-1:0]] <= w_data;
        if (take) m_data <= mem[rp[LG-1:0]];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            wp <= '0; rp <= '0; m_valid <= 1'b0; overflow <= 1'b0; max_level <= '0;
        end else begin
            if (w_valid) begin
                if (full) overflow <= 1'b1;
                else      wp <= wp + 1;
            end
            if (take) begin
                rp <= rp + 1;
                m_valid <= 1'b1;
            end else if (m_ready) begin
                m_valid <= 1'b0;
            end
            if (level > max_level) max_level <= level;
        end
    end
endmodule
