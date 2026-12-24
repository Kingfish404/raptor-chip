`include "rapt.svh"

// Multi-wide ROB retirement lookahead window, registered grant-independent
// prefix reductions, and commit slot / store / branch selection.
module rapt_rou_commit_window #(
    parameter type RetireFlagsT = logic,
    parameter type UopT = rapt_pkg::uop_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned CommitWidth = rapt_pkg::CoreConfig.commit_width,
    parameter int unsigned CommitSlotBits = rapt_pkg::index_bits(CommitWidth),
    parameter int unsigned ActiveSteerCandidates =
        rapt_pkg::CoreConfig.steer_scan_entries - NumSlots,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter logic [NumCompletions-1:0] ControlFlowPorts = '1,
    parameter bit DirectDispatch = 1'b0,
    parameter bit RegisteredDrainCompletion = 1'b0
) (
    input logic clock,
    input logic flush_pipe,
    input logic fast_rewind_fire,
    input logic [RBits-1:0] recovery_owner,
    input logic [ROB_SIZE-1:0] rob_younger,
    input logic [RBits-1:0] rob_head,
    input RetireFlagsT registered_flags[ROB_SIZE],
    input UopT alloc_uop[NumSlots],
    input logic allocation_zero_elim[NumSlots],
    input logic deq_fire[NumSlots],
    input logic [RBits-1:0] rob_alloc[NumSlots],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic active_endpoint_fire[ActiveSteerCandidates],
    input logic [RBits-1:0] active_dispatch_index[ActiveSteerCandidates],
    /* verilator lint_on UNUSEDSIGNAL */
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input logic completion_mispredict[NumCompletions],
    input logic serialize_in_flight,
    input logic serial_restart,
    input logic recieved_trap,
    input logic hold_retirement,
    input logic sq_ready,
    input logic sq_empty,
    input logic writeback_done,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic debug_step,
    /* verilator lint_on UNUSEDSIGNAL */
    output RetireFlagsT allocation_flags[NumSlots],
    output logic [RBits-1:0] rob_head_next,
    output RetireFlagsT next_head[CommitWidth],
    output logic [RBits-1:0] commit_index[CommitWidth],
    output logic commit_fire[CommitWidth],
    output int unsigned commit_count,
    output logic [RBits-1:0] youngest_commit,
    output logic [RBits-1:0] store_commit,
    output logic [RBits-1:0] second_store_commit,
    output logic second_store_valid,
    output logic [CommitSlotBits-1:0] store_commit_slot,
    output logic store_commit_valid,
    output logic [RBits-1:0] branch_commit,
    output logic [CommitSlotBits-1:0] branch_commit_slot,
    output logic branch_commit_valid,
    output logic [CommitSlotBits-1:0] prior_branch_commit_slot,
    output logic prior_branch_commit_valid,
    output logic commit_branch_mispredict,
    output logic head0_valid,
    output logic head0_flush,
    output logic [CommitWidth-1:0] head_wb_q,
    output logic [CommitWidth-1:0] head_trap_q,
    output logic [CommitWidth-1:0] head_wen_q,
    output logic [CommitWidth-1:0] head_control_flow_q,
    output logic [CommitWidth-1:0] head_ras_op_q,
    output logic [CommitWidth-1:0] head_mispredict_q,
    output logic [CommitWidth-1:0] head_bpu_mispredict_q,
    output logic [CommitWidth-1:0] head_drains_sq_q,
    output logic [CommitWidth-1:0] head_special_non_trap_q,
    output logic head_atomic_q,
    output logic head_drain_q,
    output logic head_fence_time_q,
    output logic head_cbo_q,
    output logic head_cbo_inval_q,
    output logic head_fence_i_kind_q,
    output logic [CommitWidth-1:0] prefix_ready_q,
    output logic [CommitWidth-1:0] prefix_store_q,
    output logic [CommitWidth-1:0] prefix_drain_q,
    input logic reset
);
  localparam int StoreMarks  = CommitWidth >= 4 ? 2 : 1;
  localparam int BranchMarks = CommitWidth >= 4 ? 2 : 1;

  if (!(CommitWidth > 0 && ROB_SIZE >= CommitWidth)) begin : g_invalid_config
    $error("Invalid rapt_rou_commit_window configuration");
  end

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic serializing(input UopT u);
    return u.execute.sys.valid || u.execute.sys.fence_i
        || (u.execute.sys.fence && u.execute.sys.kind != rapt_pkg::SYS_CBO_ZERO);
  endfunction

  function automatic logic drains_sq_before_commit(input UopT u);
    // CBO.ZERO owns a speculative SQ entry.
    // It must commit that entry before it can drain, just like other stores.
    // SQ order preserves older stores, and the resident blocks load forwarding
    // until the complete zero block has drained. Fences/CBOM own no SQ entry.
    logic drains_without_sq;
    if (u.execute.sys.kind == rapt_pkg::SYS_FENCE) return !u.imm[1];
    drains_without_sq = !u.execute.memory.store
        || u.execute.sys.kind == rapt_pkg::SYS_CBO_CLEAN
        || u.execute.sys.kind == rapt_pkg::SYS_CBO_INVAL;
    return drains_without_sq && (u.execute.sys.fence || u.execute.sys.fence_i
        || (u.execute.sys.valid && u.execute.sys.kind != rapt_pkg::SYS_NORMAL
            && u.execute.sys.kind != rapt_pkg::SYS_TRANSLATION
            && u.execute.sys.kind != rapt_pkg::SYS_WRS));
  endfunction

  function automatic logic control_flow(input UopT u);
    return u.execute.branch.conditional || u.execute.branch.jump || u.execute.branch.indirect;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar s = 0; s < NumSlots; s++) begin : g_allocation_flags
    wire rapt_pkg::system_kind_t kind = alloc_uop[s].execute.sys.kind;
    always_comb begin
      allocation_flags[s] = '0;
      allocation_flags[s].state = allocation_zero_elim[s] ? rapt_pkg::ROB_WB
          : (DirectDispatch ? rapt_pkg::ROB_EX : rapt_pkg::ROB_DP);
      allocation_flags[s].trap = alloc_uop[s].trap;
      allocation_flags[s].wen = alloc_uop[s].execute.memory.store;
      allocation_flags[s].control_flow = control_flow(alloc_uop[s]);
      allocation_flags[s].ras_op = alloc_uop[s].execute.branch.ras.push
          || alloc_uop[s].execute.branch.ras.pop;
      allocation_flags[s].serializing = serializing(alloc_uop[s]);
      allocation_flags[s].atomic = alloc_uop[s].execute.memory.atomic;
      allocation_flags[s].drains_sq = drains_sq_before_commit(alloc_uop[s]);
      allocation_flags[s].cbo = kind inside {
        rapt_pkg::SYS_CBO_CLEAN, rapt_pkg::SYS_CBO_INVAL, rapt_pkg::SYS_CBO_ZERO
      };
      allocation_flags[s].fence_time = alloc_uop[s].execute.sys.fence && !allocation_flags[s].cbo;
      allocation_flags[s].cbo_inval = kind == rapt_pkg::SYS_CBO_INVAL;
      allocation_flags[s].fence_i_kind = kind == rapt_pkg::SYS_FENCE_I;
    end
  end

  // Retirement scans a contiguous prefix with explicit scalar-effect budgets.
  assign rob_head_next = RBits'((int'(rob_head) + commit_count) % ROB_SIZE);
  // Predict the next retirement window at this edge. Completion and retirement
  // use the same state priority as the ROB; no extra commit cycle is introduced.
  logic [CommitWidth-1:0] window_wb, window_store, window_drain, window_branch, window_ras_op;
  logic [CommitWidth-1:0] window_special, window_mispredict, window_bpu_mispredict, window_eligible;
  logic [CommitWidth-1:0] window_flush;
  logic [3:0] flush_on_grant_q;

  // A window of 2*CommitWidth consecutive entries visits each bank at most once.
  // Its row addresses depend only on the registered head, even across wraparound.
  localparam int WindowSize  = 2 * CommitWidth;
  localparam int WindowBanks = 1 << $clog2(WindowSize);
  RetireFlagsT base_head[CommitWidth];
  if (ROB_SIZE % WindowBanks == 0) begin : g_window_banks
    localparam int Rows = ROB_SIZE / WindowBanks;
    localparam int RowBits = rapt_pkg::index_bits(Rows);
    wire [RowBits-1:0] head_row = RowBits'(int'(rob_head) / WindowBanks);
    wire [RowBits-1:0] next_row = RowBits'((int'(head_row) + 1) % Rows);
    RetireFlagsT bank_data[WindowBanks];
    for (genvar b = 0; b < WindowBanks; b++) begin : g_bank
      RetireFlagsT rows[Rows];
      for (genvar r = 0; r < Rows; r++) begin : g_row
        assign rows[r] = registered_flags[r*WindowBanks+b];
      end
      wire wrapped = b < int'(rob_head) % WindowBanks;
      assign bank_data[b] = rows[wrapped?next_row : head_row];
    end
    for (genvar c = 0; c < CommitWidth; c++) begin : g_read
      wire [$clog2(WindowBanks)-1:0] bank = $clog2(WindowBanks)'(int'(rob_head_next) + c);
      assign base_head[c] = bank_data[bank];
    end
  end else begin : g_window_wrap
    // A short or uneven ring can revisit a bank before the end of the window.
    RetireFlagsT window[WindowSize];
    for (genvar w = 0; w < WindowSize; w++) begin : g_read
      wire [RBits-1:0] index = RBits'((int'(rob_head) + w) % ROB_SIZE);
      assign window[w] = registered_flags[index];
    end
    for (genvar c = 0; c < CommitWidth; c++) begin : g_select
      RetireFlagsT candidates[CommitWidth+1];
      for (genvar k = 0; k <= CommitWidth; k++) begin : g_cand
        assign candidates[k] = window[k+c];
      end
      assign base_head[c] = candidates[commit_count];
    end
  end

  for (genvar c = 0; c < CommitWidth; c++) begin : g_head_state
    wire [RBits-1:0] next_index = RBits'((int'(rob_head_next) + c) % ROB_SIZE);
    always_comb begin
      next_head[c] = base_head[c];
      for (int s = 0; s < NumSlots; s++)
      if (deq_fire[s] && rob_alloc[s] == next_index) next_head[c] = allocation_flags[s];
      if (!DirectDispatch) begin
        for (int s = 0; s < ActiveSteerCandidates; s++)
        if (active_endpoint_fire[s] && active_dispatch_index[s] == next_index)
          next_head[c].state = rapt_pkg::ROB_EX;
      end
      for (int p = 0; p < NumCompletions; p++) begin
        if (completion_valid[p] && completion[p].dest == next_index) begin
          next_head[c].state = rapt_pkg::ROB_WB;
          if (ControlFlowPorts[p] && completion[p].updates.control_flow) begin
            next_head[c].mispredict = completion_mispredict[p];
            next_head[c].bpu_mispredict = completion_mispredict[p];
          end
          if (completion[p].updates.memory)
            next_head[c].wen = completion[p].wen && !completion[p].trap;
          if (completion[p].updates.exception) next_head[c].trap = completion[p].trap;
`ifndef SYNTHESIS
          next_head[c].difftest_skip = completion[p].difftest_skip;
