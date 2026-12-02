"""cocotb tests: isp_top (RTL) against model/isp_model.py, bit for bit.

Every test streams frames with optional random input gaps (tvalid low) and random output
back-pressure (tready low), collects the output stream and compares every pixel, the
tuser/tlast flags and the statistics with the reference model.
"""
import os
import random
import sys

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "model"))
import frames  # noqa: E402
import isp_model as m  # noqa: E402

OUT_DIR = os.path.join(os.path.dirname(__file__), "..", "out", "rtl")


def u(sig):
    return int(sig.value)


async def setup(dut, prm, w, h):
    Clock(dut.clk, 10, unit="ns").start()
    dut.rst.value = 1
    dut.s_axis_tvalid.value = 0
    dut.m_axis_tready.value = 0
    dut.lut_we.value = 0
    dut.st_hist_addr.value = 0
    configure(dut, prm, w, h)
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst.value = 0
    for i, v in enumerate(prm.gamma_lut):
        dut.lut_we.value = 1
        dut.lut_waddr.value = i
        dut.lut_wdata.value = int(v)
        await RisingEdge(dut.clk)
    dut.lut_we.value = 0
    await RisingEdge(dut.clk)


def configure(dut, prm, w, h):
    dut.cfg_w.value = w
    dut.cfg_h.value = h
    dut.cfg_bl.value = prm.bl
    dut.cfg_gain_r.value, dut.cfg_gain_g.value, dut.cfg_gain_b.value = (int(g) for g in prm.gain)
    ccm = 0
    for k, c in enumerate(np.asarray(prm.ccm).ravel()):
        ccm |= (int(c) & 0xFFFF) << (16 * k)
    dut.cfg_ccm.value = ccm


async def drive(dut, raws, p_gap, rng):
    for raw in raws:
        h, w = raw.shape
        flat = raw.ravel()
        i = 0
        while i < flat.size:
            if rng.random() < p_gap:
                dut.s_axis_tvalid.value = 0
                await RisingEdge(dut.clk)
                continue
            dut.s_axis_tvalid.value = 1
            dut.s_axis_tdata.value = int(flat[i])
            dut.s_axis_tuser.value = int(i == 0)
            dut.s_axis_tlast.value = int(i % w == w - 1)
            await ReadOnly()
            fire = u(dut.s_axis_tready)
            await RisingEdge(dut.clk)
            if fire:
                i += 1
    dut.s_axis_tvalid.value = 0


async def collect(dut, n, p_stall, rng):
    out, cycles = [], 0
    while len(out) < n:
        dut.m_axis_tready.value = int(rng.random() >= p_stall)
        await ReadOnly()
        if u(dut.m_axis_tvalid) and u(dut.m_axis_tready):
            out.append((u(dut.m_axis_tdata), u(dut.m_axis_tuser), u(dut.m_axis_tlast)))
        await RisingEdge(dut.clk)
        cycles += 1
        if cycles > 50 * n + 10000:
            raise AssertionError(f"timeout: got {len(out)} of {n} pixels")
    dut.m_axis_tready.value = 0
    return out, cycles


async def read_stats(dut):
    hist = []
    for a in range(64):
        dut.st_hist_addr.value = a
        await ReadOnly()
        hist.append(u(dut.st_hist_data))
        await RisingEdge(dut.clk)
    return {"sumY": u(dut.st_sum_y), "sumR": u(dut.st_sum_r), "sumG": u(dut.st_sum_g),
            "sumB": u(dut.st_sum_b), "hist": hist, "frames": u(dut.st_frames)}


def check_frame(dut, got, raw, prm, tag):
    h, w = raw.shape
    exp = m.run(raw, prm)
    data = np.array([g[0] for g in got]).reshape(h, w)
    bad = np.argwhere(data != exp["rgb565"])
    if bad.size:
        y, x = bad[0]
        raise AssertionError(f"{tag}: {len(bad)} pixels differ, first at y={y} x={x}: "
                             f"rtl {data[y, x]:04x} model {exp['rgb565'][y, x]:04x}")
    sof = [g[1] for g in got]
    eol = [g[2] for g in got]
    assert sof == [int(i == 0) for i in range(h * w)], f"{tag}: tuser wrong"
    assert eol == [int(i % w == w - 1) for i in range(h * w)], f"{tag}: tlast wrong"
    dut._log.info(f"{tag}: {w}x{h} — all {h * w} pixels match the model")
    return exp, data


