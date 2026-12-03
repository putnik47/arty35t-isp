"""cocotb tests of video_core (stage 4a): scene -> CSI-2 -> ISP -> UDP over MII, and control over MII.

Python plays the PHY on both sides:
  TX: collects MII nibbles into Ethernet frames, checks preamble/SFD, FCS, IPv4 checksum and all
      header fields, reassembles the line packets into frames and compares them with
      model: pattern.frame(n) -> isp_model -> RGB565
  RX: sends control packets (register writes, gamma LUT), including one with a bad FCS that
      must not be applied.
"""
import os
import struct
import sys
import zlib

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "model"))
import csi2  # noqa: E402
import frames  # noqa: E402
import isp_model as m  # noqa: E402
import pattern  # noqa: E402

W, H = 320, 240
TABLES = pattern.rom()


def u(sig):
    return int(sig.value)


def ip_checksum(hdr: bytes) -> int:
    s = sum(struct.unpack("!10H", hdr))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return ~s & 0xFFFF


class MiiMonitor:
    """Collects frames from eth_tx_en / eth_txd and decodes the video packets."""

    def __init__(self, dut):
        self.dut = dut
        self.frames = {}              # frame number -> {line: bytes}
        self.packets = 0
        self.errors = []

    async def run(self):
        dut = self.dut
        nibbles = []
        while True:
            await RisingEdge(dut.eth_tx_clk)
            await ReadOnly()
            if u(dut.eth_tx_en):
                nibbles.append(u(dut.eth_txd))
            elif nibbles:
                self.decode(nibbles)
                nibbles = []

    def decode(self, nib):
        if len(nib) % 2:
            self.errors.append("odd nibble count")
            return
        data = bytes((nib[i + 1] << 4) | nib[i] for i in range(0, len(nib), 2))
        if data[:8] != b"\x55" * 7 + b"\xd5":
            self.errors.append(f"bad preamble {data[:8].hex()}")
            return
        f = data[8:]
        body, fcs = f[:-4], struct.unpack("<I", f[-4:])[0]
        if zlib.crc32(body) != fcs:
            self.errors.append("bad FCS")
            return
        eth, ip, udp, vh = body[:14], body[14:34], body[34:42], body[42:54]
        assert eth[:6] == b"\xff" * 6 and eth[6:12] == bytes.fromhex("020000000001") and eth[12:14] == b"\x08\x00"
        assert ip_checksum(ip) == 0, "IPv4 header checksum"
        total = struct.unpack("!H", ip[2:4])[0]
        assert total == len(body) - 14 and ip[9] == 17 and ip[12:16] == bytes([192, 168, 1, 10])
        sport, dport, ulen, _ = struct.unpack("!4H", udp)
        assert (sport, dport, ulen) == (50000, 50000, len(body) - 34)
        magic, ver, fmt, frame, line, w, h = struct.unpack("!2sBBHHHH", vh)
        assert (magic, ver, fmt, w, h) == (b"IS", 1, 1, W, H)
        payload = body[54:]
        assert len(payload) == 2 * W
        self.frames.setdefault(frame, {})[line] = payload
        self.packets += 1

    def image(self, frame):
        lines = self.frames[frame]
        assert sorted(lines) == list(range(H)), f"frame {frame}: lines {len(lines)}"
        return np.stack([np.frombuffer(lines[y], dtype="<u2") for y in range(H)]).astype(np.int64)


def ctrl_frame(pairs, bad_fcs=False, port=50001):
    payload = b"IC" + b"".join(struct.pack("!HH", a, d) for a, d in pairs)
    udp = struct.pack("!4H", 50002, port, 8 + len(payload), 0) + payload
    ip = bytearray(struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0x4000, 64, 17, 0,
                               bytes([192, 168, 1, 1]), bytes([255, 255, 255, 255])))
    ip[10:12] = struct.pack("!H", ip_checksum(bytes(ip)))
    body = b"\xff" * 6 + bytes.fromhex("0a0000000002") + b"\x08\x00" + bytes(ip) + udp
    body += b"\x00" * max(0, 60 - len(body))          # Ethernet padding
    fcs = zlib.crc32(body) ^ (0xDEADBEEF if bad_fcs else 0)
    return b"\x55" * 7 + b"\xd5" + body + struct.pack("<I", fcs)


async def mii_send(dut, frame):
    for b in frame:
        for n in (b & 0xF, b >> 4):
            dut.eth_rx_dv.value, dut.eth_rxd.value = 1, n
            await RisingEdge(dut.eth_rx_clk)
    dut.eth_rx_dv.value = 0
    for _ in range(24):
        await RisingEdge(dut.eth_rx_clk)


