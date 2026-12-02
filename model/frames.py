"""Test frames: synthetic scenes and a simple sensor model that turns an RGB image into RAW10 RGGB.

The sensor model is the ISP run backwards (gamma -> inverse CCM -> channel sensitivity ->
black level -> Bayer mosaic -> noise), so the ISP output can be compared with the original image.
"""
import numpy as np

from isp_model import DEFAULT_CCM, MAX10

# relative channel sensitivity of the simulated sensor under the simulated light
SENSOR_K = (0.52, 0.93, 0.62)
GAMMA = 2.2

# Macbeth ColorChecker, sRGB 8-bit (published reference values)
COLORCHECKER = [
    (115, 82, 68), (194, 150, 130), (98, 122, 157), (87, 108, 67), (133, 128, 177), (103, 189, 170),
    (214, 126, 44), (80, 91, 166), (193, 90, 99), (94, 60, 108), (157, 188, 64), (224, 163, 46),
    (56, 61, 150), (70, 148, 73), (175, 54, 60), (231, 199, 31), (187, 86, 149), (8, 133, 161),
    (243, 243, 242), (200, 200, 200), (160, 160, 160), (122, 122, 121), (85, 85, 85), (52, 52, 52),
]


def default_gains(bl: int = 64) -> tuple:
    """White-balance gains (Q4.8) that undo SENSOR_K and restore full scale after BLC."""
    scale = MAX10 / (MAX10 - bl)
    return tuple(int(round(256 * scale / k)) for k in SENSOR_K)


def scene_bars(h, w):
    cols = [(255, 255, 255), (255, 255, 0), (0, 255, 255), (0, 255, 0),
            (255, 0, 255), (255, 0, 0), (0, 0, 255), (0, 0, 0)]
    img = np.zeros((h, w, 3), dtype=np.int64)
    for i, c in enumerate(cols):
        img[:, i * w // 8:(i + 1) * w // 8] = c
    return img


def scene_ramp(h, w):
    """Top half: grey ramp; bottom: red, green, blue ramps."""
    x = np.linspace(0, 255, w).round().astype(np.int64)
    img = np.zeros((h, w, 3), dtype=np.int64)
    img[: h // 2] = x[None, :, None]
    q = h // 2 // 3
    for ch in range(3):
        img[h // 2 + ch * q: h // 2 + (ch + 1) * q, :, ch] = x
    return img


def scene_checker(h, w):
    """ColorChecker 6x4 with grey borders, plus a soft vignette like an endoscope lens."""
    img = np.full((h, w, 3), 30, dtype=np.int64)
    ph, pw = h // 4, w // 6
    for i, c in enumerate(COLORCHECKER):
        r, k = divmod(i, 6)
        img[r * ph + ph // 8:(r + 1) * ph - ph // 8, k * pw + pw // 8:(k + 1) * pw - pw // 8] = c
    y, x = np.mgrid[0:h, 0:w]
    d = np.hypot((y - h / 2) / (h / 2), (x - w / 2) / (w / 2))
    vig = np.clip(1.15 - 0.35 * d * d, 0, 1)
    return np.round(img * vig[..., None]).astype(np.int64)


def scene_photo(path, h, w):
    from PIL import Image
    im = Image.open(path).convert("RGB").resize((w, h), Image.LANCZOS)
    return np.asarray(im, dtype=np.int64)


def sensor(rgb8, bl=64, noise=0.0, seed=1):
    """sRGB-like 8-bit image -> RAW10 RGGB mosaic."""
    lin = (np.asarray(rgb8, dtype=np.float64) / 255.0) ** GAMMA
    cam = lin @ np.linalg.inv(np.asarray(DEFAULT_CCM)).T          # undo the CCM
    cam = np.clip(cam, 0, 1) * np.asarray(SENSOR_K)               # sensor sees a tinted scene
    h, w, _ = cam.shape
    y, x = np.mgrid[0:h, 0:w]
    ch = np.ones((h, w), dtype=np.int64)
    ch[(y % 2 == 0) & (x % 2 == 0)] = 0
    ch[(y % 2 == 1) & (x % 2 == 1)] = 2
    mosaic = np.take_along_axis(cam, ch[..., None], axis=2)[..., 0]
    raw = bl + mosaic * (MAX10 - bl)
    if noise:
        raw = raw + np.random.default_rng(seed).normal(0, noise, raw.shape)
    return np.clip(np.round(raw), 0, MAX10).astype(np.int64)


def scene_random(h, w, seed=7):
    """Raw-domain random frame: full 0..1023 range, hits clamps and saturation."""
    return np.random.default_rng(seed).integers(0, MAX10 + 1, (h, w))


SCENES = {"bars": scene_bars, "ramp": scene_ramp, "checker": scene_checker}


def make_raw(scene, h, w, bl=64, noise=0.0, photo=None):
    """Returns (raw10, original_rgb8 or None)."""
    if scene == "random":
        return scene_random(h, w), None
    rgb = scene_photo(photo, h, w) if scene == "photo" else SCENES[scene](h, w)
    return sensor(rgb, bl, noise), rgb
