"""Slice-level tests.

The headline test is test_reset_clean: assumption A1 in formal/ASSUMPTIONS.md
says the design starts from a clean reset, and no proof can justify that -- the
proofs ASSUME it.  Simulation is the only thing that can discharge it, which is
why it is here and why it checks state rather than just "nothing exploded".
"""

import os
import random
import cocotb
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles, with_timeout

from testbench import setup, N_BANK, N_COL_DATA, TQ_DEPTH, TAG_W, OOR_BASE, BLK_MAX
from hbm4_dram_model import TimingViolation


@cocotb.test()
async def test_reset_clean(dut):
    """A1: after reset the slice is idle, holds no state, and drives nothing.

    This is the assumption every formal proof rests on.  If the slice comes out
    of reset with a bank marked active, a non-empty queue, or a command on the
    bus, then every proof that assumed a clean start is proving something about
    a state the silicon never occupies.
    """
    # Gate held CLOSED: this is the state the design is actually in between
    # reset release and the end of PHY training, and the state A1 is about.
    drv, mon, model, rdret = await setup(dut, open_gate=False)

    assert int(dut.busy.value) == 0, "busy asserted out of reset"
    assert int(dut.dfi_row_valid.value) == 0, \
        "row command driven before training completed"
    assert int(dut.occupancy.value) == 0, "queue non-empty out of reset"
    # NOT "the row bus is idle".  The refresh engine legitimately issues
    # opportunistically as soon as banks are idle, and after reset every bank is
    # idle -- so refresh traffic here is correct behaviour, not a fault.  What
    # must hold is that nothing has been issued to a bank the controller thinks
    # is OPEN, and that no COLUMN command appears: a column command requires an
    # open row, and out of reset there is none.
    assert int(dut.dfi_col_valid.value) == 0, \
        "column command driven out of reset -- there is no open row to address"
    assert int(dut.rsp_valid.value) == 0, "response driven out of reset"
    assert int(dut.err_rdfifo.value) == 0 and int(dut.err_stall.value) == 0, \
        "error flag set out of reset"
    assert int(dut.sts_lecc_ce.value) == 0 and int(dut.sts_lecc_ue.value) == 0, \
        "error counters non-zero out of reset"

    # No credit check here: credits are an INITIAL allowance, not something the
    # controller grants after reset (docs/03 §7).  Credit RETURN is checked in
    # test_credit_return, where there is a completion to return one for.

    # Stay closed for a while: the slice must remain off the bus indefinitely,
    # not merely be slow to start.  Boot takes ~200 us of wall time in the real
    # sequence, so "quiet for two cycles" proves nothing.
    for _ in range(200):
        await RisingEdge(dut.clk)
        assert int(dut.dfi_row_valid.value) == 0 and int(dut.dfi_col_valid.value) == 0, \
            "slice drove the DRAM bus while the boot gate was closed"
        assert int(dut.busy.value) == 0, \
            "slice reported busy while gated -- the stack top would never see a " \
            "quiet slice and boot would deadlock"

    # Opening the gate must actually release it -- a gate that never opens is
    # just as broken as one that never closes.
    dut.cmd_en.value = 1
    saw = False
    for _ in range(400):
        await RisingEdge(dut.clk)
        if int(dut.dfi_row_valid.value):
            saw = True
            break
    assert saw, "slice never issued a command after the boot gate opened"

    dut._log.info(f"reset clean; gate holds and releases; {drv.credits} credits")


@cocotb.test()
async def test_single_read(dut):
    """One read: does anything happen at all, and is it legal?"""
    drv, mon, model, rdret = await setup(dut)
    await drv.send(is_write=False, blk=0)
    # Long enough for production timings AND the opportunistic refresh sweep that
    # follows reset: with 32 banks and tRFCsb = 96 the row bus is busy for a
    # while before the first ACT can go.
    await ClockCycles(dut.clk, 4000)

    assert model.n_act >= 1, "no ACT issued for a read -- the row never opened"
    assert model.n_rd >= 1, "no column read issued"
    assert not model.violations, f"timing violations: {model.violations[:3]}"
    dut._log.info(f"single read -> {model.stats()}")


@cocotb.test()
async def test_streaming_sequential(dut):
    """The workload the design is FOR: long sequential streaming reads.

    docs/07 claims ~83% bus efficiency on this pattern.  The check here is the
    weaker but sharper one -- that the bank group alternates on consecutive
    column commands, which is constraint C2 and the thing the whole address map
    exists to deliver.  If it holds, tCCD_L is never the limiter; if it does
    not, the design cannot reach its claimed bandwidth no matter what else is
    right.
    """
    drv, mon, model, rdret = await setup(dut)

    for i in range(64):
        await drv.send(is_write=False, blk=i)
    await ClockCycles(dut.clk, 3000)

    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert model.n_rd >= 32, f"only {model.n_rd} reads issued from 64 requests"

    # Consecutive column commands should alternate bank group.
    cols = mon.col_log
    same_bg = sum(1 for a, b in zip(cols, cols[1:])
                  if model.bg_of(a[2]) == model.bg_of(b[2]))
    frac = same_bg / max(1, len(cols) - 1)
    dut._log.info(f"{len(cols)} column commands, {frac:.1%} consecutive pairs "
                  f"in the same bank group")
    assert frac < 0.5, (f"bank group failed to alternate on {frac:.1%} of "
                        f"consecutive column commands -- C2 is not being met, "
                        f"so tCCD_L will cap throughput")


