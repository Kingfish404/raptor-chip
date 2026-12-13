`include "rapt.svh"

// IOQ load/store completion resolution, AMO ALU, early broadcast arbitration,
// SQ handoff payload generation, and dual-pop retirement control.
module rapt_ioq_completion #(
    parameter type          CompletionT    = rapt_pkg::completion_t,
    parameter int unsigned  NumSlots       = 2,
    parameter int unsigned  IOQ_SIZE       = 8,
    parameter int unsigned  ROB_SIZE       = 32,
    parameter int unsigned  PLEN           = 7,
    parameter int unsigned  RLEN           = 5,
    parameter int unsigned  XLEN           = 64,
    parameter int unsigned  PcW            = 32,
    parameter int unsigned  GenBits        = 4,
    localparam int unsigned IOQLen         = $clog2(IOQ_SIZE),
    localparam int unsigned ROBLen         = $clog2(ROB_SIZE),
    localparam int unsigned WordOffBits    = $clog2(XLEN / 8),
    localparam int unsigned PageOffBits    = 12,
    localparam int unsigned PaddrW         = `RAPT_PADDR_BITS,
    localparam int          LaneBits       = (NumSlots > 1) ? $clog2(NumSlots) : 1,
    localparam int unsigned PayloadBits    = GenBits + PLEN + RLEN
) (
    input logic clock,
    input logic reset,
    input logic completion_kill,
    input logic flush_pipe,
    input logic wb_accept,
    input logic [XLEN-1:0] csr_tvec,
    input logic [IOQLen-1:0] ioq_head,
    input logic [IOQLen-1:0] ioq_head_plus1,
    input logic [IOQ_SIZE-1:0] head_segment,
    input logic [IOQ_SIZE-1:0] older_slots[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_valid,
    input logic [IOQ_SIZE-1:0] ioq_ren,
    input logic [IOQ_SIZE-1:0] ioq_wen,
    input logic [IOQ_SIZE-1:0] ioq_atom,
    input logic [IOQ_SIZE-1:0] ioq_acquire,
    input logic ioq_word[IOQ_SIZE],
    input logic ioq_c[IOQ_SIZE],
    input logic [PcW-1:0] ioq_pc[IOQ_SIZE],
    input logic [5:0] ioq_alu[IOQ_SIZE],
    input logic [ROBLen-1:0] ioq_dest[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_fp_valid,
    input logic [5:0] ioq_fp_op[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_trap,
    input logic [IOQ_SIZE-1:0] ioq_mmu_en,
    input logic [IOQ_SIZE-1:0] ioq_complete,
    input logic [IOQ_SIZE-1:0] ioq_load_trap,
    input logic [IOQ_SIZE-1:0] ioq_load_skip,
    input logic [XLEN-1:0] ioq_rdata_head,
    input logic [XLEN-1:0] ioq_rdata_early,
    input logic [5:0] ioq_load_cause_head,
    input logic [XLEN-1:0] ioq_load_tval_head,
`ifdef RAPT_H_EXTENSION
    input logic [XLEN-1:2] ioq_load_gpaddr_head,
    input logic ioq_load_gptw_head,
    input logic [XLEN-1:2] lsu_gpaddr,
    input logic lsu_gptw,
    input logic [XLEN-1:2] head_store_check_gpaddr_q,
    input logic head_store_check_gptw_q,
`endif
    input rapt_pkg::mem_context_t ioq_context_head,
    input logic ioq_base_ready_head,
    input logic ioq_data_ready_head,
    input logic [IOQ_SIZE-1:0] ioq_spec_poison,
    input logic [IOQ_SIZE-1:0] spec_kill_live,
    input logic [IOQ_SIZE-1:0] early_bcast_memory_blk,
    input logic cancel_pending,
    input logic [IOQ_SIZE-1:0] ioq_younger,
    input logic [IOQ_SIZE-1:0] alloc_valid_mask,
    input logic [IOQ_SIZE-1:0] ioq_cancel_mask,
    input logic load_req_valid_q,
    input logic [IOQLen-1:0] active_idx,
    input logic b_req_valid_q,
    input logic [IOQLen-1:0] b_req_idx_q,
    input logic lsu_rvalid,
    input logic lsu_rready,
    input logic [XLEN-1:0] lsu_rdata,
    input logic [63:0] lsu_fp_rdata64,
    input logic lsu_trap,
    input logic [XLEN-1:0] lsu_cause,
    input logic [XLEN-1:0] lsu_tval,
    input logic lsu_difftest_skip,
    input logic lsu_rvalid_b,
    input logic lsu_rready_b,
    input logic [XLEN-1:0] lsu_rdata_b,
    input logic lsu_stq_ready,
    input logic head_integer_ready,
    input logic [XLEN-1:0] head_store_data,
    input logic head_fpr_ready,
    input logic [63:0] head_fp_word,
    input logic [63:0] replay_fp_word,
    input logic [XLEN-1:0] head_store_vaddr,
    input logic [4:0] head_store_walu,
    input logic head_is_cbo_mgmt,
    input logic [XLEN-1:0] head_paddr,
    input logic [XLEN-1:0] head_paddr_hi,
    input logic [1:0] head_pbmt_q,
    input logic [1:0] head_pbmt_hi_q,
    input logic head_utlb_checked,
    input logic head_store_check_valid_q,
    input logic head_store_check_fault_q,
    input logic [5:0] head_store_check_cause_q,
    input logic [XLEN-1:0] head_store_check_tval_q,
    input logic [XLEN-1:0] l1d_reservation,
    input logic l1d_reservation_valid,
    input logic [3:0] l1d_reservation_size_m1,
    input logic l1d_reservation_blocked,
    input logic l1d_atomic_lock_stall,
    input logic [PayloadBits-1:0] completion_head_lane[NumSlots],
    input logic [PayloadBits-1:0] completion_a_lane[NumSlots],
    input logic [PayloadBits-1:0] completion_b_lane[NumSlots],
    input logic [PayloadBits-1:0] completion_early_lane[NumSlots],
    input logic [LaneBits-1:0] ioq_payload_lane[IOQ_SIZE],
    input logic [XLEN-1:0] completion_address,
    output CompletionT ioq_completion_result,
    output CompletionT sq_store_payload,
    output logic sq_handoff_valid,
    output logic sq_forward_pending,
    output logic [4:0] sq_handoff_alu,
    output logic [XLEN-1:0] sq_waddr_hi,
    output logic [XLEN-1:0] sq_waddr_third,
    output logic [2:0][1:0] sq_wpbmt,
    output rapt_pkg::mem_context_t sq_context,
    output logic sq_atomic,
    output logic sq_acquire,
    output logic reservation_clear,
    output logic sc_decision_ready,
    output logic reservation_match,
    output logic head_store_fault,
    output logic ioq_valid_found,
    output logic ioq_pop_two,
    output logic [1:0] ioq_pop_count,
    output logic [IOQ_SIZE-1:0] ioq_retiring_mask,
    output logic [IOQ_SIZE-1:0] ioq_early_bcasted,
    output logic early_bcast_select,
    output logic early_bcast_issue,
    output logic early_bcast_found,
    output logic early_bcast_live_a,
    output logic early_bcast_live_b,
    output logic [IOQLen-1:0] early_bcast_idx,
    output logic [IOQLen-1:0] early_idx_r,
    output logic [IOQLen-1:0] early_b_idx,
    output logic [IOQLen-1:0] bcast_idx,
    output logic head_bcast_valid
);
  typedef logic [IOQ_SIZE-1:0] slot_mask_t;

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

  wire head_is_sc = ioq_valid[ioq_head] && ioq_atom[ioq_head]
      && ioq_alu[ioq_head] == `RAPT_ATO_SC__;

  // Exact LR byte set. A smaller SC may target any naturally aligned
  // subrange, but no SC byte may extend beyond the most recent LR.
  logic [XLEN-1:0] sc_paddr;
  logic [3:0] sc_size_m1;
  logic reservation_match_live;
  assign sc_paddr = ioq_context_head.mmu_en ? head_paddr
      : rapt_pkg::canonical_paddr(head_store_vaddr);
  assign sc_size_m1 = (ioq_word[ioq_head] || XLEN == 32) ? 4'd3 : 4'd7;
  assign reservation_match_live = l1d_reservation_valid
      && sc_paddr >= l1d_reservation
      && ({1'b0, sc_paddr} + (XLEN + 1)'(sc_size_m1))
          <= ({1'b0, l1d_reservation} + (XLEN + 1)'(l1d_reservation_size_m1));
  wire sc_reservation_blocked = l1d_reservation_blocked || l1d_atomic_lock_stall;
  if (1'b1) begin : g_sc_decision_stage
    logic valid_q, match_q;
    logic [IOQLen-1:0] head_q;
    wire address_ready = head_is_sc && ioq_base_ready_head
        && ioq_data_ready_head && !ioq_mmu_en[ioq_head]
        && head_store_check_valid_q;
    always_ff @(posedge clock) begin
      if (completion_kill || ioq_valid_found || sc_reservation_blocked
          || ioq_cancel_mask[ioq_head]) begin
        valid_q <= 1'b0;
      end else begin
        valid_q <= address_ready;
        if (address_ready) begin
          head_q <= ioq_head;
          match_q <= reservation_match_live;
        end
      end
    end
    assign sc_decision_ready = valid_q && head_q == ioq_head;
    assign reservation_match = match_q;
    `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_SC_DECISION_CURRENT, head_is_sc && ioq_valid_found,
                    sc_decision_ready && reservation_match == reservation_match_live)
    `RAPT_SVA_NEXT(clock, completion_kill, IOQ_SC_NOTIFICATION_RECHECK, sc_reservation_blocked,
                   !valid_q)
  end

  // === Head completion resolution ===
  logic head_load_done, head_load_live, head_load_live_b;
  logic [XLEN-1:0] head_rdata;
  logic [63:0] head_fp_rdata64;
  logic head_trap_lsu;
  logic [5:0] head_cause_lsu;
  logic [XLEN-1:0] head_tval_lsu;
  logic head_skip_lsu;

  // Without a response stage, an ordered plain head load can complete
  // directly. With the stage enabled, completion uses captured IOQ state.
  // Store/AMO handoff to the SQ uses an independent, store-only path below,
  // so this response cannot feed back through the SQ forwarding CAM into
  // LSU rready. Atomics retain captured completion.
  assign head_load_live = !`RAPT_IOQ_LOAD_RESPONSE_STAGE && load_req_valid_q
      && active_idx == ioq_head && ioq_ren[ioq_head] && !ioq_wen[ioq_head] && !ioq_atom[ioq_head]
      && lsu_rvalid && lsu_rready && !spec_kill_live[ioq_head];
`ifdef RAPT_LSU_HUM
  assign head_load_live_b = !`RAPT_IOQ_LOAD_RESPONSE_STAGE && b_req_valid_q
      && b_req_idx_q == ioq_head && ioq_ren[ioq_head] && !ioq_wen[ioq_head] && !ioq_atom[ioq_head]
      && lsu_rvalid_b && lsu_rready_b && !spec_kill_live[ioq_head];
`else
  assign head_load_live_b = 1'b0;
`endif
  assign head_load_done = head_load_live || head_load_live_b || ioq_complete[ioq_head];
  assign head_rdata = head_load_live ? lsu_rdata
      : head_load_live_b ? lsu_rdata_b : ioq_rdata_head;
  assign head_fp_rdata64 = head_load_live ? lsu_fp_rdata64
      : head_load_live_b ? 64'(lsu_rdata_b) : head_fp_word;
  assign head_trap_lsu = head_load_live ? lsu_trap
      : head_load_live_b ? 1'b0 : ioq_load_trap[ioq_head];
  assign head_cause_lsu = head_load_live ? 6'(lsu_cause)
      : head_load_live_b ? '0 : 6'(ioq_load_cause_head);
  assign head_tval_lsu = head_load_live ? lsu_tval
      : head_load_live_b ? '0 : ioq_load_tval_head;
  assign head_skip_lsu = head_load_live ? lsu_difftest_skip
      : head_load_live_b ? 1'b0 : ioq_load_skip[ioq_head];
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] head_gpaddr_lsu;
  logic head_gptw_lsu;
  assign head_gpaddr_lsu = head_load_live ? lsu_gpaddr
      : head_load_live_b ? '0 : ioq_load_gpaddr_head;
  assign head_gptw_lsu = head_load_live ? lsu_gptw
      : head_load_live_b ? 1'b0 : ioq_load_gptw_head;
`endif

  // Atomics already wait for ioq_complete; consume that captured old value
  // directly so the live SQ/load-response mux cannot feed the AMO ALU.
  logic [XLEN-1:0] head_amo_wdata;
  logic head_amo_less_signed, head_amo_less_unsigned;
  // AMO.W comparisons use only the low 32 bits of both operands. In RV64,
  // load data is sign-extended but rs2 may contain arbitrary upper bits.
  assign head_amo_less_signed = ioq_word[ioq_head]
      ? $signed(ioq_rdata_head[31:0]) < $signed(head_store_data[31:0])
      : $signed(ioq_rdata_head) < $signed(head_store_data);
  assign head_amo_less_unsigned = ioq_word[ioq_head]
      ? ioq_rdata_head[31:0] < head_store_data[31:0]
      : ioq_rdata_head < head_store_data;
  always_comb begin
    case (ioq_alu[ioq_head])
      `RAPT_ATO_LR__: head_amo_wdata = 'b0;
      `RAPT_ATO_SC__: head_amo_wdata = head_store_data;
      `RAPT_ATO_SWAP: head_amo_wdata = head_store_data;
      `RAPT_ATO_ADD_: head_amo_wdata = head_store_data + ioq_rdata_head;
      `RAPT_ATO_XOR_: head_amo_wdata = head_store_data ^ ioq_rdata_head;
      `RAPT_ATO_AND_: head_amo_wdata = head_store_data & ioq_rdata_head;
      `RAPT_ATO_OR__: head_amo_wdata = head_store_data | ioq_rdata_head;
      `RAPT_ATO_MIN_:
        head_amo_wdata = head_amo_less_signed ? ioq_rdata_head : head_store_data;
      `RAPT_ATO_MAX_:
        head_amo_wdata = head_amo_less_signed ? head_store_data : ioq_rdata_head;
      `RAPT_ATO_MINU:
        head_amo_wdata = head_amo_less_unsigned ? ioq_rdata_head : head_store_data;
      `RAPT_ATO_MAXU:
        head_amo_wdata = head_amo_less_unsigned ? head_store_data : ioq_rdata_head;
      default: head_amo_wdata = 'b0;
    endcase
  end

  // === Writeback (IOQ -> ROB) ===
  logic head_nonatomic_ready;
  logic head_atomic_ready;
  logic publish_second;

  // Sample older ordered effects before selecting a younger completed load.
  // A new entry cannot complete on its allocation edge; after an older entry
  // retires, a stale blocked bit only delays the younger broadcast one cycle.
  logic [IOQ_SIZE-1:0] early_order_block_comb, early_order_block_q;
  slot_mask_t transient_effects, ordered_effects, early_static;
  assign transient_effects = ioq_valid & (ioq_trap | ioq_load_trap | ioq_load_skip);
  assign ordered_effects = transient_effects | (ioq_valid & ioq_atom);
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_early_order
    assign early_order_block_comb[e] = |(older_slots[e] & ordered_effects);
    // A fault or skip may arrive after the registered barrier was sampled.
    wire older_fault = |(older_slots[e] & transient_effects);
    // A published head is a completed plain load, so its immediate
    // successor has no remaining older memory or exception barrier.
    wire follows_published_head = ioq_early_bcasted[ioq_head] && ioq_head_plus1 == IOQLen'(e);
    assign early_static[e] = ioq_head != IOQLen'(e) && (follows_published_head
        || (!early_order_block_q[e] && !older_fault && !early_bcast_memory_blk[e]))
        && !ioq_spec_poison[e]
        && !(cancel_pending && ioq_younger[e])
        && ioq_valid[e] && !ioq_early_bcasted[e] && ioq_ren[e]
        && !ioq_wen[e] && !ioq_atom[e] && !ioq_trap[e] && !ioq_load_trap[e] && !ioq_load_skip[e];
  end
  always_ff @(posedge clock) begin
    if (reset || flush_pipe) early_order_block_q <= '1;
    else early_order_block_q <= early_order_block_comb;
  end

  wire slot_mask_t completed = early_static & ioq_complete;
  wire early_found_r = |completed;
  assign early_idx_r = early_found_r ? slot_index(oldest_slot(completed, head_segment)) : ioq_head;
  localparam bit LiveEarly = !`RAPT_IOQ_LOAD_RESPONSE_STAGE;
  logic early_a_static, early_b_static, early_a_live, early_b_live;
  logic [IOQLen-1:0] early_age_r, early_age_a, early_age_b;
  logic early_pick_a, early_pick_b;
  assign early_a_static = LiveEarly && load_req_valid_q && early_static[active_idx];
  assign early_a_live = early_a_static && lsu_rready && !lsu_trap && !lsu_difftest_skip;
  assign early_age_r = early_idx_r - ioq_head;
  assign early_age_a = active_idx - ioq_head;
`ifdef RAPT_LSU_HUM
  assign early_b_static = LiveEarly && b_req_valid_q && early_static[b_req_idx_q];
  assign early_b_live = early_b_static && lsu_rready_b;
  assign early_age_b = b_req_idx_q - ioq_head;
