`include "rapt.svh"
`include "rapt_if.svh"

// MUL/DIV pipeline (4th execution pipe): private issue queue + MUL/DIV FU
// + dedicated CDB writeback port.
//
// Phase 1 of the execution-engine decoupling: carve the multiplier out of
// the unified RS so MUL/DIV uops no longer occupy RS entries for their
// whole latency nor consume an ALU-CSR issue slot at completion.
//
// Responsibilities:
//   * Buffer dispatched MUL/DIV uops with operands (small age-ordered IQ)
//   * Wake operands from the typed completion array (integer / MEM / self).
//     No fast load-use path here: a load-fed MUL wakes one cycle later on
//     the confirming MEM broadcast, trading a cycle of mul latency for a
//     narrow wakeup network.
//   * Feed the tag-based rapt_ieu_mul FU (pipelined MUL, iterative DIV)
//   * Drive the `exu_wb_mul` CDB port straight from the FU's registered
//     outputs (dest/prd/rd looked up by tag)
//
// A uop is routed here only if it is pure MUL/DIV arithmetic
// (see `a_to_mdq` in rapt_dpu): never memory / system / trap / branch,
// so this pipe carries no CSR, trap, or store sideband (tied 0).
module rapt_ieu_muldiv #(
    parameter rapt_pkg::core_config_t Cfg = rapt_pkg::CoreConfig,
    parameter type SlotT = rapt_pkg::dispatch_slot_t,
    parameter int unsigned NumSlots = Cfg.dispatch_width,
    parameter int unsigned NumCompletions = Cfg.completion_ports,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter type ResultT = CompletionT,
    parameter unsigned MDQ_SIZE = 4,
    parameter unsigned ROB_SIZE = Cfg.rob_entries,
    parameter unsigned PLEN     = rapt_pkg::index_bits(Cfg.phys_regs),
    parameter unsigned RLEN     = rapt_pkg::index_bits(Cfg.arch_regs),
    parameter unsigned XLEN     = Cfg.xlen,
    parameter bit TagOnly       = 1'b0
) (
    input logic [1:0][PLEN-1:0] int_source_regs[NumSlots],
    output logic [PLEN-1:0] operand_read_address[2],
    input logic [XLEN-1:0] operand_read_value[2],
    input logic operand_read_valid[2],
    input CompletionT completion[NumCompletions],
    input CompletionT early_completion[NumCompletions],
    input clock,
    input reset,
    // Validated oldest-owner event; all cancellation takes effect on this edge.
    input logic cancel_valid,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_head,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_owner,

    cmu_bcast_if.in cmu_bcast,

    // Dispatch source + arbitration (same handshake shape as the RS)
    input SlotT dispatch[NumSlots],
    dpu_iq_if.rs  disp,

    // CDB forwarding sources (other value-producing pipes)

    // Own writeback
    output ResultT exu_wb_mul
);
  localparam unsigned MDQLen = (MDQ_SIZE > 1) ? $clog2(MDQ_SIZE) : 1;
  localparam unsigned GenBits = $bits(dispatch[0].generation);

  // === IQ state ===
  logic [MDQ_SIZE-1:0] mdq_valid;
  logic [MDQ_SIZE-1:0] mdq_issued;
  logic [MDQ_SIZE-1:0] mdq_pr1_busy;
  logic [MDQ_SIZE-1:0] mdq_pr2_busy;
  logic [    XLEN-1:0] mdq_vj      [MDQ_SIZE];
  logic [    XLEN-1:0] mdq_vk      [MDQ_SIZE];
  logic [    PLEN-1:0] mdq_pr1     [MDQ_SIZE];
  logic [    PLEN-1:0] mdq_pr2     [MDQ_SIZE];
  logic [    PLEN-1:0] mdq_prd     [MDQ_SIZE];
  logic [    RLEN-1:0] mdq_rd      [MDQ_SIZE];
  logic [$clog2(ROB_SIZE)-1:0] mdq_dest[MDQ_SIZE];
  logic [GenBits-1:0] mdq_generation[MDQ_SIZE];
  logic [`RAPT_PC_BITS_OF(XLEN)-1:0] mdq_pc[MDQ_SIZE];
  logic [MDQ_SIZE-1:0] mdq_c;
  logic [MDQ_SIZE-1:0] mdq_word;
  logic [         5:0] mdq_alu     [MDQ_SIZE];

  // FU tags name MDQ slots. The FU removes every matching pipeline/divider
  // owner on the cancellation edge, before a freed slot can be allocated again.
  logic [(1 << MDQLen)-1:0] cancel_tags;
  function automatic logic cancelled(input logic [$clog2(ROB_SIZE)-1:0] dest);
    return cancel_valid && `RAPT_ROB_YOUNGER(dest, cancel_owner, cancel_head);
  endfunction
  always_comb begin
    cancel_tags = '0;
    for (int e = 0; e < MDQ_SIZE; e++) cancel_tags[e] = mdq_valid[e] && cancelled(mdq_dest[e]);
  end

  // === Unified CDB view for operand wakeup ===
  // All sources use one typed completion array.
  localparam int unsigned NWB = NumCompletions;
  logic            wb_valid [NWB];
  logic [PLEN-1:0] wb_prd   [NWB];
  logic [XLEN-1:0] wb_result[NWB];
  for (genvar p = 0; p < NWB; p++) begin : g_completion_view
    assign wb_valid[p] = completion[p].valid;
    assign wb_prd[p] = completion[p].prd;
    assign wb_result[p] = completion[p].result;
  end

  function automatic logic wb_hit(input logic [PLEN-1:0] pr);
    wb_hit = 1'b0;
    for (int p = 0; p < NWB; p++) begin
      wb_hit |= (pr != '0) && wb_valid[p] && (wb_prd[p] == pr);
    end
  endfunction

  function automatic logic [XLEN-1:0] wb_val(input logic [PLEN-1:0] pr,
                                             input logic [XLEN-1:0] dflt);
    logic hit;
    hit = 1'b0;
    wb_val = '0;
    for (int p = 0; p < NWB; p++)
    if ((pr != '0) && wb_valid[p] && (wb_prd[p] == pr)) begin
      hit = 1'b1;
      wb_val |= wb_result[p];
    end
    if (!hit) wb_val = dflt;
  endfunction

  // Rename keeps one live producer per tag, so at most one completion source
  // carries a given nonzero tag; the value selects below rely on it.
  for (genvar a = 0; a < NWB; a++) begin : g_tag_unique
    for (genvar b = a + 1; b < NWB; b++) begin : g_pair
      `RAPT_SVA(clock, reset, MDQ_WAKE_TAG_UNIQUE,
                !(wb_valid[a] && wb_valid[b] && wb_prd[a] != '0 && wb_prd[a] == wb_prd[b]))
    end
  end

  // Same-cycle enqueue snoop (entry invisible to the loop until next cycle)
  function automatic logic [PLEN-1:0] wake_pr(input logic [PLEN-1:0] pr);
    return wb_hit(pr) ? '0 : pr;
  endfunction

  function automatic logic [XLEN-1:0] wake_val(input logic [PLEN-1:0] pr,
                                               input logic [XLEN-1:0] dflt);
    return wb_val(pr, dflt);
  endfunction

  // Per-entry resident forwarding
  logic [MDQ_SIZE-1:0] mdq_fwd1_hit;
  logic [MDQ_SIZE-1:0] mdq_fwd2_hit;
  logic [XLEN-1:0] mdq_fwd1_val[MDQ_SIZE];
  logic [XLEN-1:0] mdq_fwd2_val[MDQ_SIZE];
  always_comb begin
    for (int i = 0; i < MDQ_SIZE; i++) begin
      mdq_fwd1_hit[i] = mdq_pr1_busy[i] && wb_hit(mdq_pr1[i]);
      mdq_fwd2_hit[i] = mdq_pr2_busy[i] && wb_hit(mdq_pr2[i]);
      mdq_fwd1_val[i] = TagOnly ? '0 : wb_val(mdq_pr1[i], mdq_vj[i]);
      mdq_fwd2_val[i] = TagOnly ? '0 : wb_val(mdq_pr2[i], mdq_vk[i]);
    end
  end

  int alloc_slot[MDQ_SIZE];
  rapt_rank_select #(
      .Entries(MDQ_SIZE),
      .NumSelect(NumSlots),
      .IndexBits(MDQLen)
  ) u_free_rank_select (
      .available(~mdq_valid),
      .found(disp.free_found),
      .index(disp.free_idx)
  );
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_contract
    `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, QUEUE_ALLOC_FREE, disp.accept[s],
                    !mdq_valid[disp.rs_idx[s]])
    for (genvar t = s + 1; t < NumSlots; t++) begin : g_unique
      `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, QUEUE_ALLOC_UNIQUE,
                      disp.accept[s] && disp.accept[t], disp.rs_idx[s] != disp.rs_idx[t])
    end
  end
  always_comb begin
    for (int e = 0; e < MDQ_SIZE; e++) begin
      alloc_slot[e] = -1;
      for (int s = 0; s < NumSlots; s++)
      if (disp.accept[s] && int'(disp.rs_idx[s]) == e) alloc_slot[e] = s;
    end
  end
  // === Age matrix (same strict-partial-order pattern as the RS) ===
  logic [MDQ_SIZE-1:0] age_mat[MDQ_SIZE];
  logic [MDQ_SIZE-1:0] age_col[MDQ_SIZE];
  always_comb begin
    for (int j = 0; j < MDQ_SIZE; j++) begin
      for (int i = 0; i < MDQ_SIZE; i++) begin
        age_col[j][i] = (i == j) ? 1'b0 : age_mat[i][j];
      end
    end
  end

  function automatic logic [MDQ_SIZE-1:0] age_oldest_oh(input logic [MDQ_SIZE-1:0] vec);
    logic [MDQ_SIZE-1:0] oh;
    for (int i = 0; i < MDQ_SIZE; i++) oh[i] = vec[i] && ((age_col[i] & vec) == '0);
    return oh;
  endfunction

  function automatic logic [MDQLen-1:0] oh2bin(input logic [MDQ_SIZE-1:0] oh);
    logic [MDQLen-1:0] bin;
    bin = '0;
    for (int i = 0; i < MDQ_SIZE; i++) begin
      if (oh[i]) bin = bin | i[MDQLen-1:0];
    end
    return bin;
  endfunction

  function automatic logic early_operand_hit(input logic [PLEN-1:0] preg);
    logic found;
    found = 1'b0;
    for (int p = 0; p < NumCompletions; p++)
    found |= preg != '0 && early_completion[p].valid && early_completion[p].prd == preg;
    return found;
  endfunction
  // === Issue selection: oldest ready, not yet issued ===
  logic read_ticket_valid, read_ticket_fire, md_selected;
  logic [MDQLen-1:0] read_ticket_index;
  logic fu_in_ready, div_ready;
  function automatic logic is_div(input logic [5:0] op);
    return op inside {`RAPT_ALU_DIV___, `RAPT_ALU_DIVU__, `RAPT_ALU_REM___, `RAPT_ALU_REMU__};
  endfunction
  // Reserve the divider for a ticket firing now as well as for a resident
  // operation. A second divide must never mask a younger ready multiply.
  wire select_div = div_ready && !(read_ticket_fire && is_div(mdq_alu[read_ticket_index]));
  logic [MDQ_SIZE-1:0] mdq_elig_vec;
  always_comb begin
    for (int i = 0; i < MDQ_SIZE; i++) begin
      mdq_elig_vec[i] = mdq_valid[i] && !cancel_tags[i] && !mdq_issued[i] &&
          (select_div || !is_div(mdq_alu[i])) &&
          !(read_ticket_fire && read_ticket_index == MDQLen'(i)) &&
          (!mdq_pr1_busy[i] || mdq_fwd1_hit[i] || early_operand_hit(mdq_pr1[i])) &&
          (!mdq_pr2_busy[i] || mdq_fwd2_hit[i] || early_operand_hit(mdq_pr2[i]));
    end
  end

  logic [MDQ_SIZE-1:0] sel_onehot;
  logic sel_found;
  logic [MDQLen-1:0] sel_idx;
  assign sel_onehot = age_oldest_oh(mdq_elig_vec);
  assign sel_found  = |sel_onehot;
  assign sel_idx    = oh2bin(sel_onehot);

  logic [1:0][PLEN-1:0] md_selected_identity[MDQ_SIZE];
  int dispatch_bypass_choice;
  always_comb begin
    dispatch_bypass_choice = -1;
    for (int s = 0; s < NumSlots; s++) begin
      if (dispatch_bypass_choice < 0 && disp.accept[s] && (select_div || !is_div(
              dispatch[s].uop.execute.int_op.alu
          )) && !cancelled(
              dispatch[s].dest
          ) && (dispatch[s].pr1 == '0 || wb_hit(
              dispatch[s].pr1
          ) || early_operand_hit(
              dispatch[s].pr1
          )) && (dispatch[s].pr2 == '0 || wb_hit(
              dispatch[s].pr2
          ) || early_operand_hit(
              dispatch[s].pr2
          )))
        dispatch_bypass_choice = s;
    end
  end
  assign read_ticket_fire = read_ticket_valid && fu_in_ready
      && !cancel_tags[read_ticket_index] && !reset && !cmu_bcast.flush_pipe;
  // A held MD ticket has no FU side effects and may be replaced by an older
  // ready owner while DIV is busy. Mark issued only when the FU accepts it.
  assign md_selected = (sel_found || dispatch_bypass_choice >= 0)
      && !reset && !cmu_bcast.flush_pipe;
  always_ff @(posedge clock) begin
    for (int e = 0; e < MDQ_SIZE; e++) begin
      if (alloc_slot[e] >= 0) md_selected_identity[e] <= int_source_regs[alloc_slot[e]];
    end
    if (read_ticket_fire || (read_ticket_valid && cancel_tags[read_ticket_index]))
      read_ticket_valid <= 1'b0;
    if (md_selected) begin
      read_ticket_valid <= 1'b1;
      if (sel_found) begin
        read_ticket_index <= sel_idx;
        operand_read_address[0] <= md_selected_identity[sel_idx][0];
        operand_read_address[1] <= md_selected_identity[sel_idx][1];
      end else begin
        read_ticket_index <= disp.rs_idx[dispatch_bypass_choice];
        operand_read_address[0] <= int_source_regs[dispatch_bypass_choice][0];
        operand_read_address[1] <= int_source_regs[dispatch_bypass_choice][1];
      end
    end
    if (reset || cmu_bcast.flush_pipe) read_ticket_valid <= 1'b0;
  end
`ifndef SYNTHESIS
  always_ff @(posedge clock) begin
    if (read_ticket_fire) begin
      if (!(operand_read_valid[0] && operand_read_valid[1])
          || (!TagOnly && (operand_read_value[0] !== mdq_fwd1_val[read_ticket_index]
                           || operand_read_value[1] !== mdq_fwd2_val[read_ticket_index]))) begin
        $display("[%0t] SVA FAIL: %m.N1_MD_RR_OPERAND", $time);
        `RAPT_SVA_FAIL(N1_MD_RR_OPERAND)
      end
    end
  end
`endif
  // === MUL/DIV function unit ===
  logic [XLEN-1:0] fu_out_r;
  logic [MDQLen-1:0] fu_out_tag;
  logic fu_out_valid;

`ifdef RAPT_M_EXTENSION
  rapt_ieu_mul #(
      .XLEN(XLEN),
      .TAG_W(MDQLen)
  ) mul (
      .clock(clock),
      .reset(reset),
      .flush(cmu_bcast.flush_pipe),
      .cancel_tags(cancel_tags),
      .in_a(operand_read_address[0] == '0 ? '0 : operand_read_value[0]),
      .in_b(operand_read_address[1] == '0 ? '0 : operand_read_value[1]),
      .in_op(mdq_alu[read_ticket_index]),
      .in_word(mdq_word[read_ticket_index]),
      .in_tag(read_ticket_index),
      .in_valid(read_ticket_fire),
      .in_ready(fu_in_ready),
      .div_ready,
      .out_r(fu_out_r),
      .out_tag(fu_out_tag),
      .out_valid(fu_out_valid)
  );
`else
  assign fu_out_r     = '0;
  assign fu_out_tag   = '0;
  assign fu_out_valid = 1'b0;
  assign fu_in_ready  = 1'b0;
  assign div_ready    = 1'b0;
`endif

  // === Writeback (CDB) ===
  // Driven straight from the FU's registered outputs; entry payload is
  // looked up by tag. IDU canonicalizes non-control next-PC before rename.
  logic [`RAPT_PC_BITS_OF(XLEN)-1:0] wb_npc;
  assign wb_npc = mdq_pc[fu_out_tag] + (`RAPT_PC_BITS_OF(XLEN))'(mdq_c[fu_out_tag] ? 2 : 4);

  always_comb begin
    exu_wb_mul = '0;
    exu_wb_mul.valid = fu_out_valid;
    exu_wb_mul.dest = mdq_dest[fu_out_tag];
    exu_wb_mul.generation = mdq_generation[fu_out_tag];
    exu_wb_mul.result = fu_out_r;
    exu_wb_mul.prd = mdq_prd[fu_out_tag];
    exu_wb_mul.rd = mdq_rd[fu_out_tag];
    exu_wb_mul.pc = mdq_pc[fu_out_tag];
    exu_wb_mul.npc = wb_npc;
    exu_wb_mul.updates = '{control_flow: 1'b0, default: '0};
  end

  if (TagOnly) begin : g_no_mdq_values
    for (genvar e = 0; e < MDQ_SIZE; e++) begin : g_zero
      assign mdq_vj[e] = '0;
      assign mdq_vk[e] = '0;
    end
  end else begin : g_mdq_values
    always_ff @(posedge clock) begin
      for (int e = 0; e < MDQ_SIZE; e++) begin
        if (alloc_slot[e] >= 0) begin
          mdq_vj[e] <= wake_val(dispatch[alloc_slot[e]].pr1, dispatch[alloc_slot[e]].op1);
          mdq_vk[e] <= wake_val(dispatch[alloc_slot[e]].pr2, dispatch[alloc_slot[e]].op2);
        end else if (mdq_valid[e]) begin
          if (mdq_fwd1_hit[e]) mdq_vj[e] <= mdq_fwd1_val[e];
          if (mdq_fwd2_hit[e]) mdq_vk[e] <= mdq_fwd2_val[e];
        end
      end
    end
  end

  // === Sequential: alloc / wakeup / issue / completion ===
  always_ff @(posedge clock) begin
    for (int e = 0; e < MDQ_SIZE; e++)
    if (alloc_slot[e] >= 0) begin
      mdq_valid[e]    <= !cancelled(dispatch[alloc_slot[e]].dest);
      mdq_issued[e]   <= 1'b0;
      mdq_pr1[e]      <= wake_pr(dispatch[alloc_slot[e]].pr1);
      mdq_pr2[e]      <= wake_pr(dispatch[alloc_slot[e]].pr2);
      mdq_pr1_busy[e] <= |wake_pr(dispatch[alloc_slot[e]].pr1);
      mdq_pr2_busy[e] <= |wake_pr(dispatch[alloc_slot[e]].pr2);
      mdq_prd[e]      <= dispatch[alloc_slot[e]].prd;
      mdq_rd[e]       <= dispatch[alloc_slot[e]].uop.rd;
      mdq_dest[e]     <= dispatch[alloc_slot[e]].dest;
      mdq_generation[e] <= dispatch[alloc_slot[e]].generation;
      mdq_pc[e]       <= dispatch[alloc_slot[e]].uop.pc;
      mdq_c[e]        <= dispatch[alloc_slot[e]].uop.c;
      mdq_word[e]     <= dispatch[alloc_slot[e]].uop.execute.int_op.word;
      mdq_alu[e]      <= dispatch[alloc_slot[e]].uop.execute.int_op.alu;
    end
    // ---- Resident operand wakeup (skip slots being allocated) ----
    for (int i = 0; i < MDQ_SIZE; i++) begin
      if (mdq_valid[i]) begin
        if (mdq_fwd1_hit[i]) begin
          mdq_pr1[i]      <= '0;
          mdq_pr1_busy[i] <= 1'b0;
        end
        if (mdq_fwd2_hit[i]) begin
          mdq_pr2[i]      <= '0;
          mdq_pr2_busy[i] <= 1'b0;
        end
      end
    end

    // ---- FU issue bookkeeping ----
    if (read_ticket_fire) begin
      mdq_issued[read_ticket_index] <= 1'b1;
    end

    // ---- Completion: free the entry on tag return ----
    if (fu_out_valid) begin
      mdq_valid[fu_out_tag]  <= 1'b0;
      mdq_issued[fu_out_tag] <= 1'b0;
    end

    // No same-edge reuse: admission reads registered mdq_valid. A matching
    // in-flight FU owner is removed on this same edge by cancel_tags.
    for (int e = 0; e < MDQ_SIZE; e++) begin
      if (cancel_tags[e]) begin
        mdq_valid[e] <= 1'b0;
        mdq_issued[e] <= 1'b0;
        mdq_pr1_busy[e] <= 1'b0;
        mdq_pr2_busy[e] <= 1'b0;
      end
    end

    // New entries are younger than residents and ordered by dispatch slot.
    for (int i = 0; i < MDQ_SIZE; i++) begin
      for (int j = 0; j < MDQ_SIZE; j++) begin
        if (alloc_slot[i] >= 0 && alloc_slot[j] >= 0)
          age_mat[i][j] <= alloc_slot[i] < alloc_slot[j];
        else if (alloc_slot[i] >= 0) age_mat[i][j] <= 1'b0;
        else if (alloc_slot[j] >= 0) age_mat[i][j] <= mdq_valid[i];
      end
    end
    if (reset || cmu_bcast.flush_pipe) begin
      mdq_valid    <= '0;
      mdq_issued   <= '0;
      mdq_pr1_busy <= '0;
      mdq_pr2_busy <= '0;
      // Payload arrays (vj/vk/pc/alu/...), pr1/pr2, and the age
      // matrix are intentionally NOT reset: every read is gated by
      // mdq_valid[]/busy bits (FU input is qualified by sel_found, the
      // wakeup snoop lives inside `if (mdq_valid[i])`), and allocation
      // initializes each new entry's age row/column before its valid bit
      // is set (same argument as rapt_iq).  Only valid/issued/busy
      // control bits stay on the reset network.
    end
  end

  // ==========================================================================
  //  Assertions (enable with +define+RAPT_ASSERT_EN)
  // ==========================================================================

`ifdef RAPT_SVA_ACTIVE
  for (genvar e = 0; e < MDQ_SIZE; e++) begin : g_writeback_owner
    wire issued = read_ticket_fire && read_ticket_index == MDQLen'(e);
    wire completes = fu_out_valid && fu_out_tag == MDQLen'(e);
    wire [$bits({mdq_dest[e], mdq_generation[e], mdq_prd[e], mdq_rd[e]})-1:0] identity =
        {mdq_dest[e], mdq_generation[e], mdq_prd[e], mdq_rd[e]};
    logic [$bits(identity)-1:0] issue_identity;
    always_ff @(posedge clock) begin
      if (issued) issue_identity <= identity;
    end
    wire wb_matches = {exu_wb_mul.dest, exu_wb_mul.generation,
                       exu_wb_mul.prd, exu_wb_mul.rd} == issue_identity;
    `RAPT_SVA_IMPLY(clock, reset, MDQ_OWNER_RETURN, completes, wb_matches)
  end
  // ONE_HOT: issue select must be one-hot (age matrix strict partial order).
  `RAPT_SVA_IMPLY(clock, reset, MDQ_SEL_ONEHOT, sel_found, $onehot(sel_onehot))

`endif

  // HANDSHAKE: a completing tag must reference a valid, issued entry.
  `RAPT_SVA_IMPLY(clock, reset, MDQ_WB_VALID_ENTRY, fu_out_valid,
                  (mdq_valid[fu_out_tag] && mdq_issued[fu_out_tag]))

endmodule
