// ---------------------------------------------------------------------------
// fv_supervisor -- P-SUP-* (Rev 1.8, OPEN-14).
//
// The supervisor decides when the whole controller may take traffic.  Its one
// irreversible mistake would be to report ready while a stack is untrained:
// under FINE interleave one access in N_STACK would then go to a device that
// was never configured.  Its state is fully visible on its outputs (training
// = every stack_boot_start high, then ready or failed), so the properties
// below are stated from the outputs alone.
// ---------------------------------------------------------------------------
module fv_supervisor
  import hbm4_pkg::*;
(
  input logic               clk,
  input logic               rst_n,
  input logic               boot_start,
  input logic [N_STACK-1:0] stack_boot_done,
  input logic [N_STACK-1:0] stack_boot_error,
  input logic [N_STACK-1:0] stack_err,
  input logic [N_STACK-1:0] stack_busy,
  input logic               perf_snapshot_req,
  input logic [31:0]        irq_mask
);

  logic               ctrl_ready, boot_failed, perf_freeze, irq;
  logic [N_STACK-1:0] stack_boot_start;
  logic [31:0]        irq_status;

  hbm4_supervisor dut (
    .clk (clk), .rst_n (rst_n), .boot_start (boot_start),
    .ctrl_ready (ctrl_ready), .boot_failed (boot_failed),
    .stack_boot_done (stack_boot_done), .stack_boot_error (stack_boot_error),
    .stack_boot_start (stack_boot_start), .stack_err (stack_err),
    .stack_busy (stack_busy), .perf_snapshot_req (perf_snapshot_req),
    .perf_freeze (perf_freeze), .irq_status (irq_status), .irq_mask (irq_mask),
    .irq (irq)
  );

  reg f_past_valid = 1'b0;
  always @(posedge clk) f_past_valid <= 1'b1;
  always @(*) if (!f_past_valid) assume (!rst_n);
  always @(posedge clk) if (f_past_valid) assume (rst_n);

  logic training;
  assign training = |stack_boot_start;

  always @(posedge clk)
    if (f_past_valid && rst_n && $past(f_past_valid) && $past(rst_n)) begin
      // P-SUP-1: ready only after EVERY stack finished training, and none failed.
      if (ctrl_ready && !$past(ctrl_ready))
        p_ready_needs_all: assert ($past(training) && (&$past(stack_boot_done))
                                   && !(|$past(stack_boot_error)));
      // P-SUP-2: a failure is reported only for a real error during training,
      // and an error always wins over a simultaneous "done".
      if (boot_failed && !$past(boot_failed))
        p_failed_needs_error: assert ($past(training) && (|$past(stack_boot_error)));
      if ($past(training) && (|$past(stack_boot_error)))
        p_error_wins: assert (boot_failed);
      // P-SUP-3: both outcomes are final until reset.
      if ($past(ctrl_ready))  p_ready_sticky : assert (ctrl_ready);
      if ($past(boot_failed)) p_failed_sticky: assert (boot_failed);
      // P-SUP-5: the snapshot freeze is one edge after the request.
      p_freeze_edge: assert (perf_freeze == $past(perf_snapshot_req));
    end

  always @(posedge clk)
    if (f_past_valid && rst_n) begin
      // P-SUP-3: exactly one outcome, and never while training.
      p_exclusive: assert ((32'(ctrl_ready) + 32'(boot_failed) + 32'(training)) <= 1);
      // P-SUP-4: every stack starts together -- none trains alone.
      p_start_together: assert ((stack_boot_start == '0) || (&stack_boot_start));
      // P-SUP-6: the interrupt reports what happened, and only unmasked causes.
      p_irq_err   : assert (irq_status[0] == |stack_err);
      p_irq_fail  : assert (irq_status[1] == boot_failed);
      p_irq_ready : assert (irq_status[2] == ctrl_ready);
      p_irq_line  : assert (irq == |(irq_status & ~irq_mask));
    end

  always @(posedge clk) if (f_past_valid && rst_n) begin
    c_training : cover (training);
    c_ready    : cover (ctrl_ready);
    c_failed   : cover (boot_failed);
    c_irq      : cover (irq);
  end

endmodule
