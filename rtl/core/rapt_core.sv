`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"
`include "rapt_soc_if.svh"
`include "rapt_dpi_c.svh"

// Single-hart composition of frontend, backend and the private L1 memory
// block. A cluster (`rapt.sv`) instantiates cores alongside the L2 subsystem
// and the shared CLINT/PLIC devices. Every memory and MMIO access, including
// cluster-local CLINT or PLIC register windows, leaves through the L2 client
// port; the L2 subsystem owns AXI and the cluster router decodes devices. The
// resulting timer/software/external interrupt levels are gated locally by the
// per-hart CSR enables before reaching the trap/commit logic.
module rapt_core #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit L1dWriteBack = `RAPT_L1D_WRITEBACK,
    // Capabilities of the L2 subsystem behind this hart.
    parameter rapt_pkg::l2_link_config_t L2Link = rapt_pkg::L2LinkConfig,
    parameter bit WithCoherentDma = 0
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input clock,
    output logic writeback_error_o,
    // Device writes are reported before a later SC may complete. Pending
    // holds SC while the platform drains a finite batch of notifications.
    input logic external_write_valid_i,
    input logic external_write_pending_i,
    input logic [XLEN-1:0] external_write_first_i,
    input logic [XLEN-1:0] external_write_last_i,

    // Client port to the cluster's L2 subsystem.
    l2_client_if.client l2_client,

    // CLINT (cluster-level) interrupt levels. CLINT register accesses are
    // routed through the L2 subsystem's AXI master port; the cluster's address
    // decoder forwards them to the shared rapt_clint instance. Interrupt
    // levels and the shared counter feed per-hart CSR/commit logic; CSR
    // time and Sstc must observe software writes to the same counter.
    input clint_timer_int_i,
    input clint_sw_int_i,
    input logic [63:0] mtime_i,

