"""Bit-exact integer reference model of the ISP (see docs/isp_spec.md).

All functions work on numpy integer arrays; nothing here uses floating point except
building the default gamma table, which the CPU loads into the hardware LUT as integers.
"""
from dataclasses import dataclass, field

import numpy as np

MAX10 = 1023


def default_gamma_lut(gamma: float = 1 / 2.2) -> np.ndarray:
    i = np.arange(1024, dtype=np.float64)
    return np.round(255.0 * (i / MAX10) ** gamma).astype(np.int64)


def ccm_to_fixed(m) -> np.ndarray:
    """Float 3x3 matrix -> signed Q5.10; each row is nudged so it sums to exactly 1024."""
    q = np.round(np.asarray(m, dtype=np.float64) * 1024).astype(np.int64)
    for r in range(3):
        q[r, r] += 1024 - q[r].sum()
    return q


DEFAULT_CCM = [[1.60, -0.45, -0.15],
               [-0.30, 1.50, -0.20],
               [-0.05, -0.50, 1.55]]


@dataclass
class IspParams:
    bl: int = 64
    gain: tuple = (525, 294, 440)          # R, G, B in Q4.8 (= frames.default_gains(64))
    ccm: np.ndarray = field(default_factory=lambda: ccm_to_fixed(DEFAULT_CCM))
    gamma_lut: np.ndarray = field(default_factory=default_gamma_lut)


def bayer_color(h: int, w: int) -> np.ndarray:
    """0 = R, 1 = G, 2 = B for an RGGB mosaic."""
    y, x = np.mgrid[0:h, 0:w]
    c = np.ones((h, w), dtype=np.int64)
    c[(y % 2 == 0) & (x % 2 == 0)] = 0
    c[(y % 2 == 1) & (x % 2 == 1)] = 2
    return c


def blc(raw: np.ndarray, bl: int) -> np.ndarray:
    return np.where(raw > bl, raw - bl, 0)


def white_balance(r: np.ndarray, gain) -> np.ndarray:
    g = np.asarray(gain, dtype=np.int64)[bayer_color(*r.shape)]
    return np.minimum((r * g + 128) >> 8, MAX10)


def demosaic(v: np.ndarray) -> np.ndarray:
    """Bilinear RGGB demosaic, mirrored borders (reflect-101). Returns (H, W, 3)."""
    h, w = v.shape
    p = np.pad(v, 1, mode="reflect")

    def at(dy, dx):
        return p[1 + dy:1 + dy + h, 1 + dx:1 + dx + w]

    c = at(0, 0)
    n, s, wv, e = at(-1, 0), at(1, 0), at(0, -1), at(0, 1)
    nw, ne, sw, se = at(-1, -1), at(-1, 1), at(1, -1), at(1, 1)
    cross = (n + s + wv + e + 2) >> 2
    diag = (nw + ne + sw + se + 2) >> 2
    horiz = (wv + e + 1) >> 1
    vert = (n + s + 1) >> 1

    y, x = np.mgrid[0:h, 0:w]
    r_site = (y % 2 == 0) & (x % 2 == 0)
    g_rrow = (y % 2 == 0) & (x % 2 == 1)
    g_brow = (y % 2 == 1) & (x % 2 == 0)
    b_site = (y % 2 == 1) & (x % 2 == 1)

    R = np.select([r_site, g_rrow, g_brow, b_site], [c, horiz, vert, diag])
    G = np.select([r_site, g_rrow, g_brow, b_site], [cross, c, c, cross])
    B = np.select([r_site, g_rrow, g_brow, b_site], [diag, vert, horiz, c])
    return np.stack([R, G, B], axis=-1)


def apply_ccm(rgb: np.ndarray, ccm: np.ndarray) -> np.ndarray:
    acc = np.einsum("ij,hwj->hwi", np.asarray(ccm, dtype=np.int64), rgb)
    return np.clip((acc + 512) >> 10, 0, MAX10)


def stats(rgb: np.ndarray) -> dict:
    R, G, B = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    y = (R + 2 * G + B + 2) >> 2
    hist = np.bincount((y >> 4).ravel(), minlength=64)
    return {"hist": hist, "sumY": int(y.sum()), "sumR": int(R.sum()),
            "sumG": int(G.sum()), "sumB": int(B.sum())}


def gamma(rgb: np.ndarray, lut: np.ndarray) -> np.ndarray:
    return np.asarray(lut, dtype=np.int64)[rgb]


def to_rgb565(rgb8: np.ndarray) -> np.ndarray:
    return ((rgb8[..., 0] >> 3) << 11) | ((rgb8[..., 1] >> 2) << 5) | (rgb8[..., 2] >> 3)


def rgb565_to_rgb8(p: np.ndarray) -> np.ndarray:
    r = (p >> 11) & 0x1F
    g = (p >> 5) & 0x3F
    b = p & 0x1F
    return np.stack([(r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2)], axis=-1)


def run(raw: np.ndarray, prm: IspParams) -> dict:
    """Whole pipeline. Returns every intermediate stage so tests can check them one by one."""
    raw = np.asarray(raw, dtype=np.int64)
    assert raw.ndim == 2 and raw.shape[0] % 2 == 0 and raw.shape[1] % 2 == 0
    assert raw.min() >= 0 and raw.max() <= MAX10
    s_blc = blc(raw, prm.bl)
    s_wb = white_balance(s_blc, prm.gain)
    s_dm = demosaic(s_wb)
    s_ccm = apply_ccm(s_dm, prm.ccm)
    st = stats(s_ccm)
    rgb8 = gamma(s_ccm, prm.gamma_lut)
    return {"blc": s_blc, "wb": s_wb, "demosaic": s_dm, "ccm": s_ccm,
            "stats": st, "rgb8": rgb8, "rgb565": to_rgb565(rgb8)}
