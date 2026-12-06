"""Run the bit-exact cocotb tests on the netlist written by Yosys instead of the RTL.

  python portable/check_netlist.py             # cocotb, Verilator and yosys (with slang) on PATH

The netlist is taken after import, memory inference and word-level optimisation, before mapping to
LUTs, block RAM and DSP cells.
"""
import os
import subprocess
import sys

from cocotb_tools.runner import get_runner

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..")
TB = os.path.join(ROOT, "tb")
sys.path[:0] = [TB, HERE]
from build_lattice import SMALL_ARRAYS_TO_FF  # noqa: E402
from run_tests import SUITES  # noqa: E402

for name in ("isp", "csi2"):
    top, srcs, module = SUITES[name]
    build = os.path.join(ROOT, "out", "netlist", name)
    os.makedirs(build, exist_ok=True)
    netlist = os.path.join(build, "netlist.v")
    script = (f"read_slang --top {top} {' '.join('rtl/' + f for f in srcs)}; {SMALL_ARRAYS_TO_FF}; "
              f"synth -top {top} -flatten -noalumacc -run begin:fine; opt_clean; delete t:$scopeinfo; "
              f"write_verilog -noattr {netlist}")
    subprocess.run(["yosys", "-m", "slang", "-q", "-p", script], cwd=ROOT, check=True)
    runner = get_runner("verilator")
    runner.build(sources=[netlist], hdl_toplevel=top, build_dir=build, always=True,
                 build_args=["-Wno-fatal", "-Wno-lint", "-Wno-style"])
    runner.test(hdl_toplevel=top, test_module=module, test_dir=TB, extra_env={"PYTHONPATH": TB},
                results_xml=os.path.join(build, "results.xml"))
