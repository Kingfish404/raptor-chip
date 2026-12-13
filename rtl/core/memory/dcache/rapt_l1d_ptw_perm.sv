`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"

// L1D translation permission checker, page-verdict generator, PTW handshake
// control, resident PTE forwarding, and store-translation capture stage.
/* verilator lint_off PINCONNECTEMPTY */
module rapt_l1d_ptw_perm #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int L1dLineOffset = 6,
    parameter int GuardOffset = 6,
    parameter bit WriteBack = 1'b0,
    parameter bit L2Cache = 1'b0,
    parameter int L2LineOffset = 6,
    parameter bit StorePrefetch = 1'b0
) (
    input logic clock,
    input logic reset,
    pmp_state_if.in pmp_state,
    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    l1d_req_if.in req_i,
    l1d_load_if.in ld_i,
    l1d_wb_if.in wb_i,
    l1d_store_if.in st_i,
    l1d_perm_if.src pm_o,
    input logic pmp_flush,
    input logic hgatp_dtlb_flush,
    input logic raw_tlb_hit,
    input logic raw_stlb_hit,
    input rapt_pkg::tlb_flags_t dtlb_pte,
    input logic [1:0] dtlb_pbmt,
    input logic [9:0] dtlb_verdict,
    input logic [XLEN-1:10] dstlb_ptag,
    input logic [6:0] dstlb_pte,
    input logic [1:0] dstlb_pbmt,
    input logic [9:0] dstlb_verdict,
    input logic [XLEN-1:10] ptw_result_ptag,
    input rapt_pkg::tlb_flags_t ptw_result_pte,
    input logic [1:0] ptw_result_pbmt,
    input logic ptw_busy,
    input logic ptw_done,
    input logic ptw_inspect,
    input logic [XLEN-1:0] ptw_araddr,
    input logic ptw_access_fault,
`ifdef RAPT_H_EXTENSION
    input logic [2:0] dtlb_g_perm,
    input logic [2:0] dstlb_g_perm,
    input logic load_guest,
    input logic store_guest,
    input logic load_vs_bare,
    input logic store_vs_bare,
`endif
    input logic check_cross_page,
    input logic [XLEN-1:0] load_pf_addr,
    input logic pf_tlb_lookup,
    input logic idle_can_admit,
    input logic load_admit,
    input logic store_mshr_pending,
    input logic coherent_request,
    input logic b_armed,
    input logic [L1D_N_WAYS-1:0] load_way_hit,
    input logic external_write_valid_i,
    input logic external_write_pending_i,
    input logic legacy_arvalid,
    input logic legacy_rready,
    output logic iptw_hit,
    output logic [XLEN-1:0] exu_paddr,
    output logic [1:0] exu_pbmt,
    output logic exu_trap,
    output logic [XLEN-1:0] exu_cause,
    output logic exu_ready
);
  localparam logic [2:0] IDLE = 3'b000, PTWAIT = 3'b100, TRAP = 3'b101;
  localparam logic [3:0] WB_IDLE = 4'd0;
  localparam int VUniform = 0, VRead = 1, VWrite = 2, VMapped = 3, VWritable = 4,
      VCacheable = 5, VDevice = 6, VAtomic = 7, VWidth32 = 8, VRefill = 9;

  wire l1d_is_idle = ld_i.state == IDLE;
  wire l1d_is_ptwait = ld_i.state == PTWAIT;
  wire l1d_is_trap = ld_i.state == TRAP;
  wire wb_is_idle = wb_i.wb_state == WB_IDLE;

`ifdef RAPT_H_EXTENSION
  wire load_req_exec = req_i.rexec;
  wire ptw_vs_bare_q = ld_i.ptw_vs_bare_q;
  wire dtlb_g_read_ok = dtlb_g_perm[0] || (csr_bcast.mxr && dtlb_g_perm[1]);
  wire dtlb_g_ok = !load_guest || !csr_bcast.hgatp_en
      || (req_i.rexec ? dtlb_g_perm[1] : dtlb_g_read_ok);
  wire dstlb_g_ok = !store_guest || !csr_bcast.hgatp_en
      || (req_i.exu_cmo_mgmt
          ? (dstlb_g_perm[0] || dstlb_g_perm[2] || (csr_bcast.mxr && dstlb_g_perm[1]))
          : dstlb_g_perm[2]);
