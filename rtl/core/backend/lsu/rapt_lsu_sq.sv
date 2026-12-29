`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_dpi_c.svh"

/* verilator lint_off PINCONNECTEMPTY */
module rapt_lsu_sq #(
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter unsigned SQ_SIZE = `RAPT_SQ_SIZE,
    parameter unsigned ROB_SIZE = `RAPT_ROB_SIZE,
    parameter int XLEN = `RAPT_XLEN
) (
    input clock,

    cmu_bcast_if.in cmu_bcast,
    input logic cancel_valid,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_head,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_owner,

    lsu_l1d_if.master lsu_l1d,

    lsu_pipe_if.slave exu_lsu,
    input CompletionT exu_ioq_bcast,
    input logic completion_accept,
    // Unqualified conflict hint; allocation uses the accepted completion.
    input logic sq_forward_pending,
    input logic [4:0] sq_handoff_alu,
    input logic [XLEN-1:0] sq_waddr_hi,
    input logic [XLEN-1:0] sq_waddr_third,
    input logic [2:0][1:0] sq_wpbmt,
    input rapt_pkg::mem_context_t sq_context,
    input logic sq_acquire,
    input logic sq_atomic,
    rou_lsu_if.in rou_lsu,

    csr_bcast_if.in csr_bcast,
    pmp_state_if.in pmp_state,

    // A2: PMU: one-cycle pulse when SQ becomes full
    /* verilator lint_off UNUSEDSIGNAL */
    output logic pmu_sq_full,
    /* verilator lint_on UNUSEDSIGNAL */

    input reset
);
  localparam int WordOffBits = $clog2(XLEN / 8);
  localparam int PageOffBits = 12;
  localparam int SQLen = $clog2(SQ_SIZE);
  localparam int ROBLen = $clog2(ROB_SIZE);
  localparam int CboBlockBytes = 64;
  localparam int CboBeats = CboBlockBytes / (XLEN / 8);
`ifdef RAPT_RV64
  localparam logic [7:0] FullStoreWstrb = `RAPT_SD_WSTRB;
`else
  localparam logic [7:0] FullStoreWstrb = `RAPT_SW_WSTRB;
`endif
  localparam logic [7:0] CboBusWstrb = (XLEN == 64) ? 8'hff : 8'h0f;

  typedef enum logic [2:0] {
    LS_S_V    = 3'b000,  // present lo/zero descriptor, wait for response
    LS_S_HI_V = 3'b010,  // misaligned: present hi beat
    LS_S_X_V  = 3'b100   // RV32D FSD: present third/final beat
  } state_store_t;

  state_store_t state_store, state_store_next;
  logic [SQLen-1:0] sq_head_next, sq_follow_next;

  logic raddr_valid;
  logic [XLEN-1:0] raddr;
  logic [4:0] ralu;
  logic [XLEN-1:0] rdata_unalign;
  logic [XLEN-1:0] rdata;

  // ==========================================================================
  //  Unified Store Queue (Phase A LSU refactor)
  //
  //  ONE ring buffer holds a store from execute to drain
  //
  //  Ring order == program order (the IOQ executes stores in order):
  //      [head, cmt)  committed  - drains to L1D, survives flush
  //      [cmt, tail)  speculative- flush rolls tail back to cmt
  //
  //  Entry lifecycle (payload is written exactly ONCE, at allocation):
  //    alloc  : exu_ioq_bcast store writeback -- vaddr(tval), paddr(sq_waddr),
  //             wdata, alu, dest are all available here; tail++
  //    commit : mark one or two consecutive residents in ROB retirement order
  //             (no CAM, no payload copy, never blocks: rou_lsu.sq_ready == 1)
  //    drain  : head entry, when committed, through the state_store FSM; head++
  //    flush  : clear valid on [cmt, tail), tail <= cmt; committed entries
  //             keep draining
  //
  //  Per-array single-writer discipline (R1):
  //    payload[] : alloc only        valid[] : alloc set / drain clr / flush clr
  //    committed[]: commit set / drain clr
  //  (alloc@tail, commit@cmt, drain@head are distinct entries by construction;
  //   see assertions at the bottom.)
  // ==========================================================================
  logic [SQLen-1:0] sq_head;  // oldest committed (drain point)
  logic [SQLen-1:0] sq_cmt;   // commit boundary: [head,cmt) committed
  logic [SQLen-1:0] sq_tail;  // allocation point
  // Partitioned registered one-hot write-enable selectors bound payload CE
  // fanout directly in RTL without synthesis fanout pragmas.
  logic [SQ_SIZE-1:0] sq_tail_va_oh;
  logic [SQ_SIZE-1:0] sq_tail_pa_oh;
  logic [SQ_SIZE-1:0] sq_tail_wd_oh;
  logic [SQ_SIZE-1:0] sq_valid;
  logic [SQ_SIZE-1:0] sq_committed;
  logic sq_alloc_fire;
  logic sq_cancel_any;
  logic alloc_cancelled;
  // Recovery can change privilege, SATP or mappings while committed stores
  // survive. Their saved VA is no longer a forwarding identity. Keep this
  // per entry so new allocations can forward without waiting for all stores.
  logic [SQ_SIZE-1:0] sq_stale_context;
  logic sq_context_invalidated;
  // Normal branch/jump and atomic retirement preserve address identity.
  // CMU suppresses their flags for synchronous traps; interrupts and fences
  // retain priority. Acquire/release ordering is enforced separately below.
  assign sq_context_invalidated = cmu_bcast.mem_context_invalidate;
  always_ff @(posedge clock) begin
    if (reset) sq_stale_context <= '0;
    else if (sq_context_invalidated) sq_stale_context <= sq_stale_context | sq_valid;
    else if (sq_alloc_fire && !alloc_cancelled && !sq_cancel_any) sq_stale_context[sq_tail] <= 1'b0;
  end
  logic [SQ_SIZE-1:0] sq_acquire_q;
  logic sq_has_acquire;
  assign sq_has_acquire = |(sq_valid & sq_acquire_q);
  logic [4:0] sq_alu[SQ_SIZE];
  logic [ROBLen-1:0] sq_dest[SQ_SIZE];
  logic [XLEN-1:0] sq_vaddr[SQ_SIZE];  // virtual: retirement/exception identity
  logic [XLEN-1:0] sq_forward_addr[SQ_SIZE];
  logic [XLEN-1:0] alloc_compare_addr;
  assign alloc_compare_addr = sq_context.mmu_en ? exu_ioq_bcast.tval : rapt_pkg::canonical_paddr(
      exu_ioq_bcast.tval
  );
  // Center the alias window on each store before writing the queue. Its
  // original word offset and the upper tag identify the full or page address.
  localparam int ForwardGroupLsb = $clog2(XLEN / 8) + 4;
  wire [XLEN-ForwardGroupLsb-1:0] alloc_group = alloc_compare_addr[XLEN-1:ForwardGroupLsb]
      + (XLEN-ForwardGroupLsb)'(&alloc_compare_addr[ForwardGroupLsb-1-:2]);
  logic [XLEN-1:0] sq_paddr[SQ_SIZE];  // physical: bus write-through
  // IOQ supplies word-aligned later beats, including across page boundaries.
  // Store only their word addresses; reconstruct constant byte-offset bits
  // at each consumer without merging any address drivers. Preserve all upper
  // bits: IOQ has already canonicalized accepted Bare aliases.
  logic [XLEN-1:WordOffBits] sq_paddr_hi[SQ_SIZE];
  logic [XLEN-1:WordOffBits] sq_paddr_third[SQ_SIZE];
  logic [2:0][1:0] sq_pbmt[SQ_SIZE];
  rapt_pkg::mem_context_t sq_entry_context[SQ_SIZE];
  logic [XLEN-1:0] sq_wdata[SQ_SIZE];
`ifndef RAPT_RV64
  logic [63:0] sq_wdata64[SQ_SIZE];
