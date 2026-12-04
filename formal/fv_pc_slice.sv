// ---------------------------------------------------------------------------
// fv_pc_slice -- the assembled pseudo-channel slice, bounded (Rev 1.8, OPEN-14).
//
// Every block proof assumes something about its neighbours, and until Rev 1.8
// nothing checked those assumptions together: hbm4_pc_slice was in no proof,
// and its own assertions -- the contracts the block proofs lean on -- were
// compiled by nothing.  This harness builds the whole slice and lets the
// solver drive it: traffic, timing configuration, PHY returns and back-
// pressure are all free.  Every assertion embedded in every block is checked
// IN CONTEXT, together with the slice's own:
//   a_pool_has_room   the pool is never asked for an entry it does not have
//   a_wr_issue_hits   an issuing write always finds its own hazard entry
//   a_cq_no_overflow  the completion queue never overflows
// plus the queue, pool, decode, arbiter and direction-FSM assertions.
//
// BOUNDED, NOT PROVED.  The assembled slice is far too large for k-induction
// to close without invariants for every block at once, so this is BMC to a
// fixed depth.  The covers say what that depth reaches: write and read
// issue, read data back to the host, a same-block second write, an access
// fault.  A depth that reached none of them would check nothing.
//
// Reduced geometry (FV_SMALL), RD_FIFO_DEPTH 4.
// ---------------------------------------------------------------------------
module fv_pc_slice
  import hbm4_pkg::*;
  import hbm4_timing_pkg::*;
