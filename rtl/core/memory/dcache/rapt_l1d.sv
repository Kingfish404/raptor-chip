`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"
`include "rapt_soc.svh"

/* verilator lint_off PINCONNECTEMPTY */
module rapt_l1d #(
    parameter bit WriteBack = `RAPT_L1D_WRITEBACK,
    parameter bit TargetedCoherence = `RAPT_L1D_TARGETED_COHERENCE,
    parameter bit LineRefill = 1,
    parameter bit BestOffset = `RAPT_L1D_BOP,
    parameter bit CrossPage = `RAPT_L1D_CROSS_PAGE_PF,
    parameter bit StoreMerge = `RAPT_L1D_STORE_MERGE,
`ifdef RAPT_L1D_DIRTY_SKIP
    parameter bit DirtySkip = `RAPT_L1D_DIRTY_SKIP,
`else
    parameter bit DirtySkip = 0,
`endif
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int unsigned L1D_LINE_SIZE = 2 ** L1D_LINE_LEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int unsigned L1D_SIZE = 2 ** L1D_LEN,
    parameter int XLEN = `RAPT_XLEN,
    parameter unsigned L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter bit L2Tlb = 0,
    parameter bit L2Cache = rapt_pkg::L2LinkConfig.cache,
    parameter bit L2Inclusive = rapt_pkg::L2LinkConfig.inclusive,
    parameter bit L2Release = rapt_pkg::L2LinkConfig.victim_release,
    parameter int L2LineOffset = rapt_pkg::L2LinkConfig.line_offset,
    parameter bit DebugPort = 1'b0
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input clock,
    input logic coherent_request,
    input logic coherent_write,
    input logic [XLEN-1:0] coherent_addr,
    output logic coherent_ready,
    input logic probe_valid_i,
    input logic [XLEN-1:0] probe_addr_i,
    output logic probe_ready_o,
    output logic probe_release_valid_o,
    output logic [XLEN-1:0] probe_release_addr_o,
    output logic [XLEN-1:0] probe_release_data_o,
    input logic probe_release_ready_i,
    output logic release_valid_o,
    output logic [XLEN-1:0] release_addr_o,
    output logic [`RAPT_MEM_DATA_W-1:0] release_data_o,
    output logic release_has_data_o,
    output logic [`RAPT_MEM_DATA_W/XLEN-1:0] release_mask_o,
    output logic release_last_o,
    input logic release_ready_i,
    input logic release_ack_i,
    input logic dma_hold_i,
    output logic dma_busy_o,
    input logic probe_window_i,
    output logic writeback_bus_pending_o,
    output logic writeback_error,
    output logic writeback_idle,
    input logic writeback_drain,
    input logic writeback_cbo,
    input logic writeback_cbo_invalidate,
    input logic [XLEN-1:6] writeback_block,
    output logic writeback_cbo_done,
    input logic external_write_valid_i,
    input logic external_write_pending_i,
    input logic [XLEN-1:0] external_write_first_i,
    input logic [XLEN-1:0] external_write_last_i,
    cmu_bcast_if.in cmu_bcast,
    lsu_l1d_if.slave lsu_l1d,
    l1d_bus_if.master l1d_bus,
    csr_bcast_if.in csr_bcast,
    pmp_update_if.in pmp_update,
    lsu_l1d_mmu_if.slave exu_l1d,
    input reset,
    output rapt_pkg::l2tlb_req_t l2tlb_req_o,
    input logic l2tlb_ready_i,
    input rapt_pkg::l2tlb_rsp_t l2tlb_rsp_i
);
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int BeatWords = DataW / XLEN;
  localparam unsigned L1dOffsetBits = $clog2(XLEN / 8);
  localparam unsigned L1dTagW = PADDR_BITS - L1D_LEN - L1D_LINE_LEN - L1dOffsetBits;
  localparam unsigned L1dLineOffset = L1D_LINE_LEN + L1dOffsetBits;
  localparam unsigned L1dWayW = L1D_N_WAYS > 1 ? $clog2(L1D_N_WAYS) : 1;
  localparam int DataChunks = L1D_LINE_SIZE * XLEN / 64;
  localparam bit PairPort = `RAPT_VLSU_MEM_BITS == 128 && XLEN == 64 && DataChunks >= 2;
  localparam int WayStride = PairPort ? 2 : 1;
  localparam int WaysPerGroup = DataChunks / WayStride;
  localparam int DataBanks = ((L1D_N_WAYS + WaysPerGroup - 1) / WaysPerGroup) * DataChunks;
  localparam int DownstreamLineOffset = L2Cache ? L2LineOffset : L1dLineOffset;
  localparam int GuardOffset = DownstreamLineOffset > L1dLineOffset
      ? DownstreamLineOffset : L1dLineOffset;
  localparam bit MergeStores = StoreMerge && WriteBack && TargetedCoherence && LineRefill
      && `RAPT_L1D_MSHRS > 0 && !L2Inclusive && !L2Release
      && GuardOffset <= `RAPT_PMP_GRANULARITY_LOG2;
  localparam bit L1dPrefetchEnable = LineRefill && (`RAPT_L1D_PREFETCH != 0)
      && (`RAPT_L1D_MSHRS >= 2) && (GuardOffset <= 12);
  localparam bit StorePrefetch = L1dPrefetchEnable && WriteBack && L2Inclusive;
  localparam bit LocalZeroEn = WriteBack && !L2Inclusive && !L2Release && (L1dLineOffset == 6);
  localparam int MshrCount = `RAPT_L1D_MSHRS > 0 ? `RAPT_L1D_MSHRS : 1;
  /* verilator lint_off UNUSEDPARAM */
  localparam int VUniform = 0, VRead = 1, VWrite = 2, VMapped = 3, VWritable = 4,
      VCacheable = 5, VDevice = 6, VAtomic = 7, VWidth32 = 8, VRefill = 9;
  /* verilator lint_on UNUSEDPARAM */

  if (PADDR_BITS > XLEN || PADDR_BITS <= L1D_LEN + L1D_LINE_LEN + L1dOffsetBits)
    begin : g_invalid_paddr_width
    $error("L1D physical address width must fit its request and cache geometry");
  end
  if (`RAPT_DTLB_POLICY < 0 || `RAPT_DTLB_POLICY > 2
      || `RAPT_DSTLB_POLICY < 0 || `RAPT_DSTLB_POLICY > 2) begin : g_invalid_dtlb_policy
    initial $fatal(1, "RAPT_DTLB_POLICY and RAPT_DSTLB_POLICY must be 0, 1 or 2");
  end

  typedef enum logic [2:0] {
    IDLE = 3'b000,
    PTWAIT = 3'b100,
    TRAP = 3'b101,
    LD_CHECK = 3'b011,
    LD_A = 3'b001,
    LD_D = 3'b010,
    LD_MSHR_RSP = 3'b110
  } l1d_state_t;

  typedef enum logic [3:0] {
    WB_IDLE,
    WB_SCAN,
    WB_READ,
    WB_CAPTURE,
    WB_WAIT,
    WB_CLEAN,
    WB_RELEASE_SEND,
    WB_RELEASE_ACK,
    WB_RELEASE_CLEAR
  } wb_state_t;

  // Internal controller interfaces.
  l1d_req_if #(.XLEN(XLEN)) req_if ();
  assign req_if.raddr = lsu_l1d.raddr;
  assign req_if.rcontext = lsu_l1d.rcontext;
  assign req_if.ralu = lsu_l1d.ralu;
  assign req_if.rcheck_offset = lsu_l1d.rcheck_offset;
  assign req_if.rcheck_size_m1 = lsu_l1d.rcheck_size_m1;
  assign req_if.rorig_size_m1 = lsu_l1d.rorig_size_m1;
  assign req_if.rpc_hash = lsu_l1d.rpc_hash;
  assign req_if.rvalid = lsu_l1d.rvalid;
  assign req_if.rprobe = lsu_l1d.rprobe;
  assign req_if.rmisaligned = lsu_l1d.rmisaligned;
  assign req_if.rcheck_valid = lsu_l1d.rcheck_valid;
  assign req_if.atomic_lock = lsu_l1d.atomic_lock;
  assign req_if.ordered = lsu_l1d.ordered;
  assign req_if.rvalid_b = lsu_l1d.rvalid_b;
  assign req_if.wzero = lsu_l1d.wzero;
  assign req_if.wvalid = lsu_l1d.wvalid;
  assign req_if.wmore = lsu_l1d.wmore;
`ifdef RAPT_H_EXTENSION
  assign req_if.rguest = lsu_l1d.rguest;
  assign req_if.rexec = lsu_l1d.rexec;
`endif
  assign req_if.raddr_b = lsu_l1d.raddr_b;
  assign req_if.rcontext_b = lsu_l1d.rcontext_b;
  assign req_if.ralu_b = lsu_l1d.ralu_b;
  assign req_if.waddr = lsu_l1d.waddr;
  assign req_if.wdata = lsu_l1d.wdata;
  assign req_if.wpair = PairPort && lsu_l1d.wpair;
  assign req_if.wdata_hi = lsu_l1d.wdata_hi;
  assign req_if.wpbmt = lsu_l1d.wpbmt;
  assign req_if.walu = lsu_l1d.walu;
  assign req_if.exu_mmu_en = exu_l1d.mmu_en;
  assign req_if.exu_valid = exu_l1d.valid;
  assign req_if.exu_cmo_mgmt = exu_l1d.cmo_mgmt;
  assign req_if.exu_misaligned = exu_l1d.misaligned;
  assign req_if.exu_reservation_clear = exu_l1d.reservation_clear;
  assign req_if.exu_mem_context = exu_l1d.mem_context;
  assign req_if.exu_vaddr = exu_l1d.vaddr;
  assign req_if.exu_walu = exu_l1d.walu;
  assign req_if.bus_idle = l1d_bus.idle;
  assign req_if.bus_rvalid = l1d_bus.rvalid;
  assign req_if.bus_r_mshr = l1d_bus.r_mshr;
  assign req_if.bus_ptw_rvalid = l1d_bus.ptw_rvalid;
  assign req_if.bus_ptw_rerr = l1d_bus.ptw_rerr;
  assign req_if.bus_rlast = l1d_bus.rlast;
  assign req_if.bus_difftest_skip = l1d_bus.difftest_skip;
  assign req_if.bus_rerr = l1d_bus.rerr;
  assign req_if.bus_wready = l1d_bus.wready;
  assign req_if.bus_werr = l1d_bus.werr;
  assign req_if.bus_posted_busy = l1d_bus.posted_busy;
  assign req_if.bus_posted_error = l1d_bus.posted_error;
  assign req_if.bus_rdata = l1d_bus.rdata;
  assign req_if.bus_posted_error_addr = l1d_bus.posted_error_addr;

  l1d_load_if #(
      .XLEN(XLEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dWayW(L1dWayW)
  ) ld_if ();
  l1d_perm_if #(.XLEN(XLEN)) pm_if ();
  l1d_wb_if #(
      .XLEN(XLEN),
      .L1D_LEN(L1D_LEN),
      .L1D_SIZE(L1D_SIZE),
      .L1dTagW(L1dTagW),
      .L1dWayW(L1dWayW)
  ) wb_if ();
  l1d_store_if #(
      .XLEN(XLEN),
      .L1D_LEN(L1D_LEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_SIZE(L1D_SIZE),
      .L1D_LINE_SIZE(L1D_LINE_SIZE),
      .L1dTagW(L1dTagW),
      .L1dWayW(L1dWayW),
      .MshrCount(MshrCount)
  ) st_if ();

  // Shared lookup signals declared before g_mshr so synthesis never binds
  // forward port references as implicit scalar nets.
  logic [XLEN-1:0] l1d_addr;
  logic tag_hit;
  logic [L1D_N_WAYS-1:0] load_way_hit, load_pair_hit;
  logic store_pair_hit, pair_hit;
  assign lsu_l1d.rpair_hit = PairPort && lsu_l1d.rpair && pair_hit;

  // Top-level state and probe aliases for simulation/formal/PMU observers.
  l1d_state_t l1d_state  /* verilator public_flat_rd */;
  wb_state_t wb_state  /* verilator public_flat_rd */;
  assign l1d_state = l1d_state_t'(ld_if.state);
  assign wb_state = wb_state_t'(wb_if.wb_state);
  assign l1d_addr = ld_if.addr;
  assign tag_hit = ld_if.tag_hit;
  assign writeback_error = wb_if.writeback_error;
  /* verilator lint_off UNUSEDSIGNAL */
  wire data_hit = ld_if.data_hit, refill_safe = ld_if.refill_safe, refill_line = ld_if.refill_line;
  wire line_read_request = ld_if.line_read_request, l1d_atomic_lock = ld_if.atomic_lock;
  wire l1d_orig_misaligned = ld_if.orig_misaligned;
  wire stlb_mmu  /* verilator public_flat_rd */ = ld_if.stlb_mmu;
  wire ld_refill_poison_q = ld_if.ld_refill_poison_q, reservation_valid = ld_if.reservation_valid;
  wire [XLEN-1:0] rec_addr = ld_if.rec_addr, mshr_rsp_data_q = ld_if.mshr_rsp_data_q;
  wire [L1D_LINE_LEN-1:0] refill_word = ld_if.refill_word;
  wire tlb_hit = pm_if.tlb_hit, stlb_hit = pm_if.stlb_hit, load_tlb_miss = pm_if.load_tlb_miss;
  wire ptw_req = pm_if.ptw_req, dptw_accept = pm_if.dptw_accept, dptw_return = pm_if.dptw_return;
  wire store_check_valid = pm_if.store_check_valid, cached_load_check = pm_if.cached_load_check;
  wire [XLEN-1:0] perm_base_addr = pm_if.perm_base_addr, perm_load_addr = pm_if.perm_load_addr;
  wire [3:0] perm_load_size_m1 = pm_if.perm_load_size_m1;
  wire [L1D_LEN-1:0] wb_set = wb_if.wb_set;
  wire wb_targeted = wb_if.wb_targeted;
  wire wb_hold  /* verilator public_flat_rd */ = wb_if.wb_hold;
  wire wb_store_hold = wb_if.wb_store_hold;
  wire wb_global_request  /* verilator public_flat_rd */ = wb_if.wb_global_request;
  wire wb_drain_request  /* verilator public_flat_rd */ = wb_if.wb_drain_request;
  wire wb_victim_request = wb_if.wb_victim_request;
  wire load_miss_wb_hold = wb_if.load_miss_wb_hold, line_clearing = wb_if.line_clearing;
  wire probe_dirty_request = wb_if.probe_dirty_request;
  wire local_store = st_if.local_store;
  wire local_store_ready  /* verilator public_flat_rd */ = st_if.local_store_ready;
  wire resident_store_ack = st_if.resident_store_ack, store_mshr_fire = st_if.store_mshr_fire;
  wire lsu_bus_write_pending_q = st_if.lsu_bus_write_pending_q;
  wire lsu_bus_write_allowed = st_if.lsu_bus_write_allowed, bus_store_offer = st_if.bus_store_offer;
  wire store_accept = st_if.store_accept, store_error = st_if.store_error;
  wire l1d_update = st_if.l1d_update, l1d_valid_u = st_if.l1d_valid_u;
  wire l1d_inv_all_ways = st_if.l1d_inv_all_ways, data_write_blocked = st_if.data_write_blocked;
  wire [L1D_SIZE-1:0] fence_clear_set = st_if.fence_clear_set;
  wire [XLEN/8-1:0] l1d_strobe_u = st_if.l1d_strobe_u;
  /* verilator lint_on UNUSEDSIGNAL */

  wire l1d_is_idle = l1d_state == IDLE;
  wire l1d_is_ld_a = l1d_state == LD_A;
  wire l1d_is_ld_check = l1d_state == LD_CHECK;
  wire l1d_is_ptwait = l1d_state == PTWAIT;
  wire wb_is_idle = wb_state == WB_IDLE;
  wire cacheable_r = rapt_pkg::addr_cacheable(l1d_addr) && ld_if.pbmt == 2'b00;
  wire cacheable_w = rapt_pkg::addr_cacheable(lsu_l1d.waddr) && lsu_l1d.wpbmt == 2'b00;
  wire debug_write = DebugPort && lsu_l1d.wdebug;
`ifdef RAPT_V_EXTENSION
  wire write_precise = debug_write || (lsu_l1d.wprecise
      && !(L2Cache && WriteBack && cacheable_w && rapt_pkg::addr_in_pmem(
      lsu_l1d.waddr
  )));
`else
  wire write_precise = debug_write;
`endif

`ifdef RAPT_H_EXTENSION
  logic ptw_guest_fault, ptw_fault_ptw;
  logic [XLEN-1:2] ptw_fault_gpa;
  logic [2:0] dtlb_g_perm, dstlb_g_perm, ptw_result_g_perm;
  wire load_guest = lsu_l1d.rguest;
  wire load_vs_bare = load_guest && !csr_bcast.vsatp_en;
  wire [1:0] load_tlb_mode = !load_guest ? 2'b00 : (csr_bcast.vsatp_en ? 2'b01 : 2'b10);
  wire load_tlb_sv48 = load_guest
      ? (csr_bcast.vsatp_en ? csr_bcast.vsatp_sv48 : csr_bcast.hgatp_sv48)
      : csr_bcast.satp_sv48;
  wire store_guest = exu_l1d.guest;
  wire store_vs_bare = store_guest && !csr_bcast.vsatp_en;
  wire [1:0] store_tlb_mode = !store_guest ? 2'b00 : (csr_bcast.vsatp_en ? 2'b01 : 2'b10);
  wire store_tlb_sv48 = store_guest
      ? (csr_bcast.vsatp_en ? csr_bcast.vsatp_sv48 : csr_bcast.hgatp_sv48)
      : csr_bcast.satp_sv48;
  wire hgatp_dtlb_flush = csr_bcast.hgatp_flush || csr_bcast.mmu_mode_flush;
  wire ptw_req_guest = pm_if.store_tlb_miss ? store_guest : load_guest;
  wire ptw_req_exec = !pm_if.store_tlb_miss && lsu_l1d.rexec;
  wire [1:0] ptw_req_mode = pm_if.store_tlb_miss ? store_tlb_mode : load_tlb_mode;
  wire ptw_req_sv48 = pm_if.store_tlb_miss ? store_tlb_sv48 : load_tlb_sv48;
  wire ptw_req_pbmte = ptw_req_guest ? csr_bcast.menvcfg_pbmte : pm_if.ptw_request_context.pbmte;
`else
  wire load_tlb_sv48 = csr_bcast.satp_sv48;
  wire store_tlb_sv48 = csr_bcast.satp_sv48;
  wire hgatp_dtlb_flush = csr_bcast.mmu_mode_flush;
  wire ptw_req_sv48 = csr_bcast.satp_sv48;
  wire ptw_req_pbmte = pm_if.ptw_request_context.pbmte;
`endif

  // Child-array, MSHR, prefetcher, HUM-B, and PTW/TLB wires.
  logic pmp_flush, wb_dirty_any, wb_line_valid, wb_valid, wb_capture_ready, wb_blocked;
  logic dirty_any  /* verilator public_flat_rd */;
  logic wb_busy, wb_miss_match, wb_read_match, wb_store_match, wb_fill_match, wb_target_match;
  logic writeback_failed, load_victim_valid, load_victim_dirty, hit_w, tag_probe_fill;
  logic [L1D_LEN-1:0] first_dirty_set, addr_idx, waddr_idx, tag_store_idx, mshr_fill_idx;
  logic [L1dWayW-1:0] first_dirty_way, ld_fill_way, store_hit_way, store_fill_way;
  logic [L1dTagW-1:0] wb_tag, load_victim_tag, addr_tag, waddr_tag, tag_store_tag, mshr_fill_tag;
  logic [L1D_LINE_LEN-1:0] addr_offset, waddr_offset;
  logic [L1D_N_WAYS-1:0] probe_dirty_way, tag_probe_way_hit, tag_probe_line_hit;
  logic [L1D_LINE_SIZE-1:0] wb_dirty, wb_valid_words, mshr_fill_mask, mshr_fill_dirty;
  logic [L1D_LINE_SIZE*XLEN-1:0] wb_line_data, mshr_fill_data;
  logic [DataW-1:0] wb_data;
  logic [XLEN-1:0] wb_addr, mshr_req_addr, mshr_data, mshr_fill_addr;

  logic mshr_busy, mshr_wake, mshr_ready, mshr_error, mshr_wait, mshr_lookup, mshr_eligible;
  logic mshr_complete, mshr_release, mshr_buffered, mshr_store_yield, mshr_req_valid;
  logic mshr_req_ready, mshr_select, legacy_arvalid, legacy_rready;
  logic mshr_invalidate, mshr_fill_valid, mshr_fill_ready, mshr_fill_store_lost;
  logic mshr_fill_owned, mshr_rsp_valid, mshr_pf_valid, mshr_pf_accept;
  logic store_mshr_line_busy, store_mshr_match, store_mshr_free, store_mshr_pending;
  logic load_mshr_store_match;
  logic mshr_unread_lost, probe_took_miss_q;
  logic [2:0] mshr_req_id;

  logic pf_accept, pf_probe_addr_en, pf_probe_en, load_pf_valid, cross_candidate;
  logic check_cross_page, store_pf_train, store_probe_free, pf_tlb_lookup;
  logic [XLEN-1:0] pf_addr, load_pf_addr;
  logic [7:0] pf_version;
  logic [XLEN-1:12] pf_va_vpn;
  logic [8:0] pf_va_asid;

  logic b_lookup, b_read_early, b_arm_ok, b_armed, b_sram_ready, b_wb_conflict;
  logic [L1D_LEN-1:0] b_idx_in, b_idx;
  logic [L1dTagW-1:0] b_tag;
  logic [L1D_LINE_LEN-1:0] b_off;
  logic [XLEN-1:0] b_paddr;

  logic raw_tlb_hit, raw_stlb_hit, dtlb_superpage, dtlb_fill;
  logic ptw_inspect, ptw_busy, ptw_done, ptw_fault, ptw_access_fault;
  wire ptw_arvalid = ptw_inspect && !pm_if.ptw_kill;
  assign req_if.ptw_arvalid = ptw_arvalid;
  logic [XLEN-1:10] dtlb_ptag, dstlb_ptag, ptw_result_ptag;
  logic [XLEN-1:12] ptw_result_vtag;
  rapt_pkg::tlb_flags_t dtlb_pte, ptw_result_pte;
  logic [6:0] dstlb_pte;
  logic [1:0] dtlb_pbmt, dstlb_pbmt, ptw_result_pbmt;
  logic [2:0] ptw_result_level;
  logic [9:0] dtlb_verdict, dstlb_verdict;
  logic [XLEN-1:0] ptw_araddr;

  // MSHR eligibility, invalidation, and direct child instance (g_mshr.misses).
  assign legacy_rready = l1d_bus.rready && !l1d_bus.ar_mshr;
  assign mshr_invalidate = wb_if.mshr_clear_all || cmu_bcast.sfence_valid || cmu_bcast.fence_time
      || cmu_bcast.mem_context_invalidate || pmp_flush;
  assign mshr_rsp_valid = l1d_bus.rvalid && l1d_bus.r_mshr;
  assign mshr_eligible = (`RAPT_L1D_MSHRS > 0) && LineRefill && refill_safe && !ld_if.vector_probe
      && !ld_if.load_perm_denied_q && lsu_l1d.replay_allowed && !l1d_atomic_lock
      && !l1d_orig_misaligned && !(probe_took_miss_q && lsu_l1d.ordered);
  // A probe can take the line of a waiting miss away again and again. After the
  // first time the oldest load reads for itself, as LD_D then keeps its data.
  always_ff @(posedge clock) begin
    if (reset || (lsu_l1d.ordered && lsu_l1d.rvalid && lsu_l1d.rready)) probe_took_miss_q <= 1'b0;
    else if (probe_valid_i && mshr_unread_lost) probe_took_miss_q <= 1'b1;
  end
  assign mshr_lookup = mshr_eligible && l1d_is_ld_a && !lsu_l1d.wvalid
      && !cmu_bcast.flush_pipe && !mshr_invalidate && !load_miss_wb_hold;
  assign mshr_complete = mshr_lookup && mshr_ready;
  assign mshr_release = mshr_lookup && mshr_wait;
  assign mshr_store_yield = mshr_eligible && l1d_is_ld_a && !cmu_bcast.flush_pipe
      && lsu_l1d.wvalid && !tag_hit && !load_miss_wb_hold && !mshr_invalidate;
  assign lsu_l1d.rmiss = (mshr_release || mshr_store_yield) && lsu_l1d.rvalid;
  assign lsu_l1d.miss_wake = mshr_wake || (lsu_l1d.wvalid && lsu_l1d.wready);
