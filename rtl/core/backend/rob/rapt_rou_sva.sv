`include "rapt.svh"

// Cross-module SVA contracts for rapt_rou. Instantiated only under RAPT_SVA_ACTIVE.
module rapt_rou_sva #(
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter type UopT = rapt_pkg::uop_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter type RetireFlagsT = logic,
    parameter type RetireUopT = logic,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned ScanEntries = rapt_pkg::CoreConfig.steer_scan_entries,
    parameter int unsigned CommitWidth = rapt_pkg::CoreConfig.commit_width,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned IIQ_SIZE = rapt_pkg::CoreConfig.dispatch_entries,
    parameter int unsigned PcW = `RAPT_PC_BITS_OF(`RAPT_XLEN),
    parameter int unsigned BranchPortIdx = 0,
    parameter bit RegisteredDrainCompletion = 1'b0,
    parameter bit EarlyBranchRecovery = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input logic clock,
    input logic flush_pipe,
    input logic flush_apply,
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] rob_head,
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] rob_head_next,
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] h0,
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] rob_alloc[NumSlots],
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] commit_index[CommitWidth],
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] dispatch_index[ScanEntries],
    input logic dispatch_from_allocation[ScanEntries],
    input logic [rapt_pkg::index_bits(NumSlots)-1:0] dispatch_source_slot[ScanEntries],
    input logic endpoint_fire[ScanEntries],
    input rapt_pkg::rob_entry_t rob_entry[ROB_SIZE],
    input logic [ROB_SIZE-1:0] rob_entry_busy,
    input logic rob_control_flow[ROB_SIZE],
    input logic rob_ras_op[ROB_SIZE],
    input logic rob_serializing[ROB_SIZE],
    input logic [ROB_SIZE-1:0] rob_bpu_mispredict,
    input logic rob_drains_sq[ROB_SIZE],
    input logic rob_atomic[ROB_SIZE],
    input RetireFlagsT next_head[CommitWidth],
    input RetireFlagsT reference_next[ROB_SIZE],
    input RetireUopT commit_uop0,
    input logic [CommitWidth-1:0] head_wb_q,
    input logic [CommitWidth-1:0] head_trap_q,
    input logic [CommitWidth-1:0] head_wen_q,
    input logic [CommitWidth-1:0] head_control_flow_q,
    input logic [CommitWidth-1:0] head_ras_op_q,
    input logic [CommitWidth-1:0] head_mispredict_q,
    input logic [CommitWidth-1:0] head_bpu_mispredict_q,
    input logic [CommitWidth-1:0] head_drains_sq_q,
    input logic [CommitWidth-1:0] head_special_non_trap_q,
    input logic head_atomic_q,
    input logic head_drain_q,
    input logic head_fence_time_q,
    input logic head_cbo_q,
    input logic head_cbo_inval_q,
    input logic head_fence_i_kind_q,
    input logic head0_valid,
    input logic commit_fire[CommitWidth],
    input int unsigned commit_count,
    input logic commit_trap,
    input logic deq_fire[NumSlots],
    input int unsigned dispatch_count,
    input logic [rapt_pkg::index_bits(IIQ_SIZE)-1:0] deq_index[NumSlots],
    input UopT uoq_uops[IIQ_SIZE],
    input logic uoq_checkpoint_valid[IIQ_SIZE],
    input SlotT allocation[NumSlots],
    input logic admission_serial[NumSlots],
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input logic completion_mispredict[NumCompletions],
    input logic enq_fire0,
    input logic rob_empty,
    input logic serialize_in_flight,
    input logic serial_vector_q,
    input logic serial_restart,
    input logic oldest_exception_valid,
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] oldest_exception_owner,
    input logic recovery_pending,
    input logic [rapt_pkg::index_bits(ROB_SIZE)-1:0] recovery_owner,
    input logic recovery_redirect_valid,
    input logic debug_step,
    input logic debug_step_issued_q,
    input logic debug_halt,
    input logic debug_halt_flush,
    input logic debug_resume_flush,
    input logic debug_resume_ack,
    input logic [PcW-1:0] debug_resume_pc,
    input logic debug_ebreak,
    input logic rou_csr_valid,
    input logic rou_cmu_slot0_valid,
    input logic writeback_drain,
    input logic writeback_clean,
    input logic writeback_done,
    input logic sq_empty,
    input logic fp_retire_valid0,
    input logic fp_commit_dirty,
    input logic [PcW-1:0] commit_npc_q,
    input logic [PcW-1:0] youngest_npc,
    input logic async_trap_pending,
    input logic recieved_trap,
    input logic [PcW-1:0] trap_pc,
    input logic reset
    /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int RBits = rapt_pkg::index_bits(ROB_SIZE);

  function automatic logic commit_special(input logic [RBits-1:0] e, input logic head_serial);
`ifdef SYNTHESIS
    return head_serial || rob_entry[e].trap || rob_atomic[e];
`else
    return head_serial || rob_entry[e].trap || rob_atomic[e] || rob_entry[e].difftest_skip;
`endif
  endfunction

  for (genvar c = 0; c < CommitWidth; c++) begin : g_window_equiv_sva
`ifdef RAPT_SVA_ACTIVE
    wire [RBits-1:0] next_index = RBits'((int'(rob_head_next) + c) % ROB_SIZE);
    wire [RBits-1:0] owner = commit_index[c];
`ifdef SYNTHESIS
    wire special_non_trap = rob_atomic[owner];
`else
    wire special_non_trap = rob_atomic[owner] || rob_entry[owner].difftest_skip;
`endif
    wire flags_match = head_trap_q[c] == rob_entry[owner].trap
        && head_wen_q[c] == rob_entry[owner].wen
        && head_control_flow_q[c] == rob_control_flow[owner]
        && head_ras_op_q[c] == rob_ras_op[owner]
        && head_mispredict_q[c] == rob_entry[owner].mispredict
        && head_bpu_mispredict_q[c] == rob_bpu_mispredict[owner]
        && head_drains_sq_q[c] == rob_drains_sq[owner]
        && head_special_non_trap_q[c] == special_non_trap
        && (c != 0 || head_atomic_q == rob_atomic[owner]);
    wire head_wb_matches = head_wb_q[c] == (rob_entry[owner].state == rapt_pkg::ROB_WB);
    wire serial_matches = rob_serializing[owner] == (c == 0 && serialize_in_flight);
    wire retiring_trap = rob_entry[owner].trap;
    wire no_gpr_destination = rob_entry[owner].rd == '0;
    wire retiring_special = commit_special(owner, rob_serializing[owner]);
    wire retiring_memory_fence = rob_drains_sq[owner];
`endif
    `RAPT_SVA(clock, reset, ROB_WINDOW_BYPASS_EQUIVALENT,
              next_head[c] === reference_next[next_index])
    `RAPT_SVA_IMPLY(clock, reset, ROB_HEAD_FLAGS_EQUIVALENT, rob_entry_busy[owner], flags_match)
    `RAPT_SVA(clock, reset, ROB_HEAD_WB_EQUIVALENT, head_wb_matches)
    `RAPT_SVA_IMPLY(clock, reset, ROB_HEAD_SERIAL_EQUIVALENT, head_wb_q[c], serial_matches)
    `RAPT_SVA_IMPLY(clock, reset, ROB_TRAP_HAS_NO_GPR_DEST, commit_fire[c] && retiring_trap,
                    no_gpr_destination)
    `RAPT_SVA_IMPLY(clock, reset, ROB_COMMIT_NEEDS_BUSY, commit_fire[c], rob_entry_busy[owner])
    `RAPT_SVA_IMPLY(clock, reset, ROB_SPECIAL_RETIRES_ALONE, commit_fire[c] && retiring_special,
                    commit_count == 1)
    `RAPT_SVA_IMPLY(clock, reset, ROB_MEMORY_FENCE_DRAINS_MEMORY,
                    commit_fire[c] && retiring_memory_fence, sq_empty && writeback_done)
  end

`ifdef RAPT_SVA_ACTIVE
  wire head_drain_matches = head_drain_q == (rob_entry_busy[rob_head]
      && rob_entry[rob_head].state == rapt_pkg::ROB_WB && rob_drains_sq[rob_head]);
  wire uop_head_cbo = commit_uop0.execute.sys.kind == rapt_pkg::SYS_CBO_CLEAN
      || commit_uop0.execute.sys.kind == rapt_pkg::SYS_CBO_INVAL
      || commit_uop0.execute.sys.kind == rapt_pkg::SYS_CBO_ZERO;
  wire head_sys_meta_matches = !rob_entry_busy[h0] || (head_cbo_q == uop_head_cbo
      && head_cbo_inval_q == (commit_uop0.execute.sys.kind == rapt_pkg::SYS_CBO_INVAL)
      && head_fence_i_kind_q == (commit_uop0.execute.sys.kind == rapt_pkg::SYS_FENCE_I)
      && head_fence_time_q == (commit_uop0.execute.sys.fence && !uop_head_cbo));
  wire [RBits-1:0] first_alloc = rob_alloc[0];
  wire sva_vector_commit = commit_fire[0] && serialize_in_flight && serial_vector_q;
  wire sva_sys_serializing_commit = commit_fire[0] && serialize_in_flight && serial_restart;
  wire sva_keep_fetch_commit = commit_fire[0] && serialize_in_flight && !serial_restart
      && !head_trap_q[0] && !head_atomic_q;
  wire recovery_owner_early_completing = EarlyBranchRecovery && completion_valid[BranchPortIdx]
      && completion[BranchPortIdx].dest == recovery_owner && completion_mispredict[BranchPortIdx];
  wire recovery_owner_live = rob_entry_busy[recovery_owner]
      && (rob_entry[recovery_owner].mispredict || recovery_owner_early_completing);
`endif
  `RAPT_SVA(clock, reset, ROB_HEAD_DRAIN_EQUIVALENT, head_drain_matches)
  `RAPT_SVA(clock, reset, ROB_HEAD_SYS_META_EQUIVALENT, head_sys_meta_matches)
  `RAPT_SVA_IMPLY(clock, reset, ROB_TRAP_HAS_OLDEST_CAUSE, commit_fire[0] && commit_trap,
                  oldest_exception_valid && oldest_exception_owner == h0)
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_STEP_ONE_OWNER, debug_step && debug_step_issued_q, !enq_fire0)
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_RESUME_DRAINED, debug_resume_flush,
                  rob_empty && flush_pipe && recovery_redirect_valid)
  `RAPT_SVA_NEXT(clock, reset, DEBUG_RESUME_PC, debug_resume_flush,
                 debug_resume_ack && flush_apply && commit_npc_q == $past(debug_resume_pc))
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_EBREAK_NO_TRAP, debug_ebreak,
                  !rou_csr_valid && !rou_cmu_slot0_valid)
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_HALT_CLEAN_DRAIN, debug_halt_flush,
                  writeback_drain && writeback_clean && writeback_done)
  if (RegisteredDrainCompletion) begin : g_registered_drain_contract
    `RAPT_SVA_IMPLY(clock, reset, ROB_DRAIN_DONE_INCLUDES_STORES, writeback_drain && writeback_done,
                    sq_empty)
    `RAPT_SVA_IMPLY(clock, reset, ROB_DRAIN_OWNER_SERIALIZED, writeback_drain,
                    dispatch_count == 0 && (serialize_in_flight || (debug_halt && rob_empty)))
  end
  `RAPT_SVA_NEXT(clock, reset || flush_pipe, ROB_SERIAL_ENTERS_AT_HEAD,
                 deq_fire[0] && admission_serial[0], rob_head == $past(first_alloc))
  for (genvar s = 0; s < NumSlots; s++) begin : g_allocate_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_DISPATCH_SYSOP_ONEHOT, deq_fire[s], $onehot0(
                    {
                      uoq_uops[deq_index[s]].execute.sys.ecall,
                      uoq_uops[deq_index[s]].execute.sys.ebreak,
                      uoq_uops[deq_index[s]].execute.sys.mret,
                      uoq_uops[deq_index[s]].execute.sys.sret
                    }
                    ))
