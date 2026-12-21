`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_bpu_pc_isolation ----
// Directed verification of P1-0 BPU User-Kernel isolation via pc[PcW-1].
// Exercises BTB, ITT, Loop Predictor, TAGE (T1/T2/T3 + Bimodal + AuxPositions),
// GShare/PHT, and IDU RAS cross-domain gating across both RV32 and RV64 builds.
module tb_bpu_pc_isolation;
  logic [1:0] done;

  bpu_tage_isolation_case #(.XLEN(`RAPT_XLEN)) u_tage_case (.done(done[0]));

  bpu_pipeline_isolation_case #(.XLEN(`RAPT_XLEN)) u_pipe_case (.done(done[1]));

  initial begin
    wait (&done);
    $display("PASS: BPU pc[PcW-1] User-Kernel isolation (BTB/ITT/Loop/TAGE/GShare/PHT/RAS) RV%0d",
             `RAPT_XLEN);
    $finish;
  end

  initial begin
    #2000000;
    $fatal(1, "tb_bpu_pc_isolation timeout");
  end
endmodule

module bpu_tage_isolation_case #(
    parameter int XLEN = `RAPT_XLEN
) (
    output logic done = 1'b0
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  logic clock = 1'b0;
  logic reset = 1'b1;
  logic init = 1'b0;
  logic ren = 1'b1;
  always #5 clock = ~clock;

  logic [PcW-1:0] raddr = '0;
  logic [PcW-1:0] update_pc = '0;
  logic [PcW-1:0] aux_pc = '0;
  logic [63:0] r_ghr = '0;
  logic [63:0] update_ghr = '0;
  logic [63:0] aux_ghr = '0;
  logic [7:0] r_phr = '0;
  logic [7:0] update_phr = '0;
  logic [7:0] aux_phr = '0;
  logic update_en = 1'b0;
  logic update_taken = 1'b0;
  logic update_mispred = 1'b0;
  logic rd_taken, aux_taken, request_aux_taken;
  logic gshare_taken, pht_taken, default_tage_taken;
  rapt_pkg::tage_meta_t rd_meta, aux_meta;
  logic [3:0] aux_position = '0;
  logic [3:0] request_aux_position = 4'd1;

  rapt_bpu_tage #(
      .XLEN(XLEN),
      .AuxPositions(2),
      .PcIsolation(1'b1)
  ) dut (
      .hold_aux(1'b0),
      .pair_pc('0),
      .first_pc_bit(1'b0),
      .pair_meta(),
      .pair_taken(),
      .update_meta(rd_meta),
      .*
  );

  rapt_bpu_gshare #(
      .XLEN(XLEN),
      .PcIsolation(1'b1)
  ) u_gshare (
      .clock(clock),
      .reset(reset),
      .init(init),
      .ren(ren),
      .raddr(raddr),
      .r_ghr(r_ghr),
      .r_phr(r_phr),
      .rd_taken(gshare_taken),
      .update_en(update_en),
      .update_pc(update_pc),
      .update_ghr(update_ghr),
      .update_phr(update_phr),
      .update_taken(update_taken),
      .update_mispred(update_mispred)
  );

  rapt_bpu_pht #(
      .XLEN(XLEN),
      .PcIsolation(1'b1)
  ) u_pht (
      .clock(clock),
      .reset(reset),
      .init(init),
      .ren(ren),
      .raddr(raddr),
      .r_ghr(r_ghr),
      .r_phr(r_phr),
      .rd_taken(pht_taken),
      .update_en(update_en),
      .update_pc(update_pc),
      .update_ghr(update_ghr),
      .update_phr(update_phr),
      .update_taken(update_taken),
      .update_mispred(update_mispred)
  );

  // Default parameter check: RV64 enables PcIsolation by default; RV32 disables it.
  logic unused_def_aux1, unused_def_aux2;
  rapt_bpu_tage #(
      .XLEN(XLEN),
      .AuxPositions(2)
  ) u_default_tage (
      .clock(clock),
      .reset(reset),
      .init(init),
      .ren(ren),
      .raddr(raddr),
      .r_ghr(r_ghr),
      .r_phr(r_phr),
      .rd_taken(default_tage_taken),
      .rd_meta(),
      .aux_meta(),
      .update_meta('0),
      .update_en(1'b0),
      .update_pc('0),
      .update_ghr('0),
      .update_phr('0),
      .update_taken(1'b0),
      .update_mispred(1'b0),
      .hold_aux(1'b0),
      .pair_pc('0),
      .first_pc_bit(1'b0),
      .pair_meta(),
      .pair_taken(),
      .aux_pc('0),
      .aux_position('0),
      .request_aux_position('0),
      .aux_ghr('0),
      .aux_phr('0),
      .aux_taken(unused_def_aux1),
      .request_aux_taken(unused_def_aux2)
  );

  `include "tb_common.svh"

  localparam logic [PcW-2:0] SharedLowPc = (PcW - 1)'('h0012_3480);
  localparam logic [PcW-1:0] UserPc = {1'b0, SharedLowPc};
  localparam logic [PcW-1:0] KernelPc = {1'b1, SharedLowPc};

  logic [63:0] rng = 64'hcafe_f00d_1234_5678;
  function automatic logic [63:0] next_rng();
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
  endfunction

  initial begin
    check(u_default_tage.PcIsolation == (XLEN == 64), "default TAGE PcIsolation macro policy");
    tick(4);
    reset = 1'b0;
    tick(1);

    // 1. Bimodal base + GShare + PHT + AuxPositions lookahead isolation.
    update_en = 1'b1;
    update_mispred = 1'b0;
    update_taken = 1'b1;
    update_ghr = 64'h0;
    update_phr = 8'h0;
    for (int pos = 0; pos < 3; pos++) begin
      update_en = 1'b0;
      raddr = UserPc + PcW'(2 * pos);
      tick(1);
      update_pc = raddr;
      update_en = 1'b1;
      tick(4);
    end
    update_en = 1'b0;

    // User lookup hits strongly-taken bimodal, aux, GShare, and PHT.
    raddr = UserPc;
    aux_pc = UserPc;
    r_ghr = 64'h0;
    r_phr = 8'h0;
    aux_position = 4'd0;
    request_aux_position = 4'd1;
    tick(1);
    #1;
    check(rd_taken && aux_taken && request_aux_taken, "User bimodal + aux taken");
    check(gshare_taken && pht_taken, "User GShare and PHT taken");

    // Advance primary raddr to KernelPc while holding User aux_pc:
    // User saved_taken stays 1, but primary rd_taken for KernelPc must be 0.
    raddr = KernelPc;
    tick(1);
    #1;
    check(!rd_taken && !gshare_taken && !pht_taken, "Kernel primary isolated from User bimodal");
    check(aux_taken && request_aux_taken, "Held User aux packet preserved across runahead");

    // Switch aux_pc to KernelPc: Kernel aux_taken and request_aux_taken must be 0.
    aux_pc = KernelPc;
    #1;
    check(!aux_taken && !request_aux_taken, "Kernel aux lookahead isolated from User bimodal");

    // 2. Allocate User entries in ALL 3 tagged tables (T1, T2, T3) and prove
    // no GHR/PHR bit flip can forge a Kernel T1/T2/T3 or GShare hit.
    update_pc = UserPc;
    update_ghr = 64'h55aa_55aa_55aa_55aa;
    update_phr = 8'ha5;
    raddr = update_pc;
    r_ghr = update_ghr;
    r_phr = update_phr;
    tick(1);
    update_taken = 1'b1;
    for (int alloc_step = 0; alloc_step < 12; alloc_step++) begin
      update_en = 1'b1;
      update_mispred = 1'b1;
      tick(1);
      update_mispred = 1'b0;
      tick(3);
    end
    update_en = 1'b0;

    raddr = UserPc;
    aux_pc = UserPc;
    r_ghr = 64'h55aa_55aa_55aa_55aa;
    r_phr = 8'ha5;
    tick(1);
    #1;
    check(dut.hit1 && dut.hit2 && dut.hit3 && rd_taken, "User T1/T2/T3 all allocated and hit");

    // Sweep 1024 adversarial GHR/PHR vectors on KernelPc (identical low bits!).
    raddr = KernelPc;
    aux_pc = KernelPc;
    for (int v = 0; v < 1024; v++) begin
      if (v < 64) begin
        r_ghr = 64'h55aa_55aa_55aa_55aa ^ (64'd1 << v);
        r_phr = 8'ha5;
      end else if (v < 72) begin
        r_ghr = 64'h55aa_55aa_55aa_55aa;
        r_phr = 8'ha5 ^ (8'd1 << (v - 64));
      end else begin
        r_ghr = next_rng();
        r_phr = r_ghr[7:0];
      end
      aux_ghr = r_ghr;
      aux_phr = r_phr;
      tick(1);
      #1;
      check(!dut.hit1 && !dut.hit2 && !dut.hit3, "Kernel T1/T2/T3 immune to GHR/PHR XOR attacks");
      check(
          !dut.g_auxiliary_read.g_port[0].aux_hit1
            && !dut.g_auxiliary_read.g_port[0].aux_hit2
            && !dut.g_auxiliary_read.g_port[0].aux_hit3,
          "Kernel aux T1/T2/T3 immune to GHR/PHR XOR attacks");
      check(!rd_taken && !aux_taken && !gshare_taken, "Kernel direction stays unpoisoned");
    end

    done = 1'b1;
  end
endmodule

module bpu_pipeline_isolation_case #(
    parameter int XLEN = `RAPT_XLEN
) (
    output logic done = 1'b0
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  localparam logic [31:0] InstJalRa = 32'h010000ef;  // jal x1, +16
  localparam logic [31:0] InstRet = 32'h00008067;  // jalr x0, 0(x1)
  localparam logic [31:0] InstNop = 32'h00000013;  // addi x0, x0, 0

  logic clock = 1'b0;
  logic reset = 1'b1;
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

  rapt_idu #(
      .XLEN(XLEN),
      .PcIsolation(1'b1)
  ) idu (
      .*
  );
  rapt_cmu #(.XLEN(XLEN)) cmu (.*);
  rapt_bpu #(
      .XLEN(XLEN),
      .PcIsolation(1'b1),
      .SharedDecodeTarget(1'b0)
  ) bpu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .decode_target_q('0),
      .preserve_fetch(1'b0),
      .execute_recover(1'b0),
      .execute_ghr('0),
      .execute_phr('0),
      .execute_ras_ckpt('0),
      .snapshot_ghr(),
      .snapshot_phr(),
      .snapshot_ras_ckpt(),
      .*
  );

  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  localparam logic [PcW-2:0] SharedSiteLow = (PcW - 1)'('h0004_2000);
  localparam logic [PcW-1:0] UserSite = {1'b0, SharedSiteLow};
  localparam logic [PcW-1:0] KernelSite = {1'b1, SharedSiteLow};
  localparam logic [PcW-1:0] UserTarget = {1'b0, (PcW - 1)'('h0009_abc0)};
  localparam logic [PcW-1:0] KernelTarget = {1'b1, (PcW - 1)'('h0024_6800)};

  task automatic decode_one(input logic [31:0] inst, input logic [PcW-1:0] pc,
                            input logic [PcW-1:0] pred_npc);
    while (!ifu_idu.ready[0]) tick(1);
    ifu_idu.slot = '{default: '0};
    ifu_idu.valid = '{default: 1'b0};
    ifu_idu.slot[0].inst = inst;
    ifu_idu.slot[0].pc = pc;
    ifu_idu.slot[0].pnpc = pred_npc;
    ifu_idu.valid[0] = 1'b1;
    tick(1);
    ifu_idu.valid[0] = 1'b0;
    #1;
  endtask

  task automatic commit_indr(input logic [PcW-1:0] pc, input logic [PcW-1:0] target);
    rou_cmu.slot = '{default: '0};
    rou_cmu.slot[0].valid = 1'b1;
    rou_cmu.slot[0].jren = 1'b1;
    rou_cmu.slot[0].pc = pc;
    rou_cmu.slot[0].npc = target;
    rou_cmu.slot[0].inst = 32'h00030067;  // jalr x0, 0(x6)
    rou_cmu.slot[0].ras = '0;
    rou_cmu.branch_target_pc = target;
    rou_cmu.next_pc = target;
    rou_cmu.flush_pipe = 1'b1;
    tick(1);
    rou_cmu.slot = '{default: '0};
    rou_cmu.flush_pipe = 1'b0;
  endtask

  initial begin
    recovery.pending = 1'b0;
    recovery.redirect_valid = 1'b0;
    recovery.preserve_fetch = 1'b0;
    recovery.target = '0;
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 0);
    rou_cmu.slot = '{default: '0};
    rou_cmu.data_context_change = 1'b0;
    rou_cmu.branch_target_pc = '0;
    rou_cmu.next_pc = '0;
    rou_cmu.redirect_pc = '0;
    rou_cmu.btaken = 1'b0;
    rou_cmu.ben = 1'b0;
    rou_cmu.jen = 1'b0;
    rou_cmu.jren = 1'b0;
    rou_cmu.atomic_sc = 1'b0;
    rou_cmu.fence_time = 1'b0;
    rou_cmu.sfence_valid = 1'b0;
    rou_cmu.sfence_all_vpn = 1'b1;
    rou_cmu.sfence_all_asid = 1'b1;
    rou_cmu.sfence_vpn = '0;
    rou_cmu.sfence_asid = '0;
    rou_cmu.cbo_inval = 1'b0;
    rou_cmu.cbo_block = '0;
    rou_cmu.fence_i = 1'b0;
    rou_cmu.flush_pipe = 1'b0;
    rou_cmu.flush_redirect = 1'b0;
    rou_cmu.fetch_context_stable = 1'b0;
    rou_cmu.time_trap = 1'b0;
    rou_cmu.rob_head = '0;
    ifu_idu.slot = '{default: '0};
    ifu_idu.valid = '{default: 1'b0};
    idu_rnu.ready = '{default: 1'b1};
    ifu_bpu.nextpc = '0;
    ifu_bpu.pc_update = 1'b0;
    ifu_bpu.history_valid = 1'b0;
    ifu_bpu.history_taken = 1'b0;
    ifu_bpu.history_pc_bit = 1'b0;
    ifu_bpu.history_pc = '0;
    ifu_bpu.ras_push = 1'b0;
    ifu_bpu.ras_pop = 1'b0;
    ifu_bpu.ras_push_addr = '0;
`ifdef RAPT_FETCH_LOOKAHEAD
    ifu_bpu.aux_query = 1'b0;
    ifu_bpu.aux_pc = '0;
    ifu_bpu.aux_position = '0;
    ifu_bpu.request_aux_position = '0;
`endif
    tick(3);
    reset = 1'b0;
    tick(2);

    // A simultaneous lookup and training edge sees the new BTB target
    // but the previous ITT entry. Consecutive commits also exercise the
    // pending write, including replacement of the tag at the same row.
    ifu_bpu.nextpc = UserSite;
    ifu_bpu.pc_update = 1'b1;
    commit_indr(UserSite, UserTarget);
    check(!bpu.itt_rd_hit && ifu_bpu.npc == UserTarget, "cold ITT with BTB forwarding");
    commit_indr(UserSite, UserTarget + PcW'(8));
    check(bpu.itt_rd_hit && ifu_bpu.npc == UserTarget, "ITT reads before training");
    commit_indr(KernelSite, KernelTarget);
    check(bpu.itt_rd_hit && ifu_bpu.npc == UserTarget + PcW'(8), "previous ITT target");
    ifu_bpu.pc_update = 1'b0;
    tick(2);
    check(bpu.itt_rd_hit && ifu_bpu.npc == UserTarget + PcW'(8), "held ITT response");
    ifu_bpu.pc_update = 1'b1;
    tick(1);
    check(!bpu.itt_rd_hit && bpu.btb_rd_tag_match, "replacement ITT tag hides Kernel entry");
    ifu_bpu.pc_update = 1'b0;
    reset = 1'b1;
    tick(2);
    reset = 1'b0;
    tick(1);

    // 1. BTB + ITT + repeat_hit_q cross-domain non-interference (including XOR fold checks).
    commit_indr(UserSite, UserTarget);
    commit_indr(UserSite, UserTarget);

    // User lookup at UserSite hits UserTarget.
    ifu_bpu.pc_update = 1'b1;
    ifu_bpu.nextpc = UserSite;
    tick(1);
    #1;
    check(ifu_bpu.taken && ifu_bpu.npc == UserTarget, "User BTB/ITT lookup hits UserTarget");

    // Kernel lookup at KernelSite (same low bits, MSB=1) MUST NOT hit any User entry!
    ifu_bpu.nextpc = KernelSite;
    tick(1);
    #1;
    check(!ifu_bpu.taken && !bpu.btb_rd_tag_match && !bpu.itt_rd_hit && !bpu.repeat_hit_q,
          "Kernel BTB/ITT/repeat completely isolated from User training");

    // Sweep upper-PC single-bit flips in User domain to verify XOR folding never cancels MSB=1.
    for (int bit_i = bpu.BTB_LEN + 1; bit_i < PcW - 1; bit_i++) begin
      automatic logic [PcW-1:0] crafted_user_pc;
      crafted_user_pc = UserSite ^ (PcW'(1) << bit_i);
      crafted_user_pc[PcW-1] = 1'b0;
      commit_indr(crafted_user_pc, UserTarget);
      ifu_bpu.nextpc = KernelSite;
      tick(1);
      #1;
      check(!ifu_bpu.taken && !bpu.btb_rd_tag_match,
            "Kernel BTB immune to User upper-PC XOR fold collision");
    end

    // Re-install UserSite and KernelSite -> KernelTarget in the 2-way BTB set,
    // then let User invalidate UserSite via IDU non-control hit.
    commit_indr(UserSite, UserTarget);
    commit_indr(KernelSite, KernelTarget);
    decode_one(InstNop, UserSite, UserTarget);
    check(idu_bpu.invalidate_en, "User stale BTB entry triggers IDU invalidate");
    tick(2);

    ifu_bpu.nextpc = KernelSite;
    tick(1);
    #1;
    check(ifu_bpu.taken && ifu_bpu.npc == KernelTarget,
          "User BTB invalidation cannot evict Kernel BTB entry");
    ifu_bpu.pc_update = 1'b0;

    // 2. Loop Predictor cross-domain isolation.
    for (int outer = 0; outer < 4; outer++) begin
      for (int iter = 0; iter < 10; iter++) begin
        rou_cmu.slot = '{default: '0};
        rou_cmu.slot[0].valid = 1'b1;
        rou_cmu.slot[0].ben = 1'b1;
        rou_cmu.slot[0].btaken = (iter < 9);
        rou_cmu.slot[0].pc = UserSite + PcW'('h100);
        rou_cmu.slot[0].npc = (iter < 9) ? (UserSite + PcW'('h80)) : (UserSite + PcW'('h104));
        rou_cmu.branch_target_pc = rou_cmu.slot[0].npc;
        rou_cmu.next_pc = rou_cmu.slot[0].npc;
        tick(1);
      end
    end
    rou_cmu.slot = '{default: '0};
    ifu_bpu.pc_update = 1'b1;
    ifu_bpu.nextpc = UserSite + PcW'('h100);
    tick(1);
    #1;
    check(bpu.lp_rd_match_q && bpu.lp_override, "User loop predictor trained to confidence 3");
    ifu_bpu.nextpc = KernelSite + PcW'('h100);
    tick(1);
    #1;
    check(!bpu.lp_rd_match_q && !bpu.lp_override, "Kernel loop lookup isolated from User loop");
    ifu_bpu.pc_update = 1'b0;

    // 3. RAS cross-domain return-stack gating:
    //    (a) Kernel CALL pushes Kernel link -> User RET must NOT consume or pop it ->
    //        subsequent Kernel RET still predicts exact Kernel link!
    decode_one(InstJalRa, KernelSite + PcW'('h200), KernelSite + PcW'('h210));
    check(idu_bpu.push_en && idu_bpu.push_addr == KernelSite + PcW'('h204), "Kernel RAS push");
    tick(1);
    #1;
    check(idu_bpu.ras_valid && idu_bpu.ras_addr == KernelSite + PcW'('h204), "Kernel top on RAS");

    decode_one(InstRet, UserSite + PcW'('h300), UserSite + PcW'('h304));
    check(!idu.redirect && idu_rnu.slot[0].pnpc == UserSite + PcW'('h304),
          "User RET blocked from consuming Kernel RAS link");
    check(!idu_bpu.train_en && !idu_bpu.pop_en,
          "User RET blocked from training BTB or popping Kernel RAS frame");
    tick(1);
    #1;
    check(idu_bpu.ras_valid && idu_bpu.ras_addr == KernelSite + PcW'('h204),
          "Kernel RAS frame survives User RET underflow");

    decode_one(InstRet, KernelSite + PcW'('h400), KernelSite + PcW'('h404));
    check(idu.redirect && idu_rnu.slot[0].pnpc == KernelSite + PcW'('h204),
          "Intra-Kernel RET consumes preserved Kernel RAS frame");
    check(idu_bpu.pop_en && idu_bpu.train_en, "Intra-Kernel RET pops and trains normally");
    tick(2);

    //    (b) User CALL pushes User link -> Kernel RET must NOT consume or pop it!
    decode_one(InstJalRa, UserSite + PcW'('h500), UserSite + PcW'('h510));
    tick(1);
    #1;
    check(idu_bpu.ras_valid && idu_bpu.ras_addr == UserSite + PcW'('h504), "User top on RAS");

    decode_one(InstRet, KernelSite + PcW'('h600), KernelSite + PcW'('h604));
    check(!idu.redirect && idu_rnu.slot[0].pnpc == KernelSite + PcW'('h604),
          "Kernel RET blocked from consuming User RAS link");
    check(!idu_bpu.train_en && !idu_bpu.pop_en, "Kernel RET blocked from popping User RAS frame");
    tick(2);

    decode_one(InstRet, UserSite + PcW'('h700), UserSite + PcW'('h704));
    check(idu.redirect && idu_rnu.slot[0].pnpc == UserSite + PcW'('h504),
          "Intra-User RET consumes preserved User RAS frame");
    tick(2);

    done = 1'b1;
  end