`else
  wire load_req_exec = 1'b0;
  wire load_vs_bare = 1'b0;
  wire store_vs_bare = 1'b0;
  wire ptw_vs_bare_q = 1'b0;
  wire dtlb_g_ok = 1'b1;
  wire dstlb_g_ok = 1'b1;
`endif

  logic [9:0] fill_verdict;
  logic cached_load_check, cached_load_denied, tlb_hit, stlb_hit;
  logic store_tlb_miss, load_tlb_miss, cancel_walk, ptw_req, ptw_kill, ptw_arvalid;
  logic ptw_read_error, ptw_pmp_abort, ptw_read_accepted;
  logic ptw_permission_valid_q, ptw_permission_fault_q, ptw_alloc_safe;
  logic pte_probe, pte_resident, pte_ready, dptw_accept, dptw_return;
  logic [XLEN-1:0] dptw_word, ptw_vaddr;
  rapt_pkg::mem_context_t ptw_request_context;
  logic pf_load_tlb, pf_store_tlb, pf_load_ptw, pf_store_ptw;
  logic capture_load_denied, capture_refill_safe, refill_pmp_uniform;
  logic store_check_capture, store_check_valid;

  wire store_io_size_fault = req_i.exu_misaligned
      && (exu_pbmt == 2'b10 || rapt_pkg::addr_device(exu_paddr));

  wire [XLEN-1:0] verdict_page = check_cross_page ? {load_pf_addr[XLEN-1:12], 12'b0}
      : (StorePrefetch && l1d_is_idle)
      ? {req_i.waddr[XLEN-1:12], 12'b0} : XLEN'({ptw_result_ptag, 12'b0});
  logic verdict_uniform, verdict_pma_uniform, verdict_read_fault, verdict_write_fault;
  if (`RAPT_PMP_GRANULARITY_LOG2 >= 12) begin : g_uniform_page
    assign verdict_uniform = 1'b1;
  end else begin : g_uniform_fine
    rapt_pmp_window_uniform #(
        .XLEN(XLEN),
        .Words(1023),
        .AlignedWindow(1'b1)
    ) u_page_uniform (
        .addr(verdict_page),
        .state(pmp_state),
        .uniform_o(verdict_uniform)
    );
  end
  rapt_pmp_permissions #(
      .XLEN(XLEN)
  ) u_page_permissions (
      .addr(verdict_page),
      .size_m1(4'd3),
      .priv(`RAPT_PRIV_S),
      .op_r(1'b1),
      .op_w(1'b0),
      .op_x(1'b0),
      .pmp_raw_addr(pmp_state.pmp_raw_addr),
      .pmp_napot_mask(pmp_state.pmp_napot_mask),
      .pmp_cfg_r(pmp_state.pmp_cfg_r),
      .pmp_cfg_w(pmp_state.pmp_cfg_w),
      .pmp_cfg_x(pmp_state.pmp_cfg_x),
      .pmp_cfg_l(pmp_state.pmp_cfg_l),
      .pmp_mode_off(pmp_state.pmp_mode_off),
      .pmp_mode_tor(pmp_state.pmp_mode_tor),
      .pmp_mode_na4(pmp_state.pmp_mode_na4),
      .pmp_mode_napot(pmp_state.pmp_mode_napot),
      .fault(),
      .fault_lo_o(),
      .fault_read_o(verdict_read_fault),
      .fault_write_o(verdict_write_fault)
  );
  always_comb begin
    verdict_pma_uniform = 1'b1;
    for (int r = 0; r < rapt_pkg::PmaRegionCount; r++) begin
      automatic logic split_base, split_end;
      split_base = rapt_pkg::PmaRegions[r].base_addr[11:0] != 0
          && rapt_pkg::PmaRegions[r].base_addr[63:12] == 52'(verdict_page[31:12]);
      split_end = rapt_pkg::PmaRegions[r].end_addr[11:0] != 0
          && rapt_pkg::PmaRegions[r].end_addr[63:12] == 52'(verdict_page[31:12]);
      if (rapt_pkg::PmaRegions[r].enabled && (split_base || split_end)) verdict_pma_uniform = 1'b0;
    end
    fill_verdict = '0;
    fill_verdict[VUniform] = verdict_uniform && verdict_pma_uniform;
    fill_verdict[VRead] = !verdict_read_fault;
    fill_verdict[VWrite] = !verdict_write_fault;
    fill_verdict[VMapped] = rapt_pkg::addr_mapped(verdict_page);
    fill_verdict[VWritable] = rapt_pkg::addr_writable(verdict_page);
    fill_verdict[VCacheable] = rapt_pkg::addr_cacheable(verdict_page);
    fill_verdict[VDevice] = rapt_pkg::addr_device(verdict_page);
    fill_verdict[VAtomic] = rapt_pkg::addr_atomic_capable(verdict_page, 4'd3);
    fill_verdict[VWidth32] = !rapt_pkg::addr_device_width_capable(verdict_page, 4'd0);
    fill_verdict[VRefill] = L1dLineOffset <= 12 && GuardOffset <= 12
        && rapt_pkg::refill_ram_span(verdict_page, verdict_page | XLEN'(4095));
  end

  wire [3:0] cached_size = req_i.rcheck_valid ? req_i.rcheck_size_m1
      : ((4'd1 << req_i.ralu[1:0]) - 4'd1);
  wire [3:0] cached_orig_size = req_i.rcheck_valid ? req_i.rorig_size_m1 : cached_size;
  wire [12:0] cached_first = {1'b0, req_i.raddr[11:0]}
      + (req_i.rcheck_valid ? 13'(req_i.rcheck_offset) : 13'd0);
  wire [12:0] cached_last = cached_first + 13'(cached_size);
  assign cached_load_check = dtlb_verdict[VUniform] && !load_req_exec
      && cached_last < 13'd4096 && cached_size <= 7 && !pmp_flush;
  assign cached_load_denied = !dtlb_verdict[VRead] || !dtlb_verdict[VMapped]
      || (dtlb_verdict[VWidth32] && (cached_orig_size != 3 || cached_first[1:0] != 0))
      || (req_i.rmisaligned && (dtlb_verdict[VDevice] || dtlb_pbmt == 2'b10))
      || (req_i.atomic_lock && (!dtlb_verdict[VAtomic]
          || (req_i.ralu[1:0] == 2'b11 ? (XLEN != 64 || req_i.raddr[2:0] != 0)
              : req_i.raddr[1:0] != 0)));

  assign tlb_hit = raw_tlb_hit && (pf_load_tlb || dtlb_g_ok);
  assign stlb_hit = !pf_tlb_lookup && raw_stlb_hit && (pf_store_tlb || dstlb_g_ok);

  assign store_tlb_miss = req_i.exu_mmu_en && req_i.exu_valid && !store_check_valid && !stlb_hit;
  assign ptw_request_context = store_tlb_miss ? req_i.exu_mem_context : req_i.rcontext;
  wire [XLEN-1:0] load_ptw_vaddr = {
    req_i.raddr[XLEN-1:3], req_i.rcheck_valid ? req_i.rcheck_offset : req_i.raddr[2:0]
  };
  assign ptw_vaddr = store_tlb_miss ? req_i.exu_vaddr : load_ptw_vaddr;
  wire ptw_bus_error = req_i.bus_ptw_rvalid && req_i.bus_ptw_rerr;
  assign ptw_pmp_abort = l1d_is_ptwait && ptw_permission_valid_q && ptw_permission_fault_q;
  assign ptw_read_error = ptw_bus_error || ptw_access_fault
      || (ptw_done && !rapt_pkg::tlb_ppn_fits(ptw_result_ptag)
          && !(ld_i.stlb_mmu ? pf_store_ptw : pf_load_ptw));
  assign load_tlb_miss = req_i.rvalid && !tlb_hit && !(req_i.exu_mmu_en && req_i.exu_valid);
  assign cancel_walk = cmu_bcast.flush_pipe || cmu_bcast.fence_time
      || cmu_bcast.sfence_valid || pmp_flush || hgatp_dtlb_flush;
  assign ptw_req = l1d_is_idle && idle_can_admit
      && !(WriteBack && (req_i.wvalid || st_i.lsu_bus_write_pending_q))
      && !store_mshr_pending && !coherent_request
      && (store_tlb_miss || (load_admit && req_i.rcontext.mmu_en && load_tlb_miss))
      && !cancel_walk && !ptw_busy;
  `RAPT_SVA_NEXT(clock, reset, L1D_PTW_REQUEST_HAS_OWNER, ptw_req, l1d_is_ptwait)

  assign ptw_kill = cancel_walk || ptw_bus_error || ptw_pmp_abort;
  assign ptw_arvalid = req_i.ptw_arvalid;

  // Resident PTE forwarding for I-PTW and D-PTW.
  wire iptw_window = coherent_request && !ptw_inspect && l1d_is_idle;
  assign pte_probe = !wb_i.target_cbo && (iptw_window || (ptw_inspect && l1d_is_ptwait));
  assign pte_resident = pte_probe && |load_way_hit && !b_armed;
  assign pte_ready = pte_resident && |(load_way_hit & ld_i.load_way_data_ready)
      && !st_i.l1d_update && !wb_i.fence_clear_busy && !external_write_pending_i
      && !external_write_valid_i && !req_i.bus_posted_busy && !store_mshr_pending
      && !st_i.lsu_bus_write_pending_q && wb_is_idle && !wb_i.wb_target_hold
      && !wb_i.writeback_error;
  assign iptw_hit = iptw_window && pte_ready;
  assign dptw_accept = ptw_arvalid && ptw_permission_valid_q && !ptw_permission_fault_q
      && pte_ready && !wb_i.wb_hold;
  `RAPT_SVA_IMPLY(clock, reset, L1D_PTE_SINGLE_OWNER, dptw_accept,
                  !legacy_arvalid && !iptw_hit && !ptw_kill)
  always_ff @(posedge clock) begin
    dptw_return <= !reset && dptw_accept;
    if (dptw_accept) dptw_word <= ld_i.l1d_data;
  end

  logic pmp_load_fault, load_region_unmapped_fault;
  wire idle_load_perm = l1d_is_idle && !req_i.rcontext.mmu_en;
  rapt_pkg::mem_context_t perm_load_context;
  assign perm_load_context = l1d_is_idle ? req_i.rcontext : ld_i.load_context_q;
  wire [XLEN-1:0] perm_base_addr = idle_load_perm
      ? rapt_pkg::canonical_paddr(req_i.raddr) : ld_i.addr;
  wire perm_check_valid = idle_load_perm ? req_i.rcheck_valid : ld_i.check_valid;
  wire [2:0] perm_check_offset = idle_load_perm ? req_i.rcheck_offset : ld_i.check_offset;
  wire [3:0] perm_check_size_m1 = idle_load_perm ? req_i.rcheck_size_m1 : ld_i.check_size_m1;
  wire [3:0] perm_orig_size_m1 = idle_load_perm ? req_i.rorig_size_m1 : ld_i.orig_size_m1;
  wire [1:0] perm_ralu_size = idle_load_perm ? req_i.ralu[1:0] : ld_i.ralu[1:0];
  wire perm_atomic = idle_load_perm ? req_i.atomic_lock : ld_i.atomic_lock;
  wire [XLEN-1:0] perm_load_addr = perm_base_addr
      + (perm_check_valid ? XLEN'(perm_check_offset) : XLEN'(0));
  wire [3:0] perm_load_size_m1 = perm_check_valid ? perm_check_size_m1
      : ((4'd1 << perm_ralu_size) - 4'd1);
  wire [1:0] perm_pbmt = idle_load_perm ? 2'b00 : ld_i.pbmt;
  wire capture_io_size_fault = (idle_load_perm ? req_i.rmisaligned : ld_i.orig_misaligned)
      && (perm_pbmt == 2'b10 || rapt_pkg::addr_device(perm_base_addr));
`ifdef RAPT_H_EXTENSION
  wire perm_exec = idle_load_perm ? req_i.rexec : ld_i.l1d_exec;
  wire access_load_exec = l1d_is_idle ? req_i.rexec : ld_i.l1d_exec;
`else
  wire perm_exec = 1'b0;
`endif

  if (GuardOffset <= `RAPT_PMP_GRANULARITY_LOG2) begin : g_refill_page
    assign refill_pmp_uniform = 1'b1;
  end else begin : g_refill_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(GuardOffset)
    ) u_refill_pmp (
        .addr(perm_base_addr),
        .state(pmp_state),
        .uniform_o(refill_pmp_uniform)
    );
  end

  wire load_unmapped_fault = load_region_unmapped_fault || (perm_exec && rapt_pkg::addr_device(
      perm_base_addr
  )) || !rapt_pkg::addr_device_width_capable(
      perm_load_addr, perm_check_valid ? perm_orig_size_m1 : perm_load_size_m1
  ) || (perm_atomic && !rapt_pkg::addr_atomic_capable(
      perm_base_addr, perm_ralu_size == 2'b11 ? 4'd7 : 4'd3
  ));
  assign capture_load_denied = pmp_load_fault || load_unmapped_fault || capture_io_size_fault;
  assign capture_refill_safe = rapt_pkg::addr_cacheable(perm_base_addr)
      && perm_pbmt == 2'b00 && refill_pmp_uniform && L1dLineOffset <= 12
      && rapt_pkg::refill_ram_span(
          {perm_base_addr[XLEN-1:L1dLineOffset], {L1dLineOffset{1'b0}}},
          {perm_base_addr[XLEN-1:L1dLineOffset], {L1dLineOffset{1'b0}}}
              | XLEN'((1 << L1dLineOffset) - 1)
      );

  logic raw_pf_load_tlb, raw_pf_store_tlb, raw_pf_load_ptw, raw_pf_store_ptw;
  logic pmp_store_fault_mmu, store_unmapped_fault_mmu, pmp_ptw_fault;
  assign pf_load_tlb = !load_vs_bare && raw_pf_load_tlb;
  assign pf_store_tlb = !store_vs_bare && raw_pf_store_tlb;
  assign pf_load_ptw = !ptw_vs_bare_q && raw_pf_load_ptw;
  assign pf_store_ptw = !ptw_vs_bare_q && raw_pf_store_ptw;
  rapt_l1d_access #(
      .XLEN(XLEN),
      .ShareLoadWalk(1'b1)
  ) u_access (
      .load_context(perm_load_context),
      .store_context(req_i.exu_mem_context),
      .ptw_context(ld_i.ptw_context_q),
      .pmp_state(pmp_state),
      .load_addr(perm_load_addr),
      .store_addr(exu_paddr),
      .ptw_addr(ptw_araddr),
      .ptw_check_active(ptw_arvalid),
      .load_size_m1(perm_load_size_m1),
      .store_walu(8'(req_i.exu_walu)),
      .cmo_mgmt(req_i.exu_cmo_mgmt),
`ifdef RAPT_H_EXTENSION
      .load_exec(access_load_exec),
      .ptw_exec(ld_i.ptw_exec_q),
`endif
      .tlb_hit(raw_tlb_hit),
      .stlb_hit(raw_stlb_hit),
      .dtlb_pte(dtlb_pte),
      .dstlb_pte(dstlb_pte),
      .ptw_result_pte(ptw_result_pte),
      .pmp_load_fault(pmp_load_fault),
      .load_unmapped_fault(load_region_unmapped_fault),
      .pmp_store_fault_mmu(pmp_store_fault_mmu),
      .store_unmapped_fault_mmu(store_unmapped_fault_mmu),
      .pmp_ptw_fault(pmp_ptw_fault),
      .pf_load_tlb(raw_pf_load_tlb),
      .pf_store_tlb(raw_pf_store_tlb),
      .pf_load_ptw(raw_pf_load_ptw),
      .pf_store_ptw(raw_pf_store_ptw)
  );

  assign ptw_read_accepted = dptw_accept || (ptw_arvalid && legacy_arvalid && legacy_rready);
  always_ff @(posedge clock) begin
    if (reset) begin
      ptw_permission_valid_q <= 1'b0;
      ptw_permission_fault_q <= 1'b0;
    end else if (cmu_bcast.flush_pipe || cmu_bcast.fence_time || ptw_read_error
        || !ptw_arvalid) begin
      ptw_permission_valid_q <= 1'b0;
    end else if (!ptw_permission_valid_q) begin
      ptw_permission_valid_q <= 1'b1;
      ptw_permission_fault_q <= pmp_ptw_fault;
    end else if (ptw_read_accepted) begin
      ptw_permission_valid_q <= 1'b0;
    end
  end

  logic ptw_pmp_uniform;
  if (!L2Cache || L2LineOffset <= `RAPT_PMP_GRANULARITY_LOG2) begin : g_ptw_pmp_page
    assign ptw_pmp_uniform = 1'b1;
  end else begin : g_ptw_pmp_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(L2LineOffset)
    ) u_ptw_l2_pmp (
        .addr(ptw_araddr),
        .state(pmp_state),
        .uniform_o(ptw_pmp_uniform)
    );
  end
  wire [XLEN-1:0] ptw_line_first = ptw_araddr & ~XLEN'((1 << L2LineOffset) - 1);
  wire [XLEN-1:0] ptw_line_last = ptw_araddr | XLEN'((1 << L2LineOffset) - 1);
  assign ptw_alloc_safe = L2Cache && ptw_pmp_uniform && rapt_pkg::refill_ram_span(
      ptw_line_first, ptw_line_last
  );

  logic [XLEN-1:0] store_paddr;
  logic [1:0] store_pbmt;
  logic [9:0] store_verdict;
  logic store_page_fault;
  assign exu_paddr = store_paddr;
  assign exu_pbmt = store_pbmt;
  wire store_access_fault = (store_verdict[VUniform] && !pmp_flush
      ? ((req_i.exu_cmo_mgmt ? !(store_verdict[VRead] || store_verdict[VWrite])
                           : !store_verdict[VWrite])
          || (req_i.exu_cmo_mgmt ? !store_verdict[VMapped] : !store_verdict[VWritable]))
      : (pmp_store_fault_mmu || store_unmapped_fault_mmu)) || store_io_size_fault;
  assign exu_trap = (l1d_is_trap && ld_i.rec_store && ld_i.rec_addr == req_i.exu_vaddr)
      || (store_check_valid && (store_page_fault || store_access_fault));
  assign exu_cause = store_check_valid
      ? (store_page_fault ? XLEN'(`RAPT_CAUSE_STORE_PAGE_FAULT)
                          : XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT)) : ld_i.cause;
  assign exu_ready = req_i.exu_valid && !cmu_bcast.flush_pipe
      && (store_check_valid || (l1d_is_trap && ld_i.rec_store && ld_i.rec_addr == req_i.exu_vaddr));

  assign store_check_capture = req_i.exu_mmu_en && req_i.exu_valid && !store_check_valid
      && (stlb_hit || (ld_i.stlb_mmu && ptw_done));
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) store_check_valid <= 1'b0;
    else store_check_valid <= store_check_capture;
  end
  always_ff @(posedge clock) begin
    store_paddr <= stlb_hit ? XLEN'({dstlb_ptag, req_i.exu_vaddr[11:0]})
        : XLEN'({ptw_result_ptag, req_i.exu_vaddr[11:0]});
    store_verdict <= stlb_hit && !pmp_flush ? dstlb_verdict : 10'b0;
    store_pbmt <= stlb_hit ? dstlb_pbmt : ptw_result_pbmt;
    store_page_fault <= stlb_hit ? pf_store_tlb : pf_store_ptw;
  end

  // Drive output interface.
  assign pm_o.fill_verdict = fill_verdict;
  assign pm_o.cached_load_check = cached_load_check;
  assign pm_o.cached_load_denied = cached_load_denied;
  assign pm_o.tlb_hit = tlb_hit;
  assign pm_o.stlb_hit = stlb_hit;
  assign pm_o.store_tlb_miss = store_tlb_miss;
  assign pm_o.load_tlb_miss = load_tlb_miss;
  assign pm_o.ptw_request_context = ptw_request_context;
  assign pm_o.ptw_vaddr = ptw_vaddr;
  assign pm_o.cancel_walk = cancel_walk;
  assign pm_o.ptw_req = ptw_req;
  assign pm_o.ptw_kill = ptw_kill;
  assign pm_o.ptw_read_error = ptw_read_error;
  assign pm_o.ptw_pmp_abort = ptw_pmp_abort;
  assign pm_o.ptw_read_accepted = ptw_read_accepted;
  assign pm_o.ptw_permission_valid_q = ptw_permission_valid_q;
  assign pm_o.ptw_permission_fault_q = ptw_permission_fault_q;
  assign pm_o.ptw_alloc_safe = ptw_alloc_safe;
  assign pm_o.pte_probe = pte_probe;
  assign pm_o.pte_resident = pte_resident;
  assign pm_o.pte_ready = pte_ready;
  assign pm_o.dptw_accept = dptw_accept;
  assign pm_o.dptw_return = dptw_return;
  assign pm_o.dptw_word = dptw_word;
  assign pm_o.pf_load_tlb = pf_load_tlb;
  assign pm_o.pf_load_ptw = pf_load_ptw;
  assign pm_o.capture_load_denied = capture_load_denied;
  assign pm_o.capture_refill_safe = capture_refill_safe;
  assign pm_o.refill_pmp_uniform = refill_pmp_uniform;
  assign pm_o.store_check_capture = store_check_capture;
  assign pm_o.store_check_valid = store_check_valid;
  assign pm_o.perm_base_addr = perm_base_addr;
  assign pm_o.perm_load_addr = perm_load_addr;
  assign pm_o.perm_load_size_m1 = perm_load_size_m1;

  `RAPT_SVA_IMPLY(clock, reset, L1D_PTW_PERMISSION_BLOCKS_READ, legacy_arvalid && ptw_arvalid,
                  ptw_permission_valid_q && !ptw_permission_fault_q)
`ifdef RAPT_SVA_ACTIVE
  wire sva_ptw_denied = l1d_is_ptwait && ptw_arvalid && ptw_permission_valid_q
      && ptw_permission_fault_q && !cmu_bcast.flush_pipe;
`endif
  `RAPT_SVA_NEXT(clock, reset, L1D_PTW_PERMISSION_DENIED, sva_ptw_denied, l1d_is_trap)
endmodule
/* verilator lint_on PINCONNECTEMPTY */
