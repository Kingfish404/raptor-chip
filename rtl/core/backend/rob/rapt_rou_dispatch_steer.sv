`include "rapt.svh"
`include "rapt_if.svh"

// ROB dispatch steering, operand spill storage, registered dispatch window
// (or direct dispatch), and late PRF/wake operand resolution.
module rapt_rou_dispatch_steer #(
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter type UopT = rapt_pkg::uop_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned ScanEntries = rapt_pkg::CoreConfig.steer_scan_entries,
    parameter int unsigned SteerCandidates = ScanEntries,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned SlotBits = rapt_pkg::index_bits(NumSlots),
    parameter int unsigned OperandSpillEntries = rapt_pkg::CoreConfig.operand_spill_entries,
    parameter int unsigned SpillBits = rapt_pkg::index_bits(OperandSpillEntries),
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned NumDependencies = rapt_pkg::CoreConfig.completion_dependencies,
    parameter int unsigned PLEN = rapt_pkg::index_bits(rapt_pkg::CoreConfig.phys_regs),
    parameter int unsigned GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int unsigned XLEN = rapt_pkg::CoreConfig.xlen,
    parameter bit SeparateOperandWake = 1'b0,
    parameter bit RegisteredDispatchPayload = 1'b0,
    parameter bit TagOnlyDispatch = 1'b0,
    parameter bit DerivedConstants = 1'b0,
    parameter bit DirectDispatch = 1'b0,
    parameter int unsigned ActiveSteerCandidates = ScanEntries - NumSlots,
    parameter int unsigned ActiveCandidateBits = rapt_pkg::index_bits(ActiveSteerCandidates)
) (
    input logic clock,
    input logic flush_pipe,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic debug_halt,
    input logic recovery_pending,
    input logic [RBits-1:0] recovery_owner,
    input logic serialize_in_flight,
    input logic serial_can_enter,
    input logic [RBits-1:0] rob_head,
    input logic [ROB_SIZE-1:0] rob_dispatch_pending,
    input logic [ROB_SIZE-1:0] rob_vector_mem_live,
    input logic [GenerationBits-1:0] rob_entry_generation[ROB_SIZE],
    input logic [PLEN-1:0] rob_entry_prs[ROB_SIZE],
    input logic [PLEN-1:0] rob_entry_prd[ROB_SIZE],
    input rapt_pkg::execution_domain_t rob_domain[ROB_SIZE],
    input logic [SpillBits-1:0] rob_dp_spill[ROB_SIZE],
    input logic deq_fire[NumSlots],
    input logic [RBits-1:0] rob_alloc[NumSlots],
    input SlotT allocation[NumSlots],
    input logic allocation_zero_elim[NumSlots],
    input logic admission_present[NumSlots],
    input logic admission_rob_available[NumSlots],
    input logic admission_serial[NumSlots],
    input logic admission_eligible[NumSlots],
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input CompletionT operand_wake[NumCompletions],
    input logic candidate_ready[SteerCandidates],
    input logic selected_valid[NumSlots],
    input logic [rapt_pkg::index_bits(SteerCandidates)-1:0] selected_candidate[NumSlots],
    input logic [2:0][63:0] fp_value[NumSlots],
    input rapt_pkg::fp_wait_t [2:0] fp_wait[NumSlots],
    /* verilator lint_on UNUSEDSIGNAL */
    exu_prf_if.master exu_prf,
    output SlotT dispatch[NumSlots],
    output rapt_pkg::execution_domain_t candidate_domain[SteerCandidates],
    output logic candidate_valid[SteerCandidates],
    output logic [2:0] fp_used[NumSlots],
    output logic spill_allocate_ready[NumSlots],
    output logic [SpillBits-1:0] spill_allocate_index[NumSlots],
    output logic [SpillBits-1:0] spill_read_index_slot[NumSlots],
    output logic [RBits-1:0] active_dispatch_index[ActiveSteerCandidates],
    output logic active_endpoint_fire[ActiveSteerCandidates],
    output logic [ActiveCandidateBits-1:0] active_slot[NumSlots],
    output logic endpoint_fire[ScanEntries],
    output logic [RBits-1:0] dispatch_index[ScanEntries],
    output logic dispatch_from_allocation[ScanEntries],
    output logic [SlotBits-1:0] dispatch_source_slot[ScanEntries],
    output int unsigned steer_candidate_count,
    output int unsigned endpoint_count,
    output int unsigned steer_bypass_count,
    output logic steer_oldest_blocked,
    input logic reset
);
  if (!(NumSlots > 0 && ScanEntries > 2 * NumSlots
      && ROB_SIZE >= ScanEntries - 2 * NumSlots)) begin : g_invalid_config_0
    $error("Invalid rapt_rou_dispatch_steer window configuration");
  end
  if (!((DirectDispatch && SteerCandidates == NumSlots)
      || SteerCandidates == ScanEntries
      || SteerCandidates == ScanEntries - NumSlots)) begin : g_invalid_steer_candidates
    $error("Invalid rapt_rou_dispatch_steer steer candidate configuration");
  end
  if (!(OperandSpillEntries >= NumSlots && OperandSpillEntries <= ROB_SIZE)) begin : g_invalid_spill
    $error("Invalid rapt_rou_dispatch_steer operand spill configuration");
  end
  if (!(NumDependencies >= 3 && $bits(
          dispatch[0].dep_valid
      ) == NumDependencies)) begin : g_invalid_deps
    $error("Invalid rapt_rou_dispatch_steer dependency configuration");
  end

  function automatic logic is_vector_memory(input UopT u);
