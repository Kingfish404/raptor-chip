`include "rapt_sva.svh"

// Sequential vector memory sequencer. The command is already irrevocably
// authorized. Requests use virtual byte addresses and naturally aligned wide beats when possible.
// The integration adapter owns translation, PMP/PMA, ordering and final errors.
// A successful store response must mean the store is no longer faultable. A
// fault response must not have performed that request's non-idempotent effect.
// Segment probes perform NO memory access. Multi-field segments containing a
// non-idempotent location are rejected before issuing any actual field access.
module rapt_vpu_memory #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int MemBits = 64,
    parameter int SizeBits = MemBits == 128 ? 3 : 2,
    parameter bit MisalignedMemory = 0,
    parameter bit SegTranspose = 1,
    parameter int TagBits = 10,
    parameter int AddrBits = $clog2(32 * VLEN / 8),
    parameter int IndexBits = $clog2(VLEN) + 1
) (
    input logic clock,
    input logic reset,
    input logic cmd_valid,
    output logic cmd_ready,
    input logic [31:0] cmd_insn,
    input logic [TagBits-1:0] cmd_tag,
    input logic [XLEN-1:0] cmd_base,
    input logic [XLEN-1:0] cmd_stride,
    input logic [XLEN-1:0] cmd_vtype,
    input logic [XLEN-1:0] cmd_vl,
    input logic [$clog2(VLEN)-1:0] cmd_vstart,
    output logic done_valid,
    input logic done_ready,
    output logic done_trap,
    output logic done_update,
    output logic done_fof,
    output logic [XLEN-1:0] done_cause,
    output logic [XLEN-1:0] done_tval,
    output logic [XLEN-1:0] done_vl,
    output logic [$clog2(VLEN)-1:0] done_vstart,
    output logic vr_valid,
    output logic vr_read_valid,
    input logic vr_ready,
    output logic vr_write,
    output logic [AddrBits-1:0] vr_addr,
    output logic [SizeBits-1:0] vr_size,
    output logic [MemBits-1:0] vr_wdata,
    output logic [7:0] vr_byte_enable,
    output logic vr_wr_last,
    output logic [31:0] store_row_done,
    input logic vr_rsp_valid,
    output logic vr_rsp_ready,
    input logic [MemBits-1:0] vr_rdata,
    output logic mem_valid,
    input logic mem_ready,
    output logic mem_write,
    output logic mem_probe,
    output logic mem_pair_more,
    output logic [XLEN-1:0] mem_addr,
    output logic [SizeBits-1:0] mem_size,
    output logic [MemBits-1:0] mem_wdata,
    output logic [TagBits-1:0] mem_tag,
    output logic [IndexBits-1:0] mem_index,
    output logic [2:0] mem_field,
    input logic mem_rsp_valid,
    output logic mem_rsp_ready,
    input logic [TagBits-1:0] mem_rsp_tag,
    input logic [IndexBits-1:0] mem_rsp_index,
    input logic [2:0] mem_rsp_field,
    input logic mem_rsp_probe,
    input logic [MemBits-1:0] mem_rdata,
    input logic mem_retry,
    input logic mem_fault,
    input logic mem_non_idempotent,
    input logic [XLEN-1:0] mem_cause,
    input logic [XLEN-1:0] mem_tval,
    output logic response_dropped
);
  localparam int VlenBytes = VLEN / 8;
  localparam int OffsetBits = IndexBits + 4;

  localparam logic [1:0] MaxBeatSize = XLEN == 64 && ELEN == 64 ? 2'd3 : 2'd2;

  typedef enum logic [4:0] {
    IDLE,
    CHECK,
    STRIDE_RESTART,
    MASK_REQ,
    MASK_RSP,
    INDEX_REQ,
    INDEX_RSP,
    PREPARE,
    STORE_REQ,
    STORE_RSP,
    REQUEST,
    RESPONSE,
    LOAD_REQ,
    LOAD_RSP,
    COMPLETE,
    LOAD_SPILL,
    SEG_LOAD_REQ,
    SEG_LOAD_RSP,
    SEG_LOAD_VRF,
    SEG_STORE_VRF,
    SEG_STORE_REQ,
    SEG_STORE_RSP
  } state_t;
  state_t state, element_entry;
  logic [31:0] insn_q;
  logic [TagBits-1:0] tag_q;
  logic [XLEN-1:0] base_q, stride_q, segment_base;
  // This sequencer preserves inactive/tail data for either policy.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0] type_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [IndexBits-1:0] index_q, limit_q;
  // CHECK consumes VL before a restart can begin. The two uses of this
  // register are disjoint, and both values fit in IndexBits.
  typedef union packed {
    logic [IndexBits-1:0] length;
    logic [IndexBits-1:0] restart_bits;
  } length_or_restart_t;
  length_or_restart_t vl_q;
  logic [2:0] field_q;
  logic [3:0] fields_q;
  // Log2 of the register spacing between successive segment fields.
  logic [1:0] group_q, data_size_q, index_size_q;
  logic probe_q, coalesce_allow_q, wide_checked_q, wide_checked_page_q, wide;
  logic splice_allow_q, unalign_store_allow_q;
  logic [2:0] store_sub_q;
  logic seg_vrf_req_done_q, seg_vrf_done_q;
  logic seg_vrf_inflight_q, seg_probe_inflight_q, seg_probe_done_q, seg_probe_fail_q;
  logic [1:0] seg_vrf_req_f_q;
  logic [3:0] seg_beat_q;
  logic [5:0] seg_off_q;
  logic [1:0] beat_size;
  logic [MaxBeatSize:1] beat_fits;
  logic [MemBits-1:0] data_q;
  logic [63:0] staged_word_q;
  logic pair_allow_q, pair_retry_q;
  localparam bit PairPort = MemBits == 128 && XLEN == 64 && VLEN == 128 && ELEN == 64;
  if (MemBits != 64 && !PairPort) begin : g_bad_mem_width
    initial $fatal(1, "Unsupported VLSU memory width");
  end
  logic prefetch_pending_q, spill_pending_q, load_write_pending_q;
  logic load, indexed, strided, whole, mask_transfer, fof;
  logic valid_width, legal, overlap;
  logic [1:0] width_size, data_size, next_group_shift;
  int signed lm, data_emul, index_emul;
  int unsigned fields, data_group, data_span, index_group;
  int unsigned dest_begin, dest_end, source_begin, source_end;
  logic [IndexBits-1:0] effective_vl;
  logic [OffsetBits-1:0] unit_elem_offset;
  logic [XLEN-1:0] address_increment;
  logic [IndexBits-1:0] next_index;
  logic last_field, field_complete, skip_element;
  logic accepted_response;
  wire [$clog2(MemBits)-1:0] mask_bit_idx = $clog2(MemBits)'(index_q[2:0]);

  assign cmd_ready = !reset && state == IDLE && !prefetch_pending_q;
  // LOAD_RSP consumes a registered VRF write acknowledgment. The final
  // acknowledgment can retire the command on that edge. If backpressured,
  // COMPLETE holds the same payload after the acknowledgment drains.
  wire final_load_ack = state == LOAD_RSP && vr_rsp_valid && last_field && next_index == limit_q;
  assign done_valid = !reset && !prefetch_pending_q && !spill_pending_q
      && ((state == COMPLETE && !load_write_pending_q) || final_load_ack);
  assign load = insn_q[6:0] == 7'h07;
  assign indexed = insn_q[26];
  assign strided = insn_q[27:26] == 2'b10;
  assign whole = insn_q[27:26] == 2'd0 && insn_q[24:20] == 5'b01000;
  assign mask_transfer = insn_q[27:26] == 2'd0 && insn_q[24:20] == 5'b01011;
  assign fof = load && insn_q[27:26] == 2'd0 && insn_q[24:20] == 5'b10000;

  always_comb begin
    width_size = 2'd0;
    valid_width = 1'b1;
    case (insn_q[14:12])
      3'b000: width_size = 2'd0;
      3'b101: width_size = 2'd1;
      3'b110: width_size = 2'd2;
      3'b111: width_size = 2'd3;
      default: valid_width = 1'b0;
    endcase
    fields = int'(insn_q[31:29]) + 1;
    lm = int'($signed(type_q[2:0]));
    data_size = indexed ? type_q[4:3] : width_size;
    data_emul = lm + int'(data_size) - int'(type_q[5:3]);
    index_emul = lm + int'(width_size) - int'(type_q[5:3]);
    data_group = data_emul > 0 ? (1 << data_emul) : 1;
    data_span = data_emul > 0 ? (fields << data_emul) : fields;
    index_group = index_emul > 0 ? (1 << index_emul) : 1;
    dest_begin = int'(insn_q[11:7]);
    dest_end = dest_begin + data_span;
    source_begin = int'(insn_q[24:20]);
    source_end = source_begin + index_group;
    overlap = dest_begin < source_end && source_begin < dest_end;
    effective_vl = vl_q.length;
    next_group_shift = 2'd0;
    legal = (load || insn_q[6:0] == 7'h27) && !insn_q[28] && valid_width
        && (8 << width_size) <= ELEN;
    if (insn_q[27:26] == 2'd0 && insn_q[24:20] != 5'd0 && !whole && !mask_transfer && !fof)
      legal = 1'b0;
    if (whole) begin
      legal &= insn_q[25] && (fields == 1 || fields == 2 || fields == 4 || fields == 8)
          && (dest_begin & (fields - 1)) == 0 && dest_begin + fields <= 32
          && (load || width_size == 2'd0);
      effective_vl = IndexBits'((fields * VlenBytes) >> width_size);
      fields = 1;
    end else begin
      legal &= !(|type_q[XLEN-1:8]) && type_q[2:0] != 3'd4
          && (8 << type_q[5:3]) <= ELEN
          && (lm >= 0 || (8 << type_q[5:3]) <= (ELEN >> (-lm)))
          && vl_q.length <= IndexBits'(VLEN);
      if (mask_transfer) begin
        legal &= fields == 1 && insn_q[25] && width_size == 2'd0;
        effective_vl = (vl_q.length + IndexBits'(7)) >> 3;
      end else begin
        next_group_shift = data_emul > 0 ? 2'(data_emul) : 2'd0;
        legal &= data_emul >= -3 && data_emul <= 3 && data_span <= 8
            && (dest_begin & (data_group - 1)) == 0 && dest_end <= 32;
        if (load && !insn_q[25] && dest_begin == 0) legal = 1'b0;
        if (indexed) begin
          legal &= (8 << width_size) <= XLEN && index_emul >= -3 && index_emul <= 3
              && (source_begin & (index_group - 1)) == 0 && source_end <= 32;
          // A store cannot read one register as both data and indices at
          // different EEWs. Reject before issuing any probe or VRF access.
          if (!load && overlap && data_size != width_size) legal = 1'b0;
          if (load && overlap) begin
            // Indexed segments prohibit any index/destination overlap.
            // Single-field loads follow the general EEW overlap constraints.
            if (fields != 1) legal = 1'b0;
            else if (data_size < width_size && dest_begin != source_begin) legal = 1'b0;
            else if (data_size > width_size && (index_emul < 0 || dest_end != source_end))
              legal = 1'b0;
          end
        end
      end
    end
    unit_elem_offset = OffsetBits'(index_q) * OffsetBits'(fields);
  end

  // The next element may issue immediately once its predecessor is irrevocable.
  // Segments always visit PREPARE with their probe phase initialized.
  always_comb begin
    if (!insn_q[25]) element_entry = MASK_REQ;
    else if (indexed) element_entry = INDEX_REQ;
    else if (MisalignedMemory && insn_q[31:29] == 0) element_entry = load ? REQUEST : STORE_REQ;
    else element_entry = PREPARE;
  end
  // Unit-stride streams with element-aligned but sub-beat-misaligned bases have
  // different memory and VRF phases. The memory descriptor covers naturally
  // aligned wide beats while VRF accesses repack and split across word edges.
  // When MisalignedMemory is enabled on 64-bit datapaths, unaligned unit-stride
  // loads use aligned 64-bit reads with a 1-word splice shift register (zero
  // VRF spills, never crossing into unneeded pages), and element-misaligned
  // unit-stride stores coalesce aligned beats strictly within complete-element
  // page spans (falling back to native EEW for any page-straddling element).
  wire [3:0] elem_bytes_4 = 4'd1 << data_size_q;
  wire [2:0] elem_align_mask_3 = 3'(elem_bytes_4 - 4'd1);
  wire [MaxBeatSize-1:0] elem_align_mask = MaxBeatSize'(elem_align_mask_3);
  wire [IndexBits-1:0] remaining = limit_q - index_q;
  wire [IndexBits+2:0] rem_bytes_full = {3'b0, remaining} << data_size_q;
  wire [IndexBits+2:0] inst_rem_bytes = rem_bytes_full - (IndexBits + 3)'(store_sub_q);
  wire [4:0] inst_rem_cap = (|inst_rem_bytes[IndexBits+2:4])
      ? 5'd16 : {1'b0, inst_rem_bytes[3:0]};
  wire [2:0] elem_phase = base_q[2:0] & elem_align_mask_3;
  wire [12:0] page_end_off = 13'd4096 - {9'd0, elem_bytes_4} + {10'd0, elem_phase};
  wire [12:0] page_burst_rem = ({1'b0, segment_base[11:0]} < page_end_off)
      ? (page_end_off - {1'b0, segment_base[11:0]}) : 13'd0;
  wire [4:0] page_rem_cap = (|page_burst_rem[12:4]) ? 5'd16 : {1'b0, page_burst_rem[3:0]};
  wire [4:0] store_burst_rem = (inst_rem_cap < page_rem_cap) ? inst_rem_cap : page_rem_cap;
  wire splice_load = splice_allow_q;
  wire unalign_store_active = unalign_store_allow_q && (store_burst_rem != 5'd0);
  wire byte_repack = !splice_load && coalesce_allow_q && (|base_q[MaxBeatSize-1:0])
      && (base_q[MaxBeatSize-1:0] & elem_align_mask) == '0;
  wire store_repack = byte_repack || unalign_store_active;
  for (genvar size = 1; size <= MaxBeatSize; size++) begin : g_beat
    wire [size-1:0] mask = {size{1'b1}} >> data_size_q;
    assign beat_fits[size] = !splice_load && !unalign_store_allow_q && coalesce_allow_q
        && data_size_q < 2'(size) && segment_base[size-1:0] == 0
        && (byte_repack || (index_q[size-1:0] & mask) == 0) && remaining > IndexBits'(mask);
  end
  always_comb begin
    if (splice_load) begin
      beat_size = 2'd3;
    end else if (unalign_store_active) begin
      beat_size = 2'd0;
      if (segment_base[0] == 1'b0 && store_burst_rem >= 5'd2) beat_size = 2'd1;
      if (segment_base[1:0] == 2'd0 && store_burst_rem >= 5'd4) beat_size = 2'd2;
      if (segment_base[2:0] == 3'd0 && store_burst_rem >= 5'd8) beat_size = 2'd3;
    end else begin
      beat_size = data_size_q;
      for (int size = 1; size <= MaxBeatSize; size++) begin
        if (beat_fits[size]) beat_size = 2'(size);
      end
    end
  end
  assign wide = |beat_fits;
  // Pair two complete aligned words only when memory and VRF phases agree.
  // Leave all unaligned splice, restart, masked and fault-first paths intact.
  wire unit_pair = pair_allow_q && !pair_retry_q && segment_base[3:0] == 0
      && (|rem_bytes_full[IndexBits+2:4]);
  wire coalesced_op = wide || unit_pair || splice_load || unalign_store_active;
  wire [2:0] vrf_byte_off = 3'(index_q[2:0] << data_size_q) + store_sub_q;
  wire [3:0] beat_bytes = 4'b0001 << beat_size;
  wire [2:0] splice_cur_off = segment_base[2:0];
  wire [3:0] splice_avail = 4'd8 - {1'b0, splice_cur_off};
  wire [3:0] splice_vrf_space = 4'd8 - {1'b0, vrf_byte_off};
  wire [3:0] splice_rem_cap = (|rem_bytes_full[IndexBits+2:3])
      ? 4'd8 : {1'b0, rem_bytes_full[2:0]};
  wire [3:0] splice_step_bytes = (splice_rem_cap < splice_vrf_space)
      ? splice_rem_cap : splice_vrf_space;
  wire [3:0] splice_step_elems = splice_step_bytes >> data_size_q;
  wire splice_fits_cur_word = splice_step_bytes <= splice_avail;
  logic staged_word_valid_q;
  wire splice_prime_only = splice_load && !staged_word_valid_q && !splice_fits_cur_word;
  wire splice_drain = splice_load && staged_word_valid_q && splice_fits_cur_word;
  wire [4:0] beat_elements = (unit_pair ? 5'd16 : {1'b0, beat_bytes}) >> data_size_q;
  wire [4:0] next_sub_sum = {2'b0, store_sub_q} + {1'b0, beat_bytes};
  wire [3:0] store_elem_adv = 4'(next_sub_sum >> data_size_q);
  wire [2:0] next_store_sub = unalign_store_active
      ? (next_sub_sum[2:0] & elem_align_mask_3) : 3'd0;
  assign next_index = splice_load ? (index_q + IndexBits'(splice_step_elems))
      : unalign_store_active ? (index_q + IndexBits'(store_elem_adv))
      : (index_q + IndexBits'(beat_elements));
  assign last_field = 4'(field_q) + 4'd1 == fields_q;
  assign address_increment = state == STRIDE_RESTART ? base_q
      : splice_load ? XLEN'(splice_step_bytes)
      : unit_pair ? XLEN'(16)
      : (wide || unalign_store_active) ? (XLEN'(1) << beat_size) : stride_q;
  wire [XLEN-1:0] next_segment_base = segment_base + address_increment;
  // Each successful unit-stride beat advances by a multiple of EEW.
  // The first alignment check therefore covers every later beat.
  wire stream = insn_q[25] && !indexed && !strided && fields_q == 1;
  localparam int SegBeatBytes = 1 << MaxBeatSize;
  localparam int SegBeatBits  = int'(MaxBeatSize);
  wire in_seg_load = (state == SEG_LOAD_REQ || state == SEG_LOAD_RSP || state == SEG_LOAD_VRF);
  wire in_seg_store = (state == SEG_STORE_VRF || state == SEG_STORE_REQ || state == SEG_STORE_RSP);
  wire in_seg_state = in_seg_load || in_seg_store;
  wire in_seg_mem = (state == SEG_LOAD_REQ || state == SEG_LOAD_RSP || state == SEG_STORE_VRF
      || state == SEG_STORE_REQ || state == SEG_STORE_RSP);

  // Per-chunk segment transpose geometry (1 VRF half-row = 8B per field, up to 32B).
  wire [3:0] seg_half_elems = 4'd8 >> data_size_q;
  wire [3:0] seg_rem_cap = (|remaining[IndexBits-1:4]) ? 4'd8 : remaining[3:0];
  wire [3:0] seg_chunk_elems = (seg_rem_cap < seg_half_elems) ? seg_rem_cap : seg_half_elems;
  wire [3:0] seg_vrf_bytes = seg_chunk_elems << data_size_q;
  wire [5:0] seg_nf_elems = (fields_q == 4'd2) ? {1'b0, seg_chunk_elems, 1'b0}
      : (fields_q == 4'd3) ? ({1'b0, seg_chunk_elems, 1'b0} + {2'b00, seg_chunk_elems})
      : {seg_chunk_elems, 2'b00};
  wire [5:0] seg_chunk_bytes = seg_nf_elems << data_size_q;
  wire [IndexBits-1:0] seg_next_index = index_q + IndexBits'(seg_chunk_elems);
  wire [XLEN-1:0] seg_next_base = segment_base + XLEN'(seg_chunk_bytes);
  wire [IndexBits-1:0] seg_next_rem = limit_q - seg_next_index;
  wire [3:0] seg_next_rem_cap = (|seg_next_rem[IndexBits-1:4]) ? 4'd8 : seg_next_rem[3:0];
  wire [3:0] seg_next_chunk_elems = (seg_next_rem_cap < seg_half_elems)
      ? seg_next_rem_cap : seg_half_elems;
  wire [5:0] seg_next_nf_elems = (fields_q == 4'd2) ? {1'b0, seg_next_chunk_elems, 1'b0}
      : (fields_q == 4'd3)
          ? ({1'b0, seg_next_chunk_elems, 1'b0} + {2'b00, seg_next_chunk_elems})
      : {seg_next_chunk_elems, 2'b00};
  wire [5:0] seg_next_chunk_bytes = seg_next_nf_elems << data_size_q;
  wire [12:0] seg_next_page_end = {1'b0, seg_next_base[11:0]} + {7'd0, seg_next_chunk_bytes};
  wire seg_next_chunk_in_page = seg_next_page_end <= 13'd4096;

  wire [SegBeatBits-1:0] seg_phase = segment_base[SegBeatBits-1:0];
  wire [5:0] seg_load_span_m1 = 6'(seg_phase) + seg_chunk_bytes - 6'd1;
  wire [3:0] seg_load_beats_m1 = 4'(seg_load_span_m1 >> SegBeatBits);
  // The existing transpose buffer holds up to two aligned 16B pairs.
  // Its cursors stay in 8B words/bytes so a declined pair can be retried
  // without discarding already transposed words or repeating earlier stores.
  wire seg_pair_ok = PairPort && !pair_retry_q && fields_q != 3 && segment_base[3:0] == 0;
  wire seg_load_pair = seg_pair_ok && !seg_beat_q[0]
      && ({seg_beat_q[1:0], 3'b000} + 6'd16 <= seg_chunk_bytes);
  wire [3:0] seg_load_step = seg_load_pair ? 4'd2 : 4'd1;
  wire seg_load_last_beat = (seg_beat_q + seg_load_step > seg_load_beats_m1);
  wire [XLEN-1:0] seg_load_addr = {segment_base[XLEN-1:SegBeatBits], {SegBeatBits{1'b0}}}
      + (XLEN'(seg_beat_q) << SegBeatBits);

  wire [5:0] seg_st_rem = seg_chunk_bytes - seg_off_q;
  wire [XLEN-1:0] seg_st_addr = segment_base + XLEN'(seg_off_q);
  logic [1:0] seg_st_size;
  always_comb begin
    seg_st_size = 2'd0;
    if (seg_st_addr[0] == 1'b0 && seg_st_rem >= 6'd2) seg_st_size = 2'd1;
    if (seg_st_addr[1:0] == 2'd0 && seg_st_rem >= 6'd4) seg_st_size = 2'd2;
    if (MaxBeatSize == 2'd3 && seg_st_addr[2:0] == 3'd0 && seg_st_rem >= 6'd8) seg_st_size = 2'd3;
  end
  wire seg_store_pair = seg_pair_ok && seg_off_q[3:0] == 0 && seg_st_rem >= 6'd16;
  wire [5:0] seg_st_bytes = seg_store_pair ? 6'd16 : 6'd1 << seg_st_size;
  wire [5:0] seg_st_next_off = seg_off_q + seg_st_bytes;
  wire seg_st_last = (seg_st_next_off == seg_chunk_bytes);

  logic [63:0] seg_vrf_wdata;
  logic [MemBits-1:0] seg_mem_wdata;
  if (SegTranspose) begin : g_seg_transpose
    localparam int SegWordBits = $clog2(32 / SegBeatBytes);
    wire [3:0] seg_load_words_m1 = 4'((seg_chunk_bytes - 6'd1) >> SegBeatBits);
    wire seg_load_prime_only = (|seg_phase) && (seg_beat_q == 4'd0);
    wire seg_load_write_tail = (|seg_phase) && seg_load_last_beat
        && (seg_load_beats_m1 == seg_load_words_m1);
    wire [SegWordBits-1:0] seg_load_wr_word = (|seg_phase)
        ? SegWordBits'(seg_beat_q - 4'd1) : seg_beat_q[SegWordBits-1:0];
    wire seg_load_capture = (state == SEG_LOAD_REQ || state == SEG_LOAD_RSP)
        && accepted_response && !mem_probe && !mem_fault && !mem_non_idempotent;
    wire seg_vrf_capture = (state == SEG_STORE_VRF) && vr_rsp_valid && vr_rsp_ready;
    rapt_vpu_seg_transpose #(
        .MemBits(MemBits),
        .BeatBytes(SegBeatBytes)
    ) u_seg_transpose (
        .clock(clock),
        .reset(reset),
        .nf_m2(fields_q[1:0] - 2'd2),
        .eew(data_size_q),
        .mem_load_en(seg_load_capture),
        .mem_pair(seg_load_pair),
        .mem_prime_only(seg_load_prime_only),
        .mem_write_tail(seg_load_write_tail),
        .mem_wr_word(seg_load_wr_word),
        .mem_phase(seg_phase),
        .mem_rdata(mem_rdata),
        .vrf_load_en(seg_vrf_capture),
        .vrf_field(field_q[1:0]),
        .vrf_rdata(vr_rdata[63:0]),
        .vrf_wdata(seg_vrf_wdata),
        .store_byte_off(seg_off_q[4:0]),
        .mem_wdata(seg_mem_wdata)
    );
  end else begin : g_no_seg_transpose
    assign seg_vrf_wdata = 64'd0;
    assign seg_mem_wdata = '0;
  end

  wire [XLEN-1:0] splice_word_addr = {segment_base[XLEN-1:3], 3'b000};
  wire [XLEN-1:0] splice_mem_addr = staged_word_valid_q
      ? (splice_word_addr + XLEN'(8)) : splice_word_addr;
  assign mem_addr = in_seg_load ? seg_load_addr
      : in_seg_store ? seg_st_addr
      : splice_load ? splice_mem_addr
      : (segment_base + (XLEN'(field_q) << data_size_q));
  assign mem_write = !load;
  // Only the adapter knows the translated PMA/PBMT. Probe without side effects
  // before combining accesses, so device registers retain their ISA access width.
  wire wide_page_checked = wide_checked_q && (wide_checked_page_q == mem_addr[12]);
  assign mem_probe = (state == SEG_LOAD_REQ || state == SEG_LOAD_RSP) ? !seg_probe_done_q
      : (state == SEG_STORE_VRF) ? 1'b1
      : (state == SEG_STORE_REQ || state == SEG_STORE_RSP) ? 1'b0
      : (probe_q || (coalesced_op && !wide_page_checked));
  wire pair_request = in_seg_load ? seg_load_pair : in_seg_store ? seg_store_pair : unit_pair;
  // Promise one more complete, contiguous data pair after a successful
  // load. Never look past a page, tail, segment chunk, probe or restart.
  assign mem_pair_more = load && !mem_probe && pair_request && !(&mem_addr[11:4])
      && (in_seg_load ? (seg_chunk_bytes == 32 && seg_beat_q == 0)
                      : (|rem_bytes_full[IndexBits+2:5]));
  wire [1:0] single_size = in_seg_load ? MaxBeatSize : in_seg_store ? seg_st_size : beat_size;
  assign mem_size = pair_request ? SizeBits'(4) : SizeBits'(single_size);
  // Forward a returned VRF word to the request port. If the bridge stalls,
  // data_q owns the identical descriptor from the next cycle onward.
  wire [2:0] next_vrf_byte_off = 3'(next_index[2:0] << data_size_q) + next_store_sub;
  wire [3:0] last_lane = {1'b0, vrf_byte_off} + (beat_bytes - 4'd1);
  wire [2:0] splice_last_lane = vrf_byte_off + 3'(splice_step_bytes - 4'd1);
  wire split_word = store_repack && last_lane[3];
  wire need_store_low = split_word && !staged_word_valid_q;
  wire store_forward = state == STORE_RSP && vr_rsp_valid && !need_store_low;
  logic [63:0] repacked_data;
  wire [MemBits-1:0] store_payload = unit_pair ? vr_rdata : MemBits'(repacked_data);
  assign mem_wdata = (state == SEG_STORE_REQ || state == SEG_STORE_RSP) ? seg_mem_wdata
      : (state == SEG_STORE_VRF) ? '0
      : (store_forward ? store_payload : data_q);
  assign mem_tag = tag_q;
  assign mem_index = index_q;
  assign mem_field = in_seg_mem ? 3'd0 : field_q;
  // The staging word owns a pending VRF spill while the next descriptor is in flight.
  wire seg_probe_req_valid = (state == SEG_STORE_VRF)
      && !seg_probe_done_q && !seg_probe_inflight_q && !seg_probe_fail_q;
  assign mem_valid = !reset && (state == REQUEST || store_forward
      || state == SEG_LOAD_REQ || state == SEG_STORE_REQ || seg_probe_req_valid);
  // Permit a zero-cycle response on the accepted request edge. A mismatched
  // response is drained but never advances element or segment progress.
  assign mem_rsp_ready = !reset;
  wire response_matches = mem_rsp_valid && mem_rsp_ready
      && (state == RESPONSE || state == SEG_LOAD_RSP || state == SEG_STORE_RSP
          || (state == SEG_STORE_VRF && seg_probe_inflight_q)
          || (mem_valid && mem_ready))
      && mem_rsp_tag == tag_q && mem_rsp_index == index_q
      && mem_rsp_field == mem_field && mem_rsp_probe == mem_probe;
  // Probes do not access the paired data port. A retry indication on
  // their response must never turn a pending store probe into a data beat.
  wire retry_pair = PairPort && response_matches && pair_request && !mem_probe && mem_retry;
  assign accepted_response = response_matches && !retry_pair;
  assign response_dropped = mem_rsp_valid && mem_rsp_ready && !response_matches;

  wire load_forward = !in_seg_state && (state == RESPONSE || state == REQUEST)
      && accepted_response && load
      && !mem_probe && !mem_fault && !spill_pending_q && !splice_prime_only;
  wire load_fast_advance = (load_forward || state == LOAD_REQ) && vr_ready && stream
      && !spill_pending_q && last_field && next_index != limit_q;
  wire [IndexBits-1:0] next_remaining = limit_q - next_index;
  wire [IndexBits+2:0] next_rem_bytes_full = {3'b0, next_remaining} << data_size_q;
  wire next_pair = pair_allow_q && next_segment_base[3:0] == 0
      && (|next_rem_bytes_full[IndexBits+2:4]);
  wire [3:0] next_splice_rem_cap = (|next_rem_bytes_full[IndexBits+2:3])
      ? 4'd8 : {1'b0, next_rem_bytes_full[2:0]};
  wire [3:0] next_splice_vrf_space = 4'd8 - {1'b0, next_vrf_byte_off};
  wire [3:0] next_splice_step_bytes = (next_splice_rem_cap < next_splice_vrf_space)
      ? next_splice_rem_cap : next_splice_vrf_space;
  wire [3:0] next_splice_avail = 4'd8 - {1'b0, next_segment_base[2:0]};
  wire next_splice_staged_valid = ({1'b0, splice_cur_off} + splice_step_bytes) != 4'd8;
  wire next_splice_drain = splice_load && next_splice_staged_valid
      && (next_splice_step_bytes <= next_splice_avail);
  wire [MaxBeatSize-1:0] max_beat_mask = {MaxBeatSize{1'b1}} >> data_size_q;
  wire prefetch_split = store_repack && MaxBeatSize == 3
      && (state == STORE_RSP ? next_vrf_byte_off != 3'd0 : staged_word_valid_q);
  wire [4:0] prefetch_last = beat_elements + 5'(max_beat_mask);
  wire next_vrf_aligned = (next_index[MaxBeatSize-1:0] & max_beat_mask) == '0;
  wire next_beat_unprobed_max = (!unalign_store_allow_q && data_size_q == MaxBeatSize)
      || (unalign_store_active && wide_checked_q
          && wide_checked_page_q == next_segment_base[12]
          && next_segment_base[2:0] == 3'd0 && prefetch_split
          && store_burst_rem >= ({1'b0, beat_bytes} + 5'd8))
      || (!unalign_store_allow_q && coalesce_allow_q && wide_checked_q
          && segment_base[12] == next_segment_base[12]
          && next_segment_base[MaxBeatSize-1:0] == '0
          && (prefetch_split || (!byte_repack && next_vrf_aligned))
          && remaining > IndexBits'(prefetch_last));
  // Read the next store operand as soon as the current payload is owned.
  // The element port can hold it through both request and response stalls.
  // Only a matching successful response advances the architectural cursor.
  wire store_prefetch_req = !in_seg_state
      && (state == RESPONSE || state == REQUEST || store_forward)
      && !mem_probe && stream && !load && last_field && next_index != limit_q
      && next_beat_unprobed_max && !prefetch_pending_q;
  wire store_prefetch_fire = store_prefetch_req && vr_ready;

  assign field_complete = !in_seg_state && ((state == LOAD_RSP && vr_rsp_valid)
      || load_fast_advance || (accepted_response && !load && !mem_probe && !mem_fault));
  assign skip_element = state == MASK_RSP && vr_rsp_valid && !vr_rdata[mask_bit_idx];

  // One shared eight-byte rotator. For a split store, lanes below the starting
  // offset come from the newly read word and the other lanes from the staged word.
  logic [63:0] rotate_input;
  wire [2:0] rotation = !store_repack ? 3'd0 : load ? -vrf_byte_off : vrf_byte_off;
  for (genvar b = 0; b < 8; b++) begin : g_repack_lane
    wire from_low_word = split_word && b >= int'(vrf_byte_off);
    wire [7:0] store_byte = from_low_word ? staged_word_q[b*8+:8] : vr_rdata[b*8+:8];
    assign rotate_input[b*8+:8] = state == STORE_RSP ? store_byte
        : (state == RESPONSE || state == REQUEST) ? mem_rdata[b*8+:8] : data_q[b*8+:8];
    wire after_start = b >= int'(vrf_byte_off);
    wire before_end = b <= int'(last_lane[2:0]);
    wire low_enable = after_start && (split_word || before_end);
    wire splice_enable = after_start && (b <= int'(splice_last_lane));
    wire seg_vrf_be_bit = ({1'b0, 3'(b)} < seg_vrf_bytes);
    assign vr_byte_enable[b] = (state == SEG_LOAD_VRF) ? seg_vrf_be_bit
        : spill_pending_q ? !after_start
        : splice_load ? splice_enable
        : !byte_repack || (state == LOAD_SPILL ? before_end : low_enable);
  end
  wire [63:0] rot1 = rotation[0] ? {rotate_input[7:0], rotate_input[63:8]} : rotate_input;
  wire [63:0] rot2 = rotation[1] ? {rot1[15:0], rot1[63:16]} : rot1;
  assign repacked_data = rotation[2] ? {rot2[31:0], rot2[63:32]} : rot2;

  // Two-beat splice shifter for unaligned unit-stride loads. Produces an
  // already-aligned 64-bit VRF word using the registered base phase base_q[2:0].
  wire [63:0] splice_hi = (state == RESPONSE || state == REQUEST)
      ? mem_rdata[63:0] : data_q[63:0];
  wire [63:0] splice_lo = staged_word_valid_q ? staged_word_q : splice_hi;
  wire splice_use_hi = splice_cur_off >= vrf_byte_off;
  wire [55:0] splice_src_hi = splice_use_hi ? splice_hi[55:0] : splice_lo[55:0];
  wire [63:0] splice_src_lo = splice_use_hi ? splice_lo : 64'd0;
  wire [119:0] splice_120 = {splice_src_hi, splice_src_lo};
  wire [111:0] splice_sh1 = base_q[0] ? splice_120[119:8] : splice_120[111:0];
  wire [95:0] splice_sh2 = base_q[1] ? splice_sh1[111:16] : splice_sh1[95:0];
  wire [63:0] splice_vrf_wdata = base_q[2] ? splice_sh2[95:32] : splice_sh2[63:0];

  wire seg_store_vr_valid = (state == SEG_STORE_VRF) && !seg_vrf_req_done_q && !seg_probe_fail_q;
  // Transpose walks store fields with its own cursor. Share the field
  // stride and register base adder with ordinary and prefetched accesses.
  wire [2:0] vr_field = state == SEG_STORE_VRF ? {1'b0, seg_vrf_req_f_q} : field_q;
  always_comb begin
    // The read arbiter must not wait for a forwarded load to decide whether
    // a store operand can issue. Decode reads independently of write data.
    vr_read_valid = !reset && !prefetch_pending_q && !spill_pending_q
        && (state == MASK_REQ || state == INDEX_REQ || state == STORE_REQ
            || seg_store_vr_valid || store_prefetch_req);
    vr_valid = vr_read_valid || (!reset && !prefetch_pending_q
        && (state == LOAD_REQ || state == LOAD_SPILL || state == SEG_LOAD_VRF
            || spill_pending_q || load_forward));
    vr_write = state == LOAD_REQ || state == LOAD_SPILL || state == SEG_LOAD_VRF
        || spill_pending_q || (load && (state == REQUEST || state == RESPONSE));
    vr_size = (state == SEG_LOAD_VRF || state == SEG_STORE_VRF) ? SizeBits'(3)
        : store_prefetch_req ? (next_pair ? SizeBits'(4) : SizeBits'(MaxBeatSize)) : mem_size;
    vr_addr = AddrBits'((int'(insn_q[11:7]) + (int'(vr_field) << group_q)) * VlenBytes
        + ((store_prefetch_req ? int'(next_index) : int'(index_q)) << data_size_q)
        + (store_prefetch_req ? int'(next_store_sub) : int'(store_sub_q)));
    // Qualify a bypass after rotation. Response identity never selects store data.
    vr_wdata = (state == SEG_LOAD_VRF) ? MemBits'(seg_vrf_wdata)
        : spill_pending_q ? MemBits'(staged_word_q)
        : unit_pair ? (load_forward ? mem_rdata : data_q)
        : (state != RESPONSE && state != REQUEST) || load_forward
            ? MemBits'(splice_load ? splice_vrf_wdata : repacked_data) : '0;
    if (state == SEG_LOAD_VRF || state == SEG_STORE_VRF) begin
      // Transpose always starts on a VRF doubleword boundary.
      vr_addr[2:0] = '0;
    end else if (store_repack || splice_load || spill_pending_q) begin
      vr_size = SizeBits'(3);
      vr_addr[2:0] = '0;
      if (state == LOAD_SPILL || store_prefetch_req || (!load && split_word && staged_word_valid_q))
        vr_addr = vr_addr + AddrBits'(8);
    end
    if (state == MASK_REQ) begin
      vr_size = '0;
      vr_addr = AddrBits'(index_q >> 3);
    end else if (state == INDEX_REQ) begin
      vr_size = SizeBits'(index_size_q);
      vr_addr = AddrBits'(int'(insn_q[24:20]) * VlenBytes + (int'(index_q) << index_size_q));
    end
    vr_rsp_ready = (prefetch_pending_q && state != REQUEST && state != RESPONSE)
        || state == MASK_RSP || state == INDEX_RSP || state == STORE_RSP
        || state == LOAD_RSP || state == LOAD_SPILL
        || state == SEG_LOAD_VRF || state == SEG_STORE_VRF
        || load_write_pending_q;
  end

  // vr_size is the container size for repacked loads. Only an enabled
  // last byte (or the true tail of this field) closes a register. A pending
  // spill belongs to the previous descriptor, never to the current tail.
  localparam int RegByteBits = $clog2(VlenBytes);
  wire [RegByteBits:0] vr_end = {1'b0, vr_addr[RegByteBits-1:0]}
      + ((RegByteBits + 1)'(1) << vr_size);
  wire load_row_end = vr_end == (RegByteBits + 1)'(VlenBytes) && vr_byte_enable[7];
  wire load_tail = state == SEG_LOAD_VRF ? seg_next_index == limit_q
      : !spill_pending_q && next_index == limit_q && (!split_word || state == LOAD_SPILL);
  assign vr_wr_last = vr_write && !indexed && (load_row_end || load_tail);

  // A prefetched store word or a transposed chunk may be reread on a
  // failed probe or wide-beat replay. Release only on matching data success.
  // Compare the logical element cursors, since one unaligned beat can span
  // two VRF registers. Field f lives at vd + (f << group_q) + row.
  function automatic logic [3:0] data_row(input logic [IndexBits-1:0] elem);
    return 4'((int'(elem) << data_size_q) >> RegByteBits);
  endfunction
  wire [IndexBits-1:0] store_next = in_seg_store ? seg_next_index : next_index;
  wire store_row_end = data_row(index_q) != data_row(store_next) || store_next == limit_q;
  wire store_accepted = !load && !indexed && insn_q[25] && accepted_response
      && !mem_probe && !mem_fault && (!in_seg_store || seg_st_last);
  wire [4:0] store_row_base = insn_q[11:7] + 5'(data_row(index_q));
  logic [7:0] store_fields;
  always_comb begin
    store_fields = 8'd0;
    if (in_seg_store) begin
      // The entire chunk becomes irrevocable together, including partial tails.
      for (int f = 0; f < 4; f++) begin
        if (4'(f) < fields_q) store_fields |= 8'd1 << (f << group_q);
      end
    end else begin
      store_fields = 8'd1 << (int'(field_q) << group_q);
    end
    store_row_done = store_accepted && store_row_end
        ? ({24'd0, store_fields} << store_row_base) : 32'd0;
  end

  logic fault_event, trim_fault;
  logic [XLEN-1:0] fault_cause, fault_address;
  always_comb begin
    fault_event = !MisalignedMemory && state == PREPARE
        && (mem_addr & ((XLEN'(1) << data_size_q) - XLEN'(1))) != '0;
    fault_cause = load ? XLEN'(4) : XLEN'(6);
    fault_address = mem_addr;
    if (accepted_response && mem_fault) begin
      fault_event = 1'b1;
      fault_cause = mem_cause;
      fault_address = mem_tval;
    end else if (accepted_response && probe_q && mem_non_idempotent) begin
      fault_event = 1'b1;
      fault_cause = load ? XLEN'(5) : XLEN'(7);
    end
    // Debug/interrupt events must never disappear as a VL trim.
    trim_fault = fof && index_q != '0
        && (fault_cause == XLEN'(4) || fault_cause == XLEN'(5)
            || fault_cause == XLEN'(13) || fault_cause == XLEN'(21));
  end

  wire [3:0] check_elem_bytes = 4'd1 << data_size;
  wire [2:0] check_elem_mask = 3'(check_elem_bytes - 4'd1);
  wire [3:0] chk_half_elems = 4'd8 >> data_size;
  wire [3:0] chk_vl_cap = (|effective_vl[IndexBits-1:4]) ? 4'd8 : effective_vl[3:0];
  wire [3:0] chk_chunk_elems = (chk_vl_cap < chk_half_elems) ? chk_vl_cap : chk_half_elems;
  wire [5:0] chk_nf_elems = (fields == 2) ? {1'b0, chk_chunk_elems, 1'b0}
      : (fields == 3) ? ({1'b0, chk_chunk_elems, 1'b0} + {2'b00, chk_chunk_elems})
      : {chk_chunk_elems, 2'b00};
  wire [5:0] chk_chunk_bytes = chk_nf_elems << data_size;
  wire [12:0] chk_page_end = {1'b0, base_q[11:0]} + {7'd0, chk_chunk_bytes};
  wire seg_fast_eligible = SegTranspose && (VLEN == 128) && !indexed && !strided && !whole
      && !mask_transfer && !fof && insn_q[25]
      && (fields >= 2) && (fields <= 4)
      && (data_size <= 2'd2 || (PairPort && fields != 3 && base_q[3:0] == 0))
      && (index_q == '0) && (index_q < effective_vl)
      && (MisalignedMemory || ((base_q[2:0] & check_elem_mask) == 3'd0))
      && (chk_page_end <= 13'd4096);

  wire seg_vr_req_fire = (state == SEG_STORE_VRF) && vr_valid && vr_ready;
  wire seg_vr_rsp_fire = (state == SEG_STORE_VRF) && vr_rsp_valid && vr_rsp_ready;
  wire seg_vrf_inflight_next = seg_vr_req_fire ? 1'b1
      : (seg_vr_rsp_fire ? 1'b0 : seg_vrf_inflight_q);
  wire seg_vrf_last_rsp = seg_vr_rsp_fire && last_field;
  wire seg_probe_req_fire = (state == SEG_STORE_VRF) && mem_valid && mem_ready;
  wire seg_probe_bad = (state == SEG_STORE_VRF) && accepted_response
      && (mem_fault || mem_non_idempotent);
  wire seg_probe_ok = (state == SEG_STORE_VRF) && accepted_response
      && !mem_fault && !mem_non_idempotent;
  wire seg_probe_fail_next = seg_probe_fail_q || seg_probe_bad;
  wire seg_probe_done_next = seg_probe_done_q || (seg_probe_ok && seg_st_last);
  wire seg_probe_inflight_next = (seg_probe_req_fire && !accepted_response) ? 1'b1
      : ((state == SEG_STORE_VRF && accepted_response) ? 1'b0 : seg_probe_inflight_q);

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= IDLE;
      insn_q <= 32'd0;
      tag_q <= '0;
      base_q <= '0;
      stride_q <= '0;
      type_q <= '0;
      vl_q <= '0;
      segment_base <= '0;
      index_q <= '0;
      limit_q <= '0;
      field_q <= 3'd0;
      fields_q <= 4'd1;
      group_q <= 2'd0;
      data_size_q <= 2'd0;
      index_size_q <= 2'd0;
      probe_q <= 1'b0;
      coalesce_allow_q <= 1'b0;
      wide_checked_q <= 1'b0;
      wide_checked_page_q <= 1'b0;
      splice_allow_q <= 1'b0;
      unalign_store_allow_q <= 1'b0;
      store_sub_q <= 3'd0;
      seg_vrf_req_f_q <= 2'd0;
      seg_vrf_req_done_q <= 1'b0;
      seg_vrf_done_q <= 1'b0;
      seg_vrf_inflight_q <= 1'b0;
      seg_probe_inflight_q <= 1'b0;
      seg_probe_done_q <= 1'b0;
      seg_probe_fail_q <= 1'b0;
      seg_beat_q <= 4'd0;
      seg_off_q <= 6'd0;
      data_q <= '0;
      pair_allow_q <= 1'b0;
      pair_retry_q <= 1'b0;
      staged_word_q <= 64'd0;
      staged_word_valid_q <= 1'b0;
      prefetch_pending_q <= 1'b0;
      spill_pending_q <= 1'b0;
      load_write_pending_q <= 1'b0;
      done_trap <= 1'b0;
      done_update <= 1'b0;
      done_fof <= 1'b0;
      done_cause <= '0;
      done_tval <= '0;
      done_vl <= '0;
      done_vstart <= '0;
    end else begin
      // A declined pair is replayed as single words. Keep the mark until the cursor
      // moves because unit_pair also sets the shape and data of the VRF write.
      if (in_seg_state && accepted_response) pair_retry_q <= 1'b0;
      case (state)
        IDLE:
        if (cmd_valid && cmd_ready) begin
          insn_q <= cmd_insn;
          tag_q <= cmd_tag;
          base_q <= cmd_base;
          stride_q <= cmd_stride;
          type_q <= cmd_vtype;
          // Keep a distinct illegal value when the incoming XLEN-wide VL is out of range.
          vl_q.length <= cmd_vl > XLEN'(VLEN) ? '1 : IndexBits'(cmd_vl);
          index_q <= IndexBits'(cmd_vstart);
          done_trap <= 1'b0;
          done_update <= 1'b0;
          done_fof <= 1'b0;
          done_cause <= '0;
          done_tval <= '0;
          done_vl <= '0;
          done_vstart <= '0;
          state <= CHECK;
        end
        CHECK: begin
          if (!legal) begin
            done_trap <= 1'b1;
            done_cause <= XLEN'(2);
            done_tval <= XLEN'(insn_q);
            state <= COMPLETE;
          end else begin
            done_update <= 1'b1;
            limit_q <= effective_vl;
            fields_q <= 4'(fields);
            group_q <= next_group_shift;
            data_size_q <= data_size;
            index_size_q <= width_size;
            field_q <= '0;
            probe_q <= fields > 1;
            pair_allow_q <= PairPort && !indexed && !strided && !mask_transfer && !fof
                && fields == 1 && insn_q[25] && base_q[3:0] == 0 && index_q == 0;
            pair_retry_q <= 1'b0;
            coalesce_allow_q <= !indexed && !strided && !mask_transfer && fields == 1
                && insn_q[25] && data_size < MaxBeatSize;
            splice_allow_q <= MisalignedMemory && MaxBeatSize == 2'd3
                && load && !indexed && !strided && !mask_transfer && fields == 1
                && insn_q[25] && (|base_q[2:0]);
            unalign_store_allow_q <= MisalignedMemory && MaxBeatSize == 2'd3
                && !load && !indexed && !strided && !mask_transfer && fields == 1
                && insn_q[25] && (base_q[2:0] & check_elem_mask) != 3'd0;
            wide_checked_q <= 1'b0;
            wide_checked_page_q <= 1'b0;
            store_sub_q <= 3'd0;
            staged_word_valid_q <= 1'b0;
            seg_vrf_req_f_q <= 2'd0;
            seg_vrf_req_done_q <= 1'b0;
            seg_vrf_done_q <= 1'b0;
            seg_vrf_inflight_q <= 1'b0;
            seg_probe_inflight_q <= 1'b0;
            seg_probe_done_q <= 1'b0;
            seg_probe_fail_q <= 1'b0;
            seg_beat_q <= 4'd0;
            seg_off_q <= 6'd0;
            if (!strided) stride_q <= XLEN'(fields) << data_size;
            if (indexed || strided) segment_base <= base_q;
            else segment_base <= base_q + (XLEN'(unit_elem_offset) << data_size);
            if (index_q >= effective_vl) state <= COMPLETE;
            else if (seg_fast_eligible) state <= load ? SEG_LOAD_REQ : SEG_STORE_VRF;
            else if (strided && index_q != 0) begin
              // Only strided restarts need a product. Reuse the base register
              // for the doubling stride after capturing the original address.
              vl_q.restart_bits <= index_q;
              base_q <= stride_q;
              state <= STRIDE_RESTART;
            end else state <= element_entry;
          end
        end
        STRIDE_RESTART: begin
          if (vl_q.restart_bits[0]) segment_base <= segment_base + address_increment;
          base_q <= base_q << 1;
          vl_q.restart_bits <= vl_q.restart_bits >> 1;
          if (vl_q.restart_bits == 1) state <= element_entry;
        end
        MASK_REQ: if (vr_valid && vr_ready) state <= MASK_RSP;
        MASK_RSP:
        if (vr_rsp_valid && vr_rdata[mask_bit_idx]) state <= indexed ? INDEX_REQ : PREPARE;
        INDEX_REQ: if (vr_valid && vr_ready) state <= INDEX_RSP;
        INDEX_RSP:
        if (vr_rsp_valid && vr_rsp_ready) begin
          segment_base <= base_q + XLEN'(vr_rdata);
          state <= PREPARE;
        end
        PREPARE: begin
          if (!fault_event) state <= !load && !probe_q ? STORE_REQ : REQUEST;
        end
        STORE_REQ: if (vr_valid && vr_ready) state <= STORE_RSP;
        STORE_RSP:
        if (vr_rsp_valid && vr_rsp_ready) begin
          if (store_repack) begin
            staged_word_q <= vr_rdata[63:0];
            staged_word_valid_q <= need_store_low
                || (next_vrf_byte_off != 3'd0
                    && (!unalign_store_active || store_burst_rem > {1'b0, beat_bytes}));
          end else begin
            staged_word_valid_q <= 1'b0;
          end
          if (need_store_low) state <= STORE_REQ;
          else begin
            data_q <= store_payload;
            state <= mem_ready ? RESPONSE : REQUEST;
          end
        end
        REQUEST: if (mem_valid && mem_ready) state <= RESPONSE;
        RESPONSE: ;
        LOAD_REQ:
        if (!spill_pending_q && vr_valid && vr_ready) state <= split_word ? LOAD_SPILL : LOAD_RSP;
        LOAD_SPILL: if (vr_valid && vr_ready) state <= LOAD_RSP;
        LOAD_RSP: ;
        SEG_LOAD_REQ:
        if (mem_valid && mem_ready) begin
          if (accepted_response) begin
            if (mem_fault || mem_non_idempotent) begin
              seg_probe_done_q <= 1'b0;
              seg_beat_q <= 4'd0;
              probe_q <= 1'b1;
              field_q <= 3'd0;
              state <= element_entry;
            end else if (mem_probe) begin
              if (seg_load_last_beat) begin
                seg_probe_done_q <= 1'b1;
                seg_beat_q <= 4'd0;
              end else begin
                seg_beat_q <= seg_beat_q + seg_load_step;
              end
            end else if (seg_load_last_beat) begin
              field_q <= 3'd0;
              state <= SEG_LOAD_VRF;
            end else begin
              seg_beat_q <= seg_beat_q + seg_load_step;
            end
          end else begin
            state <= SEG_LOAD_RSP;
          end
        end
        SEG_LOAD_RSP:
        if (accepted_response) begin
          if (mem_fault || mem_non_idempotent) begin
            seg_probe_done_q <= 1'b0;
            seg_beat_q <= 4'd0;
            probe_q <= 1'b1;
            field_q <= 3'd0;
            state <= element_entry;
          end else if (mem_probe) begin
            if (seg_load_last_beat) begin
              seg_probe_done_q <= 1'b1;
              seg_beat_q <= 4'd0;
            end else begin
              seg_beat_q <= seg_beat_q + seg_load_step;
            end
            state <= SEG_LOAD_REQ;
          end else if (seg_load_last_beat) begin
            field_q <= 3'd0;
            state <= SEG_LOAD_VRF;
          end else begin
            seg_beat_q <= seg_beat_q + seg_load_step;
            state <= SEG_LOAD_REQ;
          end
        end
        SEG_LOAD_VRF:
        if (vr_valid && vr_ready) begin
          if (!last_field) begin
            field_q <= field_q + 3'd1;
          end else begin
            index_q <= seg_next_index;
            segment_base <= seg_next_base;
            seg_probe_done_q <= 1'b0;
            field_q <= 3'd0;
            seg_beat_q <= 4'd0;
            if (seg_next_index == limit_q) state <= COMPLETE;
            else if (seg_next_chunk_in_page) state <= SEG_LOAD_REQ;
            else begin
              probe_q <= 1'b1;
              state <= element_entry;
            end
          end
        end
        SEG_STORE_VRF: begin
          seg_vrf_inflight_q <= seg_vrf_inflight_next;
          seg_probe_inflight_q <= seg_probe_inflight_next;
          if (seg_vr_req_fire) begin
            if ({2'b00, seg_vrf_req_f_q} + 4'd1 < fields_q) begin
              seg_vrf_req_f_q <= seg_vrf_req_f_q + 2'd1;
            end else seg_vrf_req_done_q <= 1'b1;
          end
          if (seg_vr_rsp_fire) begin
            if (!last_field) begin
              field_q <= field_q + 3'd1;
            end else seg_vrf_done_q <= 1'b1;
          end
          if (seg_probe_bad) begin
            seg_probe_fail_q <= 1'b1;
            seg_vrf_req_done_q <= 1'b1;
          end else if (seg_probe_ok) begin
            if (seg_st_last) seg_probe_done_q <= 1'b1;
            else seg_off_q <= seg_st_next_off;
          end
          if (seg_probe_fail_next && !seg_vrf_inflight_next && !seg_probe_inflight_next) begin
            probe_q <= 1'b1;
            field_q <= 3'd0;
            state <= element_entry;
          end else if ((seg_vrf_done_q || seg_vrf_last_rsp) && seg_probe_done_next) begin
            seg_off_q <= 6'd0;
            state <= SEG_STORE_REQ;
          end
        end
        SEG_STORE_REQ:
        if (mem_valid && mem_ready) begin
          if (accepted_response) begin
            if (mem_fault) begin
              probe_q <= 1'b1;
              field_q <= 3'd0;
              state <= element_entry;
            end else if (seg_st_last) begin
              index_q <= seg_next_index;
              segment_base <= seg_next_base;
              field_q <= 3'd0;
              seg_vrf_req_f_q <= 2'd0;
              seg_vrf_req_done_q <= 1'b0;
              seg_vrf_done_q <= 1'b0;
              seg_vrf_inflight_q <= 1'b0;
              seg_off_q <= 6'd0;
              seg_probe_inflight_q <= 1'b0;
              seg_probe_done_q <= 1'b0;
              seg_probe_fail_q <= 1'b0;
              if (seg_next_index == limit_q) state <= COMPLETE;
              else if (seg_next_chunk_in_page) state <= SEG_STORE_VRF;
              else begin
                probe_q <= 1'b1;
                state <= element_entry;
              end
            end else begin
              seg_off_q <= seg_st_next_off;
            end
          end else begin
            state <= SEG_STORE_RSP;
          end
        end
        SEG_STORE_RSP:
        if (accepted_response) begin
          if (mem_fault) begin
            probe_q <= 1'b1;
            field_q <= 3'd0;
            state <= element_entry;
          end else if (seg_st_last) begin
            index_q <= seg_next_index;
            segment_base <= seg_next_base;
            field_q <= 3'd0;
            seg_vrf_req_f_q <= 2'd0;
            seg_vrf_req_done_q <= 1'b0;
            seg_vrf_done_q <= 1'b0;
            seg_vrf_inflight_q <= 1'b0;
            seg_off_q <= 6'd0;
            seg_probe_inflight_q <= 1'b0;
            seg_probe_done_q <= 1'b0;
            seg_probe_fail_q <= 1'b0;
            if (seg_next_index == limit_q) state <= COMPLETE;
            else if (seg_next_chunk_in_page) state <= SEG_STORE_VRF;
            else begin
              probe_q <= 1'b1;
              state <= element_entry;
            end
          end else begin
            seg_off_q <= seg_st_next_off;
            state <= SEG_STORE_REQ;
          end
        end
        COMPLETE: if (done_valid && done_ready) state <= IDLE;
        default: state <= IDLE;
      endcase
      if (load_fast_advance && split_word) begin
        spill_pending_q <= 1'b1;
        staged_word_q <= repacked_data;
      end else if (spill_pending_q && vr_ready) spill_pending_q <= 1'b0;
      // The next memory beat can fault on the same edge as the preceding VRF spill.
      // Retain ownership of that write response through completion.
      if (vr_valid && vr_ready && vr_write) load_write_pending_q <= 1'b1;
      else if (vr_rsp_valid && vr_rsp_ready) load_write_pending_q <= 1'b0;
      // The element port holds a prefetched read until STORE_RSP. Drain it
      // without forwarding if its predecessor faults or must replay at EEW.
      if (store_prefetch_fire) prefetch_pending_q <= 1'b1;
      if (prefetch_pending_q && vr_rsp_valid && vr_rsp_ready) prefetch_pending_q <= 1'b0;
      if (!in_seg_state && accepted_response && !fault_event) begin
        if (coalesced_op && mem_probe) begin
          wide_checked_q <= 1'b1;
          wide_checked_page_q <= mem_addr[12];
          state <= REQUEST;
        end else if (probe_q) begin
          if (last_field) begin
            probe_q <= 1'b0;
            field_q <= 3'd0;
          end else field_q <= field_q + 3'd1;
          state <= PREPARE;
        end else if (splice_prime_only) begin
          staged_word_q <= mem_rdata[63:0];
          staged_word_valid_q <= 1'b1;
          state <= REQUEST;
        end else if (load) begin
          data_q <= mem_rdata;
          if (load_forward && vr_ready) state <= split_word ? LOAD_SPILL : LOAD_RSP;
          else state <= LOAD_REQ;
        end
      end
      // Streaming loads may overlap VRF writeback with the next request. Stores
      // advance only on their matching non-faulting data response.
      if (!in_seg_state && (skip_element || (field_complete && last_field))) begin
        pair_retry_q <= 1'b0;
        // Wide transfers advance at most sixteen bytes. A change in address bit
        // 12 crosses a translation/PBMT page, including address wraparound.
        // Raptor device regions are page aligned. Every data request still
        // undergoes its own permission, PMP and span checks.
        if (!splice_load) begin
          wide_checked_q <= wide_checked_q && segment_base[12] == next_segment_base[12];
        end else begin
          if (!splice_drain) staged_word_q <= splice_hi;
          staged_word_valid_q <= next_splice_staged_valid;
        end
        index_q <= next_index;
        store_sub_q <= next_store_sub;
        segment_base <= next_segment_base;
        field_q <= '0;
        probe_q <= fields_q > 1;
        if (next_index == limit_q) begin
          state <= final_load_ack && done_valid && done_ready ? IDLE : COMPLETE;
        end else if (stream) begin
          if (load) begin
            state <= next_splice_drain ? LOAD_REQ : REQUEST;
          end else if (prefetch_pending_q || store_prefetch_fire) begin
            prefetch_pending_q <= 1'b0;
            state <= STORE_RSP;
          end else begin
            state <= STORE_REQ;
          end
        end else begin
          state <= element_entry;
        end
      end else if (!in_seg_state && field_complete) begin
        field_q <= field_q + 3'd1;
        state <= PREPARE;
      end
      if (retry_pair) begin
        // No part of this pair committed. Keep the cursor, translation
        // probe progress and any older VRF write acknowledgment intact.
        pair_retry_q <= 1'b1;
        if (in_seg_state) state <= load ? SEG_LOAD_REQ : SEG_STORE_REQ;
        else state <= load ? REQUEST : STORE_REQ;
      end else if (!in_seg_state && accepted_response && coalesced_op
          && (mem_fault || (mem_probe && mem_non_idempotent))) begin
        // No data was committed. Replay this exact prefix at EEW, including a
        // fresh VRF read for stores, to determine vstart, tval or a FOF trim.
        coalesce_allow_q <= 1'b0;
        pair_allow_q <= 1'b0;
        splice_allow_q <= 1'b0;
        unalign_store_allow_q <= 1'b0;
        wide_checked_q <= 1'b0;
        staged_word_valid_q <= 1'b0;
        segment_base <= segment_base - XLEN'(store_sub_q);
        store_sub_q <= 3'd0;
        state <= element_entry;
      end else if (!in_seg_state && fault_event) begin
        done_update <= 1'b1;
        done_trap <= !trim_fault;
        done_fof <= trim_fault;
        done_cause <= trim_fault ? '0 : fault_cause;
        done_tval <= trim_fault ? '0 : fault_address;
        done_vstart <= trim_fault ? '0 : $clog2(VLEN)'(index_q);
        done_vl <= trim_fault ? XLEN'(index_q) : '0;
        state <= COMPLETE;
      end
    end
  end
  `RAPT_SVA_IMPLY(clock, reset, VPU_MEMORY_PAIR_ALIGNED, mem_valid && pair_request,
                  mem_addr[3:0] == 0 && !indexed && !strided && !fof && insn_q[25])
  `RAPT_SVA(clock, reset, VPU_MEMORY_READ_PORT, vr_read_valid == (vr_valid && !vr_write))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MEMORY_PAIR_RETRY, retry_pair, !mem_probe && !mem_fault)
  `RAPT_SVA_NEXT(
      clock, reset, VPU_MEMORY_REQUEST_HOLD, mem_valid && !mem_ready, mem_valid && $stable
      ({mem_write, mem_probe, mem_addr, mem_size, mem_wdata, mem_tag, mem_index, mem_field}))
`ifdef RAPT_SVA_ACTIVE
  wire [$bits(
{mem_write, mem_probe, mem_addr, mem_size, mem_wdata, mem_tag,
               mem_index, mem_field}
)-1:0] sva_memory_descriptor = {
    mem_write, mem_probe, mem_addr, mem_size, mem_wdata, mem_tag, mem_index, mem_field
  };
`endif
  // A single accepted memory descriptor is owned through its response.
  `RAPT_SVA_NEXT(clock, reset, VPU_MEMORY_DESCRIPTOR_OWNED,
                 ((mem_valid && mem_ready) || state == RESPONSE) && !response_matches,
                 $stable(sva_memory_descriptor))
  `RAPT_SVA_NEXT(clock, reset, VPU_MEMORY_DONE_HOLD, done_valid && !done_ready,
                 done_valid && $stable
                 ({done_trap, done_update, done_fof, done_cause, done_tval, done_vl, done_vstart}))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MEMORY_ONE_OUTSTANDING, state == RESPONSE, !mem_valid)
endmodule
