"""cocotb environment for one HBM4 pseudo-channel slice.

Structure:
  NhiDriver    drives the host side, tracks credits, checks responses
  DfiMonitor   watches the DRAM side and feeds every command to DramModel
  Scoreboard   end-to-end data check: what the host reads is what it wrote

The DfiMonitor is where the independent timing checker actually bites.  Every
command the controller issues is replayed into the model on the cycle it is
issued, and the model raises on the first parameter violation -- so a scheduling
bug fails the test at the command that caused it, not thousands of cycles later
as corrupted data.
"""

import random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, FallingEdge, ClockCycles

from hbm4_dram_model import (DramModel, Timing, small_timing, TimingViolation,
                             ROW_NOP, COL_NOP, ROW_NAME, COL_NAME)
# The link-ECC encoder, written independently of the RTL (see its comment).
from sys_testbench import ecc_field

# Reduced geometry -- must match hbm4_pkg under -DFV_SMALL
import os

# Must track hbm4_pkg for the geometry the DUT was BUILT with.  A checker whose
# geometry disagrees with the device reports confident, wrong findings -- the
# same failure as using production timings against a reduced-config DUT.
if os.environ.get("GEOM", "small") == "full":
    N_BANK, N_BG, N_ROW, N_COL_DATA = 32, 4, 32768, 30
    N_COL_RAW = 32    # columns per row including the ECC ones (hbm4_pkg)
    TQ_DEPTH = 64
    TAG_W = 8
else:
    N_BANK, N_BG, N_ROW, N_COL_DATA = 8, 2, 8, 15
    N_COL_RAW = 16
    TQ_DEPTH = 4      # initial credits per NHI port (docs/03 §7)
    TAG_W = 2         # narrowed under FV_SMALL (hbm4_pkg)

# SYSECC=0 (sim/Makefile) builds with inline ECC off: no column is reserved for
# ECC, so every column holds data and no block address is out of range.
SYSECC = os.environ.get("SYSECC", "1") != "0"
if not SYSECC:
    N_COL_DATA = N_COL_RAW

# Width of one phase of dfi_col_addr: COL_W in hbm4_pkg, $clog2(N_COL_RAW).
# Until Rev 1.5 the monitor derived it from N_COL_DATA as
# (N_COL_DATA + 1).bit_length() - 1, which is right at reduced geometry (4) and
# one bit short at production (4, not 5). The reference model then folded
# columns 16-31 onto 0-15, so two different blocks shared one model location.
# Nothing noticed, because no slice test read data back until Rev 1.5's
# scoreboard -- which found it as "a read returned another block's data".
COL_W = (N_COL_RAW - 1).bit_length()

# Block addresses past the device's capacity (PC_BLK_W in hbm4_pkg; the decode's
# remainder covers N_ROW * N_COL_DATA blocks per bank, and the bank bits are the
# low log2(N_BANK)). Requests here decode out of range and are answered with
# rsp_err = 3 since Rev 1.6 (OPEN-13).
PC_BLK_W = 25 if os.environ.get("GEOM", "small") == "full" else 10
BLK_MAX = (1 << PC_BLK_W) - 1
OOR_BASE = ((N_ROW * N_COL_DATA) << (N_BANK.bit_length() - 1)) if SYSECC else BLK_MAX + 1


