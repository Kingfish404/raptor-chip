// L2 forwarded-write coherence journal and outer-B error/scalar-replay tracker.
// Retains cache-hitting forwarded burst beats until outer B succeeds, then
// probes owning clients and replays updates into the L2 bank. Also tracks
// directory lookups for outer-B errors and non-bufferable forwarded scalars.
`include "rapt.svh"
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_forward_journal #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter int WbufDepth = 40,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int WbufPtrW = $clog2(WbufDepth),
    parameter int WordBytes = DataW / 8,
    parameter int OffsetBits = L2_LINE_LEN + $clog2(WordBytes),
    parameter int ForwardLogAddrBits = OffsetBits + L2_LEN + TagBits
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input  logic                          clock,
    input  logic                          reset,
    input  logic                          ws_is_b_i,
    input  logic                          rs_is_evict_b_i,
    input  logic                          cbo_is_b_i,
    input  logic                          m_bvalid_i,
    input  logic                          m_bready_i,
    input  logic [1:0]                    m_bresp_i,
    input  logic                          forward_b_match_i,
    input  logic [WbufPtrW-1:0]           forward_b_slot_i,
    input  logic [WbufPtrW-1:0]           b_wptr_i,
    input  logic                          forward_scalar_head_i,
    input  logic                          forward_scalar_own_i,
    input  logic                          legacy_error_hit_i,
    input  logic [WayBits-1:0]            legacy_error_way_i,
    input  logic                          burst_aw_forward_start_i,
    input  logic                          burst_write_fire_i,
    input  logic                          s_wlast_i,
    input  logic                          forward_log_push_i,
    input  logic [XLEN-1:0]               burst_addr_i,
    input  logic [WayBits-1:0]            burst_lookup_way_i,
    input  logic                          burst_lookup_clients_i,
    input  logic [DataW-1:0]               s_wdata_i,
    input  logic [WordBytes-1:0]          s_wstrb_i,
    input  logic                          dir_demand_read_valid_i,
    input  logic                          dir_read_ready_i,
    input  logic                          cache_install_i,
    input  logic                          dir_result_valid_i,
    input  logic                          dir_result_for_error_i,
    input  logic                          dir_result_hit_i,
    input  logic [WayBits-1:0]            dir_result_way_i,
    input  logic                          dir_result_clients_i,
    input  logic                          release_pending_i,
    input  logic                          bank_write_word_ready_i,
    input  logic                          probe_ready_i,
    input  logic                          idle_grant_i,
    input  logic                          boom_bank_line_busy_i,
    input  logic                          dir_write_ready_i,
    output logic [2:0]                    forward_replay_state_o,
    output logic                          forward_cache_pending_o,
    output logic [8:0]                    forward_log_count_o,
    output logic [ForwardLogAddrBits-1:0] forward_log_addr_o,
    output logic [WayBits-1:0]            forward_log_way_o,
    output logic                          forward_log_clients_o,
    output logic [DataW-1:0]               forward_log_data_o,
    output logic [WordBytes-1:0]          forward_log_mask_o,
    output logic                          forward_replay_b_match_o,
    output logic                          forward_replay_probe_request_o,
    output logic                          forward_replay_request_o,
    output logic                          forward_replay_commit_o,
    output logic [1:0]                    error_lookup_state_o,
    output logic                          error_lookup_hit_o,
    output logic [WayBits-1:0]            error_lookup_way_o,
    output logic                          write_response_error_o,
    output logic                          dir_error_pending_o,
    output logic                          dir_error_lookup_request_o,
    output logic                          dir_error_hit_o,
    output logic [WayBits-1:0]            dir_error_way_o,
    output logic                          dir_error_inv_o,
    output logic                          forward_scalar_probe_request_o,
    output logic                          forward_scalar_write_request_o,
    output logic                          forward_scalar_commit_o,
    output logic                          forward_scalar_keep_client_o,
    output logic                          forward_scalar_release_preempt_o
);
  localparam int ForwardLogDepth = 256;

  typedef struct packed {
    logic [ForwardLogAddrBits-1:0] addr;
    logic [WayBits-1:0] way;
    logic clients;
    logic [DataW-1:0] data;
    logic [WordBytes-1:0] mask;
  } forward_log_entry_t;

  typedef enum logic [2:0] {
    F_IDLE,
    F_FETCH,
    F_PROBE,
    F_APPLY,
    F_DONE
  } forward_replay_state_t;

  typedef enum logic [1:0] {
    E_IDLE,
    E_RESULT,
    E_WRITE
  } error_lookup_state_t;

  forward_replay_state_t forward_replay_state;
  forward_log_entry_t forward_log_wdata, forward_log_rdata;
  logic forward_cache_pending;
  logic [8:0] forward_log_count;
  logic [WbufPtrW-1:0] forward_log_rsp_slot;
  logic [7:0] forward_replay_index;
  // Forwarded hits block new AR/AW until B to protect invalidated clients.
  logic forward_replay_probed_valid;
  logic [ForwardLogAddrBits-OffsetBits-1:0] forward_replay_probed_line;
  logic forward_replay_line_probed;
  logic forward_replay_probe_request;
  logic forward_replay_b_match;
  logic forward_replay_request, forward_replay_commit;

  error_lookup_state_t error_lookup_state;
  logic error_lookup_hit_q;
  logic [WayBits-1:0] error_lookup_way_q;
  logic error_lookup_clients_q;
  logic write_response_error;
  logic dir_error_pending, dir_error_lookup_request;
  logic dir_error_hit;
  logic [WayBits-1:0] dir_error_way;
  logic dir_error_inv;
  logic forward_scalar_probe_request, forward_scalar_probe_done;
  logic forward_scalar_write_request, forward_scalar_commit;
  logic forward_scalar_release_preempt;

  assign forward_replay_line_probed = forward_replay_probed_valid
      && forward_replay_probed_line == forward_log_rdata.addr[ForwardLogAddrBits-1:OffsetBits];
  assign forward_replay_probe_request = forward_replay_state == F_PROBE && !release_pending_i;
  assign forward_replay_b_match = forward_b_match_i && forward_cache_pending
      && forward_b_slot_i == forward_log_rsp_slot && m_bresp_i == 2'b00;

  assign forward_log_wdata.addr = ForwardLogAddrBits'(rapt_pkg::canonical_addr(burst_addr_i));
  assign forward_log_wdata.way = burst_lookup_way_i;
  assign forward_log_wdata.clients = burst_lookup_clients_i;
  assign forward_log_wdata.data = s_wdata_i;
  assign forward_log_wdata.mask = s_wstrb_i;

  // A forwarded hit blocks the next AW. Replay starts only after the last W
  // reaches the outer port and the matching B arrives. F_FETCH is the SRAM
  // read cycle. The output holds through probe, release and bank stalls.
  if (BoomBankedStore) begin : g_journal
    localparam int Banks = ($bits(forward_log_entry_t) + 63) / 64;
    logic [Banks*64-1:0] write_data, read_data;
    wire fetch = forward_replay_state == F_FETCH;
    wire [7:0] addr = fetch ? forward_replay_index : forward_log_count[7:0];
    assign write_data = (Banks * 64)'(forward_log_wdata);
    assign forward_log_rdata = forward_log_entry_t'(read_data);

    for (genvar bank = 0; bank < Banks; bank++) begin : g_bank
      rapt_sram_1rw #(
          .ADDR_WIDTH($clog2(ForwardLogDepth)),
          .DATA_WIDTH(64)
      ) u_log (
          .sram_ctrl_i,
          .clock,
          .en(fetch || forward_log_push_i),
          .wen(forward_log_push_i),
          .addr,
          .rdata(read_data[bank*64+:64]),
          .wdata(write_data[bank*64+:64]),
          .bwe('1)
      );
    end
    `RAPT_SVA_IMPLY(clock, reset, L2_REPLAY_EXCLUDES_PUSH, fetch, !forward_log_push_i)
  end else begin : g_no_journal
    // Legacy bursts never perform the BOOM forwarded-hit lookup.
    assign forward_log_rdata = '0;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      forward_cache_pending <= 1'b0;
      forward_log_count <= '0;
      forward_log_rsp_slot <= '0;
      forward_replay_index <= '0;
      forward_replay_probed_valid <= 1'b0;
      forward_replay_probed_line <= '0;
      forward_replay_state <= F_IDLE;
    end else begin
      if (burst_aw_forward_start_i) forward_log_count <= '0;
      if (forward_log_push_i) begin
        forward_cache_pending <= 1'b1;
        forward_log_count <= forward_log_count + 1'b1;
      end
      if (burst_write_fire_i && s_wlast_i && (forward_cache_pending || forward_log_push_i))
        forward_log_rsp_slot <= b_wptr_i;
      unique case (forward_replay_state)
        F_IDLE:
        if (m_bvalid_i && forward_replay_b_match) begin
          forward_replay_index <= '0;
          forward_replay_probed_valid <= 1'b0;
          forward_replay_state <= F_FETCH;
        end
        F_FETCH: forward_replay_state <= F_APPLY;
        F_PROBE:
        if (forward_replay_probe_request && probe_ready_i) begin
          forward_replay_probed_valid <= 1'b1;
          forward_replay_probed_line <= forward_log_rdata.addr[ForwardLogAddrBits-1:OffsetBits];
          forward_replay_state <= F_APPLY;
        end
        F_APPLY:
        if (forward_log_rdata.clients && !forward_replay_line_probed)
          forward_replay_state <= F_PROBE;
        else if (forward_replay_commit) begin
          if ({1'b0, forward_replay_index} + 9'd1 == forward_log_count)
            forward_replay_state <= F_DONE;
          else begin
            forward_replay_index <= forward_replay_index + 1'b1;
            forward_replay_state <= F_FETCH;
          end
        end
        F_DONE:
        if (m_bvalid_i && m_bready_i) begin
          forward_cache_pending <= 1'b0;
          forward_log_count <= '0;
          forward_replay_probed_valid <= 1'b0;
          forward_replay_state <= F_IDLE;
        end
        default: forward_replay_state <= F_IDLE;
      endcase
      if (m_bvalid_i && m_bready_i && forward_b_match_i && forward_cache_pending
          && forward_b_slot_i == forward_log_rsp_slot && m_bresp_i != 2'b00) begin
        forward_cache_pending <= 1'b0;
        forward_log_count <= '0;
        forward_replay_probed_valid <= 1'b0;
        forward_replay_state <= F_IDLE;
      end
    end
  end

`ifdef RAPT_ASSERT_EN
  always_ff @(posedge clock) begin
    if (!reset && forward_log_push_i)
      assert (forward_log_count < 9'(ForwardLogDepth))
      else $fatal(1, "L2 forwarded hit journal exceeded the AXI burst limit");
  end
`endif

  `RAPT_SVA_IMPLY(clock, reset, L2_REPLAY_HOLDS_B, forward_replay_state != F_IDLE,
                  m_bvalid_i && forward_replay_b_match)

  assign write_response_error = ws_is_b_i && m_bvalid_i && m_bready_i
      && !rs_is_evict_b_i && !cbo_is_b_i && m_bresp_i != 2'b00;
  assign dir_error_pending = BoomBankedStore && ws_is_b_i && m_bvalid_i
      && ((m_bresp_i != 2'b00 && !forward_scalar_head_i)
          || (m_bresp_i == 2'b00 && forward_scalar_head_i));
  assign dir_error_lookup_request = dir_error_pending && error_lookup_state == E_IDLE
      && !dir_demand_read_valid_i && dir_read_ready_i && !cache_install_i;

  always_ff @(posedge clock) begin
    if (reset) begin
      error_lookup_state <= E_IDLE;
      error_lookup_hit_q <= 1'b0;
      error_lookup_way_q <= '0;
      error_lookup_clients_q <= 1'b0;
    end else begin
      unique case (error_lookup_state)
        E_IDLE:  if (dir_error_lookup_request) error_lookup_state <= E_RESULT;
        E_RESULT:
        if (dir_result_valid_i && dir_result_for_error_i) begin
          error_lookup_hit_q <= dir_result_hit_i;
          error_lookup_way_q <= dir_result_way_i;
          error_lookup_clients_q <= dir_result_clients_i;
          error_lookup_state <= E_WRITE;
        end
        E_WRITE: if (m_bvalid_i && m_bready_i) error_lookup_state <= E_IDLE;
        default: error_lookup_state <= E_IDLE;
      endcase
    end
  end

  always_comb begin
    if (BoomBankedStore) begin
      dir_error_hit = error_lookup_hit_q;
      dir_error_way = error_lookup_way_q;
    end else begin
      dir_error_hit = legacy_error_hit_i;
      dir_error_way = legacy_error_way_i;
    end
  end

  assign dir_error_inv = BoomBankedStore && write_response_error && dir_error_hit
      && !forward_scalar_head_i;

  // Non-bufferable scalar stores apply to L2 after successful outer B
  // and any D-client release, preserving older dirty bytes on error.
  // Child FSMs decode active phases only. Idle is known directly from the
  // parent register when granting the bank to a forwarded write.
  // The D client answers no probe while it waits for the B of its own write to
  // this line. The directory keeps the client bit because the client keeps the
  // line.
  wire forward_scalar_probe_client = error_lookup_clients_q && !forward_scalar_own_i;
  assign forward_scalar_probe_request = forward_scalar_head_i && ws_is_b_i
      && m_bvalid_i && m_bresp_i == 2'b00
      && error_lookup_state == E_WRITE && error_lookup_hit_q && forward_scalar_probe_client
      && !forward_scalar_probe_done && idle_grant_i;

  always_ff @(posedge clock) begin
    if (reset) forward_scalar_probe_done <= 1'b0;
    else if (ws_is_b_i && m_bvalid_i && m_bready_i && forward_scalar_head_i)
      forward_scalar_probe_done <= 1'b0;
    else if (forward_scalar_probe_request && probe_ready_i) forward_scalar_probe_done <= 1'b1;
  end

  assign forward_scalar_write_request = forward_scalar_head_i && ws_is_b_i
      && m_bvalid_i && m_bresp_i == 2'b00
      && error_lookup_state == E_WRITE && error_lookup_hit_q
      && (!forward_scalar_probe_client || forward_scalar_probe_done)
      && idle_grant_i && !boom_bank_line_busy_i && dir_write_ready_i;
  assign forward_scalar_commit = forward_scalar_write_request && bank_write_word_ready_i;

  assign forward_replay_request = forward_replay_state == F_APPLY
      && (!forward_log_rdata.clients || forward_replay_line_probed)
      && idle_grant_i && !boom_bank_line_busy_i && dir_write_ready_i;
  assign forward_replay_commit = forward_replay_request && bank_write_word_ready_i;
  assign forward_scalar_release_preempt = forward_scalar_head_i && ws_is_b_i
      && m_bvalid_i && m_bresp_i == 2'b00 && error_lookup_state == E_WRITE;

  assign forward_replay_state_o = forward_replay_state;
  assign forward_cache_pending_o = forward_cache_pending;
  assign forward_log_count_o = forward_log_count;
  assign forward_log_addr_o = forward_log_rdata.addr;
  assign forward_log_way_o = forward_log_rdata.way;
  assign forward_log_clients_o = forward_log_rdata.clients;
  assign forward_log_data_o = forward_log_rdata.data;
  assign forward_log_mask_o = forward_log_rdata.mask;
  assign forward_replay_b_match_o = forward_replay_b_match;
  assign forward_replay_probe_request_o = forward_replay_probe_request;
  assign forward_replay_request_o = forward_replay_request;
  assign forward_replay_commit_o = forward_replay_commit;
  assign error_lookup_state_o = error_lookup_state;
  assign error_lookup_hit_o = error_lookup_hit_q;
  assign error_lookup_way_o = error_lookup_way_q;
  assign write_response_error_o = write_response_error;
  assign dir_error_pending_o = dir_error_pending;
  assign dir_error_lookup_request_o = dir_error_lookup_request;
  assign dir_error_hit_o = dir_error_hit;
  assign dir_error_way_o = dir_error_way;
  assign dir_error_inv_o = dir_error_inv;
  assign forward_scalar_keep_client_o = forward_scalar_own_i && error_lookup_clients_q;
  assign forward_scalar_probe_request_o = forward_scalar_probe_request;
  assign forward_scalar_write_request_o = forward_scalar_write_request;
  assign forward_scalar_commit_o = forward_scalar_commit;
  assign forward_scalar_release_preempt_o = forward_scalar_release_preempt;
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
