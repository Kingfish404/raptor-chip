`include "rapt.svh"
`include "rapt_if.svh"

// Backend completion ownership guard, staging registers, and domain wake routing.
module rapt_backend_completion #(
    parameter bit LocalIntegerWake = 1'b0,
    parameter bit LocalMemoryWake = 1'b0,
    parameter bit LocalFpWake = 1'b0,
    parameter logic [rapt_pkg::CompletionPorts-1:0] RegisteredOperandWakePorts = '0,
    parameter bit FullSystemCompletion = 1'b0
) (
    input logic clock,
    input logic reset,
    input logic flush_pipe,
    input logic recovery_fast_rewind,
    input rapt_pkg::rob_index_t recovery_owner,
    input rapt_pkg::rob_index_t recovery_head,
    rob_completion_owner_if.guard completion_owner,
    input rapt_pkg::completion_t wb_integer_raw[rapt_pkg::CoreConfig.integer_issue_ports],
    input rapt_pkg::completion_t wb_fpu,
    input rapt_pkg::completion_t wb_branch,
    input rapt_pkg::completion_t exu_ioq_bcast,
    input rapt_pkg::completion_t exu_wb_mul,
    output logic completion_guard_accepted[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t completion_accepted[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t operand_wake[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t branch_wake[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t memory_wake,
    output rapt_pkg::completion_t local_integer_wake[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t local_fp_wake[rapt_pkg::CompletionPorts],
    output rapt_pkg::completion_t feu_local_wake[rapt_pkg::CompletionPorts]
);
  localparam int IntegerIssuePorts = rapt_pkg::CoreConfig.integer_issue_ports;
  localparam int BranchPort = rapt_pkg::completion_branch_port(rapt_pkg::CoreConfig);
  localparam int MemoryPort = rapt_pkg::completion_memory_port(rapt_pkg::CoreConfig);
  localparam int MulPort = rapt_pkg::completion_mul_port(rapt_pkg::CoreConfig);
  localparam int FpuPort = rapt_pkg::completion_fpu_port(rapt_pkg::CoreConfig);
  localparam int IntegerSystemPort = rapt_pkg::CoreConfig.integer_system_port;

  if (!(IntegerIssuePorts > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_core configuration");
  end
  if (!(IntegerSystemPort < IntegerIssuePorts)) begin : g_invalid_config_1
    $error("Invalid rapt_core configuration");
  end
  if (!(rapt_pkg::CompletionPorts == IntegerIssuePorts + rapt_pkg::CompletionFixedPorts))
  begin : g_invalid_config_2
    $error("Invalid rapt_core configuration");
  end

  // Guards are independent per producer; candidate order carries no priority.
  // Validate each physical producer before publishing data or ROB control.
  rapt_pkg::completion_t completion_candidate[rapt_pkg::CompletionPorts];
  /* verilator lint_off UNUSEDSIGNAL */
  logic completion_candidate_identity_match[rapt_pkg::CompletionPorts];
  logic completion_candidate_payload_match[rapt_pkg::CompletionPorts];
  /* verilator lint_on UNUSEDSIGNAL */
  logic guard_accepted_int[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t completion_accepted_int[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t completion_int[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t memory_wake_int;

  for (genvar p = 0; p < IntegerIssuePorts; p++) begin : g_integer_candidate
    assign completion_candidate[p] = wb_integer_raw[p];
  end
  assign completion_candidate[FpuPort] = wb_fpu;
  assign completion_candidate[BranchPort] = wb_branch;
  assign completion_candidate[MemoryPort] = exu_ioq_bcast;
  assign completion_candidate[MulPort] = exu_wb_mul;

  // Each producer has an independent expression so a branch-queue wake
  // cannot acquire a dependency on the branch packet it is producing.
  function automatic rapt_pkg::completion_t accepted_completion(input rapt_pkg::completion_t packet,
                                                                input logic accepted);
    rapt_pkg::completion_t result;
    result = packet;
    result.valid = packet.valid && accepted;
    // The producer carries ROB identity through execution. Bind its immutable
    // FP destination once, before the registered and local wake paths diverge.
    result.fp_prd = packet.fp_wen ? completion_owner.fp_prd[packet.dest] : '0;
    return result;
  endfunction

  for (
      genvar integer_port = 0; integer_port < IntegerIssuePorts; integer_port++
  ) begin : g_integer_accept
    assign completion_accepted_int[integer_port] = accepted_completion(
        wb_integer_raw[integer_port], guard_accepted_int[integer_port]
    );
  end
  assign completion_accepted_int[BranchPort] = accepted_completion(
      wb_branch, guard_accepted_int[BranchPort]
  );
  assign completion_accepted_int[MemoryPort] = accepted_completion(
      exu_ioq_bcast, guard_accepted_int[MemoryPort]
  );
  assign completion_accepted_int[MulPort] = accepted_completion(
      exu_wb_mul, guard_accepted_int[MulPort]
  );
  assign completion_accepted_int[FpuPort] = accepted_completion(
      wb_fpu, guard_accepted_int[FpuPort]
  );

  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion_out
    assign completion_guard_accepted[p] = guard_accepted_int[p];
    assign completion_accepted[p]       = completion_accepted_int[p];
    assign completion[p]                = completion_int[p];
  end

  // Keep the memory-only wake writer independent of the other CDB slots.
  // Match the main operand bus even at the dedicated IEU wake inputs.
  if (RegisteredOperandWakePorts[MemoryPort]) begin : g_registered_memory_wake
    assign memory_wake_int = completion_int[MemoryPort];
  end else begin : g_live_memory_wake
    always_comb begin
      memory_wake_int = exu_ioq_bcast;
      memory_wake_int.valid = exu_ioq_bcast.valid && guard_accepted_int[MemoryPort];
    end
  end
  assign memory_wake = memory_wake_int;

  // Dedicated external wake view: no branch producer is on this input.
  for (genvar p = 0; p < IntegerIssuePorts; p++) begin : g_branch_wake
    if (RegisteredOperandWakePorts[p]) begin : g_registered
      assign branch_wake[p] = completion_int[p];
    end else begin : g_live
      always_comb begin
        branch_wake[p] = wb_integer_raw[p];
        branch_wake[p].valid = wb_integer_raw[p].valid && guard_accepted_int[p];
      end
    end
  end
  assign branch_wake[BranchPort] = '0;
  assign branch_wake[MemoryPort] = memory_wake_int;
  assign branch_wake[MulPort] = '0;
  assign branch_wake[FpuPort] = RegisteredOperandWakePorts[FpuPort]
      ? completion_int[FpuPort] : completion_accepted_int[FpuPort];

  // Register every accepted completion before ROB recovery and retirement.
  // Selected operand ports reuse this boundary; other producer ports retain
  // their accepted same-cycle wake latency.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion_stage
    wire stage_flush = flush_pipe || (recovery_fast_rewind && completion_accepted_int[p].valid &&
    `RAPT_ROB_YOUNGER(completion_accepted_int[p].dest, recovery_owner, recovery_head)
    );
    if (p == BranchPort) begin : g_branch
      rapt_pkg::branch_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_branch_completion(completion_accepted_int[p]);
      assign completion_int[p] = rapt_pkg::expand_branch_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::branch_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == MemoryPort) begin : g_lsu
      rapt_pkg::lsu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_lsu_completion(completion_accepted_int[p]);
      assign completion_int[p] = rapt_pkg::expand_lsu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::lsu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == MulPort) begin : g_mdu
      rapt_pkg::mdu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_mdu_completion(completion_accepted_int[p]);
      assign completion_int[p] = rapt_pkg::expand_mdu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::mdu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == FpuPort) begin : g_fpu
      rapt_pkg::fpu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_fpu_completion(completion_accepted_int[p]);
      assign completion_int[p] = rapt_pkg::expand_fpu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::fpu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end else if (p == IntegerSystemPort) begin : g_system
      if (FullSystemCompletion) begin : g_full
        rapt_completion_stage #(
            .CompletionT(rapt_pkg::completion_t)
        ) stage (
            .clock(clock),
            .reset(reset),
            .flush(stage_flush),
            .accepted(completion_accepted_int[p]),
            .completion(completion_int[p])
        );
      end else begin : g_packed
        rapt_pkg::system_completion_t accepted, registered;
        assign accepted = rapt_pkg::pack_system_completion(completion_accepted_int[p]);
        assign completion_int[p] = rapt_pkg::expand_system_completion(registered);
        rapt_completion_stage #(
            .CompletionT(rapt_pkg::system_completion_t)
        ) stage (
            .clock(clock),
            .reset(reset),
            .flush(stage_flush),
            .accepted(accepted),
            .completion(registered)
        );
      end
    end else begin : g_alu
      rapt_pkg::alu_completion_t accepted, registered;
      assign accepted = rapt_pkg::pack_alu_completion(completion_accepted_int[p]);
      assign completion_int[p] = rapt_pkg::expand_alu_completion(registered);
      rapt_completion_stage #(
          .CompletionT(rapt_pkg::alu_completion_t)
      ) stage (
          .clock(clock),
          .reset(reset),
          .flush(stage_flush),
          .accepted(accepted),
          .completion(registered)
      );
    end
  end

  // The global wake edge is shared by operand storage and queue allocations.
  // Optional local capture only wakes residents; the registered copy covers
  // owner transfer when an allocation coincides with an early local result.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_operand_wake
    assign operand_wake[p] = RegisteredOperandWakePorts[p]
        ? completion_int[p] : completion_accepted_int[p];
  end

  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion_guard
    /* verilator lint_off UNUSEDSIGNAL */
    logic accepted, guard_accept;
    /* verilator lint_on UNUSEDSIGNAL */
    // The IOQ only loses owners to a precise flush, which also kills its
    // completion. Each owner completes once. The memory port therefore keeps
    // the ROB owner lookup off the load-to-wake path and checks the same
    // identity contract in verification.
    if (p == MemoryPort) begin : g_trusted
      assign accepted = completion_candidate[p].valid;
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, MEMORY_COMPLETION_OWNER_LIVE,
                      completion_candidate[p].valid, guard_accept)
    end else begin : g_guarded
      assign accepted = guard_accept;
    end
    assign guard_accepted_int[p] = accepted;
    rapt_completion_guard #(
        .Entries(rapt_pkg::CoreConfig.rob_entries),
        .IndexBits(rapt_pkg::ROBIndexBits),
        .GenerationBits(rapt_pkg::CoreConfig.rob_generation_bits),
        .PhysBits(rapt_pkg::PLENPkg),
        .ArchBits(rapt_pkg::RLENPkg),
        .EnforcePayload(1'b0)
    ) guard (
        .candidate_valid(completion_candidate[p].valid),
        .candidate_index(completion_candidate[p].dest),
        .candidate_generation(completion_candidate[p].generation),
        .candidate_prd(completion_candidate[p].prd),
        .candidate_rd(completion_candidate[p].rd),
        .live(completion_owner.live),
        .executing(completion_owner.executing),
        .owner_generation(completion_owner.generation),
        .owner_prd(completion_owner.prd),
        .owner_rd(completion_owner.rd),
        .accept(guard_accept),
        .identity_match(completion_candidate_identity_match[p]),
        .payload_match(completion_candidate_payload_match[p])
    );
    // prd/rd are immutable typed-packet payload, not a second allocation
    // identity. Keep their end-to-end check in verification without placing
    // two wide owner-table muxes on every production completion endpoint.
    `RAPT_SVA_IMPLY(clock, reset, COMPLETION_PAYLOAD_CONSISTENT,
                    completion_candidate[p].valid && completion_candidate_identity_match[p],
                    completion_candidate_payload_match[p])
  end

  // Only ALQ/BRQ resident data registers receive these local integer/load/
  // branch-link/MUL/FPU copies. ROU, PRF, MUL/DIV and memory consumers keep
  // the global edge. Local capture cannot feed same-cycle selection or
  // dispatch readiness, so a BRQ may capture its own registered link result.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_local_integer_wake
    localparam bit RegisteredCrossDomain = RegisteredOperandWakePorts[p]
        && (p == BranchPort || p == MulPort || p == FpuPort);
    localparam bit LocalPort = p < IntegerIssuePorts
        || (LocalMemoryWake && p == MemoryPort) || RegisteredCrossDomain;
    if (LocalIntegerWake && LocalPort) begin : g_live
      assign local_integer_wake[p] = completion_accepted_int[p];
    end else begin : g_none
      assign local_integer_wake[p] = '0;
    end
  end
  // Live FEU result for LSU resident FP store data.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_local_fp_wake
    if (LocalFpWake && RegisteredOperandWakePorts[p] && p == FpuPort) begin : g_live
      assign local_fp_wake[p] = completion_accepted_int[p];
    end else begin : g_none
      assign local_fp_wake[p] = '0;
    end
  end
  // FPQ residents capture live FP, load, and integer producer completions so
  // FLD/FLW -> FADD/FMA and Int -> FCVT/FMV avoid an extra broadcast cycle.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_feu_local_wake
    localparam bit FeLocalPort = p < IntegerIssuePorts || p == BranchPort
        || p == MulPort || p == FpuPort || (LocalMemoryWake && p == MemoryPort);
    if (LocalFpWake && RegisteredOperandWakePorts[p] && FeLocalPort) begin : g_live
      assign feu_local_wake[p] = completion_accepted_int[p];
    end else begin : g_none
      assign feu_local_wake[p] = '0;
    end
  end
endmodule
