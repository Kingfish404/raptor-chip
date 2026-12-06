`include "rapt.svh"
`include "rapt_if.svh"

module rapt_idu #(
    parameter int XLEN  = `RAPT_XLEN,
    parameter int RLEN  = `RAPT_REG_LEN,
    parameter int Width = rapt_pkg::DecodeWidth,
    parameter bit DerivedConstants = 1'b0,
    parameter bit PcIsolation = (`RAPT_BPU_PC_ISOLATION != 0)
) (
    input logic clock,
    cmu_bcast_if.in cmu_bcast,
    rapt_recovery_if.sink recovery,
    csr_bcast_if.in csr_bcast,
    ifu_idu_if.slave ifu_idu,
    idu_rnu_if.master idu_rnu,
    idu_bpu_if.out idu_bpu,
    input logic reset
);
  localparam bit DualBranch = Width >= 4 && `RAPT_FETCH_DUAL_BRANCH != 0;
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  rapt_pkg::fetch_slot_t slots[Width], next_slots[Width];
  rapt_pkg::decoded_slot_t decoded[Width];
  localparam int CountBits = (Width > 0) ? $clog2(Width + 1) : 1;
  logic [CountBits-1:0] count;
  int unsigned next_count, consumed, incoming;
  logic accept[Width];
  logic redirect, prefix;
  logic redirect_q;
  logic ras_restored_q;
  logic [PcW-1:0] redirect_pc_q;
  logic [PcW-1:0] redirect_pc;
  localparam int SlotBits = Width > 1 ? $clog2(Width) : 1;
  logic [SlotBits-1:0] redirect_slot;
  int ras_slot;
  rapt_pkg::ras_action_t ras_actions[Width];
  logic pmu_early_resteer;
  logic defer_trigger[Width];
  for (genvar s = 0; s < Width; s++) begin : g_decode
    // A matching instruction travels through speculation as a precise fault.
    // ADDI x0,x0,0 has no architectural effects before the ROB intercepts the trap.
    wire trigger_hit = s == 0 && (
        (csr_bcast.trigger_enable[0] && slots[s].pc == csr_bcast.trigger_pc[0])
        || (csr_bcast.trigger_enable[1] && slots[s].pc == csr_bcast.trigger_pc[1]));
    // The queue consumes a prefix. Delay a younger low-bit match until it reaches
    // lane zero. Other lanes need only a five-bit comparator for each trigger.
    assign defer_trigger[s] = s != 0 && (
        (csr_bcast.trigger_enable[0] && slots[s].pc[5:1] == csr_bcast.trigger_pc[0][5:1])
        || (csr_bcast.trigger_enable[1] && slots[s].pc[5:1] == csr_bcast.trigger_pc[1][5:1]));
    rapt_pkg::fetch_slot_t fetched;
    always_comb begin
      fetched = slots[s];
      if (trigger_hit) begin
        fetched.inst = 32'h0000_0013;
        fetched.trap = 1'b1;
        fetched.cause = 6'(`RAPT_CAUSE_BREAKPOINT);
      end
    end
    rapt_decode_slot #(
        .XLEN(XLEN),
        .RLEN(RLEN),
        .DerivedConstants(DerivedConstants)
    ) decoder (
        .fetched(fetched),
        .csr_bcast(csr_bcast),
        .decoded(decoded[s])
    );
