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
      completion[p].fp_prd = completion_owner.fp_prd[completion_stimulus[p].dest];
      completion[p].rd = completion_owner.rd[completion_stimulus[p].dest];
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
      if (p == 4) begin
        completion[p] = fp_irq_wb;
        completion[p].valid = fp_irq_wb.valid && fp_irq_accept;
        completion[p].fp_prd = completion_owner.fp_prd[fp_irq_wb.dest];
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
  fp_sources_t fp_read_source, fp_dispatch_source[DispatchWidth];
  logic [2:0] fp_read_ready;
  logic [2:0][63:0] n1_read_value;
`ifndef RAPT_TEST_FP_IRQ_COMPOSE
  assign fp_read_source = '0;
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

`ifdef RAPT_TEST_FP_REWIND
  localparam bit CheckpointHit = 1'b1;
  // ---- inlined from tb_rou_fp_rewind.svh ----
  // Hold the oldest FP writer in EX while a younger branch resolves. The wrong
  // path has already completed two floating-point writes, including a WAW to f0.
  task automatic rewind_offer(input int lane, input uop_t u, input int owner);
    rnu_rou.slot[lane] = '0;
    rnu_rou.slot[lane].uop = u;
    rnu_rou.slot[lane].pnpc = u.pc + XLEN'(4);
    rnu_rou.checkpoint_valid[lane] = u.execute.branch.conditional;
    rnu_rou.checkpoint[lane] = branch_checkpoint_t'(owner);
    rnu_rou.valid[lane] = 1'b1;
  endtask

  function automatic uop_t rewind_fp(input int owner, rd, rs1);
    uop_t u;
    u = '0;
    u.pc = XLEN'('h80000000 + 4 * owner);
    u.inst = 32'h02000053;
    u.imm = u.inst;
    u.execute.fp.valid = 1'b1;
    u.execute.fp.op = `RAPT_FP_OP_FADD_D;
    u.execute.fp.rd = 5'(rd);
    u.execute.fp.rs1 = 5'(rs1);
    u.schedule = schedule_uop(u);
    return u;
  endfunction

  task automatic rewind_complete(input int owner, input logic [63:0] data, input bit inexact,
                                 input logic [XLEN-1:0] npc);
    exu_rou.dest = RobW'(owner);
    exu_rou.npc = npc;
    exu_rou.fp_wen = 1'b1;
    exu_rou.fp_result = data;
    exu_rou.fp_flags_valid = inexact;
    exu_rou.fp_flags = 5'(inexact);
    exu_rou.valid = 1'b1;
    tick(1);
    clear_writebacks();
    exu_rou.fp_flags_valid = 1'b0;
    exu_rou.fp_wen = 1'b0;
  endtask

  task automatic run_fp_rewind;
    fp_phys_t survivor, reclaimed;
    uop_t branch;
    localparam logic [63:0] Boxed = 64'hffffffff3f800001;
    init_inputs();
    reset = 1;
    tick(3);
    reset = 0;
    branch = make_branch_uop('h80000004, 'h00000863);
    rewind_offer(0, rewind_fp(0, 0, 0), 0);
    rewind_offer(1, branch, 1);
    #1;
    check(rnu_rou.ready[0] && rnu_rou.ready[1], "branch and older f0 writer did not allocate");
    tick(1);
    survivor = dut_rou.fp_registers.map_q[0];
    rewind_offer(0, rewind_fp(2, 0, 0), 2);
    rewind_offer(1, rewind_fp(3, 31, 0), 3);
    #1;
    check(rnu_rou.ready[0] && rnu_rou.ready[1], "younger FP pair did not allocate");
    tick(1);
    reclaimed = dut_rou.fp_registers.map_q[0];
    rnu_rou.valid[0] = 0;
    rnu_rou.valid[1] = 0;
    rewind_complete(2, 64'hdeadbeef12345678, 1, 'h8000000c);
    rewind_complete(3, 64'h7ff8000000000001, 1, 'h80000010);
    check(dut_rou.rob_entry[2].state == ROB_WB && dut_rou.rob_entry[3].state == ROB_WB,
          "wrong-path FP writes never reached WB");
    exu_rou.dest = 1;
    exu_rou.npc = 'h80000020;
    exu_rou.btaken = 1;
    exu_rou.valid = 1;
    tick(1);
    clear_writebacks();
    #1;
    check(recovery.fast_rewind && recovery.owner == 1 && !cmu_bcast.flush_pipe,
          "branch with younger FP writers did not fast rewind");
    check(dut_rou.rob_entry[0].state == ROB_EX && !rou_csr.fp_dirty,
          "recovery waited for the head or dirtied FS");
    tick(1);
    check(dut_rou.rob_tail == 2 && dut_rou.rob_entry_busy == 'h3, "incorrect surviving ROB prefix");
    for (int r = 0; r < 32; r++) begin
      check(dut_rou.fp_registers.map_q[r] == (r == 0 ? survivor : fp_phys_t'(r)),
            "restored FP RAT differs from the branch prefix");
      check(dut_rou.fp_registers.architectural[r] == 0, "squashed FP data became architectural");
    end
    rewind_offer(0, rewind_fp(8, 7, 0), 2);
    #1;
    check(
        rnu_rou.ready[0] && fp_dispatch_source[0][0] == survivor
        && dispatch[0].fp_tag[0] == fp_wait_tag(
        survivor), "correct path did not depend on the surviving f0 writer");
    tick(1);
    rnu_rou.valid[0] = 0;
    check(dut_rou.fp_registers.map_q[7] == reclaimed, "wrong-path physical name was not reclaimed");
    force_stale_generation = 1;
    rewind_complete(2, '1, 1, 'h80000024);
    force_stale_generation = 0;
    check(dut_rou.rob_entry[2].state == ROB_EX, "squashed completion woke the reused ROB owner");
    rewind_complete(0, Boxed, 0, 'h80000004);
    check(rou_csr.fp_dirty && !rou_csr.fp_flags_valid, "surviving FP commit did not dirty FS");
    tick(1);
    rewind_complete(2, 64'h400921fb54442d18, 0, 'h80000024);
    tick(3);
    check(
        dut_rou.rob_empty && dut_rou.fp_registers.architectural[0] == Boxed
        && dut_rou.fp_registers.architectural[7] == 64'h400921fb54442d18
        && dut_rou.fp_registers.architectural[31] == 0,
        "incorrect architectural FP state");
    $display("PASS: fast FP rewind before head completion, exact RAT, FS, reuse and FLEN=64");
  endtask
`else
  localparam bit CheckpointHit = 1'b0;