`ifdef RAPT_RVFI
    // RISC-V Formal Interface (RVFI) outputs -- NRET=CommitWidth channels
    output [rapt_pkg::CommitWidth-1:0] rvfi_valid,
    output [rapt_pkg::CommitWidth*64-1:0] rvfi_order,
    output [rapt_pkg::CommitWidth*32-1:0] rvfi_insn,
    output [rapt_pkg::CommitWidth-1:0] rvfi_trap,
    output [rapt_pkg::CommitWidth-1:0] rvfi_halt,
    output [rapt_pkg::CommitWidth-1:0] rvfi_intr,
    output [rapt_pkg::CommitWidth*2-1:0] rvfi_mode,
    output [rapt_pkg::CommitWidth*2-1:0] rvfi_ixl,
    output [rapt_pkg::CommitWidth*5-1:0] rvfi_rs1_addr,
    output [rapt_pkg::CommitWidth*5-1:0] rvfi_rs2_addr,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_rs1_rdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_rs2_rdata,
    output [rapt_pkg::CommitWidth*5-1:0] rvfi_rd_addr,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_rd_wdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_pc_rdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_pc_wdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_mem_addr,
    output [rapt_pkg::CommitWidth*(XLEN/8)-1:0] rvfi_mem_rmask,
    output [rapt_pkg::CommitWidth*(XLEN/8)-1:0] rvfi_mem_wmask,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_mem_rdata,
    output [rapt_pkg::CommitWidth*XLEN-1:0] rvfi_mem_wdata,
`endif

    // External M-mode interrupt line (level). In multi-hart cluster builds
    // this is the per-hart slice of `plic_meip` driven by the cluster PLIC.
    input io_interrupt,

    // External S-mode interrupt line (level), normally PLIC S-context SEIP.
    input s_ext_irq_i,

    // Hart identifier driven by the cluster top. Used only to satisfy CSR
    // reads of `mhartid`; no microarchitectural side-effects.
    input [XLEN-1:0] hart_id_i,

    // RISC-V Debug: external halt request from the cluster Debug Module
    // (level). The core stops dispatching new uops while asserted and
    // reports `halted_o` once the ROB has drained.
    input  logic                                           dm_haltreq_i,
    rapt_debug_if.hart                              debug,
    output logic                                           halted_o,
    // Resume PC reported to the DM (= npc of the youngest committed
    // instruction). Sampled by rapt_dm into dpc on halt entry.
    output logic              [`RAPT_PC_BITS_OF(XLEN)-1:0] halt_pc_o,
    // Single-cycle progress pulse, including synchronous trap delivery.
    output logic                                           commit_fire_o,

    // RISC-V Debug: abstract `access_register` GPR view (committed). Indexed
    // by 5-bit architectural reg number; valid only while `halted_o` is
    // asserted (otherwise rename state may be in flight).
    output logic [XLEN-1:0] dbg_gpr_rdata_o,
    // Debug GPR write back into the PRF (single-cycle pulse). Caller must
    // guarantee `halted_o`. x0 writes are dropped inside rapt_prf.
    input  logic            dbg_gpr_we_i,
    input  logic [     4:0] dbg_gpr_addr_i,
    input  logic [XLEN-1:0] dbg_gpr_wdata_i,

    input reset
);
  if ((XLEN == 64 && (`RAPT_PADDR_BITS < 32 || `RAPT_PADDR_BITS > 38))
      || (XLEN == 32 && `RAPT_PADDR_BITS != 32)) begin : g_invalid_pa_config
    $error(
        "RAPT_PADDR_BITS: RV64 supports 32..38 and RV32 requires 32. The PMA map remains 32-bit."
    );
    // Also reject when the caller permits nonfatal Verilator warnings.
    RAPT_PADDR_BITS_OUT_OF_RANGE_RV64_32_TO_38_RV32_32 invalid_pa_configuration ();
  end
  if (XLEN == 64 && `RAPT_PMPADDR_BITS != `RAPT_PADDR_BITS - 2) begin : g_invalid_pmp_width
    $error("RAPT_PMPADDR_BITS must equal RAPT_PADDR_BITS - 2 on RV64");
    RAPT_PMPADDR_BITS_MUST_EQUAL_PADDR_BITS_MINUS_2 invalid_pmp_configuration ();
  end

  idu_rnu_if idu_rnu ();
  ifu_l1i_if ifu_l1i ();
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rapt_recovery_if recovery ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_if cache_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  logic memory_data_idle;
  logic unused_writeback_idle;
  logic frontend_empty, backend_empty, sq_empty;
  logic history_restore;
  logic [63:0] snapshot_ghr, restore_ghr;
  logic [7:0] snapshot_phr, restore_phr;
  logic [15:0] snapshot_ras_ckpt, restore_ras_ckpt;

  // Constant operands travel as selectors from decode to the ROU dispatch
  // lanes; frontend and backend must agree on the encoding.
  rapt_frontend #(
      .XLEN(XLEN),
      .DerivedConstants(1'b1)
  ) frontend (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .recovery(recovery),
      .ifu_l1i(ifu_l1i),
      .idu_rnu(idu_rnu),
      .empty_o(frontend_empty),
      .snapshot_ghr(snapshot_ghr),
      .snapshot_phr(snapshot_phr),
      .snapshot_ras_ckpt(snapshot_ras_ckpt),
      .history_restore(history_restore),
      .restore_ghr(restore_ghr),
      .restore_phr(restore_phr),
      .restore_ras_ckpt(restore_ras_ckpt)
  );

  logic cache_writeback_done;
  logic cache_writeback_drain;
  logic cache_writeback_clean, cache_writeback_cbo, cache_writeback_cbo_invalidate;
  logic [XLEN-1:6] cache_writeback_block;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] ifetch_gpf_gpa_q;
  logic ifetch_gpf_ptw_q;
  always_ff @(posedge clock) begin
    if (reset) begin
      ifetch_gpf_gpa_q <= '0;
      ifetch_gpf_ptw_q <= 1'b0;
    end else if (ifu_l1i.valid && ifu_l1i.trap && ifu_l1i.consumed && !ifu_l1i.cancel) begin
      ifetch_gpf_gpa_q <= ifu_l1i.gpf_gpa;
      ifetch_gpf_ptw_q <= ifu_l1i.gpf_ptw;
    end
  end
