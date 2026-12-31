/**
 * rapt_l2 -- L2 unified cache (AXI4-slave on CPU side, AXI4-master on
 * memory side).
 *
 * Sits inside `rapt_l2_subsystem`, behind that block's AXI master:
 *
 *   core --l2_client_if--> rapt_axi_master --> rapt_l2 --> rapt_axi_r_buffer --> router
 *
 * Both AXI ports are AXI4. When `RAPT_L2_EN` is not defined the module
 * collapses to a transparent passthrough.
 *
 * Submodules coordinated by this top-level module:
 *   * g_boom_directory.u_directory      : 8-way SRAM directory
 *   * g_boom_banked_store.u_data_array  : 4-bank data array
 *   * u_dir_arb                         : directory/bank arbitration & legacy tags
 *   * u_read_ctrl                       : foreground read/miss/evict/bypass/prefetch
 *   * u_mshr_engine                     : non-blocking MSHRs, secondary lists, SourceD
 *   * u_write_ctrl                      : write buffer, Put FIFO, bursts & forward journal
 *   * u_cbo_ctrl                        : CBO invalidation bitmaps & scan/writeback FSM
 *   * u_release_ctrl                    : L1D SinkC Release buffer & controller
 */
`include "rapt.svh"
`include "rapt_soc.svh"
`include "rapt_soc_if.svh"

/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2 #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int DataW = `RAPT_MEM_DATA_W,
    parameter int ID_W = 4,
    parameter int L2_LEN = `RAPT_L2_LEN,
    // Configured in architectural words, indexed here in memory beats.
    parameter int L2_LINE_LEN = `RAPT_L2_LINE_LEN - $clog2(DataW / XLEN),
    parameter int L2_N_WAYS = `RAPT_L2_N_WAYS,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter bit Inclusive = 1'b1,
    parameter int BoomNormalMshrs = `RAPT_L2_NORMAL_MSHRS
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input clock,
    input reset,
    input logic cbo_inval_i,
    input logic [XLEN-1:6] cbo_block_i,
    output logic probe_valid_o,
    output logic [XLEN-1:0] probe_addr_o,
    input logic probe_ready_i,
    input logic probe_release_valid_i,
    input logic [XLEN-1:0] probe_release_addr_i,
    input logic [XLEN-1:0] probe_release_data_i,
    output logic probe_release_ready_o,
    input logic release_valid_i,
    input logic [XLEN-1:0] release_addr_i,
    input logic [DataW-1:0] release_data_i,
    input logic release_has_data_i,
    input logic [DataW/XLEN-1:0] release_mask_i,
    input logic release_last_i,
    output logic release_ready_o,
    output logic release_ack_o,
    input logic l1d_writeback_pending_i,
    output logic probe_window_o,
    axi4_if.slave  axi_s,
    axi4_if.master axi_m
);
`ifdef RAPT_L2_EN
  `define RAPT_L2_ACTIVE
`endif

`ifndef RAPT_L2_ACTIVE
  assign probe_valid_o = 1'b0, probe_addr_o = '0, probe_release_ready_o = 1'b0;
  assign release_ready_o = 1'b0, release_ack_o = 1'b0, probe_window_o = 1'b0;
  assign axi_m.arvalid = axi_s.arvalid, axi_m.araddr = axi_s.araddr, axi_m.arid = axi_s.arid;
  assign axi_m.arlen = axi_s.arlen, axi_m.arsize = axi_s.arsize, axi_m.arburst = axi_s.arburst;
  assign axi_m.arcache = axi_s.arcache, axi_s.arready = axi_m.arready;
  assign axi_s.rvalid = axi_m.rvalid, axi_s.rdata = axi_m.rdata, axi_s.rid = axi_m.rid;
  assign axi_s.rresp = axi_m.rresp, axi_s.rlast = axi_m.rlast, axi_m.rready = axi_s.rready;
  assign axi_m.awvalid = axi_s.awvalid, axi_m.awaddr = axi_s.awaddr, axi_m.awid = axi_s.awid;
  assign axi_m.awlen = axi_s.awlen, axi_m.awsize = axi_s.awsize, axi_m.awburst = axi_s.awburst;
  assign axi_m.awcache = axi_s.awcache, axi_s.awready = axi_m.awready;
  assign axi_m.wvalid = axi_s.wvalid, axi_m.wdata = axi_s.wdata, axi_m.wstrb = axi_s.wstrb;
  assign axi_m.wlast = axi_s.wlast, axi_s.wready = axi_m.wready;
  assign axi_s.bvalid = axi_m.bvalid, axi_s.bid = axi_m.bid, axi_s.bresp = axi_m.bresp;
  assign axi_m.bready = axi_s.bready;
