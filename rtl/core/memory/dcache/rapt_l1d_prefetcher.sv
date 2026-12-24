`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"

// L1D prefetcher controller: Best-Offset (BOP) or PC-stride load prefetching,
// 4 KiB cross-page BOP translation via u_dtlb's idle second port, store
// next-line prefetching, and tag-probe / MSHR issue arbitration.
module rapt_l1d_prefetcher #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1dLineOffset = 6,
    parameter int GuardOffset = 6,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter bit Enable = 1'b0,
    parameter bit BestOffset = 1'b0,
    parameter bit CrossPage = 1'b0,
    parameter bit StorePrefetch = 1'b0
) (
    input logic clock,
    input logic reset,
    pmp_state_if.in pmp_state,
    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    l1d_req_if.in req_i,
    l1d_load_if.in ld_i,
    l1d_perm_if.in pm_i,
    l1d_wb_if.in wb_i,
    l1d_store_if.in st_i,
    input logic mshr_complete,
    input logic mshr_release,
    input logic mshr_invalidate,
    input logic mshr_fill_valid,
    input logic mshr_pf_accept,
    input logic pmp_flush,
    input logic hgatp_dtlb_flush,
    input logic dtlb_superpage,
    input logic dtlb_pte_readable,
    input logic ptw_done,
    input logic [2:0] ptw_result_level,
    input logic ptw_result_pte_readable,
    input logic raw_stlb_hit,
    input logic [6:0] dstlb_pte,
    input logic [XLEN-1:10] dstlb_ptag,
    input logic [1:0] dstlb_pbmt,
    input logic [9:0] dstlb_verdict,
    input logic write_precise,
    input logic hit_w,
    input logic store_mshr_match,
    input logic b_armed,
    input logic external_write_valid_i,
    input logic wb_busy,
    input logic [L1D_N_WAYS-1:0] tag_probe_line_hit,
    output logic [XLEN-1:0] pf_addr,
    output logic [7:0] pf_version,
    output logic pf_probe_addr_en,
    output logic pf_probe_en,
    output logic pf_accept,
    output logic mshr_pf_valid,
    output logic load_pf_valid,
    output logic [XLEN-1:0] load_pf_addr,
    output logic cross_candidate,
    output logic check_cross_page,
    output logic store_pf_train,
    output logic store_probe_free,
    output logic pf_tlb_lookup,
    output logic [XLEN-1:12] pf_va_vpn,
    output logic [8:0] pf_va_asid
);
  localparam logic [2:0] IDLE = 3'b000, PTWAIT = 3'b100, LD_A = 3'b001;
  localparam int VUniform = 0, VRead = 1, VCacheable = 5, VDevice = 6, VRefill = 9;

  wire l1d_is_idle = ld_i.state == IDLE;
  wire l1d_is_ld_a = ld_i.state == LD_A;
  wire dtlb_fill = (ld_i.state == PTWAIT) && ptw_done;
  wire cacheable_w = rapt_pkg::addr_cacheable(req_i.waddr) && req_i.wpbmt == 2'b00;
`ifdef RAPT_H_EXTENSION
  wire l1d_exec = ld_i.l1d_exec;
  wire load_guest_q = ld_i.load_guest_q;
  wire load_req_exec = req_i.rexec;
  wire load_guest = req_i.rguest;
  wire ptw_native_read = ld_i.ptw_mode_q == 0 && !ld_i.ptw_exec_q;