(
  input logic                   clk,
  input logic                   rst_n,
  input timing_cfg_t            tcfg,
  input local_cfg_t             lcfg,
  input logic [15:0]            cfg_wr_hi,
  input logic [15:0]            cfg_wr_lo,
  input logic [15:0]            cfg_wr_burst,
  input logic [31:0]            cfg_wr_age_limit,
  input logic                   cfg_wr_preempt,
  input logic [15:0]            cfg_refi_pb,
  input logic [15:0]            cfg_refi_phase,
  input logic [7:0]             cfg_rfm_thresh,
  input logic [7:0]             cfg_raa_imt,
  input logic                   cfg_rfm_en,
  input logic                   cmd_en,
  input logic                   req_valid,
  input logic                   req_wr,
  input logic [PC_BLK_W-1:0]    req_blk,
  input tag_t                   req_tag,
  input qos_t                   req_qos,
  input logic [AG_BYTES*8-1:0]  req_data,
  input logic                   rsp_ready,
  input logic                   dfi_rddata_valid,
  input logic [DFI_DATA_W-1:0]  dfi_rddata,
  input logic [ECC_FIELD_W-1:0] dfi_rdcode
);

  localparam int unsigned RDF = 4;

  logic                  req_credit, rsp_valid, rsp_wack, busy, err_rdfifo, err_stall;
  logic                  sts_turning, sts_lecc_thresh, dfi_wrdata_valid;
  tag_t                  rsp_tag;
  logic [DFI_DATA_W-1:0] rsp_data;
  logic [1:0]            rsp_err;
  logic [TQ_IDX_W:0]     occupancy;
  logic signed [5:0]     sts_ref_debt;
  logic [15:0]           sts_lecc_ce, sts_lecc_ue;
  logic [$clog2(RDF):0]  sts_rdfifo_level;
  logic [1:0]            dfi_row_valid, dfi_col_valid;
  row_cmd_e [1:0]        dfi_row_cmd;
  col_cmd_e [1:0]        dfi_col_cmd;
  bank_t [1:0]           dfi_row_bank, dfi_col_bank;
  row_t [1:0]            dfi_row_addr;
  col_t [1:0]            dfi_col_addr;
  logic [AG_BYTES*8-1:0] dfi_wrdata;

  hbm4_pc_slice #(.RD_FIFO_DEPTH(RDF)) dut (
    .clk (clk), .rst_n (rst_n), .tcfg (tcfg), .lcfg (lcfg),
    .cfg_wr_hi (cfg_wr_hi), .cfg_wr_lo (cfg_wr_lo), .cfg_wr_burst (cfg_wr_burst),
    .cfg_wr_age_limit (cfg_wr_age_limit), .cfg_wr_preempt (cfg_wr_preempt),
    .cfg_refi_pb (cfg_refi_pb), .cfg_refi_phase (cfg_refi_phase),
    .cfg_rfm_thresh (cfg_rfm_thresh), .cfg_raa_imt (cfg_raa_imt), .cfg_rfm_en (cfg_rfm_en),
    .cmd_en (cmd_en),
    .req_valid (req_valid), .req_wr (req_wr), .req_blk (req_blk), .req_tag (req_tag),
    .req_qos (req_qos), .req_data (req_data), .req_credit (req_credit),
    .rsp_valid (rsp_valid), .rsp_ready (rsp_ready), .rsp_tag (rsp_tag),
    .rsp_data (rsp_data), .rsp_err (rsp_err), .rsp_wack (rsp_wack),
    .dfi_row_valid (dfi_row_valid), .dfi_row_cmd (dfi_row_cmd), .dfi_row_bank (dfi_row_bank),
    .dfi_row_addr (dfi_row_addr), .dfi_wrdata_valid (dfi_wrdata_valid), .dfi_wrdata (dfi_wrdata),
    .dfi_col_valid (dfi_col_valid), .dfi_col_cmd (dfi_col_cmd), .dfi_col_bank (dfi_col_bank),
    .dfi_col_addr (dfi_col_addr),
    .dfi_rddata_valid (dfi_rddata_valid), .dfi_rddata (dfi_rddata), .dfi_rdcode (dfi_rdcode),
    .busy (busy), .occupancy (occupancy), .err_rdfifo (err_rdfifo), .err_stall (err_stall),
    .sts_turning (sts_turning), .sts_ref_debt (sts_ref_debt), .sts_lecc_ce (sts_lecc_ce),
    .sts_lecc_ue (sts_lecc_ue), .sts_lecc_thresh (sts_lecc_thresh),
    .sts_rdfifo_level (sts_rdfifo_level)
  );

  // ---- reset (A1) ------------------------------------------------------------
  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (!rst_n);
  always @(posedge clk) if (f_past_valid) assume (rst_n);

  // ---- configuration is static, and the refresh bounds fv_refresh assumes ----
  always @(*) begin
    assume (cfg_refi_pb >= 16'd2);
    assume (cfg_refi_phase <= cfg_refi_pb);
    assume (cfg_rfm_thresh >= 8'd2);
    assume (cfg_raa_imt >= 8'd1);
  end
  always @(posedge clk)
    if (f_past_valid) begin
      assume (tcfg             == $past(tcfg));
      assume (lcfg             == $past(lcfg));
      assume (cfg_wr_hi        == $past(cfg_wr_hi));
      assume (cfg_wr_lo        == $past(cfg_wr_lo));
      assume (cfg_wr_burst     == $past(cfg_wr_burst));
      assume (cfg_wr_age_limit == $past(cfg_wr_age_limit));
      assume (cfg_wr_preempt   == $past(cfg_wr_preempt));
      assume (cfg_refi_pb      == $past(cfg_refi_pb));
      assume (cfg_refi_phase   == $past(cfg_refi_phase));
      assume (cfg_rfm_thresh   == $past(cfg_rfm_thresh));
      assume (cfg_raa_imt      == $past(cfg_raa_imt));
      assume (cfg_rfm_en       == $past(cfg_rfm_en));
    end

  // ---- the host obeys its credits (A8, rule H1) -----------------------------
  // occupancy is the NHI's outstanding count, proved equal to accepted minus
  // credited by fv_nhi_target (P-NHI-1).
  always @(*)
    if (f_past_valid && rst_n && req_valid)
      assume (occupancy < (TQ_IDX_W+1)'(TQ_DEPTH));

  // Nothing else is assumed: rsp_ready, the PHY's read returns (which the read-
  // pointer FIFO gates), the boot gate and the traffic are all free.

  // ---- reachability ----------------------------------------------------------
  logic col_wr, col_rd;
  assign col_wr = dfi_col_valid[0] && ((dfi_col_cmd[0] == COL_WR) || (dfi_col_cmd[0] == COL_WRA));
  assign col_rd = dfi_col_valid[0] && ((dfi_col_cmd[0] == COL_RD) || (dfi_col_cmd[0] == COL_RDA));

  logic [2:0] f_wr_issued;
  always @(posedge clk)
    if (!rst_n) f_wr_issued <= '0;
    else if (col_wr && (f_wr_issued != 3'd7)) f_wr_issued <= f_wr_issued + 3'd1;

  always @(posedge clk) if (f_past_valid && rst_n) begin
    c_write_issued  : cover (col_wr);
    c_read_issued   : cover (col_rd);
    c_two_writes    : cover (f_wr_issued >= 3'd2);
    c_read_answered : cover (rsp_valid && rsp_ready && !rsp_wack && (rsp_err == 2'd0));
    c_write_acked   : cover (rsp_valid && rsp_ready &&  rsp_wack && (rsp_err == 2'd0));
    c_fault         : cover (rsp_valid && rsp_ready && (rsp_err == 2'd3));
    c_backpressure  : cover (rsp_valid && !rsp_ready && (occupancy >= (TQ_IDX_W+1)'(2)));
  end

endmodule