`ifdef RAPT_V_EXTENSION
    begin
      /* verilator lint_off UNUSEDSIGNAL */
      automatic rapt_pkg::uop_t v = rapt_pkg::uop_t'(u);
      /* verilator lint_on UNUSEDSIGNAL */
      return ($bits(
          UopT
      ) == $bits(
          v
      )) && v.execute.vector && (v.imm[6:0] == 7'h07 || v.imm[6:0] == 7'h27);
    end
`else
    return 1'b0 & (|u.pc);
`endif
  endfunction

  localparam int NWB = NumCompletions;
  localparam int SpillXlen = TagOnlyDispatch ? 2 : XLEN;
  localparam int WindowResident = ScanEntries - 2 * NumSlots;
  localparam int ValueReadPorts = NumSlots + (RegisteredDispatchPayload ? WindowResident : 0);

  logic wb_valid_v[NWB];
  wire spill_completion_valid[NWB];
  logic [PLEN-1:0] wb_prd_v[NWB];
  logic [XLEN-1:0] wb_res_v[NWB];
  logic [SpillXlen-1:0] spill_wb_res[NWB];
  logic spill_allocate_valid[NumSlots];
  logic [SpillXlen-1:0] spill_allocate_op1[NumSlots], spill_allocate_op2[NumSlots];
  logic [PLEN-1:0] spill_allocate_pr1[NumSlots], spill_allocate_pr2[NumSlots];
  UopT spill_allocate_uop[NumSlots], spill_read_uop[ValueReadPorts];
  /* verilator lint_off UNUSEDSIGNAL */
  logic spill_release_valid[NumSlots];
  logic [SpillBits-1:0] spill_release_index[NumSlots];
  logic spill_read_valid[ValueReadPorts];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [SpillBits-1:0] spill_read_index[ValueReadPorts];
  logic [SpillXlen-1:0] spill_read_op1[ValueReadPorts], spill_read_op2[ValueReadPorts];
  logic [PLEN-1:0] spill_read_pr1[ValueReadPorts], spill_read_pr2[ValueReadPorts];

  for (genvar s = 0; s < NumSlots; s++) begin : g_spill_alloc_ports
    assign spill_allocate_valid[s] = !DirectDispatch && admission_eligible[s]
        && !allocation_zero_elim[s] && spill_allocate_ready[s];
    always_comb begin
      spill_allocate_uop[s] = allocation[s].uop;
      spill_allocate_uop[s].execute.branch.predicted_taken = 1'b0;
    end
    assign spill_allocate_op1[s] = SpillXlen'(allocation[s].op1);
    assign spill_allocate_op2[s] = SpillXlen'(allocation[s].op2);
    assign spill_allocate_pr1[s] = allocation[s].pr1;
    assign spill_allocate_pr2[s] = allocation[s].pr2;
    assign spill_read_index_slot[s] = spill_read_index[s];
  end

  for (genvar p = 0; p < NWB; p++) begin : g_wb_capture
    assign spill_completion_valid[p] = 1'b0;
    assign spill_wb_res[p] = SpillXlen'(wb_res_v[p]);
    if (SeparateOperandWake) begin : g_operand
      // Every operand holder observes the same accepted event, including
      // values bypassed into execution queues on their allocation edge.
      assign wb_valid_v[p] = operand_wake[p].valid && operand_wake[p].rd != 0;
      assign wb_prd_v[p]   = operand_wake[p].prd;
      assign wb_res_v[p]   = operand_wake[p].result;
    end else begin : g_completion
      assign wb_valid_v[p] = completion_valid[p] && completion[p].rd != 0;
      assign wb_prd_v[p]   = completion[p].prd;
      assign wb_res_v[p]   = completion[p].result;
    end
  end

  if (!DirectDispatch) begin : g_operand_spill
    rapt_operand_value_spill #(
        .Xlen(SpillXlen),
        .UopT(UopT),
        .PhysBits(PLEN),
        .SpillEntries(OperandSpillEntries),
        .AllocateWidth(NumSlots),
        .ReleaseWidth(NumSlots),
        .ReadPorts(ValueReadPorts),
        .CompletionPorts(NWB),
        .SpillBits(SpillBits),
        .ResolveAtDispatch(1'b1)
    ) operand_values (
        .clock,
        .reset,
        .flush(flush_pipe),
        .allocate_valid(spill_allocate_valid),
        .allocate_uop(spill_allocate_uop),
        .allocate_op1(spill_allocate_op1),
        .allocate_op2(spill_allocate_op2),
        .allocate_pr1(spill_allocate_pr1),
        .allocate_pr2(spill_allocate_pr2),
        .allocate_ready(spill_allocate_ready),
        .allocate_index(spill_allocate_index),
        .release_valid(spill_release_valid),
        .release_index(spill_release_index),
        .read_index(spill_read_index),
        .read_valid(spill_read_valid),
        .read_uop(spill_read_uop),
        .read_op1(spill_read_op1),
        .read_op2(spill_read_op2),
        .read_pr1(spill_read_pr1),
        .read_pr2(spill_read_pr2),
        // Spilled operands are immutable; register sources resolve at dispatch.
        .completion_valid(spill_completion_valid),
        .completion_prd(wb_prd_v),
        .completion_result(spill_wb_res)
    );
  end else begin : g_no_operand_spill
    for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_tie
      assign spill_allocate_ready[s] = 1'b1;
      assign spill_allocate_index[s] = '0;
    end
    for (genvar r = 0; r < ValueReadPorts; r++) begin : g_read_tie
      assign spill_read_valid[r] = 1'b0;
      assign spill_read_uop[r] = '0;
      assign spill_read_op1[r] = '0;
      assign spill_read_op2[r] = '0;
      assign spill_read_pr1[r] = '0;
      assign spill_read_pr2[r] = '0;
    end
  end

  // Allocated owners wait in ROB_DP and are steered to execution domains
  // through a registered window (rapt_rob_dispatch_window): the full-ROB age
  // ranking finishes before the edge instead of feeding operand reads and
  // queue writes. Each lane carries the owner's immutable steering payload:
  // generation, destination/stale PRF tags, execution domain, and spill slot.
  typedef struct packed {
    logic [GenerationBits-1:0] generation;
    logic [PLEN-1:0] prs;
    logic [PLEN-1:0] prd;
    rapt_pkg::execution_domain_t domain;
    logic [SpillBits-1:0] spill;
  } steer_payload_t;
  localparam int SteerPayloadBits = $bits(steer_payload_t);
  /* verilator lint_off UNUSEDSIGNAL */
  logic window_candidate_valid[ScanEntries];
  logic window_candidate_ready[ScanEntries];
  logic [SteerPayloadBits-1:0] candidate_payload[ScanEntries];
  logic window_prefetch_valid[WindowResident];
  logic [SteerPayloadBits-1:0] window_prefetch_payload[WindowResident];
  /* verilator lint_on UNUSEDSIGNAL */
  UopT candidate_uop[ActiveSteerCandidates];
  steer_payload_t active_meta[ActiveSteerCandidates];
  logic selected_in_range[NumSlots];
  logic selected_active[NumSlots];

  if (!DirectDispatch) begin : g_window_dispatch
    logic [SteerPayloadBits-1:0] entry_payload[ROB_SIZE];
    logic [SteerPayloadBits-1:0] incoming_payload[NumSlots];
    logic window_incoming_valid[NumSlots];
    for (genvar e = 0; e < ROB_SIZE; e++) begin : g_entry_payload
      assign entry_payload[e] = {
        rob_entry_generation[e], rob_entry_prs[e], rob_entry_prd[e], rob_domain[e], rob_dp_spill[e]
      };
    end
    for (genvar s = 0; s < NumSlots; s++) begin : g_incoming_payload
      assign window_incoming_valid[s] = deq_fire[s] && !allocation_zero_elim[s];
      assign incoming_payload[s] = {
        allocation[s].generation,
        allocation[s].prs,
        allocation[s].prd,
        allocation[s].uop.schedule.domain,
        spill_allocate_index[s]
      };
    end
    logic oldest_vec_mem_valid;
    logic [RBits-1:0] oldest_vec_mem_owner;
    always_comb begin
      oldest_vec_mem_valid = 1'b0;
      oldest_vec_mem_owner = rob_head;
      for (int k = 0; k < ROB_SIZE; k++) begin
        automatic logic [RBits-1:0] idx = RBits'((int'(rob_head) + k) % ROB_SIZE);
        if (!oldest_vec_mem_valid && rob_vector_mem_live[idx]) begin
          oldest_vec_mem_valid = 1'b1;
          oldest_vec_mem_owner = idx;
        end
      end
    end
    logic [ROB_SIZE-1:0] rob_dispatch_eligible, vec_mem_older_mask, window_dispatch_eligible;
    rapt_rob_age_mask #(
        .Entries  (ROB_SIZE),
        .IndexBits(RBits)
    ) recovery_dispatch_mask (
        .pending(rob_dispatch_pending),
        .fence(recovery_pending),
        .head(rob_head),
        .owner(recovery_owner),
        .eligible(rob_dispatch_eligible)
    );
    rapt_rob_age_mask #(
        .Entries  (ROB_SIZE),
        .IndexBits(RBits)
    ) vec_mem_dispatch_mask (
        .pending(rob_dispatch_pending),
        .fence(oldest_vec_mem_valid),
        .head(rob_head),
        .owner(oldest_vec_mem_owner),
        .eligible(vec_mem_older_mask)
    );
    for (genvar e = 0; e < ROB_SIZE; e++) begin : g_window_vec_mem_gate
      wire scalar_mem_entry = rob_domain[e] == rapt_pkg::DOMAIN_MEMORY;
      assign window_dispatch_eligible[e] = rob_dispatch_eligible[e]
          && !(scalar_mem_entry && oldest_vec_mem_valid && !vec_mem_older_mask[e]);
    end
    rapt_rob_dispatch_window #(
        .Entries(ROB_SIZE),
        .Width(NumSlots),
        .ScanEntries(ScanEntries),
        .IndexBits(RBits),
        .PayloadBits(SteerPayloadBits),
        .AllocationBypass(1'b0)
    ) select (
        .clock(clock),
        .reset(reset),
        .flush(flush_pipe),
        .pending(rob_dispatch_pending),
        .eligible(window_dispatch_eligible),
        .head(rob_head),
        .entry_payload(entry_payload),
        .incoming_valid(window_incoming_valid),
        .incoming_index(rob_alloc),
        .incoming_payload(incoming_payload),
        .endpoint_ready(window_candidate_ready),
        .candidate_valid(window_candidate_valid),
        .candidate_index(dispatch_index),
        .candidate_payload(candidate_payload),
        .candidate_incoming(dispatch_from_allocation),
        .candidate_source_slot(dispatch_source_slot),
        .accepted(endpoint_fire),
        .candidate_count(steer_candidate_count),
        .accepted_count(endpoint_count),
        .bypass_count(steer_bypass_count),
        .oldest_blocked(steer_oldest_blocked),
        .prefetch_valid(window_prefetch_valid),
        .prefetch_payload(window_prefetch_payload)
    );
  end else begin : g_direct_dispatch
    logic lane_older_vec_mem[NumSlots];
    always_comb begin
      automatic logic seen;
      seen = |rob_vector_mem_live;
      for (int s = 0; s < NumSlots; s++) begin
        lane_older_vec_mem[s] = seen;
        seen |= admission_present[s] && is_vector_memory(allocation[s].uop);
      end
    end
    logic pre_elig[NumSlots];
    for (genvar s = 0; s < NumSlots; s++) begin : g_pre_elig
      wire vec_mem_blocks_scalar_mem = lane_older_vec_mem[s]
          && (allocation[s].uop.schedule.domain == rapt_pkg::DOMAIN_MEMORY);
      wire base_ok = admission_present[s] && admission_rob_available[s]
          && !reset && !flush_pipe && !debug_halt && !recovery_pending
          && !serialize_in_flight && (!admission_serial[s] || (s == 0 && serial_can_enter))
          && !vec_mem_blocks_scalar_mem;
      if (s == 0) begin : g_first
        assign pre_elig[0] = base_ok;
      end else begin : g_next
        assign pre_elig[s] = pre_elig[s-1] && !admission_serial[s-1] && base_ok;
      end
    end
    for (genvar c = 0; c < ScanEntries; c++) begin : g_direct_scan
      if (c < NumSlots) begin : g_lane
        assign window_candidate_valid[c] = pre_elig[c] && !allocation_zero_elim[c];
        assign dispatch_index[c] = rob_alloc[c];
        assign candidate_payload[c] = {
          allocation[c].generation,
          allocation[c].prs,
          allocation[c].prd,
          allocation[c].uop.schedule.domain,
          {SpillBits{1'b0}}
        };
        assign dispatch_from_allocation[c] = 1'b1;
        assign dispatch_source_slot[c] = SlotBits'(c);
        assign endpoint_fire[c] = window_candidate_valid[c] && window_candidate_ready[c];
      end else begin : g_unused
        assign window_candidate_valid[c] = 1'b0;
        assign dispatch_index[c] = '0;
        assign candidate_payload[c] = '0;
        assign dispatch_from_allocation[c] = 1'b0;
        assign dispatch_source_slot[c] = '0;
        assign endpoint_fire[c] = 1'b0;
      end
    end
    for (genvar r = 0; r < WindowResident; r++) begin : g_no_prefetch
      assign window_prefetch_valid[r] = 1'b0;
      assign window_prefetch_payload[r] = '0;
    end
    always_comb begin
      steer_candidate_count = 0;
      endpoint_count = 0;
      for (int s = 0; s < NumSlots; s++) begin
        steer_candidate_count += int'(window_candidate_valid[s]);
        endpoint_count += int'(endpoint_fire[s]);
      end
      steer_bypass_count = endpoint_count;
      steer_oldest_blocked = window_candidate_valid[0] && !endpoint_fire[0];
    end
  end

  for (genvar c = 0; c < ScanEntries; c++) begin : g_window_bridge
    if (c < SteerCandidates) begin : g_exposed
      assign candidate_valid[c] = window_candidate_valid[c];
      assign window_candidate_ready[c] = candidate_ready[c];
    end else begin : g_hidden
      assign window_candidate_ready[c] = 1'b0;
    end
    if (c >= ActiveSteerCandidates) begin : g_inactive_contract
`ifdef RAPT_SVA_ACTIVE
      wire sva_rst = reset || flush_pipe;
      wire lane_idle = !window_candidate_valid[c] && !endpoint_fire[c]
          && !dispatch_from_allocation[c];