`endif
  logic sq_fp64[SQ_SIZE];
  // A2: SQ full state tracker (for pmu_sq_full rising-edge detection)
  logic sq_full_r;

  logic sq_alloc_ready;
  logic sq_commit_fire;
  logic sq_drain_fire;
  logic skip_write_q, merged_write_q;
  logic [SQ_SIZE-1:0] sq_commit_oh, sq_drain_oh;

  assign sq_alloc_fire  = completion_accept && exu_ioq_bcast.valid && exu_ioq_bcast.wen;
  assign sq_alloc_ready = !sq_valid[sq_tail];
  assign sq_commit_fire = rou_lsu.valid && rou_lsu.store;
  assign exu_lsu.stq_ready = sq_alloc_ready;

  // Commit never blocks: the entry already exists (allocated at writeback,
  // which precedes ROB_WB state and therefore commit) and marking it
  // committed consumes no new slot.  This removes the former SQ-full commit
  // stall in ROU (head0_store_ready).
  assign rou_lsu.sq_ready = 1'b1;
  // Width-stable 1-bit occupancy probes: consumed by the sim testbench
  // (quiesce/PMU) so host code never depends on SQ_SIZE's bit width.
  // sq_all_full has no RTL reader -- it exists for the PMU sq-full counter.
  logic sq_all_empty;
  logic [31:0] sq_snapshot_valid;
  logic [31:0] sq_snapshot_committed;
  logic [7:0] sq_snapshot_capacity;
  logic [7:0] sq_snapshot_head;
  /* verilator lint_off UNUSEDSIGNAL */
  logic sq_all_full;
  /* verilator lint_on UNUSEDSIGNAL */
  assign sq_all_empty = (sq_valid == '0) && (state_store == LS_S_V);
  assign sq_snapshot_valid = 32'(sq_valid);
  assign sq_snapshot_committed = 32'(sq_committed);
  assign sq_snapshot_capacity = 8'(SQ_SIZE);
  assign sq_snapshot_head = 8'(sq_head);
  assign sq_all_full  = &sq_valid;
  logic [SQ_SIZE-1:0] sq_valid_next;
  logic sq_empty_q;
  // Export next-state emptiness at the boundary without adding a drain cycle.
  always_ff @(posedge clock) begin
    sq_empty_q <= (sq_valid_next == '0) && (state_store_next == LS_S_V);
    if (reset) sq_empty_q <= 1'b1;
  end
  assign rou_lsu.sq_empty = sq_empty_q;
  assign exu_lsu.sq_busy  = !sq_empty_q;
  assign exu_lsu.sq_drain = sq_drain_fire;
  `RAPT_SVA(clock, reset, SQ_EMPTY_BOUNDARY_EQUIVALENT, sq_empty_q == sq_all_empty)

  // Predict the resident head after this edge. The SQ keeps ownership until
  // the final L1D response; the output register is only a view of that owner.
  logic wvalid;
  logic [XLEN-1:0] wdata;
  logic [63:0] wdata64;
  logic wfp64;
  logic [XLEN-1:0] waddr;
  logic [4:0] walu;
  assign sq_head_next = sq_head + SQLen'(sq_drain_fire);
  assign sq_follow_next = sq_head_next + 1'b1;
  assign wvalid = sq_valid[sq_head_next] && !sq_drain_oh[sq_head_next]
      && (sq_committed[sq_head_next] || sq_commit_oh[sq_head_next]);
  assign wdata  = sq_wdata[sq_head_next];
`ifdef RAPT_RV64
  assign wdata64 = sq_wdata[sq_head_next];
`else
  assign wdata64 = sq_wdata64[sq_head_next];
