/* verilator lint_off DECLFILENAME */
`ifndef RAPT_RO_IF_SVH
`define RAPT_RO_IF_SVH
`include "rapt.svh"

/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off UNUSEDPARAM */

// Read-only allocation-owner directory.  The ROB is the sole writer; core
// composition may attach any number of independent completion/early-wakeup
// guards without feeding producer signals back through the ROB module.
interface rob_completion_owner_if #(
    parameter int ENTRIES = `RAPT_ROB_SIZE,
    parameter int INDEX_BITS = ENTRIES > 1 ? $clog2(ENTRIES) : 1,
    parameter int GENERATION_BITS = `RAPT_ROB_GENERATION_BITS,
    parameter int PLEN = `RAPT_PHY_LEN,
    parameter int RLEN = `RAPT_REG_LEN
);
  logic [ENTRIES-1:0] live;
  logic [ENTRIES-1:0] executing;
  logic [GENERATION_BITS-1:0] generation[ENTRIES];
  logic [PLEN-1:0] prd[ENTRIES];
  logic [RLEN-1:0] rd[ENTRIES];
  rapt_pkg::fp_phys_t fp_prd[ENTRIES];
  modport owner(output live, executing, generation, prd, rd, fp_prd);
  modport guard(input live, executing, generation, prd, rd, fp_prd);
endinterface

interface rou_csr_if #(
    parameter int XLEN = `RAPT_XLEN
);
  localparam int PcBits = `RAPT_PC_BITS_OF(XLEN);
  logic [PcBits-1:0] pc;

  logic csr_wen;
  logic [XLEN-1:0] csr_wdata;
  logic [11:0] csr_addr;
  logic fp_flags_valid;
  logic [4:0] fp_flags;
  logic fp_dirty;

  logic ecall;
  logic ebreak;
  logic mret;
  logic sret;

  logic trap;
  logic [XLEN-1:0] tval;
  logic [XLEN-1:0] tval2;
  logic [XLEN-1:0] htinst;
  logic explicit_guest_trap;
  logic [XLEN-1:0] cause;

  logic valid;

  logic [rapt_pkg::index_bits(rapt_pkg::CommitWidth+1)-1:0] retire_count;
  logic fence_retired;

  logic debug_access, debug_enable, debug_resume, stopcount;
  logic [1:0] resume_prv;
  logic resume_virt;

  modport in(
      input debug_access, debug_enable, debug_resume, stopcount, resume_prv, resume_virt,
      input pc,
      input csr_wen, csr_wdata, csr_addr, fp_flags_valid, fp_flags, fp_dirty,
      input ecall, ebreak, mret, sret,
      input trap, tval, tval2, htinst, explicit_guest_trap, cause,
      input valid,
      input retire_count, fence_retired
  );
  modport out(
      output debug_access, debug_enable, debug_resume, stopcount, resume_prv, resume_virt,
      output pc,
      output csr_wen, csr_wdata, csr_addr, fp_flags_valid, fp_flags, fp_dirty,
      output ecall, ebreak, mret, sret,
      output trap, tval, tval2, htinst, explicit_guest_trap, cause,
      output valid,
      output retire_count, fence_retired
  );
endinterface

interface rou_lsu_if #(
    parameter int XLEN = `RAPT_XLEN
);
  logic store, second_store;
  logic [$clog2(`RAPT_ROB_SIZE)-1:0] dest, second_dest;
  // Retirement marks an existing SQ owner; it never transfers store payload.
  // The virtual address remains an independent ownership assertion witness.
  logic [XLEN-1:0] sq_vaddr, second_sq_vaddr;
  logic [`RAPT_PC_BITS_OF(XLEN)-1:0] pc;
  logic valid;

  logic sq_ready;
  logic sq_empty;
  modport in(
      input store, dest, sq_vaddr, pc, valid, second_store, second_dest, second_sq_vaddr,
      output sq_ready, sq_empty
  );
  modport out(
      output store, dest, sq_vaddr, pc, valid, second_store, second_dest, second_sq_vaddr,
      input sq_ready, sq_empty
  );
endinterface

interface rou_cmu_if #(
    parameter int Width = rapt_pkg::CommitWidth,
    parameter unsigned PLEN = `RAPT_PHY_LEN,
    parameter unsigned RLEN = `RAPT_REG_LEN,
    parameter int XLEN = `RAPT_XLEN
);
  typedef struct packed {
    logic [RLEN-1:0] rd;
    logic [31:0] inst;
    rapt_pkg::ras_action_t ras;
    logic [`RAPT_PC_BITS_OF(XLEN)-1:0] pc, npc;
    logic [PLEN-1:0] prd, prs;
    logic ebreak, difftest_skip, valid, c, trap, atomic;
`ifdef RAPT_V_EXTENSION
    logic vset;
`endif
    logic ben, jen, jren, branch_mispredict, btaken;
`ifdef RAPT_RVFI
    logic rvfi_trap;
    logic [XLEN-1:0] rvfi_npc, rvfi_mem_addr, rvfi_mem_wdata, rvfi_mem_result;
    logic rvfi_mem_wen;
    logic [31:0] rvfi_inst;
`endif
  } slot_t;
  slot_t slot[Width];
  logic [`RAPT_PC_BITS_OF(XLEN)-1:0] next_pc, branch_target_pc, redirect_pc;
  rapt_pkg::tage_meta_t tage_meta, prior_tage_meta;
  logic btaken, ben, jen, jren, atomic_sc;
  logic fence_time, fence_i, flush_pipe, flush_redirect, time_trap;
  logic sfence_valid, sfence_all_vpn, sfence_all_asid;
  logic [35:0] sfence_vpn;
  logic [8:0] sfence_asid;
  logic data_context_change, fetch_context_stable;
  logic cbo_inval;
  logic [XLEN-1:6] cbo_block;
  logic [$clog2(`RAPT_ROB_SIZE)-1:0] rob_head;
  modport out(
      output slot, next_pc, branch_target_pc, tage_meta, prior_tage_meta,
      output redirect_pc, btaken, ben, jen, jren,
      output atomic_sc, fence_time, fence_i,
      output sfence_valid, sfence_all_vpn, sfence_all_asid, sfence_vpn, sfence_asid,
      output cbo_inval, cbo_block, flush_pipe, flush_redirect,
      data_context_change, fetch_context_stable, time_trap, rob_head
  );
  modport in(
      input slot, next_pc, branch_target_pc, tage_meta, prior_tage_meta,
      input redirect_pc, btaken, ben, jen, jren,
      input atomic_sc, fence_time, fence_i,
      input sfence_valid, sfence_all_vpn, sfence_all_asid, sfence_vpn, sfence_asid,
      input cbo_inval, cbo_block, flush_pipe, flush_redirect,
      data_context_change, fetch_context_stable, time_trap, rob_head
  );
endinterface

/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

`endif  // RAPT_RO_IF_SVH