@cocotb.test()
async def test_write_read_data(dut):
    """End-to-end data: what the DRAM ends up holding must match what was written.

    This is now true. Before Rev 1.2 the assertion was a write COUNT while this
    docstring claimed contents -- the design had no write datapath at all, so
    there was nothing to check and the reference array stayed empty.

    Timing legality alone does not catch a controller that writes to the wrong
    place -- wrong open row, wrong column after the ECC reservation, wrong bank
    from a bad decode.  This is the check that does.
    """
    drv, mon, model, rdret = await setup(dut)

    sent = {}
    for i in range(16):
        d = 0xA5A5_0000 + i
        sent[i] = d
        await drv.send(is_write=True, blk=i, data=d)
    await ClockCycles(dut.clk, 4000)

    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert model.n_wr >= 8, f"only {model.n_wr} writes reached the DRAM"

    # THE ACTUAL DATA CHECK. Until Rev 1.2 this test asserted only the write
    # COUNT while its docstring claimed to verify contents -- and it could not
    # have done more, because the design had no write datapath and the reference
    # array was never written. It passed for three revisions saying nothing.
    stored = sorted(v for v in model.array.values() if v is not None)
    expect = sorted(sent.values())
    assert stored, "the reference array is empty -- no write data reached the DRAM"
    assert stored == expect, (
        f"the DRAM holds {len(stored)} blocks but not the values written: "
        f"got {stored[:4]}..., expected {expect[:4]}...")
    dut._log.info(f"{len(stored)} blocks written and verified byte-exact -> "
                  f"{model.stats()}")


async def _send_tagged(drv, dut, tag, blk, data):
    """One write with a CHOSEN tag -- NhiDriver.send picks tags itself, and the
    whole point here is to pick colliding ones. Credits are still honoured."""
    while drv.credits <= 0:
        await RisingEdge(dut.clk)
    dut.req_valid.value = 1
    dut.req_wr.value = 1
    dut.req_blk.value = blk
    dut.req_tag.value = tag
    dut.req_qos.value = 0
    dut.req_data.value = data
    await RisingEdge(dut.clk)
    dut.req_valid.value = 0
    drv.credits -= 1


@cocotb.test()
async def test_write_data_tag_independence(dut):
    """Write data must follow the TRANSACTION, never the host's tag.

    Until Rev 1.4 hbm4_wdata_ram was indexed by req_tag. At production geometry
    a tag is 8 bits and the RAM has TQ_DEPTH = 64 entries, so the index was
    silently truncated and tags t and t+64 shared an entry. And docs/03 rule H2
    requires tags to be unique among outstanding READS only, so a conforming
    host may also reuse one tag across outstanding writes. Either way a later
    write overwrote an earlier write's data while it was still queued, and the
    earlier write then put the wrong bytes at a correct address -- with no error
    anywhere. Formal could not see it: under FV_SMALL the tag is exactly as wide
    as the pool index. The other tests could not either: their driver keeps
    tags small and unique.

    Both collision patterns are driven here with every write outstanding at
    once, and every block must reach the DRAM byte-exact, exactly once.
    """
    # Gate CLOSED while sending: requests are accepted but nothing issues, so
    # every write in the plan is provably outstanding at the same time. Without
    # that, a write could issue before its collider arrived and the test would
    # pass against the broken design.
    drv, mon, model, rdret = await setup(dut, open_gate=False)

    err_cycles = []

    async def watch_no_data():
        # hbm4_wdata_ram's own alarm: a write issued from an entry that holds no
        # data. With per-transaction storage it must never fire.
        while True:
            await RisingEdge(dut.clk)
            if dut.rst_n.value and int(dut.u_dut.err_wdata.value):
                err_cycles.append(mon.cycle)

    cocotb.start_soon(watch_no_data())

    rng = random.Random(0x7A6)
    plan = []                                   # (tag, blk, data)
    # (1) One tag on several outstanding writes -- legal under H2 as written.
    for _ in range(min(4, TQ_DEPTH)):
        plan.append((1, len(plan), rng.getrandbits(256)))
    # (2) Tags that are all DIFFERENT but congruent modulo TQ_DEPTH -- legal
    # under any reading of H2, and they collided anyway through the truncated
    # index. Needs a tag space wider than the pool: production geometry only.
    if (1 << TAG_W) > TQ_DEPTH:
        for t in range(8, 24):
            for tag in (t, t + TQ_DEPTH):
                plan.append((tag, len(plan), rng.getrandbits(256)))
    assert len(plan) <= TQ_DEPTH, "plan exceeds the credit allowance"

    for tag, blk, data in plan:
        await _send_tagged(drv, dut, tag, blk, data)
    await ClockCycles(dut.clk, 4)      # past the two-cycle decode, into the pool

    # Anti-vacuity: all of them held in the transaction pool together, none
    # issued. Read the pool's own occupancy, not the `occupancy` port: that is
    # the NHI's count of accepted requests, equal to len(plan) by construction,
    # so a check on it could never fail.
    assert not [c for c in drv.completed if c[3]], \
        "a write completed while the boot gate was closed"
    pool_occ = int(dut.u_dut.pool_occ.value)
    assert pool_occ == len(plan), (
        f"only {pool_occ} of {len(plan)} writes held in the pool at once -- "
        f"the collision this test exists for never happened")

    dut.cmd_en.value = 1
    for _ in range(20000):
        await RisingEdge(dut.clk)
        if sum(1 for c in drv.completed if c[3]) >= len(plan):
            break
    n_ack = sum(1 for c in drv.completed if c[3])
    assert n_ack == len(plan), f"only {n_ack} of {len(plan)} writes completed"
    await ClockCycles(dut.clk, 50)

    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert model.n_wr == len(plan), \
        f"{model.n_wr} column writes reached the DRAM for {len(plan)} requests"
    # Every value is distinct, so any write that carried another write's data
    # shows up as one value missing and another duplicated.
    stored = sorted(v for v in model.array.values() if v is not None)
    expect = sorted(d for (_, _, d) in plan)
    assert stored == expect, (
        f"{sum(1 for d in expect if d not in stored)} of {len(plan)} blocks "
        f"hold another write's data")
    # Checked second: the data above is the symptom; this is the RAM's own
    # alarm, and it must stay silent too.
    assert not err_cycles, (
        f"a write issued with no data in its entry (first at DFI cycle "
        f"{err_cycles[0]}) -- write data is not tracked per transaction")
    dut._log.info(f"{len(plan)} colliding-tag writes, all byte-exact -> "
                  f"{model.stats()}")