`else
  wire l1d_exec = 1'b0;
  wire load_guest_q = 1'b0;
  wire load_req_exec = 1'b0;
  wire load_guest = 1'b0;
  wire ptw_native_read = 1'b1;
`endif

  logic pf_page_pmp_uniform;
  if (!Enable || `RAPT_PMP_GRANULARITY_LOG2 >= 12) begin : g_pf_pmp_page
    assign pf_page_pmp_uniform = 1'b1;
  end else begin : g_pf_pmp_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(12)
    ) u_pf_pmp_page (
        .addr(ld_i.addr),
        .state(pmp_state),
        .uniform_o(pf_page_pmp_uniform)
    );
  end

  wire pf_train_valid = Enable && l1d_is_ld_a && !ld_i.load_perm_denied_q
      && !cmu_bcast.flush_pipe && !ld_i.vector_probe && !ld_i.atomic_lock && !ld_i.orig_misaligned
      && ld_i.refill_safe && pf_page_pmp_uniform && !l1d_exec
      && (ld_i.tag_hit || mshr_complete || mshr_release);

  logic load_superpage_q;
  always_ff @(posedge clock) begin
    if (reset || mshr_invalidate) load_superpage_q <= 1'b0;
    else if (l1d_is_idle) begin
      load_superpage_q <= (req_i.rcontext.mmu_en
          ? (dtlb_superpage && pm_i.tlb_hit && dtlb_pte_readable)
          : 1'b1) && !load_req_exec && !load_guest;
    end else if (dtlb_fill) begin
      load_superpage_q <= ptw_result_level inside {3'd1, 3'd2, 3'd4} && ptw_result_pte_readable
          && ptw_native_read;
    end
  end

  logic pf_valid, pf_drop;
  logic pf_4k_offer, pf_4k_up;
  logic [11-L1dLineOffset:0] pf_4k_line;
  logic pf_va_valid_q, pf_va_priv_s_q, pf_va_sum_q, pf_va_mxr_q;
  logic [XLEN-1:12] pf_va_vpn_q;
  logic [11-L1dLineOffset:0] pf_va_line_q;
  logic [8:0] pf_va_asid_q;
  logic [7:0] pf_va_version_q;
  logic pf_4k_phys_valid_q;
  logic [XLEN-1:0] pf_4k_phys_addr_q;
  logic [7:0] pf_4k_phys_version_q;

  assign pf_va_vpn = pf_va_vpn_q;
  assign pf_va_asid = pf_va_asid_q;
  assign pf_tlb_lookup = Enable && BestOffset && CrossPage && pf_va_valid_q
      && !(req_i.exu_mmu_en && req_i.exu_valid)
      && !cmu_bcast.flush_pipe && !mshr_invalidate && !pmp_flush
      && !cmu_bcast.sfence_valid && !cmu_bcast.fence_time && !hgatp_dtlb_flush;
  assign check_cross_page = Enable && CrossPage && load_pf_valid && cross_candidate
      && l1d_is_idle && !req_i.wvalid;

  wire pf_tlb_priv_ok = pf_va_priv_s_q ? (!dstlb_pte[3] || pf_va_sum_q) : dstlb_pte[3];
  wire pf_tlb_read_ok = dstlb_pte[5] && (dstlb_pte[0] || (pf_va_mxr_q && dstlb_pte[2]));
  wire [XLEN-1:0] pf_tlb_pa = XLEN'({dstlb_ptag, pf_va_line_q, {L1dLineOffset{1'b0}}});
  wire [XLEN-1:0] pf_tlb_guard_first =
      {pf_tlb_pa[XLEN-1:GuardOffset], {GuardOffset{1'b0}}};
  wire [XLEN-1:0] pf_tlb_guard_last = pf_tlb_pa | XLEN'((1 << GuardOffset) - 1);
  wire pf_tlb_verdict_ok = dstlb_verdict[VUniform] && dstlb_verdict[VRead]
      && dstlb_verdict[VCacheable] && !dstlb_verdict[VDevice] && dstlb_verdict[VRefill];
  wire pf_tlb_allow = pf_tlb_lookup && raw_stlb_hit && pf_tlb_priv_ok && pf_tlb_read_ok
      && dstlb_pbmt == 2'b00 && rapt_pkg::tlb_ppn_fits(dstlb_ptag) && pf_tlb_verdict_ok
      && rapt_pkg::addr_cacheable(pf_tlb_pa) && !rapt_pkg::addr_device(pf_tlb_pa)
      && rapt_pkg::refill_ram_span(pf_tlb_guard_first, pf_tlb_guard_last);
  wire pf_4k_priv_valid = ld_i.load_context_q.eff_priv == `RAPT_PRIV_S
      || ld_i.load_context_q.eff_priv == `RAPT_PRIV_U;
  wire pf_4k_no_wrap = !(pf_4k_up ? (&ld_i.rec_addr[XLEN-1:12]) : (ld_i.rec_addr[XLEN-1:12] == '0));
  wire pf_4k_capture = Enable && BestOffset && CrossPage && pf_4k_offer
      && ld_i.load_context_q.mmu_en && !load_superpage_q && !load_guest_q && !l1d_exec
      && pf_4k_priv_valid && pf_4k_no_wrap;
  wire pf_4k_flush = reset || mshr_invalidate || pmp_flush || cmu_bcast.sfence_valid
      || cmu_bcast.fence_time || cmu_bcast.mem_context_invalidate || hgatp_dtlb_flush;
  // Pick the tag port and payload from registered candidates. A concurrent
  // invalidation vetoes issue, without redirecting the lookup to a store.
  wire use_4k_pf = !load_pf_valid && pf_4k_phys_valid_q;

  always_ff @(posedge clock) begin
    if (pf_4k_flush || cmu_bcast.flush_pipe) begin
      pf_va_valid_q <= 1'b0;
    end else if (pf_4k_capture) begin
      pf_va_valid_q <= 1'b1;
      pf_va_vpn_q <= pf_4k_up
          ? (ld_i.rec_addr[XLEN-1:12] + (XLEN - 12)'(1))
          : (ld_i.rec_addr[XLEN-1:12] - (XLEN - 12)'(1));
      pf_va_line_q <= pf_4k_line;
      pf_va_asid_q <= ld_i.load_context_q.asid;
      pf_va_priv_s_q <= ld_i.load_context_q.eff_priv == `RAPT_PRIV_S;
      pf_va_sum_q <= ld_i.load_context_q.sum;
      pf_va_mxr_q <= ld_i.load_context_q.mxr;
      pf_va_version_q <= ld_i.load_context_q.version;
    end else if (pf_tlb_lookup) begin
      pf_va_valid_q <= 1'b0;
    end
    if (pf_4k_flush) begin
      pf_4k_phys_valid_q <= 1'b0;
    end else if (pf_tlb_allow) begin
      pf_4k_phys_valid_q <= 1'b1;
      pf_4k_phys_addr_q <= pf_tlb_pa;
      pf_4k_phys_version_q <= pf_va_version_q;
    end else if (!load_pf_valid && (pf_accept || pf_drop)) begin
      pf_4k_phys_valid_q <= 1'b0;
    end
  end

  logic store_pf_valid_q;
  logic [XLEN-1:0] store_pf_addr_q;
  logic [7:0] load_pf_version, store_pf_version_q, pf_epoch;
  assign store_pf_train = StorePrefetch && l1d_is_idle
      && (st_i.bus_store_offer || (st_i.store_mshr_fire && st_i.store_to_mshr && !store_mshr_match))
      && !st_i.lsu_bus_write_pending_q && !hit_w && cacheable_w && !req_i.wzero
      && !write_precise && pm_i.fill_verdict[VUniform] && pm_i.fill_verdict[VRefill]
      && (pm_i.fill_verdict[VRead] || (csr_bcast.priv == `RAPT_PRIV_M && (&pmp_state.pmp_mode_off)))
      && (int'(req_i.waddr[11:0]) >> L1dLineOffset) != (4096 >> L1dLineOffset) - 1;
  always_ff @(posedge clock) begin
    if (reset) pf_epoch <= '0;
    else if (cmu_bcast.mem_context_invalidate) pf_epoch <= pf_epoch + 1'b1;
    if (reset || mshr_invalidate || pmp_flush || cmu_bcast.mem_context_invalidate)
      store_pf_valid_q <= 1'b0;
    else if (store_pf_train) begin
      store_pf_valid_q <= 1'b1;
      store_pf_addr_q <= (req_i.waddr & ~XLEN'((1 << L1dLineOffset) - 1))
          + XLEN'(1 << L1dLineOffset);
      store_pf_version_q <= pf_epoch;
    end else if (!load_pf_valid && !use_4k_pf && (pf_accept || pf_drop)) store_pf_valid_q <= 1'b0;
  end

  assign pf_valid = load_pf_valid || pf_4k_phys_valid_q || store_pf_valid_q;
  assign pf_addr = load_pf_valid ? load_pf_addr
      : use_4k_pf ? pf_4k_phys_addr_q : store_pf_addr_q;
  assign pf_version = load_pf_valid ? load_pf_version
      : use_4k_pf ? pf_4k_phys_version_q : store_pf_version_q;

  if (Enable && BestOffset) begin : g_bop
    rapt_l1d_bop #(
        .XLEN(XLEN),
        .LineOffset(L1dLineOffset),
        .GuardOffset(GuardOffset)
    ) u_bop (
        .clock(clock),
        .reset(reset),
        .flush(mshr_invalidate),
        .train_valid(pf_train_valid),
        .train_line(ld_i.addr[XLEN-1:L1dLineOffset]),
        .train_va_line(ld_i.rec_addr[L1dLineOffset+:12]),
        .train_version(ld_i.load_context_q.version),
        .train_superpage(CrossPage && load_superpage_q),
        .pf_valid(load_pf_valid),
        .pf_addr(load_pf_addr),
        .pf_version(load_pf_version),
        .pf_cross_page(cross_candidate),
        .pf_consume(load_pf_valid && (pf_accept || pf_drop)),
        .pf_4k_offer(pf_4k_offer),
        .pf_4k_up(pf_4k_up),
        .pf_4k_line(pf_4k_line)
    );
  end else begin : g_stride
    assign cross_candidate = 1'b0;
    assign pf_4k_offer = 1'b0;
    assign pf_4k_up = 1'b0;
    assign pf_4k_line = '0;
    logic [11:0] load_pc_hash_q;
    always_ff @(posedge clock) begin
      if (l1d_is_idle && req_i.rvalid) load_pc_hash_q <= req_i.rpc_hash;
    end
    rapt_l1d_stride_pf #(
        .XLEN(XLEN),
        .LineOffset(L1dLineOffset),
        .Entries(16),
        .Enable(Enable)
    ) u_stride_pf (
        .clock(clock),
        .reset(reset),
        .flush(mshr_invalidate),
        .train_valid(pf_train_valid),
        .train_pc_hash(load_pc_hash_q),
        .train_paddr(ld_i.addr),
        .train_version(ld_i.load_context_q.version),
        .pf_valid(load_pf_valid),
        .pf_addr(load_pf_addr),
        .pf_version(load_pf_version),
        .pf_accept(load_pf_valid && pf_accept),
        .pf_drop(load_pf_valid && pf_drop)
    );
  end

  assign store_probe_free = !req_i.wvalid || (StorePrefetch && st_i.store_rsp_valid_q);
  wire idle_pf_probe = Enable && !pm_i.pte_probe && pf_valid && l1d_is_idle && store_probe_free;
`ifdef RAPT_LSU_HUM
  assign pf_probe_addr_en = idle_pf_probe && !b_armed;
`else
  assign pf_probe_addr_en = idle_pf_probe;
`endif
  assign pf_probe_en = pf_probe_addr_en && !cmu_bcast.flush_pipe && !mshr_invalidate
      && !(use_4k_pf && pf_4k_flush) && !pmp_flush && !cmu_bcast.mem_context_invalidate
      && !wb_i.fence_clear_busy && !external_write_valid_i && !st_i.l1d_update && !mshr_fill_valid
      && !wb_busy && !(req_i.rvalid && req_i.atomic_lock);
  wire pf_tag_hit = |tag_probe_line_hit;
  wire cross_read_ok = pm_i.fill_verdict[VRead]
      || (!csr_bcast.dmmu_en && csr_bcast.priv == `RAPT_PRIV_M && (&pmp_state.pmp_mode_off));
  wire cross_allowed = check_cross_page && pm_i.fill_verdict[VUniform] && cross_read_ok
      && pm_i.fill_verdict[VCacheable] && !pm_i.fill_verdict[VDevice]
      && pm_i.fill_verdict[VRefill];
  wire pf_authorized = !(load_pf_valid && cross_candidate) || cross_allowed;
  assign pf_drop = pf_probe_en && (pf_tag_hit || !pf_authorized);
  assign mshr_pf_valid = pf_probe_en && !pf_tag_hit && pf_authorized;
  assign pf_accept = mshr_pf_valid && mshr_pf_accept;
  `RAPT_SVA_IMPLY(clock, reset, L1D_PF_CROSS_AUTHORIZED,
                  pf_accept && load_pf_valid && cross_candidate,
                  check_cross_page && cross_allowed && !mshr_invalidate)
endmodule