endmodule

// ---- tb_btb_lookup_reset ----
module tb_btb_lookup_reset;
  localparam int PcW = `RAPT_PC_BITS_OF(`RAPT_XLEN);
  localparam logic [PcW-1:1] TargetA = (PcW - 1)'('h10000020);
  localparam logic [PcW-1:1] TargetB = (PcW - 1)'('h10000040);
  localparam logic [PcW-1:1] TargetC = (PcW - 1)'('h10000060);

  logic clock = 0, reset = 1, init = 0, ren = 0;
  logic [2:0] raddr = 0, waddr = 0;
  logic [6:0] rtag = 0, wd_tag = 0;
  logic [PcW-1:1] rd_target, wd_target = 0;
  logic [1:0] rd_type, wd_type = 0;
  logic rd_tag_match, wen_entry = 0, inv_entry = 0, wen_type = 0;
  int checks = 0;

  rapt_bpu_btb #(
      .DEPTH(8),
      .XLEN(`RAPT_XLEN)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .*
  );

  task automatic step;
    #1;
    clock = 1;
    #1;
    clock = 0;
    #1;
    checks++;
    if ($isunknown(dut.lru)) $fatal(1, "unknown LRU after step %0d", checks);
  endtask

  task automatic miss(input string label);
    if (rd_tag_match !== 1'b0) $fatal(1, "%s: unqualified hit %b", label, rd_tag_match);
  endtask

  task automatic hit(input logic [PcW-1:1] target, input logic [1:0] kind);
    if (rd_tag_match !== 1'b1 || rd_target !== target || rd_type !== kind)
      $fatal(
          1,
          "hit/target/type mismatch step=%0d hit=%b target=%h type=%b",
          checks,
          rd_tag_match,
          rd_target,
          rd_type
      );
  endtask

  task automatic no_forward;
    if (dut.g_way_storage[0].target_forward_valid_q !== 1'b0
        || dut.g_way_storage[1].target_forward_valid_q !== 1'b0)
      $fatal(1, "forwarding without a captured lookup step=%0d", checks);
  endtask

  initial begin
    // Exercise a real reset; no predictor state or payload is seeded by the TB.
    repeat (3) begin
      step();
      miss("reset");
      no_forward();
    end
    reset = 0;
    repeat (6) begin
      step();
      miss("idle before first lookup");
    end

    // Training is legal before any lookup. It must populate storage without
    // consulting an uninitialized held address or publishing a prediction.
    wd_target = TargetA;
    wd_type = 1;
    wen_entry = 1;
    wen_type = 1;
    step();
    miss("training before first lookup");
    no_forward();
    wen_entry = 0;
    wen_type = 0;
    step();
    miss("held before first lookup");
    no_forward();
    if (dut.lru !== 8'h01) $fatal(1, "first training victim/LRU mismatch");

    ren = 1;
    step();
    hit(TargetA, 1);
    ren = 0;
    step();
    hit(TargetA, 1);

    // A stalled lookup survives a write to a different set and then observes
    // a write to its own set through the forwarding path.
    waddr = 1;
    wd_tag = 1;
    wd_target = TargetB;
    wd_type = 2;
    wen_entry = 1;
    wen_type = 1;
    step();
    hit(TargetA, 1);
    waddr = 0;
    wd_tag = 0;
    wd_target = TargetC;
    wd_type = 3;
    step();
    hit(TargetC, 3);
    wen_entry = 0;
    wd_type = 2;
    step();
    hit(TargetC, 2);
    wen_type = 0;

    // Bulk init invalidates entries while preserving an already captured
    // lookup. A later held-address write still forwards without another ren.
    init = 1;
    step();
    miss("init");
    no_forward();
    init = 0;
    wd_target = TargetB;
    wd_type = 1;
    wen_entry = 1;
    wen_type = 1;
    step();
    hit(TargetB, 1);

    // Same-set read/write exposes the new payload, regardless of the RAM's
    // read-during-write behavior, and write-entry LRU has priority.
    ren = 1;
    raddr = 0;
    rtag = 2;
    wd_tag = 2;
    wd_target = TargetC;
    wd_type = 3;
    step();
    hit(TargetC, 3);
    if (dut.lru[0] !== 1'b0) $fatal(1, "same-set read/write LRU priority mismatch");

    // Reset discards lookup qualification, even when ren was held high.
    // Training after release again needs a new lookup to publish a result.
    reset = 1;
    step();
    miss("warm reset");
    no_forward();
    reset = 0;
    ren = 0;
    wd_tag = 0;
    wd_target = TargetA;
    wd_type = 2;
    step();
    miss("training after warm reset");
    no_forward();
    wen_entry = 0;
    wen_type = 0;
    rtag = 0;
    ren = 1;
    step();
    hit(TargetA, 2);

    // Invalidating a matching entry clears its valid bit and prevents further
    // false hits; invalidating a non-matching tag is a no-op.
    inv_entry = 1;
    wd_tag = 7'd3;
    step();
    hit(TargetA, 2);
    wd_tag = 0;
    step();
    inv_entry = 0;
    miss("invalidated false-hit entry");
    $display(
        "PASS: BTB XLEN=%0d reset/first lookup, early training, held forwarding, RW/init (%0d checks)",
        `RAPT_XLEN, checks);
    $finish;
  end

  initial begin
    #10000;
    $fatal(1, "BTB lookup/reset test timeout");
  end
