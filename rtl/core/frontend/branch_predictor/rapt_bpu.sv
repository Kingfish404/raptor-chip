`include "rapt.svh"
`include "rapt_if.svh"


`ifdef RAPT_BPU_DIRP_TAGE
`define RAPT_BPU_DIRP_MODULE rapt_bpu_tage
`elsif RAPT_BPU_DIRP_GSHARE
`define RAPT_BPU_DIRP_MODULE rapt_bpu_gshare
`elsif RAPT_BPU_DIRP_BIMODAL
`define RAPT_BPU_DIRP_MODULE rapt_bpu_pht
`elsif RAPT_BPU_DIRP_STATIC
`define RAPT_BPU_DIRP_MODULE rapt_bpu_static
`else
// An undefined module rejects missing selections in both synthesis and lint,
// even with nonfatal warnings. Unlike `error, this is also formatter-compatible.
`define RAPT_BPU_DIRP_MODULE rapt_bpu_requires_TAGE_GSHARE_BIMODAL_or_STATIC
`endif

/* verilator lint_off UNUSEDPARAM */
module rapt_bpu #(
    parameter int PHT_SIZE = `RAPT_PHT_SIZE,
    parameter int PHT_LEN = $clog2(PHT_SIZE),
    parameter int BTB_SIZE = `RAPT_BTB_SIZE,
    parameter int BTB_WAYS = `RAPT_BTB_WAYS,
    parameter int BTB_LEN = $clog2(BTB_SIZE / BTB_WAYS),
    parameter int BTB_TAG_LEN = (BTB_SIZE >= 512) ? 9 : 7,
    // GHR_LEN widened to feed TAGE's longest geometric history (64 bits).
    parameter int GHR_LEN = 64,
    // PHR_LEN: path history register (Seznec's TAGE uses an 8-bit PHR
    // formed by shifting in one PC bit per predicted branch). Differentiates
    // contexts that share GHR but reach the branch via different call paths.
    parameter int PHR_LEN = 8,
    parameter int RSB_SIZE = `RAPT_RSB_SIZE,
    parameter int XLEN = `RAPT_XLEN,
    parameter bit SharedDecodeTarget = 1'b0,
    parameter bit PcIsolation = (`RAPT_BPU_PC_ISOLATION != 0)
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input clock,

    cmu_bcast_if.in cmu_bcast,

    ifu_bpu_if.in ifu_bpu,
    idu_bpu_if.in idu_bpu,
    input logic execute_recover,
    input logic preserve_fetch,
    input logic [`RAPT_PC_BITS_OF(XLEN)-1:1] decode_target_q,
    input logic [GHR_LEN-1:0] execute_ghr,
    input logic [PHR_LEN-1:0] execute_phr,
    input logic [15:0] execute_ras_ckpt,
    output logic [GHR_LEN-1:0] snapshot_ghr,
    output logic [PHR_LEN-1:0] snapshot_phr,
    output logic [15:0] snapshot_ras_ckpt,

    input reset
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  localparam bit DualCond = rapt_pkg::DualConditionalFetch;
  localparam int BtbEffTagLen = BTB_TAG_LEN + int'(PcIsolation);
  /* verilator lint_off UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDPARAM */
  typedef enum logic [1:0] {
    COND = 'b00,  // Conditional Branch
    DIRE = 'b01,  // Direct Jump
    INDR = 'b10,  // Indirect Jump
    RETU = 'b11   // Return / coroutine pop
  } inst_t;
  typedef enum logic [1:0] {
    SN = 'b00,  // Strongly Not Taken
    WN = 'b01,  // Weakly Not Taken
    WT = 'b10,  // Weakly Taken
    ST = 'b11   // Strongly Taken
  } pht_t;

  logic [PcW-1:0] npc;

  logic [GHR_LEN-1:0] rgshare;
  logic [GHR_LEN-1:0] gshare;
  // Fetch and committed history observations. The history module also retains
  // a decode watermark, so an IDU resteer can discard fetch-only speculation.
  logic [PHR_LEN-1:0] phr;
  logic [PHR_LEN-1:0] rphr;
  logic [BTB_LEN-1:0] rbtb_idx;
  logic [BtbEffTagLen-1:0] rbtb_tag;
  logic btb_tag_match;
  logic taken;
  logic dirp_aux_taken, dirp_request_aux_taken;
  logic rbtaken;

`ifdef RAPT_FETCH_LOOKAHEAD
  // A packet's non-first conditional branch is predicted by TAGE's auxiliary
  // read port (its position is known only after the L1I response arrives).
  // Its target remains a static branch immediate in IFU.
  assign ifu_bpu.aux_index = '0;
  assign ifu_bpu.request_aux_taken = dirp_request_aux_taken;
  // On wide presets without a response register, avoid indexing the 32-entry
  // loop table from L1I-derived aux_position; match only the 4 registered
  // ActiveLoops slots instead.
  localparam bit FullAuxLoopPred = (`RAPT_FETCH_RESPONSE_STAGE != 0)
      || (rapt_pkg::DecodeWidth <= 1);
  logic lp_aux_override, lp_aux_pred_taken;
  assign ifu_bpu.aux_taken = ifu_bpu.aux_query
      && (lp_aux_override ? lp_aux_pred_taken : dirp_aux_taken);
`endif

  logic [PcW-1:0] rpc;
  logic [PcW-1:0] cpc;

  /* verilator lint_on UNUSEDSIGNAL */

  // --- Direction predictor and BTB ---
  // Read addresses are XOR-folded from nextpc and registered inside each
  // sub-module on ren, keeping predictor read indices independent of pc_ifu.

  // When PcIsolation is enabled, pc[PcW-1] is excluded from every XOR fold and
  // placed explicitly in the tag MSB for exact User/Kernel domain matching.
  localparam int BtbHashTop = PcIsolation ? (PcW - 1) : PcW;
  function automatic logic [BtbEffTagLen-1:0] btb_tag_of(input logic [PcW-1:0] pc);
    automatic logic [PcW-1:0] pc_hash;
    automatic logic [BTB_TAG_LEN-1:0] folded;
    pc_hash = PcIsolation ? {1'b0, pc[PcW-2:0]} : pc;
    folded  = '0;
    for (int base = BTB_LEN + 1; base < BtbHashTop; base += BTB_TAG_LEN) begin
      folded ^= BTB_TAG_LEN'(pc_hash >> base);
    end
    if (PcIsolation) return BtbEffTagLen'({pc[PcW-1], folded});
    return BtbEffTagLen'(folded);
  endfunction

  logic [BTB_LEN-1:0] fbtb_raddr;
  logic [BtbEffTagLen-1:0] fbtb_rtag;
  assign fbtb_raddr = ifu_bpu.nextpc[BTB_LEN-1+1:1] ^ ifu_bpu.nextpc[2*BTB_LEN-1+1:BTB_LEN+1];
  assign fbtb_rtag  = btb_tag_of(ifu_bpu.nextpc);

  // ---------------- Direction predictor (pluggable) ----------------
  // The conditional-direction predictor is selected at elaboration time via
  // the `RAPT_BPU_DIRP_*` define (see rapt_config.svh). All flavors expose
  // the uniform port set in `rapt_bpu_dirp_if.svh`. BTB / RSB / training
  // logic is shared and lives in this wrapper.
  localparam int IttEntries = 32;
  localparam int IttIdxBits = $clog2(IttEntries);
  localparam int IttTagBits = 9;
  localparam int IttFoldBits = IttIdxBits + IttTagBits;
  localparam bit DualBranchCommit = rapt_pkg::CommitWidth >= 4;
  logic [IttFoldBits-1:0] itt_query_fold, itt_commit_fold;
  logic dirp_taken;
  logic dirp_update_mispred;
  logic [GHR_LEN-1:0] dirp_read_ghr;
  logic [PHR_LEN-1:0] dirp_read_phr;
  logic [GHR_LEN-1:0] unused_decode_ghr;
  logic [PHR_LEN-1:0] unused_decode_phr;
  logic [GHR_LEN-1:0] commit_prior_ghr;
  logic [PHR_LEN-1:0] commit_prior_phr;
  wire prior_cond_en = DualBranchCommit && cmu_bcast.prior_ben;
  rapt_predict_history #(
      .GhrBits(GHR_LEN),
      .FoldBits(IttFoldBits),
      .PhrBits(PHR_LEN)
  ) u_history (
      .clock(clock),
      .reset(reset),
      .clear((`RAPT_SFENCE_KEEP_STATE < 3 && cmu_bcast.fence_time)),
      .flush(cmu_bcast.flush_pipe && !preserve_fetch),
      .decode_recover(idu_bpu.history_recover),
      .execute_recover(execute_recover),
      .execute_ghr(execute_ghr),
      .execute_phr(execute_phr),
      .fetch_prior_valid(DualCond && ifu_bpu.prior_valid),
      .fetch_prior_pc_bit(ifu_bpu.prior_pc_bit),
      .decode_prior_valid(DualCond && idu_bpu.prior_valid),
      .decode_prior_pc_bit(idu_bpu.prior_pc_bit),
      .commit_prior_valid(prior_cond_en),
      .commit_prior_taken(cmu_bcast.prior_btaken),
      .commit_prior_pc_bit(cmu_bcast.prior_rpc[1]),
      .fetch_valid(ifu_bpu.history_valid),
      .fetch_taken(ifu_bpu.history_taken),
      .fetch_pc_bit(ifu_bpu.history_pc_bit),
      .decode_valid(idu_bpu.history_valid),
      .decode_taken(idu_bpu.history_taken),
      .decode_pc_bit(idu_bpu.history_pc_bit),
      .commit_valid(cmu_bcast.ben),
      .commit_taken(cmu_bcast.btaken),
      .commit_pc_bit(cmu_bcast.rpc[1]),
      .query_fold(itt_query_fold),
      .commit_fold(itt_commit_fold),
      .fetch_ghr(gshare),
      .fetch_phr(phr),
      .decode_ghr(unused_decode_ghr),
      .decode_phr(unused_decode_phr),
      .commit_ghr(rgshare),
      .commit_phr(rphr),
      .commit_prior_ghr(commit_prior_ghr),
      .commit_prior_phr(commit_prior_phr),
      .query_ghr(dirp_read_ghr),
      .query_phr(dirp_read_phr),
      .snapshot_ghr(snapshot_ghr),
      .snapshot_phr(snapshot_phr)
  );
  // The first of two shifts ejects the old MSB. The second ejects this bit
  // into rename's bounded history window for the older branch's checkpoint.
  assign idu_bpu.prior_ghr_msb = unused_decode_ghr[GHR_LEN-2];
  assign idu_bpu.prior_phr_msb = unused_decode_phr[PHR_LEN-2];
  // 2-entry deferred direction-predictor queue when two correctly-predicted
  // conditional branches retire in one cycle. Drains on idle commit cycles.
  localparam int DeferDirpDepth = 2;
  localparam int DeferDirpBits  = $clog2(DeferDirpDepth);
  typedef struct packed {
    logic [PcW-1:0] pc;
    logic [GHR_LEN-1:0] ghr;
    logic [PHR_LEN-1:0] phr;
    logic taken;
    rapt_pkg::tage_meta_t meta;
  } defer_dirp_t;
  logic defer_dirp_valid_q;
  defer_dirp_t defer_dirp_head;
  if (DualBranchCommit) begin : g_defer_dirp
    defer_dirp_t defer_q[DeferDirpDepth];
    logic [DeferDirpBits-1:0] defer_head_q, defer_tail_q;
    logic [DeferDirpBits:0] defer_count_q;
    wire defer_push = cmu_bcast.ben && prior_cond_en;
    wire defer_pop = !cmu_bcast.ben && !prior_cond_en && (defer_count_q != '0);
    wire defer_full = defer_count_q == (DeferDirpBits + 1)'(DeferDirpDepth);
    assign defer_dirp_valid_q = defer_count_q != '0;
    assign defer_dirp_head = defer_q[defer_head_q];
    always_ff @(posedge clock) begin
      if (reset || (`RAPT_SFENCE_KEEP_STATE < 3 && cmu_bcast.fence_time)) begin
        defer_head_q <= '0;
        defer_tail_q <= '0;
        defer_count_q <= '0;
      end else begin
        if (defer_push) begin
          defer_q[defer_tail_q] <= '{
              pc: cmu_bcast.prior_rpc,
              ghr: rgshare,
              phr: rphr,
              taken: cmu_bcast.prior_btaken,
              meta: cmu_bcast.prior_tage_meta
          };
          defer_tail_q <= defer_tail_q + DeferDirpBits'(1);
          if (defer_full) defer_head_q <= defer_head_q + DeferDirpBits'(1);
          else defer_count_q <= defer_count_q + (DeferDirpBits + 1)'(1);
        end else if (defer_pop) begin
          defer_head_q <= defer_head_q + DeferDirpBits'(1);
          defer_count_q <= defer_count_q - (DeferDirpBits + 1)'(1);
        end
      end
    end
  end else begin : g_no_defer_dirp
    assign defer_dirp_valid_q = 1'b0;
    assign defer_dirp_head = '0;
  end
  wire dirp_upd_en = cmu_bcast.ben || prior_cond_en || defer_dirp_valid_q;
  wire [PcW-1:0] dirp_upd_pc = cmu_bcast.ben ? rpc
      : prior_cond_en ? cmu_bcast.prior_rpc : defer_dirp_head.pc;
  wire [GHR_LEN-1:0] dirp_upd_ghr = cmu_bcast.ben ? commit_prior_ghr
      : prior_cond_en ? rgshare : defer_dirp_head.ghr;
  wire [PHR_LEN-1:0] dirp_upd_phr = cmu_bcast.ben ? commit_prior_phr
      : prior_cond_en ? rphr : defer_dirp_head.phr;
  wire dirp_upd_taken = cmu_bcast.ben ? rbtaken
      : prior_cond_en ? cmu_bcast.prior_btaken : defer_dirp_head.taken;
  wire rapt_pkg::tage_meta_t dirp_upd_meta = cmu_bcast.ben ? cmu_bcast.tage_meta
      : prior_cond_en ? cmu_bcast.prior_tage_meta : defer_dirp_head.meta;
  assign dirp_update_mispred = cmu_bcast.ben && (cmu_bcast.flush_pipe || cmu_bcast.bmispredict);
  // All DIRP flavors share an identical parameter list (XLEN, GHR_LEN,
  // PHR_LEN, DEPTH) and port set (`RAPT_BPU_DIRP_PORTS`), so the only
  // thing the `ifdef` switches is the module name. Keeps the parameter
  // map and port map authoritative in a single place.
`ifdef RAPT_BPU_DIRP_TAGE
`ifdef RAPT_FETCH_LOOKAHEAD
  wire [PcW-1:0] tage_aux_pc = DualCond ? ifu_bpu.aux_exact_pc : ifu_bpu.aux_pc;
`endif
`endif
  `RAPT_BPU_DIRP_MODULE #(
`ifdef RAPT_BPU_DIRP_TAGE
`ifdef RAPT_FETCH_LOOKAHEAD
      .PairRead(DualCond),
      .AuxPositions(!DualCond && rapt_pkg::DecodeWidth > 1 && !
      `RAPT_FETCH_RESPONSE_STAGE
                    ? 2 * (rapt_pkg::DecodeWidth - 1) : 0),
`endif
`endif
      .XLEN       (XLEN),
      .GHR_LEN    (GHR_LEN),
      .PHR_LEN    (PHR_LEN),
      .DEPTH      (PHT_SIZE),
      .PcIsolation(PcIsolation)
  ) u_dirp (
`ifdef RAPT_BPU_DIRP_TAGE
`ifdef RAPT_FETCH_LOOKAHEAD
      .aux_meta(ifu_bpu.aux_meta),
      .aux_pc(tage_aux_pc),
      .aux_position(ifu_bpu.aux_position),
      .request_aux_position(ifu_bpu.request_aux_position),
`else
      .aux_meta(ifu_bpu.aux_meta),
      .aux_pc(ifu_bpu.aux_pc),
      .aux_position('0),
      .request_aux_position('0),
`endif
      .hold_aux(ifu_bpu.hold_aux),
      .pair_pc(ifu_bpu.pair_pc),
      .first_pc_bit(ifu_bpu.first_pc[1]),
      .pair_meta(ifu_bpu.pair_meta),
      .pair_taken(ifu_bpu.pair_taken),
      .rd_meta(ifu_bpu.tage_meta),
      .update_meta(dirp_upd_meta),
      .aux_ghr(gshare),
      .aux_phr(phr),
      .aux_taken(dirp_aux_taken),
      .request_aux_taken(dirp_request_aux_taken),
`endif
      .clock         (clock),
      .reset         (reset),
      .ren           (ifu_bpu.pc_update),
      .raddr         (ifu_bpu.nextpc),
      .r_ghr         (dirp_read_ghr),
      .r_phr         (dirp_read_phr),
      .rd_taken      (dirp_taken),
      .update_en     (dirp_upd_en),
      .update_pc     (dirp_upd_pc),
      .update_ghr    (dirp_upd_ghr),
      .update_phr    (dirp_upd_phr),
      .update_taken  (dirp_upd_taken),
      .update_mispred(dirp_update_mispred),
      .init                ((`RAPT_SFENCE_KEEP_STATE < 3 && cmu_bcast.fence_time))
  );

