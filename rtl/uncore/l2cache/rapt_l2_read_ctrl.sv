// L2 foreground read, miss, eviction, bypass, install, and prefetcher controller.
// Coordinates the four phase controllers (u_evict_ctrl, u_bypass_ctrl,
// u_hit_ctrl, u_refill_ctrl) and u_prefetcher under the parent read FSM,
// manages saved request and cache-install metadata, and arbitrates outer AR.
`include "rapt.svh"
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_read_ctrl #(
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
    parameter int LineSize = 1 << L2_LINE_LEN,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int BoomNormalMshrs = `RAPT_L2_NORMAL_MSHRS,
    parameter int ReadWrapBits = $clog2(16 * (DataW / 8)),
    parameter int SecondaryPayloadBits = XLEN + ID_W + 18,
    parameter int WordBytes = DataW / 8,
    parameter int SArBusW = XLEN + ID_W + 19,
    parameter int DirLkpBusW = WayBits + TagBits + 5,
    parameter int RReqBusW = XLEN + ID_W + ReadWrapBits + 2 * L2_LINE_LEN + 24,
    parameter int RsRBusW = DataW + ID_W + 5,
    parameter int InstallBusW = 2 * L2_LEN + TagBits + WayBits + 4,
    parameter int VictimBusW = WayBits + TagBits + L2_LINE_LEN + 2,
    parameter int MArBusW = XLEN + ID_W + 18,
    parameter int MsRetireBusW = XLEN + DataW + ID_W + ReadWrapBits + 19,
    parameter int MsSourceBusW = DataW + ID_W + L2_LEN + WayBits + L2_LINE_LEN + 15,
    parameter int DrainBusW = XLEN + DataW + WordBytes + ID_W + WayBits + TagBits + 9,
    parameter int BurstBusW = 2 * XLEN + ID_W + WayBits + TagBits + L2_LINE_LEN + 20,
    parameter int MsCtrlBusW = 44,
    parameter int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19
) (
    input  logic                            clock,
    input  logic                            reset,
    // Upstream AXI AR/R/AW status
    input  logic [SArBusW-1:0]              s_ar_bus_i,
    input  logic                            s_rready_i,
    input  logic                            s_awvalid_i,
    input  logic                            s_awready_i,
    input  logic                            ar_cache_lookup_i,
    input  logic                            ar_allocatable_i,
    // Downstream AXI AR/AW/W/R/B status
    input  logic                            m_arready_i,
    input  logic                            m_rvalid_i,
    input  logic                            m_rready_i,
    input  logic [ID_W-1:0]                 m_rid_i,
    input  logic [DataW-1:0]                 m_rdata_i,
    input  logic [1:0]                      m_rresp_i,
    input  logic                            m_rlast_i,
    input  logic                            m_aw_fire_i,
    input  logic                            m_w_fire_i,
    input  logic                            m_b_fire_i,
    input  logic [1:0]                      m_bresp_i,
    // Directory, data bank, and legacy LFSR inputs
    input  logic                            dir_ready_i,
    input  logic                            dir_read_ready_i,
    input  logic                            dir_write_ready_i,
    input  logic [DirLkpBusW-1:0]           dir_lkp_bus_i,
    input  logic                            dir_client_mark_i,
    input  logic                            hit_probe_commit_i,
    input  logic [1:0]                      dir_write_state_i,
    input  logic                            r_hit_i,
    input  logic [WayBits-1:0]              r_hit_way_i,
    input  logic                            r_selected_resident_i,
    input  logic                            l2_sram_wblock_i,
    input  logic                            boom_bank_sourcec_ready_i,
    input  logic                            boom_bank_line_busy_i,
    input  logic                            bank_write_word_ready_i,
    input  logic                            stream_hit_i,
    input  logic                            evict_next_read_i,
    input  logic                            blocking_refill_streamed_i,
    input  logic                            burst_put_word_valid_i,
    input  logic [15:0]                     victim_lfsr_i,
    input  logic [DataW-1:0]                 hit_read_data_i,
    input  logic [DataW-1:0]                 sel_read_data_i,
    input  logic [DataW-1:0]                 merge_old_data_i,
    // MSHR engine inputs
    input  logic [MsCtrlBusW-1:0]           ms_ctrl_bus_i,
    input  logic [SecondaryPayloadBits-1:0] ms_secondary_reload_payload_i,
    input  logic [SecondaryPayloadBits-1:0] ms_replay_payload_i,
    input  logic [MsSourceBusW-1:0]         ms_source_bus_i,
    input  logic [BoomNormalMshrs-1:0]      ms_slot_valid_i,
    input  logic [BoomNormalMshrs-1:0]      ms_early_sent_i,
    input  logic [BoomNormalMshrs-1:0]      ms_prefetch_i,
    input  logic [BoomNormalMshrs-1:0]      ms_primary_secondary_i,
    input  logic [L2_LEN-1:0]               ms_set_i[BoomNormalMshrs],
    input  logic [ID_W-1:0]                 ms_id_i[BoomNormalMshrs],
    input  logic [WayBits-1:0]              ms_way_i[BoomNormalMshrs],
    input  logic [MsRetireBusW-1:0]         ms_retire_bus_i,
    input  logic [MArBusW-1:0]              ms_ar_bus_i,
    // Write/burst/CBO/release/probe peer inputs
    input  logic [1:0]                      ws_i,
    input  logic                            any_write_in_flight_i,
    input  logic [DrainBusW-1:0]            drain_bus_i,
    input  logic                            drain_group_i,
    input  logic                            drain_owned_hit_i,
    input  logic [BurstBusW-1:0]            burst_bus_i,
    input  logic                            burst_direct_commit_i,
    input  logic [DataW-1:0]                 burst_merge_data_i,
    input  logic [WordBytes-1:0]            burst_merge_mask_i,
    input  logic                            forward_cache_pending_i,
    input  logic                            forward_scalar_pending_i,
    input  logic                            dir_error_pending_i,
    input  logic                            cbo_inval_i,
    input  logic                            cbo_busy_i,
    input  logic [3:0]                      cbo_state_i,
    input  logic                            l1d_writeback_pending_i,
    input  logic [RelBusW-1:0]              rel_bus_i,
    input  logic                            probe_ready_i,
    input  logic                            probe_release_fire_i,
    // Outputs
    output logic [4:0]                      rs_o,
    output logic [4:0]                      rs_parent_o,
    output logic                            evict_valid_o,
    output logic                            hit_valid_o,
    output logic [VictimBusW-1:0]           victim_bus_o,
    output logic [RReqBusW-1:0]             r_req_bus_o,
    output logic [XLEN-1:0]                 r_next_addr_o,
    output logic [DataW-1:0]                 r_store_merge_data_o,
    output logic [DataW-1:0]                 r_line_buf_o[LineSize],
    output logic [WayBits-1:0]              r_selected_way_o,
    output logic                            hit_capture_addr_valid_o,
    output logic [XLEN-1:0]                 hit_capture_addr_o,
    output logic                            hit_capture_len_valid_o,
    output logic [7:0]                      hit_capture_len_o,
    output logic                            r_idle_ar_take_o,
    output logic [RsRBusW-1:0]              rs_r_bus_o,
    output logic [InstallBusW-1:0]          install_bus_o,
    output logic                            pf_issue_o,
    output logic [XLEN-1:0]                 pf_addr_o,
    output logic                            ms_arready_o,
    output logic [ID_W-1:0]                 m_arid_o,
    output logic [MArBusW-1:0]              axi_m_ar_bus_o
);
  localparam int NSets = 1 << L2_LEN;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int IndexBits = L2_LEN;
  localparam int ByteOffsetBits = $clog2(WordBytes);
  localparam int WordOffsetLsb = ByteOffsetBits;
  localparam int WordOffsetMsb = ByteOffsetBits + L2_LINE_LEN - 1;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;
  localparam int SecondaryLenLsb = ID_W + XLEN + 7;
  localparam int SecondaryBurstLsb = SecondaryLenLsb + 8;

  localparam logic [3:0] C_IDLE = 4'd0;
  localparam logic [1:0] W_IDLE = 2'd0;

  // Unpack input buses and declare local signals packed onto output buses.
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
  logic [TagBits-1:0] dir_lookup_tag_i;
  logic [1:0] dir_lookup_state_i;
  assign {dir_lookup_hit_unused, dir_lookup_way_i, dir_lookup_tag_i, dir_lookup_state_i,
          dir_lookup_dirty_i, dir_lookup_clients_i} = dir_lkp_bus_i;

  logic ms_source_active_i, ms_source_response_send_i, ms_source_primary_secondary_i;
  logic ms_source_read_req_unused;
  logic [DataW-1:0] ms_source_data_i;
  logic [ID_W-1:0] ms_source_id_i;
  logic [7:0] ms_source_len_i;
  logic [L2_LEN-1:0] ms_source_set_unused;
  logic [WayBits-1:0] ms_source_way_unused;
  logic [2:0] ms_source_chunk_unused;
  logic [L2_LINE_LEN-1:0] ms_source_word_unused;
  assign {ms_source_active_i, ms_source_response_send_i, ms_source_data_i, ms_source_id_i,
          ms_source_len_i, ms_source_primary_secondary_i, ms_source_read_req_unused,
          ms_source_set_unused, ms_source_way_unused, ms_source_chunk_unused,
          ms_source_word_unused} = ms_source_bus_i;

  logic [XLEN-1:0] ms_retire_addr_i;
  logic [DataW-1:0] ms_retire_data_i;
  logic [1:0] ms_retire_resp_i, ms_retire_burst_i;
  logic [ID_W-1:0] ms_retire_id_i;
  logic [7:0] ms_retire_len_i;
  logic [2:0] ms_retire_size_i;
  logic [ReadWrapBits-1:0] ms_retire_wrap_mask_i;
  logic [3:0] ms_retire_cache_i;
  assign {ms_retire_data_i, ms_retire_resp_i, ms_retire_addr_i, ms_retire_id_i, ms_retire_len_i,
          ms_retire_size_i, ms_retire_wrap_mask_i, ms_retire_burst_i,
          ms_retire_cache_i} = ms_retire_bus_i;

  logic ms_arvalid_i;
  logic [XLEN-1:0] ms_araddr_i;
  logic [ID_W-1:0] ms_arid_i;
  logic [7:0] ms_arlen_i;
  logic [2:0] ms_arsize_i;
  logic [1:0] ms_arburst_i;
  logic [3:0] ms_arcache_i;
  assign {ms_arvalid_i, ms_araddr_i, ms_arid_i, ms_arlen_i, ms_arsize_i, ms_arburst_i,
          ms_arcache_i} = ms_ar_bus_i;

  logic drain_local_miss_ready_i, drain_lookup_dirty_i, drain_lookup_clients_i;
  logic [XLEN-1:0] drain_addr_i;
  logic [DataW-1:0] drain_wdata_i;
  logic [ID_W-1:0] drain_id_i;
  logic [3:0] drain_cache_i;
  logic [WayBits-1:0] drain_lookup_way_i;
  logic [TagBits-1:0] drain_lookup_tag_i;
  logic [1:0] drain_lookup_state_i;
  logic [WordBytes-1:0] drain_wstrb_i;
  assign {drain_local_miss_ready_i, drain_addr_i, drain_id_i, drain_cache_i, drain_lookup_way_i,
          drain_lookup_tag_i, drain_lookup_state_i, drain_lookup_dirty_i, drain_lookup_clients_i,
          drain_wdata_i, drain_wstrb_i} = drain_bus_i;

  logic burst_active_i, burst_allocate_i, burst_all_full_i, burst_segment_ready_i, burst_w_done_i;
  logic burst_direct_hit_i, burst_direct_hit_pop_unused, burst_write_fire_unused;
  logic burst_hit_update_unused, burst_lookup_pending_unused, burst_lookup_ready_i;
  logic burst_lookup_hit_i, burst_lookup_dirty_i, burst_lookup_clients_i;
  logic [WayBits-1:0] burst_lookup_way_i;
  logic [TagBits-1:0] burst_lookup_tag_i;
  logic [1:0] burst_lookup_state_i;
  logic [XLEN-1:0] burst_start_i, burst_addr_unused;
  logic [L2_LINE_LEN-1:0] burst_fill_cnt_unused;
  logic [ID_W-1:0] burst_id_i;
  logic [3:0] burst_cache_i;
  assign {burst_active_i, burst_allocate_i, burst_all_full_i, burst_segment_ready_i,
          burst_w_done_i, burst_direct_hit_i, burst_direct_hit_pop_unused, burst_write_fire_unused,
          burst_hit_update_unused, burst_lookup_pending_unused, burst_lookup_ready_i,
          burst_lookup_hit_i, burst_lookup_way_i, burst_lookup_tag_i, burst_lookup_state_i,
          burst_lookup_dirty_i, burst_lookup_clients_i, burst_start_i, burst_addr_unused,
          burst_fill_cnt_unused, burst_id_i, burst_cache_i} = burst_bus_i;

  logic ms_busy_i, ms_done_any_i, ms_free_u, ms_free_two_i, ms_ac_u, ms_ic_u, ms_sm_u;
  logic ms_secondary_accept_i, ms_sr_u, ms_ss_u, ms_alloc_invalidate_i, ms_early_send_i;
  logic ms_late_response_issue_i, ms_late_response_active_i, ms_complete_valid_i, ms_dc_u;
  logic ms_retire_valid_i, ms_secondary_send_i, ms_secondary_capture_i, ms_replay_pending_i;
  logic ms_replay_active_i, ms_replay_issue_i, ms_rm_u;
  logic [2:0] ms_free_slot_i, ms_early_slot_i, ms_lsl_u, ms_response_slot_i;
  logic [2:0] ms_complete_slot_i, ms_col_u, ms_replay_slot_i;
  assign {ms_busy_i, ms_done_any_i, ms_free_u, ms_free_two_i, ms_free_slot_i, ms_ac_u, ms_ic_u,
          ms_sm_u, ms_secondary_accept_i, ms_sr_u, ms_ss_u, ms_alloc_invalidate_i, ms_early_send_i,
          ms_early_slot_i, ms_late_response_issue_i, ms_late_response_active_i, ms_lsl_u,
          ms_response_slot_i, ms_complete_valid_i, ms_dc_u, ms_complete_slot_i, ms_retire_valid_i,
          ms_col_u, ms_secondary_send_i, ms_secondary_capture_i, ms_replay_pending_i,
          ms_replay_active_i, ms_replay_issue_i, ms_rm_u, ms_replay_slot_i} = ms_ctrl_bus_i;

  logic [1:0] rel_st_u, rel_dst_u;
  logic release_pending_i, rel_hv_u, rel_hc_u, release_head_has_data_i, release_dir_dirty_i;
  logic rel_nst_u, rel_nc_u, rel_nr_u, rel_lf_u, rel_wr_u, rel_wf_u, release_dir_write_fire_i;
  logic [XLEN-1:0] release_head_addr_i;
  logic [DataW-1:0] rel_hd_u;
  logic [L2_LINE_LEN-1:0] rel_w_u;
  logic [WayBits-1:0] rel_way_u;
  logic [2:0] rel_ns_u;
  assign {rel_st_u, release_pending_i, rel_hv_u, rel_hc_u, release_head_addr_i, rel_hd_u,
          release_head_has_data_i, rel_w_u, rel_way_u, rel_dst_u, release_dir_dirty_i, rel_nst_u,
          rel_ns_u, rel_nc_u, rel_nr_u, rel_lf_u, rel_wr_u, rel_wf_u,
          release_dir_write_fire_i} = rel_bus_i;

  // Local registers/wires packed onto output buses.
  logic [L2_LINE_LEN-1:0] evict_word_o, r_word_o, r_fill_cnt_o;
  logic [WayBits-1:0] victim_way_o, install_way_o;
  logic [TagBits-1:0] victim_tag_o, install_tag_o;
  logic victim_dirty_o, victim_clients_o;
  logic [XLEN-1:0] r_addr_o, axi_m_araddr_o;
  logic [DataW-1:0] rs_rdata_o;
  logic [ID_W-1:0] r_id_o, rs_rid_o, axi_m_arid_o;
  logic [7:0] r_len_o, axi_m_arlen_o;
  logic [2:0] r_size_o, axi_m_arsize_o;
  logic [1:0] r_burst_o, r_resp_o, rs_rresp_o, axi_m_arburst_o;
  logic [ReadWrapBits-1:0] r_wrap_mask_o;
  logic [3:0] r_cache_o, axi_m_arcache_o;
  logic r_up_done_o, r_store_fill_o, r_burst_fill_o, r_prefetch_o, r_client_marked_o;
  logic rs_rvalid_o, rs_rlast_o, ms_response_secondary_o, axi_m_arvalid_o;
  logic cache_install_o, install_streamed_o, cache_install_dirty_o, wipe_done_o;
  logic [L2_LEN-1:0] install_idx_o, wipe_set_o;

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

  function automatic logic same_line(input logic [XLEN-1:0] a, b);
    return (rapt_pkg::canonical_addr(a) >> OffsetBits) ==
        (rapt_pkg::canonical_addr(b) >> OffsetBits);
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

  function automatic logic [DataW-1:0] merge_store_word(input logic [DataW-1:0] old_data,
                                                        input logic [DataW-1:0] new_data,
                                                        input logic [WordBytes-1:0] byte_enable);
    logic [DataW-1:0] merged;
    merged = old_data;
    for (int byte_idx = 0; byte_idx < WordBytes; byte_idx++) begin
      if (byte_enable[byte_idx]) merged[byte_idx*8+:8] = new_data[byte_idx*8+:8];
    end
    return merged;
  endfunction

  function automatic logic d_client_read_id(input logic [ID_W-1:0] id);
    return Inclusive && (id == ID_W'(2) || (ID_W >= 4 && (id & ID_W'('h8)) == ID_W'('h8)));
  endfunction

  state_r_t rs, rs_parent;
  logic evict_valid, evict_ready, evict_done_valid;
  logic [1:0] evict_phase;
  logic bypass_valid, bypass_ready, bypass_done_valid;
  logic [1:0] bypass_phase;
  logic hit_valid, hit_ready;
  logic [2:0] hit_phase;
  logic refill_valid, refill_ready;
  logic [1:0] refill_phase;
  logic [1:0] victim_state_q;
  logic r_pf_check_q, r_response_secondary, pf_pending_unused;
  logic m_arvalid, ar_hold_ms_q, sel_m_ar;
  logic [XLEN-1:0] m_araddr;
  logic [ID_W-1:0] m_arid;
  logic [7:0] m_arlen;
  logic [2:0] m_arsize;
  logic [1:0] m_arburst;
  logic [3:0] m_arcache;

  assign evict_valid = rs_parent == R_EVICT_AW;
  assign bypass_valid = rs_parent == R_BYPASS_WAIT || rs_parent == R_BYPASS_AR;
  assign hit_valid = rs_parent == R_HIT || rs_parent == R_INSTALL_READ;
  assign refill_valid = rs_parent == R_MISS_INVALIDATE || rs_parent == R_MISS_AR;
  assign rs = evict_valid ? (evict_phase == 2'd0 ? R_EVICT_AW
                         : evict_phase == 2'd1 ? R_EVICT_READ
                         : evict_phase == 2'd2 ? R_EVICT_W : R_EVICT_B)
      : bypass_valid ? (bypass_phase == 2'd0 ? R_BYPASS_WAIT
                      : bypass_phase == 2'd1 ? R_BYPASS_AR : R_BYPASS_R)
      : hit_valid ? (hit_phase == 3'd0 ? R_HIT
                   : hit_phase == 3'd1 ? R_HIT_DATA
                   : hit_phase == 3'd2 ? R_HIT_PROBE
                   : hit_phase == 3'd3 ? R_HIT_PROBE_COMMIT : R_INSTALL_READ)
      : refill_valid ? (refill_phase == 2'd0 ? R_MISS_INVALIDATE
                      : refill_phase == 2'd1 ? R_MISS_AR : R_MISS_R) : rs_parent;

  wire [IndexBits-1:0] r_idx_q = r_addr_o[IndexMsb:IndexLsb];
  wire [TagBits-1:0] r_tag_q = TagBits'(rapt_pkg::canonical_addr(r_addr_o) >> TagLsb);
  wire hit_probe_active = rs == R_HIT_PROBE || rs == R_HIT_PROBE_COMMIT;
  wire ms_early_overlap_state = rs == R_EVICT_PROBE || rs == R_EVICT_AW
      || rs == R_EVICT_READ || rs == R_EVICT_W || rs == R_EVICT_B
      || rs == R_MISS_INVALIDATE || rs == R_MISS_AR || rs == R_MISS_R;
  assign r_next_addr_o = advance_read_addr(r_addr_o, r_size_o, r_burst_o, r_wrap_mask_o);

  // Outer AR arbitration.
  assign sel_m_ar = m_arvalid && !(ar_hold_ms_q && ms_arvalid_i);
  always_ff @(posedge clock) begin
    if (reset) ar_hold_ms_q <= 1'b0;
    else ar_hold_ms_q <= ms_arvalid_i && !sel_m_ar && !m_arready_i;
  end
  assign ms_arready_o = m_arready_i && !sel_m_ar;
  assign m_arid_o = m_arid;
  assign axi_m_arvalid_o = m_arvalid || ms_arvalid_i;
  assign axi_m_araddr_o = sel_m_ar ? m_araddr : ms_araddr_i;
  assign axi_m_arid_o = sel_m_ar ? m_arid : ms_arid_i;
  assign axi_m_arlen_o = sel_m_ar ? m_arlen : ms_arlen_i;
  assign axi_m_arsize_o = sel_m_ar ? m_arsize : ms_arsize_i;
  assign axi_m_arburst_o = sel_m_ar ? m_arburst : ms_arburst_i;
  assign axi_m_arcache_o = sel_m_ar ? m_arcache : ms_arcache_i;

  wire r_idle_service_blocked = ms_source_response_send_i || ms_early_send_i
      || ms_late_response_issue_i || ms_secondary_send_i || ms_secondary_capture_i
      || ms_complete_valid_i || ms_replay_issue_i || ms_retire_valid_i || ms_secondary_accept_i
      || (s_arvalid_i && s_arready_i);
  wire r_idle_burst_branch = rs == R_IDLE && !ms_busy_i
      && burst_active_i && burst_allocate_i && burst_segment_ready_i && burst_lookup_ready_i
      && !rs_rvalid_o && !cache_install_o;
  wire r_idle_store_branch = rs == R_IDLE && !(s_arvalid_i && s_arready_i)
      && !r_idle_burst_branch && BoomBankedStore && !ms_busy_i && ws_i == W_IDLE
      && drain_local_miss_ready_i && !rs_rvalid_o && !cache_install_o;
  `RAPT_SVA_IMPLY(clock, reset, L2_LOCAL_WRITE_IDLE, r_idle_store_branch || r_idle_burst_branch,
                  !r_idle_service_blocked)

  wire pf_issue_ready = wipe_done_o && dir_ready_i && (rs == R_IDLE) && hit_ready
      && dir_read_ready_i && !r_idle_service_blocked && !r_idle_burst_branch
      && !r_idle_store_branch && !s_arvalid_i && !s_awvalid_i && !any_write_in_flight_i
      && !cache_install_o && !boom_bank_line_busy_i && !rs_rvalid_o
      && !cbo_busy_i && (cbo_state_i == C_IDLE) && !release_pending_i
      && !l1d_writeback_pending_i && !dir_error_pending_i
      && !forward_cache_pending_i && !forward_scalar_pending_i
      && !ms_done_any_i && !ms_replay_pending_i && !ms_replay_active_i
      && !ms_source_active_i && !ms_late_response_active_i && ms_free_two_i;

  rapt_l2_prefetcher #(
      .XLEN(XLEN),
      .DataW(DataW),
      .ID_W(ID_W),
      .L2_LEN(L2_LEN),
      .L2_LINE_LEN(L2_LINE_LEN),
      .TagBits(TagBits),
      .BoomBankedStore(BoomBankedStore),
      .BoomNormalMshrs(BoomNormalMshrs)
  ) u_prefetcher (
      .clock,
      .reset,
      .cbo_inval_i,
      .cbo_busy_i,
      .any_write_in_flight_i,
      .s_awvalid_i,
      .issue_ready_i(pf_issue_ready),
      .rs_is_hit_i(rs == R_HIT),
      .r_pf_check_i(r_pf_check_q),
      .r_prefetch_i(r_prefetch_o),
      .r_hit_i,
      .r_addr_i(r_addr_o),
      .r_id_i(r_id_o),
      .ms_alloc_invalidate_i,
      .ms_secondary_accept_i,
      .s_arlen_i,
      .s_araddr_i,
      .s_arid_i,
      .ms_slot_valid_i,
      .ms_set_i,
      .pf_pending_o(pf_pending_unused),
      .pf_addr_o,
      .pf_issue_o
  );

  logic evict_capture_valid, evict_capture_way_only;
  logic [WayBits-1:0] evict_capture_way;
  logic [TagBits-1:0] evict_capture_tag;
  logic [1:0] evict_capture_state;
  logic evict_capture_dirty, evict_capture_clients;
  typedef struct packed {
    logic [XLEN-1:0] addr;
    logic [ID_W-1:0] id;
    logic [7:0] len;
    logic [2:0] size;
    logic [1:0] burst;
    logic [3:0] cache;
  } outer_ar_t;
  outer_ar_t outer_ar_data;

  assign r_idle_ar_take_o = rs == R_IDLE && s_arvalid_i && s_arready_i
      && !(ms_source_response_send_i || ms_early_send_i || ms_late_response_issue_i
           || ms_secondary_send_i || ms_secondary_capture_i || ms_complete_valid_i
           || ms_replay_issue_i || ms_retire_valid_i || ms_secondary_accept_i);
  wire r_idle_secondary_error_take = rs == R_IDLE && ms_secondary_send_i
      && !ms_source_response_send_i && !ms_early_send_i && !ms_late_response_issue_i
      && ms_retire_resp_i != 2'b00
      && ms_secondary_reload_payload_i[SecondaryLenLsb+:8] != 8'd0;
  wire r_idle_ar_direct = r_idle_ar_take_o && !ar_cache_lookup_i
      && !ms_busy_i && !any_write_in_flight_i && !(s_awvalid_i && s_awready_i);
  wire r_bypass_wait_issue = rs == R_BYPASS_WAIT && !ms_busy_i && !any_write_in_flight_i;
  // A directory miss reports the selected victim's metadata. Only a hit
  // can name the target's owner. Even a complete overwrite must probe a
  // resident owner or write back a dirty victim before changing the way.
  wire full_put = (r_burst_fill_o || r_store_fill_o) && burst_all_full_i;
  wire owned_put_hit = (r_burst_fill_o && burst_lookup_hit_i)
      || (r_store_fill_o && drain_owned_hit_i);
  wire dirty_victim = victim_state_q != 2'b00 && (victim_dirty_o || probe_release_fire_i);
  wire r_evict_probe_legacy_issue = rs == R_EVICT_PROBE && !BoomBankedStore
      && !release_pending_i && (!victim_clients_o || probe_ready_i)
      && !(r_burst_fill_o && burst_lookup_hit_i)
      && !(victim_dirty_o && victim_state_q != 2'b00)
      && !full_put;
  wire r_evict_b_legacy_issue = rs == R_EVICT_B && !BoomBankedStore
      && evict_done_valid && m_bresp_i == 2'b00 && !full_put;
  wire evict_nested_release = BoomBankedStore
      && (rs == R_EVICT_PROBE || hit_probe_active) && release_dir_write_fire_i
      && release_head_addr_i[IndexMsb:IndexLsb] == r_idx_q
      && TagBits'(rapt_pkg::canonical_addr(release_head_addr_i) >> TagLsb) == victim_tag_o;
  wire r_hit_blocking_miss = rs == R_HIT && !r_hit_i && !r_prefetch_o
      && !l2_sram_wblock_i && |r_cache_o[3:2] && !any_write_in_flight_i
      && !(s_awvalid_i && s_awready_i)
      && (!BoomBankedStore
          || (!release_pending_i && (dir_lookup_clients_i || dir_lookup_dirty_i)));

  always_comb begin
    evict_capture_valid = 1'b0;
    evict_capture_way_only = 1'b0;
    {evict_capture_way, evict_capture_tag, evict_capture_state,
     evict_capture_dirty, evict_capture_clients} = '0;
    if (r_idle_burst_branch && !burst_direct_hit_i) begin
      evict_capture_valid = 1'b1;
      {evict_capture_way, evict_capture_tag, evict_capture_state,
       evict_capture_dirty, evict_capture_clients} = {
        burst_lookup_way_i, burst_lookup_tag_i, burst_lookup_state_i,
        burst_lookup_dirty_i, burst_lookup_clients_i
      };
    end else if (r_idle_store_branch) begin
      evict_capture_valid = 1'b1;
      {evict_capture_way, evict_capture_tag, evict_capture_state,
       evict_capture_dirty, evict_capture_clients} = {
        drain_lookup_way_i, drain_lookup_tag_i, drain_lookup_state_i,
        drain_lookup_dirty_i, drain_lookup_clients_i
      };
    end else if (rs == R_HIT && !r_prefetch_o && !(dir_client_mark_i && !dir_write_ready_i)
                 && !l2_sram_wblock_i && r_hit_i && BoomBankedStore
                 && dir_lookup_clients_i && !d_client_read_id(
            r_id_o
        )) begin
      evict_capture_valid = 1'b1;
      {evict_capture_way, evict_capture_tag, evict_capture_state,
       evict_capture_dirty, evict_capture_clients} = {
        r_hit_way_i, r_tag_q, dir_lookup_state_i, dir_lookup_dirty_i, 1'b1
      };
    end else if (r_hit_blocking_miss || ms_alloc_invalidate_i) begin
      if (BoomBankedStore) begin
        evict_capture_valid = 1'b1;
        evict_capture_way_only = !dir_lookup_clients_i && !dir_lookup_dirty_i;
        {evict_capture_way, evict_capture_tag, evict_capture_state,
         evict_capture_dirty, evict_capture_clients} = {
          dir_lookup_way_i, dir_lookup_tag_i, dir_lookup_state_i,
          dir_lookup_dirty_i, dir_lookup_clients_i
        };
      end else begin
        evict_capture_valid = 1'b1;
        evict_capture_way_only = 1'b1;
        evict_capture_way = L2_N_WAYS == 1 ? '0 : WayBits'(victim_lfsr_i[9:0] >> (10 - WayBits));
      end
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, L2_FULL_PUT_NO_RFO, full_put && rs != R_IDLE,
                  rs != R_MISS_AR && rs != R_MISS_R)
  wire refill_beat_fire = rs == R_MISS_R && m_rvalid_i && m_rready_i && m_rid_i == m_arid;
  wire refill_early_fire = refill_beat_fire && !r_store_fill_o && !r_burst_fill_o
      && !r_up_done_o && r_len_o == 8'd0 && r_fill_cnt_o == r_word_o
      && m_rresp_i == 2'b00 && r_resp_o == 2'b00 && (!rs_rvalid_o || s_rready_i);
  wire refill_probe_burst_clear = rs == R_EVICT_PROBE && !release_pending_i
      && (!victim_clients_o || probe_ready_i) && full_put
      && (owned_put_hit ? BoomBankedStore : !dirty_victim);
  wire refill_count_clear = (r_idle_burst_branch && !burst_direct_hit_i)
      || r_idle_store_branch || r_hit_blocking_miss || refill_probe_burst_clear
      || (rs == R_EVICT_B && evict_done_valid && m_bresp_i == 2'b00
          && full_put)
      || (rs == R_BURST_HIT_MERGE && r_fill_cnt_o == L2_LINE_LEN'(LineSize - 1) && BoomBankedStore)
      || (refill_beat_fire && m_rlast_i && m_rresp_i == 2'b00
          && r_resp_o == 2'b00 && blocking_refill_streamed_i);
  wire refill_count_inc = (rs == R_BURST_HIT_MERGE && r_fill_cnt_o != L2_LINE_LEN'(LineSize - 1))
      || (rs == R_BURST_PUT_WRITE && (!burst_put_word_valid_i || bank_write_word_ready_i)
          && r_fill_cnt_o != L2_LINE_LEN'(LineSize - 1)) || refill_beat_fire;
  wire refill_response_clear = rs == R_IDLE
      && (ms_late_response_issue_i || ms_replay_issue_i || r_idle_ar_take_o
          || (r_idle_burst_branch && !burst_direct_hit_i) || r_idle_store_branch)
      || r_hit_blocking_miss;
  wire refill_response_load = r_idle_secondary_error_take || ms_complete_valid_i
      || (rs == R_EVICT_B && evict_done_valid && m_bresp_i != 2'b00)
      || (refill_beat_fire && m_rresp_i != 2'b00);
  wire [1:0] refill_response_data = r_idle_secondary_error_take || ms_complete_valid_i
      ? ms_retire_resp_i : rs == R_EVICT_B ? m_bresp_i : m_rresp_i;
  wire refill_up_done_clear = (rs == R_IDLE
      && (ms_late_response_issue_i || ms_complete_valid_i || ms_replay_issue_i
          || (r_idle_burst_branch && !burst_direct_hit_i) || r_idle_store_branch))
      || r_hit_blocking_miss;
  wire outer_ar_capture = r_idle_ar_direct || (r_idle_burst_branch && !burst_direct_hit_i)
      || r_idle_store_branch || r_hit_blocking_miss || r_bypass_wait_issue;
  wire outer_ar_issue = r_idle_ar_direct || r_bypass_wait_issue
      || (r_hit_blocking_miss && !BoomBankedStore)
      || (rs == R_MISS_INVALIDATE && dir_write_ready_i)
      || r_evict_probe_legacy_issue || r_evict_b_legacy_issue;

  always_comb begin
    outer_ar_data = '0;
    if (r_idle_ar_direct)
      outer_ar_data = {s_araddr_i, s_arid_i, s_arlen_i, s_arsize_i, s_arburst_i, s_arcache_i};
    else if (r_idle_burst_branch && !burst_direct_hit_i)
      outer_ar_data = {
        {burst_start_i[XLEN-1:OffsetBits], {OffsetBits{1'b0}}},
        burst_id_i,
        8'(LineSize - 1),
        3'($clog2(WordBytes)),
        2'b01,
        burst_cache_i
      };
    else if (r_idle_store_branch)
      outer_ar_data = {
        {drain_addr_i[XLEN-1:OffsetBits], {OffsetBits{1'b0}}},
        drain_id_i,
        8'(LineSize - 1),
        3'($clog2(WordBytes)),
        2'b01,
        drain_cache_i
      };
    else if (r_hit_blocking_miss)
      outer_ar_data = {
        {r_addr_o[XLEN-1:OffsetBits], {OffsetBits{1'b0}}},
        BoomBankedStore ? ID_W'(ms_replay_active_i ? ms_replay_slot_i : ms_free_slot_i) : r_id_o,
        8'(LineSize - 1),
        3'($clog2(WordBytes)),
        2'b01,
        r_cache_o
      };
    else if (r_bypass_wait_issue)
      outer_ar_data = {r_addr_o, r_id_o, r_len_o, r_size_o, r_burst_o, r_cache_o};
  end

  rapt_l2_evict_ctrl #(
      .LINE_LEN(L2_LINE_LEN),
      .WAY_BITS(WayBits),
      .TAG_BITS(TagBits)
  ) u_evict_ctrl (
      .clock,
      .reset,
      .valid_i(evict_valid),
      .ready_o(evict_ready),
      .phase_o(evict_phase),
      .word_o(evict_word_o),
      .aw_fire_i(m_aw_fire_i),
      .read_ready_i(!l2_sram_wblock_i),
      .w_fire_i(m_w_fire_i),
      .w_stream_ready_i(evict_next_read_i && boom_bank_sourcec_ready_i),
      .b_fire_i(m_b_fire_i),
      .done_valid_o(evict_done_valid),
      .done_ready_i(1'b1),
      .capture_valid_i(evict_capture_valid),
      .capture_way_only_i(evict_capture_way_only),
      .capture_way_i(evict_capture_way),
      .capture_tag_i(evict_capture_tag),
      .capture_state_i(evict_capture_state),
      .capture_dirty_i(evict_capture_dirty),
      .capture_clients_i(evict_capture_clients),
      .probe_release_i(probe_release_fire_i && (rs == R_EVICT_PROBE || rs == R_HIT_PROBE)),
      .nested_release_i(evict_nested_release),
      .nested_dirty_i(release_dir_dirty_i || release_head_has_data_i),
      .nested_state_i(dir_write_state_i),
      .victim_way_o,
      .victim_tag_o,
      .victim_state_o(victim_state_q),
      .victim_dirty_o,
      .victim_clients_o
  );

  rapt_l2_bypass_ctrl #(
      .XLEN(XLEN),
      .ID_W(ID_W)
  ) u_bypass_ctrl (
      .clock,
      .reset,
      .valid_i(bypass_valid),
      .start_ar_i(rs_parent == R_BYPASS_AR),
      .ready_o(bypass_ready),
      .phase_o(bypass_phase),
      .wait_done_i(!ms_busy_i && !any_write_in_flight_i),
      .ar_done_i(!m_arvalid),
      .r_last_fire_i(m_rvalid_i && (!rs_rvalid_o || s_rready_i) && m_rlast_i),
      .done_valid_o(bypass_done_valid),
      .done_ready_i(1'b1),
      .request_valid_i(outer_ar_capture),
      .request_issue_i(outer_ar_issue),
      .request_addr_i(outer_ar_data.addr),
      .request_id_i(outer_ar_data.id),
      .request_len_i(outer_ar_data.len),
      .request_size_i(outer_ar_data.size),
      .request_burst_i(outer_ar_data.burst),
      .request_cache_i(outer_ar_data.cache),
      .arready_i(m_arready_i && sel_m_ar),
      .arvalid_o(m_arvalid),
      .araddr_o(m_araddr),
      .arid_o(m_arid),
      .arlen_o(m_arlen),
      .arsize_o(m_arsize),
      .arburst_o(m_arburst),
      .arcache_o(m_arcache)
  );

  logic [L2_LINE_LEN-1:0] hit_capture_word;
  wire hit_replay_take = ms_replay_issue_i && !ms_secondary_send_i && !ms_secondary_capture_i;
  assign hit_capture_addr_valid_o = ms_late_response_issue_i || ms_complete_valid_i
      || hit_replay_take || r_idle_ar_take_o || (r_idle_burst_branch && !burst_direct_hit_i)
      || r_idle_store_branch || pf_issue_o;
  assign hit_capture_len_valid_o = ms_late_response_issue_i || r_idle_secondary_error_take
      || ms_complete_valid_i || hit_replay_take || r_idle_ar_take_o || pf_issue_o;
  always_comb begin
    {hit_capture_addr_o, hit_capture_word, hit_capture_len_o} = '0;
    if (ms_late_response_issue_i || ms_complete_valid_i)
      {hit_capture_addr_o, hit_capture_word, hit_capture_len_o} = {
        ms_retire_addr_i, ms_retire_addr_i[WordOffsetMsb:WordOffsetLsb], ms_retire_len_i
      };
    else if (r_idle_secondary_error_take)
      hit_capture_len_o = ms_secondary_reload_payload_i[SecondaryLenLsb+:8];
    else if (hit_replay_take)
      {hit_capture_addr_o, hit_capture_word, hit_capture_len_o} = {
        ms_replay_payload_i[ID_W+:XLEN],
        ms_replay_payload_i[ID_W+WordOffsetLsb+:L2_LINE_LEN],
        ms_replay_payload_i[SecondaryLenLsb+:8]
      };
    else if (r_idle_ar_take_o)
      {hit_capture_addr_o, hit_capture_word, hit_capture_len_o} = {
        s_araddr_i, s_araddr_i[WordOffsetMsb:WordOffsetLsb], s_arlen_i
      };
    else if (r_idle_burst_branch && !burst_direct_hit_i) hit_capture_addr_o = burst_start_i;
    else if (r_idle_store_branch)
      {hit_capture_addr_o, hit_capture_word} = {
        drain_addr_i, drain_addr_i[WordOffsetMsb:WordOffsetLsb]
      };
    else if (pf_issue_o)
      {hit_capture_addr_o, hit_capture_word, hit_capture_len_o} = {
        pf_addr_o, {L2_LINE_LEN{1'b0}}, 8'd0
      };
  end
  wire hit_beat_advance = r_len_o != 8'd0 && (!rs_rvalid_o || s_rready_i)
      && ((rs == R_HIT && !BoomBankedStore && r_hit_i
           && !(dir_client_mark_i && !dir_write_ready_i) && !l2_sram_wblock_i)
          || (rs == R_HIT_DATA && !l2_sram_wblock_i && r_selected_resident_i));
  wire hit_error_advance = rs == R_ERROR && r_len_o != 8'd0 && (!rs_rvalid_o || s_rready_i);

  typedef struct packed {
    logic [DataW-1:0] data;
    logic [ID_W-1:0] id;
    logic [1:0] code;
    logic last;
  } read_response_t;
  read_response_t read_response;
  logic read_response_write, read_response_secondary_write, read_response_secondary;
  always_comb begin
    read_response_write = 1'b0;
    read_response = '0;
    read_response_secondary_write = 1'b0;
    read_response_secondary = 1'b0;
    if (ms_source_response_send_i && (ms_early_overlap_state || rs == R_IDLE)) begin
      read_response_write = 1'b1;
      read_response = {ms_source_data_i, ms_source_id_i, 2'b00, ms_source_len_i == 8'd0};
      read_response_secondary_write = 1'b1;
      read_response_secondary = ms_source_primary_secondary_i;
    end else if (ms_early_send_i && (ms_early_overlap_state || rs == R_IDLE)) begin
      read_response_write = 1'b1;
      read_response = {ms_retire_data_i, ms_id_i[int'(ms_early_slot_i)], ms_retire_resp_i, 1'b1};
      read_response_secondary_write = 1'b1;
      read_response_secondary = ms_primary_secondary_i[int'(ms_early_slot_i)];
    end
    unique case (rs)
      R_IDLE:
      if (!ms_source_response_send_i && !ms_early_send_i && !ms_late_response_issue_i
          && ms_secondary_send_i
          && !(ms_retire_resp_i != 2'b00
               && ms_secondary_reload_payload_i[SecondaryLenLsb+:8] != 8'd0)) begin
        read_response_write = 1'b1;
        read_response = {
          ms_retire_data_i, ms_secondary_reload_payload_i[0+:ID_W], ms_retire_resp_i, 1'b1
        };
        read_response_secondary_write = 1'b1;
        read_response_secondary = 1'b1;
      end
      R_HIT:
      if (!BoomBankedStore && r_hit_i && !(dir_client_mark_i && !dir_write_ready_i)
          && !l2_sram_wblock_i && (!rs_rvalid_o || s_rready_i)) begin
        read_response_write = 1'b1;
        read_response = {hit_read_data_i, r_id_o, 2'b00, r_len_o == 8'd0};
      end
      R_HIT_DATA:
      if (!l2_sram_wblock_i && r_selected_resident_i && (!rs_rvalid_o || s_rready_i)) begin
        read_response_write = 1'b1;
        read_response = {sel_read_data_i, r_id_o, 2'b00, r_len_o == 8'd0};
        if (r_response_secondary) begin
          read_response_secondary_write = 1'b1;
          read_response_secondary = 1'b1;
        end
      end
      R_MISS_R:
      if (refill_early_fire) begin
        read_response_write = 1'b1;
        read_response = {m_rdata_i, r_id_o, 2'b00, 1'b1};
        if (r_response_secondary) begin
          read_response_secondary_write = 1'b1;
          read_response_secondary = 1'b1;
        end
      end
      R_ERROR:
      if (!rs_rvalid_o || s_rready_i) begin
        read_response_write = 1'b1;
        read_response = {{DataW{1'b0}}, r_id_o, r_resp_o, r_len_o == 8'd0};
        if (r_response_secondary) begin
          read_response_secondary_write = 1'b1;
          read_response_secondary = 1'b1;
        end
      end
      R_BYPASS_R:
      if (m_rvalid_i && (!rs_rvalid_o || s_rready_i)) begin
        read_response_write = 1'b1;
        read_response = {m_rdata_i, m_rid_i, m_rresp_i, m_rlast_i};
      end
      default: ;
    endcase
  end

  rapt_l2_hit_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .LINE_LEN(L2_LINE_LEN),
      .ID_W(ID_W)
  ) u_hit_ctrl (
      .clock,
      .reset,
      .valid_i(hit_valid),
      .start_install_i(rs_parent == R_INSTALL_READ),
      .ready_o(hit_ready),
      .phase_o(hit_phase),
      .boom_i(BoomBankedStore),
      .lookup_blocked_i((dir_client_mark_i && !dir_write_ready_i) || l2_sram_wblock_i),
      .hit_i(r_hit_i && !r_prefetch_o),
      .probe_needed_i(dir_lookup_clients_i && !d_client_read_id(r_id_o)),
      .probe_done_i(!release_pending_i && (!victim_clients_o || probe_ready_i)),
      .probe_commit_i(hit_probe_commit_i),
      .data_recheck_i(l2_sram_wblock_i || !r_selected_resident_i),
      .data_advance_i(!rs_rvalid_o || s_rready_i),
      .lookup_next_i(r_len_o != 8'd0 && !stream_hit_i),
      .install_ready_i(!l2_sram_wblock_i && dir_read_ready_i),
      .capture_addr_valid_i(hit_capture_addr_valid_o),
      .capture_addr_i(hit_capture_addr_o),
      .capture_word_valid_i(hit_capture_addr_valid_o),
      .capture_word_i(hit_capture_word),
      .capture_len_valid_i(hit_capture_len_valid_o),
      .capture_len_i(hit_capture_len_o),
      .beat_advance_i(hit_beat_advance),
      .error_advance_i(hit_error_advance),
      .next_addr_i(r_next_addr_o),
      .next_word_i(r_next_addr_o[WordOffsetMsb:WordOffsetLsb]),
      .addr_o(r_addr_o),
      .word_o(r_word_o),
      .len_o(r_len_o),
      .response_write_i(read_response_write),
      .response_data_i(read_response.data),
      .response_id_i(read_response.id),
      .response_code_i(read_response.code),
      .response_last_i(read_response.last),
      .response_secondary_write_i(read_response_secondary_write),
      .response_secondary_i(read_response_secondary),
      .response_ready_i(s_rready_i),
      .response_valid_o(rs_rvalid_o),
      .response_data_o(rs_rdata_o),
      .response_id_o(rs_rid_o),
      .response_code_o(rs_rresp_o),
      .response_last_o(rs_rlast_o),
      .response_secondary_o(ms_response_secondary_o)
  );

  rapt_l2_refill_ctrl #(
      .XLEN(XLEN),
      .DataW(DataW),
      .LINE_LEN(L2_LINE_LEN),
      .LINE_SIZE(LineSize)
  ) u_refill_ctrl (
      .clock,
      .reset,
      .valid_i(refill_valid),
      .start_ar_i(rs_parent == R_MISS_AR),
      .ready_o(refill_ready),
      .phase_o(refill_phase),
      .invalidate_ready_i(dir_write_ready_i),
      .ar_done_i(!m_arvalid),
      .merge_valid_i(rs == R_BURST_HIT_MERGE),
      .merge_word_i(r_fill_cnt_o),
      .merge_old_i(merge_old_data_i),
      .merge_data_i(burst_merge_data_i),
      .merge_mask_i(burst_merge_mask_i),
      .beat_valid_i(refill_beat_fire),
      .beat_streamed_i(blocking_refill_streamed_i),
      .beat_word_i(r_fill_cnt_o),
      .beat_data_i(m_rdata_i),
      .beat_store_i(r_store_fill_o),
      .wanted_word_i(r_word_o),
      .store_data_i(drain_wdata_i),
      .store_mask_i(drain_wstrb_i),
      .line_o(r_line_buf_o),
      .count_clear_i(refill_count_clear),
      .count_inc_i(refill_count_inc),
      .count_o(r_fill_cnt_o),
      .response_clear_i(refill_response_clear),
      .response_load_i(refill_response_load),
      .response_data_i(refill_response_data),
      .response_o(r_resp_o),
      .up_done_clear_i(refill_up_done_clear),
      .up_done_set_i(refill_early_fire),
      .up_done_o(r_up_done_o)
  );

  // Parent read FSM.
  always_ff @(posedge clock) begin
    if (reset) rs_parent <= R_IDLE;
    else
      unique case (rs)
        R_IDLE: begin
          if (ms_source_response_send_i || ms_early_send_i) begin
          end else if (ms_late_response_issue_i) begin
            if (hit_ready) rs_parent <= R_INSTALL_READ;
          end else if (ms_secondary_send_i) begin
            if (ms_retire_resp_i != 2'b00
                && ms_secondary_reload_payload_i[SecondaryLenLsb+:8] != 8'd0)
              rs_parent <= R_ERROR;
          end else
          if (ms_secondary_capture_i) begin
          end else if (ms_complete_valid_i) begin
            if (ms_retire_resp_i == 2'b00)
              rs_parent <= ms_early_sent_i[int'(ms_complete_slot_i)] ? R_MSHR_EARLY_INSTALL
                                                                     : R_INSTALL_WAIT;
            else rs_parent <= ms_early_sent_i[int'(ms_complete_slot_i)] ? R_IDLE : R_ERROR;
          end else if (ms_replay_issue_i) begin
            if (hit_ready) rs_parent <= R_HIT;
          end else
          if (ms_retire_valid_i || ms_secondary_accept_i) begin
          end else if (s_arvalid_i && s_arready_i) begin
            if (ar_cache_lookup_i) begin
              if (hit_ready) rs_parent <= R_HIT;
            end else if (ms_busy_i || any_write_in_flight_i || (s_awvalid_i && s_awready_i)) begin
              if (bypass_ready) rs_parent <= R_BYPASS_WAIT;
            end else if (bypass_ready) rs_parent <= R_BYPASS_AR;
          end else if (r_idle_burst_branch) begin
            if (burst_direct_hit_i) begin
              if (burst_direct_commit_i) rs_parent <= R_BURST_DONE;
            end else if (burst_lookup_clients_i && burst_lookup_state_i != 2'b00)
              rs_parent <= R_EVICT_PROBE;
            else if (burst_lookup_hit_i)
              rs_parent <= burst_all_full_i ? R_BURST_PUT_WRITE : R_BURST_HIT_READ;
            else if (burst_lookup_dirty_i && burst_lookup_state_i != 2'b00) begin
              if (evict_ready) rs_parent <= R_EVICT_AW;
            end else if (burst_all_full_i) rs_parent <= R_BURST_PUT_WRITE;
            else if (refill_ready) rs_parent <= R_MISS_INVALIDATE;
          end else if (r_idle_store_branch) begin
            if (drain_lookup_clients_i && drain_lookup_state_i != 2'b00) rs_parent <= R_EVICT_PROBE;
            else if (drain_lookup_dirty_i && drain_lookup_state_i != 2'b00) begin
              if (evict_ready) rs_parent <= R_EVICT_AW;
            end else if (burst_all_full_i) rs_parent <= R_BURST_PUT_WRITE;
            else if (refill_ready) rs_parent <= R_MISS_INVALIDATE;
          end else if (pf_issue_o) begin
            rs_parent <= R_HIT;
          end
        end
        R_HIT: begin
          if (r_prefetch_o) begin
            rs_parent <= R_IDLE;
          end else if (!(dir_client_mark_i && !dir_write_ready_i) && !l2_sram_wblock_i) begin
            if (r_hit_i && BoomBankedStore) begin
            end else if (r_hit_i) begin
              if ((!rs_rvalid_o || s_rready_i) && r_len_o == 8'd0) rs_parent <= R_IDLE;
            end else
            if (BoomBankedStore && release_pending_i
                         && (dir_lookup_clients_i || dir_lookup_dirty_i)) begin
            end else if (!(|r_cache_o[3:2])) begin
              if (bypass_ready) rs_parent <= R_BYPASS_WAIT;
            end else if (ms_alloc_invalidate_i) rs_parent <= R_IDLE;
            else
            if (any_write_in_flight_i || (s_awvalid_i && s_awready_i)
                     || (BoomBankedStore && !dir_lookup_clients_i && !dir_lookup_dirty_i)) begin
            end else if (BoomBankedStore && dir_lookup_clients_i && dir_lookup_state_i != 2'b00)
              rs_parent <= R_EVICT_PROBE;
            else if (BoomBankedStore && dir_lookup_dirty_i && dir_lookup_state_i != 2'b00) begin
              if (evict_ready) rs_parent <= R_EVICT_AW;
            end else if (BoomBankedStore) begin
              if (refill_ready) rs_parent <= R_MISS_INVALIDATE;
            end else if (refill_ready) rs_parent <= R_MISS_AR;
          end
        end
        R_HIT_DATA:
        if (!l2_sram_wblock_i && r_selected_resident_i && (!rs_rvalid_o || s_rready_i)
            && r_len_o == 8'd0)
          rs_parent <= R_IDLE;
        R_EVICT_PROBE:
        if (!release_pending_i && (!victim_clients_o || probe_ready_i)) begin
          if (owned_put_hit) begin
            if (burst_all_full_i || r_store_fill_o)
              rs_parent <= BoomBankedStore ? R_BURST_PUT_WRITE : R_INSTALL_WAIT;
            else rs_parent <= R_BURST_HIT_READ;
          end else if (dirty_victim) begin
            if (evict_ready) rs_parent <= R_EVICT_AW;
          end else if (full_put) rs_parent <= R_BURST_PUT_WRITE;
          else if (BoomBankedStore) begin
            if (refill_ready) rs_parent <= R_MISS_INVALIDATE;
          end else if (refill_ready) rs_parent <= R_MISS_AR;
        end
        R_EVICT_B:
        if (evict_done_valid) begin
          if (m_bresp_i != 2'b00)
            rs_parent <= r_burst_fill_o ? R_BURST_ERROR : r_store_fill_o ? R_STORE_ERROR : R_ERROR;
          else if (full_put) rs_parent <= R_BURST_PUT_WRITE;
          else if (BoomBankedStore) begin
            if (refill_ready) rs_parent <= R_MISS_INVALIDATE;
          end else if (refill_ready) rs_parent <= R_MISS_AR;
        end
        R_STORE_MERGE_READ: if (!l2_sram_wblock_i) rs_parent <= R_STORE_MERGE_LATCH;
        R_STORE_MERGE_LATCH: rs_parent <= R_STORE_MERGE_WRITE;
        R_STORE_MERGE_WRITE: if (bank_write_word_ready_i) rs_parent <= R_INSTALL_WAIT;
        R_BURST_HIT_READ: if (!l2_sram_wblock_i) rs_parent <= R_BURST_HIT_MERGE;
        R_BURST_HIT_MERGE: begin
          if (r_fill_cnt_o == L2_LINE_LEN'(LineSize - 1))
            rs_parent <= BoomBankedStore ? R_BURST_PUT_WRITE : R_INSTALL_WAIT;
          else if (l2_sram_wblock_i) rs_parent <= R_BURST_HIT_READ;
        end
        R_BURST_PUT_WRITE:
        if ((!burst_put_word_valid_i || bank_write_word_ready_i)
            && r_fill_cnt_o == L2_LINE_LEN'(LineSize - 1))
          rs_parent <= R_INSTALL_WAIT;
        R_MISS_R:
        if (m_rvalid_i && m_rready_i && m_rid_i == m_arid && m_rlast_i) begin
          if (r_burst_fill_o)
            rs_parent <= (m_rresp_i != 2'b00 || r_resp_o != 2'b00) ? R_BURST_ERROR
                : blocking_refill_streamed_i ? R_BURST_HIT_READ : R_INSTALL_WAIT;
          else if (r_store_fill_o)
            rs_parent <= (m_rresp_i != 2'b00 || r_resp_o != 2'b00) ? R_STORE_ERROR
                : drain_group_i ? R_BURST_PUT_WRITE
                : blocking_refill_streamed_i ? R_STORE_MERGE_READ : R_INSTALL_WAIT;
          else if (r_up_done_o || ((r_len_o == 8'd0) && (r_fill_cnt_o == r_word_o)
                   && (m_rresp_i == 2'b00) && (r_resp_o == 2'b00)
                   && (!rs_rvalid_o || s_rready_i)))
            rs_parent <= R_IDLE;
          else if (m_rresp_i != 2'b00 || r_resp_o != 2'b00) rs_parent <= R_ERROR;
          else rs_parent <= R_INSTALL_WAIT;
        end
        R_INSTALL_WAIT:
        if (!cache_install_o && !boom_bank_line_busy_i)
          rs_parent <= r_burst_fill_o ? R_BURST_DONE
                     : r_store_fill_o ? R_STORE_DONE : R_INSTALL_READ;
        R_MSHR_EARLY_INSTALL: if (!cache_install_o && !boom_bank_line_busy_i) rs_parent <= R_IDLE;
        R_STORE_DONE, R_STORE_ERROR, R_BURST_DONE: rs_parent <= R_IDLE;
        R_BURST_ERROR: if (burst_w_done_i) rs_parent <= R_IDLE;
        R_ERROR: if ((!rs_rvalid_o || s_rready_i) && r_len_o == 8'd0) rs_parent <= R_IDLE;
        R_BYPASS_R: if (bypass_done_valid) rs_parent <= R_IDLE;
        R_HIT_PROBE, R_HIT_PROBE_COMMIT, R_MISS_INVALIDATE, R_MISS_AR,
        R_EVICT_AW, R_EVICT_READ, R_EVICT_W, R_BYPASS_WAIT, R_BYPASS_AR,
        R_INSTALL_READ: ;
        default: rs_parent <= R_IDLE;
      endcase
  end

  // Saved request metadata.
  always_ff @(posedge clock) begin
    if (reset) begin
      {r_id_o, r_size_o, r_burst_o, r_wrap_mask_o, r_cache_o} <= '0;
      {r_store_fill_o, r_burst_fill_o, r_client_marked_o, r_response_secondary} <= '0;
      {r_prefetch_o, r_pf_check_q} <= '0;
    end else begin
      if (rs == R_IDLE) begin
        if (ms_late_response_issue_i || ms_complete_valid_i) begin
          {r_store_fill_o, r_burst_fill_o, r_client_marked_o} <= '0;
          r_prefetch_o <= ms_complete_valid_i && ms_prefetch_i[int'(ms_complete_slot_i)];
          r_pf_check_q <= 1'b0;
          r_id_o <= ms_retire_id_i;
          r_size_o <= ms_retire_size_i;
          r_burst_o <= ms_retire_burst_i;
          r_wrap_mask_o <= ms_retire_wrap_mask_i;
          r_cache_o <= ms_retire_cache_i;
          r_response_secondary <= ms_primary_secondary_i[int'(ms_response_slot_i)];
        end else if (r_idle_secondary_error_take) begin
          {r_prefetch_o, r_pf_check_q} <= '0;
          r_id_o <= ms_secondary_reload_payload_i[0+:ID_W];
          r_response_secondary <= 1'b1;
        end else if (hit_replay_take) begin
          {r_store_fill_o, r_burst_fill_o, r_client_marked_o} <= '0;
          r_prefetch_o <= 1'b0;
          r_pf_check_q <= (|ms_replay_payload_i[ID_W+XLEN+5+:2])
              && (ms_replay_payload_i[SecondaryLenLsb+:8] != 8'd0);
          r_response_secondary <= 1'b1;
          r_id_o <= ms_replay_payload_i[0+:ID_W];
          r_size_o <= ms_replay_payload_i[ID_W+XLEN+:3];
          r_burst_o <= ms_replay_payload_i[SecondaryBurstLsb+:2];
          r_wrap_mask_o <= read_wrap_mask(
              ms_replay_payload_i[SecondaryLenLsb+:8], ms_replay_payload_i[ID_W+XLEN+:3]
          );
          r_cache_o <= ms_replay_payload_i[ID_W+XLEN+3+:4];
        end else if (r_idle_ar_take_o) begin
          {r_store_fill_o, r_burst_fill_o, r_client_marked_o, r_response_secondary} <= '0;
          r_prefetch_o <= 1'b0;
          r_pf_check_q <= ar_allocatable_i && (s_arlen_i != 8'd0) && !ms_secondary_accept_i;
          r_id_o <= s_arid_i;
          r_size_o <= s_arsize_i;
          r_burst_o <= s_arburst_i;
          r_wrap_mask_o <= read_wrap_mask(s_arlen_i, s_arsize_i);
          r_cache_o <= s_arcache_i;
        end else if (r_idle_burst_branch && !burst_direct_hit_i) begin
          {r_store_fill_o, r_burst_fill_o} <= 2'b01;
          {r_prefetch_o, r_pf_check_q} <= '0;
          r_id_o <= burst_id_i;
          r_cache_o <= burst_cache_i;
        end else if (r_idle_store_branch) begin
          {r_store_fill_o, r_burst_fill_o} <= 2'b10;
          {r_prefetch_o, r_pf_check_q} <= '0;
          r_id_o <= drain_id_i;
          r_cache_o <= drain_cache_i;
        end else if (pf_issue_o) begin
          {r_store_fill_o, r_burst_fill_o, r_client_marked_o, r_response_secondary} <= '0;
          r_prefetch_o <= 1'b1;
          r_pf_check_q <= 1'b0;
          r_id_o <= '0;
          r_size_o <= 3'($clog2(WordBytes));
          r_burst_o <= 2'b01;
          r_wrap_mask_o <= '0;
          r_cache_o <= 4'b1111;
        end
      end else if (rs == R_HIT) begin
        r_pf_check_q <= 1'b0;
      end
      if (rs == R_HIT && !r_prefetch_o && !(dir_client_mark_i && !dir_write_ready_i)
          && !l2_sram_wblock_i && r_hit_i && BoomBankedStore
          && !(dir_lookup_clients_i && !d_client_read_id(
              r_id_o
          )) && dir_client_mark_i && dir_write_ready_i)
        r_client_marked_o <= 1'b1;
      if (rs == R_HIT_DATA && !l2_sram_wblock_i && r_selected_resident_i
          && (!rs_rvalid_o || s_rready_i) && r_len_o != 8'd0 && !same_line(
              r_addr_o, r_next_addr_o
          ))
        r_client_marked_o <= 1'b0;
    end
  end

  // Install metadata & reset wipe.
  always_ff @(posedge clock) begin
    if (reset) begin
      {cache_install_o, install_streamed_o, cache_install_dirty_o} <= '0;
      {install_idx_o, install_tag_o, install_way_o, r_selected_way_o} <= '0;
      {r_store_merge_data_o, wipe_set_o} <= '0;
      wipe_done_o <= BoomBankedStore || BulkSetClear;
    end else begin
      if (!BoomBankedStore && !wipe_done_o) begin
        wipe_set_o <= wipe_set_o + 1'b1;
        if (wipe_set_o == IndexBits'(NSets - 1)) wipe_done_o <= 1'b1;
      end
      cache_install_o <= 1'b0;
      if (ms_complete_valid_i) install_streamed_o <= 1'b1;
      else if (rs == R_IDLE && !cache_install_o && !boom_bank_line_busy_i)
        install_streamed_o <= 1'b0;
      if (rs == R_IDLE) begin
        if (ms_late_response_issue_i || ms_complete_valid_i) begin
          install_idx_o <= ms_retire_addr_i[IndexMsb:IndexLsb];
          install_tag_o <= TagBits'(rapt_pkg::canonical_addr(ms_retire_addr_i) >> TagLsb);
          install_way_o <= ms_way_i[int'(ms_response_slot_i)];
          if (ms_complete_valid_i) begin
            cache_install_dirty_o <= 1'b0;
            if (ms_retire_resp_i == 2'b00) cache_install_o <= 1'b1;
          end
        end else if (r_idle_burst_branch && !burst_direct_hit_i
                     && !(burst_lookup_clients_i && burst_lookup_state_i != 2'b00)
                     && (burst_lookup_hit_i
                         || (!(burst_lookup_dirty_i && burst_lookup_state_i != 2'b00)
                             && burst_all_full_i)))
          r_selected_way_o <= burst_lookup_way_i;
        else if (r_idle_store_branch) r_selected_way_o <= drain_lookup_way_i;
      end
      if (rs == R_HIT && !(dir_client_mark_i && !dir_write_ready_i) && !l2_sram_wblock_i
          && r_hit_i && BoomBankedStore)
        r_selected_way_o <= r_hit_way_i;
      if (rs == R_EVICT_PROBE && !release_pending_i && (!victim_clients_o || probe_ready_i)) begin
        if (owned_put_hit) begin
          if (!burst_all_full_i || BoomBankedStore) r_selected_way_o <= victim_way_o;
          if (burst_all_full_i && !BoomBankedStore) begin
            cache_install_o <= 1'b1;
            cache_install_dirty_o <= 1'b1;
            install_idx_o <= r_idx_q;
            install_tag_o <= r_tag_q;
            install_way_o <= victim_way_o;
          end
        end else if (!dirty_victim && full_put) r_selected_way_o <= victim_way_o;
      end
      if (rs == R_EVICT_B && evict_done_valid && m_bresp_i == 2'b00 && full_put)
        r_selected_way_o <= victim_way_o;
      if (rs == R_STORE_MERGE_LATCH)
        r_store_merge_data_o <= merge_store_word(sel_read_data_i, drain_wdata_i, drain_wstrb_i);
      if ((rs == R_STORE_MERGE_WRITE && bank_write_word_ready_i)
          || (rs == R_BURST_HIT_MERGE && r_fill_cnt_o == L2_LINE_LEN'(LineSize - 1)
              && !BoomBankedStore)
          || (rs == R_BURST_PUT_WRITE && (!burst_put_word_valid_i || bank_write_word_ready_i)
              && r_fill_cnt_o == L2_LINE_LEN'(LineSize - 1))) begin
        cache_install_o <= 1'b1;
        cache_install_dirty_o <= 1'b1;
        install_idx_o <= r_idx_q;
        install_tag_o <= r_tag_q;
        install_way_o <= r_selected_way_o;
        if (rs == R_STORE_MERGE_WRITE || rs == R_BURST_PUT_WRITE) install_streamed_o <= 1'b1;
      end
      if (rs == R_MISS_R && m_rvalid_i && m_rready_i && m_rid_i == m_arid
          && m_rlast_i && m_rresp_i == 2'b00 && r_resp_o == 2'b00) begin
        if (blocking_refill_streamed_i) begin
          r_selected_way_o <= victim_way_o;
          if (!r_store_fill_o && !r_burst_fill_o) begin
            cache_install_o <= 1'b1;
            install_streamed_o <= 1'b1;
            install_idx_o <= r_idx_q;
            install_tag_o <= r_tag_q;
            install_way_o <= victim_way_o;
            cache_install_dirty_o <= 1'b0;
          end
        end else begin
          cache_install_o <= 1'b1;
          install_idx_o <= r_idx_q;
          install_tag_o <= r_tag_q;
          install_way_o <= victim_way_o;
          cache_install_dirty_o <= r_store_fill_o || r_burst_fill_o;
        end
      end
      if (rs == R_INSTALL_READ && BoomBankedStore && !l2_sram_wblock_i && dir_read_ready_i)
        r_selected_way_o <= install_way_o;
    end
  end

  assign rs_o = rs;
  assign rs_parent_o = rs_parent;
  assign evict_valid_o = evict_valid;
  assign hit_valid_o = hit_valid;
  assign victim_bus_o = {
    victim_way_o, victim_tag_o, victim_dirty_o, victim_clients_o, evict_word_o
  };
  assign r_req_bus_o = {
    r_addr_o, r_id_o, r_len_o, r_size_o, r_burst_o, r_wrap_mask_o, r_cache_o, r_word_o,
    r_fill_cnt_o, r_resp_o, r_up_done_o, r_store_fill_o, r_burst_fill_o, r_prefetch_o,
    r_client_marked_o
  };
  assign rs_r_bus_o = {
    rs_rvalid_o, rs_rdata_o, rs_rlast_o, rs_rresp_o, rs_rid_o, ms_response_secondary_o
  };
  assign install_bus_o = {
    cache_install_o, install_streamed_o, cache_install_dirty_o, install_idx_o, install_tag_o,
    install_way_o, wipe_set_o, wipe_done_o
  };
  assign axi_m_ar_bus_o = {
    axi_m_arvalid_o, axi_m_araddr_o, axi_m_arid_o, axi_m_arlen_o, axi_m_arsize_o, axi_m_arburst_o,
    axi_m_arcache_o
  };
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