`ifdef RAPT_LSU_HUM
  wire [XLEN-1:0] mshr_store_addr = lsu_l1d.wvalid ? lsu_l1d.waddr : b_paddr;
`else
  wire [XLEN-1:0] mshr_store_addr = lsu_l1d.waddr;
`endif

  if (`RAPT_L1D_MSHRS > 0) begin : g_mshr
    rapt_l1d_mshr #(
        .DataW(DataW),
        .Xlen(XLEN),
        .Entries(`RAPT_L1D_MSHRS),
        .StallFillOnLineInvalidate(1'b1),
        .StoreMerge(MergeStores),
        .LineBytes(L1D_LINE_SIZE * (XLEN / 8))
    ) misses (
        .clock,
        .reset,
        .invalidate(mshr_invalidate),
        .invalidate_line(st_if.mshr_invalidate_line),
        .invalidate_addr(st_if.mshr_inv_addr),
        .invalidate_range(external_write_valid_i),
        .invalidate_first_line(external_write_first_i[XLEN-1:L1dLineOffset]),
        .invalidate_last_line(external_write_last_i[XLEN-1:L1dLineOffset]),
        .fill_valid(mshr_fill_valid),
        .fill_ready(mshr_fill_ready),
        .fill_addr(mshr_fill_addr),
        .fill_mask(mshr_fill_mask),
        .fill_data(mshr_fill_data),
        .fill_dirty(mshr_fill_dirty),
        .fill_store_lost(mshr_fill_store_lost),
        .fill_owned(mshr_fill_owned),
        .lookup_valid(mshr_lookup),
        .cache_hit(tag_hit || (!mshr_buffered && |load_way_hit)),
        .lookup_addr(l1d_addr),
        .lookup_version(ld_if.load_context_q.version),
        .lookup_ready(mshr_ready),
        .lookup_error(mshr_error),
        .lookup_buffered(mshr_buffered),
        .unread_line_lost(mshr_unread_lost),
        .lookup_wait(mshr_wait),
        .lookup_data(mshr_data),
        .busy(mshr_busy),
        .wake(mshr_wake),
        .req_valid(mshr_req_valid),
        .req_id(mshr_req_id),
        .req_addr(mshr_req_addr),
        .req_ready(mshr_req_ready),
        .req_wb_blocked(WriteBack && wb_miss_match),
        .wb_retired(!wb_busy || l1d_bus.wready),
        .rsp_valid(mshr_rsp_valid),
        .rsp_id(l1d_bus.r_mshr_id),
        .rsp_data(l1d_bus.rdata),
        .rsp_error(l1d_bus.rerr),
        .rsp_last(l1d_bus.rlast),
        .store_valid(lsu_l1d.wvalid),
        .store_fire(store_mshr_fire),
        .store_alloc(st_if.store_to_mshr && !store_mshr_match),
        .store_addr(mshr_store_addr),
        .store_data(lsu_l1d.wdata << (lsu_l1d.waddr[L1dOffsetBits-1:0] * 8)),
        .store_strobe(lsu_l1d.walu[XLEN/8-1:0] << lsu_l1d.waddr[L1dOffsetBits-1:0]),
        .store_line_busy(store_mshr_line_busy),
        .store_match(store_mshr_match),
        .store_free(store_mshr_free),
        .store_pending(store_mshr_pending),
        .lookup_store_match(load_mshr_store_match),
        .prefetch_valid(mshr_pf_valid),
        .prefetch_addr(pf_addr),
        .prefetch_version(pf_version),
        .prefetch_accept(mshr_pf_accept)
    );
`ifdef RAPT_SVA_ACTIVE
    logic sva_uninstalled_store_hit;
    always_comb begin
      sva_uninstalled_store_hit = 1'b0;
      for (int i = 0; i < `RAPT_L1D_MSHRS; i++) begin
        if (misses.valid[i] && !misses.killed[i] && !misses.installed[i]
            && misses.tag[i] == lsu_l1d.waddr[XLEN-1:L1dLineOffset]) begin
          sva_uninstalled_store_hit = 1'b1;
        end
      end
    end
    wire sva_nonmerge_store_issues = !MergeStores && WriteBack && cacheable_w
        && !lsu_l1d.wzero && !write_precise && !lsu_bus_write_pending_q
        && (local_store_ready || (l1d_bus.awvalid && !wb_valid));
    wire [MshrCount-1:0] sva_mshr_live_sent =
        misses.valid & misses.sent & ~misses.killed & ~misses.installed;
    wire sva_mshr_track_live = MergeStores
        || ((st_if.mshr_track_valid & ~sva_mshr_live_sent) == '0);
    `RAPT_SVA_IMPLY(clock, reset, L1D_NONMERGE_STORE_MSHR_SAFE, sva_nonmerge_store_issues,
                    !sva_uninstalled_store_hit)
    `RAPT_SVA(clock, reset, L1D_MSHR_TRACK_NO_GHOST, sva_mshr_track_live)
`endif
  end else begin : g_no_mshr
    assign {mshr_pf_accept, mshr_fill_store_lost, mshr_fill_owned, store_mshr_line_busy,
        store_mshr_match, store_mshr_free, store_mshr_pending, load_mshr_store_match,
        mshr_ready, mshr_buffered, mshr_error, mshr_wait, mshr_busy, mshr_wake,
        mshr_req_valid, mshr_fill_valid, mshr_unread_lost} = '0;
    assign {mshr_fill_dirty, mshr_fill_mask, mshr_req_id} = '0;
    assign {mshr_data, mshr_req_addr, mshr_fill_addr} = '0;
    assign mshr_fill_data = '0;
  end

  pmp_state_if pmp_state ();
  rapt_pmp_state pmp_state_regs (
      .clock,
      .reset,
      .update(pmp_update),
      .state (pmp_state)
  );
  assign pmp_flush = pmp_update.addr_we || |pmp_update.cfg_we;

  // Quiescence, admission, and shared address slicing.
  assign lsu_l1d.idle = !mshr_busy && !mshr_fill_valid && !store_mshr_pending
      && l1d_is_idle && !ptw_busy && !l1d_update
      && !wb_if.fence_clear_busy && !lsu_l1d.rvalid && !lsu_l1d.rvalid_b
      && !lsu_l1d.wvalid && !exu_l1d.valid && !wb_busy && wb_is_idle
      && !writeback_error;
  wire load_admit = lsu_l1d.rvalid && (!lsu_l1d.atomic_lock || !mshr_busy)
      && !(coherent_request && pm_if.pte_resident);
  `RAPT_SVA_IMPLY(clock, reset, L1D_ATOMIC_ADMISSION_DRAINED, l1d_is_ld_a && l1d_atomic_lock,
                  !mshr_busy)
  wire overlap_store = st_if.resident_update_q && !lsu_l1d.atomic_lock && !lsu_l1d.ordered
      && !exu_l1d.valid && !probe_valid_i && !coherent_request && !dma_hold_i;
  wire lookup_hold = wb_if.ownership_hold || (wb_if.dirty_update_pending && !overlap_store);
  wire load_speculate = l1d_is_idle && lsu_l1d.rvalid
      && !cmu_bcast.flush_pipe && !wb_if.fence_clear_busy && !lookup_hold && !local_store_ready;
  wire local_store_dma_wait = dma_hold_i && lsu_l1d.wvalid && !st_if.store_rsp_valid_q
      && local_store;
  // DMA accesses and instruction-side PTE reads can alternate without a cycle
  // for a local store. After a wait for DMA, the store goes before the next read.
  logic store_turn_q;
  always_ff @(posedge clock) begin
    store_turn_q <= !reset && lsu_l1d.wvalid && !store_accept
        && (store_turn_q || local_store_dma_wait);
  end
  assign l1d_bus.store_turn = store_turn_q;
  wire idle_can_admit = !cmu_bcast.flush_pipe && !wb_if.fence_clear_busy && !lookup_hold
      && !local_store_ready && !local_store_dma_wait && !(WriteBack && coherent_write)
      && (!lsu_l1d.atomic_lock || !exu_l1d.reservation_blocked);
  assign dtlb_fill = l1d_is_ptwait && ptw_done;

  wire [PADDR_BITS-1:L1dOffsetBits] array_word = !pm_if.pte_probe
      ? l1d_addr[PADDR_BITS-1:L1dOffsetBits]
      : ptw_inspect ? ptw_araddr[PADDR_BITS-1:L1dOffsetBits]
      : coherent_addr[PADDR_BITS-1:L1dOffsetBits];
  assign addr_tag = array_word[PADDR_BITS-1:L1D_LEN+L1D_LINE_LEN+L1dOffsetBits];
  assign addr_idx = array_word[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  assign addr_offset = array_word[L1D_LINE_LEN+L1dOffsetBits-1:L1dOffsetBits];
  assign waddr_tag = lsu_l1d.waddr[PADDR_BITS-1:L1D_LEN+L1D_LINE_LEN+L1dOffsetBits];
  assign waddr_idx = lsu_l1d.waddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  assign waddr_offset = lsu_l1d.waddr[L1D_LINE_LEN+L1dOffsetBits-1:L1dOffsetBits];
  assign probe_release_valid_o = wb_if.wb_probe_mode && wb_valid;
  assign probe_release_addr_o = wb_addr;
  assign probe_release_data_o = wb_data[XLEN-1:0];
  assign l1d_bus.iptw_data = ld_if.l1d_data;

  // Shared SRAM read steering & data array (u_data).
  logic [63:0] data_bank_rdata[DataBanks];
  logic [DataBanks-1:0] sram_bank_valid;
  logic [L1D_LEN-1:0] sram_read_idx_r;
  logic [L1D_LINE_LEN-1:0] sram_read_word_r;
  logic sram_read_authorized_r;
  wire load_read_early = l1d_is_idle && lsu_l1d.rvalid && !pm_if.pte_probe;
  wire [L1D_LEN-1:0] sram_raddr = WriteBack && !wb_is_idle ? wb_set
      : load_read_early
      ? lsu_l1d.raddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits]
      : b_read_early ? b_idx_in : addr_idx;
  wire [L1D_LEN-1:0] sram_expected_idx = WriteBack && !wb_is_idle ? wb_set
      : (load_speculate && !pm_if.pte_probe)
      ? lsu_l1d.raddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits]
      : b_arm_ok ? b_idx_in : addr_idx;
  wire [L1D_LINE_LEN-1:0] sram_rword = WriteBack && !wb_is_idle ? addr_offset
      : load_read_early ? lsu_l1d.raddr[L1dOffsetBits+:L1D_LINE_LEN]
      : b_read_early ? lsu_l1d.raddr_b[L1dOffsetBits+:L1D_LINE_LEN] : addr_offset;
  wire sram_read_line = WriteBack && (wb_state == WB_READ || wb_state == WB_CAPTURE);
  always_ff @(posedge clock) sram_read_authorized_r <= sram_raddr == sram_expected_idx;

  rapt_l1d_data #(
      .WayStride(WayStride),
      .Xlen(XLEN),
      .SetBits(L1D_LEN),
      .WordBits(L1D_LINE_LEN),
      .Ways(L1D_N_WAYS),
      .LineWords(L1D_LINE_SIZE)
  ) u_data (
      .sram_ctrl_i,
      .clock,
      .reset,
      .read_addr(sram_raddr),
      .read_word(sram_rword),
      .read_line(sram_read_line),
      .read_way(wb_if.wb_way),
      .write_valid(l1d_update && l1d_valid_u),
      .write_blocked(data_write_blocked),
      .write_addr(st_if.l1d_data_idx),
      .write_word(st_if.l1d_data_off),
      .write_way(st_if.l1d_way),
      .write_data(st_if.l1d_data_u),
      .write_strobe(l1d_strobe_u),
      .write_line(st_if.line_update || st_if.beat_update),
      .write_mask(st_if.line_update_mask),
      .write_line_data(st_if.line_update_data),
      .read_index(sram_read_idx_r),
      .read_word_index(sram_read_word_r),
      .read_bank_valid(sram_bank_valid),
      .read_data(data_bank_rdata),
      .read_line_valid(wb_line_valid),
      .read_line_data(wb_line_data)
  );

  // Writeback buffer queue (writeback).
  rapt_l1d_writeback #(
      .DataW(DataW),
      .Xlen(XLEN),
      .Entries(2),
      .Pipelined(!L2Inclusive),
      .LineWords(L1D_LINE_SIZE)
  ) writeback (
      .clock,
      .reset,
      .capture_valid(WriteBack && wb_state == WB_CAPTURE && wb_line_valid
          && !wb_if.wb_release_mode),
      .capture_probe(wb_if.wb_probe_mode),
      .capture_ready(wb_capture_ready),
      .capture_addr(XLEN'({wb_tag, wb_set, {L1dLineOffset{1'b0}}})),
      .capture_dirty(wb_dirty),
      .capture_data(wb_line_data),
      .busy(wb_busy),
      .error(writeback_failed),
      .retry(1'b0),
      .write_valid(wb_valid),
      .write_addr(wb_addr),
      .write_data(wb_data),
      .write_line(l1d_bus.wline),
      .write_accept(wb_if.wb_probe_mode ? probe_release_ready_i : l1d_bus.waccept),
      .write_ready(wb_if.wb_probe_mode ? probe_release_ready_i : l1d_bus.wready),
      .write_error(!wb_if.wb_probe_mode && l1d_bus.werr),
      .read_addr(l1d_addr),
      .store_line(mshr_store_addr[XLEN-1:L1dLineOffset]),
      .fill_line(mshr_fill_addr[XLEN-1:L1dLineOffset]),
      .target_line(wb_if.target_addr[XLEN-1:L1dLineOffset]),
      .store_match(wb_store_match),
      .fill_match(wb_fill_match),
      .target_match(wb_target_match),
      .miss_addr(mshr_req_addr),
      .read_match(wb_read_match),
      .miss_match(wb_miss_match)
  );

  // Data TLB (u_dtlb).
  wire [XLEN-1:12] lookup_vpn = b_lookup ? lsu_l1d.raddr_b[XLEN-1:12] : lsu_l1d.raddr[XLEN-1:12];
  wire [8:0] lookup_asid = b_lookup ? lsu_l1d.rcontext_b.asid : lsu_l1d.rcontext.asid;
  rapt_data_tlb #(
      .XLEN(XLEN),
      .WAYS(`RAPT_DTLB_WAYS),
      .ENTRIES(`RAPT_DTLB_ENTRIES),
      .TlbLru(`RAPT_DTLB_POLICY == 1),
      .TlbPlru(`RAPT_DTLB_POLICY == 2),
      .SecondPort(1),
      .TlbLruB(`RAPT_DSTLB_POLICY == 1),
      .TlbPlruB(`RAPT_DSTLB_POLICY == 2)
  ) u_dtlb (
      .clock,
      .reset,
      .flush((`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time)
          || pmp_flush || hgatp_dtlb_flush),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .lookup_vtag(lookup_vpn),
      .lookup_valid(l1d_is_idle && load_admit && lsu_l1d.rcontext.mmu_en
          && !(exu_l1d.mmu_en && exu_l1d.valid) && idle_can_admit),
      .lookup_asid(lookup_asid),
      .lookup_sv48(b_lookup ? csr_bcast.satp_sv48 : load_tlb_sv48),