`endif
  rapt_rou #(
`ifdef RAPT_TEST_FP_REWIND
      .DirectRenameInput(1'b1),
      .DirectDispatch(1'b1),
      .FastBranchRewind(1'b1),
`endif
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
      .fp_read_source,
      .fp_dispatch_source,
      .operand_read_value(n1_read_value),
      .fp_read_ready,
      .early_branch('0),
      .checkpoint_restore_hit_i(CheckpointHit),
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
  // ---- inlined from tb_rou_recovery_events.svh ----
  // Independent boundary scoreboard for the registered ROU observer. Allocation
  // is sampled at the UOQ->ROB ownership edge; execution-domain steering is a
  // later event and must not create a second control-flow identity.
  bit cf_identity[`RAPT_ROB_SIZE];
  always @(posedge clock) begin
    automatic logic [4:0] expected[`RAPT_ROB_SIZE] = '{default:'0};
    automatic bit head_busy = !reset && dut_rou.rob_entry_busy[dut_rou.h0];
    automatic bit head_waiting = head_busy && dut_rou.rob_entry[dut_rou.h0].state != rapt_pkg::ROB_WB;
    automatic int unsigned head_domain = reset ? 0 : int'(dut_rou.uop_pl[dut_rou.h0].schedule.domain);
    if (reset) cf_identity = '{default: 0};
    else begin
      if (!cmu_bcast.flush_pipe) begin
        for (int p = 0; p < rapt_pkg::CompletionPorts; p++)
        if (completion[p].valid && completion[p].updates.control_flow
          && completion_owner.live[completion[p].dest]
          && completion_owner.executing[completion[p].dest]
          && completion[p].generation == completion_owner.generation[completion[p].dest]
          && completion[p].prd == completion_owner.prd[completion[p].dest]
          && completion[p].rd == completion_owner.rd[completion[p].dest]
          && cf_identity[completion[p].dest]) begin
          expected[completion[p].dest] |= 5'(rapt_pkg::CfResolve);
          if (dut_rou.completion_mispredict[p] && !completion[p].trap)
            expected[completion[p].dest] |= 5'(rapt_pkg::CfMispredict);
        end
        for (int s = 0; s < rapt_pkg::DispatchWidth; s++)
        if (dut_rou.deq_fire[s]) begin
          automatic int destination = int'(dut_rou.rob_alloc[s]);
          automatic int source = int'(dut_rou.deq_index[s]);
          cf_identity[destination] = dut_rou.uoq_uops[source].execute.branch.conditional
            || dut_rou.uoq_uops[source].execute.branch.jump
            || dut_rou.uoq_uops[source].execute.branch.indirect;
          if (cf_identity[destination]) expected[destination] |= 5'(rapt_pkg::CfAllocate);
        end
      end
      for (int c = 0; c < rapt_pkg::CommitWidth; c++)
      if (rou_cmu.slot[c].valid) begin
        if (rou_cmu.slot[c].ben || rou_cmu.slot[c].jen || rou_cmu.slot[c].jren) begin
          expected[dut_rou.commit_index[c]] |= 5'(rapt_pkg::CfRetire);
          if (rou_cmu.slot[c].trap) expected[dut_rou.commit_index[c]] |= 5'(rapt_pkg::CfTrap);
        end
        cf_identity[dut_rou.commit_index[c]] = 0;
      end
      if (cmu_bcast.flush_pipe) cf_identity = '{default: 0};
    end
    #1;
    assert (dut_rou.pmu_cf_head_busy == head_busy && dut_rou.pmu_cf_head_waiting == head_waiting
      && dut_rou.pmu_cf_head_domain == head_domain)
    else $fatal(1, "ROB head observation lost edge alignment");
    for (int e = 0; e < `RAPT_ROB_SIZE; e++)
    assert (dut_rou.pmu_cf_events[e] == expected[e])
    else
      $fatal(
          1,
          "ROB lifecycle event mismatch at entry %0d: got %0h expected %0h",
          e,
          dut_rou.pmu_cf_events[e],
          expected[e]
      );
  end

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
  // ---- inlined from tb_rou_atomic_replay.svh ----
  // Actual ROU + CMU + SQ. Execution and coherent-memory peer are modeled;
  // unlike the standalone IOQ diagnostic, check real architectural retirement.
  lsu_pipe_if replay_pipe ();
  lsu_l1d_if replay_l1d ();
  pmp_state_if pmp_state ();
  logic replay_sq_full, replay_acquire;
  logic [XLEN-1:0] replay_data, replay_flag;
  logic replay_young_retired;
  logic [XLEN-1:0] replay_retired_value, replay_watch_pc;
  logic [XLEN-1:0] replay_prf[1<<PLEN]; // fixture physical register scoreboard
  rapt_pkg::mem_context_t replay_context;
  assign replay_context = '{mmu_en: csr_bcast.dmmu_en,
    eff_priv: (csr_bcast.priv == `RAPT_PRIV_M && csr_bcast.mprv) ? csr_bcast.mpp : csr_bcast.priv,
    sum: csr_bcast.sum, mxr: csr_bcast.mxr, pbmte: csr_bcast.menvcfg_pbmte,
    asid: csr_bcast.satp_asid, version: 8'd0};
  assign replay_pipe.rcontext = replay_context;
  assign replay_pipe.rpmm = csr_bcast.data_pmm;
  assign replay_pipe.rpmm_sext = csr_bcast.data_pmm_sext;
  assign replay_pipe.rcontext_b = replay_context;
  `include "tb_pmp_state_defaults.svh"
rapt_lsu_sq #(
      .SQ_SIZE(4)
  ) replay_sq (
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .lsu_l1d(replay_l1d),
      .exu_lsu(replay_pipe),
      .exu_ioq_bcast(completion[3]),
      .completion_accept(1'b1),
      .sq_forward_pending(completion[3].valid && completion[3].wen),
      .sq_handoff_alu(completion[3].alu[4:0]),
      .sq_acquire(replay_acquire),
      .sq_atomic(1'b1),
      .sq_waddr_hi('0),
      .sq_waddr_third('0),
      .sq_wpbmt('0),
      .sq_context(replay_context),
      .rou_lsu(rou_lsu),
      .csr_bcast(csr_bcast),
      .pmp_state(pmp_state),
      .pmu_sq_full(replay_sq_full)
  );
  always @(posedge clock)
    if (!reset) begin
      for (int p = 0; p < rapt_pkg::CompletionPorts; p++)
      if (completion[p].valid && completion[p].prd != 0)
        replay_prf[completion[p].prd] = completion[p].result;
      if (replay_l1d.wvalid && replay_l1d.wready) replay_flag = replay_l1d.wdata;
      for (int c = 0; c < rapt_pkg::CommitWidth; c++)
      if (rou_cmu.slot[c].valid && rou_cmu.slot[c].pc == replay_watch_pc) begin
        replay_young_retired=1;
        replay_retired_value=replay_prf[rou_cmu.slot[c].prd];
      end
    end

  task automatic replay_case(input bit aq);
    rapt_pkg::uop_t atomic_u, young_u;
    bit issued_completion;
    logic [XLEN-1:0] peer_flag;
    begin
      replay_pipe.rvalid=0;
      replay_pipe.raddr=0;
      replay_pipe.ralu=`RAPT_ALU_LW__;
      replay_pipe.atomic_lock=0;
      replay_pipe.atomic_release=0;
      replay_pipe.ordered=1;
      replay_pipe.pc=XLEN'('h80000004);
      replay_pipe.rvalid_b=0;
      replay_pipe.raddr_b=0;
      replay_pipe.ralu_b=0;
      replay_pipe.fp_rdata64_req=0;
      replay_l1d.rdata=0;
      replay_l1d.rready=1;
      replay_l1d.rretry=0;
      replay_l1d.rmiss=0;
      replay_l1d.miss_wake=0;
      replay_l1d.trap=0;
      replay_l1d.cause=0;
      replay_l1d.difftest_skip=0;
`ifdef RAPT_H_EXTENSION
      replay_l1d.rpbmt=0;
      replay_l1d.gpaddr=0;
      replay_l1d.gptw=0;
`endif
      replay_l1d.rdata_b=0;
      replay_l1d.rready_b=0;
      replay_l1d.wready=0;
      replay_l1d.werr=0;
      replay_acquire=0;
      replay_watch_pc=XLEN'('h80000004);
      replay_flag=0;
      replay_data=0;
      replay_young_retired=0;
      replay_retired_value='1;
      init_pmp_state_defaults(0);
      reset_dut();
      csr_bcast.dmmu_en=0;
      atomic_u=make_store_uop(XLEN'('h80000000),32'h001022af | (32'(aq)<<26));
      atomic_u.execute.memory.atomic=1;
      atomic_u.execute.memory.load=1;
      atomic_u.execute.int_op.alu=`RAPT_ATO_ADD_;
      atomic_u.execute.int_op.word=1;
      atomic_u.rd=5;
      young_u=make_alu_uop(XLEN'('h80000004),32'h00002303,6);
      young_u.execute.memory.load=1;
      young_u.execute.int_op.alu=`RAPT_ALU_LW__;
      dispatch_one(atomic_u, PLEN'(40), '0, RobW'(0));
      dispatch_one(young_u, PLEN'(41), '0, RobW'(1));
      // Speculative younger load has already returned old data. It must be
      // discarded by real atomic commit, not counted as an architectural bug.
      exu_ioq_bcast.dest=RobW'(1);
      exu_ioq_bcast.npc=young_u.pc + $bits(young_u.pc)'(young_u.c ? 2 : 4);
      exu_ioq_bcast.result=0;
      exu_ioq_bcast.wen=0;
      exu_ioq_bcast.valid=1;
      tick(1);
      clear_writebacks();
      check(!commit_fire, "young result bypassed incomplete atomic");
      replay_acquire=aq;
      exu_ioq_bcast.dest=RobW'(0);
      exu_ioq_bcast.npc=atomic_u.pc + $bits(atomic_u.pc)'(atomic_u.c ? 2 : 4);
      exu_ioq_bcast.result=0;
      exu_ioq_bcast.wen=1;
      exu_ioq_bcast.valid=1;
      exu_ioq_bcast.tval=XLEN'('h80002000);
      exu_ioq_bcast.sq_waddr=XLEN'('h80002000);
      exu_ioq_bcast.sq_wdata=1;
      exu_ioq_bcast.alu=6'(`RAPT_SW_WSTRB);
      tick(1);
      clear_writebacks();
      check(commit_fire && rou_cmu.slot[0].valid && !rou_cmu.slot[1].valid,
            "atomic did not terminate retirement prefix");
      check(cmu_bcast.flush_pipe && rou_lsu.store && !rou_lsu.sq_empty,
            "atomic commit did not flush with resident store");
      check(rou_cmu.slot[0].atomic && cmu_bcast.atomic_retired,
            "ROU/CMU lost nontrapping atomic retirement identity");
      tick(1);
      tick(3);
      check(!replay_young_retired, "pre-flush young value retired");
      check(replay_sq.sq_committed[0] && replay_sq.sq_valid[0] && replay_flag == 0,
            "atomic store did not survive commit+flush while write response delayed");
      $display("REPLAY CHECK aq=%0d old young completion discarded, atomic store pending", aq);
      // Refetched younger load: new allocation/generation, real SQ data path.
      dispatch_one(young_u, PLEN'(41), '0, RobW'(0));
      replay_pipe.rvalid=1;
      replay_pipe.raddr=XLEN'('h80001000);
      replay_acquire=0;
      exu_ioq_bcast.wen=0;
      issued_completion=0;
      peer_flag='1;
      for (int cycle = 0; cycle < 20; cycle++) begin
        if (cycle == 5) begin
          // Peer: W(data)=1; full ordering; R(flag). With local AMO.aq before
          // R(data), both reads zero form the forbidden store-buffering cycle.
          replay_data=1;
          peer_flag=replay_flag;
        end
        replay_l1d.rdata=replay_data;
        replay_l1d.wready=cycle==6;
        #1;
        if (replay_pipe.rvalid && replay_pipe.rready && !issued_completion) begin
          exu_ioq_bcast.dest=RobW'(0);
          exu_ioq_bcast.npc=young_u.pc + $bits(young_u.pc)'(young_u.c ? 2 : 4);
          exu_ioq_bcast.result=replay_pipe.rdata;
          exu_ioq_bcast.valid=1;
          issued_completion=1;
        end
        tick(1);
        clear_writebacks();
        if (issued_completion) replay_pipe.rvalid = 0;
      end
      check(replay_young_retired && rou_lsu.sq_empty && replay_flag == 1,
            "replay/drain did not finish");
      $display("ARCH OBSERVE aq=%0d local_data=%0d peer_flag=%0d", aq, replay_retired_value,
               peer_flag);
      if (aq)
        check(!(replay_retired_value == 0 && peer_flag == 0),
              "AMO.aq replayed load retired before atomic store visibility");
    end
  endtask

`ifdef RAPT_TEST_FENCE_REPLAY
  // ---- inlined from tb_rou_fence_replay.svh ----
  // Composed ordering policy check: execution and memory responders modeled.
  // FENCE.TSO currently uses a permitted stronger full RW barrier. Its store ->
  // load check below tests that implementation policy, not a TSO requirement.
  task automatic fence_replay_case(input int kind, input bit predecessor_store);
    rapt_pkg::uop_t older_u, fence_u, young_u;
    logic [31:0] encoding;
    bit saw_fence, saw_dispatch;
    begin
      replay_pipe.rvalid=0;
      replay_pipe.raddr=0;
      replay_pipe.ralu=`RAPT_ALU_LW__;
      replay_pipe.atomic_lock=0;
      replay_pipe.atomic_release=0;
      replay_pipe.ordered=1;
      replay_pipe.pc=XLEN'('h80000008);
      replay_pipe.rvalid_b=0;
      replay_pipe.raddr_b=0;
      replay_pipe.ralu_b=0;
      replay_pipe.fp_rdata64_req=0;
      replay_l1d.rdata=0;
      replay_l1d.rready=1;
      replay_l1d.trap=0;
      replay_l1d.rretry = 0;
      replay_l1d.rmiss = 0;
      replay_l1d.miss_wake = 0;
      replay_l1d.cause=0;
      replay_l1d.difftest_skip=0;
      replay_l1d.rdata_b=0;
      replay_l1d.rready_b=0;
      replay_l1d.wready=0;
      replay_l1d.werr=0;
      replay_acquire=0;
      replay_watch_pc=XLEN'('h80000008);
      replay_flag=0;
      replay_data=0;
      replay_young_retired=0;
      replay_retired_value='1;
      init_pmp_state_defaults(0);
      reset_dut();
      csr_bcast.dmmu_en=0;
      encoding=kind==0 ? 32'h0330000f : kind==1 ? 32'h8330000f : 32'h0ff0000f;
      older_u=predecessor_store ? make_store_uop(XLEN'('h80000000),32'h00102023)
                             : make_alu_uop(XLEN'('h80000000),32'h00002283,5);
      if (!predecessor_store) older_u.execute.memory.load = 1;
      fence_u=make_alu_uop(XLEN'('h80000004),encoding,0);
      fence_u.execute.sys.valid=1; // actual FENCE decode: no TLB/cache maintenance bits
      fence_u.execute.sys.kind=rapt_pkg::SYS_FENCE;  // decode classifies the ordering fence
      young_u=make_alu_uop(XLEN'('h80000008),32'h00002303,6);
      young_u.execute.memory.load=1;
      young_u.execute.int_op.alu=`RAPT_ALU_LW__;
      dispatch_one(older_u, PLEN'(40), '0, RobW'(0));
      // Hold the fence and its younger load in one rename group. The fence
      // waits for older retirement; its suffix must survive the ordering point.
      check(rapt_pkg::RenameWidth >= 2, "fence replay needs a two-lane rename group");
      rnu_rou.slot[0] = '0;
      rnu_rou.slot[0].uop = fence_u;
      rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
      rnu_rou.slot[1] = '0;
      rnu_rou.slot[1].uop = young_u;
      rnu_rou.slot[1].pnpc = rnu_rou.slot[1].uop.pc + XLEN'(rnu_rou.slot[1].uop.c ? 2 : 4);
      rnu_rou.slot[1].prd = PLEN'(41);
      rnu_rou.valid[0] = 1;
      rnu_rou.valid[1] = 1;
      #1;
      check(rnu_rou.ready[0] && rnu_rou.ready[1], "fence group enqueue rejected");
      tick(1);
      rnu_rou.valid[0] = 0;
      rnu_rou.valid[1] = 0;
      repeat (5) begin
        check(!commit_fire && !cmu_bcast.flush_pipe && !dispatch_valid[0],
              "fence or younger work bypassed incomplete predecessor");
        tick(1);
      end
      // The peer's new data precedes the older read response/store visibility.
      replay_data=1;
      exu_ioq_bcast.dest=RobW'(0);
      exu_ioq_bcast.npc=older_u.pc + $bits(older_u.pc)'(older_u.c ? 2 : 4);
      exu_ioq_bcast.result=1;
      exu_ioq_bcast.valid=1;
      exu_ioq_bcast.wen=predecessor_store;
      exu_ioq_bcast.tval=XLEN'('h80002000);
      exu_ioq_bcast.sq_waddr=XLEN'('h80002000);
      exu_ioq_bcast.sq_wdata=1;
      exu_ioq_bcast.alu=6'(`RAPT_SW_WSTRB);
      tick(1);
      clear_writebacks();
      check(commit_fire && rou_cmu.slot[0].pc == older_u.pc, "older operation failed to retire");
      tick(1);
      saw_dispatch = 0;
      // Observe real fence dispatch, then provide its modeled ALU completion.
      repeat (8) begin
        if (dispatch_valid[0]) begin
          check(dispatch[0].uop.pc == fence_u.pc && !saw_dispatch,
                "young work dispatched past fence");
          saw_dispatch = 1;
          tick(1);
          exu_rou.dest=RobW'(1);
          exu_rou.npc=fence_u.pc + $bits(fence_u.pc)'(fence_u.c ? 2 : 4);
          exu_rou.valid=1;
          tick(1);
          clear_writebacks();
        end
        if (!saw_dispatch) tick(1);
      end
      check(saw_dispatch, "fence failed to dispatch after older retirement");
      if (predecessor_store) begin
        repeat (5) begin
          check(!commit_fire && !rou_lsu.sq_empty && !dispatch_valid[0],
                "fence/young work bypassed pending store response");
          tick(1);
        end
        check(replay_l1d.wvalid && replay_flag == 0, "delayed store did not reach responder");
        replay_l1d.wready = 1;
        tick(1);
        replay_l1d.wready = 0;
      end
      saw_fence = 0;
      saw_dispatch = 0;
      repeat (8) begin
        if (commit_fire) begin
          check(rou_cmu.slot[0].pc == fence_u.pc && !rou_cmu.slot[1].valid,
                "fence did not retire alone");
          check(!cmu_bcast.flush_pipe && rou_lsu.sq_empty, "fence failed to drain cleanly");
          saw_fence = 1;
        end
        if (dispatch_valid[0]) begin
          check(saw_fence && !saw_dispatch && dispatch[0].uop.pc == young_u.pc,
                "younger load crossed its fence or dispatched twice");
          saw_dispatch = 1;
        end
        tick(1);
      end
      check(saw_fence && saw_dispatch && !replay_young_retired, "queued load lost after fence");
      replay_pipe.rvalid=1;
      replay_pipe.raddr=XLEN'('h80001000);
      replay_l1d.rdata=replay_data;
      #1;
      check(replay_pipe.rready, "refetched load blocked after fence");
      exu_ioq_bcast.dest=RobW'(2);
      exu_ioq_bcast.npc=young_u.pc + $bits(young_u.pc)'(young_u.c ? 2 : 4);
      exu_ioq_bcast.result=replay_pipe.rdata;
      exu_ioq_bcast.wen=0;
      exu_ioq_bcast.valid=1;
      tick(1);
      clear_writebacks();
      replay_pipe.rvalid = 0;
      tick(3);
      check(replay_young_retired && replay_retired_value == 1, "stale value retired across fence");
      $display("PASS FENCE REPLAY encoding=%h predecessor_store=%0d XLEN=%0d", encoding,
               predecessor_store, XLEN);
    end
  endtask

  // Hold the write response to make forwarding from this resident observable.
  task automatic local_csr_forward;
    rapt_pkg::uop_t u;
    reset_dut();
    init_pmp_state_defaults(1);
    replay_l1d.wready = 0;
    replay_acquire = 0;
    u = make_store_uop('h8000_0000, 32'h0010_2023);
    dispatch_one(u, '0, '0, RobW'(0));
    exu_ioq_bcast.dest = 0;
    exu_ioq_bcast.npc = u.pc + 4;
    exu_ioq_bcast.wen = 1;
    exu_ioq_bcast.valid = 1;
    exu_ioq_bcast.tval = 'h8000_1000;
    exu_ioq_bcast.sq_waddr = 'h8000_1000;
    exu_ioq_bcast.sq_wdata = 123;
    exu_ioq_bcast.alu = 6'(`RAPT_SW_WSTRB);
    tick(1);
    clear_writebacks();
    tick(1);
    for (int n = 1; n <= 2; n++) begin
      u = make_alu_uop('h8000_0000 + 4*n, n == 1 ? 32'h1402_1273 : 32'hc010_22f3, 5'd0);
      u.execute.sys.valid = n == 1;
      u.execute.sys.csr_csw = n == 1 ? 3'b001 : 3'b010;
      u.imm = n == 1 ? 32'h4140 : 32'hc01;
      dispatch_one(u, '0, '0, RobW'(n));
      exu_rou.csr_wen = n == 1;
      writeback_alu_one(RobW'(n), u.pc + 4);
      check(commit_fire && !cmu_bcast.flush_pipe && !cmu_bcast.mem_context_invalidate,
            "scratch write or time read changed data context");
      tick(1);
    end
    replay_pipe.raddr = 'h8000_1000;
    replay_pipe.rvalid = 1;
    #1;
    check(
        replay_sq.fwd_hit && replay_pipe.rready && replay_pipe.rdata == 123
        && !replay_l1d.rvalid && !rou_lsu.sq_empty,
        "same-address load lost SQ forwarding");
    replay_pipe.rvalid = 0;
  endtask
`endif

  task automatic run_atomic_replay;
    begin
`ifdef RAPT_TEST_FENCE_REPLAY
      for (int kind = 0; kind < 3; kind++) begin
        fence_replay_case(kind, 0);
        fence_replay_case(kind, 1);
      end
`else
      replay_case(0);
      replay_case(1);
`endif
`ifdef RAPT_TEST_FENCE_REPLAY
      local_csr_forward();
      $display("PASS: fence admission, drain, resume and CSR forwarding XLEN=%0d", XLEN);
`else
      $display("PASS: atomic commit replay and SQ visibility XLEN=%0d", XLEN);
`endif
    end
  endtask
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
      rnu_rou.checkpoint_valid[0] = u.execute.branch.conditional || u.execute.branch.indirect;
      rnu_rou.checkpoint[0] = rapt_pkg::branch_checkpoint_t'(expected_dest);
      rnu_rou.valid[0] = 1'b1;
      #1;
      check(rnu_rou.ready[0], "ROU rejected enqueue unexpectedly");
      tick(1);
      rnu_rou.valid[0] = 1'b0;
      #1;
      if (rnu_rou.checkpoint_valid[0]) begin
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
      rnu_rou.checkpoint_valid[0] = u.execute.branch.conditional || u.execute.branch.indirect;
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

  task automatic expect_youngest_jal;
    rapt_pkg::uop_t jump;
    reset_dut();
    jump = make_alu_uop(32'h8000_2030, 32'hff1f_f06f, '0);
    jump.execute.branch.jump = 1;
    jump.imm = -16;
    dispatch_one(jump, '0, '0, RobW'(0));
    exu_rou.dest = 0;
    exu_rou.npc = 'h8000_2020;
    exu_rou.btaken = 1;
    exu_rou.valid = 1;
    #1;
    check(!checkpoint_release.valid[0] && !recovery.pending, "direct JAL released a checkpoint");
    tick(1);
    clear_writebacks();
    #1;
    check(rou_cmu.slot[0].valid && rou_cmu.slot[0].npc == XLEN'('h8000_2020) && !rou_cmu.flush_pipe,
          "youngest direct JAL lost its signed target");
  endtask

  task automatic expect_store_marks;
    logic [XLEN-1:0] pc, address;
    int marks;
    marks = CommitWidth >= 4 ? 2 : 1;
    reset_dut();
    tb_sq_ready = 0;
    for (int i = 0; i < 3; i++) begin
      pc = XLEN'('h80001000 + 4 * i);
      dispatch_one(make_store_uop(pc, 32'h0020_a023), '0, '0, RobW'(i));
    end
    for (int i = 0; i < 3; i++) begin
      address = XLEN'('h80002000 + 4*i);
      exu_ioq_bcast.npc = XLEN'('h80001004 + 4*i);
      exu_ioq_bcast.dest = RobW'(i);
      exu_ioq_bcast.wen = 1;
      exu_ioq_bcast.tval = address;
      exu_ioq_bcast.sq_waddr = address;
      exu_ioq_bcast.valid = 1;
      tick(1);
      clear_writebacks();
    end
    check(!rou_lsu.valid && !rou_lsu.second_store, "SQ stall retired a store");
    tb_sq_ready = 1;
    #1;
    check(dut_cmu.count == marks && rou_lsu.store && rou_lsu.dest == 0, "first store mark");
    check(rou_lsu.second_store == (marks == 2), "second store grant");
    if (marks == 2) begin
      check(rou_lsu.second_dest == 1 && rou_lsu.second_sq_vaddr == 'h80002004, "second owner");
    end
    tick(1);
    check(rou_lsu.store && int'(rou_lsu.dest) == marks, "store at next retirement boundary");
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

  task automatic expect_dual_branch_commit;
    rapt_pkg::uop_t br0, br1, br2, call_uop, ret_uop;
    rapt_pkg::tage_meta_t meta0, meta1;
    int expected_pair;
    expected_pair = (CommitWidth >= 4) ? 2 : 1;

    // 1) Two non-mispredicted conditional branches: co-retire on 4-wide, serialize on 2-wide.
    reset_dut();
    meta0 = rapt_pkg::tage_meta_t'('h5a);
    meta1 = rapt_pkg::tage_meta_t'('h3c);
    br0 = make_branch_uop(32'h8000_2200, 32'h0002_0863);
    br1 = make_branch_uop(32'h8000_2204, 32'h0002_1863);
    br2 = make_branch_uop(32'h8000_2208, 32'h0002_2863);
    rnu_rou.slot[0].tage_meta = meta0;
    dispatch_one(br0, '0, '0, RobW'(0));
    rnu_rou.slot[0].tage_meta = meta1;
    dispatch_one(br1, '0, '0, RobW'(1));
    rnu_rou.slot[0].tage_meta = '0;
    dispatch_one(br2, '0, '0, RobW'(2));

    // Resolve younger two branches first so all 3 are WB when slot 0 resolves.
    exu_rou.dest = RobW'(1);
    exu_rou.npc = XLEN'('h8000_2208);
    exu_rou.btaken = 1'b0;
    exu_rou.valid = 1'b1;
    exu_rou_b.dest = RobW'(2);
    exu_rou_b.npc = XLEN'('h8000_220c);
    exu_rou_b.btaken = 1'b0;
    exu_rou_b.valid = 1'b1;
    tick(1);
    clear_writebacks();
    exu_rou.dest = RobW'(0);
    exu_rou.npc = XLEN'('h8000_2204);
    exu_rou.btaken = 1'b0;
    exu_rou.valid = 1'b1;
    tick(1);
    clear_writebacks();
    #1;

    check(dut_cmu.count == expected_pair, "dual-branch retire count mismatch");
    if (CommitWidth >= 4) begin
      check(cmu_bcast.prior_ben && !cmu_bcast.prior_btaken, "missing prior branch broadcast");
      check(cmu_bcast.prior_rpc == XLEN'('h8000_2200) && cmu_bcast.prior_cpc == XLEN'('h8000_2204),
            "prior branch PC/target mismatch");
      check(cmu_bcast.prior_tage_meta == meta0, "prior TAGE metadata mismatch");
      check(cmu_bcast.ben && !cmu_bcast.btaken, "missing youngest branch broadcast");
      check(cmu_bcast.rpc == XLEN'('h8000_2204) && cmu_bcast.cpc == XLEN'('h8000_2208),
            "youngest branch PC/target mismatch");
      check(cmu_bcast.tage_meta == meta1, "youngest TAGE metadata mismatch");
      tick(1);
      #1;
      check(
          dut_cmu.count == 1 && cmu_bcast.ben && !cmu_bcast.prior_ben
            && cmu_bcast.rpc == XLEN'('h8000_2208),
          "third branch did not retire cleanly");
    end else begin
      check(!cmu_bcast.prior_ben && cmu_bcast.ben && cmu_bcast.rpc == XLEN'('h8000_2200),
            "2-wide commit unexpectedly retired two branches");
    end

    // 2) Two RAS ops (call + ret) must not co-retire because RAS has one commit port.
    reset_dut();
    call_uop = make_alu_uop(32'h8000_2300, 32'h0040_00ef, 5'd1);  // jal x1, +4
    call_uop.execute.branch.jump = 1'b1;
    ret_uop = make_alu_uop(32'h8000_2304, 32'h0000_8067, 5'd0);  // jalr x0, x1, 0
    ret_uop.execute.branch.jump = 1'b1;
    ret_uop.execute.branch.indirect = 1'b1;
    ret_uop.execute.branch.predicted_taken = 1'b1;
    dispatch_one(call_uop, 6'd33, 6'd1, RobW'(0));
    dispatch_one(ret_uop, '0, '0, RobW'(1));
    exu_rou.dest = RobW'(1);
    exu_rou.npc = XLEN'('h8000_2308);
    exu_rou.btaken = 1'b1;
    exu_rou.valid = 1'b1;
    tick(1);
    clear_writebacks();
    exu_rou.dest = RobW'(0);
    exu_rou.npc = XLEN'('h8000_2304);
    exu_rou.btaken = 1'b1;
    exu_rou.valid = 1'b1;
    tick(1);
    clear_writebacks();
    #1;
    check(dut_cmu.count == 1 && cmu_bcast.call && !cmu_bcast.prior_call && !cmu_bcast.ret,
          "two RAS ops must not co-retire in the same cycle");
    tick(1);
    #1;
    check(dut_cmu.count == 1 && cmu_bcast.ret && !cmu_bcast.call,
          "second RAS op did not retire on the next cycle");

    // 3) One RAS call + one conditional branch co-retire on 4-wide.
    if (CommitWidth >= 4) begin
      reset_dut();
      br1 = make_branch_uop(32'h8000_2304, 32'h0002_1863);
      dispatch_one(call_uop, 6'd33, 6'd1, RobW'(0));
      dispatch_one(br1, '0, '0, RobW'(1));
      exu_rou.dest = RobW'(1);
      exu_rou.npc = XLEN'('h8000_2308);
      exu_rou.btaken = 1'b0;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      exu_rou.dest = RobW'(0);
      exu_rou.npc = XLEN'('h8000_2304);
      exu_rou.btaken = 1'b1;
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(dut_cmu.count == 2 && cmu_bcast.prior_call && cmu_bcast.ben && !cmu_bcast.call,
            "call + conditional branch failed to co-retire on 4-wide");
    end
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

  // ---- inlined from tb_rou_cbo.svh ----
  // Exercise real ROU/CMU retirement: CBO metadata may only cause maintenance
  // after a successful, current-generation completion and older SQ drain.
  task automatic expect_cbo_maintenance;
    rapt_pkg::uop_t u, branch_u;
    logic [XLEN-1:0] va, pa;
    for (int op = 0; op < 3; op++) begin
      for (int fault = 0; fault < 2; fault++) begin
        reset_dut();
        va = XLEN'('h45678abd);
        pa = XLEN'('h81234abd);
        u = make_alu_uop(XLEN'('h80002000), (32'(op) << 20) | 32'h0000a00f, '0);
        u.execute.memory.store = 1;
        u.execute.sys.fence = 1;
        u.execute.sys.kind = op == 1 ? rapt_pkg::SYS_CBO_CLEAN : rapt_pkg::SYS_CBO_INVAL;
        dispatch_one(u, '0, '0, RobW'(0));
        tb_sq_empty = 0;
        // Rejected old generation must neither complete nor replace the VA.
        force_stale_generation = 1;
        exu_rou.dest = 0;
        exu_rou.npc = (u.pc + XLEN'(u.c ? 2 : 4));
        exu_rou.tval = ~va;
        exu_rou.valid = 1;
        tick(1);
        clear_writebacks();
        force_stale_generation = 0;
        check(!commit_fire && !cmu_bcast.cbo_inval && !cmu_bcast.fence_time,
              "stale CBO completion caused maintenance");
        exu_ioq_bcast.dest = 0;
        exu_ioq_bcast.npc = (u.pc + XLEN'(u.c ? 2 : 4));
        exu_ioq_bcast.tval = va;
        exu_ioq_bcast.wen = 0;
        exu_ioq_bcast.sq_waddr = pa;
        exu_ioq_bcast.trap = 1'(fault);
        exu_ioq_bcast.cause = XLEN'(`RAPT_CAUSE_STORE_PAGE_FAULT);
        exu_ioq_bcast.valid = 1;
        tick(1);
        clear_writebacks();
        // Check actual fault retirement, not only the stalled ROB entry.
        if (fault != 0) begin
          tb_sq_empty = 1;
          #1;
          check(commit_fire && rou_cmu.slot[0].trap && rou_cmu.flush_pipe,
                "faulting CBO did not reach trap retirement");
          check(
              !cmu_bcast.cbo_inval && !cmu_bcast.fence_time
            && !tb_writeback_cbo && !tb_writeback_clean,
              "faulting CBO caused maintenance");
        end else begin
          check(
              tb_writeback_cbo && !tb_writeback_clean
            && tb_writeback_cbo_invalidate == (op != 1)
            && tb_writeback_block == pa[XLEN-1:6],
              "precommit CBO lost physical block or maintenance kind");
          repeat (3) begin
            check(!commit_fire && !cmu_bcast.cbo_inval && !cmu_bcast.fence_time,
                  "CBO bypassed older SQ entries");
            tick(1);
          end
          tb_sq_empty = 1;
          #1;
          check(commit_fire && rou_cmu.flush_pipe, "CBO failed to retire after SQ drain");
          check(!cmu_bcast.fence_time && !cmu_bcast.fence_i, "CBO flushed cache/TLB globally");
          check(cmu_bcast.cbo_inval == (op != 1), "INVAL/FLUSH/CLEAN maintenance kind wrong");
          if (op != 1)
            check(cmu_bcast.cbo_block == pa[XLEN-1:6], "CBO lost accepted physical address");
        end
        tick(1);
        tick(3);
        check(!cmu_bcast.cbo_inval && !cmu_bcast.fence_time,
              "CBO maintenance repeated after retirement");
      end
    end
    reset_dut();
    branch_u = make_branch_uop(XLEN'('h80003000), 32'h00000863);
    u = make_alu_uop(XLEN'('h80003004), 32'h0020a00f, '0);
    u.execute.memory.store = 1;
    u.execute.sys.fence = 1;
    u.execute.sys.kind = rapt_pkg::SYS_CBO_INVAL;
    dispatch_one(branch_u, '0, '0, RobW'(0));
    // A serializing CBO stays queued until the older branch resolves. It
    // must be discarded by mispredict recovery before it can execute.
    rnu_rou.slot[0].uop = u;
    rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
    rnu_rou.checkpoint_valid[0] = 0;
    rnu_rou.valid[0] = 1;
    #1;
    check(rnu_rou.ready[0], "wrong-path CBO could not enter rename queue");
    tick(1);
    rnu_rou.valid[0] = 0;
    tick(1);
    check(!dispatch_valid[0] && !commit_fire && !cmu_bcast.cbo_inval,
          "younger CBO executed before unresolved branch");
    exu_rou.dest = 0;
    exu_rou.npc = XLEN'('h80003100);
    exu_rou.mispredict = 1;
    exu_rou.btaken = 1;
    exu_rou.valid = 1;
    tick(1);
    clear_writebacks();
    check(commit_fire && rou_cmu.flush_pipe && !cmu_bcast.cbo_inval,
          "wrong-path CBO initiated maintenance on branch retirement");
    tick(1);
    tick(4);
    check(!cmu_bcast.cbo_inval && !commit_fire, "wrong-path CBO survived flush");
    $display(
        "PASS: CBO retirement RV%0d INVAL/CLEAN/FLUSH, SQ drain, fault, wrong path and stale generation",
        XLEN);
  endtask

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
  // ---- inlined from tb_rou_retire_count.svh ----
  // Included by the real ROU fixture. ROB dequeue must still deliver exceptions,
  // while only successfully retired instructions contribute to minstret.
  task automatic run_retire_count_tests;
    rapt_pkg::uop_t u;
    logic [XLEN-1:0] pc;
    begin
      for (int kind = 0; kind < 7; kind++) begin
        reset_dut();
        pc=XLEN'(32'h80002000);
        u=kind>=1 && kind<=3 ? make_ecall_uop(pc)
          : make_alu_uop(pc,32'h00100093,5'd1);
        if (kind == 2 || kind == 3) begin
          u.execute.sys.ecall=0;
          u.execute.sys.ebreak=1;
          u.inst=32'h00100073;
          u.c=kind==3;

        end
        dispatch_one(u, PLEN'(33), PLEN'(1), RobW'(0));
        exu_rou.dest='0;
        exu_rou.npc=(u.pc + XLEN'(u.c ? 2 : 4));
        exu_rou.valid=1;
        exu_rou.trap=kind>=4;
        exu_rou.cause=XLEN'(kind==4 ? 2 : kind==5 ? 5 : 7);
        tick(1);
        clear_writebacks();
        #1;
        check(commit_fire && rou_cmu.slot[0].valid, "exception/normal ROB dequeue missing");
        if (rou_csr.retire_count != (kind == 0 ? 1 : 0))
          $fatal(
              1,
              "retirement count XLEN=%0d kind=%0d expected=%0d actual=%0d",
              XLEN,
              kind,
              kind == 0 ? 1 : 0,
              rou_csr.retire_count
          );
        if (kind != 0) check(rou_csr.valid, "exception delivery suppressed with retirement count");
        tick(1);
        #1;
        check(rou_csr.retire_count == 0, "stale retirement pulse after dequeue");
      end
      // Existing fixture exercises actual simultaneous successful retirements.
      expect_basic_dual_commit();
      $display("PASS: ROU retirement versus exception dequeue XLEN=%0d", XLEN);
    end
  endtask
`endif
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
  // ---- inlined from tb_rou_fp_irq_compose.svh ----
  // verilog_syntax: parse-as-module-body
  // Routing fixture around the actual FPQ/FEU, renamed FPR retirement and owner guard.
  // Completion uses the producer's unchanged identity, without fixture enrichment.
  completion_t fp_irq_wb;
  logic fp_irq_accept, fp_irq_issue_enable;
  dpu_iq_if #(.RS_SIZE(CoreConfig.iq_entries)) fp_irq_queue ();
  integer fp_irq_writes = 0;
  integer fp_irq_retired = 0;
  logic fp_irq_owner[CoreConfig.rob_entries];
  integer fp_irq_enqueued = 0;
  integer fp_irq_captured = 0;
  integer fp_irq_flush_offers = 0;
  for (genvar fq = 0; fq < DispatchWidth; fq++) begin
    assign fp_irq_queue.accept[fq] = dispatch_valid[fq] && dispatch_ready[fq]
      && dispatch[fq].uop.execute.fp.valid;
    assign fp_irq_queue.rs_idx[fq] = fp_irq_queue.free_idx[fq];
    always @(posedge clock)
      if (!reset && fp_irq_queue.accept[fq])
        check(fp_irq_queue.free_found[fq], "FP route accepted without queue capacity");
  end
  // JOB N: reuse the fixture RF for both dispatch and late operand reads.
  logic [1:0][PLEN-1:0] n1_dispatch_int[DispatchWidth];
  logic [PLEN-1:0] n1_int_address;
  for (genvar s = 0; s < DispatchWidth; s++) begin : g_n1_dispatch
    assign n1_dispatch_int[s] = {exu_prf.pr2[s], exu_prf.pr1[s]};
  end
  rapt_feu fp_irq_feu (
      .int_source_regs(n1_dispatch_int),
      .fp_dispatch_source,
      .fp_read_source,
      .operand_read_value(n1_read_value),
      .fp_read_ready,
      .int_operand_address(n1_int_address),
      .int_operand_value(n1_gpr[n1_int_address]),
      .int_operand_valid(1'b1),
      .early_completion(completion),
      // end JOB N
      .completion(completion),
      .clock(clock),
      .reset(reset),
      .cancel_valid(recovery.redirect_valid),
      .cancel_head(recovery.head),
      .cancel_owner(recovery.owner),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .dispatch(dispatch),
      .disp_fpq(fp_irq_queue),
      .wb_fpu(fp_irq_wb),
      .wb_accept(fp_irq_accept),
      .issue_enable(fp_irq_issue_enable),
      .local_fp_wake('{default: '0}),
      .completion_ready(1'b1)
  );
  rapt_completion_guard #(
      .Entries(`RAPT_ROB_SIZE),
      .IndexBits(RobW),
      .GenerationBits(CoreConfig.rob_generation_bits),
      .PhysBits(PLEN),
      .ArchBits(RLEN),
      .EnforcePayload(0)
  ) fp_irq_guard (
      .candidate_valid(fp_irq_wb.valid),
      .candidate_index(fp_irq_wb.dest),
      .candidate_generation(fp_irq_wb.generation),
      .candidate_prd(fp_irq_wb.prd),
      .candidate_rd(fp_irq_wb.rd),
      .live(completion_owner.live),
      .executing(completion_owner.executing),
      .owner_generation(completion_owner.generation),
      .owner_prd(completion_owner.prd),
      .owner_rd(completion_owner.rd),
      .accept(fp_irq_accept),
      .identity_match(),
      .payload_match()
  );
  always @(posedge clock)
    if (!reset) begin
      if (fp_irq_queue.accept[0]) begin
        fp_irq_enqueued <= fp_irq_enqueued + 1;
        if (cmu_bcast.flush_pipe) fp_irq_flush_offers <= fp_irq_flush_offers + 1;
        else fp_irq_captured <= fp_irq_captured + 1;
      end
      if (dut_rou.fp_retire_valid[0]) fp_irq_writes <= fp_irq_writes + 1;
      for (int s = 0; s < DispatchWidth; s++) begin
        if (slot_fire(s)) fp_irq_owner[dispatch[s].dest] <= dispatch[s].uop.execute.fp.valid;
      end
      if (dut_rou.commit_fire[0] && fp_irq_owner[dut_rou.rob_head])
        fp_irq_retired <= fp_irq_retired + 1;
      if (cmu_bcast.flush_pipe)
        check(!fp_irq_feu.iss.valid && !fp_irq_wb.valid,
              "FP issue/completion/FPR write escaped interrupt flush");
    end
  task automatic fp_irq_seed;
    check(dut_rou.fp_registers.architectural[2] == 0,
          "reset did not initialize committed FPR sentinel");
  endtask
  task automatic fp_irq_positive_control;
    uop_t control_uop;
    $display("FP cancellation: offered=%0d captured=%0d flush_offers=%0d", fp_irq_enqueued,
             fp_irq_captured, fp_irq_flush_offers);
    check(fp_irq_enqueued == 6, "ready cancellation cases did not offer each FP owner once");
`ifdef RAPT_TEST_REGISTERED_PAYLOAD
    check(fp_irq_captured == 0 && fp_irq_flush_offers == 6,
          "FP offer was not canceled by flush at the payload boundary");
`endif
    reset_dut();
    fp_irq_seed();
    control_uop = '0;
    control_uop.pc = XLEN'(`RAPT_PC_INIT);

    control_uop.inst = 32'hf4000153;
    control_uop.imm = 32'hf4000153;
    control_uop.execute.fp.valid = 1;
    control_uop.execute.fp.op = `RAPT_FP_OP_ZFHMIN;
    control_uop.execute.fp.rd = 2;
    control_uop.schedule = rapt_pkg::schedule_uop(control_uop);
    dispatch_one(control_uop, '0, '0, RobW'(0));
    tick(12);
    $display(
        "FP control: queued=%0d writes=%0d retired=%0d data=%h owner=%b executing=%b wb=%b accepted=%b issue=%b",
        fp_irq_enqueued, fp_irq_writes, fp_irq_retired, dut_rou.fp_registers.architectural[2],
        completion_owner.live[0], completion_owner.executing[0], fp_irq_wb.valid, fp_irq_accept,
        fp_irq_feu.iss.valid);
    check(fp_irq_enqueued == 7, "positive control did not enter actual FPQ");
`ifdef RAPT_TEST_REGISTERED_PAYLOAD
    check(fp_irq_captured == 1 && fp_irq_flush_offers == 6,
          "uncanceled FP control was not captured exactly once");
`endif
    check(fp_irq_writes == 1 && fp_irq_retired == 1,
          "uncanceled FP control did not write and retire exactly once");
    check(dut_rou.fp_registers.architectural[2] == 64'hffffffffffff0000,
          "uncanceled FMV.H.X control did not update boxed FPR");
    $display("PASS: actual FPQ/FEU/guard/FPR cancellation and positive control XLEN=%0d", XLEN);
  endtask
`endif
`ifdef RAPT_TEST_FP_IRQ_BOUNDARY
  // ---- inlined from tb_rou_fp_irq_boundary.svh ----
  // Actual ROU/CMU boundary test; execution endpoints are modeled. This does
  // not establish FEU/FPR cancellation or external interrupt-controller behavior.
  integer fp_irq_boundary_cases = 0;
  always @(posedge clock)
    if (!reset && dut_rou.rob_empty && dut_rou.deq_fire[0]
      && dut_rou.allocation[0].uop.execute.fp.valid && dut_rou.async_trap_pending)
      fp_irq_boundary_cases <= fp_irq_boundary_cases + 1;
  task automatic run_fp_irq_boundary;
    uop_t u;
    logic [XLEN-1:0] resume_pc;
    for (int prior = 0; prior < 2; prior++)
      for (int ready = 0; ready < 2; ready++)
        for (int irq = 0; irq < 3; irq++) begin
          reset_dut();
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
          fp_irq_seed();
`endif
          resume_pc = XLEN'(`RAPT_PC_INIT);
          if (prior != 0) begin
            dispatch_one(make_alu_uop('h80001200, 32'h00100093, RLEN'(1)), PLEN'(32), '0, RobW'(0));
            writeback_alu_one(RobW'(0), 'h80001204);
            check(commit_fire, "prior instruction did not reach retirement");
            tick(1);
            resume_pc = XLEN'('h80001204);
          end
          u = '0;
          u.pc = resume_pc;

          u.inst = 32'hf4000153;
          u.imm = 32'hf4000153; // FMV.H.X f2,x0
          u.execute.fp.valid = 1;
          u.execute.fp.op = `RAPT_FP_OP_ZFHMIN;
          u.execute.fp.rd = 2;
          u.schedule = rapt_pkg::schedule_uop(u);
          dispatch_ready[0] = 1'(ready);
          rnu_rou.slot[0] = '0;
          rnu_rou.slot[0].uop = u;
          rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
          rnu_rou.valid[0] = 1;
          #1;
          check(rnu_rou.ready[0], "FP enqueue not accepted");
          tick(1);
          rnu_rou.valid[0] = 0;
          clint_timer_trap = irq == 0;
          clint_sw_trap = irq == 1;
          clint_ext_trap = irq == 2;
          #1;
          check(
              dut_rou.rob_empty && dut_rou.deq_fire[0]
            && dut_rou.allocation[0].uop.execute.fp.valid,
              "missing empty-ROB FP allocation / IRQ coincidence");
          tick(1);
          check(cmu_bcast.flush_pipe && rou_csr.valid && rou_csr.trap,
                "coincident IRQ did not flush and report trap");
          check(rou_csr.pc == resume_pc && rou_csr.tval == 0, "IRQ lost precise FP restart PC");
          check(
              rou_csr.cause == ((XLEN'(1) << (XLEN - 1)) | XLEN'(irq == 0 ? 7 : irq == 1 ? 3 : 11)),
              "wrong interrupt cause");
          check(!commit_fire && !rou_csr.fp_flags_valid, "canceled FP retired or published flags");
          clint_timer_trap = 0;
          clint_sw_trap = 0;
          clint_ext_trap = 0;
          tick(1);
          check(dut_rou.rob_empty, "flush retained FP ROB owner");
          repeat (3) begin
            check(!commit_fire && !dispatch_valid[0] && !rou_csr.valid,
                  "canceled FP produced late dispatch/retirement/CSR event");
            tick(1);
          end
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
          check(fp_irq_writes == 0 && dut_rou.fp_registers.architectural[2] == 0,
                "canceled FP modified actual FPR storage");
`endif
        end
    check(fp_irq_boundary_cases == 12, "FP IRQ scenario count mismatch");
`ifdef RAPT_TEST_FP_IRQ_COMPOSE
    fp_irq_positive_control();
`endif
    $display("PASS: FP allocation / IRQ boundary cases=%0d XLEN=%0d", fp_irq_boundary_cases, XLEN);
  endtask
`endif

`ifdef RAPT_TEST_EXCEPTION_RD
  // ---- inlined from tb_rou_exception_rd.svh ----
  // Exception completion must retire without an architectural GPR destination,
  // independent of whether the producer updates memory metadata.
  task automatic run_exception_rd;
    rapt_pkg::uop_t u;
    begin
      for (int memory_update = 0; memory_update < 2; memory_update++) begin
        for (int trapped = 0; trapped < 2; trapped++) begin
          reset_dut();
          u = make_alu_uop(XLEN'(32'h8000_1000), 32'hc0005653, 5'd12);
          dispatch_one(u, PLEN'(40), PLEN'(12), RobW'(0));
          exu_rou.dest='0;
          exu_rou.valid=1;
          exu_rou.npc=XLEN'(32'h8000_1004);
          exu_rou.updates='{control_flow:1'b1,memory:1'(memory_update),system_state:1'b1,exception:1'b1};
          exu_rou.trap=1'(trapped);
          exu_rou.cause=XLEN'(2);
          exu_rou.tval=XLEN'(32'hc0005653);
          tick(1);
          clear_writebacks();
          #1;
          check(rou_cmu.slot[0].valid, "exception-rd test did not reach retirement");
          check(rou_cmu.slot[0].trap == 1'(trapped), "exception-rd trap lost");
          check(rou_cmu.slot[0].rd == (trapped ? 5'd0 : 5'd12),
                "exception completion retained GPR destination or legal completion lost it");
          if (trapped) begin
            check(rou_csr.valid && rou_csr.trap && rou_csr.cause == XLEN'(2),
                  "exception CSR route lost");
            check(rou_csr.tval == XLEN'(32'hc0005653), "exception tval lost");
            check(rou_cmu.flush_pipe, "exception did not flush");
          end
          tick(2);
        end
      end
      $display("PASS: exception completion GPR retirement memory/nonmemory x trap/normal XLEN=%0d",
               XLEN);
    end
  endtask
