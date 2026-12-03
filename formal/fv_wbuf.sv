// ---------------------------------------------------------------------------
// fv_wbuf -- P-WB-*.
//
// The headline is P-WB-1: the two-tier hazard check has NO FALSE NEGATIVES.
//
// Why this must be proved rather than tested.  A false negative lets a read
// overtake a pending write to the same block, so the read returns the OLD
// data.  There is no error indication -- the data is well formed, it is simply
// the wrong version, so ECC is silent and the scoreboard only catches it if
// the test happens to generate that exact address pair at that exact spacing.
// The tag space is 2^25 per pseudo-channel; a test samples it, a proof covers
// it.
//
// The structure makes false negatives impossible by construction (the hash is
// a pure function of the tag), which is exactly the kind of claim that is easy
// to state, easy to believe, and easy to break with one careless edit -- e.g.
// hashing something that is not the full tag, or comparing the hash of a
// stale register.  That is what this proof pins down.
// ---------------------------------------------------------------------------
module fv_wbuf
  import hbm4_pkg::*;
(
  input logic                clk,
  input logic                rst_n,
  input logic                wr_valid,
  input bank_t               wr_bank,
  input row_t                wr_row,
  input col_t                wr_col,
  input logic [AG_BYTES-1:0] wr_be,
  input logic                rd_valid,
  input bank_t               rd_bank,
  input row_t                rd_row,
  input col_t                rd_col,
  input logic                drain_valid,
  // An arbitrary block, chosen by the solver and then held: P-WB-5 is proved
  // for this one block, and therefore for every block.
  input logic [HAZ_TAG_W-1:0] watch_tag
);

  localparam int unsigned CNT_W = $clog2(TQ_DEPTH + 1);

  logic                  wr_ready, wr_coalesced, rd_hazard, rd_forward;
  logic [WBUF_IDX_W-1:0] rd_haz_idx;
  logic [WBUF_IDX_W:0]   occupancy;
  logic [WBUF_DEPTH-1:0]                b_valid, b_be_full;
  logic [WBUF_DEPTH-1:0][HAZ_TAG_W-1:0]  b_tag;
  logic [WBUF_DEPTH-1:0][HAZ_HASH_W-1:0] b_hash;
  logic [WBUF_DEPTH-1:0][CNT_W-1:0]      b_cnt;

  hbm4_wbuf #(.MAX_PEND(TQ_DEPTH)) dut (
    .clk (clk), .rst_n (rst_n),
    .wr_valid (wr_valid), .wr_bank (wr_bank), .wr_row (wr_row), .wr_col (wr_col),
    .wr_be (wr_be), .wr_ready (wr_ready), .wr_coalesced (wr_coalesced),
    .rd_valid (rd_valid), .rd_bank (rd_bank), .rd_row (rd_row), .rd_col (rd_col),
    .rd_hazard (rd_hazard), .rd_forward (rd_forward), .rd_haz_idx (rd_haz_idx),
    .drain_valid (drain_valid),
    .occupancy (occupancy),
    .dbg_valid (b_valid), .dbg_tag (b_tag), .dbg_be_full (b_be_full),
    .dbg_hash (b_hash), .dbg_cnt (b_cnt)
  );

  // ---- reset (ASSUMPTION A1) ----------------------------------------------
  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (!rst_n);
  always @(posedge clk) if (f_past_valid) assume (rst_n);


  // ---- an INDEPENDENT model of "is this block pending?" --------------------
  // Deliberately does not use the DUT's hash at all.  It recomputes the tag
  // from the interface and compares against every valid entry's stored tag.
  // If the checker shared the hash, a broken hash would be invisible.
  // The reference model reads the DUT's PACKED observability outputs.  It never
  // touches the hash path, so a broken hash cannot hide from it -- which is the
  // whole point of P-WB-1.
  logic [HAZ_TAG_W-1:0] ref_rd_tag;
  assign ref_rd_tag = {rd_bank, rd_row, rd_col};

  logic ref_match;
  always_comb begin
    ref_match = 1'b0;
    for (int unsigned i = 0; i < WBUF_DEPTH; i++)
      if (b_valid[i] && (b_tag[i] == ref_rd_tag)) ref_match = 1'b1;
  end

  // A drain is a write issuing, looked up on the rd_* port in the same
  // cycle, and an issuing write always has an entry: the slice inserts every
  // write the pool accepts and drains once per issue.  Asserted there as
  // a_wr_issue_hits (checked in simulation; no proof covers the slice).  The
  // DUT itself would do nothing on a miss -- it drains by match -- but the
  // reference count below must not count a drain that drained nothing.
  always @(*)
    if (f_past_valid && rst_n && drain_valid)
      assume (rd_valid && ref_match);

  // ---- strengthening invariant for k-induction ----------------------------
  //
  // Basecase passes without this, but INDUCTION does not: it starts from an
  // arbitrary state in which a stored hash disagrees with its stored tag.  The
  // design can never reach such a state -- both are written together, from the
  // same tag, in one cycle -- but the solver has no way to know that.  Stating
  // it is the standard k-induction strengthening step, and the verification
  // plan (06 4.8) budgets for exactly this.
  //
  // The fold is written out LONGHAND rather than calling the DUT's mk_hash().
  // A property that calls the function it is testing mutates along with it --
  // the same trap that made an earlier bank_of() property vacuous.
  function automatic logic [HAZ_HASH_W-1:0] ref_hash(input logic [HAZ_TAG_W-1:0] t);
    logic [HAZ_HASH_W-1:0] h;
    h = '0;
    for (int unsigned i = 0; i < HAZ_TAG_W; i++)
      h[i % HAZ_HASH_W] = h[i % HAZ_HASH_W] ^ t[i];
    return h;
  endfunction

  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      for (int unsigned i = 0; i < WBUF_DEPTH; i++)
        if (b_valid[i]) begin
          p_hash_matches_tag: assert (b_hash[i] == ref_hash(b_tag[i]));
        end
    end

  // ---- P-WB-1: NO FALSE NEGATIVES -----------------------------------------
  // If any valid entry holds this block, the hazard MUST be reported.  This is
  // the property that makes the cheap tier-1 filter safe.
  always @(posedge clk)
    if (f_past_valid && rst_n && rd_valid) begin
      p_no_false_negative: assert (ref_match == rd_hazard);
    end

  // ---- P-WB-2: forwarding is only ever done from a full-coverage entry -----
  // Forwarding a partially written block would return a mix of new bytes and
  // uninitialised ones -- silent corruption of the untouched bytes.
  always @(posedge clk)
    if (f_past_valid && rst_n && rd_forward) begin
      p_fwd_is_exact : assert (b_tag[rd_haz_idx] == ref_rd_tag);
      p_fwd_full_be  : assert (b_be_full[rd_haz_idx]);
      p_fwd_valid    : assert (b_valid[rd_haz_idx]);
    end

  // ---- P-WB-3: coalescing never creates a duplicate -----------------------
  // Two valid entries must never hold the same tag.  A duplicate means the
  // same block is written twice from two buffers, and which one lands last is
  // scheduling-dependent -- a data race with no error indication.
  logic dup;
  always_comb begin
    dup = 1'b0;
    for (int unsigned i = 0; i < WBUF_DEPTH; i++)
      for (int unsigned j = 0; j < WBUF_DEPTH; j++)
        if ((i != j) && b_valid[i] && b_valid[j]
            && (b_tag[i] == b_tag[j])) dup = 1'b1;
  end

  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      p_no_duplicate: assert (!dup);
    end

  // ---- P-WB-4: occupancy tracks reality -----------------------------------
  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      p_ready_correct: assert (wr_ready == (occupancy < (WBUF_IDX_W+1)'(WBUF_DEPTH)));
    end

  // ---- P-WB-5: an entry lives exactly as long as a write to its block ------
  //
  // Rev 1.5.  The transaction pool issues every write separately, so the
  // buffer sees one drain per write.  If two writes to a block are pending and
  // one drains, the block is STILL pending, and a read of it must still be
  // held back.  Rev 1.4 freed the entry on the first drain -- OPEN-15, a read
  // returning the first write's data while the second was still queued --
  // and nothing here could see it: P-WB-1 only asks whether the hazard
  // answer matches the entries, and the entries themselves were wrong.
  //
  // So the reference here is NOT the entries.  It is an independent count of
  // the writes to one arbitrary block that have gone in and not yet drained,
  // taken from the interface alone.
  always @(posedge clk)
    if (f_past_valid) assume (watch_tag == $past(watch_tag));

  // ASSUMPTION A11: at most TQ_DEPTH writes pending at once.  Each pending
  // write holds a transaction-pool entry; the slice inserts into the buffer
  // only when the pool accepts (pool_alloc_ready) and drains once per issue.
  logic [CNT_W:0] n_all, n_watch;
  logic           wr_is_watch, drain_is_watch;
  assign wr_is_watch    = ({wr_bank, wr_row, wr_col} == watch_tag);
  assign drain_is_watch = ({rd_bank, rd_row, rd_col} == watch_tag);

  always @(*)
    if (f_past_valid && rst_n && wr_valid)
      assume (n_all < (CNT_W+1)'(TQ_DEPTH));

  always @(posedge clk) begin
    if (!rst_n) begin
      n_all   <= '0;
      n_watch <= '0;
    end else begin
      case ({wr_valid, drain_valid})
        2'b10:   n_all <= n_all + 1'b1;
        2'b01:   n_all <= n_all - 1'b1;
        default: ;
      endcase
      case ({wr_valid && wr_is_watch, drain_valid && drain_is_watch})
        2'b10:   n_watch <= n_watch + 1'b1;
        2'b01:   n_watch <= n_watch - 1'b1;
        default: ;
      endcase
    end
  end

  logic           watch_hit;
  logic [CNT_W-1:0] watch_cnt;
  logic [CNT_W+WBUF_IDX_W:0] cnt_sum;
  always_comb begin
    watch_hit = 1'b0;
    watch_cnt = '0;
    cnt_sum   = '0;
    for (int unsigned i = 0; i < WBUF_DEPTH; i++) begin
      if (b_valid[i] && (b_tag[i] == watch_tag)) begin
        watch_hit = 1'b1;
        watch_cnt = b_cnt[i];
      end
      if (b_valid[i]) cnt_sum = cnt_sum + (CNT_W+WBUF_IDX_W+1)'(b_cnt[i]);
    end
  end

  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      // The block is tracked if and only if a write to it is pending ...
      p_pending_tracked: assert (watch_hit == (n_watch != '0));
      // ... and the entry counts exactly the pending writes.
      if (watch_hit)
        p_count_exact: assert ((CNT_W+1)'(watch_cnt) == n_watch);
      // A write is never refused: under A11 there is always a free entry or
      // one to coalesce into.  A refused write would be an untracked write.
      if (wr_valid)
        p_write_taken: assert (wr_ready || wr_coalesced);
    end

  // ---- P-WB-6: counts are sane ---------------------------------------------
  // Also the induction strengthening for P-WB-5: the counts over all entries
  // add up to the writes pending, so no entry can hold a count no write owns.
  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      for (int unsigned i = 0; i < WBUF_DEPTH; i++)
        if (b_valid[i]) begin
          p_cnt_nonzero: assert (b_cnt[i] != '0);
          p_cnt_bound  : assert (b_cnt[i] <= CNT_W'(TQ_DEPTH));
        end
      p_cnt_sum: assert (cnt_sum == (CNT_W+WBUF_IDX_W+1)'(n_all));
    end

  // ---- reachability --------------------------------------------------------
  // Without these the properties above could all hold vacuously in a buffer
  // that never accepts anything.
  logic drain_keeps;
  assign drain_keeps = drain_valid && (b_cnt[rd_haz_idx] > CNT_W'(1));

  always @(posedge clk) if (f_past_valid && rst_n) begin
    c_hazard   : cover (rd_hazard);
    c_forward  : cover (rd_forward);
    c_partial  : cover (rd_hazard && !rd_forward);   // must wait for the drain
    c_coalesce : cover (wr_coalesced);
    c_full     : cover (occupancy == (WBUF_IDX_W+1)'(WBUF_DEPTH));
    // Rev 1.5: two writes to one block pending, one drains, block still held
    c_drain_keeps  : cover (drain_keeps && rd_hazard);
    // a write to a block arrives as its last pending write drains
    c_drain_coal_same: cover (drain_valid && wr_coalesced
                              && ({wr_bank, wr_row, wr_col} == {rd_bank, rd_row, rd_col})
                              && (b_cnt[rd_haz_idx] == CNT_W'(1)));
    c_count_max    : cover (watch_hit && (watch_cnt == CNT_W'(TQ_DEPTH)));
  end

endmodule
