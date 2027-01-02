`include "rapt.svh"

// IOQ load-request arbitration, empty-queue dispatch bypass, wake-to-request
// forwarding AGU, atomic lock admission, and B-channel lookahead issue.
module rapt_ioq_forward_req #(
    parameter type          SlotT               = rapt_pkg::dispatch_slot_t,
    parameter int unsigned  NumSlots            = 2,
    parameter int unsigned  NumCompletions      = 4,
    parameter int unsigned  IOQ_SIZE            = 8,
    parameter int unsigned  ROB_SIZE            = 32,
    parameter int unsigned  PLEN                = 7,
    parameter int unsigned  XLEN                = 64,
    parameter int unsigned  PcW                 = 32,
    parameter int unsigned  ExcludedForwardPort = 0,
    parameter bit           SpecLoadBypass      = 1'b1,
    parameter bit           PointerMasking      = 1'b0,
    parameter bit           WithCoherentDma     = 1'b0,
    localparam int unsigned IOQLen              = $clog2(IOQ_SIZE),
    localparam int unsigned ROBLen              = $clog2(ROB_SIZE),
    localparam int unsigned WordOffBits         = $clog2(XLEN / 8),
    localparam int unsigned PageOffBits         = 12
) (
    input logic clock,
    input logic reset,
    input logic flush_pipe,
    input logic [ROBLen-1:0] rob_head,
    input logic [1:0] data_pmm,
    input logic data_pmm_sext,
    input logic [IOQLen-1:0] ioq_head,
    input logic [IOQ_SIZE-1:0] head_segment,
    input logic [IOQ_SIZE-1:0] older_slots[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_valid,
    input logic [IOQ_SIZE-1:0] ioq_ren,
    input logic [IOQ_SIZE-1:0] ioq_wen,
    input logic [IOQ_SIZE-1:0] ioq_atom,
    input logic [IOQ_SIZE-1:0] ioq_trap,
    input logic [IOQ_SIZE-1:0] ioq_complete,
    input logic [IOQ_SIZE-1:0] ioq_miss_wait,
    input logic [IOQ_SIZE-1:0] ioq_needs_ordered,
    input logic [IOQ_SIZE-1:0] ioq_base_ready,
    input logic [IOQ_SIZE-1:0] ioq_data_ready,
    input logic [IOQ_SIZE-1:0] ioq_addr_ready,
    input logic [IOQ_SIZE-1:0] ioq_cacheable,
    input logic [IOQ_SIZE-1:0] ioq_guest_access,
    input logic [IOQ_SIZE-1:0] ioq_younger,
    input logic [IOQ_SIZE-1:0] ioq_cancel_mask,
    input logic [IOQ_SIZE-1:0] ioq_rob_committed,
    input logic [IOQ_SIZE-1:0] alloc_valid_mask,
    input logic cancel_pending,
    input logic [IOQ_SIZE-1:0] ioq_open_load,
    input logic [IOQ_SIZE-1:0] ioq_issue_memory_blk,
    input logic [IOQ_SIZE-1:0] ioq_older_unresolved,
    input logic [IOQ_SIZE-1:0] ioq_mdp_wait,
    input logic [ROBLen-1:0] ioq_dest[IOQ_SIZE],
    input logic [5:0] ioq_alu[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_fp_valid,
    input logic [5:0] ioq_fp_op[IOQ_SIZE],
    input logic [11:0] ioq_imm[IOQ_SIZE],
    input logic [XLEN-1:0] ioq_eff_addr[IOQ_SIZE],
    input logic [1:0] ioq_span_words[IOQ_SIZE],
    input logic [XLEN/8-1:0] byte_lanes[IOQ_SIZE],
    input rapt_pkg::mem_context_t ioq_context[IOQ_SIZE],
    input logic [PLEN-1:0] wake_source[IOQ_SIZE],
    input logic load_req_valid_q,
    input logic [IOQLen-1:0] load_req_idx_q,
    input logic lsu_rvalid,
    input logic lsu_rready,
    input logic lsu_rretry,
    input logic lsu_rmiss,
    input logic lsu_rready_b,
    input logic lsu_rretry_b,
    input logic lsu_sq_busy,
    input logic lsu_sq_drain,
    input logic l1d_atomic_lock_stall,
    input logic wb_accept,
    input logic sq_store_valid,
    input logic sq_store_wen,
    input logic head_integer_ready,
    input logic head_store_addr_valid_q,
    input logic head_store_check_valid_q,
    input logic head_store_check_fault_q,
    input logic wb_valid[NumCompletions],
    input logic [PLEN-1:0] wb_prd[NumCompletions],
    input logic [XLEN-1:0] wb_result[NumCompletions],
    input logic disp_accept[NumSlots],
    input SlotT dispatch[NumSlots],
    input logic [XLEN-1:0] dispatch_stable_addr[NumSlots],
    input logic dispatch_context_mmu_en,
    input logic [XLEN-1:0] resident_req_addr,
    input logic [XLEN-1:0] b_issue_addr,
    output logic ioq_at_rob_head,
    output logic [IOQ_SIZE-1:0] ioq_load_issue_vec,
    output logic ioq_issue_found,
    output logic [IOQLen-1:0] ioq_issue_idx,
    output logic head_is_atomic_ready,
    output logic exu_l1d_atomic_lock_req,
    output logic [IOQLen-1:0] resident_req_idx,
    output logic [IOQLen-1:0] load_req_sel_idx,
    output logic [XLEN-1:0] load_req_sel_addr,
    output logic load_req_sel_valid,
    output logic dispatch_load_found,
    output logic [XLEN-1:0] dispatch_load_addr,
    output logic [PcW-1:0] dispatch_load_pc,
    output logic [4:0] dispatch_load_alu,
    output logic dispatch_load_fp64,
    output logic [IOQ_SIZE-1:0] forward_candidate,
    output logic wake_next_fold_valid,
    output logic wake_next_req_valid,
    output logic [IOQLen-1:0] wake_next_idx,
    output logic [XLEN-1:0] wake_next_addr,
    output logic [XLEN-1:0] wake_next_raw_addr,
    output logic a_req_holds,
    output logic b_issue_found,
    output logic [IOQLen-1:0] b_issue_idx,
    output logic b_capture_spec,
    output logic [IOQLen-1:0] b_capture_idx,
    output logic b_req_valid_q,
    output logic [IOQLen-1:0] b_req_idx_q,
    output logic exu_lsu_rvalid_b,
    output logic [XLEN-1:0] exu_lsu_raddr_b,
    output rapt_pkg::mem_context_t exu_lsu_rcontext_b,
    output logic [4:0] exu_lsu_ralu_b
);
  typedef logic [XLEN/8-1:0] lane_mask_t;
  typedef logic [IOQ_SIZE-1:0] slot_mask_t;

  function automatic logic [XLEN-1:0] data_address(input logic [XLEN-1:0] raw);
    if (PointerMasking) begin
      return XLEN'(rapt_pkg::mask_pointer(64'(raw), data_pmm, data_pmm_sext));
    end else begin
      return raw;
    end
  endfunction

  function automatic lane_mask_t access_lanes(input logic [WordOffBits-1:0] offset,
                                              input logic [3:0] size_m1);
    lane_mask_t lanes;
    for (int b = 0; b < XLEN / 8; b++) begin
      logic [WordOffBits-1:0] distance;
      distance = WordOffBits'(b) - offset;
      lanes[b] = 4'(distance) <= size_m1;
    end
    return lanes;
  endfunction

  function automatic slot_mask_t oldest_slot(input slot_mask_t candidates,
                                             input slot_mask_t segment);
    slot_mask_t first, winners;
    first = candidates & segment;
    winners = |first ? first : candidates;
    return winners & (~winners + IOQ_SIZE'(1));
  endfunction

  function automatic logic [IOQLen-1:0] slot_index(input slot_mask_t onehot);
    logic [IOQLen-1:0] index;
    index = '0;
    for (int e = 0; e < IOQ_SIZE; e++) index |= IOQLen'(e) & {IOQLen{onehot[e]}};
    return index;
  endfunction

  function automatic logic fwd_req_port(input int p);
    return p != int'(ExcludedForwardPort);
  endfunction

  // === ROB-head ordered release & resident load issue arbitration ===
  logic [IOQ_SIZE-1:0] at_rob_head_q;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_ordered_release
    always_ff @(posedge clock) begin
      if (reset || flush_pipe) at_rob_head_q[e] <= 1'b0;
      else
        at_rob_head_q[e] <= ioq_valid[e] && !ioq_cancel_mask[e] && !ioq_rob_committed[e]
            && ioq_dest[e] == rob_head;
    end
    `RAPT_SVA_IMPLY(clock, reset || flush_pipe, IOQ_ALLOCATE_INVALID_SLOT, alloc_valid_mask[e],
                    !ioq_valid[e])
  end
  assign ioq_at_rob_head = at_rob_head_q[ioq_head];
