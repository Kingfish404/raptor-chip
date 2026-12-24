// L1D C-channel Release / eviction controller for inclusive L2.
// Wraps the Release buffer, detects nested SinkC releases against live
// SinkD refills, and drives the lookup/data-write/directory-commit FSM.
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_release_ctrl #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter bit BoomBankedStore = 1'b1,
    parameter int BoomNormalMshrs = 5,
    parameter int TagBits = 18,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int DirResBusW = WayBits + TagBits + 6,
    parameter int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19
) (
    input  logic                          clock,
    input  logic                          reset,
    input  logic                          release_valid_i,
    input  logic [XLEN-1:0]               release_addr_i,
    input  logic [DataW-1:0]               release_data_i,
    input  logic                          release_has_data_i,
    input  logic [DataW/XLEN-1:0] release_mask_i,
    input  logic                          release_last_i,
    input  logic [DirResBusW-1:0]         dir_res_bus_i,
    input  logic [BoomNormalMshrs-1:0]          ms_slot_valid_i,
    input  logic [BoomNormalMshrs-1:0]          ms_slot_done_i,
    input  logic [1:0]                    ms_slot_resp_i[BoomNormalMshrs],
    input  logic [BoomNormalMshrs-1:0]    ms_installed_i,
    input  logic [BoomNormalMshrs-1:0]    ms_early_sent_i,
    input  logic [BoomNormalMshrs-1:0]    ms_prefetch_i,
    input  logic [XLEN-1:0]               ms_line_addr_i[BoomNormalMshrs],
    input  logic [WayBits-1:0]            ms_way_i[BoomNormalMshrs],
    input  logic [(1 << L2_LINE_LEN)-1:0] ms_beat_valid_i[BoomNormalMshrs],
    input  logic                          sched_grant_i,
    input  logic                          lookup_gate_i,
    input  logic                          dir_write_gate_i,
    output logic                          release_ready_o,
    output logic                          release_ack_o,
    output logic [DataW/XLEN-1:0] head_mask_o,
    output logic [RelBusW-1:0]            rel_bus_o
);
  localparam int LineSize   = 1 << L2_LINE_LEN;
  localparam int WordBytes  = DataW / 8;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);

  logic dir_result_valid_i, dir_result_hit_i, dir_result_dirty_i, dir_result_clients_u;
  logic [WayBits-1:0] dir_result_way_i;
  logic [TagBits-1:0] dir_result_tag_u;
  logic [1:0] dir_result_state_i;
  assign {dir_result_valid_i, dir_result_hit_i, dir_result_way_i, dir_result_tag_u,
          dir_result_state_i, dir_result_dirty_i, dir_result_clients_u} = dir_res_bus_i;

  typedef enum logic [1:0] {
    REL_IDLE,
    REL_LOOKUP,
    REL_DATA,
    REL_DIRECTORY
  } release_state_t;

  release_state_t release_state;
  logic release_head_valid, release_head_complete, release_head_pop, release_head_has_data;
  logic release_head_word_valid;
  logic release_buffer_busy, release_buffer_push_ready;
  logic [XLEN-1:0] release_head_addr;
  logic [DataW-1:0] release_head_data;
  logic [DataW/XLEN-1:0] release_head_mask;
  assign head_mask_o = release_head_mask;
  logic [L2_LINE_LEN-1:0] release_word;
  logic [WayBits-1:0] release_way_q;
  logic [1:0] release_dir_state_q;
  logic release_dir_dirty_q;
  logic release_nested_q, release_nested_candidate;
  logic release_nested_retry;
  logic [2:0] release_nested_slot_q, release_nested_slot;
  logic release_same_line_pending;
  logic release_lookup_candidate, release_lookup_fire;
  logic release_word_request, release_word_fire, release_word_step;
  logic release_dir_write_candidate, release_dir_write_fire;
  logic release_pending;

  // Reserve the directory from C first beat through its Release.
  assign release_pending = (BoomBankedStore && release_valid_i)
      || release_buffer_busy || release_state != REL_IDLE;
  assign release_head_pop = release_dir_write_fire;
  assign release_ack_o = release_dir_write_fire;
  assign release_ready_o = BoomBankedStore && release_buffer_push_ready;

  rapt_l2_release_buffer #(
      .Xlen(XLEN),
      .DataW(DataW),
      .LineBytes(LineSize * WordBytes),
      .BypassFirstBeat(1'b0)
  ) u_release_buffer (
      .clock,
      .reset,
      .push_valid(BoomBankedStore && release_valid_i),
      .push_ready(release_buffer_push_ready),
      .push_addr(release_addr_i),
      .push_data(release_data_i),
      .push_has_data(release_has_data_i),
      .push_mask(release_mask_i),
      .push_last(release_last_i),
      .busy_o(release_buffer_busy),
      .head_valid(release_head_valid),
      .head_complete(release_head_complete),
      .head_pop(release_head_pop),
      .head_addr(release_head_addr),
      .head_has_data(release_head_has_data),
      .head_word(release_word),
      .head_word_valid(release_head_word_valid),
      .head_data(release_head_data),
      .head_mask(release_head_mask)
  );

  // C can take a way during SinkD refill; each C word waits for its SinkD beat.
  always_comb begin
    release_same_line_pending = 1'b0;
    release_nested_candidate = 1'b0;
    release_nested_slot = '0;
    for (int slot = 0; slot < BoomNormalMshrs; slot++) begin
      if (release_head_valid && ms_slot_valid_i[slot] && !ms_installed_i[slot]
          && ms_line_addr_i[slot][XLEN-1:OffsetBits]
                 == release_head_addr[XLEN-1:OffsetBits]) begin
        if ((ms_early_sent_i[slot] && !ms_prefetch_i[slot])
            || (ms_slot_done_i[slot] && ms_slot_resp_i[slot] == 2'b00)) begin
          release_nested_candidate = 1'b1;
          release_nested_slot = 3'(slot);
        end else release_same_line_pending = 1'b1;
      end
    end
  end

  assign release_lookup_candidate = BoomBankedStore && release_state == REL_IDLE
      && release_head_valid && !release_same_line_pending && lookup_gate_i;
  // C's first lookup blocks primary AR/AW; independent secondaries queue.
  assign release_lookup_fire = release_lookup_candidate && sched_grant_i;

  // SinkC has priority over line installs and resident store writes. Different
  // SRAM banks can write on the same edge; a displaced install bank retries.
  assign release_word_request = release_state == REL_DATA && release_head_has_data
      && release_head_word_valid && (|release_head_mask)
      && (!release_nested_q
          || ms_beat_valid_i[int'(release_nested_slot_q)][release_word]);
  assign release_word_fire = release_word_request;
  assign release_word_step = release_state == REL_DATA
      && release_head_word_valid && ((release_head_mask == '0) || release_word_fire);

  assign release_dir_write_candidate = release_state == REL_DIRECTORY
      && release_head_complete && dir_write_gate_i
      && (!release_nested_q
          || (ms_slot_done_i[int'(release_nested_slot_q)]
              && ms_slot_resp_i[int'(release_nested_slot_q)] == 2'b00));
  assign release_dir_write_fire = release_dir_write_candidate && sched_grant_i;
  assign release_nested_retry = BoomBankedStore && release_nested_q
      && ms_slot_done_i[int'(release_nested_slot_q)]
      && ms_slot_resp_i[int'(release_nested_slot_q)] != 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      release_state <= REL_IDLE;
      release_word <= '0;
      release_way_q <= '0;
      release_dir_state_q <= '0;
      release_dir_dirty_q <= 1'b0;
      release_nested_q <= 1'b0;
      release_nested_slot_q <= '0;
    end else if (release_nested_retry) begin
      // SinkD may have overwritten earlier C words during this refill. Keep
      // the Release buffer until Ack and replay every C word over the retry.
      release_word  <= '0;
      release_state <= release_head_has_data ? REL_DATA : REL_DIRECTORY;
    end else begin
      unique case (release_state)
        REL_IDLE:
        if (release_lookup_fire) begin
          release_nested_q <= release_nested_candidate;
          if (release_nested_candidate) begin
            release_nested_slot_q <= release_nested_slot;
            release_way_q <= ms_way_i[int'(release_nested_slot)];
            release_dir_state_q <= 2'b11;
            release_dir_dirty_q <= 1'b0;
            release_word <= '0;
            release_state <= release_head_has_data ? REL_DATA : REL_DIRECTORY;
          end else release_state <= REL_LOOKUP;
        end
        REL_LOOKUP:
        if (dir_result_valid_i) begin
          if (dir_result_hit_i) begin
            release_way_q <= dir_result_way_i;
            release_dir_state_q <= dir_result_state_i;
            release_dir_dirty_q <= dir_result_dirty_i;
            release_word <= '0;
            release_state <= release_head_has_data ? REL_DATA : REL_DIRECTORY;
          end
        end
        REL_DATA:
        if (release_word_step) begin
          if (&release_word) release_state <= REL_DIRECTORY;
          else release_word <= release_word + 1'b1;
        end
        REL_DIRECTORY:
        if (release_dir_write_fire) begin
          release_nested_q <= 1'b0;
          release_state <= REL_IDLE;
        end
        default: release_state <= REL_IDLE;
      endcase
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clock) begin
    if (!reset && release_state == REL_LOOKUP && dir_result_valid_i)
      assert (dir_result_hit_i)
      else $error("L1D released a line absent from inclusive L2");
    if (!reset && release_dir_write_fire && release_nested_q)
      assert (ms_slot_valid_i[int'(release_nested_slot_q)]
              && ms_slot_done_i[int'(release_nested_slot_q)]
              && !ms_installed_i[int'(release_nested_slot_q)])
      else $error("nested C Release lost its completed refill way");
  end
`endif

  assign rel_bus_o = {
    release_state,
    release_pending,
    release_head_valid,
    release_head_complete,
    release_head_addr,
    release_head_data,
    release_head_has_data,
    release_word,
    release_way_q,
    release_dir_state_q,
    release_dir_dirty_q,
    release_nested_q,
    release_nested_slot_q,
    release_nested_candidate,
    release_nested_retry,
    release_lookup_fire,
    release_word_request,
    release_word_fire,
    release_dir_write_fire
  };
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
