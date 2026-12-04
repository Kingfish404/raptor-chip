`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

module tb_rou_dual_commit #(
    parameter bit CheckOperandIndependence = 0
);
  localparam int ScanEntries   = rapt_pkg::SteerScanEntries;
  localparam int CandidateBits = rapt_pkg::index_bits(ScanEntries);

  import rapt_pkg::*;

  localparam int XLEN = `RAPT_XLEN;
  localparam int RobW = $clog2(`RAPT_ROB_SIZE);
  localparam int PLEN = `RAPT_PHY_LEN;
  localparam int RLEN = `RAPT_REG_LEN;

  logic clock = 1'b0;
  logic reset = 1'b1;

  logic clint_timer_trap;
  logic clint_sw_trap;
  logic clint_ext_trap;
  logic s_int_pending;
  logic [XLEN-1:0] s_int_cause;

  logic dm_haltreq;
  logic halted;
  logic [`RAPT_PC_BITS_OF(XLEN)-1:0] halt_pc;
  logic commit_fire;
  logic pmu_rob_full;

  rnu_rou_if rnu_rou ();
  rapt_recovery_if recovery ();
  checkpoint_release_if checkpoint_release ();
  exu_prf_if exu_prf ();
  // Checks below use per-slot views: dispatch_valid[s]/dispatch[s] describe
  // the uop selected into slot s, and dispatch_ready[s] is its endpoint.
  rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
  logic dispatch_valid[rapt_pkg::DispatchWidth];
  logic dispatch_ready[rapt_pkg::DispatchWidth];
  rapt_pkg::execution_domain_t candidate_domain[ScanEntries];
  logic candidate_valid[ScanEntries];
  logic candidate_ready[ScanEntries];
  logic selected_valid[rapt_pkg::DispatchWidth];
  logic [CandidateBits-1:0] selected_candidate[rapt_pkg::DispatchWidth];
  // Oldest-first selector: slot s takes the s-th valid candidate lane.
  always_comb begin
    int slot;
    slot = 0;
    for (int s = 0; s < rapt_pkg::DispatchWidth; s++) begin
      selected_valid[s] = 1'b0;
      selected_candidate[s] = '0;
    end
    for (int c = 0; c < ScanEntries; c++) begin
      candidate_ready[c] = 1'b0;
      if (candidate_valid[c] && slot < rapt_pkg::DispatchWidth) begin
        selected_valid[slot] = 1'b1;
        selected_candidate[slot] = CandidateBits'(c);
        candidate_ready[c] = dispatch_ready[slot];
        slot++;
      end
    end
  end
  for (genvar s = 0; s < rapt_pkg::DispatchWidth; s++) begin : g_slot_view
    assign dispatch_valid[s] = selected_valid[s];
  end
  function automatic logic slot_fire(input int s);
    return selected_valid[s] && dut_rou.endpoint_fire[selected_candidate[s]];
  endfunction
  rapt_pkg::completion_t exu_rou;
  rapt_pkg::completion_t exu_rou_b;
  rapt_pkg::completion_t exu_rou_c;
  rapt_pkg::completion_t exu_ioq_bcast;
  rapt_pkg::completion_t exu_wb_mul;
  rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t completion_stimulus[rapt_pkg::CompletionPorts];
  rob_completion_owner_if completion_owner ();
  logic force_stale_generation;
  assign completion_stimulus[0] = exu_rou;
  assign completion_stimulus[1] = exu_rou_b;
  assign completion_stimulus[2] = exu_rou_c;
  assign completion_stimulus[3] = exu_ioq_bcast;
  assign completion_stimulus[4] = exu_wb_mul;
  // One-way construction: never read a packed record to drive another field
  // of that same record. Identity enrichment is fixture convenience, not a
  // model of an execution unit retaining its own allocation token.
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion_input
    if (p >= 5) assign completion_stimulus[p] = '0;
    always_comb begin
      completion[p] = completion_stimulus[p];
      completion[p].generation = completion_owner.generation[completion_stimulus[p].dest]
          - rapt_pkg::rob_generation_t'(p == 0 && force_stale_generation);
      completion[p].prd = completion_owner.prd[completion_stimulus[p].dest];
      completion[p].rd = completion_owner.rd[completion_stimulus[p].dest];
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
      if (p == 4) begin
        completion[p] = fp_irq_wb;
        completion[p].valid = fp_irq_wb.valid && fp_irq_accept;
      end
`endif
    end
  end

  csr_bcast_if csr_bcast ();
  rou_cmu_if rou_cmu ();
  rou_csr_if rou_csr ();
  rou_lsu_if rou_lsu ();
  logic tb_sq_ready, tb_sq_empty;
  logic tb_writeback_idle = 1'b1;
  wire  tb_writeback_done;
`ifdef RAPT_TEST_REGISTERED_DRAIN
  logic memory_idle = 1, raw_writeback_idle = 1;
  wire drain_active, drain_done;
  rapt_memory_drain drain_controller (
      .clock,
      .reset,
      .request_i(tb_writeback_drain),
      .stores_empty_i(rou_lsu.sq_empty),
      .memory_idle_i(memory_idle),
      .writeback_idle_i(raw_writeback_idle),
      .drain_o(drain_active),
      .done_o(drain_done)
  );
  assign tb_writeback_done = drain_done;
`else
  assign tb_writeback_done = tb_writeback_idle;
`endif

  logic tb_writeback_drain;
  logic tb_writeback_clean, tb_writeback_cbo, tb_writeback_cbo_invalidate;
  logic [XLEN-1:6] tb_writeback_block;
`ifndef RAPT_TEST_ATOMIC_REPLAY
  assign rou_lsu.sq_ready = tb_sq_ready;
  assign rou_lsu.sq_empty = tb_sq_empty;
`endif
  cmu_bcast_if cmu_bcast ();

  // JOB N: connect the actual late FP read/provenance bridge in composed tests.
  uop_t n1_read_uop;
  logic [2:0][RobW:0] n1_read_tag, n1_ready_tag;
  logic [2:0][63:0] n1_read_value;
  logic [2:0][CoreConfig.rob_generation_bits-1:0] n1_read_generation;
  logic [2:0][RobW:0] n1_dispatch_tag[DispatchWidth];
  logic [2:0][CoreConfig.rob_generation_bits-1:0] n1_dispatch_generation[DispatchWidth];
  logic n1_commit_valid[CommitWidth];
  logic [63:0] n1_commit_value[CommitWidth];
  logic [RobW-1:0] n1_commit_owner[CommitWidth];
  logic [CoreConfig.rob_generation_bits-1:0] n1_commit_generation[CommitWidth];
`ifndef RAPT_TEST_FP_IRQ_COMPOSE
  assign n1_read_uop = '0;
  assign n1_read_tag = '0;
`endif
  logic [XLEN-1:0] n1_gpr[CoreConfig.phys_regs];
`ifdef RAPT_TEST_FP_OOO
  for (genvar s = 0; s < DispatchWidth; s++) begin : g_n1_gpr_read
    assign exu_prf.pv1[s] = n1_gpr[exu_prf.pr1[s]];
    assign exu_prf.pv2[s] = n1_gpr[exu_prf.pr2[s]];
  end
`endif
  always @(posedge clock) begin
    for (int p = 0; p < CompletionPorts; p++) begin
      if (completion[p].valid && !completion[p].fp_wen && completion[p].rd != 0)
        n1_gpr[completion[p].prd] = completion[p].result;
    end
    if (reset) foreach (n1_gpr[p]) n1_gpr[p] = '0;
  end
  // end JOB N
  rapt_debug_if debug ();

  rapt_rou #(
