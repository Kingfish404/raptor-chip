// Histories belong to instruction-stream boundaries, not prediction queries.
// Decode is a recovery watermark for IDU resteers; retirement is the watermark
// for full flush. A paired conditional follows an older not-taken edge.
module rapt_predict_history #(
    parameter int GhrBits = 64,
    parameter int PhrBits = 8,
    parameter int FoldBits = 14
) (
    input logic clock,
    reset,
    clear,
    flush,
    decode_recover,
    input logic execute_recover,
    input logic [GhrBits-1:0] execute_ghr,
    input logic [PhrBits-1:0] execute_phr,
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
    output logic [GhrBits-1:0] fetch_ghr,
    decode_ghr,
    commit_ghr,
    commit_prior_ghr,
    query_ghr,
    snapshot_ghr,
    output logic [FoldBits-1:0] query_fold,
    commit_fold,
    output logic [PhrBits-1:0] fetch_phr,
    decode_phr,
    commit_phr,
    commit_prior_phr,
    query_phr,
    snapshot_phr
);
  typedef struct packed {
    logic [GhrBits-1:0] ghr;
    logic [PhrBits-1:0] phr;
    logic [FoldBits-1:0] fold;
  } history_t;
  history_t fetched, decoded, committed, next_fetch, next_decode, next_commit;
  history_t decode_snapshot, fetch_prior, decode_prior, commit_prior;
  // XOR the two most recent FoldBits-wide windows. At execute recovery the
  // corrected raw checkpoint is authoritative, including its youngest bit.
  function automatic logic [FoldBits-1:0] fold_of(input logic [GhrBits-1:0] ghr);
    return FoldBits'(ghr) ^ FoldBits'(ghr >> FoldBits);
  endfunction

  function automatic history_t append(input history_t old, input logic valid, input logic taken,
                                      input logic pc_bit);
    history_t result;
    result = old;
    if (valid) begin
      result.ghr = (old.ghr << 1) | GhrBits'(taken);
      result.phr = (old.phr << 1) | PhrBits'(pc_bit);
      // Every other folded bit just shifts. Only the incoming bit needs an XOR.
      if (GhrBits >= 2 * FoldBits)
        result.fold = (old.fold << 1) | FoldBits'(taken ^ 1'(old.ghr >> (FoldBits - 1)));
      else result.fold = fold_of(result.ghr);
    end
    return result;
  endfunction
  always_comb begin
    next_commit = append(commit_prior, commit_valid, commit_taken, commit_pc_bit);
    next_decode = decode_snapshot;
    next_fetch = append(fetch_prior, fetch_valid, fetch_taken, fetch_pc_bit);
    if (flush) begin
      next_decode = next_commit;
      next_fetch = next_commit;
    end else if (execute_recover) begin
      next_decode.ghr = execute_ghr;
      next_decode.fold = fold_of(execute_ghr);
      next_decode.phr = execute_phr;
      next_fetch = next_decode;
    end else if (decode_recover) next_fetch = next_decode;
    if (reset || clear) begin
      next_commit = '0;
      next_decode = '0;
      next_fetch = '0;
    end
  end
  // RNQ records this post-decode watermark, including this cycle's accepted
  // conditional, before younger decode or recovery overwrites it.
  assign fetch_prior = append(fetched, fetch_prior_valid, 1'b0, fetch_prior_pc_bit);
  assign decode_prior = append(decoded, decode_prior_valid, 1'b0, decode_prior_pc_bit);
  assign commit_prior = append(committed, commit_prior_valid, commit_prior_taken,
      commit_prior_pc_bit);
  assign decode_snapshot = append(decode_prior, decode_valid, decode_taken, decode_pc_bit);
  assign snapshot_ghr = decode_snapshot.ghr;
  assign snapshot_phr = decode_snapshot.phr;
  // The next PC request is issued on the same edge as acceptance/recovery.
  // Feed its predictor read the post-event history, including the current CFU.
  assign query_fold = next_fetch.fold;
  assign commit_fold = commit_prior.fold;
  assign query_ghr = next_fetch.ghr;
  assign query_phr = next_fetch.phr;
  assign fetch_ghr = fetched.ghr;
  assign fetch_phr = fetched.phr;
  assign decode_ghr = decoded.ghr;
  assign decode_phr = decoded.phr;
  assign commit_ghr = committed.ghr;
  assign commit_phr = committed.phr;
  assign commit_prior_ghr = commit_prior.ghr;
  assign commit_prior_phr = commit_prior.phr;
  always_ff @(posedge clock) begin
    fetched <= next_fetch;
    decoded <= next_decode;
    committed <= next_commit;
  end
endmodule
