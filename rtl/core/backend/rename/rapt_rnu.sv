`include "rapt.svh"
`include "rapt_if.svh"

// Ordered rename: incoming decode groups are flattened by RNQ. The rename
// group sees a program-order fold of MAP, including RAW and stale-destination
// WAW bypass. Free registers are selected once per actual destination writer.
module rapt_rnu #(
    parameter rapt_pkg::core_config_t Cfg = rapt_pkg::CoreConfig,
    parameter type UopT = rapt_pkg::uop_t,
    parameter int DecodeWidth = Cfg.decode_width,
    parameter int RenameWidth = Cfg.rename_width,
    parameter int CommitWidth = Cfg.commit_width,
    parameter unsigned RIQ_SIZE = Cfg.rename_entries,
    parameter unsigned RNUM = Cfg.arch_regs,
    parameter unsigned RLEN = rapt_pkg::index_bits(Cfg.arch_regs),
    parameter unsigned PNUM = Cfg.phys_regs,
    parameter unsigned PLEN = rapt_pkg::index_bits(Cfg.phys_regs),
    parameter unsigned CheckpointEntries = Cfg.branch_checkpoints,
    parameter unsigned CheckpointBits = rapt_pkg::index_bits(CheckpointEntries),
    parameter unsigned ResolvePorts = Cfg.completion_ports,
    parameter unsigned XLEN = Cfg.xlen
) (
    input logic clock,
    reset,
    rou_cmu_if.in rou_cmu,
    cmu_bcast_if.in cmu_bcast,
    idu_rnu_if.slave idu_rnu,
    rnu_rou_if.master rnu_rou,
    rapt_recovery_if.sink recovery,
    checkpoint_release_if.sink checkpoint_release,
`ifdef RAPT_V_EXTENSION
    input rapt_pkg::vector_config_t committed_vector_config,
`endif
    input logic [63:0] snapshot_ghr,
    input logic [7:0] snapshot_phr,
    input logic [15:0] snapshot_ras_ckpt,
    input logic debug_step_i,
    input logic dbg_gpr_we_i,
    input logic [4:0] dbg_gpr_addr_i,
    output logic history_restore,
    output logic [63:0] restore_ghr,
    output logic [7:0] restore_phr,
    output logic [15:0] restore_ras_ckpt,
    output logic checkpoint_restored,
    output logic [PNUM-1:0] prf_reclaim_mask,
    output logic [PLEN-1:0] map_snapshot[RNUM],
    output logic [PLEN-1:0] rat_snapshot[RNUM]
);
  localparam int CheckpointOccupancyBits = rapt_pkg::index_bits(CheckpointEntries + 1);

  localparam int HistoryPositionBits = rapt_pkg::index_bits(RIQ_SIZE);
  typedef logic [HistoryPositionBits-1:0] history_position_t;

  typedef struct packed {
    UopT uop;
    logic [`RAPT_PC_BITS_OF(XLEN)-1:0] pnpc;
    rapt_pkg::tage_meta_t tage_meta;
    logic [XLEN-1:0] op1, op2;
    logic [RLEN-1:0] rs1, rs2;
    history_position_t history_position;
    logic [15:0] ras_ckpt;
  } decoded_t;
  typedef struct packed {
    UopT uop;
    logic [`RAPT_PC_BITS_OF(XLEN)-1:0] pnpc;
    rapt_pkg::tage_meta_t tage_meta;
    logic [XLEN-1:0] op1, op2;
    logic [PLEN-1:0] pr1, pr2, prd, prs;
    logic checkpoint_valid;
    logic [CheckpointBits-1:0] checkpoint;
  } renamed_t;
  logic [rapt_pkg::index_bits(RIQ_SIZE+1)-1:0] decoded_count;
  logic renamed_empty;
  assign rnu_rou.empty = decoded_count == 0 && renamed_empty;
  decoded_t decoded[DecodeWidth], candidate[RenameWidth];
  logic candidate_valid[RenameWidth], candidate_ready[RenameWidth];
  renamed_t renamed[RenameWidth], buffered[RenameWidth];
  logic renamed_valid[RenameWidth], renamed_ready[RenameWidth];
  logic [PLEN-1:0] map_q[RNUM], rat_q[RNUM], map_next[RNUM], rat_next[RNUM];
  logic [PNUM-1:0] free_q, free_next, free_after_commit, commit_free_mask;
  logic [PNUM-1:0] arch_allocated_q, arch_allocated_next;
  logic allocation_found[RenameWidth];
  logic [PLEN-1:0] allocation_index[RenameWidth];
  logic [CheckpointEntries-1:0] checkpoint_available, checkpoint_live;
  logic checkpoint_found[RenameWidth], checkpoint_allocate_valid[RenameWidth];
  logic [CheckpointBits-1:0] checkpoint_index[RenameWidth], checkpoint_allocate_id[RenameWidth];
  typedef logic [RNUM-1:1][PLEN-1:0] checkpoint_map_t;
  checkpoint_map_t slot_post_map[RenameWidth], checkpoint_restore_map;
  logic [PNUM-1:0] slot_post_free[RenameWidth], checkpoint_restore_free;
  logic checkpoint_restore_hit;
  logic rename_ahead_active_q;
  logic [PNUM-1:0] ahead_prd_mask_q, allocated_prds, reclaim_mask_q;
  logic [CheckpointEntries-1:0] ahead_ckpt_mask_q, allocated_checkpoints;
  wire preserve_ahead = recovery.preserve_fetch && rename_ahead_active_q;
  wire rename_enable = !reset && !cmu_bcast.flush_pipe && !recovery.redirect_valid
      && (!recovery.pending || rename_ahead_active_q);
  logic [63:0] checkpoint_restore_ghr, checkpoint_allocate_ghr[RenameWidth];
  logic [7:0] checkpoint_restore_phr, checkpoint_allocate_phr[RenameWidth];
  logic [15:0] checkpoint_restore_ras, checkpoint_allocate_ras[RenameWidth];
  logic checkpoint_restore_conditional, checkpoint_allocate_conditional[RenameWidth];
  logic destination_needed[RenameWidth], checkpoint_needed[RenameWidth];
  logic [PLEN-1:0] chosen[RenameWidth];
  logic [CheckpointBits-1:0] checkpoint_chosen[RenameWidth];
  logic pmu_pending;
  logic pmu_checkpoint_full /* verilator public_flat_rd */;
  logic pmu_checkpoint_stall /* verilator public_flat_rd */;
  logic pmu_recovery_fence /* verilator public_flat_rd */;
  logic [rapt_pkg::index_bits(CheckpointEntries+1)-1:0]
      pmu_checkpoint_occupancy /* verilator public_flat_rd */;
  // Match the ROU enqueue-ready probe: work already renamed, not RNQ input.
  assign pmu_pending = rnu_rou.valid[0];
  assign pmu_checkpoint_full = &checkpoint_live;
  assign pmu_recovery_fence = recovery.pending;
  assign pmu_checkpoint_occupancy = CheckpointOccupancyBits'(
      $countones(checkpoint_live));
  rapt_rank_select #(
      .Entries  (PNUM),
      .NumSelect(RenameWidth),
      .IndexBits(PLEN)
  ) allocator (
      .available(free_q),
      .found(allocation_found),
      .index(allocation_index)
  );
  rapt_rank_select #(
      .Entries  (CheckpointEntries),
      .NumSelect(RenameWidth),
      .IndexBits(CheckpointBits)
  ) checkpoint_allocator (
      .available(checkpoint_available),
      .found(checkpoint_found),
      .index(checkpoint_index)
  );
  UopT rename_uop[RenameWidth];