async def start(dut):
    Clock(dut.clk, 10, unit="ns").start()
    Clock(dut.eth_tx_clk, 40, unit="ns").start()
    await Timer(13, unit="ns")
    Clock(dut.eth_rx_clk, 40, unit="ns").start()      # unrelated phase
    dut.eth_rx_dv.value = 0
    dut.eth_rxd.value = 0
    dut.uart_rxd.value = 1
    dut.rst.value = 1
    for _ in range(10):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    mon = MiiMonitor(dut)
    cocotb.start_soon(mon.run())
    return mon


async def wait_frames(dut, mon, last):
    while last not in mon.frames or len(mon.frames[last]) < H:
        await RisingEdge(dut.eth_tx_clk)
        assert not mon.errors, mon.errors


def expect(n, prm, speed=2, exposure=256):
    return m.run(pattern.frame(n, speed, exposure, TABLES), prm)["rgb565"]


@cocotb.test()
async def stream_matches_model(dut):
    """Two frames from power-up: every packet well-formed, every pixel as the model says."""
    mon = await start(dut)
    await wait_frames(dut, mon, 1)
    prm = m.IspParams()
    for n in (0, 1):
        got = mon.image(n)
        exp = expect(n, prm)
        assert (got == exp).all(), f"frame {n}: {(got != exp).sum()} pixels differ"
        dut._log.info(f"frame {n}: {H} UDP packets, all {W * H} pixels match the model")
    assert u(dut.err_any) == 0
    try:
        from PIL import Image
        out = os.path.join(os.path.dirname(__file__), "..", "out", "rtl")
        os.makedirs(out, exist_ok=True)
        Image.fromarray(m.rgb565_to_rgb8(mon.image(1)).astype(np.uint8)).save(os.path.join(out, "video_frame1.png"))
    except ImportError:
        pass


@cocotb.test()
async def control_over_ethernet(dut):
    """Register writes and a new gamma table over MII; a packet with a bad FCS is ignored."""
    mon = await start(dut)
    await wait_frames(dut, mon, 0)
    prm = m.IspParams()
    # the bad packet would set an absurd red gain: it must not be applied
    await mii_send(dut, ctrl_frame([(0x0000, 4000)], bad_fcs=True))
    # a valid one: new gains, black level, exposure, CCM row 0, and a new gamma table (2 packets)
    new_lut = m.default_gamma_lut(1 / 1.6)
    ccm = np.array(prm.ccm).copy()
    ccm[0] = [1100, -60, -16]
    pairs = [(0x0000, 600), (0x0002, 380), (0x0003, 60), (0x0020, 320)] + \
            [(0x0010 + j, int(ccm[0][j]) & 0xFFFF) for j in range(3)]
    # a packet with more pairs than the receive buffer (512) must be dropped as a whole
    await mii_send(dut, ctrl_frame([(0x0002, 4000)] + [(0x1000 + i, 0) for i in range(600)]))
    lut_pairs = [(0x1000 + i, int(new_lut[i])) for i in range(1024)]
    await mii_send(dut, ctrl_frame(pairs + lut_pairs[:300]))
    for k in range(300, 1024, 300):
        await mii_send(dut, ctrl_frame(lut_pairs[k:k + 300]))
    # a packet to another port must be ignored as well
    await mii_send(dut, ctrl_frame([(0x0001, 1)], port=50003))
    applied_at = max(mon.frames)                      # changes land somewhere in this frame
    await wait_frames(dut, mon, applied_at + 2)
    prm2 = m.IspParams(bl=60, gain=(600, prm.gain[1], 380), ccm=ccm, gamma_lut=new_lut)
    n = applied_at + 2                                # first frame entirely with the new settings
    got = mon.image(n)
    exp = expect(n, prm2, exposure=320)
    assert (got == exp).all(), f"frame {n}: {(got != exp).sum()} pixels differ"
    dut._log.info(f"frame {n}: new registers and gamma table applied over Ethernet, "
                  f"bad-FCS, oversized and wrong-port packets ignored — all pixels match the model")
    assert u(dut.err_any) == 0


UART_BIT_PS = 83_333      # 12 Mbaud, as on the board: 8.33 clocks per bit (fractional baud generator)