`endif
        end
      end
      for (int k = 0; k < CommitWidth; k++) begin
        if (commit_fire[k] && commit_index[k] == next_index) begin
          next_head[c].state = rapt_pkg::ROB_CM;
          next_head[c].trap = 1'b0;
          next_head[c].wen = 1'b0;
          next_head[c].bpu_mispredict = 1'b0;
        end
      end
      if (fast_rewind_fire && next_index == recovery_owner) next_head[c].mispredict = 1'b0;
      if (fast_rewind_fire && rob_younger[next_index]) begin
        next_head[c].state = rapt_pkg::ROB_CM;
        next_head[c].trap = 1'b0;
        next_head[c].wen = 1'b0;
        next_head[c].mispredict = 1'b0;
        next_head[c].bpu_mispredict = 1'b0;
      end
      if (reset || flush_pipe) begin
        next_head[c].state = rapt_pkg::ROB_CM;
        next_head[c].bpu_mispredict = 1'b0;
      end
    end
`ifdef SYNTHESIS
    wire special_non_trap_next = next_head[c].atomic;
`else
    wire special_non_trap_next = next_head[c].atomic || next_head[c].difftest_skip;
`endif
    assign window_wb[c] = next_head[c].state == rapt_pkg::ROB_WB;
    assign window_store[c] = next_head[c].wen;
    assign window_drain[c] = next_head[c].drains_sq;
    assign window_branch[c] = next_head[c].control_flow;
    assign window_ras_op[c] = next_head[c].ras_op;
    assign window_special[c] = next_head[c].trap || special_non_trap_next;
    assign window_mispredict[c] = next_head[c].mispredict;
    assign window_bpu_mispredict[c] = next_head[c].bpu_mispredict;
    wire retiring_branch = window_branch[c] && window_mispredict[c];
    if (c == 0) begin : g_first
      assign window_flush[c] = retiring_branch || next_head[c].trap
          || next_head[c].atomic || (next_head[c].serializing && serial_restart);
      assign window_eligible[c] = window_wb[c];
    end else begin : g_later
      wire earlier_stores_full = $countones(window_store[c-1:0]) >= StoreMarks;
      wire earlier_branches_full = $countones(window_branch[c-1:0]) >= BranchMarks;
      wire earlier_branch = |window_branch[c-1:0];
      wire earlier_bpu_mispredict = (BranchMarks > 1)
          && |(window_branch[c-1:0] & window_bpu_mispredict[c-1:0]);
      wire earlier_ras_op = (BranchMarks > 1) && |window_ras_op[c-1:0];
      wire branch_mispred_conflict = (BranchMarks > 1) && earlier_branch
          && (window_mispredict[c] || window_bpu_mispredict[c] || earlier_bpu_mispredict);
      assign window_flush[c] = retiring_branch;
      assign window_eligible[c] = window_wb[c] && !window_special[c] && !window_special[c-1]
          && !window_mispredict[c-1] && !(window_store[c] && earlier_stores_full)
          && !(window_branch[c] && (earlier_branches_full || branch_mispred_conflict))
          && !(window_ras_op[c] && earlier_ras_op);
    end
    // Grants can arrive late from the store queue. Register the owner's
    // resource requirements and the grant-independent retirement decision.
    always_ff @(posedge clock) begin
      prefix_ready_q[c] <= !reset && !flush_pipe && (&window_eligible[c:0]);
      prefix_store_q[c] <= |window_store[c:0];
      prefix_drain_q[c] <= |window_drain[c:0];
    end
    always_ff @(posedge clock) begin
      head_wb_q[c] <= window_wb[c];
      head_trap_q[c] <= next_head[c].trap;
      head_wen_q[c] <= window_store[c];
      head_control_flow_q[c] <= window_branch[c];
      head_ras_op_q[c] <= window_ras_op[c];
      head_mispredict_q[c] <= window_mispredict[c];
      head_bpu_mispredict_q[c] <= window_bpu_mispredict[c];
      head_drains_sq_q[c] <= window_drain[c];
      head_special_non_trap_q[c] <= special_non_trap_next;
      if (reset || flush_pipe) begin
        head_wb_q[c] <= 1'b0;
        head_trap_q[c] <= 1'b0;
        head_wen_q[c] <= 1'b0;
        head_control_flow_q[c] <= 1'b0;
        head_ras_op_q[c] <= 1'b0;
        head_mispredict_q[c] <= 1'b0;
        head_bpu_mispredict_q[c] <= 1'b0;
        head_drains_sq_q[c] <= 1'b0;
        head_special_non_trap_q[c] <= 1'b0;
      end
    end
  end

  // Precompute the redirect for the four possible external grant combinations
  // while advancing the retirement window. The grant mux alone remains on
  // the outbound path to every speculative owner in the core.
  for (genvar g = 0; g < 4; g++) begin : g_flush_grants
    logic [CommitWidth-1:0] redirect;
    for (genvar c = 0; c < CommitWidth; c++) begin : g_prefix
      assign redirect[c] = window_flush[c] && (&window_eligible[c:0])
          && (g[0] || !(|window_store[c:0])) && (g[1] || !(|window_drain[c:0]));
    end
    always_ff @(posedge clock) flush_on_grant_q[g] <= !reset && !flush_pipe && (|redirect);
  end

  always_ff @(posedge clock) begin
    head_atomic_q <= next_head[0].atomic;
    head_drain_q <= next_head[0].state == rapt_pkg::ROB_WB && next_head[0].drains_sq;
    head_fence_time_q <= next_head[0].fence_time;
    head_cbo_q <= next_head[0].cbo;
    head_cbo_inval_q <= next_head[0].cbo_inval;
    head_fence_i_kind_q <= next_head[0].fence_i_kind;
    if (reset || flush_pipe) begin
      head_atomic_q <= 1'b0;
      head_drain_q <= 1'b0;
      head_fence_time_q <= 1'b0;
      head_cbo_q <= 1'b0;
      head_cbo_inval_q <= 1'b0;
      head_fence_i_kind_q <= 1'b0;
    end
  end

  // A registered completion already includes the SQ ordering point. Admission
  // serializes its owner, so no younger store can appear before retirement.
  // Special operations retire alone. The registered prefix limits SQ marks and BPU updates.
  logic [CommitWidth-1:0] retiring_mispredict;
  wire drain_ready = writeback_done && (RegisteredDrainCompletion || sq_empty);
  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_index
    assign commit_index[c] = RBits'((int'(rob_head) + c) % ROB_SIZE);
    // Resolve external grants for the complete prefix in parallel.
    wire store_ready = !prefix_store_q[c] || sq_ready;
    wire ordered_ready = !prefix_drain_q[c] || drain_ready;
    assign commit_fire[c] = !reset && !recieved_trap && !hold_retirement && prefix_ready_q[c]
        && (c == 0 || !serialize_in_flight) && store_ready && ordered_ready;