`endif
  // Partition rapt_debug_if outputs strictly by owning submodule so every
  // interface output has a single driver across synthesis boundaries.
  rapt_debug_if #(.XLEN(XLEN)) backend_debug ();
  rapt_debug_if #(.XLEN(XLEN)) mem_debug ();

  assign backend_debug.enable = debug.enable;
  assign backend_debug.step = debug.step;
  assign backend_debug.stepie = debug.stepie;
  assign backend_debug.stopcount = debug.stopcount;
  assign backend_debug.ebreak = debug.ebreak;
  assign backend_debug.resume_valid = debug.resume_valid;
  assign backend_debug.resume_pc = debug.resume_pc;
  assign backend_debug.resume_prv = debug.resume_prv;
  assign backend_debug.resume_virt = debug.resume_virt;
  assign backend_debug.csr_sel = debug.csr_sel;
  assign backend_debug.csr_we = debug.csr_we;
  assign backend_debug.fpr_sel = debug.fpr_sel;
  assign backend_debug.fpr_we = debug.fpr_we;
  assign backend_debug.reg_addr = debug.reg_addr;
  assign backend_debug.reg_wdata = debug.reg_wdata;
  assign debug.resume_ack = backend_debug.resume_ack;
  assign debug.cause = backend_debug.cause;
  assign debug.prv = backend_debug.prv;
  assign debug.virt = backend_debug.virt;
  assign debug.fetch_block = backend_debug.fetch_block;
  assign debug.csr_supported = backend_debug.csr_supported;
  assign debug.csr_rdata = backend_debug.csr_rdata;
  assign debug.fpr_rdata = backend_debug.fpr_rdata;

  assign mem_debug.mem_valid = debug.mem_valid;
  assign mem_debug.mem_write = debug.mem_write;
  assign mem_debug.mem_size = debug.mem_size;
  assign mem_debug.mem_addr = debug.mem_addr;
  assign mem_debug.mem_wdata = debug.mem_wdata;
  assign debug.mem_ready = mem_debug.mem_ready;
  assign debug.mem_error = mem_debug.mem_error;
  assign debug.mem_rdata = mem_debug.mem_rdata;

  rapt_backend #(
      .WithCoherentDma(WithCoherentDma),
      .XLEN(XLEN),
      .RegisteredDrainCompletion(1'b1),
      .CompactFpOperands(1'b1),
      .RegisteredDispatchPayload(1'b1),
      .DerivedConstants(1'b1),
      .LocalIntegerWake(1'b1),
      .LocalMemoryWake(1'b1),
      .LocalFpWake(1'b1),
      // Pipeline every completion broadcast. Local ALQ/BRQ captures keep
      // integer, branch-link and MUL latency; FPQ keeps FP-to-FP latency.
      .RegisteredOperandWakePorts(
          ((rapt_pkg::CompletionPorts'(1) << rapt_pkg::IntegerIssuePorts) - 1'b1)
          | (rapt_pkg::CompletionPorts'(1) << rapt_pkg::completion_branch_port(
          rapt_pkg::CoreConfig
      )) | (rapt_pkg::CompletionPorts'(1) << rapt_pkg::completion_memory_port(
          rapt_pkg::CoreConfig
      )) | (rapt_pkg::CompletionPorts'(1) << rapt_pkg::completion_mul_port(
          rapt_pkg::CoreConfig
      )) | (rapt_pkg::CompletionPorts'(1) << rapt_pkg::completion_fpu_port(
          rapt_pkg::CoreConfig
      )))
  ) backend (
      .data_idle_i(memory_data_idle),
      .writeback_done(cache_writeback_done),
      .writeback_drain(cache_writeback_drain),
      .writeback_clean(cache_writeback_clean),
      .writeback_cbo(cache_writeback_cbo),
      .writeback_cbo_invalidate(cache_writeback_cbo_invalidate),
      .writeback_block(cache_writeback_block),
      .clock(clock),
      .sram_ctrl_i(sram_ctrl_i),
      .reset(reset),
      .idu_rnu(idu_rnu),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .recovery(recovery),
      .snapshot_ghr(snapshot_ghr),
      .snapshot_phr(snapshot_phr),
      .snapshot_ras_ckpt(snapshot_ras_ckpt),
      .history_restore(history_restore),
      .restore_ghr(restore_ghr),
      .restore_phr(restore_phr),
      .restore_ras_ckpt(restore_ras_ckpt),
      .pmp_update(pmp_update),
      .lsu_l1d(lsu_l1d),
      .exu_l1d(exu_l1d),
      .empty_o(backend_empty),
      .sq_empty_o(sq_empty),
      .clint_timer_int_i(clint_timer_int_i),
      .clint_sw_int_i(clint_sw_int_i),
      .mtime_i(mtime_i),
      .io_interrupt(io_interrupt),
      .s_ext_irq_i(s_ext_irq_i),
      .hart_id_i(hart_id_i),
      .dm_haltreq_i(dm_haltreq_i),
      .debug(backend_debug),
      .halted_o(halted_o),
      .halt_pc_o(halt_pc_o),
      .commit_fire_o(commit_fire_o),
      .dbg_gpr_rdata_o(dbg_gpr_rdata_o),
      .dbg_gpr_we_i(dbg_gpr_we_i),
      .dbg_gpr_addr_i(dbg_gpr_addr_i),
`ifdef RAPT_H_EXTENSION
      .ifetch_gpf_gpa_i(ifetch_gpf_gpa_q),
      .ifetch_gpf_ptw_i(ifetch_gpf_ptw_q),
