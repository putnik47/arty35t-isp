#!/usr/bin/env python3
"""Send pictures, a video or the webcam from the laptop to the Arty over UART (12 Mbaud).

The board turns each frame into a CSI-2 stream, runs it through the ISP and sends it over
Ethernet to the viewer (viewer.py on the other PC). Each frame goes through the sensor model
first (model/frames.py: inverse CCM, channel sensitivity, black level, Bayer mosaic, noise), so
the board receives what a real sensor would deliver.

  pip install numpy pillow pyserial opencv-python
  python host/send_uart.py photo.jpg                 # one picture (stays on screen)
  python host/send_uart.py pictures/ --interval 3    # slideshow
  python host/send_uart.py clip.mp4                  # video, as fast as the UART allows (~10 fps)
  python host/send_uart.py --camera                  # the laptop's webcam
Options: --port COM4 --baud 12000000 --noise 2 --loop
Capture and the sensor model run in a second thread, so the next frame is ready while the current
one is on the wire.
"""
import argparse
import glob
import os
import queue
import struct
import sys
import threading
import time

import numpy as np
import serial
from PIL import Image

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
import frames  # noqa: E402

W, H, BAUD = 320, 240, 12_000_000


def fit(rgb):
    """Centre-crop to 4:3 and resize to 320x240 (numpy RGB uint8)."""
    im = Image.fromarray(rgb)
    w, h = im.size
    if w * 3 > h * 4:
        nw = h * 4 // 3
        im = im.crop(((w - nw) // 2, 0, (w - nw) // 2 + nw, h))
    else:
        nh = w * 3 // 4
        im = im.crop((0, (h - nh) // 2, w, (h - nh) // 2 + nh))
    return np.asarray(im.resize((W, H), Image.LANCZOS).convert("RGB"))


def pack_raw10(raw):
    """(H, W) RAW10 -> bytes, 4 pixels -> 5 bytes as in CSI-2 (vectorised csi2.pack_raw10)."""
    p = raw.reshape(-1, 4).astype(np.uint16)
    out = np.empty((p.shape[0], 5), np.uint8)
    out[:, :4] = (p >> 2).astype(np.uint8)
    out[:, 4] = ((p[:, 0] & 3) | ((p[:, 1] & 3) << 2) | ((p[:, 2] & 3) << 4) | ((p[:, 3] & 3) << 6)).astype(np.uint8)
    return out.tobytes()


def sources(a):
    if a.camera or a.inputs and a.inputs[0].lower().endswith((".mp4", ".avi", ".mov", ".mkv", ".webm")):
        import cv2
        cap = cv2.VideoCapture(0 if a.camera else a.inputs[0])
        if not cap.isOpened():
            sys.exit("cannot open the camera / video")
        while True:
            ok, bgr = cap.read()
            if not ok:
                if a.loop and not a.camera:
                    cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
                    continue
                return
            yield bgr[:, :, ::-1].copy(), 0.0
    files = []
    for p in a.inputs:
        files += sorted(glob.glob(os.path.join(p, "*"))) if os.path.isdir(p) else [p]
    files = [f for f in files if f.lower().endswith((".jpg", ".jpeg", ".png", ".bmp", ".webp", ".tif", ".tiff"))]
    if not files:
        sys.exit("no pictures given")
    while True:
        for f in files:
            yield np.asarray(Image.open(f).convert("RGB")), a.interval
        if not a.loop:
            return


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("inputs", nargs="*")
    ap.add_argument("--camera", action="store_true")
    ap.add_argument("--port", default="COM4")
    ap.add_argument("--baud", type=int, default=BAUD)
    ap.add_argument("--noise", type=float, default=2.0)
    ap.add_argument("--interval", type=float, default=3.0, help="seconds per picture in a slideshow")
    ap.add_argument("--loop", action="store_true")
    a = ap.parse_args()

    ser = serial.Serial(a.port, a.baud, timeout=2)
    ser.reset_input_buffer()

    q = queue.Queue(maxsize=2)

    def producer():
        for k, (rgb, hold) in enumerate(sources(a)):
            raw = frames.sensor(fit(rgb), 64, a.noise, seed=k)
            data = pack_raw10(raw)
            q.put((b"RAWF" + data + struct.pack("<H", sum(data) & 0xFFFF), hold))
        q.put(None)
    threading.Thread(target=producer, daemon=True).start()

    n_ok = n_bad = 0
    t0 = time.time()
    while (item := q.get()) is not None:
        frame, hold = item
        ser.write(frame)
        ans = ser.read(1)
        if ans == b"K":
            n_ok += 1
        else:
            n_bad += 1
            print(f"\nframe {n_ok + n_bad}: board answered {ans!r}")
        dt = time.time() - t0
        print(f"\rframes sent {n_ok} ok, {n_bad} bad, {n_ok / max(dt, 1e-6):4.1f} fps", end="", flush=True)
        if hold:
            time.sleep(hold)
    print()


if __name__ == "__main__":
    main()
