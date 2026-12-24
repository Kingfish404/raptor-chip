`include "rapt_sva.svh"

// Independent 128-bit VRF read and write ports feed both the pipelined element
// units (converts, estimates, compact FMA) and the 128-bit row-parallel
// FP units (FMA, min/max, sgnj, class, compares). Prefetch, issue/execute and
// writeback overlap on the 1R1W VRF.
module rapt_vpu_fp_stream #(
    parameter int VLEN = 128,
    parameter int RowBits = $clog2(32 * VLEN / 128),
    parameter int IndexBits = $clog2(VLEN / 4) + 1
) (
    input logic clock,
    input logic reset,
    input logic start,
    input logic active,
    input logic [1:0] src_size,
    input logic [1:0] dst_size,
    input logic row_mode,
    input logic piped_row,
    input logic commit_enable,
    input logic [3:0] rsp_lanes,
    input logic [127:0] rsp_row,
    input logic mask_result,
    input logic masked,
    input logic vector_vs1,
    input logic uses_vd,
    input logic [4:0] vs2,
    vs1,
    vd,
    input logic [IndexBits-1:0] vstart,
    vl,
    output logic rd_valid,
    input logic rd_ready,
    input logic rd_rsp_valid,
    output logic [RowBits-1:0] rd_addr,
    input logic [127:0] rd_rdata,
    output logic wr_valid,
    input logic wr_ready,
    output logic [RowBits-1:0] wr_addr,
    output logic [127:0] wr_wdata,
    output logic [15:0] wr_be,
    output logic load_operands,
    output logic [127:0] vs2_data,
    vs1_data,
    vd_data,
    output logic [2:0] issue_half,
    output logic req_valid,
    input logic req_ready,
    input logic rsp_valid,
    output logic rsp_ready,
    input logic [63:0] result,
    output logic row_exec_valid,
    output logic [3:0] row_lane_active,
    input logic [127:0] row_result,
    input logic [3:0] row_cmp_bits,
    output logic done
);
  // An LMUL=8 FP32 group or LMUL=4 FP16 widening/narrowing group has at most
  // VLEN/4 elements. Cache one 128-bit predicate page at a time.
  localparam int MaskBits   = VLEN / 4 < 128 ? VLEN / 4 : 128;
  localparam int OffsetBits = $clog2(8 * VLEN / 128);
  typedef enum logic [2:0] {
    NONE,
    MASK,
    OLD_MASK,
    VS2,
    VS1,
    VD
  } source_t;
  source_t fetch_q, returned_q, read_source, last_source;
  logic [OffsetBits-1:0] fetch_offset_q, exec_row_q, wb_offset_q;
  logic [MaskBits-1:0] mask_q;
  logic [127:0] prefetch_vs2_q, prefetch_vs1_q, prefetch_vd_q;
  logic prepared_q, issuing_q, write_pending_q, mask_dirty_q;
  logic [IndexBits-1:0] issue_q, retire_q;
  logic [7:0] written_q;

  function automatic logic [OffsetBits-1:0] elem_row_offset(input logic [IndexBits-1:0] idx,
                                                            input logic [1:0] size);
    case (size)
      2'd1: return OffsetBits'(idx >> 3);
      2'd2: return OffsetBits'(idx >> 2);
      default: return OffsetBits'(idx >> 1);
    endcase
  endfunction

  function automatic logic is_row_end(input logic [2:0] idx_lo, input logic [1:0] size);
    case (size)
      2'd1: return &idx_lo[2:0];
      2'd2: return &idx_lo[1:0];
      default: return idx_lo[0];
    endcase
  endfunction

  function automatic logic [2:0] half_offset(input logic [2:0] lane, input logic [1:0] size);
    case (size)
      2'd1: return lane;
      2'd2: return {lane[1:0], 1'b0};
      default: return {lane[0], 2'b00};
    endcase
  endfunction

  wire [IndexBits-1:0] vl_last = vl - 1'b1;
  logic [IndexBits-1:0] last;
  logic [RowBits-1:0] mask_addr;
  logic next_mask;
  if (VLEN > 512) begin : g_mask_rows
    logic [IndexBits-1:7] mask_page_q;
    always_ff @(posedge clock) begin
      if (start) mask_page_q <= vstart[IndexBits-1:7];
      else if (next_mask) mask_page_q <= mask_page_q + 1'b1;
    end
    assign mask_addr = RowBits'(mask_page_q);
    assign last = (masked || (row_mode && mask_result)) && mask_page_q != vl_last[IndexBits-1:7]
        ? {mask_page_q, 7'h7f} : vl_last;
  end else begin : g_one_mask_row
    assign mask_addr = '0;
    assign last = vl_last;
  end

  wire row_double = src_size == 2'd3;
  wire issue_enabled = !masked || mask_q[$clog2(MaskBits)'(issue_q)];
  wire retire_enabled = !masked || mask_q[$clog2(MaskBits)'(retire_q)];
  wire issue_step = active && !row_mode && issuing_q && (!issue_enabled || req_ready);
  wire issue_end = issue_q == last || is_row_end(issue_q[2:0], src_size);
  assign issue_half = active && !row_mode ? half_offset(issue_q[2:0], src_size) : 3'd0;
  assign req_valid = active && issuing_q && (piped_row || (!row_mode && issue_enabled));

  wire write_done = active && commit_enable && write_pending_q && (!wr_valid || wr_ready);
  wire row_can_exec = active && row_mode && issuing_q
      && (piped_row ? req_ready : (mask_result || !write_pending_q || write_done));
  assign row_exec_valid = row_can_exec;

  assign last_source = uses_vd ? VD : vector_vs1 ? VS1 : VS2;
  wire returning_last = rd_rsp_valid && returned_q == last_source;
  assign load_operands = active && (prepared_q || returning_last)
      && (!issuing_q || (row_mode ? row_can_exec : (issue_step && issue_end)));
  // Forward the last synchronous read directly into the issue bank on a row handoff.
  assign vs2_data = returning_last && returned_q == VS2 ? rd_rdata : prefetch_vs2_q;
  assign vs1_data = returning_last && returned_q == VS1 ? rd_rdata : prefetch_vs1_q;
  assign vd_data = returning_last && returned_q == VD ? rd_rdata : prefetch_vd_q;
  wire next_row = load_operands && fetch_offset_q != elem_row_offset(last, src_size);
  // Once the last operand is in flight, the next possible read is VS2 of
  // the following row. Prepare its address before arithmetic credits arrive.
  wire preview_vs2 = fetch_q == NONE;
  wire [OffsetBits-1:0] read_offset = fetch_offset_q + OffsetBits'(preview_vs2);
  assign read_source = preview_vs2 ? VS2 : fetch_q;
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_NEXT_ROW, next_row, preview_vs2)
  logic [4:0] regno;
  always_comb begin
    case (read_source)
      VS2: regno = vs2;
      VS1: regno = vs1;
      default: regno = vd;
    endcase
  end
  wire [RowBits-1:0] read_base = RowBits'(regno) * RowBits'(VLEN / 128);
  assign wr_valid = active && commit_enable && write_pending_q && (|written_q);
  assign wr_addr = RowBits'(vd) * RowBits'(VLEN / 128)
      + (row_mode && mask_result ? mask_addr : RowBits'(wb_offset_q));
  assign rd_valid = active && (!preview_vs2 || next_row);
  assign rd_addr = read_source == MASK ? mask_addr
      : read_source == OLD_MASK ? read_base + mask_addr
      : read_base + RowBits'(read_offset);
  wire read_fire = rd_valid && rd_ready;
  assign done = write_done && retire_q == vl;
  // Drain the old predicate before replacing it. Masked destinations cannot overlap v0.
  assign next_mask = write_done && last != vl_last && retire_q == last + 1'b1;

  // Row-parallel active lane mask, element indices and bit positions.
  logic [3:0][6:0] row_bit_pos;
  logic [IndexBits-1:0] row_next_idx, load_next_idx;
  wire row_is_last = exec_row_q == elem_row_offset(last, src_size);
  wire load_is_last = fetch_offset_q == elem_row_offset(last, src_size);
  always_comb begin
    for (int k = 0; k < 4; k++) begin
      logic [IndexBits-1:0] elem_idx;
      logic in_range;
      elem_idx = row_double ? IndexBits'({exec_row_q, 1'(k)})
          : IndexBits'({exec_row_q, 2'(k)});
      in_range = (elem_idx >= vstart) && (elem_idx <= last) && (!row_double || k < 2);
      row_lane_active[k] = in_range && (!masked || mask_q[$clog2(MaskBits)'(elem_idx)]);
      row_bit_pos[k] = 7'(elem_idx);
    end
    row_next_idx = row_is_last ? (last + IndexBits'(1))
        : row_double ? (IndexBits'({exec_row_q, 1'b0}) + IndexBits'(2))
        : (IndexBits'({exec_row_q, 2'b00}) + IndexBits'(4));
    load_next_idx = load_is_last ? (last + IndexBits'(1))
        : row_double ? (IndexBits'({fetch_offset_q, 1'b0}) + IndexBits'(2))
        : (IndexBits'({fetch_offset_q, 2'b00}) + IndexBits'(4));
  end
  wire [3:0] write_lanes = piped_row ? rsp_lanes : row_lane_active;
  wire [7:0] row_vec_we = row_double
      ? {{4{write_lanes[1]}}, {4{write_lanes[0]}}}
      : {{2{write_lanes[3]}}, {2{write_lanes[2]}},
         {2{write_lanes[1]}}, {2{write_lanes[0]}}};
  wire row_mask_any = mask_dirty_q || (|row_lane_active);

  // Element-streamed retirement (FMA, converts, estimates). Disabled lanes need
  // neither a request nor a tag. Byte enables preserve undisturbed destination lanes.
  wire can_retire = active && !row_mode && retire_q != issue_q && (!write_pending_q || write_done);
  // A row carries its own original lane enables through the arithmetic FIFO.
  // The current issue mask can already refer to a completely different row.
  wire can_take_row = active && piped_row && (!write_pending_q || write_done);
  wire take_row = can_take_row && rsp_valid;
  wire [OffsetBits-1:0] retire_row = elem_row_offset(retire_q, dst_size);
  wire [IndexBits-1:0] next_retire = retire_row == elem_row_offset(last, dst_size)
      ? last + 1'b1 : row_double ? IndexBits'({retire_row, 1'b0}) + IndexBits'(2)
          : IndexBits'({retire_row, 2'b00}) + IndexBits'(4);
  assign rsp_ready = can_take_row || (can_retire && retire_enabled);
  wire retire_step = can_retire && (!retire_enabled || rsp_valid);
  wire retire_end = retire_q == last || is_row_end(retire_q[2:0], dst_size);
  wire [2:0] retire_half = half_offset(retire_q[2:0], dst_size);
  logic [7:0] lane_we;
  logic [7:0][15:0] half_wdata;
  for (genvar h = 0; h < 8; h++) begin : g_half
    assign lane_we[h] = retire_enabled && (dst_size == 2'd1 ? (retire_half == 3'(h))
        : dst_size == 2'd2 ? (retire_half[2:1] == 2'(h / 2))
        : (retire_half[2] == 1'(h / 4)));
    assign half_wdata[h] = dst_size == 2'd1 ? result[15:0]
        : dst_size == 2'd2 ? ((h % 2 == 1) ? result[31:16] : result[15:0])
        : result[(h%4)*16+:16];
    assign wr_be[h*2+:2] = {2{written_q[h]}};
  end

  wire load_old_mask = active && rd_rsp_valid && row_mode && mask_result
      && (returned_q == OLD_MASK || (returned_q == MASK && vd == 5'd0));
  always_ff @(posedge clock) begin
    if (load_old_mask) begin
      wr_wdata <= rd_rdata;
    end else if (take_row) begin
      wr_wdata <= rsp_row;
    end else if (row_can_exec && !piped_row) begin
      if (!mask_result) begin
        wr_wdata <= row_result;
      end else begin
        for (int k = 0; k < 4; k++) begin
          if (row_lane_active[k]) wr_wdata[row_bit_pos[k]] <= row_cmp_bits[k];
        end
      end
    end else if (retire_step) begin
      for (int h = 0; h < 8; h++) begin
        if (lane_we[h]) wr_wdata[h*16+:16] <= half_wdata[h];
      end
    end
  end

  always_ff @(posedge clock) begin
    if (active && rd_rsp_valid) begin
      case (returned_q)
        MASK: mask_q <= rd_rdata[MaskBits-1:0];
        VS2: prefetch_vs2_q <= rd_rdata;
        VS1: prefetch_vs1_q <= rd_rdata;
        VD: prefetch_vd_q <= rd_rdata;
        default: ;
      endcase
    end
  end

  always_ff @(posedge clock) begin
    if (reset || start) begin
      fetch_q <= masked ? MASK : (row_mode && mask_result) ? OLD_MASK : VS2;
      returned_q <= NONE;
      fetch_offset_q <= elem_row_offset(vstart, src_size);
      exec_row_q <= elem_row_offset(vstart, src_size);
      wb_offset_q <= '0;
      issue_q <= vstart;
      retire_q <= vstart;
      prepared_q <= 1'b0;
      issuing_q <= 1'b0;
      write_pending_q <= 1'b0;
      mask_dirty_q <= 1'b0;
      written_q <= '0;
    end else if (active) begin
      returned_q <= read_fire ? read_source : NONE;
      if (next_row) begin
        fetch_offset_q <= read_offset;
        fetch_q <= VS2;
      end
      if (next_mask) begin
        fetch_offset_q <= elem_row_offset(retire_q, src_size);
        fetch_q <= masked ? MASK : (row_mode && mask_result) ? OLD_MASK : VS2;
        mask_dirty_q <= 1'b0;
      end
      if (read_fire) begin
        case (read_source)
          MASK: fetch_q <= (row_mode && mask_result && vd != 5'd0) ? OLD_MASK : VS2;
          OLD_MASK: fetch_q <= VS2;
          VS2: fetch_q <= vector_vs1 ? VS1 : uses_vd ? VD : NONE;
          VS1: fetch_q <= uses_vd ? VD : NONE;
          default: fetch_q <= NONE;
        endcase
      end
      if (returning_last) prepared_q <= 1'b1;
      if (issue_step) begin
        issue_q <= issue_q + 1'b1;
        if (issue_end) issuing_q <= 1'b0;
      end
      if (row_can_exec) begin
        issuing_q <= 1'b0;
      end
      if (load_operands) begin
        prepared_q <= 1'b0;
        issuing_q <= 1'b1;
        exec_row_q <= fetch_offset_q;
        if (row_mode) issue_q <= load_next_idx;
      end
      if (write_done) begin
        written_q <= '0;
        write_pending_q <= 1'b0;
      end
      if (take_row) begin
        retire_q <= next_retire;
        written_q <= row_vec_we;
        wb_offset_q <= retire_row;
        write_pending_q <= 1'b1;
      end else if (row_can_exec && !piped_row) begin
        retire_q <= row_next_idx;
        if (!mask_result) begin
          written_q <= row_vec_we;
          wb_offset_q <= exec_row_q;
          write_pending_q <= 1'b1;
        end else begin
          mask_dirty_q <= row_mask_any;
          if (row_is_last) begin
            written_q <= row_mask_any ? 8'hff : 8'h00;
            write_pending_q <= 1'b1;
          end
        end
      end else if (retire_step) begin
        written_q <= (write_pending_q ? 8'b0 : written_q) | lane_we;
        retire_q <= retire_q + 1'b1;
        if (retire_end) begin
          wb_offset_q <= elem_row_offset(retire_q, dst_size);
          write_pending_q <= 1'b1;
        end
      end
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_ROW_RESPONSE, active && returned_q != NONE, rd_rsp_valid)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_ROW_ORDER, active, retire_q <= issue_q && issue_q <= vl)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_ROW_DRAIN, done, !issuing_q && returned_q == NONE)
endmodule