`ifdef RAPT_SVA_ACTIVE
    // Compare the grant-independent decision with a scan of the registered owners.
    logic expected_fire;
    always_comb begin
      automatic int stores = 0;
      automatic int branches = 0;
      automatic logic bpu_mispred_seen = 0;
      automatic logic ras_seen = 0;
      expected_fire = !reset && !recieved_trap && !hold_retirement;
      for (int i = 0; i <= c; i++) begin
        automatic logic special = head_trap_q[i] || head_special_non_trap_q[i]
            || (i == 0 && serialize_in_flight);
        automatic logic store_ok = !head_wen_q[i] || (sq_ready && stores < StoreMarks);
        automatic logic branch_ok = !head_control_flow_q[i]
            || (branches < BranchMarks
                && (branches == 0
                    || (!head_mispredict_q[i] && !head_bpu_mispredict_q[i] && !bpu_mispred_seen)));
        automatic logic ras_ok = !head_ras_op_q[i] || !ras_seen;
        expected_fire &= head_wb_q[i] && store_ok
            && (!head_drains_sq_q[i] || drain_ready) && branch_ok && ras_ok
            && (!special || (i == 0 && c == 0)) && (i == c || !head_mispredict_q[i]);
        stores += int'(head_wen_q[i]);
        branches += int'(head_control_flow_q[i]);
        bpu_mispred_seen |= head_control_flow_q[i] && head_bpu_mispredict_q[i];
        ras_seen |= head_ras_op_q[i];
      end
    end
    `RAPT_SVA(clock, reset, ROB_COMMIT_PREFIX_EQUIVALENT, commit_fire[c] == expected_fire)
