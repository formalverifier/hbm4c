// ---------------------------------------------------------------------------
// hbm4_cmpl_queue -- completion queueing between the controller core and the
// NHI response channel, so that back-pressure on rsp_ready stalls the DRAM bus
// instead of losing completions.
//
// WHY IT EXISTS (Rev 1.5).  Until Rev 1.4 the slice handed every completion to
// hbm4_nhi_target in the cycle it was produced, and never looked at
// cmpl_ready.  Neither completion source can be told to wait:
//
//   * a READ completes when its data comes back from the PHY, a fixed latency
//     after the column command, and the data is gone the cycle after;
//   * a WRITE completes when its column command issues.
//
// So a write that issued while read data was returning was parked in a
// one-deep register, which the next collision overwrote or simply bypassed --
// lost write acks under ordinary mixed traffic (OPEN-17).  And anything
// produced while the host held rsp_ready low was dropped outright (OPEN-16).
// Each loss also leaked the request's credit, so a port degraded until it
// stopped.
//
// THE STRUCTURE.  Two queues and a reservation counter.
//
//   no-data queue    write acks and (Rev 1.6) access faults: tag, wr, fault;
//                    WKQ_DEPTH deep (the slice uses TQ_DEPTH).  It cannot
//                    overflow: every queued entry belongs to a request whose
//                    credit has not come back yet, and the host only has
//                    TQ_DEPTH credits (docs/03 H1).
//   read queue       tag, data and status, RDQ_DEPTH deep.  It cannot overflow
//                    because a column read may only ISSUE while it can take a
//                    reservation (rd_room), and the reservation is held from
//                    issue until the completion is handed on.  Reads already in
//                    flight therefore always have somewhere to land, and when
//                    completions cannot drain, reads stop issuing.  That is
//                    the back-pressure docs/03 H4 and docs/02 6.2 describe:
//                    it reaches the DRAM bus, it does not lose data.
//
// The slice sizes the read queue at RD_FIFO_DEPTH, the bound the integrator
// already sets above the PHY's read round trip (docs/05 2.1 and 5).  With rsp_ready
// held high nothing waits in it, so the reservation limit is only the
// in-flight read count, and that limit does not throttle a PHY that meets the
// existing rule.
//
// PRIORITY.  Reads take the response channel first: read latency is what the
// host waits on, while an ack only returns a credit.  A waiting ack is
// overtaken by at most WACK_MAX_WAIT read beats and then takes the next beat,
// which is a proved bound (fv_cmpl_queue p_ack_wait_bounded).  Without the
// bound, a perfect stream of read returns could hold an ack, and its credit,
// indefinitely.
//
// LATENCY.  A returning read falls through when nothing is queued ahead of it,
// so read latency is unchanged from Rev 1.4.  Write acks are always queued
// first: one cycle on an acknowledgement costs nothing, and it keeps the
// column arbiter's grant, a deep path, off the response channel.
//
// ACCESS FAULTS (Rev 1.6).  A request whose block address decodes beyond the
// device's capacity is never allocated -- there is nothing to read or write --
// but it was accepted, so it still owes the host a response and holds a
// credit.  Until Rev 1.6 it got neither, and the credit leaked (OPEN-13).  It
// now completes here with rsp_err = 3 ("access fault", docs/03 1.4): a write
// as a wack, a read with zero data.  Faults share the write-ack queue, which
// becomes the queue for every completion without data: each entry is
// {tag, wr, fault}.  A fault is detected at the end of address decode and a
// write ack at column issue, so both can arrive in one cycle, and the queue
// takes two entries per cycle (ack first).  Capacity is unchanged: a faulted
// request holds its credit until its response leaves, exactly like any other.
//
// The response presented on cmpl_* may change while cmpl_ready is low (a read
// that arrives overtakes a waiting ack).  That is safe because the consumer,
// hbm4_nhi_target, captures only on cmpl_valid && cmpl_ready and itself holds
// rsp_* stable towards the host (P-NHI-4).
// ---------------------------------------------------------------------------
module hbm4_cmpl_queue
  import hbm4_pkg::*;
