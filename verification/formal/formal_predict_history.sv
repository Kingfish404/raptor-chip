module formal_predict_history #(
    parameter int GhrBits = 64,
    parameter int PhrBits = 8
) (
    input logic clock,
    reset,
    clear,
    flush,
    decode_recover,
    input logic execute_recover = 1'b0,
    input logic [GhrBits-1:0] execute_ghr = '0,
    input logic [PhrBits-1:0] execute_phr = '0,
    input logic fetch_prior_valid,
    fetch_prior_pc_bit,
    decode_prior_valid,
    decode_prior_pc_bit,
    commit_prior_valid,
    commit_prior_taken,
    commit_prior_pc_bit,
    input logic fetch_valid,
    fetch_taken,
    fetch_pc_bit,
    input logic decode_valid,
    decode_taken,
    decode_pc_bit,
    input logic commit_valid,
    commit_taken,
    commit_pc_bit,
    output logic correct
);
  logic [GhrBits-1:0] fetch_ghr, decode_ghr, commit_ghr, commit_prior_ghr, query_ghr, snapshot_ghr;
  logic [PhrBits-1:0] fetch_phr, decode_phr, commit_phr, commit_prior_phr, query_phr, snapshot_phr;
  localparam int FoldBits = 14;
  logic [FoldBits-1:0] query_fold, commit_fold;
  rapt_predict_history #(
      .FoldBits(FoldBits),
      .GhrBits(GhrBits),
      .PhrBits(PhrBits)
  ) dut (
      .*
  );
  logic [GhrBits-1:0] g[3], ng[3], snap_g, c_prior_g;
  logic [PhrBits-1:0] p[3], np[3], snap_p, c_prior_p;
  wire [2:0] valid = {commit_valid, decode_valid, fetch_valid};
  wire [2:0] taken = {commit_taken, decode_taken, fetch_taken};
  wire [2:0] pc_bit = {commit_pc_bit, decode_pc_bit, fetch_pc_bit};
  always_comb begin
    c_prior_g = commit_prior_valid
        ? GhrBits'((g[2] << 1) | GhrBits'(commit_prior_taken)) : g[2];
    c_prior_p = commit_prior_valid
        ? PhrBits'((p[2] << 1) | PhrBits'(commit_prior_pc_bit)) : p[2];
    for (int s = 0; s < 3; s++) begin
      automatic logic prior = s == 0 ? fetch_prior_valid
          : s == 1 ? decode_prior_valid : commit_prior_valid;
      automatic logic prior_taken = s == 2 ? commit_prior_taken : 1'b0;
      automatic logic prior_bit = s == 0 ? fetch_prior_pc_bit
          : s == 1 ? decode_prior_pc_bit : commit_prior_pc_bit;
      automatic logic [GhrBits-1:0] pg = prior
          ? GhrBits'((g[s] << 1) | GhrBits'(prior_taken)) : g[s];
      automatic logic [PhrBits-1:0] pp = prior ? PhrBits'((p[s] << 1) | PhrBits'(prior_bit)) : p[s];
      for (int b = 0; b < GhrBits; b++) ng[s][b] = !valid[s] ? pg[b] : b == 0 ? taken[s] : pg[b-1];
      for (int b = 0; b < PhrBits; b++) np[s][b] = !valid[s] ? pp[b] : b == 0 ? pc_bit[s] : pp[b-1];
    end
    snap_g = ng[1];
    snap_p = np[1];
    if (flush) begin
      ng[0] = ng[2];
      ng[1] = ng[2];
      np[0] = np[2];
      np[1] = np[2];
    end else if (execute_recover) begin
      ng[0] = execute_ghr;
      ng[1] = execute_ghr;
      np[0] = execute_phr;
      np[1] = execute_phr;
    end else if (decode_recover) begin
      ng[0] = ng[1];
      np[0] = np[1];
    end
    if (reset || clear) begin
      ng = '{default:'0};
      np = '{default:'0};
    end
  end
  always_ff @(posedge clock) begin
    g <= ng;
    p <= np;
  end
  function automatic logic [FoldBits-1:0] reference_fold(input logic [GhrBits-1:0] hist);
    logic [FoldBits-1:0] result;
    result = '0;
    for (int i = 0; i < GhrBits && i < 2 * FoldBits; i++) result[i%FoldBits] ^= hist[i];
    return result;
  endfunction
  assign correct = query_fold == reference_fold(
      ng[0]
  ) && commit_fold == reference_fold(
      c_prior_g
  ) && dut.fetched.fold == reference_fold(
      g[0]
  ) && dut.decoded.fold == reference_fold(
      g[1]
  ) && fetch_ghr == g[0] && decode_ghr == g[1] && commit_ghr == g[2] &&
      commit_prior_ghr == c_prior_g && commit_prior_phr == c_prior_p && fetch_phr == p[0] &&
      decode_phr == p[1] && commit_phr == p[2] && query_ghr == ng[0] && query_phr == np[0] &&
      snapshot_ghr == snap_g && snapshot_phr == snap_p;
endmodule
