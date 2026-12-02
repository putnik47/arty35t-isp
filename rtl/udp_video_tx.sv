// Video lines as broadcast UDP over MII (100 Mbit/s, 4 bits per eth_tx_clk = 25 MHz).
// One packet per line, sent once a whole line is waiting in the FIFO:
//   Ethernet (dst FF:FF:FF:FF:FF:FF, src 02:00:00:00:00:01, IPv4)
//   IPv4 192.168.1.10 -> 255.255.255.255, UDP 50000 -> 50000 (no UDP checksum)
//   video header (12 bytes, big-endian): "IS", version 1, format 1 (RGB565), frame, line, width, height
//   payload: width pixels, RGB565 little-endian
// Frame / line numbers come from the start-of-frame flag stored with each pixel.
// CRC32 (FCS) is computed nibble by nibble on the fly, as in github.com/putnik47/arty35t-eth.
// All inputs except the FIFO are quasi-static configuration from the 100 MHz domain.
module udp_video_tx (
    input  logic        clk,                 // eth_tx_clk from the PHY, 25 MHz
    input  logic        rst,
    input  logic        cfg_enable,
    input  logic [10:0] cfg_w,
    input  logic [10:0] cfg_h,

    input  logic        f_valid,             // FIFO read side: {sof, eol, rgb565}
    output logic        f_ready,
    input  logic [17:0] f_data,
    input  logic [11:0] f_level,

    output logic        tx_en,
    output logic [3:0]  txd,
    output logic [15:0] packets,
    output logic [15:0] frames,
    output logic        err_align           // sticky: eol / line length mismatch
);
    localparam int HDR = 54;                 // 14 + 20 + 8 + 12 bytes before the pixels

    typedef enum logic [2:0] {T_IDLE, T_PRE, T_HDR, T_PAY, T_FCS, T_IFG} st_t;
    st_t         st;
    logic        nib;                        // 0: low nibble of the byte, 1: high
    logic [10:0] idx;                        // byte index inside the current section
    logic [31:0] crc;
    logic [15:0] frame_no, line_no, ip_len, udp_len, ip_sum;
    logic [7:0]  b;                          // current byte

    // ---- IPv4 header checksum (only the total length changes) ----
    function automatic logic [15:0] ip_checksum(input logic [15:0] len);
        logic [19:0] s;
        s = 20'h4500 + 20'(len) + 20'h0000 + 20'h4000 + 20'h4011 + 20'hC0A8 + 20'h010A + 20'hFFFF + 20'hFFFF;
        s = 20'(s[15:0]) + 20'(s[19:16]);
        s = 20'(s[15:0]) + 20'(s[19:16]);
        return ~s[15:0];
    endfunction

    function automatic logic [31:0] crc32_nib(input logic [31:0] c, input logic [3:0] d);
        logic [31:0] r;
        r = c;
        for (int i = 0; i < 4; i++) r = (r[0] ^ d[i]) ? (r >> 1) ^ 32'hEDB88320 : (r >> 1);
        return r;
    endfunction

    always_comb begin
        unique case (idx[5:0])
            0, 1, 2, 3, 4, 5: b = 8'hFF;                         // dst MAC broadcast
            6:  b = 8'h02;  7, 8, 9, 10: b = 8'h00;  11: b = 8'h01; // src MAC 02:00:00:00:00:01
            12: b = 8'h08;  13: b = 8'h00;                       // IPv4
            14: b = 8'h45;  15: b = 8'h00;
            16: b = ip_len[15:8];  17: b = ip_len[7:0];
            18, 19: b = 8'h00;                                   // identification
            20: b = 8'h40;  21: b = 8'h00;                       // DF
            22: b = 8'h40;  23: b = 8'h11;                       // TTL 64, UDP
            24: b = ip_sum[15:8];  25: b = ip_sum[7:0];
            26: b = 8'hC0;  27: b = 8'hA8;  28: b = 8'h01;  29: b = 8'h0A;   // 192.168.1.10
            30, 31, 32, 33: b = 8'hFF;                           // 255.255.255.255
            34: b = 8'hC3;  35: b = 8'h50;  36: b = 8'hC3;  37: b = 8'h50;   // ports 50000
            38: b = udp_len[15:8];  39: b = udp_len[7:0];
            40, 41: b = 8'h00;                                   // UDP checksum: none
            42: b = "I";  43: b = "S";  44: b = 8'd1;  45: b = 8'd1;
            46: b = frame_no[15:8];  47: b = frame_no[7:0];
            48: b = line_no[15:8];   49: b = line_no[7:0];
            50: b = 8'(cfg_w >> 8);  51: b = cfg_w[7:0];
            52: b = 8'(cfg_h >> 8);  53: b = cfg_h[7:0];
            default: b = 8'h00;
        endcase
    end

    logic [7:0]  pb, cur;
    logic [31:0] fcs;
    assign pb  = idx[0] ? f_data[15:8] : f_data[7:0];        // pixel byte (little-endian)
    assign cur = (st == T_HDR) ? b : pb;
    assign fcs = ~crc;

    logic [3:0] nib_out;
    always_comb begin
        unique case (st)
            T_PRE:        nib_out = (idx == 11'd7 && nib) ? 4'hD : 4'h5;
            T_HDR, T_PAY: nib_out = nib ? cur[7:4] : cur[3:0];
            T_FCS:        nib_out = fcs[4 * (2 * idx[1:0] + 11'(nib)) +: 4];
            default:      nib_out = 4'h0;
        endcase
    end

    // a pixel is consumed after its 2nd byte; with streaming off, lines are drained and dropped
    assign f_ready = ((st == T_PAY) && nib && idx[0]) || (st == T_IDLE && !cfg_enable);

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= T_IDLE; tx_en <= 1'b0; txd <= '0;
            frame_no <= 16'hFFFF; line_no <= '0; packets <= '0; frames <= '0; err_align <= 1'b0;
        end else begin
            tx_en <= (st == T_PRE) || (st == T_HDR) || (st == T_PAY) || (st == T_FCS);
            txd   <= nib_out;
            nib   <= (st == T_IDLE) ? 1'b0 : ~nib;
            unique case (st)
                T_IDLE: if (cfg_enable && f_valid && 12'(f_level) >= 12'(cfg_w)) begin
                    if (f_data[17]) begin frame_no <= frame_no + 1; line_no <= '0; frames <= frames + 1; end
                    else line_no <= line_no + 1;
                    ip_len  <= 16'(20 + 8 + 12) + 16'({cfg_w, 1'b0});
                    udp_len <= 16'(8 + 12) + 16'({cfg_w, 1'b0});
                    ip_sum  <= ip_checksum(16'(20 + 8 + 12) + 16'({cfg_w, 1'b0}));
                    idx <= '0;
                    st  <= T_PRE;
                end
                T_PRE: if (nib) begin
                    if (idx == 11'd7) begin idx <= '0; st <= T_HDR; crc <= 32'hFFFFFFFF; end
                    else idx <= idx + 1;
                end
                T_HDR: begin
                    crc <= crc32_nib(crc, nib_out);
                    if (nib) begin
                        if (idx == 11'(HDR - 1)) begin idx <= '0; st <= T_PAY; end
                        else idx <= idx + 1;
                    end
                end
                T_PAY: begin
                    crc <= crc32_nib(crc, nib_out);
                    if (nib) begin
                        if (idx[0] && (f_data[16] != (idx[10:1] == 10'(cfg_w - 1)))) err_align <= 1'b1;
                        if (idx == 11'({cfg_w, 1'b0} - 1)) begin idx <= '0; st <= T_FCS; end
                        else idx <= idx + 1;
                    end
                end
                T_FCS: if (nib) begin
                    if (idx == 11'd3) begin idx <= '0; st <= T_IFG; packets <= packets + 1; end
                    else idx <= idx + 1;
                end
                default: begin                                       // T_IFG: 12 bytes
                    if (nib) begin
                        if (idx == 11'd11) st <= T_IDLE;
                        else idx <= idx + 1;
                    end
                end
            endcase
        end
    end
endmodule
