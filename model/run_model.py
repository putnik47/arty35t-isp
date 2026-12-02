"""Run the reference ISP on a test frame, save images and RTL test vectors.

  python model/run_model.py --scene checker --size 320x240 [--noise 2] [--photo img.jpg]

Writes to out/<scene>_<W>x<H>/:
  raw.png            RAW mosaic as seen by the sensor (false colour)
  original.png       the scene before the sensor (if synthetic or photo)
  isp.png            ISP output (from RGB565)
  compare.png        original | raw | ISP side by side
  raw.hex            RAW10, one pixel per line, row-major (RTL input)
  rgb565.hex         expected output, one pixel per line
  params.hex / stats.txt   register values and expected statistics
"""
import argparse
import os
import sys

import numpy as np
from PIL import Image

sys.path.insert(0, os.path.dirname(__file__))
import frames  # noqa: E402
import isp_model as m  # noqa: E402


def raw_preview(raw, bl):
    """RAW mosaic as a grey image (what the sensor delivers), brightened with gamma 1/2.2."""
    v = np.clip((raw - bl) / (1023 - bl), 0, 1) ** (1 / 2.2)
    g = np.round(v * 255).astype(np.uint8)
    return np.stack([g, g, g], axis=-1)


def psnr(a, b):
    mse = np.mean((a.astype(np.float64) - b.astype(np.float64)) ** 2)
    return float("inf") if mse == 0 else 10 * np.log10(255 ** 2 / mse)


def write_hex(path, values, digits):
    with open(path, "w", newline="\n") as f:
        for v in np.asarray(values).ravel():
            f.write(f"{int(v) & ((1 << (4 * digits)) - 1):0{digits}x}\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--scene", default="checker", choices=["bars", "ramp", "checker", "random", "photo"])
    ap.add_argument("--size", default="320x240")
    ap.add_argument("--noise", type=float, default=0.0)
    ap.add_argument("--photo")
    ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "..", "out"))
    a = ap.parse_args()
    w, h = (int(v) for v in a.size.split("x"))

    prm = m.IspParams()
    raw, orig = frames.make_raw(a.scene, h, w, prm.bl, a.noise, a.photo)
    res = m.run(raw, prm)
    out8 = m.rgb565_to_rgb8(res["rgb565"]).astype(np.uint8)

    d = os.path.join(a.out, f"{a.scene}_{w}x{h}")
    os.makedirs(d, exist_ok=True)
    rp = raw_preview(raw, prm.bl)
    Image.fromarray(rp).save(os.path.join(d, "raw.png"))
    Image.fromarray(out8).save(os.path.join(d, "isp.png"))
    panels = [rp, out8]
    if orig is not None:
        o8 = orig.astype(np.uint8)
        Image.fromarray(o8).save(os.path.join(d, "original.png"))
        panels = [o8] + panels
        print(f"PSNR ISP vs original: {psnr(out8, o8):.1f} dB")
    gap = np.full((h, 4, 3), 255, dtype=np.uint8)
    strip = np.concatenate(sum([[p, gap] for p in panels], [])[:-1], axis=1)
    Image.fromarray(strip).save(os.path.join(d, "compare.png"))

    write_hex(os.path.join(d, "raw.hex"), raw, 3)
    write_hex(os.path.join(d, "rgb565.hex"), res["rgb565"], 4)
    with open(os.path.join(d, "params.hex"), "w", newline="\n") as f:
        f.write(f"// width height bl gainR gainG gainB ccm[9] gamma_lut[1024]\n")
        for v in [w, h, prm.bl, *prm.gain, *np.asarray(prm.ccm).ravel(), *prm.gamma_lut]:
            f.write(f"{int(v) & 0xFFFF:04x}\n")
    st = res["stats"]
    with open(os.path.join(d, "stats.txt"), "w", newline="\n") as f:
        f.write(f"sumY {st['sumY']}\nsumR {st['sumR']}\nsumG {st['sumG']}\nsumB {st['sumB']}\n")
        f.write("hist " + " ".join(str(int(v)) for v in st["hist"]) + "\n")
    print(f"{d}: {w}x{h}, mean Y {st['sumY'] / (w * h):.1f} (10-bit), sat px {int((raw >= 1023).sum())}")


if __name__ == "__main__":
    main()
