`include "rapt.svh"
`include "rapt_if.svh"

// Architectural retirement output formatting, commit next-PC & flush redirect
// pipeline, SFENCE descriptor capture, FP flag accumulation, CBO/writeback
// maintenance signals, and CSR/LSU commit interface drivers.
module rapt_rou_commit_out #(
    parameter type RetireUopT = logic,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int unsigned ROB_SIZE = rapt_pkg::CoreConfig.rob_entries,
    parameter int unsigned RBits = rapt_pkg::index_bits(ROB_SIZE),
    parameter int unsigned NumSlots = rapt_pkg::CoreConfig.dispatch_width,
    parameter int unsigned CommitWidth = rapt_pkg::CoreConfig.commit_width,
    parameter int unsigned CommitSlotBits = rapt_pkg::index_bits(CommitWidth),
    parameter int unsigned NumCompletions = rapt_pkg::CoreConfig.completion_ports,
    parameter int unsigned SystemPort = rapt_pkg::IntegerSystemPort,
    parameter int unsigned GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int unsigned XLEN = rapt_pkg::CoreConfig.xlen,
    parameter int unsigned PcW = `RAPT_PC_BITS_OF(XLEN)
) (
    input logic clock,
    input logic flush_pipe,
    input logic [RBits-1:0] rob_head,
    input logic [RBits-1:0] rob_tail,
    input logic [ROB_SIZE-1:0] rob_entry_busy,
    input logic [GenerationBits-1:0] h0_generation,
    input logic h0_csr_wen,
    input logic h0_atomic,
    input logic branch_btaken,
    input logic store_trap,
    input logic youngest_trap,
    input logic commit_fp_flags_valid[CommitWidth],
    input logic [4:0] commit_fp_flags[CommitWidth],
    input logic commit_fire[CommitWidth],
    input int unsigned commit_count,
    input logic [RBits-1:0] commit_index[CommitWidth],
    /* verilator lint_off UNUSEDSIGNAL */
    input RetireUopT commit_uop[CommitWidth+1],
    input RetireUopT youngest_uop,
    input RetireUopT branch_uop,
    input RetireUopT prior_branch_uop,
    input RetireUopT store_uop,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic deq_fire[NumSlots],
    input logic [PcW-1:0] alloc_next_pc[NumSlots],
    input logic branch_commit_valid,
    input logic prior_branch_commit_valid,
    input logic [CommitSlotBits-1:0] branch_commit_slot,
    input logic [RBits-1:0] store_commit,
    input logic store_commit_valid,
    input logic [RBits-1:0] second_store_commit,
    input logic second_store_valid,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [XLEN-1:0] store_addr_witness_0,
    input logic [XLEN-1:0] store_addr_witness_1,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic completion_valid[NumCompletions],
    input CompletionT completion[NumCompletions],
    input logic fp_commit_valid[CommitWidth],
    input logic fp_retire_valid[CommitWidth],
    input logic [11:0] serial_imm,
    input logic [PcW-1:0] trap_vector,
    input logic recieved_trap,
    input logic [PcW-1:0] trap_pc,
    input logic [XLEN-1:0] trap_cause,
    input logic head0_valid,
    input logic head0_fetch_changes,
    input logic head_trap_q0,
    input logic head_drain_q,
    input logic head_cbo_q,
    input logic head_cbo_inval_q,
    input logic head_fence_time_q,
    input logic head_fence_i_kind_q,
    input logic oldest_exception_valid,
    input logic [5:0] oldest_exception_cause,
    input logic [XLEN-1:0] oldest_exception_tval,
    input logic recovery_pending,
    input logic recovery_owner_current,
    input logic [RBits-1:0] recovery_owner,
    input logic [PcW-1:0] recovery_target,
    input logic debug_enable,
    input logic debug_step,
    input logic debug_break_entry,
    input logic debug_halt_flush,
    input logic debug_resume_flush,
    input logic [PcW-1:0] debug_resume_pc,
    input logic [1:0] debug_resume_prv,
    input logic debug_resume_virt,
    input logic debug_stopcount,
    input logic debug_drain_req,
    input logic debug_csr_sel,
    input logic debug_csr_we,
    input logic [11:0] debug_reg_addr,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [63:0] debug_reg_wdata,
    /* verilator lint_on UNUSEDSIGNAL */
`ifdef RAPT_H_EXTENSION
    input logic [XLEN-1:2] oldest_exception_gpaddr,
    input logic oldest_exception_gptw,
    input logic oldest_exception_explicit_guest,
