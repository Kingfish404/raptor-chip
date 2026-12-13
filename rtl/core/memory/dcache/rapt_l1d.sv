`include "rapt.svh"
`include "rapt_if.svh"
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
    // L2 subsystem capabilities (rapt_pkg::L2LinkConfig). An inclusive L2
    // tracks L1D lines and probes them; a release-capable L2 also accepts
    // voluntary victim releases. An L2 cache allocates 2**L2LineOffset bytes.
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
    output logic [XLEN-1:0] release_data_o,
    output logic release_has_data_o,
    output logic release_mask_o,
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
    // Device writes are reported before a later SC may complete. Pending
    // holds SC while the platform drains a finite batch of notifications.
    input logic external_write_valid_i,
    input logic external_write_pending_i,
    input logic [XLEN-1:0] external_write_first_i,
    input logic [XLEN-1:0] external_write_last_i,


    cmu_bcast_if.in cmu_bcast,

    lsu_l1d_if.slave  lsu_l1d,
    l1d_bus_if.master l1d_bus,

    csr_bcast_if.in csr_bcast,
    pmp_update_if.in pmp_update,
    lsu_l1d_mmu_if.slave exu_l1d,

    input reset,
    output rapt_pkg::l2tlb_req_t l2tlb_req_o,
    input logic l2tlb_ready_i,
    input rapt_pkg::l2tlb_rsp_t l2tlb_rsp_i
);
  localparam unsigned L1dOffsetBits = $clog2(XLEN / 8);
  localparam unsigned L1dTagW = PADDR_BITS - L1D_LEN - L1D_LINE_LEN - L1dOffsetBits;
  localparam unsigned L1dLineOffset = L1D_LINE_LEN + L1dOffsetBits;
  // An L2 cache allocates whole L2 lines; refills guard the larger line.
  localparam int DownstreamLineOffset = L2Cache ? L2LineOffset : L1dLineOffset;
  localparam int GuardOffset = DownstreamLineOffset > L1dLineOffset
      ? DownstreamLineOffset : L1dLineOffset;
  // A committed byte in an MSHR cannot be discarded by a directory probe.
  // With no directory client or Release channel, L1D owns it until installation.
  localparam bit MergeStores = StoreMerge && WriteBack && TargetedCoherence && LineRefill
      && `RAPT_L1D_MSHRS > 0 && !L2Inclusive && !L2Release
      && GuardOffset <= `RAPT_PMP_GRANULARITY_LOG2;
  typedef enum logic [2:0] {
    IDLE = 3'b000,
    PTWAIT = 3'b100,  // waiting for PTW to complete
    TRAP = 3'b101,
    LD_CHECK = 3'b011,
    LD_A = 3'b001,
    LD_D = 3'b010,
    LD_MSHR_RSP = 3'b110
  } l1d_state_t;

  l1d_state_t l1d_state;
  logic cacheable_w;
  wire debug_write = DebugPort && lsu_l1d.wdebug;
`ifdef RAPT_V_EXTENSION
  // Capture rprobe on IDLE load admission alongside l1d_addr/l1d_ralu: every
  // consumer of vector_probe runs in LD_A after admission.
  logic l1d_rprobe_q;
  wire vector_probe = l1d_rprobe_q;
  // Behind a write-back L2 cache, ordinary cacheable PMEM stores cannot receive
  // per-beat external AXI errors; let resident hits update L1D in place and
  // train next-line store prefetching.
  wire write_precise = debug_write || (lsu_l1d.wprecise
      && !(L2Cache && WriteBack && cacheable_w && rapt_pkg::addr_in_pmem(lsu_l1d.waddr)));
`else
  wire vector_probe = 1'b0;
  wire write_precise = debug_write;
`endif
  // Permission is registered before LD_A consumes the speculative SRAM read,
  // keeping PMP decode off rready/fast-wakeup.
  logic load_perm_denied_q;
  logic load_page_fault_q;
  logic [XLEN-1:0] perm_base_addr;
  // Shared state used by MSHR eligibility and invalidation below.
  logic fence_clear_busy, mshr_clear_all, pmp_flush;
  logic refill_safe, refill_pmp_uniform;
  logic l1d_atomic_lock;
  logic l1d_orig_misaligned;
  // The MSHR lookup below consumes the accepted load's address-space epoch.
  rapt_pkg::mem_context_t load_context_q;

  // Declare shared lookup signals before the generate instance. Otherwise
  // synthesis can bind a forward port reference to an implicit scalar net.
  logic [XLEN-1:0] l1d_addr;
  logic pte_probe, pte_resident, pte_ready, dptw_accept, dptw_return;
  logic [XLEN-1:0] dptw_word;
  logic tag_hit;
  logic [L1D_N_WAYS-1:0] load_way_hit;
  logic wb_hold, probe_wb_hold, load_miss_wb_hold, wb_busy, wb_miss_match;
  logic store_accept, store_error, store_rsp_valid_q, store_rsp_error_q;
  logic mshr_busy, mshr_wake, mshr_ready, mshr_error, mshr_wait;
  logic mshr_lookup, mshr_eligible, mshr_complete, mshr_release, mshr_buffered;
  logic mshr_store_yield;
  logic mshr_req_valid, mshr_req_ready, mshr_select, legacy_arvalid;
  logic [2:0] mshr_req_id;
  logic [XLEN-1:0] mshr_req_addr, mshr_data;
  logic [XLEN-1:0] mshr_rsp_data_q;
  logic legacy_rvalid, legacy_rready;
  logic mshr_invalidate, mshr_invalidate_line;
  logic mshr_evict_valid;
  logic [XLEN-1:0] mshr_evict_addr;
  logic mshr_fill_valid, mshr_fill_ready;
  logic [XLEN-1:0] mshr_fill_addr;
  logic [L1D_LINE_SIZE-1:0] mshr_fill_mask, line_update_mask;
  logic [L1D_LINE_SIZE-1:0] mshr_fill_dirty, line_update_dirty;
  logic mshr_fill_store_lost, store_lost_q, writeback_failed;
  logic mshr_fill_owned, mshr_rsp_valid;
  // A store offered to the MSHR path: its line matches a live entry, a free
  // entry could take it, some entry holds store bytes, and the firing store.
  logic store_mshr_line_busy, store_mshr_match, store_mshr_free;
  logic store_mshr_pending, store_mshr_fire;
  logic load_mshr_store_match, store_mergeable, store_to_mshr, store_resident_dirty;
  logic store_fill_window;
  logic store_mshr_conflict, store_inv_pending_q, store_inv_defer;
  logic [XLEN-1:0] store_inv_addr_q;
  logic [L1D_LINE_SIZE*XLEN-1:0] mshr_fill_data, line_update_data;
  logic line_update;
  logic
      pf_valid,
      pf_accept,
      pf_drop,
      pf_probe_addr_en,
      pf_probe_en,
      pf_tag_hit,
      mshr_pf_valid,
      mshr_pf_accept;
  logic pf_page_pmp_uniform;
  logic [XLEN-1:0] pf_addr;
  logic [7:0] pf_version;
  logic [L1D_N_WAYS-1:0] tag_probe_way_hit, tag_probe_line_hit;
  localparam bit L1dPrefetchEnable = LineRefill && (`RAPT_L1D_PREFETCH != 0)
      && (`RAPT_L1D_MSHRS >= 2) && (GuardOffset <= 12);
  assign legacy_rvalid = l1d_bus.rvalid && !l1d_bus.r_mshr;
  assign legacy_rready = l1d_bus.rready && !l1d_bus.ar_mshr;
  assign mshr_invalidate = mshr_clear_all || cmu_bcast.sfence_valid || cmu_bcast.fence_time
      || cmu_bcast.mem_context_invalidate || pmp_flush;
  assign mshr_rsp_valid = l1d_bus.rvalid && l1d_bus.r_mshr;
  assign store_inv_defer = !MergeStores && store_inv_pending_q && !store_rsp_valid_q;
  assign mshr_invalidate_line = (!MergeStores
      && ((lsu_l1d.wvalid && !store_rsp_valid_q && !mshr_busy) || store_inv_pending_q)) || mshr_evict_valid;
  // Only requests which can replay as a whole may release LSU ownership.
  // Permission has already been registered before LD_A looks up tags.
  assign mshr_eligible = (`RAPT_L1D_MSHRS > 0) && LineRefill && refill_safe && !vector_probe
      && !load_perm_denied_q && lsu_l1d.replay_allowed && !l1d_atomic_lock
      && !l1d_orig_misaligned;
  // Miss allocation needs the tag result, not SRAM read data. A valid cache
  // word without a matching buffer waits for its array read; an absent word
  // can allocate while a different refill is writing the array.
  assign mshr_lookup = mshr_eligible && l1d_state == LD_A && !lsu_l1d.wvalid
      && !cmu_bcast.flush_pipe && !mshr_invalidate && !load_miss_wb_hold;
  assign mshr_complete = mshr_lookup && mshr_ready;
  assign mshr_release = mshr_lookup && mshr_wait;
  // A local store arriving after load acceptance needs IDLE to update the
  // array. Yield the held load instead of waiting in LD_A for that store;
  // store completion (or refill progress) wakes its IOQ owner for replay.
  assign mshr_store_yield = mshr_eligible && l1d_state == LD_A && !cmu_bcast.flush_pipe
      && lsu_l1d.wvalid && !tag_hit && !load_miss_wb_hold && !mshr_invalidate;
  assign lsu_l1d.rmiss = (mshr_release || mshr_store_yield) && lsu_l1d.rvalid;
  assign lsu_l1d.miss_wake = mshr_wake || (lsu_l1d.wvalid && lsu_l1d.wready);
  wire [XLEN-1:0] mshr_inv_addr = mshr_evict_valid ? mshr_evict_addr
      : store_inv_pending_q ? store_inv_addr_q : lsu_l1d.waddr;
  // When there is no store, B can query the merge table's existing line CAM.
  // Only store_valid/store_fire authorize changes to the table.
`ifdef RAPT_LSU_HUM
  logic [XLEN-1:0] b_paddr;
  wire [XLEN-1:0] mshr_store_addr = lsu_l1d.wvalid ? lsu_l1d.waddr : b_paddr;
`else
  wire [XLEN-1:0] mshr_store_addr = lsu_l1d.waddr;
`endif
  if (`RAPT_L1D_MSHRS > 0) begin : g_mshr
    rapt_l1d_mshr #(
        .Xlen(XLEN),
        .Entries(`RAPT_L1D_MSHRS),
        // mshr_fill_ready already excludes every line-invalidation cycle.
        .StallFillOnLineInvalidate(1'b1),
        .StoreMerge(MergeStores),
        .LineBytes(L1D_LINE_SIZE * (XLEN / 8))
    ) misses (
        .clock,
        .reset,
        .invalidate(mshr_invalidate),
        .invalidate_line(mshr_invalidate_line),
        .invalidate_addr(mshr_inv_addr),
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
        .lookup_version(load_context_q.version),
        .lookup_ready(mshr_ready),
        .lookup_error(mshr_error),
        .lookup_buffered(mshr_buffered),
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
        .store_alloc(store_to_mshr && !store_mshr_match),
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
    localparam int MshrCount = `RAPT_L1D_MSHRS > 0 ? `RAPT_L1D_MSHRS : 1;
    localparam int MshrIdW   = `RAPT_L1D_MSHRS > 1 ? $clog2(`RAPT_L1D_MSHRS) : 1;
    // Track issued reads until installation or invalidation. Unissued requests
    // and a fill that already owns the port are checked separately below.
    logic [MshrCount-1:0] mshr_track_valid, mshr_track_clear, store_line_match;
    logic [XLEN-1:L1dLineOffset] mshr_track_line[MshrCount];
    for (genvar i = 0; i < `RAPT_L1D_MSHRS; i++) begin : g_mshr_track_clear
      wire track_fill_hit = mshr_fill_valid && mshr_fill_ready
          && mshr_track_line[i] == mshr_fill_addr[XLEN-1:L1dLineOffset];
      wire track_inv_hit = mshr_invalidate_line
          && mshr_track_line[i] == mshr_inv_addr[XLEN-1:L1dLineOffset];
      wire track_ext_hit = external_write_valid_i
          && mshr_track_line[i] >= external_write_first_i[XLEN-1:L1dLineOffset]
          && mshr_track_line[i] <= external_write_last_i[XLEN-1:L1dLineOffset];
      assign store_line_match[i] = mshr_track_line[i] == lsu_l1d.waddr[XLEN-1:L1dLineOffset];
      wire track_store_hit = !MergeStores && !mshr_busy && lsu_l1d.wvalid && store_line_match[i];
      assign mshr_track_clear[i] = track_fill_hit || track_inv_hit || track_ext_hit
          || track_store_hit;
    end
    always_ff @(posedge clock) begin
      if (reset || mshr_invalidate || (!mshr_busy && !mshr_fill_owned)) begin
        mshr_track_valid <= '0;
      end else begin
        for (int i = 0; i < `RAPT_L1D_MSHRS; i++) begin
          if (mshr_track_valid[i] && mshr_track_clear[i]) mshr_track_valid[i] <= 1'b0;
        end
        if (mshr_req_valid && mshr_req_ready) begin
          mshr_track_valid[MshrIdW'(mshr_req_id)] <= 1'b1;
          mshr_track_line[MshrIdW'(mshr_req_id)] <= mshr_req_addr[XLEN-1:L1dLineOffset];
        end
      end
    end
    always_ff @(posedge clock) begin
      if (reset || MergeStores || mshr_invalidate) begin
        store_inv_pending_q <= 1'b0;
      end else if (lsu_l1d.wvalid && store_accept && mshr_busy) begin
        store_inv_pending_q <= 1'b1;
        store_inv_addr_q <= lsu_l1d.waddr;
      end else if (store_inv_pending_q && !mshr_evict_valid) begin
        store_inv_pending_q <= 1'b0;
      end
    end
    wire fill_matches_store = mshr_fill_owned
        && mshr_fill_addr[XLEN-1:L1dLineOffset] == lsu_l1d.waddr[XLEN-1:L1dLineOffset];
    assign store_mshr_conflict = |(mshr_track_valid & store_line_match) || fill_matches_store
        || (mshr_busy && (mshr_req_valid || mshr_invalidate || mshr_invalidate_line));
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
    wire sva_mshr_track_live = MergeStores || ((mshr_track_valid & ~sva_mshr_live_sent) == '0);
    `RAPT_SVA_IMPLY(clock, reset, L1D_NONMERGE_STORE_MSHR_SAFE, sva_nonmerge_store_issues,
                    !sva_uninstalled_store_hit)
    `RAPT_SVA(clock, reset, L1D_MSHR_TRACK_NO_GHOST, sva_mshr_track_live)
`endif
  end else begin : g_no_mshr
    assign store_mshr_conflict = 1'b0;
    assign store_inv_pending_q = 1'b0;
    assign store_inv_addr_q = '0;
    assign mshr_pf_accept = 1'b0;
    assign mshr_fill_dirty = '0;
    assign mshr_fill_store_lost = 0;
    assign mshr_fill_owned = 0;
    assign store_mshr_line_busy = 0;
    assign store_mshr_match = 0;
    assign store_mshr_free = 0;
    assign store_mshr_pending = 0;
    assign load_mshr_store_match = 0;
    assign mshr_ready = 0;
    assign mshr_buffered = 0;
    assign mshr_error = 0;
    assign mshr_wait = 0;
    assign mshr_data = '0;
    assign mshr_busy = 0;
    assign mshr_wake = 0;
    assign mshr_req_valid = 0;
    assign mshr_req_id = '0;
    assign mshr_req_addr = '0;
    assign mshr_fill_valid = 0;
    assign mshr_fill_addr = '0;
    assign mshr_fill_mask = '0;
    assign mshr_fill_data = '0;
  end

  pmp_state_if pmp_state ();

  rapt_pmp_state pmp_state_regs (
      .clock (clock),
      .reset (reset),
      .update(pmp_update),
      .state (pmp_state)
  );

  logic [1:0] l1d_pbmt;
  logic l1d_check_valid;
  logic [2:0] l1d_check_offset;
  logic [3:0] l1d_check_size_m1;
  logic [3:0] l1d_orig_size_m1;
  logic load_io_size_fault, store_io_size_fault;
  assign load_io_size_fault = l1d_orig_misaligned && (l1d_pbmt == 2'b10 || rapt_pkg::addr_device(
      l1d_addr
  ));
  assign store_io_size_fault = exu_l1d.misaligned
      && (exu_l1d.pbmt == 2'b10 || rapt_pkg::addr_device(
      exu_l1d.paddr
  ));
  logic [4:0] l1d_ralu;
  logic [XLEN-1:0] rec_addr;
  // The load and store-translation ports can wait concurrently, even at the
  // same VA. A shared TRAP state must complete only the captured owner.
  logic rec_store;
`ifdef RAPT_H_EXTENSION
  logic l1d_exec;
  logic load_guest_q;
  logic ptw_exec_q, ptw_vs_bare_q;
  logic [1:0] ptw_mode_q;
  logic ptw_guest_fault, ptw_fault_ptw, rec_gptw;
  logic [XLEN-1:2] ptw_fault_gpa, rec_gpa;
  logic [2:0] dtlb_g_perm, dstlb_g_perm, ptw_result_g_perm;
  wire load_guest = lsu_l1d.rguest;
  wire load_vs_bare = load_guest && !csr_bcast.vsatp_en;
  wire [1:0] load_tlb_mode = !load_guest ? 2'b00 : (csr_bcast.vsatp_en ? 2'b01 : 2'b10);
  wire store_guest = exu_l1d.guest;
  wire store_vs_bare = store_guest && !csr_bcast.vsatp_en;
  wire [1:0] store_tlb_mode = !store_guest ? 2'b00 : (csr_bcast.vsatp_en ? 2'b01 : 2'b10);
  wire hgatp_dtlb_flush = csr_bcast.hgatp_flush;
  wire load_req_exec = lsu_l1d.rexec;
  wire ptw_native_read = ptw_mode_q == 0 && !ptw_exec_q;
`else
  wire load_guest = 1'b0;
  wire load_guest_q = 1'b0;
  wire l1d_exec = 1'b0;
  wire ptw_native_read = 1'b1;
  wire load_vs_bare = 1'b0;
  wire store_vs_bare = 1'b0;
  wire ptw_vs_bare_q = 1'b0;
  wire hgatp_dtlb_flush = 1'b0;
  wire load_req_exec = 1'b0;