`ifdef RAPT_V_EXTENSION
  typedef struct packed {
    checkpoint_map_t map;
    rapt_pkg::vector_snapshot_t vector_state;
  } rename_snapshot_t;
  rename_snapshot_t allocate_snapshot[RenameWidth], restore_snapshot;
  rapt_pkg::vector_snapshot_t vector_q, vector_prefix[RenameWidth+1];
  assign vector_prefix[0] = vector_q;
  assign checkpoint_restore_map = restore_snapshot.map;

  for (genvar s = 0; s < RenameWidth; s++) begin : g_vector_rename
    /* verilator lint_off UNUSEDSIGNAL */
    wire rapt_pkg::uop_t u = rapt_pkg::uop_t'(candidate[s].uop);
    /* verilator lint_on UNUSEDSIGNAL */
    rapt_pkg::vector_snapshot_t post;
    rapt_pkg::vset_operand_t operand;
    logic fast;
    rapt_vset_rename vset (
        .insn(u.imm),
        .is_vector(($bits(UopT) == $bits(u)) && u.execute.vector && !u.trap),
        .prior(vector_prefix[s]),
        .post,
        .fast,
        .operand
    );
    assign vector_prefix[s+1] = renamed_valid[s] ? post : vector_prefix[s];
    assign allocate_snapshot[s] = {slot_post_map[s], vector_prefix[s+1]};
    if ($bits(UopT) == $bits(u)) begin : g_standard
      always_comb begin
        rename_uop[s] = candidate[s].uop;
        if (fast) begin
          rename_uop[s].execute.vector = 1'b0;
          rename_uop[s].execute.vset = 1'b1;
          rename_uop[s].execute.sys.valid = 1'b0;
          rename_uop[s].imm = 32'(operand);
        end
      end
    end else begin : g_custom
      assign rename_uop[s] = candidate[s].uop;
    end
  end
  always_ff @(posedge clock) begin
    if (reset) vector_q <= '{known: 1'b1, cfg: '{vill: 1'b1, default: '0}};
    else if (cmu_bcast.flush_pipe && !preserve_ahead) vector_q <= {1'b1, committed_vector_config};
    else if (recovery.redirect_valid)
      vector_q <= checkpoint_restore_hit ? restore_snapshot.vector_state
          : {1'b1, committed_vector_config};
    else if (recovery.pending && !rename_ahead_active_q)
      vector_q <= {1'b1, committed_vector_config};
    else vector_q <= vector_prefix[RenameWidth];
  end
`else
  typedef checkpoint_map_t rename_snapshot_t;
  rename_snapshot_t allocate_snapshot[RenameWidth], restore_snapshot;
  assign allocate_snapshot = slot_post_map;
  assign checkpoint_restore_map = restore_snapshot;
  for (genvar s = 0; s < RenameWidth; s++) assign rename_uop[s] = candidate[s].uop;
