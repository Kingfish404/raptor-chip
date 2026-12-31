// L2 directory & data-bank port arbiter, lookup metadata holder, probe mux,
// streaming-hit detector, and legacy flop tag/valid array.
`include "rapt.svh"
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_dir_arb #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int ID_W = 4,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter bit BulkSetClear = 1'b0,
    parameter bit Inclusive = 1'b1,
    parameter int WbufDepth = BoomBankedStore ? 40 : 2,
    parameter int LineSize = 1 << L2_LINE_LEN,
    parameter int NSets = 1 << L2_LEN,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int WbufPtrW = $clog2(WbufDepth),
    parameter int WordBytes = DataW / 8,
    parameter int OffsetBits = L2_LINE_LEN + $clog2(WordBytes),
    parameter int ForwardLogAddrBits = OffsetBits + L2_LEN + TagBits,
    parameter int ReadWrapBits = $clog2(16 * WordBytes),
    parameter int SecondaryPayloadBits = XLEN + ID_W + 18,
    parameter int SArBusW = XLEN + ID_W + 19,
    parameter int DirResBusW = WayBits + TagBits + 6,
    parameter int DirLkpBusW = WayBits + TagBits + 5,
    parameter int DirWrBusW = L2_LEN + WayBits + TagBits + 6,
    parameter int RReqBusW = XLEN + ID_W + ReadWrapBits + 2 * L2_LINE_LEN + 24,
    parameter int InstallBusW = 2 * L2_LEN + TagBits + WayBits + 4,
    parameter int VictimBusW = WayBits + TagBits + L2_LINE_LEN + 2,
    parameter int MsMetaBusW = XLEN + ID_W + L2_LEN + 2 * WayBits + TagBits + 5,
    parameter int BurstBusW = 2 * XLEN + ID_W + WayBits + TagBits + L2_LINE_LEN + 20,
    parameter int FwdBusW = ForwardLogAddrBits + 3 * WayBits + DataW + WordBytes + 25,
    parameter int BankPortBusW = 3 * L2_LEN + 3 * WayBits + 3 * L2_LINE_LEN + 5,
    parameter int MsCtrlBusW = 44,
    parameter int WStatBusW = XLEN + WayBits + ID_W + 17,
    parameter int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19,
    parameter int CboBusW = 2 * L2_LEN + WayBits + L2_LINE_LEN + 50
) (
    input  logic                            clock,
    input  logic                            reset,
    // Read-FSM & upstream AR/W/R status
    input  logic [4:0]                      rs_i,
    input  logic                            rs_rvalid_i,
    input  logic                            s_rready_i,
    input  logic [SArBusW-1:0]              s_ar_bus_i,
    input  logic                            ar_cache_lookup_i,
    input  logic [XLEN-1:0]                 s_awaddr_i,
    input  logic                            s_wvalid_i,
    input  logic [WordBytes-1:0]            s_wstrb_i,
    input  logic [RReqBusW-1:0]             r_req_bus_i,
    input  logic [XLEN-1:0]                 r_next_addr_i,
    input  logic [WayBits-1:0]              r_selected_way_i,
    input  logic [VictimBusW-1:0]           victim_bus_i,
    input  logic                            m_w_fire_i,
    input  logic                            m_rvalid_i,
    input  logic [ID_W-1:0]                 m_rid_i,
    input  logic [1:0]                      m_rresp_i,
    input  logic                            m_rlast_i,
    input  logic [ID_W-1:0]                 m_arid_i,
    input  logic [InstallBusW-1:0]          install_bus_i,
    // Directory & bank raw status
    input  logic                            dir_read_ready_i,
    input  logic                            dir_write_ready_i,
    input  logic [DirResBusW-1:0]           dir_res_bus_i,
    input  logic                            boom_bank_read_ready_i,
    input  logic                            boom_bank_sourcec_ready_i,
    input  logic                            boom_bank_sinkd_ready_i,
    input  logic                            boom_bank_line_busy_i,
    input  logic                            bank_write_word_ready_i,
    input  logic                            legacy_sram_stale_i,
    // Prefetcher & MSHR engine inputs
    input  logic                            pf_issue_i,
    input  logic [XLEN-1:0]                 pf_addr_i,
    input  logic [MsCtrlBusW-1:0]           ms_ctrl_bus_i,
    input  logic [SecondaryPayloadBits-1:0] ms_replay_payload_i,
    input  logic [MsMetaBusW-1:0]           ms_meta_bus_i,
    input  logic                            ms_source_active_i,
    input  logic                            ms_sinkd_valid_i,
    input  logic [L2_LEN-1:0]               ms_sinkd_set_i,
    input  logic [WayBits-1:0]              ms_sinkd_way_i,
    input  logic [L2_LINE_LEN-1:0]          ms_rbeat_i,
    input  logic                            ms_rready_i,
    // CBO, release, probe, write/burst/forward peer inputs
    input  logic [CboBusW-1:0]              cbo_bus_i,
    input  logic [NSets-1:0]                cbo_pending_i,
    input  logic [NSets-1:0]                cbo_mask_i,
    input  logic [RelBusW-1:0]              rel_bus_i,
    input  logic                            probe_release_valid_i,
    input  logic [XLEN-1:0]                 probe_release_addr_i,
    input  logic [WbufPtrW-1:0]             aw_wptr_i,
    input  logic [XLEN-1:0]                 drain_addr_i,
    input  logic [WStatBusW-1:0]            w_stat_bus_i,
    input  logic [BurstBusW-1:0]            burst_bus_i,
    input  logic [WordBytes-1:0]            burst_fill_mask_i,
    input  logic [FwdBusW-1:0]              fwd_bus_i,
    // Directory & lookup outputs
    output logic                            dir_lookup_hold_valid_o,
    output logic [DirLkpBusW-1:0]           dir_lkp_bus_o,
    output logic                            dir_result_for_aw_o,
    output logic                            dir_result_for_error_o,
    output logic                            dir_result_for_burst_o,
    output logic [WbufPtrW-1:0]             dir_aw_slot_o,
    output logic                            dir_demand_read_valid_o,
    output logic                            dir_read_valid_o,
    output logic [L2_LEN-1:0]               dir_read_set_o,
    output logic [TagBits-1:0]              dir_read_tag_o,
    output logic                            dir_client_mark_o,
    output logic                            hit_probe_commit_o,
    output logic                            burst_direct_commit_o,
    output logic [DirWrBusW-1:0]            dir_wr_bus_o,
    output logic                            dir_clear_valid_o,
    output logic [L2_LEN-1:0]               dir_clear_set_o,
    // Read/legacy hit outputs
    output logic                            r_hit_o,
    output logic [WayBits-1:0]              r_hit_way_o,
    output logic                            r_selected_resident_o,
    output logic                            legacy_w_hit_o,
    output logic [WayBits-1:0]              legacy_w_hit_way_o,
    output logic                            legacy_error_hit_o,
    output logic [WayBits-1:0]              legacy_error_way_o,
    // Probe outputs
    output logic                            probe_valid_o,
    output logic [XLEN-1:0]                 probe_addr_o,
    output logic                            probe_window_o,
    output logic                            probe_release_ready_o,
    // Bank & outer-R routing outputs
    output logic                            blocking_refill_streamed_o,
    output logic [BankPortBusW-1:0]         bank_port_bus_o,
    output logic [2:0]                      bank_sinkd_chunk_o,
    output logic                            m_rready_o,
    output logic                            w_cache_word_write_o,
    output logic [2:0]                      stream_next_chunk_o,
    output logic                            stream_put_conflict_o,
    output logic                            stream_hit_o,
    output logic                            evict_next_read_o,
    output logic [L2_LINE_LEN-1:0]          evict_read_word_o,
    output logic                            l2_sram_wblock_o
);
  localparam int IndexBits = L2_LEN;
  localparam int ByteOffsetBits = $clog2(WordBytes);
  localparam int WordOffsetLsb = ByteOffsetBits;
  localparam int WordOffsetMsb = ByteOffsetBits + L2_LINE_LEN - 1;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;

  localparam logic [4:0] R_IDLE = 5'd0, R_HIT = 5'd1, R_HIT_DATA = 5'd2;
  localparam logic [4:0] R_HIT_PROBE = 5'd3, R_HIT_PROBE_COMMIT = 5'd4;
  localparam logic [4:0] R_MISS_INVALIDATE = 5'd5, R_MISS_R = 5'd7;
  localparam logic [4:0] R_STORE_MERGE_WRITE = 5'd10, R_INSTALL_READ = 5'd12;
  localparam logic [4:0] R_BYPASS_R = 5'd17, R_EVICT_PROBE = 5'd19;
  localparam logic [4:0] R_EVICT_READ = 5'd20, R_EVICT_W = 5'd21, R_BURST_PUT_WRITE = 5'd27;
  localparam logic [3:0] C_IDLE = 4'd0, C_PROBE = 4'd4, C_CLEAR = 4'd9;
  localparam logic [1:0] REL_IDLE = 2'd0;
  localparam logic [2:0] F_PROBE = 3'd2;

  typedef struct packed {
    logic dirty;
    logic [1:0] state;
    logic client;
    logic [17:0] tag;
  } cbo_entry_t;
  cbo_entry_t cbo_entry;
  logic [3:0] cbo_state_i;
  logic cbo_busy_i, cbo_cand_u, cbo_apply_i, cbo_scan_u, cbo_exact_invalidate_i, cbo_active_broad_i;
  logic [L2_LEN-1:0] cbo_active_set_i, cbo_clear_set_i;
  logic [17:0] cbo_active_tag_i;
  logic [WayBits-1:0] cbo_way_i;
  logic [L2_LINE_LEN-1:0] cbo_word_u;
  logic [21:0] cbo_entry_i;
  assign {cbo_state_i, cbo_busy_i, cbo_cand_u, cbo_apply_i, cbo_scan_u, cbo_exact_invalidate_i,
          cbo_active_set_i, cbo_active_tag_i, cbo_active_broad_i, cbo_clear_set_i, cbo_way_i,
          cbo_word_u, cbo_entry_i} = cbo_bus_i;
  assign cbo_entry = cbo_entry_i;

  logic ms_busy_i, ms_da_u, ms_fr_u, ms_f2_u, ms_ac_u, ms_ic_u, ms_sm_u, ms_secondary_accept_i;
  logic ms_sr_u, ms_ss_u, ms_alloc_invalidate_i, ms_es_u, ms_li_u, ms_la_u, ms_cv_u;
  logic ms_direct_complete_i, ms_rv_u, ms_snd_u, ms_cap_u, ms_rp_u, ms_ra_u, ms_replay_issue_i;
  logic ms_replay_use_metadata_i;
  logic [2:0] ms_fs_u, ms_esl_u, ms_lsl_u, ms_rsl_u, ms_csl_u, ms_col_u, ms_rps_u;
  assign {ms_busy_i, ms_da_u, ms_fr_u, ms_f2_u, ms_fs_u, ms_ac_u, ms_ic_u, ms_sm_u,
          ms_secondary_accept_i, ms_sr_u, ms_ss_u, ms_alloc_invalidate_i, ms_es_u, ms_esl_u,
          ms_li_u, ms_la_u, ms_lsl_u, ms_rsl_u, ms_cv_u, ms_direct_complete_i, ms_csl_u, ms_rv_u,
          ms_col_u, ms_snd_u, ms_cap_u, ms_rp_u, ms_ra_u, ms_replay_issue_i,
          ms_replay_use_metadata_i, ms_rps_u} = ms_ctrl_bus_i;

  logic [1:0] release_state_i, release_dir_state_i;
  logic release_pending_i, rel_hv_u, rel_hc_u, release_head_has_data_i, release_dir_dirty_i;
  logic rel_nst_u, release_nested_candidate_i, rel_nr_u, release_lookup_fire_i;
  logic release_word_request_i, release_word_fire_i, release_dir_write_fire_i;
  logic [XLEN-1:0] release_head_addr_i;
  logic [DataW-1:0] rel_hd_u;
  logic [L2_LINE_LEN-1:0] release_word_i;
  logic [WayBits-1:0] release_way_i;
  logic [2:0] rel_ns_u;
  assign {release_state_i, release_pending_i, rel_hv_u, rel_hc_u, release_head_addr_i, rel_hd_u,
          release_head_has_data_i, release_word_i, release_way_i, release_dir_state_i,
          release_dir_dirty_i, rel_nst_u, rel_ns_u, release_nested_candidate_i, rel_nr_u,
          release_lookup_fire_i, release_word_request_i, release_word_fire_i,
          release_dir_write_fire_i} = rel_bus_i;

  logic w_hit_update_i, w_slot_lookup_clients_i, w_lookup_now_i, wbuf_w_pending_i, w_ba_u;
  logic wbuf_nonlocal_any_i, forward_b_pending_any_i, w_ac_u, w_lo_u, any_write_in_flight_i;
  logic w_qm_u, w_fs_u, w_dh_u, dir_aw_read_fire_i, dir_burst_alloc_read_fire_i, w_bn_u;
  logic dir_burst_read_valid_i;
  logic [WayBits-1:0] w_hit_way_i;
  logic [XLEN-1:0] w_snoop_addr_i;
  logic [ID_W-1:0] w_slot_id_i;
  assign {w_hit_update_i, w_hit_way_i, w_snoop_addr_i, w_slot_id_i, w_slot_lookup_clients_i,
          w_lookup_now_i, wbuf_w_pending_i, w_ba_u, wbuf_nonlocal_any_i, forward_b_pending_any_i,
          w_ac_u, w_lo_u, any_write_in_flight_i, w_qm_u, w_fs_u, w_dh_u, dir_aw_read_fire_i,
          dir_burst_alloc_read_fire_i, w_bn_u, dir_burst_read_valid_i} = w_stat_bus_i;

  // Unpack input buses and declare local signals packed onto output buses.
  logic s_arvalid_i, s_arready_i;
  logic [XLEN-1:0] s_araddr_i;
  logic [ID_W-1:0] s_arid_unused;
  logic [7:0] s_arlen_unused;
  logic [2:0] s_arsize_unused;
  logic [1:0] s_arburst_unused;
  logic [3:0] s_arcache_unused;
  assign {s_arvalid_i, s_arready_i, s_araddr_i, s_arid_unused, s_arlen_unused, s_arsize_unused,
          s_arburst_unused, s_arcache_unused} = s_ar_bus_i;

  logic [XLEN-1:0] r_addr_i;
  logic [ID_W-1:0] r_id_i;
  logic [7:0] r_len_i;
  logic [2:0] r_size_i;
  logic [1:0] r_burst_i, r_resp_i;
  logic [ReadWrapBits-1:0] r_wrap_mask_unused;
  logic [3:0] r_cache_i;
  logic [L2_LINE_LEN-1:0] r_word_i, r_fill_cnt_i;
  logic r_up_done_unused, r_store_fill_i, r_burst_fill_i, r_prefetch_i, r_client_marked_i;
  assign {r_addr_i, r_id_i, r_len_i, r_size_i, r_burst_i, r_wrap_mask_unused, r_cache_i, r_word_i,
          r_fill_cnt_i, r_resp_i, r_up_done_unused, r_store_fill_i, r_burst_fill_i,
          r_prefetch_i, r_client_marked_i} = r_req_bus_i;

  logic [WayBits-1:0] victim_way_i;
  logic [TagBits-1:0] victim_tag_i;
  logic victim_dirty_i, victim_clients_i;
  logic [L2_LINE_LEN-1:0] evict_word_i;
  assign {victim_way_i, victim_tag_i, victim_dirty_i, victim_clients_i,
          evict_word_i} = victim_bus_i;

  logic cache_install_i, install_streamed_unused, cache_install_dirty_i, wipe_done_i;
  logic [L2_LEN-1:0] install_idx_i, wipe_set_i;
  logic [TagBits-1:0] install_tag_i;
  logic [WayBits-1:0] install_way_i;
  assign {cache_install_i, install_streamed_unused, cache_install_dirty_i, install_idx_i,
          install_tag_i, install_way_i, wipe_set_i, wipe_done_i} = install_bus_i;

  logic dir_result_valid_i, dir_result_hit_i, dir_result_dirty_i, dir_result_clients_i;
  logic [WayBits-1:0] dir_result_way_i;
  logic [TagBits-1:0] dir_result_tag_i;
  logic [1:0] dir_result_state_i;
  assign {dir_result_valid_i, dir_result_hit_i, dir_result_way_i, dir_result_tag_i,
          dir_result_state_i, dir_result_dirty_i, dir_result_clients_i} = dir_res_bus_i;

  logic [TagBits-1:0] ms_replay_meta_tag_i;
  logic [1:0] ms_replay_meta_state_i;
  logic ms_replay_meta_dirty_i, ms_replay_meta_clients_i, ms_complete_prefetch_i;
  logic [WayBits-1:0] ms_replay_way_i, ms_complete_way_i;
  logic [L2_LEN-1:0] ms_complete_set_i;
  logic [XLEN-1:0] ms_complete_line_addr_i;
  logic [ID_W-1:0] ms_complete_id_i;
  assign {ms_replay_meta_tag_i, ms_replay_meta_state_i, ms_replay_meta_dirty_i,
          ms_replay_meta_clients_i, ms_replay_way_i, ms_complete_set_i, ms_complete_way_i,
          ms_complete_line_addr_i, ms_complete_id_i, ms_complete_prefetch_i} = ms_meta_bus_i;

  logic burst_active_i, burst_allocate_i, burst_all_full_i, burst_segment_ready_i;
  logic burst_w_done_unused, burst_direct_hit_i, burst_direct_hit_pop_i, burst_write_fire_i;
  logic burst_hit_update_i, burst_lookup_pending_unused, burst_lookup_ready_unused;
  logic burst_lookup_hit_unused, burst_lookup_dirty_unused, burst_lookup_clients_unused;
  logic [WayBits-1:0] burst_lookup_way_i;
  logic [TagBits-1:0] burst_lookup_tag_unused;
  logic [1:0] burst_lookup_state_unused;
  logic [XLEN-1:0] burst_start_i, burst_addr_i;
  logic [L2_LINE_LEN-1:0] burst_fill_count_i;
  logic [ID_W-1:0] burst_id_unused;
  logic [3:0] burst_cache_unused;
  assign {burst_active_i, burst_allocate_i, burst_all_full_i, burst_segment_ready_i,
          burst_w_done_unused, burst_direct_hit_i, burst_direct_hit_pop_i, burst_write_fire_i,
          burst_hit_update_i, burst_lookup_pending_unused, burst_lookup_ready_unused,
          burst_lookup_hit_unused, burst_lookup_way_i, burst_lookup_tag_unused,
          burst_lookup_state_unused, burst_lookup_dirty_unused, burst_lookup_clients_unused,
          burst_start_i, burst_addr_i, burst_fill_count_i, burst_id_unused,
          burst_cache_unused} = burst_bus_i;

  logic [2:0] forward_replay_state_i;
  logic forward_cache_pending_unused, forward_replay_probe_request_i, forward_replay_request_i;
  logic forward_replay_commit_i, write_response_error_i, dir_error_pending_unused;
  logic dir_error_lookup_request_i, dir_error_inv_i, forward_scalar_probe_request_i;
  logic forward_scalar_write_request_i, forward_scalar_commit_i;
  logic forward_scalar_release_preempt_unused, forward_scalar_keep_client_i;
  logic [8:0] forward_log_count_unused;
  logic [ForwardLogAddrBits-1:0] forward_log_addr_i;
  logic [WayBits-1:0] forward_log_way_i, error_lookup_way_i, dir_error_way_i;
  logic [DataW-1:0] forward_log_data_unused;
  logic [WordBytes-1:0] forward_log_mask_unused;
  assign {forward_replay_state_i, forward_cache_pending_unused, forward_log_count_unused,
          forward_log_addr_i, forward_log_way_i, forward_log_data_unused, forward_log_mask_unused,
          forward_replay_probe_request_i, forward_replay_request_i, forward_replay_commit_i,
          error_lookup_way_i, write_response_error_i, dir_error_pending_unused,
          dir_error_lookup_request_i, dir_error_way_i, dir_error_inv_i,
          forward_scalar_probe_request_i, forward_scalar_write_request_i, forward_scalar_commit_i,
          forward_scalar_release_preempt_unused, forward_scalar_keep_client_i} = fwd_bus_i;

  // Local signals packed onto output buses.
  logic dir_lookup_hit_o, dir_lookup_dirty_o, dir_lookup_clients_o;
  logic [WayBits-1:0] dir_lookup_way_o, dir_write_way_o;
  logic [TagBits-1:0] dir_lookup_tag_o, dir_write_tag_o;
  logic [1:0] dir_lookup_state_o, dir_write_state_o;
  logic dir_write_valid_o, dir_write_dirty_o, dir_write_clients_o;
  logic [L2_LEN-1:0] dir_write_set_o, bank_sinkd_set_o, bank_priority_set_o, bank_write_set_o;
  logic [WayBits-1:0] bank_sinkd_way_o, bank_priority_way_o, bank_write_way_o;
  logic [L2_LINE_LEN-1:0] bank_sinkd_word_o, bank_priority_word_o, bank_write_word_o;
  logic bank_sinkd_valid_o, bank_priority_word_valid_o, burst_put_word_valid_o;
  logic store_merge_word_valid_o, bank_write_word_valid_o;

  function automatic logic same_line(input logic [XLEN-1:0] a, b);
    return (rapt_pkg::canonical_addr(a) >> OffsetBits) ==
        (rapt_pkg::canonical_addr(b) >> OffsetBits);
  endfunction

  function automatic logic d_client_read_id(input logic [ID_W-1:0] id);
    return Inclusive && (id == ID_W'(2) || (ID_W >= 4 && (id & ID_W'('h8)) == ID_W'('h8)));
  endfunction

  wire [IndexBits-1:0] r_idx_q = r_addr_i[IndexMsb:IndexLsb];
  wire [TagBits-1:0] r_tag_q = TagBits'(rapt_pkg::canonical_addr(r_addr_i) >> TagLsb);
  wire [IndexBits-1:0] w_idx_q = w_snoop_addr_i[IndexMsb:IndexLsb];
  wire [TagBits-1:0] w_tag_q = TagBits'(rapt_pkg::canonical_addr(w_snoop_addr_i) >> TagLsb);
  wire [IndexBits-1:0] write_error_idx = drain_addr_i[IndexMsb:IndexLsb];
  wire [TagBits-1:0] write_error_tag = TagBits'(rapt_pkg::canonical_addr(drain_addr_i) >> TagLsb);
  wire hit_probe_active = rs_i == R_HIT_PROBE || rs_i == R_HIT_PROBE_COMMIT;

  // Legacy flop tag/valid arrays.
  logic line_valid[L2_N_WAYS][NSets];
  logic [TagBits-1:0] line_tag[L2_N_WAYS][NSets];
  logic dir_lookup_hold_hit, dir_lookup_hold_dirty, dir_lookup_hold_clients;
  logic [WayBits-1:0] dir_lookup_hold_way;
  logic [TagBits-1:0] dir_lookup_hold_tag;
  logic [1:0] dir_lookup_hold_state;
  logic r_lookup_killed;

  assign dir_lookup_hit_o = dir_lookup_hold_valid_o ? dir_lookup_hold_hit : dir_result_hit_i;
  assign dir_lookup_way_o = dir_lookup_hold_valid_o ? dir_lookup_hold_way : dir_result_way_i;
  assign dir_lookup_tag_o = dir_lookup_hold_valid_o ? dir_lookup_hold_tag : dir_result_tag_i;
  assign dir_lookup_state_o = dir_lookup_hold_valid_o ? dir_lookup_hold_state : dir_result_state_i;
  assign dir_lookup_dirty_o = dir_lookup_hold_valid_o ? dir_lookup_hold_dirty : dir_result_dirty_i;
  assign dir_lookup_clients_o =
      dir_lookup_hold_valid_o ? dir_lookup_hold_clients : dir_result_clients_i;
  assign r_selected_resident_o = BoomBankedStore ? !r_lookup_killed
      : line_valid[r_selected_way_i][r_idx_q] && line_tag[r_selected_way_i][r_idx_q] == r_tag_q;

  assign probe_valid_o = (rs_i == R_EVICT_PROBE && victim_clients_i && !release_pending_i)
      || (rs_i == R_HIT_PROBE && victim_clients_i && !release_pending_i)
      || (cbo_state_i == C_PROBE && cbo_entry.client && !release_pending_i)
      || forward_scalar_probe_request_i || forward_replay_probe_request_i;
  assign probe_window_o = Inclusive && (rs_i != R_IDLE || cbo_state_i != C_IDLE || ms_busy_i
      || any_write_in_flight_i || cache_install_i || boom_bank_line_busy_i || release_pending_i);
  assign probe_addr_o = forward_scalar_probe_request_i
      ? XLEN'({write_error_tag, write_error_idx, {OffsetBits{1'b0}}})
      : forward_replay_state_i == F_PROBE
      ? XLEN'({forward_log_addr_i[ForwardLogAddrBits-1:OffsetBits], {OffsetBits{1'b0}}})
      : cbo_state_i == C_PROBE
      ? XLEN'({cbo_entry.tag, cbo_active_set_i, {OffsetBits{1'b0}}})
      : XLEN'({victim_tag_i, r_idx_q, {OffsetBits{1'b0}}});
  assign probe_release_ready_o = BoomBankedStore && probe_release_valid_i
      && probe_valid_o && same_line(probe_release_addr_i, probe_addr_o)
      && !release_word_request_i;
  wire probe_release_fire = probe_release_valid_i && probe_release_ready_o;

  always_ff @(posedge clock) begin
    if (reset) begin
      dir_lookup_hold_valid_o <= 1'b0;
      dir_lookup_hold_hit <= 1'b0;
      dir_lookup_hold_way <= '0;
      dir_lookup_hold_tag <= '0;
      dir_lookup_hold_state <= '0;
      dir_lookup_hold_dirty <= 1'b0;
      dir_lookup_hold_clients <= 1'b0;
    end else if (ms_replay_issue_i && ms_replay_use_metadata_i) begin
      dir_lookup_hold_valid_o <= 1'b1;
      dir_lookup_hold_hit <= ms_replay_meta_state_i != 2'b00;
      dir_lookup_hold_way <= ms_replay_way_i;
      dir_lookup_hold_tag <= ms_replay_meta_tag_i;
      dir_lookup_hold_state <= ms_replay_meta_state_i;
      dir_lookup_hold_dirty <= ms_replay_meta_dirty_i;
      dir_lookup_hold_clients <= ms_replay_meta_clients_i;
    end else if (dir_demand_read_valid_o && dir_read_ready_i) begin
      dir_lookup_hold_valid_o <= 1'b0;
    end else if (dir_result_valid_i && !dir_result_for_aw_o && !dir_result_for_error_o
                 && !dir_result_for_burst_o && (rs_i == R_HIT || rs_i == R_HIT_DATA)) begin
      dir_lookup_hold_valid_o <= 1'b1;
      dir_lookup_hold_hit <= dir_result_hit_i;
      dir_lookup_hold_way <= dir_result_way_i;
      dir_lookup_hold_tag <= dir_result_tag_i;
      dir_lookup_hold_state <= dir_result_state_i;
      dir_lookup_hold_dirty <= dir_result_dirty_i;
      dir_lookup_hold_clients <= dir_result_clients_i;
    end
    if (!reset && (rs_i == R_HIT || hit_probe_active) && w_hit_update_i && same_line(
            w_snoop_addr_i, r_addr_i
        ))
      dir_lookup_hold_dirty <= 1'b1;
    if (!reset && hit_probe_commit_o) begin
      dir_lookup_hold_clients <= 1'b0;
      dir_lookup_hold_state <= 2'b11;
      dir_lookup_hold_dirty <= victim_dirty_i || dir_lookup_dirty_o;
    end
  end

  always_comb begin
    legacy_w_hit_o = 1'b0;
    legacy_w_hit_way_o = '0;
    legacy_error_hit_o = 1'b0;
    legacy_error_way_o = '0;
    if (BoomBankedStore) begin
      r_hit_way_o = dir_lookup_way_o;
      r_hit_o = dir_lookup_hit_o && !r_lookup_killed;
    end else begin
      r_hit_o = 1'b0;
      r_hit_way_o = '0;
      for (int way = 0; way < L2_N_WAYS; way++) begin
        if (line_valid[way][r_idx_q] && line_tag[way][r_idx_q] == r_tag_q) begin
          r_hit_o = 1'b1;
          r_hit_way_o = WayBits'(way);
        end
        if (line_valid[way][w_idx_q] && line_tag[way][w_idx_q] == w_tag_q) begin
          legacy_w_hit_o = 1'b1;
          legacy_w_hit_way_o = WayBits'(way);
        end
        if (line_valid[way][write_error_idx]
            && line_tag[way][write_error_idx] == write_error_tag) begin
          legacy_error_hit_o = 1'b1;
          legacy_error_way_o = WayBits'(way);
        end
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      dir_result_for_aw_o <= 1'b0;
      dir_result_for_error_o <= 1'b0;
      dir_result_for_burst_o <= 1'b0;
      dir_aw_slot_o <= '0;
    end else if (dir_read_valid_o && dir_read_ready_i) begin
      dir_result_for_aw_o <= dir_aw_read_fire_i;
      dir_result_for_error_o <= dir_error_lookup_request_i;
      dir_result_for_burst_o <= dir_burst_read_valid_i || dir_burst_alloc_read_fire_i;
      if (dir_aw_read_fire_i) dir_aw_slot_o <= aw_wptr_i;
    end else begin
      dir_result_for_aw_o <= 1'b0;
      dir_result_for_error_o <= 1'b0;
      dir_result_for_burst_o <= 1'b0;
    end
  end

  always_ff @(posedge clock) begin
    if (reset) r_lookup_killed <= 1'b0;
    else if ((dir_demand_read_valid_o && dir_read_ready_i)
             || (ms_replay_issue_i && ms_replay_use_metadata_i))
      r_lookup_killed <= 1'b0;
    else if (dir_error_inv_i && same_line(drain_addr_i, r_addr_i)) r_lookup_killed <= 1'b1;
  end

  // Directory read arbitration.
  wire dir_replay_read = ms_replay_issue_i && !ms_replay_use_metadata_i;
  wire dir_install_read = rs_i == R_INSTALL_READ && !l2_sram_wblock_o;
  wire dir_crossing_read = rs_i == R_HIT_DATA && r_selected_resident_o && !l2_sram_wblock_o
      && (!rs_rvalid_i || s_rready_i) && r_len_i != 8'd0 && !same_line(r_addr_i, r_next_addr_i);

  always_comb begin
    dir_demand_read_valid_o = 1'b0;
    dir_read_set_o = r_idx_q;
    dir_read_tag_o = r_tag_q;
    if (BoomBankedStore) begin
      if (rs_i == R_IDLE && s_arvalid_i && s_arready_i && ar_cache_lookup_i
          && !ms_secondary_accept_i) begin
        dir_demand_read_valid_o = 1'b1;
        dir_read_set_o = s_araddr_i[IndexMsb:IndexLsb];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(s_araddr_i) >> TagLsb);
      end else if (dir_replay_read) begin
        dir_demand_read_valid_o = 1'b1;
        dir_read_set_o = ms_replay_payload_i[ID_W+IndexLsb+:IndexBits];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(
            ms_replay_payload_i[ID_W+:XLEN]
        ) >> TagLsb);
      end else if (dir_crossing_read) begin
        dir_demand_read_valid_o = 1'b1;
        dir_read_set_o = r_next_addr_i[IndexMsb:IndexLsb];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(r_next_addr_i) >> TagLsb);
      end else if (dir_install_read) begin
        dir_demand_read_valid_o = 1'b1;
        dir_read_set_o = install_idx_i;
        dir_read_tag_o = install_tag_i;
      end else if (pf_issue_i) begin
        dir_demand_read_valid_o = 1'b1;
        dir_read_set_o = pf_addr_i[IndexMsb:IndexLsb];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(pf_addr_i) >> TagLsb);
      end
      if (!dir_demand_read_valid_o && dir_error_lookup_request_i) begin
        dir_read_set_o = write_error_idx;
        dir_read_tag_o = write_error_tag;
      end else if (!dir_demand_read_valid_o && release_lookup_fire_i
                   && !release_nested_candidate_i) begin
        dir_read_set_o = release_head_addr_i[IndexMsb:IndexLsb];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(release_head_addr_i) >> TagLsb);
      end else if (!dir_demand_read_valid_o && dir_burst_read_valid_i) begin
        dir_read_set_o = burst_allocate_i ? burst_start_i[IndexMsb:IndexLsb]
                                          : burst_addr_i[IndexMsb:IndexLsb];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(
            burst_allocate_i ? burst_start_i : burst_addr_i
        ) >> TagLsb);
      end else if (!dir_demand_read_valid_o) begin
        dir_read_set_o = s_awaddr_i[IndexMsb:IndexLsb];
        dir_read_tag_o = TagBits'(rapt_pkg::canonical_addr(s_awaddr_i) >> TagLsb);
      end
    end
  end
  assign dir_read_valid_o = dir_demand_read_valid_o || dir_error_lookup_request_i
      || (release_lookup_fire_i && !release_nested_candidate_i) || dir_aw_read_fire_i
      || dir_burst_read_valid_i || dir_burst_alloc_read_fire_i;
`ifndef SYNTHESIS
  always_ff @(posedge clock) begin
    if (!reset && release_lookup_fire_i && !release_nested_candidate_i)
      assert (!(dir_demand_read_valid_o || dir_error_lookup_request_i || dir_aw_read_fire_i
                || dir_burst_read_valid_i || dir_burst_alloc_read_fire_i))
      else $error("reserved C lookup collided with another directory read");
  end