def check_stats(st, exp, tag):
    e = exp["stats"]
    for k in ("sumY", "sumR", "sumG", "sumB"):
        assert st[k] == e[k], f"{tag}: {k} rtl {st[k]} model {e[k]}"
    assert st["hist"] == [int(v) for v in e["hist"]], f"{tag}: histogram differs"


async def run_frames(dut, raws, prm, p_gap, p_stall, seed, tag):
    rng = random.Random(seed)
    h, w = raws[0].shape
    await setup(dut, prm, w, h)
    cocotb.start_soon(drive(dut, raws, p_gap, rng))
    results = []
    for k, raw in enumerate(raws):
        got, cycles = await collect(dut, raw.size, p_stall, rng)
        exp, data = check_frame(dut, got, raw, prm, f"{tag} frame {k}")
        results.append((exp, data, cycles))
    for _ in range(4):
        await RisingEdge(dut.clk)
    st = await read_stats(dut)
    check_stats(st, results[-1][0], tag)
    assert st["frames"] == len(raws), f"{tag}: st_frames {st['frames']}"
    assert u(dut.err_line) == 0, f"{tag}: err_line set"
    return results


def random_params(rng):
    """Registers in realistic ranges, so rounding and clamping both matter (not everything saturates)."""
    ccm = np.eye(3, dtype=np.int64) * 1024 + rng.integers(-700, 700, (3, 3))
    return m.IspParams(bl=int(rng.integers(0, 128)),
                       gain=tuple(int(g) for g in rng.integers(150, 700, 3)),
                       ccm=ccm, gamma_lut=rng.integers(0, 256, 1024))


@cocotb.test()
async def random_raw_random_params(dut):
    """Random RAW with random registers, heavy gaps and back-pressure."""
    rng = np.random.default_rng(11)
    prm = random_params(rng)
    raws = [rng.integers(0, 1024, (8, 16)) for _ in range(2)] + [rng.integers(0, 600, (8, 16))]
    await run_frames(dut, raws, prm, p_gap=0.3, p_stall=0.3, seed=1, tag="random")


@cocotb.test()
async def random_params_scene(dut):
    """A real scene under random registers and an extreme corner: all gains at the max (saturation)."""
    rng = np.random.default_rng(23)
    raw, _ = frames.make_raw("checker", 24, 32, 64, noise=4.0)
    await run_frames(dut, [raw, raw], random_params(rng), p_gap=0.2, p_stall=0.4, seed=2, tag="rnd-scene")
    sat = m.IspParams(gain=(4095, 4095, 4095))
    await run_frames(dut, [raw], sat, p_gap=0.0, p_stall=0.5, seed=3, tag="saturate")


@cocotb.test()
async def tiny_frames(dut):
    """Smallest legal frames: 2x2 and 4x2 — every pixel is a border pixel."""
    prm = m.IspParams()
    for (h, w) in [(2, 2), (2, 4), (4, 2)]:
        raws = [np.random.default_rng(h * 10 + w).integers(0, 1024, (h, w)) for _ in range(2)]
        await run_frames(dut, raws, prm, p_gap=0.2, p_stall=0.2, seed=h + w, tag=f"tiny {w}x{h}")


@cocotb.test()
async def scenes_back_to_back(dut):
    """Three different 64x48 scenes back to back: frame boundaries under stalls."""
    prm = m.IspParams()
    raws = [frames.make_raw(s, 48, 64, prm.bl, noise=2.0)[0] for s in ("checker", "bars", "ramp")]
    await run_frames(dut, raws, prm, p_gap=0.1, p_stall=0.25, seed=5, tag="scenes")


@cocotb.test()
async def full_frame_320x240(dut):
    """A full 320x240 frame at full rate: bit-exact, plus throughput and latency."""
    prm = m.IspParams()
    raw, _ = frames.make_raw("checker", 240, 320, prm.bl, noise=2.0)
    res = await run_frames(dut, [raw], prm, p_gap=0.0, p_stall=0.0, seed=0, tag="320x240")
    _, data, cycles = res[0]
    dut._log.info(f"320x240: {cycles} clocks from the first input pixel to the last output pixel "
                  f"({cycles / raw.size:.4f} clocks per pixel)")
    os.makedirs(OUT_DIR, exist_ok=True)
    try:
        from PIL import Image
        Image.fromarray(m.rgb565_to_rgb8(data).astype(np.uint8)).save(os.path.join(OUT_DIR, "checker_320x240_rtl.png"))
    except ImportError:
        pass