`else
  localparam int LineSize = 1 << L2_LINE_LEN;
  localparam int NSets = 1 << L2_LEN;
  localparam bit BulkSetClear = L2_N_WAYS * (NSets + 1) <= 4000;
  localparam int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS);
  localparam bit BoomBankedStore = L2_N_WAYS == 8 && (L2_LEN == 9 || L2_LEN == 10)
                                && (LineSize * DataW == 512) && (XLEN == 32 || XLEN == 64);
  localparam bit WaysPowerOfTwo = (L2_N_WAYS & (L2_N_WAYS - 1)) == 0;
  if (L2_N_WAYS < 1 || L2_N_WAYS > 1024 || !WaysPowerOfTwo) begin : g_invalid_ways
    $error("L2 ways must be a power of two between 1 and 1024");
  end
  localparam int WordBytes = DataW / 8;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int ReadWrapBits = $clog2(16 * WordBytes);
  localparam int IndexBits = L2_LEN;
  localparam int TagBits = BoomBankedStore ? 18 : PADDR_BITS - IndexBits - OffsetBits;
  if (PADDR_BITS > XLEN || PADDR_BITS <= IndexBits + OffsetBits) begin : g_invalid_paddr_width
    $error("L2 physical address width must fit its request and cache geometry");
  end
  for (genvar r = 0; r < rapt_pkg::PmaRegionCount; r++) begin : g_pma_tag_capacity
    if (BoomBankedStore && rapt_pkg::PmaRegions[r].enabled
        && rapt_pkg::PmaRegions[r].attrs.cacheable
        && ((rapt_pkg::PmaRegions[r].end_addr - 64'd1)
            >> (TagBits + IndexBits + OffsetBits)) != 0) begin : g_invalid
      $error("BOOM L2 tag capacity does not cover a cacheable PMA region");
      RAPT_BOOM_L2_TAG_TOO_NARROW_FOR_CACHEABLE_PMA invalid_tag_capacity ();
    end
  end
  localparam int ByteOffsetBits = $clog2(WordBytes);
  localparam int WordOffsetLsb = ByteOffsetBits;
  localparam int WordOffsetMsb = ByteOffsetBits + L2_LINE_LEN - 1;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;
  localparam int ForwardLogAddrBits = TagLsb + TagBits;
  // Normal slot IDs occupy three bits in the controller buses. The
  // scheduler also addresses the dedicated BC and C contexts.
  if (BoomBankedStore && (BoomNormalMshrs < 3 || BoomNormalMshrs > 8)) begin : g_invalid_mshrs
    $error("L2 requires 3 to 8 normal MSHRs");
  end
  localparam int BoomMshrs = BoomNormalMshrs + 2;
  localparam int SecondaryPayloadBits = XLEN + ID_W + 18;
  localparam int WbufDepth = BoomBankedStore ? `RAPT_L2_WBUF_DEPTH : 2;
  localparam int WbufPtrW = $clog2(WbufDepth);
  localparam int WbufCntW = $clog2(WbufDepth + 1);
  localparam int SArBusW = XLEN + ID_W + 19;
  localparam int SAwwBusW = XLEN + DataW + WordBytes + ID_W + 20;
  localparam int DirResBusW = WayBits + TagBits + 6;
  localparam int DirLkpBusW = WayBits + TagBits + 5;
  localparam int DirWrBusW = L2_LEN + WayBits + TagBits + 6;
  localparam int RReqBusW = XLEN + ID_W + ReadWrapBits + 2 * L2_LINE_LEN + 24;
  localparam int RsRBusW = DataW + ID_W + 5;
  localparam int InstallBusW = 2 * L2_LEN + TagBits + WayBits + 4;
  localparam int VictimBusW = WayBits + TagBits + L2_LINE_LEN + 2;
  localparam int MArBusW = XLEN + ID_W + 18;
  localparam int MsRetireBusW = XLEN + DataW + ID_W + ReadWrapBits + 19;
  localparam int MsSourceBusW = DataW + ID_W + L2_LEN + WayBits + L2_LINE_LEN + 15;
  localparam int MsMetaBusW = XLEN + ID_W + L2_LEN + 2 * WayBits + TagBits + 5;
  localparam int MWrBusW = XLEN + DataW + WordBytes + ID_W + 20;
  localparam int DrainBusW = XLEN + DataW + WordBytes + ID_W + WayBits + TagBits + 9;
  localparam int BurstBusW = 2 * XLEN + ID_W + WayBits + TagBits + L2_LINE_LEN + 20;
  localparam int FwdBusW = ForwardLogAddrBits + 3 * WayBits + DataW + WordBytes + 25;
  localparam int BankPortBusW = 3 * L2_LEN + 3 * WayBits + 3 * L2_LINE_LEN + 5;
  localparam int MsCtrlBusW = 44;
  localparam int WStatBusW = XLEN + WayBits + ID_W + 17;
  localparam int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19;
  localparam int CboBusW = 2 * L2_LEN + WayBits + L2_LINE_LEN + 50;

  typedef enum logic [2:0] {
    F_IDLE,
    F_FETCH,
    F_PROBE,
    F_APPLY,
    F_DONE
  } forward_replay_state_t;
  typedef enum logic [1:0] {
    REL_IDLE,
    REL_LOOKUP,
    REL_DATA,
    REL_DIRECTORY
  } release_state_t;
  typedef enum logic [3:0] {
    C_IDLE,
    C_SCAN,
    C_SCAN_RESULT,
    C_PICK,
    C_PROBE,
    C_AW,
    C_READ,
    C_W,
    C_B,
    C_CLEAR,
    C_ERROR,
    C_SELECT
  } cbo_state_t;
  typedef enum logic [1:0] {
    W_IDLE,
    W_AW,
    W_W,
    W_B
  } state_w_t;
  typedef struct packed {
    logic dirty;
    logic [1:0] state;
    logic client;
    logic [17:0] tag;
  } cbo_entry_t;
  typedef enum logic [4:0] {
    R_IDLE,
    R_HIT,
    R_HIT_DATA,
    R_HIT_PROBE,
    R_HIT_PROBE_COMMIT,
    R_MISS_INVALIDATE,
    R_MISS_AR,
    R_MISS_R,
    R_STORE_MERGE_READ,
    R_STORE_MERGE_LATCH,
    R_STORE_MERGE_WRITE,
    R_INSTALL_WAIT,
    R_INSTALL_READ,
    R_MSHR_EARLY_INSTALL,
    R_ERROR,
    R_BYPASS_WAIT,
    R_BYPASS_AR,
    R_BYPASS_R,
    R_EVICT_AW,
    R_EVICT_PROBE,
    R_EVICT_READ,
    R_EVICT_W,
    R_EVICT_B,
    R_STORE_DONE,
    R_STORE_ERROR,
    R_BURST_HIT_READ,
    R_BURST_HIT_MERGE,
    R_BURST_PUT_WRITE,
    R_BURST_DONE,
    R_BURST_ERROR
  } state_r_t;

  function automatic logic cacheable(input logic [XLEN-1:0] a);
    logic [XLEN-1:0] physical;
    physical = rapt_pkg::canonical_addr(a);
    return rapt_pkg::addr_upper_valid(
        a
    ) && (!BoomBankedStore || (64'(physical) >> (TagLsb + TagBits)) == '0) &&
        (rapt_pkg::addr_in_pmem(
        a
    ) || (rapt_pkg::PmemBytes < 64'h80000000 && physical >= XLEN'('ha0000000) &&
          physical < XLEN'('ha2000000)));
  endfunction
  function automatic logic cacheable_line(input logic [XLEN-1:0] a);
    return cacheable(a) && cacheable(a | XLEN'((1 << OffsetBits) - 1));
  endfunction
  function automatic logic source_read_shape(input logic [XLEN-1:0] addr, input logic [7:0] len,
                                             input logic [2:0] size, input logic [1:0] burst);
    logic wrap_valid;
    wrap_valid = (len == 8'd1 || len == 8'd3 || len == 8'd7 || len == 8'd15)
        && ((int'(len) + 1) << int'(size)) <= (1 << OffsetBits)
        && (int'(addr[OffsetBits-1:0]) & ((1 << int'(size)) - 1)) == 0;
    return size <= 3'($clog2(
        WordBytes
    )) && (burst == 2'b00 || burst == 2'b01 || (burst == 2'b10 && wrap_valid)) &&
        (burst != 2'b01 ||
         int'(addr[OffsetBits-1:0]) + (int'(len) << int'(size)) < (1 << OffsetBits));
  endfunction

  // Top-level state and probe-visible wires.
  state_r_t rs, rs_parent;
  state_w_t ws;
  cbo_state_t cbo_state;
  release_state_t release_state;
  forward_replay_state_t forward_replay_state;
  cbo_entry_t cbo_entry;
  logic [4:0] rs_raw, rs_parent_raw;
  logic [3:0] cbo_state_raw;
  logic [2:0] forward_replay_state_raw;
  logic [1:0] ws_raw, release_state_raw;
  assign rs = state_r_t'(rs_raw);
  assign rs_parent = state_r_t'(rs_parent_raw);
  assign ws = state_w_t'(ws_raw);
  assign cbo_state = cbo_state_t'(cbo_state_raw);
  assign release_state = release_state_t'(release_state_raw);
  assign forward_replay_state = forward_replay_state_t'(forward_replay_state_raw);

  // Directory, SRAM, and bank wires.
  logic [DataW-1:0] line_data_r[L2_N_WAYS][LineSize];
  logic [15:0] victim_lfsr;
  logic [L2_N_WAYS*22-1:0] dir_scan_entries;
  logic dir_ready, dir_read_ready, dir_result_valid, dir_result_hit, dir_result_dirty;
  logic dir_result_clients, dir_scan_ready, dir_scan_result_valid, dir_read_valid;
  logic dir_write_valid, dir_write_ready, dir_clear_valid, dir_clear_ready;
  logic dir_write_clients, dir_write_dirty, dir_lookup_hold_valid, dir_lookup_hit;
  logic dir_lookup_dirty, dir_lookup_clients, dir_client_mark, hit_probe_commit;
  logic burst_direct_commit, dir_demand_read_valid, dir_result_for_aw_q;
  logic dir_result_for_error_q, dir_result_for_burst_q;
  logic [WayBits-1:0] dir_result_way, dir_write_way, dir_lookup_way;
  logic [TagBits-1:0] dir_result_tag, dir_read_tag, dir_write_tag, dir_lookup_tag;
  logic [IndexBits-1:0] dir_read_set, dir_write_set, dir_clear_set;
  logic [1:0] dir_result_state, dir_write_state, dir_lookup_state;
  logic [WbufPtrW-1:0] dir_aw_slot_q;
  logic boom_bank_read_ready, boom_bank_read_result_valid, boom_bank_sourcec_ready;
  logic boom_bank_sinkd_ready, boom_bank_line_busy, bank_write_word_ready;
  logic l2_sram_wblock, legacy_sram_stale, blocking_refill_streamed, bank_sinkd_valid;
  logic w_cache_word_write, bank_priority_word_valid, burst_put_word_valid;
  logic store_merge_word_valid, bank_write_word_valid, stream_put_conflict, stream_hit;
  logic evict_next_read, legacy_w_hit, legacy_error_hit;
  logic [DataW-1:0] boom_bank_sourcec_word;
  logic [IndexBits-1:0] bank_sinkd_set, bank_priority_set, bank_write_set;
  logic [WayBits-1:0] bank_sinkd_way, bank_priority_way, bank_write_way;
  logic [WayBits-1:0] legacy_w_hit_way, legacy_error_way;
  logic [L2_LINE_LEN-1:0] bank_sinkd_word, bank_priority_word, bank_write_word, evict_read_word;
  logic [2:0] bank_sinkd_chunk, stream_next_chunk;

  // CBO & Release wires.
  logic cbo_busy, cbo_candidate, cbo_apply, cbo_scan_valid, cbo_exact_invalidate;
  logic cbo_active_broad;
  logic [IndexBits-1:0] cbo_active_set, cbo_clear_set;
  logic [17:0] cbo_active_tag;
  logic [WayBits-1:0] cbo_way;
  logic [L2_LINE_LEN-1:0] cbo_word;
  logic [NSets-1:0] cbo_pending, cbo_mask;
  logic release_pending, release_head_valid, release_head_complete, release_head_has_data;
  logic release_dir_dirty_q, release_nested_q, release_nested_candidate, release_nested_retry;
  logic release_lookup_fire, release_word_request, release_word_fire, release_dir_write_fire;
  logic [XLEN-1:0] release_head_addr;
  logic [DataW-1:0] release_head_data;
  logic [L2_LINE_LEN-1:0] release_word;
  logic [WayBits-1:0] release_way_q;
  logic [1:0] release_dir_state_q;
  logic [2:0] release_nested_slot_q;

  // Read-controller & prefetcher wires.
  logic evict_valid, hit_valid, victim_dirty_q, victim_clients_q, r_up_done, r_store_fill;
  logic r_burst_fill, r_prefetch_q, r_client_marked, r_hit_q, r_selected_resident;
  logic hit_capture_addr_valid, hit_capture_len_valid, r_idle_ar_take, rs_rvalid, rs_rlast;
  logic ms_response_secondary, cache_install, install_streamed, cache_install_dirty, wipe_done;
  logic pf_issue, ms_arready;
  logic [XLEN-1:0] r_addr, r_next_addr, hit_capture_addr, pf_addr_q;
  logic [DataW-1:0] r_store_merge_data, rs_rdata;
  logic [DataW-1:0] r_line_buf[LineSize];
  logic [ID_W-1:0] r_id, rs_rid, m_arid;
  logic [7:0] r_len, hit_capture_len;
  logic [2:0] r_size;
  logic [1:0] r_burst, r_resp, rs_rresp;
  logic [ReadWrapBits-1:0] r_wrap_mask;
  logic [3:0] r_cache;
  logic [L2_LINE_LEN-1:0] r_word, r_fill_cnt, evict_word;
  logic [WayBits-1:0] victim_way_q, r_selected_way, install_way, r_hit_way;
  logic [TagBits-1:0] victim_tag_q, install_tag;
  logic [IndexBits-1:0] install_idx, wipe_set;
  wire [IndexBits-1:0] r_idx_q = r_addr[IndexMsb:IndexLsb];

  // MSHR engine wires.
  logic ms_busy, ms_done_any, ms_free, ms_free_two, ms_ar_conflict, ms_id_conflict;
  logic ms_secondary_match, ms_secondary_accept, ms_secondary_request_ready;
  logic ms_secondary_stage_valid, ms_alloc_invalidate, ms_early_send, ms_late_response_issue;
  logic ms_late_response_active, ms_complete_valid, ms_direct_complete, ms_retire_valid;
  logic ms_secondary_send, ms_secondary_capture, ms_replay_pending, ms_replay_active;
  logic ms_replay_issue, ms_replay_use_metadata, ms_replay_meta_dirty, ms_replay_meta_clients;
  logic ms_complete_prefetch, ms_source_active, ms_source_read_request, ms_source_response_send;
  logic ms_source_primary_secondary, ms_sinkd_valid, ms_rready, ms_arvalid;
  logic ms_secondary_request_valid, ms_secondary_release_admit;
  logic [2:0] ms_free_slot, ms_early_slot, ms_late_response_slot, ms_response_slot;
  logic [2:0] ms_complete_slot, ms_collector_slot, ms_replay_slot, ms_source_chunk;
  logic [3*BoomMshrs-1:0] ms_secondary_queue_valid;
  logic [BoomMshrs-1:0] ms_secondary_schedule_onehot;
  logic [BoomNormalMshrs-1:0] ms_slot_valid, ms_slot_done;
  logic [1:0] ms_slot_resp[BoomNormalMshrs];
  logic [LineSize-1:0] ms_beat_valid[BoomNormalMshrs];
  logic [BoomNormalMshrs-1:0] ms_installed, ms_early_sent, ms_prefetch;
  logic [BoomNormalMshrs-1:0] ms_primary_secondary, ms_late_response_pending;
  logic [IndexBits-1:0] ms_set[BoomNormalMshrs];
  logic [XLEN-1:0] ms_line_addr[BoomNormalMshrs];
  logic [ID_W-1:0] ms_id[BoomNormalMshrs];
  logic [WayBits-1:0] ms_way[BoomNormalMshrs];
  logic [SecondaryPayloadBits-1:0] ms_secondary_reload_payload, ms_replay_payload;
  logic [TagBits-1:0] ms_replay_meta_tag;
  logic [1:0] ms_replay_meta_state, ms_arburst, ms_retire_burst, ms_retire_resp;
  logic [WayBits-1:0] ms_replay_way, ms_complete_way, ms_source_way, ms_sinkd_way;
  logic [IndexBits-1:0] ms_complete_set, ms_source_set, ms_sinkd_set;
  logic [XLEN-1:0] ms_complete_line_addr, ms_araddr, ms_retire_addr;
  logic [DataW-1:0] ms_source_data, ms_retire_data;
  logic [ID_W-1:0] ms_complete_id, ms_source_id, ms_arid, ms_retire_id;
  logic [7:0] ms_source_len, ms_arlen, ms_retire_len;
  logic [2:0] ms_arsize, ms_retire_size;
  logic [3:0] ms_arcache, ms_retire_cache;
  logic [L2_LINE_LEN-1:0] ms_source_read_word, ms_rbeat;
  logic [ReadWrapBits-1:0] ms_retire_wrap_mask;

  // Write/burst/forward controller wires.
  logic m_wr_awvalid, m_wr_wvalid, m_wr_wlast, drain_local_miss_ready, drain_lookup_dirty;
  logic drain_lookup_clients, w_hit_update, w_slot_lookup_clients, w_lookup_now, wbuf_w_pending;
  logic replay_aw, drain_group, drain_owned_hit;
  logic wbuf_busy_any, wbuf_nonlocal_any, forward_b_pending_any, ar_write_conflict;
  logic local_writes_only, any_write_in_flight, boom_queued_miss_or_unknown;
  logic forward_scalar_pending, aw_during_hit, dir_aw_read_fire, dir_burst_alloc_read_fire;
  logic burst_active, burst_allocate, burst_alloc_needs_read, burst_all_full, burst_segment_ready;
  logic burst_w_done, burst_direct_hit, burst_direct_hit_pop, burst_write_fire, burst_hit_update;
  logic burst_lookup_pending, burst_lookup_ready, burst_lookup_hit, burst_lookup_dirty;
  logic burst_lookup_clients, dir_burst_read_valid, forward_cache_pending;
  logic forward_replay_probe_request, forward_replay_request, forward_replay_commit;
  logic write_response_error, dir_error_pending, dir_error_lookup_request, dir_error_inv;
  logic forward_scalar_probe_request, forward_scalar_write_request, forward_scalar_commit;
  logic forward_scalar_release_preempt, forward_scalar_keep_client_unused;
  logic [XLEN-1:0] m_wr_awaddr, drain_addr, w_snoop_addr;
  logic [DataW-1:0] m_wr_wdata, drain_wdata, put_pop_data;
  logic [XLEN-1:0] burst_start, burst_addr;
  logic [DataW-1:0] forward_log_data;
  logic [DataW-1:0] burst_line_buf[LineSize];
  logic [WordBytes-1:0] m_wr_wstrb, drain_wstrb, put_pop_mask, forward_log_mask;
  logic [WordBytes-1:0] burst_mask_buf[LineSize];
  logic [ID_W-1:0] m_wr_awid, drain_id, w_slot_id, burst_id;
  logic [7:0] m_wr_awlen;
  logic [2:0] m_wr_awsize;
  logic [1:0] m_wr_awburst, drain_lookup_state, burst_lookup_state;
  logic [3:0] m_wr_awcache, drain_cache, burst_cache;
  logic [WbufPtrW-1:0] aw_wptr, d_rptr;
  logic [WbufCntW-1:0] b_count;
  logic [WayBits-1:0] drain_lookup_way, w_hit_way, burst_lookup_way, forward_log_way;
  logic [WayBits-1:0] error_lookup_way_q, dir_error_way;
  logic [TagBits-1:0] drain_lookup_tag, burst_lookup_tag;
  logic [L2_LINE_LEN-1:0] burst_fill_count;
  logic [8:0] forward_log_count;
  logic [ForwardLogAddrBits-1:0] forward_log_addr;
  logic dir_write_ready_unused;

  // Packed inter-module buses.
  wire [SArBusW-1:0] s_ar_bus = {
    axi_s.arvalid, axi_s.arready, axi_s.araddr, axi_s.arid, axi_s.arlen, axi_s.arsize,
    axi_s.arburst, axi_s.arcache
  };
  wire [SAwwBusW-1:0] s_aww_bus = {
    axi_s.awvalid, axi_s.awaddr, axi_s.awid, axi_s.awlen, axi_s.awsize, axi_s.awburst,
    axi_s.awcache, axi_s.wvalid, axi_s.wdata, axi_s.wstrb, axi_s.wlast
  };
  wire [DirResBusW-1:0] dir_res_bus = {
    dir_result_valid, dir_result_hit, dir_result_way, dir_result_tag, dir_result_state,
    dir_result_dirty, dir_result_clients
  };
  logic [DirLkpBusW-1:0] dir_lkp_bus;
  logic [DirWrBusW-1:0] dir_wr_bus;
  logic [RReqBusW-1:0] r_req_bus;
  logic [RsRBusW-1:0] rs_r_bus;
  logic [InstallBusW-1:0] install_bus;
  logic [VictimBusW-1:0] victim_bus;
  logic [MArBusW-1:0] ms_ar_bus, axi_m_ar_bus;
  logic [MsRetireBusW-1:0] ms_retire_bus;
  logic [MsSourceBusW-1:0] ms_source_bus;
  logic [MsMetaBusW-1:0] ms_meta_bus;
  logic [MWrBusW-1:0] m_wr_bus;
  logic [DrainBusW-1:0] drain_bus;
  logic [BurstBusW-1:0] burst_bus;
  logic [FwdBusW-1:0] fwd_bus;
  logic [BankPortBusW-1:0] bank_port_bus;
  logic [MsCtrlBusW-1:0] ms_ctrl_bus;
  logic [WStatBusW-1:0] w_stat_bus;
  logic [DataW/XLEN-1:0] release_head_mask;
  logic [RelBusW-1:0] rel_bus;
  logic [CboBusW-1:0] cbo_bus;

  assign {ms_busy, ms_done_any, ms_free, ms_free_two, ms_free_slot, ms_ar_conflict, ms_id_conflict,
          ms_secondary_match, ms_secondary_accept, ms_secondary_request_ready,
          ms_secondary_stage_valid, ms_alloc_invalidate, ms_early_send, ms_early_slot,
          ms_late_response_issue, ms_late_response_active, ms_late_response_slot, ms_response_slot,
          ms_complete_valid, ms_direct_complete, ms_complete_slot, ms_retire_valid,
          ms_collector_slot, ms_secondary_send, ms_secondary_capture, ms_replay_pending,
          ms_replay_active, ms_replay_issue, ms_replay_use_metadata, ms_replay_slot} = ms_ctrl_bus;
  assign {w_hit_update, w_hit_way, w_snoop_addr, w_slot_id, w_slot_lookup_clients, w_lookup_now,
          wbuf_w_pending, wbuf_busy_any, wbuf_nonlocal_any, forward_b_pending_any,
          ar_write_conflict, local_writes_only, any_write_in_flight, boom_queued_miss_or_unknown,
          forward_scalar_pending, aw_during_hit, dir_aw_read_fire, dir_burst_alloc_read_fire,
          burst_alloc_needs_read, dir_burst_read_valid} = w_stat_bus;
  assign {release_state_raw, release_pending, release_head_valid, release_head_complete,
          release_head_addr, release_head_data, release_head_has_data, release_word, release_way_q,
          release_dir_state_q, release_dir_dirty_q, release_nested_q, release_nested_slot_q,
          release_nested_candidate, release_nested_retry, release_lookup_fire,
          release_word_request, release_word_fire, release_dir_write_fire} = rel_bus;
  assign {cbo_state_raw, cbo_busy, cbo_candidate, cbo_apply, cbo_scan_valid, cbo_exact_invalidate,
          cbo_active_set, cbo_active_tag, cbo_active_broad, cbo_clear_set, cbo_way, cbo_word,
          cbo_entry} = cbo_bus;

  assign {dir_lookup_hit, dir_lookup_way, dir_lookup_tag, dir_lookup_state, dir_lookup_dirty,
          dir_lookup_clients} = dir_lkp_bus;
  assign {dir_write_valid, dir_write_ready_unused, dir_write_set, dir_write_way, dir_write_tag,
          dir_write_state, dir_write_clients, dir_write_dirty} = dir_wr_bus;
  assign {r_addr, r_id, r_len, r_size, r_burst, r_wrap_mask, r_cache, r_word, r_fill_cnt, r_resp,
          r_up_done, r_store_fill, r_burst_fill, r_prefetch_q, r_client_marked} = r_req_bus;
  assign {rs_rvalid, rs_rdata, rs_rlast, rs_rresp, rs_rid, ms_response_secondary} = rs_r_bus;
  assign {cache_install, install_streamed, cache_install_dirty, install_idx, install_tag,
          install_way, wipe_set, wipe_done} = install_bus;
  assign {victim_way_q, victim_tag_q, victim_dirty_q, victim_clients_q, evict_word} = victim_bus;
  logic [ID_W-1:0] outer_arid, outer_rid;
  assign {axi_m.arvalid, axi_m.araddr, outer_arid, axi_m.arlen, axi_m.arsize, axi_m.arburst,
          axi_m.arcache} = axi_m_ar_bus;
  if (BoomBankedStore && BoomNormalMshrs == 8) begin : g_refill_id
    // ID 7 belongs to the debug SBA. Use ID 8 on the wire for slot 7,
    // including a blocking miss that borrows its index. Direct reads and
    // store fills can use their own ID 8 only with the MSHRs drained.
    localparam logic [ID_W-1:0] SbaId = ID_W'(7);
    localparam logic [ID_W-1:0] RefillId = ID_W'(8);
    assign axi_m.arid = outer_arid == SbaId ? RefillId : outer_arid;
    assign outer_rid = axi_m.rid == RefillId && (ms_slot_valid[7] || m_arid == SbaId)
        ? SbaId : axi_m.rid;
    `RAPT_SVA_IMPLY(clock, reset, L2_REFILL_ID_EXCLUSIVE, axi_m.arvalid && outer_arid == RefillId,
                    !ms_slot_valid[7])
  end else begin : g_direct_id
    assign axi_m.arid = outer_arid;
    assign outer_rid = axi_m.rid;
  end
  assign {ms_retire_data, ms_retire_resp, ms_retire_addr, ms_retire_id, ms_retire_len,
          ms_retire_size, ms_retire_wrap_mask, ms_retire_burst, ms_retire_cache} = ms_retire_bus;
  assign {ms_source_active, ms_source_response_send, ms_source_data, ms_source_id, ms_source_len,
          ms_source_primary_secondary, ms_source_read_request, ms_source_set, ms_source_way,
          ms_source_chunk, ms_source_read_word} = ms_source_bus;
  assign {ms_replay_meta_tag, ms_replay_meta_state, ms_replay_meta_dirty, ms_replay_meta_clients,
          ms_replay_way, ms_complete_set, ms_complete_way, ms_complete_line_addr, ms_complete_id,
          ms_complete_prefetch} = ms_meta_bus;
  assign {m_wr_awvalid, m_wr_awaddr, m_wr_awid, m_wr_awlen, m_wr_awsize, m_wr_awburst,
          m_wr_awcache, m_wr_wvalid, m_wr_wdata, m_wr_wstrb, m_wr_wlast} = m_wr_bus;
  assign {drain_local_miss_ready, drain_addr, drain_id, drain_cache, drain_lookup_way,
          drain_lookup_tag, drain_lookup_state, drain_lookup_dirty, drain_lookup_clients,
          drain_wdata, drain_wstrb} = drain_bus;
  assign {burst_active, burst_allocate, burst_all_full, burst_segment_ready, burst_w_done,
          burst_direct_hit, burst_direct_hit_pop, burst_write_fire, burst_hit_update,
          burst_lookup_pending, burst_lookup_ready, burst_lookup_hit, burst_lookup_way,
          burst_lookup_tag, burst_lookup_state, burst_lookup_dirty, burst_lookup_clients,
          burst_start, burst_addr, burst_fill_count, burst_id, burst_cache} = burst_bus;
  assign {forward_replay_state_raw, forward_cache_pending, forward_log_count, forward_log_addr,
          forward_log_way, forward_log_data, forward_log_mask, forward_replay_probe_request,
          forward_replay_request, forward_replay_commit, error_lookup_way_q, write_response_error,
          dir_error_pending, dir_error_lookup_request, dir_error_way, dir_error_inv,
          forward_scalar_probe_request, forward_scalar_write_request, forward_scalar_commit,
          forward_scalar_release_preempt, forward_scalar_keep_client_unused} = fwd_bus;
  assign {bank_sinkd_valid, bank_sinkd_set, bank_sinkd_way, bank_sinkd_word,
          bank_priority_word_valid, bank_priority_set, bank_priority_way, bank_priority_word,
          burst_put_word_valid, store_merge_word_valid, bank_write_word_valid, bank_write_set,
          bank_write_way, bank_write_word} = bank_port_bus;

  // ---- Directory (8-way BOOM SRAM or legacy LFSR stub) ----
  if (BoomBankedStore) begin : g_boom_directory
    rapt_l2_directory #(
        .SetBits(IndexBits),
        .Ways(L2_N_WAYS),
        .TagBits(18),
        .ClientBits(1)
    ) u_directory (
        .sram_ctrl_i,
        .clock,
        .reset,
        .ready(dir_ready),
        .read_valid(dir_read_valid),
        .read_ready(dir_read_ready),
        .read_set(dir_read_set),
        .read_tag(18'(dir_read_tag)),
        .result_valid(dir_result_valid),
        .result_hit(dir_result_hit),
        .result_way(dir_result_way),
        .result_tag(dir_result_tag),
        .result_clients(dir_result_clients),
        .result_state(dir_result_state),
        .result_dirty(dir_result_dirty),
        .scan_valid(cbo_scan_valid),
        .scan_ready(dir_scan_ready),
        .scan_set(cbo_active_set),
        .scan_result_valid(dir_scan_result_valid),
        .scan_entries(dir_scan_entries),
        .clear_valid(dir_clear_valid),
        .clear_ready(dir_clear_ready),
        .clear_set(dir_clear_set),
        .write_valid(dir_write_valid),
        .write_ready(dir_write_ready),
        .write_set(dir_write_set),
        .write_way(dir_write_way),
        .write_tag(18'(dir_write_tag)),
        .write_clients(dir_write_clients),
        .write_state(dir_write_state),
        .write_dirty(dir_write_dirty)
    );
    assign victim_lfsr = '0;
  end else begin : g_legacy_directory
    assign dir_ready = 1'b1, dir_read_ready = 1'b1, dir_result_valid = 1'b0;
    assign dir_result_hit = 1'b0, dir_result_way = '0, dir_result_tag = '0;
    assign dir_result_clients = 1'b0, dir_result_state = '0, dir_result_dirty = 1'b0;
    assign dir_scan_ready = 1'b0, dir_scan_result_valid = 1'b0, dir_scan_entries = '0;
    assign dir_write_ready = 1'b1, dir_clear_ready = 1'b1;
    always_ff @(posedge clock) begin
      if (reset) victim_lfsr <= 16'h0001;
      else if ((axi_s.arvalid && axi_s.arready && cacheable_line(
              axi_s.araddr
          ) && |axi_s.arcache[3:2]) || (axi_s.awvalid && axi_s.awready && cacheable_line(
              axi_s.awaddr
          ) && |axi_s.awcache[3:2]))
        victim_lfsr <= {
          victim_lfsr[14:0], victim_lfsr[15] ^ victim_lfsr[13] ^ victim_lfsr[12] ^ victim_lfsr[10]
        };
    end
  end

  // ---- Data array (4-bank BOOM SRAM or legacy 1RW banks) ----
  wire ar_cache_lookup = cacheable_line(
      axi_s.araddr
  ) && (|axi_s.arcache[3:2] || (BoomBankedStore && axi_s.arcache[1:0] == 2'b11));
  generate
    if (BoomBankedStore) begin : g_boom_banked_store
      assign legacy_sram_stale = 1'b0;
      logic unused_source_c_result_valid;
      logic [511:0] read_line_data, install_line_data;
      localparam int ChunkW = DataW < 64 ? 64 : DataW;
      logic [ChunkW-1:0] priority_data, store_data, sink_d_data, source_c_data;
      logic [ChunkW/8-1:0] priority_mask, store_mask, sink_d_mask;
      wire bank_read = (rs == R_HIT && r_hit_q && !r_prefetch_q
                        || rs == R_INSTALL_READ || rs == R_STORE_MERGE_READ
                        || rs == R_BURST_HIT_READ
                        || (rs == R_BURST_HIT_MERGE && r_fill_cnt != L2_LINE_LEN'(LineSize - 1))
                        || cbo_state == C_READ || ms_source_read_request || stream_hit);
      if (DataW >= 64) begin : g_sourcec_native
        assign boom_bank_sourcec_word = source_c_data;
      end else begin : g_sourcec_32
        assign boom_bank_sourcec_word = evict_word[0] ? source_c_data[63:32] : source_c_data[31:0];
      end
      for (genvar beat = 0; beat < LineSize; beat++) begin : g_install_beat
        assign install_line_data[beat*DataW+:DataW] = r_burst_fill && burst_all_full
            ? burst_line_buf[beat] : r_line_buf[beat];
      end
      // A partial scalar group overlays only enabled bytes on the completed
      // refill (or on the owner data just returned by a probe).
      wire [DataW-1:0] burst_put_word = burst_all_full || r_store_fill
          ? burst_line_buf[r_fill_cnt] : r_line_buf[r_fill_cnt];
      wire [DataW-1:0] store_word = store_merge_word_valid ? r_store_merge_data
          : burst_put_word_valid ? burst_put_word
          : forward_replay_request ? forward_log_data
          : forward_scalar_write_request ? drain_wdata
          : burst_direct_hit ? put_pop_data : axi_s.wdata;
      wire [WordBytes-1:0] store_strobe = store_merge_word_valid ? '1
          : burst_put_word_valid ? (r_store_fill ? burst_mask_buf[r_fill_cnt] : '1)
          : forward_replay_request ? forward_log_mask
          : forward_scalar_write_request ? drain_wstrb
          : burst_direct_hit ? put_pop_mask : axi_s.wstrb;
      if (DataW >= 64) begin : g_native_store
        // Voluntary Release carries one dirty bit per architectural word.
        // Probe responses (also consumed by DMA) remain individual words.
        assign priority_data = release_word_fire ? release_head_data
            : {(DataW/XLEN){probe_release_data_i}};
        for (genvar lane = 0; lane < DataW / XLEN; lane++) begin : g_mask
          assign priority_mask[lane*8+:8] = {8{release_word_fire ? release_head_mask[lane]
              : (int'(probe_release_addr_i[3]) % (DataW/XLEN) == lane)}};
        end
        assign store_data = store_word, store_mask = store_strobe;
        assign sink_d_data = axi_m.rdata, sink_d_mask = '1;
      end else begin : g_32bit_store
        assign priority_data = release_word_fire ? {2{release_head_data}}
                                                 : {2{probe_release_data_i}};
        wire [3:0] word_mask = {4{!release_word_fire || release_head_mask[0]}};
        assign priority_mask = bank_priority_word[0] ? {word_mask, 4'b0} : {4'b0, word_mask};
        assign store_data = {2{store_word}};
        assign store_mask = bank_write_word[0] ? {store_strobe, 4'b0} : {4'b0, store_strobe};
        assign sink_d_data = {2{axi_m.rdata}};
        assign sink_d_mask = bank_sinkd_word[0] ? 8'hf0 : 8'h0f;
      end
      rapt_l2_data_array #(
          .ChunkW(ChunkW),
          .SetBits(IndexBits)
      ) u_data_array (
          .sram_ctrl_i,
          .clock,
          .reset,
          .read_valid(bank_read),
          .read_all_chunks(1'b0),
          .read_ready(boom_bank_read_ready),
          .read_set(ms_source_read_request ? ms_source_set
                    : cbo_state == C_READ ? cbo_active_set
                    : rs == R_INSTALL_READ ? install_idx : r_idx_q),
          .read_way(ms_source_read_request ? ms_source_way
                    : cbo_state == C_READ ? cbo_way
                    : rs == R_INSTALL_READ ? install_way
                    : rs == R_STORE_MERGE_READ || rs == R_BURST_HIT_READ
                        || rs == R_BURST_HIT_MERGE || stream_hit ? r_selected_way
                    : rs == R_EVICT_READ ? victim_way_q : r_hit_way),
          .read_chunk(ms_source_read_request ? ms_source_chunk
                    : 3'((cbo_state == C_READ ? int'(cbo_word)
                          : rs == R_EVICT_READ ? int'(evict_word)
                          : rs == R_BURST_HIT_MERGE ? int'(r_fill_cnt) + 1
                          : rs == R_BURST_HIT_READ ? int'(r_fill_cnt)
                          : stream_hit ? int'(r_word) + 1 : int'(r_word)) / (DataW == 32 ? 2 : 1))),
          .read_result_valid(boom_bank_read_result_valid),
          .read_line_data,
          .source_c_read_valid(rs == R_EVICT_READ || evict_next_read),
          .source_c_read_ready(boom_bank_sourcec_ready),
          .source_c_read_set(r_idx_q),
          .source_c_read_way(victim_way_q),
          .source_c_read_chunk(3'(int'(evict_read_word) / (DataW == 32 ? 2 : 1))),
          .source_c_result_valid(unused_source_c_result_valid),
          .source_c_read_data(source_c_data),
          .sink_d_write_valid(bank_sinkd_valid),
          .sink_d_write_ready(boom_bank_sinkd_ready),
          .sink_d_write_set(bank_sinkd_set),
          .sink_d_write_way(bank_sinkd_way),
          .sink_d_write_chunk(3'(int'(bank_sinkd_word) / (DataW == 32 ? 2 : 1))),
          .sink_d_write_data(sink_d_data),
          .sink_d_write_mask(sink_d_mask),
          .write_line_valid(cache_install && !install_streamed),
          .write_line_busy(boom_bank_line_busy),
          .write_line_set(install_idx),
          .write_line_way(install_way),
          .write_line_data(install_line_data),
          .priority_write_valid(bank_priority_word_valid),
          .priority_write_set(bank_priority_set),
          .priority_write_way(bank_priority_way),
          .priority_write_chunk(3'(int'(bank_priority_word) / (DataW == 32 ? 2 : 1))),
          .priority_write_data(priority_data),
          .priority_write_mask(priority_mask),
          .write_word_valid(bank_write_word_valid),
          .write_word_ready(bank_write_word_ready),
          .write_word_set(bank_write_set),
          .write_word_way(bank_write_way),
          .write_word_chunk(3'(int'(bank_write_word) / (DataW == 32 ? 2 : 1))),
          .write_word_data(store_data),
          .write_word_mask(store_mask)
      );
      for (genvar way = 0; way < L2_N_WAYS; way++) begin : g_read_way
        for (genvar word = 0; word < LineSize; word++) begin : g_read_word
          assign line_data_r[way][word] = read_line_data[word*DataW+:DataW];
        end
      end
    end else begin : g_legacy_banked_store
      logic [IndexBits-1:0] data_sram_raddr, legacy_rdata_idx_q;
      logic legacy_rdata_valid_q, r_hit_beat_fire;
      assign legacy_sram_stale = (rs == R_HIT) && r_hit_q
          && (!legacy_rdata_valid_q || legacy_rdata_idx_q != r_idx_q);
      assign r_hit_beat_fire = (rs == R_HIT) && r_hit_q && !l2_sram_wblock
          && (!rs_rvalid || axi_s.rready);
      assign data_sram_raddr =
          ms_replay_issue ? ms_replay_payload[ID_W+IndexLsb+:IndexBits]
          : (rs == R_IDLE && axi_s.arvalid && axi_s.arready && ar_cache_lookup)
              ? axi_s.araddr[IndexMsb:IndexLsb]
          : (r_hit_beat_fire && (r_len != 8'd0)) ? r_next_addr[IndexMsb:IndexLsb] : r_idx_q;
      always_ff @(posedge clock) begin
        if (reset || cache_install || w_cache_word_write) begin
          legacy_rdata_valid_q <= 1'b0;
          legacy_rdata_idx_q   <= '0;
        end else begin
          legacy_rdata_valid_q <= 1'b1;
          legacy_rdata_idx_q   <= data_sram_raddr;
        end
      end
      assign boom_bank_read_ready = 1'b1, boom_bank_read_result_valid = 1'b0;
      assign boom_bank_sourcec_ready = 1'b1, boom_bank_sinkd_ready = 1'b1;
      assign boom_bank_sourcec_word = '0, boom_bank_line_busy = 1'b0;
      assign bank_write_word_ready = 1'b1;
      wire [IndexBits-1:0] w_idx_q = w_snoop_addr[IndexMsb:IndexLsb];
      wire [L2_LINE_LEN-1:0] w_word_now = w_snoop_addr[WordOffsetMsb:WordOffsetLsb];
      for (genvar gw = 0; gw < L2_N_WAYS; gw++) begin : gen_data_way
        for (genvar gi = 0; gi < LineSize; gi++) begin : gen_data_bank
          wire bank_store_wen = w_hit_update && (&axi_s.wstrb) && (w_hit_way == WayBits'(gw))
                              && (w_word_now == L2_LINE_LEN'(gi));
          wire bank_wen = (cache_install && install_way == WayBits'(gw)) || bank_store_wen;
          // Keep 32/64-bit macro shapes, including 256x64 for the default L2.
          wire [DataW-1:0] bank_data = cache_install ? r_line_buf[gi] : axi_s.wdata;
          for (genvar lane = 0; lane < DataW / XLEN; lane++) begin : g_lane
            rapt_sram_1rw #(
                .ADDR_WIDTH(L2_LEN),
                .DATA_WIDTH(XLEN),
                .INST_ID(200 + (gw * LineSize + gi) * (DataW/XLEN) + lane),
                .USE_BWE(0)
            ) u_data_sram (
                .sram_ctrl_i,
                .clock,
                .en(1'b1),
                .wen(bank_wen),
                .addr(bank_wen ? (cache_install ? install_idx : w_idx_q) : data_sram_raddr),
                .rdata(line_data_r[gw][gi][lane*XLEN+:XLEN]),
                .wdata(bank_data[lane*XLEN+:XLEN]),
                .bwe('1)
            );
          end
        end
      end
    end
  endgenerate

  // ---- Slave AR admission & top-level AXI muxes ----
  logic aw_bypassed_q;
  always_ff @(posedge clock) begin
    if (reset || !axi_s.awvalid || axi_s.awready) aw_bypassed_q <= 1'b0;
    else if (axi_s.arvalid && axi_s.arready) aw_bypassed_q <= 1'b1;
  end
  wire ar_allocatable = cacheable_line(axi_s.araddr) && |axi_s.arcache[3:2];
  wire ar_before_aw = !Inclusive && ms_busy && !aw_bypassed_q && ar_allocatable
      && axi_s.awlen == 8'd0 && axi_s.awcache[0] && |axi_s.awcache[3:2]
      && axi_s.awaddr[IndexMsb:IndexLsb] != axi_s.araddr[IndexMsb:IndexLsb];
  assign ms_secondary_release_admit = BoomBankedStore && release_head_valid && ms_secondary_match
      && axi_s.araddr[IndexMsb:IndexLsb] != release_head_addr[IndexMsb:IndexLsb];
  wire ms_primary_release_admit = BoomBankedStore && release_head_valid && release_state == REL_DATA
      && axi_s.araddr[IndexMsb:IndexLsb] != release_head_addr[IndexMsb:IndexLsb] && ar_allocatable;
  wire ms_ar_common_ready = wipe_done && dir_ready && (rs == R_IDLE) && !cache_install
      && !boom_bank_line_busy && !ms_source_active
      && (!release_pending || ms_secondary_release_admit || ms_primary_release_admit)
      && (!BoomBankedStore || dir_read_ready) && !ms_early_send
      && !ms_replay_pending && !ms_replay_active
      && !cbo_busy && !burst_active && !(BoomBankedStore && dir_error_pending)
      && !forward_cache_pending && !forward_scalar_pending
      && !(Inclusive && BoomBankedStore && l1d_writeback_pending_i)
      && !(axi_s.awvalid && (BoomBankedStore ? !ar_before_aw : axi_s.awlen != 8'd0))
      && !(BoomBankedStore && ar_write_conflict)
      && (!BoomBankedStore || Inclusive || !any_write_in_flight
          || (ar_allocatable && local_writes_only && source_read_shape(
              axi_s.araddr, axi_s.arlen, axi_s.arsize, axi_s.arburst)))
      && !(BoomBankedStore && boom_queued_miss_or_unknown);
  assign ms_secondary_request_valid = BoomBankedStore && axi_s.arvalid && ms_ar_common_ready
      && (!ms_done_any || ms_secondary_release_admit) && ms_secondary_match && !ms_id_conflict
      && ar_allocatable;
  assign axi_s.arready = ms_ar_common_ready && (!ms_done_any || ms_secondary_release_admit)
      && (ms_secondary_match ? ms_secondary_request_valid && ms_secondary_request_ready
                             : !ms_ar_conflict && !ms_id_conflict
                                 && (!BoomBankedStore || (ar_allocatable ? ms_free : !ms_busy)));

  assign axi_s.rvalid = rs_rvalid, axi_s.rdata = rs_rdata, axi_s.rlast = rs_rlast;
  assign axi_s.rresp = rs_rresp, axi_s.rid = rs_rid;

  // AXI masters must not wait for AWREADY before they assert WVALID because some
  // slaves accept an address only together with its data. All writers of this
  // port send their data after their address handshake. Therefore, a register
  // takes over addresses that the slave does not accept at once.
  typedef struct packed {
    logic [XLEN-1:0] addr;
    logic [ID_W-1:0] id;
    logic [7:0] len;
    logic [2:0] size;
    logic [1:0] burst;
    logic [3:0] cache;
  } aw_t;
  aw_t aw_next, aw_held_q;
  logic aw_held_valid_q;
  wire aw_next_valid = cbo_state == C_AW || rs == R_EVICT_AW || m_wr_awvalid;
  wire aw_next_ready = !aw_held_valid_q;
  wire aw_next_fire = aw_next_valid && aw_next_ready;
  assign aw_next.addr = cbo_state == C_AW
      ? XLEN'({cbo_entry.tag, cbo_active_set, {OffsetBits{1'b0}}})
      : rs == R_EVICT_AW ? XLEN'({victim_tag_q, r_idx_q, {OffsetBits{1'b0}}}) : m_wr_awaddr;
  assign aw_next.id = cbo_state == C_AW ? '0 : rs == R_EVICT_AW ? r_id : m_wr_awid;
  assign aw_next.len = (cbo_state == C_AW || rs == R_EVICT_AW) ? 8'(LineSize - 1) : m_wr_awlen;
  assign aw_next.size = (cbo_state == C_AW || rs == R_EVICT_AW) ? 3'($clog2(WordBytes))
                                                                : m_wr_awsize;
  assign aw_next.burst = (cbo_state == C_AW || rs == R_EVICT_AW) ? 2'b01 : m_wr_awburst;
  assign aw_next.cache = cbo_state == C_AW ? 4'hf : rs == R_EVICT_AW ? r_cache : m_wr_awcache;
  assign axi_m.awvalid = aw_held_valid_q || aw_next_valid;
  assign {axi_m.awaddr, axi_m.awid, axi_m.awlen, axi_m.awsize, axi_m.awburst, axi_m.awcache}
      = aw_held_valid_q ? aw_held_q : aw_next;
  always_ff @(posedge clock) begin
    if (reset) aw_held_valid_q <= 1'b0;
    else aw_held_valid_q <= axi_m.awvalid && !axi_m.awready;
    if (aw_next_fire) aw_held_q <= aw_next;
  end
  assign axi_m.wvalid = cbo_state == C_W || rs == R_EVICT_W || m_wr_wvalid;
  assign axi_m.wdata = cbo_state == C_W ? line_data_r[cbo_way][cbo_word]
      : rs == R_EVICT_W ? (BoomBankedStore ? boom_bank_sourcec_word
                                           : line_data_r[victim_way_q][evict_word]) : m_wr_wdata;
  assign axi_m.wstrb = (cbo_state == C_W || rs == R_EVICT_W) ? '1 : m_wr_wstrb;
  assign axi_m.wlast = cbo_state == C_W ? cbo_word == L2_LINE_LEN'(LineSize - 1)
      : rs == R_EVICT_W ? evict_word == L2_LINE_LEN'(LineSize - 1) : m_wr_wlast;

  // ---- Controller instantiations ----
  wire probe_release_fire = probe_release_valid_i && probe_release_ready_o;
  // An inclusive CBO probes the L1D, so announced writebacks go first. Without
  // inclusion, the L1D writes the block back before the CBO retires. Later
  // writebacks belong to other blocks or hold younger stores. They wait for the
  // CBO, since they may be held behind a read that the pending CBO refuses.
  wire l1d_writeback_first = Inclusive && l1d_writeback_pending_i;
  wire cbo_idle_ready = rs == R_IDLE && !ms_busy && !rs_rvalid && !cache_install
      && !release_pending && !l1d_writeback_first && !any_write_in_flight && b_count == 0;

  rapt_l2_cbo_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .BoomBankedStore(BoomBankedStore),
      .BulkSetClear(BulkSetClear)
  ) u_cbo_ctrl (
      .sram_ctrl_i,
      .clock,
      .reset,
      .cbo_inval_i,
      .cbo_block_i,
      .idle_ready_i(cbo_idle_ready),
      .dir_scan_ready_i(dir_scan_ready),
      .dir_scan_result_valid_i(dir_scan_result_valid),
      .dir_scan_entries_i(dir_scan_entries),
      .dir_clear_ready_i(dir_clear_ready),
      .dir_write_ready_i(dir_write_ready),
      .rel_bus_i(rel_bus),
      .probe_ready_i,
      .probe_release_fire_i(probe_release_fire),
      .dir_write_state_i(dir_write_state),
      .l2_sram_wblock_i(l2_sram_wblock),
      .m_aw_fire_i(aw_next_fire),
      .m_w_fire_i(axi_m.wvalid && axi_m.wready),
      .m_b_fire_i(axi_m.bvalid && axi_m.bready),
      .m_bresp_i(axi_m.bresp),
      .cbo_bus_o(cbo_bus),
      .cbo_pending_o(cbo_pending),
      .cbo_mask_o(cbo_mask)
  );

  wire hit_probe_active = rs == R_HIT_PROBE || rs == R_HIT_PROBE_COMMIT;
  wire release_forward_active_preempt = burst_active && !burst_allocate && !burst_lookup_pending;
  wire release_probe_preempt = rs == R_EVICT_PROBE || hit_probe_active || cbo_state == C_PROBE;
  wire release_lookup_gate = wipe_done && dir_ready && dir_read_ready
      && (rs == R_IDLE || rs == R_EVICT_PROBE || hit_probe_active)
      && (cbo_state == C_IDLE || (rs == R_IDLE && cbo_state == C_PROBE))
      && (!rs_rvalid || release_probe_preempt) && !cache_install && !boom_bank_line_busy
      && ((!any_write_in_flight && b_count == 0)
          || (forward_cache_pending && !burst_active && !wbuf_busy_any && forward_b_pending_any)
          || release_forward_active_preempt || forward_scalar_release_preempt
          || release_probe_preempt)
      && (!dir_error_pending || forward_scalar_release_preempt);
  wire release_dir_write_gate = dir_write_ready && !cache_install && !dir_error_inv
      && !w_hit_update && !burst_hit_update && !cbo_exact_invalidate && !dir_client_mark;

  rapt_l2_release_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .BoomBankedStore(BoomBankedStore),
      .BoomNormalMshrs(BoomNormalMshrs),
      .TagBits(TagBits)
  ) u_release_ctrl (
      .clock,
      .reset,
      .release_valid_i,
      .release_addr_i,
      .release_data_i,
      .release_has_data_i,
      .release_mask_i,
      .release_last_i,
      .dir_res_bus_i(dir_res_bus),
      .ms_slot_valid_i(ms_slot_valid),
      .ms_slot_done_i(ms_slot_done),
      .ms_slot_resp_i(ms_slot_resp),
      .ms_installed_i(ms_installed),
      .ms_early_sent_i(ms_early_sent),
      .ms_prefetch_i(ms_prefetch),
      .ms_line_addr_i(ms_line_addr),
      .ms_way_i(ms_way),
      .ms_beat_valid_i(ms_beat_valid),
      .sched_grant_i(ms_secondary_schedule_onehot[BoomMshrs-1]),
      .lookup_gate_i(release_lookup_gate),
      .dir_write_gate_i(release_dir_write_gate),
      .release_ready_o,
      .release_ack_o,
      .head_mask_o(release_head_mask),
      .rel_bus_o(rel_bus)
  );

  rapt_l2_mshr_engine #(
      .XLEN(XLEN),
      .DataW(DataW),
      .ID_W(ID_W),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .TagBits(TagBits),
      .BoomNormalMshrs(BoomNormalMshrs),
      .BoomBankedStore(BoomBankedStore),
      .Inclusive(Inclusive)
  ) u_mshr_engine (
      .clock,
      .reset,
      .rs_i(rs_raw),
      .r_req_bus_i(r_req_bus),
      .r_hit_i(r_hit_q),
      .r_selected_resident_i(r_selected_resident),
      .rs_r_bus_i(rs_r_bus),
      .s_rready_i(axi_s.rready),
      .s_ar_bus_i(s_ar_bus),
      .s_awvalid_i(axi_s.awvalid),
      .s_awready_i(axi_s.awready),
      .ms_secondary_request_valid_i(ms_secondary_request_valid),
      .ms_secondary_release_admit_i(ms_secondary_release_admit),
      .dir_lkp_bus_i(dir_lkp_bus),
      .dir_read_ready_i(dir_read_ready),
      .dir_wr_bus_i(dir_wr_bus),
      .dir_clear_valid_i(dir_clear_valid),
      .dir_clear_ready_i(dir_clear_ready),
      .dir_clear_set_i(dir_clear_set),
      .boom_bank_read_ready_i(boom_bank_read_ready),
      .boom_bank_read_result_valid_i(boom_bank_read_result_valid),
      .boom_bank_sinkd_ready_i(boom_bank_sinkd_ready),
      .boom_bank_line_busy_i(boom_bank_line_busy),
      .source_read_data_i(line_data_r[0][ms_source_read_word]),
      .l2_sram_wblock_i(l2_sram_wblock),
      .ms_arready_i(ms_arready),
      .m_rvalid_i(axi_m.rvalid),
      .m_rid_i(outer_rid),
      .m_rdata_i(axi_m.rdata),
      .m_rresp_i(axi_m.rresp),
      .m_rlast_i(axi_m.rlast),
      .m_arid_i(m_arid),
      .rel_bus_i(rel_bus),
      .cbo_busy_i(cbo_busy),
      .cbo_is_read_i(cbo_state == C_READ),
      .cbo_exact_invalidate_i(cbo_exact_invalidate),
      .cache_install_i(cache_install),
      .burst_active_i(burst_active),
      .w_stat_bus_i(w_stat_bus),
      .dir_error_inv_i(dir_error_inv),
      .burst_hit_update_i(burst_hit_update),
      .dir_client_mark_i(dir_client_mark),
      .ms_ctrl_bus_o(ms_ctrl_bus),
      .ms_secondary_queue_valid_o(ms_secondary_queue_valid),
      .ms_secondary_schedule_onehot_o(ms_secondary_schedule_onehot),
      .ms_slot_valid_o(ms_slot_valid),
      .ms_slot_done_o(ms_slot_done),
      .ms_slot_resp_o(ms_slot_resp),
      .ms_beat_valid_o(ms_beat_valid),
      .ms_installed_o(ms_installed),
      .ms_early_sent_o(ms_early_sent),
      .ms_prefetch_o(ms_prefetch),
      .ms_primary_secondary_o(ms_primary_secondary),
      .ms_late_response_pending_o(ms_late_response_pending),
      .ms_set_o(ms_set),
      .ms_line_addr_o(ms_line_addr),
      .ms_id_o(ms_id),
      .ms_way_o(ms_way),
      .ms_secondary_reload_payload_o(ms_secondary_reload_payload),
      .ms_replay_payload_o(ms_replay_payload),
      .ms_meta_bus_o(ms_meta_bus),
      .ms_source_bus_o(ms_source_bus),
      .ms_sinkd_valid_o(ms_sinkd_valid),
      .ms_sinkd_set_o(ms_sinkd_set),
      .ms_sinkd_way_o(ms_sinkd_way),
      .ms_rbeat_o(ms_rbeat),
      .ms_rready_o(ms_rready),
      .ms_ar_bus_o(ms_ar_bus),
      .ms_retire_bus_o(ms_retire_bus)
  );

  rapt_l2_write_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .ID_W(ID_W),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .TagBits(TagBits),
      .BoomBankedStore(BoomBankedStore),
      .Inclusive(Inclusive),
      .WbufDepth(WbufDepth)
  ) u_write_ctrl (
      .sram_ctrl_i,
      .clock,
      .reset,
      .s_aww_bus_i(s_aww_bus),
      .s_bready_i(axi_s.bready),
      .s_araddr_i(axi_s.araddr),
      .s_arvalid_i(axi_s.arvalid),
      .replay_aw_o(replay_aw),
      .drain_group_o(drain_group),
      .drain_owned_hit_o(drain_owned_hit),
      .m_awvalid_i(aw_next_valid),
      .m_awready_i(aw_next_ready),
      .m_wvalid_i(axi_m.wvalid),
      .m_wready_i(axi_m.wready),
      .m_bvalid_i(axi_m.bvalid),
      .m_bid_i(axi_m.bid),
      .m_bresp_i(axi_m.bresp),
      .dir_ready_i(dir_ready),
      .dir_read_ready_i(dir_read_ready),
      .dir_write_ready_i(dir_write_ready),
      .dir_demand_read_valid_i(dir_demand_read_valid),
      .dir_lookup_hold_valid_i(dir_lookup_hold_valid),
      .dir_res_bus_i(dir_res_bus),
      .dir_result_for_aw_i(dir_result_for_aw_q),
      .dir_result_for_error_i(dir_result_for_error_q),
      .dir_result_for_burst_i(dir_result_for_burst_q),
      .dir_aw_slot_i(dir_aw_slot_q),
      .install_bus_i(install_bus),
      .boom_bank_line_busy_i(boom_bank_line_busy),
      .bank_write_word_ready_i(bank_write_word_ready),
      .legacy_w_hit_i(legacy_w_hit),
      .legacy_w_hit_way_i(legacy_w_hit_way),
      .legacy_error_hit_i(legacy_error_hit),
      .legacy_error_way_i(legacy_error_way),
      .rs_i(rs_raw),
      .rs_parent_i(rs_parent_raw),
      .evict_valid_i(evict_valid),
      .rs_rvalid_i(rs_rvalid),
      .r_req_bus_i(r_req_bus),
      .ms_ctrl_bus_i(ms_ctrl_bus),
      .ms_complete_set_i(ms_complete_set),
      .rel_bus_i(rel_bus),
      .cbo_busy_i(cbo_busy),
      .cbo_state_i(cbo_state_raw),
      .l1d_writeback_pending_i(l1d_writeback_first),
      .probe_ready_i,
      .s_awready_o(axi_s.awready),
      .s_wready_o(axi_s.wready),
      .s_bvalid_o(axi_s.bvalid),
      .s_bid_o(axi_s.bid),
      .s_bresp_o(axi_s.bresp),
      .m_wr_bus_o(m_wr_bus),
      .m_bready_o(axi_m.bready),
      .ws_o(ws_raw),
      .aw_wptr_o(aw_wptr),
      .d_rptr_o(d_rptr),
      .b_count_o(b_count),
      .drain_bus_o(drain_bus),
      .put_pop_data_o(put_pop_data),
      .put_pop_mask_o(put_pop_mask),
      .w_stat_bus_o(w_stat_bus),
      .burst_bus_o(burst_bus),
      .burst_line_buf_o(burst_line_buf),
      .burst_mask_buf_o(burst_mask_buf),
      .fwd_bus_o(fwd_bus)
  );

  rapt_l2_read_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .ID_W(ID_W),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .TagBits(TagBits),
      .BoomNormalMshrs(BoomNormalMshrs),
      .BoomBankedStore(BoomBankedStore),
      .BulkSetClear(BulkSetClear),
      .Inclusive(Inclusive)
  ) u_read_ctrl (
      .clock,
      .reset,
      .s_ar_bus_i(s_ar_bus),
      .s_rready_i(axi_s.rready),
      .s_awvalid_i(axi_s.awvalid),
      .s_awready_i(axi_s.awready),
      .ar_cache_lookup_i(ar_cache_lookup),
      .ar_allocatable_i(ar_allocatable),
      .m_arready_i(axi_m.arready),
      .m_rvalid_i(axi_m.rvalid),
      .m_rready_i(axi_m.rready),
      .m_rid_i(outer_rid),
      .m_rdata_i(axi_m.rdata),
      .m_rresp_i(axi_m.rresp),
      .m_rlast_i(axi_m.rlast),
      .m_aw_fire_i(aw_next_fire),
      .m_w_fire_i(axi_m.wvalid && axi_m.wready),
      .m_b_fire_i(axi_m.bvalid && axi_m.bready),
      .m_bresp_i(axi_m.bresp),
      .dir_ready_i(dir_ready),
      .dir_read_ready_i(dir_read_ready),
      .dir_write_ready_i(dir_write_ready),
      .dir_lkp_bus_i(dir_lkp_bus),
      .dir_client_mark_i(dir_client_mark),
      .hit_probe_commit_i(hit_probe_commit),
      .dir_write_state_i(dir_write_state),
      .r_hit_i(r_hit_q),
      .r_hit_way_i(r_hit_way),
      .r_selected_resident_i(r_selected_resident),
      .l2_sram_wblock_i(l2_sram_wblock),
      .boom_bank_sourcec_ready_i(boom_bank_sourcec_ready),
      .boom_bank_line_busy_i(boom_bank_line_busy),
      .bank_write_word_ready_i(bank_write_word_ready),
      .stream_hit_i(stream_hit),
      .evict_next_read_i(evict_next_read),
      .blocking_refill_streamed_i(blocking_refill_streamed),
      .burst_put_word_valid_i(burst_put_word_valid),
      .victim_lfsr_i(victim_lfsr),
      .hit_read_data_i(line_data_r[r_hit_way][r_word]),
      .sel_read_data_i(line_data_r[r_selected_way][r_word]),
      .merge_old_data_i(line_data_r[r_selected_way][r_fill_cnt]),
      .ms_ctrl_bus_i(ms_ctrl_bus),
      .ms_secondary_reload_payload_i(ms_secondary_reload_payload),
      .ms_replay_payload_i(ms_replay_payload),
      .ms_source_bus_i(ms_source_bus),
      .ms_slot_valid_i(ms_slot_valid),
      .ms_early_sent_i(ms_early_sent),
      .ms_prefetch_i(ms_prefetch),
      .ms_primary_secondary_i(ms_primary_secondary),
      .ms_set_i(ms_set),
      .ms_id_i(ms_id),
      .ms_way_i(ms_way),
      .ms_retire_bus_i(ms_retire_bus),
      .ms_ar_bus_i(ms_ar_bus),
      .ws_i(ws_raw),
      .any_write_in_flight_i(any_write_in_flight),
      .drain_bus_i(drain_bus),
      .drain_group_i(drain_group),
      .drain_owned_hit_i(drain_owned_hit),
      .burst_bus_i(burst_bus),
      .burst_direct_commit_i(burst_direct_commit),
      .burst_merge_data_i(burst_line_buf[r_fill_cnt]),
      .burst_merge_mask_i(burst_mask_buf[r_fill_cnt]),
      .forward_cache_pending_i(forward_cache_pending),
      .forward_scalar_pending_i(forward_scalar_pending),
      .dir_error_pending_i(dir_error_pending),
      .cbo_inval_i,
      .cbo_busy_i(cbo_busy),
      .cbo_state_i(cbo_state_raw),
      .l1d_writeback_pending_i,
      .rel_bus_i(rel_bus),
      .probe_ready_i,
      .probe_release_fire_i(probe_release_fire),
      .rs_o(rs_raw),
      .rs_parent_o(rs_parent_raw),
      .evict_valid_o(evict_valid),
      .hit_valid_o(hit_valid),
      .victim_bus_o(victim_bus),
      .r_req_bus_o(r_req_bus),
      .r_next_addr_o(r_next_addr),
      .r_store_merge_data_o(r_store_merge_data),
      .r_line_buf_o(r_line_buf),
      .r_selected_way_o(r_selected_way),
      .hit_capture_addr_valid_o(hit_capture_addr_valid),
      .hit_capture_addr_o(hit_capture_addr),
      .hit_capture_len_valid_o(hit_capture_len_valid),
      .hit_capture_len_o(hit_capture_len),
      .r_idle_ar_take_o(r_idle_ar_take),
      .rs_r_bus_o(rs_r_bus),
      .install_bus_o(install_bus),
      .pf_issue_o(pf_issue),
      .pf_addr_o(pf_addr_q),
      .ms_arready_o(ms_arready),
      .m_arid_o(m_arid),
      .axi_m_ar_bus_o(axi_m_ar_bus)
  );

  rapt_l2_dir_arb #(
      .XLEN(XLEN),
      .DataW(DataW),
      .ID_W(ID_W),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .TagBits(TagBits),
      .BoomBankedStore(BoomBankedStore),
      .BulkSetClear(BulkSetClear),
      .Inclusive(Inclusive),
      .WbufDepth(WbufDepth)
  ) u_dir_arb (
      .clock,
      .reset,
      .rs_i(rs_raw),
      .rs_rvalid_i(rs_rvalid),
      .s_rready_i(axi_s.rready),
      .s_ar_bus_i(s_ar_bus),
      .ar_cache_lookup_i(ar_cache_lookup),
      .s_awaddr_i(replay_aw ? drain_addr : axi_s.awaddr),
      .s_wvalid_i(axi_s.wvalid),
      .s_wstrb_i(axi_s.wstrb),
      .r_req_bus_i(r_req_bus),
      .r_next_addr_i(r_next_addr),
      .r_selected_way_i(r_selected_way),
      .victim_bus_i(victim_bus),
      .m_w_fire_i(axi_m.wvalid && axi_m.wready),
      .m_rvalid_i(axi_m.rvalid),
      .m_rid_i(outer_rid),
      .m_rresp_i(axi_m.rresp),
      .m_rlast_i(axi_m.rlast),
      .m_arid_i(m_arid),
      .install_bus_i(install_bus),
      .dir_read_ready_i(dir_read_ready),
      .dir_write_ready_i(dir_write_ready),
      .dir_res_bus_i(dir_res_bus),
      .boom_bank_read_ready_i(boom_bank_read_ready),
      .boom_bank_sourcec_ready_i(boom_bank_sourcec_ready),
      .boom_bank_sinkd_ready_i(boom_bank_sinkd_ready),
      .boom_bank_line_busy_i(boom_bank_line_busy),
      .bank_write_word_ready_i(bank_write_word_ready),
      .legacy_sram_stale_i(legacy_sram_stale),
      .pf_issue_i(pf_issue),
      .pf_addr_i(pf_addr_q),
      .ms_ctrl_bus_i(ms_ctrl_bus),
      .ms_replay_payload_i(ms_replay_payload),
      .ms_meta_bus_i(ms_meta_bus),
      .ms_source_active_i(ms_source_active),
      .ms_sinkd_valid_i(ms_sinkd_valid),
      .ms_sinkd_set_i(ms_sinkd_set),
      .ms_sinkd_way_i(ms_sinkd_way),
      .ms_rbeat_i(ms_rbeat),
      .ms_rready_i(ms_rready),
      .cbo_bus_i(cbo_bus),
      .cbo_pending_i(cbo_pending),
      .cbo_mask_i(cbo_mask),
      .rel_bus_i(rel_bus),
      .probe_release_valid_i,
      .probe_release_addr_i,
      .aw_wptr_i(aw_wptr),
      .drain_addr_i(drain_addr),
      .w_stat_bus_i(w_stat_bus),
      .burst_bus_i(burst_bus),
      .burst_fill_mask_i(burst_mask_buf[r_fill_cnt]),
      .fwd_bus_i(fwd_bus),
      .dir_lookup_hold_valid_o(dir_lookup_hold_valid),
      .dir_lkp_bus_o(dir_lkp_bus),
      .dir_result_for_aw_o(dir_result_for_aw_q),
      .dir_result_for_error_o(dir_result_for_error_q),
      .dir_result_for_burst_o(dir_result_for_burst_q),
      .dir_aw_slot_o(dir_aw_slot_q),
      .dir_demand_read_valid_o(dir_demand_read_valid),
      .dir_read_valid_o(dir_read_valid),
      .dir_read_set_o(dir_read_set),
      .dir_read_tag_o(dir_read_tag),
      .dir_client_mark_o(dir_client_mark),
      .hit_probe_commit_o(hit_probe_commit),
      .burst_direct_commit_o(burst_direct_commit),
      .dir_wr_bus_o(dir_wr_bus),
      .dir_clear_valid_o(dir_clear_valid),
      .dir_clear_set_o(dir_clear_set),
      .r_hit_o(r_hit_q),
      .r_hit_way_o(r_hit_way),
      .r_selected_resident_o(r_selected_resident),
      .legacy_w_hit_o(legacy_w_hit),
      .legacy_w_hit_way_o(legacy_w_hit_way),
      .legacy_error_hit_o(legacy_error_hit),
      .legacy_error_way_o(legacy_error_way),
      .probe_valid_o,
      .probe_addr_o,
      .probe_window_o,
      .probe_release_ready_o,
      .blocking_refill_streamed_o(blocking_refill_streamed),
      .bank_port_bus_o(bank_port_bus),
      .bank_sinkd_chunk_o(bank_sinkd_chunk),
      .m_rready_o(axi_m.rready),
      .w_cache_word_write_o(w_cache_word_write),
      .stream_next_chunk_o(stream_next_chunk),
      .stream_put_conflict_o(stream_put_conflict),
      .stream_hit_o(stream_hit),
      .evict_next_read_o(evict_next_read),
      .evict_read_word_o(evict_read_word),
      .l2_sram_wblock_o(l2_sram_wblock)
  );
`endif  // RAPT_L2_ACTIVE
`ifdef RAPT_L2_ACTIVE
  `undef RAPT_L2_ACTIVE
`endif
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
