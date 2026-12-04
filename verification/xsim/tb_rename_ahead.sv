`include "rapt.svh"
`include "rapt_if.svh"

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
