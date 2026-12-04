# Simulation environment

**Rev 1.8** · cocotb 2.0.1 + Verilator 5.050 · [verification plan](../docs/06-verification-plan.md)

Runs one pseudo-channel slice, one stack, and the system top at reduced geometry (`-DFV_SMALL`)
— the same configuration the formal proofs use —
and the slice again at production geometry (`GEOM=full`), so a failure here and a failure there refer to the same design. See
[formal/SCALING.md](../formal/SCALING.md) for why the reduced geometry is shaped as it is.

## Running

```bash
python3 -m venv ../.venv && ../.venv/bin/pip install cocotb
PATH=../.venv/bin:$PATH make          # strict lint gate, then the slice tests (reduced geometry)
PATH=../.venv/bin:$PATH MODULE=test_debug make    # command-trace debug
```

## What is here

| File | Role |
|---|---|
| `tb_pc_slice.sv`, `tb_stack_top.sv`, `tb_sys_top.sv` | type adapters only — flatten packed structs and enums for VPI |
| `hbm4_dram_model.py` | DRAM model + **independent** JEDEC timing checker |
| `testbench.py` | slice environment: NHI driver (credits, handshake-accurate collection, optional `rsp_ready` pattern, strict response checking), DFI monitor, read-return path (optionally returning the DRAM model's data with a correct link-ECC code) |
| `sys_testbench.py` | stack and system environment |
| `test_slice.py` | slice tests (17) |
| `test_boot.py`, `test_system.py` | stack boot (6) and system boot and control (5) |
| `test_debug.py` | command-trace debug aid, not a test |

## The checker is written independently, on purpose

The controller already contains a timing engine that decides when each command is legal. A
checker derived from that engine — or written by reading it — agrees with it by construction,
**including where it is wrong.** It would catch typos and nothing else.

So `hbm4_dram_model.py` is written from the JEDEC parameter definitions instead: for each
parameter, *"command A must be followed by command B no sooner than N cycles"*, as a
last-event timestamp and a comparison. It does not know how the controller schedules, only
what the DRAM permits. Where the two disagree, one of them is wrong.

Same principle as the shadow counters in the formal wrappers, and the reason `bg_of()` is
written out here rather than imported: a checker that shares the design's own decode cannot
detect a bug in that decode.

## Three ways this environment lied before it worked

Each was diagnosed as a DUT bug first. **A checker is code, and gets the same scrutiny as the
design.**

1. **Production timings against a reduced-config DUT.** `t_rfc_sb` is 6 in `small_timing()`,
   not 96. Back-to-back per-bank refresh looked like a gross violation and was perfectly
   legal. A checker whose parameters disagree with the device produces confident, specific,
   wrong findings — worse than no checker.
2. **The credit protocol backwards.** `req_credit` is a *return* pulse; the host starts with
   `TQ_DEPTH` credits. Modelling it as a grant deadlocks against a correct controller, because
   nothing completes to return a credit for.
3. **No read-return path.** Nothing drove `dfi_rddata_valid`, so the controller waited forever
   for data. A healthy scheduler presented as a deadlock — and note that a test which only
   counts commands on the DFI bus passes against a controller that never answers the host.

## Running the suites

```bash
PATH=../.venv/bin:$PATH make                                   # slice, reduced geometry
PATH=../.venv/bin:$PATH GEOM=full make GEOM=full               # slice, production geometry
PATH=../.venv/bin:$PATH TOPLEVEL=tb_stack_top MODULE=test_boot make   # boot sequence
PATH=../.venv/bin:$PATH TOPLEVEL=tb_sys_top MODULE=test_system make   # system, reduced geometry
PATH=../.venv/bin:$PATH make SYSECC=0 GEOM=full                    # any of the above, inline ECC off
PATH=../.venv/bin:$PATH make TRACE=1                               # any of the above, with dump.vcd
```

**The RTL's own assertions run in every simulation** (Rev 1.8: `--assert -DFORMAL`), at every
level. A failing one stops the run, and the test reports FAIL. That includes the slice contracts
(`a_pool_has_room`, `a_wr_issue_hits`, `a_cq_no_overflow`) and the direction FSM's properties.
Until Rev 1.8 only the block proofs compiled them, so the ones in unproved modules were checked
by nothing.

**Waveforms are opt-in** (`TRACE=1`). With tracing compiled in, Verilator 5.050 deadlocks on
`$stop`: the exit callbacks hold a mutex that closing the VCD file needs. A failing assertion
then printed FAIL and hung the run for good. Leave tracing off in regression; turn it on to
debug a failure you already have.

Every run starts with the strict lint gate (`make lint`: design and testbench at `-Wall`,
warnings fatal) and stops if it fails. **Check that a run reports its tests.** In Rev 1.3 the
lint target had become make's default goal, so a plain `make` linted, reported success, and
ran no tests at all. Rev 1.4 pins the default goal and makes `sim` depend on `lint`.

`GEOM=full` is not optional for the efficiency test: `TQ_DEPTH` is 4 under `FV_SMALL`, so at
most four transactions are ever outstanding and the column bus cannot be saturated no matter how
good the scheduler is. The test skips itself at reduced geometry rather than report a number
that describes the testbench.

Each toplevel and geometry gets its own build directory. Sharing one means the second run
reuses the first's compiled model and fails with "cannot find root handle" — or worse, silently
simulates the wrong top.

## Results (Rev 1.8)

| Suite | Geometry | Result |
|---|---|---|
| `test_slice.py` | production | **17/17** — incl. 98.8% column-bus utilisation, colliding-tag writes byte-exact, every request answered under `rsp_ready` back-pressure |
| `test_slice.py` | reduced | 16 pass, efficiency skipped |
| `test_boot.py` (stack) | reduced | **6/6** — MRS + PHY + PREA all reach the device |
| `test_system.py` (system) | reduced: 2 stacks, 8 slices | **5/5** — parallel boot, failure propagation, freeze edge |

**New in Rev 1.7:** `SYSECC=0` builds the inline-ECC-off configuration (`SYSECC_EN = 0`) into
its own build directory, and `testbench.py` switches to 32 (16) data columns and no
out-of-range region. The slice suite passes there at both geometries (the out-of-range test
skips itself). On the Rev 1.6 decode (OPEN-18) it fails, with reads returning another block's
data. Stack boot and system tests pass with `SYSECC=0` as well.

**New in Rev 1.6:** `test_out_of_range_answered` (OPEN-13). It sends more out-of-range requests
than there are credits, then mixes them into traffic under a random `rsp_ready`. Each must come
back with `rsp_err = 3`, the right `rsp_wack`, and no data. In strict mode the driver expects
that for every block at or past `OOR_BASE` (`sim/testbench.py`). On Rev 1.5 RTL it fails at both
geometries: the credits run out and the bounded send times out.

**New in Rev 1.5**, each failing on Rev 1.4 RTL at both geometries:

| Test | Bug | On Rev 1.4 (production geometry) |
|---|---|---|
| `test_raw_two_queued_writes` | OPEN-15 | a write issues with no hazard entry; column order W, R, W |
| `test_every_request_answered` | OPEN-17 | 12 of 400 requests never answered |
| `test_rsp_stall_holds_reads` | OPEN-16 | 63 of 128 never answered |
| `test_rsp_backpressure_random` | OPEN-16 | 63 of 300 never answered |

They run in strict mode (`drv.strict`: every response must answer exactly one outstanding
request, of the right kind), with read data from the DRAM model (`rdret.from_model`), a G1/G2
scoreboard plus a final DRAM-contents check (`_assert_all_answered`), and a per-cycle watcher
(`_watch`). The watcher checks the slice-level contracts no proof covers: an issuing write hits
its own hazard entry, and the completion queue never overflows. On the fixed RTL the stall test
lets 33 reads issue during a 1500-cycle stall, against a limit of `RD_FIFO_DEPTH` + 1, and the
random test reaches a read-queue depth of 28, an ack-queue depth of 54, and the 16-beat
ack-wait bound.

**Two testbench changes alter what older tests measure:**
- `NhiDriver.collect` records a response on the handshake (`rsp_valid && rsp_ready`, sampled
  on the falling edge after driving `rsp_ready`), not on every cycle `rsp_valid` is high.
- The DFI monitor's column-address width now comes from `N_COL_RAW`. At production geometry it
  was one bit short, so the reference model folded columns 16–31 onto 0–15. No earlier test read
  data back, so no earlier result changes.

`test_write_data_tag_independence` (new in Rev 1.4) writes with one tag reused across
outstanding writes, and with tags 64 apart, holding the boot gate closed while sending so that
every write is provably in flight at once. Against Rev 1.3 RTL it fails: 3 of 4 blocks hold
another write's data at reduced geometry, and 19 of 36 at production geometry.

## Known gaps

- System tests cover boot and control only, at reduced geometry; **no data traffic runs at
  system level**, and the 256-slice production system has never been simulated.
- The read-reservation gate cannot run out at reduced geometry, because 4 credits never fill a
  32-slot read queue. It is exercised at production geometry only.
- The embedded `` `ifdef FORMAL `` assertions in the RTL are not compiled into simulation (no
  `--assert`). The slice-level ones are re-checked from outside by `_watch`.
- No signed timing or power — see [syn/README.md](../syn/README.md).
- All `(P)` timing values are placeholders pending the device datasheet.