`endif
      .dbg_gpr_wdata_i(dbg_gpr_wdata_i)
`ifdef RAPT_RVFI,
      .rvfi_valid(rvfi_valid)
      , .rvfi_order(rvfi_order)
      , .rvfi_insn(rvfi_insn)
      , .rvfi_trap(rvfi_trap)
      , .rvfi_halt(rvfi_halt)
      , .rvfi_intr(rvfi_intr)
      , .rvfi_mode(rvfi_mode)
      , .rvfi_ixl(rvfi_ixl)
      , .rvfi_rs1_addr(rvfi_rs1_addr)
      , .rvfi_rs2_addr(rvfi_rs2_addr)
      , .rvfi_rs1_rdata(rvfi_rs1_rdata)
      , .rvfi_rs2_rdata(rvfi_rs2_rdata)
      , .rvfi_rd_addr(rvfi_rd_addr)
      , .rvfi_rd_wdata(rvfi_rd_wdata)
      , .rvfi_pc_rdata(rvfi_pc_rdata)
      , .rvfi_pc_wdata(rvfi_pc_wdata)
      , .rvfi_mem_addr(rvfi_mem_addr)
      , .rvfi_mem_rmask(rvfi_mem_rmask)
      , .rvfi_mem_wmask(rvfi_mem_wmask)
      , .rvfi_mem_rdata(rvfi_mem_rdata)
      , .rvfi_mem_wdata(rvfi_mem_wdata)
`endif
  );

  logic ifetch_io_authorized, ifetch_io_start;
  logic [`RAPT_PC_BITS_OF(XLEN)-1:0] ifetch_io_owner_pc;
  rapt_ifetch_io_guard #(
      .XLEN(XLEN)
  ) ifetch_io_guard (
      .clock(clock),
      .reset(reset),
      .owner_pc(ifetch_io_owner_pc),
      .frontier_pc(halt_pc_o),
      // This is exactly the ROU event that updates commit_npc_q, including
      // asynchronous traps taken without an ordinary instruction retirement.
      .frontier_advance(commit_fire_o || cmu_bcast.time_trap),
      .blocked(ifu_l1i.cancel || cmu_bcast.fence_time || dm_haltreq_i || backend_debug.fetch_block),
      .pipeline_empty(frontend_empty && backend_empty),
      .memory_idle(sq_empty && memory_data_idle),
      .io_start(ifetch_io_start),
      .authorized(ifetch_io_authorized)
  );
  rapt_debug_l1d #(
      .XLEN(XLEN)
  ) debug_memory (
      .clock(clock),
      .reset(reset),
      .debug(mem_debug),
      .core(lsu_l1d),
      .cache(cache_l1d)
  );
  rapt_memory #(
      .DebugPort(1'b1),
      .XLEN(XLEN),
      .WithCoherentDma(WithCoherentDma),
      .L1dWriteBack(L1dWriteBack),
      .L2Link(L2Link)
  ) memory_subsystem (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .ifu_l1i(ifu_l1i),
      .lsu_l1d(cache_l1d),
      .exu_l1d(exu_l1d),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .pmp_update(pmp_update),
      .l2_client(l2_client),
      .ifetch_io_authorized_i(ifetch_io_authorized),
      .ifetch_io_start_o(ifetch_io_start),
      .ifetch_io_owner_pc_o(ifetch_io_owner_pc),
      .data_idle_o(memory_data_idle),
      .writeback_idle_o(unused_writeback_idle),
      .writeback_done_o(cache_writeback_done),
      .stores_empty_i(sq_empty),
      .writeback_drain_i(cache_writeback_drain),
      .writeback_clean_i(cache_writeback_clean),
      .writeback_cbo_i(cache_writeback_cbo),
      .writeback_cbo_invalidate_i(cache_writeback_cbo_invalidate),
      .writeback_block_i(cache_writeback_block),
      .writeback_error_o(writeback_error_o),
      .external_write_valid_i(external_write_valid_i),
      .external_write_pending_i(external_write_pending_i),
      .external_write_first_i(external_write_first_i),
      .external_write_last_i(external_write_last_i)
  );

endmodule
