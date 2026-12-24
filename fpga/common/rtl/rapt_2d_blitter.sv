// Non-allocating, single-outstanding AXI4 pixel DMA. All working addresses are
// in 32-bit words. Only the MMIO and AXI boundaries use byte addresses.
module rapt_2d_blitter #(
    parameter int XLEN = `RAPT_XLEN
) (
    input logic clk,
    input logic reset,
    input logic req_valid_i,
    input logic req_write_i,
    input logic [11:0] req_addr_i,
    input logic [1:0] req_size_i,
    input logic [63:0] req_wdata_i,
    input logic [7:0] req_wstrb_i,
    output logic resp_valid_o,
    output logic [63:0] resp_rdata_o,
    output logic resp_err_o,
    output logic irq_o,
    axi4_if.master dma
);
  localparam bit Wide = XLEN == 64;
  localparam int Bytes = XLEN / 8;
  localparam logic [2:0] BeatSize = Wide ? 3'd3 : 3'd2;
  localparam logic [31:0] Caps = {8'(XLEN), 8'h03, 8'd64, 8'h1e};
  localparam logic [3:0] Nop = 0, Fill = 1, Copy = 2, Blend = 3, Diff = 4;
  localparam logic [7:0] BadRing = 1, BadOp = 2, BadSize = 3, BadFormat = 4;
  localparam logic [7:0] BadAddress = 5, ReadError = 6, WriteError = 7;
  typedef logic [XLEN-1:2] addr_t;
  typedef enum logic [4:0] {
    Idle,
    Fetch,
    Decode,
    Row,
    Plan,
    Source,
    Destination,
    Pixel,
    Store,
    Advance,
    NextRow,
    StepDst,
    StepSrc,
    ReadHash,
    Compare,
    WriteHash,
    Bitmap,
    WriteBits,
    NextTile,
    ReadAddr,
    ReadData,
    WriteData,
    WriteResp,
    Complete,
    Fault
  } state_t;
  state_t state_q, transfer_q;

  // MMIO and descriptor registers. Head and tail are wrapping sequence
  // numbers. Their difference can represent a completely full ring.
  logic [22:0] dirty_q;
  logic enable_q, irq_en_q, soft_q;
  logic [2:0] irq_status_q;
  logic [7:0] error_q;
  logic [63:0] base_q, cycles_q, bytes_q;
  logic [31:0] head_q, tail_q, completed_q, last_dirty_q;
  logic [8:0] size_q;
  logic [3:0] op_q, src_fmt_q, dst_fmt_q;
  logic notify_q, large_tile_q, update_q, premul_q;
  logic [7:0] alpha_q;
  logic [15:0] width_q, height_q;
  addr_t dst_q, src_q, aux_q, band_q;
  logic [31:0] dst_stride_q, src_stride_q, color_q, cookie_q;
  logic bad_dst_q, bad_src_q, bad_aux_q;

  wire active = state_q != Idle && state_q != Fault;
  wire pending = enable_q && head_q != tail_q && error_q == 0;
  wire busy = active || pending;
  wire [31:0] wdata = req_addr_i[2] ? req_wdata_i[63:32] : req_wdata_i[31:0];
  wire reg_write = req_valid_i && req_write_i && req_size_i == 2'd2 && req_addr_i[1:0] == 0
      && (req_addr_i[2] ? &req_wstrb_i[7:4] : &req_wstrb_i[3:0]);
  wire ctrl_write = reg_write && req_addr_i == 12'h00c;
  wire tail_write = reg_write && req_addr_i == 12'h028;
  wire [31:0] next_tail = tail_write ? wdata : tail_q;
  wire [31:0] next_head = head_q + 1'b1;
  wire [2:0] clear_irq = reg_write && req_addr_i == 12'h014 ? wdata[2:0] : 3'd0;
  wire [2:0] set_irq = {state_q == Fault, state_q == Complete && next_head == next_tail,
                        state_q == Complete && notify_q};
  assign irq_o = irq_en_q && |irq_status_q;
  assign resp_err_o = 1'b0;

  // A reset write gets its response only after the last R or B handshake.
  // Even a stalled VALID constitutes a transaction we must finish.
  wire resetting = soft_q || (ctrl_write && wdata[2]);
  wire draining = state_q == ReadAddr || state_q == ReadData || state_q == WriteData
      || state_q == WriteResp;
  wire soft_done = resetting && !draining;
  logic [31:0] rdata;
  always_comb begin
    case (req_addr_i)
      12'h000: rdata = 32'h5242_4c54;
      12'h004: rdata = 32'h0001_0000;
      12'h008: rdata = Caps;
      12'h00c: rdata = {29'd0, soft_q, irq_en_q, enable_q};
      12'h010: rdata = {12'd0, op_q, error_q, 6'd0, |error_q, busy};
      12'h014: rdata = 32'(irq_status_q);
      12'h018: rdata = base_q[31:0];
      12'h01c: rdata = base_q[63:32];
      12'h020: rdata = 32'(size_q);
      12'h024: rdata = head_q;
      12'h028: rdata = tail_q;
      12'h02c: rdata = completed_q;
      12'h030: rdata = last_dirty_q;
      12'h038: rdata = cycles_q[31:0];
      12'h03c: rdata = cycles_q[63:32];
      12'h040: rdata = bytes_q[31:0];
      12'h044: rdata = bytes_q[63:32];
      default: rdata = 0;
    endcase
  end

  always_ff @(posedge clk) begin
    resp_valid_o <= !reset && ((req_valid_i && !resetting) || soft_done);
    resp_rdata_o <= req_addr_i[2] ? {rdata, 32'd0} : {32'd0, rdata};
    soft_q <= !reset && resetting && draining;
    if (reset || soft_done) begin
      enable_q <= 0;
      irq_en_q <= 0;
      irq_status_q <= 0;
      base_q <= 0;
      size_q <= 0;
      head_q <= 0;
      tail_q <= 0;
      completed_q <= 0;
      last_dirty_q <= 0;
    end else begin
      irq_status_q <= (irq_status_q & ~clear_irq) | set_irq;
      if (ctrl_write) {irq_en_q, enable_q} <= wdata[1:0];
      if (reg_write && !busy) begin
        case (req_addr_i)
          12'h018: base_q[31:0] <= wdata;
          12'h01c: base_q[63:32] <= wdata;
          12'h020: size_q <= |wdata[31:9] ? 9'd0 : wdata[8:0];
          default: ;
        endcase
      end
      tail_q <= next_tail;
      if (state_q == Complete) begin
        head_q <= next_head;
        completed_q <= cookie_q;
        if (op_q == Diff) last_dirty_q <= 32'(dirty_q);
      end
    end
  end

  // Rectangles are split at both source and destination cache-line boundaries.
  // Reverse traversal uses an exclusive right edge and still issues INCR bursts.
  logic [15:0] row_q, col_q, left_q, tile_x_q;
  logic [4:0] count_q;
  logic [3:0] src_idx_q, dst_idx_q, pixel_q;
  logic reverse_q, skipped_q, second_q;
  logic [21:0] tile_idx_q;
  logic [31:0] crc_q, bits_q;
  wire diff = op_q == Diff;
  wire pixels_in = op_q == Copy || op_q == Blend;
  wire yuv = src_fmt_q == 4;
  // An opaque YUYV source needs no destination read. A same-layout
  // scroll can land directly in the output line, skipping the pixel stage.
  wire blend = op_q == Blend && !(yuv && alpha_q == 8'hff);
  wire direct_copy = op_q == Copy && src_fmt_q == dst_fmt_q && src_q[5:2] == dst_q[5:2];
  wire last_row = row_q == height_q - 1'b1;
  wire [15:0] side = large_tile_q ? 16'd64 : 16'd32;
  wire [15:0] tile_mask = side - 1'b1;
  wire end_band = (row_q & tile_mask) == tile_mask || last_row;
  wire last_col = width_q - tile_x_q <= side;
  wire final_tile = last_col && last_row;
  wire [15:0] tile_width = last_col ? width_q - tile_x_q : side;
  wire [3:0] dst_pos = dst_q[5:2] + col_q[3:0];
  // A pair expands from one word to two. At pair k the displacement
  // is dst - src + k words. Split where this first becomes nonnegative.
  // Both pixels of a pair use the same direction, even across line splits.
  // Compute the high and low halves in parallel. A near source can
  // cross a 4 GiB boundary only when the low subtraction borrowed.
  wire [32:0] gap_hi = 33'(64'(src_q) >> 30) - 33'(64'(dst_q) >> 30);
  wire [30:0] gap_lo = {1'b0, src_q[31:2]} - {1'b0, dst_q[31:2]};
  wire dst_after = gap_hi[32] || (gap_hi == 0 && gap_lo[30]);
  wire near_src = gap_hi == 33'(gap_lo[30]) && !(|gap_lo[29:15]);
  wire [15:0] split = {gap_lo[14:0], 1'b0};
  logic [15:0] forward_width;
  always_comb begin
    forward_width = width_q;
    if (pixels_in) begin
      if (dst_after) forward_width = 0;
      else if (yuv && near_src && split < width_q) forward_width = split;
    end
  end
  wire [15:0] run_width = reverse_q ? width_q - forward_width : forward_width;
  wire [3:0] pair_pos = col_q[4:1] + 4'(reverse_q && col_q[0]);
  wire [3:0] src_pos = src_q[5:2] + (yuv ? pair_pos : col_q[3:0]);
  function automatic logic [4:0] room(input logic [3:0] pos, input logic backwards);
    if (backwards && pos != 0) return {1'b0, pos};
    return 5'd16 - {1'b0, pos};
  endfunction
  wire [4:0] dst_room = room(dst_pos, reverse_q);
  wire [5:0] src_room = yuv ? {room(src_pos, reverse_q), 1'b0} - 6'(col_q[0])
                            : 6'(room(src_pos, reverse_q));
  wire [4:0] limit = pixels_in && src_room < 6'(dst_room) ? src_room[4:0] : dst_room;
  wire [4:0] count = left_q < 16'(limit) ? left_q[4:0] : limit;

  // Share the wide address adder across descriptor lookup, both pitches,
  // pixel bursts and tile metadata. No width*height multiplier is required.
  wire [7:0] slot = head_q[7:0] & (size_q[7:0] - 1'b1);
  wire [29:0] stride = state_q == StepSrc ? src_stride_q[31:2] : dst_stride_q[31:2];
  wire stepping = state_q == StepDst || state_q == StepSrc;
  addr_t origin;
  logic [29:0] offset;
  always_comb begin
    origin = dst_q;
    offset = 30'(col_q);
    case (state_q)
      Fetch: begin
        origin = base_q[XLEN-1:2];
        offset = {18'd0, slot, 4'd0};
      end
      StepDst, StepSrc: begin
        origin = state_q == StepSrc ? src_q : dst_q;
        offset = stride;
      end
      Source: begin
        origin = src_q;
        offset = yuv ? 30'(col_q[15:1]) : 30'(col_q);
      end
      ReadHash, WriteHash: begin
        origin = src_q;
        offset = 30'(tile_idx_q);
      end
      WriteBits: begin
        origin = aux_q;
        offset = 30'(tile_idx_q[21:5]);
      end
      default: ;
    endcase
  end
  wire subtract = stepping && reverse_q;
  wire [XLEN-1:2] delta = subtract ? ~addr_t'(offset) : addr_t'(offset);
  wire [XLEN:2] address = {1'b0, origin} + {1'b0, delta} + (XLEN-1)'(subtract);
  wire overflow = address[XLEN] != subtract;
  wire [4:0] source_words = yuv ? (count_q + 5'(col_q[0]) + 5'd1) >> 1 : count_q;
  wire [4:0] words = state_q == Fetch ? 5'd16 : state_q == Source ? source_words
      : (state_q == Destination || state_q == Store) ? count_q : 5'd1;
  wire [3:0] first_word = address[5:2];
  wire [3:0] last_word = first_word + 4'(words - 1'b1);
  wire issue_read = state_q == Fetch || state_q == Source || state_q == Destination
      || state_q == ReadHash;
  wire issue_write = state_q == Store || state_q == WriteHash || state_q == WriteBits;

  // The write address and data channels can be accepted in either order.
  addr_t addr_q;
  logic [3:0] first_q, last_q, index_q;
  logic aw_pending_q, w_pending_q, read_failed_q;
  wire [3:0] span = last_q - (first_q & (Wide ? 4'he : 4'hf));
  wire [7:0] len = Wide ? 8'(span[3:1]) : 8'(span);
  wire last = Wide ? index_q[3:1] == last_q[3:1] : index_q == last_q;
  wire [3:0] next_index = index_q + (Wide ? 4'd2 : 4'd1);
  wire [63:0] rd = 64'(dma.rdata);
  logic [31:0] rd_lo_q;
  wire [63:0] desc = Wide ? rd : {rd[31:0], rd_lo_q};
  wire [31:0] old_hash = Wide && first_q[0] ? rd[63:32] : rd[31:0];
  wire read_bad = dma.rresp != 0 || dma.rlast != last || dma.rid != 4'd1;
  wire read_fire = dma.rvalid && dma.rready;
  wire write_fire = dma.wvalid && dma.wready;

  assign dma.arvalid = !reset && state_q == ReadAddr;
  assign dma.araddr = {addr_q, 2'b00};
  assign dma.arid = 4'd1;
  assign dma.arlen = len;
  assign dma.arsize = BeatSize;
  assign dma.arburst = 2'b01;
  assign dma.arcache = 4'b0010;
  assign dma.rready = !reset && state_q == ReadData;
  assign dma.awvalid = !reset && state_q == WriteData && aw_pending_q;
  assign dma.awaddr = {addr_q, 2'b00};
  assign dma.awid = 4'd1;
  assign dma.awlen = len;
  assign dma.awsize = BeatSize;
  assign dma.awburst = 2'b01;
  assign dma.awcache = 4'b0010;
  assign dma.wvalid = !reset && state_q == WriteData && w_pending_q;
  assign dma.wlast = last;
  assign dma.bready = !reset && state_q == WriteResp;

  // Two banks per line. A complete source burst precedes every write, even
  // when the horizontal displacement is just one pixel.
  logic [31:0] src_even[8], src_odd[8], dst_even[8], dst_odd[8];
  wire [31:0] src_pixel = src_idx_q[0] ? src_odd[src_idx_q[3:1]] : src_even[src_idx_q[3:1]];
  wire [31:0] dst_pixel = dst_idx_q[0] ? dst_odd[dst_idx_q[3:1]] : dst_even[dst_idx_q[3:1]];
  wire [31:0] pixel, crc_next;
  wire pixel_done;
  rapt_2d_blitter_pixel u_pixel (
      .clk(clk),
      .reset(reset || soft_done),
      .valid_i(state_q == Pixel && !diff),
      .blend_i(blend),
      .premul_i(premul_q),
      .alpha_i(alpha_q),
      .src_fmt_i(src_fmt_q[2:0]),
      .dst_fmt_i(dst_fmt_q[1:0]),
      .second_i(second_q),
      .src_i(src_pixel),
      .dst_i(dst_pixel),
      .done_o(pixel_done),
      .pixel_o(pixel)
  );
  rapt_2d_blitter_crc u_crc (
      .crc_i(crc_q),
      .pixel_i(dst_pixel),
      .crc_o(crc_next)
  );

  wire [31:0] rd_odd = Wide ? rd[63:32] : rd[31:0];
  always_ff @(posedge clk) begin
    if (read_fire && transfer_q == Source && !direct_copy) begin
      if (!index_q[0]) src_even[index_q[3:1]] <= rd[31:0];
      if (Wide || index_q[0]) src_odd[index_q[3:1]] <= rd_odd;
    end
    if (read_fire && (transfer_q == Destination || (transfer_q == Source && direct_copy))) begin
      if (!index_q[0]) dst_even[index_q[3:1]] <= rd[31:0];
      if (Wide || index_q[0]) dst_odd[index_q[3:1]] <= rd_odd;
    end else if (pixel_done) begin
      if (!dst_idx_q[0]) dst_even[dst_idx_q[3:1]] <= pixel;
      if (dst_idx_q[0]) dst_odd[dst_idx_q[3:1]] <= pixel;
    end
  end

  wire [31:0] word_data = transfer_q == WriteHash ? ~crc_q :
      transfer_q == WriteBits ? bits_q : color_q;
  wire [31:0] even_data = dst_even[index_q[3:1]];
  wire [31:0] odd_data = dst_odd[index_q[3:1]];
  wire [XLEN-1:0] line_data = XLEN'({odd_data, index_q[0] ? odd_data : even_data});
  wire low_en = !Wide || index_q >= first_q;
  wire high_en = Wide && index_q < last_q;
  assign dma.wdata = transfer_q == Store && op_q != Fill ? line_data : XLEN'({2{word_data}});
  assign dma.wstrb = Bytes'({{4{high_en}}, {4{low_en}}});

  always_ff @(posedge clk) begin
    if (reset || soft_done) begin
      cycles_q <= 0;
      bytes_q <= 0;
    end else begin
      if (busy) cycles_q <= cycles_q + 1'b1;
      if (read_fire) bytes_q <= bytes_q + 64'(Bytes);
      else if (write_fire) bytes_q <= bytes_q + (low_en && high_en ? 64'd8 : 64'd4);
    end
  end

  // Decode into working registers directly. No descriptor RAM or reserved
  // word storage. A 32-bit master assembles each pair of beats in little endian.
  function automatic logic invalid_addr(input logic [63:0] a);
    return a != 64'({a[XLEN-1:2], 2'b00});
  endfunction
  wire invalid_ring = size_q == 0 || (size_q & (size_q - 1'b1)) != 0
      || |base_q[5:0] || invalid_addr(base_q) || (tail_q - head_q > 32'(size_q));
  wire [31:0] row_bytes = {14'd0, width_q, 2'd0};
  wire [31:0] input_bytes = yuv ? {15'd0, width_q[15:1], 2'b0} + (width_q[0] ? 4 : 0)
                                : row_bytes;
  wire bad_pitch = height_q > 1 && (dst_stride_q < row_bytes || |dst_stride_q[1:0]
      || (pixels_in && (src_stride_q < input_bytes || |src_stride_q[1:0])));
  logic [7:0] decode_error;
  always_comb begin
    decode_error = 0;
    if (op_q > Diff) decode_error = BadOp;
    else if (width_q == 0 || height_q == 0 || bad_pitch) decode_error = BadSize;
    else if (dst_fmt_q > 3 || (pixels_in && src_fmt_q > 4)) decode_error = BadFormat;
    else if (bad_dst_q || ((pixels_in || diff) && bad_src_q) || (diff && bad_aux_q))
      decode_error = BadAddress;
  end

  logic changed_q;
  always_ff @(posedge clk) begin
    if (reset || soft_done) begin
      state_q <= Idle;
      error_q <= 0;
      op_q <= Nop;
    end else if (issue_read || issue_write) begin
      if (overflow) begin
        error_q <= BadAddress;
        state_q <= Fault;
      end else begin
        transfer_q <= state_q;
        addr_q <= {address[XLEN-1:3], first_word[0] && !Wide};
        index_q <= first_word & (Wide ? 4'he : 4'hf);
        first_q <= first_word;
        last_q <= last_word;
        aw_pending_q <= 1;
        w_pending_q <= 1;
        read_failed_q <= 0;
        state_q <= issue_read ? ReadAddr : WriteData;
        if (state_q == Source) src_idx_q <= first_word;
      end
    end else begin
      case (state_q)
        Idle: begin
          if (pending) begin
            if (invalid_ring) begin
              error_q <= BadRing;
              state_q <= Fault;
            end else state_q <= Fetch;
          end
        end
        ReadAddr: if (dma.arready) state_q <= ReadData;
        ReadData: begin
          if (dma.rvalid) begin
            index_q <= next_index;
            rd_lo_q <= rd[31:0];
            read_failed_q <= read_failed_q || read_bad;
            if (transfer_q == Fetch && (Wide || index_q[0])) begin
              case (index_q[3:1])
                0: begin
                  {alpha_q, height_q, width_q, dst_fmt_q, src_fmt_q, premul_q,
                   update_q, large_tile_q, notify_q, op_q} <= desc[55:0];
                end
                1: begin
                  dst_q <= desc[XLEN-1:2];
                  bad_dst_q <= invalid_addr(desc);
                end
                2: begin
                  src_q <= desc[XLEN-1:2];
                  bad_src_q <= invalid_addr(desc);
                end
                3: begin
                  aux_q <= desc[XLEN-1:2];
                  bad_aux_q <= invalid_addr(desc);
                end
                4: {src_stride_q, dst_stride_q} <= desc;
                5: color_q <= desc[31:0];
                6: cookie_q <= desc[31:0];
                default: ;
              endcase
            end
            // Drain through RLAST even after an error on an intermediate beat.
            if (dma.rlast) begin
              if (read_failed_q || read_bad) begin
                error_q <= ReadError;
                state_q <= Fault;
              end else begin
                case (transfer_q)
                  Fetch: state_q <= Decode;
                  Source: state_q <= direct_copy ? Store : blend ? Destination : Pixel;
                  ReadHash: begin
                    changed_q <= old_hash != ~crc_q;
                    state_q <= Compare;
                  end
                  default: state_q <= Pixel;
                endcase
              end
            end
          end
        end
        WriteData: begin
          if (dma.awready) aw_pending_q <= 0;
          if (write_fire) begin
            if (last) w_pending_q <= 0;
            else index_q <= next_index;
          end
          if ((!aw_pending_q || dma.awready) && (!w_pending_q || (last && dma.wready)))
            state_q <= WriteResp;
        end
        WriteResp: begin
          if (dma.bvalid) begin
            if (dma.bresp != 0 || dma.bid != 4'd1) begin
              error_q <= WriteError;
              state_q <= Fault;
            end else begin
              case (transfer_q)
                WriteHash: state_q <= Bitmap;
                WriteBits: begin
                  bits_q <= 0;
                  state_q <= NextTile;
                end
                default: state_q <= Advance;
              endcase
            end
          end
        end
        Decode: begin
          row_q <= 0;
          reverse_q <= 0;
          skipped_q <= 0;
          tile_x_q <= 0;
          tile_idx_q <= 0;
          band_q <= dst_q;
          bits_q <= 0;
          dirty_q <= 0;
          crc_q <= '1;
          if (op_q == Nop) state_q <= Complete;
          else if (decode_error != 0) begin
            error_q <= decode_error;
            state_q <= Fault;
          end else state_q <= Row;
        end
        Row: begin
          // A positive displacement can clobber unread later pixels. Defer
          // such rows to a backward pass. Testing per row also handles two
          // different pitches whose relative displacement changes sign.
          if (forward_width != width_q) skipped_q <= 1;
          if (run_width == 0) state_q <= NextRow;
          else begin
            col_q <= diff ? tile_x_q : reverse_q ? width_q : 16'd0;
            left_q <= diff ? tile_width : run_width;
            state_q <= Plan;
          end
        end
        Plan: begin
          count_q <= count;
          left_q <= left_q - 16'(count);
          pixel_q <= 0;
          second_q <= yuv && (col_q[0] ^ (reverse_q && count[0]));
          dst_idx_q <= reverse_q ? dst_pos - count[3:0] : dst_pos;
          if (reverse_q) col_q <= col_q - 16'(count);
          state_q <= diff ? Destination : op_q == Fill ? Store : Source;
        end
        Pixel: begin
          if (diff || pixel_done) begin
            if (diff) crc_q <= crc_next;
            if (!yuv || second_q) src_idx_q <= src_idx_q + 1'b1;
            second_q <= yuv && !second_q;
            dst_idx_q <= dst_idx_q + 1'b1;
            pixel_q <= pixel_q + 1'b1;
            if (pixel_q == count_q[3:0] - 1'b1) state_q <= diff ? Advance : Store;
          end
        end
        Advance: begin
          if (!reverse_q) col_q <= col_q + 16'(count_q);
          state_q <= left_q == 0 ? NextRow : Plan;
        end
        NextRow: begin
          if (diff && end_band) state_q <= ReadHash;
          else if (reverse_q ? row_q == 0 : last_row) begin
            if (skipped_q && !reverse_q) begin
              reverse_q <= 1;
              state_q <= Row;
            end else state_q <= Complete;
          end else state_q <= StepDst;
        end
        StepDst, StepSrc: begin
          if (overflow) begin
            error_q <= BadAddress;
            state_q <= Fault;
          end else if (state_q == StepDst) begin
            dst_q <= address[XLEN-1:2];
            row_q <= reverse_q ? row_q - 1'b1 : row_q + 1'b1;
            if (diff && end_band) band_q <= address[XLEN-1:2];
            state_q <= pixels_in ? StepSrc : Row;
          end else begin
            src_q <= address[XLEN-1:2];
            state_q <= Row;
          end
        end
        Compare: begin
          if (changed_q) begin
            dirty_q <= dirty_q + 1'b1;
            bits_q[tile_idx_q[4:0]] <= 1;
          end
          state_q <= update_q && changed_q ? WriteHash : Bitmap;
        end
        Bitmap: begin
          // Overwrite even all-clean words. No bitmap read or CPU pre-clear.
          state_q <= &tile_idx_q[4:0] || final_tile ? WriteBits : NextTile;
        end
        NextTile: begin
          crc_q <= '1;
          tile_idx_q <= tile_idx_q + 1'b1;
          if (final_tile) state_q <= Complete;
          else if (last_col) begin
            tile_x_q <= 0;
            state_q <= StepDst;
          end else begin
            tile_x_q <= tile_x_q + side;
            row_q <= row_q & ~tile_mask;
            dst_q <= band_q;
            state_q <= Row;
          end
        end
        Fault, Complete: begin
          op_q <= Nop;
          state_q <= Idle;
        end
        default: state_q <= Idle;
      endcase
    end
  end
endmodule