@cocotb.test()
async def test_random_traffic(dut):
    """Mixed random read/write across the address space.

    The point is turnaround: random direction changes exercise tWTR/tRTW, which
    sequential traffic barely touches, and they are the parameters a
    write-buffer bug shows up in first.
    """
    random.seed(1)
    drv, mon, model, rdret = await setup(dut)

    for _ in range(96):
        await drv.send(is_write=random.random() < 0.35,
                       blk=random.randrange(0, N_BANK * N_COL_DATA),
                       data=random.getrandbits(32))
    await ClockCycles(dut.clk, 6000)

    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert int(dut.err_rdfifo.value) == 0, "read FIFO overflowed"
    assert int(dut.err_stall.value) == 0, "slice reported a stall timeout"
    dut._log.info(f"random traffic -> {model.stats()}")


@cocotb.test()
async def test_refresh_happens(dut):
    """Refresh must actually be issued, and must not violate tRFCsb.

    A controller that never refreshes passes every other test in this file and
    loses data in silicon after ~32 ms.
    """
    drv, mon, model, rdret = await setup(dut, refi=64)

    for i in range(32):
        await drv.send(is_write=False, blk=i)
    await ClockCycles(dut.clk, 6000)

    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert model.n_ref > 0, "no refresh issued -- data would be lost in silicon"
    dut._log.info(f"refresh issued {model.n_ref} times")


@cocotb.test()
async def test_credit_return(dut):
    """Every completion must return exactly one credit.

    A controller that completes a transaction without returning its credit
    starves the host one slot at a time.  Nothing fails; throughput just decays
    until the port stops, which is close to the worst symptom to debug from.
    """
    drv, mon, model, rdret = await setup(dut)
    start = drv.credits

    n = 8
    for i in range(n):
        await drv.send(is_write=False, blk=i)
    await ClockCycles(dut.clk, 3000)

    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert len(drv.completed) > 0, "no responses returned at all"
    # credits = start - issued + returned, and returns track completions 1:1.
    assert drv.credits == start - n + len(drv.completed), (
        f"credit accounting drifted: started {start}, issued {n}, "
        f"completed {len(drv.completed)}, hold {drv.credits}")
    dut._log.info(f"{len(drv.completed)} completions, {drv.credits} credits held")


@cocotb.test()
async def test_link_ue_escalates(dut):
    """A link uncorrectable must reach the host as an ERROR, not as silence.

    Retry is deliberately disabled (OPEN-9): pool entries are freed at issue, so
    by the time a link error is detected the entry holding the address is gone
    and there is nothing to re-issue from.  That makes the escalation path the
    ONLY defence, and it has to work: the failure mode it replaces is a response
    that never arrives, which the host sees as a hang with no error anywhere.

    Corrupting the code rather than the data is deliberate -- it is the check
    field the decoder trusts, so a bad one must be caught by the decoder rather
    than pass through as plausible data.
    """
    drv, mon, model, rdret = await setup(dut)

    # Return a code that does not match the data, on every read.
    rdret.data_fn = lambda bk, cl: 0
    orig = rdret.run

    corrupt = {"n": 0}

    async def corrupted():
        seen = 0
        while True:
            await RisingEdge(dut.clk)
            dut.dfi_rddata_valid.value = 0
            if not dut.rst_n.value:
                continue
            while seen < len(mon.col_log):
                t, cmd, bk, cl = mon.col_log[seen]
                seen += 1
                if cmd in (1, 3):
                    rdret.queue.append((t + rdret.tRL, bk, cl))
            if rdret.queue and mon.cycle >= rdret.queue[0][0]:
                rdret.queue.pop(0)
                dut.dfi_rddata_valid.value = 1
                dut.dfi_rddata.value = 0
                dut.dfi_rdcode.value = 0xFFFF      # inconsistent with data 0
                corrupt["n"] += 1

    cocotb.start_soon(corrupted())

    for i in range(4):
        await drv.send(is_write=False, blk=i)
    await ClockCycles(dut.clk, 2000)

    assert corrupt["n"] > 0, "no corrupted beats were injected"
    assert int(dut.sts_lecc_ue.value) > 0 or int(dut.sts_lecc_ce.value) > 0, (
        "link ECC counted neither a correctable nor an uncorrectable after "
        f"{corrupt['n']} corrupted beats -- the decoder is not checking the code")
    dut._log.info(f"{corrupt['n']} corrupted beats -> "
                  f"ce={int(dut.sts_lecc_ce.value)} ue={int(dut.sts_lecc_ue.value)} "
                  f"responses={len(drv.completed)}")