`endif
      `RAPT_SVA(clock, sva_rst, ROB_BYPASS_LANE_IDLE, lane_idle)
    end
  end

  for (genvar c = 0; c < ActiveSteerCandidates; c++) begin : g_active_candidate
    assign active_dispatch_index[c] = dispatch_index[c];
    assign active_meta[c] = steer_payload_t'(candidate_payload[c]);
    assign active_endpoint_fire[c] = endpoint_fire[c];
    if (!DirectDispatch) begin : g_meta_sva
`ifdef RAPT_SVA_ACTIVE
      wire sva_rst = reset || flush_pipe;
      wire meta_valid = window_candidate_valid[c];
      wire meta_match = active_meta[c].generation == rob_entry_generation[dispatch_index[c]]
          && active_meta[c].prs == rob_entry_prs[dispatch_index[c]]
          && active_meta[c].prd == rob_entry_prd[dispatch_index[c]]
          && active_meta[c].domain == rob_domain[dispatch_index[c]]
          && active_meta[c].spill == rob_dp_spill[dispatch_index[c]];
`endif
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_STEER_META_MATCH, meta_valid, meta_match)
    end
  end

  for (genvar s = 0; s < NumSlots; s++) begin : g_active_select
    wire [ActiveCandidateBits-1:0] raw_slot = ActiveCandidateBits'(selected_candidate[s]);
    assign selected_in_range[s] = int'(selected_candidate[s]) < ActiveSteerCandidates;
    assign selected_active[s] = selected_valid[s] && selected_in_range[s];
    assign active_slot[s] = int'(raw_slot) < ActiveSteerCandidates ? raw_slot : '0;
  end

  if (RegisteredDispatchPayload) begin : g_dispatch_payload
    // Only immutable uop fields are sampled here. Mutable operand values and
    // waiting tags still observe the accepted wake fabric until endpoint fire.
    // Unused operand outputs of the extra read ports and unused uop outputs of
    // ordinary read ports are eliminated; metadata LUTRAM copies are retimed,
    // not doubled.
    for (genvar r = 0; r < WindowResident; r++) begin : g_resident
      UopT uop_q;
      assign spill_read_index[NumSlots+r] = window_prefetch_payload[r][SpillBits-1:0];
      always_ff @(posedge clock) uop_q <= spill_read_uop[NumSlots+r];