`endif

  // Tag and valid arrays (kept as registers for multi-port read and fast bulk invalidation)
  // Per-line tag + per-word valid: one tag per (way, set); each word in a
  // cache line has independent valid tracking so partial fills / invalidates
  // don't require whole-line eviction.  When a new tag is installed in a
  // line (tag mismatch), all valid bits except the new target are cleared.
  if (PADDR_BITS > XLEN || PADDR_BITS <= L1D_LEN + L1D_LINE_LEN + L1dOffsetBits)
    begin : g_invalid_paddr_width
    $error("L1D physical address width must fit its request and cache geometry");
  end
  localparam unsigned L1dWayW = L1D_N_WAYS > 1 ? $clog2(L1D_N_WAYS) : 1;
  logic [L1D_SIZE-1:0] fence_clear_set;
  logic [L1D_SIZE-1:0] maintenance_set;
  logic [L1D_LEN-1:0] probe_set;
  logic [L1dTagW-1:0] probe_tag;
  logic probe_clearing;
  logic l1d_update;
  logic local_cbo_line_clear, line_clearing;
  logic [L1D_LEN-1:0] line_clear_set;
  logic [L1dTagW-1:0] line_clear_tag;
  logic [L1D_N_WAYS-1:0] probe_dirty_way;
  logic [L1dWayW-1:0] probe_dirty_selected_way;
  logic probe_dirty_request;
  logic target_request, target_invalidate, target_dirty_request, target_clear;
  // Only the physical line index/tag participates in maintenance lookup.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0] target_addr;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [L1D_LEN-1:0] first_dirty_set;
  logic [L1dWayW-1:0] first_dirty_way;
  localparam int CboLines = (64 > (L1D_LINE_SIZE * XLEN / 8)) ? 64 / (L1D_LINE_SIZE * XLEN / 8) : 1;
  localparam int CboLineBits = CboLines > 1 ? $clog2(CboLines) : 1;
  logic [CboLineBits-1:0] cbo_line_q;
  logic cbo_done_q;
  localparam bit LocalZeroEn = WriteBack && !L2Inclusive && !L2Release && (L1dLineOffset == 6);
  logic target_cbo, target_store, target_load;
  logic local_zero, local_zero_fire;
  logic zero_complete;
  // Maintenance and refill logic reference these before the address logic.
  logic [L1D_LEN-1:0] waddr_idx;
  logic [L1D_LINE_LEN-1:0] addr_offset;
  assign zero_complete = lsu_l1d.wvalid && store_accept && lsu_l1d.wzero && !local_zero;

  // No tag lookup: invalidate every way of the VA-selected set. A CBO block
  // is 64 bytes even for presets with smaller cache lines, so ignore index
  // bits below bit 6. Index bits above the page offset are also ignored: a
  // larger custom geometry clears all possible physical colors safely.
  // The CBO broadcast omits address bits [5:0]. Reconstruct them before
  // slicing by cache-line geometry, which can start below bit 6 for 16-byte
  // lines (small, middle and formal presets).
  logic [XLEN-1:0] cbo_addr;
  assign cbo_addr = {cmu_bcast.cbo_block, 6'b0};
  assign probe_set = probe_addr_i[L1dLineOffset+:L1D_LEN];
  assign probe_tag = probe_addr_i[L1dLineOffset+L1D_LEN+:L1dTagW];
  assign local_cbo_line_clear = WriteBack && L2Inclusive && cmu_bcast.cbo_inval;
  logic bus_store_hit_update;
  assign probe_clearing = probe_valid_i && !probe_wb_hold && !local_cbo_line_clear
      && !l1d_update && !bus_store_hit_update;
  assign probe_dirty_request = WriteBack && probe_valid_i && |probe_dirty_way;
  always_comb begin
    probe_dirty_selected_way = '0;
    for (int way = L1D_N_WAYS - 1; way >= 0; way--)
    if (probe_dirty_way[way]) probe_dirty_selected_way = L1dWayW'(way);
  end
  localparam bit TargetedZero = WriteBack && TargetedCoherence && (L1dLineOffset == 6);
  localparam int ZeroSetShift = L1dLineOffset < 6 ? 6 - L1dLineOffset : 0;
  localparam logic [11:0] CboIndexMask = 12'((L1D_SIZE - 1) << L1dLineOffset) & 12'hfc0;
  wire compat_uncached_store_clear = WriteBack && !TargetedCoherence
      && (coherent_write || (lsu_l1d.wvalid && store_accept && !cacheable_w
          && rapt_pkg::addr_cacheable(
      lsu_l1d.waddr
  )));
  for (genvar s = 0; s < L1D_SIZE; s++) begin : g_maintenance_set
    assign maintenance_set[s] = compat_uncached_store_clear
      || ((!WriteBack || (!L2Inclusive && !TargetedCoherence)) && cmu_bcast.cbo_inval
        && (12'(s << L1dLineOffset) & CboIndexMask)
            == (cbo_addr[11:0] & CboIndexMask))
        || (!TargetedZero && zero_complete
            && ((s >> ZeroSetShift) == (int'(waddr_idx) >> ZeroSetShift)))
        // A failed posted store already updated a resident copy at acceptance.
        // Drop that set; write-through lines hold no other dirty state.
        || (!WriteBack && l1d_bus.posted_error
        && 32'(s) == 32'(l1d_bus.posted_error_addr[L1D_LEN+L1dLineOffset-1:L1dLineOffset]))
        || (!WriteBack && external_write_valid_i
        && (external_write_first_i[XLEN-1:L1dLineOffset]
                != external_write_last_i[XLEN-1:L1dLineOffset]
            || 32'(s) == 32'(external_write_first_i[L1D_LEN+L1dLineOffset-1:L1dLineOffset])));
  end
  assign fence_clear_busy = cmu_bcast.cbo_inval || probe_valid_i || |fence_clear_set
      || store_inv_defer;
  assign mshr_clear_all = cmu_bcast.cbo_inval || (L2Inclusive && probe_valid_i)
      || |fence_clear_set;
  // The L2 holds its probe until the exact physical line has been cleared by
  // the tag array. The registered response prevents an early replacement.
  always_ff @(posedge clock) begin
    if (reset) probe_ready_o <= 1'b0;
    else probe_ready_o <= probe_clearing;
  end

  logic refill_line, demand_done;
  logic [L1D_LINE_LEN-1:0] refill_word;
  logic demand_beat, line_read_request;
  logic [XLEN-1:0] refill_base, refill_last;
  assign refill_base = {l1d_addr[XLEN-1:L1dLineOffset], {L1dLineOffset{1'b0}}};
  wire refill_in_ram = rapt_pkg::refill_ram_span(refill_base, refill_last);
  assign refill_last = refill_base | XLEN'((1 << L1dLineOffset) - 1);
  assign line_read_request = LineRefill && refill_safe;
  assign demand_beat = !refill_line || refill_word == addr_offset;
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
  logic [7:0] rstrb;

  logic [L1dTagW-1:0] addr_tag;
  logic [L1D_LEN-1:0] addr_idx;
  logic data_hit;  // SRAM data ready after 1-cycle read latency
  logic [XLEN-1:0] l1d_data;
  logic cacheable_r;

  logic [L1dTagW-1:0] waddr_tag;
  logic [L1D_LINE_LEN-1:0] waddr_offset;
  logic hit_w;

  logic mmu_en;
  logic store_tlb_miss;
  logic load_tlb_miss;
  rapt_pkg::mem_context_t ptw_context_q;
  rapt_pkg::mem_context_t perm_load_context;
  rapt_pkg::mem_context_t ptw_request_context;
  logic tlb_hit;
  logic [XLEN-1:10] dtlb_ptag;
  rapt_pkg::tlb_flags_t dtlb_pte;

  logic stlb_mmu;  // PTW was started for a store (vs load)
  logic stlb_hit;
  logic [XLEN-1:10] dstlb_ptag;
  logic [6:0] dstlb_pte;

  logic [XLEN-1:0] cause;
  logic [XLEN-1:0] store_paddr;
  logic [1:0] store_pbmt;
  logic store_access_fault;
  logic store_check_valid, store_page_fault;
  logic store_check_capture;

  // atomic support
  logic [XLEN-1:0] reservation;
  logic reservation_valid;
  logic [3:0] reservation_size_m1;
  logic lr_interfered;
  logic external_hits_reservation, external_hits_lr;
  function automatic logic external_overlap(input logic [XLEN-1:0] first,
                                            input logic [3:0] size_m1);
    return external_write_valid_i
        && {1'b0, external_write_first_i} <= ({1'b0, first} + (XLEN+1)'(size_m1))
        && external_write_last_i >= first;
  endfunction
  localparam int ProbeLineOffW = $clog2(`RAPT_CACHE_LINE_BYTES);
  function automatic logic probe_overlap(input logic [XLEN-1:0] first);
    return probe_valid_i && (probe_addr_i[XLEN-1:ProbeLineOffW] == first[XLEN-1:ProbeLineOffW]);
  endfunction
  assign external_hits_reservation = reservation_valid && (external_overlap(
      reservation, reservation_size_m1
  ) || probe_overlap(
      reservation
  ));
  // Translation has not produced a PA during PTWAIT. Poison that in-flight
  // LR conservatively; subsequent hot-TLB attempts use physical overlap.
  wire lr_physical_overlap = external_overlap(
      l1d_addr, l1d_ralu[1:0] == 2'b11 ? 4'd7 : 4'd3
  ) || probe_overlap(
      l1d_addr
  );
  assign external_hits_lr = l1d_atomic_lock
      && ((l1d_state == PTWAIT && (external_write_valid_i || probe_valid_i))
        || ((l1d_state == LD_CHECK || l1d_state == LD_A || l1d_state == LD_D)
          && lr_physical_overlap));


  // PTW instance signals
  logic ptw_req;
  /* verilator lint_off UNUSEDSIGNAL */
  logic ptw_busy;
  logic load_killed;
  /* verilator lint_on UNUSEDSIGNAL */
  logic ptw_done, ptw_fault;
  logic ptw_arvalid, ptw_inspect, ptw_kill;
  logic [        XLEN-1:0] ptw_araddr;
  logic [        XLEN-1:0] ptw_vaddr;
  logic [       XLEN-1:10] ptw_result_ptag;
  logic [       XLEN-1:12] ptw_result_vtag;
  rapt_pkg::tlb_flags_t ptw_result_pte;

  // mis-alignment check
  logic                    mis_align_load;
  logic                    mis_align_store;

  logic [        XLEN-1:0] l1d_data_u;
  logic [      XLEN/8-1:0] l1d_strobe_u;
  logic                    l1d_valid_u;
  // When set together with valid_u==0, the update commit invalidates the
  // selected (idx, off) word in EVERY way (broadcast invalidate).  Used for
  // failed stores so that any duplicate-tag legacy line cannot keep stale
  // data in a non-`store_hit_way` slot.
  logic                    l1d_inv_all_ways;
  logic [     L1dTagW-1:0] l1d_tag_u;
  // Dedicated tag vs data set/word registers partition placement fanout cleanly
  // between u_tags and u_data without synthesis fanout pragmas.
  logic [     L1D_LEN-1:0] l1d_idx;
  logic [L1D_LINE_LEN-1:0] l1d_off;
  logic [     L1D_LEN-1:0] l1d_data_idx;
  logic [L1D_LINE_LEN-1:0] l1d_data_off;
  logic [     L1dWayW-1:0] l1d_way;  // which way for pending l1d_update
  logic [     L1dWayW-1:0] ld_fill_way_r;  // registered fill way for load miss
  logic [    L1D_SIZE-1:0] d_replace_bit;  // random replacement toggle per set (2-way only)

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
  wb_state_t wb_state;
  logic dirty_any, wb_dirty_any, wb_line_valid, wb_valid, wb_capture_ready, wb_blocked;
  logic update_dirty, local_store, local_store_ready;
  logic lsu_bus_write_pending_q;
  logic lsu_bus_write_allowed, lsu_bus_write_response;
  logic [L1D_LEN-1:0] wb_set;
  logic [L1dWayW-1:0] wb_way;
  logic [L1dWayW-1:0] ld_fill_way;
  logic [L1D_LEN-1:0] mshr_fill_idx;
  logic [L1dTagW-1:0] mshr_fill_tag;
  logic [L1D_LEN-1:0] tag_store_idx;
  logic [L1dTagW-1:0] tag_store_tag;
  logic [L1dTagW-1:0] wb_tag;
  logic [L1D_LEN-1:0] tag_inspect_set;
  logic [1:0] tag_inspect_source;
  logic [L1D_LINE_SIZE-1:0] wb_dirty, wb_valid_words;
  logic [L1D_LINE_SIZE*XLEN-1:0] wb_line_data;
  logic [L1D_LINE_SIZE*XLEN-1:0] release_line_q;
  logic [L1D_LINE_SIZE-1:0] release_mask_q;
  logic release_has_data_q;
  logic [XLEN-1:0] release_line_addr_q;
  logic [L1D_LINE_LEN-1:0] release_word_q;
  logic wb_release_mode, release_clearing;
  assign release_clearing = wb_state == WB_RELEASE_CLEAR;
  assign line_clearing = release_clearing || probe_clearing || local_cbo_line_clear || target_clear;
  assign line_clear_set = release_clearing ? wb_set
      : local_cbo_line_clear ? cbo_addr[L1dLineOffset+:L1D_LEN]
      : (!probe_valid_i && target_request) ? target_addr[L1dLineOffset+:L1D_LEN] : probe_set;
  assign line_clear_tag = release_clearing
      ? release_line_addr_q[L1dLineOffset+L1D_LEN+:L1dTagW]
      : local_cbo_line_clear ? cbo_addr[L1dLineOffset+L1D_LEN+:L1dTagW]
      : (!probe_valid_i && target_request)
      ? target_addr[L1dLineOffset+L1D_LEN+:L1dTagW] : probe_tag;
  // A completed refill buffer is also a readable copy. Voluntary Release
  // relinquishes that copy along with the array, or an L2 write could leave
  // a stale replay buffer after the directory no longer lists this client.
  assign mshr_evict_valid = release_clearing || (!L2Inclusive && probe_valid_i)
      || local_cbo_line_clear || target_clear;
  assign mshr_evict_addr = XLEN'({line_clear_tag, line_clear_set, {L1dLineOffset{1'b0}}});
  logic [XLEN-1:0] wb_addr, wb_data;
  localparam int DataChunks = L1D_LINE_SIZE * XLEN / 64;
  localparam int DataBanks  = ((L1D_N_WAYS + DataChunks - 1) / DataChunks) * DataChunks;
  logic [63:0] data_bank_rdata[DataBanks];
  logic wb_drain_request;
  localparam logic [7:0] FullStoreWstrb = 8'({XLEN / 8{1'b1}});
  logic [L1dWayW-1:0] store_hit_way, store_fill_way;
  logic wb_global_request, wb_victim_request, wb_targeted;
  logic load_victim_request, load_victim_valid, load_victim_dirty;
  logic [L1dTagW-1:0] load_victim_tag;
  logic wb_global_dirty;
  logic wb_fill_probe, wb_fill_victim, wb_read_match;
  logic wb_store_match, wb_fill_match, wb_target_match;
  wire wb_store_hold = L2Inclusive ? wb_busy : wb_store_match;
  wire wb_target_hold = L2Inclusive ? wb_busy : wb_target_match;
  logic tag_probe_fill;
  logic wb_probe_mode;
  logic wb_start;
  logic store_allocate, wb_store_lookup, wb_store_probe, wb_store_victim, wb_load_lookup;
  logic [L1D_LEN-1:0] wb_probe_set;
  logic [L1dWayW-1:0] wb_probe_way;
  // Allocate/zero locally in L1D on hits or clean/invalid victims; bypass to
  // the 1-burst wzero path when a miss would evict a dirty line, avoiding
  // L1D thrashing and multi-word writeback stalls on large streaming zeroes.
  wire local_zero_victim_dirty = (l1d_state == IDLE) && (wb_state == WB_IDLE)
      && !tag_probe_fill && !hit_w && wb_dirty_any && (wb_tag != waddr_tag);
  assign local_zero = LocalZeroEn && !write_precise && !lsu_bus_write_pending_q
      && cacheable_w && lsu_l1d.wzero && !local_zero_victim_dirty;
  assign store_allocate = !L2Inclusive && cacheable_w
      && ((!lsu_l1d.wzero && lsu_l1d.walu == FullStoreWstrb
              && lsu_l1d.waddr[L1dOffsetBits-1:0] == '0)
          || local_zero);
  // RAM lines refill as a burst, so any cacheable store there can miss into an
  // MSHR. A full word to an untouched line needs no read and allocates in place.
  assign store_mergeable = MergeStores && !write_precise && cacheable_w
      && !lsu_l1d.wzero && rapt_pkg::refill_ram_span(
      {lsu_l1d.waddr[XLEN-1:GuardOffset], {GuardOffset{1'b0}}},
      lsu_l1d.waddr | XLEN'((1 << GuardOffset) - 1)
  );
  assign store_to_mshr = store_mergeable && !hit_w && (store_mshr_match || !store_allocate);
  // Choose store metadata before cacheability and byte-mask decode. Those
  // gate the victim request, not its lookup; other stores cannot capture it.
  assign wb_store_lookup = l1d_state == IDLE && lsu_l1d.wvalid && !tag_probe_fill;
  assign wb_store_probe = wb_store_lookup && store_allocate && !store_to_mshr;
  // A load whose read must follow this line's store bytes cannot leave LD_A
  // before they install; it keeps the load-side lookup, so only the fill runs.
  assign store_fill_window = MergeStores && l1d_state == LD_A && !mshr_eligible
      && load_mshr_store_match;
  assign wb_load_lookup = l1d_state == LD_A && !store_fill_window;
  assign wb_fill_probe = tag_probe_fill && mshr_fill_valid
      && (l1d_state == IDLE || l1d_state == LD_CHECK || store_fill_window);
  // Store and refill victims share tag_store_idx/store_fill_way from registered
  // ownership (tag_probe_fill), keeping mshr_fill_valid off wb_probe_*.
  assign wb_probe_set = (probe_dirty_request || target_dirty_request) ? line_clear_set
      : wb_load_lookup ? addr_idx : tag_store_idx;
  assign wb_probe_way = (probe_dirty_request || target_dirty_request) ? probe_dirty_selected_way
      : wb_load_lookup ? ld_fill_way : store_fill_way;
  // Completed refills choose their victim at installation, not allocation.
  // The writeback queue must own every dirty byte before the array is reused.
  assign wb_fill_victim = wb_fill_probe && (L2Release
      ? (|wb_valid_words && wb_tag != mshr_fill_tag) : wb_dirty_any);
  wire wb_fill_capture = wb_fill_victim && (L2Inclusive || wb_capture_ready || store_fill_window);
  assign wb_store_victim = wb_store_probe && !hit_w
      && (L2Release ? |wb_valid_words : wb_dirty_any) && wb_tag != waddr_tag;
  // Same rule as a load refill below: a read must not overtake the resident
  // line's own dirty words, which the installation would then overwrite.
  assign store_resident_dirty = wb_store_lookup && store_to_mshr && !store_mshr_match
      && wb_dirty_any && wb_tag == waddr_tag;
  // The L1D is this hart's point of coherence. Only instruction publication
  // needs a global clean; walkers and mismatched attributes select one line.
  // Keep the inclusive L2's established probe/release protocol unchanged.
  wire wb_global_compat_store = lsu_l1d.wvalid
      && ((!cacheable_w && rapt_pkg::addr_cacheable(lsu_l1d.waddr))
          || (lsu_l1d.wzero && !local_zero));
  wire wb_global_compat_load = l1d_state == LD_A && !load_perm_denied_q
      && (!cacheable_r || l1d_atomic_lock);
  wire wb_global_pending = writeback_drain || |fence_clear_set
      || (!TargetedZero && lsu_l1d.wvalid && lsu_l1d.wzero && !local_zero)
      || (!TargetedCoherence && !L2Inclusive && cmu_bcast.cbo_inval)
      || (!TargetedCoherence
          && (writeback_cbo || ((coherent_request || ptw_inspect) && !pte_resident)
              || coherent_write || wb_global_compat_store || wb_global_compat_load));
  assign wb_global_request = !probe_valid_i && wb_global_pending;
  assign target_cbo = TargetedCoherence && writeback_cbo && !cbo_done_q;
  assign target_store = lsu_l1d.wvalid
      && (!cacheable_w || (TargetedZero && lsu_l1d.wzero && !local_zero))
      && rapt_pkg::addr_cacheable(lsu_l1d.waddr);
  assign target_load = l1d_state == LD_A && !load_perm_denied_q && !vector_probe
      && ((!cacheable_r && lsu_l1d.ordered && rapt_pkg::addr_cacheable(
      l1d_addr
  )) || l1d_atomic_lock);
  assign target_request = WriteBack && TargetedCoherence
      && (target_cbo || ptw_inspect || coherent_request || target_store || target_load);
  assign target_addr = target_cbo
      ? ({writeback_block, 6'b0} | (XLEN'(cbo_line_q) << L1dLineOffset))
      : ptw_inspect ? ptw_araddr : target_load ? l1d_addr
      : coherent_request ? coherent_addr : lsu_l1d.waddr;
  assign target_invalidate = target_cbo ? writeback_cbo_invalidate
      : ptw_inspect ? 1'b0 : target_load ? !cacheable_r
      : !coherent_request && target_store;
  assign target_dirty_request = target_request && !probe_valid_i && |probe_dirty_way
      && !(pte_resident && !target_cbo);
  // Dirty ownership moves to the queue at capture; external observers must
  // still wait for B. Clean invalidations cannot race an array installation.
  // Both targeted stores (CBO.ZERO / NC RAM store) and targeted NC loads wait
  // for !mshr_busy before issuing to the bus, and MergeStores also waits for
  // mshr_fill_owned to install. Defer target_clear until both drain so it
  // cannot assert mshr_invalidate_line every cycle and starve MSHR progress.
  assign target_clear = target_request && target_invalidate && !probe_valid_i
      && !(|probe_dirty_way) && wb_state == WB_IDLE && !wb_target_hold
      && !writeback_error && !l1d_update && !store_mshr_pending && !store_inv_pending_q
      && !mshr_busy && !(MergeStores && mshr_fill_owned);
  assign writeback_cbo_done = !WriteBack || (!TargetedCoherence ? writeback_idle : cbo_done_q);
  always_ff @(posedge clock) begin
    if (reset || !writeback_cbo) begin
      cbo_line_q <= '0;
      cbo_done_q <= 1'b0;
    end else if (target_cbo && !probe_valid_i && !(|probe_dirty_way)
        && wb_state == WB_IDLE && !wb_target_hold && !writeback_error && !l1d_update
        && !mshr_busy && !(MergeStores && mshr_fill_owned) && !store_mshr_pending
        && !store_inv_pending_q) begin
      if (cbo_line_q == CboLineBits'(CboLines - 1)) cbo_done_q <= 1'b1;
      else cbo_line_q <= cbo_line_q + 1'b1;
    end
  end
  // A refill buffer chooses and captures its victim at installation, so its
  // read goes first; only the requested line's own dirty words must reach
  // memory before that read. A read into the array needs its way free first.
  logic load_victim_same_line;
  assign load_victim_same_line = load_victim_tag == addr_tag;
  assign load_victim_request = l1d_state == LD_A && !load_perm_denied_q && !vector_probe
      && cacheable_r && !(|load_way_hit) && !store_fill_window
      && (L2Release ? load_victim_valid : load_victim_dirty)
      && ((MergeStores && mshr_eligible) ? load_victim_same_line
          : (line_read_request || !load_victim_same_line));
  assign wb_victim_request = load_victim_request;
  wire ordinary_request = wb_global_pending || target_dirty_request || wb_victim_request
      || wb_store_victim || store_resident_dirty || wb_fill_capture;
  assign wb_drain_request = probe_valid_i ? probe_dirty_request : ordinary_request;
  // A global drain with no dirty words must not displace a clean victim
  // release. Otherwise WB_SCAN immediately returns to IDLE and retries the
  // same scan forever while the waiting load remains held in LD_A.
  assign wb_global_dirty = wb_global_request && dirty_any;
  // Reserve the L2 read/CBO port only when this writeback can actually start.
  // A request blocked by an existing L2 probe/window or an unfinished bus
  // transaction cannot make progress yet; advertising it as pending there
  // would keep the very transaction it waits for from completing. Without
  // inclusive L2, capture can overlap reads and older queued writebacks;
  // an outstanding SQ write still retains exclusive response ownership.
  wire release_victim = L2Release && (wb_victim_request || wb_store_victim || wb_fill_victim);
  wire capture_available = wb_state == WB_IDLE && !l1d_update
      && (wb_capture_ready || release_victim) && !local_store_ready && !bus_store_hit_update;
  wire local_bus_available = !lsu_bus_write_pending_q && !l1d_bus.posted_busy && l1d_state != LD_D;
  wire ordinary_state = l1d_state == IDLE || l1d_state == LD_A || l1d_state == PTWAIT
      || l1d_state == LD_CHECK;
  // Let committed MSHR stores install (including victim writebacks) before
  // handing the bus to DMA. Once drained, no new dirty owner may appear.
  logic ordinary_reserved_q;
  assign dma_busy_o = WriteBack && (store_mshr_pending || wb_busy || wb_state != WB_IDLE
      || l1d_update || ordinary_reserved_q);
  wire ordinary_candidate = (!dma_hold_i || store_mshr_pending) && capture_available
      && ordinary_state && !probe_window_i
      && (L2Inclusive ? l1d_bus.idle : local_bus_available)
      && ordinary_request && (dirty_any || release_victim);
  // Acquire the L2 admission interlock before starting an ordinary capture.
  // An AR accepted on the reservation edge wins. Recheck the probe window
  // and victim on the following edge, when L2 can see the reservation.

  always_ff @(posedge clock) begin
    ordinary_reserved_q <= !reset && ordinary_candidate;
  end
  wire ordinary_start = ordinary_candidate && (!L2Inclusive || ordinary_reserved_q);
  wire probe_start = capture_available && probe_dirty_request && !wb_busy
      && (L2Inclusive || dma_hold_i || local_bus_available) && (dirty_any || release_victim);
  assign wb_start = probe_valid_i ? probe_start : ordinary_start;
  wire ordinary_pending = L2Inclusive ? ordinary_reserved_q : ordinary_start;
  assign writeback_bus_pending_o = WriteBack && !probe_valid_i
      && (ordinary_pending || (wb_state != WB_IDLE && !wb_probe_mode) || wb_busy);
  // A Probe can clear a clean copy before an unstarted voluntary Release.
  // Keep that Release hold on ordinary requests: a Probe of another line
  // must not let a waiting miss overwrite its own dirty victim.
  // Ordered device requests and global maintenance drain every older write.
  // A replayable cold miss can park its MSHR until this physical line retires.
  wire wb_queue_hold = (wb_busy && (L2Inclusive || probe_valid_i || wb_global_request
      || (l1d_state == LD_A && !cacheable_r && lsu_l1d.ordered)))
      || (target_request && wb_target_hold)
      || (l1d_state == LD_A && wb_read_match && (!mshr_eligible || mshr_buffered || |load_way_hit));
  wire probe_hold = WriteBack && ((dirty_any && wb_drain_request)
      || wb_queue_hold
      || target_dirty_request
      || wb_state != WB_IDLE || writeback_error);
  wire dirty_update_pending = WriteBack && update_dirty && l1d_update;
  assign probe_wb_hold = probe_hold || dirty_update_pending;
  wire wb_probe_dirty_hold = probe_valid_i && (probe_dirty_request || target_request);
  wire wb_ordinary_dirty_hold = WriteBack && dirty_any
      && (wb_probe_dirty_hold || wb_global_pending || wb_victim_request
          || wb_store_victim || store_resident_dirty || wb_fill_capture);
  wire ownership_hold = probe_hold || wb_ordinary_dirty_hold
      || (WriteBack && L2Release && (wb_victim_request || wb_store_victim || wb_fill_victim));
  assign wb_hold = ownership_hold || dirty_update_pending;
  // Only the load victim (or a store-fill victim during store_fill_window)
  // can be requested in LD_A. Express that state contract before the shared
  // tag probe so store selection cannot reach a load's retry/miss response.
  assign load_miss_wb_hold = WriteBack
      && ((dirty_any
              && (wb_probe_dirty_hold || wb_global_pending || load_victim_request
                  || wb_fill_capture))
          || wb_queue_hold
          || target_dirty_request
      || wb_state != WB_IDLE || writeback_error
          || (update_dirty && l1d_update)
          || (L2Release && (load_victim_request || wb_fill_victim)));
  `RAPT_SVA_IMPLY(clock, reset, L1D_LOAD_HOLD_EQUIVALENT, l1d_state == LD_A,
                  load_miss_wb_hold == wb_hold)
  // Idle/ready must depend only on registered writeback state and dirty data.
  // wb_hold also contains the current drain request; feeding it into these
  // outputs creates request -> hold -> ready/idle -> request loops across the
  // bus, frontend cancellation, and retirement fence logic.
  // Posted write-through stores have left the SQ before their B response;
  // ordering points that drain the SQ must also wait for those responses.
  // Buffered writebacks retain wb_busy until every B has completed.
  assign writeback_idle = (!WriteBack || (!dirty_any && !wb_busy && wb_state == WB_IDLE
      && !writeback_error && !l1d_update && !store_mshr_pending)) && !l1d_bus.posted_busy;
  wire coherent_target_clean = !TargetedCoherence ? (!dirty_any || pte_resident)
      : (coherent_request && !ptw_inspect && !target_cbo && !probe_valid_i && (!(|probe_dirty_way) || pte_resident));
  wire iptw_port_free = l1d_state == IDLE && !ptw_busy;
  assign coherent_ready = coherent_request && iptw_port_free && !l1d_update && !lsu_bus_write_pending_q
      && !store_mshr_pending && (!pte_resident || pte_ready)
      && (!WriteBack || (coherent_target_clean && !wb_busy && wb_state == WB_IDLE && !writeback_error));
  // Once a store is offered to the bus, its response retains ownership even
  // if a pending cache update makes that address a hit before B returns.
  // Probe writebacks use the dedicated probe-release path, not l1d_bus AW/W.
  wire wb_bus_valid = wb_valid && !wb_probe_mode;
  wire wb_bus_idle = (wb_state == WB_IDLE || wb_probe_mode) && !(wb_busy && !wb_probe_mode);
  always_ff @(posedge clock) begin
    if (reset) lsu_bus_write_pending_q <= 1'b0;
    else if (lsu_l1d.wvalid && store_accept) lsu_bus_write_pending_q <= 1'b0;
    else if (l1d_bus.awvalid && !wb_bus_valid) lsu_bus_write_pending_q <= 1'b1;
  end
  // PTW coherence also covers nonallocating partial store misses. Keep an
  // already offered store live until B; coherence waits for that owner above.
  // New SQ stores wait until the I-side request or D-side walk completes.
  wire target_store_hold = TargetedCoherence && target_store
      && (target_cbo || ptw_inspect || target_load || probe_valid_i
          || local_cbo_line_clear || l1d_update || store_mshr_pending);
  assign lsu_bus_write_allowed = !WriteBack || lsu_bus_write_pending_q
      || (!coherent_request && !ptw_busy && !target_store_hold);
  // A maintenance request may arrive while this response is in flight.
  // The bus identifies its owner; invalidating a clean copy must not discard
  // the one-cycle SQ acknowledgement or turn it into a writeback response.
  assign lsu_bus_write_response = WriteBack && lsu_bus_write_pending_q
      && l1d_bus.wready && wb_bus_idle;
  assign bus_store_hit_update = WriteBack && lsu_l1d.wvalid && lsu_bus_write_response
      && !store_error && cacheable_w && !lsu_l1d.wzero && hit_w;
  // A mergeable store never reaches the bus, whatever its lookup says while
  // a refill owns the shared probe: stores there complete in this cache.
  assign local_store = WriteBack && !write_precise && !lsu_bus_write_pending_q
      && cacheable_w
      && (local_zero
          || (!lsu_l1d.wzero
              && (store_mergeable || hit_w
                  || (!L2Inclusive && store_allocate && !wb_store_victim))));
  // Refills and queued writebacks only constrain a store of their own line:
  // it joins the refill, and a read of the line already waits for the queue.
  wire store_mshr_blocked = (!WriteBack || !cacheable_w
      || (lsu_l1d.wzero && !local_zero) || write_precise)
      ? mshr_busy : store_mshr_conflict;
  logic store_lookup_ready;
  assign store_lookup_ready = !MergeStores
      ? (!store_mshr_blocked && !(local_zero && (wb_store_victim || tag_probe_fill)))
      : !tag_probe_fill && !wb_store_victim && !store_resident_dirty
          && !(local_zero && store_mshr_line_busy)
          && (!(store_to_mshr || store_mshr_match) || !mshr_rsp_valid)
          && (!store_to_mshr || store_mshr_match || store_mshr_free);
  // A resident hit changes bytes and dirty bits in place. Its registered
  // write can consume the SRAM port while the independent tag read selects
  // the next hit. Refills, replacements and split MSHR ownership still wait.
  logic resident_update_q;
  wire resident_target = !local_zero && hit_w && !tag_probe_fill && !store_mshr_match;
  wire pipeline_hit = resident_update_q && resident_target && !wb_store_hold
      && !writeback_drain && !external_write_valid_i;
  wire resident_store_ack = local_store_ready && resident_target;
  always_ff @(posedge clock) resident_update_q <= !reset && resident_store_ack;
  assign local_store_ready = !dma_hold_i && lsu_l1d.wvalid && !store_rsp_valid_q && local_store
      && l1d_state == IDLE && wb_state == WB_IDLE && !wb_store_hold
      && !writeback_error && (!l1d_update || pipeline_hit) && !ptw_busy
      && !coherent_request && !target_clear && !fence_clear_busy && store_lookup_ready;
  assign store_mshr_fire = MergeStores && local_store_ready && !local_zero
      && (store_to_mshr || store_mshr_match);
  assign local_zero_fire = local_zero && local_store_ready;
  assign probe_release_valid_o = wb_probe_mode && wb_valid;
  assign probe_release_addr_o = wb_addr;
  assign probe_release_data_o = wb_data;
  assign release_valid_o = wb_state == WB_RELEASE_SEND;
  assign release_addr_o = release_line_addr_q | (XLEN'(release_word_q) << L1dOffsetBits);
  assign release_data_o = release_line_q[release_word_q*XLEN+:XLEN];
  assign release_has_data_o = release_has_data_q;
  `RAPT_SVA_IMPLY(clock, reset, L1D_RELEASE_HAS_DATA, release_valid_o,
                  release_has_data_q == (|release_mask_q))
  assign release_mask_o = release_mask_q[release_word_q];
  assign release_last_o = !release_has_data_o || &release_word_q;
  rapt_l1d_writeback #(
      .Xlen(XLEN),
      .Entries(2),
      .Pipelined(!L2Inclusive),
      .LineWords(L1D_LINE_SIZE)
  ) writeback (
      .clock(clock),
      .reset(reset),
      .capture_valid(WriteBack && wb_state == WB_CAPTURE && wb_line_valid && !wb_release_mode),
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
      .write_accept(wb_probe_mode ? probe_release_ready_i : l1d_bus.waccept),
      .write_ready(wb_probe_mode ? probe_release_ready_i : l1d_bus.wready),
      .write_error(!wb_probe_mode && l1d_bus.werr),
      .read_addr(l1d_addr),
      .store_line(mshr_store_addr[XLEN-1:L1dLineOffset]),
      .fill_line(mshr_fill_addr[XLEN-1:L1dLineOffset]),
      .target_line(target_addr[XLEN-1:L1dLineOffset]),
      .store_match(wb_store_match),
      .fill_match(wb_fill_match),
      .target_match(wb_target_match),
      .miss_addr(mshr_req_addr),
      .read_match(wb_read_match),
      .miss_match(wb_miss_match)
  );
  // Both failures lose acknowledged store data, so both stop the cache.
  always_ff @(posedge clock) begin
    store_lost_q <= !reset && (store_lost_q || (mshr_fill_ready && mshr_fill_store_lost));
  end
  assign writeback_error = writeback_failed || store_lost_q;
  always_ff @(posedge clock) begin
    if (reset) begin
      wb_state <= WB_IDLE;
      wb_targeted <= 0;
      wb_probe_mode <= 1'b0;
      wb_release_mode <= 1'b0;
      wb_set <= '0;
      wb_way <= '0;
      release_line_q <= '0;
      release_mask_q <= '0;
      release_has_data_q <= 1'b0;
      release_line_addr_q <= '0;
      release_word_q <= '0;
    end else if (WriteBack) begin
      case (wb_state)
        WB_IDLE:
        if (wb_start) begin
          wb_probe_mode <= probe_dirty_request;
          wb_release_mode <= L2Release && !probe_dirty_request && !target_dirty_request
              && !wb_global_dirty && (wb_victim_request || wb_store_victim || wb_fill_victim);
          wb_targeted <= probe_dirty_request || !wb_global_dirty;
          wb_set <= wb_global_dirty ? '0 : wb_probe_set;
          wb_way <= wb_global_dirty ? '0 : wb_probe_way;
          wb_state <= wb_global_dirty ? WB_SCAN : WB_READ;
        end
        WB_SCAN: begin
          if (!dirty_any) wb_state <= WB_IDLE;
          else if (DirtySkip) begin
            wb_set <= first_dirty_set;
            wb_way <= first_dirty_way;
            wb_state <= WB_READ;
          end else if (wb_dirty_any) wb_state <= WB_READ;
          else if (wb_way == L1dWayW'(L1D_N_WAYS - 1)) begin
            wb_way <= '0;
            wb_set <= wb_set + 1'b1;
            if (&wb_set) wb_state <= WB_IDLE;
          end else wb_way <= wb_way + 1'b1;
        end
        WB_READ: if (!(l1d_update && l1d_valid_u)) wb_state <= WB_CAPTURE;
        WB_CAPTURE:
        if (wb_line_valid) begin
          if (wb_release_mode) begin
            release_line_q <= wb_line_data;
            release_mask_q <= wb_dirty;
            release_has_data_q <= |wb_dirty;
            release_line_addr_q <= XLEN'({wb_tag, wb_set, {L1dLineOffset{1'b0}}});
            release_word_q <= '0;
            wb_state <= WB_RELEASE_SEND;
          end else if (wb_capture_ready) begin
            // The queue now owns the dirty data. Inclusive/Probe transfers
            // keep the array owner until their existing response protocol ends.
            wb_state <= (L2Inclusive || wb_probe_mode) ? WB_WAIT : WB_CLEAN;
          end
        end
        WB_WAIT: if (!wb_busy && !writeback_error) wb_state <= WB_CLEAN;
        WB_CLEAN: begin
          wb_state <= wb_release_mode ? WB_RELEASE_CLEAR : wb_targeted ? WB_IDLE : WB_SCAN;
          wb_probe_mode <= 1'b0;
        end
        WB_RELEASE_SEND:
        if (release_valid_o && release_ready_i) begin
          if (release_last_o) wb_state <= WB_RELEASE_ACK;
          else release_word_q <= release_word_q + 1'b1;
        end
        WB_RELEASE_ACK: if (release_ack_i) wb_state <= WB_CLEAN;
        WB_RELEASE_CLEAR: begin
          wb_release_mode <= 1'b0;
          wb_state <= WB_IDLE;
        end
        default: wb_state <= WB_IDLE;
      endcase
    end
  end

`ifndef SYNTHESIS
`ifdef RAPT_SVA_ACTIVE
  `RAPT_SVA_NEXT(clock, reset, L1D_WB_EMPTY_SCAN_FINISHES,
                 WriteBack && wb_state == WB_SCAN && !dirty_any, wb_state == WB_IDLE)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_IDLE_CLEAN, WriteBack && writeback_idle,
                  !dirty_any && !wb_busy && wb_state == WB_IDLE && !writeback_error)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_COHERENT_READY, WriteBack && coherent_ready,
                  !wb_busy && wb_state == WB_IDLE && iptw_port_free)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_FAILURE_HELD, WriteBack && writeback_failed,
                  wb_busy && !wb_valid && !writeback_idle && !coherent_ready)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_LOCAL_STORE_OWNED, WriteBack && local_store_ready,
                  !l1d_bus.wvalid || wb_valid)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_STARTS_IDLE, WriteBack && $past(wb_state == WB_IDLE)
                  && wb_state != WB_IDLE, wb_probe_mode || $past
                  (l1d_bus.idle || (!L2Inclusive && !lsu_bus_write_pending_q)))
`else
  assert property (@(posedge clock) disable iff (reset)
    (WriteBack && wb_state == WB_SCAN && !dirty_any) |=> wb_state == WB_IDLE);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && writeback_idle |-> !dirty_any && !wb_busy && wb_state == WB_IDLE
      && !writeback_error);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && coherent_ready |-> !wb_busy && wb_state == WB_IDLE
      && l1d_state == IDLE && !ptw_busy);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && writeback_failed |-> wb_busy && !wb_valid && !writeback_idle
      && !coherent_ready);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && local_store_ready |-> !l1d_bus.wvalid || wb_valid);
  assert property (@(posedge clock) disable iff (reset) WriteBack && $past(
      wb_state == WB_IDLE
  ) && wb_state != WB_IDLE |-> wb_probe_mode || $past(
      l1d_bus.idle || (!L2Inclusive && !lsu_bus_write_pending_q)
  ));