`ifdef RAPT_H_EXTENSION
      .lookup_mode(b_lookup ? 2'b00 : load_tlb_mode),
      .g_perm(dtlb_g_perm),
`endif
      .hit(raw_tlb_hit),
      .superpage(dtlb_superpage),
      .ptag(dtlb_ptag),
      .pte_flags(dtlb_pte),
      .pbmt(dtlb_pbmt),
      .verdict(dtlb_verdict),
      .lookup_b_vtag(pf_tlb_lookup ? pf_va_vpn : exu_l1d.vaddr[XLEN-1:12]),
      .lookup_b_valid(pm_if.store_check_capture && !cmu_bcast.flush_pipe),
      .lookup_b_asid(pf_tlb_lookup ? pf_va_asid : exu_l1d.mem_context.asid),
      .lookup_b_sv48(pf_tlb_lookup ? csr_bcast.satp_sv48 : store_tlb_sv48),
`ifdef RAPT_H_EXTENSION
      .lookup_b_mode(pf_tlb_lookup ? 2'b00 : store_tlb_mode),
      .g_perm_b(dstlb_g_perm),
`endif
      .hit_b(raw_stlb_hit),
      .ptag_b(dstlb_ptag),
      .pte_flags_b(dstlb_pte),
      .pbmt_b(dstlb_pbmt),
      .verdict_b(dstlb_verdict),
      .fill_verdict(pm_if.fill_verdict),
      .fill_valid(dtlb_fill),
      .fill_ptag(ptw_result_ptag),
      .fill_vtag(ptw_result_vtag),
      .fill_asid(ld_if.ptw_context_q.asid),
      .fill_sv48(ld_if.ptw_sv48_q),
