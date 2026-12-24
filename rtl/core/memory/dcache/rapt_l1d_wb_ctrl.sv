`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"

// L1D dirty-victim writeback, coherence/CBO/probe maintenance, and voluntary
// Release FSM controller.
module rapt_l1d_wb_ctrl #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int L1D_SIZE = 2 ** L1D_LEN,
    parameter int L1D_LINE_SIZE = 2 ** L1D_LINE_LEN,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int L1dTagW = 20,
    parameter int L1dWayW = 1,
    parameter int L1dOffsetBits = 2,
    parameter int L1dLineOffset = 6,
    parameter bit WriteBack = 1'b0,
    parameter bit TargetedCoherence = 1'b0,
    parameter bit DirtySkip = 1'b0,
    parameter bit MergeStores = 1'b0,
    parameter bit L2Inclusive = 1'b0,
    parameter bit L2Release = 1'b0
) (
    input logic clock,
    input logic reset,
    cmu_bcast_if.in cmu_bcast,
    l1d_req_if.in req_i,
    l1d_load_if.in ld_i,
    l1d_perm_if.in pm_i,
    l1d_store_if.in st_i,
    l1d_wb_if.src wb_o,
    input logic bus_wvalid,
    input logic coherent_request,
    input logic coherent_write,
    input logic [XLEN-1:0] coherent_addr,
    input logic probe_valid_i,
    input logic [XLEN-1:0] probe_addr_i,
    input logic release_ready_i,
    input logic release_ack_i,
    input logic dma_hold_i,
    input logic probe_window_i,
    input logic writeback_drain,
    input logic writeback_cbo,
    input logic writeback_cbo_invalidate,
    input logic [XLEN-1:6] writeback_block,
    input logic external_write_valid_i,
    input logic [XLEN-1:0] external_write_first_i,
    input logic [XLEN-1:0] external_write_last_i,
    input logic dirty_any,
    input logic [L1D_LEN-1:0] first_dirty_set,
    input logic [L1dWayW-1:0] first_dirty_way,
    input logic [L1D_N_WAYS-1:0] probe_dirty_way,
    input logic [L1dTagW-1:0] wb_tag,
    input logic [L1D_LINE_SIZE-1:0] wb_dirty,
    input logic [L1D_LINE_SIZE-1:0] wb_valid_words,
    input logic wb_dirty_any,
    input logic wb_line_valid,
    input logic [L1D_LINE_SIZE*XLEN-1:0] wb_line_data,
    input logic wb_capture_ready,
    input logic wb_busy,
    input logic wb_valid,
    input logic wb_read_match,
    input logic wb_store_match,
    input logic wb_target_match,
    input logic writeback_failed,
    input logic [L1D_LEN-1:0] addr_idx,
    input logic [L1dTagW-1:0] addr_tag,
    input logic [L1D_N_WAYS-1:0] load_way_hit,
    input logic [L1dWayW-1:0] ld_fill_way,
    input logic [L1dTagW-1:0] load_victim_tag,
    input logic load_victim_valid,
    input logic load_victim_dirty,
    input logic mshr_eligible,
    input logic mshr_buffered,
    input logic mshr_busy,
    input logic mshr_fill_valid,
    input logic mshr_fill_ready,
    input logic mshr_fill_owned,
    input logic mshr_fill_store_lost,
    input logic [XLEN-1:0] mshr_fill_addr,
    input logic load_mshr_store_match,
    input logic store_mshr_pending,
    input logic store_mshr_match,
    input logic tag_probe_fill,
    input logic [L1D_LEN-1:0] tag_store_idx,
    input logic [L1dWayW-1:0] store_fill_way,
    input logic hit_w,
    input logic ptw_inspect,
    input logic ptw_busy,
    input logic [XLEN-1:0] ptw_araddr,
    output logic writeback_idle,
    output logic writeback_cbo_done,
    output logic writeback_bus_pending_o,
    output logic coherent_ready,
    output logic dma_busy_o,
    output logic probe_ready_o,
    output logic release_valid_o,
    output logic [XLEN-1:0] release_addr_o,
    output logic [`RAPT_MEM_DATA_W-1:0] release_data_o,
    output logic release_has_data_o,
    output logic [`RAPT_MEM_DATA_W/XLEN-1:0] release_mask_o,
    output logic release_last_o
);
  localparam logic [2:0] IDLE = 3'b000, PTWAIT = 3'b100, LD_CHECK = 3'b011,
      LD_A = 3'b001, LD_D = 3'b010;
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

  wire l1d_is_idle = ld_i.state == IDLE;
  wire l1d_is_ld_a = ld_i.state == LD_A;
  wire l1d_is_ld_d = ld_i.state == LD_D;
  wire l1d_is_ld_check = ld_i.state == LD_CHECK;
  wire l1d_is_ptwait = ld_i.state == PTWAIT;
  wire cacheable_r = rapt_pkg::addr_cacheable(ld_i.addr) && ld_i.pbmt == 2'b00;
  wire cacheable_w = rapt_pkg::addr_cacheable(req_i.waddr) && req_i.wpbmt == 2'b00;
  wire [L1D_LEN-1:0] waddr_idx = req_i.waddr[L1dLineOffset+:L1D_LEN];
  wire [L1dTagW-1:0] waddr_tag = req_i.waddr[L1dLineOffset+L1D_LEN+:L1dTagW];
  wire [L1D_LEN-1:0] mshr_fill_idx = mshr_fill_addr[L1dLineOffset+:L1D_LEN];
  wire [L1dTagW-1:0] mshr_fill_tag = mshr_fill_addr[L1dLineOffset+L1D_LEN+:L1dTagW];

  localparam int CboLines = (64 > (L1D_LINE_SIZE * XLEN / 8)) ? 64 / (L1D_LINE_SIZE * XLEN / 8) : 1;
  localparam int CboLineBits = CboLines > 1 ? $clog2(CboLines) : 1;
  localparam bit TargetedZero = WriteBack && TargetedCoherence && (L1dLineOffset == 6);
  localparam int ZeroSetShift = L1dLineOffset < 6 ? 6 - L1dLineOffset : 0;
  localparam logic [11:0] CboIndexMask = 12'((L1D_SIZE - 1) << L1dLineOffset) & 12'hfc0;

  wb_state_t wb_state;
  logic [L1D_LEN-1:0] wb_set, line_clear_set, probe_set;
  logic [L1dWayW-1:0] wb_way, probe_dirty_selected_way;
  logic [L1dTagW-1:0] line_clear_tag, probe_tag;
  logic [L1D_SIZE-1:0] maintenance_set;
  logic [XLEN-1:0] mshr_evict_addr, target_addr;
  logic [CboLineBits-1:0] cbo_line_q;
  logic cbo_done_q, wb_targeted, wb_probe_mode, wb_release_mode;
  logic release_clearing, line_clearing, mshr_evict_valid, fence_clear_busy, mshr_clear_all;
  logic probe_dirty_request, local_cbo_line_clear, target_cbo, target_store, target_load;
  logic target_request, target_invalidate, target_dirty_request, target_clear;
  logic wb_global_request, wb_drain_request, wb_victim_request, load_victim_request;
  logic wb_store_victim, store_resident_dirty, wb_fill_victim, store_fill_window;
  logic wb_store_hold, wb_target_hold, wb_hold, probe_wb_hold, ownership_hold;
  logic load_miss_wb_hold, load_hit_wb_hold, dirty_update_pending, writeback_error;

  wire [XLEN-1:0] cbo_addr = {cmu_bcast.cbo_block, 6'b0};
  assign probe_set = probe_addr_i[L1dLineOffset+:L1D_LEN];
  assign probe_tag = probe_addr_i[L1dLineOffset+L1D_LEN+:L1dTagW];
  assign local_cbo_line_clear = WriteBack && L2Inclusive && cmu_bcast.cbo_inval;
  wire probe_clearing = probe_valid_i && !probe_wb_hold && !local_cbo_line_clear
      && !st_i.l1d_update && !st_i.bus_store_hit_update;
  assign probe_dirty_request = WriteBack && probe_valid_i && |probe_dirty_way;
  always_comb begin
    probe_dirty_selected_way = '0;
    for (int way = L1D_N_WAYS - 1; way >= 0; way--)
    if (probe_dirty_way[way]) probe_dirty_selected_way = L1dWayW'(way);
  end

  wire compat_uncached_store_clear = WriteBack && !TargetedCoherence
      && (coherent_write || (req_i.wvalid && st_i.store_accept && !cacheable_w
          && rapt_pkg::addr_cacheable(
      req_i.waddr
  )));
  for (genvar s = 0; s < L1D_SIZE; s++) begin : g_maintenance_set
    assign maintenance_set[s] = compat_uncached_store_clear
      || ((!WriteBack || (!L2Inclusive && !TargetedCoherence)) && cmu_bcast.cbo_inval
        && (12'(s << L1dLineOffset) & CboIndexMask)
            == (cbo_addr[11:0] & CboIndexMask))
        || (!TargetedZero && st_i.zero_complete
            && ((s >> ZeroSetShift) == (int'(waddr_idx) >> ZeroSetShift)))
        || (!WriteBack && req_i.bus_posted_error
        && 32'(s) == 32'(req_i.bus_posted_error_addr[L1D_LEN+L1dLineOffset-1:L1dLineOffset]))
        || (!WriteBack && external_write_valid_i
        && (external_write_first_i[XLEN-1:L1dLineOffset]
                != external_write_last_i[XLEN-1:L1dLineOffset]
            || 32'(s) == 32'(external_write_first_i[L1D_LEN+L1dLineOffset-1:L1dLineOffset])));
  end
  assign fence_clear_busy = cmu_bcast.cbo_inval || probe_valid_i || |st_i.fence_clear_set
      || st_i.store_inv_defer;
  assign mshr_clear_all = cmu_bcast.cbo_inval || (L2Inclusive && probe_valid_i)
      || |st_i.fence_clear_set;
  always_ff @(posedge clock) begin
    if (reset) probe_ready_o <= 1'b0;
    else probe_ready_o <= probe_clearing;
  end

  logic [L1D_LINE_SIZE*XLEN-1:0] release_line_q;
  logic [L1D_LINE_SIZE-1:0] release_mask_q;
  logic release_has_data_q;
  logic [XLEN-1:0] release_line_addr_q;
  localparam int BeatWords = `RAPT_MEM_DATA_W / XLEN;
  logic [L1D_LINE_LEN-1:0] release_word_q;

  assign release_clearing = wb_state == WB_RELEASE_CLEAR;
  assign line_clearing = release_clearing || probe_clearing || local_cbo_line_clear || target_clear;
  // Read the candidate tag in parallel with deciding whether a store
  // needs maintenance. Only an actual probe or target can consume it.
  assign line_clear_set = release_clearing ? wb_set
      : local_cbo_line_clear ? cbo_addr[L1dLineOffset+:L1D_LEN]
      : probe_valid_i ? probe_set : target_addr[L1dLineOffset+:L1D_LEN];
  assign line_clear_tag = release_clearing
      ? release_line_addr_q[L1dLineOffset+L1D_LEN+:L1dTagW]
      : local_cbo_line_clear ? cbo_addr[L1dLineOffset+L1D_LEN+:L1dTagW]
      : probe_valid_i ? probe_tag : target_addr[L1dLineOffset+L1D_LEN+:L1dTagW];
  assign mshr_evict_valid = release_clearing || (!L2Inclusive && probe_valid_i)
      || local_cbo_line_clear || target_clear;
  assign mshr_evict_addr = XLEN'({line_clear_tag, line_clear_set, {L1dLineOffset{1'b0}}});

  assign wb_store_hold = L2Inclusive ? wb_busy : wb_store_match;
  assign wb_target_hold = L2Inclusive ? wb_busy : wb_target_match;

  wire wb_store_lookup = l1d_is_idle && req_i.wvalid && !tag_probe_fill;
  wire wb_store_probe = wb_store_lookup && st_i.store_allocate && !st_i.store_to_mshr;
  assign store_fill_window = MergeStores && l1d_is_ld_a && !mshr_eligible
      && (load_mshr_store_match || (!cacheable_r && req_i.ordered && store_mshr_pending));
  wire wb_load_lookup = l1d_is_ld_a && !store_fill_window;
  wire wb_fill_probe = tag_probe_fill && mshr_fill_valid
      && (l1d_is_idle || l1d_is_ld_check || store_fill_window);
  wire [L1D_LEN-1:0] wb_probe_set = (probe_dirty_request || target_dirty_request) ? line_clear_set
      : wb_load_lookup ? addr_idx : tag_store_idx;
  wire [L1dWayW-1:0] wb_probe_way = (probe_dirty_request || target_dirty_request)
      ? probe_dirty_selected_way
      : wb_load_lookup ? ld_fill_way : store_fill_way;
  assign wb_fill_victim = wb_fill_probe && (L2Release
      ? (|wb_valid_words && wb_tag != mshr_fill_tag) : wb_dirty_any);
  wire wb_fill_capture = wb_fill_victim && (L2Inclusive || wb_capture_ready || store_fill_window);
  assign wb_store_victim = wb_store_probe && !hit_w
      && (L2Release ? |wb_valid_words : wb_dirty_any) && wb_tag != waddr_tag;
  assign store_resident_dirty = wb_store_lookup && st_i.store_to_mshr && !store_mshr_match
      && wb_dirty_any && wb_tag == waddr_tag;

  wire wb_global_compat_store = req_i.wvalid
      && ((!cacheable_w && rapt_pkg::addr_cacheable(req_i.waddr))
          || (req_i.wzero && !st_i.local_zero));
  wire wb_global_compat_load = l1d_is_ld_a && !ld_i.load_perm_denied_q
      && (!cacheable_r || ld_i.atomic_lock);
  wire wb_global_pending = writeback_drain || |st_i.fence_clear_set
      || (!TargetedZero && req_i.wvalid && req_i.wzero && !st_i.local_zero)
      || (!TargetedCoherence && !L2Inclusive && cmu_bcast.cbo_inval)
      || (!TargetedCoherence
          && (writeback_cbo || ((coherent_request || ptw_inspect) && !pm_i.pte_resident)
              || coherent_write || wb_global_compat_store || wb_global_compat_load));
  assign wb_global_request = !probe_valid_i && wb_global_pending;
  assign target_cbo = TargetedCoherence && writeback_cbo && !cbo_done_q;
  assign target_store = req_i.wvalid
      && (!cacheable_w || (TargetedZero && req_i.wzero && !st_i.local_zero))
      && rapt_pkg::addr_cacheable(req_i.waddr);
  assign target_load = l1d_is_ld_a && !ld_i.load_perm_denied_q && !ld_i.vector_probe
      && ((!cacheable_r && req_i.ordered && rapt_pkg::addr_cacheable(ld_i.addr))
          || ld_i.atomic_lock);
  assign target_request = WriteBack && TargetedCoherence
      && (target_cbo || ptw_inspect || coherent_request || target_store || target_load);
  assign target_addr = target_cbo
      ? ({writeback_block, 6'b0} | (XLEN'(cbo_line_q) << L1dLineOffset))
      : ptw_inspect ? ptw_araddr : target_load ? ld_i.addr
      : coherent_request ? coherent_addr : req_i.waddr;
  assign target_invalidate = target_cbo ? writeback_cbo_invalidate
      : ptw_inspect ? 1'b0 : target_load ? !cacheable_r
      : !coherent_request && target_store;
  assign target_dirty_request = target_request && !probe_valid_i && |probe_dirty_way
      && !(pm_i.pte_resident && !target_cbo);
  assign target_clear = target_request && target_invalidate && !probe_valid_i
      && !(|probe_dirty_way) && wb_state == WB_IDLE && !wb_target_hold
      && !writeback_error && !st_i.l1d_update && !store_mshr_pending && !st_i.store_inv_pending_q
      && !mshr_busy && !(MergeStores && mshr_fill_owned);
  assign writeback_cbo_done = !WriteBack || (!TargetedCoherence ? writeback_idle : cbo_done_q);
  always_ff @(posedge clock) begin
    if (reset || !writeback_cbo) begin
      cbo_line_q <= '0;
      cbo_done_q <= 1'b0;
    end else if (target_cbo && !probe_valid_i && !(|probe_dirty_way)
        && wb_state == WB_IDLE && !wb_target_hold && !writeback_error && !st_i.l1d_update
        && !mshr_busy && !(MergeStores && mshr_fill_owned) && !store_mshr_pending
        && !st_i.store_inv_pending_q) begin
      if (cbo_line_q == CboLineBits'(CboLines - 1)) cbo_done_q <= 1'b1;
      else cbo_line_q <= cbo_line_q + 1'b1;
    end
  end

  wire load_victim_same_line = load_victim_tag == addr_tag;
  assign load_victim_request = l1d_is_ld_a && !ld_i.load_perm_denied_q && !ld_i.vector_probe
      && cacheable_r && !(|load_way_hit) && !store_fill_window
      && (L2Release ? load_victim_valid : load_victim_dirty)
      && ((MergeStores && mshr_eligible) ? load_victim_same_line
          : (ld_i.line_read_request || !load_victim_same_line));
  assign wb_victim_request = load_victim_request;
  wire ordinary_request = wb_global_pending || target_dirty_request || wb_victim_request
      || wb_store_victim || store_resident_dirty || wb_fill_capture;
  assign wb_drain_request = probe_valid_i ? probe_dirty_request : ordinary_request;
  wire wb_global_dirty = wb_global_request && dirty_any;

  wire release_victim = L2Release && (wb_victim_request || wb_store_victim || wb_fill_victim);
  wire capture_available = wb_state == WB_IDLE && !st_i.l1d_update
      && (wb_capture_ready || release_victim) && !st_i.local_store_ready;
  wire local_bus_available =
      !st_i.lsu_bus_write_pending_q && !req_i.bus_posted_busy && !l1d_is_ld_d;
  wire ordinary_state = l1d_is_idle || l1d_is_ld_a || l1d_is_ptwait || l1d_is_ld_check;
  logic ordinary_reserved_q;
  assign dma_busy_o = WriteBack && (store_mshr_pending || wb_busy || wb_state != WB_IDLE
      || st_i.l1d_update || ordinary_reserved_q);
  // On the local bus a hit update requires a pending write. Exclude it
  // with the registered pending bit, keeping bus ready off the L2 request.
  wire ordinary_base = (!dma_hold_i || store_mshr_pending || ordinary_reserved_q)
      && capture_available && ordinary_state
      && (L2Inclusive ? req_i.bus_idle && !st_i.bus_store_hit_update : local_bus_available)
      && ordinary_request && (dirty_any || release_victim);
  wire ordinary_candidate = ordinary_base && !probe_window_i;
  always_ff @(posedge clock) begin
    ordinary_reserved_q <= !reset && !probe_valid_i
        && (ordinary_candidate || (L2Inclusive && ordinary_reserved_q && ordinary_base));
  end
  wire ordinary_start = ordinary_candidate && (!L2Inclusive || ordinary_reserved_q);
  wire probe_start = capture_available && !st_i.bus_store_hit_update
      && probe_dirty_request && !wb_busy
      && (L2Inclusive || dma_hold_i || local_bus_available) && (dirty_any || release_victim);
  wire wb_start = probe_valid_i ? probe_start : ordinary_start;
  wire ordinary_pending = L2Inclusive ? ordinary_reserved_q : ordinary_start;
  assign writeback_bus_pending_o = WriteBack && !probe_valid_i
      && (ordinary_pending || (wb_state != WB_IDLE && !wb_probe_mode) || wb_busy);

  wire wb_queue_busy = (wb_busy && (L2Inclusive || probe_valid_i || wb_global_request
      || (l1d_is_ld_a && !cacheable_r && req_i.ordered)))
      || (target_request && wb_target_hold);
  wire wb_queue_hold = wb_queue_busy
      || (l1d_is_ld_a && wb_read_match && (!mshr_eligible || mshr_buffered || |load_way_hit));
  wire probe_hold = WriteBack && ((dirty_any && wb_drain_request)
      || wb_queue_hold
      || target_dirty_request
      || wb_state != WB_IDLE || writeback_error);
  assign dirty_update_pending = WriteBack && st_i.update_dirty && st_i.l1d_update;
  assign probe_wb_hold = probe_hold || dirty_update_pending;
  wire wb_probe_dirty_hold = probe_valid_i && (probe_dirty_request || target_request);
  wire wb_ordinary_dirty_hold = WriteBack && dirty_any
      && (wb_probe_dirty_hold || wb_global_pending || wb_victim_request
          || wb_store_victim || store_resident_dirty || wb_fill_capture);
  assign ownership_hold = probe_hold || wb_ordinary_dirty_hold
      || (WriteBack && L2Release && (wb_victim_request || wb_store_victim || wb_fill_victim));
  assign wb_hold = ownership_hold || dirty_update_pending;
  assign load_miss_wb_hold = WriteBack
      && ((dirty_any
              && (wb_probe_dirty_hold || wb_global_pending || load_victim_request
                  || wb_fill_capture))
          || wb_queue_hold
          || target_dirty_request
          || wb_state != WB_IDLE || writeback_error
          || (st_i.update_dirty && st_i.l1d_update)
          || (L2Release && (load_victim_request || wb_fill_victim)));
  // A tag hit implies LD_A and a matching way. A queued victim at this
  // address always blocks the hit, independently of the MSHR lookup.
  assign load_hit_wb_hold = WriteBack
      && ((dirty_any && (wb_probe_dirty_hold || wb_global_pending))
          || wb_queue_busy || wb_read_match
          || target_dirty_request
          || wb_state != WB_IDLE || writeback_error
          || (st_i.update_dirty && st_i.l1d_update));
  `RAPT_SVA_IMPLY(clock, reset, L1D_LOAD_HOLD_EQUIVALENT, l1d_is_ld_a, load_miss_wb_hold == wb_hold)
  `RAPT_SVA_IMPLY(clock, reset, L1D_HIT_QUEUE_HOLD, ld_i.tag_hit,
                  wb_queue_hold == (wb_queue_busy || wb_read_match))

  assign writeback_idle = (!WriteBack || (!dirty_any && !wb_busy && wb_state == WB_IDLE
      && !writeback_error && !st_i.l1d_update && !store_mshr_pending)) && !req_i.bus_posted_busy;
  wire coherent_target_clean = !TargetedCoherence ? (!dirty_any || pm_i.pte_resident)
      : (coherent_request && !ptw_inspect && !target_cbo && !probe_valid_i
          && (!(|probe_dirty_way) || pm_i.pte_resident));
  wire iptw_port_free = l1d_is_idle && !ptw_busy;
  assign coherent_ready = coherent_request && iptw_port_free && !st_i.l1d_update
      && !st_i.lsu_bus_write_pending_q
      && !store_mshr_pending && (!pm_i.pte_resident || pm_i.pte_ready)
      && (!WriteBack || (coherent_target_clean && !wb_busy && wb_state == WB_IDLE
          && !writeback_error));

  assign release_valid_o = wb_state == WB_RELEASE_SEND;
  assign release_addr_o = release_line_addr_q | (XLEN'(release_word_q) << L1dOffsetBits);
  assign release_data_o = release_line_q[release_word_q*XLEN+:`RAPT_MEM_DATA_W];
  assign release_has_data_o = release_has_data_q;
  `RAPT_SVA_IMPLY(clock, reset, L1D_RELEASE_HAS_DATA, release_valid_o,
                  release_has_data_q == (|release_mask_q))
  assign release_mask_o = release_mask_q[release_word_q+:BeatWords];
  assign release_last_o = !release_has_data_o
      || release_word_q == L1D_LINE_LEN'(L1D_LINE_SIZE - BeatWords);

  logic store_lost_q;
  always_ff @(posedge clock) begin
    store_lost_q <= !reset && (store_lost_q || (mshr_fill_ready && mshr_fill_store_lost));
  end
  assign writeback_error = writeback_failed || store_lost_q;

  always_ff @(posedge clock) begin
    if (reset) begin
      wb_state <= WB_IDLE;
      wb_targeted <= 1'b0;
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
        WB_READ: if (!(st_i.l1d_update && st_i.l1d_valid_u)) wb_state <= WB_CAPTURE;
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
          else release_word_q <= release_word_q + L1D_LINE_LEN'(BeatWords);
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

  // Drive output interface.
  assign wb_o.wb_state = wb_state;
  assign wb_o.wb_set = wb_set;
  assign wb_o.wb_way = wb_way;
  assign wb_o.wb_targeted = wb_targeted;
  assign wb_o.wb_probe_mode = wb_probe_mode;
  assign wb_o.wb_release_mode = wb_release_mode;
  assign wb_o.release_clearing = release_clearing;
  assign wb_o.line_clearing = line_clearing;
  assign wb_o.line_clear_set = line_clear_set;
  assign wb_o.line_clear_tag = line_clear_tag;
  assign wb_o.mshr_evict_valid = mshr_evict_valid;
  assign wb_o.mshr_evict_addr = mshr_evict_addr;
  assign wb_o.maintenance_set = maintenance_set;
  assign wb_o.fence_clear_busy = fence_clear_busy;
  assign wb_o.mshr_clear_all = mshr_clear_all;
  assign wb_o.probe_set = probe_set;
  assign wb_o.probe_tag = probe_tag;
  assign wb_o.probe_dirty_request = probe_dirty_request;
  assign wb_o.local_cbo_line_clear = local_cbo_line_clear;
  assign wb_o.target_cbo = target_cbo;
  assign wb_o.target_store = target_store;
  assign wb_o.target_load = target_load;
  assign wb_o.target_request = target_request;
  assign wb_o.target_addr = target_addr;
  assign wb_o.target_clear = target_clear;
  assign wb_o.wb_global_request = wb_global_request;
  assign wb_o.wb_drain_request = wb_drain_request;
  assign wb_o.wb_victim_request = wb_victim_request;
  assign wb_o.load_victim_request = load_victim_request;
  assign wb_o.wb_store_victim = wb_store_victim;
  assign wb_o.store_resident_dirty = store_resident_dirty;
  assign wb_o.wb_fill_victim = wb_fill_victim;
  assign wb_o.store_fill_window = store_fill_window;
  assign wb_o.wb_store_hold = wb_store_hold;
  assign wb_o.wb_target_hold = wb_target_hold;
  assign wb_o.wb_hold = wb_hold;
  assign wb_o.ownership_hold = ownership_hold;
  assign wb_o.load_miss_wb_hold = load_miss_wb_hold;
  assign wb_o.load_hit_wb_hold = load_hit_wb_hold;
  assign wb_o.dirty_update_pending = dirty_update_pending;
  assign wb_o.writeback_error = writeback_error;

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
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_LOCAL_STORE_OWNED, WriteBack && st_i.local_store_ready,
                  !bus_wvalid || wb_valid)
  `RAPT_SVA_IMPLY(clock, reset, L1D_WB_STARTS_IDLE, WriteBack && $past(wb_state == WB_IDLE)
                  && wb_state != WB_IDLE, wb_probe_mode || $past
                  (req_i.bus_idle || (!L2Inclusive && !st_i.lsu_bus_write_pending_q)))
  `RAPT_SVA_NEXT(clock, reset, L1D_WB_CAPTURE_LINE_VALID,
                 WriteBack && wb_state == WB_CAPTURE && !wb_line_valid, wb_state == WB_CAPTURE)
  `RAPT_SVA(clock, reset, L1D_TARGET_CLEAR_NO_FILL_DEADLOCK,
            !(target_clear && MergeStores && mshr_fill_owned))
  `RAPT_SVA(clock, reset, L1D_TARGET_CLEAR_NO_MSHR_BUSY_DEADLOCK, !(target_clear && mshr_busy))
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
`else
  assert property (@(posedge clock) disable iff (reset)
    (WriteBack && wb_state == WB_SCAN && !dirty_any) |=> wb_state == WB_IDLE);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && writeback_idle |-> !dirty_any && !wb_busy && wb_state == WB_IDLE
      && !writeback_error);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && coherent_ready |-> !wb_busy && wb_state == WB_IDLE
      && l1d_is_idle && !ptw_busy);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && writeback_failed |-> wb_busy && !wb_valid && !writeback_idle
      && !coherent_ready);
  assert property (@(posedge clock) disable iff (reset)
    WriteBack && st_i.local_store_ready |-> !bus_wvalid || wb_valid);
  assert property (@(posedge clock) disable iff (reset) WriteBack && $past(
      wb_state == WB_IDLE
  ) && wb_state != WB_IDLE |-> wb_probe_mode || $past(
      req_i.bus_idle || (!L2Inclusive && !st_i.lsu_bus_write_pending_q)
  ));
`endif
`endif
endmodule
