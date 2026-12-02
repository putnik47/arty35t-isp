"""cocotb tests of the CSI-2 path (csi2_isp_top) against model/csi2.py and model/isp_model.py.

1. tx_matches_model      the sensor emulator's byte stream equals frame_packets() byte for byte
2. rx_corrupted_packets  hand-made packets with header/payload errors, truncation, garbage, other VC:
                         every emitted pixel, sof/eol, line CRC flags and all counters as the model says
3. end_to_end            pixels -> CSI-2 TX -> RX -> FIFO -> ISP -> RGB565, bit-exact with the ISP model
4. fifo_overflow         a consumer that stops is reported by the overflow flag
"""
import os
import random
import sys

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "model"))
import csi2  # noqa: E402
import frames  # noqa: E402
import isp_model as m  # noqa: E402


def u(sig):
    return int(sig.value)


async def setup(dut, w, h, gap=4, vblank=20, prm=None):
    prm = prm or m.IspParams()
    Clock(dut.clk, 10, unit="ns").start()
    dut.rst.value = 1
    for s in ("px_valid", "inj_sel", "inj_valid", "inj_last", "lut_we", "m_axis_tready", "st_hist_addr"):
        getattr(dut, s).value = 0
    dut.cfg_w.value, dut.cfg_h.value, dut.cfg_vc.value = w, h, 0
    dut.cfg_gap.value, dut.cfg_vblank.value = gap, vblank
    dut.cfg_bl.value = prm.bl
    dut.cfg_gain_r.value, dut.cfg_gain_g.value, dut.cfg_gain_b.value = (int(g) for g in prm.gain)
    ccm = 0
    for k, c in enumerate(np.asarray(prm.ccm).ravel()):
        ccm |= (int(c) & 0xFFFF) << (16 * k)
    dut.cfg_ccm.value = ccm
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    for i, v in enumerate(prm.gamma_lut):
        dut.lut_we.value, dut.lut_waddr.value, dut.lut_wdata.value = 1, i, int(v)
        await RisingEdge(dut.clk)
    dut.lut_we.value = 0
    return prm


async def feed_pixels(dut, raws, p_gap=0.0, rng=None):
    rng = rng or random.Random(0)
    for raw in raws:
        flat = raw.ravel()
        i = 0
        while i < flat.size:
            if rng.random() < p_gap:
                dut.px_valid.value = 0
                await RisingEdge(dut.clk)
                continue
            dut.px_valid.value = 1
            dut.px_data.value = int(flat[i])
            dut.px_sof.value = int(i == 0)
            await ReadOnly()
            fire = u(dut.px_ready)
            await RisingEdge(dut.clk)
            if fire:
                i += 1
    dut.px_valid.value = 0


async def capture_tx(dut, n_packets):
    pkts, cur = [], []
    while len(pkts) < n_packets:
        await ReadOnly()
        if u(dut.tx_valid):
            cur.append(u(dut.tx_data))
            if u(dut.tx_last):
                pkts.append(cur)
                cur = []
        await RisingEdge(dut.clk)
    return pkts


async def capture_rx(dut, stop):
    """Collect receiver pixels and line CRC flags until stop() is true."""
    px, crc = [], []
    while not stop():
        await ReadOnly()
        if u(dut.rx_valid):
            px.append((u(dut.rx_data), u(dut.rx_sof), u(dut.rx_eol)))
        if u(dut.rx_line_done):
            crc.append(bool(u(dut.rx_line_crc_ok)))
        await RisingEdge(dut.clk)
    return px, crc


async def inject(dut, packets, rng, idle=(0, 6), p_hole=0.1):
    """Drive packets into the receiver: random idle between bursts, random holes inside a burst."""
    dut.inj_sel.value = 1
    for pkt in packets:
        for _ in range(rng.randint(*idle)):
            dut.inj_valid.value = 0
            await RisingEdge(dut.clk)
        for j, b in enumerate(pkt):
            while rng.random() < p_hole:
                dut.inj_valid.value = 0
                await RisingEdge(dut.clk)
            dut.inj_valid.value, dut.inj_data.value, dut.inj_last.value = 1, b, int(j == len(pkt) - 1)
            await RisingEdge(dut.clk)
    dut.inj_valid.value = 0
    dut.inj_last.value = 0
    for _ in range(20):
        await RisingEdge(dut.clk)


@cocotb.test()
async def tx_matches_model(dut):
    """Two frames from the sensor emulator, byte-exact with the model's packets."""
    w, h = 16, 6
    await setup(dut, w, h, gap=3, vblank=10)
    rng = np.random.default_rng(4)
    raws = [rng.integers(0, 1024, (h, w)) for _ in range(2)]
    exp = csi2.frame_packets(raws[0], frame_no=1) + csi2.frame_packets(raws[1], frame_no=2)
    cocotb.start_soon(feed_pixels(dut, raws, p_gap=0.3, rng=random.Random(1)))
    got = await capture_tx(dut, len(exp))
    for k, (g, e) in enumerate(zip(got, exp)):
        assert g == e, f"packet {k}: tx {bytes(g).hex()} model {bytes(e).hex()}"
    dut._log.info(f"{len(exp)} packets, {sum(map(len, exp))} bytes identical to the model")