class DfiMonitor:
    """Replays the DFI command stream into the reference DRAM model.

    1:2 gearing: each core clock carries TWO DFI phases, and they are ordered --
    phase 0 precedes phase 1.  Feeding them in the wrong order, or as if they
    were simultaneous, would make tCCD_S look violated on legal back-to-back
    column commands.  The model is therefore ticked at DFI phase resolution.
    """

    def __init__(self, dut, model, log):
        self.dut, self.model, self.log = dut, model, log
        self.cycle = 0
        self.col_log = []          # (phase_cycle, cmd, bank, col)
        self.row_log = []
        # col_log index of a READ -> what the device held at that address when
        # the RD command issued (None if never written).  That is the value a
        # read returns, because a DRAM read samples the array at the command,
        # not when the data reaches the pins tRL later.
        self.rd_vals = {}

    async def run(self):
        while True:
            await RisingEdge(self.dut.clk)
            if not self.dut.rst_n.value:
                self.cycle += 2
                continue
            for ph in range(2):
                t = self.cycle + ph
                rv = (int(self.dut.dfi_row_valid.value) >> ph) & 1
                if rv:
                    cmd = self._sl(self.dut.dfi_row_cmd, ph, 3)
                    bk = self._sl(self.dut.dfi_row_bank, ph, N_BANK.bit_length() - 1)
                    rw = self._sl(self.dut.dfi_row_addr, ph, N_ROW.bit_length() - 1)
                    self.model.row_cmd(t, cmd, bk, rw)
                    self.row_log.append((t, cmd, bk, rw))
                cv = (int(self.dut.dfi_col_valid.value) >> ph) & 1
                if cv:
                    cmd = self._sl(self.dut.dfi_col_cmd, ph, 3)
                    bk = self._sl(self.dut.dfi_col_bank, ph, N_BANK.bit_length() - 1)
                    cl = self._sl(self.dut.dfi_col_addr, ph, COL_W)
                    # Hand the model the WRITE DATA the controller is actually
                    # driving. Without this the reference array is never written,
                    # and every "did the right data land" check is vacuous --
                    # which is exactly what test_write_read_data was before the
                    # write datapath existed.
                    wd = None
                    if cmd in (2, 4) and int(self.dut.dfi_wrdata_valid.value):
                        wd = int(self.dut.dfi_wrdata.value)
                    res = self.model.col_cmd(t, cmd, bk, cl, wdata=wd)
                    if cmd in (1, 3):
                        self.rd_vals[len(self.col_log)] = res
                    self.col_log.append((t, cmd, bk, cl))
            self.cycle += 2

    def pending_returns(self, cycle, tRL):
        """Read commands seen at `cycle`, due to return data at cycle + tRL."""
        return [(t + tRL, bk, cl) for (t, cmd, bk, cl) in self.col_log
                if cmd in (1, 3) and t + tRL == cycle]      # COL_RD, COL_RDA

    @staticmethod
    def _sl(sig, ph, w):
        """Extract phase `ph` from a packed [1:0][w-1:0] bus."""
        return (int(sig.value) >> (ph * w)) & ((1 << w) - 1)


