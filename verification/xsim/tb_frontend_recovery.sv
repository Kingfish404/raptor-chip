`include "rapt.svh"
`include "rapt_if.svh"

// Integration contract for completion-time branch recovery.  The redirect
// refills the front end immediately. Rename backpressure holds decoded work
// until precise cleanup decides whether to retain the target stream.
module tb_frontend_recovery;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] RecoveryTarget = 32'h8000_3000;

  logic clock = 0, reset = 1;
  always #5 clock = ~clock;

  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rapt_recovery_if #(.XLEN(XLEN)) recovery ();
  ifu_bpu_if #(.XLEN(XLEN)) ifu_bpu ();
  idu_bpu_if #(.XLEN(XLEN)) idu_bpu ();
  ifu_l1i_if #(.XLEN(XLEN)) ifu_l1i ();
  ifu_idu_if #(.XLEN(XLEN)) ifu_fqu ();
  ifu_idu_if #(.XLEN(XLEN)) fqu_idu ();
  idu_rnu_if #(.XLEN(XLEN)) idu_rnu ();

  rapt_ifu #(
      .XLEN(XLEN)
  ) ifu (
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_bpu,
      .ifu_l1i,
      .ifu_idu(ifu_fqu),
      .ifu_hazard(),
      .response_pending_o()
  );

  rapt_fqu #(
      .XLEN(XLEN)
  ) fqu (
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_in(ifu_fqu),
      .idu_out(fqu_idu)
  );

  rapt_idu #(
      .XLEN(XLEN)
  ) idu (
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .csr_bcast,
      .ifu_idu(fqu_idu),
      .idu_rnu,
      .idu_bpu
  );

  `include "tb_core_bcast_defaults.svh"

  task automatic tick;
    @(posedge clock);
    #1;
  endtask

  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(2'b11, '0, 1'b1);

    recovery.pending = 1'b0;
    recovery.preserve_fetch = 1'b0;
    recovery.redirect_valid = 1'b0;
    recovery.owner = '0;
    recovery.generation = '0;
    recovery.target = '0;
    recovery.checkpoint_valid = 1'b0;
    recovery.checkpoint = '0;

    ifu_bpu.npc = '0;
    ifu_bpu.taken = 1'b0;
    ifu_bpu.aux_taken = 1'b0;
    ifu_bpu.ras_valid = 1'b0;
    ifu_bpu.ras_addr = '0;
    idu_bpu.ras_valid = 1'b0;
    idu_bpu.ras_addr = '0;
    idu_bpu.ras_restore_hit = 1'b0;

    // Four C.NOPs per response make occupancy visible at every front-end
    // boundary.  Backpressure at RNU lets IDU retain the oldest group.
    ifu_l1i.valid = 1'b1;
    ifu_l1i.inst_n0 = 32'h0001_0001;
    ifu_l1i.inst_n1 = 32'h0001_0001;
    ifu_l1i.inst_n2 = 32'h0001_0001;
    ifu_l1i.inst_n1_valid = 1'b1;
    ifu_l1i.inst_n2_valid = 1'b1;
`ifdef RAPT_FETCH_WIDE
    ifu_l1i.inst_n3 = '0;
    ifu_l1i.inst_n4 = '0;
    ifu_l1i.inst_n3_valid = 1'b0;
    ifu_l1i.inst_n4_valid = 1'b0;