endmodule

// ---- tb_btb_storage ----
module tb_btb_storage;
  logic [2:0] done;
  btb_storage_case #(.Sets(3)) non_power_two (done[0]);
  btb_storage_case #(.Sets(8)) small_table (done[1]);
  btb_storage_case #(.Sets(`RAPT_BTB_SIZE / 2)) default_table (done[2]);
  initial begin
    wait (&done);
    $display("PASS: BTB storage, three depths, collisions, held reads, LRU and init/reset");
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "BTB test timeout");
  end
endmodule

module btb_storage_case #(
    parameter int Sets = 64,
    parameter int Xlen = `RAPT_XLEN,
    parameter int IndexBits = $clog2(Sets)
) (
    output logic done = 0
);
  // Targets are stored in the PC representation (RAPT_PC_BITS_OF).
  localparam int PcW = `RAPT_PC_BITS_OF(Xlen);
  logic clock = 0, reset = 1, init = 0, ren = 0;
  logic [IndexBits-1:0] raddr = 0, waddr = 0;
  logic [6:0] rtag = 0, wd_tag = 0;
  logic [PcW-1:1] rd_target, wd_target = 0;
  logic [1:0] rd_type, wd_type = 0;
  logic rd_tag_match, wen_entry = 0, inv_entry = 0, wen_type = 0;
  rapt_bpu_btb #(
      .DEPTH(Sets),
      .XLEN(Xlen)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .*
  );

  // Transaction-level reference. Payload survives invalidation and type-only
  // writes require a tag match. Entry writes choose from PRE-edge contents.
  logic model_valid[Sets][2], type_known[Sets][2];
  logic [6:0] model_tag[Sets][2];
  logic [PcW-1:1] model_target[Sets][2];
  logic [1:0] model_type[Sets][2];
  int victim[Sets], read_set = 0;
  logic [6:0] read_tag = 0;
  logic sampled = 0;
  logic [31:0] rng = 32'h731b80a5;
  int checks = 0, read_hits = 0, collisions = 0, held_writes = 0, rejected_types = 0;
  function automatic logic [31:0] random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  function automatic int lookup(input int idx, input logic [6:0] tag_value);
    int found;
    found = -1;
    for (int way = 0; way < 2; way++)
    if (model_valid[idx][way] && model_tag[idx][way] == tag_value) found = way;
    return found;
  endfunction
  task automatic step;
    int old_hit, write_hit, selected, new_hit;
    clock = 0;
    #1;
    old_hit = sampled ? lookup(read_set, read_tag) : -1;
    write_hit = lookup(int'(waddr), wd_tag);
    selected = write_hit >= 0 ? write_hit : victim[waddr];
    if (reset || init) begin
      if (reset) sampled = 0;
      for (int idx = 0; idx < Sets; idx++) begin
        victim[idx] = 0;
        for (int way = 0; way < 2; way++) model_valid[idx][way] = 0;
      end
    end else begin
      if (wen_entry) begin
        model_valid[waddr][selected] = 1;
        model_tag[waddr][selected] = wd_tag;
        model_target[waddr][selected] = wd_target;
        victim[waddr] = 1 - selected;
        if (ren && raddr == waddr) collisions++;
        if (!ren && sampled && int'(waddr) == read_set) held_writes++;
      end else if (old_hit >= 0) victim[read_set] = 1 - old_hit;
      if (wen_type && (wen_entry || write_hit >= 0)) begin
        model_type[waddr][selected] = wd_type;
        type_known[waddr][selected] = 1;
      end else if (wen_type) rejected_types++;
      if (ren) begin
        read_set = int'(raddr);
        read_tag = rtag;
        sampled = 1;
      end
    end
    clock = 1;
    #1;
    if (sampled) begin
      new_hit = lookup(read_set, read_tag);
      if (rd_tag_match !== (new_hit >= 0))
        $fatal(1, "hit mismatch sets=%0d step=%0d", Sets, checks);
      if (new_hit >= 0) begin
        read_hits++;
        if (rd_target !== model_target[read_set][new_hit])
          $fatal(1, "target mismatch sets=%0d step=%0d", Sets, checks);
        if (type_known[read_set][new_hit] && rd_type !== model_type[read_set][new_hit])
          $fatal(1, "type mismatch sets=%0d step=%0d", Sets, checks);
      end
    end
    checks++;
    clock = 0;
    #1;
  endtask
  initial begin
    for (int idx = 0; idx < Sets; idx++) begin
      victim[idx] = 0;
      for (int way = 0; way < 2; way++) begin
        model_valid[idx][way] = 0;
        type_known[idx][way] = 0;
      end
    end
    step();
    reset = 0;
    // Two ways filled, read-hit LRU update, replacement, held-address update,
    // and a type-only miss. This also initializes every target payload.
    for (int idx = 0; idx < Sets; idx++) begin
      waddr = IndexBits'(idx);
      raddr = IndexBits'(idx);
      ren = 1;
      for (int tag_value = 1; tag_value <= 2; tag_value++) begin
        wd_tag = 7'(tag_value);
        rtag = wd_tag;
        wd_target = (PcW-1)'({random_word(), random_word()});
        wd_type = 2'(tag_value);
        wen_entry = 1;
        wen_type = 1;
        step();
      end
      wen_entry = 0;
      wen_type = 0;
      rtag = 1;
      step();
      step();  // read-hit LRU uses the previous registered read
      ren = 0;
      wen_entry = 1;
      wen_type = 0;
      wd_tag = 3;
      wd_target = (PcW-1)'({random_word(), random_word()});
      step();
      wd_tag = 1;
      step();  // update the target of the held hit, without ren
      wen_entry = 0;
      wen_type = 1;
      wd_type = 3;
      step();  // matching type-only update
      wd_tag = 4;
      wd_type = 0;
      step();  // unmatched type-only update must not corrupt a victim
    end
    for (int cycle = 0; cycle < 20000; cycle++) begin
      reset = cycle % 997 == 996;
      init = cycle % 251 == 250;
      ren = (random_word() & 3) != 0;
      wen_entry = (random_word() & 3) != 0;
      wen_type = (random_word() & 1) != 0;
      raddr = IndexBits'(random_word() % Sets);
      waddr = (cycle % 3 == 0) ? raddr : IndexBits'(random_word() % Sets);
      rtag = 7'(random_word() & 7);
      wd_tag = cycle % 2 == 0 ? rtag : 7'(random_word() & 7);
      wd_type = 2'(random_word());
      wd_target = (PcW-1)'({random_word(), random_word()});
      step();
    end
    if (read_hits == 0 || collisions == 0 || held_writes == 0 || rejected_types == 0)
      $fatal(1, "vacuous BTB coverage");
    $display("PASS: BTB XLEN=%0d sets=%0d checks=%0d hits=%0d rw=%0d held=%0d type_miss=%0d", Xlen,
             Sets, checks, read_hits, collisions, held_writes, rejected_types);
    done = 1;
  end
endmodule

// ---- tb_tage_bimodal_alias ----
module tb_tage_bimodal_alias;
  localparam int PcBits = `RAPT_PC_BITS_OF(`RAPT_XLEN);
  localparam logic [PcBits-1:0] TakenPc = PcBits'(32'h80080000);
  localparam logic [PcBits-1:0] OtherPc = TakenPc + PcBits'('h1000);
  logic clock = 0, reset, update_en, update_taken;
  logic [PcBits-1:0] raddr, update_pc;
  logic rd_taken, aux_taken, request_aux_taken;

  rapt_pkg::tage_meta_t rd_meta;

  rapt_bpu_tage #(
      .BIM_LEN(10),
      .IDX_LEN(7),
      .AuxPositions(2)
  ) dut (
      .clock,
      .reset,
      .ren(1'b1),
      .raddr,
      .r_ghr('0),
      .r_phr('0),
      .rd_taken,
      .rd_meta,
      .aux_meta(),
      .update_meta(rd_meta),
      .update_en,
      .update_pc,
      .update_ghr('0),
      .update_phr('0),
      .update_taken,
      .update_mispred(1'b0),
      .init(1'b0),
      .hold_aux(1'b0),
      .pair_pc('0),
      .first_pc_bit(1'b0),
      .pair_meta(),
      .pair_taken(),
      .aux_pc(raddr),
      .aux_position(4'd1),
      .request_aux_position(4'd1),
      .aux_ghr('0),
      .aux_phr('0),
      .aux_taken,
      .request_aux_taken
  );

  task automatic step;
    #1;
    clock = 1;
    #1;
    clock = 0;
    #1;
  endtask

  task automatic check_direction(input logic [PcBits-1:0] pc, input bit expected);
    raddr = pc;
    step();
    if (rd_taken !== expected) $fatal(1, "primary prediction pc=%h expected=%b", pc, expected);
    // Position one is four bytes after the packet PC.
    raddr = pc - PcBits'(4);
    step();
    if (aux_taken !== expected || request_aux_taken !== expected)
      $fatal(1, "positional prediction pc=%h expected=%b", pc, expected);
  endtask

  initial begin
    reset = 1;
    update_en = 0;
    update_pc = TakenPc;
    update_taken = 0;
    raddr = TakenPc;
    step();
    reset = 0;
    // Leave the tagged tables unallocated. Equal page offsets exercise the
    // base index and the common high PC bit exercises query truncation.
    for (int i = 0; i < 4; i++) begin
      raddr = TakenPc;
      update_en = 0;
      step();
      update_en = 1;
      update_pc = TakenPc;
      update_taken = 1;
      step();
      raddr = OtherPc;
      update_en = 0;
      step();
      update_en = 1;
      update_pc = OtherPc;
      update_taken = 0;
      step();
    end
    update_en = 0;
    check_direction(TakenPc, 1);
    check_direction(OtherPc, 0);
    $display("PASS: TAGE bimodal primary and positional page aliases");
    $finish;
  end
endmodule

// ---- tb_tage_post_branch ----
module tb_tage_post_branch;
  localparam int PcW = `RAPT_PC_BITS_OF(`RAPT_XLEN);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  logic [PcW-1:0] pair_pc;
  logic first_pc_bit, primary_taken, younger_taken, update_en, outcome;
  logic [63:0] before_ghr;
  logic [7:0] before_phr;
  wire [63:0] after_ghr = {before_ghr[62:0], 1'b0};
  wire [7:0] after_phr = {before_phr[6:0], first_pc_bit};
  rapt_pkg::tage_meta_t primary_meta, younger_meta;
  rapt_bpu_tage #(
      .PairRead(1)
  ) dut (
      .clock,
      .reset,
      .init(1'b0),
      .ren(1'b1),
      .raddr(pair_pc),
      .r_ghr(after_ghr),
      .r_phr(after_phr),
      .rd_meta(primary_meta),
      .rd_taken(primary_taken),
      .aux_pc('0),
      .aux_position('0),
      .request_aux_position('0),
      .hold_aux(1'b0),
      .aux_ghr(before_ghr),
      .aux_phr(before_phr),
      .aux_meta(),
      .aux_taken(),
      .request_aux_taken(),
      .pair_pc,
      .first_pc_bit,
      .pair_meta(younger_meta),
      .pair_taken(younger_taken),
      .update_en,
      .update_pc(pair_pc),
      .update_ghr(after_ghr),
      .update_phr(after_phr),
      .update_meta(primary_meta),
      .update_taken(outcome),
      .update_mispred(outcome != primary_taken)
  );
  `include "tb_common.svh"
  initial begin
    int hits, taken, index;
    hits = 0;
    taken = 0;
    update_en = 0;
    tick(3);
    reset = 0;
    for (int i = 0; i < 1024; i++) begin
      index = (i + i / 32) % 32;
      pair_pc = PcW'('h80000002 + 10 * index);
      pair_pc[PcW-1] = index[3];
      before_ghr = 64'h781e1fa604350891 * 64'(index);
      before_phr = 8'(13 * index);
      first_pc_bit = index[1];
      outcome = index[0] ^ index[2] ^ index[3];
      tick(1);
      check(younger_meta == primary_meta && younger_taken == primary_taken,
            "younger exact observation differs from standalone post-NT query");
      hits += int'(|younger_meta.hit);
      taken += int'(younger_taken);
      update_en = 1;
      tick(1);
      update_en = 0;
    end
    check(hits != 0 && taken > 0 && taken < 1024, "missing provider or direction coverage");
    $display("PASS: post-NT TAGE exact metadata RV%0d, hits=%0d taken=%0d", `RAPT_XLEN, hits,
             taken);
    $finish;
  end
endmodule

// ---- tb_ras_pipeline ----
module tb_ras_pipeline #(
    parameter int RasDepth = 3
);
  localparam int XLEN = `RAPT_XLEN;
  // RV64 has no C.JAL; C.JALR x6 pushes the same two-byte return link.
  localparam logic [31:0] CompressedCall = XLEN == 32 ? 32'h00002001 : 32'h00009302;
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
  rapt_idu idu (.*);
  rapt_cmu cmu (.*);
  rapt_bpu #(
      .RSB_SIZE(RasDepth)
  ) bpu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .decode_target_q('0),
      .preserve_fetch(1'b0),
      .execute_recover(1'b0),
      .execute_ghr('0),
      .execute_phr('0),
      .execute_ras_ckpt('0),
      .snapshot_ghr(),
      .snapshot_phr(),
      .snapshot_ras_ckpt(),
      .*
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  task automatic receive(input logic [31:0] inst, input logic [XLEN-1:0] pc, prediction,
                         input bit trap);
    while (!ifu_idu.ready[0]) tick(1);
    ifu_idu.slot[0] = '0;
    ifu_idu.slot[0].inst = inst;
    ifu_idu.slot[0].pc = pc;
    ifu_idu.slot[0].pnpc = prediction;
    ifu_idu.slot[0].trap = trap;
    ifu_idu.valid[0] = 1;
    tick(1);
    ifu_idu.valid[0] = 0;
    #1;
    check(idu_rnu.valid[0], "decode input missing");
  endtask

  task automatic commit_call(input logic [XLEN-1:0] pc, input bit compressed, input bit flush,
                             trap);
    // A control instruction in a non-first retirement slot must select its own
    // original length; its expanded encoding always ends in binary 11.
    rou_cmu.slot[0] = '0;
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[1] = '0;
    rou_cmu.slot[1].valid = 1;
    rou_cmu.slot[1].pc = pc;
    rou_cmu.slot[1].npc = rou_cmu.branch_target_pc;
    rou_cmu.slot[1].inst = compressed && XLEN == 64 ? 32'h000300e7 : 32'h000000ef;
    rou_cmu.slot[1].ras = rapt_pkg::ras_action(rou_cmu.slot[1].inst);
    rou_cmu.slot[1].jen = !(compressed && XLEN == 64);
    rou_cmu.slot[1].jren = compressed && XLEN == 64;
    rou_cmu.slot[1].c = compressed;
    rou_cmu.slot[1].trap = trap;
    rou_cmu.flush_pipe = flush;
    #1;
    check(cmu_bcast.call == !trap && cmu_bcast.rvc == compressed, "commit hint/length/trap");
    tick(1);
    rou_cmu.slot = '{default:'0};
    rou_cmu.flush_pipe = 0;
    #1;
  endtask

  function automatic logic [XLEN-1:0] nested_link(input int frame);
    // Two nonadjacent frames recurse through the same call site.
    return XLEN'('ha004) + XLEN'((frame == 3 ? 1 : frame) * 16);
  endfunction

  task automatic check_nested_predictions;
    reset = 1;
    tick(2);
    reset = 0;
    // Fill all four fetch slots while decode is held back.
    for (int f = 0; f < 4; f++) begin
      ifu_bpu.ras_push = 1;
      ifu_bpu.ras_push_addr = nested_link(f);
      tick(1);
    end
    ifu_bpu.ras_push = 0;
    check(ifu_bpu.ras_full, "unconfirmed calls lost their fetch slots");
    for (int d = 0; d < 8; d++) begin
      receive(32'h000000ef, nested_link(d) - 4, nested_link(d) - 4, 0);
      check(idu_bpu.push_en && idu_bpu.push_addr == nested_link(d), "decode call order");
      if (d >= 1 && d <= 4) begin
        check(!ifu_bpu.ras_full, "confirmed fetch slot was not released");
        ifu_bpu.ras_push = 1;
        ifu_bpu.ras_push_addr = nested_link(d + 3);
      end
      if (d == 6) begin
        check(ifu_bpu.ras_valid && ifu_bpu.ras_addr == nested_link(7), "deepest return");
        ifu_bpu.ras_pop = 1;  // The popped NOS is promoted on this very edge.
      end
      tick(1);
      ifu_bpu.ras_pop = 0;
      ifu_bpu.ras_push = 0;
    end
    commit_call(nested_link(0) - 4, 0, 0, 0);
    for (int f = 6; f >= 0; f--) begin
      check(ifu_bpu.ras_valid && ifu_bpu.ras_addr == nested_link(f), $sformatf(
            "nested return %0d predicted %h", f, ifu_bpu.ras_addr));
      ifu_bpu.ras_pop = 1;
      tick(1);
    end
    ifu_bpu.ras_pop = 0;
    check(!ifu_bpu.ras_valid, "fetch stack did not unwind to empty");
    $display("PASS: 8/8 nested fetch return predictions across fetch-buffer reuse");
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
    ifu_bpu.nextpc = 0;
    ifu_bpu.pc_update = 0;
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
    tick(1);
    check(!idu_bpu.ras_valid, "reset RAS empty");
    receive(32'h00008067, 'h0800, 'h1234, 0);
    check(idu_bpu.pop_en && !ifu_idu.resteer && idu_rnu.slot[0].pnpc == 'h1234,
          "empty RAS retains original prediction");
    tick(1);
    check(!idu_bpu.ras_valid, "empty pop remains empty");

    // Compressed call: return PC is +2, including RV32 C.JAL early resteer.
    receive(CompressedCall, 'h1000, 'h1002, 0);
    check(idu_bpu.push_en && !idu_bpu.pop_en && idu_bpu.push_addr == 'h1002,
          "compressed call push");
    if (XLEN == 32) check(idu.redirect && !ifu_idu.resteer, "C.JAL pending correction");
    tick(1);
    check(idu_bpu.ras_valid && idu_bpu.ras_addr == 'h1002, "early resteer keeps accepted push");

    // Repeated fetch predictor requests are observational only, not pops.
    commit_call('h1000, 1, 0, 0);
    rou_cmu.slot[0].valid = 1;
    rou_cmu.slot[0].jren = 1;
    rou_cmu.slot[0].inst = 32'h00008067;
    rou_cmu.slot[0].ras = rapt_pkg::ras_action(rou_cmu.slot[0].inst);
    rou_cmu.slot[0].pc = 'h2000;
    rou_cmu.slot[0].npc = 'h1002;
    rou_cmu.branch_target_pc = 'h1002;
    rou_cmu.next_pc = 'h1002;
    rou_cmu.flush_pipe = 1;
    tick(1);  // Train a RETU entry and commit-pop.
    rou_cmu.slot = '{default:'0};
    rou_cmu.flush_pipe = 0;
    receive(32'h000000ef, 'h4000, 'h4000, 0);
    tick(1);
    ifu_bpu.nextpc = 'h2000;
    ifu_bpu.pc_update = 1;
    repeat (5) begin
      tick(1);
      check(ifu_bpu.taken && ifu_bpu.npc == 'h1002, "RETU query prediction");
      check(idu_bpu.ras_valid && idu_bpu.ras_addr == 'h4004, "query must not mutate decode stack");
    end
    ifu_bpu.pc_update = 0;
    // Fetch target above remains the BTB's 0x1002, independently of committed
    // or speculative stack position. Restore the compressed call for decode.
    commit_call('h1000, 1, 1, 0);

    // C.JR x1 stalled in decode: neither return action nor early redirect fires.
    idu_rnu.ready = '{default: 0};
    receive(32'h00008082, 'h2000, 'h2002, 0);
    repeat (4) begin
      check(!idu_bpu.pop_en && !idu_bpu.push_en && !ifu_idu.resteer, "stalled return side effect");
      tick(1);
    end
    idu_rnu.ready = '{default: 1};
    #1;
    check(idu_bpu.pop_en && idu.redirect && !ifu_idu.resteer, "return repair pending");
    check(idu_bpu.train_en && idu_bpu.train_type == 3, "return repair trains BTB");
    check(idu_rnu.slot[0].pnpc == 'h1002, "return prediction carried to execute");
    tick(1);
    check(ifu_idu.resteer && ifu_idu.resteer_pc == 'h1002, "registered return repair");
    check(!idu_bpu.ras_valid, "accepted return pops exactly once");

    // Speculation may overwrite all storage; full flush recovers committed data.
    repeat (5) begin
      receive(32'h000000ef, 'h3000, 'h3000, 0);
      tick(1);
    end
    rou_cmu.flush_pipe = 1;
    tick(1);
    rou_cmu.flush_pipe = 0;
    #1;
    check(idu_bpu.ras_addr == 'h1002, "full data restoration");
    commit_call('h5000, 1, 1, 1);
    check(idu_bpu.ras_addr == 'h1002, "faulting call must not commit-push");

    // JALR x5,x1,3: pop old top, predict (top+imm)&~1, push new link.
    receive(32'h003082e7, 'h6000, 'h6004, 0);
    check(idu_bpu.push_en && idu_bpu.pop_en, "coroutine action");
    check(idu.redirect_pc == 'h1004 && !ifu_idu.resteer, "JALR immediate and low-bit clear");
    tick(1);
    check(ifu_idu.resteer && ifu_idu.resteer_pc == 'h1004, "registered coroutine repair");
    check(idu_bpu.ras_addr == 'h6004, "coroutine replacement link");
    rou_cmu.slot[1].valid = 1;
    rou_cmu.slot[1].jren = 1;
    rou_cmu.slot[1].inst = 32'h003082e7;
    rou_cmu.slot[1].ras = rapt_pkg::ras_action(rou_cmu.slot[1].inst);
    rou_cmu.slot[1].pc = 'h6000;
    rou_cmu.slot[1].npc = 'h1004;
    rou_cmu.branch_target_pc = 'h1004;
    rou_cmu.flush_pipe = 1;
    #1;
    check(cmu_bcast.call && cmu_bcast.ret, "commit coroutine action");
    tick(1);
    rou_cmu.slot = '{default:'0};
    rou_cmu.flush_pipe = 0;
    #1;
    check(idu_bpu.ras_addr == 'h6004, "post-coroutine-commit flush");

    receive(32'h00008067, 'h7000, 'h7004, 1);
    check(!idu_bpu.pop_en && !idu_bpu.push_en && !ifu_idu.resteer, "faulting decode return");
    tick(1);
    rou_cmu.fence_time = 1;
    rou_cmu.sfence_valid = `RAPT_SFENCE_SELECTIVE != 0;
    rou_cmu.flush_pipe = 1;
    tick(1);
    rou_cmu.flush_pipe = 0;
    rou_cmu.fence_time = 0;
    rou_cmu.sfence_valid = 0;
    rou_cmu.cbo_inval = 0;
    rou_cmu.cbo_block = '0;
    if (`RAPT_SFENCE_KEEP_STATE >= 3)
      check(idu_bpu.ras_valid && idu_bpu.ras_addr == 'h6004,
            "SFENCE lost the committed return stack");
    else check(!idu_bpu.ras_valid, "legacy fence did not clear return stack");
    // The following scenarios start from an explicitly empty baseline,
    // independently of whether SFENCE preserves prediction state.
    ifu_idu.slot = '{default:'0};
    ifu_idu.valid = '{default:0};
    ifu_bpu.history_valid = 0;
    reset = 1;
    tick(2);
    reset = 0;
    tick(2);
    // Non-first decode call owns the only action, including wider groups.
    ifu_idu.slot = '{default:'0};
    ifu_idu.slot[0].inst = 32'h00000013;
    ifu_idu.slot[0].pc = 'h8000;
    ifu_idu.slot[0].pnpc = 'h8004;
    ifu_idu.slot[1].inst = CompressedCall;
    ifu_idu.slot[1].pc = 'h8004;
    ifu_idu.slot[1].pnpc = 'h8006;
    // Fill younger slots with actual calls. RV64 C.JALR does not
    // redirect at decode, so an empty slot marked valid could pass as
    // a non-control instruction instead of testing RAS serialization.
    for (int s = 2; s < rapt_pkg::DecodeWidth; s++) begin
      ifu_idu.slot[s].inst = CompressedCall;
      ifu_idu.slot[s].pc = 'h8004 + 2 * (s - 1);
      ifu_idu.slot[s].pnpc = 'h8004 + 2 * s;
    end
    ifu_idu.valid = '{default: 1};
    tick(1);
    ifu_idu.valid = '{default: 0};
    #1;
    check(idu_rnu.valid[0] && idu_rnu.valid[1] && idu_bpu.push_en && idu_bpu.push_addr == 'h8006,
          "non-first decode slot call");
    for (int s = 2; s < rapt_pkg::DecodeWidth; s++)
    check(!idu_rnu.valid[s], "younger calls must wait after the first control");
    tick(1);
    check(idu_bpu.ras_addr == 'h8006, "non-first link accepted once");
    // A held call killed by backend flush must not update speculative state.
    idu_rnu.ready = '{default: 0};
    receive(32'h000000ef, 'h9000, 'h9000, 0);
    rou_cmu.flush_pipe = 1;
    idu_rnu.ready = '{default:1};
    #1;
    check(!idu_bpu.push_en && !idu_bpu.pop_en && !idu_rnu.valid[0], "flush kills held call");
    tick(1);
    rou_cmu.flush_pipe = 0;
    #1;
    check(!idu_bpu.ras_valid, "flush restores empty committed image from scenario reset");
    if (RasDepth >= 8) check_nested_predictions();
    $display(
        "PASS: RAS IDU/BPU/CMU ordering, backpressure, hints, compressed links, trap and recovery");
    $finish;
  end
  initial begin
    #20000;
    $fatal(1, "RAS pipeline timeout");
  end
endmodule