class NhiDriver:
    """Host front-end driver with credit accounting.

    Credit is a promise: the controller asserts req_credit to say it can accept
    one more transaction.  Issuing without credit is the host violating the
    contract, so the driver never does it -- and a test that wedges here has
    found a controller that stopped returning credit, which is exactly the
    NHI outstanding-underflow bug formal caught.
    """

    def __init__(self, dut, log):
        self.dut, self.log = dut, log
        # The host starts with TQ_DEPTH credits and req_credit RETURNS them one
        # per completion -- it is not an initial grant.  Modelling it as a grant
        # (starting at zero and waiting to be given permission) deadlocks against
        # a perfectly correct controller, because nothing is ever completed to
        # return a credit for.  docs/03 §7.
        self.credits = TQ_DEPTH
        # Tags are kept unique across ALL outstanding transactions, which is
        # stricter than docs/03 rule H2 requires (reads only) and keeps every
        # response unambiguous to attribute. The pool issues by bank, not in
        # request order, so a tag is only reusable once its response is back.
        #
        # Write data does NOT depend on this. Until Rev 1.4 hbm4_wdata_ram was
        # indexed by tag and a reused tag overwrote a queued write's data; it is
        # now indexed by pool entry. test_write_data_tag_independence drives the
        # colliding patterns this driver avoids.
        self.free_tags = list(range(TQ_DEPTH))
        self.inflight = {}
        self.outstanding = {}
        self.completed = []
        self.next_tag = 0
        # rsp_ready policy: None holds it high; otherwise a zero-argument
        # callable, asked once per cycle, returning the value for that cycle.
        self.ready_fn = None
        # Strict response checking (opt-in, because _send_tagged-style tests
        # deliberately reuse tags): every response must answer exactly one
        # outstanding request, with the right kind (data for a read, wack for a
        # write).  Violations collect here; a test asserts the list is empty.
        self.strict = False
        self.errors = []
        self.answered = []          # strict mode: (tag, is_write, blk, wdata, rsp)
        self.n_sent = 0
        # Strict mode expects rsp_err = 3 (access fault) and no data for a block
        # at or past this address, and a clean response for everything else.
        self.oor_base = OOR_BASE

    async def credit_counter(self):
        while True:
            await RisingEdge(self.dut.clk)
            if not self.dut.rst_n.value:
                self.credits = TQ_DEPTH
                self.free_tags = list(range(TQ_DEPTH))
                continue
            if int(self.dut.req_credit.value):
                self.credits += 1

    async def send(self, is_write, blk, data=None):
        while self.credits <= 0:
            await RisingEdge(self.dut.clk)
        while not self.free_tags:
            await RisingEdge(self.dut.clk)
        tag = self.free_tags.pop(0)
        self.dut.req_valid.value = 1
        self.dut.req_wr.value = 1 if is_write else 0
        self.dut.req_blk.value = blk
        self.dut.req_tag.value = tag
        self.dut.req_qos.value = 0
        self.dut.req_data.value = data if (is_write and data is not None) else 0
        await RisingEdge(self.dut.clk)
        self.dut.req_valid.value = 0
        self.credits -= 1
        self.outstanding[tag] = (is_write, blk, data, self.n_sent)
        self.n_sent += 1
        return tag

    async def collect(self):
        """Record every response the host ACCEPTS: rsp_valid && rsp_ready.

        Sampled on the falling edge, where everything is stable, after driving
        rsp_ready for the rising edge that follows -- so "recorded" and "the
        DUT saw a handshake" are the same event.  Until Rev 1.5 this sampled
        rsp_valid alone; that is only a handshake while rsp_ready is tied high,
        and under back-pressure it counts one held response many times.
        """
        self.dut.rsp_ready.value = 1
        while True:
            await FallingEdge(self.dut.clk)
            if not self.dut.rst_n.value:
                continue
            r = 1 if self.ready_fn is None else int(bool(self.ready_fn()))
            self.dut.rsp_ready.value = r
            if r and int(self.dut.rsp_valid.value):
                tag = int(self.dut.rsp_tag.value)
                if tag not in self.free_tags:
                    self.free_tags.append(tag)
                rsp = (tag, int(self.dut.rsp_data.value),
                       int(self.dut.rsp_err.value), int(self.dut.rsp_wack.value))
                self.completed.append(rsp)
                if self.strict:
                    self._check(rsp)

    def _check(self, rsp):
        tag, data, err, wack = rsp
        exp = self.outstanding.pop(tag, None)
        if exp is None:
            self.errors.append(f"response for tag {tag} with nothing outstanding "
                               f"(duplicated or invented): {rsp}")
            return
        is_write, blk, wdata, seq = exp
        if bool(wack) != bool(is_write):
            self.errors.append(f"tag {tag}: a {'write' if is_write else 'read'} "
                               f"answered with wack={wack}")
        oor = self.oor_base is not None and blk >= self.oor_base
        if oor and err != 3:
            self.errors.append(f"tag {tag}: out-of-range block {blk:#x} answered with "
                               f"rsp_err={err}, not 3 (access fault)")
        elif not oor and err:
            self.errors.append(f"tag {tag}: rsp_err={err} on a clean link")
        if oor and data:
            self.errors.append(f"tag {tag}: an access fault carried data {data:#x}")
        self.answered.append((tag, is_write, blk, wdata, seq, data))


