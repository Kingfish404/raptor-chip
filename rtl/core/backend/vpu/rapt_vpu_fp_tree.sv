`include "rapt_sva.svh"

// VLEN=128. The first pass streams one source row per granted read, producing
// two adjacent FP32 sums or one FP64 sum per row. Later passes halve the
// partials in place, up to four FP32 or two FP64 pairs per cycle. The last
// operation includes vs1[0]. There are no writes before the complete fold.
module rapt_vpu_fp_tree (
    input logic clock,
    reset,
    start,
    input logic [4:0] vs2,
    vs1,
    vd,
    input logic masked,
    dbl,
    input logic [1:0] operation,
    input logic [2:0] rm,
    input logic [5:0] vl,
    output logic done,
    output logic [4:0] flags,
    output logic rd_valid,
    input logic rd_ready,
    output logic [4:0] rd_addr,
    input logic rd_rsp_valid,
    input logic [127:0] rdata,
    output logic wr_valid,
    input logic wr_ready,
    output logic [4:0] wr_addr,
    output logic [127:0] wdata,
    output logic [15:0] be,
    // The shared numeric pipe accepts a row every cycle and returns in order.
    // All results are consumed immediately, so its credits cannot run out.
    output logic req_valid,
    output logic [127:0] a,
    b,
    output logic [3:0] lanes,
    input logic rsp_valid,
    input logic [127:0] result,
    input logic [4:0] exceptions
);
  typedef enum logic [2:0] {
    IDLE,
    READ_SEED,
    READ_MASK,
    READ_ROWS,
    DRAIN,
    FOLD,
    FINAL,
    WRITE
  } state_t;
  state_t state_q;
  logic [2:0] read_q, returned_q, filled_q;
  logic seed_rsp_q, mask_rsp_q, row_rsp_q;
  logic [31:0] mask_q;
  logic [63:0] seed_q, output_q;
  logic [7:0][63:0] partial_q;
  logic [4:0] count_q;
  logic any_q, sent_q, upper_q, received_q;
  wire [4:0] last = 5'(vl - 1'b1);
  wire [2:0] last_row = dbl ? last[3:1] : last[4:2];
  wire [4:0] next_count = (count_q + 5'd1) >> 1;
  wire two_batches = count_q > (dbl ? 5'd4 : 5'd8);
  wire read_fire = rd_valid && rd_ready;

  assign rd_valid = state_q == READ_SEED || state_q == READ_MASK || state_q == READ_ROWS;
  assign rd_addr = state_q == READ_SEED ? vs1 : state_q == READ_MASK ? '0 : vs2 + 5'(read_q);
  assign wr_valid = state_q == WRITE;
  assign wr_addr = vd;
  assign wdata = {64'd0, output_q};
  assign be = dbl ? 16'h00ff : 16'h000f;
  assign done = wr_valid && wr_ready;

  // +/-0 is the additive identity (positive for RDN, negative otherwise).
  // A quiet NaN is neutral for minimumNumber/maximumNumber. If there is no
  // active input the seed is copied verbatim, even if it is a signaling NaN.
  wire [31:0] neutral_s = operation == 0 ? {rm != 3'd2, 31'd0} : 32'h7fc0_0000;
  wire [63:0] neutral_d = operation == 0 ? {rm != 3'd2, 63'd0} : 64'h7ff8_0000_0000_0000;
  logic [3:0] active;
  logic [127:0] source;
  always_comb begin
    source = '0;
    for (int k = 0; k < 4; k++) begin
      automatic logic [4:0] idx = dbl ? {1'b0, returned_q, 1'(k)} : {returned_q, 2'(k)};
      active[k] = (!dbl || k < 2) && idx <= last && (!masked || mask_q[idx]);
      source[32*k+:32] = active[k] ? rdata[32*k+:32] : neutral_s;
    end
    if (dbl) begin
      source[63:0] = active[0] ? rdata[63:0] : neutral_d;
      source[127:64] = active[1] ? rdata[127:64] : neutral_d;
    end
  end

  wire [255:0] batch = upper_q ? partial_q[7:4] : partial_q[3:0];
  wire [4:0] left = count_q - (upper_q ? (dbl ? 5'd4 : 5'd8) : 5'd0);
  always_comb begin
    req_valid = row_rsp_q && rd_rsp_valid;
    a = dbl ? {64'd0, source[63:0]} : {64'd0, source[95:64], source[31:0]};
    b = dbl ? {64'd0, source[127:64]} : {64'd0, source[127:96], source[63:32]};
    lanes = dbl ? 4'b0001 : 4'b0011;
    if (state_q == FOLD) begin
      req_valid = !sent_q;
      lanes = '0;
      if (dbl) begin
        for (int k = 0; k < 2; k++) begin
          lanes[k] = left > 5'(2*k);
          a[64*k+:64] = batch[128*k+:64];
          b[64*k+:64] = left > 5'(2*k+1) ? batch[128*k+64+:64] : neutral_d;
        end
      end else begin
        for (int k = 0; k < 4; k++) begin
          lanes[k] = left > 5'(2*k);
          a[32*k+:32] = batch[64*k+:32];
          b[32*k+:32] = left > 5'(2*k+1) ? batch[64*k+32+:32] : neutral_s;
        end
      end
    end else if (state_q == FINAL) begin
      req_valid = !sent_q;
      lanes = 4'b0001;
      a = {64'd0, seed_q};
      b = {64'd0, partial_q[0]};
    end
  end

  always_ff @(posedge clock) begin
    if (reset || start) begin
      state_q <= reset ? IDLE : READ_SEED;
      read_q <= '0;
      filled_q <= '0;
      seed_rsp_q <= 1'b0;
      mask_rsp_q <= 1'b0;
      row_rsp_q <= 1'b0;
      any_q <= 1'b0;
      flags <= '0;
      sent_q <= 1'b0;
      upper_q <= 1'b0;
      received_q <= 1'b0;
    end else begin
      seed_rsp_q <= read_fire && state_q == READ_SEED;
      mask_rsp_q <= read_fire && state_q == READ_MASK;
      row_rsp_q <= read_fire && state_q == READ_ROWS;
      if (seed_rsp_q && rd_rsp_valid) seed_q <= rdata[63:0];
      if (mask_rsp_q && rd_rsp_valid) mask_q <= rdata[31:0];
      if (row_rsp_q && rd_rsp_valid) any_q <= any_q || (|active);
      if (rsp_valid) flags <= flags | exceptions;
      case (state_q)
        READ_SEED: if (read_fire) state_q <= masked ? READ_MASK : READ_ROWS;
        READ_MASK: if (read_fire) state_q <= READ_ROWS;
        READ_ROWS, DRAIN: begin
          if (read_fire) begin
            returned_q <= read_q;
            read_q <= read_q + 1'b1;
            if (read_q == last_row) state_q <= DRAIN;
          end
          if (rsp_valid) begin
            partial_q[filled_q] <= result[63:0];
            filled_q <= filled_q + 1'b1;
            if (filled_q == last_row) begin
              count_q <= dbl ? 5'(last_row) + 5'd1 : {1'b0, last_row, 1'b0} + 5'd2;
              state_q <= dbl && last_row == 0 ? FINAL : FOLD;
              if (!any_q) begin
                output_q <= seed_q;
                state_q <= WRITE;
              end
            end
          end
        end
        FOLD: begin
          if (req_valid) begin
            sent_q <= upper_q || !two_batches;
            upper_q <= 1'b1;
          end
          if (rsp_valid) begin
            if (received_q) partial_q[3:2] <= result;
            else partial_q[1:0] <= result;
            if (!two_batches || received_q) begin
              count_q <= next_count;
              received_q <= 1'b0;
              sent_q <= 1'b0;
              upper_q <= 1'b0;
              if (next_count == 1) state_q <= FINAL;
            end else received_q <= 1'b1;
          end
        end
        FINAL: begin
          sent_q <= 1'b1;
          if (rsp_valid) begin
            output_q <= result[63:0];
            state_q <= WRITE;
          end
        end
        WRITE: if (wr_ready) state_q <= IDLE;
        default: state_q <= IDLE;
      endcase
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, VPU_FP_TREE_READ, seed_rsp_q || mask_rsp_q || row_rsp_q,
                  rd_rsp_valid)
  `RAPT_SVA_NEXT(clock, reset, VPU_FP_TREE_WRITE, wr_valid && !wr_ready, wr_valid && $stable
                 ({wr_addr, wdata, be, flags}))
endmodule