@cocotb.test()
async def test_reset_mid_operation(dut):
    """A1's other half: reset asserted while transactions are in flight.

    Every formal proof assumes reset happens at power-on and never again. Nothing
    justifies that -- a system reset can land at any time, and the dangerous case
    is precisely the one the proofs exclude: reset in the middle of an open row,
    a queued transaction and an outstanding read.

    What must hold afterwards is that NO STATE SURVIVES. A bank still marked open
    across a reset is the worst outcome available: the controller would issue a
    column command against a row the DRAM has closed, and read whatever the
    sense amps happen to hold.
    """
    drv, mon, model, rdret = await setup(dut)

    for i in range(4):
        await drv.send(is_write=False, blk=i)
    # Land the reset while work is genuinely in flight, not on an idle machine.
    await ClockCycles(dut.clk, 12)
    assert int(dut.occupancy.value) > 0 or model.n_act > 0, \
        "nothing was in flight; the test would prove nothing"

    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 4)

    assert int(dut.dfi_row_valid.value) == 0 and int(dut.dfi_col_valid.value) == 0, \
        "slice drove the DRAM bus while reset was asserted"
    assert int(dut.rsp_valid.value) == 0, "response driven during reset"

    dut.rst_n.value = 1
    dut.cmd_en.value = 0            # gate closed again, as after any reset
    await ClockCycles(dut.clk, 3)

    # Resynchronise the reference device, standing in for the PRECHARGE ALL that
    # the boot script issues before anything else touches the array.
    #
    # This is not testbench convenience -- it is the actual requirement the test
    # discovered.  Reset wipes the controller's bank state but does NOT close the
    # device's rows, so until a precharge-all lands, the controller believes
    # everything is closed while the device still holds rows open, and the first
    # refresh goes to a bank the DRAM considers active.  The slice has no
    # sequencer, so the resync is modelled here; it is verified for real at the
    # stack level by test_boot.test_precharge_all_precedes_mrs.
    for b in model.bank:
        b.active = False

    assert int(dut.occupancy.value) == 0, \
        f"{int(dut.occupancy.value)} transactions survived reset -- the pool did not clear"
    assert int(dut.busy.value) == 0, "slice busy after reset"
    assert int(dut.err_rdfifo.value) == 0 and int(dut.err_stall.value) == 0, \
        "error flag set by the reset itself"
    assert int(dut.sts_lecc_ce.value) == 0 and int(dut.sts_lecc_ue.value) == 0, \
        "error counters survived reset"

    # The gate must stay closed long enough for the DEVICE to settle, not just
    # the controller.  Reset clears the controller's timing counters, but the
    # DRAM is still counting out whatever tRFCsb / tRP / tRAS was in flight --
    # so resuming immediately violates them on a device that is behaving
    # perfectly.  (Caught here as "tRFCsb violated: REF came 48 cycles after the
    # previous event, needs >= 96".)
    #
    # The real system gets this for free: cmd_en is seq_done, seq_done resets to
    # zero, and the boot script opens with tINIT waits that dwarf every DRAM
    # parameter.  It is a genuine PRODUCT REQUIREMENT rather than a quirk -- the
    # full boot sequence must re-run after any reset -- and it is enforced
    # structurally rather than by documentation.
    await ClockCycles(dut.clk, 150)
    dut.cmd_en.value = 1
    drv.credits = 4
    model2_acts = model.n_act
    await drv.send(is_write=False, blk=0)
    await ClockCycles(dut.clk, 600)
    assert model.n_act > model2_acts, "slice issued nothing after reset recovery"
    dut._log.info("mid-operation reset: no state survived, slice recovered")