`endif
    assign retiring_mispredict[c] = commit_fire[c] && head_control_flow_q[c]
        && head_mispredict_q[c];
  end

  always_comb begin
    commit_count = 0;
    youngest_commit = rob_head;
    store_commit = rob_head;
    second_store_commit = rob_head;
    second_store_valid = 1'b0;
    branch_commit = rob_head;
    branch_commit_slot = '0;
    prior_branch_commit_slot = '0;
    prior_branch_commit_valid = 1'b0;
    store_commit_slot = '0;
    store_commit_valid = 1'b0;
    branch_commit_valid = 1'b0;
    for (int c = 0; c < CommitWidth; c++) begin
      if (commit_fire[c]) begin
        commit_count = c + 1;
        youngest_commit = commit_index[c];
        if (head_wen_q[c]) begin
          if (StoreMarks == 2 && store_commit_valid) begin
            second_store_commit = commit_index[c];
            second_store_valid = 1'b1;
          end else begin
            store_commit = commit_index[c];
            store_commit_slot = CommitSlotBits'(c);
            store_commit_valid = 1'b1;
          end
        end
        if (head_control_flow_q[c]) begin
          if (BranchMarks == 2 && branch_commit_valid) begin
            prior_branch_commit_slot = branch_commit_slot;
            prior_branch_commit_valid = 1'b1;
          end
          branch_commit = commit_index[c];
          branch_commit_slot = CommitSlotBits'(c);
          branch_commit_valid = 1'b1;
        end
      end
    end
  end

  assign commit_branch_mispredict = |retiring_mispredict;
  assign head0_valid = recieved_trap || commit_fire[0];
  wire grant_redirect = flush_on_grant_q[{drain_ready, sq_ready}];
  assign head0_flush = recieved_trap || (!reset && !hold_retirement && grant_redirect);
`ifdef RAPT_SVA_ACTIVE
  wire commit_redirect = commit_branch_mispredict || (commit_fire[0]
      && ((serialize_in_flight && serial_restart) || head_trap_q[0] || head_atomic_q));
  `RAPT_SVA(clock, reset, ROB_FLUSH_GRANT_EQUIVALENT,
            head0_flush == (recieved_trap || commit_redirect))
`endif
  `RAPT_SVA_IMPLY(clock, reset, DEBUG_STEP_ONE_COMMIT, debug_step, commit_count <= 1)
  for (genvar c = 1; c < CommitWidth; c++) begin : g_commit_contract
    `RAPT_SVA_IMPLY(clock, reset, ROB_COMMIT_PREFIX, commit_fire[c], commit_fire[c-1])
  end
endmodule
