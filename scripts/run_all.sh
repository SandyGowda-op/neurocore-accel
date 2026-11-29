#!/bin/sh
# Regression for the NeuroCore accelerator (unit + integration testbenches).
#   sh scripts/run_all.sh          (needs iverilog >= 12 and python3)
# Logs: results/<tb>.log     Summary: results/run_all.txt
# Out-of-date unit testbenches live in verification/stale/ and are not run here.
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT" || exit 1
mkdir -p results; OUT=results/run_all.txt; : > "$OUT"; ok=0; bad=0; t0=$(date +%s)
check() {   # check <label> <PASS|FAIL>
  if [ "$2" = PASS ]; then ok=$((ok+1)); r="PASS"; else bad=$((bad+1)); r="FAIL"; fi
  printf '%-44s %s\n' "$1" "$r" | tee -a "$OUT"
}
tb() {      # tb <module> <regex that only a passing run prints>
  sh scripts/run_tb.sh "$1" >/dev/null 2>&1
  if grep -qE "$2" "results/$1.log" && ! grep -qE "\[FAIL\]|^FAIL|TIMEOUT|error:" "results/$1.log"
  then check "$1" PASS; else check "$1" FAIL; fi
}

# unit
tb mac_unit_tb                          "OVERALL RESULT : PASS"
tb metadata_decoder_tb                  "Metadata Decoder Test PASSED"
tb scratchpad_tb                        "All Executed Tests PASSED"
tb scratchpad_controller_tb             "SCRATCHPAD CONTROLLER TEST PASSED"
tb scratchpad_sparse_tb                 "SCRATCHPAD SPARSE TEST COMPLETE"
tb scratchpad_controller_integration_tb "OVERALL RESULT : PASS"
tb tile_walker_tb                       "OVERALL RESULT : PASS"
tb compute_controller_tb                "OVERALL RESULT : PASS"
tb compute_controller_pipelined_tb      "COMPUTE CONTROLLER \(50 seeds.*PASS"
tb sparse_compute_controller_tb         "SPARSE COMPUTE CONTROLLER TEST PASSED"
tb sparse_datapath_wrapper_tb           "SPARSE DATAPATH WRAPPER TEST COMPLETE"
# integration
tb accelerator_top_tb                   "ACCELERATOR TOP RESEARCH RUN : PASS"
for args in "32 1" "64 7 +IDENT"; do
  s=$(sh scripts/run_multijob.sh $args 2>&1)
  r=$(echo "$s" | grep -q "MULTIJOB: PASS" && echo "$s" | grep -q "MEM_OOB beats: 0" && echo PASS || echo FAIL)
  check "multijob_tb ($args)" "$r"
done
# result write-back + layer chaining (FLAG_WRITEBACK), 5 seeds, and its negative control
n=0
for sd in 1 2 3 4 5; do
  sh scripts/run_tb.sh writeback_tb +SEED=$sd >/dev/null 2>&1
  grep -q "WRITEBACK: PASS" results/writeback_tb.log && n=$((n+1))
done
check "writeback_tb (5 seeds, dense + sparse)" "$([ "$n" = 5 ] && echo PASS || echo FAIL)"
DEFS="-DNO_WRITEBACK" sh scripts/run_tb.sh writeback_tb >/dev/null 2>&1
r=$(grep -q "WRITEBACK: PASS" results/writeback_tb.log && echo FAIL || echo PASS)
check "  neg. control -DNO_WRITEBACK fails (as it should)" "$r"
# K-tile accumulation (FLAG_ACCUMULATE: dst += A x B), mixed dense/sparse tiles, and its negative control
n=0
for sd in 1 2 3 4 5; do
  sh scripts/run_tb.sh accumulate_tb +SEED=$sd >/dev/null 2>&1
  grep -q "ACCUMULATE: PASS" results/accumulate_tb.log && n=$((n+1))