`endif

  // SinkD & outer RREADY routing.
  assign blocking_refill_streamed_o = BoomBankedStore && (!r_burst_fill_i || !burst_all_full_i);
  wire blocking_refill_invalidate = BoomBankedStore && rs_i == R_MISS_INVALIDATE;
  wire blocking_refill_sinkd_valid = blocking_refill_streamed_o && rs_i == R_MISS_R
      && m_rvalid_i && m_rid_i == m_arid_i && m_rresp_i == 2'b00 && r_resp_i == 2'b00;
  assign bank_sinkd_valid_o = ms_sinkd_valid_i || blocking_refill_sinkd_valid;
  assign bank_sinkd_set_o = blocking_refill_sinkd_valid ? r_idx_q : ms_sinkd_set_i;
  assign bank_sinkd_way_o = blocking_refill_sinkd_valid ? victim_way_i : ms_sinkd_way_i;
  assign bank_sinkd_word_o = blocking_refill_sinkd_valid ? r_fill_cnt_i : ms_rbeat_i;

  wire blocking_last_dir_busy = release_dir_write_fire_i || cache_install_i
      || dir_error_inv_i || cbo_exact_invalidate_i;
`ifdef RAPT_SVA_ACTIVE
  wire blocking_refill_last = BoomBankedStore && rs_i == R_MISS_R && m_rvalid_i
      && m_rlast_i && m_rid_i == m_arid_i;
  `RAPT_SVA_IMPLY(clock, reset, L2_LAST_REFILL_DIR, blocking_refill_last,
                  dir_write_valid_o == blocking_last_dir_busy)
`endif
  wire blocking_last_dir_ready = !BoomBankedStore || !m_rlast_i
      || (dir_write_ready_i && !blocking_last_dir_busy);
  assign m_rready_o = ms_sinkd_valid_i ? ms_rready_i
      : (rs_i == R_MISS_R && m_rid_i == m_arid_i && blocking_last_dir_ready
         && (!blocking_refill_sinkd_valid || boom_bank_sinkd_ready_i))
          || ((rs_i == R_BYPASS_R) && (!rs_rvalid_i || s_rready_i));

  // Data-bank write, priority, and stream-hit routing.
  wire [L2_LINE_LEN-1:0] w_word_now = w_snoop_addr_i[WordOffsetMsb:WordOffsetLsb];
  wire w_full_strobe = &s_wstrb_i;
  assign w_cache_word_write_o = (w_hit_update_i || burst_direct_hit_pop_i
      || forward_scalar_write_request_i || forward_replay_request_i)
      && (BoomBankedStore || w_full_strobe);
  assign bank_priority_word_valid_o = release_word_fire_i || probe_release_fire;
  assign bank_priority_set_o = release_word_fire_i ? release_head_addr_i[IndexMsb:IndexLsb]
      : probe_release_addr_i[IndexMsb:IndexLsb];
  assign bank_priority_way_o = release_word_fire_i ? release_way_i
      : cbo_state_i == C_PROBE ? cbo_way_i
      : forward_replay_state_i == F_PROBE ? forward_log_way_i
      : forward_scalar_probe_request_i ? error_lookup_way_i : victim_way_i;
  assign bank_priority_word_o = release_word_fire_i ? release_word_i
      : probe_release_addr_i[WordOffsetMsb:WordOffsetLsb];
  assign burst_put_word_valid_o = BoomBankedStore && rs_i == R_BURST_PUT_WRITE
      && (burst_all_full_i || |burst_fill_mask_i);
  assign store_merge_word_valid_o = BoomBankedStore && rs_i == R_STORE_MERGE_WRITE;
  assign bank_write_word_valid_o = w_cache_word_write_o || burst_put_word_valid_o
      || store_merge_word_valid_o;
  assign bank_write_set_o = burst_put_word_valid_o || store_merge_word_valid_o ? r_idx_q
      : forward_replay_request_i ? forward_log_addr_i[IndexMsb:IndexLsb]
      : forward_scalar_write_request_i ? drain_addr_i[IndexMsb:IndexLsb]
      : burst_direct_hit_i ? burst_start_i[IndexMsb:IndexLsb]
      : burst_active_i && !burst_allocate_i ? burst_addr_i[IndexMsb:IndexLsb] : w_idx_q;
  assign bank_write_way_o = burst_put_word_valid_o || store_merge_word_valid_o
      ? r_selected_way_i
      : forward_replay_request_i ? forward_log_way_i
      : forward_scalar_write_request_i ? error_lookup_way_i
      : burst_active_i ? burst_lookup_way_i : w_hit_way_i;
  assign bank_write_word_o = store_merge_word_valid_o ? r_word_i
      : burst_put_word_valid_o ? r_fill_cnt_i
      : forward_replay_request_i ? forward_log_addr_i[WordOffsetMsb:WordOffsetLsb]
      : forward_scalar_write_request_i ? drain_addr_i[WordOffsetMsb:WordOffsetLsb]
      : burst_direct_hit_i ? burst_fill_count_i
      : burst_active_i && !burst_allocate_i ? burst_addr_i[WordOffsetMsb:WordOffsetLsb]
      : w_word_now;