`endif
  assign wfp64 = sq_fp64[sq_head_next];
  assign waddr  = sq_paddr[sq_head_next];
  assign walu   = sq_alu[sq_head_next];

  // Report the SQ resident and its one-based position in the retirement group.
  // The reference can then check the first write before executing the second.
  task automatic report_store_diff(input logic [SQLen-1:0] idx);
`ifdef USE_DPI_C
    logic [XLEN-1:0] addr, data;
    logic [7:0] strb;
    int unsigned prefix;
    logic [4:0] alu;
    alu = sq_alu[idx];
    addr = sq_paddr[idx];
    data = sq_wdata[idx];
    strb = {3'b0, alu};
    prefix = 1 + (int'(sq_dest[idx]) + ROB_SIZE - int'(cmu_bcast.rob_head)) % ROB_SIZE;
`ifndef RAPT_RV64
    // NEMU exposes the last 32-bit write of an RV32 FSD.
    if (sq_fp64[idx]) begin
      addr = {sq_paddr_hi[idx], {WordOffBits{1'b0}}} + XLEN'(sq_paddr[idx][1:0]);
      data = sq_wdata64[idx][63:32];
      strb = 8'h0f;
    end
`endif
    if (alu == `RAPT_CBO_ZERO_WALU) begin
      for (int beat = 0; beat < CboBeats; beat++) begin
        `RAPT_DPI_C_NPC_DIFFTEST_MEM_DIFF({addr[XLEN-1:6], 6'b0} + XLEN'(beat) * XLEN'(XLEN / 8),
                                          '0, CboBusWstrb, prefix)
      end
    end else begin
      `RAPT_DPI_C_NPC_DIFFTEST_MEM_DIFF(addr, data, strb, prefix)
    end
`endif
  endtask

  assign raddr = exu_lsu.raddr;
  assign ralu = exu_lsu.ralu;

  logic ma_store_span;
  logic ma_store_third;
  logic ma_store_span_next, ma_store_third_next;

  // Release the owner on its final write response, not in an extra idle
  // state one cycle later. The next committed entry can then reach the bus
  // as soon as the previous transaction has returned B. Split stores retain
  // ownership until their final beat; an error cancels remaining beats.
  assign sq_drain_fire = skip_write_q || (lsu_l1d.wvalid && lsu_l1d.wready
      && (lsu_l1d.werr
          || (state_store == LS_S_V && (!ma_store_span || lsu_l1d.wzero))
          || (state_store == LS_S_HI_V && !ma_store_third)
          || state_store == LS_S_X_V));

  logic [SQ_SIZE-1:0] sq_alloc_oh;
  logic [SQ_SIZE-1:0] sq_flush_clear_oh;
  logic [SQ_SIZE-1:0] sq_cancel_eligible;
  logic [SQ_SIZE-1:0] sq_cancel_oh;
  logic [SQLen-1:0] sq_cancel_tail;
  wire [SQLen-1:0] sq_cmt_second = sq_cmt + 1'b1;
  wire sq_pair = sq_commit_fire && rou_lsu.second_store;
  wire [SQLen-1:0] sq_rollback_tail = sq_commit_fire
      ? (sq_pair ? sq_cmt + SQLen'(2) : sq_cmt_second) : sq_cmt;
  wire [SQ_SIZE-1:0] sq_rollback_oh = SQ_SIZE'(1) << sq_rollback_tail;
  assign alloc_cancelled = cancel_valid && `RAPT_ROB_YOUNGER(
          exu_ioq_bcast.dest, cancel_owner, cancel_head);
  always_comb begin
    sq_commit_oh = '0;
    sq_drain_oh = '0;
    sq_flush_clear_oh = '0;
    sq_cancel_eligible = '0;
    sq_cancel_oh = '0;
    sq_cancel_any = 1'b0;
    sq_cancel_tail = sq_tail;
    if (sq_commit_fire) sq_commit_oh[sq_cmt] = 1'b1;
    if (sq_pair) sq_commit_oh[sq_cmt_second] = 1'b1;
    if (sq_drain_fire) sq_drain_oh[sq_head] = 1'b1;
    // Compute per-entry ROB age at fixed index i to avoid barrel-shifting
    // sq_dest across the ring before age comparison.
    for (int i = 0; i < SQ_SIZE; i++) begin
      sq_cancel_eligible[i] = sq_valid[i] && !sq_committed[i] && !sq_commit_oh[i] &&
          `RAPT_ROB_YOUNGER(
          sq_dest[i], cancel_owner, cancel_head);
    end
    if (cmu_bcast.flush_pipe || cmu_bcast.fence_time) begin
      for (int i = 0; i < SQ_SIZE; i++) begin
        if (sq_valid[i] && !sq_committed[i] && !sq_commit_oh[i]) sq_flush_clear_oh[i] = 1'b1;
      end
    end else if (cancel_valid) begin
      sq_cancel_oh = sq_cancel_eligible;
      for (int k = 0; k < SQ_SIZE; k++) begin
        automatic logic [SQLen-1:0] idx;
        idx = sq_rollback_tail + SQLen'(k);
        if (sq_cancel_eligible[idx] && !sq_cancel_any) begin
          sq_cancel_any = 1'b1;
          sq_cancel_tail = idx;
        end
      end
    end
    sq_alloc_oh = '0;
    if (sq_alloc_fire && !(cmu_bcast.flush_pipe || cmu_bcast.fence_time)
        && !alloc_cancelled && !sq_cancel_any)
      sq_alloc_oh[sq_tail] = 1'b1;
  end

  // A vacant tail may pre-sample payload. Only the allocation valid bit
  // publishes it; flush can discard speculation without enabling these words.
  // Partitioning the write enables across three local one-hot vectors keeps
  // every enable cone local to its entry and eliminates sq_tail decode muxes.
  wire incoming_typed = (|sq_wpbmt) || !rapt_pkg::addr_cacheable(exu_ioq_bcast.sq_waddr);
  logic [SQ_SIZE-1:0] sq_typed;
  // Keep forwarding payload immutable. A younger store may subsume its
  // predecessor only when every byte fits in one ordinary physical RAM word.
  localparam int WordBytes = XLEN / 8;
  wire [3:0] alloc_bytes = rapt_pkg::store_bytes(exu_ioq_bcast.alu[4:0], 4'd0);
  wire [WordOffBits-1:0] alloc_offset = exu_ioq_bcast.sq_waddr[WordOffBits-1:0];
  wire [WordBytes-1:0] alloc_lanes = WordBytes'((1 << alloc_bytes) - 1) << alloc_offset;
  wire alloc_mergeable = !sq_atomic && !sq_acquire && !incoming_typed
      && !rapt_pkg::addr_device(exu_ioq_bcast.sq_waddr)
      && !(XLEN == 32 && exu_ioq_bcast.sq_fp64) && alloc_bytes != 0
      && 5'(alloc_bytes) + 5'(alloc_offset) <= 5'(WordBytes);
  logic [WordBytes-1:0] sq_merge_lanes[SQ_SIZE];
  logic [SQ_SIZE-1:0] sq_pair_word;

  for (genvar i = 0; i < SQ_SIZE; i++) begin : g_sq_payload_write
    localparam int Previous = (i + SQ_SIZE - 1) % SQ_SIZE;
    always_ff @(posedge clock) begin
      if (sq_tail_pa_oh[i] && !sq_valid[i]) begin
        sq_merge_lanes[i] <= alloc_mergeable ? alloc_lanes : '0;
        sq_pair_word[i] <= alloc_mergeable && (|sq_merge_lanes[Previous])
            && sq_paddr[Previous][XLEN-1:WordOffBits] == exu_ioq_bcast.sq_waddr[XLEN-1:WordOffBits];
      end
    end
    always_ff @(posedge clock) begin
      if (sq_tail_va_oh[i] && !sq_valid[i]) begin
        sq_vaddr[i]        <= exu_ioq_bcast.tval;
        sq_forward_addr[i] <= {alloc_group, alloc_compare_addr[ForwardGroupLsb-1:0]};
      end
      if (sq_tail_pa_oh[i] && !sq_valid[i]) begin
        sq_alu[i]           <= exu_ioq_bcast.alu[4:0];
        sq_acquire_q[i]     <= sq_acquire;
        sq_dest[i]          <= exu_ioq_bcast.dest;
        sq_paddr[i]         <= exu_ioq_bcast.sq_waddr;
        sq_paddr_hi[i]      <= sq_waddr_hi[XLEN-1:WordOffBits];
        sq_paddr_third[i]   <= sq_waddr_third[XLEN-1:WordOffBits];
        sq_pbmt[i]          <= sq_wpbmt;
        sq_typed[i]         <= incoming_typed;
        sq_entry_context[i] <= sq_context;
      end
      if (sq_tail_wd_oh[i] && !sq_valid[i]) begin
        sq_wdata[i] <= exu_ioq_bcast.sq_wdata;
`ifndef RAPT_RV64
        sq_wdata64[i] <= exu_ioq_bcast.sq_wdata64;
`endif
        sq_fp64[i] <= exu_ioq_bcast.sq_fp64;
      end
    end
  end

  always_comb begin
    sq_valid_next = sq_valid;
    for (int i = 0; i < SQ_SIZE; i++) begin
      if (sq_alloc_oh[i]) sq_valid_next[i] = 1'b1;
      if (sq_flush_clear_oh[i] || sq_cancel_oh[i] || sq_drain_oh[i]) sq_valid_next[i] = 1'b0;
    end
    if (reset) sq_valid_next = '0;
  end

  wire [SQ_SIZE-1:0] sq_cancel_tail_oh = SQ_SIZE'(1) << sq_cancel_tail;
  always_ff @(posedge clock) begin
    sq_valid <= sq_valid_next;
    if (reset) begin
      sq_head       <= '0;
      sq_cmt        <= '0;
      sq_tail       <= '0;
      sq_tail_va_oh <= SQ_SIZE'(1);
      sq_tail_pa_oh <= SQ_SIZE'(1);
      sq_tail_wd_oh <= SQ_SIZE'(1);
      sq_committed  <= '0;
      pmu_sq_full   <= 1'b0;
      sq_full_r     <= 1'b0;
      // SQ payload arrays (alu/dest/vaddr/paddr/wdata) are intentionally NOT
      // reset: the store FSM only reads sq_*[sq_head] for valid entries, and
      // the forwarding CAM ANDs every address comparison with sq_valid[idx],
      // so invalid entries never match or drain.  The data flops are
      // don't-care (same principle as rapt_prf); skipping them removes
      // ~SQ_SIZE*(2*XLEN+...) endpoints from the reset network.
    end else begin
      // A2: Latch current full status (rising-edge detection for pmu_sq_full)
      pmu_sq_full <= (&sq_valid) && !sq_full_r;
      sq_full_r   <= (&sq_valid);

      // ---- Allocate / commit / flush (speculative side) ----
      if (cmu_bcast.flush_pipe || cmu_bcast.fence_time) begin
        // Roll back the speculative region.  Committed entries [head,cmt)
        // are architectural state and keep draining.  AMOs are stores that
        // also serialize the pipeline, so their ROB commit can coincide with
        // the flush; preserve that commit mark while discarding younger work.
        sq_tail       <= sq_rollback_tail;
        sq_tail_va_oh <= sq_rollback_oh;
        sq_tail_pa_oh <= sq_rollback_oh;
        sq_tail_wd_oh <= sq_rollback_oh;
      end else if (sq_cancel_any) begin
        sq_tail       <= sq_cancel_tail;
        sq_tail_va_oh <= sq_cancel_tail_oh;
        sq_tail_pa_oh <= sq_cancel_tail_oh;
        sq_tail_wd_oh <= sq_cancel_tail_oh;
      end else begin
        if (sq_alloc_fire && !alloc_cancelled) begin
          sq_tail       <= sq_tail + 1'b1;
          sq_tail_va_oh <= {sq_tail_va_oh[SQ_SIZE-2:0], sq_tail_va_oh[SQ_SIZE-1]};
          sq_tail_pa_oh <= {sq_tail_pa_oh[SQ_SIZE-2:0], sq_tail_pa_oh[SQ_SIZE-1]};
          sq_tail_wd_oh <= {sq_tail_wd_oh[SQ_SIZE-2:0], sq_tail_wd_oh[SQ_SIZE-1]};
        end
      end

      if (sq_commit_fire) begin
        sq_cmt <= sq_rollback_tail;
        report_store_diff(sq_cmt);
        if (sq_pair) report_store_diff(sq_cmt_second);
      end

      // ---- Drain release (committed side; independent of flush) ----
      if (sq_drain_fire) begin
        sq_head <= sq_head + 1'b1;
      end

      // Static per-entry state muxes. Drain is textually last in the former
      // implementation, so it retains highest priority on any pointer alias.
      for (int i = 0; i < SQ_SIZE; i++) begin
        if (sq_drain_oh[i]) sq_committed[i] <= 1'b0;
        else if (sq_commit_oh[i]) sq_committed[i] <= 1'b1;
      end
    end
  end

  // ==========================================================================
  //  Load conflict detection + store-to-load forwarding (single CAM).
  //  Ring order from head == program order, so "last match scanning from
  //  head" == youngest matching store -- this replaces the former separate
  //  STQ/SQ CAMs and their STQ-over-SQ priority mux.
  // ==========================================================================
  logic load_in_sq  /* verilator public_flat_rd */;
  logic sq_fwd_ok;
  // A typed or uncacheable store cannot satisfy an untranslated load by VA
  // forwarding: the load may be an IO access whose external read has a side
  // effect. Disable forwarding while any noncacheable/typed store is resident.
  wire sq_has_typed_store = (|(sq_valid & sq_typed)) || (sq_forward_pending && incoming_typed);
  logic [XLEN-1:0] sq_fwd_data;
`ifdef RAPT_LSU_HUM
  localparam int ForwardPorts = 2;
`else
  localparam int ForwardPorts = 1;
`endif
  logic [XLEN-1:0] forward_addr[ForwardPorts], forward_data[ForwardPorts];
  logic [3:0] forward_size_m1[ForwardPorts];
  logic [3:0] lsu_load_size_m1;
  logic [ForwardPorts-1:0] forward_conflict, forward_valid;
  logic [1:0] lsu_eff_priv;
  assign forward_addr[0] = exu_lsu.rcontext.mmu_en ? raddr : rapt_pkg::canonical_paddr(raddr);
  assign forward_size_m1[0] = lsu_load_size_m1;
  assign load_in_sq = forward_conflict[0];
  assign sq_fwd_ok = forward_valid[0];
  assign sq_fwd_data = forward_data[0];
  logic [ForwardPorts-1:0] narrow_allowed;
  for (genvar p = 0; p < ForwardPorts; p++) begin : g_narrow_context
    assign narrow_allowed[p] = 1'b1;
  end
  // Only block same-cycle loads when the impending SQ handoff could touch one
  // of the active load query spans (or CBO.ZERO / multi-word). Inactive B
  // retains its previous address register and must not falsely alias A.
`ifdef RAPT_LSU_HUM
  wire sq_mmu_en = exu_lsu.rcontext.mmu_en || (exu_lsu.rvalid_b && exu_lsu.rcontext_b.mmu_en);
`else
  wire sq_mmu_en = exu_lsu.rcontext.mmu_en;
`endif
  logic [ForwardPorts-1:0] handoff_alias;
  wire [3:0] handoff_size_m1 = exu_ioq_bcast.sq_fp64
      ? 4'd7 : rapt_pkg::store_bytes(sq_handoff_alu, 4'd4) - 4'd1;
  wire [3:0] handoff_last_byte = 4'(alloc_compare_addr[WordOffBits-1:0]) + handoff_size_m1;
  for (genvar p = 0; p < ForwardPorts; p++) begin : g_handoff_alias
    wire [3:0] load_last_byte = 4'(forward_addr[p][WordOffBits-1:0]) + forward_size_m1[p];
    wire port_active = (p == 0) ? 1'b1 : exu_lsu.rvalid_b;
    assign handoff_alias[p] = port_active
        && (|load_last_byte[3:WordOffBits]
            || alloc_compare_addr[11:WordOffBits] == forward_addr[p][11:WordOffBits]);
  end
  wire handoff_is_cbo_zero = (sq_handoff_alu == `RAPT_CBO_ZERO_WALU);
  wire sq_alloc_alias_pending = sq_forward_pending
      && (handoff_is_cbo_zero || (|handoff_last_byte[3:WordOffBits]) || (|handoff_alias));
  wire [XLEN-WordOffBits-3:0] no_neighbor_block[SQ_SIZE];
  assign no_neighbor_block = '{default: '0};
  rapt_sq_forward #(
      .Xlen(XLEN),
      .Entries(SQ_SIZE),
      .ReadPorts(ForwardPorts),
      .CenteredAddress(1'b1)
  ) u_forward (
      .head(sq_head),
      .valid(sq_valid),
      .stale_context(sq_stale_context),
      .store_addr(sq_forward_addr),
      .store_next_block(no_neighbor_block),
      .store_prev_block(no_neighbor_block),
      .store_data(sq_wdata),
      .store_alu(sq_alu),
      .full_store_mask(FullStoreWstrb),
      .store_fp64(sq_fp64),
      .mmu_enabled(sq_mmu_en),
      .narrow_allowed(narrow_allowed),
      .alloc_valid(sq_alloc_alias_pending),
      .alloc_alu(sq_handoff_alu),
      .load_addr(forward_addr),
      .conflict(forward_conflict),
      .load_size_m1(forward_size_m1),
      .forward_valid(forward_valid),
      .forward_data(forward_data)
  );

  // Store-to-load forwarding hit.
  // NOTE: `fwd_hit` assignment is deferred until after `ma_span` is computed
  // below, because misaligned loads that cross a word boundary cannot be
  // satisfied by the word-granular SQ match (the high half lives in the
  // next word, which the matched store does not cover).  See assign block
  // immediately following the `ma_span` definition.
  logic fwd_hit;
  logic [XLEN-1:0] fwd_data;
  assign fwd_data = sq_fwd_data;

  // Release orders the atomic read after all older writes. IOQ head order
  // ensures resident SQ entries are older than this atomic. Keep the wait
  // before forwarding, splitting and cache admission; SQ empty includes the
  // drain FSM and is reached only after downstream write completion.
  logic atomic_release_wait;
  assign atomic_release_wait = exu_lsu.atomic_release && !sq_all_empty;
  // Atomic commit flush removes pre-commit speculation, but its successful
  // store survives in SQ. Preserve acquire through downstream completion
  // so refetched loads cannot pass that still-pending architectural write.
  assign raddr_valid = exu_lsu.rvalid && !atomic_release_wait && !sq_has_acquire;

  // ==========================================================================
  //  Misaligned load support
  //    Splits a load that crosses a word (RV32) / dword (RV64) boundary into
  //    aligned cache/bus transactions, then merges the beats before handing
  //    the result back to the EXU. Integer accesses need two beats; an
  //    unaligned RV32 FLD can span three 32-bit words.
  //    Covers LH[U] crossing (raddr[1:0]==3), LW[U] at any non-zero low-bit
  //    alignment, and (RV64) LD with raddr[2:0]!=0.
  // ==========================================================================
  localparam int OFFW = $clog2(XLEN / 8);  // 2 for RV32, 3 for RV64
  typedef enum logic [1:0] {
    MA_IDLE = 2'b00,  // normal aligned flow
    MA_HI   = 2'b01,  // lo half latched, requesting hi half
    MA_X    = 2'b10,  // RV32D unaligned FLD: request the third word
    MA_DONE = 2'b11   // all beats latched, presenting merged rdata
  } ma_state_t;
  ma_state_t ma_state;
  logic [XLEN-1:0] ma_lo_data;
  logic [XLEN-1:0] ma_hi_data;
  logic [XLEN-1:0] ma_x_data;
  logic ma_fault;
  logic ma_skip;
  logic [XLEN-1:0] ma_fault_cause;
  logic [XLEN-1:0] ma_fault_tval;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] ma_fault_gpaddr;
  logic ma_fault_gptw;
`endif

  // Detect an access that must be split into multiple aligned beats.
  logic ma_span;
  logic [4:0] ma_end_offset;
  assign ma_end_offset = 5'(raddr[OFFW-1:0]) + 5'(lsu_load_size_m1) + 5'd1;
  assign ma_span = ma_end_offset > 5'(XLEN/8);
  // A split load waits for stores overlapping ANY of its words before
  // starting. The later split beats must not sample an older SQ value.
  // Single-word forwarding cannot supply the complete split result.
  //
  // Device (MMIO) ordering: an uncacheable load must not forward from, nor
  // bypass, ANY older store still in the SQ -- not just same-address ones.
  // A device read may depend on a side effect of a prior write to a
  // DIFFERENT device register.  Observed on KU15P (SQ_SIZE=8): memspeed's
  // timer0 update CSR write sat behind 2 MiB of DDR4 stores in the SQ while
  // the timer0 value CSR read (different address, no conflict) issued
  // immediately -> read the stale latch -> start-end==0 -> __udivdi3
  // divide-by-zero ebreak -> jump to PC=0.  Zero-latency sim never exposes
  // this window.  Mirrors the IOQ's `dmmu_en ||` bypass: with the MMU on,
  // raddr is virtual and the physical cacheability is unknown here.
  logic mmio_ordered;
  assign mmio_ordered = !exu_lsu.rcontext.mmu_en && !rapt_pkg::addr_cacheable(raddr);
  logic mmio_load_blocked;
  assign mmio_load_blocked = mmio_ordered && !((sq_valid == '0) && (state_store == LS_S_V));
  // LR must reach L1D to establish a physical-address reservation. If an
  // older same-address store is still in the SQ, wait for it to drain rather
  // than completing LR through the ordinary load-forwarding path.
  logic pmp_load_fault_lsu;
  logic pmp_load_fault_raw;
  // The live PMP comparison of the A request address is only needed by SQ
  // forwarding and the misaligned split; ordinary L1D loads use L1D's own
  // registered check. Keep the 16-entry comparison off the response path
  // and decide from a register: M-mode with every entry off cannot fault.
  // Otherwise a request held from the previous cycle uses that cycle's check
  // of the same (stable) address; a new request that needs the decision
  // waits one cycle.
  logic pmp_load_decided, pmp_load_fault_dec;
  logic req_held_q, pmp_fault_q;
  wire pmp_bypass = lsu_eff_priv == `RAPT_PRIV_M && (&pmp_state.pmp_mode_off);
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) req_held_q <= 1'b0;
    else req_held_q <= exu_lsu.rvalid && !(exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss);
    pmp_fault_q <= pmp_load_fault_raw;
  end
  assign pmp_load_decided = exu_lsu.rcontext.mmu_en || pmp_bypass || req_held_q;
  assign pmp_load_fault_dec = !pmp_bypass && pmp_fault_q;
  assign fwd_hit = !exu_lsu.atomic_lock
                && !ma_span && !mmio_ordered && !sq_has_typed_store && load_in_sq && sq_fwd_ok
                && (exu_lsu.rcontext.mmu_en || (pmp_load_decided && !pmp_load_fault_dec
                    && rapt_pkg::addr_data_span_capable(raddr, lsu_load_size_m1, 1'b0)));
  // Virtual addresses cannot be checked against physical PMP entries.
  // Translated fragments receive their PA checks in L1D.
  assign pmp_load_fault_lsu = !exu_lsu.rcontext.mmu_en && pmp_load_fault_dec;
  // Only engage the split for requests that actually reach the cache
  // (no SQ forward/conflict).  Forwarded loads keep the single-shot path;
  // the full load footprint has already been checked against the SQ.
  // LR is indivisible: keep its original address and width un-split so L1D
  // checks translation first and physical alignment/capability afterwards.
  logic ma_load_req;
  assign ma_load_req = !exu_lsu.atomic_lock && raddr_valid && ma_span && !fwd_hit
      && !load_in_sq && pmp_load_decided && !pmp_load_fault_lsu;

  // ==========================================================================
  //  Hit-under-miss B channel (Phase A2, RAPT_LSU_HUM)
  //  Best-effort second load while the A channel waits on a miss.  Same
  //  correctness rules as A, but with no trap response or MA-split path: any load
  //  that cannot complete cleanly on B simply never gets rready_b and later
  //  retries via A.  Aligned loads only; MMIO excluded (device ordering);
  //  SQ conflicts stall B exactly like A (partial-store match blocks,
  //  full-width youngest match forwards).
  // ==========================================================================
`ifdef RAPT_LSU_HUM
  logic [XLEN-1:0] raddr_b;
  logic [4:0] ralu_b;
  assign raddr_b = exu_lsu.raddr_b;
  assign ralu_b  = exu_lsu.ralu_b;

  // B-side SQ CAM (parallel to A's; youngest match wins)
  logic load_in_sq_b;
  logic sq_fwd_ok_b;
  logic [XLEN-1:0] sq_fwd_data_b;
  assign forward_addr[1] = exu_lsu.rcontext_b.mmu_en ? raddr_b : rapt_pkg::canonical_paddr(raddr_b);
  assign load_in_sq_b = forward_conflict[1];
  assign sq_fwd_ok_b = forward_valid[1];
  assign sq_fwd_data_b = forward_data[1];

  wire [3:0] b_size_m1 = (4'd1 << ralu_b[1:0]) - 4'd1;
  assign forward_size_m1[1] = b_size_m1;
  wire ma_span_b = |(raddr_b[2:0] & b_size_m1[2:0]);
  wire b_bare_allowed = exu_lsu.rcontext_b.eff_priv == `RAPT_PRIV_M && (&pmp_state.pmp_mode_off)
      && rapt_pkg::addr_cacheable(raddr_b)
      && rapt_pkg::addr_data_span_capable(raddr_b, b_size_m1, 1'b0);
  // A translated same-context store already passed Sv32/Sv39 R/W/A/D and
  // privilege checks (writable leaf PTEs must also be readable). Allow B to
  // forward full or narrow hits unless a write-only PMP region exists (which
  // requires A's precise permission check) or B's context differs from A.
  wire pmp_write_only_exists = |((~pmp_state.pmp_mode_off) & pmp_state.pmp_cfg_w
      & (~pmp_state.pmp_cfg_r));
  wire b_translated = exu_lsu.rcontext_b.mmu_en;
  wire b_translated_fwd_ok = b_translated && !pmp_write_only_exists
      && (!exu_lsu.rvalid || exu_lsu.rcontext_b == exu_lsu.rcontext);
  wire b_local_block = ma_span_b || sq_has_acquire || sq_has_typed_store
      || csr_bcast.eff_data_guest || cmu_bcast.mem_context_invalidate
      || (b_translated
          ? (exu_lsu.rvalid && !exu_lsu.rcontext.mmu_en && (|sq_valid))
          : !b_bare_allowed);
  wire fwd_hit_b = exu_lsu.rvalid_b && !b_local_block && (!b_translated || b_translated_fwd_ok)
      && load_in_sq_b && sq_fwd_ok_b;
  assign lsu_l1d.rvalid_b = exu_lsu.rvalid_b && !b_local_block && !load_in_sq_b;
  assign lsu_l1d.raddr_b  = raddr_b;
  assign lsu_l1d.ralu_b   = ralu_b;

  // B load data path: align + extend (parallel to A's)
  logic [XLEN-1:0] rdata_b_unalign;
  logic [XLEN-1:0] rdata_b_al;
  logic [XLEN-1:0] rdata_b_word;
  assign rdata_b_unalign = fwd_hit_b ? sq_fwd_data_b : lsu_l1d.rdata_b;
  assign rdata_b_al = rdata_b_unalign >> (raddr_b[OFFW-1:0] * 8);
`ifdef RAPT_RV64
  assign rdata_b_word = ({XLEN{ralu_b == `RAPT_ALU_LW__}}
                          & {{XLEN-32{rdata_b_al[31]}}, rdata_b_al[31:0]})
                      | ({XLEN{ralu_b == `RAPT_ALU_LWU_}}
                          & {{XLEN-32{1'b0}}, rdata_b_al[31:0]})
                      | ({XLEN{ralu_b == `RAPT_ALU_LD__}} & rdata_b_al);
`else
  assign rdata_b_word = {XLEN{ralu_b == `RAPT_ALU_LW__}} & rdata_b_al;
`endif
  assign exu_lsu.rdata_b = (
      ({XLEN{ralu_b == `RAPT_ALU_LB__}} & {{XLEN-8{rdata_b_al[7]}}, rdata_b_al[7:0]})
    | ({XLEN{ralu_b == `RAPT_ALU_LBU_}} & {{XLEN-8{1'b0}}, rdata_b_al[7:0]})
    | ({XLEN{ralu_b == `RAPT_ALU_LH__}} & {{XLEN-16{rdata_b_al[15]}}, rdata_b_al[15:0]})
    | ({XLEN{ralu_b == `RAPT_ALU_LHU_}} & {{XLEN-16{1'b0}}, rdata_b_al[15:0]})
    | rdata_b_word
    );
  // A downstream ready cannot complete a locally blocked query. Qualify it
  // with the admitted B request, including SQ alias and alignment checks.
  assign exu_lsu.rready_b = fwd_hit_b || (lsu_l1d.rvalid_b && lsu_l1d.rready_b);
  assign exu_lsu.rretry_b = exu_lsu.rvalid_b && !fwd_hit_b
                         && (b_local_block || load_in_sq_b
                             || (lsu_l1d.rvalid_b && lsu_l1d.rretry_b));
`else
  assign lsu_l1d.rvalid_b = 1'b0;
  assign lsu_l1d.raddr_b  = '0;
  assign lsu_l1d.ralu_b   = '0;
  assign exu_lsu.rdata_b  = '0;
  assign exu_lsu.rready_b = 1'b0;
  assign exu_lsu.rretry_b = 1'b0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic _unused_hum_lsu;
  assign _unused_hum_lsu = exu_lsu.rvalid_b ^ (^exu_lsu.raddr_b)
                         ^ (^exu_lsu.ralu_b) ^ lsu_l1d.rready_b ^ lsu_l1d.rretry_b
                         ^ (^lsu_l1d.rdata_b);
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  // --- Pre-split PMP check on the ORIGINAL misaligned address ---
  // The MA-split path below turns a misaligned load into aligned requests;
  // L1D's PMP sees only those beat addresses and cannot
  // detect a partial-region violation that straddles a PMP boundary.
  // Check the un-split access here so partial matches trap correctly.
  assign lsu_eff_priv = exu_lsu.rcontext.eff_priv;

  // ==========================================================================
  //  Misaligned store support
  //    SW/SH at `waddr[OFFW-1:0]` crossing a word (RV32) / dword (RV64)
  //    boundary is split into aligned beats.  Beat 0 is aligned down and its
  //    mask/data are shifted into the affected low lanes; this also ensures
  //    the AXI transfer itself never crosses a 4-KiB boundary.  Beat 1 drives
  //    the next aligned address with the spilled bytes shifted down to byte 0.
  // ==========================================================================
  logic [XLEN-1:0] ma_waddr_lo;
  logic [XLEN-1:0] ma_waddr_hi;
  logic [XLEN-1:0] ma_waddr_third;
  logic [7:0]      ma_walu_hi;
  logic [7:0]      ma_walu_lo;
  logic [7:0]      ma_walu_third;
  logic [XLEN-1:0] ma_wdata_lo;
  logic [XLEN-1:0] ma_wdata_hi;
  logic [XLEN-1:0] ma_wdata_third;

  always_comb begin
    unique case (ralu[1:0])
      2'b00:   lsu_load_size_m1 = 4'd0;
      2'b01:   lsu_load_size_m1 = 4'd1;
      2'b10:   lsu_load_size_m1 = 4'd3;
      2'b11:   lsu_load_size_m1 = 4'd7;
      default: lsu_load_size_m1 = 4'd3;
    endcase
    if (exu_lsu.fp_rdata64_req) lsu_load_size_m1 = 4'd7;
  end
  rapt_pmp #(
      .XLEN(XLEN)
  ) u_pmp_load_lsu (
      .addr   (rapt_pkg::canonical_paddr(raddr)),
      .size_m1(lsu_load_size_m1),
      .priv   (lsu_eff_priv),
      .op_r   (1'b1),
      .op_w   (1'b0),
      .op_x   (1'b0),
      .pmp_raw_addr   (pmp_state.pmp_raw_addr),
      .pmp_napot_mask (pmp_state.pmp_napot_mask),
      .pmp_cfg_r      (pmp_state.pmp_cfg_r),
      .pmp_cfg_w      (pmp_state.pmp_cfg_w),
      .pmp_cfg_x      (pmp_state.pmp_cfg_x),
      .pmp_cfg_l      (pmp_state.pmp_cfg_l),
      .pmp_mode_off   (pmp_state.pmp_mode_off),
      .pmp_mode_tor   (pmp_state.pmp_mode_tor),
      .pmp_mode_na4   (pmp_state.pmp_mode_na4),
      .pmp_mode_napot (pmp_state.pmp_mode_napot),
      .fault  (pmp_load_fault_raw),
      .fault_lo_o()
  );

  // Aligned request addresses. MA_X is only used by an unaligned RV32 FLD.
  logic [XLEN-1:0] ma_raddr_lo, ma_raddr_hi, ma_raddr_x;
  logic ma_load_third;
  assign ma_raddr_lo = {raddr[XLEN-1:OFFW], {OFFW{1'b0}}};
  // Adding a beat can change the retained sign bit or wrap a masked GPA.
  assign ma_raddr_hi = XLEN'(rapt_pkg::mask_pointer(
      64'(ma_raddr_lo + XLEN'(XLEN/8)), exu_lsu.rpmm, exu_lsu.rpmm_sext
  ));
  assign ma_raddr_x  = ma_raddr_hi + XLEN'(XLEN/8);
  assign ma_load_third = (XLEN == 32) && exu_lsu.fp_rdata64_req
                       && (raddr[OFFW-1:0] != '0);

  // Merge aligned words so byte 0 of the result corresponds to `raddr`.
  // Integer results use hi:lo; RV32 FLD uses x:hi:lo to cover a possible
  // three-word span.
  logic [2*XLEN-1:0] ma_cat;
  logic [3*XLEN-1:0] ma_cat3;
  logic [XLEN-1:0]   ma_merged;
  logic [$clog2(2*XLEN)-1:0] ma_shift;
  assign ma_shift  = {{($clog2(2*XLEN)-OFFW-3){1'b0}}, raddr[OFFW-1:0], 3'b000};
  assign ma_cat    = {ma_hi_data, ma_lo_data};
  assign ma_cat3   = {ma_x_data, ma_hi_data, ma_lo_data};
  assign ma_merged = ma_cat[ma_shift +: XLEN];

  // Address/rvalid muxing toward the L1D interface.
  logic [XLEN-1:0] ma_req_addr;
  logic [4:0]      ma_req_alu;
`ifdef RAPT_RV64
  localparam logic [4:0] MaLoadAlu = `RAPT_ALU_LD__;
`else
  localparam logic [4:0] MaLoadAlu = `RAPT_ALU_LW__;
`endif
  // Select the split footprint from the held request and registered PMP verdict.
  // Forwarding/conflict arbitration controls admission only, never the L1D
  // address or permission-check payload. Faulting and atomic requests retain
  // their original address/width.
  logic ma_split_payload;
  assign ma_split_payload = ma_span && !exu_lsu.atomic_lock && !pmp_load_fault_lsu;
  assign ma_req_addr = (ma_state == MA_X)  ? ma_raddr_x
                     : (ma_state == MA_HI) ? ma_raddr_hi
                     : (ma_split_payload)   ? ma_raddr_lo
                     :                        raddr;
  // Force an aligned word/dword load opcode during the split so the L1D
  // never sees a "misaligned" request.
  assign ma_req_alu = (ma_state == MA_HI || ma_state == MA_X || ma_split_payload)
                    ? MaLoadAlu : ralu;
  logic [4:0] ma_beat_start, ma_check_start, ma_check_end;
  assign ma_beat_start = ma_state == MA_X ? 5'(2*XLEN/8)
                       : ma_state == MA_HI ? 5'(XLEN/8) : 5'd0;
  assign ma_check_start = ma_beat_start == 0 ? 5'(raddr[OFFW-1:0]) : ma_beat_start;
  assign ma_check_end = ma_end_offset < ma_beat_start + 5'(XLEN/8)
                       ? ma_end_offset : ma_beat_start + 5'(XLEN/8);
  assign lsu_l1d.rorig_size_m1 = lsu_load_size_m1;
  assign lsu_l1d.rcheck_valid = ma_state == MA_HI || ma_state == MA_X || ma_split_payload;
  assign lsu_l1d.rcheck_offset = 3'(ma_check_start - ma_beat_start);
  assign lsu_l1d.rcheck_size_m1 = 4'(ma_check_end - ma_check_start - 5'd1);

  // ==========================================================================
  //  Load data path -- uses the split-merge result when ma_state == MA_DONE.
  // ==========================================================================
  // logic [7:0] wstrb;
  // assign wstrb = (
  //          ({8{ralu == `RAPT_ALU_SB}} & 8'h1) |
  //          ({8{ralu == `RAPT_ALU_SH}} & 8'h3) |
  //          ({8{ralu == `RAPT_ALU_SW}} & 8'hf)
  //        );

  assign rdata_unalign = (raddr_valid && fwd_hit) ? fwd_data
                      : (ma_state == MA_DONE)     ? ma_merged
                      :                             lsu_l1d.rdata;
  // For the split path the merged word already starts at byte 0, so skip the
  // single-shot alignment shift.
  assign rdata = (ma_state == MA_DONE)
               ? rdata_unalign
               : (rdata_unalign >> (raddr[OFFW-1:0] * 8));

  assign exu_lsu.fp_rdata64_valid = exu_lsu.fp_rdata64_req
                && ((ma_state == MA_DONE) || (lsu_l1d.rvalid && lsu_l1d.rready));
  assign exu_lsu.fp_rdata64 = (XLEN == 32)
            ? ma_cat3[$clog2(3*XLEN)'(ma_shift) +: 64]
            : {{(64-XLEN){1'b0}}, rdata};

  logic [XLEN-1:0] rdata_word;
`ifdef RAPT_RV64
  assign rdata_word = ({XLEN{ralu == `RAPT_ALU_LW__}} & {{XLEN-32{rdata[31]}}, rdata[31:0]})
                    | ({XLEN{ralu == `RAPT_ALU_LWU_}} & {{XLEN-32{1'b0}}, rdata[31:0]})
                    | ({XLEN{ralu == `RAPT_ALU_LD__}} & rdata);
`else
  assign rdata_word = {XLEN{ralu == `RAPT_ALU_LW__}} & rdata;
`endif
  assign exu_lsu.rdata = (
      ({XLEN{ralu == `RAPT_ALU_LB__}} & {{XLEN-8{rdata[7]}}, rdata[7:0]})
    | ({XLEN{ralu == `RAPT_ALU_LBU_}} & {{XLEN-8{1'b0}}, rdata[7:0]})
    | ({XLEN{ralu == `RAPT_ALU_LH__}} & {{XLEN-16{rdata[15]}}, rdata[15:0]})
    | ({XLEN{ralu == `RAPT_ALU_LHU_}} & {{XLEN-16{1'b0}}, rdata[15:0]})
    | rdata_word
    );
  // A split beat can raise a real page/access fault, especially when the high
  // beat crosses into a differently mapped page.  Hold that fault until the
  // original instruction completes; never expose partially merged data.
  logic ma_active;
  assign ma_active = (ma_state != MA_IDLE) || ma_load_req;
  // Raise the pre-split PMP trap on the cycle the request is seen, so the
  // IOQ retires the load as a trap without touching the cache.
  logic lsu_pmp_trap;
  assign lsu_pmp_trap = !exu_lsu.atomic_lock && raddr_valid && ma_span
                     && pmp_load_decided && pmp_load_fault_lsu
                     && !fwd_hit && !load_in_sq
                     && (ma_state == MA_IDLE);
  assign exu_lsu.trap = lsu_pmp_trap ? 1'b1
                      : (raddr_valid && fwd_hit) ? 1'b0
                      : (ma_state == MA_DONE) ? ma_fault
                      : ma_active             ? 1'b0
                      :                         lsu_l1d.trap;
  assign exu_lsu.cause = lsu_pmp_trap ? `RAPT_CAUSE_LOAD_ACC_FAULT
                         : ((ma_state == MA_DONE) && ma_fault) ? ma_fault_cause
                                       : lsu_l1d.cause;
  // The first split beat may align below the architectural address. Later
  // faulting beats identify the actually accessed portion (e.g. next page).
  assign exu_lsu.tval = (ma_state == MA_DONE && ma_fault) ? ma_fault_tval : raddr;
`ifdef RAPT_H_EXTENSION
  assign exu_lsu.gpaddr = (ma_state == MA_DONE && ma_fault) ? ma_fault_gpaddr : lsu_l1d.gpaddr;
  assign exu_lsu.gptw = (ma_state == MA_DONE && ma_fault) ? ma_fault_gptw : lsu_l1d.gptw;
`endif
  assign exu_lsu.difftest_skip = (raddr_valid && fwd_hit) ? 1'b0
                              : (ma_state == MA_DONE) ? (ma_skip && !ma_fault)
                              : ma_active             ? 1'b1
                              :                         lsu_l1d.difftest_skip;
  // rready contract:
  //  - aligned hit / forward: one-cycle rready pulse (as before)
  //  - MA split:              hold rready low during LO/HI/X beats; raise it
  //                           once merged data is parked in MA_DONE.
  //  - pre-split PMP trap:    pulse rready immediately so IOQ retires.
  assign exu_lsu.rready = lsu_pmp_trap
                       || (raddr_valid && fwd_hit)
                       || (ma_state == MA_DONE)
                       || (lsu_l1d.rvalid && lsu_l1d.rready
                                        && !ma_load_req && ma_state == MA_IDLE);
  assign exu_lsu.rmiss = lsu_l1d.rvalid && lsu_l1d.rmiss && !cmu_bcast.flush_pipe;
  assign exu_lsu.miss_wake = lsu_l1d.miss_wake;
  assign lsu_l1d.replay_allowed = !ma_load_req && ma_state == MA_IDLE
      && !exu_lsu.atomic_lock && !exu_lsu.fp_rdata64_req;
  assign exu_lsu.rretry = lsu_l1d.rvalid && lsu_l1d.rretry
      && !cmu_bcast.flush_pipe;

  always_comb begin
    state_store_next = state_store;
    if (lsu_l1d.wvalid && lsu_l1d.wready) begin
      if (lsu_l1d.werr) state_store_next = LS_S_V;
      else begin
        unique case (state_store)
          LS_S_V: state_store_next = ma_store_span && !lsu_l1d.wzero ? LS_S_HI_V : LS_S_V;
          LS_S_HI_V: state_store_next = ma_store_third ? LS_S_X_V : LS_S_V;
          default: state_store_next = LS_S_V;
        endcase
      end
    end
  end

  always_ff @(posedge clock) begin
    if (reset) state_store <= LS_S_V;
    else state_store <= state_store_next;
  end

  assign lsu_l1d.rprobe = 1'b0;
  assign lsu_l1d.rpair = 1'b0;
  assign lsu_l1d.wpair = 1'b0;
  assign lsu_l1d.wdata_hi = '0;
  assign lsu_l1d.wprecise = 1'b0;
  assign lsu_l1d.raddr = ma_req_addr;
`ifdef RAPT_H_EXTENSION
  assign lsu_l1d.rguest = csr_bcast.eff_data_guest;
  assign lsu_l1d.rexec = 1'b0;
`endif
  assign lsu_l1d.rcontext = exu_lsu.rcontext;
  assign lsu_l1d.rcontext_b = exu_lsu.rcontext_b;
  assign lsu_l1d.ralu = ma_req_alu;
  assign lsu_l1d.rmisaligned = |(raddr & XLEN'(lsu_load_size_m1));
  assign lsu_l1d.rvalid = (ma_state == MA_HI) || (ma_state == MA_X)
                       || (raddr_valid && !load_in_sq
                                       && !mmio_load_blocked
                                       // A split's first beat waits for its PMP decision.
                                       && (!ma_span || exu_lsu.atomic_lock || pmp_load_decided)
                                       && (ma_state == MA_IDLE));
  assign lsu_l1d.atomic_lock = exu_lsu.atomic_lock;
  assign lsu_l1d.ordered = exu_lsu.ordered && sq_all_empty;
  assign lsu_l1d.rpc_hash = exu_lsu.pc[12:1];

  // Misalign-split FSM.
  // Beat data is read only in MA_DONE (merged result), so its flops are
  // don't-care in MA_IDLE (same principle as rapt_prf); only the FSM state
  // needs reset.
  always_ff @(posedge clock) begin
    unique case (ma_state)
      MA_IDLE: begin
        if (ma_load_req && lsu_l1d.rready) begin
          ma_skip <= lsu_l1d.difftest_skip;
          ma_fault <= lsu_l1d.trap;
          ma_fault_cause <= lsu_l1d.cause;
          ma_fault_tval <= raddr;
`ifdef RAPT_H_EXTENSION
          ma_fault_gpaddr <= lsu_l1d.gpaddr;
          ma_fault_gptw <= lsu_l1d.gptw;
`endif
          if (lsu_l1d.trap) begin
            ma_state <= MA_DONE;
          end else begin
            ma_lo_data <= lsu_l1d.rdata;
            ma_state <= MA_HI;
          end
        end
      end
      MA_HI: begin
        if (lsu_l1d.rready) begin
          ma_skip <= ma_skip || lsu_l1d.difftest_skip;
          ma_fault <= lsu_l1d.trap;
          ma_fault_cause <= lsu_l1d.cause;
          ma_fault_tval <= ma_req_addr;
`ifdef RAPT_H_EXTENSION
          ma_fault_gpaddr <= lsu_l1d.gpaddr;
          ma_fault_gptw <= lsu_l1d.gptw;
`endif
          if (!lsu_l1d.trap) ma_hi_data <= lsu_l1d.rdata;
          ma_state <= (!lsu_l1d.trap && ma_load_third) ? MA_X : MA_DONE;
        end
      end
      MA_X: begin
        if (lsu_l1d.rready) begin
          ma_skip <= ma_skip || lsu_l1d.difftest_skip;
          ma_fault <= lsu_l1d.trap;
          ma_fault_cause <= lsu_l1d.cause;
          ma_fault_tval <= ma_req_addr;
`ifdef RAPT_H_EXTENSION
          ma_fault_gpaddr <= lsu_l1d.gpaddr;
          ma_fault_gptw <= lsu_l1d.gptw;
`endif
          if (!lsu_l1d.trap) ma_x_data <= lsu_l1d.rdata;
          ma_state <= MA_DONE;
        end
      end
      MA_DONE: begin
        // The IOQ may switch directly to another load after this response;
        // release ownership on the handshake instead of requiring an
        // otherwise-unrelated rvalid bubble.
        if (!exu_lsu.rvalid || exu_lsu.rready) begin
          ma_state <= MA_IDLE;
          ma_fault <= 1'b0;
        end
      end
      default: ma_state <= MA_IDLE;
    endcase
    // Cancellation discards ownership after data updates; no beat is published.
    if (reset || cmu_bcast.flush_pipe || exu_lsu.rretry) begin
      ma_state <= MA_IDLE;
      ma_fault <= 1'b0;
      ma_skip <= 1'b0;
    end
  end

  rapt_store_beats #(
      .XLEN(XLEN)
  ) u_store_beats (
      .waddr(waddr),
      .waddr_hi({sq_paddr_hi[sq_head_next], {WordOffBits{1'b0}}}),
      .wdata(wdata),
      .wdata64(wdata64),
      .wfp64(wfp64),
      .walu(walu),
      .waddr_third({sq_paddr_third[sq_head_next], {WordOffBits{1'b0}}}),
      .ma_store_span(ma_store_span_next),
      .ma_store_third(ma_store_third_next),
      .ma_waddr_lo(ma_waddr_lo),
      .ma_waddr_hi(ma_waddr_hi),
      .ma_waddr_third(ma_waddr_third),
      .ma_wdata_lo(ma_wdata_lo),
      .ma_wdata_hi(ma_wdata_hi),
      .ma_wdata_third(ma_wdata_third),
      .ma_walu_lo(ma_walu_lo),
      .ma_walu_hi(ma_walu_hi),
      .ma_walu_third(ma_walu_third)
  );

  logic cbo_zero_active;
  logic [XLEN-1:0] cbo_zero_addr;
  assign cbo_zero_active = walu == `RAPT_CBO_ZERO_WALU && state_store_next == LS_S_V;
  assign cbo_zero_addr = {waddr[XLEN-1:6], 6'b0};

  // Make this decision before offering a new head. Once valid goes high
  // even an unacknowledged bus write can already own downstream state.
  wire pair_ready = (!lsu_l1d.wvalid || sq_drain_fire) && wvalid
      && state_store_next == LS_S_V && sq_valid[sq_follow_next]
      && sq_committed[sq_head_next] && sq_committed[sq_follow_next]
      && !sq_context_invalidated && !sq_stale_context[sq_head_next]
      && !sq_stale_context[sq_follow_next] && sq_pair_word[sq_follow_next];
  wire [WordBytes-1:0] older_lanes = sq_merge_lanes[sq_head_next];
  wire [WordBytes-1:0] younger_lanes = sq_merge_lanes[sq_follow_next];
  wire [WordBytes-1:0] pair_lanes = older_lanes | younger_lanes;
  wire covered = !(|(older_lanes & ~younger_lanes));
  // Enumerate the aligned scalar writes the existing L1D/bus can encode.
  // The lane sets are already known to belong to one physical RAM word.
  logic [WordOffBits-1:0] pair_offset;
  logic [7:0] pair_strobe;
  always_comb begin
    pair_offset = '0;
    pair_strobe = '0;
    for (int bytes = 2; bytes <= WordBytes; bytes *= 2) begin
      for (int start = 0; start < WordBytes; start += bytes) begin
        if (pair_lanes == WordBytes'(((1 << bytes) - 1) << start)) begin
          pair_offset = WordOffBits'(start);
          pair_strobe = 8'((1 << bytes) - 1);
        end
      end
    end
  end
  wire [XLEN-1:0] older_word = wdata << (8 * waddr[WordOffBits-1:0]);
  wire [XLEN-1:0] younger_word = sq_wdata[sq_follow_next]
      << (8 * sq_paddr[sq_follow_next][WordOffBits-1:0]);
  logic [XLEN-1:0] pair_word;
  for (genvar b = 0; b < WordBytes; b++) begin : g_merge_byte
    assign pair_word[b*8+:8] = younger_lanes[b] ? younger_word[b*8+:8] : older_word[b*8+:8];
  end
  wire merged_ack = merged_write_q && lsu_l1d.wvalid && lsu_l1d.wready && !lsu_l1d.werr;
  wire merge_offer = pair_ready && !covered && (|pair_strobe) && !merged_ack;
  // A covered predecessor needs no write. For a combined offer both owners
  // stay forwardable through its response. On success the following entry
  // returns its credit without issuing again. On error it gets its own write.
  // Other harts only see stores that are written. Skip at most 1024 in a row,
  // or a loop of stores to one word would hide all of them. Each write probes
  // the line and can restart a refill in another hart. A much lower limit
  // could therefore starve loads there.
  logic [10:0] covered_run;
  wire skip_covered = pair_ready && covered && !covered_run[10];
  wire skip_write = merged_ack || skip_covered;
  always_ff @(posedge clock) begin
    if (reset) begin
      skip_write_q <= 1'b0;
      merged_write_q <= 1'b0;
      covered_run <= '0;
    end else if (!lsu_l1d.wvalid || lsu_l1d.wready) begin
      skip_write_q <= skip_write;
      merged_write_q <= merge_offer;
      covered_run <= skip_covered ? covered_run + 1'b1 : '0;
    end
  end

  // Capture the next head/beat, including a commit on this edge. No entry is
  // popped into this view: forwarding, empty and fence checks keep seeing it.
  // A response can select the following beat or owner on the same edge, so
  // a ready L1D still accepts one committed single-beat store every cycle.
  always_ff @(posedge clock) begin
    if (reset) begin
      lsu_l1d.wvalid <= 1'b0;
      lsu_l1d.wmore <= 1'b0;
    end else begin
      lsu_l1d.wvalid <= wvalid && !skip_write;
      lsu_l1d.wmore <= sq_valid[sq_follow_next] && !sq_drain_oh[sq_follow_next]
          && (sq_committed[sq_follow_next] || sq_commit_oh[sq_follow_next]);
    end
    ma_store_span <= ma_store_span_next;
    ma_store_third <= ma_store_third_next;
    lsu_l1d.wzero <= cbo_zero_active;
    lsu_l1d.wpbmt <= (state_store_next == LS_S_HI_V) ? sq_pbmt[sq_head_next][1]
        : (state_store_next == LS_S_X_V) ? sq_pbmt[sq_head_next][2] : sq_pbmt[sq_head_next][0];
    if (!lsu_l1d.wvalid || lsu_l1d.wready) begin
      lsu_l1d.waddr <= merge_offer ? {waddr[XLEN-1:WordOffBits], pair_offset}
        : cbo_zero_active ? cbo_zero_addr
        : (state_store_next == LS_S_HI_V) ? ma_waddr_hi
        : (state_store_next == LS_S_X_V) ? ma_waddr_third
        : ma_store_span_next ? ma_waddr_lo : waddr;
      lsu_l1d.walu <= merge_offer ? pair_strobe : cbo_zero_active ? CboBusWstrb
        : (state_store_next == LS_S_HI_V) ? ma_walu_hi
        : (state_store_next == LS_S_X_V) ? ma_walu_third : ma_walu_lo;
      lsu_l1d.wdata <= merge_offer ? pair_word >> (8 * pair_offset) : cbo_zero_active ? '0
        : (state_store_next == LS_S_HI_V) ? ma_wdata_hi
        : (state_store_next == LS_S_X_V) ? ma_wdata_third
        : ma_store_span_next ? ma_wdata_lo : wdata;
    end
  end

  // ==========================================================================
  //  Assertions (enable with +define+RAPT_ASSERT_EN)
  //  Category legend:
  //    COMMIT_ORDER   : in-order commit marks the oldest speculative entry
  //    HANDSHAKE      : queue capacity / ready-valid contract
  //    FLUSH_ROLLBACK : flush drops exactly the speculative region
  // ==========================================================================

  `RAPT_SVA_IMPLY(clock, reset, LSU_SPLIT_PAYLOAD_ADMISSION, lsu_l1d.rvalid && ma_state == MA_IDLE,
                  ma_split_payload == ma_load_req)

  // Only accepted, non-flushed allocations consume these producer addresses.
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_LATER_BEATS_ALIGNED,
                  sq_alloc_fire && !cmu_bcast.flush_pipe && !cmu_bcast.fence_time,
                  sq_waddr_hi[WordOffBits-1:0] == '0 && sq_waddr_third[WordOffBits-1:0] == '0)

  // COMMIT_ORDER: if a store commit coincides with a flush (AMO/f_time), the
  // store being retired is the current commit-boundary entry and survives the
  // speculative rollback.
`ifdef RAPT_SVA_ACTIVE
  wire sq_commit_owner_matches = sq_valid[sq_cmt] && !sq_committed[sq_cmt]
      && sq_dest[sq_cmt] == rou_lsu.dest;
`endif
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_COMMIT_ON_FLUSH_MATCH,
                  (sq_commit_fire && (cmu_bcast.flush_pipe || cmu_bcast.fence_time)),
                  sq_commit_owner_matches)
`ifdef RAPT_RV64
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_FSD_DATA_ALIAS, sq_alloc_fire && exu_ioq_bcast.sq_fp64,
                  exu_ioq_bcast.sq_wdata == exu_ioq_bcast.sq_wdata64)
`endif

  // COMMIT_ORDER: the entry being commit-marked must exist, be speculative,
  // and belong to the store the ROB is retiring (stores commit in order, so
  // no CAM is needed -- this assertion proves that assumption holds).
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_COMMIT_ENTRY_MATCH, (sq_commit_fire),
                  sq_commit_owner_matches)

  wire sq_second_owner_matches = sq_valid[sq_cmt_second] && !sq_committed[sq_cmt_second]
      && sq_dest[sq_cmt_second] == rou_lsu.second_dest;
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_SECOND_COMMIT_OWNER, rou_lsu.second_store,
                  sq_commit_fire && sq_second_owner_matches)

  // COMMIT_ORDER: the alloc-time vaddr of the entry being committed must
  // describe the same word as the ROB's durable copy.  With DMMU enabled
  // only the page offset is invariant across translation.
  // Consequent extracted so the SVA macro argument stays short and the
  // formatter cannot rejoin it past the column limit.
  function automatic logic commit_addr_matches(input logic [SQLen-1:0] idx,
                                               input logic [XLEN-1:WordOffBits] word_addr);
    return sq_entry_context[idx].mmu_en
        ? sq_vaddr[idx][PageOffBits-1:WordOffBits] == word_addr[PageOffBits-1:WordOffBits]
        : sq_vaddr[idx][XLEN-1:WordOffBits] == word_addr;
  endfunction
`ifdef RAPT_SVA_ACTIVE
  wire first_addr_known = !$isunknown({rou_lsu.sq_vaddr, sq_vaddr[sq_cmt]});
  wire second_addr_known = !$isunknown({rou_lsu.second_sq_vaddr, sq_vaddr[sq_cmt_second]});
`endif
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_COMMIT_ADDR_PAGE_OFFSET, sq_commit_fire && first_addr_known,
                  commit_addr_matches(sq_cmt, rou_lsu.sq_vaddr[XLEN-1:WordOffBits]))
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_SECOND_COMMIT_ADDR, sq_pair && second_addr_known,
                  commit_addr_matches(sq_cmt_second, rou_lsu.second_sq_vaddr[XLEN-1:WordOffBits]))

  // HANDSHAKE: the SQ drain target slot must be a valid committed entry.
  `RAPT_SVA_IMPLY(clock, reset, LSU_RETRY_NOT_COMPLETION, exu_lsu.rretry,
                  !exu_lsu.rready && !exu_lsu.trap)
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_DRAIN_VALID, sq_drain_fire,
                  (sq_valid[sq_head] && sq_committed[sq_head]))

`ifdef RAPT_SVA_ACTIVE
  wire sq_skip_committed_ok = !lsu_l1d.wvalid && !ma_store_span
      && state_store == LS_S_V && sq_valid[sq_head] && sq_committed[sq_head];
  wire sq_merged_owners_ok = lsu_l1d.wvalid && !ma_store_span && !lsu_l1d.wzero
      && lsu_l1d.wpbmt == '0 && sq_committed[sq_head] && sq_committed[sq_head+SQLen'(1)];
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_SKIP_COMMITTED, skip_write_q, sq_skip_committed_ok)
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_MERGED_OWNERS, merged_write_q, sq_merged_owners_ok)
`endif
  // HANDSHAKE: a load/AMO blocked by an older partial store must not complete
  // via a stale L1D rready from a request that was never issued.
  // MA_DONE returns an already admitted split load. A concurrent store handoff
  // can conservatively assert load_in_sq after its beats have completed.
  `RAPT_SVA_IMPLY(clock, reset, LSU_BLOCKED_LOAD_NOT_READY,
                  (ma_state == MA_IDLE && raddr_valid && load_in_sq && !fwd_hit), (!exu_lsu.rready))

  // LR establishes its reservation in L1D and therefore cannot complete via
  // store-queue forwarding even when an older store fully covers its bytes.
  `RAPT_SVA_IMPLY(clock, reset, LSU_LR_NO_SQ_FORWARD, (raddr_valid && exu_lsu.atomic_lock),
                  (!fwd_hit))

  // HANDSHAKE: allocation requires a free slot at sq_tail.
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_ALLOC_NEEDS_READY, (sq_alloc_fire), (sq_alloc_ready))

  // HANDSHAKE: alloc/commit/drain must target distinct entries whenever two
  // of them fire in the same cycle (single-writer-per-array discipline).
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_ALLOC_COMMIT_DISTINCT, (sq_alloc_fire && sq_commit_fire),
                  !sq_commit_oh[sq_tail])
  `RAPT_SVA_IMPLY(clock, reset, LSU_SQ_COMMIT_DRAIN_DISTINCT, (sq_commit_fire && sq_drain_fire),
                  !sq_commit_oh[sq_head])

  // FLUSH_ROLLBACK: the cycle after a flush there are no speculative entries;
  // committed entries (still draining) are untouched.
  `RAPT_SVA_NEXT(clock, reset, LSU_SQ_FLUSH_ROLLBACK,
                 (cmu_bcast.flush_pipe || cmu_bcast.fence_time),
                 (sq_cmt == sq_tail && ((sq_valid & ~sq_committed) == '0)))
endmodule
/* verilator lint_on PINCONNECTEMPTY */