`endif
`endif

  // Report quiescence from registered activity.  wb_hold includes the
  // current coherent request, while coherent IO-fetch authorization itself
  // depends on this idle indication; using wb_hold here closes that request
  // loop.  Dirty resident lines remain idle until a registered writeback
  // operation actually starts.
  assign lsu_l1d.idle = !mshr_busy && !mshr_fill_valid && !store_mshr_pending
      && l1d_state == IDLE && !ptw_busy && !l1d_update
      && !fence_clear_busy && !lsu_l1d.rvalid && !lsu_l1d.rvalid_b
      && !lsu_l1d.wvalid && !exu_l1d.valid && !wb_busy && wb_state == WB_IDLE
      && !writeback_error;

  // An LR owns the A port only after older MSHR bus traffic has drained.
  // No MSHR allocation can occur while that atomic owner is active, so its
  // hit response need not re-evaluate the table's busy reduction.
  logic load_admit;
  // A resident walker needs two consecutive array cycles. A stream of A
  // requests must not reclaim the SRAM between its lookup and response.
  assign load_admit = lsu_l1d.rvalid && (!lsu_l1d.atomic_lock || !mshr_busy)
      && !(coherent_request && pte_resident);
  `RAPT_SVA_IMPLY(clock, reset, L1D_ATOMIC_ADMISSION_DRAINED, l1d_state == LD_A && l1d_atomic_lock,
                  !mshr_busy)
  // A resident byte write occupies just one SRAM bank. Admit a normal
  // load alongside it. LD_A still requires the registered bank-valid bit,
  // so a collision rereads the bank before the hit can return data.
  wire overlap_store = resident_update_q && !lsu_l1d.atomic_lock && !lsu_l1d.ordered
      && !exu_l1d.valid && !probe_valid_i && !coherent_request && !dma_hold_i;
  wire lookup_hold = ownership_hold || (dirty_update_pending && !overlap_store);
  logic load_speculate;
  assign load_speculate = (l1d_state == IDLE && lsu_l1d.rvalid
      && !cmu_bcast.flush_pipe && !fence_clear_busy && !lookup_hold && !local_store_ready);

`ifdef RAPT_LSU_HUM
  // Hit-under-miss B channel arm (full logic further below): in LD_D the
  // SRAM read port is idle, steer it to the B request's set this cycle and
  // tag-compare next cycle.  Declared here so the sram_raddr mux can see it.
  logic b_arm_ok;
  logic b_armed;
  logic [L1D_LEN-1:0] b_idx_in;
  // Shared with the tag-array probe port; declare before its instance.
  logic [L1dTagW-1:0] b_tag;
  logic [L1D_LEN-1:0] b_idx;
  logic [L1D_LINE_LEN-1:0] b_off;
  logic [L1D_N_WAYS-1:0] b_way_hit;