`endif
  rapt_rename_checkpoint #(
      .Entries(CheckpointEntries),
      .RenameWidth(RenameWidth),
      .ResolvePorts(ResolvePorts),
      .CheckpointBits(CheckpointBits),
      .MapBits($bits(rename_snapshot_t)),
      .FreeBits(PNUM)
  ) checkpoints (
      .clock(clock),
      .reset(reset),
      .flush(cmu_bcast.flush_pipe),
      .redirect(recovery.redirect_valid),
      .preserve_ahead(preserve_ahead),
      .ahead_mask(ahead_ckpt_mask_q),
      .available(checkpoint_available),
      .allocate_valid(checkpoint_allocate_valid),
      .allocate_id(checkpoint_allocate_id),
      .allocate_ghr(checkpoint_allocate_ghr),
      .allocate_map(allocate_snapshot),
      .allocate_free(slot_post_free),
      .allocate_phr(checkpoint_allocate_phr),
      .allocate_ras(checkpoint_allocate_ras),
      .allocate_conditional(checkpoint_allocate_conditional),
      .commit_free_mask(commit_free_mask),
      .release_valid(checkpoint_release.valid),
      .release_id(checkpoint_release.checkpoint),
      .restore_valid(recovery.redirect_valid && recovery.checkpoint_valid),
      .restore_id(recovery.checkpoint),
      .restore_hit(checkpoint_restore_hit),
      .restore_ghr(checkpoint_restore_ghr),
      .restore_map(restore_snapshot),
      .restore_free(checkpoint_restore_free),
      .restore_phr(checkpoint_restore_phr),
      .restore_ras(checkpoint_restore_ras),
      .restore_conditional(checkpoint_restore_conditional),
      .live(checkpoint_live)
  );
  assign history_restore = checkpoint_restore_hit;
  assign restore_ras_ckpt = checkpoint_restore_ras;
  always_comb begin
    restore_ghr = checkpoint_restore_ghr;
    restore_phr = checkpoint_restore_phr;
    // Correct direction explicitly: a target-only miss need not invert it.
    // Jumps do not append a conditional-history bit.
    if (checkpoint_restore_conditional) restore_ghr[0] = recovery.taken;
  end
`ifndef SYNTHESIS
  if (!(idu_rnu.Width == DecodeWidth && rnu_rou.Width == RenameWidth)) begin : g_invalid_config_0
    $error("Invalid rapt_rnu configuration");
  end
  if (!(rou_cmu.Width == CommitWidth)) begin : g_invalid_config_1
    $error("Invalid rapt_rnu configuration");
  end
