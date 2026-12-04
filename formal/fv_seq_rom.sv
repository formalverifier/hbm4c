// ---------------------------------------------------------------------------
// fv_seq_rom -- P-ROM-* (Rev 1.8, OPEN-14).
//
// hbm4_seq_rom is the boot script: constants, no state.  fv_init_seq proves
// the sequencer correct for ANY script; this proves the script it actually
// runs is well formed and in a legal order.  Two ROM copies are read at two
// free addresses a < b, so every ordering property below is stated over EVERY
// pair of instructions, not over one walk through the script.
//
// The order is the device's power-up contract (and Rev 1.0 shipped a boot
// with no PRECHARGE ALL at all, found only by resetting mid-operation):
//   CK start -> reset release -> PRECHARGE ALL -> MRS ... -> training -> lock
// ---------------------------------------------------------------------------
module fv_seq_rom (
  input logic       clk,
  input logic [8:0] a,
  input logic [8:0] b
);
  localparam logic [3:0] OP_NOP = 4'd0, OP_END = 4'd1, OP_WAIT = 4'd2, OP_BRANCH = 4'd3,
                         OP_MRS = 4'd4, OP_PHY = 4'd5, OP_PATTERN = 4'd6, OP_PREA = 4'd7;
  localparam logic [23:0] CK_START = 24'd1, PHY_RESET = 24'd2, PHY_LOCK = 24'd7;

  logic [31:0] da, db, dz;
  hbm4_seq_rom #(.DEPTH(512), .DELAY_SHIFT(0))  r_a (.addr (a), .data (da));
  hbm4_seq_rom #(.DEPTH(512), .DELAY_SHIFT(0))  r_b (.addr (b), .data (db));
  // The simulation build shortens every wait by a shift; a wait must never
  // shorten to zero, or it stops waiting at all.
  hbm4_seq_rom #(.DEPTH(512), .DELAY_SHIFT(23)) r_z (.addr (a), .data (dz));

  logic [3:0]  oa, ob, oz;
  logic [23:0] xa, xb, xz;
  assign {oa, xa} = {da[31:28], da[23:0]};
  assign {ob, xb} = {db[31:28], db[23:0]};
  assign {oz, xz} = {dz[31:28], dz[23:0]};

  always @(*) begin
    // P-ROM-1: every word is a real instruction, and the script is straight
    // line (no branch), so it always reaches its END.
    p_reserved_zero: assert (da[27:24] == 4'd0);
    p_known_opcode : assert ((oa <= OP_PREA) && (oa != OP_NOP));
    p_no_branch    : assert (oa != OP_BRANCH);
    // P-ROM-2: no wait is ever zero, at either delay setting.
    if (oa == OP_WAIT) p_wait_nonzero      : assert (xa != 24'd0);
    if (oz == OP_WAIT) p_wait_nonzero_short: assert (xz != 24'd0);

    if (a < b) begin
      // P-ROM-3: after an END there is only END.
      if (oa == OP_END) p_end_is_final: assert (ob == OP_END);
      // P-ROM-4: the power-up order, over every pair.
      if ((oa == OP_PHY) && (xa == PHY_RESET))
        p_ck_before_reset : assert (!((ob == OP_PHY) && (xb == CK_START)));
      if (oa == OP_PREA)
        p_reset_before_prea: assert (!((ob == OP_PHY) && (xb == PHY_RESET)));
      if (oa == OP_MRS)
        p_prea_before_mrs : assert (ob != OP_PREA);
      if ((oa == OP_PHY) && (xa == PHY_LOCK))
        p_lock_is_last    : assert (ob == OP_END);
    end
  end

  always @(posedge clk) begin
    c_mrs  : cover (oa == OP_MRS);
    c_prea : cover (oa == OP_PREA);
    c_lock : cover ((oa == OP_PHY) && (xa == PHY_LOCK));
  end

endmodule
