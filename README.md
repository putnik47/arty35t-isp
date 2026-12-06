# arty35t-isp

An endoscope-style video pipeline on the Digilent **Arty A7-35T**: an image signal processor (ISP)
in SystemVerilog, verified bit for bit against a Python reference, with a MIPI CSI-2 protocol layer
in front of it. It runs on the board: a laptop webcam goes in over UART, live video comes out over Ethernet.

```
laptop webcam / photo ─► sensor model (Python) ─RAW10─► UART 12 Mbaud ─► frame buffer (BRAM) ─┐
                                                        moving test scene (pattern_gen) ──────┤
                                                                                              ▼
 Linux PC: viewer ◄─ Ethernet ◄─ UDP, one line per packet ◄─ ISP ◄─ FIFO ◄─ CSI-2 RX ◄─ CSI-2 TX
 sliders ─────────► UDP register writes ─► white balance, black level, colour matrix, gamma, exposure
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
| 3. MIPI CSI-2 protocol layer (packets, ECC, CRC, RAW10) | done |
| 4. On the board: live video over Ethernet, webcam over UART, sliders | done |
| Auto exposure loop (CPU), longer clips from DDR3 | not started |
| 5. Latency measurement, demo video | planned |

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

## On the board

`board/video_top.sv`, no CPU. The CSI-2 transmitter and receiver are both inside the FPGA: there is no
MIPI sensor and no D-PHY.

| | |
|---|---|
| Webcam → board | 160×120 RAW10 over UART at 12 Mbaud: 28.4 fps average, 55,969 frames accepted, 1 without an answer (right after programming the FPGA) |
| 320×240 frames | about 10 fps over the same link |
| Output | 320×240 RGB565, one UDP packet per line over the on-board 100 Mbit PHY |
| Resources | 1676 LUT, 1762 FF, 36.5 BRAM tiles (about 30 for the frame buffer), 11 DSP |
| Timing | 100 MHz, WNS +1.03 ns |

This build does not read the luma histogram, so Vivado removes it; the ISP table above includes it.

- **UART** (`uart.sv`): 12 Mbaud from 100 MHz is 8.33 clocks per bit, so the bit clock is a phase accumulator,
  the idea of the DDS in [dds_sin_uvm](https://github.com/putnik47/dds_sin_uvm) without the sine table.
- **Frame buffer**: three 160×120 buffers, switched only between frames, so a frame is never a mix of two.
  The output starts a frame when a new one has arrived. 160×120 is shown 2× by repeating whole RGGB quads.
  320×240 frames have a single buffer and can tear.
- **Control** (`eth_ctrl_rx.sv`): register writes take effect only after the frame's FCS has been checked.
  They are not aligned to the video frame, so one frame can show a mix of old and new settings.

```
vivado -mode batch -source board/build_video.tcl
vivado -mode batch -source board/program_fpga.tcl -tclargs out/board/video_top.bit
python host/send_uart.py --camera                  # laptop, USB to the board (or a photo / video file)
python3 host/viewer.py                             # Linux PC, Ethernet to the board (setup in the file)
```

## Portability: Lattice ECP5 and CrossLink-NX

The existing RTL modules, without a single edit, also build with open tools (Yosys with the slang front end, nextpnr)
for two Lattice families. CrossLink-NX is a family used as a MIPI bridge next to an image sensor; its hard
D-PHY is not used here, only the protocol layer. These are place-and-route results: nothing was run on a
Lattice board.

| Core | Device (speed grade) | LUT | FF | Block RAM | Multipliers | Fmax, MHz |
|---|---|---|---|---|---|---|
| ISP | Artix-7 XC7A35T (-1L), Vivado | 1589 LUT6 | 3232 | 7 × 18 Kb | 10 | 106 |
| ISP | ECP5 LFE5U-45F (6 / 8) | 4135 LUT4 | 3545 | 7 × 18 Kb | 10 | 68 / 89 |
| ISP | CrossLink-NX LIFCL-40 (7 / 9) | 3935 LUT4 | 3398 | 7 × 18 Kb | 10 | 94 / 112 |
| CSI-2 RX + FIFO + ISP | Artix-7 XC7A35T (-1L), Vivado | 1826 LUT6 | 3591 | 8 × 18 Kb | 10 | 100 |
| CSI-2 RX + FIFO + ISP | ECP5 LFE5U-45F (6 / 8) | 4760 LUT4 | 3843 | 8 × 18 Kb | 10 | 70 / 90 |
| CSI-2 RX + FIFO + ISP | CrossLink-NX LIFCL-40 (7 / 9) | 4489 LUT4 | 3696 | 8 × 18 Kb | 10 | 88 / 104 |

- **How measured.** Every core sits in the same shift-register harness (`portable/harness.sv`), which is not
  counted in the resources. The target is 100 MHz everywhere. Lattice Fmax is the median of 5 placement seeds,
  for the slowest / fastest speed grade; the Artix value is one Vivado run, 1 / (10 ns − WNS). LUT4 counts
  are taken after placement, minus the harness, and include carry chains.
- **100 MHz** is met on Artix-7 and, at the median, on the fastest CrossLink-NX grade (one core drops to 96 MHz on the worst
  seed). ECP5 does not reach it. The limits are the demosaic's edge detection plus interpolation in one
  clock (ECP5) and the histogram's read-add-write in one clock (CrossLink-NX).
- **Line buffers in LUT RAM.** The first Lattice build took about twice the LUTs: slang imports every small array
  as a memory, which hid the output registers of the block RAMs. The build script turns small arrays back into flip-flops.
- **Netlist check.** The bit-exact ISP and CSI-2 tests also pass on the netlist written by Yosys
  (`portable/check_netlist.py`; taken before mapping to LUT, RAM and DSP cells).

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
- **Whole path** `tb/test_video.py`: Python plays the Ethernet PHY and the laptop. Every UDP packet is checked
  (FCS, IPv4 checksum, headers) and the frames match the model bit for bit, for the test scene and for frames
  sent over UART at the real 12 Mbaud bit time. Damaged control packets are ignored, and frames sent back to
  back never come out mixed.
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
python tb/run_tests.py [isp|csi2|video]            # RTL tests (Linux/WSL: cocotb, Verilator)
bash tb/mutation_test.sh                           # testbench mutation check
vivado -mode batch -source synth_isp.tcl -tclargs csi2_isp_top   # resources and timing
python3 portable/build_lattice.py                  # ECP5 and CrossLink-NX (OSS CAD Suite)
vivado -mode batch -source portable/build_artix.tcl -tclargs csi2_rx_isp   # same harness, Artix-7
```
