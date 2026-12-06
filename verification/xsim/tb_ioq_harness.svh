logic clock = 1'b0;
logic reset = 1'b1;
logic pmu_ioq_full;
logic cancel_pending = 0, cancel_valid = 0, lsu_younger_busy;
rapt_pkg::rob_index_t cancel_head = '0, cancel_owner = '0;
logic [`RAPT_XLEN-1:0] sq_waddr_hi, sq_waddr_third;
logic [2:0][1:0] sq_wpbmt;
logic sq_acquire;
rapt_pkg::mem_context_t sq_context;
logic sq_handoff_valid;
logic sq_forward_pending;
logic [4:0] sq_handoff_alu;

cmu_bcast_if cmu_bcast();
csr_bcast_if csr_bcast();
pmp_state_if pmp_state();
rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
dpu_ioq_if disp();
rapt_pkg::completion_t exu_rou;
rapt_pkg::completion_t exu_rou_b;
rapt_pkg::completion_t exu_wb_mul;
lsu_pipe_if exu_lsu();
lsu_l1d_mmu_if exu_l1d();
rapt_pkg::completion_t exu_ioq_bcast;
rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion
  if (p == 0) assign completion[p] = exu_rou;
  else if (p == 1) assign completion[p] = exu_rou_b;
  else if (p == rapt_pkg::completion_memory_port(rapt_pkg::CoreConfig))
    assign completion[p] = exu_ioq_bcast;
  else if (p == rapt_pkg::completion_mul_port(rapt_pkg::CoreConfig))
    assign completion[p] = exu_wb_mul;
  else assign completion[p] = '0;
end


`ifdef RAPT_IOQ_LATE_TEST
logic [1:0][rapt_pkg::PLENPkg-1:0] test_int_sources[rapt_pkg::DispatchWidth];
logic [rapt_pkg::PLENPkg-1:0] test_operand_address[1];
logic [XLEN-1:0] test_operand_value[1];
logic test_operand_valid[1];
`endif

rapt_lsu_ioq #(
`ifdef RAPT_IOQ_LATE_TEST
    .LateOperands(1'b1)
`else
    .LateOperands(1'b0)
`endif
) dut (
`ifdef RAPT_IOQ_LATE_TEST
    .int_source_regs(test_int_sources),
    .operand_read_address(test_operand_address),
    .operand_read_value(test_operand_value),
    .operand_read_valid(test_operand_valid),
`else
    .int_source_regs('{default: '0}),
    .operand_read_value('{default: '0}),
    .operand_read_valid('{default: '0}),
`endif
    .completion(completion),
    .clock(clock),
    .reset(reset),
    .cmu_bcast(cmu_bcast),
    .csr_bcast(csr_bcast),
    .pmp_state(pmp_state),
    .cancel_pending,
    .cancel_valid,
    .cancel_head,
    .cancel_owner,
    .lsu_younger_busy,
    .dispatch(dispatch),
    .disp(disp),

    .exu_lsu(exu_lsu),
    .exu_l1d(exu_l1d),

    .exu_ioq_bcast(exu_ioq_bcast),
`ifdef TB_IOQ_WB_ACCEPT
    .wb_accept(`TB_IOQ_WB_ACCEPT),
`else
    .wb_accept(1'b1),
`endif
    .sq_handoff_valid,
    .sq_forward_pending,
    .sq_handoff_alu,
    .sq_waddr_hi,
    .sq_waddr_third,
    .sq_wpbmt,
    .sq_acquire,
    .sq_atomic(),
    .sq_context,
    .pmu_ioq_full(pmu_ioq_full),
    .local_fp_wake('{default: '0})
);

`ifdef RAPT_IOQ_LATE_TEST
wire test_allocate[rapt_pkg::DispatchWidth];
wire [1:0] test_pop_count = dut.ioq_pop_count;
assign test_allocate = disp.accept;
`include "tb_ioq_integer_reads.svh"
`endif

always #5 clock = ~clock;

`include "tb_common.svh"
`include "tb_core_bcast_defaults.svh"
`include "tb_pmp_state_defaults.svh"

task automatic init_ioq_inputs(input logic dmmu_en);
  begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, XLEN'(32'h2000_0000), dmmu_en);
    init_pmp_state_defaults(1'b0);
    for (int s = 0; s < rapt_pkg::DispatchWidth; s++) begin
      dispatch[s] = '0;
      dispatch[s].op1 = '0;
      dispatch[s].op2 = '0;
      dispatch[s].pr1 = '0;
      dispatch[s].pr2 = '0;
      dispatch[s].prd = '0;
      dispatch[s].prs = '0;
      dispatch[s].dest = '0;
      disp.accept[s] = 1'b0;
    end
    exu_rou = '0;
    exu_rou_b = '0;
    exu_wb_mul = '0;
    exu_rou.pc = '0;
    exu_rou.npc = '0;
    exu_rou.btaken = 1'b0;
    exu_rou.mispredict = 1'b0;
    exu_rou.dest = '0;
    exu_rou.result = '0;
    exu_rou.prd = '0;
    exu_rou.rd = '0;
    exu_rou.csr_wen = 1'b0;
    exu_rou.csr_wdata = '0;
    exu_rou.trap = 1'b0;
    exu_rou.tval = '0;
    exu_rou.cause = '0;
    exu_rou.difftest_skip = 1'b0;
    exu_rou.valid = 1'b0;
    exu_rou_b.pc = '0;
    exu_rou_b.npc = '0;
    exu_rou_b.btaken = 1'b0;
    exu_rou_b.mispredict = 1'b0;
    exu_rou_b.dest = '0;
    exu_rou_b.result = '0;
    exu_rou_b.prd = '0;
    exu_rou_b.rd = '0;
    exu_rou_b.difftest_skip = 1'b0;
    exu_rou_b.valid = 1'b0;
    exu_wb_mul.result = '0;
    exu_wb_mul.prd = '0;
    exu_wb_mul.valid = 1'b0;
    exu_lsu.rdata = '0;
    exu_lsu.trap = 1'b0;
    exu_lsu.cause = '0;
    exu_lsu.tval = '0;
    exu_lsu.difftest_skip = 1'b0;
    exu_lsu.rready = 1'b0;
    exu_lsu.rretry = 1'b0;
    exu_lsu.rmiss = 1'b0;
    exu_lsu.miss_wake = 1'b0;
    exu_lsu.rdata_b = '0;
    exu_lsu.rready_b = 1'b0;
    exu_lsu.rretry_b = 1'b0;
    exu_lsu.stq_ready = 1'b1;
    exu_l1d.paddr = '0;
    exu_l1d.pbmt = '0;
    exu_l1d.trap = 1'b0;
    exu_l1d.cause = '0;
    exu_l1d.reservation = '0;
    exu_l1d.reservation_valid = 1'b0;
    exu_l1d.reservation_size_m1 = 4'd3;
    exu_l1d.reservation_blocked = 1'b0;
    exu_l1d.ready = 1'b0;
`ifdef RAPT_H_EXTENSION
    exu_lsu.gpaddr = '0;
    exu_lsu.gptw = 1'b0;
    exu_l1d.gpaddr = '0;
    exu_l1d.gptw = 1'b0;
`endif
  end
endtask
