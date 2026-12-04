`include "rapt.svh"
`include "rapt_if.svh"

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
  logic [3:0] aux_position = '0;
  logic [3:0] request_aux_position = 4'd1;

  rapt_bpu_tage #(
      .XLEN(XLEN),
      .AuxPositions(2),
      .PcIsolation(1'b1)
  ) dut (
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
      .update_en(1'b0),
      .update_pc('0),
      .update_ghr('0),
      .update_phr('0),
      .update_taken(1'b0),
      .update_mispred(1'b0),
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
    update_pc = UserPc;
    tick(4);
    update_pc = UserPc + PcW'(2);
    tick(4);
    update_pc = UserPc + PcW'(4);
    tick(4);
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
