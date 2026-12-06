`include "rapt.svh"

// Score one candidate per distinct demand line against a direct-mapped recent
// requests table. Tags may alias: only the prediction, never its authorization,
// depends on the table. Favor four lines of lead when scores tie.
module rapt_l1d_bop #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int LineOffset = 6,
    parameter int GuardOffset = LineOffset
) (
    input logic clock,
    input logic reset,
    input logic flush,
    input logic train_valid,
    input logic [XLEN-1:LineOffset] train_line,
    input logic [7:0] train_version,
    input logic train_superpage,
    output logic pf_valid,
    output logic [XLEN-1:0] pf_addr,
    output logic [7:0] pf_version,
    output logic pf_cross_page,
    input logic pf_consume
);
  localparam int LineBits = 21 - LineOffset;
  function automatic logic signed [4:0] offset(input logic [2:0] index);
    case (index)
      0: return 5'sd4;
      1: return 5'sd1;
      2: return 5'sd2;
      3: return 5'sd8;
      4: return -5'sd4;
      5: return -5'sd1;
      6: return -5'sd2;
      default: return -5'sd8;
    endcase
  endfunction

  logic [15:0] rr_valid;
  logic [7:0] rr_tag[16];
  logic [11:0] last_line;
  logic last_valid;
  logic [2:0] trial, round_count, best, best_score, winner;
  logic [2:0] scores[8];
  logic enabled, high_confidence;
  wire [11:0] line = train_line[LineOffset+:12];
  wire [11:0] previous = line - 12'(offset(trial));
  wire match_recent = rr_valid[previous[3:0]] && rr_tag[previous[3:0]] == previous[11:4];
  wire [2:0] score = scores[trial] + 3'(match_recent);
  wire improves = score > best_score;
  wire new_line = train_valid && (!last_valid || line != last_line);

  // Never carry into the upper portion of the leaf. A carry out of bit 20
  // (in either direction) also rules out crossing a 2 MiB translation.
  wire [LineBits:0] target = {1'b0, train_line[20:LineOffset]}
      + (LineBits+1)'(offset(winner));
  wire [XLEN-1:0] candidate = {train_line[XLEN-1:21], target[LineBits-1:0], {LineOffset{1'b0}}};
  wire crosses = candidate[20:12] != train_line[20:12];

  wire [XLEN-1:0] guard_first = {candidate[XLEN-1:GuardOffset], {GuardOffset{1'b0}}};
  wire [XLEN-1:0] guard_last = candidate | XLEN'((1 << GuardOffset) - 1);
  wire offer = new_line && enabled && !target[LineBits]
      && (!crosses || (high_confidence && train_superpage))
      && rapt_pkg::addr_cacheable(candidate) && !rapt_pkg::addr_device(candidate)
      && rapt_pkg::refill_ram_span(guard_first, guard_last);

  always_ff @(posedge clock) begin
    if (reset || flush) begin
      rr_valid <= '0;
      last_valid <= 1'b0;
      best <= '0;
      best_score <= '0;
      winner <= '0;
      trial <= '0;
      round_count <= '0;
      enabled <= 1'b0;
      high_confidence <= 1'b0;
      pf_valid <= 1'b0;
      for (int i = 0; i < 8; i++) scores[i] <= '0;
    end else begin
      if (pf_consume) pf_valid <= 1'b0;
      if (new_line) begin
        rr_tag[line[3:0]] <= line[11:4];
        rr_valid[line[3:0]] <= 1'b1;
        last_line <= line;
        last_valid <= 1'b1;
        scores[trial] <= score;
        trial <= trial + 1'b1;
        if (improves) begin
          best <= trial;
          best_score <= score;
        end
        if (&trial) round_count <= round_count + 1'b1;
        if (score == 5 || (&trial && &round_count)) begin
          winner <= improves ? trial : best;
          enabled <= score >= 3 || best_score >= 3;
          high_confidence <= score == 5;
          best_score <= '0;
          trial <= '0;
          round_count <= '0;
          for (int i = 0; i < 8; i++) scores[i] <= '0;
        end
        if (offer) begin
          pf_valid <= 1'b1;
          pf_addr <= candidate;
          pf_version <= train_version;
          pf_cross_page <= crosses;
        end
      end
    end
  end
endmodule