`ifdef RAPT_SVA_ACTIVE
    wire exact_match = (csr_bcast.trigger_enable[0] && slots[s].pc == csr_bcast.trigger_pc[0])
        || (csr_bcast.trigger_enable[1] && slots[s].pc == csr_bcast.trigger_pc[1]);
    `RAPT_SVA_IMPLY(clock, reset, IDU_TRIGGER_BEFORE_ISSUE, idu_rnu.valid[s] && exact_match,
                    decoded[s].uop.trap && decoded[s].uop.cause == `RAPT_CAUSE_BREAKPOINT
                    && !decoded[s].uop.execute.memory.load && !decoded[s].uop.execute.memory.store)
`endif
  end
  // For a legal control transfer the displacement is instruction wiring. The
  // general uop immediate also selects CSR metadata, FP encodings and trap tval.
  // The correction and its comparison use the same target adders in each lane.
  function automatic logic signed [20:0] control_offset(input logic [31:0] inst);
    if (inst[1:0] == 2'b11) begin
      case (inst[6:0])
        `RAPT_OP_JAL___: return {inst[31], inst[19:12], inst[20], inst[30:21], 1'b0};
        `RAPT_OP_B_TYPE_: return 21'($signed({inst[31], inst[7], inst[30:25], inst[11:8], 1'b0}));
        default: return 21'($signed(inst[31:20]));  // JALR
      endcase
    end
    if (inst[1:0] != 2'b01) return '0;  // C.JR and C.JALR
    if (inst[15:14] == 2'b11)
      return 21'($signed({inst[12], inst[6:5], inst[2], inst[11:10], inst[4:3], 1'b0}));
    return 21'($signed(
        {inst[12], inst[8], inst[10:9], inst[6], inst[7], inst[2], inst[11], inst[5:3], 1'b0}
    ));
  endfunction
  function automatic logic ras_domain_ok(input logic [PcW-1:0] cur_pc);
    return idu_bpu.ras_valid && (!PcIsolation || (idu_bpu.ras_addr[PcW-1] == cur_pc[PcW-1]));
  endfunction
  logic redirect_needed[Width];
  logic [PcW-1:0] target[Width], ras_target[Width], sequential[Width];
  for (genvar s = 0; s < Width; s++) begin : g_redirect_compare
    wire [PcW-1:0] displacement = PcW'(control_offset(slots[s].inst));
    assign target[s] = slots[s].pc + displacement;
    assign ras_target[s] = (idu_bpu.ras_addr + displacement) & ~PcW'(1);
    assign sequential[s] = slots[s].pc + (decoded[s].uop.c ? PcW'(2) : PcW'(4));
    wire predicted_seq = sequential[s] == slots[s].pnpc;
    wire direct_miss = target[s] != slots[s].pnpc;
    always_comb begin
      if (decoded[s].uop.execute.branch.indirect)
        redirect_needed[s] = decoded[s].uop.execute.branch.ras.pop && ras_domain_ok(
          slots[s].pc
        ) && ras_target[s] != slots[s].pnpc;
      else if (decoded[s].uop.execute.branch.jump) redirect_needed[s] = direct_miss;
      else if (decoded[s].uop.execute.branch.conditional)
        redirect_needed[s] = !predicted_seq && direct_miss;
      else redirect_needed[s] = !predicted_seq;
    end
    `RAPT_SVA_IMPLY(clock, reset, IDU_REDIRECT_MATCHES_DECODE, !decoded[s].uop.trap,
                    redirect_needed[s] == (idu_rnu.slot[s].pnpc != slots[s].pnpc))
  end
  // A registered correction has no resident slots: the accepting edge clears
  // count. Hold input through the registered pulse; the count check already
  // blocks output without adding correction feedback to the decode prefix.
  // Resolve only accepted instructions. The redirect is generated from this
  // registered stage, so flushing FQU cannot form a valid->redirect loop.
  wire idu_flush = (cmu_bcast.flush_pipe && !recovery.preserve_fetch) || recovery.redirect_valid;
  always_comb begin
    automatic logic control_seen, after_fallthrough, pair_head;
    pair_head = 1'b0;
    after_fallthrough = 1'b0;
    control_seen = 1'b0;
    prefix = !reset && !idu_flush;
    consumed = 0;
    redirect = 1'b0;
    redirect_pc = '0;
    redirect_slot = 0;
    ras_slot = -1;
    idu_bpu.history_valid = 0;
    idu_bpu.prior_valid = 0;
    idu_bpu.prior_pc_bit = 0;
    idu_bpu.history_taken = 0;
    idu_bpu.history_pc_bit = 0;
    for (int s = 0; s < Width; s++) begin
      automatic logic is_control;
      automatic logic direct_jump;
      automatic logic ras_hold;
      automatic logic [PcW-1:0] corrected;
      is_control = decoded[s].uop.execute.branch.conditional
          || decoded[s].uop.execute.branch.jump || decoded[s].uop.execute.branch.indirect;
      direct_jump = decoded[s].uop.execute.branch.jump && !decoded[s].uop.execute.branch.indirect;
      ras_actions[s] = decoded[s].uop.execute.branch.ras;
      // Hold RAS mutating/consuming ops only when no RAS checkpoint restored u_ras.
      ras_hold = recovery.pending && !ras_restored_q && !decoded[s].uop.trap
          && (ras_actions[s].push || ras_actions[s].pop);
      corrected = direct_jump ? target[s] : slots[s].pnpc;
      if (decoded[s].uop.execute.branch.conditional && slots[s].pnpc != sequential[s])
        corrected = target[s];
      if (!is_control) corrected = sequential[s];
      if (decoded[s].uop.execute.branch.indirect && ras_actions[s].pop && ras_domain_ok(
              slots[s].pc
          ))
        corrected = ras_target[s];
      idu_rnu.slot[s] = decoded[s];
      idu_rnu.slot[s].pnpc = corrected;
      // A younger call or return gets its own decode edge so the older
      // conditional's rename checkpoint retains its pre-call RAS watermark.
      idu_rnu.valid[s] = !defer_trigger[s] && prefix && s < 32'(count) && !ras_hold
          && (!is_control || !control_seen || (DualBranch && after_fallthrough
              && ((direct_jump && !ras_actions[s].push && !ras_actions[s].pop)
                  || (pair_head && decoded[s].uop.execute.branch.conditional))));
      accept[s] = idu_rnu.valid[s] && idu_rnu.ready[s];
      if (accept[s]) begin
        consumed++;
        if (!decoded[s].uop.trap && decoded[s].uop.execute.branch.conditional) begin
          idu_bpu.prior_valid = idu_bpu.history_valid;
          idu_bpu.prior_pc_bit = idu_bpu.history_pc_bit;
          idu_bpu.history_valid = 1;
          idu_bpu.history_taken = decoded[s].uop.execute.branch.predicted_taken;
          idu_bpu.history_pc_bit = slots[s].pc[1];
        end
        if (!decoded[s].uop.trap && (ras_actions[s].push || ras_actions[s].pop)) ras_slot = s;
        if (!decoded[s].uop.trap && redirect_needed[s]) begin
          redirect = 1'b1;
          redirect_pc = corrected;
          redirect_slot = SlotBits'(s);
        end
      end
      prefix = prefix && accept[s] && !redirect && !decoded[s].uop.trap;
      if (accept[s] && is_control) begin
        control_seen = 1'b1;
        pair_head = slots[s].pair_head;
        after_fallthrough = decoded[s].uop.execute.branch.conditional
            && !decoded[s].uop.execute.branch.predicted_taken;
      end
    end
  end
  always_comb begin
    incoming = 0;
    for (int s = 0; s < Width; s++) begin
      ifu_idu.ready[s] = !reset && !idu_flush
          && !redirect && !redirect_q && s < Width - 32'(count) + consumed;
      if (s == incoming && ifu_idu.valid[s] && ifu_idu.ready[s]) incoming++;
    end
    next_count = 32'(count) - consumed + incoming;
    for (int s = 0; s < Width; s++) begin
      next_slots[s] = '0;
      // Resident and incoming ranges do not overlap. Express the selection
      // as parallel masked data instead of a wide priority mux.
      for (int i = 0; i < Width; i++) begin
        next_slots[s] |= (i >= s && s + consumed == i && i < 32'(count)) ? slots[i] : '0;
        next_slots[s] |= (i <= s && i < incoming && s == 32'(count) - consumed + i)
            ? ifu_idu.slot[i] : '0;
      end
    end
    if (redirect) next_count = 0;
  end
  // The accepted correction clears local younger slots immediately. The
  // registered pulse then clears both upstream queues before refill can resume.
  assign ifu_idu.resteer = redirect_q;
  assign idu_bpu.history_recover = redirect_q;
  assign idu_rnu.prior_ghr_msb = idu_bpu.prior_ghr_msb;
  assign idu_rnu.prior_phr_msb = idu_bpu.prior_phr_msb;
  assign ifu_idu.resteer_pc = redirect_pc_q;
  always_ff @(posedge clock) begin
    redirect_q <= redirect;
    if (redirect) redirect_pc_q <= redirect_pc;
    if (reset || idu_flush) redirect_q <= 1'b0;
  end
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe || !recovery.pending) ras_restored_q <= 1'b0;
    else if (recovery.redirect_valid) ras_restored_q <= idu_bpu.ras_restore_hit;
  end
  assign idu_bpu.train_en = redirect && (decoded[redirect_slot].uop.execute.branch.conditional
      || (decoded[redirect_slot].uop.execute.branch.jump
          && !decoded[redirect_slot].uop.execute.branch.indirect)
      || (ras_actions[redirect_slot].pop && ras_domain_ok(slots[redirect_slot].pc)));
  assign idu_bpu.invalidate_en = redirect
      && !(decoded[redirect_slot].uop.execute.branch.conditional
          || decoded[redirect_slot].uop.execute.branch.jump
          || decoded[redirect_slot].uop.execute.branch.indirect);
  assign idu_bpu.train_pc = slots[redirect_slot].pc;
  assign idu_bpu.train_target = redirect_pc;
  assign idu_bpu.train_type = ras_actions[redirect_slot].pop ? 2'b11
      : decoded[redirect_slot].uop.execute.branch.conditional ? 2'b00 : 2'b01;
  wire ras_pop_domain_mismatch = PcIsolation && idu_bpu.ras_valid && (ras_slot >= 0)
      && (idu_bpu.ras_addr[PcW-1] != slots[ras_slot].pc[PcW-1]);
  assign idu_bpu.push_en = ras_slot >= 0 && ras_actions[ras_slot].push;
  assign idu_bpu.pop_en = ras_slot >= 0 && ras_actions[ras_slot].pop
      && !ras_pop_domain_mismatch;
  assign idu_bpu.push_addr = ras_slot < 0 ? '0 : slots[ras_slot].pc
      + (decoded[ras_slot].uop.c ? PcW'(2) : PcW'(4));
  always_ff @(posedge clock) begin
    if (reset || idu_flush) begin
      count <= 0;
      pmu_early_resteer <= 1'b0;
    end else begin
      count <= CountBits'(next_count);
      pmu_early_resteer <= redirect;
      for (int s = 0; s < Width; s++) slots[s] <= next_slots[s];
    end
  end
  if ((Width & (Width + 1)) != 0) begin : g_count_range
    `RAPT_SVA(clock, reset, IDU_RESIDENT_COUNT_BOUND, 32'(count) <= Width)
  end
  `RAPT_SVA_IMPLY(clock, reset, IDU_CORRECTION_EMPTY, redirect_q, count == 0)
  `RAPT_SVA(clock, reset, IDU_COUNT_BOUNDS, consumed <= 32'(count) && next_count <= Width)
  `RAPT_SVA_IMPLY(
      clock, reset, IDU_RECOVERY_NO_ACCEPT_OR_OUTPUT, recovery.redirect_valid,
      !ifu_idu.ready[0] && !idu_rnu.valid[0] && !idu_bpu.history_valid && !idu_bpu.train_en && !idu_bpu.invalidate_en)
endmodule