`endif

  // ---- inlined from tb_rou_debug.svh ----
  // A non-clean fence's held DONE must not acknowledge the subsequent debug clean.
  task automatic expect_debug_halt_orders_clean;
    rapt_pkg::uop_t u;
    reset_dut();
    debug.enable = 1;
    u = make_alu_uop('h8000_4000, 'h0ff0_000f, 5'd0);
    u.execute.sys.valid = 1;
    u.execute.sys.kind = rapt_pkg::SYS_FENCE;
    dispatch_one(u, '0, '0, RobW'(0));
    writeback_alu_one(RobW'(0), 'h8000_4004);
    check(tb_writeback_drain && !tb_writeback_clean, "ordinary fence requested a clean");
    dm_haltreq = 1;
    tick(1);
    check(!cmu_bcast.flush_redirect && !tb_writeback_drain && !halted,
          "debug clean reused the retiring fence's held DONE");
    tb_writeback_idle = 0;
    tick(1);
    check(tb_writeback_drain && tb_writeback_clean && !halted,
          "debug halt did not start a fresh clean transaction");
    tick(3);
    check(!halted, "debug halt ignored a stalled clean transaction");
    tb_writeback_idle = 1;
    tick(1);
    check(halted && halt_pc == 'h8000_4004, "debug clean lost the fence successor PC");
  endtask

  // Exercise the production ROU admission token and its redirect handshake.
  task automatic expect_precise_debug;
    rapt_pkg::uop_t u;
    reset_dut();
    debug.enable = 1;
    debug.step = 1;
    clint_timer_trap = 1;
    for (int s = 0; s < 2; s++) begin
      rnu_rou.slot[s] = '0;
      rnu_rou.slot[s].uop = make_alu_uop('h8000_1000 + XLEN'(4*s), 'h0010_0093, 5'd1);
      rnu_rou.slot[s].pnpc = 'h8000_1004 + XLEN'(4*s);
      rnu_rou.slot[s].prd = PLEN'(33+s);
      rnu_rou.slot[s].prs = PLEN'(1+s);
      rnu_rou.valid[s] = 1;
    end
    #1;
    check(rnu_rou.ready[0] && !rnu_rou.ready[1], "step admitted a second rename lane");
    tick(1);
    check(!rnu_rou.ready[0] && dut_rou.skid_count == 1, "step token was not consumed");
    tick(8);
    check($countones(dut_rou.rob_entry_busy) == 1 && !dut_rou.recieved_trap,
          "step admitted younger work or failed to mask an interrupt");
    writeback_alu_one(RobW'(0), 'h8000_1004);
    check(dut_rou.commit_count == 1 && rou_cmu.next_pc == 'h8000_1004,
          "step completion count or next PC incorrect");
    tick(3);
    check(halted && halt_pc == 'h8000_1004 && debug.cause == 4,
          "step did not halt at its architectural successor");
    foreach (rnu_rou.valid[s]) rnu_rou.valid[s] = 0;
    tick(3);
    check(!dut_rou.recieved_trap && !commit_fire, "halted step took a pending interrupt");
    debug.resume_pc = 'h8000_2000;
    debug.resume_valid = 1;
    #1;
    check(recovery.redirect_valid && recovery.target == 'h8000_2000,
          "DPC resume did not publish a recovery redirect");
    tick(1);
    check(
        debug.resume_ack && cmu_bcast.flush_redirect && cmu_bcast.redirect_pc == 'h8000_2000
        && halt_pc == 'h8000_2000,
        "resume acknowledged before redirect applied");
    debug.resume_valid = 0;
    debug.stepie = 1;
    tick(1);
    check(dut_rou.recieved_trap && rou_csr.valid && rou_csr.trap,
          "stepie did not allow an interrupt before instruction execution");
    tick(3);
    check(halted && debug.cause == 4 && halt_pc == 'h2000_0000,
          "interrupt step did not halt at trap entry");

    // EBREAK is serialized by normal admission. It is removed without an
    // exception or architectural retirement, and its PC remains restartable.
    for (int p = 0; p < 3; p++) begin
      reset_dut();
      debug.enable = 1;
      debug.ebreak = 3'b111;
      csr_bcast.priv = p == 2 ? 2'd3 : 2'(p);
      u = make_ecall_uop('h8000_3000);
      u.execute.sys.ecall = 0;
      u.execute.sys.ebreak = 1;
      u.inst = 'h0010_0073;
      dispatch_one(u, '0, '0, RobW'(0));
      writeback_alu_one(RobW'(0), 'h8000_3004);
      check(!rou_csr.valid && !rou_cmu.slot[0].valid && rou_cmu.next_pc == 'h8000_3000,
            "debug ebreak raised an exception or retired");
      tick(3);
      check(halted && halt_pc == 'h8000_3000 && debug.cause == 1,
            "privilege-qualified ebreak did not halt at the ebreak");
    end
    $display("PASS: precise ROU step token, interrupt mask, DPC redirect and M/S/U ebreak");
  endtask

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

  // ---- inlined from tb_rou_fence_commit.svh ----
  // Fence maintenance belongs only to successful instruction retirement.
  // Invalid payload is allowed to carry arbitrary bits across the rename port.
  function automatic rapt_pkg::uop_t make_fence_uop(input int kind);
    rapt_pkg::uop_t u;
    u = '0;
    u.pc = XLEN'('h80004000);

    u.inst = kind == 0 ? 32'h0000100f : kind == 1 ? 32'h0330000f
      : kind == 2 ? 32'h12000073 : 32'h16000073;
    u.execute.sys.kind = kind == 0 ? rapt_pkg::SYS_FENCE_I
      : kind == 1 ? rapt_pkg::SYS_FENCE : rapt_pkg::SYS_TRANSLATION;
    u.imm = kind >= 2 ? 32'd3 : '0;
    u.execute.sys.valid = 1'b1;
    u.execute.sys.fence_i = kind != 1;
    u.execute.sys.fence = kind >= 2;
    return u;
  endfunction

  task automatic run_fence_commit_tests;
`ifdef RAPT_V_EXTENSION
    // OP-V configuration is serialized for vector state, but has no SQ effect.
    for (int kind = 0; kind < 3; kind++) begin
      rapt_pkg::uop_t u;
      reset_dut();
      u = '0;
      u.pc = XLEN'('h80004000);
      u.imm = kind == 0 ? 32'h00007057 : kind == 1 ? 32'hc0007057 : 32'h80007057;
      u.inst = u.imm;
      u.execute.vector = 1'b1;
      u.execute.sys.valid = 1'b1;
      u.execute.sys.kind = rapt_pkg::SYS_NORMAL;
      tb_sq_empty = 1'b0;
      tb_writeback_idle = 1'b0;
      dispatch_one(u, '0, '0, RobW'(0));
      writeback_alu_one(RobW'(0), u.pc + XLEN'(4));
      check(rou_cmu.slot[0].valid && !tb_writeback_drain, "OP-V config waited for stores");
      tb_writeback_idle = 1'b1;
      tick(1);
    end
`endif
    for (int kind = 0; kind < 4; kind++) begin
      reset_dut();
      rnu_rou.slot[0].uop = make_fence_uop(kind);
      rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
      rnu_rou.valid[0] = 1'b0;
      tick(3);
      check(dut_rou.rob_empty && !(|dut_rou.uoq_valid),
            "invalid fence payload allocated an instruction");
      check(!cmu_bcast.fence_i && !cmu_bcast.fence_time && !cmu_bcast.sfence_valid,
            "idle invalid payload issued cache maintenance");
      clint_timer_trap = 1'b1;
      tick(1);
      check(
          rou_csr.valid && rou_csr.trap && cmu_bcast.time_trap
          && rou_csr.retire_count == 0 && !rou_cmu.slot[0].valid,
          "empty-ROB interrupt did not enter the precise trap path");
      check(!cmu_bcast.fence_i && !cmu_bcast.fence_time && !cmu_bcast.sfence_valid,
            "empty-ROB interrupt used invalid fence metadata");
      clint_timer_trap = 1'b0;
      tick(2);

      reset_dut();
      dispatch_one(make_fence_uop(kind), '0, '0, RobW'(0));
      writeback_alu_one(RobW'(0), XLEN'('h80004004));
      check(
          rou_cmu.slot[0].valid && !rou_cmu.slot[0].trap
          && cmu_bcast.fence_i == (kind == 0 || (kind >= 2 && `RAPT_SFENCE_KEEP_STATE < 2))
          && cmu_bcast.fence_time == (kind >= 2)
          && cmu_bcast.flush_pipe == (kind != 1),
          "successful fence retirement lost its maintenance signal");
      tick(1);
      check(!cmu_bcast.fence_i && !cmu_bcast.fence_time && !cmu_bcast.sfence_valid,
            "retired fence maintenance repeated after flush");

      reset_dut();
      dispatch_one(make_fence_uop(kind), '0, '0, RobW'(0));
      exu_rou.dest  = RobW'(0);
      exu_rou.npc   = XLEN'('h80004004);
      exu_rou.trap  = 1'b1;
      exu_rou.cause = XLEN'(2);
      exu_rou.tval  = XLEN'('h0000100f);
      exu_rou.valid = 1'b1;
      tick(1);
      clear_writebacks();
      #1;
      check(
          rou_cmu.slot[0].valid && rou_cmu.slot[0].trap
          && rou_csr.valid && rou_csr.trap && rou_csr.retire_count == 0,
          "faulting fence did not enter the precise exception path");
      check(!cmu_bcast.fence_i && !cmu_bcast.fence_time && !cmu_bcast.sfence_valid,
            "faulting fence issued cache maintenance");
      tick(2);
    end
    // Raise an IRQ on the retirement edge, while the serial owner releases
    // the frontend. Both the trap PC and data-context pulse belong to the IRQ.
    for (int kind = 0; kind < 2; kind++) begin
      rapt_pkg::uop_t u;
      reset_dut();
      u = make_fence_uop(1);
      if (kind == 1) begin
        u.execute.sys.kind = rapt_pkg::SYS_NORMAL;
        u.execute.sys.csr_csw = 3'b010;
        u.imm = 32'h100;  // read sstatus
      end
      dispatch_one(u, '0, '0, RobW'(0));
      writeback_alu_one(RobW'(0), u.pc + 4);
      check(commit_fire && !cmu_bcast.flush_pipe && !cmu_bcast.mem_context_invalidate,
            "non-flushing owner did not release at retirement");
      clint_timer_trap = kind == 0;
      clint_ext_trap = kind == 1;
      tick(1);
      check(cmu_bcast.time_trap && cmu_bcast.mem_context_invalidate && rou_csr.pc == u.pc + 4,
            "interrupt lost the retired serial owner's successor");
      clint_timer_trap = 0;
      clint_ext_trap = 0;
    end
    if (`RAPT_SFENCE_SELECTIVE != 0) begin
      for (int kind = 2; kind < 4; kind++) begin
        for (int r1 = 0; r1 < 2; r1++) begin
          for (int r2 = 0; r2 < 2; r2++) begin
            for (int value_case = 0; value_case < 3; value_case++) begin
              automatic int vpn_bits = XLEN == 64 ? 36 : 20;
              rapt_pkg::uop_t u;
              logic [XLEN-1:0] packed_result;
              logic [35:0] vpn;
              logic [8:0] asid;
              bit noncanonical;
              reset_dut();
              u = make_fence_uop(kind);
              u.inst |= (r1 == 0 ? 0 : 32'(5 << 15)) | (r2 == 0 ? 0 : 32'(6 << 20));
              u.imm[1:0] = {1'(r2 == 0), 1'(r1 == 0)};
              vpn = value_case == 0 ? 0 : (XLEN == 64 ? 36'h1_2345_6789 : 36'h12345);
              asid = value_case == 0 ? 0 : 9'd7;
              noncanonical = XLEN == 64 && value_case == 2;
              packed_result = XLEN'(vpn) | (XLEN'(asid) << vpn_bits)
                | (XLEN'(noncanonical) << (vpn_bits + 9));
              dispatch_one(u, '0, '0, RobW'(0));
              // A rejected generation cannot provide a descriptor or retire.
              force_stale_generation = 1;
              exu_rou.result = ~packed_result;
              writeback_alu_one(RobW'(0), (u.pc + XLEN'(u.c ? 2 : 4)));
              check(!rou_cmu.slot[0].valid && !cmu_bcast.sfence_valid,
                    "stale completion published a fence descriptor");
              force_stale_generation = 0;
              tb_sq_empty = 0;
              tb_writeback_idle = 0;
              exu_rou.result = packed_result;
              writeback_alu_one(RobW'(0), (u.pc + XLEN'(u.c ? 2 : 4)));
              tick(3);
              check(!rou_cmu.slot[0].valid && !cmu_bcast.sfence_valid && tb_writeback_drain,
                    "fence published descriptor before older stores drained");
              tb_sq_empty = 1;
              tick(3);
              check(!rou_cmu.slot[0].valid && !cmu_bcast.sfence_valid && tb_writeback_drain,
                    "fence published descriptor before dirty writeback completed");
              tb_writeback_idle = 1;
              #1;
              check(rou_cmu.slot[0].valid && !rou_cmu.slot[0].trap && cmu_bcast.fence_time,
                    "resolved fence did not retire");
              check(cmu_bcast.sfence_valid == (r1 == 0 || !noncanonical),
                    "noncanonical targeted fence descriptor was not suppressed");
              check(cmu_bcast.sfence_all_vpn == (r1 == 0) && cmu_bcast.sfence_all_asid == (r2 == 0),
                    "zero-valued non-x0 fence operand became an all-address/all-ASID fence");
              check(cmu_bcast.sfence_vpn == vpn && cmu_bcast.sfence_asid == asid,
                    "committed descriptor differs from resolved completion");
              tick(1);
              check(!cmu_bcast.sfence_valid, "fence descriptor repeated after retirement");
            end
          end
        end
      end
    end
    $display(
        "PASS: fence maintenance requires successful retirement; idle IRQ and fault suppression XLEN=%0d",
        XLEN);
  endtask
`ifdef RAPT_TEST_DRAIN_HANDSHAKE
  // ---- inlined from tb_rou_drain_handshake.svh ----
  task automatic run_drain_handshake_tests;
    rapt_pkg::uop_t u;
    for (int kind = 0; kind < 5; kind++) begin
      for (int delayed = 0; delayed < 3; delayed++) begin
        reset_dut();
        memory_idle = delayed != 1;
        raw_writeback_idle = delayed != 2;
        tb_sq_empty = delayed != 0;
        u = make_fence_uop(kind == 0 ? 0 : 1);
        if (kind == 2) u.inst = 32'h8330000f;  // FENCE.TSO
        if (kind == 2 || kind == 3) u.execute.sys.kind = rapt_pkg::SYS_FENCE;
        if (kind == 3) begin
          u.inst = 32'h0100000f;  // PAUSE
          u.imm = 3;
        end
        if (kind == 4) begin
          u.inst = 32'h12000073; // SFENCE.VMA carries both legacy decoder flags.
          u.execute.sys.kind = rapt_pkg::SYS_TRANSLATION;
          u.imm = 3;
          u.execute.sys.fence_i = 1;
          u.execute.sys.fence = 1;
        end
        dispatch_one(u, '0, '0, RobW'(0));
        writeback_alu_one(RobW'(0), XLEN'('h80004004));
        if (kind == 3) begin
          check(commit_fire && !tb_writeback_drain && !cmu_bcast.flush_pipe,
                "PAUSE waited for memory or restarted fetch");
          tick(1);
          continue;
        end
        check(tb_writeback_drain && !commit_fire && !drain_done,
              "fence bypassed registered request acceptance");
        check(tb_writeback_clean == (kind == 0) && !tb_writeback_cbo,
              "ordering fence requested the wrong cache maintenance");
        repeat (8) begin
          tick(1);
          check(drain_active && !drain_done && !commit_fire,
                "fence ignored pending store, refill or write response");
          check(!cmu_bcast.fence_i && !cmu_bcast.fence_time,
                "cache maintenance preceded drain completion");
        end
        memory_idle = 1;
        raw_writeback_idle = 1;
        tb_sq_empty = 1;
        #1;
        check(!commit_fire && !drain_done, "raw idle fed through to retirement");
        tick(1);
        check(commit_fire && drain_done && !drain_active,
              "quiescent drain did not complete and retire");
        check(
            cmu_bcast.fence_i == (kind == 0 || (kind == 4 && `RAPT_SFENCE_KEEP_STATE < 2))
                && cmu_bcast.fence_time == (kind == 4),
            "successful fence lost its maintenance event");
        // Quiescence is a completed ordering point. Later independent activity
        // must not withdraw its registered completion before the retirement edge.
        memory_idle = 0;
        raw_writeback_idle = 0;
        #1;
        check(commit_fire && drain_done, "completed ordering point became live idle again");
        tick(1);
        check(!commit_fire && !tb_writeback_drain,
              "fence did not release its drain request after retirement");
        tick(1);
        check(!drain_done && !drain_active, "completion leaked into the next transaction");
      end
    end
    $display("PASS: ROU and registered drain fence integration XLEN=%0d 15 ordering cases", XLEN);
  endtask
`endif
`ifdef RAPT_TEST_FP_OOO
  // ---- inlined from tb_rou_fp_ooo.svh ----
  // Actual ROU/FEU composition: renamed operands, out-of-order completion,
  // architectural prefix commit, flags and recovery. Integer completion is driven
  // by the fixture to hold a precise retirement frontier for the checks below.
  int unsigned fp_ooo_pc = 'h80002000;
  integer fp_ooo_multi_commit = 0;
  logic [4:0] fp_ooo_flags = 0;
  always @(posedge clock)
    if (!reset) begin
      if (rou_csr.valid && rou_csr.fp_flags_valid) fp_ooo_flags <= fp_ooo_flags | rou_csr.fp_flags;
      if (dut_rou.fp_retire_valid[0] && dut_rou.fp_retire_valid[1])
        fp_ooo_multi_commit <= fp_ooo_multi_commit + 1;
    end
  function automatic uop_t fp_ooo_uop(input int op, rd, rs1 = 0, rs2 = 0, rs3 = 0);
    uop_t u;
    u = '0;
    u.pc = XLEN'(fp_ooo_pc);

    u.inst = 32'h02000053;
    u.imm = 32'h02000053;
    u.execute.fp.valid = 1;
    u.execute.fp.op = 6'(op);
    u.execute.fp.rd = 5'(rd);
    u.execute.fp.rs1 = 5'(rs1);
    u.execute.fp.rs2 = 5'(rs2);
    u.execute.fp.rs3 = 5'(rs3);
    u.schedule = rapt_pkg::schedule_uop(u);
    return u;
  endfunction
  task automatic fp_ooo_enqueue(input uop_t u, input int owner, input logic [XLEN-1:0] gpr = 0);
    rnu_rou.slot[0] = '0;
    rnu_rou.slot[0].uop = u;
    rnu_rou.slot[0].pnpc = rnu_rou.slot[0].uop.pc + XLEN'(rnu_rou.slot[0].uop.c ? 2 : 4);
    rnu_rou.slot[0].op1 = gpr;
    // JOB N: literal integer seeds also allocate an immutable RF identity.
    if (rapt_pkg::fp_from_integer(u.execute.fp.op, u.imm)) begin
      rnu_rou.slot[0].pr1 = PLEN'(owner + 1);
      n1_gpr[PLEN'(owner + 1)] = gpr;
    end
    // end JOB N
    rnu_rou.checkpoint_valid[0] = 0;
    rnu_rou.valid[0] = 1;
    #1;
    check(rnu_rou.ready[0], "FP OOO UOQ enqueue blocked");
    tick(1);
    rnu_rou.valid[0] = 0;
    #1;
    check(!dispatch_valid[0], "FP registered skid bypassed the allocation edge");
    tick(1);
    check(dispatch_valid[0] && dispatch[0].dest == RobW'(owner),
          "FP serialization or incorrect dispatch owner");
    tick(1);
    fp_ooo_pc = fp_ooo_pc + 4;
  endtask
  task automatic fp_ooo_empty;
    for (int timeout = 0; timeout < 400 && !dut_rou.rob_empty; timeout++) tick(1);
    check(dut_rou.rob_empty, "FP OOO retirement did not drain");
  endtask
  task automatic run_fp_ooo;
    reset_dut();
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FCVT_D_W, 1), 0, 7);
    fp_ooo_empty();
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FCVT_D_W, 2), 1, 3);
    fp_ooo_empty();
    check(
        dut_rou.fp_registers.architectural[1] == 64'h401c000000000000
      && dut_rou.fp_registers.architectural[2] == 64'h4008000000000000,
        "FP OOO architectural seeds were not retired");
    dispatch_one(make_alu_uop('h80002100, 32'h00100093, 1), PLEN'(33), '0, RobW'(2));
    // The FP uops follow the ALU in ROB order, so their PCs must follow it too.
    fp_ooo_pc = 'h80002104;
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FDIV_D, 0, 1, 2), 3);
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FADD_D, 3, 2, 2), 4);
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FMADD_D, 4, 2, 2, 0), 5);
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FADD_D, 0, 1, 2), 6);
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FADD_D, 5, 0, 2), 7);
    check(dut_rou.rob_entry[3].state == ROB_EX && dut_rou.rob_entry[4].state == ROB_WB,
          "younger FP ADD did not complete ahead of DIV in the actual ROB");
    tick(180);
    for (int owner = 3; owner <= 7; owner++)
      check(dut_rou.rob_entry[owner].state == ROB_WB, "FP OOO owner did not complete");
    check(
        dut_rou.fp_registers.architectural[0] == 0
      && dut_rou.fp_registers.architectural[4] == 0 && fp_ooo_flags == 0,
        "speculative FP values or flags escaped retirement");
    check(
        dut_rou.fp_registers.physical[dut_rou.fp_registers.owner_pr[5]] == 64'h4026aaaaaaaaaaab
      && dut_rou.fp_registers.physical[dut_rou.fp_registers.owner_pr[7]] == 64'h402a000000000000,
        "FMA third-source WAR or younger f0 RAW used wrong version");
    writeback_alu_one(RobW'(2), 'h80002104);
    fp_ooo_empty();
    check(
        dut_rou.fp_registers.architectural[0] == 64'h4024000000000000
      && dut_rou.fp_registers.architectural[3] == 64'h4018000000000000
      && dut_rou.fp_registers.architectural[4] == 64'h4026aaaaaaaaaaab
      && dut_rou.fp_registers.architectural[5] == 64'h402a000000000000,
        "in-order FP retirement lost renamed results");
    check(fp_ooo_multi_commit > 0 && fp_ooo_flags == 1,
          "FP prefix commit or accrued flags missing");

    reset_dut();
    fp_ooo_flags = 0;
    dispatch_one(make_branch_uop('h80003000, 32'h00000863), '0, '0, RobW'(0));
    fp_ooo_pc = 'h80003004;
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FDIV_D, 2, 0, 0), 1);
    fp_ooo_enqueue(fp_ooo_uop(`RAPT_FP_OP_FCVT_D_W, 3), 2, 17);
    tick(100);
    check(dut_rou.rob_entry[1].state == ROB_WB && dut_rou.rob_entry[2].state == ROB_WB,
          "recovery did not cover already completed FP owners");
    exu_rou.dest = 0;
    exu_rou.npc = XLEN'('h80003100);
    exu_rou.btaken = 1;
    exu_rou.mispredict = 1;
    exu_rou.valid = 1;
    tick(1);
    clear_writebacks();
    check(rou_cmu.flush_pipe, "branch did not establish precise flush");
    tick(4);
    check(
        dut_rou.rob_empty && fp_ooo_flags == 0
      && dut_rou.fp_registers.architectural[2] == 0
      && dut_rou.fp_registers.architectural[3] == 0,
        "wrong-path completed FP value/flags survived recovery");
    $display(
        "PASS: actual FP ROB/FEU OOO, RAW/WAR/WAW, multi-commit, precise flags and recovery XLEN=%0d",
        XLEN);
  endtask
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
`elsif RAPT_TEST_FP_REWIND
    run_fp_rewind();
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
    expect_youngest_jal();
    expect_store_marks();
    expect_jalr_with_follower();
    expect_dual_branch_commit();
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
