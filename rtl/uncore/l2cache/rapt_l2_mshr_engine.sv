// L2 non-blocking MSHR engine.
// Manages concurrent clean read-miss refill contexts (u_refills), same-set
// secondary request lists (u_secondary_reads), early/late/SourceD responses,
// replay metadata tracking, and SinkD routing.
`include "rapt.svh"
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_mshr_engine #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int ID_W = 4,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter bit Inclusive = 1'b1,
    parameter int LineSize = 1 << L2_LINE_LEN,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int BoomNormalMshrs = `RAPT_L2_NORMAL_MSHRS,
    parameter int BoomMshrs = BoomNormalMshrs + 2,
    parameter int ReadWrapBits = $clog2(16 * (DataW / 8)),
    parameter int SecondaryPayloadBits = XLEN + ID_W + 18,
    parameter int SArBusW = XLEN + ID_W + 19,
    parameter int DirLkpBusW = WayBits + TagBits + 5,
    parameter int DirWrBusW = L2_LEN + WayBits + TagBits + 6,
    parameter int RReqBusW = XLEN + ID_W + ReadWrapBits + 2 * L2_LINE_LEN + 24,
    parameter int RsRBusW = DataW + ID_W + 5,
    parameter int MArBusW = XLEN + ID_W + 18,
    parameter int MsRetireBusW = XLEN + DataW + ID_W + ReadWrapBits + 19,
    parameter int MsSourceBusW = DataW + ID_W + L2_LEN + WayBits + L2_LINE_LEN + 15,
    parameter int MsMetaBusW = XLEN + ID_W + L2_LEN + 2 * WayBits + TagBits + 5,
    parameter int MsCtrlBusW = 44,
    parameter int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19,
    parameter int WStatBusW = XLEN + WayBits + ID_W + 17
) (
    input  logic                            clock,
    input  logic                            reset,
    // Read-FSM and upstream AR/R status
    input  logic [4:0]                      rs_i,
    input  logic [RReqBusW-1:0]             r_req_bus_i,
    input  logic                            r_hit_i,
    input  logic                            r_selected_resident_i,
    input  logic [RsRBusW-1:0]              rs_r_bus_i,
    input  logic                            s_rready_i,
    input  logic [SArBusW-1:0]              s_ar_bus_i,
    input  logic                            s_awvalid_i,
    input  logic                            s_awready_i,
    input  logic                            ms_secondary_request_valid_i,
    input  logic                            ms_secondary_release_admit_i,
    // Directory and data-bank status
    input  logic [DirLkpBusW-1:0]           dir_lkp_bus_i,
    input  logic                            dir_read_ready_i,
    input  logic [DirWrBusW-1:0]            dir_wr_bus_i,
    input  logic                            dir_clear_valid_i,
    input  logic                            dir_clear_ready_i,
    input  logic [L2_LEN-1:0]               dir_clear_set_i,
    input  logic                            boom_bank_read_ready_i,
    input  logic                            boom_bank_read_result_valid_i,
    input  logic                            boom_bank_sinkd_ready_i,
    input  logic                            boom_bank_line_busy_i,
    input  logic [DataW-1:0]                 source_read_data_i,
    input  logic                            l2_sram_wblock_i,
    // Outer AXI AR/R
    input  logic                            ms_arready_i,
    input  logic                            m_rvalid_i,
    input  logic [ID_W-1:0]                 m_rid_i,
    input  logic [DataW-1:0]                 m_rdata_i,
    input  logic [1:0]                      m_rresp_i,
    input  logic                            m_rlast_i,
    input  logic [ID_W-1:0]                 m_arid_i,
    // Peer controllers
    input  logic [RelBusW-1:0]              rel_bus_i,
    input  logic                            cbo_busy_i,
    input  logic                            cbo_is_read_i,
    input  logic                            cbo_exact_invalidate_i,
    input  logic                            cache_install_i,
    input  logic                            burst_active_i,
    input  logic [WStatBusW-1:0]            w_stat_bus_i,
    input  logic                            dir_error_inv_i,
    input  logic                            burst_hit_update_i,
    input  logic                            dir_client_mark_i,
    // MSHR slot state & control outputs
    output logic [MsCtrlBusW-1:0]           ms_ctrl_bus_o,
    output logic [3*BoomMshrs-1:0]          ms_secondary_queue_valid_o,
    output logic [BoomMshrs-1:0]            ms_secondary_schedule_onehot_o,
    output logic [BoomNormalMshrs-1:0]      ms_slot_valid_o,
    output logic [BoomNormalMshrs-1:0]      ms_slot_done_o,
    output logic [1:0]                      ms_slot_resp_o[BoomNormalMshrs],
    output logic [LineSize-1:0]             ms_beat_valid_o[BoomNormalMshrs],
    output logic [BoomNormalMshrs-1:0]      ms_installed_o,
    output logic [BoomNormalMshrs-1:0]      ms_early_sent_o,
    output logic [BoomNormalMshrs-1:0]      ms_prefetch_o,
    output logic [BoomNormalMshrs-1:0]      ms_primary_secondary_o,
    output logic [BoomNormalMshrs-1:0]      ms_late_response_pending_o,
    output logic [L2_LEN-1:0]               ms_set_o[BoomNormalMshrs],
    output logic [XLEN-1:0]                 ms_line_addr_o[BoomNormalMshrs],
    output logic [ID_W-1:0]                 ms_id_o[BoomNormalMshrs],
    output logic [WayBits-1:0]              ms_way_o[BoomNormalMshrs],
    output logic [SecondaryPayloadBits-1:0] ms_secondary_reload_payload_o,
    output logic [SecondaryPayloadBits-1:0] ms_replay_payload_o,
    output logic [MsMetaBusW-1:0]           ms_meta_bus_o,
    output logic [MsSourceBusW-1:0]         ms_source_bus_o,
    // SinkD & outer AXI AR/R outputs
    output logic                            ms_sinkd_valid_o,
    output logic [L2_LEN-1:0]               ms_sinkd_set_o,
    output logic [WayBits-1:0]              ms_sinkd_way_o,
    output logic [L2_LINE_LEN-1:0]          ms_rbeat_o,
    output logic                            ms_rready_o,
    output logic [MArBusW-1:0]              ms_ar_bus_o,
    output logic [MsRetireBusW-1:0]         ms_retire_bus_o
);
  localparam int WordBytes = DataW / 8;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int IndexBits = L2_LEN;
  localparam int ByteOffsetBits = $clog2(WordBytes);
  localparam int WordOffsetLsb = ByteOffsetBits;
  localparam int WordOffsetMsb = ByteOffsetBits + L2_LINE_LEN - 1;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;
  // InclusiveCacheParameters.secondary = max(mshrs, memCycles - mshrs).
  localparam int BoomSecondaryEntries = BoomMshrs > 40 - BoomMshrs ? BoomMshrs : 40 - BoomMshrs;
  localparam int SecondaryCanSource = XLEN + ID_W + 17;
  localparam int SecondaryLenLsb = ID_W + XLEN + 7;
  localparam int SecondaryBurstLsb = SecondaryLenLsb + 8;

  localparam logic [1:0] REL_IDLE = 2'd0;
  localparam logic [1:0] REL_DATA = 2'd2;
  localparam logic [1:0] REL_DIRECTORY = 2'd3;
  localparam logic [4:0] R_IDLE = 5'd0, R_HIT = 5'd1, R_HIT_DATA = 5'd2;
  localparam logic [4:0] R_MISS_INVALIDATE = 5'd5, R_MISS_AR = 5'd6, R_MISS_R = 5'd7;
  localparam logic [4:0] R_ERROR = 5'd14;
  localparam logic [4:0] R_EVICT_AW = 5'd18, R_EVICT_PROBE = 5'd19, R_EVICT_READ = 5'd20;
  localparam logic [4:0] R_EVICT_W = 5'd21, R_EVICT_B = 5'd22;

  wire rs_is_idle_i = rs_i == R_IDLE;
  wire rs_is_hit_i = rs_i == R_HIT;
  wire rs_is_hit_data_i = rs_i == R_HIT_DATA;
  wire rs_is_error_i = rs_i == R_ERROR;
  wire rs_is_miss_r_i = rs_i == R_MISS_R;
  wire rs_early_overlap_i = rs_i == R_EVICT_PROBE || rs_i == R_EVICT_AW || rs_i == R_EVICT_READ
      || rs_i == R_EVICT_W || rs_i == R_EVICT_B || rs_i == R_MISS_INVALIDATE || rs_i == R_MISS_AR
      || rs_i == R_MISS_R;
  wire rs_direct_complete_state_i = rs_i == R_EVICT_PROBE || rs_i == R_EVICT_AW
      || rs_i == R_EVICT_READ || rs_i == R_EVICT_W || rs_i == R_EVICT_B || rs_i == R_MISS_R;

  // Unpack inter-module buses.
  logic [XLEN-1:0] r_addr_i;
  logic [ID_W-1:0] r_id_i;
  logic [7:0] r_len_i;
  logic [2:0] r_size_i;
  logic [1:0] r_burst_i, r_resp_i;
  logic [ReadWrapBits-1:0] r_wrap_mask_i;
  logic [3:0] r_cache_i;
  logic [L2_LINE_LEN-1:0] r_word_i, r_fill_cnt_i;
  logic r_up_done_i, r_store_fill_i, r_burst_fill_i, r_prefetch_i, r_client_marked_unused;
  assign {r_addr_i, r_id_i, r_len_i, r_size_i, r_burst_i, r_wrap_mask_i, r_cache_i, r_word_i,
          r_fill_cnt_i, r_resp_i, r_up_done_i, r_store_fill_i, r_burst_fill_i, r_prefetch_i,
          r_client_marked_unused} = r_req_bus_i;
  wire [L2_LEN-1:0] r_idx_i = r_addr_i[IndexMsb:IndexLsb];

  logic rs_rvalid_i, rs_rlast_i, ms_response_secondary_i;
  logic [DataW-1:0] rs_rdata_unused;
  logic [1:0] rs_rresp_i;
  logic [ID_W-1:0] rs_rid_i;
  assign {rs_rvalid_i, rs_rdata_unused, rs_rlast_i, rs_rresp_i, rs_rid_i,
          ms_response_secondary_i} = rs_r_bus_i;

  logic s_arvalid_i, s_arready_i;
  logic [XLEN-1:0] s_araddr_i;
  logic [ID_W-1:0] s_arid_i;
  logic [7:0] s_arlen_i;
  logic [2:0] s_arsize_i;
  logic [1:0] s_arburst_i;
  logic [3:0] s_arcache_i;
  assign {s_arvalid_i, s_arready_i, s_araddr_i, s_arid_i, s_arlen_i, s_arsize_i, s_arburst_i,
          s_arcache_i} = s_ar_bus_i;

  logic dir_lookup_hit_unused, dir_lookup_dirty_i, dir_lookup_clients_i;
  logic [WayBits-1:0] dir_lookup_way_i;
  logic [TagBits-1:0] dir_lookup_tag_unused;
  logic [1:0] dir_lookup_state_unused;
  assign {dir_lookup_hit_unused, dir_lookup_way_i, dir_lookup_tag_unused, dir_lookup_state_unused,
          dir_lookup_dirty_i, dir_lookup_clients_i} = dir_lkp_bus_i;

  logic dir_write_valid_i, dir_write_ready_i, dir_write_clients_i, dir_write_dirty_i;
  logic [L2_LEN-1:0] dir_write_set_i;
  logic [WayBits-1:0] dir_write_way_i;
  logic [TagBits-1:0] dir_write_tag_i;
  logic [1:0] dir_write_state_i;
  assign {dir_write_valid_i, dir_write_ready_i, dir_write_set_i, dir_write_way_i, dir_write_tag_i,
          dir_write_state_i, dir_write_clients_i, dir_write_dirty_i} = dir_wr_bus_i;

  logic [1:0] release_state_i, rel_dstate_u;
  logic release_pending_i, release_head_valid_i, release_head_complete_i, rel_hdata_en_u;
  logic rel_ddirty_u, release_nested_i, rel_ncand_u, release_nested_retry_i;
  logic rel_lfire_u, rel_wreq_u, rel_wfire_u, release_dir_write_fire_i;
  logic [XLEN-1:0] release_head_addr_i;
  logic [DataW-1:0] rel_hdata_u;
  logic [L2_LINE_LEN-1:0] rel_word_u;
  logic [WayBits-1:0] rel_way_u;
  logic [2:0] release_nested_slot_i;
  assign {release_state_i, release_pending_i, release_head_valid_i, release_head_complete_i,
          release_head_addr_i, rel_hdata_u, rel_hdata_en_u, rel_word_u, rel_way_u, rel_dstate_u,
          rel_ddirty_u, release_nested_i, release_nested_slot_i, rel_ncand_u,
          release_nested_retry_i, rel_lfire_u, rel_wreq_u, rel_wfire_u,
          release_dir_write_fire_i} = rel_bus_i;

  logic w_hit_update_i, local_writes_only_i, any_write_in_flight_i;
  logic w_cl_u, w_lkp_u, w_wp_u, w_ba_u, w_nl_u, w_fb_u, w_ac_u, w_qm_u, w_fs_u, w_dh_u;
  logic w_af_u, w_bf_u, w_bn_u, w_br_u;
  logic [WayBits-1:0] w_hw_u;
  logic [XLEN-1:0] w_sa_u;
  logic [ID_W-1:0] w_si_u;
  assign {w_hit_update_i, w_hw_u, w_sa_u, w_si_u, w_cl_u, w_lkp_u, w_wp_u, w_ba_u, w_nl_u, w_fb_u,
          w_ac_u, local_writes_only_i, any_write_in_flight_i, w_qm_u, w_fs_u, w_dh_u, w_af_u,
          w_bf_u, w_bn_u, w_br_u} = w_stat_bus_i;
  logic [2:0] ms_response_slot_o;

  if (BoomBankedStore && ID_W < $clog2(BoomMshrs)) begin : g_invalid_boom_id_width
    $error("BOOM L2 refill context IDs must fit the complete MSHR table");
  end

  function automatic logic d_client_read_id(input logic [ID_W-1:0] id);
    return Inclusive && (id == ID_W'(2) || (ID_W >= 4 && (id & ID_W'('h8)) == ID_W'('h8)));
  endfunction

  function automatic logic [ReadWrapBits-1:0] read_wrap_mask(input logic [7:0] len,
                                                             input logic [2:0] size);
    return ((ReadWrapBits'(len) + ReadWrapBits'(1)) << size) - ReadWrapBits'(1);
  endfunction

  function automatic logic [XLEN-1:0] advance_read_addr(
      input logic [XLEN-1:0] addr, input logic [2:0] size, input logic [1:0] burst,
      input logic [ReadWrapBits-1:0] wrap_mask);
    logic [ReadWrapBits-1:0] wrap_next;
    wrap_next = addr[ReadWrapBits-1:0] + (ReadWrapBits'(1) << size);
    case (burst)
      2'b01: return addr + (XLEN'(1) << size);
      2'b10:
      return {
        addr[XLEN-1:ReadWrapBits], (addr[ReadWrapBits-1:0] & ~wrap_mask) | (wrap_next & wrap_mask)
      };
      default: return addr;
    endcase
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

  logic [BoomNormalMshrs-1:0] ms_slot_valid, ms_slot_done;
  logic [1:0] ms_slot_resp[BoomNormalMshrs];
  logic [BoomMshrs-1:0] ms_sched_valid, ms_secondary_schedule_onehot;
  logic [BoomMshrs-1:0] ms_secondary_schedule_stalled;
  logic [BoomNormalMshrs-1:0] ms_critical_ready;
  logic [LineSize-1:0] ms_beat_valid[BoomNormalMshrs];
  logic [IndexBits-1:0] ms_set[BoomNormalMshrs];
  logic [XLEN-1:0] ms_line_addr[BoomNormalMshrs];
  logic [XLEN-1:IndexMsb+1] ms_line_hi[BoomNormalMshrs];
  logic [WordOffsetLsb-1:0] ms_line_lo[BoomNormalMshrs];
  logic [ID_W-1:0] ms_id[BoomNormalMshrs];
  logic [7:0] ms_len[BoomNormalMshrs];
  logic [2:0] ms_size[BoomNormalMshrs];
  logic [1:0] ms_burst[BoomNormalMshrs];
  logic [L2_LINE_LEN-1:0] ms_word[BoomNormalMshrs];
  // The set and requested word already retain address bits [IndexMsb:WordOffsetLsb].
  for (genvar slot = 0; slot < BoomNormalMshrs; slot++) begin : g_ms_line_addr
    assign ms_line_addr[slot] = {ms_line_hi[slot], ms_set[slot], ms_word[slot], ms_line_lo[slot]};
  end

  logic [BoomNormalMshrs-1:0] ms_early_sent;
  logic [BoomNormalMshrs-1:0] ms_early_good_accepted;
  logic [BoomNormalMshrs-1:0] ms_prefetch;
  logic ms_early_response_pending_q;
  logic [2:0] ms_early_response_slot_q;
  logic [BoomNormalMshrs-1:0] ms_installed, ms_primary_secondary;
  logic [BoomNormalMshrs-1:0] ms_late_response_pending;
  logic ms_late_response_active, ms_late_response_candidate, ms_late_response_issue;
  logic [2:0] ms_late_response_slot, ms_late_response_active_slot;
  logic [BoomNormalMshrs-1:0] ms_can_source_q;
  logic ms_source_active, ms_source_start, ms_source_secondary_start;
  logic ms_source_read_pending, ms_source_data_valid;
  logic ms_source_read_request, ms_source_read_fire, ms_source_read_capture;
  logic ms_source_response_send, ms_source_issue_done;
  logic [2:0] ms_source_start_slot;
  logic [XLEN-1:0] ms_source_start_addr;
  logic [7:0] ms_source_start_len;
  logic [2:0] ms_source_start_size;
  logic [1:0] ms_source_start_burst;
  logic [ID_W-1:0] ms_source_start_id;
  logic [XLEN-1:0] ms_source_addr;
  logic [DataW-1:0] ms_source_data;
  logic [XLEN-1:0] ms_source_issue_addr;
  logic [DataW-1:0] ms_source_fifo[3];
  logic [ID_W-1:0] ms_source_id;
  logic [7:0] ms_source_len, ms_source_issue_len;
  logic [2:0] ms_source_size;
  logic [1:0] ms_source_burst;
  logic [ReadWrapBits-1:0] ms_source_wrap_mask;
  logic [L2_LINE_LEN-1:0] ms_source_read_word;
  logic [1:0] ms_source_head, ms_source_tail, ms_source_count;
  logic [IndexBits-1:0] ms_source_set;
  logic [WayBits-1:0] ms_source_way;
  logic [2:0] ms_source_chunk;
  logic ms_source_primary_secondary;
  logic ms_busy, ms_done_any, ms_free, ms_free_two, ms_ar_conflict, ms_retire_candidate;
  logic ms_failed_early_retry, ms_refill_retry;
  logic ms_id_conflict, ms_secondary_match, ms_secondary_accept, ms_secondary_send;
  logic ms_secondary_capture, ms_secondary_reload_needs_directory;
  logic ms_secondary_needs_ownership;
  // Same-tag secondaries reuse the MSHR metadata, including nested C updates.
  logic [BoomNormalMshrs-1:0] ms_meta_clients, ms_meta_dirty, ms_meta_valid;
  logic [TagBits-1:0] ms_meta_tag[BoomNormalMshrs];
  logic [1:0] ms_meta_state[BoomNormalMshrs];
  logic ms_replay_needs_directory, ms_replay_use_metadata;
  logic [2:0] ms_free_slot, ms_retire_slot, ms_complete_slot, ms_early_slot, ms_peek_slot;
  logic [2:0] ms_failed_early_retry_slot, ms_refill_retry_slot;
  logic [2:0] ms_collector_slot;
  logic [2:0] ms_secondary_slot;
  logic [2:0] ms_alloc_slot;
  logic ms_alloc_valid, ms_alloc_ready, ms_alloc_reload, ms_alloc_invalidate;
  logic ms_retire_valid, ms_complete_valid, ms_complete_candidate, ms_direct_complete;
  logic [BoomNormalMshrs-1:0] ms_complete_eligible;
  logic ms_early_pending, ms_early_send;
  logic blocking_critical_candidate;
  logic ms_secondary_request_ready, ms_secondary_reload_valid;
  logic ms_secondary_allocate_valid, ms_secondary_stage_valid;
  logic [BoomNormalMshrs-1:0] ms_secondary_eligible, ms_secondary_staged;
  logic ms_secondary_service_ready;
  logic [BoomMshrs-1:0] ms_secondary_schedule_request;
  logic [3*BoomMshrs-1:0] ms_secondary_queue_valid;
  logic [IndexBits-1:0] ms_sched_set[BoomMshrs];
  logic [TagBits-1:0] ms_sched_tag[BoomMshrs];
  logic [TagBits-1:0] ms_secondary_reload_tag;
  logic [SecondaryPayloadBits-1:0] ms_secondary_reload_payload;
  logic [XLEN-1:0] ms_secondary_reload_addr;
  logic ms_replay_pending, ms_replay_active, ms_replay_issue;
  logic [2:0] ms_replay_slot;
  logic [SecondaryPayloadBits-1:0] ms_replay_payload;
  logic [(1<<ID_W)-1:0] ms_secondary_id_busy;
  logic ms_arvalid, ms_rready;
  logic [L2_LINE_LEN-1:0] ms_rbeat;
  logic ms_sinkd_valid;
  logic [IndexBits-1:0] ms_sinkd_set;
  logic [WayBits-1:0] ms_sinkd_way;
  logic [XLEN-1:0] ms_araddr;
  logic [ID_W-1:0] ms_arid;
  logic [7:0] ms_arlen;
  logic [2:0] ms_arsize;
  logic [1:0] ms_arburst;
  logic [3:0] ms_arcache;
  logic [DataW-1:0] ms_retire_data;
  logic [1:0] ms_retire_resp;
  logic [XLEN-1:0] ms_retire_addr;
  logic [ID_W-1:0] ms_retire_id;
  logic [7:0] ms_retire_len;
  logic [2:0] ms_retire_size;
  logic [ReadWrapBits-1:0] ms_retire_wrap_mask;
  logic [1:0] ms_retire_burst;
  logic [3:0] ms_retire_cache;
  logic [WayBits-1:0] ms_way[BoomNormalMshrs];

  assign ms_busy = |ms_slot_valid;

  always_comb begin
    ms_sinkd_valid = 1'b0;
    ms_sinkd_set   = '0;
    ms_sinkd_way   = '0;
    for (int slot = 0; slot < BoomNormalMshrs; slot++) begin
      if (m_rid_i == ID_W'(slot)) begin
        ms_sinkd_valid = BoomBankedStore && m_rvalid_i && ms_slot_valid[slot]
            && !ms_slot_done[slot] && !ms_installed[slot];
        ms_sinkd_set = ms_set[slot];
        ms_sinkd_way = ms_way[slot];
      end
    end
  end

  assign ms_sched_valid = {BoomBankedStore && release_head_valid_i, 1'b0, ms_slot_valid};

  for (genvar slot = 0; slot < BoomNormalMshrs; slot++) begin : g_complete_eligible
    assign ms_secondary_staged[slot] = ms_secondary_stage_valid && ms_secondary_slot == 3'(slot);
    assign ms_complete_eligible[slot] = ms_slot_done[slot] && !ms_installed[slot]
        && !(ms_early_good_accepted[slot] && ms_slot_resp[slot] != 2'b00)
        && ((!ms_secondary_queue_valid[slot] && !ms_secondary_staged[slot]) || !ms_early_sent[slot]
            || (ms_replay_pending && ms_replay_slot == 3'(slot)));
  end
  assign ms_complete_candidate = |ms_complete_eligible;

  always_comb begin
    int ms_free_cnt;
    ms_free_cnt = 0;
    ms_free = 1'b0;
    ms_free_two = 1'b0;
    ms_free_slot = '0;
    ms_done_any = 1'b0;
    ms_complete_slot = '0;
    ms_retire_candidate = 1'b0;
    ms_retire_slot = '0;
    ms_failed_early_retry = 1'b0;
    ms_failed_early_retry_slot = '0;
    ms_late_response_candidate = 1'b0;
    ms_late_response_slot = '0;
    ms_ar_conflict = 1'b0;
    ms_id_conflict = ms_secondary_id_busy[s_arid_i];
    ms_secondary_match = 1'b0;
    ms_early_pending = 1'b0;
    ms_early_slot = '0;
    for (int slot = 0; slot < BoomNormalMshrs; slot++) begin
      if (!ms_slot_valid[slot]) begin
        ms_free_cnt = ms_free_cnt + 1;
        if (!ms_free) begin
          ms_free = 1'b1;
          ms_free_slot = 3'(slot);
        end
      end
      if (ms_slot_valid[slot] && ms_late_response_pending[slot]
          && !ms_late_response_candidate) begin
        ms_late_response_candidate = 1'b1;
        ms_late_response_slot = 3'(slot);
      end
      if (ms_slot_done[slot]) ms_done_any = 1'b1;
      // Retry after an AXI error once a critical word was granted.
      if (ms_slot_done[slot] && !ms_installed[slot] && ms_early_good_accepted[slot]
          && ms_slot_resp[slot] != 2'b00 && !ms_failed_early_retry) begin
        ms_failed_early_retry = 1'b1;
        ms_failed_early_retry_slot = 3'(slot);
      end
      if (ms_slot_done[slot] && ms_installed[slot] && !ms_secondary_queue_valid[slot]
          && !ms_secondary_staged[slot] && !ms_late_response_pending[slot]
          && !(ms_late_response_active && ms_late_response_active_slot == 3'(slot))
          && !(ms_replay_pending && ms_replay_slot == 3'(slot))
          && !(ms_replay_active && ms_replay_slot == 3'(slot))
          && !ms_retire_candidate) begin
        ms_retire_candidate = 1'b1;
        ms_retire_slot = 3'(slot);
      end
      if (ms_slot_valid[slot] && !ms_prefetch[slot] && ms_id[slot] == s_arid_i)
        ms_id_conflict = 1'b1;
      if (ms_slot_valid[slot]
          && (ms_set[slot] == s_araddr_i[IndexMsb:IndexLsb]
              || (!ms_prefetch[slot] && ms_id[slot] == s_arid_i)))
        ms_ar_conflict = 1'b1;
      if (ms_slot_valid[slot] && ms_set[slot] == s_araddr_i[IndexMsb:IndexLsb])
        ms_secondary_match = 1'b1;
      if (ms_slot_valid[slot] && (ms_critical_ready[slot] || ms_slot_done[slot])
          && !ms_installed[slot] && !ms_early_sent[slot]
          && ms_len[slot] == 8'd0 && !ms_early_pending
          && (!release_pending_i
              || (release_head_valid_i
                  && ms_set[slot] != release_head_addr_i[IndexMsb:IndexLsb]))) begin
        ms_early_pending = 1'b1;
        ms_early_slot = 3'(slot);
      end
    end
    ms_free_two = (ms_free_cnt >= 2);
    for (int slot = BoomNormalMshrs - 1; slot >= 0; slot--)
    if (ms_complete_eligible[slot]) ms_complete_slot = 3'(slot);
  end

  assign ms_alloc_slot = ms_replay_active ? ms_replay_slot : ms_free_slot;
  assign ms_alloc_reload = ms_replay_active && ms_slot_done[int'(ms_replay_slot)]
      && ms_installed[int'(ms_replay_slot)];
  assign ms_alloc_valid = BoomBankedStore && rs_is_hit_i && !r_hit_i
      && |r_cache_i[3:2]
      && !dir_lookup_clients_i && !dir_lookup_dirty_i && (ms_replay_active || ms_free)
      && (!r_prefetch_i || (ms_free_two && !cbo_busy_i && !any_write_in_flight_i && !s_awvalid_i))
      && (!l2_sram_wblock_i || r_prefetch_i) && (!any_write_in_flight_i || local_writes_only_i)
      && dir_write_ready_i
      && !release_dir_write_fire_i && !cache_install_i && !dir_error_inv_i
      && !w_hit_update_i && !burst_hit_update_i && !cbo_exact_invalidate_i
      && !(s_awvalid_i && s_awready_i);
  assign ms_alloc_invalidate = ms_alloc_valid && ms_alloc_ready;

  // Blocking critical beats take priority over independent MSHR responses.
  assign blocking_critical_candidate = rs_is_miss_r_i && m_rvalid_i
      && m_rid_i == m_arid_i && !r_store_fill_i && !r_burst_fill_i
      && !r_up_done_i && r_len_i == 8'd0 && r_fill_cnt_i == r_word_i
      && m_rresp_i == 2'b00 && r_resp_i == 2'b00;
  assign ms_early_send = BoomBankedStore && (rs_is_idle_i || rs_early_overlap_i)
      && ms_early_pending && !blocking_critical_candidate
      && !rs_rvalid_i && !cache_install_i && !burst_active_i;

  // Completed SinkD lines may commit metadata during another blocking miss.
  assign ms_late_response_issue = BoomBankedStore && ms_late_response_candidate
      && rs_is_idle_i && !rs_rvalid_i && !cache_install_i && !boom_bank_line_busy_i
      && !burst_active_i && !release_pending_i && !ms_early_send
      && !ms_replay_pending && !ms_replay_active && !ms_source_active;

  // SourceD reads an installed line during an unrelated blocking miss.
  assign ms_source_start = BoomBankedStore && ms_late_response_candidate
      && rs_early_overlap_i && !release_pending_i && !ms_source_active
      && !ms_late_response_active
      && ms_can_source_q[int'(ms_late_response_slot)];

  // Installed equal-tag secondaries reuse the way; others replay.
  assign ms_source_secondary_start = BoomBankedStore && ms_secondary_reload_valid
      && ms_slot_done[int'(ms_secondary_slot)] && ms_installed[int'(ms_secondary_slot)]
      && ms_early_sent[int'(ms_secondary_slot)] && !ms_secondary_reload_needs_directory
      && ms_slot_resp[int'(ms_secondary_slot)] == 2'b00
      && !ms_secondary_needs_ownership
      && !ms_source_active && !ms_late_response_active
      && ms_secondary_reload_payload[SecondaryCanSource];

  assign ms_source_start_slot = ms_source_secondary_start ? ms_secondary_slot
      : ms_late_response_slot;
  assign ms_source_start_addr = ms_source_secondary_start ? ms_secondary_reload_addr
      : ms_line_addr[int'(ms_late_response_slot)];
  assign ms_source_start_len = ms_source_secondary_start
      ? ms_secondary_reload_payload[SecondaryLenLsb+:8] : ms_len[int'(ms_late_response_slot)];
  assign ms_source_start_size = ms_source_secondary_start
      ? ms_secondary_reload_payload[ID_W+XLEN+:3] : ms_size[int'(ms_late_response_slot)];
  assign ms_source_start_burst = ms_source_secondary_start
      ? ms_secondary_reload_payload[SecondaryBurstLsb+:2] : ms_burst[int'(ms_late_response_slot)];
  assign ms_source_start_id = ms_source_secondary_start
      ? ms_secondary_reload_payload[0+:ID_W] : ms_id[int'(ms_late_response_slot)];
  assign ms_source_chunk = 3'(int'(ms_source_issue_addr[WordOffsetMsb:WordOffsetLsb])
      / (DataW == 32 ? 2 : 1));
  assign ms_source_data_valid = ms_source_count != 2'd0;
  assign ms_source_data = ms_source_fifo[ms_source_head];
  assign ms_source_read_capture = ms_source_read_pending && boom_bank_read_result_valid_i;

  // Reserve a queue entry for the SRAM result already in flight. A new
  // request may issue as the previous result enters the three-beat skidpad.
  assign ms_source_read_request = ms_source_active && !ms_source_issue_done
      && (!ms_source_read_pending || boom_bank_read_result_valid_i)
      && int'(ms_source_count) + int'(ms_source_read_pending) < 3
      && (rs_early_overlap_i || rs_is_idle_i) && !cbo_is_read_i;
  assign ms_source_read_fire = ms_source_read_request && boom_bank_read_ready_i;
  assign ms_source_response_send = ms_source_active && ms_source_data_valid
      && (rs_early_overlap_i || rs_is_idle_i) && !rs_rvalid_i
      && !blocking_critical_candidate && !ms_early_send && !burst_active_i;

  // Foreign Gets probe Trunk owners and re-mark ownership before D regrant.
  assign ms_secondary_needs_ownership = ms_installed[int'(ms_secondary_slot)]
      ? (!ms_meta_valid[int'(ms_secondary_slot)]
          || ms_meta_tag[int'(ms_secondary_slot)] != ms_sched_tag[int'(ms_secondary_slot)]
          || ms_meta_state[int'(ms_secondary_slot)] == 2'b00
          || ms_meta_clients[int'(ms_secondary_slot)]
              != d_client_read_id(ms_secondary_reload_payload[0+:ID_W]))
      : d_client_read_id(ms_id[int'(ms_secondary_slot)])
          != d_client_read_id(ms_secondary_reload_payload[0+:ID_W]);

  assign ms_secondary_capture = BoomBankedStore && ms_secondary_reload_valid
      && !ms_source_secondary_start
      && (ms_secondary_reload_needs_directory
          || (ms_slot_resp[int'(ms_secondary_slot)] == 2'b00
              && (ms_installed[int'(ms_secondary_slot)] || ms_secondary_needs_ownership
                  || ms_secondary_reload_payload[SecondaryLenLsb+:8] != 8'd0)));
  assign ms_secondary_send = BoomBankedStore && ms_secondary_reload_valid
      && !ms_secondary_capture && !ms_source_secondary_start;
  assign ms_secondary_reload_addr = ms_secondary_reload_payload[ID_W+:XLEN];

  assign ms_response_slot_o = ms_late_response_issue ? ms_late_response_slot : ms_complete_slot;
  assign ms_peek_slot = ms_early_send ? ms_early_slot
      : ms_late_response_issue ? ms_late_response_slot
      : ms_secondary_send ? ms_secondary_slot : ms_complete_slot;
  assign ms_collector_slot = ms_retire_valid ? ms_retire_slot : ms_peek_slot;

  assign ms_complete_valid = BoomBankedStore && rs_is_idle_i && ms_complete_candidate
      && !rs_rvalid_i && !cache_install_i && !boom_bank_line_busy_i && !burst_active_i
      && !ms_late_response_issue && !ms_source_active
      // Different-set refill may install while C awaits more Release beats.
      && (!release_pending_i
          || (release_head_valid_i && release_state_i == REL_DATA
              && ms_set[int'(ms_complete_slot)] != release_head_addr_i[IndexMsb:IndexLsb]))
      && (!any_write_in_flight_i || local_writes_only_i)
      && !ms_early_send && !ms_secondary_stage_valid
      && dir_write_ready_i;

  // SinkD's clean line may commit metadata during another blocking miss.
  assign ms_direct_complete = BoomBankedStore && ms_complete_candidate
      && ms_slot_resp[int'(ms_complete_slot)] == 2'b00
      && rs_direct_complete_state_i
      && ms_set[int'(ms_complete_slot)] != r_idx_i
      && (!release_pending_i
          || (release_head_valid_i && release_state_i == REL_DATA
              && ms_set[int'(ms_complete_slot)] != release_head_addr_i[IndexMsb:IndexLsb]))
      && !cache_install_i && !burst_active_i && !any_write_in_flight_i && !ms_early_send
      && !(rs_is_miss_r_i && m_rvalid_i && m_rid_i == m_arid_i && m_rlast_i)
      // Writes need a busy write slot or burst. Allocation and client marking need R_HIT.
      && !cbo_exact_invalidate_i && dir_write_ready_i;

`ifdef RAPT_SVA_ACTIVE
  wire other_dir_writer = release_dir_write_fire_i || dir_error_inv_i || w_hit_update_i
      || burst_hit_update_i || dir_client_mark_i || ms_alloc_invalidate;
  `RAPT_SVA_IMPLY(clock, reset, L2_DIRECT_DIR_PORT, ms_direct_complete, !other_dir_writer)
`endif

  assign ms_retire_valid = BoomBankedStore && rs_is_idle_i && ms_retire_candidate
      && !rs_rvalid_i && !cache_install_i && !boom_bank_line_busy_i && !burst_active_i
      && !ms_late_response_issue
      && (!release_pending_i
          || (release_head_valid_i
              && ms_set[int'(ms_retire_slot)] != release_head_addr_i[IndexMsb:IndexLsb]))
      && !ms_early_send && !ms_secondary_send && !ms_secondary_capture
      && !ms_complete_valid;

  assign ms_replay_issue = BoomBankedStore && ms_replay_pending
      && ms_installed[int'(ms_replay_slot)] && rs_is_idle_i && !rs_rvalid_i
      && !cache_install_i && !boom_bank_line_busy_i && !burst_active_i && !ms_source_active
      // C has finished its lookup; a different set can use the one-port
      // directory while ReleaseData waits for subsequent data beats.
      && (!release_pending_i
          || (release_head_valid_i && release_state_i == REL_DATA
              && ms_set[int'(ms_replay_slot)] != release_head_addr_i[IndexMsb:IndexLsb]))
      && !any_write_in_flight_i
      && !ms_early_send && !ms_secondary_send && !ms_complete_valid
      && (ms_replay_use_metadata || dir_read_ready_i);

  // Replay owns the read FSM in IDLE with writes drained. An independent
  // release may stream data, but its directory commit is a separate phase.
  `RAPT_SVA_IMPLY(clock, reset, L2_REPLAY_METADATA_PORT, ms_replay_issue && ms_replay_use_metadata,
                  !dir_write_valid_i && !dir_clear_valid_i)

  // An Invalid reserved way still requires a refill.
  assign ms_replay_use_metadata = !ms_replay_needs_directory
      && ms_meta_valid[int'(ms_replay_slot)]
      && ms_meta_tag[int'(ms_replay_slot)] == TagBits'(rapt_pkg::canonical_addr(
      ms_replay_payload[ID_W+:XLEN]
  ) >> TagLsb);

  always_ff @(posedge clock) begin
    for (int slot = 0; slot < BoomNormalMshrs; slot++) begin
      if (reset || (ms_alloc_valid && ms_alloc_ready && ms_alloc_slot == 3'(slot))) begin
        ms_meta_valid[slot] <= 1'b0;
        ms_meta_tag[slot] <= '0;
        ms_meta_state[slot] <= 2'b00;
        ms_meta_clients[slot] <= 1'b0;
        ms_meta_dirty[slot] <= 1'b0;
      end else if (ms_slot_valid[slot]) begin
        if (dir_clear_valid_i && dir_clear_ready_i && dir_clear_set_i == ms_set[slot]) begin
          ms_meta_state[slot] <= 2'b00;
          ms_meta_clients[slot] <= 1'b0;
          ms_meta_dirty[slot] <= 1'b0;
        end else if (dir_write_valid_i && dir_write_ready_i && dir_write_set_i == ms_set[slot]
                     && dir_write_way_i == ms_way[slot]) begin
          // A blocking different-tag secondary may replace this physical way
          // while the old primary still owns the scheduler slot. Track its tag.
          ms_meta_valid[slot] <= 1'b1;
          ms_meta_tag[slot] <= dir_write_tag_i;
          ms_meta_state[slot] <= dir_write_state_i;
          ms_meta_clients[slot] <= dir_write_clients_i;
          ms_meta_dirty[slot] <= dir_write_dirty_i;
        end
      end
    end
  end

  // Pop into a register independently of the read datapath. Recheck the slot
  // and shared resources at dispatch, including a release arriving after pop.
  assign ms_secondary_service_ready = !rs_rvalid_i && !cache_install_i && !burst_active_i
      && !ms_early_send && !ms_late_response_issue && !ms_source_start && !ms_source_active
      && !ms_replay_pending && !ms_replay_active;
  assign ms_secondary_reload_valid = ms_secondary_stage_valid && ms_secondary_service_ready
      && ms_secondary_eligible[int'(ms_secondary_slot)];

  for (genvar slot = 0; slot < BoomNormalMshrs; slot++) begin : g_secondary_eligible
    assign ms_secondary_eligible[slot] = ms_slot_done[slot]
        && (ms_early_sent[slot] || ms_installed[slot])
        && !(ms_early_good_accepted[slot] && ms_slot_resp[slot] != 2'b00)
        && !ms_late_response_pending[slot]
        && !(ms_late_response_active && ms_late_response_active_slot == 3'(slot))
        && (rs_is_idle_i || (rs_early_overlap_i && ms_installed[slot]
                             && ms_early_sent[slot] && ms_slot_resp[slot] == 2'b00))
        && (!release_pending_i || (release_head_valid_i
            && ms_set[slot] != release_head_addr_i[IndexMsb:IndexLsb]));
  end

  always_comb begin
    ms_secondary_schedule_request = '0;
    for (int slot = 0; slot < BoomNormalMshrs; slot++) begin
      ms_secondary_schedule_request[slot] = ms_secondary_eligible[slot]
          && ms_secondary_queue_valid[slot] && !ms_secondary_stage_valid
          && !ms_replay_pending && !ms_replay_active;
    end
    // Arbitrate C's turn from queued work. Check the directory and bank
    // interlocks on the grant, where release_lookup_fire and
    // release_dir_write_fire consume it. Other eligible slots get their
    // round-robin turn even when this release is waiting on a resource.
    ms_secondary_schedule_request[BoomMshrs-1] = release_head_valid_i
        && (release_state_i == REL_IDLE
            || (release_state_i == REL_DIRECTORY && release_head_complete_i));
  end

  assign ms_secondary_accept = BoomBankedStore && s_arvalid_i && s_arready_i
      && ms_secondary_match && (!ms_done_any || ms_secondary_release_admit_i);

  for (genvar slot = 0; slot < BoomMshrs; slot++) begin : g_mshr_schedule_meta
    if (slot < BoomNormalMshrs) begin : g_normal
      assign ms_sched_set[slot] = ms_set[slot];
      assign ms_sched_tag[slot] = TagBits'(rapt_pkg::canonical_addr(ms_line_addr[slot]) >> TagLsb);
    end else if (slot == BoomMshrs - 1) begin : g_release
      assign ms_sched_set[slot] = release_head_addr_i[IndexMsb:IndexLsb];
      assign ms_sched_tag[slot] = TagBits'(rapt_pkg::canonical_addr(
          release_head_addr_i
      ) >> TagLsb);
    end else begin : g_reserved
      assign ms_sched_set[slot] = '0;
      assign ms_sched_tag[slot] = '0;
    end
  end

  assign ms_refill_retry = release_nested_retry_i || ms_failed_early_retry;
  assign ms_refill_retry_slot = release_nested_retry_i ? release_nested_slot_i
      : ms_failed_early_retry_slot;

  always_ff @(posedge clock) begin
    if (reset) begin
      ms_can_source_q <= '0;
      ms_early_sent <= '0;
      ms_early_good_accepted <= '0;
      ms_prefetch <= '0;
      ms_early_response_pending_q <= 1'b0;
      ms_early_response_slot_q <= '0;
      ms_installed <= '0;
      ms_primary_secondary <= '0;
      ms_late_response_pending <= '0;
      ms_late_response_active <= 1'b0;
      ms_late_response_active_slot <= '0;
      ms_source_active <= 1'b0;
      ms_source_read_pending <= 1'b0;
      ms_source_addr <= '0;
      ms_source_issue_addr <= '0;
      ms_source_issue_len <= '0;
      ms_source_issue_done <= 1'b0;
      ms_source_read_word <= '0;
      ms_source_head <= '0;
      ms_source_tail <= '0;
      ms_source_count <= '0;
      ms_source_id <= '0;
      ms_source_len <= '0;
      ms_source_size <= '0;
      ms_source_burst <= '0;
      ms_source_wrap_mask <= '0;
      ms_source_set <= '0;
      ms_source_way <= '0;
      ms_source_primary_secondary <= 1'b0;
      ms_secondary_id_busy <= '0;
      ms_replay_pending <= 1'b0;
      ms_replay_active <= 1'b0;
      ms_replay_slot <= '0;
      ms_replay_payload <= '0;
      ms_replay_needs_directory <= 1'b0;
      for (int slot = 0; slot < BoomNormalMshrs; slot++) begin
        ms_set[slot] <= '0;
        ms_line_hi[slot] <= '0;
        ms_line_lo[slot] <= '0;
        ms_id[slot] <= '0;
        ms_len[slot] <= '0;
        ms_size[slot] <= '0;
        ms_burst[slot] <= '0;
        ms_word[slot] <= '0;
        ms_way[slot] <= '0;
      end
    end else begin
      if (rs_rvalid_i && s_rready_i && ms_early_response_pending_q) begin
        ms_early_response_pending_q <= 1'b0;
        if (rs_rresp_i == 2'b00) ms_early_good_accepted[int'(ms_early_response_slot_q)] <= 1'b1;
      end
      // One repeat per granted word. A lasting error must not hold the slot.
      if (ms_failed_early_retry && !release_nested_retry_i)
        ms_early_good_accepted[int'(ms_failed_early_retry_slot)] <= 1'b0;
      if (ms_alloc_valid && ms_alloc_ready) begin
        ms_can_source_q[int'(ms_alloc_slot)] <= source_read_shape(
            r_addr_i, r_len_i, r_size_i, r_burst_i
        );
        ms_set[int'(ms_alloc_slot)] <= r_idx_i;
        ms_line_hi[int'(ms_alloc_slot)] <= r_addr_i[XLEN-1:IndexMsb+1];
        ms_line_lo[int'(ms_alloc_slot)] <= r_addr_i[WordOffsetLsb-1:0];
        ms_id[int'(ms_alloc_slot)] <= r_id_i;
        ms_len[int'(ms_alloc_slot)] <= r_len_i;
        ms_size[int'(ms_alloc_slot)] <= r_size_i;
        ms_burst[int'(ms_alloc_slot)] <= r_burst_i;
        ms_word[int'(ms_alloc_slot)] <= r_word_i;
        ms_way[int'(ms_alloc_slot)] <= dir_lookup_way_i;
        ms_early_sent[int'(ms_alloc_slot)] <= r_prefetch_i;
        ms_early_good_accepted[int'(ms_alloc_slot)] <= 1'b0;
        ms_prefetch[int'(ms_alloc_slot)] <= r_prefetch_i;
        ms_installed[int'(ms_alloc_slot)] <= 1'b0;
        ms_primary_secondary[int'(ms_alloc_slot)] <= ms_replay_active;
        ms_late_response_pending[int'(ms_alloc_slot)] <= 1'b0;
        if (ms_replay_active) ms_replay_active <= 1'b0;
      end
      if (ms_early_send) begin
        ms_early_sent[int'(ms_early_slot)] <= 1'b1;
        ms_early_response_pending_q <= 1'b1;
        ms_early_response_slot_q <= ms_early_slot;
      end
      if (ms_complete_valid) begin
        ms_installed[int'(ms_complete_slot)] <= 1'b1;
        if (ms_retire_resp != 2'b00) ms_early_sent[int'(ms_complete_slot)] <= 1'b1;
      end
      if (ms_direct_complete) begin
        ms_installed[int'(ms_complete_slot)] <= 1'b1;
        if (!ms_early_sent[int'(ms_complete_slot)])
          ms_late_response_pending[int'(ms_complete_slot)] <= 1'b1;
      end
      if (release_dir_write_fire_i && release_nested_i) begin
        ms_installed[int'(release_nested_slot_i)] <= 1'b1;
        if (!ms_early_sent[int'(release_nested_slot_i)])
          ms_late_response_pending[int'(release_nested_slot_i)] <= 1'b1;
      end
      if (ms_late_response_issue) begin
        ms_late_response_pending[int'(ms_late_response_slot)] <= 1'b0;
        ms_late_response_active <= 1'b1;
        ms_late_response_active_slot <= ms_late_response_slot;
      end
      if (ms_source_start || ms_source_secondary_start) begin
        if (ms_source_start) ms_late_response_pending[int'(ms_late_response_slot)] <= 1'b0;
        ms_late_response_active <= 1'b1;
        ms_late_response_active_slot <= ms_source_start_slot;
        ms_source_active <= 1'b1;
        ms_source_addr <= ms_source_start_addr;
        ms_source_issue_addr <= ms_source_start_addr;
        ms_source_issue_len <= ms_source_start_len;
        ms_source_issue_done <= 1'b0;
        ms_source_id <= ms_source_start_id;
        ms_source_len <= ms_source_start_len;
        ms_source_size <= ms_source_start_size;
        ms_source_burst <= ms_source_start_burst;
        ms_source_wrap_mask <= read_wrap_mask(ms_source_start_len, ms_source_start_size);
        ms_source_set <= ms_set[int'(ms_source_start_slot)];
        ms_source_way <= ms_way[int'(ms_source_start_slot)];
        ms_source_primary_secondary <= ms_source_secondary_start
            || ms_primary_secondary[int'(ms_late_response_slot)];
      end
      if (ms_source_read_fire) begin
        ms_source_read_word <= ms_source_issue_addr[WordOffsetMsb:WordOffsetLsb];
        if (ms_source_issue_len == 8'd0) ms_source_issue_done <= 1'b1;
        else begin
          ms_source_issue_len <= ms_source_issue_len - 8'd1;
          ms_source_issue_addr <= advance_read_addr(
              ms_source_issue_addr, ms_source_size, ms_source_burst, ms_source_wrap_mask
          );
        end
      end
      if (ms_source_read_fire || ms_source_read_capture)
        ms_source_read_pending <= ms_source_read_fire;
      if (ms_source_read_capture) begin
        ms_source_fifo[ms_source_tail] <= source_read_data_i;
        ms_source_tail <= ms_source_tail == 2'd2 ? 2'd0 : ms_source_tail + 2'd1;
      end
      if (ms_source_response_send)
        ms_source_head <= ms_source_head == 2'd2 ? 2'd0 : ms_source_head + 2'd1;
      case ({
        ms_source_read_capture, ms_source_response_send
      })
        2'b10:   ms_source_count <= ms_source_count + 2'd1;
        2'b01:   ms_source_count <= ms_source_count - 2'd1;
        default: ;
      endcase
      if (ms_source_response_send) begin
        if (ms_source_len == 8'd0) begin
          ms_source_active <= 1'b0;
          ms_late_response_active <= 1'b0;
          ms_early_sent[int'(ms_late_response_active_slot)] <= 1'b1;
        end else begin
          ms_source_len <= ms_source_len - 8'd1;
          ms_source_addr <= advance_read_addr(
              ms_source_addr, ms_source_size, ms_source_burst, ms_source_wrap_mask
          );
        end
      end
      if (ms_late_response_active && !ms_source_active
          && rs_is_hit_data_i && !l2_sram_wblock_i
          && r_selected_resident_i && (!rs_rvalid_i || s_rready_i) && r_len_i == 8'd0) begin
        ms_late_response_active <= 1'b0;
        ms_early_sent[int'(ms_late_response_active_slot)] <= 1'b1;
      end
      if (ms_retire_valid) begin
        ms_installed[int'(ms_retire_slot)] <= 1'b0;
        ms_early_sent[int'(ms_retire_slot)] <= 1'b0;
        ms_early_good_accepted[int'(ms_retire_slot)] <= 1'b0;
        ms_primary_secondary[int'(ms_retire_slot)] <= 1'b0;
        ms_prefetch[int'(ms_retire_slot)] <= 1'b0;
      end
      if (ms_secondary_capture) begin
        ms_replay_pending <= 1'b1;
        ms_replay_slot <= ms_secondary_slot;
        ms_replay_payload <= ms_secondary_reload_payload;
        ms_replay_needs_directory <= ms_secondary_reload_needs_directory;
      end
      if (ms_replay_issue) begin
        ms_replay_pending <= 1'b0;
        ms_replay_active  <= 1'b1;
      end
      if (ms_replay_active && r_len_i == 8'd0 && (!rs_rvalid_i || s_rready_i)
          && (rs_is_error_i || (rs_is_hit_data_i && r_selected_resident_i && !l2_sram_wblock_i)
              || (rs_is_miss_r_i && m_rvalid_i && !r_store_fill_i && !r_burst_fill_i
                  && !r_up_done_i && r_fill_cnt_i == r_word_i && m_rresp_i == 2'b00
                  && r_resp_i == 2'b00)))
        ms_replay_active <= 1'b0;
      if (ms_secondary_accept) begin
        ms_secondary_id_busy[s_arid_i] <= 1'b1;
      end
      if (rs_rvalid_i && s_rready_i && rs_rlast_i && ms_response_secondary_i)
        ms_secondary_id_busy[rs_rid_i] <= 1'b0;
    end
  end

  if (BoomBankedStore) begin : g_read_refill_mshrs
    localparam int MshrBits = $clog2(BoomMshrs);
    logic [MshrBits-1:0] unused_allocate_index, pop_slot;
    logic unused_schedule_valid, unused_reload_from_request, unused_secondary_push_ready;
    logic pop_valid, pop_needs_directory;
    logic [TagBits-1:0] pop_tag;
    logic [SecondaryPayloadBits-1:0] pop_payload;

    always_ff @(posedge clock) begin
      if (reset) ms_secondary_stage_valid <= 1'b0;
      else if (pop_valid) begin
        ms_secondary_stage_valid <= 1'b1;
        // Only normal slots can own secondary reads.
        ms_secondary_slot <= 3'(pop_slot);
        ms_secondary_reload_payload <= pop_payload;
        ms_secondary_reload_tag <= pop_tag;
        ms_secondary_reload_needs_directory <= pop_needs_directory;
      end else if (ms_secondary_reload_valid) ms_secondary_stage_valid <= 1'b0;
    end
    `RAPT_SVA_IMPLY(clock, reset, L2_SECONDARY_NORMAL_SLOT, pop_valid,
                    int'(pop_slot) < BoomNormalMshrs)
    `RAPT_SVA_IMPLY(clock, reset, L2_SECONDARY_FREE_STAGE, pop_valid, !ms_secondary_stage_valid)
    `RAPT_SVA_IMPLY(clock, reset, L2_SECONDARY_OWNS_SLOT, ms_secondary_stage_valid,
                    ms_slot_valid[int'(ms_secondary_slot)])

    logic [LineSize-1:0] unused_retire_beat_valid;
    rapt_l2_mshr_frontend #(
        .NumMshrs(BoomMshrs),
        .NumEntries(BoomSecondaryEntries),
        .SetBits(IndexBits),
        .TagBits(TagBits),
        .PayloadBits(SecondaryPayloadBits)
    ) u_secondary_reads (
        .clock,
        .reset,
        .request_valid(ms_secondary_request_valid_i),
        .request_ready(ms_secondary_request_ready),
        .request_prio(3'b001),
        .request_set(s_araddr_i[IndexMsb:IndexLsb]),
        .request_tag(TagBits'(rapt_pkg::canonical_addr(s_araddr_i) >> TagLsb)),
        .request_payload({
          source_read_shape(s_araddr_i, s_arlen_i, s_arsize_i, s_arburst_i),
          s_arburst_i, s_arlen_i, s_arcache_i, s_arsize_i, s_araddr_i, s_arid_i
        }),
        .mshr_valid(ms_sched_valid),
        .mshr_set(ms_sched_set),
        .mshr_tag(ms_sched_tag),
        .mshr_block_b('0),
        .mshr_block_c('0),
        .mshr_nest_b('0),
        .mshr_nest_c('0),
        .schedule_request(ms_secondary_schedule_request),
        .schedule_resources_ready('1),
        .schedule_reload('1),
        .allocate_valid(ms_secondary_allocate_valid),
        .allocate_index(unused_allocate_index),
        .schedule_valid(unused_schedule_valid),
        .schedule_index(pop_slot),
        .schedule_onehot(ms_secondary_schedule_onehot),
        .schedule_stalled(ms_secondary_schedule_stalled),
        .reload_valid(pop_valid),
        .reload_from_request(unused_reload_from_request),
        .reload_needs_directory(pop_needs_directory),
        .reload_tag(pop_tag),
        .reload_payload(pop_payload),
        .secondary_push_ready(unused_secondary_push_ready),
        .secondary_queue_valid(ms_secondary_queue_valid)
    );

    // BC and C reserve scheduler contexts only. Keeping them out of the
    // refill RAM and AR rotation removes two unreachable line buffers.
    localparam int RefillBits = $clog2(BoomNormalMshrs);
    rapt_l2_refill_mshrs #(
        .XLEN(XLEN),
        .DataW(DataW),
        .ID_W(ID_W),
        .LineBytes(64),
        .NumMshrs(BoomNormalMshrs)
    ) u_refills (
        .clock,
        .reset,
        .alloc_valid(ms_alloc_valid),
        .alloc_ready(ms_alloc_ready),
        .alloc_reload(ms_alloc_reload),
        .alloc_slot(RefillBits'(ms_alloc_slot)),
        .retry_valid(ms_refill_retry),
        .retry_slot(RefillBits'(ms_refill_retry_slot)),
        .alloc_addr(r_addr_i),
        .alloc_inner_id(r_id_i),
        .alloc_inner_len(r_len_i),
        .alloc_inner_size(r_size_i),
        .alloc_inner_wrap_mask(r_wrap_mask_i),
        .alloc_inner_burst(r_burst_i),
        .alloc_cache(r_cache_i),
        .outer_arvalid(ms_arvalid),
        .outer_arready(ms_arready_i),
        .outer_araddr(ms_araddr),
        .outer_arid(ms_arid),
        .outer_arlen(ms_arlen),
        .outer_arsize(ms_arsize),
        .outer_arburst(ms_arburst),
        .outer_arcache(ms_arcache),
        .outer_rvalid(ms_sinkd_valid),
        .outer_rready(ms_rready),
        .outer_store_ready(boom_bank_sinkd_ready_i),
        .outer_rid(m_rid_i),
        .outer_rbeat(ms_rbeat),
        .outer_rdata(m_rdata_i),
        .outer_rresp(m_rresp_i),
        .outer_rlast(m_rlast_i),
        .slot_valid(ms_slot_valid),
        .slot_done(ms_slot_done),
        .slot_critical_ready(ms_critical_ready),
        .slot_beat_valid(ms_beat_valid),
        .slot_resp(ms_slot_resp),
        .retire_valid(ms_retire_valid),
        .retire_slot(RefillBits'(ms_collector_slot)),
        .retire_beat_valid(unused_retire_beat_valid),
        .retire_word(ms_early_send ? ms_word[int'(ms_early_slot)]
                                   : ms_secondary_reload_addr[WordOffsetMsb:WordOffsetLsb]),
        .retire_data(ms_retire_data),
        .retire_resp(ms_retire_resp),
        .retire_addr(ms_retire_addr),
        .retire_inner_id(ms_retire_id),
        .retire_inner_len(ms_retire_len),
        .retire_inner_size(ms_retire_size),
        .retire_inner_wrap_mask(ms_retire_wrap_mask),
        .retire_inner_burst(ms_retire_burst),
        .retire_cache(ms_retire_cache)
    );
  end else begin : g_no_read_refill_mshrs
    assign ms_slot_valid = '0;
    assign ms_slot_done = '0;
    assign ms_critical_ready = '0;
    for (genvar slot = 0; slot < BoomNormalMshrs; slot++) begin : g_no_refill_beats
      assign ms_beat_valid[slot] = '0;
    end
    for (genvar slot = 0; slot < BoomNormalMshrs; slot++) begin : g_no_slot_resp
      assign ms_slot_resp[slot] = '0;
    end
    assign ms_alloc_ready = 1'b0;
    assign ms_arvalid = 1'b0;
    assign ms_araddr = '0;
    assign ms_arid = '0;
    assign ms_arlen = '0;
    assign ms_arsize = '0;
    assign ms_arburst = '0;
    assign ms_arcache = '0;
    assign ms_rready = 1'b0;
    assign ms_rbeat = '0;
    assign ms_retire_data = '0;
    assign ms_retire_resp = '0;
    assign ms_retire_addr = '0;
    assign ms_retire_id = '0;
    assign ms_retire_len = '0;
    assign ms_retire_size = '0;
    assign ms_retire_wrap_mask = '0;
    assign ms_retire_burst = '0;
    assign ms_retire_cache = '0;
    assign ms_secondary_request_ready = 1'b0;
    assign ms_secondary_allocate_valid = 1'b0;
    assign ms_secondary_stage_valid = 1'b0;
    assign ms_secondary_reload_needs_directory = 1'b0;
    assign ms_secondary_slot = '0;
    assign ms_secondary_queue_valid = '0;
    assign ms_secondary_reload_tag = '0;
    assign ms_secondary_reload_payload = '0;
    assign ms_secondary_schedule_onehot = '0;
    assign ms_secondary_schedule_stalled = '0;
  end

`ifndef SYNTHESIS
  always_ff @(posedge clock) begin
    if (!reset && BoomBankedStore) begin
      assert (!ms_secondary_allocate_valid);
      if (ms_secondary_send) begin
        assert (ms_slot_done[int'(ms_secondary_slot)]);
        assert (ms_secondary_reload_tag == ms_sched_tag[int'(ms_secondary_slot)]);
        assert (ms_secondary_reload_addr[XLEN-1:OffsetBits]
                == ms_line_addr[int'(ms_secondary_slot)][XLEN-1:OffsetBits]);
        assert (ms_secondary_id_busy[ms_secondary_reload_payload[0+:ID_W]]);
      end
    end
  end
`endif

  assign ms_ctrl_bus_o = {
    ms_busy, ms_done_any, ms_free, ms_free_two, ms_free_slot, ms_ar_conflict, ms_id_conflict,
    ms_secondary_match, ms_secondary_accept, ms_secondary_request_ready, ms_secondary_stage_valid,
    ms_alloc_invalidate, ms_early_send, ms_early_slot, ms_late_response_issue,
    ms_late_response_active, ms_late_response_slot, ms_response_slot_o, ms_complete_valid,
    ms_direct_complete, ms_complete_slot, ms_retire_valid, ms_collector_slot, ms_secondary_send,
    ms_secondary_capture, ms_replay_pending, ms_replay_active, ms_replay_issue,
    ms_replay_use_metadata, ms_replay_slot
  };
  assign ms_secondary_queue_valid_o = ms_secondary_queue_valid;
  assign ms_secondary_schedule_onehot_o = ms_secondary_schedule_onehot;
  assign ms_slot_valid_o = ms_slot_valid;
  assign ms_slot_done_o = ms_slot_done;
  assign ms_installed_o = ms_installed;
  assign ms_early_sent_o = ms_early_sent;
  assign ms_prefetch_o = ms_prefetch;
  assign ms_primary_secondary_o = ms_primary_secondary;
  assign ms_late_response_pending_o = ms_late_response_pending;
  assign ms_secondary_reload_payload_o = ms_secondary_reload_payload;
  assign ms_replay_payload_o = ms_replay_payload;
  assign ms_meta_bus_o = {
    ms_meta_tag[int'(ms_replay_slot)],
    ms_meta_state[int'(ms_replay_slot)],
    ms_meta_dirty[int'(ms_replay_slot)],
    ms_meta_clients[int'(ms_replay_slot)],
    ms_way[int'(ms_replay_slot)],
    ms_set[int'(ms_complete_slot)],
    ms_way[int'(ms_complete_slot)],
    ms_line_addr[int'(ms_complete_slot)],
    ms_id[int'(ms_complete_slot)],
    ms_prefetch[int'(ms_complete_slot)]
  };
  assign ms_source_bus_o = {
    ms_source_active, ms_source_response_send, ms_source_data, ms_source_id, ms_source_len,
    ms_source_primary_secondary, ms_source_read_request, ms_source_set, ms_source_way,
    ms_source_chunk, ms_source_read_word
  };
  assign ms_sinkd_valid_o = ms_sinkd_valid;
  assign ms_sinkd_set_o = ms_sinkd_set;
  assign ms_sinkd_way_o = ms_sinkd_way;
  assign ms_rbeat_o = ms_rbeat;
  assign ms_rready_o = ms_rready;
  assign ms_ar_bus_o = {
    ms_arvalid, ms_araddr, ms_arid, ms_arlen, ms_arsize, ms_arburst, ms_arcache
  };
  assign ms_retire_bus_o = {
    ms_retire_data, ms_retire_resp, ms_retire_addr, ms_retire_id, ms_retire_len,
    ms_retire_size, ms_retire_wrap_mask, ms_retire_burst, ms_retire_cache
  };
  for (genvar s = 0; s < BoomNormalMshrs; s++) begin : g_ms_slot_out
    assign ms_slot_resp_o[s] = ms_slot_resp[s];
    assign ms_beat_valid_o[s] = ms_beat_valid[s];
  end
  for (genvar s = 0; s < BoomNormalMshrs; s++) begin : g_ms_norm_out
    assign ms_set_o[s] = ms_set[s];
    assign ms_line_addr_o[s] = ms_line_addr[s];
    assign ms_id_o[s] = ms_id[s];
    assign ms_way_o[s] = ms_way[s];
  end
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