done
check "accumulate_tb (5 seeds, dense + sparse tiles)" "$([ "$n" = 5 ] && echo PASS || echo FAIL)"
DEFS="-DNO_ACCUMULATE" sh scripts/run_tb.sh accumulate_tb >/dev/null 2>&1
r=$(grep -q "ACCUMULATE: PASS" results/accumulate_tb.log && echo FAIL || echo PASS)
check "  neg. control -DNO_ACCUMULATE fails (as it should)" "$r"
# fused ReLU at write-back (FLAG_RELU_ENABLE), and its negative control
n=0
for sd in 1 2 3 4 5; do
  sh scripts/run_tb.sh relu_tb +SEED=$sd >/dev/null 2>&1
  grep -q "RELU: PASS" results/relu_tb.log && n=$((n+1))
done
check "relu_tb (5 seeds, single jobs + 4-tile layer)" "$([ "$n" = 5 ] && echo PASS || echo FAIL)"
DEFS="-DNO_RELU" sh scripts/run_tb.sh relu_tb >/dev/null 2>&1
r=$(grep -q "RELU: PASS" results/relu_tb.log && echo FAIL || echo PASS)
check "  neg. control -DNO_RELU fails (as it should)" "$r"
# job queue + background write-back: back-to-back pairs, 5 seeds, and its negative control
n=0
for sd in 1 2 3 4 5; do
  sh scripts/run_tb.sh overlap_tb +SEED=$sd >/dev/null 2>&1
  grep -q "OVERLAP: PASS" results/overlap_tb.log && n=$((n+1))
done
check "overlap_tb (5 seeds, queued pairs, dense + sparse)" "$([ "$n" = 5 ] && echo PASS || echo FAIL)"
DEFS="-DNO_WB_RAW_GUARD" sh scripts/run_tb.sh overlap_tb >/dev/null 2>&1
r=$(grep -q "OVERLAP: PASS" results/overlap_tb.log && echo FAIL || echo PASS)
check "  neg. control -DNO_WB_RAW_GUARD fails (as it should)" "$r"
DEFS="-DSINGLE_OPERAND_BUFFER" sh scripts/run_tb.sh overlap_tb >/dev/null 2>&1
r=$(grep -q "OVERLAP: PASS" results/overlap_tb.log && echo FAIL || echo PASS)
check "  neg. control -DSINGLE_OPERAND_BUFFER fails (as it should)" "$r"

# 8 MAC lanes per subsystem (-DWIDE_MAC, separate build; default stays 1 lane)
for tb in accelerator_top_tb writeback_tb accumulate_tb relu_tb overlap_tb; do
  DEFS="-DWIDE_MAC" sh scripts/run_tb.sh $tb >/dev/null 2>&1
  r=$(grep -qE "RESEARCH RUN : PASS|: PASS$|RESULT: PASS" results/$tb.log && ! grep -qE "\[FAIL\]|TIMEOUT|error:|overwritten before" results/$tb.log && echo PASS || echo FAIL)
  check "8 lanes (-DWIDE_MAC): $tb" "$r"
done
# job phase profile: DMA throughput (scratchpad takes one 64-bit beat per cycle), and its negative control
sh scripts/run_tb.sh profile_tb >/dev/null 2>&1
check "profile_tb: DMA < 2 cycles/beat, start-up <= 8 cycles" "$(grep -q 'PROFILE RESULT: PASS' results/profile_tb.log && echo PASS || echo FAIL)"
DEFS="-DSPAD_SERIAL_WRITE" sh scripts/run_tb.sh profile_tb >/dev/null 2>&1
r=$(grep -q "PROFILE RESULT: PASS" results/profile_tb.log && echo FAIL || echo PASS)
check "  neg. control -DSPAD_SERIAL_WRITE fails (as it should)" "$r"
DEFS="-DSPARSE_READBACK" sh scripts/run_tb.sh profile_tb >/dev/null 2>&1
r=$(grep -q "PROFILE RESULT: PASS" results/profile_tb.log && echo FAIL || echo PASS)
check "  neg. control -DSPARSE_READBACK fails (as it should)" "$r"

printf -- '----\npassed: %s   failed: %s   (%ss)\n' $ok $bad $(( $(date +%s) - t0 )) | tee -a "$OUT"
[ "$bad" = 0 ]
