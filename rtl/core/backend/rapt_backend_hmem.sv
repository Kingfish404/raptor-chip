`include "rapt.svh"
`include "rapt_if.svh"

// Hypervisor memory (HLV/HSV) serialized sequencer and completion builder.
module rapt_backend_hmem #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int BridgeRobBits = rapt_pkg::ROBIndexBits,
    parameter int BridgeGenerationBits = rapt_pkg::CoreConfig.rob_generation_bits
) (
    input logic clock,
    input logic reset,
    input logic flush_pipe,
    csr_bcast_if.in csr_bcast,
    /* verilator lint_off UNUSEDSIGNAL */
    input rapt_pkg::issue_packet_t hmem_issue,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic bridge_head_valid,
    input logic [BridgeRobBits+BridgeGenerationBits-1:0] head_tag,
    input logic sq_empty,
    input logic writeback_done,
    input logic vm_idle,
    input logic vm_response_hmem,
    input logic vm_fault,
    input logic vm_skip,
    input logic [5:0] vm_cause,
    input logic [XLEN-1:0] vm_tval,
    input logic [63:0] vm_rdata,
    input logic [XLEN-1:2] vm_gpaddr,
    input logic vm_gptw,
    input logic completion_accepted,
    output logic hmem_issue_ready,
    output logic hmem_drain_request,
    output logic hmem_req_valid,
    output logic hmem_response_valid,
    output logic hmem_wait_ack,
    output logic hmem_write,
    output logic [1:0] hmem_size,
    output logic [XLEN-1:0] hmem_op1,
    output logic [XLEN-1:0] hmem_op2,
    output logic hmem_exec,
    output logic [1:0] hmem_pmm_eff,
    output rapt_pkg::completion_t hmem_completion
);
  typedef enum logic [2:0] {
    HMEM_IDLE,
    HMEM_DRAIN,
    HMEM_REQ,
    HMEM_WAIT,
    HMEM_DONE
  } hmem_state_t;

  hmem_state_t hmem_state;
  logic [BridgeRobBits-1:0] hmem_dest_q;
  logic [BridgeGenerationBits-1:0] hmem_gen_q;
  rapt_pkg::pc_t hmem_pc_q;
  logic hmem_c_q, hmem_trap_q, hmem_skip_q;
  rapt_pkg::phys_reg_t hmem_prd_q;
  rapt_pkg::arch_reg_t hmem_rd_q;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] hmem_insn_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [XLEN-1:0] hmem_op1_q, hmem_op2_q, hmem_tval_q, hmem_result_q, hmem_load_ext;
  logic [5:0] hmem_cause_q;

  assign hmem_op1 = hmem_op1_q;
  assign hmem_op2 = hmem_op2_q;
  assign hmem_write = hmem_insn_q[25];
  assign hmem_size = hmem_insn_q[27:26];
  wire hmem_unsigned = hmem_insn_q[20];
  assign hmem_exec = !hmem_write && hmem_insn_q[21];
  wire [1:0] hmem_pmm_sel = csr_bcast.hstatus_spvp ? csr_bcast.henvcfg_pmm
      : (csr_bcast.priv == `RAPT_PRIV_U ? csr_bcast.hstatus_hupmm : csr_bcast.senvcfg_pmm);
  assign hmem_pmm_eff = (hmem_exec || csr_bcast.mxr || csr_bcast.vs_mxr) ? 2'b00 : hmem_pmm_sel;
  wire hmem_owner_match = bridge_head_valid && (head_tag == {hmem_gen_q, hmem_dest_q});

  assign hmem_issue_ready = hmem_state == HMEM_IDLE;
  assign hmem_drain_request = hmem_state == HMEM_DRAIN && hmem_owner_match && !flush_pipe;
  // A flush resets HMEM_REQ on this edge; the VM bridge must not accept the
  // request, or it would perform the access and wait for a missing ack.
  assign hmem_req_valid = hmem_state == HMEM_REQ && !flush_pipe;
  assign hmem_response_valid = hmem_state == HMEM_DONE;
  assign hmem_wait_ack = hmem_state == HMEM_WAIT;

  always_comb begin
    unique case (hmem_size)
      2'd0: hmem_load_ext = XLEN'(hmem_unsigned ? {56'b0, vm_rdata[7:0]}
                                                : {{56{vm_rdata[7]}}, vm_rdata[7:0]});
      2'd1: hmem_load_ext = XLEN'(hmem_unsigned ? {48'b0, vm_rdata[15:0]}
                                                : {{48{vm_rdata[15]}}, vm_rdata[15:0]});
      2'd2: hmem_load_ext = XLEN'(hmem_unsigned ? {32'b0, vm_rdata[31:0]}
                                                : {{32{vm_rdata[31]}}, vm_rdata[31:0]});
      default: hmem_load_ext = XLEN'(vm_rdata);
    endcase
  end

  always_ff @(posedge clock) begin
    if (reset || flush_pipe) begin
      hmem_state    <= HMEM_IDLE;
      hmem_trap_q   <= 1'b0;
      hmem_skip_q   <= 1'b0;
      hmem_cause_q  <= '0;
      hmem_tval_q   <= '0;
      hmem_result_q <= '0;
    end else begin
      unique case (hmem_state)
        HMEM_IDLE:
        if (hmem_issue.valid) begin
          hmem_dest_q <= hmem_issue.dest;
          hmem_gen_q  <= hmem_issue.generation;
          hmem_pc_q   <= hmem_issue.uop.pc;
          hmem_c_q    <= hmem_issue.uop.c;
          hmem_prd_q  <= hmem_issue.prd;
          hmem_rd_q   <= hmem_issue.uop.rd;
          hmem_insn_q <= hmem_issue.uop.imm;
          hmem_op1_q  <= hmem_issue.op1;
          hmem_op2_q  <= hmem_issue.op2;
          hmem_state  <= HMEM_DRAIN;
        end
        HMEM_DRAIN:
        if (hmem_drain_request && sq_empty && writeback_done) begin
          hmem_state <= HMEM_REQ;
        end
        HMEM_REQ: if (vm_idle) hmem_state <= HMEM_WAIT;
        HMEM_WAIT:
        if (vm_response_hmem) begin
          hmem_trap_q   <= vm_fault;
          hmem_skip_q   <= !vm_fault && vm_skip;
          hmem_cause_q  <= vm_cause;
          hmem_tval_q   <= vm_tval;
          hmem_result_q <= vm_fault ? {1'b1, vm_gptw, vm_gpaddr}
              : (hmem_write ? '0 : hmem_load_ext);
          hmem_state    <= HMEM_DONE;
        end
        HMEM_DONE: if (completion_accepted) hmem_state <= HMEM_IDLE;
        default: hmem_state <= HMEM_IDLE;
      endcase
    end
  end

  always_comb begin
    hmem_completion = '0;
    hmem_completion.valid = hmem_response_valid;
    hmem_completion.dest = hmem_dest_q;
    hmem_completion.generation = hmem_gen_q;
    hmem_completion.pc = hmem_pc_q;
    hmem_completion.npc = hmem_trap_q
        ? `RAPT_PC_LEGALIZE(XLEN, `RAPT_PC_BITS_OF(XLEN), csr_bcast.tvec)
        : hmem_pc_q + rapt_pkg::pc_t'(hmem_c_q ? 2 : 4);
    hmem_completion.prd = hmem_prd_q;
    hmem_completion.rd = hmem_rd_q;
    hmem_completion.result = hmem_result_q;
    hmem_completion.trap = hmem_trap_q;
    hmem_completion.cause = hmem_cause_q;
    hmem_completion.tval = hmem_tval_q;
    hmem_completion.difftest_skip = hmem_skip_q;
    hmem_completion.updates.control_flow = 1'b1;
    hmem_completion.updates.system_state = 1'b1;
    hmem_completion.updates.exception = 1'b1;
  end
endmodule