`else
  assign early_b_static = 1'b0;
  assign early_b_live = 1'b0;
  assign early_age_b = '0;
`endif

  // Age comparisons use registered indices only; the live bits arrive last.
  wire early_a_before_r = !early_found_r || early_age_a <= early_age_r;
  wire early_b_before_r = !early_found_r || early_age_b <= early_age_r;
  wire early_a_before_b = early_age_a < early_age_b;
  assign early_pick_a = early_a_live && early_a_before_r && (!early_b_live || early_a_before_b);
  assign early_pick_b = early_b_live && early_b_before_r && (!early_a_live || !early_a_before_b);
  assign early_bcast_found = early_found_r || early_a_live || early_b_live;
`ifdef RAPT_LSU_HUM
  assign early_b_idx = b_req_idx_q;
`else
  assign early_b_idx = early_idx_r;
`endif
  assign early_bcast_idx = early_pick_a ? active_idx : early_pick_b ? early_b_idx : early_idx_r;
  assign head_bcast_valid = ioq_valid_found && !ioq_early_bcasted[ioq_head];

  // An atomic head blocks every younger early broadcast. The non-atomic
  // readiness predicate is equivalent to head_bcast_valid in this case,
  // without an SC reservation comparison on the completion payload mux.
  // The registered prefix already blocks younger work behind an atomic head.
  // New entries cannot complete before the prefix has sampled their order.
  assign early_bcast_select =
      !(head_nonatomic_ready && !ioq_early_bcasted[ioq_head]) && early_bcast_found;
  // Cancellation suppresses the transfer, while the unqualified choice keeps
  // retirement/flush control out of the completion payload mux and ALU wake.
  assign early_bcast_issue = early_bcast_select && !completion_kill;
  assign publish_second = ioq_early_bcasted[ioq_head] && ioq_complete[ioq_head_plus1]
      && early_bcast_issue && wb_accept && early_bcast_idx == ioq_head_plus1;
  assign bcast_idx = early_bcast_select ? early_bcast_idx : ioq_head;

  assign ioq_pop_two = ioq_valid_found && IOQ_SIZE > 1
      && ioq_valid[ioq_head_plus1] && !(cancel_pending && ioq_younger[ioq_head_plus1])
      && (ioq_early_bcasted[ioq_head_plus1] || publish_second);
  assign ioq_pop_count = ioq_pop_two ? 2'd2 : {1'b0, ioq_valid_found};
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_retiring
    assign ioq_retiring_mask[e] = (ioq_valid_found && ioq_head == IOQLen'(e))
        || (ioq_pop_two && ioq_head_plus1 == IOQLen'(e));
  end

  // Resolve ownership once in narrow control. Each payload bit then uses
  // one entry mux rather than four candidate reads followed by a late mux.
  typedef struct packed {
    logic [PcW-1:0] pc;
    logic compressed;
    logic [5:0] alu;
    logic [ROBLen-1:0] destination;
    logic fp_valid;
    logic [5:0] fp_operation;
    logic load;
  } completion_control_t;
  localparam int ControlBits = $bits(completion_control_t);
  wire [IOQ_SIZE-1:0] completion_pick;
  completion_control_t completion_control_entry[IOQ_SIZE], completion_control;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_completion_pick
    assign completion_pick[e] = !early_bcast_select ? ioq_head == IOQLen'(e)
        : early_pick_a ? active_idx == IOQLen'(e)
        : early_pick_b ? early_b_idx == IOQLen'(e) : early_idx_r == IOQLen'(e);
    assign completion_control_entry[e] = '{
      pc: ioq_pc[e],
      compressed: ioq_c[e],
      alu: ioq_alu[e],
      destination: ioq_dest[e],
      fp_valid: ioq_fp_valid[e],
      fp_operation: ioq_fp_op[e],
      load: ioq_ren[e]
    };
  end
  always_comb begin
    completion_control = '0;
    for (int e = 0; e < IOQ_SIZE; e++) begin
      completion_control |= completion_control_entry[e] & {ControlBits{completion_pick[e]}};
    end
  end
`ifdef RAPT_SVA_ACTIVE
  wire completion_pick_onehot = $onehot(completion_pick);
  `RAPT_SVA(clock, reset, IOQ_COMPLETION_PICK_ONEHOT, completion_pick_onehot)
`endif

  assign early_bcast_live_a = early_bcast_select && early_pick_a;
  assign early_bcast_live_b = early_bcast_select && early_pick_b;

  always_ff @(posedge clock) begin
    if (reset || flush_pipe) ioq_early_bcasted <= '0;
    else begin
      if (early_bcast_issue && wb_accept) ioq_early_bcasted[early_bcast_idx] <= 1'b1;
      for (int i = 0; i < IOQ_SIZE; i++) begin
        if (alloc_valid_mask[i] || ioq_retiring_mask[i] || ioq_cancel_mask[i])
          ioq_early_bcasted[i] <= 1'b0;
      end
    end
  end

  assign sq_atomic = ioq_atom[ioq_head];
  assign sq_acquire = ioq_acquire[ioq_head];
  assign sq_context = ioq_context_head;

  typedef struct packed {
    logic [GenBits-1:0] generation;
    logic [PLEN-1:0] prd;
    logic [RLEN-1:0] rd;
  } ioq_completion_payload_t;
  ioq_completion_payload_t ioq_completion_bcast;
  assign ioq_completion_bcast = !early_bcast_select
      ? completion_head_lane[ioq_payload_lane[ioq_head]]
      : early_pick_a ? completion_a_lane[ioq_payload_lane[active_idx]]
      : early_pick_b ? completion_b_lane[ioq_payload_lane[early_b_idx]]
      : completion_early_lane[ioq_payload_lane[early_idx_r]];

  logic [XLEN-1:0] head_normal_result;
  logic [XLEN-1:0] head_final_result;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:0] head_trap_result;
