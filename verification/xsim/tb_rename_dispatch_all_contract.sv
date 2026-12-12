`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_rename_ahead ----
// Exercise the execute-redirect / precise-retirement protocol directly so the
// length of the pending window is independent of cache and issue latency.
module tb_rename_ahead;
  import rapt_pkg::*;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  idu_rnu_if idu_rnu ();
  rnu_rou_if rnu_rou ();
  rapt_recovery_if recovery ();
  checkpoint_release_if checkpoint_release ();
  rou_cmu_if rou_cmu ();
  cmu_bcast_if cmu_bcast ();
  phys_reg_t map_snapshot[RNUMPkg], rat_snapshot[RNUMPkg];
  rapt_rnu dut (
      .clock,
      .reset,
      .idu_rnu,
      .rnu_rou,
      .recovery,
      .checkpoint_release,
      .rou_cmu,
      .cmu_bcast,
      .map_snapshot,
      .rat_snapshot,
      .snapshot_ghr('0),
      .snapshot_phr('0),
      .snapshot_ras_ckpt('0),
      .debug_step_i(1'b0),
      .dbg_gpr_we_i(1'b0),
      .dbg_gpr_addr_i(5'd0),
      .history_restore(),
      .restore_ghr(),
      .restore_phr(),
      .restore_ras_ckpt(),
      .checkpoint_restored(),
      .prf_reclaim_mask()
  );

  task automatic tick;
    @(negedge clock);
    #1;
  endtask

  // Each packet writes x1 repeatedly, with a link-producing branch in lane 1.
  task automatic send_packet(int base);
    for (int s = 0; s < DecodeWidth; s++) begin
      idu_rnu.valid[s] = 1;
      idu_rnu.slot[s] = '0;
      idu_rnu.slot[s].uop.pc = pc_t'(base) + pc_t'(4*s);
      idu_rnu.slot[s].uop.rd = 1;
      idu_rnu.slot[s].rs1 = 1;
      idu_rnu.slot[s].uop.execute.branch.jump = s < 2;
      idu_rnu.slot[s].uop.execute.branch.indirect = s == 1;
    end
    #1;
    assert (idu_rnu.ready[DecodeWidth-1])
    else $fatal(1, "RNQ full");
    tick();
    idu_rnu.valid = '{default: 0};
  endtask

  task automatic redirect(branch_checkpoint_t id);
    recovery.pending = 1;
    recovery.redirect_valid = 1;
    recovery.checkpoint_valid = 1;
    recovery.checkpoint = id;
    #1;
    assert (dut.history_restore)
    else $fatal(1, "missing checkpoint %d", id);
    tick();
    recovery.redirect_valid = 0;
    assert (dut.rename_ahead_active_q)
    else $fatal(1, "failed to enter rename-ahead");
  endtask

  task automatic fill_ahead(int base);
    send_packet(base);
    send_packet(base + 16);
    tick();
    assert (dut.renamed_count == 8 && $countones(
        dut.ahead_prd_mask_q
    ) == 8 && $countones(
        dut.ahead_ckpt_mask_q
    ) == 2)
    else $fatal(1, "ahead packet lost an allocation");
    assert (!rnu_rou.valid[0])
    else $fatal(1, "pending dispatched a uop");
  endtask

  branch_checkpoint_t older, younger, buffered_branch;
  phys_reg_t first_prd, older_link, younger_link, buffered_link, last_prd;
  logic [CoreConfig.phys_regs-1:0] abandoned_prds;
  logic [CoreConfig.branch_checkpoints-1:0] abandoned_checkpoints;
  initial begin
    assert (RenameWidth == 4 && DecodeWidth == 4 && CommitWidth >= 2);
    idu_rnu.valid = '{default:0};
    idu_rnu.slot = '{default:'0};
    rou_cmu.slot = '{default:'0};
    rnu_rou.ready = '{default:1};
    checkpoint_release.valid = '{default:0};
    checkpoint_release.checkpoint = '{default:'0};
    cmu_bcast.flush_pipe = 0;
    recovery.pending = 0;
    recovery.redirect_valid = 0;
    recovery.preserve_fetch = 0;
    recovery.checkpoint_valid = 0;
    repeat (2) tick();
    reset = 0;
    send_packet(0);
    send_packet(16);
    assert (rnu_rou.valid[3]);
    assert (!rnu_rou.checkpoint_valid[0] && rnu_rou.checkpoint_valid[1])
    else $fatal(1, "direct JAL took a checkpoint or JALR lost its checkpoint");
    first_prd = rnu_rou.slot[0].prd;
    older_link = rnu_rou.slot[1].prd;
    older = rnu_rou.checkpoint[1];
    tick();
    younger_link = rnu_rou.slot[1].prd;
    younger = rnu_rou.checkpoint[1];
    tick();
    redirect(younger);
    assert (map_snapshot[1] == younger_link);
    fill_ahead(64);
    abandoned_prds = dut.ahead_prd_mask_q;
    abandoned_checkpoints = dut.ahead_ckpt_mask_q;
    // A late correct completion for the discarded younger path can name an ID
    // now owned by the buffered target path.
    buffered_branch = dut.buffered[1].checkpoint;
    checkpoint_release.checkpoint[0] = buffered_branch;
    checkpoint_release.valid[0] = 1;
    tick();
    checkpoint_release.valid[0] = 0;
    assert (dut.checkpoint_live[buffered_branch]);
    redirect(older);
    assert (map_snapshot[1] == older_link && dut.renamed_count == 0);
    assert ((dut.free_q & abandoned_prds) == abandoned_prds);
    assert ((dut.checkpoint_live & abandoned_checkpoints) == '0);
    fill_ahead(128);
    last_prd = map_snapshot[1];

    // The older branch retires along with its preceding x1 writer.
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[0].rd = 1;
    rou_cmu.slot[0].prd = first_prd;
    rou_cmu.slot[0].prs = 1;
    rou_cmu.slot[1].valid = 1;
    rou_cmu.slot[1].rd = 1;
    rou_cmu.slot[1].prd = older_link;
    rou_cmu.slot[1].prs = first_prd;
    cmu_bcast.flush_pipe = 1;
    recovery.preserve_fetch = 1;
    tick();
    rou_cmu.slot = '{default:'0};
    cmu_bcast.flush_pipe = 0;
    recovery.pending = 0;
    recovery.preserve_fetch = 0;
    #1;
    assert (rat_snapshot[1] == older_link && map_snapshot[1] == last_prd);
    assert ($countones(dut.checkpoint_live) == 2 && !dut.rename_ahead_active_q);
    assert (rnu_rou.slot[0].pr1 == older_link);
    buffered_link = rnu_rou.slot[1].prd;
    buffered_branch = rnu_rou.checkpoint[1];
    for (int row = 0; row < 2; row++) begin
      for (int s = 0; s < RenameWidth; s++) begin
        assert (rnu_rou.valid[s] && rnu_rou.slot[s].uop.pc == pc_t'(128 + 16 * row + 4 * s));
        if (s > 0) assert (rnu_rou.slot[s].prs == rnu_rou.slot[s-1].prd);
      end
      tick();
    end
    redirect(buffered_branch);
    assert (map_snapshot[1] == buffered_link);
    fill_ahead(192);

    // An older precise trap retires before this recovery owner.
    cmu_bcast.flush_pipe = 1;
    tick();
    recovery.pending = 0;
    cmu_bcast.flush_pipe = 0;
    #1;
    assert (!rnu_rou.valid[0] && dut.checkpoint_live == '0 && dut.renamed_empty);
    assert (!dut.rename_ahead_active_q && dut.ahead_prd_mask_q == '0);
    assert (map_snapshot[1] == rat_snapshot[1] && dut.free_q == ~dut.arch_allocated_q);
    // With no snapshot, a preserved fetch stream still waits for the RAT
    // rebuild. It must survive in RNQ and rename from the committed identity.
    recovery.pending = 1;
    recovery.redirect_valid = 1;
    recovery.checkpoint_valid = 0;
    tick();
    recovery.redirect_valid = 0;
    send_packet(256);
    tick();
    assert (!dut.rename_ahead_active_q && dut.renamed_empty && dut.decoded_count == 4);
    cmu_bcast.flush_pipe = 1;
    recovery.preserve_fetch = 1;
    tick();
    cmu_bcast.flush_pipe = 0;
    recovery.preserve_fetch = 0;
    recovery.pending = 0;
    tick();
    assert (rnu_rou.valid[3] && rnu_rou.slot[0].uop.pc == pc_t'(256));
    assert (rnu_rou.slot[0].pr1 == rat_snapshot[1]);
    $display("PASS: superseding recovery, late release, two-row handoff and older trap flush");
    $finish;
  end
endmodule

// ---- tb_rename_branch_pair ----
module tb_rename_branch_pair;
  import rapt_pkg::*;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  idu_rnu_if idu_rnu ();
  rnu_rou_if rnu_rou ();
  rapt_recovery_if recovery ();
  checkpoint_release_if checkpoint_release ();
  rou_cmu_if rou_cmu ();
  cmu_bcast_if cmu_bcast ();
  logic [63:0] snapshot_ghr, restore_ghr, expected_ghr[4];
  logic [7:0] snapshot_phr, restore_phr, expected_phr[4];
  logic [15:0] restore_ras_ckpt;
  branch_checkpoint_t ids[4];
  logic [3:0] seen;
  logic history_restore;
  rapt_rnu dut (
      .clock,
      .reset,
      .idu_rnu,
      .rnu_rou,
      .recovery,
      .checkpoint_release,
      .rou_cmu,
      .cmu_bcast,
      .map_snapshot(),
      .rat_snapshot(),
      .snapshot_ghr,
      .snapshot_phr,
      .snapshot_ras_ckpt(16'h5432),
      .debug_step_i(1'b0),
      .dbg_gpr_we_i(1'b0),
      .dbg_gpr_addr_i(5'd0),
      .history_restore,
      .restore_ghr,
      .restore_phr,
      .restore_ras_ckpt,
      .checkpoint_restored(),
      .prf_reclaim_mask()
  );
  `include "tb_common.svh"

  always @(posedge clock) begin
    if (reset) seen <= 0;
    else
      for (int s = 0; s < RenameWidth; s++) begin
        if (dut.checkpoint_allocate_valid[s]) begin
          automatic int id = int'(dut.candidate[s].uop.pc[4:3]);
          if (dut.checkpoint_allocate_ghr[s] != expected_ghr[id]
            || dut.checkpoint_allocate_phr[s] != expected_phr[id])
            $fatal(1, "checkpoint %0d recorded a different branch's history", id);
          ids[id] <= dut.checkpoint_allocate_id[s];
          seen[id] <= 1;
        end
      end
  end

  task automatic exercise(input int recover_id);
    reset = 1;
    recovery.pending = 0;
    recovery.redirect_valid = 0;
    recovery.checkpoint_valid = 0;
    idu_rnu.valid = '{default:0};
    rnu_rou.ready = '{default:0};
    snapshot_ghr = 64'hdbac_512f_b649_1253;
    snapshot_phr = 8'hd3;
    tick(3);
    reset = 0;
    for (int group = 0; group < 2; group++) begin
      idu_rnu.prior_ghr_msb = snapshot_ghr[62];
      idu_rnu.prior_phr_msb = snapshot_phr[6];
      for (int s = 0; s < 4; s++) begin
        idu_rnu.valid[s] = 1;
        idu_rnu.slot[s] = '0;
        idu_rnu.slot[s].uop.pc = pc_t'(16*group + 4*s + 2 * int'(s == 2));
        if (s == 0 || s == 2) begin
          automatic int id = 2 * group + s / 2;
          idu_rnu.slot[s].uop.execute.branch.conditional = 1;
          idu_rnu.slot[s].uop.execute.branch.predicted_taken = s != 0;
          snapshot_ghr = {snapshot_ghr[62:0], s != 0};
          snapshot_phr = {snapshot_phr[6:0], idu_rnu.slot[s].uop.pc[1]};
          expected_ghr[id] = snapshot_ghr;
          expected_phr[id] = snapshot_phr;
        end
      end
      #1;
      check(idu_rnu.ready[3], "four-wide rename input unavailable");
      tick(1);
    end
    idu_rnu.valid = '{default:0};
    rnu_rou.ready = '{default:1};
    tick(8);
    check(&seen, "missing conditional checkpoint");
    recovery.pending = 1;
    recovery.redirect_valid = 1;
    recovery.checkpoint_valid = 1;
    recovery.checkpoint = ids[recover_id];
    recovery.taken = !expected_ghr[recover_id][0];
    #1;
    check(
        history_restore && restore_phr == expected_phr[recover_id]
        && restore_ghr == {expected_ghr[recover_id][63:1], recovery.taken}
        && restore_ras_ckpt == 16'h5432,
        "recovery at individual conditional");
    tick(1);
  endtask
  initial begin
    for (int id = 0; id < 4; id++) exercise(id);
    $display("PASS: four individual paired-branch checkpoints RV%0d", `RAPT_XLEN);
    $finish;
  end
endmodule

// ---- tb_rename_random ----
module tb_rename_random;
  import rapt_pkg::*;
  function automatic core_config_t test_config();
    core_config_t c = CoreConfig;
    c.phys_regs=c.arch_regs+6;
    c.rename_entries=7;
    return c;
  endfunction
  localparam core_config_t Cfg = test_config();
  // Mirrors rapt_rnu's renamed_t; the predicted next PC travels beside the uop.
  typedef struct packed {
    uop_t uop;
    pc_t pnpc;
    tage_meta_t tage_meta;
    xlen_t op1,op2;
    phys_reg_t pr1,pr2,prd,prs;
    logic checkpoint_valid;
    branch_checkpoint_t checkpoint;
  } renamed_record_t;
  logic clock = 0, reset = 1, running = 1;
  always #5 clock = ~clock;
  idu_rnu_if idu_rnu ();
  rnu_rou_if rnu_rou ();
  rapt_recovery_if recovery ();
  checkpoint_release_if checkpoint_release ();
  rou_cmu_if commit_bus ();
  cmu_bcast_if cmu_bcast ();
  phys_reg_t map_snapshot[RNUMPkg], rat_snapshot[RNUMPkg];
  rapt_rnu #(
      .Cfg(Cfg),
      .PLEN($bits(phys_reg_t))
  ) dut (
`ifdef RAPT_V_EXTENSION
      .committed_vector_config('0),
`endif
      .clock,
      .reset,
      .idu_rnu,
      .rnu_rou,
      .recovery,
      .checkpoint_release,
      .rou_cmu(commit_bus),
      .cmu_bcast,
      .map_snapshot,
      .rat_snapshot
  ,
      .snapshot_ghr('0),
      .snapshot_phr('0),
      .snapshot_ras_ckpt('0),
      .debug_step_i(1'b0),
      .dbg_gpr_we_i(1'b0),
      .dbg_gpr_addr_i(5'd0),
      .history_restore(),
      .restore_ghr(),
      .restore_phr(),
      .restore_ras_ckpt(),
      .checkpoint_restored(),
      .prf_reclaim_mask()
  );
  decoded_slot_t accepted[$], decoded;
  renamed_record_t output_model[$], pending_commit[$], expected, retired;
  phys_reg_t map_model[RNUMPkg], rat_model[RNUMPkg];
  logic [Cfg.phys_regs-1:0] free_model, available;
  logic [31:0] random_state = 32'h176adc05;
  int cycle = 0, sent = 0, renamed = 0, drained = 0, commits = 0, flushes = 0;
  int exhaustion = 0, waw = 0, zero_writes = 0, commit_flush = 0;
  int multi_commit_flush = 0, waw_commit_flush = 0;
  int allocated, count;
  always @(posedge clock)
    if (!reset) begin
      cycle++;
      assert (dut.free_q == free_model)
      else $fatal(1, "free bitmap mismatch cycle=%0d", cycle);
      for (int r = 0; r < RNUMPkg; r++) begin
        assert (map_snapshot[r] == map_model[r])
        else $fatal(1, "MAP mismatch x%0d", r);
        assert (rat_snapshot[r] == rat_model[r])
        else $fatal(1, "RAT mismatch x%0d", r);
      end
      available=free_model; // allocation never reuses this cycle's releases
      count=0;
      for (int c = 0; c < CommitWidth; c++)
      if (commit_bus.slot[c].valid) begin
        count++;
        commits++;
        if (commit_bus.slot[c].rd != 0) begin
          assert (commit_bus.slot[c].prs == rat_model[commit_bus.slot[c].rd])
          else $fatal(1, "stale mapping did not form a WAW chain");
          rat_model[commit_bus.slot[c].rd]=commit_bus.slot[c].prd;
          free_model[commit_bus.slot[c].prs]=1;
        end
      end
      if (cmu_bcast.flush_pipe) begin
        flushes++;
        if (count > 0) commit_flush++;
        if (count > 1) multi_commit_flush++;
        for (int c = 1; c < CommitWidth; c++)
        for (int older = 0; older < c; older++)
        if (commit_bus.slot[c].valid && commit_bus.slot[older].valid
            && commit_bus.slot[c].rd != 0 && commit_bus.slot[c].rd == commit_bus.slot[older].rd)
          waw_commit_flush++;
        accepted.delete();
        output_model.delete();
        pending_commit.delete();
        free_model = '1;
        for (int r = 0; r < RNUMPkg; r++) begin
          map_model[r]=rat_model[r];
          free_model[rat_model[r]]=0;
        end
      end else begin
        for (int s = 0; s < DecodeWidth; s++)
        if (idu_rnu.valid[s] && idu_rnu.ready[s]) begin
          accepted.push_back(idu_rnu.slot[s]);
          sent++;
        end
        for (int s = 0; s < RenameWidth; s++)
        if (rnu_rou.valid[s] && rnu_rou.ready[s]) begin
          assert (output_model.size() > 0)
          else $fatal(1, "unallocated output");
          expected = output_model.pop_front();
          assert (rnu_rou.slot[s].uop==expected.uop
            && rnu_rou.slot[s].op1==expected.op1 && rnu_rou.slot[s].op2==expected.op2
            && rnu_rou.slot[s].tage_meta==expected.tage_meta
            && rnu_rou.slot[s].pr1==expected.pr1 && rnu_rou.slot[s].pr2==expected.pr2
            && rnu_rou.slot[s].prd==expected.prd && rnu_rou.slot[s].prs==expected.prs
            && rnu_rou.checkpoint_valid[s]==expected.checkpoint_valid
            && rnu_rou.checkpoint[s]==expected.checkpoint)
          else $fatal(1, "renamed output lost/reordered/corrupted");
          pending_commit.push_back(expected);
          drained++;
        end
        if (dut.candidate_valid[0] && !dut.candidate_ready[0] && available == '0) exhaustion++;
        for (int s = 0; s < RenameWidth; s++)
        if (dut.renamed_valid[s]) begin
          assert (accepted.size() > 0)
          else $fatal(1, "rename before input acceptance");
          decoded=accepted.pop_front();
          expected='0;
          expected.uop=decoded.uop;
          expected.op1=decoded.op1;
          expected.op2=decoded.op2;
          expected.pnpc=decoded.pnpc;
          expected.tage_meta=decoded.tage_meta;
          expected.pr1=map_model[decoded.rs1];
          expected.pr2=map_model[decoded.rs2];
          expected.prs=map_model[decoded.uop.rd];
          if (decoded.uop.rd != 0) begin
            allocated = -1;
            for (int p = Cfg.phys_regs - 1; p > 0; p--) if (available[p]) allocated = p;
            assert (allocated > 0)
            else $fatal(1, "allocation from empty free set");
            expected.prd=phys_reg_t'(allocated);
            available[allocated]=0;
            free_model[allocated]=0;
            map_model[decoded.uop.rd]=expected.prd;
            for (int older = 0; older < s; older++)
            if (dut.renamed_valid[older] && dut.candidate[older].uop.rd == decoded.uop.rd) waw++;
          end else zero_writes++;
          assert (dut.renamed[s] == expected)
          else $fatal(1, "rename RAW/WAW/tag/value mismatch");
          output_model.push_back(expected);
          renamed++;
        end
      end
    end
  always @(negedge clock)
    if (!reset && running) begin
      random_state={random_state[30:0],random_state[31]^random_state[21]^random_state[1]^random_state[0]};
      cmu_bcast.flush_pipe=cycle%83==82;
      for (int s = 0; s < RenameWidth; s++)
      rnu_rou.ready[s] = s < int'(random_state[7:0]) % (RenameWidth + 1);
      commit_bus.slot = '{default: '0};
      for (int c = 0; c < CommitWidth; c++)
      if (c<int'(random_state[15:8])%(CommitWidth+1) && pending_commit.size()>0 && cycle%19>5) begin
        retired=pending_commit.pop_front();
        commit_bus.slot[c].valid=1;
        commit_bus.slot[c].rd=retired.uop.rd;
        commit_bus.slot[c].prd=retired.prd;
        commit_bus.slot[c].prs=retired.prs;
      end
      for (int s = 0; s < DecodeWidth; s++) begin
        automatic int id = sent + s;
        idu_rnu.valid[s]=1;
        idu_rnu.slot[s]='0;
        idu_rnu.slot[s].tage_meta=tage_meta_t'(id);
        idu_rnu.slot[s].uop.pc=xlen_t'(64'h1234567800000000) + xlen_t'(id*4);
        idu_rnu.slot[s].uop.rd=id%9==0 ? '0 : arch_reg_t'(id/2%7+1);
        idu_rnu.slot[s].rs1=arch_reg_t'(id*3%8);
        idu_rnu.slot[s].rs2=arch_reg_t'((id+7)%8);
        // RV64 must transport nontrivial upper halves, not only zero/sign extension.
        idu_rnu.slot[s].op1=xlen_t'(64'ha5c39e1700000000) ^ xlen_t'(id);
        idu_rnu.slot[s].op2=xlen_t'(64'h3e7a82d100000000) ^ xlen_t'(~id);
      end
    end
  initial begin
    void'($value$plusargs("SEED=%d", random_state));
    assert (random_state != 0)
    else $fatal(1, "SEED must be nonzero for the LFSR");
    idu_rnu.valid='{default:0};
    idu_rnu.slot='{default:'0};
    rnu_rou.ready='{default:0};
    commit_bus.slot='{default:'0};
    cmu_bcast.flush_pipe=0;
    recovery.pending=0;
    recovery.redirect_valid=0;
    recovery.owner='0;
    recovery.generation='0;
    recovery.target='0;
    recovery.checkpoint_valid=0;
    recovery.checkpoint='0;
    checkpoint_release.valid='{default:0};
    checkpoint_release.checkpoint='{default:'0};
    free_model='1;
    for (int r = 0; r < RNUMPkg; r++) begin
      map_model[r]=phys_reg_t'(r);
      rat_model[r]=phys_reg_t'(r);
      free_model[r]=0;
    end
    repeat (3) @(negedge clock);
    #1;
    reset = 0;
    repeat (5000) @(negedge clock);
    #1;
    running=0;
    cmu_bcast.flush_pipe=1;
    idu_rnu.valid='{default:0};
    commit_bus.slot='{default:'0};
    @(negedge clock);
    #1;
    assert ($countones(dut.free_q) == 6)
    else $fatal(1, "flush leaked registers");
    assert (renamed>1000 && drained>1000 && commits>1000 && waw>0 && exhaustion>0
            && zero_writes>0 && commit_flush>0 && multi_commit_flush>0 && waw_commit_flush>0)
    else $fatal(1, "missing random coverage");
    $write("PASS: XLEN=%0d D/R/C=%0d/%0d/%0d randomized rename ", $bits(xlen_t), DecodeWidth,
           RenameWidth, CommitWidth);
    $write("%0d uops, %0d commits, %0d WAW, %0d exhaustion cycles, ", renamed, commits, waw,
           exhaustion);
    $display("%0d commit+flush, %0d multi-commit+flush, %0d WAW+flush", commit_flush,
             multi_commit_flush, waw_commit_flush);
    $finish;
  end
  initial begin
    #60000;
    $fatal(1, "random rename timeout");
  end
endmodule

// ---- tb_vset_recovery ----
module tb_vset_recovery;
  import rapt_pkg::*;
  logic clock = 0, reset = 1;
  always #5 clock = !clock;
  idu_rnu_if idu_rnu ();
  rnu_rou_if rnu_rou ();
  rapt_recovery_if recovery ();
  checkpoint_release_if checkpoint_release ();
  rou_cmu_if rou_cmu ();
  cmu_bcast_if cmu_bcast ();
  vector_config_t committed_vector_config;
  branch_checkpoint_t saved;
  uop_t output_group[2];
  rapt_rnu dut (
      .clock,
      .reset,
      .idu_rnu,
      .rnu_rou,
      .recovery,
      .checkpoint_release,
      .rou_cmu,
      .cmu_bcast,
      .committed_vector_config,
      .snapshot_ghr('0),
      .snapshot_phr('0),
      .snapshot_ras_ckpt('0),
      .debug_step_i(1'b0),
      .dbg_gpr_we_i(1'b0),
      .dbg_gpr_addr_i(5'd0),
      .history_restore(),
      .restore_ghr(),
      .restore_phr(),
      .restore_ras_ckpt(),
      .checkpoint_restored(),
      .prf_reclaim_mask(),
      .map_snapshot(),
      .rat_snapshot()
  );

  localparam logic [31:0] Keep   = 32'h00007057;  // vsetvli x0,x0,e8,m1
  localparam logic [31:0] Branch = 32'h00000063;
  function automatic logic [31:0] immediate(input int avl, input int vtype);
    return {2'b11, 10'(vtype), 5'(avl), 3'b111, 5'd0, 7'h57};
  endfunction

  // Handshake at the real decode and dispatch boundaries. Both lanes must
  // emerge together so the test also checks the intra-group snapshot prefix.
  task automatic group(input logic [31:0] first, input logic [31:0] second);
    logic [31:0] insn[2];
    insn = '{first, second};
    for (int i = 0; i < 2; i++) begin
      idu_rnu.valid[i] = 1;
      idu_rnu.slot[i] = '0;
      idu_rnu.slot[i].uop.imm = insn[i];
      idu_rnu.slot[i].uop.execute.vector = insn[i] != Branch;
      idu_rnu.slot[i].uop.execute.branch.conditional = insn[i] == Branch;
    end
    do @(posedge clock); while (!idu_rnu.ready[1]);
    @(negedge clock);
    idu_rnu.valid = '{default: 0};
    do @(posedge clock); while (!rnu_rou.valid[0]);
    assert (rnu_rou.valid[1])
    else $fatal(1, "lost second rename lane");
    for (int i = 0; i < 2; i++) begin
      output_group[i] = rnu_rou.slot[i].uop;
      if (insn[i] == Branch) begin
        assert (rnu_rou.checkpoint_valid[i])
        else $fatal(1, "missing checkpoint");
        saved = rnu_rou.checkpoint[i];
      end
    end
    @(negedge clock);
  endtask

  task automatic check_fast(input int lane, input int vtype, input int vl, input bit vill,
                            input bit dynamic_avl);
    vset_operand_t result;
    result = vset_operand_t'(output_group[lane].imm);
    assert (output_group[lane].execute.vset && !output_group[lane].execute.vector
            && result == {dynamic_avl, vill, 8'(vtype), VectorVlBits'(vl)})
    else $fatal(1, "lane %0d produced wrong vset configuration %h", lane, result);
  endtask

  initial begin
    #4000;
    $fatal(1, "vset recovery timeout");
  end

  initial begin
    idu_rnu.valid = '{default:0};
    idu_rnu.slot = '{default:'0};
    rnu_rou.ready = '{default:1};
    rou_cmu.slot = '{default:'0};
    checkpoint_release.valid = '{default:0};
    checkpoint_release.checkpoint = '{default:'0};
    recovery.pending = 0;
    recovery.fast_rewind = 0;
    recovery.preserve_fetch = 0;
    recovery.redirect_valid = 0;
    recovery.checkpoint_valid = 0;
    recovery.checkpoint = '0;
    recovery.taken = 0;
    cmu_bcast.flush_pipe = 0;
    committed_vector_config = '{vill:0, vtype:8'hc0, vl:3};
    repeat (3) @(negedge clock);
    reset = 0;
    group(immediate(11, 0), Branch);
    check_fast(0, 0, 11, 0, 0);
    group(immediate(2, 8), immediate(9, 1));
    recovery.pending = 1;
    recovery.redirect_valid = 1;
    recovery.checkpoint_valid = 1;
    recovery.checkpoint = saved;
    @(negedge clock);
    recovery.redirect_valid = 0;
    recovery.fast_rewind = 1;
    @(negedge clock);
    recovery.pending = 0;
    recovery.fast_rewind = 0;
    group(Keep, immediate(4, 0));
    check_fast(0, 0, 11, 0, 0);
    check_fast(1, 0, 4, 0, 0);
    group(Branch, immediate(13, 0));  // younger lane must be excluded
    recovery.redirect_valid = 1;
    recovery.checkpoint = saved;
    @(negedge clock);
    recovery.redirect_valid = 0;
    group(Keep, Keep);
    check_fast(1, 0, 4, 0, 0);
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.flush_pipe = 0;
    group(Keep | 32'h0c000000, Keep);
    check_fast(0, 'hc0, 3, 0, 0);
    check_fast(1, 0, 3, 0, 0);
    group(32'h0000f057, Keep);  // register AVL followed by a dependent keep
    check_fast(0, 0, VectorLength / 8, 0, 1);
    assert (output_group[1].execute.vector)
    else $fatal(1, "unresolved keep used stale VL");
    group(immediate(5, 0), 32'h01000007);  // fault-only-first changes VL
    group(Keep, immediate(5, 'h100));
    assert (output_group[0].execute.vector)
    else $fatal(1, "FOF left VL known");
    check_fast(1, 0, 0, 1, 0);
    group(Keep, 32'h800070d7);  // vsetvl x1,x0,x0
    check_fast(0, 0, 0, 1, 0);
    check_fast(1, 0, VectorLength / 8, 0, 0);
    $display("PASS: RV%0d vector rename prefix, checkpoint rewind and committed flush", XLENPkg);
    $finish;
  end
endmodule

// ---- tb_dispatch_compact ----
module tb_dispatch_compact;

  import rapt_pkg::*;
  localparam int NumCandidates = 7;
  localparam int CandidateBits = index_bits(NumCandidates);
  localparam int NumSlots = DispatchWidth;
  localparam int NumDomains = ExecutionDomains;

  logic clock = 0;
  logic reset = 1;
  always #5 clock = ~clock;

  execution_domain_t candidate_domain[NumCandidates];
  logic candidate_valid[NumCandidates];
  logic candidate_ready[NumCandidates];
  logic selected_valid[NumSlots];
  logic [index_bits(NumCandidates)-1:0] selected_candidate[NumSlots];
  dispatch_capacity_t capacity[NumDomains];
  dispatch_grant_t grant[NumDomains];

  rapt_dpu #(.NumCandidates(NumCandidates)) dut (.*);

  task automatic check_case;
    int expected_candidate[NumSlots];
    int expected_domain_rank[NumSlots];
    int used[NumDomains];
    int selected;
    begin
      expected_candidate = '{default:-1};
      expected_domain_rank = '{default:0};
      used = '{default:0};
      selected = 0;
      for (int c = 0; c < NumCandidates; c++) begin
        automatic int domain = int'(candidate_domain[c]);
        automatic bit accept = candidate_valid[c] && domain < NumDomains
            && selected < NumSlots && capacity[domain].ready[used[domain]];
        assert (candidate_ready[c] == accept)
        else
          $fatal(
              1,
              "candidate ready mismatch c=%0d got=%0b expected=%0b",
              c,
              candidate_ready[c],
              accept
          );
        if (accept) begin
          expected_candidate[selected] = c;
          expected_domain_rank[selected] = used[domain];
          used[domain]++;
          selected++;
        end
      end
      for (int s = 0; s < NumSlots; s++) begin
        assert (selected_valid[s] == (s < selected))
        else $fatal(1, "compacted validity mismatch slot=%0d", s);
        if (s < selected) begin
          automatic int c = expected_candidate[s];
          automatic int domain = int'(candidate_domain[c]);
          assert (selected_candidate[s] == CandidateBits'(c))
          else $fatal(1, "age/order mismatch slot=%0d candidate=%0d", s, c);
          for (int d = 0; d < NumDomains; d++) begin
            assert (grant[d].accept[s] == (d == domain))
            else $fatal(1, "grant target mismatch slot=%0d domain=%0d", s, d);
          end
          assert (grant[domain].index[s] == capacity[domain].free_index[expected_domain_rank[s]])
          else $fatal(1, "free-index rank mismatch slot=%0d", s);
        end else begin
          for (int d = 0; d < NumDomains; d++)
          assert (!grant[d].accept[s])
          else $fatal(1, "grant asserted for empty compacted slot=%0d domain=%0d", s, d);
        end
      end
    end
  endtask

  initial begin
    candidate_domain = '{default:execution_domain_t'(0)};
    candidate_valid = '{default:1'b0};
    capacity = '{default:'0};
    #11;
    reset = 0;

    // The two oldest owners target a full branch queue. The wider candidate
    // window must expose and accept the younger integer owner in the same
    // cycle instead of reproducing a two-entry head-of-line window.
    candidate_valid[0] = 1'b1;
    candidate_valid[1] = 1'b1;
    candidate_valid[2] = 1'b1;
    candidate_domain[0] = execution_domain_t'(DOMAIN_BRANCH);
    candidate_domain[1] = execution_domain_t'(DOMAIN_BRANCH);
    candidate_domain[2] = execution_domain_t'(DOMAIN_INTEGER);
    capacity[DOMAIN_INTEGER].ready[0] = 1'b1;
    capacity[DOMAIN_INTEGER].free_index[0] = queue_index_t'(3);
    #1;
    check_case();
    assert (!candidate_ready[0] && !candidate_ready[1] && candidate_ready[2]
            && selected_valid[0] && selected_candidate[0] == 2)
    else $fatal(1, "directed blocked-domain bypass failed");

    for (int iteration = 0; iteration < 20000; iteration++) begin
      for (int d = 0; d < NumDomains; d++) begin
        automatic int free_count = $urandom_range(0, NumSlots);
        for (int r = 0; r < NumSlots; r++) begin
          capacity[d].ready[r] = r < free_count;
          capacity[d].free_index[r] = queue_index_t'(d * NumSlots + r);
        end
      end
      for (int c = 0; c < NumCandidates; c++) begin
        candidate_domain[c] = execution_domain_t'($urandom_range(0, NumDomains-1));
        candidate_valid[c] = $urandom_range(0, 1);
      end
      #1;
      check_case();
    end
    $display(
        "PASS: capacity-aware dispatch compaction, blocked-domain bypass, age, rank and grants");
    $finish;
  end
endmodule

// ---- tb_dispatch_iq_index ----
// Exercise the upper half of the fixed BRQ even when ALQ/IOQ have four
// entries. Both halves of the adapter must preserve the complete index.
module tb_dispatch_iq_index;
  import rapt_pkg::*;
  dpu_iq_if #(.RS_SIZE(BranchQueueEntries)) queue ();
  dispatch_capacity_t capacity;
  dispatch_grant_t grant;
  rapt_dispatch_iq_adapter dut (
      .queue(queue),
      .capacity(capacity),
      .grant(grant)
  );

  initial begin
    grant = '0;
    for (int s = 0; s < DispatchWidth; s++) begin
      queue.free_found[s] = 0;
      queue.free_idx[s] = '0;
    end
    for (int index = 0; index < BranchQueueEntries; index++) begin
      queue.free_found[0] = 1;
      queue.free_idx[0] = $bits(queue.free_idx[0])'(index);
      #1;
      if (!capacity.ready[0] || int'(capacity.free_index[0]) != index)
        $fatal(1, "capacity truncated BRQ index %0d to %0d", index, capacity.free_index[0]);
      grant.accept[0] = 1;
      grant.index[0] = capacity.free_index[0];
      #1;
      if (!queue.accept[0] || int'(queue.rs_idx[0]) != index)
        $fatal(1, "grant truncated BRQ index %0d to %0d", index, queue.rs_idx[0]);
    end
    $display("PASS: BRQ dispatch index round trip entries=%0d bits=%0d XLEN=%0d",
             BranchQueueEntries, QueueIndexBits, `RAPT_XLEN);
    $finish;
  end
endmodule

// ---- tb_rob_dispatch_select ----
module tb_rob_dispatch_select;
  localparam int Entries = 7;
  localparam int Width = 3;
  localparam int ScanEntries = 5;
  localparam int IndexBits = $clog2(Entries);

  logic [Entries-1:0] pending;
  logic [IndexBits-1:0] head;
  logic endpoint_ready[ScanEntries];
  logic incoming_valid[Width];
  logic [IndexBits-1:0] incoming_index[Width];
  logic candidate_valid[ScanEntries], accepted[ScanEntries];
  logic candidate_incoming[ScanEntries];
  logic [$clog2(Width)-1:0] candidate_source_slot[ScanEntries];
  logic [IndexBits-1:0] candidate_index[ScanEntries];
  int unsigned candidate_count, accepted_count, bypass_count;
  logic oldest_blocked;

  rapt_rob_dispatch_select #(
      .Entries(Entries),
      .Width(Width),
      .ScanEntries(ScanEntries),
      .IndexBits(IndexBits)
  ) dut (
      .*
  );

  task automatic check_case;
    int expected_index[ScanEntries], expected_source[ScanEntries];
    bit expected_incoming[ScanEntries];
    int expected_count, expected_accepted, expected_bypass;
    bit blocked;
    begin
      expected_index = '{default:0};
      expected_source = '{default:0};
      expected_incoming = '{default:0};
      expected_count = 0;
      for (int offset = 0; offset < Entries; offset++) begin
        automatic int index = (int'(head) + offset) % Entries;
        if (pending[index] && expected_count < ScanEntries) begin
          expected_index[expected_count] = index;
          expected_count++;
        end
      end
      for (int incoming = 0; incoming < Width; incoming++) begin
        if (incoming_valid[incoming] && expected_count < ScanEntries) begin
          expected_index[expected_count] = incoming_index[incoming];
          expected_source[expected_count] = incoming;
          expected_incoming[expected_count] = 1'b1;
          expected_count++;
        end
      end
      expected_accepted = 0;
      expected_bypass = 0;
      blocked = 0;
      for (int s = 0; s < ScanEntries; s++) begin
        assert (candidate_valid[s] == (s < expected_count))
        else $fatal(1, "candidate validity mismatch slot=%0d", s);
        if (s < expected_count)
          assert (candidate_index[s] == IndexBits'(expected_index[s]))
          else
            $fatal(
                1,
                "candidate age mismatch slot=%0d got=%0d expected=%0d",
                s,
                candidate_index[s],
                expected_index[s]
            );
        assert (candidate_incoming[s] == expected_incoming[s])
        else $fatal(1, "candidate source kind mismatch slot=%0d", s);
        if (expected_incoming[s])
          assert (candidate_source_slot[s] == $clog2(Width)'(expected_source[s]))
          else $fatal(1, "candidate incoming slot mismatch slot=%0d", s);
        assert (accepted[s] == (s < expected_count && endpoint_ready[s]))
        else $fatal(1, "independent acceptance mismatch slot=%0d", s);
        if (s < expected_count && endpoint_ready[s]) begin
          expected_accepted++;
          if (blocked) expected_bypass++;
        end
        blocked |= s < expected_count && !endpoint_ready[s];
      end
      assert (candidate_count == expected_count
              && accepted_count == expected_accepted
              && bypass_count == expected_bypass)
      else
        $fatal(
            1,
            "count mismatch candidate=%0d/%0d accepted=%0d/%0d bypass=%0d/%0d",
            candidate_count,
            expected_count,
            accepted_count,
            expected_accepted,
            bypass_count,
            expected_bypass
        );
      assert (oldest_blocked == (expected_count != 0 && !endpoint_ready[0]))
      else $fatal(1, "oldest-blocked mismatch");
    end
  endtask

  initial begin
    pending = '0;
    incoming_valid = '{default:1'b0};
    incoming_index = '{default:'0};
    head = 3'd5;
    pending[6] = 1'b1;
    pending[0] = 1'b1;
    pending[2] = 1'b1;
    endpoint_ready = '{1'b0, 1'b1, 1'b1, 1'b0, 1'b1};
    #1;
    check_case();
    assert (candidate_index[0] == 6 && candidate_index[1] == 0
            && candidate_index[2] == 2 && bypass_count == 2 && oldest_blocked)
    else $fatal(1, "directed wrap/bypass case failed");

    pending = '0;
    incoming_valid = '{1'b1, 1'b1, 1'b1};
    incoming_index = '{3'd4, 3'd5, 3'd6};
    endpoint_ready = '{default:1'b1};
    #1;
    check_case();
    assert (candidate_incoming[0] && candidate_source_slot[0] == 0
            && candidate_index[0] == 4 && accepted_count == Width)
    else $fatal(1, "directed allocation fall-through case failed");

    for (int iteration = 0; iteration < 10000; iteration++) begin
      pending = Entries'($urandom);
      head = IndexBits'($urandom_range(0, Entries-1));
      for (int s = 0; s < Width; s++) begin
        incoming_index[s] = IndexBits'(s);
        incoming_valid[s] = $urandom_range(0, 1) && !pending[s];
      end
      for (int s = 0; s < ScanEntries; s++) begin
        endpoint_ready[s] = $urandom_range(0, 1);
      end
      #1;
      check_case();
    end
    $display(
        "PASS: ROB dispatch selection age, wrap, allocation fall-through, independent acceptance, and bypass");
    $finish;
  end
endmodule
