# Synthesis — area and timing-plausibility evidence

**Rev 1.6** · Yosys 0.68, sv2v 0.0.13 · generic `abc -g simple` mapping and ASAP7 ·
`make -C syn`, `yosys sta.ys`

Until this existed the design had been through Verilator lint and forty formal proofs and
**had never been synthesized**. The entire architecture is justified by a 1 ns core clock
(docs/02 §3); that number was an assumption with nothing behind it.

> **Rev 1.7:** no change to the default build's netlist. The Rev 1.7 decode fix is in the
> `SYSECC_EN = 0` branch only, and the link-code width stays at 17 bits. The Rev 1.6 numbers
> below stand. The `SYSECC_EN = 0` build has not been synthesized.

## Rev 1.6 — small delta, and a warning about noise

Rev 1.6 answers out-of-range requests with `rsp_err = 3` (OPEN-13). That adds a write flag and
a fault flag to each of the 64 no-data queue entries, and a second write port.

| Metric | Rev 1.5 | **Rev 1.6** |
|---|---:|---:|
| Flops per pseudo-channel | 40 380 | **40 508** |
| Cells, flattened generic mapping | 264 363 | **269 385** |
| Longest path, 2-input gate levels | 136 | **137** |
| ASAP7 area per pseudo-channel | 25 044 µm² | **25 107 µm²** |
| ASAP7 critical path, as shipped | 2406 ps | **2200 ps** |

**The 206 ps drop is not a real improvement.** No path got shorter: the change only adds logic
off the issue path. abc's restructuring (`dch`, `nf`, sizing) responds to small netlist
differences, and a single run of this flow moves by roughly ±200 ps. So Rev 1.5's +72 ps over
Rev 1.4 was also inside the noise. The honest reading of the slice is **2.2–2.4 ns**, and
**1 GHz fails by ~2.2–2.4×**. A figure that matters to a decision should be taken as the
spread of several runs, or from a real STA flow with a floorplan.

## Rev 1.5 re-measurement

Re-run on the Rev 1.5 RTL (production geometry). Rev 1.5 adds the completion queue that makes
`rsp_ready` back-pressure safe (OPEN-16, OPEN-17) and per-entry pending-write counts in the
write buffer (OPEN-15). It supersedes the Rev 1.4 section below.

| Metric | Rev 1.4 | **Rev 1.5** |
|---|---:|---:|
| Flops per pseudo-channel | 30 412 | **40 380** |
| Cells, flattened generic mapping | 214 333 | **264 363** |
| Longest path, 2-input gate levels | 212 | **136** |
| ASAP7 critical path, as shipped | 2334 ps (~428 MHz) | **2406 ps** (~416 MHz) |
| ASAP7 area per pseudo-channel | 18 744 µm² | **25 044 µm²**, 47% of it flops |
| × 256 pseudo-channels | ~4.8 mm² | **~6.4 mm²** |

**Where the 9 968 new flops went:**

| Structure | Bits |
|---|---:|
| Read queue: 32 entries × (256 data + 8 tag + 2 status) | 8 512 |
| Write-ack queue: 64 × 8-bit tags | 512 |
| Write-buffer pending counts: 128 × 7 bits | 896 |
| Pointers, counters and the ack-age register | ~50 |

`RD_FIFO_DEPTH` sets the read queue's depth, so it is now an area knob as well as the PHY
round-trip bound: halving it to 16 saves ~4 300 flops per pseudo-channel, at the cost of
throttling reads if the PHY round trip exceeds 16 core clocks. The read queue is the price of
honouring back-pressure. To absorb a sudden `rsp_ready` stall, the controller has to hold
every read already in flight, which is the bandwidth-delay product. In a real implementation
it would be a 32 × 266 two-port SRAM, not flops.

**Per block**, generic mapping, unflattened (`rpt/area_by_module.txt`):

