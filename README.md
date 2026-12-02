# arty35t-isp

An endoscope-style video pipeline on the Digilent **Arty A7-35T**: an image signal processor (ISP)
in SystemVerilog, verified bit for bit against a Python reference, with a MIPI CSI-2 protocol layer
and network streaming to a PC as the next stages.

```
[sensor emulator]─RAW10─►[CSI-2 RX]─pixels─►[ISP]─RGB565─►[frame writer]─►DDR3─►[UDP streamer]─►Ethernet─►PC
 frame from DDR3           ECC, CRC,          BLC, WB, demosaic,                                      live window
 or generator              RAW10 unpack       CCM, statistics, gamma                                  + check vs model
 CPU (VexRiscv, C): registers, white balance, colour matrix, gamma table, auto exposure loop
```

![original scene | RAW mosaic from the simulated sensor | ISP output from the RTL simulation](docs/img/checker_pipeline.png)

*Left: the scene. Middle: what the simulated sensor delivers — an RGGB Bayer mosaic with black level,
channel sensitivity and noise. Right: the output of the RTL (Verilator simulation), identical bit for bit
to the Python model.*

## Status

| Stage | State |
|---|---|
| 1. Python reference model and test frames | done |
| 2. RTL ISP, cocotb + Verilator, bit-exact | done |
| 3. MIPI CSI-2 protocol layer (packets, ECC, CRC, RAW10) | next |
| 4. On the board: DDR3 → ISP → UDP → live video on the PC | planned |
| 5. Measurements, video | planned |

## ISP

1 pixel per clock, AXI-Stream in and out (`tuser` = start of frame, `tlast` = end of line), back-pressure
on both sides. The fixed-point contract is in [`docs/isp_spec.md`](docs/isp_spec.md).

| Stage | What | Hardware |
|---|---|---|
| Black level | `max(raw - BL, 0)` | — |
| White balance | per-Bayer-colour gain, Q4.8, in the raw domain | 1 DSP |
| Demosaic | bilinear 3×3, RGGB, mirrored borders | 4 line buffers (BRAM) |
| Colour matrix | 3×3, signed Q5.10, round + clamp | 9 DSP |
| Statistics | 64-bin luma histogram, sums of Y/R/G/B per frame (for AE / grey-world AWB) | registers |
| Gamma | 1024-entry LUT loaded by the CPU | 3 × ½ BRAM |
| Output | RGB565 | — |

**Line buffers.** Rows go round-robin into 4 buffers. The write side stores BLC+WB pixels as they arrive;
the read side is a raster scanner that issues a read only once the writer has committed every pixel its
3×3 window needs, so input gaps and output stalls are absorbed without a frame buffer. The cost is one
extra clock per line (the last pixel's right neighbour is mirrored) and one line of flush at the end of
the frame: **1.0074 clocks per pixel** for 320×240, latency ≈ one line.

**Resources** (out-of-context implementation, xc7a35ticsg324-1L, 100 MHz, `synth_isp.tcl`):

| LUT | FF | BRAM tiles | DSP | WNS at 100 MHz |
|---|---|---|---|---|
| 1578 (7.6 %) | 3165 (7.6 %) | 3.5 (7 %) | 10 (11 %) | +0.857 ns |

## Verification

- **Reference model** `model/isp_model.py` — integer numpy, one function per stage. It is itself checked
  against a second, deliberately naive per-pixel implementation (`model/test_model.py`, pytest), including
  random registers, so an indexing bug cannot hide in both.
- **Test frames** `model/frames.py` — colour bars, ramps, a ColorChecker with lens vignetting, random RAW, or
  any photo. A sensor model runs the ISP backwards (gamma → inverse CCM → channel sensitivity → black
  level → Bayer mosaic → noise), so the output can also be compared with the original scene: the
  ColorChecker patches come back within a few codes of 255, neutral patches stay neutral.
- **RTL tests** `tb/test_isp.py` (cocotb 2.1 + Verilator 5.040): every pixel, `tuser`/`tlast` and all
  statistics compared with the model; random input gaps (`tvalid` low) and random output back-pressure
  (`tready` low); random registers; frames from 2×2 to 320×240, back to back.
- **Mutation check** `tb/mutation_test.sh` — injects six known bugs (rounding, border mirroring, CCM clamp,
  a BRAM read that ignores a stall, a read/write race on the line buffers, histogram counting) and
  confirms every one makes the tests fail. Two of them (stall and race) are only caught by the
  back-pressure tests, not by the full-rate run.

```
python -m pytest model -q                          # model self-checks (Windows or Linux)
python model/run_model.py --scene checker          # images + RTL vectors in out/
python tb/run_tests.py                             # RTL tests (Linux/WSL: cocotb, Verilator)
bash tb/mutation_test.sh                           # testbench mutation check
vivado -mode batch -source synth_isp.tcl           # resources and timing
```
