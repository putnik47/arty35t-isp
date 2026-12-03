#!/usr/bin/env python3
"""Live viewer for the Arty ISP video stream (stage 4a), for a Linux PC wired to the board.

  sudo ip addr add 192.168.1.1/24 dev eth0 && sudo ip link set eth0 up    # once, your interface name
  pip install numpy opencv-python
  python3 viewer.py [--scale 2] [--record demo.mp4]

The board sends one broadcast UDP packet per line to port 50000 (see rtl/udp_video_tx.sv).
Sliders send register writes to the board (UDP port 50001, subnet broadcast, rtl/eth_ctrl_rx.sv):
white balance gains, black level, gamma (a new 1024-entry table), exposure of the emulated sensor,
scroll speed. Keys: s = save PNG, r = reset sliders, q / Esc = quit.
"""
import argparse
import socket
import struct
import time

import cv2
import numpy as np

VIDEO_PORT, CTRL_PORT = 50000, 50001
DEFAULTS = {"R gain x100": 205, "G gain x100": 115, "B gain x100": 172, "black level": 64,
            "gamma x100": 220, "exposure %": 100, "speed": 2}
LIMITS = {"R gain x100": 1500, "G gain x100": 1500, "B gain x100": 1500, "black level": 255,
          "gamma x100": 400, "exposure %": 400, "speed": 32}


class Board:
    def __init__(self, target):
        self.addr = (target, CTRL_PORT)
        self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)

    def write(self, pairs):
        for i in range(0, len(pairs), 300):            # 300 pairs = 1202 bytes per packet
            chunk = pairs[i:i + 300]
            self.s.sendto(b"IC" + b"".join(struct.pack("!HH", a, d & 0xFFFF) for a, d in chunk), self.addr)

    def apply(self, v):
        self.write([(0x0000, round(v["R gain x100"] * 2.56)), (0x0001, round(v["G gain x100"] * 2.56)),
                    (0x0002, round(v["B gain x100"] * 2.56)), (0x0003, v["black level"]),
                    (0x0020, round(v["exposure %"] * 2.56)), (0x0021, v["speed"])])

    def gamma(self, g):
        lut = np.round(255 * (np.arange(1024) / 1023) ** (1 / max(g, 0.1))).astype(int)
        self.write([(0x1000 + i, int(x)) for i, x in enumerate(lut)])


def rgb565_to_bgr(p):
    r = ((p >> 11) & 0x1F).astype(np.uint8)
    g = ((p >> 5) & 0x3F).astype(np.uint8)
    b = (p & 0x1F).astype(np.uint8)
    return np.dstack([(b << 3) | (b >> 2), (g << 2) | (g >> 4), (r << 3) | (r >> 2)])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", default="192.168.1.255", help="where control packets go (subnet broadcast)")
    ap.add_argument("--scale", type=int, default=2)
    ap.add_argument("--record", help="write the shown video to this .mp4 file")
    a = ap.parse_args()

    rx = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    rx.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    rx.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)
    rx.bind(("", VIDEO_PORT))
    rx.setblocking(False)
    got = rx.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)
    if got < (2 << 20):
        print(f"receive buffer is only {got // 1024} KB; for fewer lost lines: "
              f"sudo sysctl -w net.core.rmem_max=8388608")
    board = Board(a.target)

    win = "Arty ISP (s: save, r: reset, q: quit)"
    cv2.namedWindow(win, cv2.WINDOW_AUTOSIZE)
    state = dict(DEFAULTS)
    dirty = {"regs": False, "gamma": False}

    def on(name):
        def cb(v):
            state[name] = v
            dirty["gamma" if name == "gamma x100" else "regs"] = True
        return cb
    for k, v in DEFAULTS.items():
        cv2.createTrackbar(k, win, v, LIMITS[k], on(k))

    # About 7200 packets/s arrive (one per line, 30 fps): per packet only recv_into and one row copy;
    # colour conversion, drawing and the GUI event loop run once per frame.
    buf = bytearray(2048)
    view_buf = memoryview(buf)
    raw = None                                   # RGB565 frame being assembled
    ready = None                                 # last complete frame (BGR), to be shown
    cur_frame, lines_seen = None, 0
    lost_total, lost_sec, shown, t0, fps, lost_rate = 0, 0, 0, time.time(), 0.0, 0
    writer, last_sent, last_shown = None, 0.0, 0.0

    def finish(h):
        nonlocal ready, lost_total, lost_sec
        missing = h - lines_seen
        lost_total += missing
        lost_sec += missing
        ready = rgb565_to_bgr(raw)

    while True:
        for _ in range(4000):                    # drain the socket, but keep the GUI responsive
            try:
                n = rx.recv_into(buf)
            except BlockingIOError:
                break
            if n < 12 or buf[0:2] != b"IS":
                continue
            frame, line, w, h = struct.unpack_from("!HHHH", buf, 4)
            if raw is None or raw.shape != (h, w):
                raw = np.zeros((h, w), np.uint16)
            if frame != cur_frame:
                if cur_frame is not None and lines_seen:
                    finish(h)
                cur_frame, lines_seen = frame, 0
            if line < h and n >= 12 + 2 * w:
                raw[line] = np.frombuffer(view_buf[12:12 + 2 * w], dtype="<u2")
                lines_seen += 1
                if line == h - 1:                # last line: show it now, do not wait for the next frame
                    finish(h)
                    lines_seen = 0

        now = time.time()
        if ready is not None:
            shown += 1
            view = cv2.resize(ready, None, fx=a.scale, fy=a.scale, interpolation=cv2.INTER_NEAREST)
            cv2.putText(view, f"frame {cur_frame}  {fps:4.1f} fps  lost lines/s {lost_rate}", (6, 18),
                        cv2.FONT_HERSHEY_SIMPLEX, 0.5, (255, 255, 255), 1, cv2.LINE_AA)
            cv2.imshow(win, view)
            if a.record:
                if writer is None:
                    writer = cv2.VideoWriter(a.record, cv2.VideoWriter_fourcc(*"mp4v"), 30,
                                             (view.shape[1], view.shape[0]))
                writer.write(view)
            ready, last_shown = None, now
        if now - t0 >= 1.0:
            fps, lost_rate = shown / (now - t0), lost_sec
            shown, lost_sec, t0 = 0, 0, now
        if now - last_sent > 0.1 and (dirty["regs"] or dirty["gamma"]):
            if dirty["regs"]:
                board.apply(state)
            if dirty["gamma"]:
                board.gamma(state["gamma x100"] / 100)
            dirty = {"regs": False, "gamma": False}
            last_sent = now
        k = cv2.waitKey(1) & 0xFF
        if k in (ord("q"), 27):
            break
        if k == ord("s") and raw is not None:
            name = f"frame_{cur_frame}.png"
            cv2.imwrite(name, rgb565_to_bgr(raw))
            print("saved", name)
        if k == ord("r"):
            for nm, v in DEFAULTS.items():
                cv2.setTrackbarPos(nm, win, v)
    if writer:
        writer.release()
    cv2.destroyAllWindows()


if __name__ == "__main__":
    main()