#(
  parameter  int unsigned RDQ_DEPTH     = 32,
  parameter  int unsigned WKQ_DEPTH     = TQ_DEPTH,
  parameter  int unsigned WACK_MAX_WAIT = 16,
  localparam int unsigned RA            = $clog2(RDQ_DEPTH),
  localparam int unsigned WA            = $clog2(WKQ_DEPTH),
  localparam int unsigned GW            = $clog2(WACK_MAX_WAIT + 1)
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // ---- read reservation ----------------------------------------------------
  input  logic                  rd_issue,     // a column read issues this cycle
  output logic                  rd_room,      // a column read MAY issue this cycle

  // ---- completions in; neither source can be stalled ------------------------
  input  logic                  rd_valid,     // read data back from the PHY
  input  tag_t                  rd_tag,
  input  logic [DFI_DATA_W-1:0] rd_data,
  input  logic [1:0]            rd_err,
  input  logic                  wk_valid,     // a write's column command issued
  input  tag_t                  wk_tag,
  input  logic                  flt_valid,    // a request faulted (out of range)
  input  tag_t                  flt_tag,
  input  logic                  flt_wr,       // ...and it was a write

  // ---- to hbm4_nhi_target ----------------------------------------------------
  output logic                  cmpl_valid,
  output tag_t                  cmpl_tag,
  output logic                  cmpl_wr,
  output logic [DFI_DATA_W-1:0] cmpl_data,
  output logic [1:0]            cmpl_err,
  input  logic                  cmpl_ready,

  // ---- status ----------------------------------------------------------------
  // A completion arrived with nowhere to go, or a read issued without a
  // reservation.  Impossible while the contracts above hold; reported, never
  // silently absorbed, for the same reason hbm4_rd_ptr_fifo reports overflow.
  output logic                  overflow_err,

  // ---- observability ---------------------------------------------------------
  // Packed mirrors for silicon debug and for the formal wrapper, which needs the
  // queue contents to state its induction invariants (Yosys cannot reach an
  // unpacked array through a hierarchical reference).
  output logic [RA:0]                          dbg_rd_resv,
  output logic [RA:0]                          dbg_rdq_cnt,
  output logic [RA-1:0]                        dbg_rdq_rptr,
  output logic [RDQ_DEPTH-1:0][TAG_W-1:0]      dbg_rdq_tag,
  output logic [RDQ_DEPTH-1:0][DFI_DATA_W-1:0] dbg_rdq_data,
  output logic [RDQ_DEPTH-1:0][1:0]            dbg_rdq_err,
  output logic [WA:0]                          dbg_wkq_cnt,
  output logic [WA-1:0]                        dbg_wkq_rptr,
  output logic [WKQ_DEPTH-1:0][TAG_W-1:0]      dbg_wkq_tag,
  output logic [WKQ_DEPTH-1:0]                 dbg_wkq_wr,
  output logic [WKQ_DEPTH-1:0]                 dbg_wkq_flt,
  output logic [GW-1:0]                        dbg_wk_age,
  output logic                                 dbg_nd_sel     // cmpl_* is from the no-data queue
);

  // ---- storage -------------------------------------------------------------
  tag_t                  rq_tag  [RDQ_DEPTH];
  logic [DFI_DATA_W-1:0] rq_data [RDQ_DEPTH];
  logic [1:0]            rq_err  [RDQ_DEPTH];
  logic [RA-1:0]         rq_wp, rq_rp;
  logic [RA:0]           rq_cnt;

  // the queue of completions without data: write acks and access faults
  tag_t                  wq_tag  [WKQ_DEPTH];
  logic [WKQ_DEPTH-1:0]  wq_wr;              // answer with rsp_wack
  logic [WKQ_DEPTH-1:0]  wq_flt;             // answer with rsp_err = 3
  logic [WA-1:0]         wq_wp, wq_rp;
  logic [WA:0]           wq_cnt;

  logic [RA:0]           resv;      // reads issued and not yet handed on
  logic [GW-1:0]         wk_age;    // read beats that overtook the waiting ack

  logic rq_empty, rq_full, wq_empty;
  assign rq_empty = (rq_cnt == '0);
  assign rq_full  = (rq_cnt == (RA+1)'(RDQ_DEPTH));
  assign wq_empty = (wq_cnt == '0);

  function automatic logic [WA-1:0] wq_next(input logic [WA-1:0] x);
    return (x == WA'(WKQ_DEPTH-1)) ? '0 : WA'(x + 1'b1);
  endfunction

  // ---- arbitration ---------------------------------------------------------
  logic rd_avail, wk_avail, wk_urgent, sel_wk, rd_out, wk_out;
  assign rd_avail  = !rq_empty || rd_valid;
  assign wk_avail  = !wq_empty;
  assign wk_urgent = (wk_age >= GW'(WACK_MAX_WAIT));
  assign sel_wk    = wk_avail && (!rd_avail || wk_urgent);
  assign rd_out    = rd_avail && !sel_wk && cmpl_ready;   // a read beat leaves
  assign wk_out    = sel_wk && cmpl_ready;                // an ack leaves

  // A returning read is stored unless it falls straight through this cycle.
  // Falling through needs BOTH an empty queue (nothing older is waiting -- the
  // read must not overtake one) and the beat actually being taken.  Dropping
  // either half loses a read: the first returns data out of order, the second
  // discards a read that arrives while an ack or back-pressure holds the
  // channel.
  logic rq_push, rq_pop;
  assign rq_pop  = !rq_empty && rd_out;
  assign rq_push = rd_valid && !(rq_empty && rd_out);

  // Up to two entries a cycle into the no-data queue: the write ack, then the
  // fault.  They fit only if both do -- a partial push would split a cycle's
  // completions across an overflow, which can never be accounted for.
  logic [1:0]    wq_n;
  logic          wq_fits;
  logic [WA-1:0] wq_wp1;
  tag_t          wq_tag0;
  logic          wq_wr0, wq_flt0;
  assign wq_n    = 2'(wk_valid) + 2'(flt_valid);
  assign wq_fits = ((WA+2)'(wq_cnt) + (WA+2)'(wq_n)) <= (WA+2)'(WKQ_DEPTH);
  assign wq_wp1  = wq_next(wq_wp);
  assign wq_tag0 = wk_valid ? wk_tag : flt_tag;
  assign wq_wr0  = wk_valid ? 1'b1   : flt_wr;
  assign wq_flt0 = !wk_valid;

  assign cmpl_valid = rd_avail || wk_avail;
  assign cmpl_wr    = sel_wk && wq_wr[wq_rp];

  always_comb begin
    if (sel_wk) begin
      cmpl_tag  = wq_tag[wq_rp];
      cmpl_data = '0;              // rsp_data is undefined without data; keep it quiet
      cmpl_err  = wq_flt[wq_rp] ? 2'd3 : 2'd0;
    end else if (!rq_empty) begin
      cmpl_tag  = rq_tag [rq_rp];
      cmpl_data = rq_data[rq_rp];
      cmpl_err  = rq_err [rq_rp];
    end else begin
      cmpl_tag  = rd_tag;
      cmpl_data = rd_data;
      cmpl_err  = rd_err;
    end
  end

  // ---- reservation ---------------------------------------------------------
  // From a register, so the column arbiter's legality input adds no logic depth.
  // It ignores a release in the same cycle: one cycle of conservatism, never a
  // reservation the queue cannot honour.
  assign rd_room = (resv < (RA+1)'(RDQ_DEPTH));

  assign overflow_err = (rq_push && rq_full) || ((wq_n != 2'd0) && !wq_fits)
                     || (rd_issue && !rd_room);

  // ---- sequential ----------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      rq_wp  <= '0;
      rq_rp  <= '0;
      rq_cnt <= '0;
      wq_wp  <= '0;
      wq_rp  <= '0;
      wq_cnt <= '0;
      resv   <= '0;
      wk_age <= '0;
    end else begin
      // read queue
      if (rq_push && !rq_full) begin
        rq_tag [rq_wp] <= rd_tag;
        rq_data[rq_wp] <= rd_data;
        rq_err [rq_wp] <= rd_err;
        rq_wp <= (rq_wp == RA'(RDQ_DEPTH-1)) ? '0 : RA'(rq_wp + 1'b1);
      end
      if (rq_pop)
        rq_rp <= (rq_rp == RA'(RDQ_DEPTH-1)) ? '0 : RA'(rq_rp + 1'b1);
      case ({rq_push && !rq_full, rq_pop})
        2'b10:   rq_cnt <= rq_cnt + 1'b1;
        2'b01:   rq_cnt <= rq_cnt - 1'b1;
        default: ;
      endcase

      // no-data queue: write acks and access faults
      if ((wq_n != 2'd0) && wq_fits) begin
        wq_tag[wq_wp] <= wq_tag0;
        wq_wr [wq_wp] <= wq_wr0;
        wq_flt[wq_wp] <= wq_flt0;
        if (wq_n == 2'd2) begin                 // the fault, behind the ack
          wq_tag[wq_wp1] <= flt_tag;
          wq_wr [wq_wp1] <= flt_wr;
          wq_flt[wq_wp1] <= 1'b1;
        end
        wq_wp <= (wq_n == 2'd2) ? wq_next(wq_wp1) : wq_wp1;
      end
      if (wk_out)
        wq_rp <= wq_next(wq_rp);
      wq_cnt <= wq_cnt + ((wq_fits) ? (WA+1)'(wq_n) : '0) - (WA+1)'(wk_out);

      // reservation: taken at issue, released when the read is handed on --
      // whether it fell through or waited in the queue
      case ({rd_issue && rd_room, rd_out})
        2'b10:   resv <= resv + 1'b1;
        2'b01:   resv <= resv - 1'b1;
        default: ;
      endcase

      // ack age: counts only beats a read TOOK from a waiting ack, so a stall
      // on rsp_ready ages nothing.  It cannot pass WACK_MAX_WAIT: at the limit
      // the ack is selected, and no read beat leaves.
      if (wk_out || wq_empty)      wk_age <= '0;
      else if (rd_out)             wk_age <= wk_age + 1'b1;
    end
  end

  // ---- observability -------------------------------------------------------
  assign dbg_rd_resv  = resv;
  assign dbg_rdq_cnt  = rq_cnt;
  assign dbg_rdq_rptr = rq_rp;
  assign dbg_wkq_cnt  = wq_cnt;
  assign dbg_wkq_rptr = wq_rp;
  assign dbg_wk_age   = wk_age;
  always_comb begin
    for (int unsigned i = 0; i < RDQ_DEPTH; i++) begin
      dbg_rdq_tag [i] = rq_tag [i];
      dbg_rdq_data[i] = rq_data[i];
      dbg_rdq_err [i] = rq_err [i];
    end
    for (int unsigned i = 0; i < WKQ_DEPTH; i++)
      dbg_wkq_tag[i] = wq_tag[i];
  end
  assign dbg_wkq_wr  = wq_wr;
  assign dbg_nd_sel  = sel_wk;
  assign dbg_wkq_flt = wq_flt;

`ifdef FORMAL
  // Internal bookkeeping invariants.  Asserted here, where the pointers are
  // visible, and checked by fv_cmpl_queue; in k-induction they are also what
  // rules out unreachable states -- a write pointer inside the live region
  // would let a push overwrite a queued entry.
  logic [RA:0] f_rq_end;
  logic [WA:0] f_wq_end;
  assign f_rq_end = (RA+1)'(rq_rp) + rq_cnt;
  assign f_wq_end = (WA+1)'(wq_rp) + wq_cnt;

  always_ff @(posedge clk)
    if (rst_n) begin
      a_rq_cnt_bound : assert (rq_cnt <= (RA+1)'(RDQ_DEPTH));
      a_wq_cnt_bound : assert (wq_cnt <= (WA+1)'(WKQ_DEPTH));
      a_rq_rp_range  : assert (32'(rq_rp) < RDQ_DEPTH);
      a_rq_wp_follows: assert ((RA+1)'(rq_wp) ==
                               ((f_rq_end >= (RA+1)'(RDQ_DEPTH))
                                  ? f_rq_end - (RA+1)'(RDQ_DEPTH) : f_rq_end));
      a_wq_wp_follows: assert ((WA+1)'(wq_wp) ==
                               ((f_wq_end >= (WA+1)'(WKQ_DEPTH))
                                  ? f_wq_end - (WA+1)'(WKQ_DEPTH) : f_wq_end));
      // every queued read still holds its reservation
      a_resv_covers  : assert (resv >= rq_cnt);
      a_resv_bound   : assert (resv <= (RA+1)'(RDQ_DEPTH));
      a_age_bound    : assert (wk_age <= GW'(WACK_MAX_WAIT));
    end
`endif

endmodule
