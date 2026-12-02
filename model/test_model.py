"""Self-checks of the reference model: run with `python -m pytest model -q`.

`scalar_isp` is a second, deliberately naive per-pixel implementation written straight from
docs/isp_spec.md, so an indexing mistake in the vectorised model cannot hide in both.
"""
import numpy as np
import pytest

import frames
import isp_model as m


def mirror(i, n):
    if i < 0:
        return -i
    if i >= n:
        return 2 * (n - 1) - i
    return i


def scalar_isp(raw, prm):
    h, w = len(raw), len(raw[0])
    col = lambda y, x: 0 if (y % 2 == 0 and x % 2 == 0) else (2 if (y % 2 and x % 2) else 1)
    v = [[0] * w for _ in range(h)]
    for y in range(h):
        for x in range(w):
            r = raw[y][x] - prm.bl if raw[y][x] > prm.bl else 0
            v[y][x] = min((r * prm.gain[col(y, x)] + 128) >> 8, 1023)
    out565, hist, sumy = [[0] * w for _ in range(h)], [0] * 64, 0
    for y in range(h):
        for x in range(w):
            p = lambda dy, dx: v[mirror(y + dy, h)][mirror(x + dx, w)]
            c = p(0, 0)
            cross = (p(-1, 0) + p(1, 0) + p(0, -1) + p(0, 1) + 2) >> 2
            diag = (p(-1, -1) + p(-1, 1) + p(1, -1) + p(1, 1) + 2) >> 2
            hor = (p(0, -1) + p(0, 1) + 1) >> 1
            ver = (p(-1, 0) + p(1, 0) + 1) >> 1
            if y % 2 == 0 and x % 2 == 0:
                rgb = (c, cross, diag)
            elif y % 2 == 0:
                rgb = (hor, c, ver)
            elif x % 2 == 0:
                rgb = (ver, c, hor)
            else:
                rgb = (diag, cross, c)
            lin = []
            for i in range(3):
                acc = sum(int(prm.ccm[i][j]) * rgb[j] for j in range(3))
                lin.append(max(0, min(1023, (acc + 512) >> 10)))
            yy = (lin[0] + 2 * lin[1] + lin[2] + 2) >> 2
            hist[yy >> 4] += 1
            sumy += yy
            r8, g8, b8 = (int(prm.gamma_lut[c_]) for c_ in lin)
            out565[y][x] = ((r8 >> 3) << 11) | ((g8 >> 2) << 5) | (b8 >> 3)
    return out565, hist, sumy


@pytest.mark.parametrize("scene", ["bars", "ramp", "checker", "random"])
def test_matches_scalar(scene):
    raw, _ = frames.make_raw(scene, 12, 16, noise=3.0)
    prm = m.IspParams()
    res = m.run(raw, prm)
    o, hist, sumy = scalar_isp(raw.tolist(), prm)
    assert (res["rgb565"] == np.array(o)).all()
    assert (res["stats"]["hist"] == np.array(hist)).all()
    assert res["stats"]["sumY"] == sumy


def test_random_params_match_scalar():
    rng = np.random.default_rng(3)
    for _ in range(5):
        raw = rng.integers(0, 1024, (6, 8))
        ccm = rng.integers(-3000, 3000, (3, 3))
        lut = rng.integers(0, 256, 1024)
        prm = m.IspParams(bl=int(rng.integers(0, 200)), gain=tuple(int(g) for g in rng.integers(0, 4096, 3)),
                          ccm=ccm, gamma_lut=lut)
        o, _, _ = scalar_isp(raw.tolist(), prm)
        assert (m.run(raw, prm)["rgb565"] == np.array(o)).all()


def test_grey_stays_grey():
    """A flat grey patch must come out neutral (the CCM rows sum to 1.0, WB undoes the sensor)."""
    raw, _ = frames.make_raw("checker", 64, 96)
    out = m.run(raw, m.IspParams())["rgb8"]
    patch = out[48 + 4:64 - 4, 48 + 4:64 - 4]            # ColorChecker row 3: neutral patches
    spread = patch.max(axis=-1) - patch.min(axis=-1)
    assert spread.max() <= 6


def test_default_gains_consistent():
    assert frames.default_gains(64) == m.IspParams().gain


def test_ccm_rows_sum_to_one():
    assert (m.ccm_to_fixed(m.DEFAULT_CCM).sum(axis=1) == 1024).all()


def test_rgb565_roundtrip():
    p = np.arange(65536)
    assert (m.to_rgb565(m.rgb565_to_rgb8(p)) == p).all()
