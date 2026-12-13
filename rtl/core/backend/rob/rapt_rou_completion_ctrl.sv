`include "rapt.svh"
`include "rapt_if.svh"

// ROB owner projections, completion ownership validation (standalone guard vs
// trusted core fabric), and per-field writeback port priority resolution.
module rapt_rou_completion_ctrl #(
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter type WritebackFlagsT = logic,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int unsigned PLEN = rapt_pkg::index_bits(rapt_pkg::CoreConfig.phys_regs),
    parameter int unsigned RLEN = rapt_pkg::index_bits(rapt_pkg::CoreConfig.arch_regs),
    parameter logic [NumCompletions-1:0] ControlFlowPorts = '1,
    parameter bit ValidateCompletionInputs = 1'b0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input logic clock,
    input rapt_pkg::rob_entry_t rob_entry[ROB_SIZE],
    /* verilator lint_on UNUSEDSIGNAL */
    input CompletionT completion[NumCompletions],
    input logic completion_mispredict[NumCompletions],
    rob_completion_owner_if.owner completion_owner,
    output logic [ROB_SIZE-1:0] rob_trap,
    output logic [ROB_SIZE-1:0] rob_entry_busy,
    output logic [ROB_SIZE-1:0] rob_entry_executing,
    output logic [ROB_SIZE-1:0] rob_entry_wb,
    output logic [ROB_SIZE-1:0] rob_dispatch_pending,
    output logic [GenerationBits-1:0] rob_owner_generation[ROB_SIZE],
    output logic [PLEN-1:0] rob_owner_prd[ROB_SIZE],
    output logic [PLEN-1:0] rob_owner_prs[ROB_SIZE],
    output logic [RLEN-1:0] rob_owner_rd[ROB_SIZE],
    output logic completion_valid[NumCompletions],
    output WritebackFlagsT port_flags[NumCompletions],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic reset
    /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int RBits = rapt_pkg::index_bits(ROB_SIZE);

  for (genvar e = 0; e < ROB_SIZE; e++) begin : g_rob_owner_view
    assign rob_trap[e] = rob_entry[e].trap;
    assign rob_entry_busy[e] = rob_entry[e].state != rapt_pkg::ROB_CM;
    assign rob_entry_executing[e] = rob_entry[e].state == rapt_pkg::ROB_EX;
    assign rob_entry_wb[e] = rob_entry[e].state == rapt_pkg::ROB_WB;
    assign rob_dispatch_pending[e] = rob_entry[e].state == rapt_pkg::ROB_DP;
    assign rob_owner_generation[e] = rob_entry[e].generation;
    assign rob_owner_prd[e] = rob_entry[e].prd;
    assign rob_owner_prs[e] = rob_entry[e].prs;
    assign rob_owner_rd[e] = rob_entry[e].rd;
    assign completion_owner.generation[e] = rob_entry[e].generation;
    assign completion_owner.prd[e] = rob_entry[e].prd;
    assign completion_owner.rd[e] = rob_entry[e].rd;
  end
  assign completion_owner.live = rob_entry_busy;
  assign completion_owner.executing = rob_entry_executing;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [RBits-1:0] completion_index[NumCompletions];
  logic final_candidate_valid[NumCompletions];
  logic [GenerationBits-1:0] completion_generation[NumCompletions];
  logic [PLEN-1:0] completion_prd[NumCompletions];
  logic [RLEN-1:0] completion_rd[NumCompletions];
  logic completion_identity_match[NumCompletions];
  logic completion_payload_match[NumCompletions];
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar p = 0; p < NumCompletions; p++) begin : g_completion_guard_view
    assign final_candidate_valid[p] = completion[p].valid;
    assign completion_index[p] = completion[p].dest;
    assign completion_generation[p] = completion[p].generation;
    assign completion_prd[p] = completion[p].prd;
    assign completion_rd[p] = completion[p].rd;
  end

  if (ValidateCompletionInputs) begin : g_validate_completion_inputs
    for (genvar p = 0; p < NumCompletions; p++) begin : g_final_guard
      rapt_completion_guard #(
          .Entries(ROB_SIZE),
          .IndexBits(RBits),
          .GenerationBits(GenerationBits),
          .PhysBits(PLEN),
          .ArchBits(RLEN),
          .EnforcePayload(1'b1)
      ) guard (
          .candidate_valid(final_candidate_valid[p]),
          .candidate_index(completion_index[p]),
          .candidate_generation(completion_generation[p]),
          .candidate_prd(completion_prd[p]),
          .candidate_rd(completion_rd[p]),
          .live(rob_entry_busy),
          .executing(rob_entry_executing),
          .owner_generation(rob_owner_generation),
          .owner_prd(rob_owner_prd),
          .owner_rd(rob_owner_rd),
          .accept(completion_valid[p]),
          .identity_match(completion_identity_match[p]),
          .payload_match(completion_payload_match[p])
      );
    end
  end else begin : g_trusted_completion_inputs
    for (genvar p = 0; p < NumCompletions; p++) begin : g_accept
      assign completion_valid[p] = completion[p].valid;
      assign completion_identity_match[p] = completion[p].valid;
      assign completion_payload_match[p] = completion[p].valid;
      `RAPT_SVA_IMPLY(clock, reset, ROU_ACCEPTED_COMPLETION_INDEX, completion[p].valid,
                      int'(completion[p].dest) < ROB_SIZE)
      `RAPT_SVA_IMPLY(clock, reset, ROU_ACCEPTED_COMPLETION_OWNER,
                      completion[p].valid && int'(completion[p].dest) < ROB_SIZE,
                      rob_entry_busy[completion[p].dest]
          && rob_entry_executing[completion[p].dest]
          && rob_owner_generation[completion[p].dest] == completion[p].generation
          && rob_owner_prd[completion[p].dest] == completion[p].prd
          && rob_owner_rd[completion[p].dest] == completion[p].rd)
    end
  end

  // Resolve same-owner port priority once per completion field. For each
  // owner and field, at most one port then contributes a nonzero payload.
  rapt_pkg::completion_updates_t effects[NumCompletions];
  for (genvar p = 0; p < NumCompletions; p++) begin : g_writeback_flags
    always_comb begin
      effects[p] = completion_valid[p] ? completion[p].updates : '0;
      effects[p].control_flow &= ControlFlowPorts[p];
    end
    always_comb begin
      automatic rapt_pkg::completion_updates_t winner;
      automatic logic last;
      winner = effects[p];
      last = completion_valid[p];
      for (int q = p + 1; q < NumCompletions; q++) begin
        if (completion[q].dest == completion[p].dest) begin
          winner &= ~effects[q];
          last &= !completion_valid[q];
        end
      end
      port_flags[p].updates = winner;
      port_flags[p].mispredict = winner.control_flow && completion_mispredict[p];
      port_flags[p].btaken = winner.control_flow && completion[p].btaken;
      port_flags[p].wen = winner.memory && completion[p].wen && !completion[p].trap;
      port_flags[p].trap = winner.exception && completion[p].trap;
      port_flags[p].csr_wen = winner.system_state && completion[p].csr_wen;
      port_flags[p].fp_flags_valid = winner.system_state && completion[p].fp_flags_valid;
      port_flags[p].fp_flags = winner.system_state ? completion[p].fp_flags : '0;
      port_flags[p].skip = last && completion[p].difftest_skip;
    end
  end
endmodule
