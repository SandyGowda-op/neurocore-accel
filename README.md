# NeuroCore Accelerator

[![regression](https://github.com/SandyGowda-op/neurocore-accel/actions/workflows/regression.yml/badge.svg)](https://github.com/SandyGowda-op/neurocore-accel/actions/workflows/regression.yml)

A descriptor-driven matrix accelerator in SystemVerilog with two compute
paths behind one interface: **dense 8×8** and **2:4 structured-sparse 8×8**.
A descriptor (source/destination addresses, dimensions, strides, flags) is
written into descriptor memory; one `run` pulse fetches it, moves the operands
with the accelerator's own DMA engine, computes, and signals `all_done` once the
results are in memory. One further `run` can be queued while a job runs. Each
subsystem has two operand buffers, so the next job's descriptor fetch and DMA
run while the current job computes, and its write-back runs in the background
(`accel_idle`, `accel_full`). Results are read one element at a time through an indexed read port.

This is the accelerator on its own. In
[NeuroCore](https://github.com/SandyGowda-op/neurocore) it is driven by a
RISC-V CPU through custom instructions.

## Block diagram

```
 cpu_we/idx/word ─► descriptor memory (128 × 8 × 32-bit)
 run, job_index ──► top sequencer ─► descriptor fetch unit ─► descriptor controller
                                                               │ validates rows/cols/k != 0
                                                               │ flags[0] → dense / sparse
                                                         scheduler engine
                                  ┌────────────────────────────┴────────────────────────────┐
                        dense subsystem                                          sparse subsystem
          dense scheduler → tile walker → tile generator                 sparse tile generator
          transfer engine (burst DMA + FIFO) → scratchpad A/B         transfer engine → scratchpad A/B/meta
          pipelined compute controller (1 MAC/cycle)                  operand loader → 8×8 sparse compute
                                  └──────────────► result_read_index / result_read_data ◄────┘
                                  both DMA engines and write-back ──► one shared data memory (128 KB)
 shm_rd_* / shm_wr_* (CPU port) ──────────────────────────────────►   0x1000_0000 sparse image
                                                                      0x1001_0000 dense image
```

The two engines take turns on one shared data memory (only one job runs at a
time). `shm_rd_*`/`shm_wr_*` give a CPU word access to it. The host is
responsible for not touching it while `busy` is high: the CPU in
[neurocore](https://github.com/SandyGowda-op/neurocore) stalls `LW`/`SW` to
that window while a job runs, and tests that there.

## Descriptor format (8 × 32-bit words)

| Word | Field |
|---|---|
| 0 | source A address |
| 1 | source B address |
| 2 | metadata address (sparse) |
| 3 | destination address (used when flags bit 6 is set) |
| 4 | rows[31:16], cols[15:0] |
| 5 | k[31:16], strideA[15:0] |
| 6 | strideB[31:16], strideC[15:0] |
| 7 | bytes_per_element[15:8], flags[7:0] (bit 0 = sparse, bit 4 = accumulate: dst += A×B, bit 5 = ReLU on the stored result, bit 6 = write result back to dst) |

2:4 metadata: one 3-bit code per group of four A values, naming which two
positions are kept (6 codes for the 6 possible pairs).

## Results

`sh scripts/run_all.sh`, clean checkout; passes on Icarus Verilog 12.0 and 14.0 (devel). All 31 pass in
about 20 s:

| Testbench | What it checks |
|---|---|
| `mac_unit_tb` | signed MAC, clear, skip |
| `metadata_decoder_tb` | 2:4 metadata decoding |
| `scratchpad_tb`, `scratchpad_controller_tb`, `scratchpad_sparse_tb`, `scratchpad_controller_integration_tb` | banks, 64→32-bit DMA writes, sparse read ports, read-after-write timing (controller in its original serial mode) |
| `tile_walker_tb` | tile traversal |
| `compute_controller_tb` | dense 8×8 GEMM with signed operands |
| `compute_controller_pipelined_tb` | pipelined controller vs original, 50 random seeds |
| `sparse_compute_controller_tb`, `sparse_datapath_wrapper_tb` | sparse compute path |
| `accelerator_top_tb` | sparse and dense jobs end to end; the **same** A×B through both paths must agree with each other and a golden model (shipped data and a random case) |
| `writeback_tb` (5 seeds + negative control) | `FLAG_WRITEBACK`: result written to `dst_addr`, then consumed by the next descriptor as its B operand (layer chaining), dense and sparse |
| `accumulate_tb` (5 seeds + negative control) | `FLAG_ACCUMULATE`: an 8×32 × 32×8 product as 4 K-tiles (dense, 2:4, dense, 2:4) adding into one `dst` with a random 32-bit bias; running sum checked after every tile; no extra cycles over write-back (570 vs 570) |
| `relu_tb` (5 seeds + negative control) | `FLAG_RELU_ENABLE`: `dst = max(C, 0)` for dense and 2:4 jobs; a bias + 4-tile layer with ReLU on the last tile only (no early clamp); `FMAC_READ` stays raw; no extra cycles |
| `overlap_tb` (5 seeds + 2 negative controls) | job queue, double-buffered operands, background write-back: pairs of jobs issued back to back, dense and 2:4. A chained pair (2nd job reads the 1st's output) and a "tail" pair (2nd job's first operand row is the last row the 1st writes back): read stale without the guard, so `-DNO_WB_RAW_GUARD` must fail. An independent pair: no stall, and it must save ≥ 150 cycles over two single jobs (`-DSINGLE_OPERAND_BUFFER` must fail); `accel_full` while queued, one `all_done` per job |
| `profile_tb` (+ 2 negative controls) | where a job's cycles go (fetch, DMA, compute, write-back); passes if the DMA moves a 64-bit beat in under 2 cycles and the compute start-up is at most 8 cycles; `-DSPAD_SERIAL_WRITE` and `-DSPARSE_READBACK` must fail |
| `multijob_tb` (×2) | 32 and 64 different descriptors, each addressing a different memory window |

Measured one-tile performance (from `accelerator_top_tb`):

| | Dense | Sparse 2:4 |
|---|---|---|
| MACs | 512 | 256 |
| Compute phase | 580 cycles | 322 cycles |
| Whole job | 706 cycles | 440 cycles |
| Bytes moved | 512 B | 448 B (incl. 64 B metadata) |

Where a job's cycles go (`profile_tb`, with write-back): dense 771 = 27 fetch +
dispatch, 94 DMA, 4 start-up, 581 compute, 64 write-back, 1; 2:4 504 = 27, 86 DMA,
4 start-up, 322 compute, 64 write-back, 1. Two changes got here:
- Each scratchpad bank is split into an even-word and an odd-word half (two
  ports each), so a whole 64-bit DMA beat is written in one cycle. The DMA
  used to take 214 / 190 cycles (`-DSPAD_SERIAL_WRITE` restores that).
- The 2:4 engine computes from its own operand registers. They are now filled
  as the DMA writes the scratchpads, instead of being copied from the
  scratchpads afterwards, which took 69 cycles (`-DSPARSE_READBACK` restores that).
  Because the 2:4 engine reads only these registers, the 2:4 path no longer has
  a scratchpad at all (it is built only with `-DSPARSE_READBACK`).

Whole jobs went from 826 / 610 cycles to 706 / 440, and the 2:4 speedup per job
from 1.35× to 1.60×.

Jobs back to back (`overlap_tb`): a job issued while another runs waits in a
one-entry queue; it is fetched and its operands are loaded into the second
buffer while the first job computes, and it starts computing one cycle after
the first finishes. The first job's write-back runs in the background. A
second independent job adds 582 cycles (dense) or 327 (2:4), its compute plus
one cycle (on its own a job takes 766 / 502). A job that reads an earlier
job's output waits until that output is written back (`-DNO_WB_RAW_GUARD`
must fail). Cost: 232,321 → 302,656 µm² (+30%) in synthesis, mostly the second
operand buffers; `-DSINGLE_OPERAND_BUFFER` (one buffer) must fail the overlap
check.

8 MAC lanes (`-DWIDE_MAC`, a build option; default stays 1 lane): each
subsystem computes one row of C per pass with 8 lanes (the dense engine reads
a whole row of B per cycle through a wide port on bank B). Single jobs go
from 766 / 502 cycles to 269 / 222 (dense / 2:4), but jobs become load-bound:
back to back, each adds about 116–125 cycles, the spacing of operand loads,
and a 2:4 job loads almost as many bytes as a dense one. In the CPU repo's NN
demos the 2:4 advantage drops from about 1.77× to 1.08×. Area +43.5%
(302,656 → 434,433 µm²). The 8-lane 2:4 engine stores results faster than the
write-back reads them, so a 2:4 compute waits for any 2:4 write-back in
flight. The regression runs five testbenches in this build too.

`verification/stale/` holds older unit testbenches written against earlier
versions of the RTL; they fail identically before and after recent changes,
so they are kept out of the regression (see `STALE.md`).

## Known limits

- One 8×8 tile per descriptor; larger K runs as several descriptors with
  `FLAG_ACCUMULATE` (sums in memory, 32-bit, wrap).
- Write-back (flags bit 6) stores the low 32 bits of each result into the
  shared data memory; it takes 64 cycles, hidden behind the next job if one is
    queued. Only one write-back runs at a time, and the result registers are not
  double-buffered: the next job's compute writes them while the write-back
  reads them. Both are row-major and the write-back reads one per cycle, so it
  stays ahead (checked by an assertion in simulation).
- Queue depth is one. A `run` while a job is already queued is dropped (an
  assertion reports it); the host must wait for `accel_full` to clear. Software
  must not change a queued job's descriptor before it has been fetched.
- `main_memory_model.sv` (the shared data memory) is a behavioural simulation
  model. It is black-boxed in synthesis.
- The shared-memory CPU port has no arbitration of its own; the host must not
  use it until `accel_idle`. It is tested from the CPU repo, not here.
- The sparse path trusts the descriptor and metadata (no 2:4 validation).
- The dense MAC counter is cumulative across jobs.

## Run it

```sh
sh scripts/run_all.sh                       # needs iverilog >= 12, python3
sh scripts/run_tb.sh accelerator_top_tb     # one testbench
sh scripts/synth_nangate.sh accelerator_top 10   # Yosys+slang, Nangate45 .lib, OpenSTA: 232,321 µm²
BUFFER=1 sh scripts/synth_nangate.sh accelerator_top 10   # with load buffering: 243,460 µm², ≈217 MHz pre-layout
```

## Layout

```
src/                  accelerator RTL (accelerator_top.sv is the top)
verification/tb/      testbenches in the regression
verification/stale/   out-of-date unit testbenches
scripts/              run_all.sh, run_tb.sh, multijob generator, synthesis
tools/                sparse memory-image generator
mem files/            operand images for the shipped tests
legacy/rtl/           retired modules
```

## License

MIT
