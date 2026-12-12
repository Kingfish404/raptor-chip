`include "rapt_sva.svh"

// Independent 128-bit VRF read and write ports feed the element FMA. Prefetch,
// issue and in-order retirement have independent cursors, so row writebacks
// overlap with next-row operand reads on the 1R1W VRF.
module rapt_vpu_fp_stream #(
    parameter int VLEN = 128,
    parameter int RowBits = $clog2(32 * VLEN / 128),
    parameter int IndexBits = $clog2(VLEN / 4) + 1
) (
    input logic clock,
    input logic reset,
    input logic start,
    input logic active,
    input logic double_precision,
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
    output logic [1:0] issue_word,
    output logic req_valid,
    input logic req_ready,
    input logic rsp_valid,
    output logic rsp_ready,
    input logic [63:0] result,
    output logic done
);
  // An LMUL=8 group has at most VLEN/4 FP32 elements. Cache one predicate row at a time.
  localparam int MaskBits   = VLEN / 4 < 128 ? VLEN / 4 : 128;
  localparam int OffsetBits = $clog2(8 * VLEN / 128);
  typedef enum logic [2:0] {
    NONE,
    MASK,
    VS2,
    VS1,
    VD
  } source_t;
  source_t fetch_q, returned_q, read_source, last_source;
  logic [OffsetBits-1:0] fetch_offset_q, wb_offset_q;
  logic [MaskBits-1:0] mask_q;
  logic [127:0] prefetch_vs2_q, prefetch_vs1_q, prefetch_vd_q;
  logic prepared_q, issuing_q, write_pending_q;
  logic [IndexBits-1:0] issue_q, retire_q;
  logic [3:0] written_q;

  function automatic logic [OffsetBits-1:0] row_offset(input logic [IndexBits-1:0] idx);
    return double_precision ? OffsetBits'(idx >> 1) : OffsetBits'(idx >> 2);
  endfunction

  function automatic logic [1:0] word_offset(input logic [1:0] lane);
    return double_precision ? {lane[0], 1'b0} : lane;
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
    assign last = masked && mask_page_q != vl_last[IndexBits-1:7] ? {mask_page_q, 7'h7f} : vl_last;
  end else begin : g_one_mask_row
    assign mask_addr = '0;
    assign last = vl_last;
  end
  wire issue_enabled = !masked || mask_q[$clog2(MaskBits)'(issue_q)];
  wire retire_enabled = !masked || mask_q[$clog2(MaskBits)'(retire_q)];
  wire issue_step = active && issuing_q && (!issue_enabled || req_ready);
  wire issue_end = issue_q == last || (double_precision ? issue_q[0] : (&issue_q[1:0]));
  assign issue_word = active ? word_offset(issue_q[1:0]) : 2'd0;
  assign req_valid = active && issuing_q && issue_enabled;

  assign last_source = uses_vd ? VD : vector_vs1 ? VS1 : VS2;
  wire returning_last = rd_rsp_valid && returned_q == last_source;
  assign load_operands = active && (prepared_q || returning_last)
      && (!issuing_q || (issue_step && issue_end));
  // Forward the last synchronous read directly into the issue bank on a row handoff.
  assign vs2_data = returning_last && returned_q == VS2 ? rd_rdata : prefetch_vs2_q;
  assign vs1_data = returning_last && returned_q == VS1 ? rd_rdata : prefetch_vs1_q;
  assign vd_data = returning_last && returned_q == VD ? rd_rdata : prefetch_vd_q;
  wire next_row = load_operands && fetch_offset_q != row_offset(last);
  wire [OffsetBits-1:0] read_offset = fetch_offset_q + OffsetBits'(next_row);
  assign read_source = next_row ? VS2 : fetch_q;
  logic [4:0] regno;
  always_comb begin
    case (read_source)
      VS2: regno = vs2;
      VS1: regno = vs1;
      default: regno = vd;
    endcase
  end
  wire [RowBits-1:0] read_base = RowBits'(regno) * RowBits'(VLEN / 128);
  assign wr_valid = active && write_pending_q && (|written_q);
  assign wr_addr = RowBits'(vd) * RowBits'(VLEN / 128) + RowBits'(wb_offset_q);
  assign rd_valid = active && read_source != NONE;
  assign rd_addr = read_source == MASK ? mask_addr : read_base + RowBits'(read_offset);
  wire read_fire = rd_valid && rd_ready;
  wire write_done = active && write_pending_q && (!wr_valid || wr_ready);
  assign done = write_done && retire_q == vl;
  // Drain the old predicate before replacing it. Masked destinations cannot overlap v0.
  assign next_mask = write_done && last != vl_last && retire_q == last + 1'b1;

  // Both cursors walk [vstart, vl) against the same predicate snapshot. Disabled lanes need
  // neither an FMA request nor a result tag. Byte enables preserve the original destination.
  wire can_retire = active && retire_q != issue_q && (!write_pending_q || write_done);
  assign rsp_ready = can_retire && retire_enabled;
  wire retire_step = can_retire && (!retire_enabled || rsp_valid);
  wire retire_end = retire_q == last || (double_precision ? retire_q[0] : (&retire_q[1:0]));
  wire [1:0] retire_word = word_offset(retire_q[1:0]);
  wire [3:0] lane_we;
  for (genvar w = 0; w < 4; w++) begin : g_word
    assign lane_we[w] = retire_enabled && (retire_word == 2'(w)
        || (w % 2 == 1 && double_precision && retire_word[1] == 1'(w / 2)));
    assign wr_be[w*4+:4] = {4{written_q[w]}};
    always_ff @(posedge clock) begin
      if (retire_step && lane_we[w])
        wr_wdata[w*32+:32] <= w % 2 == 1 && double_precision ? result[63:32] : result[31:0];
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
      fetch_q <= masked ? MASK : VS2;
      returned_q <= NONE;
      fetch_offset_q <= row_offset(vstart);
      issue_q <= vstart;
      retire_q <= vstart;
      prepared_q <= 1'b0;
      issuing_q <= 1'b0;
      write_pending_q <= 1'b0;
      written_q <= '0;
    end else if (active) begin
      returned_q <= read_fire ? read_source : NONE;
      if (next_row) begin
        fetch_offset_q <= read_offset;
        fetch_q <= VS2;
      end
      if (next_mask) begin
        fetch_offset_q <= row_offset(retire_q);
        fetch_q <= MASK;
      end
      if (read_fire) begin
        case (read_source)
          MASK: fetch_q <= VS2;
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
      if (load_operands) begin
        prepared_q <= 1'b0;
        issuing_q <= 1'b1;
      end
      if (write_done) begin
        written_q <= '0;
        write_pending_q <= 1'b0;
      end
      if (retire_step) begin
        written_q <= (write_pending_q ? 4'b0 : written_q) | lane_we;
        retire_q <= retire_q + 1'b1;
        if (retire_end) begin
          wb_offset_q <= row_offset(retire_q);
          write_pending_q <= 1'b1;
        end
      end
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_ROW_RESPONSE, active && returned_q != NONE, rd_rsp_valid)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_ROW_ORDER, active, retire_q <= issue_q && issue_q <= vl)
  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_ROW_DRAIN, done, !issuing_q && returned_q == NONE)
endmodule
