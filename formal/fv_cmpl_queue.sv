// ---------------------------------------------------------------------------
// fv_cmpl_queue -- P-CQ-*.
//
// The completion queue exists because Rev 1.4 lost completions (OPEN-16,
// OPEN-17), and lost completions are the quiet kind of failure: the host waits
// on a tag that never answers, and a credit leaks.  So the headline here is
// conservation -- every completion that goes in comes out exactly once, intact,
// in order -- and the two capacity claims the slice relies on:
//
//   * the read queue never overflows, because a read issues only with a
//     reservation (A-CQ-1), and
//   * the write-ack queue never overflows, because at most TQ_DEPTH
//     completions are owed at once (A-CQ-4, the NHI credit bound).
//
// HOW INTEGRITY IS CHECKED.  The queue treats tag, data and status as opaque,
// so the environment STAMPS them: the n-th read in carries stamp(n) in every
// byte of its data and n in its tag and status, and the n-th ack in carries n
// in its tag.  A completion that is lost, duplicated, reordered, replayed from
// the wrong slot or corrupted in any bit then comes out with the wrong stamp.
// Each byte is the sequence number XOR its byte index, so a byte-lane swap is
// visible too.  Constraining the payload this way gives up nothing: the DUT
// never inspects it.
//
// Reduced sizes: RDQ_DEPTH 3 (not a power of two, so the pointer wrap is
// exercised; the slice uses RD_FIFO_DEPTH = 32), WKQ_DEPTH = TQ_DEPTH = 4,
// WACK_MAX_WAIT 2 (the slice uses 16).  The bound itself is a parameter.
// ---------------------------------------------------------------------------
module fv_cmpl_queue
  import hbm4_pkg::*;
(
  input logic clk,
  input logic rst_n,
  input logic rd_issue,
  input logic rd_valid,
  input logic wk_valid,
  input logic cmpl_ready
);

  // Two configurations, two proof targets: `cmplq` (depth 3, the explicit
  // wrap) and `cmplq4` (-DCQ_POW2: depth 4, the power-of-two case the slice
  // builds at 32).  A depth-3-only proof once hid an induction gap that depth
  // 4 exposed; see the note on the conservation sums below.
`ifdef CQ_POW2
  localparam int unsigned RDQ_DEPTH     = 4;
  localparam int unsigned WACK_MAX_WAIT = 3;
`else
  localparam int unsigned RDQ_DEPTH     = 3;
  localparam int unsigned WACK_MAX_WAIT = 2;