`endif
    ifu_l1i.trap = 1'b0;
    ifu_l1i.cause = '0;
    ifu_l1i.tval = '0;
    idu_rnu.ready = '{default: 1'b0};

    repeat (3) tick();
    reset = 1'b0;
    for (
        int wait_cycles = 0;
        wait_cycles < 16 && !(ifu.held_count != 0 && fqu.pmu_count != 0 && idu.count != 0);
        wait_cycles++
    )
    tick();
    assert (ifu.held_count != 0 && fqu.pmu_count != 0 && idu.count != 0)
    else $fatal(1, "front-end did not establish work before recovery");

    recovery.pending = 1'b1;
    recovery.redirect_valid = 1'b1;
    recovery.target = RecoveryTarget;
    #1;
    assert (ifu.redirect_event && ifu_l1i.prefetch_valid && ifu_l1i.prefetch_pc == RecoveryTarget)
    else $fatal(1, "recovery redirect did not launch target read-ahead");
    tick();
    recovery.redirect_valid = 1'b0;
    #1;
    assert (ifu.pc_ifu == RecoveryTarget && ifu.held_count == 0
            && fqu.pmu_count == 0 && idu.count == 0)
    else $fatal(1, "recovery did not atomically cancel front-end stream state");

    // The target can reach decode while rename is stalled. No lane may transfer
    // or update branch history until the downstream interface accepts it.
    repeat (6) begin
      assert (!idu_bpu.history_valid && idu.consumed == 0)
      else $fatal(1, "decode crossed the backend recovery fence");
      tick();
    end
    assert (fqu.pmu_count != 0)
    else $fatal(1, "recovery target did not fill FQU before retirement");
    assert (idu_rnu.valid[0] && idu_rnu.slot[0].uop.pc == RecoveryTarget && !idu_rnu.ready[0])
    else $fatal(1, "decode did not hold the recovery target under backpressure");

    // An older branch resolving later discards this target, even after the
    // first recovery has filled every available fetch slot.
    recovery.redirect_valid = 1'b1;
    recovery.target = RecoveryTarget - XLEN'(16);
    tick();
    recovery.redirect_valid = 1'b0;
    assert (fqu.pmu_count == 0 && ifu.held_count == 0)
    else $fatal(1, "nested recovery retained the younger target");
    repeat (6) tick();
    assert (idu_rnu.valid[0] && idu_rnu.slot[0].uop.pc == recovery.target)
    else $fatal(1, "older recovery did not replace the target stream");

    // Clean retirement must retain already-fetched slots and the advanced PC.
    recovery.preserve_fetch = 1'b1;
    cmu_bcast.flush_pipe = 1'b1;
    cmu_bcast.cpc = recovery.target;
    #1;
    assert (!ifu.redirect_event && fqu_idu.valid[0] && idu_rnu.valid[0] && idu.consumed == 0)
    else $fatal(1, "clean recovery retirement discarded fetch-ahead");
    tick();
    cmu_bcast.flush_pipe = 1'b0;
    recovery.preserve_fetch = 1'b0;
    recovery.pending = 1'b0;
    cmu_bcast.flush_redirect = 1'b1;
    cmu_bcast.fetch_context_stable = 1'b1;
    cmu_bcast.redirect_pc = recovery.target;
    #1;
    // A full FQU exposes its existing stream without borrowing same-edge
    // decode capacity back into IFU's response-acceptance path.
    assert (fqu.pmu_full && !fqu_idu.ready[0] && !ifu_fqu.ready[0])
    else $fatal(1, "full recovery queue leaked decode-ready feedback");
    tick();
    cmu_bcast.flush_redirect = 1'b0;
    cmu_bcast.fetch_context_stable = 1'b0;
    begin : wait_for_target
      automatic bit target_seen = 1'b0;
      for (int cycle = 0; cycle < 8; cycle++) begin
        tick();
        if (idu_rnu.valid[0]) begin
          assert (idu_rnu.slot[0].uop.pc == recovery.target)
          else $fatal(1, "post-recovery decode resumed at the wrong PC");
          target_seen = 1'b1;
          break;
        end
      end
      assert (target_seen)
      else $fatal(1, "target stream did not resume after recovery release");
    end

    // Same-context commit redirect keeps the flush-cycle prefetch. The next
    // cycle must accept the already-valid target response instead of cancelling it.
    begin : same_context_redirect
      localparam logic [XLEN-1:0] SameContextTarget = 32'h8000_4000;
      cmu_bcast.cpc = SameContextTarget;
      cmu_bcast.flush_pipe = 1'b1;
      cmu_bcast.fetch_context_stable = 1'b0;
      #1;
      assert (ifu_l1i.prefetch_valid && ifu_l1i.prefetch_pc == SameContextTarget)
      else $fatal(1, "same-context flush did not prefetch its target");
      tick();
      cmu_bcast.flush_pipe = 1'b0;
      cmu_bcast.flush_redirect = 1'b1;
      cmu_bcast.fetch_context_stable = 1'b1;
      cmu_bcast.redirect_pc = SameContextTarget;
      #1;
      assert (ifu.pc_ifu == SameContextTarget && !ifu.redirect_event && !ifu_l1i.cancel
              && ifu_l1i.consumed)
      else $fatal(1, "same-context redirect cancelled the prefetched target");
      tick();
      cmu_bcast.flush_redirect = 1'b0;
      cmu_bcast.fetch_context_stable = 1'b0;
      // A response boundary accepts the warmed target now and packs it on the
      // following edge. Observe the cache handshake above in either mode.
      if (`RAPT_FETCH_RESPONSE_STAGE) tick();
      assert (ifu.held_count != 0 && ifu.held[0].pc == SameContextTarget)
      else $fatal(1, "same-context redirect did not accept the target instruction");
      cmu_bcast.flush_redirect = 1'b0;
      cmu_bcast.fetch_context_stable = 1'b0;
    end

    // Privilege and translation redirects still discard the flush-cycle response.
    begin : context_change_redirect
      localparam logic [XLEN-1:0] PrivTarget = 32'h8000_5000;
      cmu_bcast.cpc = PrivTarget;
      cmu_bcast.flush_pipe = 1'b1;
      #1;
      tick();
      cmu_bcast.flush_pipe = 1'b0;
      cmu_bcast.flush_redirect = 1'b1;
      cmu_bcast.fetch_context_stable = 1'b0;
      cmu_bcast.redirect_pc = PrivTarget;
      #1;
      assert (ifu.redirect_event && !ifu.recv_ready)
      else $fatal(1, "context-changing redirect accepted a fetch response");
      tick();
      assert (ifu.held_count == 0)
      else $fatal(1, "context-changing redirect repopulated the IFU");
    end
    $display("PASS: early fetch, nested recovery, clean retirement, precise flush, decode fence");
    $finish;
  end

  initial begin
    #1500;
    $fatal(1, "front-end recovery timeout");
  end
endmodule
