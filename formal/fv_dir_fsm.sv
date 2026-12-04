// ---------------------------------------------------------------------------
// fv_dir_fsm -- P-DIR-* (Rev 1.8).
//
// Until Rev 1.8 no proof read hbm4_dir_fsm, and its one embedded assertion,
// a_burst_bounded, was checked by nothing (OPEN-14).  The properties live in
// the module's own `ifdef FORMAL block, where the state is visible, so every
// simulation checks them too; this wrapper supplies the environment and the
// reachability covers.
//
// What the FSM owns, and what it does not.  It decides WHEN the bus turns; the
// timing engine decides when a turn has COMPLETED (rd_ok / wr_ok), and the
// column arbiter grants only banks those vectors allow (fv_col_arb
// a_only_ready).  So:
//   P-DIR-2, the FSM's half: the direction becomes WRITE only after the timing
//     engine has reported a write legal somewhere, and becomes READ again only
//     through the read-side turn (a_enter_write_after_turn,
//     a_enter_read_after_turn).  The timers themselves are fv_timing_engine's.
//   P-DIR-1 (no column command of the wrong direction) follows by composition:
//     the slice derives the command from `dir`, and the arbiter offers only
//     banks whose ok-vector for that direction is set.
//   Liveness pieces, as bounded safety: a write drain issues at most
//     wr_burst_credit + 1 commands (a_burst_bounded); a read blocked by a RAW
//     hazard always starts a drain (a_hazard_drains -- without it the arbiter
//     re-grants the blocked read forever); a write burst with nothing left to
//     write, or pre-empted by an urgent read, always ends.
// ---------------------------------------------------------------------------
module fv_dir_fsm
  import hbm4_pkg::*;
(
  input logic              clk,
  input logic              rst_n,
  input logic [15:0]       wr_hi,
  input logic [15:0]       wr_lo,
  input logic [15:0]       wr_burst_credit,
  input logic [31:0]       wr_age_limit,
  input logic              wr_preempt_en,
  input logic [15:0]       wr_occupancy,
  input logic              rd_pending,
  input logic              wr_pending,
  input logic              raw_hazard,
  input logic [31:0]       wr_oldest_age,
  input logic              urgent_rd,
  input logic [N_BANK-1:0] rd_ok,
  input logic [N_BANK-1:0] wr_ok,
  input logic              col_issued
);

  dir_e dir;
  logic turning;

  hbm4_dir_fsm dut (
    .clk (clk), .rst_n (rst_n),
    .wr_hi (wr_hi), .wr_lo (wr_lo), .wr_burst_credit (wr_burst_credit),
    .wr_age_limit (wr_age_limit), .wr_preempt_en (wr_preempt_en),
    .wr_occupancy (wr_occupancy), .rd_pending (rd_pending), .wr_pending (wr_pending),
    .raw_hazard (raw_hazard), .wr_oldest_age (wr_oldest_age), .urgent_rd (urgent_rd),
    .rd_ok (rd_ok), .wr_ok (wr_ok), .col_issued (col_issued),
    .dir (dir), .turning (turning)
  );

  // ---- reset (ASSUMPTION A1) ----------------------------------------------
  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (!rst_n);
  always @(posedge clk) if (f_past_valid) assume (rst_n);

  // ---- ASSUMPTION A12: the policy configuration is static ------------------
  // The thresholds and the burst credit are configuration (cfg_wr_* ports of
  // the slice), not traffic.  Changing wr_burst_credit downward mid-burst would
  // leave a burst count above the new limit -- harmless (the burst ends at
  // once) but not what a_burst_bounded states.  Everything else stays free.
  always @(posedge clk)
    if (f_past_valid) begin
      assume (wr_hi           == $past(wr_hi));
      assume (wr_lo           == $past(wr_lo));
      assume (wr_burst_credit == $past(wr_burst_credit));
      assume (wr_age_limit    == $past(wr_age_limit));
      assume (wr_preempt_en   == $past(wr_preempt_en));
    end

  // ---- reachability --------------------------------------------------------
  // The embedded assertions are about transitions; each one is vacuous unless
  // the transition happens.
  logic [2:0] f_trips;      // completed READ -> WRITE -> READ round trips
  dir_e       f_dir_q;
  logic       f_turn_q;
  always @(posedge clk) begin
    f_dir_q  <= dir;
    f_turn_q <= turning;
    if (!rst_n) f_trips <= '0;
    else if ((f_dir_q == DIR_WRITE) && (dir == DIR_READ) && (f_trips != 3'd7))
      f_trips <= f_trips + 3'd1;
  end

  always @(posedge clk) if (f_past_valid && rst_n) begin
    c_turning_to_write : cover ((dir == DIR_READ) && turning && !f_turn_q);
    c_writing          : cover (dir == DIR_WRITE);
    c_back_to_read     : cover ((dir == DIR_READ) && !turning && (f_trips != '0));
    c_two_round_trips  : cover (f_trips >= 3'd2);
    c_drain_on_hazard  : cover (raw_hazard && (dir == DIR_READ) && !turning);
    c_burst_limit      : cover ((dir == DIR_WRITE) && (wr_burst_credit == 16'd2)
                                && col_issued && (f_dir_q == DIR_WRITE));
    c_max_credit       : cover ((dir == DIR_WRITE) && (wr_burst_credit == 16'hFFFF));
  end

endmodule