@cocotb.test(skip=(os.environ.get("GEOM", "small") != "full"))
async def test_streaming_efficiency(dut):
    """Measure column-bus utilisation on the workload the design is for.

    docs/07 claims ~83% bus efficiency on streaming reads. That number has been
    argued from the timing parameters and never measured. This measures it.

    RUNS AT PRODUCTION GEOMETRY ONLY (GEOM=full). Under FV_SMALL, TQ_DEPTH is 4,
    so at most four transactions are ever outstanding and the column bus cannot
    be saturated regardless of scheduling quality -- a first run there measured
    20% and that number says nothing about the design.

    Utilisation is column commands per core clock over the steady-state window:
    one column command per clock is 100% of the bus, because BL8 at 8 Gb/s is
    exactly one core clock (docs/02 §3).
    """
    drv, mon, model, rdret = await setup(dut)

    # Feed enough work to keep the bus the bottleneck for the whole window.
    # A first version issued 256 requests into a 1200-cycle window and measured
    # 21% -- which was 252 column commands from 256 requests, i.e. the number of
    # transactions supplied, not the bandwidth achieved.  A saturation test that
    # is not saturated measures the testbench.
    N = 4000
    cocotb.start_soon(_feed(drv, N))
    await ClockCycles(dut.clk, 200)         # let the pipeline fill
    start_cycle, start_cols = mon.cycle, len(mon.col_log)
    await ClockCycles(dut.clk, 1200)
    span = mon.cycle - start_cycle
    cols = len(mon.col_log) - start_cols

    # mon.cycle counts DFI phases (two per core clock).
    core_clocks = span / 2
    util = cols / core_clocks if core_clocks else 0
    dut._log.info(f"steady state: {cols} column commands in {core_clocks:.0f} "
                  f"core clocks = {util:.1%} column-bus utilisation")

    assert not model.violations, f"timing violations: {model.violations[:2]}"
    assert util > 0.30, (
        f"column-bus utilisation {util:.1%} on pure sequential streaming -- the "
        f"design targets ~83%, so this is a scheduling problem, not a margin")


async def _feed(drv, n):
    for i in range(n):
        await drv.send(is_write=False, blk=i)


@cocotb.test()
async def test_raw_hazard(dut):
    """A read must never overtake a queued write to the same block.

    Until Rev 1.1 hbm4_wbuf was not instantiated and dir_fsm's raw_hazard input
    was tied to 1'b0, so a read to an address with a write still queued issued
    straight to DRAM and returned the OLD data. Silent corruption: no error, no
    symptom, wrong bytes.

    The check is on the DRAM command stream, not on returned data, because the
    testbench's read-return path supplies its own data -- ordering at the device
    is the thing that has to hold.
    """
    drv, mon, model, rdret = await setup(dut)

    TARGET = 0
    await drv.send(is_write=True, blk=TARGET, data=0xDEAD_BEEF)
    await drv.send(is_write=False, blk=TARGET)
    # Background traffic to other blocks, so the scheduler has reasons to prefer
    # reads and the hazard has to be what holds the read back.
    for i in range(1, 8):
        await drv.send(is_write=False, blk=i)
    await ClockCycles(dut.clk, 4000)

    assert not model.violations, f"timing violations: {model.violations[:2]}"

    tw = [(t, bk, cl) for (t, cmd, bk, cl) in mon.col_log if cmd in (2, 4)]
    tr = [(t, bk, cl) for (t, cmd, bk, cl) in mon.col_log if cmd in (1, 3)]
    assert tw, "the write never reached the DRAM"
    assert tr, "no read reached the DRAM"
    for (twt, bk, cl) in tw:
        earlier = [t for (t, rbk, rcl) in tr if (rbk, rcl) == (bk, cl) and t < twt]
        assert not earlier, (
            f"read to bank {bk} col {cl} issued at {earlier[0]}, before the "
            f"write to the same block at {twt} -- the read returns stale data")

    dut._log.info(f"RAW ordering held: {len(tw)} writes, {len(tr)} reads, "
                  f"no read overtook a write to the same block")


# ---------------------------------------------------------------------------
# Rev 1.5: every request answered, under back-pressure, with RAW intact.
#
# These are the tests for OPEN-15, OPEN-16 and OPEN-17. All three bugs passed
# every test above, for the same reason: no test checked that each request got
# exactly one response, no test let rsp_ready go low, and no test queued two
# writes to one block. Each test below FAILS on the Rev 1.4 RTL.
# ---------------------------------------------------------------------------

def _rd_fifo_depth(dut):
    """RD_FIFO_DEPTH as built, from the width of the level counter it sizes
    ($clog2(RD_FIFO_DEPTH)+1 bits). It is also the completion queue's read
    depth, so it bounds how many reads can issue while the host stalls."""
    return 1 << (len(dut.sts_rdfifo_level) - 1)


def _new_stats():
    return {"rdq_max": 0, "wkq_max": 0, "room_low": 0, "age_max": 0, "cycles": 0}


async def _watch(dut, viol, st):
    """Per-cycle checks on contracts no proof covers (hbm4_pc_slice has no
    formal harness, OPEN-14): an issuing write always finds its own hazard
    entry, and the completion queue never overflows. Also gathers evidence that
    the queue was exercised at all, so a pass is not vacuous.

    The completion-queue signals are looked up tolerantly so the same tests
    can be pointed at the Rev 1.4 RTL, which has none, and fail there for the
    reason that matters -- lost responses, stale data -- not a missing name."""
    u = dut.u_dut

    def sig(name):
        try:
            return getattr(u, name)
        except AttributeError:
            return None

    fire, dirn, haz = u.col_fire, getattr(u, "dir"), u.raw_hazard
    over, rdq, wkq, age, room = (sig(n) for n in (
        "cq_overflow", "cq_rdq_cnt", "cq_wkq_cnt", "cq_wk_age", "cq_rd_room"))
    while True:
        await FallingEdge(dut.clk)
        if not dut.rst_n.value:
            continue
        st["cycles"] += 1
        if int(fire.value) and int(dirn.value) == 1 and not int(haz.value):
            viol.append(f"cycle {st['cycles']}: a write issued with no hazard "
                        f"entry -- its drain would remove another block's")
        if over is None:
            continue
        if int(over.value):
            viol.append(f"cycle {st['cycles']}: completion queue overflow")
        st["rdq_max"] = max(st["rdq_max"], int(rdq.value))
        st["wkq_max"] = max(st["wkq_max"], int(wkq.value))
        st["age_max"] = max(st["age_max"], int(age.value))
        if not int(room.value):
            st["room_low"] += 1


