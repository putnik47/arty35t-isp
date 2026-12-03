// RAW10 frames from the laptop over UART into the frame buffer.
// Protocol: "RAWF" (320x240) or "RAWQ" (160x120, shown 2x larger), then W*H*5/4 bytes of RAW10 packed as in CSI-2 (4 pixels -> 5 bytes,
// row-major), then a 16-bit sum of those bytes (little-endian). The board answers 'K' if the sum
// matches, 'E' otherwise; the sender waits for it before the next frame (frame-level flow
// control: the Arty's UART has no RTS/CTS). A gap of more than ~10 ms aborts a transfer.
module frame_loader #(
    parameter int NPIX = 320 * 240
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        rx_valid,
    input  logic [7:0]  rx_data,
    output logic        tx_valid,
    input  logic        tx_ready,
    output logic [7:0]  tx_data,

    input  logic [16:0] half_base,           // where a RAWQ frame goes (the back buffer)
    output logic        fb_we,
    output logic [16:0] fb_waddr,
    output logic [9:0]  fb_wdata,
    output logic        frame_ok,            // pulse: a complete frame with a good sum
    output logic        frame_half,          // with frame_ok: the frame was 160x120 (RAWQ)
    output logic [16:0] frame_base,          // with frame_ok: where the frame was written
    output logic [15:0] cnt_ok, cnt_bad
);
    localparam int NBYTES = NPIX / 4 * 5;
    logic        half;                       // current transfer is RAWQ
    logic [16:0] last;                       // index of the last data byte
    typedef enum logic [2:0] {L_MAGIC, L_DATA, L_SUM0, L_SUM1} st_t;
    st_t         st;
    logic [1:0]  mi;
    logic [16:0] n;                          // bytes received
    logic [2:0]  g;                          // position in the 5-byte group
    logic [7:0]  grp [4];
    logic [9:0]  px [4];
    logic [2:0]  emit;
    logic [15:0] sum;
    logic [7:0]  sum_lo;
    logic [19:0] idle;

    function automatic logic [7:0] magic(input logic [1:0] i);
        unique case (i)
            2'd0: return "R";
            2'd1: return "A";
            2'd2: return "W";
            default: return "F";
        endcase
    endfunction

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= L_MAGIC; mi <= '0; emit <= '0; fb_we <= 1'b0; tx_valid <= 1'b0;
            frame_ok <= 1'b0; cnt_ok <= '0; cnt_bad <= '0; idle <= '0;
        end else begin
            fb_we    <= 1'b0;
            frame_ok <= 1'b0;
            if (tx_valid && tx_ready) tx_valid <= 1'b0;

            // write the 4 pixels of a completed group, one per clock
            if (emit != 0) begin
                fb_we    <= 1'b1;
                fb_wdata <= px[2'(3'd4 - emit)];
                fb_waddr <= fb_waddr + 1;
                emit     <= emit - 1;
            end

            idle <= rx_valid ? '0 : (idle == '1 ? idle : idle + 1);
            if (st != L_MAGIC && idle == 20'd1_000_000) begin st <= L_MAGIC; mi <= '0; end

            if (rx_valid) begin
                unique case (st)
                    L_MAGIC: begin
                        if (rx_data == magic(mi) || (mi == 2'd3 && rx_data == "Q")) begin
                            if (mi == 2'd3) begin
                                half <= (rx_data == "Q");
                                last <= (rx_data == "Q") ? 17'(NBYTES / 4 - 1) : 17'(NBYTES - 1);
                                st <= L_DATA; n <= '0; g <= '0; sum <= '0;
                                // first write goes to the base: 0 for RAWF, the back buffer for RAWQ
                                fb_waddr   <= ((rx_data == "Q") ? half_base : 17'd0) - 17'd1;
                                frame_base <= (rx_data == "Q") ? half_base : 17'd0;
                            end
                            mi <= mi + 1;
                        end else begin
                            mi <= (rx_data == "R") ? 2'd1 : 2'd0;
                        end
                    end
                    L_DATA: begin
                        sum <= sum + 16'(rx_data);
                        n   <= n + 1;
                        if (g == 3'd4) begin
                            g <= '0;
                            for (int k = 0; k < 4; k++) px[k] <= {grp[k], rx_data[2 * k +: 2]};
                            emit <= 3'd4;
                        end else begin
                            grp[g[1:0]] <= rx_data;
                            g <= g + 1;
                        end
                        if (n == last) st <= L_SUM0;
                    end
                    L_SUM0: begin sum_lo <= rx_data; st <= L_SUM1; end
                    default: begin                                 // L_SUM1
                        tx_valid <= 1'b1;
                        if ({rx_data, sum_lo} == sum) begin
                            tx_data <= "K"; frame_ok <= 1'b1; frame_half <= half; cnt_ok <= cnt_ok + 1;
                        end else begin
                            tx_data <= "E"; cnt_bad <= cnt_bad + 1;
                        end
                        st <= L_MAGIC; mi <= '0;
                    end
                endcase
            end
        end
    end
endmodule
