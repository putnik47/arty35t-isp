// CSI-2 transmitter = sensor emulator: RAW10 pixel stream -> CSI-2 packet byte stream
// (the same byte-stream boundary as csi2_rx: one packet per burst, m_last on its last byte).
// Per frame: FS (frame number 1, 2, ...), gap, then per line a RAW10 long packet
// (header + ECC, payload packed 4 pixels -> 5 bytes, CRC-16), gap, ..., FE, vertical blanking.
// Pixels are taken while the payload is sent; if they are late the byte stream simply pauses
// (m_valid low), which the receiver tolerates. Output byte-exact with model/csi2.py frame_packets().
module csi2_tx
    import csi2_pkg::*;
#(
    parameter int AW = 10
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [1:0]  cfg_vc,
    input  logic [AW:0] cfg_w,               // pixels per line, multiple of 4
    input  logic [AW:0] cfg_h,
    input  logic [15:0] cfg_gap,             // idle clocks after each packet
    input  logic [15:0] cfg_vblank,          // idle clocks after FE

    input  logic        s_valid,
    output logic        s_ready,
    input  logic [9:0]  s_data,
    input  logic        s_sof,

    output logic        m_valid,
    output logic [7:0]  m_data,
    output logic        m_last
);
    typedef enum logic [2:0] {T_IDLE, T_HDR, T_PAY, T_CRC, T_GAP} state_t;
    state_t      st;
    logic [31:0] hw;                          // packet header {ECC, WC/data, DI}, sent LSB byte first
    logic [1:0]  bi;                          // header / CRC byte index
    logic        is_long, is_fe, frame_done;
    logic [15:0] wc, pcnt, crc, gap, frame_no;
    logic [2:0]  k;                           // position in the 5-byte group
    logic [1:0]  lsb [4];
    logic [AW:0] line;

    function automatic logic [31:0] hdr(input logic [1:0] vc, input logic [5:0] dt, input logic [15:0] d16);
        logic [23:0] d;
        d = {d16, vc, dt};
        return {2'b00, ecc6(d), d};
    endfunction

    logic [15:0] line_wc;
    assign line_wc = 16'(cfg_w) + 16'(cfg_w >> 2);
    assign s_ready = (st == T_IDLE && !s_sof) || (st == T_PAY && k != 3'd4);

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= T_IDLE; m_valid <= 1'b0; m_last <= 1'b0; frame_no <= '0;
        end else begin
            m_valid <= 1'b0;
            m_last  <= 1'b0;
            unique case (st)
                T_IDLE: if (s_valid && s_sof) begin          // a frame is waiting: Frame Start
                    frame_no <= frame_no + 1;
                    hw <= hdr(cfg_vc, DT_FS, frame_no + 1);
                    is_long <= 1'b0; is_fe <= 1'b0; frame_done <= 1'b0;
                    line <= '0; bi <= '0;
                    st <= T_HDR;
                end
                T_HDR: begin
                    m_valid <= 1'b1;
                    m_data  <= hw[8 * bi +: 8];
                    bi      <= bi + 1;
                    if (bi == 2'd3) begin
                        if (is_long) begin
                            st <= T_PAY; pcnt <= '0; k <= '0; crc <= 16'hFFFF;
                        end else begin
                            m_last <= 1'b1;
                            st <= T_GAP; gap <= is_fe ? cfg_vblank : cfg_gap;
                            frame_done <= is_fe;
                        end
                    end
                end
                T_PAY: begin
                    if (k == 3'd4 || s_valid) begin
                        logic [7:0] b;
                        b = (k == 3'd4) ? {lsb[3], lsb[2], lsb[1], lsb[0]} : s_data[9:2];
                        if (k != 3'd4) lsb[k[1:0]] <= s_data[1:0];
                        m_valid <= 1'b1;
                        m_data  <= b;
                        crc     <= crc16_byte(crc, b);
                        k       <= (k == 3'd4) ? 3'd0 : k + 1;
                        pcnt    <= pcnt + 1;
                        if (pcnt == wc - 1) begin st <= T_CRC; bi <= '0; end
                    end
                end
                T_CRC: begin
                    m_valid <= 1'b1;
                    m_data  <= (bi == 0) ? crc[7:0] : crc[15:8];
                    bi      <= bi + 1;
                    if (bi == 2'd1) begin
                        m_last <= 1'b1;
                        line   <= line + 1;
                        st     <= T_GAP; gap <= cfg_gap;
                    end
                end
                default: begin                                // T_GAP, then the next packet
                    if (gap != 0) gap <= gap - 1;
                    else if (frame_done) st <= T_IDLE;
                    else if (line == cfg_h) begin
                        hw <= hdr(cfg_vc, DT_FE, frame_no);
                        is_long <= 1'b0; is_fe <= 1'b1; bi <= '0; st <= T_HDR;
                    end else begin
                        hw <= hdr(cfg_vc, DT_RAW10, line_wc);
                        wc <= line_wc;
                        is_long <= 1'b1; bi <= '0; st <= T_HDR;
                    end
                end
            endcase
        end
    end
endmodule
