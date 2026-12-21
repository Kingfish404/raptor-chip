// ---- tb_predict_history ----
module tb_predict_history;
  logic clock = 0, reset = 1, clear = 0, flush = 0, decode_recover = 0;
  always #5 clock = ~clock;
  logic fetch_valid = 0, fetch_taken = 0, fetch_pc_bit = 0;
  logic decode_valid = 0, decode_taken = 0, decode_pc_bit = 0;
  logic commit_valid = 0, commit_taken = 0, commit_pc_bit = 0;
  int unsigned rng;
  wire fetch_prior_valid = fetch_valid && rng[18];
  wire decode_prior_valid = decode_valid && rng[19];
  wire fetch_prior_pc_bit = rng[20];
  wire decode_prior_pc_bit = rng[21];
  wire commit_prior_valid = commit_valid && rng[22];
  wire commit_prior_taken = rng[23];
  wire commit_prior_pc_bit = rng[24];
  wire [2:0] correct;
  formal_predict_history #(
      .GhrBits(1),
      .PhrBits(1)
  ) one (
      .*,
      .execute_recover(1'b0),
      .execute_ghr('0),
      .execute_phr('0),
      .correct(correct[0])
  );
  formal_predict_history #(
      .GhrBits(7),
      .PhrBits(3)
  ) odd (
      .*,
      .execute_recover(1'b0),
      .execute_ghr('0),
      .execute_phr('0),
      .correct(correct[1])
  );
  formal_predict_history standard (
      .*,
      .execute_recover(1'b0),
      .execute_ghr('0),
      .execute_phr('0),
      .correct(correct[2])
  );
  int seed;

  initial begin
    if (!$value$plusargs("SEED=%d", seed)) seed = 1;
    rng = 32'(seed);
    repeat (2) @(negedge clock);
    reset = 0;
    // Fill past the longest instantiated history before injecting recovery.
    fetch_valid = 1;
    decode_valid = 1;
    commit_valid = 1;
    for (int i = 0; i < 140; i++) begin
      fetch_taken = i[0];
      decode_taken = i[1];
      commit_taken = i[2];
      fetch_pc_bit = i[2];
      decode_pc_bit = i[0];
      commit_pc_bit = i[1];
      #1;
      assert (&correct)
      else $fatal(1, "long-history query");
      @(negedge clock);
      assert (&correct)
      else $fatal(1, "long-history shift/truncation");
    end
    for (int i = 0; i < 10000; i++) begin
      rng ^= rng << 13;
      rng ^= rng >> 17;
      rng ^= rng << 5;
      {clear, flush, decode_recover, fetch_valid, fetch_taken, fetch_pc_bit,
       decode_valid, decode_taken, decode_pc_bit, commit_valid, commit_taken, commit_pc_bit} = rng[11:0];
      clear = rng[18:12] == 0;
      flush = rng[22:19] == 0;
      decode_recover = rng[26:23] == 0;
      #1;
      assert (&correct)
      else $fatal(1, "history query/reference disagreement");
      @(negedge clock);
      assert (&correct)
      else $fatal(1, "history state/reference disagreement");
    end
    $display("PASS: history boundaries + combinational next-query, three widths, seed %0d", seed);
    $finish;
  end
  initial begin
    #200000;
    $fatal(1, "history timeout");
  end
endmodule


// ---- tb_predict_history_pipeline ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_predict_history_pipeline;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rou_cmu_if rou_cmu ();
  ifu_bpu_if ifu_bpu ();
`ifdef RAPT_FETCH_LOOKAHEAD
  assign ifu_bpu.aux_exact_pc = `RAPT_FETCH_RESPONSE_STAGE ? ifu_bpu.aux_pc
      : ifu_bpu.aux_pc + ($bits(
      ifu_bpu.aux_pc
  )'({ifu_bpu.aux_position, 1'b0}) + 2);
`endif
  ifu_idu_if ifu_idu ();
  idu_rnu_if idu_rnu ();
  idu_bpu_if idu_bpu ();
  rapt_recovery_if recovery ();
  logic execute_recover = 0;
  logic [XLEN-1:0] indirect_pc = 'h5000;
  logic [63:0] execute_ghr = 0, snapshot_ghr;
  logic [7:0] execute_phr = 0, snapshot_phr;
  rapt_idu idu (.*);
  rapt_cmu cmu (.*);
  rapt_bpu bpu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .decode_target_q('0),
      .preserve_fetch(1'b0),
      .execute_ras_ckpt('0),
      .snapshot_ras_ckpt(),
      .*
  );
  rapt_pkg::issue_packet_t iss;
  rapt_pkg::completion_t wb_branch;
  rapt_ieu_pipe_branch branch_pipe (.*);
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  task automatic receive(input logic [31:0] inst, input logic [XLEN-1:0] pc, prediction,
                         input bit predicted_taken);
    ifu_idu.slot[0] = '0;
    ifu_idu.slot[0].inst = inst;
    ifu_idu.slot[0].pc = pc;
    ifu_idu.slot[0].pnpc = prediction;
    ifu_idu.slot[0].predicted_taken = predicted_taken;
    ifu_idu.valid[0] = 1;
    tick(1);
    ifu_idu.valid[0] = 0;
    #1;
  endtask

  task automatic check_indirect_target(input logic [XLEN-1:0] target, expected);
    ifu_bpu.nextpc = indirect_pc;
    tick(1);
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[0].jren = 1;
    rou_cmu.slot[0].pc = indirect_pc;
    rou_cmu.slot[0].npc = target;
    rou_cmu.branch_target_pc = target;
    rou_cmu.next_pc = target;
    rou_cmu.flush_pipe = !ifu_bpu.taken || ifu_bpu.npc != target;
    tick(1);
    rou_cmu.slot[0] = '0;
    rou_cmu.flush_pipe = 0;
    tick(1);
    check(ifu_bpu.taken && ifu_bpu.npc == expected, "retired indirect target prediction");
  endtask

  initial begin
    recovery.pending = 0;
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 0);
    rou_cmu.slot = '{default:'0};
    rou_cmu.data_context_change = 0;
    rou_cmu.branch_target_pc = 0;
    rou_cmu.next_pc = 0;
    rou_cmu.redirect_pc = 0;
    rou_cmu.btaken = 0;
    rou_cmu.ben = 0;
    rou_cmu.jen = 0;
    rou_cmu.jren = 0;
    rou_cmu.atomic_sc = 0;
    rou_cmu.fence_time = 0;
    rou_cmu.sfence_valid = 0;
    rou_cmu.sfence_all_vpn = 1;
    rou_cmu.sfence_all_asid = 1;
    rou_cmu.sfence_vpn = 0;
    rou_cmu.sfence_asid = 0;
    rou_cmu.cbo_inval = 0;
    rou_cmu.cbo_block = '0;
    rou_cmu.fence_i = 0;
    rou_cmu.flush_pipe = 0;
    rou_cmu.flush_redirect = 0;
    rou_cmu.time_trap = 0;
    rou_cmu.rob_head = 0;
    ifu_idu.slot = '{default:'0};
    ifu_idu.valid = '{default:0};
    idu_rnu.ready = '{default:1};
    iss = '0;
    ifu_bpu.nextpc = 0;
    ifu_bpu.pc_update = 1;
    ifu_bpu.history_valid = 0;
    ifu_bpu.history_taken = 0;
    ifu_bpu.history_pc_bit = 0;
    ifu_bpu.ras_push = 0;
    ifu_bpu.ras_pop = 0;
    ifu_bpu.ras_push_addr = 0;
`ifdef RAPT_FETCH_LOOKAHEAD
    ifu_bpu.aux_query = 0;
    ifu_bpu.aux_pc = 0;
    ifu_bpu.aux_position = 0;
`endif
    tick(3);
    reset = 0;
    tick(3);
    check(bpu.gshare == 0 && bpu.rgshare == 0, "query-only history must hold");
    ifu_bpu.history_valid = 1;
    ifu_bpu.history_taken = 1;
    ifu_bpu.history_pc_bit = 1;
    #1;
    check(bpu.dirp_read_ghr == 1 && bpu.dirp_read_phr == 1,
          "query includes current accepted branch");
    tick(1);
    ifu_bpu.history_taken = 0;
    ifu_bpu.history_pc_bit = 0;
    tick(1);
    ifu_bpu.history_valid = 0;
    check(bpu.gshare == 2 && bpu.phr == 2, "two fetched branch outcomes");
    tick(3);
    check(bpu.gshare == 2, "repeated query must not append");

    // BEQ +8 accepted by IDU: repair stale target and discard younger fetched
    // history, while retaining this very branch's taken and PC[1] bits.
    receive(32'h00000463, 'h1002, 'h2000, 1);
    check(
        idu_bpu.history_valid && idu_bpu.history_taken && idu_bpu.history_pc_bit
        && idu.redirect && !idu_bpu.history_recover,
        "decode branch/pending resteer event");
    tick(1);
    check(idu_bpu.history_recover && !idu_bpu.history_valid, "delayed history recovery");
    check(bpu.dirp_read_ghr == 1 && bpu.dirp_read_phr == 1,
          "resteer query uses post-decode watermark");
    tick(1);
    check(bpu.gshare == 1 && bpu.u_history.decode_ghr == 1, "IDU watermark recovery");

    idu_rnu.ready = '{default: 0};
    receive(32'h00000463, 'h3000, 'h3004, 0);
    ifu_bpu.history_valid = 1;
    ifu_bpu.history_taken = 1;
    tick(1);
    ifu_bpu.history_valid = 0;
    check(!idu_bpu.history_valid && bpu.gshare == 3 && bpu.u_history.decode_ghr == 1,
          "stalled decode must not advance its history");
    // Commit in non-first slot + flush restores POST-commit history and kills
    // the stalled instruction, even if its ready is asserted on this edge.
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[1].valid = 1;
    rou_cmu.slot[1].ben = 1;
    rou_cmu.slot[1].pc = 'h1002;
    rou_cmu.slot[1].btaken = 1;
    rou_cmu.flush_pipe = 1;
    idu_rnu.ready = '{default:1};
    #1;
    check(!idu_bpu.history_valid && bpu.dirp_read_ghr == 1 && bpu.dirp_read_phr == 1,
          "commit-flush query uses true branch outcome");
    tick(1);
    rou_cmu.slot = '{default:'0};
    rou_cmu.flush_pipe = 0;
    check(bpu.gshare == 1 && bpu.rgshare == 1 && bpu.rphr == 1, "commit flush state");
    // Non-branch flush, then faulting branch flush: neither appends history.
    rou_cmu.slot[0].valid = 1;
    rou_cmu.flush_pipe = 1;
    tick(1);
    check(bpu.gshare == 1 && bpu.phr == 1, "non-branch flush fabricated history");
    rou_cmu.slot[0].ben = 1;
    rou_cmu.slot[0].trap = 1;
    #1;
    check(!cmu_bcast.ben, "faulting branch must not train history");
    tick(1);
    check(bpu.gshare == 1 && bpu.rgshare == 1, "trap branch fabricated history");
    rou_cmu.slot = '{default:'0};
    rou_cmu.flush_pipe = 0;
    rou_cmu.fence_time = 1;
    rou_cmu.sfence_valid = `RAPT_SFENCE_SELECTIVE != 0;
    rou_cmu.flush_pipe = 1;
    tick(1);
    rou_cmu.flush_pipe = 0;
    rou_cmu.fence_time = 0;
    rou_cmu.sfence_valid = 0;
    rou_cmu.cbo_inval = 0;
    rou_cmu.cbo_block = '0;
    if (`RAPT_SFENCE_KEEP_STATE >= 3) begin
      check(
          bpu.gshare == 1 && bpu.phr == 1 && bpu.rgshare == 1 && bpu.rphr == 1
            && bpu.u_history.decode_ghr == 1 && bpu.u_history.decode_phr == 1,
          "SFENCE lost committed history or failed to restore speculative watermarks");
    end else begin
      check(
          bpu.gshare == 0 && bpu.phr == 0 && bpu.rgshare == 0 && bpu.rphr == 0
            && bpu.u_history.decode_ghr == 0 && bpu.u_history.decode_phr == 0,
          "legacy fence clearing left history watermarks valid");
    end
    // The following scenarios start from an explicitly empty baseline,
    // independently of whether SFENCE preserves prediction state.
    ifu_idu.slot = '{default:'0};
    ifu_idu.valid = '{default:0};
    ifu_bpu.history_valid = 0;
    reset = 1;
    tick(2);
    reset = 0;
    tick(2);

    // Next-PC equality does not encode direction when branch target == PC+4.
    receive(32'h00000263, 'h4000, 'h4004, 1);
    check(idu_rnu.slot[0].uop.execute.branch.predicted_taken && idu_bpu.history_taken,
          "direction metadata lost when taken target equals fall-through");
    iss = '0;
    iss.valid = 1;
    iss.uop = idu_rnu.slot[0].uop;
    iss.op1 = 0;
    iss.op2 = 0;
    #1;
    check(wb_branch.btaken && wb_branch.npc == 'h4004 && !wb_branch.mispredict,
          "branch pipe resolves actual direction and target");
    iss.uop.execute.branch.predicted_taken = 0;
    #1;
    check(wb_branch.btaken && wb_branch.npc == 'h4004 && !wb_branch.mispredict,
          "prediction comparison must not remain in the branch pipe");
    iss.op2 = 1;
    #1;
    check(!wb_branch.btaken && !wb_branch.mispredict, "matching not-taken direction");
    iss.uop.execute.branch.predicted_taken = 1;
    #1;
    check(!wb_branch.btaken && !wb_branch.mispredict,
          "prediction comparison belongs to the ROB checkpoint target file");

    // Completion-time recovery must repair fetch+decode watermarks combinationally
    // so the redirected fetch query does not keep younger speculative GHR bits.
    ifu_bpu.history_valid = 1;
    ifu_bpu.history_taken = 1;
    tick(1);
    ifu_bpu.history_valid = 0;
    execute_ghr = 64'ha;
    execute_phr = 8'h5;
    execute_recover = 1;
    #1;
    check(bpu.dirp_read_ghr == 64'ha && bpu.dirp_read_phr == 8'h5,
          "execute-recovery query uses checkpointed history");
    tick(1);
    execute_recover = 0;
    check(
        bpu.gshare == 64'ha && bpu.u_history.decode_ghr == 64'ha
              && bpu.phr == 8'h5 && bpu.u_history.decode_phr == 8'h5,
        "execute-recovery overwrites fetch and decode watermarks");
    // Repeated deltas qualify on the third target. Changes of direction or
    // a prediction outside the current 64 KiB region fall back to the last target.
    check_indirect_target('h1200, 'h1200);
    check_indirect_target('h1240, 'h1240);
    check_indirect_target('h1280, 'h12c0);
    ifu_bpu.pc_update = 0;
    ifu_bpu.nextpc = 'h6000;
    tick(2);
    check(ifu_bpu.taken && ifu_bpu.npc == 'h12c0, "disabled indirect lookup must hold");
    ifu_bpu.pc_update = 1;
    check_indirect_target('h12c0, 'h1300);  // Correct prediction retires without a flush.
    check_indirect_target('h1280, 'h1280);
    check_indirect_target('h1240, 'h1200);
    check_indirect_target('h1200, 'h11c0);
    check_indirect_target('h10080, 'h10080);
    check_indirect_target('h10040, 'h10040);
    check_indirect_target('h10000, 'h10000);
    check_indirect_target('h10000, 'h10000);
    execute_ghr = 64'habe_5aaf;
    execute_recover = 1;
    tick(1);
    execute_recover = 0;
    check(bpu.repeat_hit_q && ifu_bpu.npc == 'h10000,
          "stable indirect site spans fetched history contexts");
    check(bpu.itt_rtag_q == (indirect_pc[14:6] ^ execute_ghr[13:5] ^ execute_ghr[27:19]),
          "ITT samples post-redirect history on the BTB lookup edge");
    // A younger instruction retires with a correctly predicted JALR. The
    // commit-group successor lies past the jump target.
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[0].jren = 1;
    rou_cmu.slot[0].pc = indirect_pc;
    rou_cmu.slot[0].npc = 'h10000;
    rou_cmu.slot[1].valid = 1;
    rou_cmu.slot[1].pc = 'h10000;
    rou_cmu.next_pc = 'h10004;
    tick(1);
    rou_cmu.slot = '{default: '0};
    tick(1);
    check(ifu_bpu.taken && ifu_bpu.npc == 'h10000, "co-retirement preserves jump target");
    ifu_bpu.nextpc = indirect_pc + 'h8000;
    tick(1);
    check(!bpu.repeat_hit_q, "repeated-target steering requires the full site address");
    check_indirect_target('h1ff40, 'h1ff40);
    check_indirect_target('h1ff80, 'h1ff80);
    check_indirect_target('h1ffc0, 'h1ffc0);
    check_indirect_target('h20000, 'h20000);
    check_indirect_target('h20040, 'h20040);
    check_indirect_target('h20080, 'h200c0);
    indirect_pc = 'h5020;
    check_indirect_target('h200c0, 'h200c0);
    // Train a backward branch whose high index bits participate in the hash.
    // Decode consumes the first fetched iteration exactly as its update arrives.
    reset = 1;
    tick(1);
    reset = 0;
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[0].ben = 1;
    rou_cmu.slot[0].btaken = 1;
    rou_cmu.slot[0].pc = 'h1084;
    rou_cmu.slot[0].npc = 'h1080;
    rou_cmu.branch_target_pc = 'h1080;
    rou_cmu.next_pc = 'h1080;
    tick(1);
    rou_cmu.slot[0] = '0;
    ifu_bpu.nextpc = 'h1084;
    ifu_bpu.history_valid = 1;
    ifu_bpu.history_pc = 15'('h1084 >> 1);
    ifu_bpu.history_taken = 1;
`ifdef RAPT_FETCH_LOOKAHEAD
    if (!`RAPT_FETCH_RESPONSE_STAGE && rapt_pkg::DecodeWidth > 1) begin
      ifu_bpu.aux_pc = 'h1080;
      ifu_bpu.aux_position = 1;  // Second halfword after the packet base.
    end else ifu_bpu.aux_pc = 'h1084;
`endif
    receive(32'hfe000ee3, 'h1084, 'h1080, 1);  // beq x0,x0,-4
    check(idu_bpu.history_valid && bpu.f2d_count == 0 && bpu.f2d_pop_has_loop,
          "empty loop queue forwards directly to decode");
    check(bpu.lp_cur_iter == 2, "primary query sees the pending iteration");
`ifdef RAPT_FETCH_LOOKAHEAD
    check(bpu.lp_aux_cur_iter == 2, "auxiliary query sees the pending iteration");
`endif
    tick(1);
    ifu_bpu.history_valid = 0;
    check(bpu.f2d_count == 0 && bpu.decode_iter[0] == 2 && bpu.fetch_iter[0] == 2,
          "new loop slot advances both counters once");
    check(
        bpu.ckpt_has_loop[0] && bpu.ckpt_slot[0] == 0
          && bpu.ckpt_iter_before[0] == 1 && bpu.ckpt_iter[0][0] == 2,
        "checkpoint retains the bypassed slot and its before/after counts");
    check(bpu.lp_cur_iter == 3, "consecutive fetch forwards its iteration");
    execute_recover = 1;
    tick(1);
    execute_recover = 0;
    check(!bpu.lp_upd_valid_q && bpu.f2d_count == 0, "recovery discards pending fetch");
    $display("PASS: history IDU/BPU/CMU boundaries, trap/clear, and branch direction metadata");
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "history pipeline timeout");
  end
endmodule
