"""Build with Verilator and run the cocotb tests (WSL / Linux):

  python tb/run_tests.py              # all suites
  python tb/run_tests.py isp          # one suite: isp | csi2 | video
  python tb/run_tests.py --waves      # also dump an FST trace
"""
import os
import sys

from cocotb_tools.runner import get_runner

HERE = os.path.dirname(os.path.abspath(__file__))
RTL = os.path.join(HERE, "..", "rtl")
ISP = ["isp_demosaic.sv", "isp_color.sv", "isp_top.sv"]
SUITES = {
    "isp":  ("isp_top", ISP, "test_isp"),
    "csi2": ("csi2_isp_top", ["csi2_pkg.sv", "csi2_rx.sv", "csi2_tx.sv", "pix_fifo.sv"] + ISP + ["csi2_isp_top.sv"],
             "test_csi2"),
    "video": ("video_core", ["csi2_pkg.sv", "csi2_rx.sv", "csi2_tx.sv", "pix_fifo.sv"] + ISP +
              ["csi2_isp_top.sv", "pattern_gen.sv", "async_fifo.sv", "udp_video_tx.sv", "eth_ctrl_rx.sv",
               "uart.sv", "frame_loader.sv", "video_core.sv"], "test_video"),
}


def main():
    waves = "--waves" in sys.argv
    names = [a for a in sys.argv[1:] if not a.startswith("--")] or list(SUITES)
    for name in names:
        top, srcs, module = SUITES[name]
        runner = get_runner("verilator")
        runner.build(
            sources=[os.path.join(RTL, f) for f in srcs],
            hdl_toplevel=top,
            includes=[RTL],
            parameters={"LINE_PERIOD": 6000, "UART_CPB": 4} if name == "video" else {},
            build_args=["-Wall", "-Wno-DECLFILENAME", "-Wno-UNUSEDSIGNAL", "-Wno-PINCONNECTEMPTY", "--x-assign", "unique",
                        "--x-initial", "unique"] + (["--trace-fst"] if waves else [])
                       + (["--public-flat-rw"] if "--debug" in sys.argv else []),
            build_dir=os.path.join(HERE, "sim_build", name),
            waves=waves,
            always=True,
        )
        runner.test(hdl_toplevel=top, test_module=module, test_dir=HERE, waves=waves,
                    extra_env={"PYTHONPATH": HERE},
                    results_xml=os.path.join(HERE, "sim_build", name, "results.xml"))


if __name__ == "__main__":
    main()