def uart_frame(raw, bad_sum=False):
    """RAWF for 320x240, RAWQ for 160x120 (shown 2x by the board)."""
    data = bytes(b for row in raw for b in csi2.pack_raw10(row))
    s = (sum(data) + (1 if bad_sum else 0)) & 0xFFFF
    magic = b"RAWQ" if raw.shape == (H // 2, W // 2) else b"RAWF"
    return magic + data + struct.pack("<H", s)


async def uart_send(dut, payload):
    for b in payload:
        for bit in [0] + [(b >> i) & 1 for i in range(8)] + [1]:
            dut.uart_rxd.value = bit
            await Timer(UART_BIT_PS, unit="ps")


async def uart_recv_byte(dut, timeout_us=2000):
    """One byte from uart_txd (8N1, sampled mid-bit)."""
    t = 0
    while u(dut.uart_txd) == 1:
        await Timer(10, unit="ns")
        t += 10
        assert t < timeout_us * 1000, "no answer on the UART"
    await Timer(UART_BIT_PS * 3 // 2, unit="ps")
    v = 0
    for i in range(8):
        v |= u(dut.uart_txd) << i
        await Timer(UART_BIT_PS, unit="ps")
    assert u(dut.uart_txd) == 1, "stop bit"
    return v


@cocotb.test()
async def frame_over_uart(dut):
    """A RAW10 frame from the 'laptop' over UART -> frame buffer -> CSI-2 -> ISP -> UDP, bit-exact.
    A frame with a wrong checksum is answered with 'E'."""
    mon = await start(dut)
    raw, _ = frames.make_raw("bars", H, W, 64, noise=2.0)
    ans = cocotb.start_soon(uart_recv_byte(dut, timeout_us=200000))
    await uart_send(dut, uart_frame(raw))
    assert await ans == ord("K"), "board did not answer K"
    k_frame = max(mon.frames) if mon.frames else 0
    n = k_frame + 2                                   # the first frame read entirely from the buffer
    await wait_frames(dut, mon, n)
    exp = m.run(pattern.expose(raw, 256), m.IspParams())["rgb565"]
    got = mon.image(n)
    assert (got == exp).all(), f"frame {n}: {(got != exp).sum()} pixels differ"
    dut._log.info(f"frame {n}: the frame sent over UART came out of the ISP over UDP — all pixels match")

    ans = cocotb.start_soon(uart_recv_byte(dut, timeout_us=200000))
    await uart_send(dut, uart_frame(raw, bad_sum=True))
    assert await ans == ord("E"), "a bad checksum was not reported"
    dut._log.info("frame with a wrong checksum answered with E")

    # a 160x120 frame (RAWQ): the board repeats Bayer quads to fill 320x240
    small, _ = frames.make_raw("checker", H // 2, W // 2, 64, noise=2.0)
    ans = cocotb.start_soon(uart_recv_byte(dut, timeout_us=200000))
    await uart_send(dut, uart_frame(small))
    assert await ans == ord("K"), "board did not answer K to RAWQ"
    n = max(mon.frames) + 2
    await wait_frames(dut, mon, n)
    exp = m.run(pattern.expose(pattern.fb_half_to_full(small), 256), m.IspParams())["rgb565"]
    got = mon.image(n)
    assert (got == exp).all(), f"RAWQ frame {n}: {(got != exp).sum()} pixels differ"
    dut._log.info(f"frame {n}: a 160x120 frame shown 2x (Bayer quads repeated) — all pixels match")

    # no tearing: three RAWQ frames back to back (as from the webcam); every output frame from now
    # on must be exactly one of them (or the previous picture), never a mix of two
    rng = np.random.default_rng(42)
    smalls = [frames.make_raw(sc, H // 2, W // 2, 64, noise=2.0)[0] for sc in ("bars", "ramp", "checker")]
    smalls[2] = np.clip(smalls[2] + rng.integers(-40, 40, smalls[2].shape), 0, 1023)
    allowed = [exp] + [m.run(pattern.expose(pattern.fb_half_to_full(f), 256), m.IspParams())["rgb565"]
                       for f in smalls]
    first = max(mon.frames) + 1
    for f in smalls:
        ans = cocotb.start_soon(uart_recv_byte(dut, timeout_us=200000))
        await uart_send(dut, uart_frame(f))
        assert await ans == ord("K")
    last = max(mon.frames) + 1
    await wait_frames(dut, mon, last)
    seen = []
    for k in range(first, last + 1):
        img = mon.image(k)
        idx = [i for i, e in enumerate(allowed) if (img == e).all()]
        assert idx, f"frame {k} is not any one input frame: torn (a mix of two buffers)"
        seen.append(idx[0])
    assert seen[-1] == 3, f"the last frame sent is not shown at the end: {seen}"
    dut._log.info(f"triple buffering: output frames {first}..{last} show inputs {seen}, none torn")
    assert u(dut.err_any) == 0
