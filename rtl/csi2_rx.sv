// MIPI CSI-2 receiver, protocol layer: byte stream after the D-PHY lane merger -> RAW10 pixels.
// One byte per clock (s_valid may have gaps); s_last marks the end of an HS burst (one packet).
// There is no back-pressure: CSI-2 has no flow control, so the pixel output has no ready either
// (a FIFO follows; see pix_fifo.sv).
//
// Header: ECC check with single-bit correction (counted) and multi-bit detection (packet dropped).
// Short packets: FS / FE (frame number), LS / LE ignored. Long packets: CRC-16 over the payload;
// RAW10 (DT 0x2B) is unpacked 5 bytes -> 4 pixels. Pixels are emitted as soon as each group of 5
// bytes is complete, so a CRC error is known only at the end of the line: it is reported per line
// (line_done / line_crc_ok) and counted. Other data types and other virtual channels are skipped.
// Reference: model/csi2.py (receive()).
module csi2_rx
    import csi2_pkg::*;
(
    input  logic        clk,
    input  logic        rst,
    input  logic [1:0]  cfg_vc,

    input  logic        s_valid,
    input  logic [7:0]  s_data,
    input  logic        s_last,

    output logic        p_valid,
    output logic [9:0]  p_data,
    output logic        p_sof,               // first pixel after Frame Start
    output logic        p_eol,               // last pixel of the line packet

    output logic        line_done,           // pulse after the CRC of each RAW10 line
    output logic        line_crc_ok,
    output logic        frame_start, frame_end,
    output logic [15:0] frame_no,

    output logic [15:0] cnt_ecc_corr, cnt_ecc_err, cnt_crc_err, cnt_lines, cnt_frames
);
    typedef enum logic [2:0] {S_HDR, S_PAY, S_CRC0, S_CRC1, S_SKIP} state_t;
    state_t       st;
    logic [1:0]   hidx;
    logic [23:0]  hdr;
    logic [15:0]  remain, crc, crc_lo;
    logic         raw10;
    logic [2:0]   gidx;
    logic [7:0]   grp [4];

    // ---- header decode on the 4th header byte (combinational) ----
    logic [23:0] d24, dfix;
    logic [5:0]  syn;
    logic        h_ok, h_corr, h_bad;
    assign d24 = hdr;                          // header bytes 0..2 already shifted in, DI in [7:0]
    assign syn = ecc6(d24) ^ s_data[5:0];
    always_comb begin
        dfix   = d24;
        h_corr = 1'b0;
        h_bad  = 1'b0;
        if (syn != 6'd0) begin
            h_bad = 1'b1;
            for (int i = 0; i < 24; i++)
                if (syn == ecc6(24'(1) << i)) begin
                    dfix[i] = ~d24[i];
                    h_bad   = 1'b0;
                    h_corr  = 1'b1;
                end
            if ($countones(syn) == 1) begin       // error in the ECC byte itself
                h_bad  = 1'b0;
                h_corr = 1'b1;
            end
        end
        h_ok = !h_bad;
    end

    logic [5:0]  h_dt;
    logic [1:0]  h_vc;
    logic [15:0] h_wc;
    assign h_dt = dfix[5:0];
    assign h_vc = dfix[7:6];
    assign h_wc = dfix[23:8];

    // ---- pixel emission: 4 pixels after each complete 5-byte group ----
    logic [9:0]  px [4];
    logic [2:0]  emit;                        // pixels left to emit
    logic        emit_eol, want_sof;

    logic        hdr_byte, pay_byte;
    assign hdr_byte = s_valid && st == S_HDR && hidx == 2'd3;
    assign pay_byte = s_valid && st == S_PAY;

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= S_HDR; hidx <= '0;
            emit <= '0; want_sof <= 1'b0;
            p_valid <= 1'b0; line_done <= 1'b0; frame_start <= 1'b0; frame_end <= 1'b0;
            cnt_ecc_corr <= '0; cnt_ecc_err <= '0; cnt_crc_err <= '0; cnt_lines <= '0; cnt_frames <= '0;
            frame_no <= '0;
        end else begin
            line_done   <= 1'b0;
            frame_start <= 1'b0;
            frame_end   <= 1'b0;

            // pixel output
            p_valid <= 1'b0;
            if (emit != 0) begin
                p_valid  <= 1'b1;
                p_data   <= px[2'(3'd4 - emit)];
                p_sof    <= want_sof && emit == 3'd4;
                p_eol    <= emit_eol && emit == 3'd1;
                if (emit == 3'd4) want_sof <= 1'b0;
                emit <= emit - 1;
            end

            if (s_valid) begin
                unique case (st)
                    S_HDR: begin
                        hdr  <= {s_data, hdr[23:8]};
                        hidx <= hidx + 1;
                        if (s_last && hidx != 2'd3) begin          // burst shorter than a header
                            cnt_ecc_err <= cnt_ecc_err + 1;
                            hidx <= '0;
                        end else if (hidx == 2'd3) begin
                            hidx <= '0;
                            if (h_bad) begin
                                cnt_ecc_err <= cnt_ecc_err + 1;
                                st <= s_last ? S_HDR : S_SKIP;
                            end else begin
                                if (h_corr) cnt_ecc_corr <= cnt_ecc_corr + 1;
                                if (h_vc != cfg_vc) begin
                                    st <= s_last ? S_HDR : S_SKIP;
                                end else if (h_dt < 6'h10) begin
                                    if (h_dt == DT_FS) begin
                                        want_sof <= 1'b1; frame_start <= 1'b1; frame_no <= h_wc;
                                    end
                                    if (h_dt == DT_FE) begin
                                        frame_end <= 1'b1; cnt_frames <= cnt_frames + 1;
                                    end
                                    st <= s_last ? S_HDR : S_SKIP;
                                end else if (s_last) begin             // long header, no payload/CRC
                                    cnt_crc_err <= cnt_crc_err + 1;
                                    st <= S_HDR;
                                end else begin
                                    remain <= h_wc;
                                    raw10  <= (h_dt == DT_RAW10);
                                    crc    <= 16'hFFFF;
                                    gidx   <= '0;
                                    st     <= (h_wc == 0) ? S_CRC0 : S_PAY;
                                end
                            end
                        end
                    end
                    S_PAY: begin
                        crc    <= crc16_byte(crc, s_data);
                        remain <= remain - 1;
                        if (raw10) begin
                            if (gidx == 3'd4) begin
                                gidx <= '0;
                                for (int k = 0; k < 4; k++)
                                    px[k] <= {grp[k], s_data[2 * k +: 2]};
                                emit     <= 3'd4;
                                emit_eol <= (remain - 1) < 5;
                            end else begin
                                grp[gidx[1:0]] <= s_data;
                                gidx <= gidx + 1;
                            end
                        end
                        if (s_last) begin                           // truncated payload
                            cnt_crc_err <= cnt_crc_err + 1;
                            st <= S_HDR;
                        end else if (remain == 1) begin
                            st <= S_CRC0;
                        end
                    end
                    S_CRC0: begin
                        crc_lo[7:0] <= s_data;
                        if (s_last) begin
                            cnt_crc_err <= cnt_crc_err + 1;
                            st <= S_HDR;
                        end else st <= S_CRC1;
                    end
                    S_CRC1: begin
                        if ({s_data, crc_lo[7:0]} != crc) cnt_crc_err <= cnt_crc_err + 1;
                        if (raw10) begin
                            line_done   <= 1'b1;
                            line_crc_ok <= ({s_data, crc_lo[7:0]} == crc);
                            cnt_lines   <= cnt_lines + 1;
                        end
                        st <= s_last ? S_HDR : S_SKIP;
                    end
                    default: if (s_last) st <= S_HDR;              // S_SKIP: wait for the burst end
                endcase
            end
        end
    end
endmodule