`endif
    output logic [PcW-1:0] commit_npc[CommitWidth],
    output logic [PcW-1:0] commit_npc_q,
    output logic [PcW-1:0] youngest_npc,
    output logic flush_apply,
    output logic [PcW-1:0] flush_target_r,
    output logic writeback_drain,
    output logic writeback_clean,
    output logic writeback_cbo,
    output logic writeback_cbo_invalidate,
    output logic [XLEN-1:6] writeback_block,
    output logic [PcW-1:0] cmu_next_pc,
    output rapt_pkg::tage_meta_t cmu_tage_meta,
    output rapt_pkg::tage_meta_t cmu_prior_tage_meta,
    output logic [PcW-1:0] cmu_branch_target_pc,
    output logic cmu_ben,
    output logic cmu_jen,
    output logic cmu_jren,
    output logic cmu_btaken,
    output logic cmu_atomic_sc,
    output logic cmu_fence_i,
    output logic cmu_fence_time,
    output logic cmu_sfence_valid,
    output logic cmu_sfence_all_vpn,
    output logic cmu_sfence_all_asid,
    output logic [35:0] cmu_sfence_vpn,
    output logic [8:0] cmu_sfence_asid,
    output logic cmu_cbo_inval,
    output logic [XLEN-1:6] cmu_cbo_block,
    output logic cmu_flush_pipe,
    output logic cmu_flush_redirect,
    output logic cmu_fetch_context_stable,
    output logic [PcW-1:0] cmu_redirect_pc,
    output logic cmu_time_trap,
    output logic cmu_data_context_change,
    output logic [RBits-1:0] cmu_rob_head,
    output logic fp_commit_dirty,
    rou_csr_if.out rou_csr,
    rou_lsu_if.out rou_lsu,
    input logic reset
);
  localparam int RetireBits = rapt_pkg::index_bits(rapt_pkg::CommitWidth + 1);

  // CSR/system operations enter only an empty ROB and block younger allocation.
  // Thus at most one CSR write payload can be live; keep it once, not per ROB
  // entry. The per-entry csr_wen bit still owns commit and trap cancellation.
  logic [XLEN-1:0] csr_wdata_q;
  always_ff @(posedge clock) begin
    for (int p = 0; p < NumCompletions; p++)
    if (completion_valid[p] && completion[p].updates.system_state && completion[p].csr_wen)
      csr_wdata_q <= completion[p].csr_wdata;
  end

  // CBO is serializing and has one live owner. Retain its translated physical
  // block address for the inclusive L2 directory.
  logic [XLEN-1:6] cbo_block_q;
  always_ff @(posedge clock) begin
    for (int p = 0; p < NumCompletions; p++)
    if (completion_valid[p] && completion[p].dest == rob_head && head_cbo_q)
      cbo_block_q <= completion[p].sq_waddr[XLEN-1:6];
  end

  assign writeback_drain = !reset && (head_drain_q || debug_drain_req);
  // FENCE.I and debug halt publish dirty data. In particular, SBA stack reads
  // used by GDB's unwinder must see committed spills before halted is reported.
  // Translation fences and ordinary FENCE preserve dirty cache contents.
  // The decoded kind distinguishes FENCE.I from SFENCE, which also carries fence_i.
  assign writeback_clean = !reset && (debug_drain_req
      || (head_drain_q && !head_trap_q0 && head_fence_i_kind_q));
  // The IOQ completion has already translated and checked this block. ZERO
  // owns an SQ entry and therefore never requests this precommit operation.
  assign writeback_cbo = !reset && head_drain_q && !head_trap_q0 && head_cbo_q;
  assign writeback_cbo_invalidate = writeback_cbo && head_cbo_inval_q;
  assign writeback_block = cbo_block_q;

  // Mispredicts, atomics, and CSR ops that do not change fetch translation may
  // consume the prefetch started on this flush. Privilege, page-table, PMP,
  // fence.i, and sfence updates are visible only after this edge.
  wire fetch_context_changes = debug_halt_flush || debug_resume_flush || recieved_trap
      || debug_step || debug_break_entry || (commit_fire[0] && head0_fetch_changes);
  logic [PcW-1:0] xret_npc_q;
  logic fetch_context_stable;

  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_npc
    wire [RBits-1:0] successor = RBits'((int'(commit_index[c]) + 1) % ROB_SIZE);
    wire [RBits-1:0] owner = commit_index[c];
    always_comb begin
      if (recovery_pending && recovery_owner_current && owner == recovery_owner)
        commit_npc[c] = recovery_target;
      else if (commit_uop[c].execute.sys.mret || commit_uop[c].execute.sys.sret)
        commit_npc[c] = xret_npc_q;
      else if (successor != rob_tail && rob_entry_busy[successor])
        commit_npc[c] = {commit_uop[c+1].pc, 1'b0};
      else commit_npc[c] = youngest_npc;
    end
  end

  assign cmu_next_pc = debug_resume_flush ? debug_resume_pc
      : debug_break_entry ? {commit_uop[0].pc, 1'b0} : debug_halt_flush ? commit_npc_q
      : recieved_trap || youngest_trap
      || youngest_uop.execute.sys.ecall || youngest_uop.execute.sys.ebreak
      ? trap_vector : commit_npc[commit_count != 0 ? commit_count-1 : 0];

  // Redirect payload is published only by flush_apply on the following cycle.
  always_ff @(posedge clock) begin
    if (flush_pipe) flush_target_r <= cmu_next_pc;
  end
  always_ff @(posedge clock) begin
    if (reset) begin
      flush_apply <= 1'b0;
      fetch_context_stable <= 1'b0;
      commit_npc_q <= PcW'(`RAPT_PC_INIT);
    end else begin
      flush_apply <= flush_pipe;
      fetch_context_stable <= flush_pipe && !fetch_context_changes;
      if (head0_valid || debug_resume_flush) commit_npc_q <= cmu_next_pc;
    end
  end
  always_ff @(posedge clock) begin
    for (int s = 0; s < NumSlots; s++) begin
      if (deq_fire[s]) youngest_npc <= alloc_next_pc[s];
    end
    if (recovery_pending && recovery_owner_current) youngest_npc <= recovery_target;
    for (int p = 0; p < NumCompletions; p++) begin
      if (completion_valid[p] && completion[p].dest == rob_head
          && (commit_uop[0].execute.sys.mret || commit_uop[0].execute.sys.sret))
        xret_npc_q <= completion[p].npc;
    end
  end

  assign cmu_tage_meta = branch_uop.execute.branch.tage_meta;
  assign cmu_prior_tage_meta = prior_branch_commit_valid
      ? prior_branch_uop.execute.branch.tage_meta : '0;
  assign cmu_branch_target_pc = commit_npc[branch_commit_slot];
  assign cmu_ben = branch_commit_valid && branch_uop.execute.branch.conditional;
  assign cmu_jen = branch_commit_valid && branch_uop.execute.branch.jump;
  assign cmu_jren = branch_commit_valid && branch_uop.execute.branch.indirect;
  assign cmu_btaken = branch_btaken;
  assign cmu_atomic_sc = h0_atomic && commit_uop[0].execute.int_op.atomic_sc;
  // Interrupts and faulting heads must not publish instruction maintenance.
  // Keep the decoder serialization flags; SFENCE/SINVAL only maintain translation.
  // A debugger may have patched an instruction through SBA while halted.
  assign cmu_fence_i = debug_resume_flush || (commit_fire[0] && !head_trap_q0
      && commit_uop[0].execute.sys.fence_i
      && (`RAPT_SFENCE_KEEP_STATE < 2 || !commit_uop[0].execute.sys.fence));
  assign cmu_fence_time = commit_fire[0] && !head_trap_q0 && head_fence_time_q;

  // A serializing fence owns the head while its resolved completion arrives.
  // Use the accepted completion, not dispatch operands that may still have tags.
  if (`RAPT_SFENCE_SELECTIVE != 0) begin : g_sfence_descriptor
    localparam int VpnBits = XLEN == 64 ? 36 : 20;
    logic valid_q;
    logic [VpnBits+9:0] payload_q;
    logic [RBits-1:0] owner_q;
    logic [GenerationBits-1:0] generation_q;
    logic head_sfence, owner_matches;
    assign head_sfence   = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_TRANSLATION;
    assign owner_matches = valid_q && owner_q == rob_head && generation_q == h0_generation;
    always_ff @(posedge clock) begin
      if (reset || flush_pipe || (commit_fire[0] && head_sfence)) begin
        valid_q <= 1'b0;
      end else if (completion_valid[SystemPort] && completion[SystemPort].dest == rob_head
          && head_sfence && !completion[SystemPort].trap) begin
        // Only the ALU/CSR pipe can produce a resolved translation descriptor.
        valid_q <= 1'b1;
        payload_q <= completion[SystemPort].result[VpnBits+9:0];
        owner_q <= completion[SystemPort].dest;
        generation_q <= completion[SystemPort].generation;
      end
    end
    for (genvar p = 0; p < NumCompletions; p++) begin : g_descriptor_source
      `RAPT_SVA_IMPLY(clock, reset || flush_pipe, SFENCE_SYSTEM_PORT,
                      completion_valid[p] && completion[p].dest == rob_head && head_sfence
                      && !completion[p].trap,
                      p == SystemPort)
    end
    assign cmu_sfence_all_vpn = serial_imm[0];
    assign cmu_sfence_all_asid = serial_imm[1];
    assign cmu_sfence_vpn = 36'(payload_q[VpnBits-1:0]);
    assign cmu_sfence_asid = payload_q[VpnBits+:9];
    assign cmu_sfence_valid = cmu_fence_time && head_sfence && owner_matches
        && (cmu_sfence_all_vpn || !payload_q[VpnBits+9]);
    `RAPT_SVA_IMPLY(clock, reset, SFENCE_DESCRIPTOR_OWNED, cmu_fence_time && head_sfence,
                    owner_matches)
  end else begin : g_full_sfence
    assign cmu_sfence_valid = 1'b0;
    assign cmu_sfence_all_vpn = 1'b0;
    assign cmu_sfence_all_asid = 1'b0;
    assign cmu_sfence_vpn = '0;
    assign cmu_sfence_asid = '0;
  end

`ifdef RAPT_SVA_ACTIVE
  wire maintenance_retires = commit_fire[0] && !recieved_trap && !head_trap_q0;
  wire maintenance_requested = (cmu_fence_i || cmu_fence_time) && !debug_resume_flush;
`endif
  `RAPT_SVA_IMPLY(clock, reset, ROB_MAINTENANCE_NEEDS_RETIRE, maintenance_requested,
                  maintenance_retires)

  // CBOM drains the SQ and cleans its physical block before retirement.
  // ZERO instead uses its committed SQ store descriptor.
  // A successful serializing CBO completion supplies its block offset.
  // With an inclusive write-back L2, cbo.clean must also push dirty lines
  // out of L2 to main memory for non-coherent DMA masters.
  wire head_cbo_clean = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_CBO_CLEAN;
  assign cmu_cbo_inval = commit_fire[0] && !recieved_trap && !head_trap_q0
      && (head_cbo_inval_q || (rapt_pkg::L2LinkConfig.cache && head_cbo_clean));
  assign cmu_cbo_block = cbo_block_q;
  assign cmu_flush_pipe = flush_pipe;
  assign cmu_flush_redirect = flush_apply;
  assign cmu_fetch_context_stable = fetch_context_stable;
  assign cmu_redirect_pc = flush_target_r;
  assign cmu_time_trap = recieved_trap;
  wire counter_write = serial_imm inside {
    `RAPT_CSR_MCYCLE_, `RAPT_CSR_MCYCLEH, `RAPT_CSR_MINSTRET, `RAPT_CSR_MINSTRETH,
    [`RAPT_CSR_MHPMCOUNTER3:`RAPT_CSR_MHPMCOUNTER31],
    [`RAPT_CSR_MHPMCOUNTER3H:`RAPT_CSR_MHPMCOUNTER31H]
  };
  assign cmu_data_context_change = debug_halt_flush || debug_resume_flush
      || (commit_fire[0] && (head_trap_q0 || commit_uop[0].execute.sys.ecall
          || commit_uop[0].execute.sys.ebreak || commit_uop[0].execute.sys.mret
          || commit_uop[0].execute.sys.sret
          || (rou_csr.csr_wen && !rapt_pkg::local_trap_csr(serial_imm) && !counter_write)));
  assign cmu_rob_head = rob_head;

  // Floating-point flags accumulate only across the actual in-order retire
  // prefix. Several FP instructions (including WAWs) may retire together;
  // younger speculative results and faulting instructions have no CSR effect.
  logic fp_commit_flags_valid;
  logic [4:0] fp_commit_flags;
  always_comb begin
    fp_commit_flags_valid = 1'b0;
    fp_commit_flags = '0;
    fp_commit_dirty = 1'b0;
    for (int c = 0; c < CommitWidth; c++) begin
      if (fp_commit_valid[c]) begin
        fp_commit_flags_valid |= commit_fp_flags_valid[c];
        if (commit_fp_flags_valid[c]) fp_commit_flags |= commit_fp_flags[c];
        fp_commit_dirty |= fp_retire_valid[c] || (commit_fp_flags_valid[c] && |commit_fp_flags[c]);
      end
    end
  end

  wire commit_trap = head_trap_q0;
  assign rou_csr.pc = recieved_trap ? trap_pc : {commit_uop[0].pc, 1'b0};
  assign rou_csr.debug_access = debug_csr_sel;
  assign rou_csr.debug_enable = debug_enable;
  assign rou_csr.debug_resume = debug_resume_flush;
  assign rou_csr.resume_prv = debug_resume_prv;
  assign rou_csr.resume_virt = debug_resume_virt;
  assign rou_csr.stopcount = debug_stopcount;
  wire commit_csr_write = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.valid
      && h0_csr_wen;
  assign rou_csr.csr_wen = debug_csr_sel ? debug_csr_we : commit_csr_write;
  assign rou_csr.csr_wdata = debug_csr_sel ? XLEN'(debug_reg_wdata) : csr_wdata_q;
  assign rou_csr.csr_addr = debug_csr_sel ? debug_reg_addr : serial_imm;
  assign rou_csr.fp_flags_valid = fp_commit_flags_valid;
  assign rou_csr.fp_flags = fp_commit_flags;
  assign rou_csr.fp_dirty = fp_commit_dirty;
  assign rou_csr.ecall = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.ecall;
  assign rou_csr.ebreak = !recieved_trap && !commit_trap && !debug_break_entry
      && commit_uop[0].execute.sys.ebreak;
  assign rou_csr.mret = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.mret;
  assign rou_csr.sret = !recieved_trap && !commit_trap && commit_uop[0].execute.sys.sret;
  assign rou_csr.trap = recieved_trap || commit_trap;
  assign rou_csr.tval = recieved_trap ? '0
      : commit_trap && oldest_exception_valid ? oldest_exception_tval : '0;
`ifdef RAPT_H_EXTENSION
  wire oldest_is_guest_pf = !recieved_trap && commit_trap && oldest_exception_valid
      && (oldest_exception_cause == 6'(`RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT)
          || oldest_exception_cause == 6'(`RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT)
          || oldest_exception_cause == 6'(`RAPT_CAUSE_STORE_GUEST_PAGE_FAULT));
  assign rou_csr.tval2 = oldest_is_guest_pf ? {2'b00, oldest_exception_gpaddr} : '0;
  // Implicit VS-stage PTE read (64-bit load pseudoinstruction 0x3000).
  assign rou_csr.htinst = (oldest_is_guest_pf && oldest_exception_gptw
      && (|oldest_exception_gpaddr)) ? XLEN'(32'h3000) : '0;
  assign rou_csr.explicit_guest_trap = !recieved_trap && commit_trap && oldest_exception_valid
      && oldest_exception_explicit_guest;
`else
  assign rou_csr.tval2 = '0;
  assign rou_csr.htinst = '0;
  assign rou_csr.explicit_guest_trap = 1'b0;
`endif
  assign rou_csr.cause = recieved_trap ? trap_cause
      : oldest_exception_valid
        ? {oldest_exception_cause[5], {(XLEN-6){1'b0}}, oldest_exception_cause[4:0]} : '0;
  assign rou_csr.valid = recieved_trap || (commit_fire[0] && !debug_break_entry
      && (commit_uop[0].execute.sys.valid || commit_trap))
      || fp_commit_flags_valid || fp_commit_dirty;
  // Faulting instructions still leave the ROB and deliver their exception,
  // but do not retire architecturally. commit_special confines these events
  // to a single head entry; interrupts already suppress commit_count.
  assign rou_csr.retire_count = (commit_fire[0] && (commit_trap
      || commit_uop[0].execute.sys.ecall || commit_uop[0].execute.sys.ebreak))
      ? '0 : RetireBits'(commit_count);
  wire head_fence = commit_uop[0].execute.sys.kind == rapt_pkg::SYS_FENCE && !serial_imm[0];
  assign rou_csr.fence_retired = commit_fire[0] && !recieved_trap && !commit_trap
      && !debug_break_entry && head_fence;

  assign rou_lsu.store = store_commit_valid && !store_trap;
  assign rou_lsu.dest = store_commit;
  // A trapping instruction is confined to slot zero and never forms a pair.
  assign rou_lsu.second_store = second_store_valid;
  assign rou_lsu.second_dest = second_store_commit;
`ifndef SYNTHESIS
  assign rou_lsu.sq_vaddr = store_addr_witness_0;
  assign rou_lsu.second_sq_vaddr = store_addr_witness_1;
`else
  assign rou_lsu.sq_vaddr = '0;
  assign rou_lsu.second_sq_vaddr = '0;
`endif
  assign rou_lsu.pc = {store_uop.pc, 1'b0};
  assign rou_lsu.valid = store_commit_valid;

`ifdef RAPT_SVA_ACTIVE
  wire store_address_known = (^rou_lsu.sq_vaddr) !== 1'bx;
`endif
  `RAPT_SVA_IMPLY(clock, reset, ROB_STORE_HAS_ADDR, rou_lsu.valid && rou_lsu.store,
                  store_address_known)
  `RAPT_SVA_IMPLY(clock, reset, ROB_REDIRECT_FOLLOWS_FLUSH, cmu_flush_redirect, flush_apply)
  `RAPT_SVA_NEXT(clock, reset, ROB_COMMIT_NPC_IS_ARCHITECTURAL, commit_count != 0,
                 commit_npc_q == $past(cmu_next_pc))
  `RAPT_SVA_NEXT(clock, reset, ROB_EVERY_FLUSH_REDIRECTS, flush_pipe,
                 flush_apply && flush_target_r == $past(cmu_next_pc))
endmodule