`endif
  assign head_normal_result = (ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__)
      ? (reservation_match ? 0 : 1)
      : (ioq_ren[ioq_head] ? head_rdata : head_store_data);

  assign ioq_completion_result.pc = completion_control.pc;
  assign ioq_completion_result.npc = ioq_completion_result.trap
      ? `RAPT_PC_LEGALIZE(XLEN, PcW, csr_tvec)
      : completion_control.pc + PcW'(completion_control.compressed ? 2 : 4);
  assign ioq_completion_result.result = early_bcast_select
      ? (early_bcast_live_a ? lsu_rdata
        : early_bcast_live_b ? lsu_rdata_b : ioq_rdata_early)
      : head_final_result;
  assign ioq_completion_result.dest = completion_control.destination;
  assign ioq_completion_result.generation = ioq_completion_bcast.generation;
  assign ioq_completion_result.prd = ioq_completion_bcast.prd;
  assign ioq_completion_result.rd = ioq_completion_bcast.rd;
  assign ioq_completion_result.wen = early_bcast_select ? 1'b0
      : (head_is_cbo_mgmt || ioq_completion_result.trap
          || (ioq_wen[ioq_head] && !head_store_check_valid_q)) ? 1'b0
      : (ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__)
      ? (reservation_match ? 1 : 0)
      : ioq_wen[ioq_head];
  assign ioq_completion_result.alu = early_bcast_select ? completion_control.alu
      : ioq_atom[ioq_head] ? {1'b0, head_store_walu} : ioq_alu[ioq_head];

  logic [PaddrW-1:0] head_store_paddr;
  assign head_store_paddr = PaddrW'(ioq_context_head.mmu_en ? head_paddr
      : rapt_pkg::canonical_paddr(
      head_store_vaddr
  ));
  wire [PaddrW-1:0] completion_paddr = PaddrW'(rapt_pkg::canonical_paddr(completion_address));
  assign ioq_completion_result.sq_waddr = early_bcast_select
      ? XLEN'(completion_paddr) : XLEN'(head_store_paddr);

  // The next aligned beat need not be on the second page: an unaligned
  // RV32 FSD can span three words with only its third word crossing pages.
  logic [XLEN-1:0] store_beat_vaddr[3];
  logic [PaddrW-1:0] store_beat_paddr[3];
  for (genvar beat = 0; beat < 3; beat++) begin : gen_store_beat_translation
    localparam int unsigned BeatOffset = beat * (XLEN / 8);
    localparam int PageWords = 1 << (PageOffBits - WordOffBits);
    wire [PageOffBits-WordOffBits-1:0] page_word = head_store_vaddr[PageOffBits-1:WordOffBits];
    wire second_page;
    if (beat == 0) begin : g_beat0
      assign second_page = 1'b0;
    end else begin : g_beat_hi
      assign second_page = page_word >= (PageOffBits - WordOffBits)'(PageWords - beat);
    end
    assign store_beat_vaddr[beat] = {head_store_vaddr[XLEN-1:WordOffBits], {WordOffBits{1'b0}}}
        + XLEN'(BeatOffset);
    assign store_beat_paddr[beat] = PaddrW'(ioq_context_head.mmu_en
        ? {second_page ? head_paddr_hi[XLEN-1:12] : head_paddr[XLEN-1:12],
           store_beat_vaddr[beat][11:0]}
        : rapt_pkg::canonical_paddr(store_beat_vaddr[beat]));
    assign sq_wpbmt[beat] = ioq_context_head.mmu_en && !head_utlb_checked
        ? (second_page ? head_pbmt_hi_q : head_pbmt_q) : 2'b00;
  end
  assign sq_waddr_hi = XLEN'(store_beat_paddr[1]);
  assign sq_waddr_third = XLEN'(store_beat_paddr[2]);
  wire unused_beat0 = ^store_beat_paddr[0];

  assign ioq_completion_result.sq_wdata = early_bcast_select ? XLEN'(0)
      : ioq_atom[ioq_head] ? head_amo_wdata
      : ioq_fp_valid[ioq_head] && (ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSW
          || ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD
          || (ioq_fp_op[ioq_head] == `RAPT_FP_OP_ZFHMIN && ioq_wen[ioq_head]))
          ? head_fp_word[XLEN-1:0] : head_store_data;
  assign ioq_completion_result.sq_wdata64 = early_bcast_select ? '0 : head_fp_word;
  assign ioq_completion_result.sq_fp64 = !early_bcast_select && ioq_fp_valid[ioq_head]
      && ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD;

  // The SQ preloads its vacant tail before completion is accepted. Supply
  // only the registered head store's payload here: a live load response may
  // select the ROB completion but must not select the SQ's wide data inputs.
  wire sq_store_valid = sq_handoff_valid && !(ioq_ren[ioq_head] && ioq_load_trap[ioq_head]);
  always_comb begin
    sq_store_payload = '0;
    sq_store_payload.valid = sq_store_valid;
    sq_store_payload.wen = sq_store_valid;
    sq_store_payload.dest = ioq_dest[ioq_head];
    sq_store_payload.alu = {1'b0, sq_handoff_alu};
    sq_store_payload.tval = head_store_vaddr;
    sq_store_payload.sq_waddr = XLEN'(head_store_paddr);
    sq_store_payload.sq_wdata = ioq_atom[ioq_head] ? head_amo_wdata
        : ioq_fp_valid[ioq_head] && (ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSW
            || ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD
            || (ioq_fp_op[ioq_head] == `RAPT_FP_OP_ZFHMIN && ioq_wen[ioq_head]))
            ? head_fp_word[XLEN-1:0] : head_store_data;
    sq_store_payload.sq_wdata64 = head_fp_word;
    sq_store_payload.sq_fp64 = ioq_fp_valid[ioq_head]
        && ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD;
  end
`ifdef RAPT_SVA_ACTIVE
  wire store_payload_matches =
      {sq_store_payload.alu[4:0], sq_store_payload.tval, sq_store_payload.sq_waddr,
       sq_store_payload.sq_wdata, sq_store_payload.sq_wdata64, sq_store_payload.sq_fp64}
      == {ioq_completion_result.alu[4:0], ioq_completion_result.tval,
          ioq_completion_result.sq_waddr, ioq_completion_result.sq_wdata,
          ioq_completion_result.sq_wdata64, ioq_completion_result.sq_fp64};
  `RAPT_SVA_IMPLY(clock, reset || flush_pipe, IOQ_STORE_PAYLOAD_EQUIVALENT,
                  ioq_completion_result.valid && ioq_completion_result.wen, store_payload_matches)
`endif

  wire [5:0] completion_fp_op = completion_control.fp_operation;
  wire [63:0] completion_fp64 = !early_bcast_select ? head_fp_rdata64
      : early_bcast_live_a ? lsu_fp_rdata64
      : early_bcast_live_b ? 64'(lsu_rdata_b) : replay_fp_word;
  // Renamed FP loads can wake dependents before reaching the IOQ head. The
  // same selected owner supplies identity, boxing and data on A/B or replay.
  assign ioq_completion_result.fp_wen = ioq_completion_result.valid && !ioq_completion_result.trap
      && completion_control.fp_valid && completion_control.load;
  assign ioq_completion_result.fp_result = completion_fp_op == `RAPT_FP_OP_FLD
      ? completion_fp64
      : completion_fp_op == `RAPT_FP_OP_ZFHMIN
        ? {48'hffff_ffff_ffff, ioq_completion_result.result[15:0]}
        : {32'hffff_ffff, ioq_completion_result.result[31:0]};

  // AMOs report store/AMO exceptions while retaining page/access/alignment
  // classification. A rejected write translation completes without a read.
  logic head_is_amo_rw;
  logic [5:0] head_amo_load_cause;
  typedef struct packed {
    logic valid;
    logic [5:0] cause;
    logic [XLEN-1:0] tval;
  } ioq_exception_t;
  ioq_exception_t head_exception;
  assign head_is_amo_rw = ioq_atom[ioq_head]
      && (ioq_alu[ioq_head] != `RAPT_ATO_LR__)
      && (ioq_alu[ioq_head] != `RAPT_ATO_SC__);
  assign head_store_fault = head_store_check_valid_q && head_store_check_fault_q;

  always_comb begin
    case (head_cause_lsu)
      `RAPT_CAUSE_LOAD_PAGE_FAULT: head_amo_load_cause = `RAPT_CAUSE_STORE_PAGE_FAULT;
      `RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT: head_amo_load_cause = `RAPT_CAUSE_STORE_GUEST_PAGE_FAULT;
      `RAPT_CAUSE_LOAD_MISALIGNED: head_amo_load_cause = `RAPT_CAUSE_STORE_MISALIGNED;
      default: head_amo_load_cause = `RAPT_CAUSE_STORE_ACC_FAULT;
    endcase
  end
`ifdef RAPT_H_EXTENSION
  assign head_trap_result = head_store_fault
      ? {1'b0, head_store_check_gptw_q, head_store_check_gpaddr_q}
      : {1'b0, head_gptw_lsu, head_gpaddr_lsu};
  assign head_final_result = head_exception.valid ? head_trap_result : head_normal_result;
`else
  assign head_final_result = head_normal_result;
`endif

  // Both kinds of memory operation publish the same exception contract.
  // A failed store-side permission check wins over an AMO read fault; a
  // younger early-broadcast load has already passed the clean-hit filter.
  always_comb begin
    head_exception = '0;
    if (head_store_fault) begin
      head_exception.valid = 1'b1;
      head_exception.cause = 6'(head_store_check_cause_q);
      head_exception.tval  = head_store_check_tval_q;
    end else if (ioq_ren[ioq_head] && head_trap_lsu) begin
      head_exception.valid = 1'b1;
      head_exception.cause = head_is_amo_rw ? head_amo_load_cause : head_cause_lsu;
      head_exception.tval  = head_tval_lsu;
    end
  end

  assign ioq_completion_result.trap = !early_bcast_select && head_exception.valid;
  assign ioq_completion_result.cause = early_bcast_select ? '0 : head_exception.cause;
  assign ioq_completion_result.tval = early_bcast_select ? completion_address
      : head_exception.valid ? head_exception.tval : head_store_vaddr;
  // Rejected accesses have no device side effect to synchronize. Preserve
  // reference execution for their precise exception and destination checks.
  // Physical addresses are unsigned; retain the implicit zero extension explicitly.
  wire head_store_mmio = rapt_pkg::addr_mmio(XLEN'(head_store_paddr));
  assign ioq_completion_result.difftest_skip = !early_bcast_select && !ioq_completion_result.trap
      && ((ioq_ren[ioq_head] && head_skip_lsu)
          || (ioq_wen[ioq_head] && !head_is_cbo_mgmt && head_store_mmio));

  // An alias entering the SQ would mask A's request while L1D holds its
  // buffered MSHR response. A partial store in turn needs L1D idle to drain.
  // The registered store check gives poison time to latch before handoff.
  // Hold both the store and its forwarding hint until A consumes or retries
  // the request. B has no buffered response and can retry independently.
  wire store_admit = lsu_stq_ready && !(load_req_valid_q && ioq_spec_poison[active_idx]);

  // Keep ordinary and atomic head admission separate. The shared completion
  // outlet still arbitrates one packet, while only the atomic branch sees
  // reservation state and the special AMO write-fault rule.
  wire head_common_ready = ioq_valid[ioq_head] && head_integer_ready
      && !(cancel_pending && ioq_younger[ioq_head])
      && ioq_base_ready_head
      && ioq_data_ready_head && (!ioq_wen[ioq_head] || head_store_check_valid_q)
      && (!ioq_wen[ioq_head] || (ioq_mmu_en[ioq_head] == 0 && store_admit))
      && head_fpr_ready;
  assign head_nonatomic_ready = head_common_ready
      && (ioq_ren[ioq_head] ? head_load_done : ioq_mmu_en[ioq_head] == 0);
  assign head_atomic_ready = head_common_ready
      && !(ioq_alu[ioq_head] == `RAPT_ATO_SC__
          && (sc_reservation_blocked || !sc_decision_ready))
      && (ioq_ren[ioq_head] ? (head_load_done || (head_is_amo_rw && head_store_fault))
          : ioq_mmu_en[ioq_head] == 0);
  assign ioq_valid_found = ioq_atom[ioq_head] ? head_atomic_ready : head_nonatomic_ready;
  assign ioq_completion_result.valid = !completion_kill && (head_bcast_valid || early_bcast_select);

  // SQ forwarding must see a store that is handed off on this edge so a
  // younger load cannot observe an older resident value. Keep this predicate
  // independent of live load response signals to avoid a combinational
  // bcast->SQ-forward->rready->bcast cycle.
  assign sq_handoff_valid = !completion_kill && sq_forward_pending
      && !(head_is_sc && sc_reservation_blocked);
  assign sq_forward_pending = ioq_valid[ioq_head]
      && !(cancel_pending && ioq_younger[ioq_head])
      && ioq_wen[ioq_head]
      && head_fpr_ready && head_integer_ready
      && ioq_base_ready_head && ioq_data_ready_head
      && head_store_check_valid_q
      && !head_store_fault
      && (ioq_ren[ioq_head] ? ioq_complete[ioq_head] : ioq_mmu_en[ioq_head] == 0)
      && ioq_mmu_en[ioq_head] == 0
      && store_admit
      && !head_is_cbo_mgmt
      && !(ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__
          && (!sc_decision_ready || !reservation_match));
  assign sq_handoff_alu = head_store_walu;
  assign reservation_clear = !completion_kill && wb_accept && ioq_valid_found
      && ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__;

  // MEM pipe never resolves branches nor writes CSRs (uniform completion
  // tie-offs; ROB keeps mispredict at its dispatch-init value of 0).
  assign ioq_completion_result.btaken = 1'b0;
  assign ioq_completion_result.mispredict = 1'b0;
  assign ioq_completion_result.csr_wen = 1'b0;
  assign ioq_completion_result.csr_wdata = '0;
  assign ioq_completion_result.fp_flags_valid = 1'b0;
  assign ioq_completion_result.fp_flags = '0;
  assign ioq_completion_result.fp_prd = '0;  // Bound by the accepted-completion fabric.
  assign ioq_completion_result.updates = '{memory: 1'b1, exception: 1'b1, default: '0};

  `RAPT_SVA(clock, reset || flush_pipe, IOQ_SPEC_KILL_NO_EARLY, !(|(spec_kill_live & early_static)))

  wire unused_cause_hi = ^lsu_cause[XLEN-1:6];
  wire unused_head_paddr_hi_lo = ^head_paddr_hi[11:0];
`ifndef RAPT_LSU_HUM
  wire unused_hum = &{1'b0, b_req_valid_q, b_req_idx_q, lsu_rvalid_b, lsu_rready_b, lsu_rdata_b};
`endif
  if (!LiveEarly) begin : g_unused_live
    wire unused_live = &{
      1'b0,
      lsu_rvalid,
      lsu_rready,
      lsu_rdata,
      lsu_fp_rdata64,
      lsu_trap,
      lsu_cause,
      lsu_tval,
      lsu_difftest_skip
    };
`ifdef RAPT_H_EXTENSION
    wire unused_live_h = &{1'b0, lsu_gpaddr, lsu_gptw};
`endif
  end
endmodule