class ReadReturn:
    """Returns read data to the controller tRL after each column read.

    WITHOUT THIS NOTHING COMPLETES.  The controller issues the read, parks the
    transaction in the read-pointer FIFO, and waits for dfi_rddata_valid.  A
    testbench that only watches the command bus sees a perfectly healthy
    scheduler and a host that never gets an answer -- which is exactly what the
    first version did, and it looked like a controller deadlock.

    Data is returned as ZERO with a ZERO link-ECC code.  The codec is linear, so
    all-zero is a valid codeword and the return path stays clean; a test that
    wants to check data content sets `self.data_fn`, or sets `from_model` to
    return what the device held at the RD command, with a correct code.
    """

    def __init__(self, dut, monitor, tRL):
        self.dut, self.mon, self.tRL = dut, monitor, tRL
        self.queue = []
        self.returned = 0
        self.data_fn = None
        self.from_model = False

    async def run(self):
        seen = 0
        while True:
            await RisingEdge(self.dut.clk)
            self.dut.dfi_rddata_valid.value = 0
            if not self.dut.rst_n.value:
                continue
            # Newly observed reads join the queue with their due time.
            while seen < len(self.mon.col_log):
                t, cmd, bk, cl = self.mon.col_log[seen]
                if cmd in (1, 3):                     # COL_RD / COL_RDA
                    self.queue.append((t + self.tRL, bk, cl,
                                       self.mon.rd_vals.get(seen)))
                seen += 1
            if self.queue and self.mon.cycle >= self.queue[0][0]:
                entry = self.queue.pop(0)
                bk, cl = entry[1], entry[2]
                if self.data_fn:
                    data, code = self.data_fn(bk, cl), 0
                elif self.from_model:
                    val = entry[3] if len(entry) > 3 else None
                    data = val or 0
                    code = ecc_field(data)
                else:
                    data, code = 0, 0
                self.dut.dfi_rddata_valid.value = 1
                self.dut.dfi_rddata.value = data
                self.dut.dfi_rdcode.value = code
                self.returned += 1


async def setup(dut, refi=2000, rfm_en=0, open_gate=True):
    """Bring the slice up.  Returns (driver, monitor, model)."""
    cocotb.start_soon(Clock(dut.clk, 1, unit="ns").start())

    dut.rst_n.value = 0
    dut.req_valid.value = 0
    dut.req_wr.value = 0
    dut.req_blk.value = 0
    dut.req_tag.value = 0
    dut.req_qos.value = 0
    dut.req_data.value = 0
    dut.rsp_ready.value = 0
    dut.cfg_wr_hi.value = 24
    dut.cfg_wr_lo.value = 8
    dut.cfg_wr_burst.value = 16
    dut.cfg_wr_age_limit.value = 5000
    dut.cfg_wr_preempt.value = 0
    dut.cfg_refi_pb.value = refi
    dut.cfg_refi_phase.value = 0
    dut.cfg_rfm_thresh.value = 32
    dut.cfg_raa_imt.value = 4
    dut.cfg_rfm_en.value = rfm_en
    dut.cmd_en.value = 0        # boot gate closed; opened by setup() below
    dut.dfi_rddata_valid.value = 0
    dut.dfi_rddata.value = 0
    dut.dfi_rdcode.value = 0

    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)

    # Stand in for the stack's training sequencer.  In the real system cmd_en is
    # driven by hbm4_stack_top from boot_done; here the tests open it explicitly
    # so that "before training" and "after training" are both reachable states.
    if open_gate:
        dut.cmd_en.value = 1
        await ClockCycles(dut.clk, 1)

    # small_timing(), not Timing(): the DUT is built with -DFV_SMALL and is
    # configured with the reduced timing set.  See hbm4_dram_model.small_timing.
    tset = small_timing() if os.environ.get('GEOM','small') != 'full' else Timing()
    model = DramModel(N_BANK, N_BG, N_ROW, N_COL_DATA, tset, dut._log)
    drv = NhiDriver(dut, dut._log)
    mon = DfiMonitor(dut, model, dut._log)
    cocotb.start_soon(drv.credit_counter())
    cocotb.start_soon(drv.collect())
    rdret = ReadReturn(dut, mon, tset.tRL)
    cocotb.start_soon(mon.run())
    cocotb.start_soon(rdret.run())
    return drv, mon, model, rdret