`endif
  localparam int unsigned WKQ_DEPTH     = TQ_DEPTH;
  localparam int unsigned RA = $clog2(RDQ_DEPTH);
  localparam int unsigned WA = $clog2(WKQ_DEPTH);
  localparam int unsigned GW = $clog2(WACK_MAX_WAIT + 1);
  localparam int unsigned NB = DFI_DATA_W / 8;

  // ---- stamped payloads ----------------------------------------------------
  logic [7:0] r_in, r_out, w_in, w_out;   // reads/acks taken in, handed on

  function automatic logic [DFI_DATA_W-1:0] stamp(input logic [7:0] s);
    logic [DFI_DATA_W-1:0] d;
    for (int unsigned i = 0; i < NB; i++) d[i*8 +: 8] = s ^ 8'(i);
    return d;
  endfunction

  tag_t                  rd_tag, wk_tag, cmpl_tag;
  logic [DFI_DATA_W-1:0] rd_data, cmpl_data;
  logic [1:0]            rd_err, cmpl_err;
  logic                  rd_room, cmpl_valid, cmpl_wr, overflow_err;

  assign rd_tag  = tag_t'(r_in);
  assign rd_data = stamp(r_in);
  assign rd_err  = r_in[1:0];
  assign wk_tag  = tag_t'(w_in);

  logic [RA:0]                          b_resv, b_rq_cnt;
  logic [RA-1:0]                        b_rq_rp;
  logic [RDQ_DEPTH-1:0][TAG_W-1:0]      b_rq_tag;
  logic [RDQ_DEPTH-1:0][DFI_DATA_W-1:0] b_rq_data;
  logic [RDQ_DEPTH-1:0][1:0]            b_rq_err;
  logic [WA:0]                          b_wq_cnt;
  logic [WA-1:0]                        b_wq_rp;
  logic [WKQ_DEPTH-1:0][TAG_W-1:0]      b_wq_tag;
  logic [GW-1:0]                        b_age;

  hbm4_cmpl_queue #(
    .RDQ_DEPTH (RDQ_DEPTH), .WKQ_DEPTH (WKQ_DEPTH), .WACK_MAX_WAIT (WACK_MAX_WAIT)
  ) dut (
    .clk (clk), .rst_n (rst_n),
    .rd_issue (rd_issue), .rd_room (rd_room),
    .rd_valid (rd_valid), .rd_tag (rd_tag), .rd_data (rd_data), .rd_err (rd_err),
    .wk_valid (wk_valid), .wk_tag (wk_tag),
    .cmpl_valid (cmpl_valid), .cmpl_tag (cmpl_tag), .cmpl_wr (cmpl_wr),
    .cmpl_data (cmpl_data), .cmpl_err (cmpl_err), .cmpl_ready (cmpl_ready),
    .overflow_err (overflow_err),
    .dbg_rd_resv (b_resv), .dbg_rdq_cnt (b_rq_cnt), .dbg_rdq_rptr (b_rq_rp),
    .dbg_rdq_tag (b_rq_tag), .dbg_rdq_data (b_rq_data), .dbg_rdq_err (b_rq_err),
    .dbg_wkq_cnt (b_wq_cnt), .dbg_wkq_rptr (b_wq_rp), .dbg_wkq_tag (b_wq_tag),
    .dbg_wk_age (b_age)
  );

  // ---- reset (ASSUMPTION A1) ----------------------------------------------
  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (!rst_n);
  always @(posedge clk) if (f_past_valid) assume (rst_n);

  // ---- independent shadow counts -------------------------------------------
  // inflight: reads issued whose data has not come back.  owed: completions
  // the slice has produced or will produce (reads in flight count) that have
  // not been handed to hbm4_nhi_target yet.
  logic [3:0] inflight, owed;
  logic       rd_hs, wk_hs;
  assign rd_hs = cmpl_valid && cmpl_ready && !cmpl_wr;
  assign wk_hs = cmpl_valid && cmpl_ready &&  cmpl_wr;

  always @(posedge clk) begin
    if (!rst_n) begin
      inflight <= '0;
      owed     <= '0;
      r_in     <= '0;
      r_out    <= '0;
      w_in     <= '0;
      w_out    <= '0;
    end else begin
      case ({rd_issue, rd_valid})
        2'b10:   inflight <= inflight + 4'd1;
        2'b01:   inflight <= inflight - 4'd1;
        default: ;
      endcase
      case ({rd_issue || wk_valid, rd_hs || wk_hs})
        2'b10:   owed <= owed + 4'd1;
        2'b01:   owed <= owed - 4'd1;
        default: ;
      endcase
      if (rd_valid) r_in  <= r_in  + 8'd1;
      if (rd_hs)    r_out <= r_out + 8'd1;
      if (wk_valid) w_in  <= w_in  + 8'd1;
      if (wk_hs)    w_out <= w_out + 8'd1;
    end
  end

  // ---- environment ---------------------------------------------------------
  always @(*)
    if (f_past_valid && rst_n) begin
      // A-CQ-1: the slice issues a read only with a reservation
      //         (g_rd_ok in hbm4_pc_slice is masked by rd_room).
      if (rd_issue) assume (rd_room);
      // A-CQ-2: one column command per cycle, so never a read AND a write.
      assume (!(rd_issue && wk_valid));
      // A-CQ-3: the PHY returns only reads it was given -- the read-pointer
      //         FIFO in hbm4_dfi_adapter masks rd_valid while it is empty.
      if (rd_valid) assume (inflight != '0);
      // A-CQ-4: at most TQ_DEPTH completions owed.  Each belongs to a request
      //         whose credit has not returned (P-NHI-1, host rule H1).
      if (rd_issue || wk_valid) assume (owed < 4'(TQ_DEPTH));
    end

  // ---- P-CQ-1: nothing arrives with nowhere to go --------------------------
  always @(posedge clk)
    if (f_past_valid && rst_n)
      p_no_overflow: assert (!overflow_err);

  // ---- P-CQ-2: reads come out intact, once each, in arrival order ----------
  always @(posedge clk)
    if (f_past_valid && rst_n && rd_hs) begin
      p_rd_tag : assert (cmpl_tag  == tag_t'(r_out));
      p_rd_data: assert (cmpl_data == stamp(r_out));
      p_rd_err : assert (cmpl_err  == r_out[1:0]);
    end

  // ---- P-CQ-3: acks come out intact, once each, in issue order --------------
  // In order is what gives docs/03 G2 (same-block writes complete in order):
  // the pool issues writes to one bank in arrival order, and this queue keeps
  // the acks in issue order.
  always @(posedge clk)
    if (f_past_valid && rst_n && wk_hs) begin
      p_wk_tag : assert (cmpl_tag  == tag_t'(w_out));
      p_wk_quiet: assert ((cmpl_data == '0) && (cmpl_err == 2'd0));
    end

  // ---- P-CQ-4: conservation -- nothing lost, nothing invented --------------
  // Every read taken in and not yet handed on is in the queue, and likewise
  // every ack; every owed completion is either in flight or queued.
  // The sums are taken at 32 bits on purpose.  At the counters' own widths
  // they wrap, and k-induction then starts from states where a wrapped sum
  // happens to agree -- an inflight count of 14 "balancing" two queued reads
  // -- and reports a spurious overflow.  (Seen at RDQ_DEPTH = 4.)
  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      p_rd_conserved : assert (8'(r_in - r_out) == 8'(b_rq_cnt));
      p_wk_conserved : assert (8'(w_in - w_out) == 8'(b_wq_cnt));
      p_owed_accounted: assert (32'(owed) == 32'(inflight) + 32'(b_rq_cnt) + 32'(b_wq_cnt));
      p_owed_bound   : assert (owed <= 4'(TQ_DEPTH));
      p_inflight_bound: assert (32'(inflight) <= RDQ_DEPTH);
    end

  // ---- P-CQ-5: the reservation is exactly the reads not yet handed on ------
  // Reads in flight plus reads waiting: this is what makes rd_room a promise
  // the queue can keep, and it is why back-pressure stops the DRAM bus
  // instead of dropping data.
  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      p_resv_exact : assert (32'(b_resv) == 32'(inflight) + 32'(b_rq_cnt));
      p_room_exact : assert (rd_room == (b_resv < (RA+1)'(RDQ_DEPTH)));
    end

  // ---- P-CQ-6: a completion is never sat on --------------------------------
  always @(posedge clk)
    if (f_past_valid && rst_n)
      p_presented: assert (cmpl_valid == ((b_rq_cnt != '0) || rd_valid
                                          || (b_wq_cnt != '0)));

  // ---- P-CQ-7: an ack waits behind at most WACK_MAX_WAIT read beats --------
  // Reads go first, so without a bound a steady stream of returning reads
  // could hold an ack -- and its credit -- for ever.  At the bound, the ack
  // takes the next beat even with a read waiting.
  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      p_ack_wait_bounded: assert (b_age <= GW'(WACK_MAX_WAIT));
      if ((b_wq_cnt != '0) && (b_age == GW'(WACK_MAX_WAIT)))
        p_ack_goes_at_bound: assert (cmpl_valid && cmpl_wr);
    end

  // ---- strengthening invariants for k-induction ----------------------------
  // The k-th queued entry, counting from the read pointer, holds the stamp
  // of the k-th completion not yet handed on.  Unreachable states that break
  // this (a queued entry with someone else's payload) are exactly what the
  // induction step would otherwise start from.
  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      for (int unsigned k = 0; k < RDQ_DEPTH; k++)
        if ((RA+1)'(k) < b_rq_cnt) begin
          if (32'(b_rq_rp) + k < RDQ_DEPTH) begin
            s_rq_tag : assert (b_rq_tag [32'(b_rq_rp) + k] == TAG_W'(r_out + 8'(k)));
            s_rq_data: assert (b_rq_data[32'(b_rq_rp) + k] == stamp(r_out + 8'(k)));
            s_rq_err : assert (b_rq_err [32'(b_rq_rp) + k] == 2'(r_out + 8'(k)));
          end else begin
            s_rq_tag_w : assert (b_rq_tag [32'(b_rq_rp) + k - RDQ_DEPTH] == TAG_W'(r_out + 8'(k)));
            s_rq_data_w: assert (b_rq_data[32'(b_rq_rp) + k - RDQ_DEPTH] == stamp(r_out + 8'(k)));
            s_rq_err_w : assert (b_rq_err [32'(b_rq_rp) + k - RDQ_DEPTH] == 2'(r_out + 8'(k)));
          end
        end
      for (int unsigned k = 0; k < WKQ_DEPTH; k++)
        if ((WA+1)'(k) < b_wq_cnt)
          s_wq_tag: assert (b_wq_tag[(32'(b_wq_rp) + k) % WKQ_DEPTH] == TAG_W'(w_out + 8'(k)));
    end

  // ---- reachability --------------------------------------------------------
  always @(posedge clk) if (f_past_valid && rst_n) begin
    c_bypass     : cover (rd_valid && (b_rq_cnt == '0) && rd_hs);
    c_stored     : cover (rd_valid && !cmpl_ready);
    c_rdq_full   : cover (b_rq_cnt == (RA+1)'(RDQ_DEPTH));
    c_room_low   : cover (!rd_room);
    c_wkq_full   : cover (b_wq_cnt == (WA+1)'(WKQ_DEPTH));
    c_both_in    : cover (rd_valid && wk_valid);
    c_ack_wins   : cover (wk_hs && ((b_rq_cnt != '0) || rd_valid));
    c_rd_wrap    : cover (rd_hs && (b_rq_rp == RA'(RDQ_DEPTH - 1)));
    c_drained    : cover ((owed == '0) && (r_out != '0) && (w_out != '0));
  end

endmodule