`ifdef RAPT_TEST_COMPACT_FP
      .CompactFpOperands(1'b1),
`endif
`ifdef RAPT_TEST_REGISTERED_PAYLOAD
      .RegisteredDispatchPayload(1'b1),
`endif
      .ValidateCompletionInputs(1'b1)
`ifdef RAPT_TEST_REGISTERED_DRAIN,
      .RegisteredDrainCompletion(1'b1),
      .SeparateOperandWake(1'b1)
`endif
  ) dut_rou (
      // JOB N
      .fp_queue_read_uop(n1_read_uop),
      .fp_queue_read_tag(n1_read_tag),
      .operand_read_value(n1_read_value),
      .fp_queue_ready_tag(n1_ready_tag),
      .fp_queue_read_generation(n1_read_generation),
      .fp_queue_dispatch_tag(n1_dispatch_tag),
      .fp_queue_dispatch_generation(n1_dispatch_generation),
      .fp_retire_valid(n1_commit_valid),
      .fp_retire_value(n1_commit_value),
      .fp_retire_owner(n1_commit_owner),
      .fp_retire_generation(n1_commit_generation),
      .early_branch('0),
      .checkpoint_restore_hit_i(1'b0),
      .lsu_younger_busy_i(1'b0),
      // end JOB N
      .writeback_done(tb_writeback_done),
      .writeback_drain(tb_writeback_drain),
      .writeback_clean(tb_writeback_clean),
      .writeback_cbo(tb_writeback_cbo),
      .writeback_cbo_invalidate(tb_writeback_cbo_invalidate),
      .writeback_block(tb_writeback_block),
      .completion(completion),
      .operand_wake(completion),
      .completion_owner(completion_owner),
      .clock(clock),
      .rnu_rou(rnu_rou),
      .recovery(recovery),
      .checkpoint_release(checkpoint_release),
      .exu_prf(exu_prf),
      .dispatch(dispatch),
      .candidate_domain(candidate_domain),
      .candidate_valid(candidate_valid),
      .candidate_ready(candidate_ready),
      .selected_valid(selected_valid),
      .selected_candidate(selected_candidate),

      .csr_bcast(csr_bcast),
      .clint_timer_trap(clint_timer_trap),
      .clint_sw_trap(clint_sw_trap),
      .clint_ext_trap(clint_ext_trap),
      .s_int_pending(s_int_pending),
      .s_int_cause(s_int_cause),
      .rou_cmu(rou_cmu),
      .rou_csr(rou_csr),
      .rou_lsu(rou_lsu),
      .dm_haltreq_i(dm_haltreq),
      .debug(debug),
      .halted_o(halted),
      .halt_pc_o(halt_pc),
      .commit_fire_o(commit_fire),
      .pmu_rob_full(pmu_rob_full),
`ifdef RAPT_H_EXTENSION
      .ifetch_gpf_gpa_i('0),
      .ifetch_gpf_ptw_i(1'b0),
`endif
      .reset(reset)
  );

  `include "tb_rou_operand_pair.svh"

rapt_cmu dut_cmu (
      .clock(clock),
      .rou_cmu(rou_cmu),
      .cmu_bcast(cmu_bcast),
      .reset(reset)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"
  `include "tb_rou_recovery_events.svh"

  assign exu_rou.updates = '{
          control_flow: 1'b1,
          system_state: 1'b1,
          exception: 1'b1,
          default: '0
      };
  assign exu_rou_b.updates = '{control_flow: 1'b1, default: '0};
  assign exu_rou_c.updates = '{control_flow: 1'b1, default: '0};
  assign exu_ioq_bcast.updates = '{memory: 1'b1, exception: 1'b1, default: '0};
  // Job R: the MUL endpoint cannot resolve control flow.
  assign exu_wb_mul.updates = '0;
  // end Job R
`ifdef RAPT_TEST_ATOMIC_REPLAY
  `include "tb_rou_atomic_replay.svh"
`endif
  task automatic clear_writebacks;
    begin
      exu_rou.valid = 1'b0;
      exu_rou_b.valid = 1'b0;
      exu_rou_c.valid = 1'b0;
      exu_ioq_bcast.valid = 1'b0;
      exu_wb_mul.valid = 1'b0;
    end
  endtask

  task automatic init_inputs;
    begin
      clint_timer_trap = 1'b0;
      clint_sw_trap = 1'b0;
      clint_ext_trap = 1'b0;
      s_int_pending = 1'b0;
      s_int_cause = '0;
      dm_haltreq = 1'b0;
      debug.enable = 0;
      debug.step = 0;
      debug.stepie = 0;
      debug.ebreak = '0;
      debug.resume_valid = 0;
      debug.resume_pc = '0;
      force_stale_generation = 1'b0;

      for (int s = 0; s < rapt_pkg::RenameWidth; s++) begin
        rnu_rou.slot[s].uop = '0;
        rnu_rou.slot[s].pnpc = rnu_rou.slot[s].uop.pc + XLEN'(rnu_rou.slot[s].uop.c ? 2 : 4);
        rnu_rou.slot[s].pr1 = '0;
        rnu_rou.slot[s].pr2 = '0;
        rnu_rou.slot[s].prd = '0;
        rnu_rou.slot[s].prs = '0;
        rnu_rou.slot[s].op1 = '0;
        rnu_rou.slot[s].op2 = '0;
        rnu_rou.valid[s] = 1'b0;
        rnu_rou.checkpoint_valid[s] = 1'b0;
        rnu_rou.checkpoint[s] = '0;
        // JOB N: composed FP tests use the independent RF read provider.
`ifndef RAPT_TEST_FP_OOO
        exu_prf.pv1[s] = '0;
        exu_prf.pv2[s] = '0;
`endif
        // end JOB N
        exu_prf.pv1_valid[s] = 1'b1;
        exu_prf.pv2_valid[s] = 1'b1;
      end
      for (int s = 0; s < rapt_pkg::DispatchWidth; s++) dispatch_ready[s] = 1'b1;

      exu_rou.pc = '0;
      exu_rou.npc = '0;
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      exu_rou.dest = '0;
      exu_rou.result = '0;
      exu_rou.csr_wen = 1'b0;
      exu_rou.csr_wdata = '0;
      exu_rou.trap = 1'b0;
      exu_rou.tval = '0;
      exu_rou.cause = '0;
      exu_rou.difftest_skip = 1'b0;

      exu_rou_b.pc = '0;
      exu_rou_b.npc = '0;
      exu_rou_b.btaken = 1'b0;
      exu_rou_b.mispredict = 1'b0;
      exu_rou_b.trap = 1'b0;
      exu_rou_b.dest = '0;
      exu_rou_b.result = '0;
      exu_rou_b.difftest_skip = 1'b0;

      exu_rou_c.pc = '0;
      exu_rou_c.npc = '0;
      exu_rou_c.btaken = 1'b0;
      exu_rou_c.mispredict = 1'b0;
      exu_rou_c.dest = '0;
      exu_rou_c.difftest_skip = 1'b0;

      exu_ioq_bcast.pc = '0;
      exu_ioq_bcast.npc = '0;
      exu_ioq_bcast.result = '0;
      exu_ioq_bcast.dest = '0;
      exu_ioq_bcast.wen = 1'b0;
      exu_ioq_bcast.alu = '0;
      exu_ioq_bcast.sq_waddr = '0;
      exu_ioq_bcast.sq_wdata = '0;
      exu_ioq_bcast.sq_wdata64 = '0;
      exu_ioq_bcast.sq_fp64 = 1'b0;
      exu_ioq_bcast.trap = 1'b0;
      exu_ioq_bcast.tval = '0;
      exu_ioq_bcast.cause = '0;
      exu_ioq_bcast.difftest_skip = 1'b0;

      clear_writebacks();

      init_csr_bcast_defaults(`RAPT_PRIV_M, 32'h2000_0000, 1'b1);

      tb_sq_ready = 1'b1;
      tb_sq_empty = 1'b1;
    end
  endtask

  task automatic expect_stale_generation_is_rejected;
    begin
      reset_dut();

      // Allocate generation 0, resolve a branch and let its precise recovery
      // flush reset the ROB pointers without resetting the generation counter.
      dispatch_one(make_branch_uop(32'h8007_0000, 32'h0000_0863), '0, '0, RobW'(0));
      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h8007_0100;
      exu_rou.btaken = 1'b1;
      exu_rou.mispredict = 1'b1;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      #1;
      check(rou_cmu.flush_pipe, "generation seed branch did not flush");
      tick(2);

      dispatch_one(make_alu_uop(32'h8007_0100, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
      check(dut_rou.rob_entry[0].generation == rapt_pkg::rob_generation_t'(1),
            "ROB generation did not survive flush and advance on reuse");

      // Same slot and immutable payload, but the previous generation: the
      // local ROB guard must leave the current owner executing.
      force_stale_generation = 1'b1;
      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h8007_0104;
      exu_rou.valid = 1'b1;
      #1;
      check(!dut_rou.completion_valid[0], "stale generation passed the ROB guard");
      tick(1);
      clear_writebacks();
      force_stale_generation = 1'b0;
      #1;
      check(dut_rou.rob_entry[0].state == ROB_EX && !commit_fire,
            "stale generation changed the current ROB owner");

      writeback_alu_one(RobW'(0), 32'h8007_0104);
      check(commit_fire, "current generation was rejected after stale completion");
      tick(1);
    end
  endtask

  function automatic rapt_pkg::uop_t make_alu_uop(
      input logic [XLEN-1:0] pc, input logic [31:0] inst, input logic [RLEN-1:0] rd);
    rapt_pkg::uop_t u;
    begin
      u = '0;
      u.pc = pc;

      u.inst = inst;
      u.execute.branch.ras = rapt_pkg::ras_action(inst);
      u.rd = rd;
      u.execute.int_op.alu = `RAPT_ALU_ADD_;
      return u;
    end
  endfunction

  function automatic rapt_pkg::uop_t make_store_uop(input logic [XLEN-1:0] pc,
                                                    input logic [31:0] inst);
    rapt_pkg::uop_t u;
    begin
      u = '0;
      u.pc = pc;

      u.inst = inst;
      u.execute.branch.ras = rapt_pkg::ras_action(inst);
      u.execute.memory.store = 1'b1;
      u.execute.int_op.alu = `RAPT_ALU_SW__;
      return u;
    end
  endfunction

  function automatic rapt_pkg::uop_t make_branch_uop(input logic [XLEN-1:0] pc,
                                                     input logic [31:0] inst);
    rapt_pkg::uop_t u;
    begin
      u = '0;
      u.pc = pc;

      u.inst = inst;
      u.execute.branch.ras = rapt_pkg::ras_action(inst);
      u.execute.branch.conditional = 1'b1;
      return u;
    end
  endfunction

  function automatic rapt_pkg::uop_t make_sret_uop(input logic [XLEN-1:0] pc);
    rapt_pkg::uop_t u;
    begin
      u = '0;
      u.pc = pc;

      u.inst = 32'h1020_0073;
      u.execute.sys.valid = 1'b1;
      u.execute.sys.sret = 1'b1;
      return u;
    end
  endfunction

  function automatic rapt_pkg::uop_t make_ecall_uop(input logic [XLEN-1:0] pc);
    rapt_pkg::uop_t u;
    begin
      u = '0;
      u.pc = pc;

      u.inst = 32'h0000_0073;
      u.execute.sys.valid = 1'b1;
      u.execute.sys.ecall = 1'b1;
      return u;
    end
  endfunction

  function automatic rapt_pkg::uop_t make_fp_load_uop(input logic [XLEN-1:0] pc,
                                                      input logic [11:0] immediate);
    rapt_pkg::uop_t u;
    begin
      u = '0;
      u.pc = pc;

      u.inst = 32'h1001_3087;
      u.execute.fp.valid = 1'b1;
      u.execute.fp.op = `RAPT_FP_OP_FLD;
      u.execute.fp.rd = 5'd1;
      u.imm = XLEN'(immediate);
      return u;
    end
  endfunction

  task automatic reset_dut;
    begin
      reset = 1'b1;
      init_inputs();
      tick(4);
      reset = 1'b0;
      tick(1);
      check(rnu_rou.ready[0], "ROU not ready after reset");
      check(!rou_cmu.slot[0].valid, "ROU reports commit after reset");
      check(!cmu_bcast.flush_pipe, "CMU reports flush after reset");
    end
  endtask

  task automatic dispatch_one(input rapt_pkg::uop_t u, input logic [PLEN-1:0] prd,
                              input logic [PLEN-1:0] prs, input logic [RobW-1:0] expected_dest);
    begin
      rnu_rou.slot[0].uop = u;
      rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
      rnu_rou.slot[0].pr1 = '0;
      rnu_rou.slot[0].pr2 = '0;
      rnu_rou.slot[0].prd = prd;
      rnu_rou.slot[0].prs = prs;
      rnu_rou.slot[0].op1 = '0;
      rnu_rou.slot[0].op2 = '0;
      rnu_rou.checkpoint_valid[0] = u.execute.branch.conditional
          || u.execute.branch.jump || u.execute.branch.indirect;
      rnu_rou.checkpoint[0] = rapt_pkg::branch_checkpoint_t'(expected_dest);
      rnu_rou.valid[0] = 1'b1;
      #1;
      check(rnu_rou.ready[0], "ROU rejected enqueue unexpectedly");
      tick(1);
      rnu_rou.valid[0] = 1'b0;
      #1;
      if (u.execute.branch.conditional || u.execute.branch.jump || u.execute.branch.indirect) begin
        check(
            dut_rou.predicted_npc[rapt_pkg::branch_checkpoint_t'(expected_dest)]
                  == rnu_rou.slot[0].pnpc[XLEN-1:1],
            "checkpoint target was not captured on rename acceptance");
        check(
            dut_rou.predicted_taken[rapt_pkg::branch_checkpoint_t'(expected_dest)]
              == u.execute.branch.predicted_taken,
            "checkpoint direction was not captured on rename acceptance");
      end
      check(!dispatch_valid[0], "registered skid bypassed the allocation edge");
      tick(1);
      check(dispatch_valid[0], "ROU did not present dispatch after enqueue");
      check(dispatch[0].dest == expected_dest, "ROU dispatch dest mismatch");
      check(!dispatch[0].uop.execute.branch.predicted_taken,
            "predicted direction leaked into execution queue");
      check(dispatch[0].stable_op1_valid && dispatch[0].stable_op1 == dispatch[0].op1,
            "ready ROU operand was not marked stable for store precheck");
      tick(1);
      #1;
      check(!dispatch_valid[0], "ROU dispatch valid did not drop after accept");
    end
  endtask

  task automatic buffer_one(input rapt_pkg::uop_t u, input logic [PLEN-1:0] prd,
                            input logic [PLEN-1:0] prs, input logic [RobW-1:0] expected_dest);
    begin
      rnu_rou.slot[0] = '0;
      rnu_rou.slot[0].uop = u;
      rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
      rnu_rou.slot[0].prd = prd;
      rnu_rou.slot[0].prs = prs;
      rnu_rou.checkpoint_valid[0] = u.execute.branch.conditional
          || u.execute.branch.jump || u.execute.branch.indirect;
      rnu_rou.checkpoint[0] = rapt_pkg::branch_checkpoint_t'(expected_dest);
      rnu_rou.valid[0] = 1'b1;
      #1;
      check(rnu_rou.ready[0], "ROU rejected buffered allocation input");
      tick(1);
      rnu_rou.valid[0] = 1'b0;
      tick(1);
      #1;
      check(
          dut_rou.rob_entry_busy[expected_dest] && dut_rou.rob_entry[expected_dest].state == ROB_DP,
          "uop did not enter ROB-backed dispatch buffer");
    end
  endtask

  task automatic expect_cross_domain_dispatch_bypass;
    begin
      reset_dut();
      dispatch_ready[0] = 1'b0;
      dispatch_ready[1] = 1'b0;
      buffer_one(make_branch_uop(32'h8009_0000, 32'h0000_0063), '0, '0, RobW'(0));
      buffer_one(make_alu_uop(32'h8009_0004, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(1));

      dispatch_ready[1] = 1'b1;
      #1;
      check(dispatch_valid[0] && dispatch[0].dest == RobW'(0),
            "oldest blocked branch was not first steering candidate");
      check(dispatch_valid[1] && dispatch[1].dest == RobW'(1),
            "younger integer uop was not exposed as a steering candidate");
      check(!slot_fire(0) && slot_fire(1),
            "ready younger domain did not bypass blocked older domain");
      tick(1);
      #1;
      check(dut_rou.rob_entry[0].state == ROB_DP && dut_rou.rob_entry[1].state == ROB_EX,
            "cross-domain bypass changed the wrong ROB owner state");
      check(dut_rou.pmu_steer_bypass == 1, "cross-domain bypass event was not measured");

      dispatch_ready[0] = 1'b1;
      #1;
      check(dispatch_valid[0] && dispatch[0].dest == RobW'(0),
            "previously blocked oldest owner disappeared");
      tick(1);
      #1;
      check(dut_rou.rob_entry[0].state == ROB_EX,
            "previously blocked oldest owner did not dispatch when ready");
    end
  endtask

  task automatic expect_dispatch_edge_writeback_merge;
    begin
      reset_dut();
      dispatch_one(make_alu_uop(32'h800a_0000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));

      // Keep a dependent consumer resident in ROB_DP.  Its producer completes
      // on the exact edge on which the execution-domain endpoint accepts it.
      // The dispatch boundary must expose the value and clear the tag in this
      // cycle; a registered-only resident snoop would lose the one-shot CDB.
      dispatch_ready[0] = 1'b0;
      dispatch_ready[1] = 1'b0;
      rnu_rou.slot[0] = '0;
      rnu_rou.slot[0].uop = make_alu_uop(32'h800a_0004, 32'h0010_0113, 5'd2);
      rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
      rnu_rou.slot[0].pr1 = 6'd33;
      rnu_rou.slot[0].prd = 6'd34;
      rnu_rou.slot[0].prs = 6'd2;
      exu_prf.pv1_valid[0] = 1'b0;
      rnu_rou.valid[0] = 1'b1;
      #1;
      check(rnu_rou.ready[0], "ROU rejected dependent merge-test input");
      tick(1);
      rnu_rou.valid[0] = 1'b0;
      tick(1);
      #1;
      check(dut_rou.rob_entry[1].state == ROB_DP,
            "dependent merge-test uop did not wait in ROB_DP");

      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h800a_0004;
      exu_rou.result = 32'hcafe_babe;
      exu_rou.valid = 1'b1;
      dispatch_ready[0] = 1'b1;
      #1;
      check(dispatch_valid[0] && dispatch[0].dest == RobW'(1),
            "dependent merge-test uop was not presented to its endpoint");
      check(dispatch[0].pr1 == '0 && dispatch[0].op1 == 32'hcafe_babe,
            "same-cycle completion was not merged at ROB dispatch output");
      check(!dispatch[0].stable_op1_valid,
            "same-cycle CDB bypass entered stable store-precheck operand");
      tick(1);
      clear_writebacks();
      exu_prf.pv1_valid[0] = 1'b1;
      #1;
      check(dut_rou.rob_entry[0].state == ROB_WB && dut_rou.rob_entry[1].state == ROB_EX,
            "merge edge changed the wrong ROB lifecycle state");
    end
  endtask

  task automatic writeback_alu_pair(input logic [XLEN-1:0] npc0, input logic [XLEN-1:0] npc1,
                                    input bit slot1_mispredict);
    begin
      exu_rou.dest = RobW'(0);
      exu_rou.npc = npc0;
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      exu_rou.trap = 1'b0;
      exu_rou.difftest_skip = 1'b0;
      exu_rou.valid = 1'b1;

      exu_rou_b.dest = RobW'(1);
      exu_rou_b.npc = npc1;
      exu_rou_b.btaken = slot1_mispredict;
      exu_rou_b.mispredict = slot1_mispredict;
      exu_rou_b.difftest_skip = 1'b0;
      exu_rou_b.valid = 1'b1;

      tick(1);
      clear_writebacks();
      #1;
    end
  endtask

  task automatic writeback_store0_alu1;
    begin
      exu_ioq_bcast.dest = RobW'(0);
      exu_ioq_bcast.npc = 32'h8000_1004;
      exu_ioq_bcast.wen = 1'b1;
      exu_ioq_bcast.alu = `RAPT_ALU_SW__;
      exu_ioq_bcast.sq_waddr = 32'h8000_2000;
      exu_ioq_bcast.sq_wdata = 32'h1234_5678;
      exu_ioq_bcast.trap = 1'b0;
      exu_ioq_bcast.difftest_skip = 1'b0;
      exu_ioq_bcast.valid = 1'b1;

      exu_rou_b.dest = RobW'(1);
      exu_rou_b.npc = 32'h8000_1008;
      exu_rou_b.btaken = 1'b0;
      exu_rou_b.mispredict = 1'b0;
      exu_rou_b.difftest_skip = 1'b0;
      exu_rou_b.valid = 1'b1;

      tick(1);
      clear_writebacks();
      exu_ioq_bcast.wen = 1'b0;
      #1;
    end
  endtask

  task automatic writeback_alu_one(input logic [RobW-1:0] dest, input logic [XLEN-1:0] npc);
    begin
      exu_rou.dest = dest;
      exu_rou.npc = npc;
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      exu_rou.trap = 1'b0;
      exu_rou.difftest_skip = 1'b0;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
    end
  endtask

  task automatic expect_basic_dual_commit;
    begin
      reset_dut();
      dispatch_one(make_alu_uop(32'h8000_0000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
      dispatch_one(make_alu_uop(32'h8000_0004, 32'h0020_0113, 5'd2), 6'd34, 6'd2, RobW'(1));
      writeback_alu_pair(32'h8000_0004, 32'h8000_0008, 1'b0);

      check(commit_fire, "basic pair did not assert commit_fire");
      check(rou_cmu.slot[0].valid, "basic pair missing slot0 commit");
      check(rou_cmu.slot[1].valid, "basic pair missing slot1 commit");
      check(!rou_cmu.flush_pipe, "basic pair unexpectedly flushed");
      check(rou_cmu.slot[0].rd == 5'd1, "basic pair slot0 rd mismatch");
      check(rou_cmu.slot[1].rd == 5'd2, "basic pair slot1 rd mismatch");
      check(rou_cmu.slot[0].prd == 6'd33, "basic pair slot0 prd mismatch");
      check(rou_cmu.slot[1].prs == 6'd2, "basic pair slot1 prs mismatch");
      check(rou_cmu.slot[0].pc == 32'h8000_0000, "basic pair slot0 pc mismatch");
      check(rou_cmu.slot[1].pc == 32'h8000_0004, "basic pair slot1 pc mismatch");
      check(rou_cmu.slot[1].npc == 32'h8000_0008, "basic pair slot1 npc mismatch");
      check(dut_cmu.count == 2, "CMU did not observe both retiring instructions");
      check(rou_csr.retire_count == 2, "minstret count lost a normal dual retirement");
      check(cmu_bcast.rpc == 32'h8000_0004, "CMU broadcast did not select slot1 rpc");
      check(cmu_bcast.cpc == 32'h8000_0008, "CMU broadcast did not select slot1 cpc");

      tick(1);
      check(rou_cmu.rob_head == RobW'(2), "ROB head did not advance by 2 after dual commit");
      check(!rou_cmu.slot[0].valid, "basic pair still commits after retiring");
    end
  endtask

  task automatic expect_serial_handoff;
    reset_dut();
    dispatch_one(make_alu_uop(32'h8000_0000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
    dispatch_one(make_alu_uop(32'h8000_0004, 32'h0020_0113, 5'd2), 6'd34, 6'd2, RobW'(1));
    rnu_rou.slot[0] = '0;
    rnu_rou.slot[0].uop = make_sret_uop(32'h8000_0008);
    rnu_rou.valid[0] = 1'b1;
    tick(1);
    rnu_rou.valid[0] = 1'b0;
    writeback_alu_one(RobW'(0), 32'h8000_0004);
    check(rou_cmu.slot[0].valid && !dut_rou.deq_fire[0], "serial passed an incomplete owner");
    tick(1);
    writeback_alu_one(RobW'(1), 32'h8000_0008);
    check(rou_cmu.slot[0].valid && !dut_rou.deq_fire[0], "serial admission requires empty ROB");
    tick(1);
    check(dut_rou.rob_empty && dut_rou.deq_fire[0], "serial did not enter the empty ROB");
    tick(1);
    check(dut_rou.rob_head == RobW'(2) && dut_rou.serialize_in_flight,
          "serial handoff lost head ownership");
  endtask

  task automatic expect_slot0_store_blocks_dual;
    begin
      reset_dut();
      dispatch_one(make_store_uop(32'h8000_1000, 32'h0020_a023), '0, '0, RobW'(0));
      dispatch_one(make_alu_uop(32'h8000_1004, 32'h0030_0193, 5'd3), 6'd35, 6'd3, RobW'(1));
      writeback_store0_alu1();

      check(commit_fire, "slot0 store did not assert commit_fire");
      check(rou_cmu.slot[0].valid, "slot0 store missing slot0 commit");
      check(rou_cmu.slot[1].valid, "slot0 store missing plain follower");
      check(rou_cmu.slot[1].pc == 32'h8000_1004, "store follower pc mismatch");
      check(dut_cmu.count == 2, "CMU lost store follower retirement");
      check(rou_lsu.valid, "slot0 store did not drive LSU commit valid");
      check(rou_lsu.store, "slot0 store did not drive LSU store");
      check(rou_lsu.dest == RobW'(0), "slot0 store owner mismatch");

      tick(1);
      check(rou_cmu.rob_head == RobW'(2), "ROB head did not advance by 2 for store pair");
      check(!rou_cmu.slot[0].valid, "store follower committed twice");
    end
  endtask

  task automatic expect_jalr_with_follower;
    rapt_pkg::uop_t jump;
    reset_dut();
    jump = make_alu_uop(32'h8000_2030, 32'h0000_8067, '0);
    jump.execute.branch.jump = 1;
    jump.execute.branch.indirect = 1;
    jump.execute.branch.predicted_taken = 1;
    dispatch_one(jump, '0, '0, RobW'(0));
    dispatch_one(make_alu_uop(32'h8000_2034, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(1));
    exu_rou_b.dest = RobW'(1);
    exu_rou_b.npc = 'h8000_2038;
    exu_rou_b.valid = 1;
    exu_rou.dest = RobW'(0);
    exu_rou.npc = 'h8000_2034;
    exu_rou.btaken = 1;
    exu_rou.valid = 1;
    tick(1);
    clear_writebacks();
    #1;
    check(dut_cmu.count == 2 && cmu_bcast.jren && !cmu_bcast.flush_pipe,
          "correctly predicted JALR failed to co-retire");
    check(
        cmu_bcast.rpc == 'h8000_2030 && cmu_bcast.cpc == 'h8000_2034
          && rou_cmu.next_pc == 'h8000_2038,
        "JALR target differs from retired successor");
  endtask

  task automatic expect_slot1_branch_flush;
    begin
      reset_dut();
      dispatch_one(make_alu_uop(32'h8000_2000, 32'h0040_0213, 5'd4), 6'd36, 6'd4, RobW'(0));
      dispatch_one(make_branch_uop(32'h8000_2004, 32'h0002_0863), '0, '0, RobW'(1));
      writeback_alu_pair(32'h8000_2004, 32'h8000_2080, 1'b1);

      check(commit_fire && rou_cmu.slot[0].valid, "missing older ALU commit");
      check(rou_cmu.slot[1].valid && dut_cmu.count == 2, "missing slot1 branch commit");
      check(rou_cmu.slot[0].pc == 32'h8000_2000, "older ALU pc mismatch");
      check(rou_cmu.slot[1].pc == 32'h8000_2004, "slot1 branch pc mismatch");
      check(rou_cmu.slot[1].npc == 32'h8000_2080, "slot1 branch target mismatch");
      check(rou_cmu.flush_pipe && cmu_bcast.flush_pipe, "slot1 branch did not flush");
      check(rou_cmu.ben && rou_cmu.btaken, "slot1 branch metadata mismatch");
      check(cmu_bcast.rpc == 32'h8000_2004, "CMU broadcast selected wrong branch rpc");
      check(cmu_bcast.cpc == 32'h8000_2080, "CMU broadcast selected wrong branch target");

      tick(1);
      check(rou_cmu.rob_head == RobW'(0), "flush did not reset ROB head");
      check(!rou_cmu.slot[0].valid, "ROU still reports commit after branch flush");
      check(!cmu_bcast.flush_pipe, "CMU flush did not clear after one cycle");
    end
  endtask

  task automatic expect_checkpoint_direction_mismatch;
    rapt_pkg::uop_t branch_uop;
    logic [XLEN-1:0] branch_pc;
    begin
      reset_dut();
      branch_pc = XLEN'('h8000_3000);
      branch_uop = make_branch_uop(branch_pc, 32'h0000_0263);
      // The branch target equals fall-through. Address equality alone must
      // not hide a wrong direction and corrupt speculative history.
      branch_uop.execute.branch.predicted_taken = 1'b1;
      dispatch_one(branch_uop, '0, '0, RobW'(0));
      exu_rou.dest = RobW'(0);
      exu_rou.npc = branch_pc + XLEN'(4);
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(dut_rou.rob_entry[0].mispredict, "ROB missed direction error with matching next PC");
      check(recovery.pending && recovery.redirect_valid && recovery.target == branch_pc + XLEN'(4),
            "ROB did not redirect wrong-direction branch");

      reset_dut();
      branch_uop = make_branch_uop(branch_pc, 32'h0000_0263);
      branch_uop.execute.branch.predicted_taken = 1'b1;
      dispatch_one(branch_uop, '0, '0, RobW'(0));
      exu_rou.dest = RobW'(0);
      exu_rou.npc = branch_pc + XLEN'('h100);
      exu_rou.btaken = 1'b1;
      exu_rou.mispredict = 1'b0;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(
          dut_rou.rob_entry[0].mispredict && recovery.pending
            && recovery.target == branch_pc + XLEN'('h100),
          "ROB missed target error after execution reported no prediction result");
    end
  endtask

  task automatic expect_dual_checkpoint_capture;
    rapt_pkg::uop_t branch0, branch1;
    logic [XLEN-1:0] prediction0, prediction1;
    begin
      reset_dut();
      branch0 = make_branch_uop(XLEN'('h8000_4000), 32'h0000_0263);
      branch1 = make_branch_uop(XLEN'('h8000_4004), 32'h0000_0263);
      prediction0 = XLEN'('h8000_4020);
      prediction1 = XLEN'('h8000_4040);
      branch0.execute.branch.predicted_taken = 1'b1;
      branch1.execute.branch.predicted_taken = 1'b0;
      rnu_rou.slot[0] = '0;
      rnu_rou.slot[1] = '0;
      rnu_rou.slot[0].uop = branch0;
      rnu_rou.slot[0].pnpc = prediction0;
      rnu_rou.slot[1].uop = branch1;
      rnu_rou.slot[1].pnpc = prediction1;
      rnu_rou.checkpoint_valid[0] = 1'b1;
      rnu_rou.checkpoint_valid[1] = 1'b1;
      rnu_rou.checkpoint[0] = rapt_pkg::branch_checkpoint_t'(0);
      rnu_rou.checkpoint[1] = rapt_pkg::branch_checkpoint_t'(1);
      rnu_rou.valid[0] = 1'b1;
      rnu_rou.valid[1] = 1'b1;
      #1;
      check(rnu_rou.ready[0] && rnu_rou.ready[1], "dual checkpoint input not accepted");
      tick(1);
      rnu_rou.valid[0] = 1'b0;
      rnu_rou.valid[1] = 1'b0;
      #1;
      check(
          dut_rou.predicted_npc[0] == prediction0[XLEN-1:1]
                && dut_rou.predicted_npc[1] == prediction1[XLEN-1:1],
          "dual rename capture aliased checkpoint targets");
      check(dut_rou.predicted_taken[0] && !dut_rou.predicted_taken[1],
            "dual rename capture aliased checkpoint directions");
    end
  endtask

  task automatic expect_rob_wrap_reuse_and_sret;
    localparam int WrapIterations = 4 * `RAPT_ROB_SIZE;
    logic [XLEN-1:0] pc;
    logic [RobW-1:0] dest;
    begin
      reset_dut();

      pc = 32'h8000_0400;
      dispatch_one(make_ecall_uop(pc), '0, '0, RobW'(0));
      check(
          dut_rou.uop_pl[0].execute.sys.ecall && !dut_rou.uop_pl[0].execute.sys.ebreak
          && !dut_rou.uop_pl[0].execute.sys.mret && !dut_rou.uop_pl[0].execute.sys.sret,
          "ECALL payload classification was not exclusive");
      writeback_alu_one(RobW'(0), csr_bcast.mtvec);
      check(commit_fire && rou_cmu.slot[0].valid, "seed ECALL did not commit");
      check(rou_cmu.flush_pipe, "seed ECALL did not flush");
      check(rou_cmu.slot[0].npc == csr_bcast.mtvec, "seed ECALL did not select mtvec");
      tick(1);
      check(!rou_cmu.slot[0].valid && !rou_csr.valid,
            "flushed ECALL remained architecturally visible");

      for (int iteration = 0; iteration < WrapIterations; iteration++) begin
        pc   = 32'h8001_0000 + XLEN'(iteration * 4);
        dest = RobW'(iteration);
        dispatch_one(make_alu_uop(pc, 32'h0010_0093, 5'd1), PLEN'(33), PLEN'(1), dest);
        writeback_alu_one(dest, pc + XLEN'(4));

        check(commit_fire && rou_cmu.slot[0].valid, "ROB wrap entry did not become committable");
        check(!rou_cmu.slot[1].valid, "ROB wrap entry unexpectedly dual committed");
        check(rou_cmu.slot[0].pc == pc, "ROB wrap reused stale PC payload");
        check(rou_cmu.slot[0].npc == pc + XLEN'(4), "ROB wrap reused stale NPC payload");
        tick(1);
        check(rou_cmu.rob_head == RobW'(iteration + 1), "ROB head mismatch across wrap/reuse");
      end

      pc   = 32'h8002_0000;
      dest = RobW'(WrapIterations);
      dispatch_one(make_sret_uop(pc), '0, '0, dest);
      check(
          dut_rou.uop_pl[dest].execute.sys.sret && !dut_rou.uop_pl[dest].execute.sys.ecall
          && !dut_rou.uop_pl[dest].execute.sys.ebreak && !dut_rou.uop_pl[dest].execute.sys.mret,
          "SRET reused stale ECALL/EBREAK/MRET payload");
      writeback_alu_one(dest, 32'h0001_2340);

      check(commit_fire && rou_cmu.slot[0].valid, "post-wrap SRET did not commit");
      check(rou_csr.valid && rou_csr.sret, "post-wrap SRET metadata was corrupted");
      check(rou_cmu.flush_pipe, "post-wrap SRET did not flush");
      check(rou_cmu.slot[0].npc == 32'h0001_2340, "post-wrap SRET used a stale redirect target");
      check(rou_cmu.slot[0].npc != csr_bcast.mtvec,
            "post-wrap SRET was contaminated by the old ECALL mtvec target");
      tick(1);
      check(rou_cmu.flush_redirect, "post-wrap SRET redirect was not registered");
      check(rou_cmu.redirect_pc == 32'h0001_2340,
            "post-wrap SRET registered the wrong redirect target");
      tick(1);
      check(!rou_cmu.flush_redirect, "post-wrap SRET redirect did not clear");
    end
  endtask

  task automatic expect_oldest_exception_cause;
    logic [5:0] older_cause, younger_cause;
    logic [XLEN-1:0] older_tval, younger_tval;
    begin
      reset_dut();
      older_cause = 6'(`RAPT_CAUSE_LOAD_PAGE_FAULT);
      younger_cause = 6'(`RAPT_CAUSE_STORE_ACC_FAULT);
      older_tval = XLEN'('hfedc_0000_8765_4321);
      younger_tval = XLEN'('h1234_0000_abcdef09);
      dispatch_one(make_alu_uop(XLEN'('h8002_9000), 32'h0010_0093, 5'd1), PLEN'(33), PLEN'(1),
                   RobW'(0));
      dispatch_one(make_alu_uop(XLEN'('h8002_9004), 32'h0020_0113, 5'd2), PLEN'(34), PLEN'(2),
                   RobW'(1));

      // Out-of-order faults retain the oldest cause, not the first arrival.
      exu_rou.dest  = RobW'(1);
      exu_rou.trap  = 1'b1;
      exu_rou.cause = younger_cause;
      exu_rou.tval  = younger_tval;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      check(!commit_fire && dut_rou.oldest_exception_owner == RobW'(1),
            "younger fault was not held behind the executing head");

      exu_rou.dest  = RobW'(0);
      exu_rou.trap  = 1'b1;
      exu_rou.cause = older_cause;
      exu_rou.tval  = older_tval;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(commit_fire && rou_csr.valid && rou_csr.trap,
            "older fault did not reach precise retirement");
      check(rou_csr.cause == XLEN'(older_cause),
            "oldest synchronous exception lost its compact cause");
      check(rou_csr.tval == older_tval, "oldest synchronous exception lost its full-width tval");
      tick(1);
      check(!dut_rou.oldest_exception_valid, "oldest exception record survived its flush");

      reset_dut();
      for (int i = 0; i < `RAPT_ROB_SIZE - 1; i++) begin
        logic [XLEN-1:0] pc;
        pc = XLEN'('h8002_a000) + XLEN'(i * 4);
        dispatch_one(make_alu_uop(pc, 32'h0010_0093, 5'd1), PLEN'(33), PLEN'(1), RobW'(i));
        writeback_alu_one(RobW'(i), pc + XLEN'(4));
        check(commit_fire, "wrap setup did not retire its ALU owner");
        tick(1);
      end
      check(rou_cmu.rob_head == RobW'(`RAPT_ROB_SIZE - 1),
            "wrap setup did not reach the final ROB entry");
      dispatch_one(make_alu_uop(XLEN'('h8002_b000), 32'h0010_0093, 5'd1), PLEN'(33), PLEN'(1),
                   RobW'(`RAPT_ROB_SIZE - 1));
      dispatch_one(make_alu_uop(XLEN'('h8002_b004), 32'h0020_0113, 5'd2), PLEN'(34), PLEN'(2),
                   RobW'(0));
      exu_rou.dest  = RobW'(0);
      exu_rou.trap  = 1'b1;
      exu_rou.cause = younger_cause;
      exu_rou.tval  = younger_tval;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_rou.dest  = RobW'(`RAPT_ROB_SIZE - 1);
      exu_rou.trap  = 1'b1;
      exu_rou.cause = older_cause;
      exu_rou.tval  = older_tval;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(commit_fire && rou_csr.cause == XLEN'(older_cause),
            "wrapped oldest exception lost to the younger slot-zero fault");
      check(rou_csr.tval == older_tval,
            "wrapped oldest exception tval lost to the younger slot-zero fault");
      tick(1);
    end
  endtask

  task automatic expect_single_csr_payload;
    rapt_pkg::uop_t csr_uop;
    logic [XLEN-1:0] payload;
    begin
      reset_dut();
      csr_uop = make_alu_uop(XLEN'('h8002_8000), 32'h3000_1073, 5'd0);
      csr_uop.execute.sys.valid = 1'b1;
      csr_uop.imm = XLEN'('h300);
      payload = XLEN'('hfedc_ba98_7654_3210);
      dispatch_one(csr_uop, '0, '0, RobW'(0));

      exu_rou.dest = RobW'(0);
      exu_rou.npc = csr_uop.pc + XLEN'(4);
      exu_rou.csr_wen = 1'b1;
      exu_rou.csr_wdata = payload;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(commit_fire && rou_csr.valid && rou_csr.csr_wen,
            "serial CSR write did not reach the commit interface");
      check(rou_csr.csr_addr == 12'h300 && rou_csr.csr_wdata == payload,
            "serial CSR write lost its full-width payload");
      tick(1);
      // Payload flops may retain data; the CSR consumer observes only valid writes.
      check(!rou_csr.valid, "CSR write remained valid after the commit flush");
    end
  endtask

  task automatic expect_stale_csr_wen_is_not_exposed;
    begin
      reset_dut();

      // Seed csr_wen in slot 1, then flush it as the younger instruction
      // behind a mispredicted branch. Flush intentionally only resets ROB
      // validity/state, so the hot csr_wen field remains stale.
      dispatch_one(make_branch_uop(32'h8003_0000, 32'h0000_0863), '0, '0, RobW'(0));
      dispatch_one(make_alu_uop(32'h8003_0004, 32'h0000_0013, 5'd0), '0, '0, RobW'(1));

      exu_rou.dest = RobW'(1);
      exu_rou.npc = 32'h8003_0008;
      exu_rou.csr_wen = 1'b1;
      exu_rou.csr_wdata = '0;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_rou.csr_wen = 1'b0;

      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h8003_0100;
      exu_rou.btaken = 1'b1;
      exu_rou.mispredict = 1'b1;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      check(rou_cmu.flush_pipe, "seed branch did not request a flush");
      tick(1);
      check(dut_rou.rob_entry[1].csr_wen, "test setup did not preserve stale csr_wen across flush");
      tick(1);

      // Reuse slot 1 for a non-system FP load whose immediate aliases
      // sstatus.  Its FP-dirty retirement must not expose the stale CSR write.
      dispatch_one(make_alu_uop(32'h8003_1000, 32'h0000_0013, 5'd0), '0, '0, RobW'(0));
      writeback_alu_one(RobW'(0), 32'h8003_1004);
      check(commit_fire, "leading ALU did not commit before reused FP slot");
      tick(1);
      dispatch_one(make_fp_load_uop(32'h8003_1004, 12'h100), '0, '0, RobW'(1));

      exu_ioq_bcast.dest = RobW'(1);
      exu_ioq_bcast.npc = 32'h8003_1008;
      // An FP load completes through the FP result channel, even though it
      // does not write the integer PRF. Keep this fixture faithful to IOQ.
      exu_ioq_bcast.fp_wen = 1'b1;
      exu_ioq_bcast.fp_result = 64'h4008_0000_0000_0000;
      exu_ioq_bcast.wen = 1'b0;
      exu_ioq_bcast.trap = 1'b0;
      exu_ioq_bcast.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;

      check(commit_fire && rou_csr.valid, "reused FP load did not produce an FP-dirty commit");
      check(rou_csr.fp_dirty, "reused FP load did not mark FS dirty");
      // Job R: CSR addresses are shared by the serialized system owner.
      // For an FP-dirty retirement, only csr_wen qualifies that side record.
      check(!dut_rou.uop_pl[1].execute.sys.valid,
            "reused FP load retained the stale system-instruction flag");
      // end Job R
      check(!rou_csr.csr_wen, "non-system FP load exposed stale csr_wen at retirement");
      exu_ioq_bcast.fp_wen = 1'b0;
      tick(1);
      check(dut_rou.fp_registers.architectural[1] == 64'h4008_0000_0000_0000,
            "reused FP load did not commit its FP result");
    end
  endtask

  task automatic expect_recovery_announcement_warm_reset;
    // Reset reuses the same slot/generation/target tuple. A retained payload
    // must not suppress the first redirect of the new transaction.
    for (int trial = 0; trial < 3; trial++) begin
      reset_dut();
      check(!recovery.redirect_valid && !dut_rou.recovery_announced,
            "reset retained recovery announcement validity");
      dispatch_one(make_alu_uop(XLEN'('h8004_0000), 32'h0010_0093, 5'd1), PLEN'(33), PLEN'(1),
                   RobW'(0));
      dispatch_one(make_branch_uop(XLEN'('h8004_0004), 32'h0000_0863), '0, '0, RobW'(1));
      exu_rou_b.dest = RobW'(1);
      exu_rou_b.npc = XLEN'('h8004_0100);
      exu_rou_b.btaken = 1;
      exu_rou_b.mispredict = 1;
      exu_rou_b.trap = 0;
      exu_rou_b.valid = 1;
      tick(1);
      clear_writebacks();
      check(
          recovery.redirect_valid && recovery.owner == RobW'(1)
            && recovery.target == XLEN'('h8004_0100),
          "stale announcement suppressed fresh same-identity recovery");
      tick(1);
      check(dut_rou.recovery_announced && recovery.pending && !recovery.redirect_valid,
            "unchanged announcement repeated redirect");
      tick(2);
      check(!recovery.redirect_valid, "held announcement repeated redirect");
    end
  endtask

  task automatic expect_registered_recovery_fence;
    begin
      // A resolved younger branch must stop new UOQ->ROB allocation while
      // older useful work can still complete and retire. Work already in the
      // ROB-backed dispatch buffer is age-gated and removed by precise flush.
      reset_dut();
      dispatch_one(make_alu_uop(32'h8004_0000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
      dispatch_one(make_branch_uop(32'h8004_0004, 32'h0000_0863), '0, '0, RobW'(1));

      dispatch_ready[0] = 1'b0;
      dispatch_ready[1] = 1'b0;
      rnu_rou.slot[0].uop = make_alu_uop(32'h8004_0008, 32'h0020_0113, 5'd2);
      rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
      rnu_rou.slot[0].prd = 6'd34;
      rnu_rou.slot[0].prs = 6'd2;
      rnu_rou.checkpoint_valid[0] = 1'b0;
      rnu_rou.checkpoint[0] = '0;
      rnu_rou.valid[0] = 1'b1;
      #1;
      check(rnu_rou.ready[0], "wrong-path setup could not enter UOQ");
      tick(1);
      rnu_rou.valid[0] = 1'b0;
      tick(1);
      #1;
      check(dispatch_valid[0], "wrong-path setup did not reach dispatch endpoint");
      check(dut_rou.rob_entry[2].state == ROB_DP,
            "wrong-path setup was not retained in the ROB dispatch buffer");

      exu_rou_b.dest = RobW'(1);
      exu_rou_b.npc = 32'h8004_0100;
      exu_rou_b.btaken = 1'b1;
      exu_rou_b.mispredict = 1'b1;
      exu_rou_b.trap = 1'b0;
      exu_rou_b.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(dut_rou.recovery_pending, "mispredict did not register recovery request");
      check(
          recovery.pending && recovery.redirect_valid && recovery.checkpoint_valid
            && recovery.checkpoint == rapt_pkg::branch_checkpoint_t'(1)
            && recovery.owner == RobW'(1)
            && recovery.target == 32'h8004_0100,
          "mispredict did not publish its rename checkpoint");
      check(dut_rou.recovery_owner == RobW'(1), "recovery request saved wrong owner");
      check(dut_rou.recovery_target == 32'h8004_0100, "recovery request saved wrong target");
      check(dut_rou.dispatch_stop == DispatchStopRecovery,
            "registered recovery did not own dispatch stop reason");

      dispatch_ready[0] = 1'b1;
      dispatch_ready[1] = 1'b1;
      #1;
      check(!dispatch_valid[0] && dut_rou.dispatch_count == 0,
            "registered recovery allowed wrong-path dispatch or new allocation");
      check(dut_rou.rob_tail == RobW'(3), "recovery fence changed ROB tail");

      writeback_alu_one(RobW'(0), 32'h8004_0004);
      check(commit_fire && rou_cmu.slot[0].valid, "recovery fence stopped older useful retirement");
      check(recovery.pending && !recovery.redirect_valid,
            "unchanged recovery owner repeated its redirect event");
      check(dut_rou.recovery_pending && !dispatch_valid[0],
            "recovery fence dropped before owner reached the head");
      check(dut_rou.rob_entry[2].state == ROB_DP,
            "recovery fence discarded pending ROB state before flush");

      check(rou_cmu.flush_pipe && rou_cmu.slot[1].valid,
            "pending branch did not flush with its older retiring neighbor");
      check(rou_cmu.slot[1].pc == 32'h8004_0004, "pending branch retired from the wrong ROB entry");
      check(recovery.preserve_fetch, "clean recovery owner did not preserve target fetch");
      tick(1);
      check(!dut_rou.recovery_pending, "full flush did not clear recovery request");
      check(!dut_rou.rob_entry_busy[2], "full flush did not clear pending wrong-path uop");
      check(dut_rou.rob_tail == '0 && dut_rou.rob_head == '0,
            "full flush did not reopen the base ROB identity");

      dispatch_one(make_alu_uop(32'h8004_0100, 32'h0030_0193, 5'd3), 6'd35, 6'd3, RobW'(0));
      writeback_alu_one(RobW'(0), 32'h8004_0104);
      check(commit_fire, "dispatch did not reopen after recovery flush");
      tick(1);

      // If a younger branch resolves first, a later older request must replace
      // it according to ROB ring age. The precise flush still occurs at head.
      reset_dut();
      dispatch_one(make_branch_uop(32'h8005_0000, 32'h0000_0863), '0, '0, RobW'(0));
      dispatch_one(make_branch_uop(32'h8005_0004, 32'h0000_0863), '0, '0, RobW'(1));
      exu_rou_b.dest = RobW'(1);
      exu_rou_b.npc = 32'h8005_0200;
      exu_rou_b.btaken = 1'b1;
      exu_rou_b.mispredict = 1'b1;
      exu_rou_b.trap = 1'b0;
      exu_rou_b.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(dut_rou.recovery_pending && dut_rou.recovery_owner == RobW'(1),
            "younger recovery request setup failed");

      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h8005_0100;
      exu_rou.btaken = 1'b1;
      exu_rou.mispredict = 1'b1;
      exu_rou.trap = 1'b0;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(dut_rou.recovery_pending && dut_rou.recovery_owner == RobW'(0),
            "older late recovery request did not supersede younger owner");
      check(
          recovery.redirect_valid && recovery.checkpoint_valid
            && recovery.checkpoint == rapt_pkg::branch_checkpoint_t'(0)
            && recovery.owner == RobW'(0) && recovery.target == 32'h8005_0100,
          "older recovery did not replace rename checkpoint owner");
      check(dut_rou.recovery_target == 32'h8005_0100,
            "older late recovery request did not replace target");
      check(rou_cmu.flush_pipe, "older head recovery did not request precise flush");
      check(!recovery.preserve_fetch, "new older recovery preserved a younger target");
      tick(1);
      check(!dut_rou.recovery_pending, "older recovery flush did not clear transaction");

      // Faulting control-flow completion is an exception transaction, not a
      // branch-recovery transaction; flush priority remains with retirement.
      reset_dut();
      dispatch_one(make_branch_uop(32'h8006_0000, 32'h0000_0863), '0, '0, RobW'(0));
      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h8006_0100;
      exu_rou.btaken = 1'b1;
      exu_rou.mispredict = 1'b1;
      exu_rou.trap = 1'b1;
      exu_rou.cause = XLEN'(`RAPT_CAUSE_INSTR_PAGE_FAULT);
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_rou.trap = 1'b0;
      exu_rou.mispredict = 1'b0;
      #1;
      check(!dut_rou.recovery_pending,
            "faulting control-flow completion incorrectly created recovery request");
      check(rou_cmu.flush_pipe && rou_cmu.slot[0].trap,
            "faulting control flow did not retain exception flush priority");
      tick(1);
    end
  endtask

  task automatic expect_recovery_trap_priority;
    for (int mode = 0; mode < 3; mode++) begin
      reset_dut();
      // Two ready branches cannot share a retirement group. This leaves a
      // boundary at PC+4 for the interrupt and younger-exception cases.
      if (mode == 0)
        dispatch_one(make_alu_uop('h8007_0000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
      else dispatch_one(make_branch_uop('h8007_0000, 32'h0000_0863), '0, '0, RobW'(0));
      dispatch_one(make_branch_uop('h8007_0004, 32'h0000_0863), '0, '0, RobW'(1));
      dispatch_one(make_alu_uop('h8007_0008, 32'h0020_0113, 5'd2), 6'd34, 6'd2, RobW'(2));
      exu_rou_b.dest = RobW'(1);
      exu_rou_b.npc = XLEN'('h8007_0100);
      exu_rou_b.btaken = 1;
      exu_rou_b.valid = 1;
      tick(1);
      clear_writebacks();
      tick(1);
      check(recovery.pending && !recovery.redirect_valid, "recovery did not remain announced");

      // A younger fault cannot retire through the pending branch. It must
      // disappear at clean owner retirement, without invalidating its target.
      if (mode == 2) begin
        exu_rou.dest  = RobW'(2);
        exu_rou.npc   = XLEN'('h8007_000c);
        exu_rou.trap  = 1;
        exu_rou.cause = XLEN'(`RAPT_CAUSE_LOAD_PAGE_FAULT);
        exu_rou.valid = 1;
        tick(1);
        clear_writebacks();
        check(!rou_cmu.flush_pipe && !recovery.preserve_fetch,
              "younger exception escaped pending recovery");
      end
      exu_rou.dest  = RobW'(0);
      exu_rou.npc   = XLEN'('h8007_0004);
      exu_rou.trap  = mode == 0;
      exu_rou.cause = XLEN'(`RAPT_CAUSE_LOAD_PAGE_FAULT);
      exu_rou.valid = 1;
      tick(1);
      clear_writebacks();
      if (mode == 0) begin
        check(rou_cmu.flush_pipe && rou_cmu.slot[0].trap && !recovery.preserve_fetch,
              "older exception incorrectly kept recovery-target fetch");
      end else begin
        check(rou_cmu.slot[0].valid && !rou_cmu.slot[1].valid && !rou_cmu.flush_pipe,
              "older correct branch did not retire ahead of the recovery owner");
        clint_timer_trap = mode == 1;
        tick(1);
        check(rou_cmu.flush_pipe, "owner/interrupt did not request precise cleanup");
        check(recovery.preserve_fetch == (mode == 2),
              "interrupt or younger-exception fetch preservation priority");
        if (mode == 1)
          check(rou_csr.trap && rou_csr.pc == XLEN'('h8007_0004),
                "interrupt recovery changed the precise exception PC");
      end
      tick(1);
      clint_timer_trap = 0;
      check(!recovery.pending && !dut_rou.rob_entry_busy[2],
            "precise cleanup retained wrong-path owners");
    end
  endtask

  task automatic expect_recovery_identity_reuse;
    rapt_pkg::rob_generation_t expected_generation;
    begin
      reset_dut();
      // Real flush/reallocation, no forced internal state. Keep slot and target
      // identical so only generation distinguishes these three transactions.
      for (int epoch = 0; epoch < 3; epoch++) begin
        dispatch_one(make_branch_uop(XLEN'('h8009_0000), 32'h0000_0863), '0, '0, RobW'(0));
        expected_generation = rapt_pkg::rob_generation_t'(epoch);
        check(completion_owner.generation[0] == expected_generation,
              "recovery reuse did not advance allocation generation");
        exu_rou.dest = RobW'(0);
        exu_rou.npc = XLEN'('h8009_0100);
        exu_rou.btaken = 1'b1;
        exu_rou.mispredict = 1'b1;
        exu_rou.valid = 1'b1;
        if (epoch != 0) begin
          force_stale_generation = 1'b1;
          tick(1);
          check(!recovery.pending && !recovery.redirect_valid && !commit_fire,
                "stale branch completion opened recovery or retired reused slot");
          check(dut_rou.rob_entry[0].state == ROB_EX,
                "stale branch completion changed reused execution state");
          force_stale_generation = 1'b0;
        end
        tick(1);
        clear_writebacks();
        // The producer bus is free to change after the accepted completion.
        exu_rou.npc = XLEN'('hdead_0000);
        #1;
        check(
            recovery.pending && recovery.redirect_valid && recovery.owner == RobW'(0)
              && recovery.generation == expected_generation
              && recovery.target == XLEN'('h8009_0100) && recovery.checkpoint_valid,
            "recovery publication lost held generation/target after slot reuse");
        check(rou_cmu.flush_pipe, "reused head branch failed precise recovery");
        tick(2);
        check(!recovery.pending && !recovery.redirect_valid,
              "precise flush left an announced recovery transaction alive");
      end
      $display("PASS: recovery identity reuse: 3 generations, 2 stale branches rejected");
    end
  endtask

  task automatic expect_correct_branch_releases_checkpoint;
    begin
      reset_dut();
      dispatch_one(make_branch_uop(32'h8008_0000, 32'h0000_0063), '0, '0, RobW'(0));
      exu_rou.dest = RobW'(0);
      exu_rou.npc = 32'h8008_0004;
      exu_rou.btaken = 1'b0;
      exu_rou.mispredict = 1'b0;
      exu_rou.trap = 1'b0;
      exu_rou.valid = 1'b1;
      #1;
      check(
          checkpoint_release.valid[0]
            && checkpoint_release.checkpoint[0] == rapt_pkg::branch_checkpoint_t'(0),
          "correct branch did not publish checkpoint release");
      check(!recovery.pending && !recovery.redirect_valid,
            "correct branch incorrectly opened recovery transaction");
      tick(1);
      clear_writebacks();
      check(commit_fire && !rou_cmu.flush_pipe,
            "correct branch did not retire without recovery flush");
      tick(1);
    end
  endtask

  task automatic expect_cbo_zero_commit_with_resident_sq;
    rapt_pkg::uop_t u;
    begin
      reset_dut();
      u = make_store_uop(XLEN'('h8000_2000), 32'h0040_a00f);
      u.execute.sys.fence = 1'b1;
      u.execute.sys.kind = rapt_pkg::SYS_CBO_ZERO;
      dispatch_one(u, '0, '0, RobW'(0));
      // CBO.ZERO has already allocated its speculative SQ resident at WB.
      // That resident cannot drain until the ROB marks it committed.
      tb_sq_empty = 1'b0;
      exu_ioq_bcast.dest = RobW'(0);
      exu_ioq_bcast.npc = (u.pc + XLEN'(u.c ? 2 : 4));
      exu_ioq_bcast.wen = 1'b1;
      exu_ioq_bcast.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(commit_fire && rou_lsu.valid && rou_lsu.store,
            "CBO.ZERO waits for its own uncommitted SQ resident to drain");
      check(!rou_cmu.flush_pipe && !cmu_bcast.mem_context_invalidate,
            "CBO.ZERO restarted fetch or invalidated SQ forwarding");
      check(!cmu_bcast.cbo_inval && !cmu_bcast.fence_time,
            "CBO.ZERO must not invalidate cache or TLB");
      tick(1);

      // A real fence does not own an SQ resident and must still drain stores.
      reset_dut();
      u = make_alu_uop(XLEN'('h8000_2004), 32'h0ff0_000f, '0);
      u.execute.sys.valid = 1'b1;
      u.execute.sys.kind = rapt_pkg::SYS_FENCE;
      dispatch_one(u, '0, '0, RobW'(0));
      tb_sq_empty = 1'b0;
      writeback_alu_one(RobW'(0), (u.pc + XLEN'(u.c ? 2 : 4)));
      check(!commit_fire, "FENCE retired while older stores remain in SQ");
      tick(3);
      check(!commit_fire, "FENCE stopped waiting for the SQ to drain");
      check(tb_writeback_drain, "FENCE did not request writeback while SQ drains");
      tb_writeback_idle = 1'b0;
      tb_sq_empty = 1'b1;
      tick(3);
      check(!commit_fire, "FENCE retired before dirty writeback completed");
      check(tb_writeback_drain, "FENCE dropped writeback drain before completion");
      tb_writeback_idle = 1'b1;
      #1;
      check(commit_fire && !rou_cmu.flush_pipe && !cmu_bcast.mem_context_invalidate,
            "FENCE failed to retire cleanly after SQ drain");
      tick(1);
    end
  endtask

  `include "tb_rou_cbo.svh"

  task automatic expect_full_width_retirement;
    // A high-half PC with nonzero upper bits that every PC representation holds.
    localparam logic [XLEN-1:0] Pc = XLEN'(64'hffff_ffd2_8009_0000);
    localparam logic [XLEN-1:0] NextPc = Pc + XLEN'(4);
    localparam logic [XLEN-1:0] Address = XLEN'(64'h89ab_cdef_800a_0000);
    localparam logic [XLEN-1:0] Physical = XLEN'(64'h0000_0000_a000_0100);
    localparam logic [XLEN-1:0] Data = XLEN'(64'hfedc_ba98_7654_3210);
    localparam logic [63:0] FpData = 64'hd00d_beef_1357_2468;
    begin
      reset_dut();
      dispatch_one(make_alu_uop(Pc, 32'h0010_0093, 5'd1), PLEN'(33), PLEN'(1), RobW'(0));
      writeback_alu_one(RobW'(0), NextPc);
      // The completion bus may immediately serve another owner. Retirement
      // must use persistent metadata, including the upper half in RV64.
      exu_rou.npc = ~NextPc;
      #1;
      check(commit_fire && `RAPT_PC_SEXT(XLEN, rou_cmu.slot[0].pc) == Pc &&
            `RAPT_PC_SEXT(XLEN, rou_cmu.slot[0].npc) == NextPc,
            "full-width PC/NPC metadata was truncated or bypassed");
      tick(1);
      check(`RAPT_PC_SEXT(XLEN, halt_pc) == NextPc,
            "full-width architectural next PC was not retained");

      reset_dut();
      dispatch_one(make_store_uop(Pc, 32'h0020_a023), '0, '0, RobW'(0));
      tb_sq_ready = 1'b0;
      exu_ioq_bcast.dest = RobW'(0);
      exu_ioq_bcast.npc = NextPc;
      exu_ioq_bcast.wen = 1'b1;
      exu_ioq_bcast.sq_waddr = Physical;
      exu_ioq_bcast.tval = Address;
      exu_ioq_bcast.sq_wdata = Data;
      exu_ioq_bcast.result = ~Data;
      exu_ioq_bcast.sq_wdata64 = FpData;
      exu_ioq_bcast.sq_fp64 = 1'b1;
      exu_ioq_bcast.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_ioq_bcast.sq_waddr = ~Address;
      exu_ioq_bcast.tval = ~Address;
      exu_ioq_bcast.sq_wdata = ~Data;
      exu_ioq_bcast.result = Data;
      exu_ioq_bcast.sq_wdata64 = ~FpData;
      exu_ioq_bcast.sq_fp64 = 1'b0;
      tick(2);
      check(!commit_fire, "store retired despite SQ backpressure");
      tb_sq_ready = 1'b1;
      #1;
      check(commit_fire && rou_lsu.valid && rou_lsu.store,
            "held store did not retire after SQ backpressure cleared");
      check(rou_lsu.dest == RobW'(0) && rou_lsu.sq_vaddr == Address,
            "store retirement identity/address witness was truncated or transient");
`ifdef RAPT_RVFI
      check(
          rou_cmu.slot[0].rvfi_mem_addr == Address && rou_cmu.slot[0].rvfi_mem_wdata == Data
            && rou_cmu.slot[0].rvfi_mem_result == ~Data && rou_cmu.slot[0].rvfi_mem_wen,
          "dedicated RVFI memory trace did not retain the completion payload");
`endif
      tick(1);
    end
  endtask

  task automatic expect_bus_error_interrupt;
    begin
      reset_dut();
      csr_bcast.bus_error_int = 1;
      clint_ext_trap = 1;
      clint_sw_trap = 1;
      clint_timer_trap = 1;
      s_int_pending = 1;
      s_int_cause = (XLEN'(1) << (XLEN - 1)) | 9;
      tick(1);
      check(
          rou_csr.valid && rou_csr.trap && rou_csr.tval==0
          && rou_csr.cause==((XLEN'(1)<<(XLEN-1))|16),
          "empty ROB did not prioritize platform bus error interrupt");
      reset_dut();
      dispatch_one(make_alu_uop('h80001200, 32'h00100093, RLEN'(1)), PLEN'(32), '0, RobW'(0));
      writeback_alu_one(RobW'(0), 'h80001204);
      csr_bcast.bus_error_int = 1;
      tick(1);
      check(
          rou_csr.valid && rou_csr.trap && rou_csr.pc=='h80001204
          && rou_csr.cause==((XLEN'(1)<<(XLEN-1))|16),
          "bus error did not preserve post-retirement interrupt PC");
      csr_bcast.bus_error_int = 0;
      tick(3);
    end
  endtask

`ifdef RAPT_TEST_RETIRE_COUNT
  `include "tb_rou_retire_count.svh"
`endif
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
  `include "tb_rou_fp_irq_compose.svh"
`endif
`ifdef RAPT_TEST_FP_IRQ_BOUNDARY
  `include "tb_rou_fp_irq_boundary.svh"
`endif

`ifdef RAPT_TEST_EXCEPTION_RD
  `include "tb_rou_exception_rd.svh"
`endif

  `include "tb_rou_debug.svh"

  task automatic expect_debug_halt_discards_queued_operands;
    reset_dut();
    dispatch_one(make_alu_uop(32'h8000_1000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
    rnu_rou.slot[0] = '0;
    // A serializing owner must remain in the skid behind the incomplete ALU.
    rnu_rou.slot[0].uop = make_sret_uop(32'h8000_1004);
    rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
    rnu_rou.slot[0].prd = 6'd34;
    rnu_rou.slot[0].prs = 6'd2;
    rnu_rou.valid[0] = 1;
    tick(1);
    rnu_rou.valid[0] = 0;
    dm_haltreq = 1;
    check(!halted && |dut_rou.uoq_valid, "halt drain setup did not retain queued uop");
    writeback_alu_one(RobW'(0), 32'h8000_1004);
    tick(1);
    check(cmu_bcast.flush_pipe && !halted, "debug halt reported before flushing cached operands");
    check(rou_cmu.next_pc == XLEN'('h80001004), "halt flush did not use committed frontier");
    tick(1);
    check(halted && !(|dut_rou.uoq_valid), "halt did not discard queued operand snapshots");
    check(cmu_bcast.flush_redirect && cmu_bcast.redirect_pc == XLEN'('h80001004),
          "halt frontier not redirected");
    rnu_rou.valid[0] = 1;
    tick(3);
    check(!rnu_rou.ready[0] && !(|dut_rou.uoq_valid), "halted queue recaptured stale operands");
    rnu_rou.valid[0] = 0;
    check(halted && !cmu_bcast.flush_pipe && !commit_fire,
          "held halt repeated flush or committed work");
    dm_haltreq = 0;
    tick(2);
    check(!halted && !dispatch_valid[0], "stale pre-debug uop survived resume");
  endtask

  `include "tb_rou_fence_commit.svh"
`ifdef RAPT_TEST_DRAIN_HANDSHAKE
  `include "tb_rou_drain_handshake.svh"
`endif
`ifdef RAPT_TEST_FP_OOO
  `include "tb_rou_fp_ooo.svh"
`endif

`ifdef RAPT_TEST_PAYLOAD_BOUNDARY
  task automatic expect_registered_payload_bursts;
    int fired;
    int cycles;
    rapt_pkg::uop_t u;
    begin
      reset_dut();
      for (int s = 0; s < rapt_pkg::DispatchWidth; s++) dispatch_ready[s] = 1'b0;
      // Two full allocation beats fill both resident and carry populations.
      for (int group_id = 0; group_id < 2; group_id++) begin
        for (int s = 0; s < rapt_pkg::DispatchWidth; s++) begin
          u = make_alu_uop(
              XLEN'(32'h8010_0000 + 4 * (group_id * rapt_pkg::DispatchWidth + s)),
              32'h0010_0093,
              5'(s + 1)
          );
          u.imm = 32'(32'habc0_0000 + group_id * rapt_pkg::DispatchWidth + s);
          rnu_rou.slot[s] = '0;
          rnu_rou.slot[s].uop = u;
          rnu_rou.slot[s].pnpc = rnu_rou.slot[s].uop.pc + XLEN'(rnu_rou.slot[s].uop.c ? 2 : 4);
          rnu_rou.slot[s].prd = PLEN'(33 + s);
          rnu_rou.valid[s] = 1'b1;
        end
        #1;
        for (int s = 0; s < rapt_pkg::DispatchWidth; s++)
        check(rnu_rou.ready[s], "burst enqueue not ready");
        tick(1);
        for (int s = 0; s < rapt_pkg::DispatchWidth; s++) rnu_rou.valid[s] = 1'b0;
        tick(1);
      end
      tick(3);
      check($countones(dut_rou.rob_dispatch_pending) == 2 * rapt_pkg::DispatchWidth,
            "blocked payload owners were lost");
      for (int s = 0; s < rapt_pkg::DispatchWidth; s++) dispatch_ready[s] = 1'b1;
      fired  = 0;
      cycles = 0;
      while (fired < 2 * rapt_pkg::DispatchWidth && cycles < 4) begin
        #1;
        for (int s = 0; s < rapt_pkg::DispatchWidth; s++) begin
          check(slot_fire(s), "registered payload stage lost full-width throughput");
          check(int'(dispatch[s].dest) == fired, "registered payload changed owner order");
          check(dispatch[s].uop.pc == XLEN'(32'h8010_0000 + 4 * fired),
                "registered PC owner mismatch");
          check(dispatch[s].uop.imm == 32'(32'habc0_0000 + fired),
                "registered immediate owner mismatch");
          fired++;
        end
        tick(1);
        cycles++;
      end
      check(fired == 2 * rapt_pkg::DispatchWidth && cycles == 2,
            "two payload beats did not sustain dispatch width");
      #1;
      check(!dispatch_valid[0], "accepted payload owner was offered twice");
      // Flush while stalled, then reuse slot zero with a different payload.
      reset_dut();
      for (int s = 0; s < rapt_pkg::DispatchWidth; s++) dispatch_ready[s] = 1'b0;
      buffer_one(make_alu_uop(32'h8011_0000, 32'h0010_0093, 5'd1), 6'd33, 6'd1, RobW'(0));
      tick(3);
      reset_dut();
      dispatch_one(make_alu_uop(32'h8012_0000, 32'h0010_0113, 5'd2), 6'd34, 6'd2, RobW'(0));
      check(dut_rou.rob_entry[0].state == ROB_EX, "warm reset payload slot reuse failed");
    end
  endtask
`endif


  // Job R: a completed CSR can leave csr_wen set across a warm reset.
  task automatic expect_csr_context_after_reset;
    rapt_pkg::uop_t u;
    begin
      reset_dut();
      u = make_alu_uop(XLEN'('h800c_0000), 32'h3000_1073, 5'd0);
      u.execute.sys.valid = 1'b1;
      u.imm = 32'h300;
      dispatch_one(u, '0, '0, RobW'(0));
      exu_rou.dest = RobW'(0);
      exu_rou.npc = u.pc + XLEN'(4);
      exu_rou.csr_wen = 1'b1;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      reset_dut();
      `RAPT_SVA_IMM(ROU_CONTEXT_STALE_CSR_SETUP, dut_rou.rob_entry[0].csr_wen)
      u = make_branch_uop(XLEN'('h800c_1000), 32'h1800_0063);
      u.imm = 32'(`RAPT_CSR_SATP___);
      dispatch_one(u, '0, '0, RobW'(0));
      exu_rou_c.dest = RobW'(0);
      exu_rou_c.npc = u.pc + XLEN'('h180);
      exu_rou_c.btaken = 1'b1;
      exu_rou_c.valid = 1'b1;
      tick(1);
      clear_writebacks();
      `RAPT_SVA_IMM(ROU_CONTEXT_STALE_CSR_RETAINED, dut_rou.rob_entry[0].csr_wen)
      `RAPT_SVA_IMM(ROU_CONTEXT_ORIGINAL_IMMEDIATE_CLASS, dut_rou.fetch_uop_changes(RobW'(0)))
      tick(1);
      `RAPT_SVA_IMM(ROU_CONTEXT_ORIGINAL_FLUSH, !rou_cmu.fetch_context_stable)
    end
  endtask
  // end Job R

  initial begin
`ifndef RAPT_TEST_FENCE_COMMIT
    if (rapt_pkg::CommitWidth < 2) fail("tb_rou_dual_commit requires commit width >= 2");
`endif

`ifdef RAPT_TEST_UOP_COMPACT
    init_inputs();
    expect_checkpoint_direction_mismatch();
    expect_dual_checkpoint_capture();
    expect_correct_branch_releases_checkpoint();
    expect_oldest_exception_cause();
    $display("PASS: compact uop checkpoint targets and oldest exception RV%0d", XLEN);
    $finish;
`elsif RAPT_TEST_PAYLOAD_BOUNDARY
    init_inputs();
    expect_registered_payload_bursts();
    expect_cross_domain_dispatch_bypass();
    expect_dispatch_edge_writeback_merge();
    $display(
        "PASS: registered payload identity, carry/resident, stalls, reset/reuse, full-width and edge wake XLEN=%0d",
        XLEN);
    $finish;
`elsif RAPT_TEST_EARLY_RECOVERY
    init_inputs();
    expect_registered_recovery_fence();
    expect_recovery_trap_priority();
    $display(
        "PASS: XLEN=%0d early fetch retirement, nested recovery, older/younger faults, interrupt",
        XLEN);
    $finish;
`elsif RAPT_TEST_DRAIN_HANDSHAKE
    run_drain_handshake_tests();
    $finish;
`elsif RAPT_TEST_FENCE_COMMIT
    run_fence_commit_tests();
    $finish;
`elsif RAPT_TEST_EXCEPTION_RD
    run_exception_rd();
    $finish;
`elsif RAPT_TEST_FP_OOO
    run_fp_ooo();
    $finish;
`elsif RAPT_TEST_FP_IRQ_BOUNDARY
    run_fp_irq_boundary();
    $finish;
`elsif RAPT_TEST_RETIRE_COUNT
    run_retire_count_tests();
    $finish;
`elsif RAPT_TEST_ATOMIC_REPLAY
    run_atomic_replay();
    $finish;
`else
    init_inputs();
    expect_debug_halt_discards_queued_operands();
    expect_debug_halt_orders_clean();
    expect_precise_debug();
    expect_basic_dual_commit();
    expect_serial_handoff();
    expect_slot0_store_blocks_dual();
    expect_jalr_with_follower();
    expect_slot1_branch_flush();
    expect_checkpoint_direction_mismatch();
    expect_dual_checkpoint_capture();
    expect_correct_branch_releases_checkpoint();
    expect_cross_domain_dispatch_bypass();
    expect_dispatch_edge_writeback_merge();
    expect_recovery_announcement_warm_reset();
    expect_registered_recovery_fence();
    expect_recovery_identity_reuse();
    expect_stale_generation_is_rejected();
    expect_rob_wrap_reuse_and_sret();
    expect_oldest_exception_cause();
    expect_single_csr_payload();
    // Job R: preserve the original immediate classification across warm reset.
    expect_csr_context_after_reset();
    // end Job R
    expect_stale_csr_wen_is_not_exposed();
    expect_full_width_retirement();
    expect_cbo_zero_commit_with_resident_sq();
    expect_cbo_maintenance();
    expect_bus_error_interrupt();

    if (CheckOperandIndependence) begin
      check(paired_dispatches > 100 && paired_commits > 100 && paired_ready_operands > 100,
            "insufficient paired ROU lifecycle coverage");
      $display("PASS: paired ROU dispatches=%0d commits=%0d ready_operands=%0d XLEN=%0d",
               paired_dispatches, paired_commits, paired_ready_operands, XLEN);
    end
    $display(
        "PASS: ROU buffered dispatch bypass/edge merge, dual commit, recovery fence, generation guard, wrap/reuse, CSR gating, SRET, and full-width persistent metadata (XLEN=%0d)",
        XLEN);
    $finish;
`endif
  end
endmodule
