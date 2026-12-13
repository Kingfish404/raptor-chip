`include "rapt.svh"

// Parallel pairwise oldest-exception tracker for the ROU.
// Keeps a single full-width exception record (cause, tval, and H-extension
// guest fault fields) for the earliest live synchronous trap in ROB order.
module rapt_rou_exception_tracker #(
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    /* verilator lint_off UNUSEDPARAM */
    parameter int unsigned IntegerSystemPort = rapt_pkg::CoreConfig.integer_system_port,
    /* verilator lint_on UNUSEDPARAM */
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned XLEN = rapt_pkg::CoreConfig.xlen
) (
    input logic clock,
    input logic flush_pipe,
    input logic fast_rewind_fire,
    input logic [RBits-1:0] rob_head,
    input logic [ROB_SIZE-1:0] rob_younger,
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input logic deq_fire[NumSlots],
    input logic [RBits-1:0] rob_alloc[NumSlots],
    /* verilator lint_off UNUSEDSIGNAL */
    input SlotT allocation[NumSlots],
    /* verilator lint_on UNUSEDSIGNAL */
    output logic oldest_exception_valid,
    output logic [RBits-1:0] oldest_exception_owner,
    output logic [5:0] oldest_exception_cause,
    output logic [XLEN-1:0] oldest_exception_tval,
`ifdef RAPT_H_EXTENSION
    input logic [XLEN-1:2] ifetch_gpf_gpa_i,
    input logic ifetch_gpf_ptw_i,
    output logic [XLEN-1:2] oldest_exception_gpaddr,
    output logic oldest_exception_gptw,
    output logic oldest_exception_explicit_guest,
`endif
    input logic reset
);
`ifdef RAPT_H_EXTENSION
  function automatic logic is_hmem_trap_cause(input logic [5:0] c);
    return c == 6'(`RAPT_CAUSE_LOAD_MISALIGNED) || c == 6'(`RAPT_CAUSE_LOAD_ACC_FAULT)
        || c == 6'(`RAPT_CAUSE_STORE_MISALIGNED) || c == 6'(`RAPT_CAUSE_STORE_ACC_FAULT)
        || c == 6'(`RAPT_CAUSE_LOAD_PAGE_FAULT) || c == 6'(`RAPT_CAUSE_STORE_PAGE_FAULT)
        || c == 6'(`RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT)
        || c == 6'(`RAPT_CAUSE_STORE_GUEST_PAGE_FAULT);
  endfunction
`endif

  function automatic logic older_rob_owner(input logic [RBits-1:0] lhs,
                                           input logic [RBits-1:0] rhs);
    // Equivalent to `RAPT_ROB_YOUNGER(rhs, lhs, rob_head)`, but subtract-then-
    // compare maps shorter on the oldest-exception tracker path (W4 RV64 OOC:
    // the three-compare form cost 0.29 ns there). Keep this form at this site.
    // Configured ROB sizes are powers of two; retain the generic modulo case
    // for parameterized tests. Both compare circular distance from the head.
    if ((ROB_SIZE & (ROB_SIZE - 1)) == 0) return RBits'(lhs - rob_head) < RBits'(rhs - rob_head);
    else
      return (int'(lhs) + ROB_SIZE - int'(rob_head)) % ROB_SIZE
          < (int'(rhs) + ROB_SIZE - int'(rob_head)) % ROB_SIZE;
  endfunction

  // Parallel oldest-exception selection:
  // Any existing or completing ROB owner is strictly older than newly
  // allocated slots (at rob_tail), and deq_fire[0..NumSlots-1] are already
  // in program order. This collapses the 10-deep serial age chain to 1 level.
  logic exception_next_valid;
  logic [RBits-1:0] exception_next_owner;
  logic [5:0] exception_next_cause;
  logic [XLEN-1:0] exception_next_tval;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] exception_next_gpaddr;
  logic exception_next_gptw;
  logic exception_next_explicit_guest;
`endif
  logic [NumCompletions:0] exc_cand_valid;
  logic [RBits-1:0] exc_cand_owner[NumCompletions+1];
  logic [5:0] exc_cand_cause[NumCompletions+1];
  logic [XLEN-1:0] exc_cand_tval[NumCompletions+1];
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] exc_cand_gpaddr[NumCompletions+1];
  logic exc_cand_gptw[NumCompletions+1];
  logic exc_cand_explicit_guest[NumCompletions+1];
`endif
  logic [NumCompletions:0] exc_cand_win;

  always_comb begin
    exc_cand_valid[0] = oldest_exception_valid
        && !(fast_rewind_fire && rob_younger[oldest_exception_owner]);
    exc_cand_owner[0] = oldest_exception_owner;
    exc_cand_cause[0] = oldest_exception_cause;
    exc_cand_tval[0]  = oldest_exception_tval;
`ifdef RAPT_H_EXTENSION
    exc_cand_gpaddr[0] = oldest_exception_gpaddr;
    exc_cand_gptw[0] = oldest_exception_gptw;
    exc_cand_explicit_guest[0] = oldest_exception_explicit_guest;