`ifndef RAPT_BPU_DIRP_TAGE
  assign ifu_bpu.pair_meta = '0;
  assign ifu_bpu.pair_taken = 1'b0;
  assign ifu_bpu.tage_meta = '0;
  assign ifu_bpu.aux_meta = '0;
  assign dirp_aux_taken = 1'b0;
  assign dirp_request_aux_taken = 1'b0;
`endif

  // BTB (synchronous read, separate entry/type writes)
  logic [PcW-1:1] btb_rd_target;
  logic [1:0] btb_rd_type;
  logic btb_rd_tag_match;

  // BTB write source arbitration: commit-flush has priority over IDU train.
  // Commit-flush is rare and authoritative (carries true direction); IDU train
  // fires alongside an IDU early-resteer (static target derivable from imm).
  logic cmu_wen_entry, cmu_wen_type;
  logic [               1:0] cmu_wd_type;
  logic [          PcW-1:1] cmu_wd_full;
  logic [       BTB_LEN-1:0] cmu_waddr;
  logic [BtbEffTagLen-1:0] cmu_wd_tag;
  assign cmu_wen_entry = (cmu_bcast.flush_pipe || cmu_bcast.bmispredict)
      && (cmu_bcast.jen || cmu_bcast.jren || (cmu_bcast.ben && rbtaken));
  `RAPT_SVA_IMPLY(clock, reset, BPU_COMMIT_ENTRY_IS_CONTROL, cmu_wen_entry,
                  cmu_bcast.ben || cmu_bcast.jen || cmu_bcast.jren)
  assign cmu_wen_type  = cmu_bcast.jren || cmu_bcast.jen || (cmu_bcast.ben && rbtaken);
  // RETU identifies a return/coroutine target; IDU supplies RAS repair/training.
  assign cmu_wd_type   = cmu_bcast.ret ? RETU : cmu_bcast.jren ? INDR : cmu_bcast.jen ? DIRE : COND;
  assign cmu_wd_full   = cpc[PcW-1:1];
  assign cmu_waddr     = rbtb_idx;
  assign cmu_wd_tag    = rbtb_tag;

  // IDU training/invalidation pulse: derive matching index/tag from train_pc.
  logic                      idu_wen;
  logic                      idu_inv;
  logic [       BTB_LEN-1:0] idu_waddr;
  logic [BtbEffTagLen-1:0] idu_wd_tag;
  logic idu_wen_q;
  logic idu_inv_q;
  logic [PcW-1:1] idu_target_q;
  logic [1:0] idu_type_q;
  // Decode training follows its registered redirect. Store only the BTB key,
  // not another full PC, and let an older recovery cancel the pending write.
  assign idu_wen = idu_wen_q && !cmu_bcast.flush_pipe && !execute_recover;
  assign idu_inv = idu_inv_q && !cmu_bcast.flush_pipe && !execute_recover;
  always_ff @(posedge clock) begin
    idu_wen_q <= idu_bpu.train_en && !reset;
    idu_inv_q <= idu_bpu.invalidate_en && !reset;
    idu_waddr <= idu_bpu.train_pc[BTB_LEN:1] ^ idu_bpu.train_pc[2*BTB_LEN:BTB_LEN+1];
    idu_wd_tag <= btb_tag_of(idu_bpu.train_pc);
    idu_type_q <= idu_bpu.train_type;
  end

  // The composed frontend already stores this target in IDU's redirect
  // register on the training edge. Standalone users retain the local copy.
  if (SharedDecodeTarget) begin : g_shared_decode_target
    assign idu_target_q = decode_target_q;
  end else begin : g_local_decode_target
    always_ff @(posedge clock) idu_target_q <= idu_bpu.train_target[PcW-1:1];
  end

  // Final mux: priority = commit-flush entry write > IDU train > commit
  // type-only refresh. Rationale:
  //   - cmu_wen_entry only fires on commit-flush (true mispredict) -- must win;
  //     it carries authoritative target/type to replace a stale entry.
  //   - cmu_wen_type alone is just "refresh type of an existing matching
  //     entry" on every committed control op; the entry was allocated with
  //     the correct type, so dropping a refresh is a no-op.
  //   - IDU train carries fresh target/tag/type for a new (or aliased) entry;
  //     it should preempt the type-only refresh.
  logic wen_entry_mux, inv_entry_mux, wen_type_mux;
  logic [       BTB_LEN-1:0] waddr_mux;
  logic [          PcW-1:1] wd_target_mux;
  logic [BtbEffTagLen-1:0] wd_tag_mux;
  logic [               1:0] wd_type_mux;
  logic                      idu_grant;
  logic                      idu_inv_grant;
  assign idu_grant     = idu_wen && !cmu_wen_entry;
  assign idu_inv_grant = idu_inv && !cmu_wen_entry;
  assign wen_entry_mux = cmu_wen_entry || idu_grant;
  assign inv_entry_mux = idu_inv_grant;
  assign wen_type_mux  = (cmu_wen_type && !idu_inv_grant) || idu_grant;
  // idu_grant / idu_inv_grant already exclude a commit entry write.
  assign waddr_mux     = (idu_grant || idu_inv_grant) ? idu_waddr : cmu_waddr;
  assign wd_target_mux = cmu_wen_entry ? cmu_wd_full : idu_target_q;
  assign wd_tag_mux    = (idu_grant || idu_inv_grant) ? idu_wd_tag : cmu_wd_tag;
  assign wd_type_mux   = idu_grant ? idu_type_q : cmu_wd_type;

  rapt_bpu_btb #(
      .DEPTH(BTB_SIZE / BTB_WAYS),
      .WAYS(BTB_WAYS),
      .TAG_LEN(BtbEffTagLen),
      .XLEN(XLEN)
  ) u_btb (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .ren(ifu_bpu.pc_update),
      .raddr(fbtb_raddr),
      .rtag(fbtb_rtag),
      .rd_target(btb_rd_target),
      .rd_type(btb_rd_type),
      .rd_tag_match(btb_rd_tag_match),
      // JALR entry creation: write target+tag+valid on JALR flush (bug fix: baseline
      // only wrote entries for JAL and taken-branches, leaving JALR without BTB entries)
      .wen_entry(wen_entry_mux),
      .inv_entry(inv_entry_mux),
      .waddr(waddr_mux),
      .wd_target(wd_target_mux),
      .wd_tag(wd_tag_mux),
      .wen_type(wen_type_mux),
      .wd_type(wd_type_mux),
      .init((`RAPT_SFENCE_KEEP_STATE < 3 && cmu_bcast.fence_time))
  );

  // --- Lightweight 32-entry Indirect Target Table (ITT) ---
  // Context-indexed by PC ^ GHR so multi-target switch/vtable JALRs predict
  // accurately without bloating BTB. Synchronous read matches BTB timing.
  localparam int IttEffTagBits = IttTagBits + int'(PcIsolation);
  logic [IttEntries-1:0] itt_valid;
  logic itt_rd_valid_q;
  logic [IttEffTagBits-1:0] itt_rd_tag_q, itt_rtag_q;
  logic repeat_hit_q;
  logic [PcW-1:1] repeat_target_q;
  wire itt_rd_hit = itt_rd_valid_q && itt_rd_tag_q == itt_rtag_q;
  logic [PcW-1:1] itt_rd_target_q;
  // Sample the same post-event context as TAGE. A redirect or a conditional
  // in the preceding packet can change that context on this lookup edge.
  wire [IttIdxBits-1:0] itt_ridx = ifu_bpu.nextpc[IttIdxBits:1] ^ itt_query_fold[IttIdxBits-1:0];
  wire [IttTagBits-1:0] itt_rtag_hash = ifu_bpu.nextpc[IttIdxBits+IttTagBits:IttIdxBits+1]
      ^ itt_query_fold[IttFoldBits-1:IttIdxBits];
  wire [IttEffTagBits-1:0] itt_rtag = PcIsolation
      ? IttEffTagBits'({ifu_bpu.nextpc[PcW-1], itt_rtag_hash})
      : IttEffTagBits'(itt_rtag_hash);
  wire [IttIdxBits-1:0] itt_widx = rpc[IttIdxBits:1] ^ itt_commit_fold[IttIdxBits-1:0];
  wire [IttTagBits-1:0] itt_wtag_hash = rpc[IttIdxBits+IttTagBits:IttIdxBits+1]
      ^ itt_commit_fold[IttFoldBits-1:IttIdxBits];
  wire [IttEffTagBits-1:0] itt_wtag = PcIsolation
      ? IttEffTagBits'({rpc[PcW-1], itt_wtag_hash})
      : IttEffTagBits'(itt_wtag_hash);
  wire bpu_clear = (`RAPT_SFENCE_KEEP_STATE < 3 && cmu_bcast.fence_time);
  // A dispatch loop can walk equally spaced code addresses while its branch
  // history stays constant. Track the most recently retired indirect site.
  // After two equal nonzero strides, write the extrapolated target into the
  // retiring context's ITT entry. The fetch lookup and BTB fallback are shared
  // with ordinary last-target prediction.
  // Adjacent code pages can belong to the same dispatch sequence. Limit
  // extrapolation to a 64 KiB region to bound the commit-side subtractor.
  localparam int TargetOffsetBits = 16;
  logic stream_valid, stream_expected_valid, stream_repeated;
  // Long runs of one target (e.g. a comparator callback) span many GHR
  // contexts. Reuse the stride predictor's last site and target across them.
  // Snapshot both with the BTB lookup so a held prediction stays coherent.
  logic [PcW-1:1] stream_pc;
  logic [PcW-1:1] stream_last;
  logic [TargetOffsetBits-1:1] stream_expected;
  wire same_site = stream_valid && stream_pc == rpc[PcW-1:1];
  wire same_stream = same_site
      && stream_last[PcW-1:TargetOffsetBits] == cpc[PcW-1:TargetOffsetBits];
  // Use halfword offsets. The two high bits of 2 * current - previous
  // detect overflow and underflow, so extrapolation cannot wrap within the region.
  wire [TargetOffsetBits:0] next_offset = {1'b0, cpc[TargetOffsetBits-1:1], 1'b0}
      - (TargetOffsetBits + 1)'(stream_last[TargetOffsetBits-1:1]);
  wire step_valid = same_stream && next_offset[TargetOffsetBits:TargetOffsetBits-1] == '0
      && cpc[TargetOffsetBits-1:1] != stream_last[TargetOffsetBits-1:1];
  wire stride_repeated = step_valid && stream_expected_valid
      && cpc[TargetOffsetBits-1:1] == stream_expected;
  wire [TargetOffsetBits-1:1] target_offset = stride_repeated ? next_offset[TargetOffsetBits-2:0]
      : cpc[TargetOffsetBits-1:1];

  // A lookup samples the pre-training entry, even when this edge trains
  // the same indirect site. Keep validity resettable outside the payload.
  wire itt_train = cmu_bcast.jren && !cmu_bcast.ret
      && (cmu_bcast.flush_pipe || cmu_bcast.bmispredict || stride_repeated);
  rapt_bpu_read_first #(
      .AddrBits(IttIdxBits),
      .DataBits(IttEffTagBits + PcW - 1)
  ) u_itt (
      .sram_ctrl_i,
      .clock,
      .ren(ifu_bpu.pc_update && !reset && !bpu_clear),
      .raddr(itt_ridx),
      .rdata({itt_rd_tag_q, itt_rd_target_q}),
      .wen(itt_train && !reset && !bpu_clear),
      .waddr(itt_widx),
      .wdata({itt_wtag, cpc[PcW-1:TargetOffsetBits], target_offset})
  );

  always_ff @(posedge clock) begin
    if (reset || bpu_clear) begin
      itt_valid <= '0;
      itt_rd_valid_q <= 1'b0;
      repeat_hit_q <= 1'b0;
      stream_valid <= 1'b0;
      stream_repeated <= 1'b0;
      stream_expected_valid <= 1'b0;
    end else begin
      if (ifu_bpu.pc_update) begin
        repeat_hit_q <= stream_repeated && stream_pc == ifu_bpu.nextpc[PcW-1:1];
        repeat_target_q <= stream_last;
        itt_rd_valid_q <= itt_valid[itt_ridx];
        itt_rtag_q <= itt_rtag;
      end
      // A mispredicted jump is last in its commit group. On a correct
      // prediction younger instructions may retire too, so cpc is then the
      // group successor. Only advance a known stride when cpc confirms it.
      if (itt_train) begin
        stream_valid <= 1'b1;
        stream_repeated <= same_stream && stream_last == cpc[PcW-1:1];
        stream_pc <= rpc[PcW-1:1];
        stream_last <= cpc[PcW-1:1];
        stream_expected <= next_offset[TargetOffsetBits-2:0];
        stream_expected_valid <= step_valid;
        itt_valid[itt_widx] <= 1'b1;
      end else if (cmu_bcast.jren && !cmu_bcast.ret && same_site && !stream_expected_valid)
        stream_repeated <= 1'b1;
    end
  end

  // --- Checkpointed 32-entry Loop Predictor (4 active speculative slots) ---
  // Tracks backward conditional loop trip counts at commit, with synchronous
  // fetch lookup and exact 3-tier speculative rollback across decode_recover,
  // execute_recover (matched by snapshot_ghr ^ 1), and non-preserved flush.
  localparam int                     LoopEntries    = 32;
  localparam int                     LoopIdxBits    = $clog2(LoopEntries);
  localparam int                     LoopTagBits    = 10;
  localparam int                     LoopEffTagBits = LoopTagBits + int'(PcIsolation);
  localparam int                     LoopCntBits    = 10;
  localparam logic [LoopCntBits-1:0] MinLoopTrip    = 8;
  localparam int                     ActiveLoops    = 4;
  localparam int                     ActBits        = $clog2(ActiveLoops);
  localparam int                     F2dDepth       = 16;
  localparam int                     F2dBits        = $clog2(F2dDepth);
  localparam int                     CkptDepth      = 16;
  localparam int                     CkptBits       = $clog2(CkptDepth);

  logic [LoopEntries-1:0] lp_valid;
  logic [LoopEffTagBits-1:0] lp_tag[LoopEntries];
  logic [LoopCntBits-1:0] lp_trip[LoopEntries];
  logic [1:0] lp_conf[LoopEntries];
  logic [LoopCntBits-1:0] lp_arch_iter[LoopEntries];

  logic [LoopIdxBits-1:0] lp_rd_idx_q;
  logic lp_rd_valid_q;
  logic [LoopEffTagBits-1:0] lp_rd_tag_q, lp_query_tag_q;
  wire lp_rd_match = lp_rd_valid_q && lp_rd_tag_q == lp_query_tag_q;
  logic [1:0] lp_rd_conf_q;
  logic [LoopCntBits-1:0] lp_rd_trip_q;
  logic [LoopCntBits-1:0] lp_rd_arch_q;

  logic [ActiveLoops-1:0] act_valid;
  logic [LoopIdxBits-1:0] act_idx[ActiveLoops];
  logic [ActBits-1:0] act_rr_ptr;
  logic [LoopCntBits-1:0] fetch_iter[ActiveLoops];
  logic [LoopCntBits-1:0] decode_iter[ActiveLoops];

  logic [F2dDepth-1:0] f2d_has_loop;
  logic [ActBits-1:0] f2d_slot[F2dDepth];
  logic [F2dBits-1:0] f2d_head, f2d_tail;
  logic [F2dBits:0] f2d_count;

  logic [CkptDepth-1:0] ckpt_valid;
  logic [15:0] ckpt_ghr[CkptDepth];
  logic [LoopCntBits-1:0] ckpt_iter[CkptDepth][ActiveLoops];
  logic [CkptDepth-1:0] ckpt_has_loop;
  logic [ActBits-1:0] ckpt_slot[CkptDepth];
  logic [LoopCntBits-1:0] ckpt_iter_before[CkptDepth];
  logic [CkptBits-1:0] ckpt_wptr;

  wire [LoopIdxBits-1:0] lp_ridx = ifu_bpu.nextpc[LoopIdxBits:1]
      ^ ifu_bpu.nextpc[2*LoopIdxBits:LoopIdxBits+1];
  wire [LoopTagBits-1:0] lp_rtag_low = ifu_bpu.nextpc[LoopIdxBits+LoopTagBits:LoopIdxBits+1];
  wire [LoopEffTagBits-1:0] lp_rtag = PcIsolation
      ? LoopEffTagBits'({ifu_bpu.nextpc[PcW-1], lp_rtag_low})
      : LoopEffTagBits'(lp_rtag_low);
  wire [LoopIdxBits-1:0] lp_widx = rpc[LoopIdxBits:1] ^ rpc[2*LoopIdxBits:LoopIdxBits+1];
  wire [LoopTagBits-1:0] lp_wtag_low = rpc[LoopIdxBits+LoopTagBits:LoopIdxBits+1];
  wire [LoopEffTagBits-1:0] lp_wtag = PcIsolation
      ? LoopEffTagBits'({rpc[PcW-1], lp_wtag_low})
      : LoopEffTagBits'(lp_wtag_low);
  wire lp_is_backward = (!PcIsolation || (cpc[PcW-1] == rpc[PcW-1])) && (cpc < rpc);
  wire lp_fetch_hit_primary = btb_rd_tag_match && (btb_rd_type == COND) && lp_rd_match;

  wire lp_full_flush = cmu_bcast.flush_pipe && !preserve_fetch;
  logic lp_fetch_pc_hi_q, lp_hist_pc_hi;
`ifdef RAPT_FETCH_LOOKAHEAD
  assign lp_hist_pc_hi = ifu_bpu.aux_pc[PcW-1];
`else
  assign lp_hist_pc_hi = lp_fetch_pc_hi_q;
`endif
  // A known loop keeps its iteration prediction and checkpoint on its own
  // edge. A paired fetch then contributes a dummy older F2D record and a
  // normal younger record; both still advance GHR and PHR in program order.
`ifdef RAPT_BPU_DIRP_TAGE
`ifdef RAPT_FETCH_LOOKAHEAD
  wire [LoopIdxBits-1:0] first_idx = ifu_bpu.first_pc[LoopIdxBits:1]
      ^ ifu_bpu.first_pc[2*LoopIdxBits:LoopIdxBits+1];
  wire [LoopIdxBits-1:0] pair_idx = ifu_bpu.pair_pc[LoopIdxBits:1]
      ^ ifu_bpu.pair_pc[2*LoopIdxBits:LoopIdxBits+1];
  assign ifu_bpu.pair_ok = DualCond && !lp_valid[first_idx] && !lp_valid[pair_idx]
      && f2d_count < (F2dBits+1)'(F2dDepth-3);
`else
  assign ifu_bpu.pair_ok = 1'b0;
`endif
`else
  assign ifu_bpu.pair_ok = 1'b0;
`endif
  logic lp_prior_q;
  logic lp_upd_valid_q, lp_upd_taken_q, lp_upd_pc_hi_q;
  logic [LoopTagBits+LoopIdxBits:1] lp_upd_pc_q;
  always_ff @(posedge clock) begin
    if (reset || bpu_clear) lp_fetch_pc_hi_q <= 1'b0;
    else if (ifu_bpu.pc_update) lp_fetch_pc_hi_q <= ifu_bpu.nextpc[PcW-1];
    lp_prior_q <= DualCond && ifu_bpu.prior_valid;
    lp_upd_valid_q <= ifu_bpu.history_valid;
    if (reset || bpu_clear || lp_full_flush || execute_recover || idu_bpu.history_recover)
      lp_upd_valid_q <= 1'b0;
    lp_upd_taken_q <= ifu_bpu.history_taken;
    lp_upd_pc_q <= ifu_bpu.history_pc[LoopTagBits+LoopIdxBits:1];
    lp_upd_pc_hi_q <= lp_hist_pc_hi;
  end
  // The queued PC identifies the consumed branch, including auxiliary predictions.
  wire [LoopIdxBits-1:0] lp_upd_idx = lp_upd_pc_q[LoopIdxBits:1]
      ^ lp_upd_pc_q[2*LoopIdxBits:LoopIdxBits+1];
  wire [LoopTagBits-1:0] lp_upd_tag_low = lp_upd_pc_q[LoopTagBits+LoopIdxBits:LoopIdxBits+1];
  wire [LoopEffTagBits-1:0] lp_upd_tag = PcIsolation
      ? LoopEffTagBits'({lp_upd_pc_hi_q, lp_upd_tag_low})
      : LoopEffTagBits'(lp_upd_tag_low);
  wire lp_upd_hit = !lp_prior_q && lp_valid[lp_upd_idx] && (lp_tag[lp_upd_idx] == lp_upd_tag);

  logic lp_upd_act_hit;
  logic [ActBits-1:0] lp_upd_act_slot;
  always_comb begin
    lp_upd_act_hit = 1'b0;
    lp_upd_act_slot = '0;
    for (int a = 0; a < ActiveLoops; a++) begin
      if (act_valid[a] && (act_idx[a] == lp_upd_idx)) begin
        lp_upd_act_hit = 1'b1;
        lp_upd_act_slot = ActBits'(a);
      end
    end
  end

  wire lp_push = lp_upd_valid_q && f2d_count < (F2dBits + 1)'(F2dDepth) - (F2dBits + 1)'(lp_prior_q);
  wire [ActBits-1:0] lp_push_slot = lp_upd_act_hit ? lp_upd_act_slot : act_rr_ptr;
  wire [LoopCntBits-1:0] lp_push_base = lp_upd_act_hit
      ? fetch_iter[lp_upd_act_slot] : lp_arch_iter[lp_upd_idx];
  function automatic logic [LoopCntBits-1:0] advance_iter(input logic [LoopCntBits-1:0] count,
                                                          input logic taken);
    return !taken ? '0 : (&count ? count : count + LoopCntBits'(1));
  endfunction
  wire [LoopCntBits-1:0] lp_push_iter = advance_iter(lp_push_base, lp_upd_taken_q);
  wire lp_push_loop = lp_push && lp_upd_hit;
  logic lp_act_hit;
  logic [ActBits-1:0] lp_act_slot;
  logic [LoopCntBits-1:0] lp_cur_iter;
  always_comb begin
    lp_act_hit = 1'b0;
    lp_act_slot = '0;
    for (int a = 0; a < ActiveLoops; a++) begin
      if (act_valid[a] && (act_idx[a] == lp_rd_idx_q)) begin
        lp_act_hit = 1'b1;
        lp_act_slot = ActBits'(a);
      end
    end
    if (lp_push_loop && lp_upd_idx == lp_rd_idx_q) lp_cur_iter = lp_push_iter;
    else lp_cur_iter = lp_act_hit ? fetch_iter[lp_act_slot] : lp_rd_arch_q;
  end

  // Require three matching trip counts before overriding the direction table.
  wire lp_override = lp_rd_match && (lp_rd_conf_q == 2'd3) && (lp_rd_trip_q >= MinLoopTrip);
  wire lp_pred_taken = (lp_cur_iter != lp_rd_trip_q);
  wire cond_taken = lp_override ? lp_pred_taken : dirp_taken;

`ifdef RAPT_FETCH_LOOKAHEAD
  // The positional TAGE port receives the packet base and a zero-based
  // halfword position. The loop table is trained with the branch's own PC.
  logic [LoopTagBits+LoopIdxBits:1] lp_aux_pc;
  if (!`RAPT_FETCH_RESPONSE_STAGE && rapt_pkg::DecodeWidth > 1) begin : g_positional_loop
    assign lp_aux_pc = ifu_bpu.aux_pc[LoopTagBits+LoopIdxBits:1]
        + (LoopTagBits + LoopIdxBits)'(ifu_bpu.aux_position) + 1'b1;
  end else begin : g_exact_loop
    assign lp_aux_pc = ifu_bpu.aux_pc[LoopTagBits+LoopIdxBits:1];
  end
  wire [LoopIdxBits-1:0] lp_aux_idx = lp_aux_pc[LoopIdxBits:1]
      ^ lp_aux_pc[2*LoopIdxBits:LoopIdxBits+1];
  wire [LoopTagBits-1:0] lp_aux_tag_low = lp_aux_pc[LoopTagBits+LoopIdxBits:LoopIdxBits+1];
  wire [LoopEffTagBits-1:0] lp_aux_tag = PcIsolation
      ? LoopEffTagBits'({ifu_bpu.aux_pc[PcW-1], lp_aux_tag_low})
      : LoopEffTagBits'(lp_aux_tag_low);
  logic [LoopCntBits-1:0] lp_aux_cur_iter;
  if (FullAuxLoopPred) begin : g_full_aux_loop
    wire lp_aux_match = lp_valid[lp_aux_idx] && (lp_tag[lp_aux_idx] == lp_aux_tag);
    logic lp_aux_act_hit;
    logic [ActBits-1:0] lp_aux_act_slot;
    always_comb begin
      lp_aux_act_hit = 1'b0;
      lp_aux_act_slot = '0;
      for (int a = 0; a < ActiveLoops; a++) begin
        if (act_valid[a] && (act_idx[a] == lp_aux_idx)) begin
          lp_aux_act_hit = 1'b1;
          lp_aux_act_slot = ActBits'(a);
        end
      end
      if (lp_push_loop && lp_upd_idx == lp_aux_idx) lp_aux_cur_iter = lp_push_iter;
      else
        lp_aux_cur_iter = lp_aux_act_hit ? fetch_iter[lp_aux_act_slot] : lp_arch_iter[lp_aux_idx];
    end
    assign lp_aux_override = lp_aux_match
        && (lp_conf[lp_aux_idx] == 2'd3) && (lp_trip[lp_aux_idx] >= MinLoopTrip);
    assign lp_aux_pred_taken = (lp_aux_cur_iter != lp_trip[lp_aux_idx]);
  end else begin : g_active_aux_loop
    logic [ActiveLoops-1:0] act_aux_ready, act_aux_pred_taken;
    logic [LoopEffTagBits-1:0] act_aux_tag[ActiveLoops];
    logic [LoopCntBits-1:0] act_aux_iter[ActiveLoops];
    for (genvar a = 0; a < ActiveLoops; a++) begin : g_slot
      wire [LoopIdxBits-1:0] slot_idx = act_idx[a];
      wire [LoopCntBits-1:0] slot_iter = (lp_push_loop && lp_upd_idx == slot_idx)
          ? lp_push_iter : fetch_iter[a];
      assign act_aux_ready[a] = act_valid[a] && lp_valid[slot_idx]
          && (lp_conf[slot_idx] == 2'd3) && (lp_trip[slot_idx] >= MinLoopTrip);
      assign act_aux_tag[a] = lp_tag[slot_idx];
      assign act_aux_iter[a] = slot_iter;
      assign act_aux_pred_taken[a] = (slot_iter != lp_trip[slot_idx]);
    end
    wire push_aux_ready = lp_push_loop && (lp_conf[lp_upd_idx] == 2'd3)
        && (lp_trip[lp_upd_idx] >= MinLoopTrip);
    wire push_aux_pred_taken = (lp_push_iter != lp_trip[lp_upd_idx]);
    always_comb begin
      lp_aux_override = 1'b0;
      lp_aux_pred_taken = 1'b0;
      lp_aux_cur_iter = '0;
      for (int a = 0; a < ActiveLoops; a++) begin
        if (act_valid[a] && (act_idx[a] == lp_aux_idx) && (act_aux_tag[a] == lp_aux_tag)) begin
          lp_aux_cur_iter = act_aux_iter[a];
          if (act_aux_ready[a]) begin
            lp_aux_override = 1'b1;
            lp_aux_pred_taken = act_aux_pred_taken[a];
          end
        end
      end
      if (lp_push_loop && (lp_upd_idx == lp_aux_idx) && (lp_upd_tag == lp_aux_tag)) begin
        lp_aux_cur_iter = lp_push_iter;
        if (push_aux_ready) begin
          lp_aux_override = 1'b1;
          lp_aux_pred_taken = push_aux_pred_taken;
        end
      end
    end
  end
`endif

  // Ordered dual-branch commit update helper for the loop predictor.
  typedef struct packed {
    logic valid;
    logic [LoopEffTagBits-1:0] tag;
    logic [LoopCntBits-1:0] trip;
    logic [1:0] conf;
    logic [LoopCntBits-1:0] arch_iter;
  } lp_commit_state_t;

  function automatic lp_commit_state_t lp_step_commit(input lp_commit_state_t cur,
                                                      input logic [LoopEffTagBits-1:0] wtag,
                                                      input logic taken_i, input logic is_backward);
    lp_commit_state_t nxt;
    nxt = cur;
    if (cur.valid && (cur.tag == wtag)) begin
      if (taken_i) begin
        nxt.arch_iter = (cur.arch_iter == '1) ? cur.arch_iter : (cur.arch_iter + LoopCntBits'(1));
      end else begin
        nxt.arch_iter = '0;
        if (cur.arch_iter >= LoopCntBits'(2)) begin
          if (cur.trip == cur.arch_iter) begin
            nxt.conf = (cur.conf == 2'd3) ? 2'd3 : (cur.conf + 2'd1);
          end else begin
            nxt.trip = cur.arch_iter;
            nxt.conf = 2'd1;
          end
        end else begin
          nxt.conf = 2'd0;
        end
      end
    end else if (taken_i && is_backward) begin
      nxt.valid = 1'b1;
      nxt.tag = wtag;
      nxt.trip = '0;
      nxt.conf = 2'd0;
      nxt.arch_iter = LoopCntBits'(1);
    end
    return nxt;
  endfunction

  wire [LoopIdxBits-1:0] lp_widx0 = cmu_bcast.prior_rpc[LoopIdxBits:1]
      ^ cmu_bcast.prior_rpc[2*LoopIdxBits:LoopIdxBits+1];
  wire [LoopTagBits-1:0] lp_wtag0_low = cmu_bcast.prior_rpc[LoopIdxBits+LoopTagBits:LoopIdxBits+1];
  wire [LoopEffTagBits-1:0] lp_wtag0 = PcIsolation
      ? LoopEffTagBits'({cmu_bcast.prior_rpc[PcW-1], lp_wtag0_low})
      : LoopEffTagBits'(lp_wtag0_low);
  wire lp_is_backward0 = (!PcIsolation
      || (cmu_bcast.prior_cpc[PcW-1] == cmu_bcast.prior_rpc[PcW-1]))
      && (cmu_bcast.prior_cpc < cmu_bcast.prior_rpc);

  lp_commit_state_t lp_cur0, lp_next0, lp_cur1, lp_next1;
  always_comb begin
    lp_cur0 = '{
        valid: lp_valid[lp_widx0],
        tag: lp_tag[lp_widx0],
        trip: lp_trip[lp_widx0],
        conf: lp_conf[lp_widx0],
        arch_iter: lp_arch_iter[lp_widx0]
    };
    lp_next0 = prior_cond_en
        ? lp_step_commit(lp_cur0, lp_wtag0, cmu_bcast.prior_btaken, lp_is_backward0) : lp_cur0;
    lp_cur1 = (prior_cond_en && (lp_widx == lp_widx0)) ? lp_next0 : '{
        valid: lp_valid[lp_widx],
        tag: lp_tag[lp_widx],
        trip: lp_trip[lp_widx],
        conf: lp_conf[lp_widx],
        arch_iter: lp_arch_iter[lp_widx]
    };
    lp_next1 = cmu_bcast.ben
        ? lp_step_commit(lp_cur1, lp_wtag, rbtaken, lp_is_backward) : lp_cur1;
  end

  // Combinational next decode_iter (used for checkpoint write and decode_recover)
  logic [LoopCntBits-1:0] decode_iter_next[ActiveLoops];
  wire f2d_empty = f2d_count == '0;
  wire dual_pop = DualCond && idu_bpu.prior_valid;
  wire [F2dBits-1:0] pop_index = f2d_head + F2dBits'(dual_pop);
  wire [F2dBits-1:0] push_index = f2d_tail + F2dBits'(lp_prior_q);
  wire bypass_pop = f2d_count == (F2dBits+1)'(dual_pop);
  wire f2d_pop_valid = idu_bpu.history_valid && (!bypass_pop || (lp_push && (!dual_pop || !f2d_empty || lp_prior_q)));
  wire f2d_pop_has_loop = f2d_pop_valid && (bypass_pop ? lp_upd_hit : f2d_has_loop[pop_index]);
  wire [ActBits-1:0] f2d_pop_slot = bypass_pop ? lp_push_slot : f2d_slot[pop_index];
  wire allocate_active = lp_push_loop && !lp_upd_act_hit;
  wire [LoopCntBits-1:0] pop_iter_before = (f2d_empty && allocate_active)
      ? lp_push_base : decode_iter[f2d_pop_slot];
  always_comb begin
    for (int a = 0; a < ActiveLoops; a++) decode_iter_next[a] = decode_iter[a];
    if (f2d_pop_has_loop)
      decode_iter_next[f2d_pop_slot] = advance_iter(pop_iter_before, idu_bpu.history_taken);
  end

  logic [CkptDepth-1:0] ckpt_pair, ckpt_older_bit;
  // Match execute_recover against checkpoint table (newest match wins)
  wire [15:0] exec_match_ghr = {execute_ghr[15:1], !execute_ghr[0]};
  logic exec_ckpt_hit;
  logic [CkptBits-1:0] exec_ckpt_idx;
  always_comb begin
    exec_ckpt_hit = 1'b0;
    exec_ckpt_idx = '0;
    for (int k = 0; k < CkptDepth; k++) begin
      automatic logic [CkptBits-1:0] idx = ckpt_wptr - CkptBits'(1) - CkptBits'(k);
      if (!exec_ckpt_hit && ckpt_valid[idx] && (ckpt_ghr[idx] == exec_match_ghr
          || (DualCond && ckpt_pair[idx] && {ckpt_older_bit[idx],ckpt_ghr[idx][15:1]} == exec_match_ghr))) begin
        exec_ckpt_hit = 1'b1;
        exec_ckpt_idx = idx;
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset || bpu_clear) begin
      lp_valid <= '0;
      lp_rd_idx_q <= '0;
      lp_rd_valid_q <= 1'b0;
      lp_rd_conf_q <= '0;
      lp_rd_trip_q <= '0;
      lp_rd_arch_q <= '0;
      act_valid <= '0;
      act_rr_ptr <= '0;
      f2d_head <= '0;
      f2d_tail <= '0;
      f2d_count <= '0;
      ckpt_valid <= '0;
      ckpt_wptr <= '0;
      for (int a = 0; a < ActiveLoops; a++) begin
        act_idx[a] <= '0;
        fetch_iter[a] <= '0;
        decode_iter[a] <= '0;
      end
    end else begin
      // Capture both tags with the pre-training row. Compare on the output
      // side of the synchronous lookup, off the predicted successor path.
      if (ifu_bpu.pc_update) begin
        lp_rd_idx_q <= lp_ridx;
        lp_rd_valid_q <= lp_valid[lp_ridx];
        lp_rd_tag_q <= lp_tag[lp_ridx];
        lp_query_tag_q <= lp_rtag;
        lp_rd_conf_q <= lp_conf[lp_ridx];
        lp_rd_trip_q <= lp_trip[lp_ridx];
        lp_rd_arch_q <= lp_arch_iter[lp_ridx];
      end

      // Commit training (authoritative architectural loop state)
      if (prior_cond_en && (!cmu_bcast.ben || (lp_widx0 != lp_widx))) begin
        lp_valid[lp_widx0] <= lp_next0.valid;
        lp_tag[lp_widx0] <= lp_next0.tag;
        lp_trip[lp_widx0] <= lp_next0.trip;
        lp_conf[lp_widx0] <= lp_next0.conf;
        lp_arch_iter[lp_widx0] <= lp_next0.arch_iter;
      end
      if (cmu_bcast.ben) begin
        lp_valid[lp_widx] <= lp_next1.valid;
        lp_tag[lp_widx] <= lp_next1.tag;
        lp_trip[lp_widx] <= lp_next1.trip;
        lp_conf[lp_widx] <= lp_next1.conf;
        lp_arch_iter[lp_widx] <= lp_next1.arch_iter;
      end

      // Speculative state & checkpoint rollback
      if (lp_full_flush) begin
        f2d_head <= '0;
        f2d_tail <= '0;
        f2d_count <= '0;
        ckpt_valid <= '0;
        for (int a = 0; a < ActiveLoops; a++) begin
          automatic
          logic [LoopCntBits-1:0]
          arch_v =
              (cmu_bcast.ben && act_idx[a] == lp_widx) ? lp_next1.arch_iter
              : (prior_cond_en && act_idx[a] == lp_widx0) ? lp_next0.arch_iter
              : lp_arch_iter[act_idx[a]];
          fetch_iter[a] <= arch_v;
          decode_iter[a] <= arch_v;
        end
      end else if (execute_recover) begin
        f2d_head <= '0;
        f2d_tail <= '0;
        f2d_count <= '0;
        if (exec_ckpt_hit) begin
          for (int a = 0; a < ActiveLoops; a++) begin
            automatic logic [LoopCntBits-1:0] rval = ckpt_iter[exec_ckpt_idx][a];
            if (ckpt_has_loop[exec_ckpt_idx] && (ActBits'(a) == ckpt_slot[exec_ckpt_idx])) begin
              rval = execute_ghr[0]
                  ? ((ckpt_iter_before[exec_ckpt_idx] == '1)
                      ? ckpt_iter_before[exec_ckpt_idx]
                      : (ckpt_iter_before[exec_ckpt_idx] + LoopCntBits'(1)))
                  : '0;
            end
            fetch_iter[a] <= rval;
            decode_iter[a] <= rval;
          end
        end else begin
          for (int a = 0; a < ActiveLoops; a++) begin
            automatic
            logic [LoopCntBits-1:0]
            arch_v =
                (cmu_bcast.ben && act_idx[a] == lp_widx) ? lp_next1.arch_iter
                : (prior_cond_en && act_idx[a] == lp_widx0) ? lp_next0.arch_iter
                : lp_arch_iter[act_idx[a]];
            fetch_iter[a] <= arch_v;
            decode_iter[a] <= arch_v;
          end
        end
      end else if (idu_bpu.history_recover) begin
        if (f2d_empty && f2d_pop_has_loop && allocate_active) begin
          act_valid[lp_push_slot] <= 1'b1;
          act_idx[lp_push_slot] <= lp_upd_idx;
          act_rr_ptr <= act_rr_ptr + ActBits'(1);
        end
        f2d_head <= '0;
        f2d_tail <= '0;
        f2d_count <= '0;
        for (int a = 0; a < ActiveLoops; a++) begin
          decode_iter[a] <= decode_iter_next[a];
          fetch_iter[a] <= decode_iter_next[a];
        end
        if (idu_bpu.history_valid) begin
          ckpt_valid[ckpt_wptr] <= 1'b1;
          ckpt_ghr[ckpt_wptr] <= snapshot_ghr[15:0];
          for (int a = 0; a < ActiveLoops; a++) ckpt_iter[ckpt_wptr][a] <= decode_iter_next[a];
          ckpt_has_loop[ckpt_wptr] <= f2d_pop_has_loop;
          ckpt_slot[ckpt_wptr] <= f2d_pop_slot;
          ckpt_iter_before[ckpt_wptr] <= pop_iter_before;
          ckpt_wptr <= ckpt_wptr + CkptBits'(1);
          ckpt_pair[ckpt_wptr] <= dual_pop;
          ckpt_older_bit[ckpt_wptr] <= snapshot_ghr[16];
        end
      end else begin
        automatic logic pop_en = f2d_pop_valid;
        if (pop_en) begin
          f2d_head <= pop_index + F2dBits'(1);
          for (int a = 0; a < ActiveLoops; a++) decode_iter[a] <= decode_iter_next[a];
        end
        if (lp_push) begin
          if (lp_prior_q) f2d_has_loop[f2d_tail] <= 1'b0;
          f2d_has_loop[push_index] <= lp_upd_hit;
          f2d_slot[push_index] <= lp_push_slot;
          f2d_tail <= push_index + F2dBits'(1);
          if (lp_upd_hit) begin
            if (!lp_upd_act_hit) begin
              act_valid[lp_push_slot] <= 1'b1;
              act_idx[lp_push_slot] <= lp_upd_idx;
              if (!(f2d_empty && pop_en)) decode_iter[lp_push_slot] <= lp_push_base;
              act_rr_ptr <= act_rr_ptr + ActBits'(1);
            end
            fetch_iter[lp_push_slot] <= lp_push_iter;
          end
        end
        if (idu_bpu.history_valid) begin
          ckpt_valid[ckpt_wptr] <= 1'b1;
          ckpt_ghr[ckpt_wptr] <= snapshot_ghr[15:0];
          for (int a = 0; a < ActiveLoops; a++) ckpt_iter[ckpt_wptr][a] <= decode_iter_next[a];
          ckpt_has_loop[ckpt_wptr] <= f2d_pop_has_loop;
          ckpt_slot[ckpt_wptr] <= f2d_pop_slot;
          ckpt_iter_before[ckpt_wptr] <= pop_iter_before;
          ckpt_wptr <= ckpt_wptr + CkptBits'(1);
          ckpt_pair[ckpt_wptr] <= dual_pop;
          ckpt_older_bit[ckpt_wptr] <= snapshot_ghr[16];
        end
        f2d_count <= f2d_count + (F2dBits + 1)'(lp_push) + (F2dBits + 1)'(lp_push && lp_prior_q)
            - (F2dBits + 1)'(pop_en) - (F2dBits + 1)'(pop_en && dual_pop);
      end
    end
  end

  // Prediction logic: all inputs are registered sub-module outputs,
  // NO combinational dependency on pc_ifu/fpc.
  assign btb_tag_match = btb_rd_tag_match;
  assign taken = repeat_hit_q || (btb_tag_match && ((btb_rd_type != COND) || cond_taken));

  logic query_pc_msb_q;
  always_ff @(posedge clock) begin
    if (reset) query_pc_msb_q <= 1'b0;
    else if (ifu_bpu.pc_update) query_pc_msb_q <= ifu_bpu.nextpc[PcW-1];
  end

  localparam int RasSpecDepth = 1 << $clog2(RSB_SIZE > 1 ? RSB_SIZE : 1);
  localparam int RasSpecBits  = (RasSpecDepth > 1 ? $clog2(RasSpecDepth) : 1);
  localparam int RasCountBits = $clog2(RSB_SIZE + 1);
  localparam int RasCkptBits  = 1 + 2 * RasSpecBits + RasCountBits;
  logic fetch_ras_valid;
  logic [PcW-1:0] fetch_ras_addr;
  logic [RasCkptBits-1:0] ras_snapshot_raw;
  wire fetch_ras_domain_ok = fetch_ras_valid
      && (!PcIsolation || (fetch_ras_addr[PcW-1] == query_pc_msb_q));

  // Fetch uses its own fetch-ordered speculative RAS for RETU BTB hits
  // (0-cycle polymorphic return target), falling back to BTB when empty.
  assign npc = (btb_tag_match && btb_rd_type == RETU && fetch_ras_domain_ok) ? fetch_ras_addr
      : (btb_tag_match && btb_rd_type == INDR && itt_rd_hit) ? {itt_rd_target_q, 1'b0}
      : repeat_hit_q ? {repeat_target_q, 1'b0} : {btb_rd_target, 1'b0};

  // Commit-path index computation
  assign rbtb_idx = rpc[BTB_LEN-1+1:1] ^ rpc[2*BTB_LEN-1+1:BTB_LEN+1];
  assign rbtb_tag = btb_tag_of(rpc);

  assign ifu_bpu.taken = taken;
  assign ifu_bpu.npc = npc;
  assign ifu_bpu.ras_valid = fetch_ras_valid;
  assign ifu_bpu.ras_addr = fetch_ras_addr;
  assign idu_bpu.ras_restore_hit = execute_recover;
  assign snapshot_ras_ckpt = 16'(ras_snapshot_raw);

  assign rpc = cmu_bcast.rpc;
  assign rbtaken = cmu_bcast.btaken;
  assign cpc = cmu_bcast.cpc;

  // Independent committed data is necessary: pointer-only repair cannot undo
  // a wrong-path push that overwrote a still-live committed return address.
  // ROB retirement guarantees at most one RAS-mutating op per commit cycle.
  wire ras_from_prior = DualBranchCommit && (cmu_bcast.prior_call || cmu_bcast.prior_ret);
  logic [PcW-1:0] rsb_push_addr;
  assign rsb_push_addr = ras_from_prior
      ? (cmu_bcast.prior_rpc + (cmu_bcast.prior_rvc ? PcW'(2) : PcW'(4)))
      : (rpc + (cmu_bcast.rvc ? PcW'(2) : PcW'(4)));
  rapt_ras_spec #(
      .Depth(RSB_SIZE),
      .Xlen (PcW)
  ) u_ras (
      .clock(clock),
      .reset(reset),
      .clear((`RAPT_SFENCE_KEEP_STATE < 3 && cmu_bcast.fence_time)),
      .flush(cmu_bcast.flush_pipe && !preserve_fetch),
      .decode_recover(idu_bpu.history_recover),
      .execute_recover(execute_recover),
      .execute_ckpt(execute_ras_ckpt[RasCkptBits-1:0]),
      .fetch_push(ifu_bpu.ras_push),
      .fetch_pop(ifu_bpu.ras_pop),
      .fetch_addr(ifu_bpu.ras_push_addr),
      .spec_push(idu_bpu.push_en),
      .spec_pop(idu_bpu.pop_en),
      .spec_addr(idu_bpu.push_addr),
      .commit_push(ras_from_prior ? cmu_bcast.prior_call : cmu_bcast.call),
      .commit_pop(ras_from_prior ? cmu_bcast.prior_ret : cmu_bcast.ret),
      .commit_addr(rsb_push_addr),
      .fetch_full(ifu_bpu.ras_full),
      .fetch_top_valid(fetch_ras_valid),
      .fetch_top_addr(fetch_ras_addr),
      .top_valid(idu_bpu.ras_valid),
      .top_addr(idu_bpu.ras_addr),
      .snapshot_ckpt(ras_snapshot_raw)
  );

endmodule

`undef RAPT_BPU_DIRP_MODULE
