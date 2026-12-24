// L2 AXI burst write controller.
// Classifies multi-beat AW requests as allocating (segmented line merge/direct
// hit) or forwarded, drives burst directory lookups, manages Put-buffer pops
// into the line merge buffer, and tracks burst lifecycle state.
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_burst_ctrl #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int ID_W = 4,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter int TagBits = 18,
    parameter bit BoomBankedStore = 1'b1,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int LineSize = 1 << L2_LINE_LEN,
    parameter int WordBytes = DataW / 8
) (
    input  logic                       clock,
    input  logic                       reset,
    input  logic                       s_awvalid_i,
    input  logic                       s_awready_i,
    input  logic [XLEN-1:0]            s_awaddr_i,
    input  logic [ID_W-1:0]            s_awid_i,
    input  logic [7:0]                 s_awlen_i,
    input  logic [2:0]                 s_awsize_i,
    input  logic [1:0]                 s_awburst_i,
    input  logic [3:0]                 s_awcache_i,
    input  logic                       s_wvalid_i,
    input  logic                       s_wready_i,
    input  logic                       s_wlast_i,
    // The scalar miss head and allocating bursts own the same line buffer
    // exclusively. The first scalar beat replaces all preceding masks.
    input  logic                       scalar_start_i,
    input  logic                       scalar_merge_i,
    input  logic [L2_LINE_LEN-1:0]     scalar_word_i,
    input  logic [DataW-1:0]            scalar_data_i,
    input  logic [WordBytes-1:0]       scalar_mask_i,
    input  logic                       m_aw_fire_i,
    input  logic                       m_w_fire_i,
    input  logic                       m_b_fire_i,
    input  logic                       put_head_valid_i,
    input  logic [DataW-1:0]            put_pop_data_i,
    input  logic [WordBytes-1:0]       put_pop_mask_i,
    input  logic                       put_pop_last_i,
    input  logic                       rs_is_idle_i,
    input  logic                       rs_is_burst_done_i,
    input  logic                       rs_is_burst_error_i,
    input  logic                       dir_read_ready_i,
    input  logic                       dir_write_ready_i,
    input  logic                       dir_result_valid_i,
    input  logic                       dir_result_for_burst_i,
    input  logic                       dir_result_hit_i,
    input  logic [WayBits-1:0]         dir_result_way_i,
    input  logic [TagBits-1:0]         dir_result_tag_i,
    input  logic [1:0]                 dir_result_state_i,
    input  logic                       dir_result_dirty_i,
    input  logic                       dir_result_clients_i,
    input  logic                       bank_write_word_ready_i,
    input  logic                       release_pending_i,
    input  logic                       cache_install_i,
    input  logic                       dir_error_pending_i,
    input  logic                       dir_demand_read_valid_i,
    input  logic                       dir_aw_read_fire_i,
    input  logic                       dir_error_lookup_request_i,
    output logic                       burst_active_o,
    output logic                       burst_allocate_o,
    output logic                       burst_alloc_needs_read_o,
    output logic                       burst_all_full_o,
    output logic                       burst_segment_ready_o,
    output logic                       burst_aw_pending_o,
    output logic                       burst_input_started_o,
    output logic                       burst_input_done_o,
    output logic                       burst_w_done_o,
    output logic                       burst_direct_hit_o,
    output logic                       burst_put_pop_valid_o,
    output logic                       burst_direct_hit_pop_o,
    output logic                       burst_forward_pop_valid_o,
    output logic                       burst_write_fire_o,
    output logic                       burst_hit_update_o,
    output logic                       burst_forward_ready_o,
    output logic                       burst_lookup_required_o,
    output logic                       burst_lookup_pending_o,
    output logic                       burst_lookup_ready_o,
    output logic                       burst_lookup_hit_o,
    output logic [WayBits-1:0]         burst_lookup_way_o,
    output logic [TagBits-1:0]         burst_lookup_tag_o,
    output logic [1:0]                 burst_lookup_state_o,
    output logic                       burst_lookup_dirty_o,
    output logic                       burst_lookup_clients_o,
    output logic                       dir_burst_read_valid_o,
    output logic [XLEN-1:0]            burst_start_o,
    output logic [XLEN-1:0]            burst_addr_o,
    output logic [L2_LINE_LEN-1:0]     burst_fill_count_o,
    output logic [ID_W-1:0]            burst_id_o,
    output logic [7:0]                 burst_len_o,
    output logic [2:0]                 burst_size_o,
    output logic [1:0]                 burst_kind_o,
    output logic [3:0]                 burst_cache_o,
    output logic [DataW-1:0]            burst_line_buf_o[LineSize],
    output logic [WordBytes-1:0]       burst_mask_buf_o[LineSize]
);
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int ReadWrapBits = $clog2(16 * WordBytes);
  localparam int IndexBits = L2_LEN;
  localparam int ByteOffsetBits = $clog2(WordBytes);
  localparam int WordOffsetLsb = ByteOffsetBits;
  localparam int WordOffsetMsb = ByteOffsetBits + L2_LINE_LEN - 1;
  localparam int TagLsb = OffsetBits + IndexBits;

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
      2'b01: return (addr & ~((XLEN'(1) << size) - 1)) + (XLEN'(1) << size);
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

  logic burst_active, burst_aw_pending, burst_input_started, burst_input_done, burst_w_done;
  logic burst_allocate, burst_segment_ready;
  logic [L2_LINE_LEN-1:0] burst_fill_count;
  logic [DataW-1:0] burst_line_buf[LineSize];
  logic [WordBytes-1:0] burst_mask_buf[LineSize];
  logic [XLEN-1:0] burst_start, burst_addr, burst_pop_addr, burst_pop_next_addr;
  logic [ReadWrapBits-1:0] burst_wrap_mask;
  logic [ID_W-1:0] burst_id;
  logic [7:0] burst_len;
  logic [2:0] burst_size;
  logic [1:0] burst_kind;
  logic [3:0] burst_cache;
  logic burst_write_fire;
  logic burst_lookup_required, burst_lookup_pending, burst_lookup_ready;
  logic burst_lookup_hit, burst_forward_ready, burst_hit_update;
  logic burst_direct_hit, burst_direct_hit_pop;
  logic burst_put_pop_valid, burst_forward_pop_valid;
  logic [WayBits-1:0] burst_lookup_way;
  logic [TagBits-1:0] burst_lookup_tag;
  logic [1:0] burst_lookup_state;
  logic burst_lookup_dirty, burst_lookup_clients;
  logic burst_alloc_needs_read;
  logic [XLEN-1:0] burst_aw_last_addr, burst_aw_wrap_base, burst_aw_wrap_last;
  logic [XLEN-1:0] burst_aw_span;
  logic dir_burst_read_valid;
  logic burst_forward_b_fire;

  assign burst_direct_hit = BoomBankedStore && burst_active && burst_allocate
      && burst_lookup_ready && burst_lookup_hit && burst_lookup_state[1]
      && !burst_lookup_clients;
  assign burst_pop_next_addr = advance_read_addr(
      burst_pop_addr, burst_size, burst_kind, burst_wrap_mask
  );
  // Retain each burst beat across W gaps and commit each line segment.
  assign burst_put_pop_valid = BoomBankedStore && burst_active && burst_allocate
      && burst_input_started && !burst_w_done && put_head_valid_i
      && (rs_is_burst_error_i
          || (!burst_segment_ready && burst_lookup_ready
              && (!burst_direct_hit || bank_write_word_ready_i)));
  assign burst_direct_hit_pop = burst_put_pop_valid && burst_direct_hit && !rs_is_burst_error_i;
  assign burst_forward_pop_valid = BoomBankedStore && burst_active && !burst_allocate
      && !burst_aw_pending && !burst_w_done && burst_input_started
      && put_head_valid_i && m_w_fire_i;

  assign burst_aw_last_addr = s_awaddr_i + (XLEN'(s_awlen_i) << s_awsize_i);
  assign burst_aw_span = (XLEN'(s_awlen_i) + XLEN'(1)) << s_awsize_i;
  assign burst_aw_wrap_base = s_awaddr_i & ~(burst_aw_span - XLEN'(1));
  assign burst_aw_wrap_last = burst_aw_wrap_base + burst_aw_span - XLEN'(1);
  assign burst_alloc_needs_read = BoomBankedStore && s_awvalid_i
      && s_awlen_i != 8'd0
      && s_awcache_i[0] && |s_awcache_i[3:2] && cacheable_line(s_awaddr_i)
      && (source_read_shape(s_awaddr_i, s_awlen_i, s_awsize_i, s_awburst_i)
          || (s_awburst_i == 2'b01 && s_awsize_i <= 3'($clog2(WordBytes))
              && burst_aw_last_addr >= s_awaddr_i && cacheable_line(burst_aw_last_addr))
          || (s_awburst_i == 2'b10 && s_awsize_i <= 3'($clog2(WordBytes))
              && (s_awlen_i == 8'd1 || s_awlen_i == 8'd3 || s_awlen_i == 8'd7
                  || s_awlen_i == 8'd15)
              && (s_awaddr_i & ((XLEN'(1) << s_awsize_i) - XLEN'(1))) == '0
              && burst_aw_wrap_last >= burst_aw_wrap_base
              && cacheable_line(burst_aw_wrap_base) && cacheable_line(burst_aw_wrap_last)));

  assign burst_lookup_required = BoomBankedStore && burst_active && !burst_allocate
      && cacheable_line(burst_addr) && |burst_cache[3:2];
  assign dir_burst_read_valid = BoomBankedStore && burst_active
      && (burst_allocate ? rs_is_idle_i && !burst_segment_ready
                         : burst_lookup_required && !burst_input_done && s_wvalid_i)
      && (burst_allocate || !release_pending_i)
      && !burst_lookup_ready && !burst_lookup_pending
      && !cache_install_i && !dir_error_pending_i && !dir_demand_read_valid_i
      && !dir_aw_read_fire_i && !dir_error_lookup_request_i;
  assign burst_forward_ready = !burst_lookup_required
      || (burst_lookup_ready && (!burst_lookup_hit || dir_write_ready_i));

  assign burst_forward_b_fire = !burst_aw_pending && burst_w_done && m_b_fire_i;
  assign burst_write_fire = burst_active && s_wvalid_i && s_wready_i;
  assign burst_hit_update = burst_write_fire && !burst_allocate
      && burst_lookup_required && burst_lookup_hit;

  always_ff @(posedge clock) begin
    if (reset) begin
      burst_active <= 1'b0;
      burst_aw_pending <= 1'b0;
      burst_input_started <= 1'b0;
      burst_input_done <= 1'b0;
      burst_w_done <= 1'b0;
      burst_allocate <= 1'b0;
      burst_segment_ready <= 1'b0;
      burst_fill_count <= '0;
      burst_lookup_pending <= 1'b0;
      burst_lookup_ready <= 1'b0;
      burst_lookup_hit <= 1'b0;
      burst_lookup_way <= '0;
      burst_lookup_tag <= '0;
      burst_lookup_state <= '0;
      burst_lookup_dirty <= 1'b0;
      burst_lookup_clients <= 1'b0;
    end else begin
      if (s_awvalid_i && s_awready_i && s_awlen_i != 8'd0) begin
        burst_active <= 1'b1;
        burst_aw_pending <= !burst_alloc_needs_read;
        burst_input_started <= 1'b0;
        burst_input_done <= 1'b0;
        burst_w_done <= 1'b0;
        burst_allocate <= burst_alloc_needs_read;
        burst_segment_ready <= 1'b0;
        burst_fill_count <= burst_alloc_needs_read ? s_awaddr_i[WordOffsetMsb:WordOffsetLsb] : '0;
        burst_start <= s_awaddr_i;
        burst_addr <= s_awaddr_i;
        burst_pop_addr <= s_awaddr_i;
        burst_wrap_mask <= read_wrap_mask(s_awlen_i, s_awsize_i);
        burst_id <= s_awid_i;
        burst_len <= s_awlen_i;
        burst_size <= s_awsize_i;
        burst_kind <= s_awburst_i;
        burst_cache <= s_awcache_i;
        burst_lookup_pending <= burst_alloc_needs_read;
        burst_lookup_ready <= 1'b0;
      end
      if (dir_burst_read_valid && dir_read_ready_i) burst_lookup_pending <= 1'b1;
      if (dir_result_valid_i && dir_result_for_burst_i) begin
        burst_lookup_pending <= 1'b0;
        burst_lookup_ready <= 1'b1;
        burst_lookup_hit <= dir_result_hit_i;
        burst_lookup_way <= dir_result_way_i;
        burst_lookup_tag <= dir_result_tag_i;
        burst_lookup_state <= dir_result_state_i;
        burst_lookup_dirty <= dir_result_dirty_i;
        burst_lookup_clients <= dir_result_clients_i;
      end
      if (burst_active && m_aw_fire_i) burst_aw_pending <= 1'b0;
      if (burst_write_fire) begin
        if (BoomBankedStore) burst_input_started <= 1'b1;
        if (!burst_allocate) burst_lookup_ready <= 1'b0;
        if (s_wlast_i) begin
          if (BoomBankedStore) burst_input_done <= 1'b1;
          else burst_w_done <= 1'b1;
        end
        if (burst_kind == 2'b01)
          burst_addr <= (burst_addr & ~((XLEN'(1) << burst_size) - 1)) + (XLEN'(1) << burst_size);
        else if (burst_kind == 2'b10)
          burst_addr <= advance_read_addr(burst_addr, burst_size, burst_kind, burst_wrap_mask);
      end
      if (burst_put_pop_valid) begin
        burst_pop_addr <= burst_pop_next_addr;
        burst_fill_count <= burst_pop_next_addr[WordOffsetMsb:WordOffsetLsb];
        if (!rs_is_burst_error_i && (put_pop_last_i || !same_line(
                burst_pop_addr, burst_pop_next_addr
            )))
          burst_segment_ready <= 1'b1;
        if (put_pop_last_i) burst_w_done <= 1'b1;
      end
      if (burst_active && burst_allocate && rs_is_burst_done_i && !burst_w_done) begin
        burst_start <= burst_pop_addr;
        burst_lookup_ready <= 1'b0;
        burst_segment_ready <= 1'b0;
      end
      if (burst_forward_pop_valid && put_pop_last_i) burst_w_done <= 1'b1;
      if (burst_active && (burst_allocate
          ? (rs_is_burst_done_i || rs_is_burst_error_i) && burst_w_done
          : (BoomBankedStore ? burst_forward_pop_valid && put_pop_last_i : burst_forward_b_fire)))
        burst_active <= 1'b0;
    end
  end

  assign burst_active_o = burst_active;
  assign burst_allocate_o = burst_allocate;
  assign burst_alloc_needs_read_o = burst_alloc_needs_read;
  // Test actual byte coverage after the final accepted beat. Length, size
  // and WLAST alone cannot distinguish gaps, overlaps, narrow INCR or WRAP.
  wire start_segment = (s_awvalid_i && s_awready_i && s_awlen_i != 0)
      || (burst_active && burst_allocate && rs_is_burst_done_i && !burst_w_done);
  wire burst_merge = burst_put_pop_valid && !rs_is_burst_error_i && !burst_direct_hit;
  wire [L2_LINE_LEN-1:0] merge_word = burst_merge ? burst_fill_count : scalar_word_i;
  wire [DataW-1:0] merge_data = burst_merge ? put_pop_data_i : scalar_data_i;
  wire [WordBytes-1:0] merge_mask = burst_merge ? put_pop_mask_i : scalar_mask_i;
  logic [LineSize-1:0] word_full;
  for (genvar w = 0; w < LineSize; w++) begin : g_line_merge
    wire update = (burst_merge || scalar_start_i || scalar_merge_i)
        && merge_word == L2_LINE_LEN'(w);
    always_ff @(posedge clock) begin
      if (reset || start_segment) burst_mask_buf[w] <= '0;
      else if (scalar_start_i) burst_mask_buf[w] <= update ? merge_mask : '0;
      else if (update) burst_mask_buf[w] <= burst_mask_buf[w] | merge_mask;
      if (update) burst_line_buf[w] <= merge_store_word(burst_line_buf[w], merge_data, merge_mask);
    end
    assign word_full[w] = &burst_mask_buf[w];
  end
  assign burst_all_full_o = &word_full;
  assign burst_segment_ready_o = burst_segment_ready;
  assign burst_aw_pending_o = burst_aw_pending;
  assign burst_input_started_o = burst_input_started;
  assign burst_input_done_o = burst_input_done;
  assign burst_w_done_o = burst_w_done;
  assign burst_direct_hit_o = burst_direct_hit;
  assign burst_put_pop_valid_o = burst_put_pop_valid;
  assign burst_direct_hit_pop_o = burst_direct_hit_pop;
  assign burst_forward_pop_valid_o = burst_forward_pop_valid;
  assign burst_write_fire_o = burst_write_fire;
  assign burst_hit_update_o = burst_hit_update;
  assign burst_forward_ready_o = burst_forward_ready;
  assign burst_lookup_required_o = burst_lookup_required;
  assign burst_lookup_pending_o = burst_lookup_pending;
  assign burst_lookup_ready_o = burst_lookup_ready;
  assign burst_lookup_hit_o = burst_lookup_hit;
  assign burst_lookup_way_o = burst_lookup_way;
  assign burst_lookup_tag_o = burst_lookup_tag;
  assign burst_lookup_state_o = burst_lookup_state;
  assign burst_lookup_dirty_o = burst_lookup_dirty;
  assign burst_lookup_clients_o = burst_lookup_clients;
  assign dir_burst_read_valid_o = dir_burst_read_valid;
  assign burst_start_o = burst_start;
  assign burst_addr_o = burst_addr;
  assign burst_fill_count_o = burst_fill_count;
  assign burst_id_o = burst_id;
  assign burst_len_o = burst_len;
  assign burst_size_o = burst_size;
  assign burst_kind_o = burst_kind;
  assign burst_cache_o = burst_cache;
  for (genvar w = 0; w < LineSize; w++) begin : g_burst_buf_out
    assign burst_line_buf_o[w] = burst_line_buf[w];
    assign burst_mask_buf_o[w] = burst_mask_buf[w];
  end
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