`else
  wire b_armed = 1'b0;
`endif

  // Speculative SRAM read: when IDLE with a pending load, drive the *incoming*
  // virtual index directly instead of waiting for l1d_addr to be registered.
  // Safe because L1D_LEN+L1D_LINE_LEN+L1dOffsetBits < 12 (page offset), so
  // virt_idx == phys_idx (VIPT constraint satisfied). PTW paths are also safe:
  // l1d_addr holds the virtual address during PTW, whose index equals the
  // final physical index.
  logic [L1D_LEN-1:0] sram_raddr;
  logic [L1D_LINE_LEN-1:0] sram_rword;
  logic [L1D_LEN-1:0] sram_expected_idx;
  logic sram_read_authorized_r;
  logic load_read_early;
  logic [L1D_N_WAYS-1:0] load_way_data_ready;
  assign load_read_early = l1d_state == IDLE && lsu_l1d.rvalid && !pte_probe;
`ifdef RAPT_LSU_HUM
  // In LD_D and LD_A the held A request has already captured its translation.
  // Only IDLE can admit a new A lookup or start its walk. lookup_valid remains
  // owned by A (it updates replacement state, not the combinational hit).
  wire b_lookup = lsu_l1d.rvalid_b && lsu_l1d.rcontext_b.mmu_en && !b_armed && !ptw_busy
      && (l1d_state == LD_D || l1d_state == LD_A || (l1d_state == IDLE && !lsu_l1d.rvalid));
  logic b_read_early;
  // Choose an address before store/victim arbitration. A blocked read is
  // harmless: the original arbitration still controls response ownership.
  assign b_read_early = !pte_probe && lsu_l1d.rvalid_b && (!lsu_l1d.rcontext_b.mmu_en || b_lookup)
      && (l1d_state == LD_D || (l1d_state == LD_A
          && cacheable_r && !load_perm_denied_q
          && |load_way_hit && !(|(load_way_hit & ~load_way_data_ready)))
          || (l1d_state == IDLE && !load_read_early && !b_armed));
  assign sram_raddr = WriteBack && wb_state != WB_IDLE ? wb_set
      : load_read_early
      ? lsu_l1d.raddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits]
      : b_read_early ? b_idx_in : addr_idx;
  assign sram_expected_idx = WriteBack && wb_state != WB_IDLE ? wb_set : (load_speculate && !pte_probe)
      ? lsu_l1d.raddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits]
      : b_arm_ok ? b_idx_in : addr_idx;
`else
  assign sram_raddr = WriteBack && wb_state != WB_IDLE ? wb_set : load_read_early
      ? lsu_l1d.raddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits]
      : addr_idx;
  assign sram_expected_idx = WriteBack && wb_state != WB_IDLE ? wb_set : (load_speculate && !pte_probe)
      ? lsu_l1d.raddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits]
      : addr_idx;
`endif
`ifdef RAPT_LSU_HUM
  assign sram_rword = WriteBack && wb_state != WB_IDLE ? addr_offset : load_read_early
      ? lsu_l1d.raddr[L1dOffsetBits+:L1D_LINE_LEN]
      : b_read_early ? lsu_l1d.raddr_b[L1dOffsetBits+:L1D_LINE_LEN] : addr_offset;
