`include "rapt.svh"

// Simulation-only PMU and control-flow event observability for rapt_rou.
module rapt_rou_pmu #(
    parameter type UopT = rapt_pkg::uop_t,
    parameter type RetireFlagsT = logic,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned CommitWidth = rapt_pkg::CoreConfig.commit_width,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned NumDomains = rapt_pkg::CoreConfig.execution_domains
) (
    input logic clock,
    input logic flush_pipe,
    input rapt_pkg::dispatch_stop_t dispatch_stop,
    input int unsigned dispatch_count,
    /* verilator lint_off UNUSEDSIGNAL */
    input UopT alloc_uop[NumSlots],
    input RetireFlagsT allocation_flags[NumSlots],
    /* verilator lint_on UNUSEDSIGNAL */
    input int unsigned steer_candidate_count,
    input int unsigned endpoint_count,
    input int unsigned steer_bypass_count,
    input logic steer_oldest_blocked,
    input logic candidate0_valid,
    input rapt_pkg::execution_domain_t candidate0_domain,
    input logic [ROB_SIZE-1:0] rob_dispatch_pending,
    input logic [ROB_SIZE-1:0] rob_entry_busy,
    input rapt_pkg::execution_domain_t rob_domain[ROB_SIZE],
    input logic rob_control_flow[ROB_SIZE],
    input logic [ROB_SIZE-1:0] rob_trap,
    input logic [RBits-1:0] h0,
    input rapt_pkg::rob_state_t h0_state,
    input logic h0_wen,
    input logic h0_drains_sq,
    input rapt_pkg::execution_domain_t h0_domain,
    input logic sq_ready,
    input logic sq_empty,
    input logic writeback_done,
    input logic deq_fire[NumSlots],
    input logic [RBits-1:0] rob_alloc[NumSlots],
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input logic completion_mispredict[NumCompletions],
    input logic commit_fire[CommitWidth],
    input logic [RBits-1:0] commit_index[CommitWidth],
    output rapt_pkg::dispatch_stop_t pmu_dispatch_reason,
    output logic [31:0] pmu_dispatch_count,
    output logic [31:0] pmu_dispatch_stop_domain,
    output logic [31:0] pmu_steer_candidates,
    output logic [31:0] pmu_steer_accepted,
    output logic [31:0] pmu_steer_bypass,
    output logic [31:0] pmu_steer_pending,
    output logic [31:0] pmu_steer_blocked_domain,
    output logic [31:0] pmu_steer_pending_domain[NumDomains],
    output logic pmu_steer_oldest_blocked,
    output logic [4:0] pmu_cf_events[ROB_SIZE],
    output logic pmu_cf_head_busy,
    output logic pmu_cf_head_waiting,
    output logic [31:0] pmu_cf_head_domain,
    output logic pmu_head_busy,
    output logic [1:0] pmu_head_state,
    output logic [31:0] pmu_head_domain,
    output logic pmu_head_store_wait,
    output logic pmu_head_drain_wait,
    input logic reset
);
  logic [31:0] steer_pending_domain[NumDomains];

  always_comb begin
    for (int d = 0; d < NumDomains; d++) begin
      steer_pending_domain[d] = '0;
      for (int e = 0; e < ROB_SIZE; e++)
      steer_pending_domain[d] += 32'(rob_dispatch_pending[e] && int'(rob_domain[e]) == d);
    end
  end

  always_ff @(posedge clock) begin
    pmu_dispatch_reason <= dispatch_stop;
    pmu_dispatch_count <= dispatch_count;
    pmu_dispatch_stop_domain <= 0;
    for (int s = 0; s < NumSlots; s++)
    if (dispatch_stop == rapt_pkg::dispatch_stop_t'(rapt_pkg::DispatchStopEndpoint)
          && dispatch_count == s)
      pmu_dispatch_stop_domain <= 32'(alloc_uop[s].schedule.domain);
    pmu_steer_candidates <= 32'(steer_candidate_count);
    pmu_steer_accepted <= 32'(endpoint_count);
    pmu_steer_bypass <= 32'(steer_bypass_count);
    pmu_steer_pending <= 32'($countones(rob_dispatch_pending));
    for (int d = 0; d < NumDomains; d++) pmu_steer_pending_domain[d] <= steer_pending_domain[d];
    pmu_steer_oldest_blocked <= steer_oldest_blocked;
    pmu_steer_blocked_domain <= candidate0_valid ? 32'(candidate0_domain) : '0;
  end

  // Combinational per-entry event decoder keeps the sequential PMU block
  // free of blocking assignment statements.
  function automatic logic [4:0] cf_events(input int unsigned e);
    logic [4:0] events;
    events = '0;
    if (!reset) begin
      if (!flush_pipe) begin
        for (int s = 0; s < NumSlots; s++)
        if (deq_fire[s] && int'(rob_alloc[s]) == e && allocation_flags[s].control_flow)
          events |= 5'(rapt_pkg::CfAllocate);
        for (int p = 0; p < NumCompletions; p++)
        if (completion_valid[p] && int'(completion[p].dest) == e
              && completion[p].updates.control_flow && rob_control_flow[e]) begin
          events |= 5'(rapt_pkg::CfResolve);
          if (completion_mispredict[p] && !completion[p].trap) events |= 5'(rapt_pkg::CfMispredict);
        end
      end
      for (int c = 0; c < CommitWidth; c++)
      if (commit_fire[c] && int'(commit_index[c]) == e && rob_control_flow[e]) begin
        events |= 5'(rapt_pkg::CfRetire);
        if (rob_trap[e]) events |= 5'(rapt_pkg::CfTrap);
      end
    end
    return events;
  endfunction

  always_ff @(posedge clock) begin
    pmu_cf_head_busy <= !reset && rob_entry_busy[h0];
    pmu_cf_head_waiting <= !reset && rob_entry_busy[h0] && h0_state != rapt_pkg::ROB_WB;
    pmu_cf_head_domain <= reset ? '0 : 32'(h0_domain);
    pmu_head_busy <= !reset && rob_entry_busy[h0];
    pmu_head_state <= reset ? rapt_pkg::ROB_CM : h0_state;
    pmu_head_domain <= reset ? '0 : 32'(h0_domain);
    pmu_head_store_wait <= !reset && rob_entry_busy[h0]
        && h0_state == rapt_pkg::ROB_WB && h0_wen && !sq_ready;
    pmu_head_drain_wait <= !reset && rob_entry_busy[h0]
        && h0_state == rapt_pkg::ROB_WB && h0_drains_sq && (!sq_empty || !writeback_done);
    for (int e = 0; e < ROB_SIZE; e++) pmu_cf_events[e] <= cf_events(e);
  end
endmodule
