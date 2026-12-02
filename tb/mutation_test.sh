#!/bin/bash
# Mutation check of the testbench: inject known bugs into a copy of the RTL, one at a time,
# and confirm the cocotb tests fail for each. Run from the repo root (Linux/WSL, cocotb venv active):
#   bash tb/mutation_test.sh
set -u
REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
cp -r "$REPO"/{rtl,tb,model} "$WORK"/
cd "$WORK"
cp rtl/isp_demosaic.sv dm.orig; cp rtl/isp_color.sv col.orig
FAILS=0
run() {
  local name=$1
  local res
  res=$(python tb/run_tests.py 2>&1 | grep -E "TESTS=" | sed 's/  */ /g')
  cp dm.orig rtl/isp_demosaic.sv; cp col.orig rtl/isp_color.sv
  if [ "$name" = "clean" ]; then
    echo "clean RTL: $res"; echo "$res" | grep -q "FAIL=0" || FAILS=$((FAILS + 1))
  elif echo "$res" | grep -q "FAIL=0"; then
    echo "NOT CAUGHT  $name: $res"; FAILS=$((FAILS + 1))
  else
    echo "caught      $name: $res"
  fi
}
mut() {  # mut <file> <sed expression> <name>
  sed -i "$2" "rtl/$1"
  if cmp -s "rtl/$1" "${1/isp_demosaic.sv/dm.orig}" 2>/dev/null || { [ "$1" = isp_color.sv ] && cmp -s rtl/isp_color.sv col.orig; }; then
    echo "mutation did not apply: $3"; FAILS=$((FAILS + 1)); return
  fi
  run "$3"
}
run clean
mut isp_demosaic.sv "s/12'(e) + 12'd2;/12'(e) + 12'd1;/"                                  "M1 demosaic rounding +2 -> +1"
mut isp_demosaic.sv "s/assign e   = rgt ? win\[1\]\[0\] : win\[1\]\[2\];/assign e   = win[1][2];/" "M2 no mirror at the right edge"
mut isp_color.sv    "s/(sh < 0) ? 10'd0 : //"                                              "M3 no clamp of a negative CCM result"
mut isp_demosaic.sv "s/if (en) rd\[i\] <= mem\[raddr\];/rd[i] <= mem[raddr];/"             "M4 line-buffer read ignores a stall"
mut isp_demosaic.sv "s/assign avail  = (cm_y > r_need) || (cm_y == r_need \&\& cm_x > c_need);/assign avail  = (wr_y > r_need) || (wr_y == r_need \&\& wr_x > c_need);/" \
                                                                                           "M5 read gated by the accept counter (write race)"
mut isp_color.sv    "s/hist\[bin\] <= hist\[bin\] + 1;/hist[bin] <= hist[bin] + 2;/"       "M6 histogram counts twice"
rm -rf "$WORK"
[ $FAILS -eq 0 ] && echo "all mutations caught" || { echo "$FAILS problem(s)"; exit 1; }