`ifdef RAPT_SVA_ACTIVE
    wire needs_checkpoint = allocation[s].uop.execute.branch.conditional
        || allocation[s].uop.execute.branch.indirect;
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_CHECKPOINT_MATCHES_CONTROL_FLOW, deq_fire[s],
                    uoq_checkpoint_valid[deq_index[s]] == needs_checkpoint)
`endif
    for (genvar p = 0; p < NumCompletions; p++) begin : g_no_alias
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_DISPATCH_WB_NO_ALIAS,
                      deq_fire[s] && completion_valid[p], rob_alloc[s] != completion[p].dest)
    end
  end
  for (genvar s = 0; s < ScanEntries; s++) begin : g_endpoint_dispatch_contract
`ifdef RAPT_SVA_ACTIVE
    wire endpoint_owned = (rob_entry_busy[dispatch_index[s]]
        && rob_entry[dispatch_index[s]].state == rapt_pkg::ROB_DP)
        || (dispatch_from_allocation[s] && deq_fire[dispatch_source_slot[s]]
            && dispatch_index[s] == rob_alloc[dispatch_source_slot[s]]);
`endif
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_ENDPOINT_ACCEPTS_PENDING, endpoint_fire[s],
                    endpoint_owned)
  end
  `RAPT_SVA_IMPLY(clock, reset, ROB_SYS_SERIALIZING_FLUSH, sva_sys_serializing_commit, flush_pipe)
  `RAPT_SVA_IMPLY(clock, reset, ROB_SERIAL_KEEP_FETCH, sva_keep_fetch_commit, !flush_pipe)
  `RAPT_SVA_NEXT(clock, reset, ROB_SERIAL_RETIRE_RELEASE, sva_keep_fetch_commit,
                 !serialize_in_flight)
  `RAPT_SVA_IMPLY(clock, reset, ROB_VECTOR_FP_COMMIT_BEFORE_ALLOCATE,
                  sva_vector_commit && fp_retire_valid0, fp_commit_dirty && dispatch_count == 0)
  `RAPT_SVA_NEXT(clock, reset, ROB_VECTOR_COMMIT_BOUNDARY, sva_vector_commit && !flush_pipe,
                 rob_empty && commit_npc_q == $past(youngest_npc))
  `RAPT_SVA_NEXT(clock, reset, ROB_VECTOR_INTERRUPT_PC,
                 sva_vector_commit && !flush_pipe && async_trap_pending,
                 recieved_trap && trap_pc == $past(youngest_npc))
  `RAPT_SVA_NEXT(clock, reset, ROB_IDLE_INTERRUPT_CAPTURE,
                 rob_empty && async_trap_pending && !head0_valid, recieved_trap && trap_pc == $past
                 (commit_npc_q))
  `RAPT_SVA_NEXT(clock, reset, ROB_ORPHAN_SERIALIZE_LOCK_CLEARS, serialize_in_flight && rob_empty,
                 !serialize_in_flight)
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_RECOVERY_STOPS_YOUNGER_DISPATCH,
                  recovery_pending, dispatch_count == 0)
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_RECOVERY_OWNER_IS_LIVE, recovery_pending,
                  recovery_owner_live)
  for (genvar s = 1; s < NumSlots; s++) begin : g_dispatch_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_DISPATCH_PREFIX, deq_fire[s], deq_fire[s-1])
  end
  for (genvar p = 0; p < NumCompletions; p++) begin : g_completion_contract
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_COMPLETION_LIVE, completion_valid[p],
                    rob_entry_busy[completion[p].dest])
    for (genvar q = p + 1; q < NumCompletions; q++) begin : g_unique
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_COMPLETION_UNIQUE,
                      completion_valid[p] && completion_valid[q],
                      completion[p].dest != completion[q].dest
              || completion[p].generation != completion[q].generation)
    end
  end
endmodule
