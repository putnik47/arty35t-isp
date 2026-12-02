"""MIPI CSI-2 protocol layer reference (D-PHY, CSI-2 v1.x packet format).

The boundary is the byte stream after the D-PHY lane merger: one packet per HS burst.
  short packet: DI, data[7:0], data[15:8], ECC                (DT 0x00-0x0F)
  long packet:  DI, WC[7:0], WC[15:8], ECC, payload[WC], CRC[7:0], CRC[15:8]
  DI = {VC[1:0], DT[5:0]}
"""
import numpy as np

DT_FS, DT_FE, DT_LS, DT_LE = 0x00, 0x01, 0x02, 0x03
DT_RAW10 = 0x2B

# ECC parity equations (CSI-2 spec, 24 header bits D[23:0] -> P[5:0], P7 = P6 = 0).
# D[7:0] = DI, D[23:8] = WC (or the short-packet data field), LSB first.
ECC_TAPS = [
    [0, 1, 2, 4, 5, 7, 10, 11, 13, 16, 20, 21, 22, 23],   # P0
    [0, 1, 3, 4, 6, 8, 10, 12, 14, 17, 20, 21, 22, 23],   # P1
    [0, 2, 3, 5, 6, 9, 11, 12, 15, 18, 20, 21, 22],       # P2
    [1, 2, 3, 7, 8, 9, 13, 14, 15, 19, 20, 21, 23],       # P3
    [4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 22, 23],       # P4
    [10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 21, 22, 23], # P5
]


def ecc(d24: int) -> int:
    p = 0
    for i, taps in enumerate(ECC_TAPS):
        bit = 0
        for t in taps:
            bit ^= (d24 >> t) & 1
        p |= bit << i
    return p


def ecc_syndrome_table() -> dict:
    """syndrome -> data bit index for every correctable single-bit error in D[23:0]."""
    return {ecc(1 << i): i for i in range(24)}


def ecc_check(d24: int, rx_ecc: int):
    """Returns (status, corrected d24): status 'ok', 'corrected' or 'error' (uncorrectable)."""
    syn = ecc(d24) ^ (rx_ecc & 0x3F)
    if syn == 0:
        return "ok", d24
    tab = ecc_syndrome_table()
    if syn in tab:
        return "corrected", d24 ^ (1 << tab[syn])
    if bin(syn).count("1") == 1:                 # the error is in the ECC byte itself
        return "corrected", d24
    return "error", d24


def crc16(data) -> int:
    """CSI-2 payload CRC: polynomial x^16 + x^12 + x^5 + 1, seed 0xFFFF, bits processed LSB first."""
    crc = 0xFFFF
    for b in data:
        crc ^= int(b)
        for _ in range(8):
            crc = (crc >> 1) ^ 0x8408 if crc & 1 else crc >> 1
    return crc


def header(dt: int, vc: int, d16: int) -> list:
    di = ((vc & 3) << 6) | (dt & 0x3F)
    d24 = di | ((d16 & 0xFFFF) << 8)
    return [di, d16 & 0xFF, (d16 >> 8) & 0xFF, ecc(d24)]


def short_packet(dt, vc=0, data=0):
    return header(dt, vc, data)


def long_packet(dt, payload, vc=0):
    payload = [int(b) for b in payload]
    c = crc16(payload)
    return header(dt, vc, len(payload)) + payload + [c & 0xFF, c >> 8]


def pack_raw10(row) -> list:
    """4 pixels -> 5 bytes: P0[9:2] P1[9:2] P2[9:2] P3[9:2] {P3[1:0] P2[1:0] P1[1:0] P0[1:0]}."""
    row = [int(p) for p in row]
    assert len(row) % 4 == 0
    out = []
    for i in range(0, len(row), 4):
        p = row[i:i + 4]
        out += [v >> 2 for v in p]
        out.append(sum((v & 3) << (2 * k) for k, v in enumerate(p)))
    return out


def unpack_raw10(data) -> list:
    data = [int(b) for b in data]
    px = []
    for i in range(0, len(data) - len(data) % 5, 5):
        lsb = data[i + 4]
        px += [(data[i + k] << 2) | ((lsb >> (2 * k)) & 3) for k in range(4)]
    return px


def frame_packets(raw, frame_no=1, vc=0, line_sync=False) -> list:
    """A RAW10 frame as a list of packets (each a list of bytes): FS, [LS], line, [LE], ..., FE."""
    pk = [short_packet(DT_FS, vc, frame_no)]
    for y, row in enumerate(np.asarray(raw)):
        if line_sync:
            pk.append(short_packet(DT_LS, vc, y + 1))
        pk.append(long_packet(DT_RAW10, pack_raw10(row), vc))
        if line_sync:
            pk.append(short_packet(DT_LE, vc, y + 1))
    pk.append(short_packet(DT_FE, vc, frame_no))
    return pk


def receive(packets, vc=0) -> dict:
    """Reference receiver, cycle-free but event-exact with rtl/csi2_rx.sv.

    pixels: every emitted pixel as (value, sof, eol). Pixels leave as soon as a 5-byte group is
    complete, so a truncated packet still delivers its complete groups (without eol).
    line_crc: one entry per RAW10 line whose CRC bytes arrived (True = CRC ok).
    frames: per Frame Start, the list of complete lines (pixel lists) until the next FS.
    """
    res = {"pixels": [], "line_crc": [], "frames": [], "short": [],
           "ecc_corrected": 0, "ecc_error": 0, "crc_error": 0, "fe": 0}
    want_sof = False
    for pkt in packets:
        pkt = [int(b) for b in pkt]
        if len(pkt) < 4:
            res["ecc_error"] += 1                # burst shorter than a header
            continue
        st, d24 = ecc_check(pkt[0] | (pkt[1] << 8) | (pkt[2] << 16), pkt[3])
        if st == "error":
            res["ecc_error"] += 1
            continue
        if st == "corrected":
            res["ecc_corrected"] += 1
        di, d16 = d24 & 0xFF, d24 >> 8
        dt = di & 0x3F
        if di >> 6 != vc:
            continue
        if dt < 0x10:
            res["short"].append((dt, d16))
            if dt == DT_FS:
                want_sof = True
                res["frames"].append([])
            elif dt == DT_FE:
                res["fe"] += 1
            continue
        wc = d16
        payload = pkt[4:4 + wc]
        complete = len(pkt) >= 4 + wc + 2
        if dt == DT_RAW10:
            line = []
            for g in range(len(payload) // 5):
                px = unpack_raw10(payload[5 * g:5 * g + 5])
                last_group = wc - 5 * (g + 1) < 5
                for k, v in enumerate(px):
                    res["pixels"].append((v, int(want_sof and k == 0), int(last_group and k == 3)))
                    want_sof = want_sof and k != 0
                line += px
        if not complete:
            res["crc_error"] += 1
            continue
        ok = crc16(payload) == (pkt[4 + wc] | (pkt[5 + wc] << 8))
        if not ok:
            res["crc_error"] += 1
        if dt == DT_RAW10:
            res["line_crc"].append(ok)
            if res["frames"]:
                res["frames"][-1].append(line)
    return res
