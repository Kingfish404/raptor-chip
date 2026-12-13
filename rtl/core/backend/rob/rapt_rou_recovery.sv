`include "rapt.svh"
`include "rapt_if.svh"

// Branch misprediction resolution, oldest recovery tracking, checkpoint
// release, younger-owner age masking, and fast branch rewind control.
module rapt_rou_recovery #(
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int unsigned CheckpointEntries = rapt_pkg::CoreConfig.branch_checkpoints,
    parameter int unsigned CheckpointBits = rapt_pkg::index_bits(CheckpointEntries),
    parameter int unsigned PcW = `RAPT_PC_BITS_OF(`RAPT_XLEN),
    parameter logic [NumCompletions-1:0] ControlFlowPorts = '1,
    parameter int unsigned BranchPortIdx = 0,
    parameter bit DirectDispatch = 1'b0,
    parameter bit DirectRenameInput = 1'b0,
    parameter bit EarlyBranchRecovery = 1'b0,
    parameter bit FastBranchRewind = 1'b0
) (
    input logic clock,
    input logic flush_pipe,
    input logic [RBits-1:0] rob_head,
    input logic [ROB_SIZE-1:0] rob_entry_busy,
    input logic [ROB_SIZE-1:0] rob_entry_wb,
    input logic [ROB_SIZE-1:0] rob_trap,
    input logic rob_control_flow[ROB_SIZE],
    input logic rob_conditional[ROB_SIZE],
    input logic rob_checkpoint_valid[ROB_SIZE],
    input logic [CheckpointBits-1:0] rob_checkpoint[ROB_SIZE],
    input logic [GenerationBits-1:0] rob_owner_generation[ROB_SIZE],
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    /* verilator lint_off UNUSEDSIGNAL */
    input CompletionT early_branch,
    input logic [PcW-1:0] prediction_cf[NumCompletions],
    input logic [PcW-1:0] prediction_early,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic commit_branch_mispredict,
    input logic [RBits-1:0] branch_commit,
    input logic recieved_trap,
    input logic debug_halt,
    input logic debug_halt_flush,
    input logic debug_resume_flush,
    input logic [PcW-1:0] debug_resume_pc,
    input logic debug_step,
    input logic debug_break_entry,
    input logic head0_trap,
    input logic serialize_in_flight,
    input logic head0_atomic,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic checkpoint_restore_hit_i,
    input logic lsu_younger_busy_i,
    /* verilator lint_on UNUSEDSIGNAL */
    rapt_recovery_if.source recovery,
    checkpoint_release_if.source checkpoint_release,
    output logic completion_mispredict[NumCompletions],
    output logic [CheckpointBits-1:0] prediction_index_cf[NumCompletions],
    output logic [CheckpointBits-1:0] prediction_index_early,
    output logic recovery_pending,
    output logic [RBits-1:0] recovery_owner,
    output logic [PcW-1:0] recovery_target,
    output logic recovery_taken,
    output logic [GenerationBits-1:0] recovery_generation,
    output logic recovery_owner_current,
    output logic recovery_announced,
    output logic [ROB_SIZE-1:0] rob_younger,
    output logic fast_rewind_fire,
    input logic reset
);
`ifndef SYNTHESIS
  if (!(checkpoint_release.Ports == NumCompletions)) begin : g_invalid_config_0
    $error("Invalid rapt_rou_recovery checkpoint_release configuration");
  end
  if (!(recovery.CheckpointBits == CheckpointBits)) begin : g_invalid_config_1
    $error("Invalid rapt_rou_recovery checkpoint width");
  end
`endif

  logic [PcW:0] recovery_payload;
  logic [RBits-1:0] recovery_announced_owner;
  logic [PcW-1:0] recovery_announced_target;
  logic [GenerationBits-1:0] recovery_announced_generation;
  logic recovery_candidate_valid[NumCompletions];
  logic [RBits-1:0] recovery_candidate_index[NumCompletions];
  logic [GenerationBits-1:0] recovery_candidate_generation[NumCompletions];
  logic [PcW:0] recovery_candidate_payload[NumCompletions];

  if (!EarlyBranchRecovery || !ControlFlowPorts[BranchPortIdx]) begin : g_no_early_pred
    assign prediction_index_early = '0;
  end

  for (genvar p = 0; p < NumCompletions; p++) begin : g_control_flow_completion
    if (ControlFlowPorts[p]) begin : g_resolve
      wire [RBits-1:0] owner = completion[p].dest;
      wire [CheckpointBits-1:0] checkpoint = rob_checkpoint[owner];
      wire has_target = int'(owner) < ROB_SIZE && rob_checkpoint_valid[owner]
          && int'(checkpoint) < CheckpointEntries;
      assign prediction_index_cf[p] = checkpoint;
      // Decode has already corrected direct jumps. Only conditional and
      // indirect branches carry a checkpoint prediction into execution.
      assign completion_mispredict[p] = has_target
          ? (completion[p].npc[PcW-1:1] != prediction_cf[p][PcW-1:1]
              || (rob_conditional[owner]
                  && completion[p].btaken != prediction_cf[p][0]))
          : completion[p].mispredict;
      if (EarlyBranchRecovery && p == BranchPortIdx) begin : g_early_branch_recovery
        wire [RBits-1:0] eb_owner = early_branch.dest;
        wire [CheckpointBits-1:0] eb_checkpoint = rob_checkpoint[eb_owner];
        wire eb_has_target = int'(eb_owner) < ROB_SIZE && rob_checkpoint_valid[eb_owner]
            && int'(eb_checkpoint) < CheckpointEntries;
        wire eb_mispredict = eb_has_target
            ? (early_branch.npc[PcW-1:1] != prediction_early[PcW-1:1]
                || (rob_conditional[eb_owner]
                    && early_branch.btaken != prediction_early[0]))
            : early_branch.mispredict;
        assign prediction_index_early = eb_checkpoint;
        assign recovery_candidate_valid[p] = early_branch.valid
            && early_branch.updates.control_flow && eb_mispredict && !early_branch.trap
            && !rob_trap[eb_owner] && rob_control_flow[eb_owner];
        assign recovery_candidate_index[p] = eb_owner;
        assign recovery_candidate_generation[p] = early_branch.generation;
        assign recovery_candidate_payload[p] = {early_branch.npc, early_branch.btaken};
      end else begin : g_registered_branch_recovery
        assign recovery_candidate_valid[p] = completion_valid[p]
            && completion[p].updates.control_flow
            && completion_mispredict[p] && !completion[p].trap
            && !rob_trap[owner] && rob_control_flow[owner];
        // Only valid publishes this payload; the verdict need not gate target data.
        assign recovery_candidate_index[p] = owner;
        assign recovery_candidate_generation[p] = completion[p].generation;
        assign recovery_candidate_payload[p] = {completion[p].npc, completion[p].btaken};
      end
      assign checkpoint_release.valid[p] = completion_valid[p]
          && completion[p].updates.control_flow && !completion_mispredict[p] && !completion[p].trap
          && int'(owner) < ROB_SIZE && rob_checkpoint_valid[owner] && rob_control_flow[owner];
      assign checkpoint_release.checkpoint[p] = checkpoint_release.valid[p] ? checkpoint : '0;
    end else begin : g_no_control_flow
      assign prediction_index_cf[p] = '0;
      assign completion_mispredict[p] = 1'b0;
      assign recovery_candidate_valid[p] = 1'b0;
      assign recovery_candidate_index[p] = '0;
      assign recovery_candidate_generation[p] = '0;
      assign recovery_candidate_payload[p] = '0;
      assign checkpoint_release.valid[p] = 1'b0;
      assign checkpoint_release.checkpoint[p] = '0;
      `RAPT_SVA_IMPLY(clock, reset, ROU_CONTROL_FLOW_PORT, completion[p].valid,
                      !completion[p].updates.control_flow)
    end
  end

  rapt_recovery_pending #(
      .Entries(ROB_SIZE),
      .Ports(NumCompletions),
      .PortMask(ControlFlowPorts),
      .CandidatesValidated(1'b1),
      .Xlen(PcW + 1),
      .GenerationBits(GenerationBits)
  ) recovery_request (
      .clock(clock),
      .reset(reset),
      .flush(flush_pipe || fast_rewind_fire),
      .live(rob_entry_busy),
      .head(rob_head),
      .owner_generation(rob_owner_generation),
      .candidate_generation(recovery_candidate_generation),
      .candidate_valid(recovery_candidate_valid),
      .candidate_index(recovery_candidate_index),
      .candidate_target(recovery_candidate_payload),
      .pending(recovery_pending),
      .owner(recovery_owner),
      .target(recovery_payload),
      .generation(recovery_generation)
  );

  assign {recovery_target, recovery_taken} = recovery_payload;
  assign recovery_owner_current = int'(recovery_owner) < ROB_SIZE
      && rob_entry_busy[recovery_owner]
      && rob_owner_generation[recovery_owner] == recovery_generation;
  assign recovery.pending = recovery_pending || debug_resume_flush;
  assign recovery.redirect_valid = debug_resume_flush || (recovery_pending && recovery_owner_current
      && (!recovery_announced
          || recovery_owner != recovery_announced_owner
          || recovery_generation != recovery_announced_generation
          || recovery_target != recovery_announced_target));
  // Only the already-announced, nontrapping recovery owner can preserve the
  // target stream across precise cleanup. An older exception, interrupt,
  // serializing operation or a newly superseding recovery still flushes it.
  assign recovery.preserve_fetch = flush_pipe && commit_branch_mispredict
      && !recieved_trap && !debug_halt_flush && !debug_step && !debug_break_entry && !head0_trap
      && !serialize_in_flight && !head0_atomic
      && recovery_pending && recovery_owner_current && recovery_announced
      && !recovery.redirect_valid && branch_commit == recovery_owner;
  assign recovery.taken = recovery_taken;
  assign recovery.owner = recovery_owner;
  assign recovery.head = rob_head;
  assign recovery.generation = recovery_generation;
  assign recovery.target = debug_resume_flush ? debug_resume_pc : recovery_target;
  assign recovery.checkpoint_valid = recovery_pending && recovery_owner_current
      && rob_checkpoint_valid[recovery_owner];
  assign recovery.checkpoint = rob_checkpoint[recovery_owner];

  logic [ROB_SIZE-1:0] rob_older_mask;
  rapt_rob_age_mask #(
      .Entries  (ROB_SIZE),
      .IndexBits(RBits)
  ) recovery_younger_mask (
      .pending(rob_entry_busy),
      .fence(1'b1),
      .head(rob_head),
      .owner(recovery_owner),
      .eligible(rob_older_mask)
  );
  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_rob_younger
    assign rob_younger[e] = rob_entry_busy[e] && !rob_older_mask[e] && RBits'(e) != recovery_owner;
  end

  logic any_recovery_candidate;
  always_comb begin
    any_recovery_candidate = 1'b0;
    for (int p = 0; p < NumCompletions; p++) any_recovery_candidate |= recovery_candidate_valid[p];
  end

  wire recovery_owner_wb_or_completing = rob_entry_wb[recovery_owner]
      || (EarlyBranchRecovery && completion_valid[BranchPortIdx]
          && completion[BranchPortIdx].dest == recovery_owner
          && completion[BranchPortIdx].updates.control_flow);
  assign fast_rewind_fire = DirectDispatch && DirectRenameInput && FastBranchRewind
      && recovery_pending && recovery_owner_current && recovery_owner_wb_or_completing
      && !debug_resume_flush && !debug_halt && !debug_step && !recieved_trap
      && !flush_pipe && !reset && !any_recovery_candidate && !serialize_in_flight
      && !lsu_younger_busy_i
      && (recovery.redirect_valid
          ? (recovery.checkpoint_valid && checkpoint_restore_hit_i)
          : (recovery_announced && checkpoint_restore_hit_i));
  assign recovery.fast_rewind = fast_rewind_fire;

  always_ff @(posedge clock) begin
    if (reset || flush_pipe || fast_rewind_fire || !recovery_pending) begin
      recovery_announced <= 1'b0;
      // Metadata comparisons are ignored while !recovery_announced. Every
      // new announcement captures the complete identity/target together.
    end else if (recovery.redirect_valid) begin
      recovery_announced <= 1'b1;
      recovery_announced_owner <= recovery_owner;
      recovery_announced_target <= recovery_target;
      recovery_announced_generation <= recovery_generation;
    end
  end
endmodule
