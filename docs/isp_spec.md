# ISP fixed-point specification

This is the contract between the Python reference (`model/isp_model.py`) and the RTL (`rtl/`).
Every stage is defined in integers, so the RTL output must match the model **bit for bit**.
Python `>>` on a negative number floors, the same as SystemVerilog `>>>` on a signed value.

Input: RAW10 Bayer frame, **RGGB** pattern (row 0: R G R G…, row 1: G B G B…), W × H, W and H even.

## 1. Black level (BLC)

```
r = raw > BL ? raw - BL : 0              BL: 10-bit register, default 64
```

## 2. White balance (raw domain, before debayer)

The gain depends on the pixel's Bayer colour. Gains are unsigned Q4.8 (12 bit, 0 … 15.996).

```
v = min((r * gain[c] + 128) >> 8, 1023)  gain[c]: 12-bit, c = R / G / B by Bayer position
```

The gains also restore full scale after BLC: white at `1023 - BL` maps back to 1023.

## 3. Demosaic (bilinear, 3×3)

The neighbourhood indices are mirrored at the frame border **without repeating the edge**
(`-1 → 1`, `W → W-2`; numpy `mode="reflect"`, OpenCV `BORDER_REFLECT_101`).
That keeps the Bayer phase, so a missing neighbour is always replaced by one of the same colour.

```
avg2(a,b)     = (a + b + 1) >> 1
avg4(a,b,c,d) = (a + b + c + d + 2) >> 2
```

| Site | R | G | B |
|---|---|---|---|
| R (even row, even col) | C | avg4(N,S,W,E) | avg4(NW,NE,SW,SE) |
| G on R row (even, odd) | avg2(W,E) | C | avg2(N,S) |
| G on B row (odd, even) | avg2(N,S) | C | avg2(W,E) |
| B (odd row, odd col) | avg4(NW,NE,SW,SE) | avg4(N,S,W,E) | C |

Output: three 10-bit values per pixel.

## 4. Colour correction matrix (CCM)

Coefficients are signed Q5.10 (16 bit, −32 … +31.999). Default rows sum to 1024 (1.0), so grey stays grey.

```
acc_i = Σ_j ccm[i][j] * in_j             (in_j 10-bit unsigned; acc fits in 28 bit signed)
out_i = clamp((acc_i + 512) >> 10, 0, 1023)
```

## 5. Statistics (for auto exposure, on the linear CCM output)

```
Y        = (R + 2G + B + 2) >> 2         10 bit
hist[Y >> 4] += 1                        64 bins, 32-bit counters
sumY, sumR, sumG, sumB                   32-bit sums over the whole frame
```

The CPU reads them after the end of the frame: mean brightness for AE, channel sums for a grey-world AWB.

## 6. Gamma

A 1024-entry × 8-bit look-up table, loaded by the CPU. Default: `lut[i] = round(255 · (i/1023)^(1/2.2))`.

```
R8 = lut[R], G8 = lut[G], B8 = lut[B]
```

## 7. Output pixel

RGB565: `{R8[7:3], G8[7:2], B8[7:3]}` — 2 bytes per pixel for the frame buffer and the network stream.

## Register defaults

| Register | Default |
|---|---|
| BL | 64 |
| gain R / G / B | 525 / 294 / 440 (2.05 / 1.15 / 1.72): undo the simulated sensor in `model/frames.py` |
| CCM | `[[1.60,-0.45,-0.15],[-0.30,1.50,-0.20],[-0.05,-0.50,1.55]]` × 1024, row sums exactly 1024 |
| gamma | 1/2.2 |