| Block | Rev 1.4 cells | **Rev 1.5 cells** | Share |
|---|---:|---:|---:|
| `hbm4_wbuf` (write buffer, RAW hazard, pending-write counts) | 67 216 | **86 131** | 35.0% |
| `hbm4_wdata_ram` (write data, 64 × 32 B) | 48 733 | **48 733** | 19.8% |
| `hbm4_txn_pool` | 32 351 | **32 480** | 13.2% |
| `hbm4_cmpl_queue` (completion queue, new) | — | **29 223** | 11.9% |
| `hbm4_timing_engine` | 20 732 | **20 760** | 8.4% |
| `hbm4_refresh` | 8 379 | **8 343** | 3.4% |
| slice top-level glue | 7 955 | **7 680** | 3.1% |
| `hbm4_row_arb` | 3 518 | **3 279** | 1.3% |
| `hbm4_sys_ecc` (the link-ECC codec) | 2 761 | **2 761** | 1.1% |
| everything else | 6 474 | **6 491** | 2.6% |
| **total** | **198 119** | **245 881** | |

**Timing.** The first Rev 1.5 version measured **2963 ps**, +27%. The write buffer's drain had
become a long path from the column arbiter's grant to the hazard CAM's 128-way priority
encoder, then an index decode, then a pending count read back through a 128:1 mux. The
`stime -p` trace showed most of the excess as a single ripple chain. The shipped version
drains **by match**: each entry uses its own tier-2 match against the issuing write's
lookup, with no encoded index and no mux. That brought the path to **2406 ps**, +72 ps
(3%) over Rev 1.4, and the longest generic path to 136 levels, from 212. It cost ~12 000
generic cells, or ~500 µm² on ASAP7, for per-entry count arithmetic. A shared
one-hot AND-OR read of the count would recover some of that area. It has not been tried.
**1 GHz still fails, by ~2.4×.** The remaining 72 ps has not been attributed: abc's path report
names no nets.

## Rev 1.4 re-measurement (superseded by Rev 1.5 above)

The numbers further down were measured at Rev 1.0 (generic mapping) and Rev 1.1 (ASAP7), on a
slice that had **no write buffer wired in (that came in Rev 1.2) and no write-data storage at
all (Rev 1.3)**. They described a
design that could not write data. Everything in this section was re-run on the Rev 1.4 RTL
(production geometry, `TQ_DEPTH` = 64, `WBUF_DEPTH` = 128) and supersedes them.

| Metric | before the write path | **Rev 1.4** |
|---|---:|---:|
| Flops per pseudo-channel | 8 652 | **30 412** |
| Cells, flattened generic mapping | 90 240 | **214 333** |
| Longest path, 2-input gate levels | 125 | **212** |
| ASAP7 critical path, as shipped | 2252 ps | **2334 ps** (~428 MHz) |
| ASAP7 area per pseudo-channel | ~7 000 µm² | **18 744 µm²**, 47% of it flops |
| × 256 pseudo-channels | ~1.8 mm² | **~4.8 mm²** |

**Where the area went.** Generic mapping, unflattened, per block (`rpt/area_by_module.txt`):

| Block | Cells | Share |
|---|---:|---:|
| `hbm4_wbuf` (write buffer, RAW hazard) | 67 216 | **33.9%** |
| `hbm4_wdata_ram` (write data, 64 × 32 B) | 48 733 | **24.6%** |
| `hbm4_txn_pool` | 32 351 | 16.3% |
| `hbm4_timing_engine` | 20 732 | 10.5% |
| `hbm4_refresh` | 8 379 | 4.2% |
| slice top-level glue | 7 955 | 4.0% |
| `hbm4_row_arb` | 3 518 | 1.8% |
| `hbm4_sys_ecc` (the link-ECC codec) | 2 761 | 1.4% |
| everything else | 6 474 | 3.3% |
| **total** | **198 119** | |

Rev 1.4's own contribution is the 512-flop write-data pipeline in the slice glue. The RAM
itself arrived in Rev 1.3.

**The two biggest blocks are now the write path.** `WBUF_DEPTH` sizes the write buffer, and
`TQ_DEPTH` sizes both the pool and the write-data RAM. So the Rev 1.0 finding below that
`TQ_DEPTH` is the dominant area knob now shares the stage with `WBUF_DEPTH`. Neither has been
sized against the workload.

**The critical path moved.** The longest generic path now runs from `u_pool.l_cnt` (the
per-list counts) through the column arbiter into `u_wbuf.ent_valid`, the write buffer's drain
and hazard logic. It is a cross-module path that appeared when the write buffer was wired in.
On ASAP7 the delay rose from 2252 to 2334 ps, so **1 GHz still fails, by ~2.3×**.