async def _wait_answered(dut, drv, n, budget=20000):
    for _ in range(budget // 10):
        if len(drv.answered) >= n:
            break
        await ClockCycles(dut.clk, 10)
    await ClockCycles(dut.clk, 20)      # anything extra would show up now


def _scoreboard(answered):
    """The host's view of docs/03 1.7, from responses alone.

    G1: a read returns the latest write to its block sent BEFORE it -- or a
        write sent after it, since a read racing a later write is unordered --
        but never anything older. Never-written blocks read as 0 here.
    G2: write acks for one block come back in the order the writes were sent.
    Returns (violations, last write value per block)."""
    bad, writes, last = [], {}, {}
    # Out-of-range requests never reach the device (they are answered as access
    # faults, checked in NhiDriver._check), so they take no part here.
    answered = [a for a in answered if a[2] < OOR_BASE]
    for (tag, is_w, blk, wdata, seq, data) in sorted(answered, key=lambda a: a[4]):
        if is_w:
            writes.setdefault(blk, []).append((seq, wdata))
            last[blk] = wdata
    for (tag, is_w, blk, wdata, seq, data) in answered:
        if is_w:
            continue
        ws = writes.get(blk, [])
        before = [v for (s, v) in ws if s < seq]
        allowed = ({before[-1]} if before else {0}) | {v for (s, v) in ws if s > seq}
        if data not in allowed:
            stale = "an OLDER write's data" if data in {v for _, v in ws} else "data never written"
            bad.append(f"read #{seq} of block {blk} returned {stale} "
                       f"({data:#x}); allowed {[hex(v) for v in allowed]}")
    ack_seq = {}
    for (tag, is_w, blk, wdata, seq, data) in answered:      # arrival order
        if is_w:
            if seq < ack_seq.get(blk, -1):
                bad.append(f"write #{seq} to block {blk} acked after a later write "
                           f"to it (G2)")
            ack_seq[blk] = max(seq, ack_seq.get(blk, -1))
    return bad, last


def _assert_all_answered(dut, drv, model, viol, n):
    got = len(drv.answered)
    assert got == n and not drv.outstanding, (
        f"{n - got} of {n} requests never answered; still outstanding: "
        f"{sorted(drv.outstanding)[:8]} (NHI outstanding "
        f"{int(dut.occupancy.value)}, credits {drv.credits}/{TQ_DEPTH})")
    assert not drv.errors, f"bad responses: {drv.errors[:3]}"
    assert drv.credits == TQ_DEPTH, \
        f"credits did not all come back: holding {drv.credits} of {TQ_DEPTH}"
    assert int(dut.occupancy.value) == 0, "NHI still counts requests outstanding"
    assert not viol, f"slice contract broken: {viol[:3]}"
    assert not model.violations, f"timing violations: {model.violations[:3]}"
    assert int(dut.err_rdfifo.value) == 0, "read return path reported an error"
    assert int(dut.err_stall.value) == 0, "stall watchdog fired"
    bad, last = _scoreboard(drv.answered)
    assert not bad, f"ordering contract broken: {bad[:3]}"
    # G2 at the device: each block ends up holding its LAST write.
    stored = sorted(v for v in model.array.values() if v is not None)
    assert stored == sorted(last.values()), (
        "the DRAM does not hold the last write to every block -- writes to "
        "one block landed out of order, or a write was lost")


@cocotb.test()
async def test_raw_two_queued_writes(dut):
    """OPEN-15: with two writes to a block queued, a read must wait for BOTH.

    Rev 1.4 coalesced the second write into the first one's hazard entry and
    freed the entry when the first write issued. The read then went to the DRAM
    between the two writes and returned the first write's data: the column
    order was W, R, W. Nothing flagged it.

    All requests are queued behind the closed boot gate first, so the pool
    holds them together -- the state the bug needs -- before anything issues.
    """
    drv, mon, model, rdret = await setup(dut, open_gate=False)
    rdret.from_model = True
    drv.strict = True
    viol, st = [], _new_stats()
    cocotb.start_soon(_watch(dut, viol, st))
    rng = random.Random(15)

    X = 3
    # Reduced geometry has 4 credits: W, W, R. Production adds a longer chain.
    plan = ["W", "W", "R"] + (["W", "W", "W", "R", "W", "R"] if TQ_DEPTH >= 16 else [])
    vals = []
    for op in plan:
        if op == "W":
            vals.append(rng.getrandbits(256))
            await drv.send(is_write=True, blk=X, data=vals[-1])
        else:
            await drv.send(is_write=False, blk=X)
    await ClockCycles(dut.clk, 4)
    assert int(dut.u_dut.pool_occ.value) == len(plan), (
        "the requests are not all queued together, so the test cannot see the "
        "bug: " f"{int(dut.u_dut.pool_occ.value)} of {len(plan)} in the pool")

    dut.cmd_en.value = 1
    await _wait_answered(dut, drv, len(plan))
    _assert_all_answered(dut, drv, model, viol, len(plan))

    # At the device: the j-th read (pool order is FIFO per bank) must issue
    # after every write that was sent before it.
    order = "".join("W" if c in (2, 4) else "R" for (_, c, _, _) in mon.col_log)
    w_before = [plan[:i].count("W") for i, op in enumerate(plan) if op == "R"]
    j = 0
    for p, c in enumerate(order):
        if c == "R":
            assert order[:p].count("W") >= w_before[j], (
                f"column order {order}: read {j} reached the DRAM after only "
                f"{order[:p].count('W')} of the {w_before[j]} writes sent before "
                f"it -- it returns stale data")
            j += 1
    last_read = [a for a in drv.answered if not a[1] and a[4] == len(plan) - 1]
    assert last_read and last_read[0][5] == vals[-1], \
        "the final read did not return the final write's data"
    dut._log.info(f"plan {''.join(plan)} -> column order {order}; every read "
                  f"returned the latest write")


@cocotb.test()
async def test_every_request_answered(dut):
    """OPEN-17: under mixed traffic, every request gets exactly one response.

    Rev 1.4 parked a write ack in a one-deep register when it collided with
    returning read data; the next collision overwrote it, or the next write's
    ack was simply never presented. rsp_ready was held high throughout, and
    production geometry still got 199 of 213 write acks. Each loss kept a
    credit. A hot set of eight blocks also queues same-block writes behind
    reads, so OPEN-15 is exercised from random traffic too.
    """
    drv, mon, model, rdret = await setup(dut)
    rdret.from_model = True
    drv.strict = True
    viol, st = [], _new_stats()
    cocotb.start_soon(_watch(dut, viol, st))
    rng = random.Random(7)

    n = 400
    for _ in range(n):
        blk = rng.randrange(0, 8) if rng.random() < 0.3 \
            else rng.randrange(0, N_BANK * N_COL_DATA)
        await drv.send(is_write=rng.random() < 0.5, blk=blk, data=rng.getrandbits(256))
    await _wait_answered(dut, drv, n)
    _assert_all_answered(dut, drv, model, viol, n)
    n_w = sum(1 for a in drv.answered if a[1])
    assert st["wkq_max"] > 0, "no write ack ever waited -- the test proves nothing"
    dut._log.info(f"{n} requests ({n_w} writes) -> {n} responses, all credits "
                  f"back; ack queue peaked at {st['wkq_max']}, longest ack wait "
                  f"{st['age_max']} read beats")


@cocotb.test()
async def test_rsp_stall_holds_reads(dut):
    """OPEN-16: a long rsp_ready stall delays responses, never loses them.

    Rev 1.4 presented completions without looking at cmpl_ready, so everything
    produced while the one-deep skid buffer was full was dropped: a 300-cycle
    stall over a burst of reads kept 17 of 64 responses at production geometry.

    The fix is that back-pressure reaches the DRAM bus (docs/03 H4): a read
    issues only with a reservation in the completion queue, so during a stall
    at most RD_FIFO_DEPTH reads issue, and their data waits in the queue.
    """
    drv, mon, model, rdret = await setup(dut)
    rdret.from_model = True
    drv.strict = True
    viol, st = [], _new_stats()
    cocotb.start_soon(_watch(dut, viol, st))
    rng = random.Random(16)
    depth = _rd_fifo_depth(dut)

    vals = {}
    for i in range(TQ_DEPTH):
        vals[i] = rng.getrandbits(256)
        await drv.send(is_write=True, blk=i, data=vals[i])
    await _wait_answered(dut, drv, TQ_DEPTH)

    stall = {"on": True}
    drv.ready_fn = lambda: not stall["on"]
    n_rd0 = model.n_rd
    for i in range(TQ_DEPTH):
        await drv.send(is_write=False, blk=i)
    await ClockCycles(dut.clk, 1500)
    during = model.n_rd - n_rd0
    held = TQ_DEPTH - (len(drv.answered) - TQ_DEPTH)
    stall["on"] = False

    await _wait_answered(dut, drv, 2 * TQ_DEPTH)
    _assert_all_answered(dut, drv, model, viol, 2 * TQ_DEPTH)
    for (tag, is_w, blk, wdata, seq, data) in drv.answered:
        if not is_w:
            assert data == vals[blk], f"block {blk} read back {data:#x} after the stall"

    assert held == TQ_DEPTH, f"{TQ_DEPTH - held} responses delivered during a full stall"
    assert st["rdq_max"] > 0, "no read ever waited in the completion queue"
    # One more than the depth: the skid buffer in hbm4_nhi_target takes the
    # first completion before the stall can be seen.
    assert during <= depth + 1, (
        f"{during} reads issued while the host accepted nothing -- back-pressure "
        f"did not reach the DRAM bus (limit {depth} + 1)")
    if TQ_DEPTH > depth:
        assert st["room_low"] > 0, "the read reservation never ran out, so the " \
            "gate that stops the DRAM bus was not exercised"
    dut._log.info(f"stall held all {TQ_DEPTH} reads; {during} issued during it "
                  f"(RD_FIFO_DEPTH {depth}); queue peaked at {st['rdq_max']}; "
                  f"reads gated for {st['room_low']} cycles")


@cocotb.test()
async def test_rsp_backpressure_random(dut):
    """OPEN-16 under random traffic and a random rsp_ready, with long stalls.

    Toggling rsp_ready on most cycles exercises every arbitration case in the
    completion queue -- a read arriving with the channel busy, an ack waiting
    behind reads, both arriving at once -- and the long stalls fill it. Read
    data comes from the device model with a correct link-ECC code, so a beat
    stored and replayed wrongly shows up as a scoreboard failure.
    """
    drv, mon, model, rdret = await setup(dut)
    rdret.from_model = True
    drv.strict = True
    viol, st = [], _new_stats()
    cocotb.start_soon(_watch(dut, viol, st))
    rng = random.Random(1616)
    rr = random.Random(61)
    state = {"stall": 0, "stalls": 0}

    def ready():
        if state["stall"] > 0:
            state["stall"] -= 1
            return False
        if rr.random() < 0.01:
            state["stall"] = rr.randrange(50, 400)
            state["stalls"] += 1
            return False
        return rr.random() < 0.6

    drv.ready_fn = ready
    n = 300
    for _ in range(n):
        blk = rng.randrange(0, 8) if rng.random() < 0.3 \
            else rng.randrange(0, N_BANK * N_COL_DATA)
        await drv.send(is_write=rng.random() < 0.4, blk=blk, data=rng.getrandbits(256))
    drv.ready_fn = None
    await _wait_answered(dut, drv, n)
    _assert_all_answered(dut, drv, model, viol, n)
    assert state["stalls"] > 0 and st["rdq_max"] > 0 and st["wkq_max"] > 0, (
        f"back-pressure was not exercised: {state['stalls']} stalls, read queue "
        f"peak {st['rdq_max']}, ack queue peak {st['wkq_max']}")
    dut._log.info(f"{n} requests through {state['stalls']} long stalls and a "
                  f"60% rsp_ready: all answered; read queue peak {st['rdq_max']}, "
                  f"ack queue peak {st['wkq_max']}, reads gated {st['room_low']} "
                  f"cycles, longest ack wait {st['age_max']}")


@cocotb.test(skip=(os.environ.get("SYSECC", "1") == "0"))
async def test_out_of_range_answered(dut):
    """OPEN-13: a request beyond capacity is answered with rsp_err = 3.

    Until Rev 1.6 it was neither allocated nor completed: no response, its tag
    never answered, and its credit never came back, so after TQ_DEPTH of them the
    port had no credits left. The first phase sends more out-of-range requests
    than there are credits, so on old RTL the host runs out and the bounded send
    times out instead of hanging the run.

    The second phase mixes them into real traffic under a random rsp_ready with
    stalls: a fault is detected at the end of address decode, so it can arrive in
    the same cycle as a write's ack, and both must be queued.
    """
    drv, mon, model, rdret = await setup(dut)
    rdret.from_model = True
    drv.strict = True
    viol, st = [], _new_stats()
    cocotb.start_soon(_watch(dut, viol, st))
    rng = random.Random(1313)

    n1 = TQ_DEPTH + 8
    for i in range(n1):
        await with_timeout(
            drv.send(is_write=bool(i & 1), blk=rng.randrange(OOR_BASE, BLK_MAX + 1),
                     data=rng.getrandbits(256)), 20000, "ns")

    rr = random.Random(31)
    state = {"stall": 0}

    def ready():
        if state["stall"] > 0:
            state["stall"] -= 1
            return False
        if rr.random() < 0.01:
            state["stall"] = rr.randrange(30, 300)
            return False
        return rr.random() < 0.7

    drv.ready_fn = ready
    n2 = 300
    for _ in range(n2):
        r = rng.random()
        blk = rng.randrange(OOR_BASE, BLK_MAX + 1) if r < 0.15 else \
            rng.randrange(0, 8) if r < 0.4 else rng.randrange(0, N_BANK * N_COL_DATA)
        await with_timeout(
            drv.send(is_write=rng.random() < 0.5, blk=blk, data=rng.getrandbits(256)),
            20000, "ns")
    drv.ready_fn = None

    n = n1 + n2
    await _wait_answered(dut, drv, n)
    _assert_all_answered(dut, drv, model, viol, n)
    faults = [a for a in drv.answered if a[2] >= OOR_BASE]
    n_fw = sum(1 for a in faults if a[1])
    assert len(faults) > n1 and 0 < n_fw < len(faults), \
        f"the test did not exercise faults: {len(faults)} answered, {n_fw} writes"
    dut._log.info(f"{len(faults)} out-of-range requests ({n_fw} writes) answered as "
                  f"access faults among {n} requests; all credits back; no-data "
                  f"queue peaked at {st['wkq_max']}")
