# arty35t-isp

An endoscope-style video pipeline on the Digilent **Arty A7-35T**: an image signal processor (ISP)
in SystemVerilog, verified bit for bit against a Python reference, with a MIPI CSI-2 protocol layer
in front of it, and network streaming to a PC as the next stage.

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
| 3. MIPI CSI-2 protocol layer (packets, ECC, CRC, RAW10) | done (simulation) |
| 4. On the board: DDR3 → ISP → UDP → live video on the PC | next |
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

| Block | LUT | FF | BRAM tiles | DSP |
|---|---|---|---|---|
| ISP | 1589 | 3202 | 3.5 | 10 |
| CSI-2 RX | 190 | 262 | — | — |
| CSI-2 TX (sensor emulator) | 230 | 141 | — | — |
| pixel FIFO (1024) | 40 | 35 | 0.5 | — |

WNS at 100 MHz: ISP alone +0.98 ns; whole path CSI-2 TX → RX → FIFO → ISP +1.20 ns. The first
implementation of the whole path failed (−1.35 ns): the FIFO's BRAM output fed the white-balance
multiplier directly, which never showed up while the ISP was implemented alone. The ISP write path
now has two register stages.

## MIPI CSI-2 protocol layer

The boundary is the byte stream after the D-PHY lane merger, one packet per HS burst (`tlast` = end
of burst) — what a D-PHY receiver hands over. The Arty has no MIPI connector, so the physical layer
(HS/LP signalling, lane deskew) is out of scope; a sensor emulator produces the byte stream instead.

| Module | What |
|---|---|
| `csi2_rx.sv` | 1 byte per clock, no back-pressure (CSI-2 has no flow control). Header ECC: single-bit errors corrected, multi-bit detected (packet dropped). FS/FE with frame number; RAW10 long packets unpacked 5 bytes → 4 pixels; CRC-16 per line (flag + counter); other data types / virtual channels skipped; truncated bursts recovered at the next packet |
| `csi2_tx.sv` | sensor emulator: pixels → FS, RAW10 lines (header + ECC, payload, CRC), FE, programmable line gap and vertical blanking |
| `pix_fifo.sv` | between the receiver and the ISP; when the ISP falls behind, pixels are dropped and a sticky overflow flag is raised instead of silently corrupting the frame |
| `csi2_isp_top.sv` | TX → RX → FIFO → ISP, with a byte-injection port for corrupted-packet tests |

Reference `model/csi2.py`: header ECC (per-bit syndromes checked against the table in the MIPI
specification), CRC-16 (both payload examples from the specification), RAW10 packing and an
event-exact reference receiver.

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
- **CSI-2 tests** `tb/test_csi2.py`: the emulator's bytes equal the model's packets byte for byte; a stream
  with random header single/double-bit errors, payload and CRC errors, truncated bursts, garbage, another
  virtual channel and another data type — every emitted pixel, `sof`/`eol`, line CRC flag and counter
  matches the reference receiver; three frames end to end (TX → RX → FIFO → ISP) bit-exact; a stalled
  consumer raises the FIFO overflow flag.
- **Mutation check** `tb/mutation_test.sh` — injects 16 known bugs one at a time and confirms each makes the
  tests fail: ISP (rounding, border mirroring, CCM clamp, a BRAM read that ignores a stall, two read/write
  races on the line buffers, histogram counting) and CSI-2 (a wrong ECC tap, non-reflected CRC, ECC that
  detects but does not correct, an error in the ECC byte treated as fatal, RAW10 bit order, end-of-line
  flag, virtual-channel filter, truncation, FIFO overflow). The stall and race bugs are only caught by
  the back-pressure tests; three CSI-2 mutations first slipped through and led to new test cases
  (word count not a multiple of 5, a cut in the middle of the payload, the mutation script itself).

```
python -m pytest model -q                          # model self-checks (Windows or Linux)
python model/run_model.py --scene checker          # images + RTL vectors in out/
python tb/run_tests.py [isp|csi2]                  # RTL tests (Linux/WSL: cocotb, Verilator)
bash tb/mutation_test.sh                           # testbench mutation check
vivado -mode batch -source synth_isp.tcl -tclargs csi2_isp_top   # resources and timing
```