**Not re-run:** the `TQ_DEPTH` sweep (8 / 16 / 32 / 64) further down. Its relative findings,
that the pool's own path is flat in depth and that depth buys area more than timing, were
measured without the write buffer and the write-data RAM, and that RAM also scales with
`TQ_DEPTH`. Treat its absolute numbers as describing the slice before the write path only.

## What this flow can and cannot tell you

There is no liberty file in an open-source flow, so **this is not signed timing.** It produces
two things that are still worth having:

* **relative area** — which blocks actually cost what;
* **logic depth** — the longest register-to-register path in gate levels.

### The units matter, and are easy to get wrong

`abc -g simple` maps to **2-input primitives only** (AND/OR/NOT/XOR/MUX). The familiar
"30–40 levels at 1 GHz" rule of thumb refers to *standard cells*, which include AOI/OAI
compound gates, wide NANDs and full adders. A real library is typically **2.5–4× shallower**
for the same logic.

Comparing the two directly is a units error. It was made once while producing this report, and
it flipped the conclusion from "comfortable" to "will not close" and back again.

## Results (Rev 1.0, superseded above)

```
Longest register-to-register path:  125 levels of 2-input gates
  from  u_ref.rfc_cnt[4]        (refresh per-bank tRFC counter)
  to    u_timing.pre_ok[26]     (timing engine precharge readiness)
```

125 two-input levels is **roughly 30–50 standard-cell levels**. That is at or slightly beyond a
1 GHz budget: **tight, plausible, and unresolved.** It cannot be settled without a real library,
and it is the single largest technical risk remaining in the design.

The path is `refresh counter → … → per-bank precharge readiness`, i.e. the refresh engine
feeding the timing engine's readiness vectors across all 32 banks. If timing closure fails,
that is where to pipeline first — most cheaply by registering `refresh_block` one cycle before
it reaches the timing engine, which costs a cycle of refresh-blocking latency and nothing else.

### Area per pseudo-channel (Rev 1.0, before the write path existed)

| Block | Cells | Share |
|---|---:|---:|
| `hbm4_txn_pool` | 32 637 | **40.5%** |
| `hbm4_timing_engine` | 20 785 | **25.8%** |
| `hbm4_refresh` | 8 374 | 10.4% |
| slice top-level glue | 7 366 | 9.1% |
| `hbm4_row_arb` | 3 325 | 4.1% |
| `hbm4_sys_ecc` | 2 761 | 3.4% |
| everything else | 5 331 | 6.7% |
| **total** | **80 579** | |

**× 256 pseudo-channels ≈ 20.6 M 2-input-gate equivalents** for the controller alone.

### The actionable finding (Rev 1.0)

**Two blocks are two thirds of the design.** `TQ_DEPTH` is the dominant area knob: at 64
entries per pseudo-channel the system carries **16 384 in-flight transactions**, which is
almost certainly over-provisioned for streaming traffic that is mostly row hits. Halving it to
32 would remove roughly 16 k cells per slice — about 4 M system-wide — and the queueing
analysis in docs/07 should be revisited to say what depth the workload actually needs rather
than inheriting 64 as a default.

This is a sizing question the performance model should answer, and it has not been asked.

## Reproducing

```bash
make -C syn          # synthesis + reports
make -C syn check    # combinational-loop check (authoritative)
```

`check.ys` runs `check -assert` and **passes**: there are no combinational loops. Note that
`ltp` run on an *unflattened* netlist reports ~185 spurious "Detected loop" warnings, because
it treats every submodule instance as a black box in which each input reaches each output —
so any two blocks that feed one another look like a cycle. `synth.ys` flattens first, after
which zero loops are reported. **Do not read loop warnings from an unflattened `ltp`.**

---

# Timing with a real cell library (ASAP7)

The generic `abc -g simple` results above are superseded. This section uses **ASAP7**
(predictive 7 nm, RVT, typical corner, NLDM), 202 cells across SIMPLE/INVBUF/AO/OA/SEQ,
merged into one liberty for `abc -liberty`.

## Headline: the design does not close at 1 GHz

> **Rev 1.6:** as shipped, the critical path measured **2200 ps** (Rev 1.5: 2406 ps, Rev 1.4:
> 2334 ps; single runs vary by ~±200 ps, see the top of this file). The table below is the Rev 1.1 measurement, without the write buffer or the
> write-data RAM.

