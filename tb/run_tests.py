"""Build isp_top with Verilator and run the cocotb tests (WSL / Linux):

  python tb/run_tests.py            # all tests
  python tb/run_tests.py --waves    # also dump an FST trace
"""
import os
import sys

from cocotb_tools.runner import get_runner

HERE = os.path.dirname(os.path.abspath(__file__))
RTL = os.path.join(HERE, "..", "rtl")


def main():
    waves = "--waves" in sys.argv
    runner = get_runner("verilator")
    runner.build(
        sources=[os.path.join(RTL, f) for f in ("isp_demosaic.sv", "isp_color.sv", "isp_top.sv")],
        hdl_toplevel="isp_top",
        build_args=["-Wall", "-Wno-DECLFILENAME", "-Wno-UNUSEDSIGNAL", "--x-assign", "unique",
                    "--x-initial", "unique"] + (["--trace-fst"] if waves else []),
        build_dir=os.path.join(HERE, "sim_build"),
        waves=waves,
        always=True,
    )
    runner.test(hdl_toplevel="isp_top", test_module="test_isp", test_dir=HERE, waves=waves,
                extra_env={"PYTHONPATH": HERE})


if __name__ == "__main__":
    main()