`ifdef RAPT_ASSERT_EN
      UopT old_uop_q;
      always_ff @(posedge clock)
        if (window_prefetch_valid[r])
          old_uop_q <= spill_read_uop[NumSlots+r];
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_RESIDENT_PAYLOAD_EQUIVALENT,
                      window_candidate_valid[r], uop_q == old_uop_q)
`endif
      assign candidate_uop[r] = uop_q;
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_PREFETCH_HAS_SPILL, window_prefetch_valid[r],
                      spill_read_valid[NumSlots+r])
    end
    for (genvar s = 0; s < NumSlots; s++) begin : g_carry
      UopT uop_q;
      always_ff @(posedge clock) uop_q <= spill_allocate_uop[s];
`ifdef RAPT_ASSERT_EN
      UopT old_uop_q;
      always_ff @(posedge clock) if (deq_fire[s]) old_uop_q <= spill_allocate_uop[s];
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_CARRY_PAYLOAD_EQUIVALENT,
                      window_candidate_valid[WindowResident+s], uop_q == old_uop_q)
`endif
      assign candidate_uop[WindowResident+s] = uop_q;
    end
  end else begin : g_live_dispatch_payload
    for (genvar c = 0; c < ActiveSteerCandidates; c++) begin : g_candidate
      assign candidate_uop[c] = '0;
    end
  end

  for (genvar c = 0; c < SteerCandidates; c++) begin : g_candidate_domain
    if (c < ActiveSteerCandidates) begin : g_active
      always_comb begin
        candidate_domain[c] = rapt_pkg::execution_domain_t'(0);
        if (candidate_valid[c]) candidate_domain[c] = active_meta[c].domain;
      end
    end else begin : g_inactive
      assign candidate_domain[c] = rapt_pkg::execution_domain_t'(0);
    end
  end

  // Any-port tag match (zero tag never matches).
  function automatic logic wb_hit(input logic [PLEN-1:0] pr);
    wb_hit = 1'b0;
    for (int p = 0; p < NWB; p++) begin
      wb_hit |= (pr != '0) && wb_valid_v[p] && (wb_prd_v[p] == pr);
    end
  endfunction

  // First-match value in port order (reverse loop: slot 0 wins). Rename
  // permits one live producer per nonzero tag (ROU_WAKE_TAG_UNIQUE), but the
  // priority mux maps better than an AND-OR here (W4 RV64 OOC: +450 LUTs, -0.8 ns).
  function automatic logic [XLEN-1:0] wb_val(input logic [PLEN-1:0] pr,
                                             input logic [XLEN-1:0] dflt);
    localparam int PortBits = NWB > 1 ? $clog2(NWB) : 1;
    logic [PortBits-1:0] index;
    logic found;
    index = '0;
    found = 1'b0;
    for (int p = NWB - 1; p >= 0; p--) begin
      if ((pr != '0) && wb_valid_v[p] && (wb_prd_v[p] == pr)) begin
        index = PortBits'(p);
        found = 1'b1;
      end
    end
    return found ? wb_res_v[index] : dflt;
  endfunction

  for (genvar s = 0; s < NumSlots; s++) begin : g_spill_route
    always_comb begin
      spill_read_index[s] = '0;
      spill_release_valid[s] = 1'b0;
      spill_release_index[s] = '0;
      if (!DirectDispatch && selected_active[s]) begin
        spill_read_index[s] = active_meta[active_slot[s]].spill;
        if (active_endpoint_fire[active_slot[s]]) begin
          spill_release_valid[s] = 1'b1;
          spill_release_index[s] = active_meta[active_slot[s]].spill;
        end
      end
    end
  end

  SlotT dispatch_raw[NumSlots];
  for (genvar s = 0; s < NumSlots; s++) begin : g_dispatch
    always_comb begin
      dispatch_raw[s] = '0;
      if (DirectDispatch) begin
        if (selected_valid[s]) dispatch_raw[s] = allocation[s];
      end else if (selected_active[s]) begin
        dispatch_raw[s].uop = RegisteredDispatchPayload ? candidate_uop[active_slot[s]]
            : spill_read_uop[s];
        dispatch_raw[s].op1 = XLEN'(spill_read_op1[s]);
        dispatch_raw[s].op2 = XLEN'(spill_read_op2[s]);
        dispatch_raw[s].pr1 = spill_read_pr1[s];
        dispatch_raw[s].pr2 = spill_read_pr2[s];
        dispatch_raw[s].prd = active_meta[active_slot[s]].prd;
        dispatch_raw[s].prs = active_meta[active_slot[s]].prs;
        dispatch_raw[s].dest = active_dispatch_index[active_slot[s]];
        dispatch_raw[s].generation = active_meta[active_slot[s]].generation;
        for (int d = 0; d < NumDependencies; d++) begin
          dispatch_raw[s].dep_valid[d] = 1'b0;
          dispatch_raw[s].dep_tag[d] = '0;
          dispatch_raw[s].dep_generation[d] = '0;
        end
      end
      // Prediction target is consumed on RNU->UOQ acceptance and kept by
      // checkpoint ID. No execution queue needs an XLEN-wide copy.
      dispatch_raw[s].uop.execute.branch.predicted_taken = 1'b0;
    end
    // Late operand read. Each register source reads the PRF once, on its
    // dispatch lane. The PRF is written from the same accepted wake edge, so a
    // result published this cycle is merged combinationally; later results
    // are captured by the destination queue's resident snoop.
    assign exu_prf.pr1[s] = dispatch_raw[s].pr1;
    assign exu_prf.pr2[s] = dispatch_raw[s].pr2;
    wire [31:0] fp_inst = rapt_pkg::fp_instruction(
        dispatch_raw[s].uop.execute.memory.load,
        dispatch_raw[s].uop.execute.memory.store,
        dispatch_raw[s].uop.imm
    );
    assign fp_used[s] = rapt_pkg::fp_sources(
        dispatch_raw[s].uop.execute.fp.valid, dispatch_raw[s].uop.execute.fp.op, fp_inst
    );
    always_comb begin
      automatic logic [PLEN-1:0] pr1, pr2;
      pr1 = dispatch_raw[s].pr1;
      pr2 = dispatch_raw[s].pr2;
      dispatch[s] = dispatch_raw[s];
      if (TagOnlyDispatch) begin
        // Tag-only dispatch: execution units read PRF post-issue and derive
        // constant operands from the 2-bit/1-bit selector carried in op1/op2.
        dispatch[s].op1 = XLEN'(dispatch_raw[s].op1[1:0]);
        dispatch[s].op2 = XLEN'(dispatch_raw[s].op2[0]);
        // The FEU reads all three physical sources after issue. Only the IOQ
        // captures FLEN data at dispatch, for its rs2 store operand.
        dispatch[s].fp_value = {64'd0, fp_value[s][1], 64'd0};
        dispatch[s].fp_tag = fp_wait[s];
        dispatch[s].stable_op1 = '0;
        dispatch[s].stable_op1_valid = 1'b0;
        if (pr1 != '0 && (wb_hit(pr1) || exu_prf.pv1_valid[s])) dispatch[s].pr1 = '0;
        if (pr2 != '0 && (wb_hit(pr2) || exu_prf.pv2_valid[s])) dispatch[s].pr2 = '0;
      end else begin
        if (DerivedConstants) begin
          dispatch[s].op1 = rapt_pkg::derive_op1(
              dispatch_raw[s].op1,
              dispatch_raw[s].uop.pc,
              dispatch_raw[s].uop.imm,
              dispatch_raw[s].uop.imm[16:12]
          );
          dispatch[s].op2 = rapt_pkg::derive_op2(dispatch_raw[s].op2, dispatch_raw[s].uop.imm);
        end
        dispatch[s].fp_value = fp_value[s];
        dispatch[s].fp_tag = fp_wait[s];
        dispatch[s].stable_op1 = pr1 == '0 ? dispatch[s].op1 : exu_prf.pv1[s];
        dispatch[s].stable_op1_valid = pr1 == '0 || exu_prf.pv1_valid[s];
        if (pr1 != '0) begin
          dispatch[s].op1 = wb_val(pr1, exu_prf.pv1[s]);
          if (wb_hit(pr1) || exu_prf.pv1_valid[s]) dispatch[s].pr1 = '0;
        end
        if (pr2 != '0) begin
          dispatch[s].op2 = wb_val(pr2, exu_prf.pv2[s]);
          if (wb_hit(pr2) || exu_prf.pv2_valid[s]) dispatch[s].pr2 = '0;
        end
      end
    end
    if (!DirectDispatch) begin : g_window_select_sva
`ifdef RAPT_SVA_ACTIVE
      localparam int ScanBits = rapt_pkg::index_bits(ScanEntries);
      wire sva_rst = reset || flush_pipe;
      wire valid_select = selected_in_range[s]
          && !dispatch_from_allocation[ScanBits'(selected_candidate[s])];
      wire prefetch_check = RegisteredDispatchPayload && selected_valid[s];
      wire prefetch_ok = valid_select && candidate_uop[active_slot[s]] == spill_read_uop[s];
`endif
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_SELECT_ACTIVE, selected_valid[s], valid_select)
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_PREFETCH_PAYLOAD_IDENTITY, prefetch_check, prefetch_ok)
      `RAPT_SVA_IMPLY(clock, sva_rst, ROB_RESIDENT_HAS_SPILL, selected_active[s],
                      spill_read_valid[s])
    end
  end

  for (genvar a = 0; a < NWB; a++) begin : g_wake_tag_unique
    for (genvar b = a + 1; b < NWB; b++) begin : g_pair
      `RAPT_SVA(
          clock, reset, ROU_WAKE_TAG_UNIQUE,
          !(wb_valid_v[a] && wb_valid_v[b] && wb_prd_v[a] != '0 && wb_prd_v[a] == wb_prd_v[b]))
    end
  end

  for (genvar s = 0; s < ScanEntries; s++) begin : g_endpoint_unique_contract
    for (genvar t = s + 1; t < ScanEntries; t++) begin : g_unique
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, ROB_ENDPOINT_ACCEPTS_UNIQUE,
                      endpoint_fire[s] && endpoint_fire[t], dispatch_index[s] != dispatch_index[t])
    end
  end
endmodule