| Metric | Value |
|---|---|
| Critical path, best measured | **1830 ps** (`TQ_DEPTH = 16`) |
| Critical path, as shipped (`TQ_DEPTH = 64`) | **2252 ps** |
| Implied Fmax | **~440-545 MHz** |
| Target | 1000 ps (1 GHz) |

**Over budget by ~2x, and this is the optimistic number** -- `WireLoad = "none"`, so there is
no wire delay, no placement, no clock tree and no parasitics. At 7 nm on a block this size,
wire delay makes it worse, not better.

The entire architecture is justified by a 1 ns core clock (docs/02 §3): one column command per
clock, 1:2 DFI gearing, BL8 = 1 core clock. **That premise currently fails.** This is a
structural problem, not a margin problem, and it needs pipelining of the cross-module paths --
work that has not been attempted, since the RTL was written for function.

Countervailing: `abc`'s buffering and sizing are crude next to a commercial flow with
retiming, useful skew and physical optimisation. A real flow would do better than 1830 ps.
It is unlikely to find 2x.

## Two corrections to earlier conclusions in this document

**1. The critical path is not where `ltp` said it was.** The generic run reported
`u_ref.rfc_cnt -> u_timing.pre_ok` (refresh to timing-engine readiness). With real cells, no
single block is over 1 ns:

| Block | Critical path |
|---|---|
| `hbm4_txn_pool` (standalone) | 3867 ps -- see caveat |
| `hbm4_row_arb` | 1002 ps |
| `hbm4_col_arb` | 929 ps |
| `hbm4_timing_engine` | 788 ps |
| `hbm4_refresh` | 542 ps |
| `hbm4_dir_fsm` | 278 ps |
| `hbm4_bank_state` | 133 ps |

The slice-level path is therefore a **cross-module** path, not any one block. Topological depth
in generic gates is a poor predictor of where real time goes.

**Caveat on the pool number:** measured standalone it exceeds the whole flattened slice, which
is impossible for a real path. Standalone, its wide array outputs (`head_row[N_BANK]`,
`head_wrow[N_BANK]`) are unconstrained primary outputs, so `abc` optimises for worst-case
PI-to-PO paths that are constrained or unused in context. **Treat 3867 ps as unrepresentative**
rather than as evidence the pool is the bottleneck.

**2. Shrinking `TQ_DEPTH` does not fix timing.** The prediction above -- that the pool's
64-entry search drives the critical path -- is wrong. Measured at Rev 1.1:

| `TQ_DEPTH` | slice (ps) | pool standalone (ps) | slice area (um2) |
|---:|---:|---:|---:|
| 8 | 1850 | 3798 | 5467 |
| 16 | **1830** | 3726 | 5646 |
| 32 | 1839 | 3834 | 6139 |
| 64 | 2252 | 3867 | 6935 |

The pool's own path is **flat in depth** (3798 -> 3867 ps, 8 -> 64): whatever dominates it is
not the entry search. And the slice improves only ~19% from 64 to 16, then flattens -- so depth
is worth something for timing but nowhere near enough.

## What the sweep does justify: area

Depth 64 costs **1468 um2 per pseudo-channel** over depth 8 -- 21% of the slice. Across 256
pseudo-channels that is **~0.38 mm2** of pure area, for in-flight capacity the workload has not
been shown to need. `TQ_DEPTH = 16` is the knee: best measured timing and 19% less area than 64.

**This is a recommendation to evaluate, not to apply.** Reducing depth reduces the number of
outstanding transactions per pseudo-channel, which bounds latency hiding. The efficiency test
(98.8% at depth 64) must be re-run at the proposed depth before anything is changed -- and
`sim/testbench.py` derives its credit count from `TQ_DEPTH`, so it will follow automatically.

## Reproducing

```bash
cd syn && make            # generic mapping (area, logic depth, loop check)
yosys sta.ys              # ASAP7 mapped timing
```

Liberty files are downloaded to `syn/lib/` and merged by hand; `asap7_rvt_tt_merged.lib` is a
concatenation of the five RVT/TT cell families under one library header. All five declare
`time_unit : "1ps"` and `capacitive_load_unit (1,ff)`, verified before merging.

**One trap worth recording:** without `buffer -N 16; upsize; dnsize` in the `abc` script, the
reported delay was **19 865 ps** -- 9x worse. `abc`'s mapper inserts no buffers, so high-fanout
nets (reset, enables) carry the full unbuffered load of thousands of sinks. An unbuffered
number is not a timing estimate; it is an artifact.
