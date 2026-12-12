`include "rapt.svh"
`include "rapt_if.svh"

module rapt_lsu #(
    parameter rapt_pkg::core_config_t Cfg = rapt_pkg::CoreConfig,
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter int unsigned NumSlots = Cfg.dispatch_width,
    parameter int unsigned NumCompletions = Cfg.completion_ports,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter unsigned SQ_SIZE  = Cfg.sq_entries,
    parameter unsigned IOQ_SIZE = Cfg.ioq_entries,
    parameter unsigned ROB_SIZE = Cfg.rob_entries,
    parameter unsigned PLEN     = rapt_pkg::index_bits(Cfg.phys_regs),
    parameter unsigned RLEN     = rapt_pkg::index_bits(Cfg.arch_regs),
    parameter unsigned XLEN     = Cfg.xlen,
    parameter bit LateOperands = 1'b0,
    parameter int IntegerReadPorts = 1,
    parameter bit WithCoherentDma = 0,
    parameter int unsigned StoreSetEntries = `RAPT_LSU_MDP_ENTRIES
) (
    input CompletionT completion[NumCompletions],
    input logic [1:0][PLEN-1:0] int_source_regs[NumSlots],
    output logic [PLEN-1:0] operand_read_address[IntegerReadPorts],
    input logic [XLEN-1:0] operand_read_value[IntegerReadPorts],
    input logic operand_read_valid[IntegerReadPorts],
    // Live FEU result; only resident FP store data captures it.
    input CompletionT local_fp_wake[NumCompletions],
    input clock,
    input reset,
    cmu_bcast_if.in cmu_bcast,
    input logic cancel_pending,
    input logic cancel_valid,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_head,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_owner,
    output logic lsu_younger_busy,
    lsu_l1d_if.master lsu_l1d,
    lsu_l1d_mmu_if.master exu_l1d,
    input SlotT dispatch[NumSlots],
    dpu_ioq_if.ioq disp_ioq,

    output CompletionT exu_ioq_bcast,
    input logic wb_accept,
    rou_lsu_if.in rou_lsu,
    csr_bcast_if.in csr_bcast,
    pmp_update_if.in pmp_update,
    output logic pmu_sq_full
);
  lsu_pipe_if #(.XLEN(XLEN)) exu_lsu ();
  pmp_state_if #(.XLEN(XLEN)) pmp_state ();
  CompletionT sq_store_payload;
  typedef logic [XLEN-1:0] result_word_t;
  typedef logic [$bits(dispatch[0].uop.pc)-1:0] result_pc_t;
  typedef logic [PLEN-1:0] result_phys_t;
  typedef logic [RLEN-1:0] result_arch_t;
  typedef logic [$bits(dispatch[0].dest)-1:0] result_owner_t;
  typedef logic [$bits(dispatch[0].generation)-1:0] result_generation_t;
  `RAPT_LSU_COMPLETION_TYPE_PC(memory_result_t, result_word_t, result_pc_t, result_phys_t,
                               result_arch_t, result_owner_t, result_generation_t)
  memory_result_t memory_result;
  always_comb begin
    exu_ioq_bcast = '0;
    `RAPT_LSU_COMPLETION_COPY(exu_ioq_bcast, memory_result)
  end
  logic pmu_ioq_full_unused;
  logic [XLEN-1:0] sq_waddr_hi;
  logic [XLEN-1:0] sq_waddr_third;
  logic [2:0][1:0] sq_wpbmt;
  rapt_pkg::mem_context_t sq_context;
  logic sq_acquire, sq_atomic;
  logic sq_handoff_valid_unused;
  logic sq_forward_pending;
  logic [4:0] sq_handoff_alu;

  rapt_pmp_state pmp_state_regs (
      .clock(clock),
      .reset(reset),
      .update(pmp_update),
      .state (pmp_state)
  );

  rapt_lsu_ioq #(
      .WithCoherentDma(WithCoherentDma),
      .StoreSetEntries(StoreSetEntries),
      .LateOperands(LateOperands),
      .IntegerReadPorts(IntegerReadPorts),
      .SlotT(SlotT),
      .NumSlots(NumSlots),
      .Cfg(Cfg),
      .NumCompletions(NumCompletions),
      .CompletionT(CompletionT),
      .IOQ_SIZE(IOQ_SIZE),
      .ROB_SIZE(ROB_SIZE),
      .PLEN    (PLEN),
      .RLEN    (RLEN),
      .XLEN    (XLEN)
      , .ResultT(memory_result_t)
  ) u_ioq (
      .int_source_regs,
      .operand_read_address,
      .operand_read_value,
      .operand_read_valid,
      .completion(completion),
      .local_fp_wake(local_fp_wake),
      .clock        (clock),
      .reset        (reset),
      .cmu_bcast    (cmu_bcast),
      .csr_bcast    (csr_bcast),
      .pmp_state    (pmp_state),
      .cancel_pending(cancel_pending),
      .cancel_valid (cancel_valid),
      .cancel_head  (cancel_head),
      .cancel_owner (cancel_owner),
      .lsu_younger_busy(lsu_younger_busy),
      .dispatch(dispatch),
      .disp         (disp_ioq),

      .exu_lsu      (exu_lsu),
      .exu_l1d      (exu_l1d),
      .exu_ioq_bcast(memory_result),
      .sq_store_payload(sq_store_payload),
      .wb_accept   (wb_accept),
      .sq_handoff_valid(sq_handoff_valid_unused),
      .sq_forward_pending(sq_forward_pending),
      .sq_handoff_alu(sq_handoff_alu),
      .sq_waddr_hi  (sq_waddr_hi),
      .sq_waddr_third(sq_waddr_third),
      .sq_wpbmt(sq_wpbmt),
      .sq_context(sq_context),
      .sq_acquire(sq_acquire),
      .sq_atomic,
      .pmu_ioq_full (pmu_ioq_full_unused)
  );

  rapt_lsu_sq #(
      .CompletionT(CompletionT),
      .SQ_SIZE(SQ_SIZE),
      .ROB_SIZE(ROB_SIZE),
      .XLEN   (XLEN)
  ) u_sq (
      .clock        (clock),
      .cmu_bcast    (cmu_bcast),
      .cancel_valid (cancel_valid),
      .cancel_head  (cancel_head),
      .cancel_owner (cancel_owner),
      .lsu_l1d      (lsu_l1d),
      .exu_lsu      (exu_lsu),
      .exu_ioq_bcast(sq_store_payload),
      .completion_accept(wb_accept),
      .sq_forward_pending(sq_forward_pending),
      .sq_handoff_alu(sq_handoff_alu),
      .sq_waddr_hi  (sq_waddr_hi),
      .sq_waddr_third(sq_waddr_third),
      .sq_wpbmt(sq_wpbmt),
      .sq_context(sq_context),
      .sq_acquire(sq_acquire),
      .sq_atomic,
      .rou_lsu      (rou_lsu),
      .csr_bcast    (csr_bcast),
      .pmp_state    (pmp_state),
      .pmu_sq_full  (pmu_sq_full),
      .reset        (reset)
  );
endmodule