`ifdef RAPT_SVA_ACTIVE
  wire head_matches_rob = ioq_dest[ioq_head] == rob_head;
`endif
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, IOQ_ORDERED_RELEASE_CURRENT,
                  ioq_at_rob_head && ioq_valid[ioq_head] && !ioq_complete[ioq_head],
                  head_matches_rob)

  always_comb begin
    for (int i = 0; i < IOQ_SIZE; i++) begin
      ioq_load_issue_vec[i] = ioq_addr_ready[i] && !ioq_miss_wait[i] && ioq_ren[i] && !ioq_wen[i]
          && !(cancel_pending && ioq_younger[i])
          && ioq_base_ready[i]
          && !ioq_complete[i]
          && ioq_data_ready[i]
          && !ioq_atom[i]
          && !ioq_issue_memory_blk[i]
          && (!ioq_needs_ordered[i] || (i == int'(ioq_head) && ioq_at_rob_head))
          && (ioq_context[i].mmu_en
              || (ioq_valid[i] && ioq_cacheable[i])
              || (i[IOQLen-1:0] == ioq_head && ioq_at_rob_head));
    end
  end

  slot_mask_t pending_issue;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_issue_candidate
    wire held_a = load_req_valid_q && load_req_idx_q == IOQLen'(e);
`ifdef RAPT_LSU_HUM
    wire held_b = b_req_valid_q && b_req_idx_q == IOQLen'(e);
`else
    wire held_b = 1'b0;
`endif
    assign pending_issue[e] = ioq_load_issue_vec[e] && !held_a && !held_b;
  end
  assign ioq_issue_found = |pending_issue;
  assign ioq_issue_idx = ioq_issue_found
      ? slot_index(oldest_slot(pending_issue, head_segment)) : ioq_head;

  // === Atomic lock & readiness ===
  logic atomic_sq_drain_q, atomic_gap_q;
  wire head_is_atomic_non_lr = ioq_valid[ioq_head] && ioq_atom[ioq_head]
      && (ioq_alu[ioq_head] != `RAPT_ATO_LR__);
  wire head_needs_atomic_lock = head_is_atomic_non_lr && ioq_at_rob_head;
  wire head_is_amo_rw_early = head_is_atomic_non_lr
      && (ioq_alu[ioq_head] != `RAPT_ATO_SC__);
  // Each atomic asks for the lock anew and with an empty store queue. The first
  // drain after its accept is then its own store. Neither younger stores nor the
  // next atomic may extend the lock: other harts cannot write in the meantime.
  wire atomic_admit = !lsu_sq_busy && !atomic_gap_q;
  wire atomic_store_accept = wb_accept && sq_store_valid && sq_store_wen && head_is_atomic_non_lr;
  wire atomic_store_done = atomic_sq_drain_q && (!lsu_sq_busy || lsu_sq_drain);
  assign exu_l1d_atomic_lock_req = (head_needs_atomic_lock && atomic_admit)
      || (atomic_sq_drain_q && lsu_sq_busy);
  always_ff @(posedge clock) begin
    if (reset) begin
      atomic_sq_drain_q <= 1'b0;
      atomic_gap_q <= 1'b0;
    end else begin
      if (atomic_store_accept) atomic_sq_drain_q <= 1'b1;
      else if (atomic_store_done) atomic_sq_drain_q <= 1'b0;
      atomic_gap_q <= atomic_store_done
          || (wb_accept && head_is_atomic_non_lr && !atomic_store_accept);
    end
  end

  // LR sets the reservation when it reads, so it waits until no older
  // instruction can squash it.
  assign head_is_atomic_ready = ioq_valid[ioq_head] && ioq_atom[ioq_head]
      && (head_is_atomic_non_lr || ioq_at_rob_head)
      && head_integer_ready
      && ioq_addr_ready[ioq_head]
      && !ioq_complete[ioq_head]
      && head_store_addr_valid_q
      && (!ioq_wen[ioq_head] || (head_store_check_valid_q && !head_store_check_fault_q))
      && (!head_is_amo_rw_early || (!l1d_atomic_lock_stall && !lsu_sq_busy))
      && ioq_base_ready[ioq_head] && ioq_data_ready[ioq_head];

  // === Empty-queue dispatch load bypass ===
  logic dispatch_memory_found;
  always_comb begin
    dispatch_memory_found = 1'b0;
    dispatch_load_found = 1'b0;
    dispatch_load_addr = '0;
    dispatch_load_pc = '0;
    dispatch_load_alu = '0;
    dispatch_load_fp64 = 1'b0;
    for (int s = 0; s < NumSlots; s++) begin
      automatic logic [XLEN-1:0] candidate_addr;
      candidate_addr = dispatch_stable_addr[s];
      if (!dispatch_memory_found
          && !(|ioq_valid) && disp_accept[s]
          && dispatch[s].uop.execute.memory.load
          && !dispatch[s].uop.execute.memory.store
          && !dispatch[s].uop.execute.memory.atomic
          && dispatch[s].stable_op1_valid
          && dispatch[s].pr1 == '0 && dispatch[s].pr2 == '0
          && !dispatch[s].uop.trap) begin
        dispatch_load_found = dispatch_context_mmu_en
            || rapt_pkg::addr_cacheable(candidate_addr);
        dispatch_load_addr = candidate_addr;
        dispatch_load_pc = dispatch[s].uop.pc;
        dispatch_load_alu = (dispatch[s].uop.execute.fp.valid
            && dispatch[s].uop.execute.fp.op == `RAPT_FP_OP_FLD)
            ? `RAPT_ALU_LD__
            : (dispatch[s].uop.execute.fp.valid
                && dispatch[s].uop.execute.fp.op == `RAPT_FP_OP_FLW)
            ? `RAPT_ALU_LW__ : dispatch[s].uop.execute.int_op.alu[4:0];
        dispatch_load_fp64 = dispatch[s].uop.execute.fp.valid
            && dispatch[s].uop.execute.fp.op == `RAPT_FP_OP_FLD;
      end
      if (disp_accept[s]) dispatch_memory_found = 1'b1;
    end
  end

  // === Wake-to-request forwarding AGU ===
  if (1'b1) begin : g_forward_request
    wire [IOQ_SIZE-1:0] selected, tag_eligible;
    wire [NumCompletions-1:0] source_match[IOQ_SIZE];
    wire [NumCompletions-1:0] selected_source, source_cacheable, excluded_source;
    logic [XLEN-1:0] request_base;
    logic [11:0] request_imm;
    logic [IOQLen-1:0] request_idx;

    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_candidate
      for (genvar p = 0; p < NumCompletions; p++) begin : g_source
        assign source_match[e][p] = fwd_req_port(
            p
        ) && !ioq_base_ready[e] && wake_source[e] != '0 && wb_valid[p] &&
            wb_prd[p] == wake_source[e];
      end
      assign tag_eligible[e] = ioq_valid[e] && ioq_ren[e] && !ioq_wen[e] && !ioq_atom[e]
          && !(cancel_pending && ioq_younger[e])
          && !ioq_complete[e] && !ioq_trap[e] && !ioq_miss_wait[e]
          && !ioq_needs_ordered[e]
          && (|source_match[e]) && ioq_data_ready[e]
          && !(load_req_valid_q && load_req_idx_q == IOQLen'(e))
          && !(b_req_valid_q && b_req_idx_q == IOQLen'(e));
    end

    assign forward_candidate = oldest_slot(tag_eligible, head_segment);
    assign selected = (!ioq_issue_found && !head_is_atomic_ready) ? forward_candidate : '0;
    for (genvar p = 0; p < NumCompletions; p++) begin : g_source_select
      wire [IOQ_SIZE-1:0] chosen, excluded;
      for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_entry
        assign chosen[e] = forward_candidate[e] && source_match[e][p];
        assign excluded[e] = forward_candidate[e] && !fwd_req_port(p) && wb_valid[p]
            && wb_prd[p] == wake_source[e];
      end
      assign selected_source[p] = |chosen;
      assign excluded_source[p] = |excluded;
      assign source_cacheable[p] = rapt_pkg::addr_pmem_offset_safe(data_address(wb_result[p]));
    end

    assign wake_next_fold_valid = (|forward_candidate) && !(|excluded_source);

    always_comb begin
      request_base = '0;
      request_imm = '0;
      request_idx = '0;
      for (int p = 0; p < NumCompletions; p++)
      request_base |= wb_result[p] & {XLEN{selected_source[p]}};
      for (int e = 0; e < IOQ_SIZE; e++) begin
        request_imm |= ioq_imm[e] & {12{forward_candidate[e]}};
        request_idx |= IOQLen'(e) & {IOQLen{forward_candidate[e]}};
      end
    end

    assign wake_next_idx = (|forward_candidate) ? request_idx : ioq_head;
    assign wake_next_raw_addr = request_base + XLEN'($signed(request_imm));
    assign wake_next_addr = data_address(wake_next_raw_addr);

    wire [XLEN-1:0] forward_addr[1];
    wire [1:0] forward_span[1];
    wire [IOQ_SIZE-1:0] forward_overlap[1];
    wire [IOQ_SIZE-1:0] older_blocked;
    assign forward_addr[0] = wake_next_addr;
    wire [3:0] forward_size_m1 = (ioq_fp_valid[request_idx]
        && ioq_fp_op[request_idx] == `RAPT_FP_OP_FLD) ? 4'd7
        : (ioq_fp_valid[request_idx] && ioq_fp_op[request_idx] == `RAPT_FP_OP_FLW) ? 4'd3
        : (4'd1 << ioq_alu[request_idx][1:0]) - 4'd1;
    wire lane_mask_t forward_lanes = access_lanes(
        wake_next_addr[WordOffBits-1:0], forward_size_m1
    );
    assign forward_span[0] = 2'((4'(wake_next_addr[WordOffBits-1:0]) + forward_size_m1)
        >> WordOffBits);

    rapt_ioq_overlap #(
        .Xlen(XLEN),
        .Entries(1),
        .ColEntries(IOQ_SIZE),
        .Rectangular(1'b1),
        .PageOnly(1'b1),
        .WordOffBits(WordOffBits),
        .PageOffBits(PageOffBits)
    ) forward_overlap_check (
        .addr(forward_addr),
        .span(forward_span),
        .col_addr(ioq_eff_addr),
        .col_span(ioq_span_words),
        .page_only(1'b1),
        .overlap(forward_overlap)
    );

    wire selected_mdp_wait = |(selected & ioq_mdp_wait);
    for (genvar o = 0; o < IOQ_SIZE; o++) begin : g_blocker
      wire byte_alias = forward_overlap[0][o] && |(forward_lanes & byte_lanes[o]);
      wire store_cbo = ioq_wen[o] && (ioq_alu[o][4:0] == `RAPT_CBO_MGMT_WALU
          || ioq_alu[o][4:0] == `RAPT_CBO_ZERO_WALU);
      wire unres_blk = !ioq_addr_ready[o]
          && (!SpecLoadBypass || !wake_next_fold_valid || selected_mdp_wait);
      wire res_alias = ioq_addr_ready[o] && byte_alias;
      wire owner_blocks = store_cbo || unres_blk || res_alias;
      assign older_blocked[o] = ioq_valid[o] && older_slots[request_idx][o]
          && (ioq_atom[o] || ((ioq_wen[o] || ioq_open_load[o]) && owner_blocks));
    end

    assign wake_next_req_valid = (|selected) && !(|older_blocked)
        && (ioq_context[request_idx].mmu_en || (|(selected_source & source_cacheable)));

`ifdef RAPT_SVA_ACTIVE
    wire selected_onehot = $onehot0(selected);
    `RAPT_SVA_IMPLY(clock, reset, FORWARDED_REQUEST_ONEHOT, !flush_pipe, selected_onehot)
`endif
  end

  // === A-channel request selection ===
  assign resident_req_idx = head_is_atomic_ready ? ioq_head : ioq_issue_idx;
  assign load_req_sel_idx = (head_is_atomic_ready || ioq_issue_found)
      ? resident_req_idx : wake_next_idx;
  assign load_req_sel_addr = (head_is_atomic_ready || ioq_issue_found)
      ? resident_req_addr : wake_next_addr;
  wire atomic_offer = !(load_req_valid_q && ioq_head == load_req_idx_q)
      && (!ioq_needs_ordered[ioq_head] || ioq_at_rob_head)
      && !ioq_miss_wait[ioq_head] && ioq_addr_ready[ioq_head] && ioq_ren[ioq_head]
      && !ioq_complete[ioq_head] && ioq_base_ready[ioq_head] && ioq_data_ready[ioq_head]
      && (ioq_context[ioq_head].mmu_en || ioq_cacheable[ioq_head] || ioq_at_rob_head);
  assign load_req_sel_valid = wake_next_req_valid
      || (head_is_atomic_ready ? atomic_offer : ioq_issue_found);

  // === Best-effort B lookahead issue (RAPT_LSU_HUM) ===
`ifdef RAPT_LSU_HUM
  logic [XLEN-1:0] b_req_addr_q;
  rapt_pkg::mem_context_t b_req_context_q;
  logic [4:0] b_req_alu_q;
  assign a_req_holds = load_req_valid_q && !(lsu_rready || lsu_rretry || lsu_rmiss);
  slot_mask_t b_candidates;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_b_candidate
    assign b_candidates[e] = pending_issue[e] && ioq_valid[e]
        && !ioq_guest_access[e] && !ioq_needs_ordered[e]
        && (!ioq_context[e].mmu_en || ioq_context[ioq_head].mmu_en)
        && !(XLEN == 32 && ioq_fp_valid[e] && ioq_fp_op[e] == `RAPT_FP_OP_FLD);
  end
  assign b_issue_found = |b_candidates;
  assign b_issue_idx = b_issue_found
      ? slot_index(oldest_slot(b_candidates, head_segment)) : ioq_head;
  assign b_capture_spec = (!b_req_valid_q || lsu_rready_b || lsu_rretry_b)
      && a_req_holds && b_issue_found && ioq_older_unresolved[b_issue_idx];
  assign b_capture_idx = b_issue_idx;
  always_ff @(posedge clock) begin
    if (!b_req_valid_q || lsu_rready_b || lsu_rretry_b) begin
      b_req_valid_q <= a_req_holds && b_issue_found;
      b_req_idx_q <= b_issue_idx;
      b_req_addr_q <= b_issue_addr;
      b_req_context_q <= ioq_context[b_issue_idx];
      b_req_alu_q <= ioq_alu[b_issue_idx][4:0];
    end
    if (reset || flush_pipe) b_req_valid_q <= 1'b0;
  end
  assign exu_lsu_rvalid_b = b_req_valid_q;
  assign exu_lsu_raddr_b = b_req_addr_q;
  assign exu_lsu_rcontext_b = b_req_context_q;
  assign exu_lsu_ralu_b = b_req_alu_q;
  logic ioq_b_request_stable;
  assign ioq_b_request_stable = exu_lsu_rvalid_b && !lsu_rready_b && !lsu_rretry_b
      && !(lsu_rvalid && (lsu_rready || lsu_rretry || lsu_rmiss));
  `RAPT_SVA_NEXT(clock, reset || flush_pipe, IOQ_B_REQUEST_STABLE, ioq_b_request_stable,
                 exu_lsu_rvalid_b && $stable({b_req_idx_q, b_req_addr_q, b_req_alu_q}))
  `RAPT_SVA_IMPLY(clock, reset, IOQ_AB_OWNERS_DISTINCT, load_req_valid_q && b_req_valid_q,
                  load_req_idx_q != b_req_idx_q)
`ifndef RAPT_SVA_ACTIVE
  wire unused_b_sva = &{1'b0, lsu_rvalid, ioq_b_request_stable};
`endif
`else
  assign a_req_holds = 1'b0;
  assign b_issue_found = 1'b0;
  assign b_issue_idx = ioq_head;
  assign b_capture_spec = 1'b0;
  assign b_capture_idx = '0;
  assign b_req_valid_q = 1'b0;
  assign b_req_idx_q = '0;
  assign exu_lsu_rvalid_b = 1'b0;
  assign exu_lsu_raddr_b = '0;
  assign exu_lsu_rcontext_b = '0;
  assign exu_lsu_ralu_b = '0;
  wire unused_hum = &{
    1'b0,
    ioq_guest_access,
    ioq_older_unresolved,
    lsu_rvalid,
    lsu_rready,
    lsu_rretry,
    lsu_rmiss,
    lsu_rready_b,
    lsu_rretry_b,
    b_issue_addr
  };
`endif

  if (!PointerMasking) begin : g_no_pmm
    wire unused_pmm = &{1'b0, data_pmm, data_pmm_sext};
  end
  if (!SpecLoadBypass) begin : g_no_spec
    wire unused_mdp = &{1'b0, ioq_mdp_wait};
  end
`ifndef RAPT_SVA_ACTIVE
  wire unused_alloc_sva = ^alloc_valid_mask;
`endif
endmodule