@cocotb.test()
async def rx_corrupted_packets(dut):
    """The receiver against the model on a stream full of faults."""
    w, h = 16, 8
    await setup(dut, w, h)
    rng = np.random.default_rng(9)
    raws = [rng.integers(0, 1024, (h, w)) for _ in range(3)]
    pk = []
    for f, raw in enumerate(raws):
        pk += csi2.frame_packets(raw, frame_no=f + 1, line_sync=(f == 1))
    pk = [list(p) for p in pk]
    prng = random.Random(7)
    longs = [i for i, p in enumerate(pk) if len(p) > 4]
    faults = []
    for i in prng.sample(longs, 14):
        kind = prng.choice(["hdr1", "hdr1", "hdr2", "pay", "pay", "crc", "trunc", "ecc_byte"])
        p = pk[i]
        if kind == "hdr1":
            p[prng.randrange(3)] ^= 1 << prng.randrange(8)
        elif kind == "ecc_byte":
            p[3] ^= 1 << prng.randrange(6)
        elif kind == "hdr2":
            a, b = prng.sample(range(24), 2)
            for bit in (a, b):
                p[bit // 8] ^= 1 << (bit % 8)
        elif kind == "pay":
            p[4 + prng.randrange(len(p) - 6)] ^= 1 << prng.randrange(8)
        elif kind == "crc":
            p[-1] ^= 0x10
        elif kind == "trunc":
            pk[i] = p[:prng.randrange(1, len(p))]
        faults.append(kind)
    # extra bursts: garbage, a packet on another virtual channel, a 2-byte burst, trailing bytes
    pk.insert(5, [prng.randrange(256) for _ in range(11)])
    pk.insert(9, csi2.long_packet(csi2.DT_RAW10, csi2.pack_raw10(range(16)), vc=2))
    pk.insert(12, [0x00, 0x01])
    pk.insert(15, csi2.short_packet(csi2.DT_LS, 0, 3) + [0xAA, 0x55])
    # deterministic corner cases the random faults may miss
    pk.insert(18, csi2.long_packet(csi2.DT_RAW10, csi2.pack_raw10(range(100, 116)) + [1, 2, 3, 4]))  # WC = 5k+4
    pk.insert(21, csi2.long_packet(csi2.DT_RAW10, csi2.pack_raw10(range(200, 216)))[:4 + 7])          # cut mid-payload
    pk.insert(24, csi2.long_packet(0x12, list(range(9))))                                           # other data type
    exp = csi2.receive(pk, vc=0)

    done = []
    task = cocotb.start_soon(capture_rx(dut, lambda: bool(done)))
    await inject(dut, pk, random.Random(3))
    done.append(1)
    px, crc = await task

    assert px == exp["pixels"], (f"pixels: rtl {len(px)} model {len(exp['pixels'])}; first diff at "
                                 f"{next((i for i, (a, b) in enumerate(zip(px, exp['pixels'])) if a != b), None)}")
    assert crc == exp["line_crc"], f"line CRC flags: rtl {crc} model {exp['line_crc']}"
    got = {k: u(getattr(dut, s)) for k, s in (("ecc_corrected", "cnt_ecc_corr"), ("ecc_error", "cnt_ecc_err"),
                                               ("crc_error", "cnt_crc_err"), ("fe", "cnt_frames"))}
    want = {k: exp[k] for k in got}
    assert got == want, f"counters: rtl {got} model {want}"
    assert u(dut.cnt_lines) == len(exp["line_crc"])
    dut._log.info(f"faults {sorted(faults)}; counters {got}; {len(px)} pixels and "
                  f"{len(crc)} line CRC flags match the model")


async def collect_isp(dut, n, p_stall, rng):
    out = []
    while len(out) < n:
        dut.m_axis_tready.value = int(rng.random() >= p_stall)
        await ReadOnly()
        if u(dut.m_axis_tvalid) and u(dut.m_axis_tready):
            out.append(u(dut.m_axis_tdata))
        await RisingEdge(dut.clk)
    dut.m_axis_tready.value = 0
    return out


@cocotb.test()
async def end_to_end(dut):
    """Three 64x48 scenes through the whole path: CSI-2 TX -> RX -> FIFO -> ISP, bit-exact."""
    w, h = 64, 48
    prm = await setup(dut, w, h, gap=8, vblank=200)
    raws = [frames.make_raw(s, h, w, 64, noise=2.0)[0] for s in ("checker", "bars", "ramp")]
    cocotb.start_soon(feed_pixels(dut, raws, p_gap=0.05, rng=random.Random(2)))
    rng = random.Random(5)
    for k, raw in enumerate(raws):
        got = np.array(await collect_isp(dut, raw.size, 0.1, rng)).reshape(h, w)
        exp = m.run(raw, prm)["rgb565"]
        assert (got == exp).all(), f"frame {k}: {(got != exp).sum()} pixels differ"
        dut._log.info(f"frame {k}: {w}x{h} through CSI-2 and the ISP — all pixels match the model")
    for _ in range(50):
        await RisingEdge(dut.clk)
    assert u(dut.fifo_overflow) == 0
    assert (u(dut.cnt_ecc_err), u(dut.cnt_crc_err), u(dut.cnt_frames)) == (0, 0, 3)
    assert u(dut.err_line) == 0
    dut._log.info(f"FIFO high-water mark {u(dut.fifo_max_level)} pixels, no overflow, no CSI-2 errors")


@cocotb.test()
async def fifo_overflow(dut):
    """If the ISP output is never taken, the FIFO must flag the overflow."""
    w, h = 64, 48
    await setup(dut, w, h, gap=2, vblank=10)
    raw = frames.make_raw("ramp", h, w, 64)[0]
    cocotb.start_soon(feed_pixels(dut, [raw, raw]))
    for _ in range(3 * raw.size):
        await RisingEdge(dut.clk)
    assert u(dut.fifo_overflow) == 1, "overflow not reported"
    dut._log.info("consumer stalled: overflow flag set as expected")
