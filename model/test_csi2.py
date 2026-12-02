"""Checks of the CSI-2 reference (python -m pytest model -q)."""
import numpy as np

import csi2


def test_crc_spec_vectors():
    """The two payload examples with their CRCs from the CSI-2 specification."""
    a = [0xFF, 0x00, 0x00, 0x02, 0xB9, 0xDC, 0xF3, 0x72, 0xBB, 0xD4, 0xB8, 0x5A,
         0xC8, 0x75, 0xC2, 0x7C, 0x81, 0xF8, 0x05, 0xDF, 0xFF, 0x00, 0x00, 0x01]
    b = [0xFF, 0x00, 0x00, 0x00, 0x1E, 0xF0, 0x1E, 0xC7, 0x4F, 0x82, 0x78, 0xC5,
         0x82, 0xE0, 0x8C, 0x70, 0xD2, 0x3C, 0x78, 0xE9, 0xFF, 0x00, 0x00, 0x01]
    assert csi2.crc16(a) == 0x00F0
    assert csi2.crc16(b) == 0xE569


def test_ecc_spec_syndromes():
    """Per-bit syndromes of the header ECC as tabulated in the MIPI spec (DSI 1.0 Table 21;
    CSI-2 uses the same header ECC), plus the worked header 0x37 0xF0 0x01 -> ECC 0x3F."""
    spec = [0x07, 0x0B, 0x0D, 0x0E, 0x13, 0x15, 0x16, 0x19, 0x1A, 0x1C, 0x23, 0x25,
            0x26, 0x29, 0x2A, 0x2C, 0x31, 0x32, 0x34, 0x38, 0x1F, 0x2F, 0x37, 0x3B]
    assert [csi2.ecc(1 << i) for i in range(24)] == spec
    assert csi2.ecc(0x01F037) == 0x3F


def test_ecc_code_properties():
    """Every data-bit column is distinct, odd weight >= 3 (so single errors are corrected and
    double errors give an even, never-correctable syndrome): a typo in the taps would break this."""
    cols = [csi2.ecc(1 << i) for i in range(24)]
    assert len(set(cols)) == 24
    assert all(bin(c).count("1") % 2 == 1 and bin(c).count("1") >= 3 for c in cols)


def test_ecc_single_and_double_errors():
    rng = np.random.default_rng(5)
    for _ in range(200):
        d = int(rng.integers(0, 1 << 24))
        e = csi2.ecc(d)
        assert csi2.ecc_check(d, e) == ("ok", d)
        for i in range(24):
            assert csi2.ecc_check(d ^ (1 << i), e) == ("corrected", d)
        for i in range(6):
            assert csi2.ecc_check(d, e ^ (1 << i)) == ("corrected", d)
        i, j = rng.choice(30, 2, replace=False)
        dd, ee = d, e
        for k in (i, j):
            if k < 24:
                dd ^= 1 << int(k)
            else:
                ee ^= 1 << int(k - 24)
        assert csi2.ecc_check(dd, ee)[0] == "error"


def test_raw10_roundtrip_and_layout():
    assert csi2.pack_raw10([0x3FF, 0x000, 0x155, 0x2AA]) == [0xFF, 0x00, 0x55, 0xAA, 0b10_01_00_11]
    row = np.random.default_rng(1).integers(0, 1024, 64)
    assert csi2.unpack_raw10(csi2.pack_raw10(row)) == row.tolist()


def test_frame_roundtrip():
    raw = np.random.default_rng(2).integers(0, 1024, (6, 16))
    res = csi2.receive(csi2.frame_packets(raw, frame_no=7, line_sync=True))
    assert res["frames"] == [raw.tolist()]
    assert res["short"][0] == (csi2.DT_FS, 7) and res["short"][-1] == (csi2.DT_FE, 7)
    assert res["crc_error"] == res["ecc_error"] == res["ecc_corrected"] == 0
    assert [p[0] for p in res["pixels"]] == raw.ravel().tolist()
    assert sum(p[1] for p in res["pixels"]) == 1 and sum(p[2] for p in res["pixels"]) == 6


def test_receive_errors():
    raw = np.random.default_rng(3).integers(0, 1024, (4, 8))
    pk = csi2.frame_packets(raw)
    pk[1] = list(pk[1]); pk[1][1] ^= 0x04                  # header single-bit error: corrected
    pk[2] = list(pk[2]); pk[2][0] ^= 0x03                  # header double-bit error: dropped
    pk[3] = list(pk[3]); pk[3][9] ^= 0x80                  # payload bit flip: CRC error, pixels delivered
    pk[4] = pk[4][:9]                                      # truncated after one 5-byte group
    res = csi2.receive(pk)
    assert (res["ecc_corrected"], res["ecc_error"], res["crc_error"]) == (1, 1, 2)
    assert res["line_crc"] == [True, False]
    assert len(res["pixels"]) == 8 + 8 + 4