`endif
  if (!(PNUM > RNUM && RenameWidth > 0 && CheckpointEntries > 0)) begin : g_invalid_config_2
    $error("Invalid rapt_rnu configuration");
  end
`ifndef SYNTHESIS
  if (!(checkpoint_release.Ports == ResolvePorts)) begin : g_invalid_config_3
    $error("Invalid rapt_rnu configuration");
  end
  if (!(rnu_rou.CheckpointBits == CheckpointBits)) begin : g_invalid_config_4
    $error("Invalid rapt_rnu configuration");
  end
  if (!(recovery.CheckpointBits == CheckpointBits)) begin : g_invalid_config_5
    $error("Invalid rapt_rnu configuration");
  end
`endif
  // A queued item has fewer than RIQ_SIZE younger conditional edges. Keep
  // only shifted-out bits; snapshot_* already supplies the live post-decode
  // watermark. Include this cycle's accepted edge in both window and position.
  logic [RIQ_SIZE:0] overflow_ghr, overflow_phr;
  logic [63+RIQ_SIZE:0] queued_ghr;
  logic [7+RIQ_SIZE:0] queued_phr;
  history_position_t history_position, enqueue_position;
  localparam bit DualCond = DecodeWidth >= 4 && rapt_pkg::DualConditionalFetch;
  logic [DecodeWidth-1:0] cond_fire;
  for (genvar s = 0; s < DecodeWidth; s++) begin : g_cond_fire
    assign cond_fire[s] = idu_rnu.valid[s] && idu_rnu.ready[s] && !idu_rnu.slot[s].uop.trap
        && idu_rnu.slot[s].uop.execute.branch.conditional;
  end
  wire enqueue_conditional = |cond_fire;
  wire two_edges = DualCond && ((cond_fire & (cond_fire - 1'b1)) != '0);
  assign enqueue_position = history_position + HistoryPositionBits'(enqueue_conditional)
      + HistoryPositionBits'(two_edges);
  wire [RIQ_SIZE-1:0] older_ghr = two_edges
      ? (RIQ_SIZE'(overflow_ghr) << 1) | RIQ_SIZE'(idu_rnu.prior_ghr_msb)
      : enqueue_conditional ? overflow_ghr[RIQ_SIZE-1:0] : overflow_ghr[RIQ_SIZE:1];
  wire [RIQ_SIZE-1:0] older_phr = two_edges
      ? (RIQ_SIZE'(overflow_phr) << 1) | RIQ_SIZE'(idu_rnu.prior_phr_msb)
      : enqueue_conditional ? overflow_phr[RIQ_SIZE-1:0] : overflow_phr[RIQ_SIZE:1];
  assign queued_ghr = {older_ghr, snapshot_ghr};
  assign queued_phr = {older_phr, snapshot_phr};
  wire rnq_flush = (cmu_bcast.flush_pipe && !recovery.preserve_fetch) || recovery.redirect_valid;
  always_ff @(posedge clock) begin
    if (reset || rnq_flush) begin
      history_position <= '0;
    end else if (idu_rnu.valid[0] && idu_rnu.ready[0]) begin
      history_position <= enqueue_position;
      overflow_ghr <= {older_ghr, snapshot_ghr[63]};
      overflow_phr <= {older_phr, snapshot_phr[7]};
    end
  end
  for (genvar s = 0; s < DecodeWidth; s++) begin : g_decode_copy
    // Only a conditional or indirect instruction consumes a history checkpoint.
    wire younger_cond = |(cond_fire >> (s+1));
    wire [HistoryPositionBits-1:0] position = enqueue_position
        - HistoryPositionBits'(two_edges && younger_cond);
    assign decoded[s] = {idu_rnu.slot[s], position, snapshot_ras_ckpt};
  end
  rapt_stream_queue #(
      .ItemT(decoded_t),
      .Depth(RIQ_SIZE),
      .InWidth(DecodeWidth),
      .OutWidth(RenameWidth),
      .ReclaimSameCycle(1'b0)
  ) rnq (
      .clock(clock),
      .reset(reset),
      .flush(rnq_flush),
      .in_data(decoded),
      .in_valid(idu_rnu.valid),
      .in_ready(idu_rnu.ready),
      .out_data(candidate),
      .out_valid(candidate_valid),
      .out_ready(candidate_ready),
      .occupancy(decoded_count)
  );
  logic buffered_valid[RenameWidth], buffered_ready[RenameWidth];
  logic [rapt_pkg::index_bits(2*RenameWidth+1)-1:0] renamed_count;
  assign renamed_empty = renamed_count == 0;
  rapt_stream_queue #(
      .ItemT(renamed_t),
      .Depth(2 * RenameWidth),
      .InWidth(RenameWidth),
      .OutWidth(RenameWidth),
      .ReclaimSameCycle(1'b0)
  ) rename_pipe (
      .clock,
      .reset,
      .flush(recovery.redirect_valid || (cmu_bcast.flush_pipe && !preserve_ahead)),
      .in_data(renamed),
      .in_valid(renamed_valid),
      .in_ready(renamed_ready),
      .out_data(buffered),
      .out_valid(buffered_valid),
      .out_ready(buffered_ready),
      .occupancy(renamed_count)
  );
  for (genvar s = 0; s < RenameWidth; s++) begin : g_rnu_slot_out
    // Preservation only applies to an already pending recovery. Keep that
    // commit-time decision on queue state, off the dispatch and PRF selects.
    assign rnu_rou.valid[s] = !reset && !recovery.pending && !cmu_bcast.flush_pipe
        && int'(renamed_count) > s;
    `RAPT_SVA(clock, reset, RENAME_DISPATCH_VALID,
              rnu_rou.valid[s] == (!recovery.pending && buffered_valid[s]))
    assign buffered_ready[s] = !recovery.pending && rnu_rou.ready[s];
    always_comb begin
      rnu_rou.slot[s] = '0;
      rnu_rou.slot[s].uop = buffered[s].uop;
      rnu_rou.slot[s].pnpc = buffered[s].pnpc;
      rnu_rou.slot[s].tage_meta = buffered[s].tage_meta;
      rnu_rou.slot[s].op1 = buffered[s].op1;
      rnu_rou.slot[s].op2 = buffered[s].op2;
      rnu_rou.slot[s].pr1 = buffered[s].pr1;
      rnu_rou.slot[s].pr2 = buffered[s].pr2;
      rnu_rou.slot[s].prd = buffered[s].prd;
      rnu_rou.slot[s].prs = buffered[s].prs;
    end
    assign rnu_rou.checkpoint_valid[s] = buffered[s].checkpoint_valid;
    assign rnu_rou.checkpoint[s] = buffered[s].checkpoint;
  end

  logic zero_elim[RenameWidth];
  for (genvar s = 0; s < RenameWidth; s++) begin : g_resource_demand
    assign zero_elim[s] = !debug_step_i && candidate[s].uop.execute.int_op.zero_idiom
        && candidate[s].uop.rd != 0 && !candidate[s].uop.trap
        && !candidate[s].uop.execute.sys.valid;
    assign destination_needed[s] = candidate[s].uop.rd != 0 && !zero_elim[s];
    assign checkpoint_needed[s] = candidate[s].uop.execute.branch.conditional
        || candidate[s].uop.execute.branch.indirect;
    // An accepted lane has accepted every older lane. Its rank can therefore
    // be selected from demand alone, in parallel with admission.
    if (s == 0) begin : g_first
      assign chosen[s] = allocation_index[0];
      assign checkpoint_chosen[s] = checkpoint_index[0];
    end else begin : g_later
      logic [s-1:0] older_destinations, older_checkpoints;
      for (genvar older = 0; older < s; older++) begin : g_demand
        assign older_destinations[older] = destination_needed[older];
        assign older_checkpoints[older] = checkpoint_needed[older];
      end
      assign chosen[s] = allocation_index[$countones(older_destinations)];
      assign checkpoint_chosen[s] = checkpoint_index[$countones(older_checkpoints)];
    end
  end
  rapt_rename_admit #(
      .Width(RenameWidth)
  ) admission (
      .enable(rename_enable),
      .valid(candidate_valid),
      .downstream_ready(renamed_ready),
      .destination_needed(destination_needed),
      .checkpoint_needed(checkpoint_needed),
      .physical_found(allocation_found),
      .checkpoint_found(checkpoint_found),
      .ready(candidate_ready),
      .fire(renamed_valid),
      .checkpoint_stall(pmu_checkpoint_stall)
  );

  // The post-slot snapshot includes the link register written by JAL/JALR.
  for (genvar r = 1; r < RNUM; r++) begin : g_post_map
    logic [PLEN-1:0] prefix[RenameWidth+1];
    assign prefix[0] = map_q[r];
    for (genvar s = 0; s < RenameWidth; s++) begin : g_slot
      assign prefix[s+1] = renamed_valid[s] && candidate[s].uop.rd == RLEN'(r)
          ? (zero_elim[s] ? '0 : chosen[s]) : prefix[s];
      assign slot_post_map[s][r] = prefix[s+1];
    end
  end

  wire dbg_alloc_zero = dbg_gpr_we_i && dbg_gpr_addr_i != 5'd0
      && int'(dbg_gpr_addr_i) < RNUM && rat_q[RLEN'(dbg_gpr_addr_i)] == '0
      && allocation_found[0];

  // Allocation reads free_q, never these same-cycle releases.
  always_comb begin
    commit_free_mask = '0;
    for (int c = 0; c < CommitWidth; c++)
    if (rou_cmu.slot[c].valid && rou_cmu.slot[c].rd != 0 && rou_cmu.slot[c].prs != '0)
      commit_free_mask[rou_cmu.slot[c].prs] = 1'b1;
    free_after_commit = free_q | commit_free_mask;
  end
  always_comb begin
    arch_allocated_next = arch_allocated_q;
    for (int c = 0; c < CommitWidth; c++) begin
      if (rou_cmu.slot[c].valid && rou_cmu.slot[c].rd != 0) begin
        // Match the RAT's commit order, including consecutive writes to one rd.
        // Hardwired-zero p0 stays permanently allocated for x0 and zero-idioms.
        if (rou_cmu.slot[c].prs != '0) arch_allocated_next[rou_cmu.slot[c].prs] = 1'b0;
        arch_allocated_next[rou_cmu.slot[c].prd] = 1'b1;
      end
    end
    for (int r = 0; r < RNUM; r++) begin
      rat_next[r] = rat_q[r];
      // Explicit per-entry youngest-writer priority, not addressed NBA writes.
      for (int c = 0; c < CommitWidth; c++)
      if (rou_cmu.slot[c].valid && rou_cmu.slot[c].rd != 0 && int'(rou_cmu.slot[c].rd) == r)
        rat_next[r] = rou_cmu.slot[c].prd;
    end
    allocated_prds = '0;
    allocated_checkpoints = '0;
    // Deliberately no same-cycle commit-to-allocation reuse: PRF retirement
    // and writeback arbitration must never race a newly allocated identity.
    for (int s = 0; s < RenameWidth; s++) begin
      renamed[s] = '0;
      renamed[s].uop = rename_uop[s];
      renamed[s].pnpc = candidate[s].pnpc;
      renamed[s].tage_meta = candidate[s].tage_meta;
      renamed[s].op1 = candidate[s].op1;
      renamed[s].op2 = candidate[s].op2;
      // Read the cycle-start MAP once, then bypass only older slot tags.
      // Do not cascade a full RNUM-entry updated MAP through every slot.
      renamed[s].pr1 = map_q[candidate[s].rs1];
      renamed[s].pr2 = map_q[candidate[s].rs2];
      renamed[s].prs = map_q[candidate[s].uop.rd];
      for (int older = 0; older < s; older++) begin
        if (renamed_valid[older] && candidate[older].uop.rd != 0) begin
          if (candidate[s].rs1 == candidate[older].uop.rd) renamed[s].pr1 = renamed[older].prd;
          if (candidate[s].rs2 == candidate[older].uop.rd) renamed[s].pr2 = renamed[older].prd;
          if (candidate[s].uop.rd == candidate[older].uop.rd) renamed[s].prs = renamed[older].prd;
        end
      end
      if (renamed_valid[s] && candidate[s].uop.rd != 0) begin
        if (zero_elim[s]) begin
          renamed[s].prd = '0;
        end else begin
          renamed[s].prd = chosen[s];
          allocated_prds[chosen[s]] = 1'b1;
        end
      end
      slot_post_free[s] = free_after_commit & ~allocated_prds;
      slot_post_free[s][0] = 1'b0;
      renamed[s].checkpoint_valid = renamed_valid[s] && checkpoint_needed[s];
      renamed[s].checkpoint = checkpoint_chosen[s];
      checkpoint_allocate_valid[s] = renamed[s].checkpoint_valid;
      checkpoint_allocate_id[s] = renamed[s].checkpoint;
      if (checkpoint_allocate_valid[s]) allocated_checkpoints[checkpoint_chosen[s]] = 1'b1;
      checkpoint_allocate_ghr[s] = 64'(queued_ghr >>
          HistoryPositionBits'(enqueue_position - candidate[s].history_position));
      checkpoint_allocate_phr[s] = 8'(queued_phr >>
          HistoryPositionBits'(enqueue_position - candidate[s].history_position));
      checkpoint_allocate_ras[s] = candidate[s].ras_ckpt;
      checkpoint_allocate_conditional[s] = candidate[s].uop.execute.branch.conditional;
    end
    free_next = free_after_commit & ~allocated_prds;
    if (cmu_bcast.flush_pipe)
      free_next = ~(arch_allocated_next | (preserve_ahead ? ahead_prd_mask_q : '0));
    else if (recovery.redirect_valid)
      free_next = checkpoint_restore_hit ? checkpoint_restore_free
          : (free_after_commit | ahead_prd_mask_q);

    for (int r = 1; r < RNUM; r++) begin
      map_next[r] = slot_post_map[RenameWidth-1][r];
      if (cmu_bcast.flush_pipe && !preserve_ahead) map_next[r] = rat_next[r];
      else if (recovery.redirect_valid)
        map_next[r] = checkpoint_restore_hit ? checkpoint_restore_map[r] : rat_next[r];
      else if (recovery.pending && !rename_ahead_active_q) map_next[r] = rat_next[r];
    end
    // Halted debugger writes to a zero-eliminated register materialize a fresh
    // physical register so hardwired-zero p0 is never written.
    if (dbg_alloc_zero) begin
      arch_allocated_next[allocation_index[0]] = 1'b1;
      free_next[allocation_index[0]] = 1'b0;
      rat_next[RLEN'(dbg_gpr_addr_i)] = allocation_index[0];
      map_next[RLEN'(dbg_gpr_addr_i)] = allocation_index[0];
    end
    free_next[0] = 1'b0;
    map_next[0]  = '0;
    rat_next[0]  = '0;
  end
  always_ff @(posedge clock) begin
    if (reset) begin
      free_q <= {PNUM{1'b1}} << RNUM;
      arch_allocated_q <= {PNUM{1'b1}} >> (PNUM - RNUM);
      for (int r = 0; r < RNUM; r++) begin
        map_q[r] <= PLEN'(r);
        rat_q[r] <= PLEN'(r);
      end
    end else begin
      free_q <= free_next;
      arch_allocated_q <= arch_allocated_next;
      for (int r = 0; r < RNUM; r++) begin
        map_q[r] <= map_next[r];
        rat_q[r] <= rat_next[r];
      end
    end
  end
  wire [PNUM-1:0] redirect_reclaim_mask = (recovery.redirect_valid && checkpoint_restore_hit)
      ? (free_next & ~free_after_commit) : '0;
  assign checkpoint_restored = checkpoint_restore_hit || rename_ahead_active_q;
  assign prf_reclaim_mask = recovery.fast_rewind
      ? ((reclaim_mask_q | redirect_reclaim_mask)
          & (free_next | ahead_prd_mask_q | allocated_prds)) : '0;
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe || recovery.fast_rewind) begin
      rename_ahead_active_q <= 1'b0;
      ahead_prd_mask_q <= '0;
      ahead_ckpt_mask_q <= '0;
      reclaim_mask_q <= '0;
    end else if (recovery.redirect_valid) begin
      rename_ahead_active_q <= checkpoint_restore_hit;
      ahead_prd_mask_q <= '0;
      ahead_ckpt_mask_q <= '0;
      reclaim_mask_q <= checkpoint_restore_hit
          ? ((reclaim_mask_q | redirect_reclaim_mask) & free_next) : '0;
    end else if (rename_ahead_active_q) begin
      ahead_prd_mask_q <= ahead_prd_mask_q | allocated_prds;
      ahead_ckpt_mask_q <= ahead_ckpt_mask_q | allocated_checkpoints;
    end
  end
  for (genvar r = 0; r < RNUM; r++) begin : g_snapshot
    assign map_snapshot[r] = map_q[r];
    assign rat_snapshot[r] = (dbg_alloc_zero && RLEN'(dbg_gpr_addr_i) == RLEN'(r))
        ? allocation_index[0] : rat_q[r];
`ifdef RAPT_SVA_ACTIVE
    for (genvar other = 1; other < r; other++) begin : g_unique
      wire map_pair_unique = map_q[r] == '0 || map_q[r] != map_q[other];
      `RAPT_SVA(clock, reset, RENAME_MAP_INJECTIVE, map_pair_unique)
    end
    wire mapped_register_allocated = !free_q[map_q[r]];
`endif
    `RAPT_SVA(clock, reset, RENAME_MAP_ALLOCATED, mapped_register_allocated)
  end
`ifdef RAPT_SVA_ACTIVE
  logic [PNUM-1:0] arch_allocated_from_rat;
  always_comb begin
    arch_allocated_from_rat = '0;
    for (int r = 0; r < RNUM; r++) arch_allocated_from_rat[rat_q[r]] = 1'b1;
  end
  `RAPT_SVA(clock, reset, RENAME_ARCH_ALLOCATED_MATCHES_RAT,
            arch_allocated_q == arch_allocated_from_rat)
`endif
  `RAPT_SVA_IMPLY(
      clock, reset, RENAME_RECOVERY_FENCES_ACCEPT,
      recovery.redirect_valid || cmu_bcast.flush_pipe || (recovery.pending && !rename_ahead_active_q),
      !renamed_valid[0])
  `RAPT_SVA_IMPLY(clock, reset, RENAME_RECOVERY_FENCES_DISPATCH, recovery.pending,
                  !rnu_rou.valid[0])
  `RAPT_SVA_IMPLY(clock, reset, RENAME_AHEAD_DISJOINT, cmu_bcast.flush_pipe && preserve_ahead,
                  (arch_allocated_next & ahead_prd_mask_q) == '0)
endmodule
