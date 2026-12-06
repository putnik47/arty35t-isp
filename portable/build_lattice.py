"""Build the ISP and the CSI-2 receive path for Lattice FPGAs with open tools (no board needed).

  python3 portable/build_lattice.py            # needs OSS CAD Suite on PATH (yosys with slang, nextpnr)

Prints the synthesised cells of the core (without the pin harness) and the routed Fmax over several seeds.
LUT4 counts after placement are in the nextpnr logs (TRELLIS_COMB / OXIDE_COMB, harness included).
Everything goes to out/lattice/.
"""
import concurrent.futures as cf
import json
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
OUT = os.path.join(ROOT, "out", "lattice")
SRC = ["rtl/csi2_pkg.sv", "rtl/csi2_rx.sv", "rtl/pix_fifo.sv", "rtl/isp_demosaic.sv", "rtl/isp_color.sv",
       "rtl/isp_top.sv", "rtl/csi2_rx_isp.sv", "portable/harness.sv"]
TOPS = ["isp_top", "csi2_rx_isp"]
SEEDS = range(1, 6)
TARGET_MHZ = 100
# slang imports every unpacked array as a memory. Small ones (windows, per-channel registers, histogram)
# are turned back into flip-flops first; otherwise the output registers of the line buffers are not
# recognised and the buffers end up in LUT RAM instead of block RAM.
SMALL_ARRAYS_TO_FF = "proc; opt_expr; opt_clean; memory_collect; memory_map t:$mem_v2 r:SIZE<=64 %i; opt -full"
# family -> (nextpnr command, {speed grade: device arguments}); slowest and fastest grade
FAMILIES = {
    "ecp5": ("nextpnr-ecp5 --45k --package CABGA381 --lpf-allow-unconstrained",
             {"6": "--speed 6", "8": "--speed 8"}),
    "nexus": ("nextpnr-nexus --pdc portable/lifcl40_bg400.pdc",
              {"7": "--device LIFCL-40-7BG400C", "9": "--device LIFCL-40-9BG400C"}),
}


def synth(top, fam):
    base = f"{OUT}/{top}_{fam}"
    script = (f"read_slang --keep-hierarchy --top pnr_{top} {' '.join(SRC)}; "
              f"{SMALL_ARRAYS_TO_FF}; "
              f"setattr -mod -set keep_hierarchy 1 {top}*; "
              f"synth_{fam} -top pnr_{top} -json {base}.json; tee -q -o {base}.stat.json stat -json")
    subprocess.run(["yosys", "-m", "slang", "-q", "-l", base + ".yosys.log", "-p", script], cwd=ROOT, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    mods = json.load(open(base + ".stat.json"))["modules"]
    core = next(m for n, m in mods.items() if n.lstrip("\\").startswith(top))
    return core["num_cells_by_type"]


def pnr(top, fam, grade, seed):
    cmd, grades = FAMILIES[fam]
    base = f"{OUT}/{top}_{fam}_{grade}_s{seed}"
    subprocess.run(f"{cmd} {grades[grade]} --json {OUT}/{top}_{fam}.json --freq {TARGET_MHZ} --seed {seed} "
                   f"--timing-allow-fail --report {base}.json --log {base}.log -q",
                   shell=True, cwd=ROOT, check=True, stderr=subprocess.DEVNULL)
    return next(iter(json.load(open(base + ".json"))["fmax"].values()))["achieved"]


def main():
    os.makedirs(OUT, exist_ok=True)
    jobs = [(t, f) for t in TOPS for f in FAMILIES]
    with cf.ThreadPoolExecutor(os.cpu_count() // 2 or 1) as ex:
        cells = dict(zip(jobs, ex.map(lambda j: synth(*j), jobs)))
        runs = [(t, f, g, s) for t, f in jobs for g in FAMILIES[f][1] for s in SEEDS]
        fmax = dict(zip(runs, ex.map(lambda r: pnr(*r), runs)))
    for t, f in jobs:
        print(f"\n{t} / {f}: " + ", ".join(f"{k} {v}" for k, v in sorted(cells[t, f].items()) if not re.match(r"\$|V[HL]", k)))
        for g in FAMILIES[f][1]:
            v = sorted(fmax[t, f, g, s] for s in SEEDS)
            print(f"  speed {g}: Fmax min {v[0]:.1f}  median {v[len(v) // 2]:.1f}  max {v[-1]:.1f} MHz")


if __name__ == "__main__":
    main()
