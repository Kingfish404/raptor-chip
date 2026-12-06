`include "rapt_sva.svh"

// Read-only mask scan, independent of vector element width and scalar ROB.
// Caller owns exclusive VRF access and has validated the raw instruction.
// One source byte (and at most one predicate byte) is fetched per eight bits.
module rapt_vpu_mask_scan #(
    parameter int XLEN=64,
    parameter int VLEN=128,
    parameter int AddrBits=$clog2(32*VLEN/8),
    parameter int IndexBits=$clog2(VLEN)+1
) (
    input logic clock,
    reset,
    input logic cmd_valid,
    output logic cmd_ready,
    input logic cmd_first,
    cmd_masked,
    cmd_vill,
    input logic [4:0] cmd_src,
    input logic [XLEN-1:0] cmd_vl,
    input logic [$clog2(VLEN)-1:0] cmd_vstart,
    output logic done_valid,
    input logic done_ready,
    output logic done_trap,
    output logic [XLEN-1:0] done_value,
    output logic vr_valid,
    input logic vr_ready,
    output logic [AddrBits-1:0] vr_addr,
    input logic vr_rsp_valid,
    output logic vr_rsp_ready,
    input logic [7:0] vr_rdata
);
  localparam int ByteIndexBits = $clog2(VLEN / 8);

  typedef enum logic [2:0] {
    IDLE,
    SOURCE_REQ,
    SOURCE_RSP,
    MASK_REQ,
    MASK_RSP,
    FOLD,
    DONE
  } state_t;
  state_t state;
  logic first_q, masked_q, invalid_cmd;
  logic [4:0] src_q;
  logic [ByteIndexBits-1:0] byte_index_q;
  logic [$clog2(VLEN)-1:0] last_index_q;
  logic [IndexBits-1:0] result_q;
  logic [7:0] source_q, mask_q, active_bits;
  logic last_byte;
  logic [2:0] first_bit;

  assign invalid_cmd = cmd_vill || cmd_vstart != 0 || cmd_vl > XLEN'(VLEN);
  assign last_byte = byte_index_q == last_index_q[$clog2(VLEN)-1:3];
  // Only the final byte can contain tail bits. Earlier bytes need no per-bit VL compare.
  assign active_bits[0] = source_q[0] && mask_q[0];
  for (genvar b = 1; b < 8; b++) begin : g_active
    assign active_bits[b] = source_q[b] && mask_q[b] && (!last_byte || last_index_q[2:0] >= 3'(b));
  end
  always_comb begin
    first_bit = '0;
    for (int b = 7; b >= 0; b--) begin
      if (active_bits[b]) first_bit = 3'(b);
    end
  end

  assign cmd_ready = !reset && state == IDLE;
  assign done_valid = !reset && state == DONE;
  // A population count is at most VLEN. All ones in IndexBits is reserved for vfirst's -1.
  assign done_value = first_q && (&result_q) ? '1 : XLEN'(result_q);
  assign vr_valid = !reset && (state == SOURCE_REQ || state == MASK_REQ);
  assign vr_addr = {state == MASK_REQ ? 5'd0 : src_q, byte_index_q};
  assign vr_rsp_ready = state == SOURCE_RSP || state == MASK_RSP;

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= IDLE;
      first_q <= 0;
      masked_q <= 0;
      src_q <= '0;
      byte_index_q <= '0;
      last_index_q <= '0;
      source_q <= '0;
      mask_q <= '0;
      result_q <= '0;
      done_trap <= 0;
    end else begin
      case (state)
        IDLE:
        if (cmd_valid && cmd_ready) begin
          first_q <= cmd_first;
          masked_q <= cmd_masked;
          src_q <= cmd_src;
          byte_index_q <= '0;
          last_index_q <= $clog2(VLEN)'(cmd_vl) - 1'b1;
          result_q <= cmd_first ? '1 : '0;
          done_trap <= invalid_cmd;
          state <= invalid_cmd || cmd_vl == 0 ? DONE : SOURCE_REQ;
        end
        SOURCE_REQ: if (vr_valid && vr_ready) state <= SOURCE_RSP;
        SOURCE_RSP:
        if (vr_rsp_valid) begin
          source_q <= vr_rdata;
          // When vs2=v0, predicate AND source equals source without another read.
          mask_q <= '1;
          state <= masked_q && src_q != 0 ? MASK_REQ : FOLD;
        end
        MASK_REQ: if (vr_valid && vr_ready) state <= MASK_RSP;
        MASK_RSP:
        if (vr_rsp_valid) begin
          mask_q <= vr_rdata;
          state <= FOLD;
        end
        FOLD: begin
          if (first_q && (|active_bits)) begin
            result_q <= IndexBits'({byte_index_q, first_bit});
            state <= DONE;
          end else begin
            if (!first_q) result_q <= result_q + IndexBits'($countones(active_bits));
            byte_index_q <= byte_index_q + 1'b1;
            state <= last_byte ? DONE : SOURCE_REQ;
          end
        end
        DONE: if (done_valid && done_ready) state <= IDLE;
        default: state <= IDLE;
      endcase
    end
  end
  `RAPT_SVA_NEXT(clock, reset, VPU_SCAN_REQUEST_HOLD, vr_valid && !vr_ready, vr_valid && $stable
                 (vr_addr))
  `RAPT_SVA_NEXT(clock, reset, VPU_SCAN_DONE_HOLD, done_valid && !done_ready, done_valid && $stable
                 ({done_trap, done_value}))
  `RAPT_SVA_IMPLY(clock, reset, VPU_SCAN_REQUEST_RANGE, vr_valid,
                  !done_trap && byte_index_q <= last_index_q[$clog2(VLEN)-1:3])
endmodule

// The two-bank VRF supplies the complete architectural mask in one row.
// Decode VL by byte and combine adjacent subtrees at each level.
/* verilator lint_off DECLFILENAME */
module rapt_vpu_mask_scan_row (
    input logic [127:0] source,
    predicate,
    input logic [7:0] vl,
    input logic first,
    output logic [7:0] value,
    output logic missing
);
  /* verilator lint_on DECLFILENAME */
  for (genvar level = 0; level <= 4; level++) begin : g_level
    for (genvar n = 0; n < (16 >> level); n++) begin : g_node
      logic [level+3:0] count;
      logic [level+2:0] position;
      logic found;
      if (level == 0) begin : g_byte
        logic [7:0] active;
        for (genvar b = 0; b < 8; b++) begin : g_bit
          wire in_range = 8 * n + b < int'(vl);
          assign active[b] = in_range && source[8*n+b] && predicate[8*n+b];
        end
        assign count = 4'($countones(active));
        assign found = |active;
        always_comb begin
          position = 3'd7;
          for (int b = 6; b >= 0; b--) begin
            if (active[b]) position = 3'(b);
          end
        end
      end else begin : g_pair
        wire left = g_level[level-1].g_node[2*n].found;
        assign found = left || g_level[level-1].g_node[2*n+1].found;
        assign position = {!left, left ? g_level[level-1].g_node[2*n].position
                                       : g_level[level-1].g_node[2*n+1].position};
        assign count = {1'b0, g_level[level-1].g_node[2*n].count}
            + {1'b0, g_level[level-1].g_node[2*n+1].count};
      end
    end
  end
  assign value = first ? {1'b0, g_level[4].g_node[0].position} : g_level[4].g_node[0].count;
  assign missing = first && !g_level[4].g_node[0].found;
endmodule