`ifdef RAPT_H_EXTENSION
      .fill_mode(ld_if.ptw_mode_q),
      .fill_g_perm(ptw_result_g_perm),
`endif
      .fill_pbmt(ptw_result_pbmt),
      .fill_level(ptw_result_level),
      .fill_pte(ptw_result_pte)
  );

  // Cached page-table walker (u_dptw).
  rapt_cached_ptw #(
      .XLEN(XLEN),
      .Enable(L2Tlb),
      .InspectDuringKill(1)
  ) u_dptw (
      .asid(pm_if.ptw_request_context.asid),
      .l2_req_o(l2tlb_req_o),
      .l2_ready_i(l2tlb_ready_i),
      .l2_rsp_i(l2tlb_rsp_i),
      .clock,
      .reset,
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .flush_pwc((`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time)
          || pmp_flush || hgatp_dtlb_flush),
      .req_valid(ptw_req),
      .kill(pm_if.ptw_kill),
      .vaddr(pm_if.ptw_vaddr),
      .satp_ppn(csr_bcast.satp_ppn),
      .sv48(csr_bcast.satp_sv48),
      .mmu_en(pm_if.ptw_request_context.mmu_en),
      .pbmte(ptw_req_pbmte),
      .sbe(csr_bcast.sbe),
      .req_store(pm_if.store_tlb_miss && !exu_l1d.cmo_mgmt),
`ifdef RAPT_H_EXTENSION
      .guest_en(ptw_req_guest),
      .vs_en(csr_bcast.vsatp_en),
      .vsatp_ppn(csr_bcast.vsatp_ppn),
      .vs_sv48(csr_bcast.vsatp_sv48),
      .g_en(csr_bcast.hgatp_en),
      .hgatp_ppn(csr_bcast.hgatp_ppn),
      .g_sv48(csr_bcast.hgatp_sv48),
      .vs_priv_s(pm_if.ptw_request_context.eff_priv == `RAPT_PRIV_S),
      .vs_sum(pm_if.ptw_request_context.sum),
      .vs_mxr(pm_if.ptw_request_context.mxr),
      .vs_pbmte(csr_bcast.henvcfg_pbmte),
      .g_mxr(csr_bcast.mxr),
      .req_exec(ptw_req_exec),
`endif
      .bus_arvalid(ptw_inspect),
      .bus_araddr(ptw_araddr),
      .bus_arready(pm_if.ptw_read_accepted),
      .bus_rvalid(dptw_return || l1d_bus.ptw_rvalid),
      .bus_rdata(dptw_return ? pm_if.dptw_word : l1d_bus.rdata[XLEN-1:0]),
      .done(ptw_done),
      .fault(ptw_fault),
      .access_fault(ptw_access_fault),
`ifdef RAPT_H_EXTENSION
      .guest_fault(ptw_guest_fault),
      .fault_gpa(ptw_fault_gpa),
      .fault_ptw(ptw_fault_ptw),
      .result_g_perm(ptw_result_g_perm),
`endif
      .result_ptag(ptw_result_ptag),
      .result_vtag(ptw_result_vtag),
      .result_pte(ptw_result_pte),
      .result_pbmt(ptw_result_pbmt),
      .result_level(ptw_result_level),
      .busy(ptw_busy)
  );

  // Tag array & refill/store probe arbitration (u_tags).
  assign mshr_fill_ready = mshr_fill_valid && !mshr_invalidate
      && !st_if.mshr_invalidate_line && !external_write_valid_i && tag_probe_fill && !l1d_update
      && !wb_hold && !(WriteBack && (wb_fill_match || wb_if.wb_fill_victim))
      && !probe_valid_i && !line_clearing
      && (l1d_is_idle || l1d_is_ld_check || wb_if.store_fill_window);
  assign mshr_fill_idx = mshr_fill_addr[L1dLineOffset+:L1D_LEN];
  assign mshr_fill_tag = mshr_fill_addr[PADDR_BITS-1:L1D_LEN+L1D_LINE_LEN+L1dOffsetBits];
  assign tag_probe_fill = (`RAPT_L1D_MSHRS > 0) && (store_probe_free
      || (MergeStores && mshr_fill_owned && !lsu_bus_write_pending_q && wb_capture_ready));
  assign tag_store_idx = tag_probe_fill ? mshr_fill_idx : waddr_idx;
  assign tag_store_tag = tag_probe_fill ? mshr_fill_tag : waddr_tag;

  rapt_l1d_tags #(
      .L1D_LEN(L1D_LEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_SIZE(L1D_SIZE),
      .L1D_LINE_SIZE(L1D_LINE_SIZE),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dTagW(L1dTagW),
      .WriteBack(WriteBack),
      .DirtySkip(DirtySkip),
      .SharedReadPorts(1'b1)
  ) u_tags (
      .update_dirty(st_if.update_dirty),
      .inspect_set(!wb_is_idle ? wb_set : tag_store_idx),
      .inspect_way(wb_is_idle ? store_fill_way : wb_if.wb_way),
      .clean_valid(WriteBack && wb_state == WB_CLEAN),
      .clean_mask('1),
      .inspect_tag(wb_tag),
      .inspect_valid(wb_valid_words),
      .inspect_dirty(wb_dirty),
      .inspect_dirty_any(wb_dirty_any),
      .dirty_any,
      .first_dirty_set,
      .first_dirty_way,
      .update_blocked(wb_blocked),
      .clock,
      .reset,
      .fence_time(cmu_bcast.fence_time),
      .clear_set(fence_clear_set),
      .clear_enable(!wb_hold),
      .clear_line_valid(line_clearing),
      .clear_line_idx(wb_if.line_clear_set),
      .clear_line_tag(wb_if.line_clear_tag),
      .clear_line_dirty_way(probe_dirty_way),
      .addr_idx,
      .addr_offset,
      .addr_tag,
      .waddr_idx(tag_store_idx),
      .waddr_offset,
      .waddr_tag(tag_store_tag),
      .probe_read(b_armed || pf_probe_addr_en),
      .probe_idx(b_armed ? b_idx : pf_addr[L1dLineOffset+:L1D_LEN]),
      .probe_offset(b_armed ? b_off : '0),
      .probe_tag(b_armed ? b_tag : pf_addr[L1dLineOffset+L1D_LEN+:L1dTagW]),
      .probe_way_hit(tag_probe_way_hit),
      .probe_line_hit(tag_probe_line_hit),
      .load_hit(tag_hit),
      .load_replace(st_if.d_replace_bit[addr_idx]),
      .store_replace(st_if.d_replace_bit[tag_store_idx]),
      .load_way_hit,
      .load_pair_hit,
      .store_pair_hit,
      .hit_w,
      .store_hit_way,
      .store_fill_way,
      .ld_fill_way,
      .load_victim_tag,
      .load_victim_valid,
      .load_victim_dirty,
      .l1d_update,
      .l1d_valid_u,
      .line_update(st_if.line_update),
      .beat_update(st_if.beat_update),
      .line_mask(st_if.line_update_mask),
      .line_dirty_mask(st_if.line_update_dirty),
      .l1d_inv_all_ways,
      .l1d_tag_u(st_if.l1d_tag_u),
      .l1d_idx(st_if.l1d_idx),
      .l1d_off(st_if.l1d_off),
      .l1d_way(st_if.l1d_way)
  );
`ifdef RAPT_SVA_ACTIVE
  logic sva_uncached_legacy_ar;
  assign sva_uncached_legacy_ar = legacy_arvalid && !ptw_arvalid && !cacheable_r;
  `RAPT_SVA_IMPLY(clock, reset, L1D_BUS_STORE_HIT_TAG_OWNER, st_if.bus_store_hit_update,
                  u_tags.store_read_idx == waddr_idx)
  `RAPT_SVA_IMPLY(clock, reset, L1D_UNCACHED_READ_NO_STORE_MSHR, sva_uncached_legacy_ar,
                  !store_mshr_pending)
`endif

  // Bus read arbitration.
  assign legacy_arvalid = !wb_hold
      && !(WriteBack && (ptw_arvalid ? wb_if.wb_target_hold : wb_read_match))
      && (ptw_arvalid
      ? (pm_if.ptw_permission_valid_q && !pm_if.ptw_permission_fault_q && !pm_if.pte_resident
          && !wb_if.target_cbo && !probe_valid_i && !l1d_update
          && !lsu_bus_write_pending_q && !store_mshr_pending)
      : l1d_is_ld_a && !ld_if.load_perm_denied_q && !ld_if.vector_probe
          && (!cacheable_r || !(|load_way_hit)) && !mshr_eligible && !mshr_busy
          && !l1d_update
          && (cacheable_r || lsu_l1d.ordered)
          && !cmu_bcast.flush_pipe
          && !load_mshr_store_match
          && (cacheable_r || !store_mshr_pending)
          && (!cacheable_r || !lsu_l1d.wvalid || local_store || !lsu_bus_write_allowed
              || st_if.store_bus_waits_mshr));
  assign mshr_select = !legacy_arvalid && mshr_req_valid && !cmu_bcast.flush_pipe
      && !(WriteBack && (wb_miss_match || writeback_error))
      && !(WriteBack && L2Inclusive && (wb_if.wb_fill_victim || wb_if.load_victim_request
          || wb_if.wb_store_victim));
  assign l1d_bus.arvalid = legacy_arvalid || mshr_select;
  assign l1d_bus.ar_mshr = mshr_select;
  assign l1d_bus.ar_mshr_id = mshr_req_id;
  assign mshr_req_ready = mshr_select && l1d_bus.rready;
  // A cached load without line refill (ROM, Flash, SRAM) installs its whole word,
  // but an unaligned AXI beat returns no lanes below ARADDR: start at the word.
  // Uncached loads, including MMIO, keep the address and size of the access.
  assign l1d_bus.araddr = mshr_select ? mshr_req_addr
      : ptw_arvalid ? ptw_araddr : line_read_request ? ld_if.refill_base
      : cacheable_r ? {l1d_addr[XLEN-1:L1dOffsetBits], {L1dOffsetBits{1'b0}}} : l1d_addr;
  assign l1d_bus.rstrb = (mshr_select || cacheable_r || ptw_arvalid)
      ? 8'($unsigned({XLEN / 8{1'b1}})) : ld_if.rstrb;
  assign l1d_bus.ar_ptw = ptw_arvalid && !mshr_select;
  assign l1d_bus.rpbmt = (mshr_select || ptw_arvalid) ? 2'b00 : ld_if.pbmt;
  assign l1d_bus.noallocate = mshr_select
      ? !L2Cache
      : ptw_arvalid ? !pm_if.ptw_alloc_safe : !refill_safe;
  wire burst_read = mshr_select || (!ptw_arvalid && line_read_request);
  assign l1d_bus.arlen = burst_read ? 8'(L1D_LINE_SIZE / BeatWords - 1) : 8'd0;
  `RAPT_SVA_IMPLY(clock, reset, L1D_FLUSH_BLOCKS_NEW_READ, cmu_bcast.flush_pipe, !l1d_bus.arvalid)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WORD_READ_ALIGNED,
                  l1d_bus.arvalid && (&l1d_bus.rstrb[XLEN/8-1:0]),
                  l1d_bus.araddr[L1dOffsetBits-1:0] == '0)

`ifdef RAPT_H_EXTENSION
  assign lsu_l1d.rpbmt = ld_if.pbmt;
  assign lsu_l1d.gpaddr = ld_if.rec_gpa;
  assign lsu_l1d.gptw = ld_if.rec_gptw;
  assign exu_l1d.gpaddr = ld_if.rec_gpa;
  assign exu_l1d.gptw = ld_if.rec_gptw;
`endif

  // Standalone microarchitectural controllers.
  rapt_l1d_prefetcher #(
      .XLEN(XLEN),
      .L1dLineOffset(L1dLineOffset),
      .GuardOffset(GuardOffset),
      .L1D_N_WAYS(L1D_N_WAYS),
      .Enable(L1dPrefetchEnable),
      .BestOffset(BestOffset),
      .CrossPage(CrossPage),
      .StorePrefetch(StorePrefetch)
  ) u_prefetcher (
      .clock,
      .reset,
      .pmp_state,
      .cmu_bcast,
      .csr_bcast,
      .req_i(req_if),
      .ld_i(ld_if),
      .pm_i(pm_if),
      .wb_i(wb_if),
      .st_i(st_if),
      .mshr_complete,
      .mshr_release,
      .mshr_invalidate,
      .mshr_fill_valid,
      .mshr_pf_accept,
      .pmp_flush,
      .hgatp_dtlb_flush,
      .dtlb_superpage,
      .dtlb_pte_readable(dtlb_pte.readable),
      .ptw_done,
      .ptw_result_level,
      .ptw_result_pte_readable(ptw_result_pte.readable),
      .raw_stlb_hit,
      .dstlb_pte,
      .dstlb_ptag,
      .dstlb_pbmt,
      .dstlb_verdict,
      .write_precise,
      .hit_w,
      .store_mshr_match,
      .b_armed,
      .external_write_valid_i,
      .wb_busy,
      .tag_probe_line_hit,
      .pf_addr,
      .pf_version,
      .pf_probe_addr_en,
      .pf_probe_en,
      .pf_accept,
      .mshr_pf_valid,
      .load_pf_valid,
      .load_pf_addr,
      .cross_candidate,
      .check_cross_page,
      .store_pf_train,
      .store_probe_free,
      .pf_tlb_lookup,
      .pf_va_vpn,
      .pf_va_asid
  );

  rapt_l1d_hum_b #(
      .XLEN(XLEN),
      .PADDR_BITS(PADDR_BITS),
      .L1D_LEN(L1D_LEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dTagW(L1dTagW),
      .L1dOffsetBits(L1dOffsetBits),
      .L1dLineOffset(L1dLineOffset),
      .DataChunks(DataChunks),
      .DataBanks(DataBanks),
      .WayStride(WayStride),
      .WriteBack(WriteBack),
      .L2Inclusive(L2Inclusive)
  ) u_hum_b (
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .req_i(req_if),
      .ld_i(ld_if),
      .pm_i(pm_if),
      .wb_i(wb_if),
      .st_i(st_if),
      .load_way_hit,
      .ptw_busy,
      .raw_tlb_hit,
      .dtlb_ptag,
      .dtlb_pte,
      .dtlb_pbmt,
      .dtlb_verdict,
      .b_way_hit(tag_probe_way_hit),
      .data_bank_rdata,
      .sram_bank_valid,
      .sram_read_idx_r,
      .sram_read_word_r,
      .sram_read_authorized_r,
      .wb_busy,
      .pmp_flush,
      .hgatp_dtlb_flush,
      .store_mshr_pending,
      .store_mshr_line_busy,
      .mshr_fill_owned,
      .external_write_valid_i,
      .external_write_pending_i,
      .coherent_write,
      .probe_valid_i,
      .b_lookup,
      .b_read_early,
      .b_arm_ok,
      .b_armed,
      .b_idx_in,
      .b_tag,
      .b_idx,
      .b_off,
      .b_paddr,
      .b_sram_ready,
      .b_wb_conflict,
      .rready_b(lsu_l1d.rready_b),
      .rretry_b(lsu_l1d.rretry_b),
      .rdata_b(lsu_l1d.rdata_b)
  );

  rapt_l1d_ptw_perm #(
      .XLEN(XLEN),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dLineOffset(L1dLineOffset),
      .GuardOffset(GuardOffset),
      .WriteBack(WriteBack),
      .L2Cache(L2Cache),
      .L2LineOffset(L2LineOffset),
      .StorePrefetch(StorePrefetch)
  ) u_ptw_perm (
      .clock,
      .reset,
      .pmp_state,
      .cmu_bcast,
      .csr_bcast,
      .req_i(req_if),
      .ld_i(ld_if),
      .wb_i(wb_if),
      .st_i(st_if),
      .pm_o(pm_if),
      .pmp_flush,
      .hgatp_dtlb_flush,
      .raw_tlb_hit,
      .raw_stlb_hit,
      .dtlb_pte,
      .dtlb_pbmt,
      .dtlb_verdict,
      .dstlb_ptag,
      .dstlb_pte,
      .dstlb_pbmt,
      .dstlb_verdict,
      .ptw_result_ptag,
      .ptw_result_pte,
      .ptw_result_pbmt,
      .ptw_busy,
      .ptw_done,
      .ptw_inspect,
      .ptw_araddr,
      .ptw_access_fault,
`ifdef RAPT_H_EXTENSION
      .dtlb_g_perm,
      .dstlb_g_perm,
      .load_guest,
      .store_guest,
      .load_vs_bare,
      .store_vs_bare,
`endif
      .check_cross_page,
      .load_pf_addr,
      .pf_tlb_lookup,
      .idle_can_admit,
      .load_admit,
      .store_mshr_pending,
      .coherent_request,
      .b_armed,
      .load_way_hit,
      .external_write_valid_i,
      .external_write_pending_i,
      .legacy_arvalid,
      .legacy_rready,
      .iptw_hit(l1d_bus.iptw_hit),
      .exu_paddr(exu_l1d.paddr),
      .exu_pbmt(exu_l1d.pbmt),
      .exu_trap(exu_l1d.trap),
      .exu_cause(exu_l1d.cause),
      .exu_ready(exu_l1d.ready)
  );

  rapt_l1d_wb_ctrl #(
      .XLEN(XLEN),
      .L1D_LEN(L1D_LEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_SIZE(L1D_SIZE),
      .L1D_LINE_SIZE(L1D_LINE_SIZE),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dTagW(L1dTagW),
      .L1dWayW(L1dWayW),
      .L1dOffsetBits(L1dOffsetBits),
      .L1dLineOffset(L1dLineOffset),
      .WriteBack(WriteBack),
      .TargetedCoherence(TargetedCoherence),
      .DirtySkip(DirtySkip),
      .MergeStores(MergeStores),
      .L2Inclusive(L2Inclusive),
      .L2Release(L2Release)
  ) u_wb_ctrl (
      .clock,
      .reset,
      .cmu_bcast,
      .req_i(req_if),
      .ld_i(ld_if),
      .pm_i(pm_if),
      .st_i(st_if),
      .wb_o(wb_if),
      .bus_wvalid(l1d_bus.wvalid),
      .coherent_request,
      .coherent_write,
      .coherent_addr,
      .probe_valid_i,
      .probe_addr_i,
      .release_ready_i,
      .release_ack_i,
      .dma_hold_i,
      .probe_window_i,
      .writeback_drain,
      .writeback_cbo,
      .writeback_cbo_invalidate,
      .writeback_block,
      .external_write_valid_i,
      .external_write_first_i,
      .external_write_last_i,
      .dirty_any,
      .first_dirty_set,
      .first_dirty_way,
      .probe_dirty_way,
      .wb_tag,
      .wb_dirty,
      .wb_valid_words,
      .wb_dirty_any,
      .wb_line_valid,
      .wb_line_data,
      .wb_capture_ready,
      .wb_busy,
      .wb_valid,
      .wb_read_match,
      .wb_store_match,
      .wb_target_match,
      .writeback_failed,
      .addr_idx,
      .addr_tag,
      .load_way_hit,
      .ld_fill_way,
      .load_victim_tag,
      .load_victim_valid,
      .load_victim_dirty,
      .mshr_eligible,
      .mshr_buffered,
      .mshr_busy,
      .mshr_fill_valid,
      .mshr_fill_ready,
      .mshr_fill_owned,
      .mshr_fill_store_lost,
      .mshr_fill_addr,
      .load_mshr_store_match,
      .store_mshr_pending,
      .store_mshr_match,
      .tag_probe_fill,
      .tag_store_idx,
      .store_fill_way,
      .hit_w,
      .ptw_inspect,
      .ptw_busy,
      .ptw_araddr,
      .writeback_idle,
      .writeback_cbo_done,
      .writeback_bus_pending_o,
      .coherent_ready,
      .dma_busy_o,
      .probe_ready_o,
      .release_valid_o,
      .release_addr_o,
      .release_data_o,
      .release_has_data_o,
      .release_mask_o,
      .release_last_o
  );

  rapt_l1d_store_ctrl #(
      .XLEN(XLEN),
      .L1D_LEN(L1D_LEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_SIZE(L1D_SIZE),
      .L1D_LINE_SIZE(L1D_LINE_SIZE),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dTagW(L1dTagW),
      .L1dWayW(L1dWayW),
      .L1dOffsetBits(L1dOffsetBits),
      .L1dLineOffset(L1dLineOffset),
      .GuardOffset(GuardOffset),
      .Mshrs(`RAPT_L1D_MSHRS),
      .MshrCount(MshrCount),
      .WriteBack(WriteBack),
      .TargetedCoherence(TargetedCoherence),
      .MergeStores(MergeStores),
      .L2Inclusive(L2Inclusive),
      .L2Release(L2Release),
      .LocalZeroEn(LocalZeroEn)
  ) u_store_ctrl (
      .clock,
      .reset,
      .cmu_bcast,
      .req_i(req_if),
      .ld_i(ld_if),
      .wb_i(wb_if),
      .st_o(st_if),
      .addr_idx,
      .addr_tag,
      .addr_offset,
      .wb_valid,
      .wb_busy,
      .wb_blocked,
      .wb_addr,
      .wb_data,
      .wb_dirty_any,
      .wb_tag,
      .wb_read_match,
      .writeback_drain,
      .dma_hold_i,
      .external_write_valid_i,
      .external_write_first_i,
      .external_write_last_i,
      .probe_valid_i,
      .ptw_inspect,
      .ptw_busy,
      .coherent_request,
      .hit_w,
      .store_hit_way,
      .store_fill_way,
      .write_precise,
      .tag_probe_fill,
      .mshr_busy,
      .mshr_invalidate,
      .mshr_req_valid,
      .mshr_req_ready,
      .mshr_req_id,
      .mshr_req_addr,
      .mshr_fill_valid,
      .mshr_fill_ready,
      .mshr_fill_owned,
      .mshr_fill_addr,
      .mshr_fill_mask,
      .mshr_fill_dirty,
      .mshr_fill_data,
      .store_mshr_line_busy,
      .store_mshr_match,
      .store_mshr_free,
      .store_mshr_pending,
      .store_pair_hit,
      .pair_retry(lsu_l1d.wpair_retry),
      .s_wready(lsu_l1d.wready),
      .s_werr(lsu_l1d.werr),
      .bus_awvalid(l1d_bus.awvalid),
      .bus_awaddr(l1d_bus.awaddr),
      .bus_wpbmt(l1d_bus.wpbmt),
      .bus_wstrb(l1d_bus.wstrb),
      .bus_wvalid(l1d_bus.wvalid),
      .bus_wdata(l1d_bus.wdata),
      .bus_wzero(l1d_bus.wzero),
      .bus_wmore(l1d_bus.wmore),
      .bus_wbuffered(l1d_bus.wbuffered),
      .bus_wpost(l1d_bus.wpost)
  );

  rapt_l1d_load_fsm #(
      .XLEN(XLEN),
      .L1D_LEN(L1D_LEN),
      .L1D_LINE_LEN(L1D_LINE_LEN),
      .L1D_LINE_SIZE(L1D_LINE_SIZE),
      .L1D_N_WAYS(L1D_N_WAYS),
      .L1dTagW(L1dTagW),
      .L1dWayW(L1dWayW),
      .L1dLineOffset(L1dLineOffset),
      .DataChunks(DataChunks),
      .DataBanks(DataBanks),
      .WayStride(WayStride),
      .LineRefill(LineRefill)
  ) u_load_fsm (
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .req_i(req_if),
      .pm_i(pm_if),
      .wb_i(wb_if),
      .st_i(st_if),
      .ld_o(ld_if),
      .probe_valid_i,
      .probe_addr_i,
      .external_write_valid_i,
      .external_write_pending_i,
      .external_write_first_i,
      .external_write_last_i,
      .ptw_req_sv48,
`ifdef RAPT_H_EXTENSION
      .load_guest,
      .ptw_req_exec,
      .ptw_req_guest,
      .ptw_req_mode,
      .ptw_guest_fault,
      .ptw_fault_gpa,
      .ptw_fault_ptw,
`endif
      .idle_can_admit,
      .load_admit,
      .dtlb_ptag,
      .dtlb_pbmt,
      .dtlb_verdict,
      .ptw_done,
      .ptw_fault,
      .ptw_result_ptag,
      .ptw_result_pbmt,
      .addr_idx,
      .addr_tag,
      .addr_offset,
      .load_way_hit,
      .sram_bank_valid,
      .sram_read_idx_r,
      .sram_read_word_r,
      .sram_read_authorized_r,
      .data_bank_rdata,
      .ld_fill_way,
      .mshr_complete,
      .mshr_error,
      .mshr_release,
      .mshr_store_yield,
      .mshr_data,
      .legacy_arvalid,
      .legacy_rready,
      .bus_ar_ptw(l1d_bus.ar_ptw),
      .load_pair_hit,
      .pair_hit,
      .pair_data_hi(lsu_l1d.rdata_hi),
      .s_rdata(lsu_l1d.rdata),
      .s_difftest_skip(lsu_l1d.difftest_skip),
      .s_trap(lsu_l1d.trap),
      .s_cause(lsu_l1d.cause),
      .s_rretry(lsu_l1d.rretry),
      .s_rnonidempotent(lsu_l1d.rnonidempotent),
      .s_rready(lsu_l1d.rready),
      .exu_reservation(exu_l1d.reservation),
      .exu_reservation_size_m1(exu_l1d.reservation_size_m1),
      .exu_reservation_valid(exu_l1d.reservation_valid),
      .exu_reservation_blocked(exu_l1d.reservation_blocked)
  );
endmodule
/* verilator lint_on PINCONNECTEMPTY */
