#!/bin/bash
# Mutation check of the testbenches: inject known bugs into a copy of the RTL, one at a time,
# and confirm the cocotb tests fail for each. Run from the repo root (Linux/WSL, cocotb venv active):
#   bash tb/mutation_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
cp -r "$REPO"/{rtl,tb,model} "$WORK"/
cd "$WORK"
cp -r rtl rtl.orig
FAILS=0

run() {  # run <suite> <name>
  local res
  res=$(python tb/run_tests.py "$1" 2>&1 | grep -E "TESTS=" | sed 's/  */ /g')
  if [ "$2" = "clean" ]; then
    echo "clean RTL ($1): $res"; echo "$res" | grep -q "FAIL=0" || FAILS=$((FAILS + 1))
  elif echo "$res" | grep -q "FAIL=0"; then
    echo "NOT CAUGHT  $2: $res"; FAILS=$((FAILS + 1))
  else
    echo "caught      $2: $res"
  fi
}

mut() {  # mut <suite> <file> <sed expression> <name>
  sed -i "$3" "rtl/$2"
  if diff -q "rtl/$2" "rtl.orig/$2" >/dev/null; then
    echo "mutation did not apply: $4"; FAILS=$((FAILS + 1))
  else
    run "$1" "$4"
  fi
  cp rtl.orig/"$2" rtl/"$2"
}

run isp clean
run csi2 clean
# ISP
mut isp isp_demosaic.sv "s/12'(e) + 12'd2;/12'(e) + 12'd1;/"                                  "I1 demosaic rounding +2 -> +1"
mut isp isp_demosaic.sv "s/assign e   = rgt ? win\[1\]\[0\] : win\[1\]\[2\];/assign e   = win[1][2];/" "I2 no mirror at the right edge"
mut isp isp_color.sv    "s/(sh < 0) ? 10'd0 : //"                                              "I3 no clamp of a negative CCM result"
mut isp isp_demosaic.sv "s/if (en) rd\[i\] <= mem\[raddr\];/rd[i] <= mem[raddr];/"             "I4 line-buffer read ignores a stall"
mut isp isp_demosaic.sv "s/assign avail  = (cm_y > r_need) || (cm_y == r_need \&\& cm_x > c_need);/assign avail  = (wr_y > r_need) || (wr_y == r_need \&\& wr_x > c_need);/" \
                                                                                               "I5 read gated by the accept counter (write race)"
mut isp isp_color.sv    "s/hist\[bin\] <= hist\[bin\] + 1;/hist[bin] <= hist[bin] + 2;/"       "I6 histogram counts twice"
mut isp isp_demosaic.sv "s/cm_x  <= cm1_x; cm_y  <= cm1_y;/cm_x  <= wr_x; cm_y  <= wr_y;/"     "I7 commit counter one clock early (write race)"
# CSI-2
mut csi2 csi2_pkg.sv    "s/24'hF2555B/24'hF2555A/"                                             "C1 one ECC parity tap wrong"
mut csi2 csi2_pkg.sv    "s/16'h8408/16'h1021/"                                                 "C2 CRC polynomial not reflected"
mut csi2 csi2_rx.sv     "s/dfix\[i\] = ~d24\[i\];/dfix[i] = d24[i];/"                          "C3 ECC detects but does not correct"
mut csi2 csi2_rx.sv     "s/if (\$countones(syn) == 1) begin/if (1'b0) begin/"                  "C4 error in the ECC byte treated as fatal"
mut csi2 csi2_rx.sv     "s/px\[k\] <= {grp\[k\], s_data\[2 \* k +: 2\]};/px[k] <= {grp[k], s_data[6 - 2 * k +: 2]};/" \
                                                                                               "C5 RAW10 LSB order reversed"
mut csi2 csi2_rx.sv     "s/emit_eol <= (remain - 1) < 5;/emit_eol <= (remain - 1) < 4;/"      "C6 end-of-line flag off by one group"
mut csi2 csi2_rx.sv     "s/if (h_vc != cfg_vc) begin/if (1'b0) begin/"                        "C7 virtual channel filter missing"
mut csi2 csi2_rx.sv     "s/if (s_last) begin                           \/\/ truncated payload/if (1'b0) begin/" \
                                                                                               "C8 truncated packet not detected"
mut csi2 pix_fifo.sv    "s/if (full) overflow <= 1'b1;/if (1'b0) overflow <= 1'b1;/"          "C9 FIFO overflow not reported"
rm -rf "$WORK"
[ $FAILS -eq 0 ] && echo "all mutations caught" || { echo "$FAILS problem(s)"; exit 1; }
