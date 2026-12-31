// L2 write path controller: scalar write buffer, Put-data FIFO, posted-B
// ordering FIFO, drain FSM, burst write controller (u_burst_ctrl), and
// forwarded-write coherence journal / error lookup (u_forward_journal).
`include "rapt.svh"
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_write_ctrl #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int ID_W = 4,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter bit Inclusive = 1'b1,
    parameter int WbufDepth = BoomBankedStore ? 40 : 2,
    parameter int LineSize = 1 << L2_LINE_LEN,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int WbufPtrW = $clog2(WbufDepth),
    parameter int WbufCntW = $clog2(WbufDepth + 1),
    parameter int WordBytes = DataW / 8,
    parameter int OffsetBits = L2_LINE_LEN + $clog2(WordBytes),
    parameter int ReadWrapBits = $clog2(16 * WordBytes),
    parameter int ForwardLogAddrBits = OffsetBits + L2_LEN + TagBits,
    parameter int SAwwBusW = XLEN + DataW + WordBytes + ID_W + 20,
    parameter int DirResBusW = WayBits + TagBits + 6,
    parameter int RReqBusW = XLEN + ID_W + ReadWrapBits + 2 * L2_LINE_LEN + 24,
    parameter int InstallBusW = 2 * L2_LEN + TagBits + WayBits + 4,
    parameter int MWrBusW = XLEN + DataW + WordBytes + ID_W + 20,
    parameter int DrainBusW = XLEN + DataW + WordBytes + ID_W + WayBits + TagBits + 9,
    parameter int BurstBusW = 2 * XLEN + ID_W + WayBits + TagBits + L2_LINE_LEN + 20,
    parameter int FwdBusW = ForwardLogAddrBits + 3 * WayBits + DataW + WordBytes + 25,
    parameter int MsCtrlBusW = 44,
    parameter int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19,
    parameter int WStatBusW = XLEN + WayBits + ID_W + 17
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input  logic                   clock,
    input  logic                   reset,
    // Upstream AXI AW/W/B & AR address
    input  logic [SAwwBusW-1:0]    s_aww_bus_i,
    input  logic                   s_bready_i,
    input  logic [XLEN-1:0]        s_araddr_i,
    input  logic                   s_arvalid_i,
    output logic                   replay_aw_o,
    output logic                   drain_group_o,
    output logic                   drain_owned_hit_o,
    // Downstream AXI AW/W/B handshakes & responses
    input  logic                   m_awvalid_i,
    input  logic                   m_awready_i,
    input  logic                   m_wvalid_i,
    input  logic                   m_wready_i,
    input  logic                   m_bvalid_i,
    input  logic [ID_W-1:0]        m_bid_i,
    input  logic [1:0]             m_bresp_i,
    // Directory, bank, install, and legacy tag status
    input  logic                   dir_ready_i,
    input  logic                   dir_read_ready_i,
    input  logic                   dir_write_ready_i,
    input  logic                   dir_demand_read_valid_i,
    input  logic                   dir_lookup_hold_valid_i,
    input  logic [DirResBusW-1:0]  dir_res_bus_i,
    input  logic                   dir_result_for_aw_i,
    input  logic                   dir_result_for_error_i,
    input  logic                   dir_result_for_burst_i,
    input  logic [WbufPtrW-1:0]    dir_aw_slot_i,
    input  logic [InstallBusW-1:0] install_bus_i,
    input  logic                   boom_bank_line_busy_i,
    input  logic                   bank_write_word_ready_i,
    input  logic                   legacy_w_hit_i,
    input  logic [WayBits-1:0]     legacy_w_hit_way_i,
    input  logic                   legacy_error_hit_i,
    input  logic [WayBits-1:0]     legacy_error_way_i,
    // Read FSM, MSHR, CBO, release, probe status
    input  logic [4:0]             rs_i,
    input  logic [4:0]             rs_parent_i,
    input  logic                   evict_valid_i,
    input  logic                   rs_rvalid_i,
    input  logic [RReqBusW-1:0]    r_req_bus_i,
    input  logic [MsCtrlBusW-1:0]  ms_ctrl_bus_i,
    input  logic [L2_LEN-1:0]      ms_complete_set_i,
    input  logic [RelBusW-1:0]     rel_bus_i,
    input  logic                   cbo_busy_i,
    input  logic [3:0]             cbo_state_i,
    input  logic                   l1d_writeback_pending_i,
    input  logic                   probe_ready_i,
    // Slave AXI AW/W/B & pre-muxed write-path Master AW/W/B outputs
    output logic                   s_awready_o,
    output logic                   s_wready_o,
    output logic                   s_bvalid_o,
    output logic [ID_W-1:0]        s_bid_o,
    output logic [1:0]             s_bresp_o,
    output logic [MWrBusW-1:0]     m_wr_bus_o,
    output logic                   m_bready_o,
    // Scalar write-buffer, burst, and forward-journal outputs
    output logic [1:0]             ws_o,
    output logic [WbufPtrW-1:0]    aw_wptr_o,
    output logic [WbufPtrW-1:0]    d_rptr_o,
    output logic [WbufCntW-1:0]    b_count_o,
    output logic [DrainBusW-1:0]   drain_bus_o,
    output logic [DataW-1:0]        put_pop_data_o,
    output logic [WordBytes-1:0]   put_pop_mask_o,
    output logic [WStatBusW-1:0]   w_stat_bus_o,
    output logic [BurstBusW-1:0]   burst_bus_o,
    output logic [DataW-1:0]        burst_line_buf_o[LineSize],
    output logic [WordBytes-1:0]   burst_mask_buf_o[LineSize],
    output logic [FwdBusW-1:0]     fwd_bus_o
);
  localparam int IndexBits = L2_LEN;
  localparam int ByteOffsetBits = $clog2(WordBytes);
  localparam int WordOffsetLsb = ByteOffsetBits;
  localparam int WordOffsetMsb = ByteOffsetBits + L2_LINE_LEN - 1;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;

  localparam logic [4:0] R_IDLE = 5'd0, R_HIT_DATA = 5'd2;
  localparam logic [4:0] R_MISS_INVALIDATE = 5'd5, R_MISS_AR = 5'd6, R_MISS_R = 5'd7;
  localparam logic [4:0] R_STORE_MERGE_READ = 5'd8, R_STORE_MERGE_LATCH = 5'd9;
  localparam logic [4:0] R_STORE_MERGE_WRITE = 5'd10;
  localparam logic [4:0] R_BYPASS_WAIT = 5'd15, R_BYPASS_AR = 5'd16, R_BYPASS_R = 5'd17;
  localparam logic [4:0] R_EVICT_AW = 5'd18, R_EVICT_PROBE = 5'd19, R_EVICT_READ = 5'd20;
  localparam logic [4:0] R_EVICT_W = 5'd21, R_EVICT_B = 5'd22;
  localparam logic [4:0] R_STORE_DONE = 5'd23, R_STORE_ERROR = 5'd24;
  localparam logic [4:0] R_BURST_DONE = 5'd28, R_BURST_ERROR = 5'd29;
  localparam logic [3:0] C_IDLE = 4'd0, C_AW = 4'd5, C_B = 4'd8;
  localparam logic [1:0] REL_IDLE = 2'd0;
  localparam logic [2:0] F_IDLE = 3'd0, F_DONE = 3'd4;
  localparam logic [1:0] E_WRITE = 2'd2;

  // Unpack input buses.
  logic s_awvalid_i, s_wvalid_i, s_wlast_i;
  logic [XLEN-1:0] s_awaddr_i;
  logic [DataW-1:0] s_wdata_i;
  logic [ID_W-1:0] s_awid_i;
  logic [7:0] s_awlen_i;
  logic [2:0] s_awsize_i;
  logic [1:0] s_awburst_i;
  logic [3:0] s_awcache_i;
  logic [WordBytes-1:0] s_wstrb_i;
  assign {s_awvalid_i, s_awaddr_i, s_awid_i, s_awlen_i, s_awsize_i, s_awburst_i, s_awcache_i,
          s_wvalid_i, s_wdata_i, s_wstrb_i, s_wlast_i} = s_aww_bus_i;

  logic dir_result_valid_i, dir_result_hit_i, dir_result_dirty_i, dir_result_clients_i;
  logic [WayBits-1:0] dir_result_way_i;
  logic [TagBits-1:0] dir_result_tag_i;
  logic [1:0] dir_result_state_i;
  assign {dir_result_valid_i, dir_result_hit_i, dir_result_way_i, dir_result_tag_i,
          dir_result_state_i, dir_result_dirty_i, dir_result_clients_i} = dir_res_bus_i;

  logic cache_install_i, install_streamed_unused, cache_install_dirty_unused, wipe_done_i;
  logic [L2_LEN-1:0] install_idx_i, wipe_set_unused;
  logic [TagBits-1:0] install_tag_unused;
  logic [WayBits-1:0] install_way_i;
  assign {cache_install_i, install_streamed_unused, cache_install_dirty_unused, install_idx_i,
          install_tag_unused, install_way_i, wipe_set_unused, wipe_done_i} = install_bus_i;

  logic [XLEN-1:0] r_addr_i;
  logic [ID_W-1:0] r_id_unused;
  logic [7:0] r_len_i;
  logic [2:0] r_size_i;
  logic [1:0] r_burst_i, r_resp_i;
  logic [ReadWrapBits-1:0] r_wrap_mask_unused;
  logic [3:0] r_cache_unused;
  logic [L2_LINE_LEN-1:0] r_word_unused, r_fill_cnt_unused;
  logic r_up_done_unused, r_store_fill_unused, r_burst_fill_unused;
  logic r_prefetch_unused, r_client_marked_unused;
  assign {r_addr_i, r_id_unused, r_len_i, r_size_i, r_burst_i, r_wrap_mask_unused, r_cache_unused,
          r_word_unused, r_fill_cnt_unused, r_resp_i, r_up_done_unused, r_store_fill_unused,
          r_burst_fill_unused, r_prefetch_unused, r_client_marked_unused} = r_req_bus_i;
  wire [L2_LEN-1:0] r_idx_i = r_addr_i[IndexMsb:IndexLsb];

  logic ms_busy_i, ms_alloc_invalidate_i, ms_complete_valid_i;
  logic ms_da_u, ms_fr_u, ms_f2_u, ms_ac_u, ms_ic_u, ms_sm_u, ms_sa_u, ms_sr_u, ms_ss_u;
  logic ms_es_u, ms_li_u, ms_la_u, ms_dc_u, ms_rv_u, ms_snd_u, ms_cap_u, ms_rp_u, ms_ra_u;
  logic ms_ri_u, ms_rm_u;
  logic [2:0] ms_fs_u, ms_esl_u, ms_lsl_u, ms_rsl_u, ms_csl_u, ms_col_u, ms_rps_u;
  assign {ms_busy_i, ms_da_u, ms_fr_u, ms_f2_u, ms_fs_u, ms_ac_u, ms_ic_u, ms_sm_u, ms_sa_u,
          ms_sr_u, ms_ss_u, ms_alloc_invalidate_i, ms_es_u, ms_esl_u, ms_li_u, ms_la_u, ms_lsl_u,
          ms_rsl_u, ms_complete_valid_i, ms_dc_u, ms_csl_u, ms_rv_u, ms_col_u, ms_snd_u, ms_cap_u,
          ms_rp_u, ms_ra_u, ms_ri_u, ms_rm_u, ms_rps_u} = ms_ctrl_bus_i;

  logic [1:0] release_state_i, rel_dstate_u;
  logic release_pending_i, rel_hv_u, rel_hc_u, rel_hd_en_u, rel_dd_u, rel_nst_u, rel_nc_u;
  logic rel_nr_u, rel_lf_u, rel_wr_u, rel_wf_u, rel_dw_u;
  logic [XLEN-1:0] rel_ha_u;
  logic [DataW-1:0] rel_hd_u;
  logic [L2_LINE_LEN-1:0] rel_w_u;
  logic [WayBits-1:0] rel_way_u;
  logic [2:0] rel_ns_u;
  assign {release_state_i, release_pending_i, rel_hv_u, rel_hc_u, rel_ha_u, rel_hd_u, rel_hd_en_u,
          rel_w_u, rel_way_u, rel_dstate_u, rel_dd_u, rel_nst_u, rel_ns_u, rel_nc_u, rel_nr_u,
          rel_lf_u, rel_wr_u, rel_wf_u, rel_dw_u} = rel_bus_i;

  logic ar_write_conflict_o, local_writes_only_o, any_write_in_flight_o;
  logic boom_queued_miss_or_unknown_o, forward_scalar_pending_o;
  logic dir_aw_read_fire_o, dir_burst_alloc_read_fire_o;
  logic burst_alloc_needs_read_o, dir_burst_read_valid_o;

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

  function automatic logic d_client(input logic [ID_W-1:0] id);
    return Inclusive && (id == ID_W'(2) || (ID_W >= 4 && (id & ID_W'('h8)) == ID_W'('h8)));
  endfunction

  typedef struct packed {
    logic                busy;
    logic                has_w;
    logic [XLEN-1:0]     addr;
    logic [ID_W-1:0]     id;
    logic [2:0]          size;
    logic [7:0]          len;
    logic [1:0]          burst;
    logic [3:0]          cache;
    logic [DataW-1:0]     wdata;
    logic [WordBytes-1:0] wstrb;
    logic                wlast;
    logic                posted;
    logic                forward_scalar;
    logic                local_hit;
    logic                local_miss;
    logic                lookup_ready;
    logic                lookup_hit;
    logic [WayBits-1:0]  lookup_way;
    logic [TagBits-1:0]  lookup_tag;
    logic [1:0]          lookup_state;
    logic                lookup_dirty;
    logic                lookup_clients;
    logic [WbufPtrW-1:0] rsp_slot;
  } wbuf_ent_t;

  typedef enum logic [1:0] {
    W_IDLE,
    W_AW,
    W_W,
    W_B
  } state_w_t;

  wbuf_ent_t wbuf[WbufDepth];
  state_w_t ws;
  logic [WbufPtrW-1:0] aw_wptr, w_wptr, d_rptr;
  logic put_push_ready, put_pop_valid, put_head_valid;
  logic [DataW-1:0] put_pop_data, drain_wdata;
  logic [WordBytes-1:0] put_pop_mask, drain_wstrb;
  logic put_pop_last, drain_wlast;
  logic w_lookup_now, w_lookup_ready, w_lookup_hit;
  logic [WayBits-1:0] w_lookup_way;

  // Internal burst & forward journal wires.
  logic burst_active, burst_allocate, burst_all_full, burst_segment_ready, burst_aw_pending;
  logic burst_input_started, burst_input_done, burst_w_done, burst_direct_hit;
  logic burst_put_pop_valid, burst_direct_hit_pop, burst_forward_pop_valid, burst_write_fire;
  logic burst_hit_update, burst_forward_ready, burst_lookup_required, burst_lookup_pending;
  logic burst_lookup_ready, burst_lookup_hit, burst_lookup_dirty, burst_lookup_clients;
  logic [WayBits-1:0] burst_lookup_way;
  logic [TagBits-1:0] burst_lookup_tag;
  logic [1:0] burst_lookup_state, burst_kind;
  logic [XLEN-1:0] burst_start, burst_addr;
  logic [L2_LINE_LEN-1:0] burst_fill_count;
  logic [ID_W-1:0] burst_id;
  logic [7:0] burst_len;
  logic [2:0] burst_size;
  logic [3:0] burst_cache;

  logic [2:0] forward_replay_state;
  logic forward_cache_pending, forward_log_clients_unused, forward_replay_b_match;
  logic forward_replay_probe_request, forward_replay_request, forward_replay_commit;
  logic [8:0] forward_log_count;
  logic [ForwardLogAddrBits-1:0] forward_log_addr;
  logic [WayBits-1:0] forward_log_way, error_lookup_way, dir_error_way;
  logic [DataW-1:0] forward_log_data;
  logic [WordBytes-1:0] forward_log_mask;
  logic [1:0] error_lookup_state;
  logic error_lookup_hit_q, write_response_error, dir_error_pending, dir_error_lookup_request;
  logic dir_error_hit, dir_error_inv, forward_scalar_probe_request, forward_scalar_write_request;
  logic forward_scalar_commit, forward_scalar_release_preempt;

  wire rs_parent_is_idle = rs_parent_i == R_IDLE;
  wire rs_parent_is_evict = rs_parent_i == R_EVICT_PROBE || evict_valid_i;
  wire l2_fill_in_progress = (rs_i == R_EVICT_PROBE) || (rs_i == R_MISS_INVALIDATE)
      || (rs_i == R_MISS_AR) || (rs_i == R_MISS_R) || (rs_i == R_STORE_MERGE_READ)
      || (rs_i == R_STORE_MERGE_LATCH) || (rs_i == R_STORE_MERGE_WRITE);
  wire read_bypass_in_progress = (rs_i == R_BYPASS_WAIT) || (rs_i == R_BYPASS_AR)
      || (rs_i == R_BYPASS_R);
  wire rs_is_evict_any = rs_i == R_EVICT_PROBE || rs_i == R_EVICT_AW || rs_i == R_EVICT_READ
      || rs_i == R_EVICT_W || rs_i == R_EVICT_B;
  wire forward_idle_grant = rs_parent_is_idle && !rs_rvalid_i && !cache_install_i && !ms_busy_i
      && cbo_state_i == C_IDLE && !release_pending_i && release_state_i == REL_IDLE
      && !burst_active;

  logic scalar_start, scalar_merge, follower_pending;
  logic [WbufDepth-1:0] follower_slots;
  logic [1:0] gather_timer;
  wire gathering = |gather_timer;

  rapt_l2_burst_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .ID_W(ID_W),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .TagBits(TagBits),
      .BoomBankedStore(BoomBankedStore)
  ) u_burst_ctrl (
      .clock,
      .reset,
      .s_awvalid_i,
      .s_awready_i(s_awready_o),
      .s_awaddr_i,
      .s_awid_i,
      .s_awlen_i,
      .s_awsize_i,
      .s_awburst_i,
      .s_awcache_i,
      .s_wvalid_i,
      .s_wready_i(s_wready_o),
      .s_wlast_i,
      .scalar_start_i(scalar_start),
      .scalar_merge_i(scalar_merge),
      .scalar_word_i(wbuf[w_wptr].addr[WordOffsetMsb:WordOffsetLsb]),
      .scalar_data_i(s_wdata_i),
      .scalar_mask_i(s_wstrb_i),
      .m_aw_fire_i(m_awvalid_i && m_awready_i),
      .m_w_fire_i(m_wvalid_i && m_wready_i),
      .m_b_fire_i(m_bvalid_i && m_bready_o),
      .put_head_valid_i(put_head_valid),
      .put_pop_data_i(put_pop_data),
      .put_pop_mask_i(put_pop_mask),
      .put_pop_last_i(put_pop_last),
      .rs_is_idle_i(rs_i == R_IDLE),
      .rs_is_burst_done_i(rs_i == R_BURST_DONE),
      .rs_is_burst_error_i(rs_i == R_BURST_ERROR),
      .dir_read_ready_i,
      .dir_write_ready_i,
      .dir_result_valid_i,
      .dir_result_for_burst_i,
      .dir_result_hit_i,
      .dir_result_way_i,
      .dir_result_tag_i,
      .dir_result_state_i,
      .dir_result_dirty_i,
      .dir_result_clients_i,
      .bank_write_word_ready_i,
      .release_pending_i,
      .cache_install_i,
      .dir_error_pending_i(dir_error_pending),
      .dir_demand_read_valid_i,
      .dir_aw_read_fire_i(dir_aw_read_fire_o),
      .dir_error_lookup_request_i(dir_error_lookup_request),
      .burst_active_o(burst_active),
      .burst_allocate_o(burst_allocate),
      .burst_alloc_needs_read_o,
      .burst_all_full_o(burst_all_full),
      .burst_segment_ready_o(burst_segment_ready),
      .burst_aw_pending_o(burst_aw_pending),
      .burst_input_started_o(burst_input_started),
      .burst_input_done_o(burst_input_done),
      .burst_w_done_o(burst_w_done),
      .burst_direct_hit_o(burst_direct_hit),
      .burst_put_pop_valid_o(burst_put_pop_valid),
      .burst_direct_hit_pop_o(burst_direct_hit_pop),
      .burst_forward_pop_valid_o(burst_forward_pop_valid),
      .burst_write_fire_o(burst_write_fire),
      .burst_hit_update_o(burst_hit_update),
      .burst_forward_ready_o(burst_forward_ready),
      .burst_lookup_required_o(burst_lookup_required),
      .burst_lookup_pending_o(burst_lookup_pending),
      .burst_lookup_ready_o(burst_lookup_ready),
      .burst_lookup_hit_o(burst_lookup_hit),
      .burst_lookup_way_o(burst_lookup_way),
      .burst_lookup_tag_o(burst_lookup_tag),
      .burst_lookup_state_o(burst_lookup_state),
      .burst_lookup_dirty_o(burst_lookup_dirty),
      .burst_lookup_clients_o(burst_lookup_clients),
      .dir_burst_read_valid_o,
      .burst_start_o(burst_start),
      .burst_addr_o(burst_addr),
      .burst_fill_count_o(burst_fill_count),
      .burst_id_o(burst_id),
      .burst_len_o(burst_len),
      .burst_size_o(burst_size),
      .burst_kind_o(burst_kind),
      .burst_cache_o(burst_cache),
      .burst_line_buf_o,
      .burst_mask_buf_o
  );

  logic [ID_W-1:0] b_id_q[WbufDepth];
  logic [1:0] b_resp_q[WbufDepth];
  logic b_ready_q[WbufDepth];
  logic [WbufPtrW-1:0] b_wptr, b_rptr, burst_rsp_slot;
  logic [WbufCntW-1:0] b_count;
  logic bq_full;
  logic [WbufDepth-1:0] forward_b_pending, forward_b_candidate, forward_b_after_head;
  logic forward_b_match, forward_scalar_head, forward_scalar_keep_client;
  logic [WbufPtrW-1:0] forward_b_slot;

  rapt_l2_forward_journal #(
      .XLEN(XLEN),
      .DataW(DataW),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .L2_N_WAYS(L2_N_WAYS),
      .TagBits(TagBits),
      .BoomBankedStore(BoomBankedStore),
      .WbufDepth(WbufDepth)
  ) u_forward_journal (
      .sram_ctrl_i,
      .clock,
      .reset,
      .ws_is_b_i(ws == W_B),
      .rs_is_evict_b_i(rs_i == R_EVICT_B),
      .cbo_is_b_i(cbo_state_i == C_B),
      .m_bvalid_i,
      .m_bready_i(m_bready_o),
      .m_bresp_i,
      // Until the outer WLAST drains, a matching B belongs to an older
      // forward. The journal still holds its previous slot before inner WLAST.
      .forward_b_match_i(forward_b_match && !burst_active),
      .forward_b_slot_i(forward_b_slot),
      .b_wptr_i(b_wptr),
      .forward_scalar_head_i(forward_scalar_head),
      .forward_scalar_own_i(Inclusive && wbuf[d_rptr].id == ID_W'(2)),
      .legacy_error_hit_i,
      .legacy_error_way_i,
      .burst_aw_forward_start_i(s_awvalid_i && s_awready_o && s_awlen_i != 8'd0
                                && !burst_alloc_needs_read_o),
      .burst_write_fire_i(burst_write_fire),
      .s_wlast_i,
      .forward_log_push_i(burst_hit_update),
      .burst_addr_i(burst_addr),
      .burst_lookup_way_i(burst_lookup_way),
      .burst_lookup_clients_i(burst_lookup_clients),
      .s_wdata_i,
      .s_wstrb_i,
      .dir_demand_read_valid_i,
      .dir_read_ready_i,
      .cache_install_i,
      .dir_result_valid_i,
      .dir_result_for_error_i,
      .dir_result_hit_i,
      .dir_result_way_i,
      .dir_result_clients_i,
      .release_pending_i,
      .bank_write_word_ready_i,
      .probe_ready_i,
      .idle_grant_i(forward_idle_grant),
      .boom_bank_line_busy_i,
      .dir_write_ready_i,
      .forward_replay_state_o(forward_replay_state),
      .forward_cache_pending_o(forward_cache_pending),
      .forward_log_count_o(forward_log_count),
      .forward_log_addr_o(forward_log_addr),
      .forward_log_way_o(forward_log_way),
      .forward_log_clients_o(forward_log_clients_unused),
      .forward_log_data_o(forward_log_data),
      .forward_log_mask_o(forward_log_mask),
      .forward_replay_b_match_o(forward_replay_b_match),
      .forward_replay_probe_request_o(forward_replay_probe_request),
      .forward_replay_request_o(forward_replay_request),
      .forward_replay_commit_o(forward_replay_commit),
      .error_lookup_state_o(error_lookup_state),
      .error_lookup_hit_o(error_lookup_hit_q),
      .error_lookup_way_o(error_lookup_way),
      .write_response_error_o(write_response_error),
      .dir_error_pending_o(dir_error_pending),
      .dir_error_lookup_request_o(dir_error_lookup_request),
      .dir_error_hit_o(dir_error_hit),
      .dir_error_way_o(dir_error_way),
      .dir_error_inv_o(dir_error_inv),
      .forward_scalar_probe_request_o(forward_scalar_probe_request),
      .forward_scalar_write_request_o(forward_scalar_write_request),
      .forward_scalar_commit_o(forward_scalar_commit),
      .forward_scalar_release_preempt_o(forward_scalar_release_preempt),
      .forward_scalar_keep_client_o(forward_scalar_keep_client)
  );

  assign w_lookup_now = BoomBankedStore && dir_result_valid_i && dir_result_for_aw_i
      && dir_aw_slot_i == w_wptr;
  assign w_lookup_ready = wbuf[w_wptr].lookup_ready || w_lookup_now;
  assign w_lookup_hit = w_lookup_now ? dir_result_hit_i : wbuf[w_wptr].lookup_hit;
  assign w_lookup_way = w_lookup_now ? dir_result_way_i : wbuf[w_wptr].lookup_way;

  if (BoomBankedStore && WbufDepth == 32 && DataW >= 64) begin : g_put_sram
    // Stage the next FIFO head on a pop. A newly arriving head bypasses
    // the RAM, including simultaneous replacement of the only queued beat.
    // Occupancy alone controls WREADY, as in the generic Put queue.
    logic [4:0] head_q, tail_q;
    logic [5:0] count_q;
    logic [WordBytes:0] sideband[32];
    logic [WordBytes:0] head_sideband;
    logic [DataW-1:0] bypass_data, ram_data;
    logic bypass_q;
    wire push = s_wvalid_i && s_wready_o && !follower_pending;
    wire pop = put_head_valid && put_pop_valid;
    wire fetch = pop && count_q > 1;
    wire bypass = push && (count_q == 0 || (pop && count_q == 1));
    wire [4:0] next_head = head_q + 1'b1;
    assign put_push_ready = !reset && count_q < 32;
    assign put_head_valid = !reset && count_q != 0;
    assign put_pop_data = bypass_q ? bypass_data : ram_data;
    assign {put_pop_mask, put_pop_last} = head_sideband;

    always_ff @(posedge clock) begin
      if (reset) begin
        head_q <= '0;
        tail_q <= '0;
        count_q <= '0;
        bypass_q <= 1'b0;
      end else begin
        if (push) tail_q <= tail_q + 1'b1;
        if (pop) head_q <= next_head;
        if (push != pop) count_q <= push ? count_q + 1'b1 : count_q - 1'b1;
        if (fetch || bypass) bypass_q <= bypass;
        if (push && !bypass) sideband[tail_q] <= {s_wstrb_i, s_wlast_i};
        if (fetch) head_sideband <= sideband[next_head];
        if (bypass) begin
          head_sideband <= {s_wstrb_i, s_wlast_i};
          bypass_data <= s_wdata_i;
        end
      end
    end

    for (genvar bank = 0; bank < DataW / 64; bank++) begin : g_bank
      rapt_sram_1r1w #(
          .ADDR_WIDTH(5),
          .DATA_WIDTH(64)
      ) u_payload (
          .sram_ctrl_i,
          .clock,
          .ren(fetch),
          .raddr(next_head),
          .rdata(ram_data[bank*64+:64]),
          .wen(push && !bypass),
          .waddr(tail_q),
          .wdata(s_wdata_i[bank*64+:64]),
          .bwe('1)
      );
    end
    `RAPT_SVA_IMPLY(clock, reset, L2_PUT_NO_COLLISION, fetch && push, next_head != tail_q)
    `RAPT_SVA_IMPLY(clock, reset, L2_PUT_CAPACITY, push, count_q < 32)
  end else if (BoomBankedStore) begin : g_put_buffer
    typedef struct packed {
      logic [DataW-1:0] data;
      logic [WordBytes-1:0] mask;
      logic last;
    } put_beat_t;
    put_beat_t incoming[1], head[1];
    wire push_valid[1], pop_ready[1];
    wire push_ready[1], head_valid[1];
    assign incoming[0] = {s_wdata_i, s_wstrb_i, s_wlast_i};
    // Only the head consumes a Put FIFO slot. Followers merge at W acceptance.
    assign push_valid[0] = s_wvalid_i && s_wready_o && !follower_pending;
    assign pop_ready[0] = put_pop_valid;
    rapt_stream_queue #(
        .ItemT(put_beat_t),
        .Depth(WbufDepth),
        .InWidth(1),
        .OutWidth(1),
        .ReclaimSameCycle(1'b0)
    ) u_put_buffer (
        .clock,
        .reset,
        .flush(1'b0),
        .in_valid(push_valid),
        .in_data(incoming),
        .in_ready(push_ready),
        .out_valid(head_valid),
        .out_ready(pop_ready),
        .out_data(head),
        .occupancy()
    );
    assign put_push_ready = push_ready[0];
    assign put_head_valid = head_valid[0];
    assign {put_pop_data, put_pop_mask, put_pop_last} = head[0];
  end else begin : g_no_put_buffer
    assign put_push_ready = 1'b1;
    assign put_pop_data   = '0;
    assign put_pop_mask   = '0;
    assign put_pop_last   = 1'b0;
    assign put_head_valid = 1'b0;
  end

  assign drain_wdata = BoomBankedStore ? put_pop_data : wbuf[d_rptr].wdata;
  assign drain_wstrb = BoomBankedStore ? put_pop_mask : wbuf[d_rptr].wstrb;
  assign drain_wlast = BoomBankedStore ? put_pop_last : wbuf[d_rptr].wlast;
  assign bq_full = (b_count == WbufCntW'(WbufDepth));

  for (genvar slot = 0; slot < WbufDepth; slot++) begin : g_forward_b_candidate
    assign forward_b_candidate[slot] = forward_b_pending[slot] && b_id_q[slot] == m_bid_i;
    if (slot == (1 << WbufPtrW) - 1) begin : g_last_encodable_slot
      assign forward_b_after_head[slot] = forward_b_candidate[slot];
    end else begin : g_compare_head
      assign forward_b_after_head[slot] = forward_b_candidate[slot] && WbufPtrW'(slot) >= b_rptr;
    end
  end

  wire [WbufDepth-1:0] forward_b_segment = |forward_b_after_head
      ? forward_b_after_head : forward_b_candidate;
  localparam int ForwardGroupSize = 6;
  localparam int ForwardGroups = (WbufDepth + ForwardGroupSize - 1) / ForwardGroupSize;
  logic [ForwardGroups-1:0] forward_group_valid;
  logic [WbufPtrW-1:0] forward_group_slot[ForwardGroups];

  for (genvar g = 0; g < ForwardGroups; g++) begin : g_forward_group
    localparam int Base = g * ForwardGroupSize;
    localparam int Remaining = WbufDepth - Base;
    localparam int Width = Remaining < ForwardGroupSize ? Remaining : ForwardGroupSize;
    wire [Width-1:0] members = forward_b_segment[Base+:Width];
    assign forward_group_valid[g] = |members;
    always_comb begin
      forward_group_slot[g] = '0;
      for (int i = Width - 1; i >= 0; i--)
      if (members[i]) forward_group_slot[g] = WbufPtrW'(Base + i);
    end
  end

  assign forward_b_match = |forward_b_candidate;
  always_comb begin
    forward_b_slot = '0;
    for (int g = ForwardGroups - 1; g >= 0; g--)
    if (forward_group_valid[g]) forward_b_slot = forward_group_slot[g];
  end

`ifdef RAPT_ASSERT_EN
  always_ff @(posedge clock) begin : p_forward_b_oldest
    int unsigned slot;
    logic reference_match;
    logic [WbufPtrW-1:0] reference_slot;
    if (!reset) begin
      reference_match = 1'b0;
      reference_slot  = '0;
      for (int offset = 0; offset < WbufDepth; offset++) begin
        slot = int'(b_rptr) + offset;
        if (slot >= WbufDepth) slot -= WbufDepth;
        if (!reference_match && forward_b_pending[slot] && b_id_q[slot] == m_bid_i) begin
          reference_match = 1'b1;
          reference_slot  = WbufPtrW'(slot);
        end
      end
      assert (forward_b_match == reference_match
              && (!reference_match || forward_b_slot == reference_slot))
      else $fatal(1, "L2 forwarded B response did not select oldest matching slot");
    end
  end