`ifndef SYNTHESIS
  always_ff @(posedge clock) begin
    if (!reset && BoomBankedStore && w_cache_word_write_o)
      assert (bank_write_word_ready_i)
      else $error("accepted L2 store lost its data-bank write to SinkC");
  end
`endif

  wire stream_next_word = r_len_i != 8'd0 && r_burst_i == 2'b01 && r_size_i == 3'(ByteOffsetBits)
      && r_word_i != L2_LINE_LEN'(LineSize - 1);
  wire stream_client_ready = !d_client_read_id(r_id_i) || dir_lookup_clients_o || r_client_marked_i;
  assign stream_next_chunk_o = 3'((int'(r_word_i) + 1) / (DataW == 32 ? 2 : 1));
  assign bank_sinkd_chunk_o = 3'(int'(bank_sinkd_word_o) / (DataW == 32 ? 2 : 1));
  localparam int BankBits = DataW == 128 ? 1 : 2;
  wire stream_sinkd_conflict = bank_sinkd_valid_o
      && bank_sinkd_chunk_o[BankBits-1:0] == stream_next_chunk_o[BankBits-1:0];
  wire [2:0] w_chunk = 3'(int'(w_word_now) / (DataW == 32 ? 2 : 1));
  assign stream_put_conflict_o = s_wvalid_i && wbuf_w_pending_i
      && w_chunk[BankBits-1:0] == stream_next_chunk_o[BankBits-1:0];
  assign stream_hit_o = BoomBankedStore && rs_i == R_HIT_DATA && r_selected_resident_o
      && (!rs_rvalid_i || s_rready_i) && stream_next_word && stream_client_ready
      && (!any_write_in_flight_i
          || (!Inclusive && !burst_active_i && !forward_b_pending_any_i && !wbuf_nonlocal_any_i))
      && !stream_put_conflict_o && !stream_sinkd_conflict && !ms_source_active_i
      && !cache_install_i && !boom_bank_line_busy_i && !release_pending_i
      && release_state_i == REL_IDLE && cbo_state_i == C_IDLE && !cbo_busy_i;
  assign evict_next_read_o = BoomBankedStore && rs_i == R_EVICT_W && m_w_fire_i
      && evict_word_i != L2_LINE_LEN'(LineSize - 1);
  assign evict_read_word_o = evict_next_read_o ? (evict_word_i + 1'b1) : evict_word_i;
  assign l2_sram_wblock_o = BoomBankedStore
      ? (rs_i == R_EVICT_READ ? !boom_bank_sourcec_ready_i : !boom_bank_read_ready_i)
      : cache_install_i || w_cache_word_write_o || legacy_sram_stale_i;

  // Directory write & clear arbitration.
  assign dir_client_mark_o = BoomBankedStore && rs_i == R_HIT && !r_prefetch_i && r_hit_o
      && d_client_read_id(r_id_i) && |r_cache_i[3:2] && !dir_lookup_clients_o && !r_client_marked_i
      && !cache_install_i && !dir_error_inv_i && !w_hit_update_i && !burst_hit_update_i
      && !cbo_exact_invalidate_i && !l2_sram_wblock_o;
  assign hit_probe_commit_o = BoomBankedStore && rs_i == R_HIT_PROBE_COMMIT
      && !release_pending_i && !cache_install_i && !dir_error_inv_i && !w_hit_update_i
      && !burst_hit_update_i && !cbo_exact_invalidate_i && dir_write_ready_i;
  assign burst_direct_commit_o = burst_direct_hit_i && burst_segment_ready_i && rs_i == R_IDLE
      && !ms_busy_i && !rs_rvalid_i && !cache_install_i && dir_write_ready_i
      && !dir_error_inv_i && !release_dir_write_fire_i && !cbo_exact_invalidate_i;
  // A Put owns the directory while evicting. Transfer responsibility for
  // the probed line to L2 before B, so a failed writeback leaves a dirty,
  // retryable victim without a stale client. Hit probes also save the tag.
  wire put_probe_commit = BoomBankedStore && Inclusive && (r_store_fill_i || r_burst_fill_i)
      && victim_clients_i && rs_i == R_EVICT_W && evict_word_i == '0 && m_w_fire_i;
  wire probe_commit = hit_probe_commit_o || put_probe_commit;
  `RAPT_SVA_IMPLY(clock, reset, L2_PUT_PROBE_COMMIT, put_probe_commit,
                  dir_write_ready_i && victim_dirty_i)
  `RAPT_SVA_IMPLY(clock, reset, L2_PUT_PROBE_EXCLUSIVE, put_probe_commit,
                  !release_dir_write_fire_i && !cache_install_i && !ms_direct_complete_i)
  assign dir_write_valid_o = BoomBankedStore
      && (release_dir_write_fire_i || probe_commit || cache_install_i || ms_direct_complete_i
          || blocking_refill_invalidate || dir_error_inv_i
          || w_hit_update_i || burst_direct_commit_o || forward_scalar_commit_i
          || forward_replay_commit_i
          || cbo_exact_invalidate_i || dir_client_mark_o || ms_alloc_invalidate_i);
  assign dir_write_set_o = release_dir_write_fire_i ? release_head_addr_i[IndexMsb:IndexLsb]
      : probe_commit ? r_idx_q
      : cache_install_i ? install_idx_i
      : ms_direct_complete_i ? ms_complete_set_i
      : blocking_refill_invalidate ? r_idx_q
      : dir_error_inv_i ? write_error_idx
      : forward_replay_commit_i ? forward_log_addr_i[IndexMsb:IndexLsb]
      : forward_scalar_commit_i ? drain_addr_i[IndexMsb:IndexLsb]
      : cbo_exact_invalidate_i ? cbo_active_set_i
      : burst_direct_commit_o ? burst_start_i[IndexMsb:IndexLsb]
      : dir_client_mark_o || ms_alloc_invalidate_i ? r_idx_q : bank_write_set_o;
  assign dir_write_way_o = release_dir_write_fire_i ? release_way_i
      : probe_commit ? victim_way_i
      : cache_install_i ? install_way_i
      : ms_direct_complete_i ? ms_complete_way_i
      : blocking_refill_invalidate ? victim_way_i
      : dir_error_inv_i ? dir_error_way_i
      : forward_replay_commit_i ? forward_log_way_i
      : forward_scalar_commit_i ? error_lookup_way_i
      : cbo_exact_invalidate_i ? cbo_way_i
      : burst_direct_commit_o ? burst_lookup_way_i
      : dir_client_mark_o || ms_alloc_invalidate_i ? dir_lookup_way_o : bank_write_way_o;
  assign dir_write_tag_o = release_dir_write_fire_i
      ? TagBits'(rapt_pkg::canonical_addr(release_head_addr_i) >> TagLsb)
      : probe_commit ? victim_tag_i
      : cache_install_i ? install_tag_i
      : ms_direct_complete_i
      ? TagBits'(rapt_pkg::canonical_addr(ms_complete_line_addr_i) >> TagLsb)
      : blocking_refill_invalidate ? victim_tag_i
      : dir_error_inv_i ? write_error_tag
      : cbo_exact_invalidate_i ? TagBits'(cbo_active_tag_i)
      : forward_replay_commit_i ? forward_log_addr_i[TagLsb+:TagBits]
      : forward_scalar_commit_i ? write_error_tag
      : dir_client_mark_o ? r_tag_q
      : burst_direct_commit_o ? TagBits'(rapt_pkg::canonical_addr(burst_start_i) >> TagLsb)
      : ms_alloc_invalidate_i ? dir_lookup_tag_o : w_tag_q;
  assign dir_write_dirty_o = release_dir_write_fire_i
      ? release_dir_dirty_i || release_head_has_data_i
      : probe_commit ? victim_dirty_i || dir_lookup_dirty_o
      : ms_direct_complete_i || ms_alloc_invalidate_i || blocking_refill_invalidate ? 1'b0
      : dir_client_mark_o ? dir_lookup_dirty_o
      : cache_install_dirty_i || w_hit_update_i || burst_direct_commit_o
          || forward_scalar_commit_i || forward_replay_commit_i;
  assign dir_write_state_o = release_dir_write_fire_i
      ? (release_dir_state_i == 2'b01 ? 2'b01 : 2'b11)
      : dir_error_inv_i || cbo_exact_invalidate_i || ms_alloc_invalidate_i
          || blocking_refill_invalidate ? 2'b00
      : dir_write_clients_o ? 2'b10 : 2'b11;
  assign dir_write_clients_o = !Inclusive || release_dir_write_fire_i ? 1'b0
      : probe_commit ? 1'b0
      : cache_install_i ? (!r_burst_fill_i && !r_prefetch_i && d_client_read_id(r_id_i))
      : ms_direct_complete_i ? (!ms_complete_prefetch_i && d_client_read_id(ms_complete_id_i))
      : dir_error_inv_i || cbo_exact_invalidate_i || ms_alloc_invalidate_i
          || blocking_refill_invalidate || burst_direct_commit_o ? 1'b0
      : dir_client_mark_o ? 1'b1
      : forward_replay_commit_i ? 1'b0
      : forward_scalar_commit_i ? forward_scalar_keep_client_i
      : w_hit_update_i && d_client_read_id(w_slot_id_i) ? 1'b1
      : w_lookup_now_i ? dir_result_clients_i : w_slot_lookup_clients_i;
  assign dir_clear_set_o = burst_active_i ? burst_addr_i[IndexMsb:IndexLsb]
      : BoomBankedStore ? cbo_active_set_i : cbo_clear_set_i;
  assign dir_clear_valid_o = BoomBankedStore && cbo_state_i == C_CLEAR && cbo_active_broad_i;

  // Legacy tag/valid array sequential updates.
  always_ff @(posedge clock) begin
    if (reset) begin
      if (!BoomBankedStore && BulkSetClear) begin
        for (int w = 0; w < L2_N_WAYS; w++)
        for (int s = 0; s < NSets; s++) line_valid[w][s] <= 1'b0;
      end
    end else begin
      if (!BoomBankedStore && !wipe_done_i)
        for (int way = 0; way < L2_N_WAYS; way++) line_valid[way][wipe_set_i] <= 1'b0;
      if (!BoomBankedStore && cache_install_i) begin
        line_valid[install_way_i][install_idx_i] <= 1'b1;
        line_tag[install_way_i][install_idx_i]   <= install_tag_i;
      end
      if (!BoomBankedStore && w_hit_update_i && !w_full_strobe)
        line_valid[w_hit_way_i][w_idx_q] <= 1'b0;
      if (!BoomBankedStore && write_response_error_i) begin
        for (int way = 0; way < L2_N_WAYS; way++) begin
          if ((cache_install_i && install_idx_i == write_error_idx
               && install_way_i == WayBits'(way) && install_tag_i == write_error_tag)
              || (line_valid[way][write_error_idx]
                  && line_tag[way][write_error_idx] == write_error_tag))
            line_valid[way][write_error_idx] <= 1'b0;
        end
      end
      if (!BoomBankedStore && burst_write_fire_i)
        for (int way = 0; way < L2_N_WAYS; way++)
        line_valid[way][burst_addr_i[IndexMsb:IndexLsb]] <= 1'b0;
      if (!BoomBankedStore && cbo_apply_i) begin
        if (BulkSetClear) begin
          for (int way = 0; way < L2_N_WAYS; way++)
          for (int set_idx = 0; set_idx < NSets; set_idx++)
          if (cbo_pending_i[set_idx] || cbo_mask_i[set_idx]) line_valid[way][set_idx] <= 1'b0;
        end else begin
          for (int way = 0; way < L2_N_WAYS; way++) line_valid[way][cbo_clear_set_i] <= 1'b0;
        end
      end
    end
  end
  assign dir_lkp_bus_o = {
    dir_lookup_hit_o, dir_lookup_way_o, dir_lookup_tag_o, dir_lookup_state_o,
    dir_lookup_dirty_o, dir_lookup_clients_o
  };
  assign dir_wr_bus_o = {
    dir_write_valid_o, dir_write_ready_i, dir_write_set_o, dir_write_way_o, dir_write_tag_o,
    dir_write_state_o, dir_write_clients_o, dir_write_dirty_o
  };
  assign bank_port_bus_o = {
    bank_sinkd_valid_o, bank_sinkd_set_o, bank_sinkd_way_o, bank_sinkd_word_o,
    bank_priority_word_valid_o, bank_priority_set_o, bank_priority_way_o, bank_priority_word_o,
    burst_put_word_valid_o, store_merge_word_valid_o, bank_write_word_valid_o, bank_write_set_o,
    bank_write_way_o, bank_write_word_o
  };
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