`endif
    for (int p = 0; p < NumCompletions; p++) begin
      exc_cand_valid[p+1] = completion_valid[p] && completion[p].updates.exception
          && completion[p].trap
          && !(fast_rewind_fire && rob_younger[completion[p].dest]);
      exc_cand_owner[p+1] = completion[p].dest;
      exc_cand_cause[p+1] = completion[p].cause;
      exc_cand_tval[p+1]  = completion[p].tval;
`ifdef RAPT_H_EXTENSION
      if (completion[p].cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT)) begin
        exc_cand_gpaddr[p+1] = ifetch_gpf_gpa_i;
        exc_cand_gptw[p+1] = ifetch_gpf_ptw_i;
        exc_cand_explicit_guest[p+1] = 1'b0;
      end else begin
        exc_cand_gpaddr[p+1] = completion[p].result[XLEN-3:0];
        exc_cand_gptw[p+1] = completion[p].result[XLEN-2];
        exc_cand_explicit_guest[p+1] = (p == int'(IntegerSystemPort))
            && is_hmem_trap_cause(completion[p].cause) && completion[p].result[XLEN-1];
      end
`endif
    end
    // Parallel pairwise oldest-win (higher index breaks same-owner tie, matching
    // completion-updates-existing priority).
    for (int i = 0; i <= NumCompletions; i++) begin
      automatic logic beaten;
      beaten = 1'b0;
      for (int j = 0; j <= NumCompletions; j++) begin
        if (i != j && exc_cand_valid[j]) begin
          if (older_rob_owner(
                  exc_cand_owner[j], exc_cand_owner[i]
              ) || (exc_cand_owner[j] == exc_cand_owner[i] && j > i)) begin
            beaten = 1'b1;
          end
        end
      end
      exc_cand_win[i] = exc_cand_valid[i] && !beaten;
    end
  end

  always_comb begin
    automatic logic alloc_trap_found;
    exception_next_valid = |exc_cand_valid;
    exception_next_owner = oldest_exception_owner;
    exception_next_cause = oldest_exception_cause;
    exception_next_tval  = oldest_exception_tval;
`ifdef RAPT_H_EXTENSION
    exception_next_gpaddr = oldest_exception_gpaddr;
    exception_next_gptw = oldest_exception_gptw;
    exception_next_explicit_guest = oldest_exception_explicit_guest;
`endif
    if (|exc_cand_valid) begin
      exception_next_owner = '0;
      exception_next_cause = '0;
      exception_next_tval  = '0;
`ifdef RAPT_H_EXTENSION
      exception_next_gpaddr = '0;
      exception_next_gptw = 1'b0;
      exception_next_explicit_guest = 1'b0;
`endif
      for (int i = 0; i <= NumCompletions; i++) begin
        if (exc_cand_win[i]) begin
          exception_next_owner = exc_cand_owner[i];
          exception_next_cause = exc_cand_cause[i];
          exception_next_tval  = exc_cand_tval[i];
`ifdef RAPT_H_EXTENSION
          exception_next_gpaddr = exc_cand_gpaddr[i];
          exception_next_gptw = exc_cand_gptw[i];
          exception_next_explicit_guest = exc_cand_explicit_guest[i];
`endif
        end
      end
    end else begin
      alloc_trap_found = 1'b0;
      for (int s = 0; s < NumSlots; s++) begin
        if (!alloc_trap_found && deq_fire[s] && allocation[s].uop.trap) begin
          alloc_trap_found = 1'b1;
          exception_next_valid = 1'b1;
          exception_next_owner = rob_alloc[s];
          exception_next_cause = allocation[s].uop.cause;
          exception_next_tval  = `RAPT_UOP_TVAL(XLEN, allocation[s].uop);
`ifdef RAPT_H_EXTENSION
          exception_next_gpaddr =
              (allocation[s].uop.cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT))
              ? ifetch_gpf_gpa_i : '0;
          exception_next_gptw =
              (allocation[s].uop.cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT))
              && ifetch_gpf_ptw_i;
          exception_next_explicit_guest = 1'b0;
`endif
        end
      end
    end
  end

  always_ff @(posedge clock) begin
    // Only valid publishes the exception payload; cancellation wins last.
    oldest_exception_valid <= exception_next_valid;
    oldest_exception_owner <= exception_next_owner;
    oldest_exception_cause <= exception_next_cause;
    oldest_exception_tval  <= exception_next_tval;
`ifdef RAPT_H_EXTENSION
    oldest_exception_gpaddr <= exception_next_gpaddr;
    oldest_exception_gptw <= exception_next_gptw;
    oldest_exception_explicit_guest <= exception_next_explicit_guest;
`endif
    if (reset || flush_pipe) oldest_exception_valid <= 1'b0;
  end
endmodule
