// Control packets from the viewer: MII receive -> register writes in the system clock domain.
// Accepted: Ethernet to broadcast or 02:00:00:00:00:01, IPv4, UDP, destination port 50001,
// payload "IC" followed by (addr16, data16) pairs, big-endian (count from the UDP length, so
// Ethernet padding is ignored). Pairs are written into a buffer as they arrive, but become
// visible to the system side only after the frame's FCS has been checked: a frame with a bad
// FCS, one that does not match, or one with more pairs than the buffer holds rolls the write
// pointer back, so a packet is applied all or nothing.
module eth_ctrl_rx #(
    parameter int LG = 9                     // buffer: 2**LG pairs
) (
    input  logic        rx_clk,              // eth_rx_clk from the PHY, 25 MHz
    input  logic        rx_rst,
    input  logic        rx_dv,
    input  logic [3:0]  rxd,

    input  logic        clk,                 // system clock
    input  logic        rst,
    output logic        w_valid,             // one register write per clock
    output logic [15:0] w_addr,
    output logic [15:0] w_data,

    output logic [15:0] rx_ok,               // frames applied (rx_clk domain, for status)
    output logic [15:0] rx_bad_fcs
);
    // ---------------- rx_clk domain: nibbles -> bytes ----------------
    logic        dv_q, hi, in_frame, sfd_seen;
    logic [3:0]  lo_nib;
    logic [7:0]  byte_v;
    logic        byte_stb;
    always_ff @(posedge rx_clk) begin
        if (rx_rst) begin
            dv_q <= 1'b0; hi <= 1'b0; sfd_seen <= 1'b0; byte_stb <= 1'b0;
        end else begin
            dv_q <= rx_dv;
            byte_stb <= 1'b0;
            if (!rx_dv) begin
                sfd_seen <= 1'b0; hi <= 1'b0;
            end else if (!sfd_seen) begin
                // preamble 0x5 nibbles, SFD = 0x5 then 0xD
                if (rxd == 4'hD) begin sfd_seen <= 1'b1; hi <= 1'b0; end
            end else begin
                if (!hi) begin lo_nib <= rxd; hi <= 1'b1; end
                else begin byte_v <= {rxd, lo_nib}; byte_stb <= 1'b1; hi <= 1'b0; end
            end
        end
    end
    assign in_frame = sfd_seen;

    function automatic logic [31:0] crc32_byte(input logic [31:0] c, input logic [7:0] d);
        logic [31:0] r;
        r = c;
        for (int i = 0; i < 8; i++) r = (r[0] ^ d[i]) ? (r >> 1) ^ 32'hEDB88320 : (r >> 1);
        return r;
    endfunction

    // ---------------- rx_clk domain: parse, buffer, commit ----------------
    logic [10:0] bi;                          // byte index after SFD
    logic        match;                       // header still matches
    logic [31:0] crc;
    logic [15:0] udp_len;
    logic [15:0] pay_idx;                     // payload byte index (after the UDP header)
    logic [15:0] pa, pd;
    logic [LG:0] wp, wp_commit, wp_commit_g;
    logic [31:0] mem [2**LG];
    logic        frame_end, frame_end_d;     // the last byte strobe comes one clock after rx_dv falls
    assign frame_end = dv_q && !rx_dv;

    function automatic logic [LG:0] bin2gray(input logic [LG:0] x);
        return x ^ (x >> 1);
    endfunction

    // expected header bytes (don't-care bytes return match)
    function automatic logic hdr_ok(input logic [10:0] i, input logic [7:0] v);
        unique case (i)
            12: return v == 8'h08;
            13: return v == 8'h00;
            14: return v == 8'h45;
            23: return v == 8'h11;
            36: return v == 8'hC3;
            37: return v == 8'h51;               // port 50001
            42: return v == "I";
            43: return v == "C";
            default: return 1'b1;
        endcase
    endfunction

    logic bcast, ours;                         // dst MAC tracking
    logic mem_we, pair_end, full, ovf;
    assign pair_end = byte_stb && bi >= 44 && match && 16'(bi - 42) < udp_len - 8 && 2'(bi - 44) == 2'd3;
    assign full     = (wp - wp_commit) == (LG + 1)'(2**LG);
    assign mem_we   = pair_end && !full;
    always_ff @(posedge rx_clk)
        if (mem_we) mem[wp[LG-1:0]] <= {pa, pd[15:8], byte_v};
    always_ff @(posedge rx_clk) begin
        if (rx_rst) begin
            bi <= '0; match <= 1'b0; wp <= '0; wp_commit <= '0; wp_commit_g <= '0;
            rx_ok <= '0; rx_bad_fcs <= '0; frame_end_d <= 1'b0;
        end else begin
            if (!in_frame) begin
                bi <= '0; match <= 1'b1; crc <= 32'hFFFFFFFF; bcast <= 1'b1; ours <= 1'b1; ovf <= 1'b0;
            end
            if (byte_stb) begin
                crc <= crc32_byte(crc, byte_v);
                bi  <= bi + 1;
                if (bi < 6) begin
                    if (byte_v != 8'hFF) bcast <= 1'b0;
                    if (byte_v != ((bi == 0) ? 8'h02 : (bi == 5) ? 8'h01 : 8'h00)) ours <= 1'b0;
                end
                if (!hdr_ok(bi, byte_v)) match <= 1'b0;
                if (bi == 38) udp_len[15:8] <= byte_v;
                if (bi == 39) udp_len[7:0]  <= byte_v;
                // pairs start at byte 44 (after "IC"); payload index counts from byte 42
                if (bi >= 44 && match && 16'(bi - 42) < udp_len - 8) begin
                    unique case (2'(bi - 44))
                        2'd0: pa[15:8] <= byte_v;
                        2'd1: pa[7:0]  <= byte_v;
                        2'd2: pd[15:8] <= byte_v;
                        default: begin
                            if (mem_we) wp <= wp + 1;
                            if (pair_end && full) ovf <= 1'b1;
                        end
                    endcase
                end
            end
            frame_end_d <= frame_end;
            if (frame_end_d) begin
                // FCS residue over data + FCS: 0xDEBB20E3
                if (match && (bcast || ours) && !ovf && bi >= 46 && crc == 32'hDEBB20E3) begin
                    wp_commit   <= wp;
                    wp_commit_g <= bin2gray(wp);
                    rx_ok <= rx_ok + 1;
                end else begin
                    wp <= wp_commit;                   // roll back
                    if (match && bi >= 46 && crc != 32'hDEBB20E3) rx_bad_fcs <= rx_bad_fcs + 1;
                end
            end
        end
    end

    // ---------------- system clock domain: drain committed pairs ----------------
    logic [LG:0] cg1, cg2, cbin, rp;
    always_comb begin
        cbin[LG] = cg2[LG];
        for (int i = LG - 1; i >= 0; i--) cbin[i] = cbin[i + 1] ^ cg2[i];
    end
    logic [31:0] rd;
    always_ff @(posedge clk) begin
        if (rst) begin
            cg1 <= '0; cg2 <= '0; rp <= '0; w_valid <= 1'b0;
        end else begin
            cg1 <= wp_commit_g; cg2 <= cg1;
            w_valid <= 1'b0;
            if (rp != cbin) begin
                rp <= rp + 1;
                w_valid <= 1'b1;
            end
        end
    end
    always_ff @(posedge clk) rd <= mem[rp[LG-1:0]];
    assign w_addr = rd[31:16];
    assign w_data = rd[15:0];
endmodule