`endif

  logic [WbufDepth-1:0] wbuf_busy, wbuf_miss_or_unknown, wbuf_forward_scalar;
  logic [WbufDepth-1:0] wbuf_ar_alias, wbuf_nonlocal;

  for (genvar slot = 0; slot < WbufDepth; slot++) begin : g_wbuf_status
    assign wbuf_ar_alias[slot] = wbuf[slot].busy
        && wbuf[slot].addr[IndexMsb:IndexLsb] == s_araddr_i[IndexMsb:IndexLsb];
    assign wbuf_nonlocal[slot] = wbuf[slot].busy && !wbuf[slot].posted;
    `RAPT_SVA_IMPLY(clock, reset, L2_ALLOC_WRITE_SET,
                    !Inclusive && ms_alloc_invalidate_i && wbuf[slot].busy,
                    wbuf[slot].addr[IndexMsb:IndexLsb] != r_idx_i)
    `RAPT_SVA_IMPLY(clock, reset, L2_INSTALL_WRITE_SET,
                    !Inclusive && ms_complete_valid_i && wbuf[slot].busy,
                    wbuf[slot].addr[IndexMsb:IndexLsb] != ms_complete_set_i)
    assign wbuf_busy[slot] = wbuf[slot].busy;
    assign wbuf_miss_or_unknown[slot] = wbuf[slot].busy
        && (!wbuf[slot].lookup_ready || !wbuf[slot].lookup_hit
            || (wbuf[slot].lookup_clients && !d_client(wbuf[slot].id)));
    assign wbuf_forward_scalar[slot] = wbuf[slot].busy && wbuf[slot].forward_scalar;
  end

  assign ar_write_conflict_o = |wbuf_ar_alias;
  assign boom_queued_miss_or_unknown_o = |wbuf_miss_or_unknown;
  assign local_writes_only_o = BoomBankedStore && !Inclusive && !burst_active
      && !(|forward_b_pending) && !(|wbuf_nonlocal) && !boom_queued_miss_or_unknown_o;
  assign any_write_in_flight_o = burst_active || |wbuf_busy || |forward_b_pending;
  assign forward_scalar_pending_o = |wbuf_forward_scalar;
  assign forward_scalar_head = wbuf_forward_scalar[d_rptr] && wbuf[d_rptr].has_w;

  logic [XLEN-1:0] w_snoop_addr;
  logic w_hit_q, w_hit_update;
  logic [WayBits-1:0] w_hit_way;

  wire w_clients = w_lookup_now ? dir_result_clients_i : wbuf[w_wptr].lookup_clients;
  wire w_needs_probe = Inclusive && w_clients && !d_client(wbuf[w_wptr].id);
  assign w_snoop_addr = wbuf[w_wptr].addr;
  always_comb begin
    if (BoomBankedStore) begin
      w_hit_way = w_lookup_way;
      w_hit_q   = w_lookup_ready && w_lookup_hit && !w_needs_probe;
    end else begin
      w_hit_way = legacy_w_hit_way_i;
      w_hit_q   = legacy_w_hit_i;
    end
  end

  assign put_pop_valid = burst_put_pop_valid || burst_forward_pop_valid
      || (BoomBankedStore && !burst_active && wbuf[d_rptr].busy && wbuf[d_rptr].has_w
          && ((ws == W_IDLE && (rs_i == R_STORE_DONE || rs_i == R_STORE_ERROR
                              || wbuf[d_rptr].local_hit))
              || (ws == W_B && m_bvalid_i && m_bready_o)));

  always_comb begin
    w_hit_update = 1'b0;
    // A follower only updates the gather buffer. It cannot also consume
    // the cache write port, even if stale metadata still indicates a hit.
    if (!burst_active && !follower_pending && s_wvalid_i && s_wready_o
        && (!BoomBankedStore || wbuf[w_wptr].posted) && cacheable(
            w_snoop_addr
        ) && |wbuf[w_wptr].cache[3:2] && w_hit_q) begin
      w_hit_update = 1'b1;
    end
  end

  wire l2_aw_same_line = (s_awaddr_i[XLEN-1:OffsetBits] == r_addr_i[XLEN-1:OffsetBits]);
  wire dir_aw_needs_read = BoomBankedStore && s_awvalid_i && s_awlen_i == 8'd0
      && cacheable_line(s_awaddr_i) && |s_awcache_i[3:2];
  wire aw_during_hit = !Inclusive && rs_i == R_HIT_DATA && dir_lookup_hold_valid_i
      && dir_aw_needs_read && s_awcache_i[0] && !cache_install_i
      && s_awaddr_i[IndexMsb:IndexLsb] != r_idx_i
      && r_burst_i == 2'b01 && r_size_i == 3'(ByteOffsetBits)
      && r_addr_i[ByteOffsetBits-1:0] == '0
      && int'(r_addr_i[WordOffsetMsb:WordOffsetLsb]) + int'(r_len_i) < LineSize;
  wire aw_lookup = dir_aw_needs_read || burst_alloc_needs_read_o;
  `RAPT_SVA_IMPLY(clock, reset, L2_AW_DIRECTORY_CONTENDERS, aw_lookup && s_awready_o,
                  !dir_demand_read_valid_i)

  // A banked miss already excludes readers, other misses, the CBO scanner
  // and unrelated directory writes. Keep the head and its victim reservation
  // live while gathering consecutive bufferable writes of the same class.
  // A following AW borrows the free tail slot until its W arrives. A delayed
  // W must never hold an older B hostage: after timeout look the saved AW up
  // afresh, even if the previous eviction or refill failed.
  wire same_target = s_awaddr_i[XLEN-1:OffsetBits] == wbuf[d_rptr].addr[XLEN-1:OffsetBits]
      && s_awcache_i == wbuf[d_rptr].cache && s_awlen_i == 0
      && d_client(s_awid_i) == d_client(wbuf[d_rptr].id);
  wire read_hazard = s_arvalid_i
      && s_araddr_i[XLEN-1:OffsetBits] == wbuf[d_rptr].addr[XLEN-1:OffsetBits];
  wire stop_gather = burst_all_full || bq_full || read_hazard || cbo_busy_i || release_pending_i
      || (!follower_pending && s_awvalid_i && !same_target);
  wire follower_ready = gathering && !stop_gather && !follower_pending && same_target
      && !wbuf[aw_wptr].busy && rs_parent_is_idle && !rs_rvalid_i && !ms_busy_i;
  wire follower_aw = s_awvalid_i && follower_ready;
  assign replay_aw_o = follower_pending && !gathering && d_rptr == aw_wptr
      && rs_parent_is_idle && !rs_rvalid_i && !cache_install_i && dir_read_ready_i;
  assign drain_group_o = |follower_slots;
  assign drain_owned_hit_o = wbuf[d_rptr].lookup_hit;

  wire normal_awready = wipe_done_i && dir_ready_i && !ms_busy_i && !release_pending_i
      && !boom_bank_line_busy_i
      && !forward_cache_pending
      && !forward_scalar_pending_o
      && (!cbo_busy_i || (cbo_state_i == C_IDLE && l1d_writeback_pending_i)) && !burst_active
      && !rs_parent_is_evict
      && !(BoomBankedStore && (boom_queued_miss_or_unknown_o
          || !aw_during_hit && (!rs_parent_is_idle || rs_rvalid_i)))
      && !(BoomBankedStore && dir_error_pending)
      && (!aw_lookup || dir_read_ready_i)
      && (s_awlen_i != 8'd0
          ? (!burst_active && !(|wbuf_busy)
              && (!burst_alloc_needs_read_o || !(|forward_b_pending))
              && !bq_full && rs_parent_is_idle && !rs_rvalid_i && !cache_install_i)
          : (!wbuf[aw_wptr].busy && !(|forward_b_pending)
              && !bq_full && !read_bypass_in_progress
              && !(l2_fill_in_progress && l2_aw_same_line)));

  assign s_awready_o = follower_ready || normal_awready;
  assign dir_aw_read_fire_o = (dir_aw_needs_read && normal_awready) || replay_aw_o;
  assign dir_burst_alloc_read_fire_o = burst_alloc_needs_read_o && s_awready_o;

  wire wbuf_w_pending = wbuf[w_wptr].busy && !wbuf[w_wptr].has_w;
  assign s_wready_o = burst_active
      ? (!bq_full && !boom_bank_line_busy_i && (burst_allocate || !release_pending_i)
         && (BoomBankedStore
             ? !burst_input_done && put_push_ready
                 && (burst_allocate ? burst_lookup_ready
                     : burst_forward_ready
                         && (!burst_lookup_required || !burst_lookup_hit
                             || bank_write_word_ready_i))
             : !burst_aw_pending && !burst_w_done && m_wready_i && burst_forward_ready))
      : follower_pending ? gathering && !bq_full
      : wbuf_w_pending && !bq_full && put_push_ready
          && !forward_scalar_head
          && !cache_install_i && !boom_bank_line_busy_i
          && (!BoomBankedStore || w_lookup_ready)
          && !(BoomBankedStore && (l2_fill_in_progress || dir_error_pending || rs_is_evict_any))
          && (!BoomBankedStore || !w_hit_q || dir_write_ready_i)
          && (!BoomBankedStore || !w_hit_q || bank_write_word_ready_i);

  assign s_bvalid_o = (b_count != 0) && b_ready_q[b_rptr];
  assign s_bid_o = b_id_q[b_rptr];
  assign s_bresp_o = b_resp_q[b_rptr];

  wire drain_awvalid = ws == W_IDLE && wbuf[d_rptr].busy && wbuf[d_rptr].has_w
      && !wbuf[d_rptr].local_hit && !wbuf[d_rptr].local_miss;
  assign m_wr_bus_o = {
    burst_active ? burst_aw_pending && !burst_allocate : drain_awvalid,
    burst_active ? burst_start : wbuf[d_rptr].addr,
    burst_active ? burst_id : wbuf[d_rptr].id,
    burst_active ? burst_len : wbuf[d_rptr].len,
    burst_active ? burst_size : wbuf[d_rptr].size,
    burst_active ? burst_kind : wbuf[d_rptr].burst,
    burst_active ? burst_cache : wbuf[d_rptr].cache,
    burst_active
        ? (!burst_allocate && !burst_aw_pending && !burst_w_done
            && (BoomBankedStore ? burst_input_started && put_head_valid
                                : s_wvalid_i && burst_forward_ready))
        : ws == W_W,
    burst_active ? (BoomBankedStore ? put_pop_data : s_wdata_i) : drain_wdata,
    burst_active ? (BoomBankedStore ? put_pop_mask : s_wstrb_i) : drain_wstrb,
    burst_active ? (BoomBankedStore ? put_pop_last : s_wlast_i) : drain_wlast
  };

  wire scalar_b_ready = m_bresp_i != 2'b00
      || (error_lookup_state == E_WRITE && (!error_lookup_hit_q || forward_scalar_commit));
  wire error_b_ready = !dir_error_pending || (error_lookup_state == E_WRITE
      && !cache_install_i && (!dir_error_hit || dir_write_ready_i));
  wire drain_b_ready = ws == W_B && (forward_scalar_head ? scalar_b_ready : error_b_ready);
  wire burst_b_ready = !burst_allocate && !burst_aw_pending && burst_w_done;
  assign m_bready_o = forward_replay_state == F_DONE
      || (forward_replay_state == F_IDLE && !forward_replay_b_match
          && (cbo_state_i == C_B || rs_i == R_EVICT_B || forward_b_match
              || (burst_active ? burst_b_ready : drain_b_ready)));

  wire [IndexBits-1:0] write_error_idx = wbuf[d_rptr].addr[IndexMsb:IndexLsb];
  wire aw_is_cacheable = cacheable(s_awaddr_i);
  wire aw_is_cacheable_line = cacheable_line(s_awaddr_i);
  wire w_snoop_is_cacheable_line = cacheable_line(w_snoop_addr);
  wire scalar_fire = !burst_active && s_wvalid_i && s_wready_o && s_wlast_i;
  assign scalar_merge = scalar_fire && follower_pending;
  assign scalar_start = BoomBankedStore && scalar_fire && !follower_pending
      && wbuf[w_wptr].posted && w_snoop_is_cacheable_line && !w_hit_update;
  wire store_retire = rs_i == R_STORE_DONE || rs_i == R_STORE_ERROR;

  // B slots remain individually ordered, including different IDs and wrap.
  // Neither head nor followers can be acknowledged before the shared result.
  always_ff @(posedge clock) begin
    if (reset) begin
      gather_timer <= '0;
      follower_pending <= 1'b0;
      follower_slots <= '0;
    end else begin
      if (scalar_start) gather_timer <= '1;
      else if (gathering) begin
        if (stop_gather) gather_timer <= '0;
        else if (follower_aw || scalar_merge) gather_timer <= '1;
        else gather_timer <= gather_timer - 1'b1;
      end
      if (follower_aw) follower_pending <= 1'b1;
      else if (scalar_merge || replay_aw_o) follower_pending <= 1'b0;
      if (store_retire) follower_slots <= '0;
      else if (scalar_merge) follower_slots[b_wptr] <= 1'b1;
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, L2_GATHER_OWNER, gathering,
                  !burst_active && wbuf[d_rptr].busy && wbuf[d_rptr].local_miss)
  `RAPT_SVA_IMPLY(clock, reset, L2_GATHER_TAIL, follower_pending,
                  w_wptr == aw_wptr && wbuf[w_wptr].busy && !wbuf[w_wptr].has_w)
  `RAPT_SVA_IMPLY(clock, reset, L2_GATHER_RESPONSE, scalar_merge, !bq_full && !w_hit_update)

  always_ff @(posedge clock) begin
    if (reset) begin
      ws                <= W_IDLE;
      aw_wptr           <= '0;
      w_wptr            <= '0;
      d_rptr            <= '0;
      b_wptr            <= '0;
      b_rptr            <= '0;
      burst_rsp_slot    <= '0;
      b_count           <= '0;
      forward_b_pending <= '0;
      for (int i = 0; i < WbufDepth; i++) begin
        wbuf[i].busy <= 1'b0;
        wbuf[i].has_w <= 1'b0;
        wbuf[i].posted <= 1'b0;
        wbuf[i].forward_scalar <= 1'b0;
        wbuf[i].local_hit <= 1'b0;
        wbuf[i].local_miss <= 1'b0;
        wbuf[i].lookup_ready <= 1'b0;
      end
    end else begin
      if (burst_active && burst_allocate && (rs_i == R_BURST_DONE || rs_i == R_BURST_ERROR)
          && burst_w_done) begin
        b_ready_q[burst_rsp_slot] <= 1'b1;
        b_resp_q[burst_rsp_slot]  <= rs_i == R_BURST_ERROR ? r_resp_i : 2'b00;
      end
      if (BoomBankedStore && burst_forward_pop_valid && put_pop_last)
        forward_b_pending[burst_rsp_slot] <= 1'b1;
      if (forward_b_match && m_bvalid_i && m_bready_o) begin
        forward_b_pending[forward_b_slot] <= 1'b0;
        b_ready_q[forward_b_slot] <= 1'b1;
        b_resp_q[forward_b_slot] <= m_bresp_i;
      end else if (!BoomBankedStore && burst_active && !burst_allocate
                   && !burst_aw_pending && burst_w_done && m_bvalid_i && m_bready_o) begin
        b_ready_q[burst_rsp_slot] <= 1'b1;
        b_resp_q[burst_rsp_slot]  <= m_bresp_i;
      end
      if (BoomBankedStore && dir_result_valid_i && dir_result_for_aw_i) begin
        wbuf[dir_aw_slot_i].lookup_ready <= 1'b1;
        wbuf[dir_aw_slot_i].lookup_hit <= dir_result_hit_i;
        wbuf[dir_aw_slot_i].lookup_way <= dir_result_way_i;
        wbuf[dir_aw_slot_i].lookup_tag <= dir_result_tag_i;
        wbuf[dir_aw_slot_i].lookup_state <= dir_result_state_i;
        wbuf[dir_aw_slot_i].lookup_dirty <= dir_result_dirty_i;
        wbuf[dir_aw_slot_i].lookup_clients <= dir_result_clients_i;
      end
      if (BoomBankedStore) begin
        for (int i = 0; i < WbufDepth; i++) begin
          automatic logic [WayBits-1:0] saved_way;
          automatic logic replaced, invalidated;
          saved_way = dir_result_valid_i && dir_result_for_aw_i && dir_aw_slot_i == WbufPtrW'(i)
              ? dir_result_way_i : wbuf[i].lookup_way;
          replaced = cache_install_i && wbuf[i].addr[IndexMsb:IndexLsb] == install_idx_i
              && saved_way == install_way_i;
          invalidated = dir_error_inv && wbuf[i].addr[IndexMsb:IndexLsb] == write_error_idx
              && saved_way == dir_error_way;
          if (wbuf[i].busy && !wbuf[i].has_w && (replaced || invalidated))
            wbuf[i].lookup_hit <= 1'b0;
        end
      end
      unique case (ws)
        W_IDLE: begin
          if (store_retire) begin
            for (int i = 0; i < WbufDepth; i++) begin
              if (follower_slots[i]) begin
                b_ready_q[i] <= 1'b1;
                b_resp_q[i] <= rs_i == R_STORE_DONE ? 2'b00 : r_resp_i;
              end
            end
            b_ready_q[wbuf[d_rptr].rsp_slot] <= 1'b1;
            b_resp_q[wbuf[d_rptr].rsp_slot] <= rs_i == R_STORE_DONE ? 2'b00 : r_resp_i;
            wbuf[d_rptr].busy <= 1'b0;
            wbuf[d_rptr].has_w <= 1'b0;
            d_rptr <= (d_rptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (d_rptr + 1'b1);
          end else if (!burst_active && wbuf[d_rptr].busy && wbuf[d_rptr].has_w
              && wbuf[d_rptr].local_hit) begin
            if (!wbuf[d_rptr].posted) begin
              b_ready_q[wbuf[d_rptr].rsp_slot] <= 1'b1;
              b_resp_q[wbuf[d_rptr].rsp_slot]  <= 2'b00;
            end
            wbuf[d_rptr].busy <= 1'b0;
            wbuf[d_rptr].has_w <= 1'b0;
            d_rptr <= (d_rptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (d_rptr + 1'b1);
          end else if (!burst_active && rs_i != R_EVICT_AW && cbo_state_i != C_AW
                       && m_awvalid_i && m_awready_i)
            ws <= W_W;
        end
        W_W: begin
          if (m_wready_i) ws <= W_B;
        end
        W_B: begin
          if (m_bvalid_i && m_bready_o) begin
            if (!wbuf[d_rptr].posted) begin
              b_ready_q[wbuf[d_rptr].rsp_slot] <= 1'b1;
              b_resp_q[wbuf[d_rptr].rsp_slot]  <= m_bresp_i;
            end
            wbuf[d_rptr].busy  <= 1'b0;
            wbuf[d_rptr].has_w <= 1'b0;
            d_rptr             <= (d_rptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (d_rptr + 1'b1);
            ws                 <= W_IDLE;
          end
        end
        default: ws <= W_IDLE;
      endcase
      if (s_awvalid_i && s_awready_o && s_awlen_i == 8'd0) begin
        wbuf[aw_wptr].busy <= 1'b1;
        wbuf[aw_wptr].has_w <= 1'b0;
        wbuf[aw_wptr].addr <= s_awaddr_i;
        wbuf[aw_wptr].id <= s_awid_i;
        wbuf[aw_wptr].size <= s_awsize_i;
        wbuf[aw_wptr].len <= s_awlen_i;
        wbuf[aw_wptr].burst <= s_awburst_i;
        wbuf[aw_wptr].cache <= s_awcache_i;
        wbuf[aw_wptr].posted <= aw_is_cacheable && s_awcache_i[0] && |s_awcache_i[3:2];
        wbuf[aw_wptr].forward_scalar <= BoomBankedStore && !s_awcache_i[0]
            && |s_awcache_i[3:2] && aw_is_cacheable_line;
        wbuf[aw_wptr].local_hit <= 1'b0;
        wbuf[aw_wptr].local_miss <= 1'b0;
        wbuf[aw_wptr].lookup_ready <= !dir_aw_read_fire_o && !follower_aw;
        wbuf[aw_wptr].lookup_hit <= 1'b0;
      end
      if ((s_awvalid_i && normal_awready && s_awlen_i == 0) || replay_aw_o)
        aw_wptr <= (aw_wptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (aw_wptr + 1'b1);
      if (scalar_merge) begin
        wbuf[w_wptr].busy <= 1'b0;
        b_id_q[b_wptr] <= wbuf[w_wptr].id;
        b_resp_q[b_wptr] <= 2'b00;
        b_ready_q[b_wptr] <= 1'b0;
        b_wptr <= (b_wptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (b_wptr + 1'b1);
      end else if (!burst_active && s_wvalid_i && s_wready_o) begin
        wbuf[w_wptr].wdata <= s_wdata_i;
        wbuf[w_wptr].wstrb <= s_wstrb_i;
        wbuf[w_wptr].wlast <= s_wlast_i;
        wbuf[w_wptr].local_hit <= BoomBankedStore && w_hit_update && wbuf[w_wptr].posted;
        wbuf[w_wptr].local_miss <= BoomBankedStore && wbuf[w_wptr].posted
            && w_snoop_is_cacheable_line && !w_hit_update;
        if (s_wlast_i) begin
          wbuf[w_wptr].has_w <= 1'b1;
          wbuf[w_wptr].rsp_slot <= b_wptr;
          w_wptr <= (w_wptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (w_wptr + 1'b1);
          b_id_q[b_wptr] <= wbuf[w_wptr].id;
          b_resp_q[b_wptr] <= 2'b00;
          b_ready_q[b_wptr] <= wbuf[w_wptr].posted
              && !(BoomBankedStore && w_snoop_is_cacheable_line && !w_hit_update);
          b_wptr <= (b_wptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (b_wptr + 1'b1);
        end
      end
      if (burst_write_fire && s_wlast_i) begin
        burst_rsp_slot <= b_wptr;
        b_id_q[b_wptr] <= burst_id;
        b_resp_q[b_wptr] <= 2'b00;
        b_ready_q[b_wptr] <= 1'b0;
        b_wptr <= (b_wptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (b_wptr + 1'b1);
      end
      if (s_bvalid_o && s_bready_i) begin
        b_ready_q[b_rptr] <= 1'b0;
        b_resp_q[b_rptr] <= 2'b00;
        b_rptr <= (b_rptr == WbufPtrW'(WbufDepth - 1)) ? '0 : (b_rptr + 1'b1);
      end
      b_count <= b_count
                 + WbufCntW'((s_wvalid_i && s_wready_o && s_wlast_i) ? 1 : 0)
                 - WbufCntW'((s_bvalid_o && s_bready_i) ? 1 : 0);
    end
  end

  assign ws_o = ws;
  assign aw_wptr_o = aw_wptr;
  assign d_rptr_o = d_rptr;
  assign b_count_o = b_count;
  assign drain_bus_o = {
    !gathering && wbuf[d_rptr].busy && wbuf[d_rptr].has_w && wbuf[d_rptr].local_miss
        && wbuf[d_rptr].lookup_ready,
    wbuf[d_rptr].addr, wbuf[d_rptr].id, wbuf[d_rptr].cache, wbuf[d_rptr].lookup_way,
    wbuf[d_rptr].lookup_tag, wbuf[d_rptr].lookup_state, wbuf[d_rptr].lookup_dirty,
    wbuf[d_rptr].lookup_clients, drain_wdata, drain_wstrb
  };
  assign burst_bus_o = {
    burst_active, burst_allocate, burst_all_full, burst_segment_ready, burst_w_done,
    burst_direct_hit, burst_direct_hit_pop, burst_write_fire, burst_hit_update,
    burst_lookup_pending, burst_lookup_ready, burst_lookup_hit, burst_lookup_way,
    burst_lookup_tag, burst_lookup_state, burst_lookup_dirty, burst_lookup_clients,
    burst_start, burst_addr, burst_fill_count, burst_id, burst_cache
  };
  assign fwd_bus_o = {
    forward_replay_state, forward_cache_pending, forward_log_count, forward_log_addr,
    forward_log_way, forward_log_data, forward_log_mask, forward_replay_probe_request,
    forward_replay_request, forward_replay_commit, error_lookup_way, write_response_error,
    dir_error_pending, dir_error_lookup_request, dir_error_way, dir_error_inv,
    forward_scalar_probe_request, forward_scalar_write_request, forward_scalar_commit,
    forward_scalar_release_preempt, forward_scalar_keep_client
  };
  assign put_pop_data_o = put_pop_data;
  assign put_pop_mask_o = put_pop_mask;
  assign w_stat_bus_o = {
    w_hit_update, w_hit_way, w_snoop_addr, wbuf[w_wptr].id, wbuf[w_wptr].lookup_clients,
    w_lookup_now, wbuf_w_pending, |wbuf_busy, |wbuf_nonlocal, |forward_b_pending,
    ar_write_conflict_o, local_writes_only_o, any_write_in_flight_o, boom_queued_miss_or_unknown_o,
    forward_scalar_pending_o, aw_during_hit, dir_aw_read_fire_o, dir_burst_alloc_read_fire_o,
    burst_alloc_needs_read_o, dir_burst_read_valid_o
  };
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
