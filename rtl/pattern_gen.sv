// Moving test scene in the sensor domain (RAW10 RGGB, 320x240), bit-exact with model/pattern.py.
// Paced like a real sensor: one line every cfg_line_period clocks, cfg_vblank_lines idle lines
// after each frame (CSI-2 has no flow control, so the source must not run ahead of the network).
// Second source: a frame buffer (one 320x240 RAW10 frame in BRAM, written through fb_* by the
// UART loader), selected with cfg_source; same pacing and exposure. Speed, exposure and source
// are latched at the start of each frame.
module pattern_gen (
    input  logic        clk,
    input  logic        rst,
    input  logic        cfg_enable,
    input  logic [15:0] cfg_line_period,     // clocks per line, >= W + margin
    input  logic [7:0]  cfg_vblank_lines,
    input  logic [8:0]  cfg_speed,           // pixels per frame, < 384
    input  logic [15:0] cfg_exposure,        // Q8.8, 256 = 1.0
    input  logic        cfg_source,          // 0: test scene, 1: frame buffer
    input  logic        cfg_fb_half,         // frame buffer holds 160x120: show it 2x (Bayer quads repeated)
    input  logic        fb_we,
    input  logic [16:0] fb_waddr,
    input  logic [9:0]  fb_wdata,

    output logic        m_valid,
    input  logic        m_ready,
    output logic [9:0]  m_data,
    output logic        m_sof,
    output logic        m_eol,
    output logic [15:0] frame_count
);
    localparam int W = 320, H = 240, SCENE_W = 384, TILE_W = 64, TILE_H = 48, CC_ROWS = 192;
    localparam int BX = 6, BY = 5;
    localparam logic [9:0] BL = 10'd64;
    `include "pattern_rom.svh"

    // ---- line pacing ----
    logic [15:0] tmr;
    logic [8:0]  line;                        // 0 .. H + vblank - 1
    logic        tick;
    assign tick = (tmr == 16'd0);
    always_ff @(posedge clk) begin
        if (rst || !cfg_enable) tmr <= '0;
        else                    tmr <= tick ? cfg_line_period - 1 : tmr - 1;
    end

    // ---- pixel counters ----
    logic        active;                      // emitting a line
    logic [8:0]  x, sx, scroll;
    logic [7:0]  y;
    logic [2:0]  ty;                          // tile row 0..3
    logic [5:0]  iy;                          // row inside the tile
    logic [8:0]  spd;
    logic [15:0] expo;
    logic        adv;                         // a pixel is produced this clock
    logic        src;                         // latched cfg_source
    logic [16:0] ra;                          // frame-buffer read address for (x, y)
    logic        half;                        // latched cfg_fb_half

    // full: y * 320 + x; half: source (2*(x/4) + x%2, 2*(y/4) + y%2) in a 160-wide frame
    function automatic logic [16:0] fb_addr(input logic [8:0] px, input logic [7:0] py, input logic hf);
        logic [7:0] qx;                       // 0..159
        logic [6:0] qy;                       // 0..119
        if (!hf) return 17'({py, 8'd0}) + 17'({py, 6'd0}) + 17'(px);
        qx = {px[8:2], px[0]};
        qy = {py[7:2], py[0]};
        return 17'({qy, 7'd0}) + 17'({qy, 5'd0}) + 17'(qx);
    endfunction
    logic        en;                          // the output pipeline advances

    // ---- frame buffer ----
    logic [9:0]  fb [W * H];
    logic [9:0]  fbq;
    always_ff @(posedge clk) if (fb_we) fb[fb_waddr] <= fb_wdata;
    always_ff @(posedge clk) if (en) fbq <= fb[ra];             // stage 1, next to v1

    // ---- pixel value for (x, y) ----
    logic [2:0]  tx;
    logic [5:0]  ix;
    logic        in_patch;
    logic [29:0] rgb;
    logic [9:0]  v, s;
    logic [25:0] p;
    logic [9:0]  pix;
    assign tx     = 3'(sx / TILE_W);
    assign ix     = sx[5:0];
    assign in_patch = ix >= 6'(BX) && ix < 6'(TILE_W - BX) && iy >= 6'(BY) && iy < 6'(TILE_H - BY);
    assign rgb    = (y < 8'(CC_ROWS)) ? (in_patch ? TILE_ROM[ty * 6 + tx] : BG_RAW) : RAMP_ROM[x];
    always_comb begin
        unique case ({y[0], x[0]})
            2'b00:   v = rgb[29:20];
            2'b11:   v = rgb[9:0];
            default: v = rgb[19:10];
        endcase
    end
    // ---- 3-stage pipeline: ROM lookup -> exposure multiply (DSP) -> clamp; stalls as a whole ----
    logic        val1, val2, sof1, eol1, sof2, eol2;
    logic [9:0]  v1;
    logic [25:0] p2;
    assign en  = !m_valid || m_ready;
    assign adv = active && en;
    logic [9:0] v1s;
    assign v1s = src ? fbq : v1;
    assign s   = (v1s > BL) ? v1s - BL : 10'd0;
    assign p   = s * expo;
    assign pix = (p2[25:8] > 18'(1023 - 64)) ? 10'd1023 : BL + p2[17:8];

    always_ff @(posedge clk) begin
        if (rst) begin
            val1 <= 1'b0; val2 <= 1'b0; m_valid <= 1'b0;
        end else if (en) begin
            val1 <= adv;
            v1   <= v;
            sof1 <= (x == 0) && (y == 0);
            eol1 <= (x == 9'(W - 1));
            val2 <= val1;
            p2   <= p;
            sof2 <= sof1; eol2 <= eol1;
            m_valid <= val2;
            m_data  <= pix;
            m_sof   <= sof2;
            m_eol   <= eol2;
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            active <= 1'b0; line <= '0;
            scroll <= '0; frame_count <= '0;
        end else begin
            if (tick && cfg_enable && !active) begin
                if (line < 9'(H)) begin
                    if (line == 0) begin                       // frame start: latch settings
                        spd  <= cfg_speed;
                        expo <= cfg_exposure;
                        src  <= cfg_source;
                        half <= cfg_fb_half;
                        ty <= '0; iy <= '0; y <= '0;
                    end
                    active <= 1'b1;
                    x  <= '0;
                    ra <= fb_addr(9'd0, (line == 0) ? 8'd0 : y, (line == 0) ? cfg_fb_half : half);
                    sx <= scroll;
                end
                if (line == 9'(H) + 9'(cfg_vblank_lines) - 1) begin
                    line <= '0;
                    frame_count <= frame_count + 1;
                    scroll <= (32'(scroll) + 32'(spd) >= SCENE_W) ? 9'(32'(scroll) + 32'(spd) - SCENE_W)
                                                                  : scroll + spd;
                end else begin
                    line <= line + 1;
                end
            end

            if (adv) begin
                sx      <= (sx == 9'(SCENE_W - 1)) ? '0 : sx + 1;
                ra      <= fb_addr(x + 1, y, half);
                if (x == 9'(W - 1)) begin
                    active <= 1'b0;
                    y <= y + 1;
                    if (iy == 6'(TILE_H - 1)) begin iy <= '0; ty <= ty + 1; end
                    else iy <= iy + 1;
                end else begin
                    x <= x + 1;
                end
            end
        end
    end
endmodule
