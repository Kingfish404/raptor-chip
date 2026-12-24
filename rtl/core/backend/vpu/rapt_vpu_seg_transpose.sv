// 4x64-bit (32B) half-row AoS <-> SoA transpose buffer for unit-stride segment
// load/store instructions (vlseg{2,3,4}e{8,16,32} and vsseg{2,3,4}e{8,16,32}).
// Each chunk processes one 64-bit VRF half-row per field (nf * 8B <= 32B).
// Read/write byte crossbars compute compact 5-bit/3-bit lane indices first so
// synthesis builds a single indexed mux per output/buffer byte instead of nine
// replicated per-mode byte mux trees.
module rapt_vpu_seg_transpose #(
    parameter int MemBits = 64,
    parameter int BeatBytes = 8
) (
    input logic clock,
    input logic reset,
    input logic [1:0] nf_m2,
    input logic [1:0] eew,
    input logic mem_load_en,
    mem_pair,
    input logic mem_prime_only,
    input logic mem_write_tail,
    input logic [$clog2(32/BeatBytes)-1:0] mem_wr_word,
    input logic [$clog2(BeatBytes)-1:0] mem_phase,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [MemBits-1:0] mem_rdata,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic vrf_load_en,
    input logic [1:0] vrf_field,
    input logic [63:0] vrf_rdata,
    output logic [63:0] vrf_wdata,
    input logic [4:0] store_byte_off,
    output logic [MemBits-1:0] mem_wdata
);
  localparam int BeatWidth = BeatBytes * 8;
  localparam int NumWords = 32 / BeatBytes;
  localparam int WordIdxBits = $clog2(NumWords);

  logic [31:0][7:0] buf_q;
  logic [BeatWidth-1:0] splice_q;
  logic [7:0][7:0] vrf_in_bytes;
  for (genvar b = 0; b < 8; b++) begin : g_vrf_in_bytes
    assign vrf_in_bytes[b] = vrf_rdata[b*8+:8];
  end

  // Read side (vlseg): 6-input index lookup ({nf_m2, eew, vrf_field} -> 5b idx + 1b valid),
  // followed by a single byte lookup into buf_q per VRF lane k.
  for (genvar k = 0; k < 8; k++) begin : g_vrf_rd
    logic [4:0] mode_idx[9];
    logic [8:0] mode_vld;
    for (genvar mode = 0; mode < 9; mode++) begin : g_mode
      localparam int Nf   = (mode / 3) + 2;
      localparam int Eew  = mode % 3;
      localparam int Eb   = 1 << Eew;
      localparam int Idx0 = (((k / Eb) * Nf + 0) * Eb) + (k % Eb);
      localparam int Idx1 = (((k / Eb) * Nf + 1) * Eb) + (k % Eb);
      localparam int Idx2 = (((k / Eb) * Nf + 2) * Eb) + (k % Eb);
      localparam int Idx3 = (((k / Eb) * Nf + 3) * Eb) + (k % Eb);
      always_comb begin
        case (vrf_field)
          2'd0: begin
            mode_vld[mode] = (Idx0 < 32);
            mode_idx[mode] = (Idx0 < 32) ? 5'(Idx0) : 5'd0;
          end
          2'd1: begin
            mode_vld[mode] = (Idx1 < 32);
            mode_idx[mode] = (Idx1 < 32) ? 5'(Idx1) : 5'd0;
          end
          2'd2: begin
            mode_vld[mode] = (Nf > 2 && Idx2 < 32);
            mode_idx[mode] = (Nf > 2 && Idx2 < 32) ? 5'(Idx2) : 5'd0;
          end
          default: begin
            mode_vld[mode] = (Nf > 3 && Idx3 < 32);
            mode_idx[mode] = (Nf > 3 && Idx3 < 32) ? 5'(Idx3) : 5'd0;
          end
        endcase
      end
    end

    logic       rd_vld;
    logic [4:0] rd_idx;
    always_comb begin
      case ({
        nf_m2, eew
      })
        4'b00_00: begin
          rd_vld = mode_vld[0];
          rd_idx = mode_idx[0];
        end
        4'b00_01: begin
          rd_vld = mode_vld[1];
          rd_idx = mode_idx[1];
        end
        4'b00_10: begin
          rd_vld = mode_vld[2];
          rd_idx = mode_idx[2];
        end
        4'b01_00: begin
          rd_vld = mode_vld[3];
          rd_idx = mode_idx[3];
        end
        4'b01_01: begin
          rd_vld = mode_vld[4];
          rd_idx = mode_idx[4];
        end
        4'b01_10: begin
          rd_vld = mode_vld[5];
          rd_idx = mode_idx[5];
        end
        4'b10_00: begin
          rd_vld = mode_vld[6];
          rd_idx = mode_idx[6];
        end
        4'b10_01: begin
          rd_vld = mode_vld[7];
          rd_idx = mode_idx[7];
        end
        default: begin
          rd_vld = mode_vld[8];
          rd_idx = mode_idx[8];
        end
      endcase
    end
    assign vrf_wdata[k*8+:8] = eew == 2'd3 ? buf_q[{vrf_field, 3'(k)}]
        : rd_vld ? buf_q[rd_idx] : 8'd0;
  end

  // Write side (vsseg): 4-input source-lane lookup ({nf_m2, eew} -> 3b lane)
  // and 6-input write-enable lookup ({nf_m2, eew, vrf_field} -> 1b we),
  // followed by a single 8-to-1 byte mux from vrf_rdata per buffer byte m.
  logic [31:0] vrf_byte_we;
  logic [31:0][7:0] vrf_byte_data;
  for (genvar m = 0; m < 32; m++) begin : g_vrf_wr
    logic [8:0] mode_we;
    logic [2:0] mode_lane[9];
    for (genvar mode = 0; mode < 9; mode++) begin : g_mode
      localparam int Nf      = (mode / 3) + 2;
      localparam int Eew     = mode % 3;
      localparam int Eb      = 1 << Eew;
      localparam int ElemPos = m / Eb;
      localparam int SubByte = m % Eb;
      localparam int Field   = ElemPos % Nf;
      localparam int Elem    = ElemPos / Nf;
      localparam int Vbyte   = Elem * Eb + SubByte;
      localparam bit Valid   = Vbyte < 8;
      localparam int SrcLane = Vbyte % 8;
      assign mode_we[mode]   = Valid && (vrf_field == 2'(Field));
      assign mode_lane[mode] = Valid ? 3'(SrcLane) : 3'd0;
    end

    logic       m_we;
    logic [2:0] m_lane;
    always_comb begin
      case ({
        nf_m2, eew
      })
        4'b00_00: begin
          m_we   = mode_we[0];
          m_lane = mode_lane[0];
        end
        4'b00_01: begin
          m_we   = mode_we[1];
          m_lane = mode_lane[1];
        end
        4'b00_10: begin
          m_we   = mode_we[2];
          m_lane = mode_lane[2];
        end
        4'b01_00: begin
          m_we   = mode_we[3];
          m_lane = mode_lane[3];
        end
        4'b01_01: begin
          m_we   = mode_we[4];
          m_lane = mode_lane[4];
        end
        4'b01_10: begin
          m_we   = mode_we[5];
          m_lane = mode_lane[5];
        end
        4'b10_00: begin
          m_we   = mode_we[6];
          m_lane = mode_lane[6];
        end
        4'b10_01: begin
          m_we   = mode_we[7];
          m_lane = mode_lane[7];
        end
        default: begin
          m_we   = mode_we[8];
          m_lane = mode_lane[8];
        end
      endcase
    end
    assign vrf_byte_we[m] = eew == 2'd3 ? vrf_field == 2'(m / 8) : m_we;
    assign vrf_byte_data[m] = eew == 2'd3 ? vrf_in_bytes[m%8] : vrf_in_bytes[m_lane];
  end

  // Unaligned load splice and aligned load ingest. Compute one shared 64-bit
  // primary word and per-word select so each buf_q word uses a 2:1 mux.
  wire [BeatWidth-1:0] upper_word = BeatWidth'(128'(mem_rdata) >> 64);
  wire [BeatWidth-1:0] in_word = mem_rdata[BeatWidth-1:0];
  wire [2*BeatWidth-1:0] splice_cat = {in_word, splice_q};
  wire [BeatWidth-1:0] spliced_word = BeatWidth'(splice_cat >> {mem_phase, 3'b000});
  wire [BeatWidth-1:0] tail_word = in_word >> {mem_phase, 3'b000};
  wire mem_phase_nz = |mem_phase;
  wire [BeatWidth-1:0] primary_word = mem_phase_nz ? spliced_word : in_word;
  wire [WordIdxBits-1:0] wr_word_idx = mem_wr_word[WordIdxBits-1:0];
  wire [WordIdxBits-1:0] wr_word_next = wr_word_idx + WordIdxBits'(1);

  logic [NumWords-1:0] mem_word_we;
  logic [NumWords-1:0] mem_word_use_tail;
  for (genvar w = 0; w < NumWords; w++) begin : g_mem_word_ctrl
    wire primary_hit = (!mem_phase_nz || !mem_prime_only) && (wr_word_idx == WordIdxBits'(w));
    wire tail_hit = mem_phase_nz && mem_write_tail && (mem_prime_only
        ? (w == 0)
        : (wr_word_next == WordIdxBits'(w)));
    assign mem_word_we[w] = mem_load_en && (primary_hit || tail_hit);
    assign mem_word_use_tail[w] = tail_hit && !primary_hit;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      buf_q <= '0;
      splice_q <= '0;
    end else begin
      if (mem_load_en) splice_q <= in_word;
      for (int w = 0; w < NumWords; w++) begin
        if (mem_word_we[w]) begin
          for (int b = 0; b < BeatBytes; b++) begin
            buf_q[w*BeatBytes+b] <= mem_word_use_tail[w] ? tail_word[b*8+:8] : primary_word[b*8+:8];
          end
        end else if (MemBits == 128 && mem_load_en && mem_pair
            && wr_word_next == WordIdxBits'(w)) begin
          for (int b = 0; b < BeatBytes; b++) buf_q[w*BeatBytes+b] <= upper_word[b*8+:8];
        end else if (!mem_load_en && vrf_load_en) begin
          for (int b = 0; b < BeatBytes; b++) begin
            if (vrf_byte_we[w*BeatBytes+b]) begin
              buf_q[w*BeatBytes+b] <= vrf_byte_data[w*BeatBytes+b];
            end
          end
        end
      end
    end
  end

  // Contiguous store beat extraction at arbitrary byte offset store_byte_off.
  wire [1:0] st_word_idx = store_byte_off[4:3];
  wire [2:0] st_sub_off = store_byte_off[2:0];
  logic [63:0] st_word_lo;
  logic [55:0] st_word_hi;
  always_comb begin
    for (int b = 0; b < 8; b++) begin
      st_word_lo[b*8+:8] = buf_q[{st_word_idx, 3'(b)}];
    end
    for (int b = 0; b < 7; b++) begin
      st_word_hi[b*8+:8] = (st_word_idx == 2'd3) ? 8'd0 : buf_q[{st_word_idx+2'd1, 3'(b)}];
    end
  end
  wire [119:0] st_cat = {st_word_hi, st_word_lo};
  wire [111:0] st_sh1 = st_sub_off[0] ? st_cat[119:8] : st_cat[111:0];
  wire [95:0] st_sh2 = st_sub_off[1] ? st_sh1[111:16] : st_sh1[95:0];
  wire [63:0] store_lo = st_sub_off[2] ? st_sh2[95:32] : st_sh2[63:0];
  // Only aligned pairs consume the high word. No second barrel shifter.
  wire [63:0] store_hi = store_byte_off[4] ? buf_q[31:24] : buf_q[15:8];
  assign mem_wdata = MemBits'({store_hi, store_lo});
endmodule
