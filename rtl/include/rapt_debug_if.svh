/* verilator lint_off DECLFILENAME */
`ifndef RAPT_DEBUG_IF_SVH
`define RAPT_DEBUG_IF_SVH
`include "rapt.svh"

// The cluster link carries independent run control for every hart. A hart
// instance uses NHARTS=1. Abstract register transfers share a selected port.
interface rapt_debug_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int NHARTS = 1
);
  localparam int PcBits = `RAPT_PC_BITS_OF(XLEN);
  logic enable;
  logic [NHARTS-1:0] step, stepie, stopcount, stoptime, resume_valid, resume_ack;
  logic [3*NHARTS-1:0] ebreak, cause;
  logic [2*NHARTS-1:0] prv, resume_prv;
  logic [NHARTS-1:0] virt, resume_virt;
  logic [PcBits*NHARTS-1:0] resume_pc;
  logic fetch_block;
  logic [3:0] hartsel;
  logic csr_sel, csr_we, csr_supported, fpr_sel, fpr_we;
  logic [11:0] reg_addr;
  logic [63:0] reg_wdata, fpr_rdata;
  logic [XLEN-1:0] csr_rdata;
  logic mem_valid, mem_write, mem_ready, mem_error;
  logic [1:0] mem_size;
  logic [XLEN-1:0] mem_addr, mem_wdata, mem_rdata;
  modport dm(
      output enable, step, stepie, stopcount, stoptime, ebreak, resume_valid, resume_pc,
      resume_prv, resume_virt, hartsel, csr_sel, csr_we, fpr_sel, fpr_we, reg_addr, reg_wdata,
      output mem_valid, mem_write, mem_size, mem_addr, mem_wdata,
      input resume_ack, cause, prv, virt, csr_supported, csr_rdata, fpr_rdata, mem_ready, mem_error,
      mem_rdata
  );
  modport hart(
      input enable, step, stepie, stopcount, ebreak, resume_valid, resume_pc, resume_prv,
      resume_virt, csr_sel, csr_we, fpr_sel, fpr_we, reg_addr, reg_wdata,
      input mem_valid, mem_write, mem_size, mem_addr, mem_wdata,
      output resume_ack, cause, prv, virt, fetch_block, csr_supported, csr_rdata, fpr_rdata,
      mem_ready, mem_error, mem_rdata
  );
  modport backend(
      input enable, step, stepie, stopcount, ebreak, resume_valid, resume_pc, resume_prv,
      resume_virt, csr_sel, csr_we, fpr_sel, fpr_we, reg_addr, reg_wdata,
      output resume_ack, cause, prv, virt, fetch_block, csr_supported, csr_rdata, fpr_rdata
  );
  modport rou(
      input enable, step, stepie, stopcount, ebreak, resume_valid, resume_pc, resume_prv,
      resume_virt, csr_sel, csr_we, fpr_sel, fpr_we, reg_addr, reg_wdata,
      output resume_ack, cause, prv, virt, fetch_block, fpr_rdata
  );
  modport mem_access(
      input mem_valid, mem_write, mem_size, mem_addr, mem_wdata,
      output mem_ready, mem_error, mem_rdata
  );
endinterface
`endif
