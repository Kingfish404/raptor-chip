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
    parameter bit MisalignedMemory = 0,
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
    input logic vr_ready,
    output logic vr_write,
    output logic [AddrBits-1:0] vr_addr,
    output logic [1:0] vr_size,
    output logic [63:0] vr_wdata,
    output logic [7:0] vr_byte_enable,
    input logic vr_rsp_valid,
    output logic vr_rsp_ready,
    input logic [63:0] vr_rdata,
    output logic mem_valid,
    input logic mem_ready,
    output logic mem_write,
    output logic mem_probe,
    output logic [XLEN-1:0] mem_addr,
    output logic [1:0] mem_size,
    output logic [63:0] mem_wdata,
    output logic [TagBits-1:0] mem_tag,
    output logic [IndexBits-1:0] mem_index,
    output logic [2:0] mem_field,
    input logic mem_rsp_valid,
    output logic mem_rsp_ready,
    input logic [TagBits-1:0] mem_rsp_tag,
    input logic [IndexBits-1:0] mem_rsp_index,
    input logic [2:0] mem_rsp_field,
    input logic mem_rsp_probe,
    input logic [63:0] mem_rdata,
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
    LOAD_SPILL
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
  logic probe_q, coalesce_allow_q, wide_checked_q, wide;
  logic [1:0] beat_size;
  logic [MaxBeatSize:1] beat_fits;
  logic [63:0] data_q, staged_word_q;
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
  wire [5:0] mask_bit_idx = {3'b0, index_q[2:0]};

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
  wire [MaxBeatSize-1:0] elem_align_mask = (MaxBeatSize'(1) << data_size_q) - MaxBeatSize'(1);
  wire byte_repack = coalesce_allow_q && (|base_q[MaxBeatSize-1:0])
      && (base_q[MaxBeatSize-1:0] & elem_align_mask) == '0;
  wire [IndexBits-1:0] remaining = limit_q - index_q;
  for (genvar size = 1; size <= MaxBeatSize; size++) begin : g_beat
    wire [size-1:0] mask = {size{1'b1}} >> data_size_q;
    assign beat_fits[size] = coalesce_allow_q && data_size_q < 2'(size)
        && segment_base[size-1:0] == 0 && (byte_repack || (index_q[size-1:0] & mask) == 0)
        && remaining > IndexBits'(mask);
  end
  always_comb begin
    beat_size = data_size_q;
    for (int size = 1; size <= MaxBeatSize; size++) begin
      if (beat_fits[size]) beat_size = 2'(size);
    end
  end
  assign wide = |beat_fits;
  wire [3:0] beat_elements = (4'b0001 << beat_size) >> data_size_q;
  assign next_index = index_q + IndexBits'(beat_elements);
  assign last_field = 4'(field_q) + 4'd1 == fields_q;
  assign address_increment = state == STRIDE_RESTART ? base_q
      : wide ? XLEN'(1) << beat_size : stride_q;
  wire [XLEN-1:0] next_segment_base = segment_base + address_increment;
  // Each successful unit-stride beat advances by a multiple of EEW.
  // The first alignment check therefore covers every later beat.
  wire stream = insn_q[25] && !indexed && !strided && fields_q == 1;
  assign mem_addr = segment_base + (XLEN'(field_q) << data_size_q);
  assign mem_write = !load;
  // Only the adapter knows the translated PMA/PBMT. Probe without side effects
  // before combining accesses, so device registers retain their ISA access width.
  assign mem_probe = probe_q || (wide && !wide_checked_q);
  assign mem_size = beat_size;
  // Forward a returned VRF word to the request port. If the bridge stalls,
  // data_q owns the identical descriptor from the next cycle onward.
  wire [2:0] vrf_byte_off = 3'(index_q[2:0] << data_size_q);
  wire [2:0] next_vrf_byte_off = 3'(next_index[2:0] << data_size_q);
  wire [3:0] beat_bytes = 4'b0001 << beat_size;
  wire [3:0] last_lane = {1'b0, vrf_byte_off} + (beat_bytes - 4'd1);
  wire split_word = byte_repack && last_lane[3];
  logic staged_word_valid_q;
  wire need_store_low = split_word && !staged_word_valid_q;
  wire store_forward = state == STORE_RSP && vr_rsp_valid && !need_store_low;
  logic [63:0] repacked_data;
  assign mem_wdata = store_forward ? repacked_data : data_q;
  assign mem_tag = tag_q;
  assign mem_index = index_q;
  assign mem_field = field_q;
  // The staging word owns a pending VRF spill while the next descriptor is in flight.
  assign mem_valid = !reset && (state == REQUEST || store_forward);
  // Permit a zero-cycle response on the accepted request edge. A mismatched
  // response is drained but never advances element or segment progress.
  assign mem_rsp_ready = !reset;
  assign accepted_response = mem_rsp_valid && mem_rsp_ready
      && (state == RESPONSE || (mem_valid && mem_ready))
      && mem_rsp_tag == tag_q && mem_rsp_index == index_q
      && mem_rsp_field == field_q && mem_rsp_probe == mem_probe;
  assign response_dropped = mem_rsp_valid && mem_rsp_ready && !accepted_response;

  wire load_forward = (state == RESPONSE || state == REQUEST) && accepted_response && load
      && !mem_probe && !mem_fault && !spill_pending_q;
  wire load_fast_advance = (load_forward || state == LOAD_REQ) && vr_ready && stream
      && !spill_pending_q && last_field && next_index != limit_q;
  wire [MaxBeatSize-1:0] max_beat_mask = {MaxBeatSize{1'b1}} >> data_size_q;
  wire prefetch_split = byte_repack && MaxBeatSize == 3
      && (state == STORE_RSP ? next_vrf_byte_off != 3'd0 : staged_word_valid_q);
  wire [4:0] prefetch_last = 5'(beat_elements) + 5'(max_beat_mask);
  wire next_vrf_aligned = (next_index[MaxBeatSize-1:0] & max_beat_mask) == '0;
  wire next_beat_unprobed_max = (data_size_q == MaxBeatSize)
      || (coalesce_allow_q && wide_checked_q
          && segment_base[12] == next_segment_base[12]
          && next_segment_base[MaxBeatSize-1:0] == '0
          && (prefetch_split || (!byte_repack && next_vrf_aligned))
          && remaining > IndexBits'(prefetch_last));
  wire store_zero_cycle_advance = (store_forward || state == REQUEST) && accepted_response
      && !load && !mem_probe && !mem_fault;
  wire store_prefetch_req = (state == RESPONSE || store_zero_cycle_advance) && !mem_probe
      && stream && !load && last_field && next_index != limit_q && next_beat_unprobed_max
      && !prefetch_pending_q;
  wire store_prefetch_fire = store_prefetch_req && vr_ready;

  assign field_complete = (state == LOAD_RSP && vr_rsp_valid) || load_fast_advance
      || (accepted_response && !load && !mem_probe && !mem_fault);
  assign skip_element = state == MASK_RSP && vr_rsp_valid && !vr_rdata[mask_bit_idx];

  // One shared eight-byte rotator. For a split store, lanes below the starting
  // offset come from the newly read word and the other lanes from the staged word.
  logic [63:0] rotate_input;
  wire [2:0] rotation = !byte_repack ? 3'd0 : load ? -vrf_byte_off : vrf_byte_off;
  for (genvar b = 0; b < 8; b++) begin : g_repack_lane
    wire from_low_word = split_word && b >= int'(vrf_byte_off);
    wire [7:0] store_byte = from_low_word ? staged_word_q[b*8+:8] : vr_rdata[b*8+:8];
    assign rotate_input[b*8+:8] = state == STORE_RSP ? store_byte
        : (state == RESPONSE || state == REQUEST) ? mem_rdata[b*8+:8] : data_q[b*8+:8];
    wire after_start = b >= int'(vrf_byte_off);
    wire before_end = b <= int'(last_lane[2:0]);
    wire low_enable = after_start && (split_word || before_end);
    assign vr_byte_enable[b] = spill_pending_q ? !after_start
        : !byte_repack || (state == LOAD_SPILL ? before_end : low_enable);
  end
  wire [63:0] rot1 = rotation[0] ? {rotate_input[7:0], rotate_input[63:8]} : rotate_input;
  wire [63:0] rot2 = rotation[1] ? {rot1[15:0], rot1[63:16]} : rot1;
  assign repacked_data = rotation[2] ? {rot2[31:0], rot2[63:32]} : rot2;

  always_comb begin
    vr_valid = !reset && !prefetch_pending_q && (state == MASK_REQ || state == INDEX_REQ
        || state == STORE_REQ || state == LOAD_REQ || state == LOAD_SPILL
        || spill_pending_q || load_forward || store_prefetch_req);
    vr_write = state == LOAD_REQ || state == LOAD_SPILL || spill_pending_q || load_forward;
    vr_size = store_prefetch_req ? MaxBeatSize : mem_size;
    vr_addr = AddrBits'((int'(insn_q[11:7]) + (int'(field_q) << group_q)) * VlenBytes
        + ((store_prefetch_req ? int'(next_index) : int'(index_q)) << data_size_q));
    // Qualify a bypass after rotation. Response identity never selects store data.
    vr_wdata = spill_pending_q ? staged_word_q
        : (state != RESPONSE && state != REQUEST) || load_forward ? repacked_data : '0;
    if (byte_repack || spill_pending_q) begin
      vr_size = 2'd3;
      vr_addr[2:0] = '0;
      if (state == LOAD_SPILL || store_prefetch_req || (!load && split_word && staged_word_valid_q))
        vr_addr = vr_addr + AddrBits'(8);
    end
    if (state == MASK_REQ) begin
      vr_size = 2'd0;
      vr_addr = AddrBits'(index_q >> 3);
    end else if (state == INDEX_REQ) begin
      vr_size = index_size_q;
      vr_addr = AddrBits'(int'(insn_q[24:20]) * VlenBytes + (int'(index_q) << index_size_q));
    end
    vr_rsp_ready = (prefetch_pending_q && state != RESPONSE) || state == MASK_RSP
        || state == INDEX_RSP || state == STORE_RSP || state == LOAD_RSP || state == LOAD_SPILL
        || load_write_pending_q;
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
      data_q <= 64'd0;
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
            coalesce_allow_q <= !indexed && !strided && !mask_transfer && fields == 1
                && insn_q[25] && data_size < MaxBeatSize;
            wide_checked_q <= 1'b0;
            staged_word_valid_q <= 1'b0;
            if (!strided) stride_q <= XLEN'(fields) << data_size;
            if (indexed || strided) segment_base <= base_q;
            else segment_base <= base_q + (XLEN'(unit_elem_offset) << data_size);
            if (index_q >= effective_vl) state <= COMPLETE;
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
          if (byte_repack) begin
            staged_word_q <= vr_rdata;
            staged_word_valid_q <= need_store_low || next_vrf_byte_off != 3'd0;
          end
          if (need_store_low) state <= STORE_REQ;
          else begin
            data_q <= repacked_data;
            state <= mem_ready ? RESPONSE : REQUEST;
          end
        end
        REQUEST: if (mem_valid && mem_ready) state <= RESPONSE;
        RESPONSE: ;
        LOAD_REQ:
        if (!spill_pending_q && vr_valid && vr_ready) state <= split_word ? LOAD_SPILL : LOAD_RSP;
        LOAD_SPILL: if (vr_valid && vr_ready) state <= LOAD_RSP;
        LOAD_RSP: ;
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
      if (accepted_response && !fault_event) begin
        if (wide && mem_probe) begin
          wide_checked_q <= 1'b1;
          state <= REQUEST;
        end else if (probe_q) begin
          if (last_field) begin
            probe_q <= 1'b0;
            field_q <= 3'd0;
          end else field_q <= field_q + 3'd1;
          state <= PREPARE;
        end else if (load) begin
          data_q <= mem_rdata;
          if (load_forward && vr_ready) state <= split_word ? LOAD_SPILL : LOAD_RSP;
          else state <= LOAD_REQ;
        end
      end
      // Streaming loads may overlap VRF writeback with the next request. Stores
      // advance only on their matching non-faulting data response.
      if (skip_element || (field_complete && last_field)) begin
        // Wide transfers advance at most eight bytes. A change in address bit
        // 12 crosses a translation/PBMT page, including address wraparound.
        // Raptor device regions are page aligned. Every data request still
        // undergoes its own permission, PMP and span checks.
        wide_checked_q <= wide_checked_q && segment_base[12] == next_segment_base[12];
        index_q <= next_index;
        segment_base <= next_segment_base;
        field_q <= '0;
        probe_q <= fields_q > 1;
        if (next_index == limit_q) begin
          state <= final_load_ack && done_valid && done_ready ? IDLE : COMPLETE;
        end else if (stream) begin
          if (load) begin
            state <= REQUEST;
          end else if (prefetch_pending_q || store_prefetch_fire) begin
            prefetch_pending_q <= 1'b0;
            state <= STORE_RSP;
          end else begin
            state <= STORE_REQ;
          end
        end else begin
          state <= element_entry;
        end
      end else if (field_complete) begin
        field_q <= field_q + 3'd1;
        state <= PREPARE;
      end
      if (accepted_response && wide && (mem_fault || (mem_probe && mem_non_idempotent))) begin
        // No data was committed. Replay this exact prefix at EEW, including a
        // fresh VRF read for stores, to determine vstart, tval or a FOF trim.
        coalesce_allow_q <= 1'b0;
        wide_checked_q <= 1'b0;
        state <= element_entry;
      end else if (fault_event) begin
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
                 ((mem_valid && mem_ready) || state == RESPONSE) && !accepted_response,
                 $stable(sva_memory_descriptor))
  `RAPT_SVA_NEXT(clock, reset, VPU_MEMORY_DONE_HOLD, done_valid && !done_ready,
                 done_valid && $stable
                 ({done_trap, done_update, done_fof, done_cause, done_tval, done_vl, done_vstart}))
  `RAPT_SVA_IMPLY(clock, reset, VPU_MEMORY_ONE_OUTSTANDING, state == RESPONSE, !mem_valid)
endmodule