`else
  assign sram_rword = WriteBack && wb_state != WB_IDLE ? addr_offset : load_read_early
      ? lsu_l1d.raddr[L1dOffsetBits+:L1D_LINE_LEN] : addr_offset;
`endif
  // Only the capture phases need a whole victim line. Later WB phases read
  // the held load's chunk across all ways, preserving its same-set resume cycle.
  logic sram_read_line;
  assign sram_read_line = WriteBack && (wb_state == WB_READ || wb_state == WB_CAPTURE);
  // Late arbitration reaches only tracking flops, never the SRAM address.
  // Record that the actual address matched the originally authorized index.
  always_ff @(posedge clock) begin
    sram_read_authorized_r <= sram_raddr == sram_expected_idx;
  end

  // Data-array ownership includes SRAM geometry and read-valid tracking.
  // Gate SRAM writes with the exact same clear/probe conditions as u_tags so
  // a concurrent invalidation can never overwrite a live victim line's data
  // while leaving its old tag valid.
  wire [DataBanks-1:0] sram_bank_valid;
  wire data_write_blocked = wb_blocked || (|fence_clear_set && !wb_hold) || line_clearing;
  logic [L1D_LEN-1:0] sram_read_idx_r;
  logic [L1D_LINE_LEN-1:0] sram_read_word_r;
  rapt_l1d_data #(
      .Xlen(XLEN),
      .SetBits(L1D_LEN),
      .WordBits(L1D_LINE_LEN),
      .Ways(L1D_N_WAYS),
      .LineWords(L1D_LINE_SIZE)
  ) u_data (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .read_addr(sram_raddr),
      .read_word(sram_rword),
      .read_line(sram_read_line),
      .read_way(wb_way),
      .write_valid(l1d_update && l1d_valid_u),
      .write_blocked(data_write_blocked),
      .write_addr(l1d_data_idx),
      .write_word(l1d_data_off),
      .write_way(l1d_way),
      .write_data(l1d_data_u),
      .write_strobe(l1d_strobe_u),
      .write_line(line_update),
      .write_mask(line_update_mask),
      .write_line_data(line_update_data),
      .read_index(sram_read_idx_r),
      .read_word_index(sram_read_word_r),
      .read_bank_valid(sram_bank_valid),
      .read_data(data_bank_rdata),
      .read_line_valid(wb_line_valid),
      .read_line_data(wb_line_data)
  );

  assign mmu_en = (exu_l1d.mmu_en && exu_l1d.valid) || (lsu_l1d.rvalid && lsu_l1d.rcontext.mmu_en);
  assign ptw_request_context = store_tlb_miss ? exu_l1d.mem_context : lsu_l1d.rcontext;

  // Load and store translations share one array with independent lookup ports.
  logic [1:0] ptw_result_pbmt;
  logic [1:0] ptw_result_level;
  logic [1:0] dtlb_pbmt;
  logic [1:0] dstlb_pbmt;
  // Verdict bits describe a complete 4 KiB physical portion. A zero uniform
  // bit keeps unusual PMP/PMA boundaries on the registered checker path.
  localparam int VUniform = 0, VRead = 1, VWrite = 2, VMapped = 3, VWritable = 4,
      VCacheable = 5, VDevice = 6, VAtomic = 7, VWidth32 = 8, VRefill = 9;
  logic [9:0] fill_verdict, dtlb_verdict, dstlb_verdict, store_verdict;
  logic [XLEN-1:0] verdict_page;
  logic dtlb_superpage, load_superpage_q, cross_candidate;
  logic load_pf_valid, store_pf_valid_q;
  logic [XLEN-1:0] load_pf_addr, store_pf_addr_q;
  wire check_cross_page = L1dPrefetchEnable && CrossPage && load_pf_valid && cross_candidate
      && l1d_state == IDLE && !lsu_l1d.wvalid;
  logic verdict_uniform, verdict_pma_uniform, verdict_read_fault, verdict_write_fault;
  assign pmp_flush = pmp_update.addr_we || |pmp_update.cfg_we;
  // Between walks, reuse the physical verdict port for speculative reads.
  // Store training owns it while wvalid is high.
  localparam bit StorePrefetch = L1dPrefetchEnable && WriteBack && L2Inclusive;
  assign verdict_page = check_cross_page ? {load_pf_addr[XLEN-1:12], 12'b0}
      : (StorePrefetch && l1d_state == IDLE)
      ? {lsu_l1d.waddr[XLEN-1:12], 12'b0} : XLEN'({ptw_result_ptag, 12'b0});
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
    // Only a non-page-aligned PMA endpoint can split this aligned page.
    // Constant aligned endpoints disappear instead of building range adders.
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
    fill_verdict[VRefill] = L1dLineOffset <= 12 && GuardOffset <= 12 &&
        rapt_pkg::refill_ram_span(verdict_page, verdict_page | XLEN'(4095));
  end
  logic cached_load_check, cached_load_denied;
  logic [12:0] cached_first, cached_last;
  logic [3:0] cached_size, cached_orig_size;
  assign cached_size = lsu_l1d.rcheck_valid ? lsu_l1d.rcheck_size_m1
      : ((4'd1 << lsu_l1d.ralu[1:0]) - 4'd1);
  assign cached_orig_size = lsu_l1d.rcheck_valid ? lsu_l1d.rorig_size_m1 : cached_size;
  assign cached_first = {1'b0, lsu_l1d.raddr[11:0]}
      + (lsu_l1d.rcheck_valid ? 13'(lsu_l1d.rcheck_offset) : 13'd0);
  assign cached_last = cached_first + 13'(cached_size);
  assign cached_load_check = dtlb_verdict[VUniform] && !load_req_exec
      && cached_last < 13'd4096 && cached_size <= 7 && !pmp_flush;
  assign cached_load_denied = !dtlb_verdict[VRead] || !dtlb_verdict[VMapped]
      || (dtlb_verdict[VWidth32] && (cached_orig_size != 3 || cached_first[1:0] != 0))
      || (lsu_l1d.rmisaligned && (dtlb_verdict[VDevice] || dtlb_pbmt == 2'b10))
      || (lsu_l1d.atomic_lock && (!dtlb_verdict[VAtomic]
          || (lsu_l1d.ralu[1:0] == 2'b11 ? (XLEN != 64 || lsu_l1d.raddr[2:0] != 0)
              : lsu_l1d.raddr[1:0] != 0)));
  logic dtlb_fill;
  assign dtlb_fill = (l1d_state == PTWAIT) && ptw_done;

  logic raw_tlb_hit, raw_stlb_hit;
  logic raw_pf_load_tlb, raw_pf_store_tlb, raw_pf_load_ptw, raw_pf_store_ptw;
  logic pf_load_tlb, pf_store_tlb;
`ifdef RAPT_H_EXTENSION
  wire dtlb_g_read_ok = dtlb_g_perm[0] || (csr_bcast.mxr && dtlb_g_perm[1]);
  wire dtlb_g_ok = !load_guest || !csr_bcast.hgatp_en
      || (lsu_l1d.rexec ? dtlb_g_perm[1] : dtlb_g_read_ok);
  wire dstlb_g_ok = !store_guest || !csr_bcast.hgatp_en
      || (exu_l1d.cmo_mgmt
          ? (dstlb_g_perm[0] || dstlb_g_perm[2] || (csr_bcast.mxr && dstlb_g_perm[1]))
          : dstlb_g_perm[2]);
`else
  wire dtlb_g_ok = 1'b1;
  wire dstlb_g_ok = 1'b1;
`endif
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
  wire pf_tlb_lookup = L1dPrefetchEnable && BestOffset && CrossPage && pf_va_valid_q
      && !(exu_l1d.mmu_en && exu_l1d.valid)
      && !cmu_bcast.flush_pipe && !mshr_invalidate && !pmp_flush
      && !cmu_bcast.sfence_valid && !cmu_bcast.fence_time && !hgatp_dtlb_flush;
  assign tlb_hit = raw_tlb_hit && (pf_load_tlb || dtlb_g_ok);
  assign stlb_hit = !pf_tlb_lookup && raw_stlb_hit && (pf_store_tlb || dstlb_g_ok);

  if (`RAPT_DTLB_POLICY < 0 || `RAPT_DTLB_POLICY > 2
      || `RAPT_DSTLB_POLICY < 0 || `RAPT_DSTLB_POLICY > 2) begin : g_invalid_dtlb_policy
    initial $fatal(1, "RAPT_DTLB_POLICY and RAPT_DSTLB_POLICY must be 0, 1 or 2");
  end
`ifndef RAPT_LSU_HUM
  wire b_lookup = 1'b0;
`endif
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
      .clock(clock),
      .reset(reset),
      .flush((`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time)
          || pmp_flush || hgatp_dtlb_flush),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .lookup_vtag(lookup_vpn),
      .lookup_valid(l1d_state == IDLE && load_admit && lsu_l1d.rcontext.mmu_en
          && !(exu_l1d.mmu_en && exu_l1d.valid) && !mis_align_load
          && !cmu_bcast.flush_pipe && !fence_clear_busy && !lookup_hold && !local_store_ready
          && !(WriteBack && coherent_write)
          && (!lsu_l1d.atomic_lock || !exu_l1d.reservation_blocked)),
      .lookup_asid(lookup_asid),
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
      .lookup_b_vtag(pf_tlb_lookup ? pf_va_vpn_q : exu_l1d.vaddr[XLEN-1:12]),
      .lookup_b_valid(store_check_capture && !cmu_bcast.flush_pipe),
      .lookup_b_asid(pf_tlb_lookup ? pf_va_asid_q : exu_l1d.mem_context.asid),
`ifdef RAPT_H_EXTENSION
      .lookup_b_mode(pf_tlb_lookup ? 2'b00 : store_tlb_mode),
      .g_perm_b(dstlb_g_perm),
`endif
      .hit_b(raw_stlb_hit),
      .ptag_b(dstlb_ptag),
      .pte_flags_b(dstlb_pte),
      .pbmt_b(dstlb_pbmt),
      .verdict_b(dstlb_verdict),
      .fill_verdict(fill_verdict),
      .fill_valid(dtlb_fill),
      .fill_ptag(ptw_result_ptag),
      .fill_vtag(ptw_result_vtag),
      .fill_asid(ptw_context_q.asid),
`ifdef RAPT_H_EXTENSION
      .fill_mode(ptw_mode_q),
      .fill_g_perm(ptw_result_g_perm),
`endif
      .fill_pbmt(ptw_result_pbmt),
      .fill_level(ptw_result_level),
      .fill_pte(ptw_result_pte)
  );

  // Shared PTW: serves both load and store TLB misses
  // A captured response owns this descriptor even if a concurrent fill or
  // invalidation removes its TLB entry before the requester consumes ready.
  assign store_tlb_miss = exu_l1d.mmu_en && exu_l1d.valid && !store_check_valid
      && !stlb_hit && !mis_align_store;
  wire [XLEN-1:0] load_ptw_vaddr = {
    lsu_l1d.raddr[XLEN-1:3], lsu_l1d.rcheck_valid ? lsu_l1d.rcheck_offset : lsu_l1d.raddr[2:0]
  };
  assign ptw_vaddr = store_tlb_miss ? exu_l1d.vaddr : load_ptw_vaddr;
`ifdef RAPT_H_EXTENSION
  wire ptw_req_guest = store_tlb_miss ? store_guest : load_guest;
  wire ptw_req_exec = !store_tlb_miss && lsu_l1d.rexec;
  wire [1:0] ptw_req_mode = store_tlb_miss ? store_tlb_mode : load_tlb_mode;
  wire ptw_req_pbmte = ptw_req_guest ? csr_bcast.menvcfg_pbmte : ptw_request_context.pbmte;
`else
  wire ptw_req_pbmte = ptw_request_context.pbmte;
`endif

  logic ptw_read_error, ptw_bus_error, ptw_access_fault;
  logic ptw_permission_valid_q, ptw_permission_fault_q;
  logic ptw_pmp_abort;
  logic pf_load_ptw, pf_store_ptw;
  logic ptw_read_accepted;
  assign ptw_bus_error = l1d_bus.ptw_rvalid && l1d_bus.ptw_rerr;
  assign ptw_pmp_abort = (l1d_state == PTWAIT) && ptw_permission_valid_q && ptw_permission_fault_q;
  // Check before the XLEN-wide PA cast, including Sv32 PPN[21:20]. Page
  // permission faults retain priority over an unsupported physical target.
  assign ptw_read_error = ptw_bus_error || ptw_access_fault || (ptw_done && !rapt_pkg::tlb_ppn_fits(
      ptw_result_ptag
  ) && !(stlb_mmu ? pf_store_ptw : pf_load_ptw));
  assign load_tlb_miss = lsu_l1d.rvalid && !tlb_hit && !mis_align_load
                       && !(exu_l1d.mmu_en && exu_l1d.valid);
  wire cancel_walk = cmu_bcast.flush_pipe || cmu_bcast.fence_time
      || cmu_bcast.sfence_valid || pmp_flush || hgatp_dtlb_flush;
  wire idle_can_admit = !cmu_bcast.flush_pipe && !fence_clear_busy && !lookup_hold && !local_store_ready
      && !(WriteBack && coherent_write)
      && (!lsu_l1d.atomic_lock || !exu_l1d.reservation_blocked);
  // The L1D must take ownership on the same edge as the walker. Only
  // PTWAIT can consume the walk result or abort a PMP-denied PTE read.
  assign ptw_req = l1d_state == IDLE && idle_can_admit
      && !(WriteBack && (lsu_l1d.wvalid || lsu_bus_write_pending_q))
      // A walk reads memory: PTEs still in a store's refill buffer come first.
      && !store_mshr_pending && !coherent_request
      && (store_tlb_miss || (load_admit && lsu_l1d.rcontext.mmu_en && load_tlb_miss))
      && !cancel_walk && !ptw_busy;
  `RAPT_SVA_NEXT(clock, reset, L1D_PTW_REQUEST_HAS_OWNER, ptw_req, l1d_state == PTWAIT)

  // Keep the walker address on the coherence probe through the cancellation edge.
  // Only a live, permitted request may take the shared bus slot.
  assign ptw_kill = cancel_walk || ptw_bus_error || ptw_pmp_abort;
  assign ptw_arvalid = ptw_inspect && !ptw_kill;
  rapt_cached_ptw #(
      .XLEN(XLEN),
      .Enable(L2Tlb),
      .InspectDuringKill(1)
  ) u_dptw (
      .asid(ptw_request_context.asid),
      .l2_req_o(l2tlb_req_o),
      .l2_ready_i(l2tlb_ready_i),
      .l2_rsp_i(l2tlb_rsp_i),
      .clock(clock),
      .reset(reset),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .flush_pwc((`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time)
          || pmp_flush || hgatp_dtlb_flush),
      .req_valid(ptw_req),
      // Discard errored or PMP-denied PTE walks through the same cancellation path.
      // The requester below reports an access fault only for a live walk.
      .kill(ptw_kill),
      .vaddr(ptw_vaddr),
      .satp_ppn(csr_bcast.satp_ppn),
      .mmu_en(ptw_request_context.mmu_en),
      .pbmte(ptw_req_pbmte),
      .sbe(csr_bcast.sbe),
      // CBO management checks A but not D; make the Svade walker treat it as
      // a non-store while the requester applies the CMO R-or-W permission.
      .req_store(store_tlb_miss && !exu_l1d.cmo_mgmt),
`ifdef RAPT_H_EXTENSION
      .guest_en(ptw_req_guest),
      .vs_en(csr_bcast.vsatp_en),
      .vsatp_ppn(csr_bcast.vsatp_ppn),
      .g_en(csr_bcast.hgatp_en),
      .hgatp_ppn(csr_bcast.hgatp_ppn),
      .vs_priv_s(ptw_request_context.eff_priv == `RAPT_PRIV_S),
      .vs_sum(ptw_request_context.sum),
      .vs_mxr(ptw_request_context.mxr),
      .vs_pbmte(csr_bcast.henvcfg_pbmte),
      .g_mxr(csr_bcast.mxr),
      .req_exec(ptw_req_exec),
`endif
      .bus_arvalid(ptw_inspect),
      .bus_araddr(ptw_araddr),
      .bus_arready(ptw_read_accepted),
      .bus_rvalid(dptw_return || l1d_bus.ptw_rvalid),
      .bus_rdata(dptw_return ? dptw_word : l1d_bus.rdata),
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

  logic [7:0] rstrb_rv64;
`ifdef RAPT_RV64
  assign rstrb_rv64 = ({8{l1d_ralu == `RAPT_ALU_LWU_}} & 8'hf)
                     | ({8{l1d_ralu == `RAPT_ALU_LD__}} & 8'hff);
`else
  assign rstrb_rv64 = '0;
`endif
  assign rstrb = (
      ({8{l1d_ralu == `RAPT_ALU_LB__}} & 8'h1)
    | ({8{l1d_ralu == `RAPT_ALU_LBU_}} & 8'h1)
    | ({8{l1d_ralu == `RAPT_ALU_LH__}} & 8'h3)
    | ({8{l1d_ralu == `RAPT_ALU_LHU_}} & 8'h3)
    | ({8{l1d_ralu == `RAPT_ALU_LW__}} & 8'hf)
    | rstrb_rv64
    );

  // The walkers borrow the demand tag and SRAM ports between demand accesses.
  // The coherence address is registered on I; the D walker holds its address
  // through permission capture. Reuse per-word validity and bank forwarding.
  wire iptw_window = coherent_request && !ptw_inspect && l1d_state == IDLE;
  assign pte_probe = !target_cbo && (iptw_window || (ptw_inspect && l1d_state == PTWAIT));
  wire [PADDR_BITS-1:L1dOffsetBits] array_word = !pte_probe ? l1d_addr[PADDR_BITS-1:L1dOffsetBits]
      : ptw_inspect ? ptw_araddr[PADDR_BITS-1:L1dOffsetBits]
      : coherent_addr[PADDR_BITS-1:L1dOffsetBits];
  assign addr_tag = array_word[PADDR_BITS-1:L1D_LEN+L1D_LINE_LEN+L1dOffsetBits];
  assign addr_idx = array_word[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  assign addr_offset = array_word[L1D_LINE_LEN+L1dOffsetBits-1:L1dOffsetBits];

  // The B response follows a completed A hit, an idle cycle, or a miss
  // wait. It never overlaps LD_A. Load victims use load_victim_* from the
  // load port, and probe/target dirty writebacks capture line_clear_set into
  // wb_set before WB_CAPTURE reads wb_tag/wb_dirty. Only store/refill probes
  // inspect in WB_IDLE, both already addressed by tag_store_idx/store_fill_way,
  // severing the clear_line_idx -> probe_dirty_way / mshr_fill_valid -> inspect
  // double-tag-RAM cascade.
`ifdef RAPT_LSU_HUM
  `RAPT_SVA_IMPLY(clock, reset, L1D_SHARED_TAG_PHASES, b_armed, l1d_state != LD_A)
`endif
  assign tag_inspect_source = 2'd1;
  assign tag_inspect_set = wb_state != WB_IDLE ? wb_set : tag_store_idx;

  if (!L1dPrefetchEnable || `RAPT_PMP_GRANULARITY_LOG2 >= 12) begin : g_pf_pmp_page
    assign pf_page_pmp_uniform = 1'b1;
  end else begin : g_pf_pmp_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(12)
    ) u_pf_pmp_page (
        .addr(l1d_addr),
        .state(pmp_state),
        .uniform_o(pf_page_pmp_uniform)
    );
  end

  wire pf_train_valid = L1dPrefetchEnable && (l1d_state == LD_A) && !load_perm_denied_q
      && !cmu_bcast.flush_pipe && !vector_probe && !l1d_atomic_lock && !l1d_orig_misaligned
      && refill_safe && pf_page_pmp_uniform && !l1d_exec
      && (tag_hit || mshr_complete || mshr_release);

  // The accepted load supplies translation and privilege. Nested mappings,
  // execute-only accesses and NAPOT leaves stay within their 4 KiB page;
  // bare-mode loads use the shared physical checker like superpages.
  always_ff @(posedge clock) begin
    if (reset || mshr_invalidate) load_superpage_q <= 1'b0;
    else if (l1d_state == IDLE) begin
      load_superpage_q <= (lsu_l1d.rcontext.mmu_en
          ? (dtlb_superpage && tlb_hit && dtlb_pte.readable)
          : 1'b1) && !load_req_exec && !load_guest;
    end else if (dtlb_fill) begin
      load_superpage_q <= ptw_result_level inside {2'd1, 2'd2} && ptw_result_pte.readable
          && ptw_native_read;
    end
  end
  // Normal 4 KiB cross-page BOP candidates translate their adjacent virtual
  // page through u_dtlb's idle read-only second port and drop cleanly on any
  // TLB miss, permission denial, non-cacheable PBMT, or PMP/PMA mismatch.
  // dstlb_pte packs {D,A,G,U,X,W,R} into bits [6:0].
  wire pf_tlb_priv_ok = pf_va_priv_s_q
      ? (!dstlb_pte[3] || pf_va_sum_q) : dstlb_pte[3];
  wire pf_tlb_read_ok = dstlb_pte[5]
      && (dstlb_pte[0] || (pf_va_mxr_q && dstlb_pte[2]));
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
  wire pf_4k_priv_valid = load_context_q.eff_priv == `RAPT_PRIV_S
      || load_context_q.eff_priv == `RAPT_PRIV_U;
  wire pf_4k_no_wrap = !(pf_4k_up ? (&rec_addr[XLEN-1:12]) : (rec_addr[XLEN-1:12] == '0));
  wire pf_4k_capture = L1dPrefetchEnable && BestOffset && CrossPage && pf_4k_offer
      && load_context_q.mmu_en && !load_superpage_q && !load_guest_q && !l1d_exec
      && pf_4k_priv_valid && pf_4k_no_wrap;
  wire pf_4k_flush = reset || mshr_invalidate || pmp_flush || cmu_bcast.sfence_valid
      || cmu_bcast.fence_time || cmu_bcast.mem_context_invalidate || hgatp_dtlb_flush;
  wire use_4k_pf = !load_pf_valid && pf_4k_phys_valid_q && !pf_4k_flush;
  always_ff @(posedge clock) begin
    if (pf_4k_flush || cmu_bcast.flush_pipe) begin
      pf_va_valid_q <= 1'b0;
    end else if (pf_4k_capture) begin
      pf_va_valid_q <= 1'b1;
      pf_va_vpn_q <= pf_4k_up
          ? (rec_addr[XLEN-1:12] + (XLEN - 12)'(1))
          : (rec_addr[XLEN-1:12] - (XLEN - 12)'(1));
      pf_va_line_q <= pf_4k_line;
      pf_va_asid_q <= load_context_q.asid;
      pf_va_priv_s_q <= load_context_q.eff_priv == `RAPT_PRIV_S;
      pf_va_sum_q <= load_context_q.sum;
      pf_va_mxr_q <= load_context_q.mxr;
      pf_va_version_q <= load_context_q.version;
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
  logic [7:0] load_pf_version, store_pf_version_q, pf_epoch;
  // The SQ supplies a physical address without a store PC. On the first
  // offer of a cold word, request the next line within its checked RAM page.
  // Demand traffic and the existing load predictor keep their priority.
  logic bus_store_offer;
  wire store_pf_train = StorePrefetch && l1d_state == IDLE
      && (bus_store_offer || (store_mshr_fire && store_to_mshr && !store_mshr_match))
      && !lsu_bus_write_pending_q && !hit_w && cacheable_w && !lsu_l1d.wzero
      && !write_precise && fill_verdict[VUniform] && fill_verdict[VRefill]
      && (fill_verdict[VRead] || (csr_bcast.priv == `RAPT_PRIV_M && (&pmp_state.pmp_mode_off)))
      && (int'(lsu_l1d.waddr[11:0]) >> L1dLineOffset) != (4096 >> L1dLineOffset) - 1;
  always_ff @(posedge clock) begin
    if (reset) pf_epoch <= '0;
    else if (cmu_bcast.mem_context_invalidate) pf_epoch <= pf_epoch + 1'b1;
    if (reset || mshr_invalidate || pmp_flush || cmu_bcast.mem_context_invalidate)
      store_pf_valid_q <= 1'b0;
    else if (store_pf_train) begin
      store_pf_valid_q <= 1'b1;
      store_pf_addr_q <= (lsu_l1d.waddr & ~XLEN'((1 << L1dLineOffset) - 1))
          + XLEN'(1 << L1dLineOffset);
      store_pf_version_q <= pf_epoch;
    end else if (!load_pf_valid && !use_4k_pf && (pf_accept || pf_drop)) store_pf_valid_q <= 1'b0;
  end
  assign pf_valid = load_pf_valid || use_4k_pf
      || (store_pf_valid_q && !pmp_flush && !cmu_bcast.mem_context_invalidate);
  assign pf_addr = load_pf_valid ? load_pf_addr
      : use_4k_pf ? pf_4k_phys_addr_q : store_pf_addr_q;
  assign pf_version = load_pf_valid ? load_pf_version
      : use_4k_pf ? pf_4k_phys_version_q : store_pf_version_q;

  if (L1dPrefetchEnable && BestOffset) begin : g_bop
    rapt_l1d_bop #(
        .XLEN(XLEN),
        .LineOffset(L1dLineOffset),
        .GuardOffset(GuardOffset)
    ) u_bop (
        .clock(clock),
        .reset(reset),
        .flush(mshr_invalidate),
        .train_valid(pf_train_valid),
        .train_line(l1d_addr[XLEN-1:L1dLineOffset]),
        .train_va_line(rec_addr[L1dLineOffset+:12]),
        .train_version(load_context_q.version),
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
      if (l1d_state == IDLE && lsu_l1d.rvalid) load_pc_hash_q <= lsu_l1d.rpc_hash;
    end
    rapt_l1d_stride_pf #(
        .XLEN(XLEN),
        .LineOffset(L1dLineOffset),
        .Entries(16),
        .Enable(L1dPrefetchEnable)
    ) u_stride_pf (
        .clock(clock),
        .reset(reset),
        .flush(mshr_invalidate),
        .train_valid(pf_train_valid),
        .train_pc_hash(load_pc_hash_q),
        .train_paddr(l1d_addr),
        .train_version(load_context_q.version),
        .pf_valid(load_pf_valid),
        .pf_addr(load_pf_addr),
        .pf_version(load_pf_version),
        .pf_accept(load_pf_valid && pf_accept),
        .pf_drop(load_pf_valid && pf_drop)
    );
  end

  // A registered SQ response has already consumed its store lookup. The
  // refill and prefetch probes may use that otherwise idle cycle.
  wire store_probe_free = !lsu_l1d.wvalid || (StorePrefetch && store_rsp_valid_q);
  wire idle_pf_probe = L1dPrefetchEnable && !pte_probe && pf_valid && l1d_state == IDLE && store_probe_free;
`ifdef RAPT_LSU_HUM
  assign pf_probe_addr_en = idle_pf_probe && !b_armed;
  assign b_way_hit = tag_probe_way_hit;
`else
  assign pf_probe_addr_en = idle_pf_probe;
`endif
  assign pf_probe_en = pf_probe_addr_en && !cmu_bcast.flush_pipe && !mshr_invalidate
      && !fence_clear_busy && !external_write_valid_i && !l1d_update && !mshr_fill_valid
      && !wb_busy && !(lsu_l1d.rvalid && lsu_l1d.atomic_lock);
  assign pf_tag_hit = |tag_probe_line_hit;
  // A superpage (or bare mode) establishes contiguity only. The destination
  // page must independently pass the shared physical checker.
  wire cross_read_ok = fill_verdict[VRead]
      || (!csr_bcast.dmmu_en && csr_bcast.priv == `RAPT_PRIV_M && (&pmp_state.pmp_mode_off));
  wire cross_allowed = check_cross_page && fill_verdict[VUniform] && cross_read_ok
      && fill_verdict[VCacheable] && !fill_verdict[VDevice] && fill_verdict[VRefill];
  wire pf_authorized = !(load_pf_valid && cross_candidate) || cross_allowed;
  assign pf_drop = pf_probe_en && (pf_tag_hit || !pf_authorized);
  assign mshr_pf_valid = pf_probe_en && !pf_tag_hit && pf_authorized;
  assign pf_accept = mshr_pf_valid && mshr_pf_accept;
  `RAPT_SVA_IMPLY(clock, reset, L1D_PF_CROSS_AUTHORIZED,
                  pf_accept && load_pf_valid && cross_candidate,
                  check_cross_page && cross_allowed && !mshr_invalidate)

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
      .update_dirty(update_dirty),
      .inspect_set(tag_inspect_set),
      .inspect_read(wb_state != WB_IDLE),
      .inspect_source(tag_inspect_source),
      .inspect_way(wb_state == WB_IDLE ? store_fill_way : wb_way),
      .clean_valid(WriteBack && wb_state == WB_CLEAN),
      .clean_mask('1),
      .inspect_tag(wb_tag),
      .inspect_valid(wb_valid_words),
      .inspect_dirty(wb_dirty),
      .inspect_dirty_any(wb_dirty_any),
      .dirty_any(dirty_any),
      .first_dirty_set(first_dirty_set),
      .first_dirty_way(first_dirty_way),
      .update_blocked(wb_blocked),
      .clock(clock),
      .reset(reset),
      .fence_time(cmu_bcast.fence_time),
      .clear_set(fence_clear_set),
      .clear_enable(!wb_hold),
      .clear_line_valid(line_clearing),
      .clear_line_idx(line_clear_set),
      .clear_line_tag(line_clear_tag),
      .clear_line_dirty_way(probe_dirty_way),
      .addr_idx(addr_idx),
      .addr_offset(addr_offset),
      .addr_tag(addr_tag),
      .waddr_idx(tag_store_idx),
      .waddr_offset(waddr_offset),
      .waddr_tag(tag_store_tag),
`ifdef RAPT_LSU_HUM
      .probe_read(b_armed || pf_probe_addr_en),
      .probe_idx(b_armed ? b_idx : pf_addr[L1dLineOffset+:L1D_LEN]),
      .probe_offset(b_armed ? b_off : '0),
      .probe_tag(b_armed ? b_tag : pf_addr[L1dLineOffset+L1D_LEN+:L1dTagW]),
      .probe_way_hit(tag_probe_way_hit),
      .probe_line_hit(tag_probe_line_hit),
`else
      .probe_read(pf_probe_addr_en),
      .probe_idx(pf_addr[L1dLineOffset+:L1D_LEN]),
      .probe_offset('0),
      .probe_tag(pf_addr[L1dLineOffset+L1D_LEN+:L1dTagW]),
      .probe_way_hit(tag_probe_way_hit),
      .probe_line_hit(tag_probe_line_hit),
`endif
      .load_hit(tag_hit),
      .load_replace(d_replace_bit[addr_idx]),
      .store_replace(d_replace_bit[tag_store_idx]),
      .load_way_hit(load_way_hit),
      .hit_w(hit_w),
      .store_hit_way(store_hit_way),
      .store_fill_way(store_fill_way),
      .ld_fill_way(ld_fill_way),
      .load_victim_tag(load_victim_tag),
      .load_victim_valid(load_victim_valid),
      .load_victim_dirty(load_victim_dirty),
      .l1d_update(l1d_update),
      .l1d_valid_u(l1d_valid_u),
      .line_update(line_update),
      .line_mask(line_update_mask),
      .line_dirty_mask(line_update_dirty),
      .l1d_inv_all_ways(l1d_inv_all_ways),
      .l1d_tag_u(l1d_tag_u),
      .l1d_idx(l1d_idx),
      .l1d_off(l1d_off),
      .l1d_way(l1d_way)
  );

  // Refill and stores are mutually exclusive at this boundary, so they share
  // the write-side tag/replacement probe. The load-hit probe remains on the
  // accepted load address; refill/flush arbitration cannot enter that
  // same-cycle fast-load path, and no third full-set tag mux is needed.
  assign mshr_fill_ready = mshr_fill_valid && !mshr_invalidate
      && !mshr_invalidate_line && !external_write_valid_i && tag_probe_fill && !l1d_update
      && !wb_hold && !(WriteBack && (wb_fill_match || wb_fill_victim))
      && !probe_valid_i && !line_clearing
      && (l1d_state == IDLE || l1d_state == LD_CHECK || store_fill_window);
  assign mshr_fill_idx = mshr_fill_addr[L1dLineOffset+:L1D_LEN];
  assign mshr_fill_tag = mshr_fill_addr[PADDR_BITS-1:L1D_LEN+L1D_LINE_LEN+L1dOffsetBits];
  // A merging store can wait for a free entry that only an install provides.
  // An outstanding bus write keeps its own lookup through its response.
  assign tag_probe_fill = (`RAPT_L1D_MSHRS > 0) && (store_probe_free
      || (MergeStores && mshr_fill_owned && !lsu_bus_write_pending_q && wb_capture_ready));
  assign tag_store_idx = tag_probe_fill ? mshr_fill_idx : waddr_idx;
  assign tag_store_tag = tag_probe_fill ? mshr_fill_tag : waddr_tag;

  // A tag miss needs no SRAM data. On a hit, only the matching way and word's
  // bank must have read this set; unrelated banks can read during a write.
  for (genvar way = 0; way < L1D_N_WAYS; way++) begin : g_load_bank_ready
    wire bank_ready = sram_bank_valid[(way / DataChunks) * DataChunks
        + ((way + int'(addr_offset) / (64 / XLEN)) % DataChunks)];
    assign load_way_data_ready[way] = bank_ready && sram_read_idx_r == addr_idx
        && int'(sram_read_word_r) / (64 / XLEN) == int'(addr_offset) / (64 / XLEN)
        && sram_read_authorized_r;
  end
  logic l1d_sram_busy;
  assign l1d_sram_busy = l1d_update || |(load_way_hit & ~load_way_data_ready);
  assign tag_hit = (l1d_state == LD_A) && !load_perm_denied_q
    && cacheable_r
    && !l1d_sram_busy
    && |load_way_hit;
  // data_hit: SRAM data ready in LD_A. IDLE (or PTW-wait) speculated the
  // array read while permission was captured into load_perm_denied_q.
  // In LD_A with a tag hit, store/refill victim requests are inactive:
  // stores probe in IDLE, refills in IDLE/LD_CHECK, and load victims miss tags.
  // Specialize this hold for hits so those tag/replacement cones do not enter
  // the same-cycle load response. Other users retain the complete wb_hold.
  logic load_hit_wb_hold;
  assign load_hit_wb_hold = WriteBack
      && ((dirty_any && (wb_probe_dirty_hold || wb_global_pending))
          || wb_queue_hold
          || target_dirty_request
      || wb_state != WB_IDLE || writeback_error
          || (update_dirty && l1d_update));
  assign data_hit = (l1d_state == LD_A) && tag_hit && !load_hit_wb_hold;
  // Rotate the small hit vector into physical bank order. Data stays in
  // place: one AND/OR selection across the chunks, independent of way count.
  logic [XLEN-1:0] bank_data_masked[DataBanks];
  for (genvar bank = 0; bank < DataBanks; bank++) begin : g_load_bank_select
    logic selected;
    always_comb begin
      selected = 1'b0;
      for (
          int way = (bank / DataChunks) * DataChunks;
          way < L1D_N_WAYS && way < (bank / DataChunks + 1) * DataChunks;
          way++
      ) begin
        selected |= load_way_hit[way]
            && (way + int'(addr_offset) / (64 / XLEN)) % DataChunks == bank % DataChunks;
      end
    end
    assign bank_data_masked[bank] = selected
        ? XLEN'(data_bank_rdata[bank] >> ((int'(addr_offset) % (64 / XLEN)) * XLEN)) : '0;
  end
  always_comb begin
    l1d_data = '0;
    for (int bank = 0; bank < DataBanks; bank++) l1d_data |= bank_data_masked[bank];
  end

  // ==========================================================================
  //  Hit-under-miss B channel (Phase A2, RAPT_LSU_HUM)
  //
  //  When A returns a cache hit, its SRAM data was read on the preceding
  //  cycle, so use that response cycle to pre-read a best-effort B request.
  //  The same channel remains available while A waits on a miss refill
  //  (LD_D). If A drains before B can be armed, B may use an otherwise idle
  //  cycle so its pending IOQ owner cannot strand.
  //
  //  Data hazards: a fill, merge write, or writeback scan can own the SRAM
  //  read port. Only arm B when the port is free, and confirm that the
  //  registered SRAM read index still matches B before returning data.
  // ==========================================================================
`ifdef RAPT_LSU_HUM
  logic [XLEN-1:0] b_addr_r;
  logic b_sram_ready;
  assign b_idx_in
      = lsu_l1d.raddr_b[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  wire b_priv_ok = lsu_l1d.rcontext_b.eff_priv == `RAPT_PRIV_U ? dtlb_pte.user_page
      : (lsu_l1d.rcontext_b.eff_priv == `RAPT_PRIV_S && (!dtlb_pte.user_page
          || lsu_l1d.rcontext_b.sum));
  wire b_page_ok = L1dLineOffset + L1D_LEN <= 12 && raw_tlb_hit && dtlb_pte.accessed
      && (dtlb_pte.readable || (lsu_l1d.rcontext_b.mxr && dtlb_pte.execute))
      && b_priv_ok && dtlb_pbmt == 0 && dtlb_verdict[VUniform] && dtlb_verdict[VRead]
      && dtlb_verdict[VMapped] && dtlb_verdict[VCacheable] && !dtlb_verdict[VDevice]
      && !dtlb_verdict[VWidth32] && dtlb_verdict[VRefill];
  wire b_epoch_change = cmu_bcast.mem_context_invalidate || cmu_bcast.sfence_valid
      || cmu_bcast.fence_time || pmp_flush || hgatp_dtlb_flush;
  wire b_vm_busy = b_epoch_change || csr_bcast.eff_data_guest || (L2Inclusive && wb_busy)
      || wb_state != WB_IDLE
      || lsu_l1d.wvalid || store_mshr_pending || lsu_bus_write_pending_q || store_inv_pending_q
      || l1d_bus.posted_busy || external_write_valid_i || external_write_pending_i
      || coherent_write || mshr_fill_owned || writeback_error;
  wire b_arm_vm_hazard = b_vm_busy || line_clearing;
  // A possible clear retries a translated HUM read on A. Its response must
  // not wait for the tag and dirty-victim lookup to decide which line clears.
  wire b_resp_vm_hazard = b_vm_busy || release_clearing || probe_valid_i
      || local_cbo_line_clear || target_request;
  wire b_bare_arm = !lsu_l1d.rcontext_b.mmu_en && rapt_pkg::addr_cacheable(lsu_l1d.raddr_b)
      && (l1d_state == LD_D || (l1d_state == LD_A && data_hit)
          || (l1d_state == IDLE && !lsu_l1d.rvalid));
  wire b_vm_arm = b_lookup && (l1d_state != LD_A || data_hit);
  assign b_arm_ok = !pte_probe && lsu_l1d.rvalid_b && !b_armed && (b_bare_arm || b_vm_arm)
      && !l1d_update && !fence_clear_busy && !wb_hold && !cmu_bcast.flush_pipe;

  logic b_translation_ok_q;
  wire [PADDR_BITS-1:0] b_bare_pa = PADDR_BITS'(rapt_pkg::canonical_paddr(lsu_l1d.raddr_b));
  wire [PADDR_BITS-1:0] b_translated_pa = PADDR_BITS'({dtlb_ptag, lsu_l1d.raddr_b[11:0]});
  wire [PADDR_BITS-1:0] b_lookup_pa = b_lookup ? b_translated_pa : b_bare_pa;
  always_ff @(posedge clock) begin
    b_armed <= !reset && b_arm_ok;
    if (b_arm_ok) begin
      b_addr_r <= lsu_l1d.raddr_b;
      b_tag <= b_lookup_pa[PADDR_BITS-1:L1dLineOffset+L1D_LEN];
      b_translation_ok_q <= !b_lookup || (b_page_ok && !b_arm_vm_hazard);
    end
  end

  assign b_paddr = XLEN'({b_tag, b_idx, b_off, b_addr_r[L1dOffsetBits-1:0]});
  assign b_idx = b_addr_r[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  assign b_off = b_addr_r[L1D_LINE_LEN+L1dOffsetBits-1:L1dOffsetBits];
  logic [L1D_N_WAYS-1:0] b_way_data_ready;
  for (genvar way = 0; way < L1D_N_WAYS; way++) begin : g_b_bank_ready
    wire bank_ready = sram_bank_valid[(way / DataChunks) * DataChunks
        + ((way + int'(b_off) / (64 / XLEN)) % DataChunks)];
    assign b_way_data_ready[way] = bank_ready && sram_read_idx_r == b_idx
        && int'(sram_read_word_r) / (64 / XLEN) == int'(b_off) / (64 / XLEN)
        && sram_read_authorized_r;
  end
  // The arm edge already checked writeback arbitration. A new victim
  // request cannot change the data read on that edge: array writes and
  // invalidation are checked below, and bank ownership is registered.
  // Do not let this cycle's refill/tag/victim lookup cancel that response.
  assign b_sram_ready = |(b_way_hit & b_way_data_ready);

  logic [XLEN-1:0] b_bank_data_masked[DataBanks];
  logic [XLEN-1:0] b_data;
  for (genvar bank = 0; bank < DataBanks; bank++) begin : g_b_bank_select
    logic selected;
    always_comb begin
      selected = 1'b0;
      for (
          int way = (bank / DataChunks) * DataChunks;
          way < L1D_N_WAYS && way < (bank / DataChunks + 1) * DataChunks;
          way++
      ) begin
        selected |= b_way_hit[way] && b_way_data_ready[way]
            && (way + int'(b_off) / (64 / XLEN)) % DataChunks == bank % DataChunks;
      end
    end
    assign b_bank_data_masked[bank] = selected
        ? XLEN'(data_bank_rdata[bank] >> ((int'(b_off) % (64 / XLEN)) * XLEN)) : '0;
  end
  always_comb begin
    b_data = '0;
    for (int bank = 0; bank < DataBanks; bank++) b_data |= b_bank_data_masked[bank];
  end

  // Complete only while the held request is unchanged and no write raced us.
  wire b_response = b_armed && lsu_l1d.rvalid_b && lsu_l1d.raddr_b == b_addr_r
      && !cmu_bcast.flush_pipe;
  wire b_mshr_conflict = store_mshr_line_busy || mshr_fill_owned;
  wire b_legacy_conflict = l1d_state == LD_D
      && l1d_addr[XLEN-1:L1dLineOffset] == b_paddr[XLEN-1:L1dLineOffset];
  wire b_wb_conflict = WriteBack && wb_busy && (lsu_l1d.wvalid || wb_store_hold);
  wire b_hit_ok = !b_wb_conflict && b_translation_ok_q && b_sram_ready
      && !l1d_update && !fence_clear_busy
      && (!lsu_l1d.rcontext_b.mmu_en || (!b_resp_vm_hazard && !b_mshr_conflict && !b_legacy_conflict
          && rapt_pkg::addr_cacheable(b_paddr)));
  assign lsu_l1d.rready_b = b_response && b_hit_ok;
  assign lsu_l1d.rretry_b = b_response && !b_hit_ok;
  assign lsu_l1d.rdata_b = b_data;
`else
  assign lsu_l1d.rready_b = 1'b0;
  assign lsu_l1d.rretry_b = 1'b0;
  assign lsu_l1d.rdata_b  = '0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic _unused_hum_b;
  assign _unused_hum_b = lsu_l1d.rvalid_b ^ (^lsu_l1d.raddr_b) ^ (^lsu_l1d.ralu_b);
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  assign waddr_tag = lsu_l1d.waddr[PADDR_BITS-1:L1D_LEN+L1D_LINE_LEN+L1dOffsetBits];
  assign waddr_idx = lsu_l1d.waddr[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  assign waddr_offset = lsu_l1d.waddr[L1D_LINE_LEN+L1dOffsetBits-1:L1dOffsetBits];

  assign cacheable_r = rapt_pkg::addr_cacheable(l1d_addr) && l1d_pbmt == 2'b00;
  assign cacheable_w = rapt_pkg::addr_cacheable(lsu_l1d.waddr) && lsu_l1d.wpbmt == 2'b00;

  // Access policy is combinational; this controller owns fault timing.
  logic pmp_load_fault, load_unmapped_fault;
  logic load_region_unmapped_fault;
  // Only bare requests bypass the registered physical address. In particular,
  // neither TLB hit/PA nor PTW completion can select an input of the PMP cone.
  logic idle_load_perm;
  assign idle_load_perm = (l1d_state == IDLE) && !lsu_l1d.rcontext.mmu_en;
  // PTE policy in IDLE uses the incoming context even for translated loads.
  assign perm_load_context = (l1d_state == IDLE) ? lsu_l1d.rcontext : load_context_q;
  assign perm_base_addr = idle_load_perm ? rapt_pkg::canonical_paddr(lsu_l1d.raddr) : l1d_addr;
  logic perm_check_valid;
  logic [2:0] perm_check_offset;
  logic [3:0] perm_check_size_m1;
  logic [3:0] perm_orig_size_m1;
  logic [1:0] perm_ralu_size;
  logic perm_atomic;
  assign perm_check_valid = idle_load_perm ? lsu_l1d.rcheck_valid : l1d_check_valid;
  assign perm_check_offset = idle_load_perm ? lsu_l1d.rcheck_offset : l1d_check_offset;
  assign perm_check_size_m1 = idle_load_perm ? lsu_l1d.rcheck_size_m1 : l1d_check_size_m1;
  assign perm_orig_size_m1 = idle_load_perm ? lsu_l1d.rorig_size_m1 : l1d_orig_size_m1;
  assign perm_ralu_size = idle_load_perm ? lsu_l1d.ralu[1:0] : l1d_ralu[1:0];
  assign perm_atomic = idle_load_perm ? lsu_l1d.atomic_lock : l1d_atomic_lock;
  logic [XLEN-1:0] perm_load_addr;
  logic [3:0] perm_load_size_m1;
  assign perm_load_addr = perm_base_addr + (perm_check_valid ? XLEN'(perm_check_offset) : XLEN'(0));
  assign perm_load_size_m1 = perm_check_valid ? perm_check_size_m1
      : ((4'd1 << perm_ralu_size) - 4'd1);
  logic [1:0] perm_pbmt;
  assign perm_pbmt = idle_load_perm ? 2'b00 : l1d_pbmt;
  logic capture_io_size_fault;
  assign capture_io_size_fault = (idle_load_perm ? lsu_l1d.rmisaligned
      : l1d_orig_misaligned) && (perm_pbmt == 2'b10
      || rapt_pkg::addr_device(
      perm_base_addr
  ));
  logic capture_load_denied;
  logic capture_refill_safe;
`ifdef RAPT_H_EXTENSION
  wire perm_exec = idle_load_perm ? lsu_l1d.rexec : l1d_exec;
  wire access_load_exec = (l1d_state == IDLE) ? lsu_l1d.rexec : l1d_exec;
`else
  wire perm_exec = 1'b0;
`endif
  // LR never forwards from SQ. Check its translated physical address before
  // either a cache-hit response or an external read can establish reservation.
  assign load_unmapped_fault = load_region_unmapped_fault
      || (perm_exec && rapt_pkg::addr_device(perm_base_addr))
      || !rapt_pkg::addr_device_width_capable(
          perm_load_addr, perm_check_valid ? perm_orig_size_m1 : perm_load_size_m1
      ) || (perm_atomic && !rapt_pkg::addr_atomic_capable(
          perm_base_addr, perm_ralu_size == 2'b11 ? 4'd7 : 4'd3
      ));
  assign capture_load_denied = pmp_load_fault || load_unmapped_fault || capture_io_size_fault;
  assign capture_refill_safe = rapt_pkg::addr_cacheable(
      perm_base_addr
  ) && perm_pbmt == 2'b00 && refill_pmp_uniform && L1dLineOffset <= 12 && rapt_pkg::refill_ram_span(
      {perm_base_addr[XLEN-1:L1dLineOffset], {L1dLineOffset{1'b0}}},
      {perm_base_addr[XLEN-1:L1dLineOffset], {L1dLineOffset{1'b0}}}
              | XLEN'((1 << L1dLineOffset) - 1)
  );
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
      .store_context(exu_l1d.mem_context),
      .ptw_context(ptw_context_q),
      .pmp_state(pmp_state),
      .load_addr(perm_load_addr),
      .store_addr(exu_l1d.paddr),
      .ptw_addr(ptw_araddr),
      .ptw_check_active(ptw_arvalid),
      .load_size_m1(perm_load_size_m1),
      .store_walu(8'(exu_l1d.walu)),
      .cmo_mgmt(exu_l1d.cmo_mgmt),
`ifdef RAPT_H_EXTENSION
      .load_exec(access_load_exec),
      .ptw_exec(ptw_exec_q),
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

  // The shared read checker selects the walker's registered PTE address
  // while ptw_arvalid is held. Capture that owned permission result before
  // bus admission so the live load-address comparator cannot feed AR and
  // return through bus idle into cache control. Ordinary load checks keep
  // their existing capture path; only a new implicit PTE read waits here.
  assign pte_resident = pte_probe && |load_way_hit && !b_armed;
  assign pte_ready = pte_resident && |(load_way_hit & load_way_data_ready)
      && !l1d_update && !fence_clear_busy && !external_write_pending_i
      && !external_write_valid_i && !l1d_bus.posted_busy && !store_mshr_pending
      && !lsu_bus_write_pending_q && wb_state == WB_IDLE && !wb_target_hold && !writeback_error;
  `RAPT_SVA_IMPLY(clock, reset, L1D_PTE_SINGLE_OWNER, dptw_accept,
                  !legacy_arvalid && !l1d_bus.iptw_hit && !ptw_kill)
  assign l1d_bus.iptw_hit = iptw_window && pte_ready;
  assign l1d_bus.iptw_data = l1d_data;
  assign dptw_accept = ptw_arvalid && ptw_permission_valid_q && !ptw_permission_fault_q
      && pte_ready && !wb_hold;
  always_ff @(posedge clock) begin
    dptw_return <= !reset && dptw_accept;
    if (dptw_accept) dptw_word <= l1d_data;
  end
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
      // The walker leaves its request state on this same acceptance edge.
      // Each subsequent level needs a fresh result for its own PTE address.
      ptw_permission_valid_q <= 1'b0;
    end
  end

  // Misaligned accesses are split by the LSU's MA-split FSM into aligned
  // beats (including an optional third RV32D beat) before they reach this
  // L1D, so we never see a true misaligned cache request.
  // The LSU issues each load beat with its own virtual address, so a high beat
  // on the next page receives an independent DTLB lookup/PTW.  Stores are
  // pre-translated in the IOQ before allocation and carry the second page's PA
  // into the SQ.  Suppress address-misaligned traps here because Zicclsm is
  // implemented by those split paths; page/access faults still propagate.
  assign mis_align_load = 1'b0;
  assign mis_align_store = 1'b0;

  // read channel: PTW takes priority over cache miss reads
  // A true tag miss needs no SRAM data. A hit whose bank did not read still
  // waits in LD_A; keep that bank-ready path off the miss AR request.
  // Only an issuable/owned nonlocal store precedes a line refill. A new
  // store blocked by PTW coherence must not hold this load in LD_A: the
  // coherence requester itself needs L1D to reach IDLE. Already offered
  // writes keep lsu_bus_write_allowed set until B, preserving their order.
  // A device or alias write follows every store byte that has left the SQ;
  // a line's bus store needs its own lookup back from a refill first.
  logic store_bus_waits_mshr;
  assign store_bus_waits_mshr = MergeStores && !lsu_bus_write_pending_q
      && (store_mshr_pending || tag_probe_fill);
  assign legacy_arvalid = !wb_hold && !(WriteBack && (ptw_arvalid ? wb_target_hold : wb_read_match))
      && (ptw_arvalid
    ? (ptw_permission_valid_q && !ptw_permission_fault_q && !pte_resident && !target_cbo && !probe_valid_i
        && !l1d_update && !lsu_bus_write_pending_q && !store_mshr_pending)
    : (l1d_state == LD_A) && !load_perm_denied_q && !vector_probe
      && (!cacheable_r || !(|load_way_hit)) && !mshr_eligible && !mshr_busy
      && !l1d_update
      && (cacheable_r || lsu_l1d.ordered)
      && !cmu_bcast.flush_pipe
      && !load_mshr_store_match
      && (!line_read_request || !lsu_l1d.wvalid || local_store || !lsu_bus_write_allowed
          || store_bus_waits_mshr));
  assign mshr_select = !legacy_arvalid && mshr_req_valid && !cmu_bcast.flush_pipe
      && !(WriteBack && (wb_miss_match || writeback_error))
      && !(L2Inclusive && (wb_fill_victim || load_victim_request || wb_store_victim));
  assign l1d_bus.arvalid = legacy_arvalid || mshr_select;
  assign l1d_bus.ar_mshr = mshr_select;
  assign l1d_bus.ar_mshr_id = mshr_req_id;
  assign mshr_req_ready = mshr_select && l1d_bus.rready;
  assign l1d_bus.araddr = mshr_select ? mshr_req_addr
      : ptw_arvalid ? ptw_araddr : line_read_request ? refill_base : l1d_addr;
  assign l1d_bus.rstrb = (mshr_select || cacheable_r || ptw_arvalid) ? 8'($unsigned(
      {XLEN / 8{1'b1}}
  )) : rstrb;
  assign l1d_bus.ar_ptw = ptw_arvalid && !mshr_select;
  assign l1d_bus.rpbmt = (mshr_select || ptw_arvalid) ? 2'b00 : l1d_pbmt;

  // A buffered miss response is captured locally before it can wake the
  // backend. Cache hits retain their existing single-cycle response path.
  assign lsu_l1d.rdata = l1d_state == LD_MSHR_RSP ? mshr_rsp_data_q
      : data_hit ? l1d_data : l1d_state == LD_D ? l1d_bus.rdata : '0;
  // Difftest skip propagation for MMIO loads: cache-hit loads (data_hit=1) are
  // by construction cacheable (and thus non-MMIO), so they don't need to skip
  // the reference model. For misses that go to bus, mirror the bus-side mmio
  // bit so the commit-time DPI can skip REF on the owning instruction.
  assign lsu_l1d.difftest_skip = (l1d_state == LD_MSHR_RSP || data_hit || lsu_l1d.trap)
      ? 1'b0 : l1d_bus.difftest_skip;
  assign lsu_l1d.trap = (l1d_state == TRAP) && !rec_store && (rec_addr == lsu_l1d.raddr)
      && !load_killed && !cmu_bcast.flush_pipe;
  assign lsu_l1d.cause = cause;
`ifdef RAPT_H_EXTENSION
  assign lsu_l1d.rpbmt = l1d_pbmt;
  assign lsu_l1d.gpaddr = rec_gpa;
  assign lsu_l1d.gptw = rec_gptw;
  assign exu_l1d.gpaddr = rec_gpa;
  assign exu_l1d.gptw = rec_gptw;
`endif
  // LD_A consumes the permission result registered with the SRAM speculation.
  // Live PMP decode stays off the ready/fast-wakeup path.
  // A translated device load may be younger than a not-yet-ready RAM load.
  // Parking here would occupy their only request channel indefinitely.
  // No load AR has been accepted in LD_A; return ownership without data.
  assign lsu_l1d.rretry = (l1d_state == LD_A) && !load_perm_denied_q
      && lsu_l1d.rvalid
      && (rec_addr == lsu_l1d.raddr) && !cacheable_r && !lsu_l1d.ordered
      && !load_killed && !cmu_bcast.flush_pipe;
  assign lsu_l1d.rnonidempotent = rapt_pkg::addr_device(l1d_addr) || l1d_pbmt == 2'b10;
  assign lsu_l1d.rready = !load_killed && !cmu_bcast.flush_pipe
      && (((l1d_state == LD_A) && vector_probe && !load_perm_denied_q
          && lsu_l1d.rvalid && rec_addr == lsu_l1d.raddr)
      || ((l1d_state == LD_MSHR_RSP) && lsu_l1d.rvalid && rec_addr == lsu_l1d.raddr)
      || (lsu_l1d.rvalid && lsu_l1d.trap)
      || (data_hit
        && lsu_l1d.rvalid
        && rec_addr == lsu_l1d.raddr)
      || ((l1d_state == LD_D)
          && (lsu_l1d.rvalid)
          && (legacy_rvalid) && demand_beat && !demand_done
          && !l1d_bus.rerr
          && (rec_addr == lsu_l1d.raddr)));

  // write channel
  assign l1d_bus.wzero = !wb_bus_valid && lsu_l1d.wzero;
  // Line-safe MSHR requests can allocate in either kind of downstream cache.
  // In particular, they must see dirty resident L2 words on a store refill.
  logic ptw_pmp_uniform, ptw_alloc_safe;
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
  assign ptw_alloc_safe = L2Cache && ptw_pmp_uniform
      && rapt_pkg::refill_ram_span(ptw_line_first, ptw_line_last);
  assign l1d_bus.noallocate = mshr_select
      ? !L2Cache
      : ptw_arvalid ? !ptw_alloc_safe : !refill_safe;
  wire burst_read = mshr_select || (!ptw_arvalid && line_read_request);
  assign l1d_bus.arlen = burst_read ? 8'(L1D_LINE_SIZE - 1) : 8'd0;
  // A line install (the last legacy refill beat or an MSHR fill) becomes
  // visible to hit_w one cycle after its update is queued. A store to that
  // line offered meanwhile would complete as write-through by its B response,
  // which cannot update the now-resident copy under wb_hold. Delay only a new
  // offer to that line; an offered store keeps its request and response.
  logic store_line_installing;
  assign store_line_installing = l1d_update && l1d_valid_u && !lsu_bus_write_pending_q
      && l1d_idx == waddr_idx && l1d_tag_u == waddr_tag;
  // An all-issued writeback still owns its B responses. Do not let a younger
  // SQ request claim response ownership while wb_busy remains asserted.
  wire bus_store_mshr_blocked = MergeStores ? mshr_busy
      : (!lsu_bus_write_pending_q && store_mshr_blocked);
  // Keep an already-offered store asserted until accepted/completed so a
  // newly asserted wb_hold (or concurrent DMA probe writeback) cannot revoke
  // AWVALID/WVALID while lsu_bus_write_pending_q remains set.
  wire bus_store_new = !wb_hold && !store_inv_defer && lsu_bus_write_allowed
      && !local_store && !bus_store_mshr_blocked && !store_line_installing
      && !store_bus_waits_mshr && !(l1d_state == LD_D && refill_line);
  assign bus_store_offer = lsu_l1d.wvalid && !store_rsp_valid_q && wb_bus_idle
      && (lsu_bus_write_pending_q || bus_store_new);
  assign l1d_bus.awvalid = wb_bus_valid || bus_store_offer;
  assign l1d_bus.awaddr = wb_bus_valid ? wb_addr : lsu_l1d.waddr;
  assign l1d_bus.wpbmt = wb_bus_valid ? 2'b00 : lsu_l1d.wpbmt;
  assign l1d_bus.wstrb = wb_bus_valid ? FullStoreWstrb : lsu_l1d.walu;
  assign l1d_bus.wvalid = wb_bus_valid || bus_store_offer;
  assign l1d_bus.wdata = wb_bus_valid ? wb_data : lsu_l1d.wdata;

  // A dirty update can become visible after a write-through request has
  // already entered the bus.  A newly requested drain must stop subsequent
  // requests, but the matching response still belongs to the SQ request.
  // Let that response retire while WB is idle. A pending SQ bus write
  // excludes victim capture, and queued writebacks cannot acknowledge SQ.
  wire bus_store_ready = (!wb_hold
      || (!wb_valid && wb_state == WB_IDLE && !l1d_bus.idle && l1d_bus.wready))
      && !local_store
      && !wb_busy && l1d_bus.wready && !bus_store_mshr_blocked && !fence_clear_busy
      && !(l1d_state == LD_D && refill_line);
  assign store_accept = !store_rsp_valid_q
      && (local_store_ready || lsu_bus_write_response || bus_store_ready);
  assign store_error = store_accept && !local_store_ready && l1d_bus.werr;
  // A resident hit owns an infallible byte-write slot at acceptance. Bus
  // responses and allocating stores retain their registered acknowledgement.
  always_ff @(posedge clock) begin
    if (reset) store_rsp_valid_q <= 1'b0;
    else store_rsp_valid_q <= lsu_l1d.wvalid && store_accept && !resident_store_ack;
    store_rsp_error_q <= store_error;
  end
  assign lsu_l1d.wready = resident_store_ack || store_rsp_valid_q;
  assign lsu_l1d.werr = store_rsp_error_q && store_rsp_valid_q;
  `RAPT_SVA_NEXT(clock, reset, L1D_STORE_RESPONSE_REGISTERED,
                 lsu_l1d.wvalid && store_accept && !resident_store_ack, lsu_l1d.wready)
  `RAPT_SVA_IMPLY(clock, reset, L1D_STORE_RESPONSE_NO_REACCEPT, store_rsp_valid_q,
                  !store_accept && !local_store_ready && (!l1d_bus.awvalid || wb_bus_valid))
  `RAPT_SVA_IMPLY(
      clock, reset, L1D_PIPELINED_HIT_WRITES_PREDECESSOR, resident_store_ack && l1d_update,
      resident_update_q && l1d_valid_u && update_dirty && !line_update && !data_write_blocked)
  // The bus may acknowledge this store at AXI acceptance only when every
  // non-bus condition of the synchronous `wready` above already holds, and
  // its hit/miss decision is final: a completed refill may still be
  // installing its tag (`l1d_update`/`line_update`). A synchronous store
  // would observe that line by its B response; a posted one must not miss
  // it and leave the stale refill resident.
  assign l1d_bus.wmore = lsu_l1d.wmore;
  assign l1d_bus.wbuffered = WriteBack && wb_valid && !wb_probe_mode;
  assign l1d_bus.wpost = l1d_bus.wbuffered || (!write_precise
      && !WriteBack && cacheable_w && !lsu_l1d.wzero && !wb_hold
      && !local_store && !mshr_busy
      && !l1d_update && !line_update
      && !fence_clear_busy && !(l1d_state == LD_D && refill_line));

  // Translation completes only after the captured PA has passed PMP/PMA.
  // The requester holds its descriptor until ready, including split stores.
  assign exu_l1d.paddr = store_paddr;
  assign exu_l1d.pbmt = store_pbmt;
  assign store_access_fault = (store_verdict[VUniform] && !pmp_flush
      ? ((exu_l1d.cmo_mgmt ? !(store_verdict[VRead] || store_verdict[VWrite])
                           : !store_verdict[VWrite])
          || (exu_l1d.cmo_mgmt ? !store_verdict[VMapped] : !store_verdict[VWritable]))
      : (pmp_store_fault_mmu || store_unmapped_fault_mmu)) || store_io_size_fault;
  assign exu_l1d.trap = ((l1d_state == TRAP) && rec_store
      && rec_addr == exu_l1d.vaddr)
      || (store_check_valid && (store_page_fault || store_access_fault));
  assign exu_l1d.cause = store_check_valid
      ? (store_page_fault ? XLEN'(`RAPT_CAUSE_STORE_PAGE_FAULT)
                          : XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT)) : cause;
  assign exu_l1d.reservation = reservation;
  assign exu_l1d.reservation_size_m1 = reservation_size_m1;
  assign exu_l1d.reservation_valid = reservation_valid && !external_hits_reservation;
  assign exu_l1d.reservation_blocked = external_write_pending_i || external_write_valid_i
      || probe_valid_i;
  always_ff @(posedge clock) begin
    if (reset || l1d_state == IDLE) lr_interfered <= 1'b0;
    else if (external_hits_lr) lr_interfered <= 1'b1;
  end
  // A back-invalidation probe or external/CBO invalidation arriving while a
  // non-MSHR load refill is in flight means the returning bus beats may be
  // older than the remote write. Still return the demand beat, but do not
  // install the stale line into L1D after the probe has already completed.
  logic ld_refill_poison_q;
  always_ff @(posedge clock) begin
    if (reset || l1d_state == IDLE) begin
      ld_refill_poison_q <= 1'b0;
    end else if ((l1d_state == LD_A || l1d_state == LD_D) && (probe_overlap(
            l1d_addr
        ) || external_write_valid_i || cmu_bcast.cbo_inval || |fence_clear_set)) begin
      ld_refill_poison_q <= 1'b1;
    end
  end
  // Ready denotes a completed translation, not permission to issue a store.
  // Its structural state is independent of the TLB and permission result;
  // trap accompanies a denied response before the LSU can issue any write.
  assign exu_l1d.ready = exu_l1d.valid && !cmu_bcast.flush_pipe
      && (store_check_valid || ((l1d_state == TRAP) && rec_store
          && rec_addr == exu_l1d.vaddr));

  // Keep the translation response independent of the load FSM: an older
  // store may translate while a younger load owns the cache or refill bus.
  // The held request supplies size/context until this response is consumed.
  assign store_check_capture = exu_l1d.mmu_en && exu_l1d.valid && !store_check_valid
      && !mis_align_store && (stlb_hit || (stlb_mmu && ptw_done));
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) begin
      store_check_valid <= 1'b0;
    end else begin
      store_check_valid <= store_check_capture;
    end
  end
  // Only occupied responses expose this payload. Free-running payload
  // flops avoid distributing the capture enable across the PA bus.
  always_ff @(posedge clock) begin
    store_paddr <= stlb_hit ? XLEN'({dstlb_ptag, exu_l1d.vaddr[11:0]})
        : XLEN'({ptw_result_ptag, exu_l1d.vaddr[11:0]});
    store_verdict <= stlb_hit && !pmp_flush ? dstlb_verdict : 10'b0;
    store_pbmt <= stlb_hit ? dstlb_pbmt : ptw_result_pbmt;
    store_page_fault <= stlb_hit ? pf_store_tlb : pf_store_ptw;
  end

  // Fill acceptance requires !l1d_update. Preload the wide line payload
  // while this update buffer is vacant; the original line_update control
  // publishes it. Pending updates retain their payload until consumption.
  always_ff @(posedge clock) begin
    if (!l1d_update) begin
      line_update_mask <= local_zero_fire ? '1 : mshr_fill_mask;
      line_update_dirty <= local_zero_fire ? '1 : mshr_fill_dirty;
      line_update_data <= local_zero_fire ? '0 : mshr_fill_data;
    end
    // LD_MSHR_RSP publishes the preceding LD_A lookup. Capture independently
    // of victim arbitration; a held response retains its payload.
    if (l1d_state == LD_A) mshr_rsp_data_q <= mshr_data;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      l1d_state <= IDLE;
      load_context_q <= '0;
      ptw_context_q <= '0;
      load_perm_denied_q <= 1'b0;
      load_page_fault_q <= 1'b0;
      rec_store <= 1'b0;
      fence_clear_set <= '0;
      l1d_update <= 0;
      update_dirty <= 0;
      line_update <= 0;
      l1d_inv_all_ways <= 0;
      d_replace_bit <= '0;
      ld_fill_way_r <= '0;
      l1d_way <= '0;

      reservation <= 'h0;
      reservation_valid <= 1'b0;
      reservation_size_m1 <= 4'd3;
      l1d_atomic_lock <= 1'b0;
      load_killed <= 1'b0;
      refill_safe <= 0;
      refill_line <= 0;
      refill_word <= '0;
      demand_done <= 0;
`ifdef RAPT_V_EXTENSION
      l1d_rprobe_q <= 1'b0;
`endif
`ifdef RAPT_H_EXTENSION
      l1d_exec <= 1'b0;
      load_guest_q <= 1'b0;
      ptw_exec_q <= 1'b0;
      ptw_vs_bare_q <= 1'b0;
      ptw_mode_q <= 2'b00;
      rec_gpa <= '0;
      rec_gptw <= 1'b0;
`endif

    end else begin
      if (ptw_req) begin
        ptw_context_q <= ptw_request_context;
`ifdef RAPT_H_EXTENSION
        ptw_exec_q <= ptw_req_exec;
        ptw_vs_bare_q <= ptw_req_guest && !csr_bcast.vsatp_en;
        ptw_mode_q <= ptw_req_mode;
`endif
      end
      fence_clear_set <= WriteBack && wb_hold ? fence_clear_set | maintenance_set : maintenance_set;
      if (probe_valid_i && l1d_state == LD_D && addr_idx == probe_set && addr_tag == probe_tag)
        load_killed <= 1'b1;
      if (external_hits_reservation) begin
        reservation_valid <= 1'b0;
      end
      unique case (l1d_state)
        IDLE: begin
          load_killed <= 1'b0;
          load_perm_denied_q <= 1'b0;
          load_page_fault_q <= 1'b0;
          l1d_atomic_lock <= 1'b0;
`ifdef RAPT_V_EXTENSION
          l1d_rprobe_q <= 1'b0;
`endif
          if (idle_can_admit) begin
            if (mmu_en) begin
              // Store TLB lookup (priority)
              if (exu_l1d.mmu_en && exu_l1d.valid) begin
                rec_store <= 1'b1;
                if (mis_align_store) begin
                  cause <= 'h6;  // store address mis-aligned
                  rec_addr <= exu_l1d.vaddr;
                  l1d_state <= TRAP;
                end else if (!stlb_hit && ptw_req) begin
                  // PTW request issued via ptw_req
                  l1d_addr  <= exu_l1d.vaddr;
                  rec_addr  <= exu_l1d.vaddr;
                  stlb_mmu  <= 'b1;
                  l1d_state <= PTWAIT;
                end
              end else if (load_admit) begin
                rec_store <= 1'b0;
                load_context_q <= lsu_l1d.rcontext;
                // Load TLB lookup
                if (mis_align_load) begin
                  cause <= 'h4;  // load address mis-aligned
                  rec_addr <= lsu_l1d.raddr;
                  l1d_state <= TRAP;
                end else if (tlb_hit) begin
                  // Capture the physical request before its permission stage.
                  l1d_addr <= XLEN'({dtlb_ptag, lsu_l1d.raddr[11:0]});
                  l1d_pbmt <= dtlb_pbmt;
                  load_page_fault_q <= pf_load_tlb;
                  rec_addr <= lsu_l1d.raddr;
                  l1d_ralu <= lsu_l1d.ralu;
                  l1d_orig_misaligned <= lsu_l1d.rmisaligned;
                  l1d_check_valid <= lsu_l1d.rcheck_valid;
                  l1d_check_offset <= lsu_l1d.rcheck_offset;
                  l1d_check_size_m1 <= lsu_l1d.rcheck_size_m1;
                  l1d_orig_size_m1 <= lsu_l1d.rorig_size_m1;
                  l1d_atomic_lock <= lsu_l1d.atomic_lock;
`ifdef RAPT_V_EXTENSION
                  l1d_rprobe_q <= lsu_l1d.rprobe;
`endif
`ifdef RAPT_H_EXTENSION
                  l1d_exec <= lsu_l1d.rexec;
                  load_guest_q <= load_guest;
`endif
                  if (cached_load_check) begin
                    load_perm_denied_q <= cached_load_denied;
                    refill_safe <= dtlb_verdict[VCacheable] && dtlb_pbmt == 2'b00
                        && dtlb_verdict[VRefill];
                    if (pf_load_tlb || cached_load_denied) begin
                      cause <= pf_load_tlb ? XLEN'(`RAPT_CAUSE_LOAD_PAGE_FAULT)
                          : XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT);
                      l1d_state <= TRAP;
                    end else l1d_state <= LD_A;
                  end else l1d_state <= LD_CHECK;
                end else if (ptw_req) begin
                  // PTW request issued via ptw_req
                  l1d_addr <= lsu_l1d.raddr;
                  rec_addr <= lsu_l1d.raddr;
                  l1d_ralu <= lsu_l1d.ralu;
                  l1d_orig_misaligned <= lsu_l1d.rmisaligned;
                  l1d_check_valid <= lsu_l1d.rcheck_valid;
                  l1d_check_offset <= lsu_l1d.rcheck_offset;
                  l1d_check_size_m1 <= lsu_l1d.rcheck_size_m1;
                  l1d_orig_size_m1 <= lsu_l1d.rorig_size_m1;
                  l1d_atomic_lock <= lsu_l1d.atomic_lock;
`ifdef RAPT_V_EXTENSION
                  l1d_rprobe_q <= lsu_l1d.rprobe;
`endif
`ifdef RAPT_H_EXTENSION
                  l1d_exec <= lsu_l1d.rexec;
                  load_guest_q <= load_guest;
`endif
                  stlb_mmu <= 'b0;
                  l1d_state <= PTWAIT;
                end
              end
            end else begin
              if (load_admit) begin
                rec_store <= 1'b0;
                load_context_q <= lsu_l1d.rcontext;
                l1d_addr <= rapt_pkg::canonical_paddr(lsu_l1d.raddr);
                l1d_pbmt <= 2'b00;
                rec_addr <= lsu_l1d.raddr;
                l1d_ralu <= lsu_l1d.ralu;
                l1d_orig_misaligned <= lsu_l1d.rmisaligned;
                l1d_check_valid <= lsu_l1d.rcheck_valid;
                l1d_check_offset <= lsu_l1d.rcheck_offset;
                l1d_check_size_m1 <= lsu_l1d.rcheck_size_m1;
                l1d_orig_size_m1 <= lsu_l1d.rorig_size_m1;
                l1d_atomic_lock <= lsu_l1d.atomic_lock;
`ifdef RAPT_V_EXTENSION
                l1d_rprobe_q <= lsu_l1d.rprobe;
`endif
`ifdef RAPT_H_EXTENSION
                l1d_exec <= lsu_l1d.rexec;
                load_guest_q <= load_guest;
`endif
                if (ptw_arvalid) l1d_state <= LD_CHECK;
                else begin
                  load_perm_denied_q <= capture_load_denied;
                  refill_safe <= capture_refill_safe;
                  l1d_state <= LD_A;
                end
              end
            end
          end
        end
        PTWAIT: begin
          if (cancel_walk) begin
            stlb_mmu  <= 'b0;
            l1d_state <= IDLE;
          end else if (ptw_read_error) begin
            // Implicit read errors retain the original operation's fault class
            // and rec_addr, including store-class CBO management operations.
            cause <= stlb_mmu ? `RAPT_CAUSE_STORE_ACC_FAULT : `RAPT_CAUSE_LOAD_ACC_FAULT;
            stlb_mmu <= 1'b0;
            l1d_state <= TRAP;
          end else if (ptw_pmp_abort) begin
            // PMP denies PTE fetch on the PTW's bus address.
            if (stlb_mmu) begin
              cause <= `RAPT_CAUSE_STORE_ACC_FAULT;
              stlb_mmu <= 'b0;
            end else begin
              cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
            end
            l1d_state <= TRAP;
          end else if (ptw_done) begin
            if (stlb_mmu) begin
              // Store PTW done: the shared data TLB receives the fill
              stlb_mmu <= 'b0;
              // The independent response stage captures PA and PTE policy.
              l1d_state <= IDLE;
            end else begin
              // Register the walk result before the physical permission check.
              l1d_addr <= XLEN'({ptw_result_ptag, l1d_addr[11:0]});
              l1d_pbmt <= ptw_result_pbmt;
              load_page_fault_q <= pf_load_ptw;
              l1d_state <= LD_CHECK;
            end
          end else if (ptw_fault) begin
`ifdef RAPT_H_EXTENSION
            if (stlb_mmu) begin
              cause <= ptw_guest_fault
                  ? `RAPT_CAUSE_STORE_GUEST_PAGE_FAULT : `RAPT_CAUSE_STORE_PAGE_FAULT;
              stlb_mmu <= 'b0;
            end else begin
              cause <= ptw_guest_fault
                  ? `RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT : `RAPT_CAUSE_LOAD_PAGE_FAULT;
            end
            rec_gpa <= ptw_fault_gpa;
            rec_gptw <= ptw_fault_ptw;
`else
            if (stlb_mmu) begin
              cause <= 'hf;  // store page fault
              stlb_mmu <= 'b0;
            end else begin
              cause <= 'hd;  // load page fault
            end
`endif
            l1d_state <= TRAP;
          end
        end
        TRAP: begin
          l1d_state <= IDLE;
        end
        LD_CHECK: begin
          refill_safe <= cacheable_r && refill_pmp_uniform && L1dLineOffset <= 12 && refill_in_ram;
          if (cmu_bcast.flush_pipe) begin
            l1d_addr  <= '0;
            l1d_state <= IDLE;
          end else if (load_page_fault_q) begin
            cause <= `RAPT_CAUSE_LOAD_PAGE_FAULT;
            l1d_state <= TRAP;
          end else if (ptw_arvalid) begin
            // A PTW request can survive until trap recovery after a denied
            // PTE read. It owns the shared read checker, so keep this load
            // captured without consuming the PTW's permission result.
            l1d_state <= LD_CHECK;
          end else if (capture_load_denied) begin
            load_perm_denied_q <= 1'b1;
            // PMP denies load at this physical address for eff_priv,
            // or the address is unmapped (bus error -> access fault).
            cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
            l1d_state <= TRAP;
          end else begin
            load_perm_denied_q <= 1'b0;
            l1d_state <= LD_A;
          end
        end
        LD_A: begin
          if (load_perm_denied_q) begin
            cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
            l1d_state <= TRAP;
          end else if (cmu_bcast.flush_pipe) begin
            l1d_addr  <= '0;
            l1d_state <= IDLE;
          end else if (vector_probe && lsu_l1d.rvalid && rec_addr == lsu_l1d.raddr) begin
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (!cacheable_r && !lsu_l1d.ordered) begin
            // Retry releases the LSU owner on this edge, even while dirty
            // writeback is pending. Do not retain a request whose ordered
            // permission can next belong to a different load.
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (load_miss_wb_hold) begin
            l1d_state <= LD_A;
          end else if (mshr_complete) begin
            if (mshr_error) begin
              cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
              l1d_state <= TRAP;
            end else begin
              l1d_state <= LD_MSHR_RSP;
            end
          end else if (mshr_release || mshr_store_yield) begin
            l1d_state <= IDLE;
          end else if (l1d_atomic_lock) begin
            if (tag_hit) begin
              reservation <= l1d_addr;
              reservation_valid <= !lr_interfered && !external_hits_lr;
              reservation_size_m1 <= l1d_ralu[1:0] == 2'b11 ? 4'd7 : 4'd3;
              l1d_addr <= '0;
              l1d_state <= IDLE;
            end else begin
              // Only advance on OUR OWN cache-miss AR acceptance. The PTW
              // shares this bus with read priority (see l1d_bus.arvalid mux),
              // so an `legacy_rready` (= AR-capture) pulse while ptw_arvalid
              // is high belongs to the PTW, not this load. Advancing on it
              // would make LD_D consume the PTW's read beat as fill data.
              if (legacy_rready && !ptw_arvalid) begin
                l1d_state <= LD_D;
                ld_fill_way_r <= ld_fill_way;
                refill_line <= line_read_request;
                refill_word <= '0;
                demand_done <= 0;
              end
            end
          end else if (tag_hit) begin
            l1d_addr  <= '0;
            l1d_state <= IDLE;
          end else if (l1d_sram_busy) begin
            // Same-cycle SRAM write hazard: load latched stale data and
            // would falsely promote to LD_D (miss). Stall in LD_A; next
            // cycle the SRAM holds the merged value and tag_hit can fire.
            l1d_state <= LD_A;
          end else begin
            if (legacy_rready && !ptw_arvalid) begin
              l1d_state <= LD_D;
              ld_fill_way_r <= ld_fill_way;
              refill_line <= line_read_request;
              refill_word <= '0;
              demand_done <= 0;
            end
          end
        end
        LD_D: begin
          if (cmu_bcast.flush_pipe) load_killed <= 1'b1;
          if (legacy_rvalid) begin
            if (demand_beat && !demand_done) begin

              demand_done <= !l1d_bus.rerr;
              if (!l1d_bus.rerr && l1d_atomic_lock && !load_killed && !cmu_bcast.flush_pipe) begin
                reservation <= l1d_addr;
                reservation_valid <= !lr_interfered && !external_hits_lr;
                reservation_size_m1 <= l1d_ralu[1:0] == 2'b11 ? 4'd7 : 4'd3;
              end
            end
            refill_word <= refill_word + 1'b1;
            if (!refill_line || l1d_bus.rlast) begin
              // Early demand completion does not release the bus owner. Drain
              // through RLAST even after cancellation or an errored demand beat.
              if (load_killed || cmu_bcast.flush_pipe || demand_done
                  || (demand_beat && !l1d_bus.rerr))
                l1d_state <= IDLE;
              else begin
                cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
                l1d_state <= TRAP;
              end
            end
          end
        end
        LD_MSHR_RSP: begin
          // Hold across a pause, but yield to a store even if the SQ masks
          // the load (e.g. a split store covering different bytes). Only a
          // matching request sees rready. A masked load retries after drain.
          if (cmu_bcast.flush_pipe || lsu_l1d.rvalid || lsu_l1d.wvalid) l1d_state <= IDLE;
        end
        default: begin
          l1d_addr  <= '0;
          l1d_state <= IDLE;
        end
      endcase

      // A new LR may replace an invalidated old reservation at another PA.
      // SC clear and interference with the new LR still win on this edge.
      if (exu_l1d.reservation_clear || external_hits_lr) reservation_valid <= 1'b0;

      // l1d_update CLEAR: consume pending update (write tag/valid registers).
      // Must be textually BEFORE the SET block so that when both fire on the
      // same cycle (e.g. load-fill completes, then store write-through arrives
      // next cycle while l1d_update is still high), the SET's NBA wins and the
      // new update is not lost.
      if ((|fence_clear_set && !wb_hold) || line_clearing) begin
        // Never replay a pending fill into a set just invalidated. Updates
        // to other sets remain pending while the tag clear port is occupied.
        if (fence_clear_set[l1d_idx]
            || (line_clearing && l1d_idx == line_clear_set
                && l1d_tag_u == line_clear_tag)) begin
          l1d_update <= 0;
          update_dirty <= 0;
          line_update <= 0;
          l1d_inv_all_ways <= 0;
        end
      end else if (l1d_update && !wb_blocked) begin
        // u_tags consumes the same pending update on this edge.
        l1d_update <= 0;
        update_dirty <= 0;
        line_update <= 0;
        l1d_inv_all_ways <= 0;
      end


      // l1d_update SET: request a new SRAM + tag/valid write next cycle.
      // Textually last so its NBA to l1d_update wins over the CLEAR above.
      if (|fence_clear_set || line_clearing
          || ((probe_valid_i || wb_hold) && !local_store_ready && !bus_store_hit_update)) begin
        // Clear takes priority over every new tag/data update below.
      end else if (zero_complete) begin
        // The ZERO descriptor updates memory as a burst. Its complete block
        // is invalidated through maintenance_set, including on a failed B.
      end else if (lsu_l1d.wvalid && store_accept && store_error && !write_precise) begin
        // An errored posted write may have modified some external bytes.
        // Do not install the intended value or retain a potentially stale
        // physical alias, including a hot PMA copy of an NC/IO write target.
        l1d_update <= 1'b1;
        l1d_valid_u <= 1'b0;
        l1d_inv_all_ways <= 1'b1;
        l1d_tag_u <= waddr_tag;
        l1d_idx <= waddr_idx;
        l1d_off <= waddr_offset;
        l1d_data_idx <= waddr_idx;
        l1d_data_off <= waddr_offset;
        l1d_way <= store_hit_way;
      end else if (local_zero_fire) begin
        // Allocate and zero the entire 64-byte line locally in L1D without a
        // redundant memory read refill or synchronous bus round-trip.
        l1d_update <= 1'b1;
        line_update <= 1'b1;
        update_dirty <= 1'b1;
        l1d_valid_u <= 1'b1;
        l1d_tag_u <= waddr_tag;
        l1d_idx <= waddr_idx;
        l1d_off <= '0;
        l1d_data_idx <= waddr_idx;
        l1d_data_off <= '0;
        l1d_way <= store_fill_way;
        if (!hit_w && L1D_N_WAYS == 2) d_replace_bit[waddr_idx] <= ~d_replace_bit[waddr_idx];
      end else if (lsu_l1d.wvalid && store_accept && !store_error
          && cacheable_w && !lsu_l1d.wzero) begin
        // A precise write-through hit must retain a previously dirty word.
        update_dirty <= (local_store_ready && !store_to_mshr)
            || (write_precise && WriteBack && hit_w);
        // Only full aligned stores allocate. Hits use the SRAM byte enables;
        // split stores already carry aligned addresses and lane-shifted data.
        if (hit_w || (store_allocate && !store_to_mshr)) begin
          l1d_update <= 1'b1;
          l1d_data_u <= lsu_l1d.wdata << (lsu_l1d.waddr[L1dOffsetBits-1:0] * 8);
          l1d_strobe_u <= lsu_l1d.walu[XLEN/8-1:0] << lsu_l1d.waddr[L1dOffsetBits-1:0];
          l1d_valid_u <= 1'b1;
          l1d_tag_u <= waddr_tag;
          l1d_idx <= waddr_idx;
          l1d_off <= waddr_offset;
          l1d_data_idx <= waddr_idx;
          l1d_data_off <= waddr_offset;
          l1d_way <= hit_w ? store_hit_way : store_fill_way;
          if (!hit_w && L1D_N_WAYS == 2) d_replace_bit[waddr_idx] <= ~d_replace_bit[waddr_idx];
        end
      end else if (mshr_fill_ready) begin
        l1d_update <= 1'b1;
        line_update <= 1'b1;
        update_dirty <= |mshr_fill_dirty;
        l1d_valid_u <= 1'b1;
        l1d_tag_u <= mshr_fill_tag;
        l1d_idx <= mshr_fill_idx;
        l1d_off <= '0;
        l1d_data_idx <= mshr_fill_idx;
        l1d_data_off <= '0;
        l1d_way <= store_fill_way;
        if (L1D_N_WAYS == 2) d_replace_bit[mshr_fill_idx] <= ~d_replace_bit[mshr_fill_idx];
      end else if (l1d_state == LD_D) begin
        if ((refill_line || lsu_l1d.rvalid) && legacy_rvalid && !l1d_bus.rerr
            && !load_killed && !cmu_bcast.flush_pipe && !ld_refill_poison_q
            && !external_write_valid_i) begin
          // The BOOM-layout L2 does not allocate a scalar read marked
          // noallocate. Keep the L1 inclusive by installing only full-line
          // refills; the scalar response still completes the demand.
          if (cacheable_r && (!(L2Inclusive || L2Release) || refill_line)) begin
            l1d_update <= 1'b1;
            l1d_data_u <= l1d_bus.rdata;
            l1d_strobe_u <= '1;
            l1d_valid_u <= 1'b1;
            l1d_tag_u <= addr_tag;
            l1d_idx <= addr_idx;
            l1d_off <= refill_line ? refill_word : addr_offset;
            l1d_data_idx <= addr_idx;
            l1d_data_off <= refill_line ? refill_word : addr_offset;
            l1d_way <= ld_fill_way_r;
            if (L1D_N_WAYS == 2) d_replace_bit[addr_idx] <= ~d_replace_bit[addr_idx];
          end
        end
      end
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, L1D_REFILL_LAST, l1d_state == LD_D && refill_line && legacy_rvalid,
                  l1d_bus.rlast == (refill_word == L1D_LINE_LEN'(L1D_LINE_SIZE - 1)))
  // A legacy refill excludes SQ writes. A queued victim may use AW while
  // this line refills, provided neither queued writeback owns the read line.
  `RAPT_SVA_IMPLY(clock, reset, L1D_REFILL_STORE_EXCLUSION, l1d_state == LD_D && refill_line,
                  !store_accept && (!l1d_bus.awvalid || (wb_valid && !wb_read_match)))
`ifdef RAPT_SVA_ACTIVE
  // A store completed by its bus response must update a resident copy instead
  // of being dropped under probe_valid_i or wb_hold.
  logic sva_bus_store_hit;
  assign sva_bus_store_hit = WriteBack && lsu_l1d.wvalid && store_accept && !local_store_ready
      && !store_error && cacheable_w && !lsu_l1d.wzero && hit_w;
  `RAPT_SVA_NEXT(clock, reset, L1D_BUS_STORE_HIT_UPDATES,
                 sva_bus_store_hit && !(|fence_clear_set || line_clearing),
                 l1d_update && l1d_valid_u)
  `RAPT_SVA_NEXT(clock, reset, L1D_WB_CAPTURE_LINE_VALID,
                 WriteBack && wb_state == WB_CAPTURE && !wb_line_valid, wb_state == WB_CAPTURE)
  `RAPT_SVA(clock, reset, L1D_TARGET_CLEAR_NO_FILL_DEADLOCK,
            !(target_clear && MergeStores && mshr_fill_owned))
  `RAPT_SVA(clock, reset, L1D_TARGET_CLEAR_NO_MSHR_BUSY_DEADLOCK, !(target_clear && mshr_busy))
  logic sva_data_we, sva_tag_we;
  assign sva_data_we = l1d_update && l1d_valid_u && !data_write_blocked;
  assign sva_tag_we  = l1d_update && l1d_valid_u && !wb_blocked
      && !(|fence_clear_set && !wb_hold) && !line_clearing;
  `RAPT_SVA(clock, reset, L1D_DATA_TAG_WRITE_SYNC, sva_data_we == sva_tag_we)
`endif
  `RAPT_SVA_IMPLY(clock, reset, L1D_MMIO_READ_REQUIRES_ORDER,
                  legacy_arvalid && !l1d_bus.ar_ptw && !cacheable_r, lsu_l1d.ordered)
  `RAPT_SVA_IMPLY(clock, reset, L1D_RETRY_NO_COMPLETION_OR_READ, lsu_l1d.rretry,
                  !lsu_l1d.rready && !lsu_l1d.trap && !(legacy_arvalid && !l1d_bus.ar_ptw))
  `RAPT_SVA_NEXT(clock, reset, L1D_RETRY_RELEASES_OWNER, lsu_l1d.rretry, l1d_state == IDLE)
  `RAPT_SVA_IMPLY(clock, reset, L1D_FLUSH_BLOCKS_NEW_READ, cmu_bcast.flush_pipe, !l1d_bus.arvalid)
  `RAPT_SVA_IMPLY(clock, reset, L1D_PTW_PERMISSION_BLOCKS_READ, legacy_arvalid && ptw_arvalid,
                  ptw_permission_valid_q && !ptw_permission_fault_q)
`ifdef RAPT_SVA_ACTIVE
  wire sva_ptw_denied = l1d_state == PTWAIT && ptw_arvalid && ptw_permission_valid_q
      && ptw_permission_fault_q && !cmu_bcast.flush_pipe;
`endif
  `RAPT_SVA_NEXT(clock, reset, L1D_PTW_PERMISSION_DENIED, sva_ptw_denied, l1d_state == TRAP)
  `RAPT_SVA_IMPLY(clock, reset, L1D_PERMISSION_STAGE_BLOCKS_ACCESS,
                  (l1d_state == LD_CHECK) || (l1d_state == LD_A && load_perm_denied_q),
                  !lsu_l1d.rready && !(legacy_arvalid && !l1d_bus.ar_ptw))
  // Antecedents extracted so the SVA macro arguments stay short and the
  // formatter cannot rejoin them past the column limit.
  logic l1d_permission_stage_denied;
  assign l1d_permission_stage_denied = !cmu_bcast.flush_pipe && (
      (l1d_state == LD_CHECK && !ptw_arvalid
          && (pmp_load_fault || load_unmapped_fault || load_io_size_fault))
      || (l1d_state == LD_A && load_perm_denied_q));
  `RAPT_SVA_NEXT(clock, reset, L1D_PERMISSION_STAGE_DENIED, l1d_permission_stage_denied,
                 l1d_state == TRAP)
  `RAPT_SVA_NEXT(
      clock, reset, L1D_PERMISSION_STAGE_WAITS_FOR_PTW,
      l1d_state == LD_CHECK && ptw_arvalid && !load_page_fault_q && !cmu_bcast.flush_pipe,
      l1d_state == LD_CHECK)
  logic l1d_lr_hit_establishes_reservation;
  // A dirty-cache drain holds LD_A before the LR hit can be accepted.
  assign l1d_lr_hit_establishes_reservation = data_hit
      && l1d_atomic_lock && !cmu_bcast.flush_pipe
      && !exu_l1d.reservation_clear && !external_hits_lr && !lr_interfered;
  `RAPT_SVA_NEXT(clock, reset, L1D_LR_HIT_ESTABLISHES_RESERVATION,
                 l1d_lr_hit_establishes_reservation, reservation_valid && reservation == $past
                 (l1d_addr))
  logic l1d_lr_response_establishes_reservation;
  assign l1d_lr_response_establishes_reservation = (l1d_state == LD_D)
      && legacy_rvalid && demand_beat && !demand_done && !l1d_bus.rerr
      && l1d_atomic_lock && !load_killed && !cmu_bcast.flush_pipe
      && !exu_l1d.reservation_clear && !external_hits_lr && !lr_interfered;
  `RAPT_SVA_NEXT(clock, reset, L1D_LR_RESPONSE_ESTABLISHES_RESERVATION,
                 l1d_lr_response_establishes_reservation, reservation_valid && reservation == $past
                 (l1d_addr))
  logic l1d_killed_lr_response_no_new_reservation;
  assign l1d_killed_lr_response_no_new_reservation = (l1d_state == LD_D)
      && legacy_rvalid && l1d_atomic_lock && !reservation_valid
      && (load_killed || cmu_bcast.flush_pipe);
  `RAPT_SVA_NEXT(clock, reset, L1D_KILLED_LR_RESPONSE_NO_NEW_RESERVATION,
                 l1d_killed_lr_response_no_new_reservation, !reservation_valid)
`ifdef RAPT_SVA_ACTIVE
`ifdef RAPT_V_EXTENSION
  logic sva_rprobe_active;
  assign sva_rprobe_active = l1d_state == LD_A && !load_perm_denied_q
      && !cmu_bcast.flush_pipe && lsu_l1d.rvalid && rec_addr == lsu_l1d.raddr;
  `RAPT_SVA_IMPLY(clock, reset, L1D_RPROBE_CAPTURED_MATCHES, sva_rprobe_active,
                  vector_probe == lsu_l1d.rprobe)
`endif
  logic sva_inspect_exclusive, sva_wb_victim_capture, sva_wb_victim_matches;
  assign sva_inspect_exclusive = !(wb_store_lookup && wb_fill_probe)
      && !(wb_load_lookup && (wb_store_lookup || wb_fill_probe));
  assign sva_wb_victim_capture = WriteBack && wb_state == WB_IDLE && wb_start
      && !wb_global_dirty && !probe_dirty_request && !target_dirty_request;
  assign sva_wb_victim_matches = wb_probe_set == (wb_store_lookup ? waddr_idx
          : wb_fill_probe ? mshr_fill_idx : addr_idx)
      && wb_probe_way == ((wb_store_lookup || wb_fill_probe) ? store_fill_way : ld_fill_way);
  `RAPT_SVA(clock, reset, L1D_INSPECT_OWNER_EXCLUSIVE, sva_inspect_exclusive)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_PROBE_EQUIVALENT, sva_wb_victim_capture,
                  sva_wb_victim_matches)
`endif
endmodule
/* verilator lint_on PINCONNECTEMPTY */
