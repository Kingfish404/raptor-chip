`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_fetch_refill ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_fetch_refill;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_state,
      .ifu_l1i,
      .l1i_bus,
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc(),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0)
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  `include "tb_common.svh"
  logic [XLEN-1:0] requests[$], address;
  bit accepting = 0;
  int installs;
  assign l1i_bus.rready = accepting;
  always @(posedge clock) begin
    if (!reset && l1i_bus.arvalid && l1i_bus.rready) requests.push_back(l1i_bus.araddr);
    if (!reset && dut.l1i_fill_en) installs++;
  end
  task automatic scenario(input int kind, input int fence_delay);
    int expected, before_count;
    reset = 1;
    requests.delete();
    installs = 0;
    accepting = 0;
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = XLEN'('h80000000);
    ifu_l1i.consumed = 0;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    l1i_bus.rvalid = 0;
    l1i_bus.rerr = 0;
    l1i_bus.rdata = 0;
    l1i_bus.ptw_rvalid = 0;
    l1i_bus.ptw_rerr = 0;
    tick(4);
    reset = 0;
    accepting = 1;
    repeat (40) tick(1);
    accepting = 0;
    check(requests.size() > 1, "refill requests not queued");
    expected = requests.size();
    // The flush/redirect and first response arrive together. A fence can
    // instead hit the registered install on the following cycle.
    cmu_bcast.flush_pipe = kind == 0;
    ifu_l1i.cancel = kind == 1;
    cmu_bcast.flush_redirect = kind == 3;
    ifu_l1i.invalid = kind == 2 && fence_delay == 0;
    ifu_l1i.pc = XLEN'('h80001000);
    while (requests.size() != 0) begin
      address = requests.pop_front();
      l1i_bus.rdata = XLEN'(32'h00100513) << ((XLEN == 64 && address[2]) ? 32 : 0);
      l1i_bus.rvalid = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      cmu_bcast.flush_redirect = 0;
      ifu_l1i.cancel = 0;
      if (kind == 2) ifu_l1i.invalid = 1;
    end
    l1i_bus.rvalid = 0;
    tick(2);
    check(dut.cache_pending == 0, "detached transport did not drain");
    check(!ifu_l1i.trap, "old refill faulted redirect target");
    check(installs == (kind == 2 ? 0 : expected), "install/kill separation count");
    ifu_l1i.invalid = 0;
    tick(3);
    before_count = requests.size();
    ifu_l1i.pc = XLEN'('h80000000);
    cmu_bcast.flush_pipe = 1;
    tick(1);
    cmu_bcast.flush_pipe = 0;
    tick(5);
    if (kind == 2) check(!ifu_l1i.valid, "pre-fence refill became live");
    else begin
      check(ifu_l1i.valid && ifu_l1i.inst_n0 == 32'h00100513, "cancelled refill not retained");
      check(requests.size() == before_count, "retained line requested again");
    end
    $display("PASS: WFE refill RV%0d kind=%0d fence_delay=%0d installs=%0d", XLEN, kind,
             fence_delay, installs);
  endtask
  initial begin
    scenario(0, 0);
    scenario(1, 0);
    scenario(3, 0);
    scenario(2, 0);
    scenario(2, 1);
    $finish;
  end
endmodule

// ---- tb_fetch_prediction ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_fetch_prediction;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] Base = XLEN'('h80000000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  rapt_recovery_if recovery ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  ifu_bpu_if ifu_bpu ();
  ifu_idu_if ifu_idu ();
  rapt_ifu ifu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_bpu,
      .ifu_l1i,
      .ifu_idu,
      .ifu_hazard(),
      .response_pending_o()
  );
  rapt_l1i cache_dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_state,
      .ifu_l1i,
      .l1i_bus,
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc(),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0)
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  `include "tb_common.svh"
  logic ptw_response_q;
  int walks, cache_reads;
  assign l1i_bus.rready = 1;
  assign l1i_bus.ptw_rvalid = ptw_response_q;
  assign l1i_bus.ptw_rerr = 0;
  assign l1i_bus.rvalid = 0;
  assign l1i_bus.rerr = 0;
  assign l1i_bus.rdata = 0;  // Invalid root PTE.
  always_ff @(posedge clock) begin
    ptw_response_q <= !reset && l1i_bus.arvalid && l1i_bus.ar_ptw;
    if (reset) begin
      walks <= 0;
      cache_reads <= 0;
    end else if (l1i_bus.arvalid) begin
      if (l1i_bus.ar_ptw) walks <= walks + 1;
      else cache_reads <= cache_reads + 1;
    end
  end
  task automatic fault_packet(input bit translated);
    bit seen;
    reset = 1;
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(translated ? `RAPT_PRIV_S : `RAPT_PRIV_U, '0, 1);
    init_pmp_state_defaults(1);
    csr_bcast.immu_en = translated;
    csr_bcast.satp_ppn = XLEN'('h80001);
    if (translated) begin
      pmp_state.pmp_mode_off[0] = 0;
      pmp_state.pmp_mode_tor[0] = 1;
      pmp_state.pmp_cfg_r[0] = 1;
      pmp_state.pmp_cfg_x[0] = 1;
      pmp_state.pmp_raw_addr[0] = '1;
    end
    recovery.pending = 0;
    recovery.redirect_valid = 0;
    recovery.preserve_fetch = 0;
    recovery.target = 0;
    ifu_idu.ready = '{default: 0};
    ifu_idu.resteer = 0;
    ifu_idu.resteer_pc = 0;
    ifu_bpu.ras_full = 1'b0;
    ifu_bpu.taken = 1;
    ifu_bpu.npc = Base + XLEN'('h10000);
    ifu_bpu.aux_taken = 1;
    ifu_bpu.request_aux_taken = 1;
    ifu_bpu.aux_index = 0;
    tick(4);
    reset = 0;
    cmu_bcast.flush_pipe = 1;
    cmu_bcast.cpc = Base;
    tick(1);
    cmu_bcast.flush_pipe = 0;
    seen = 0;
    repeat (100) begin
      #1;
      if (ifu_idu.valid[0]) begin
        check(ifu_idu.slot[0].pc == Base, "predicted target replaced fault owner");
        check(ifu_idu.slot[0].trap, "predicted packet hid fetch fault");
        check(ifu_idu.slot[0].cause == (translated ? `RAPT_CAUSE_INSTR_PAGE_FAULT
              : `RAPT_CAUSE_INSTR_ACC_FAULT), "fault cause");
        check(!ifu_idu.slot[0].fetch_tval_plus2, "fault tval");
        seen = 1;
        break;
      end
      if (translated && walks == 0)
        check(ifu_l1i.pc == Base, "ITLB miss advanced predicted packet");
      tick(1);
    end
    check(seen && cache_reads == 0, "fault did not stop cache fetch");
    check(!translated || walks > 0, "ITLB miss did not walk");
    $display("PASS: WFE predicted-taken fault RV%0d translated=%0d walks=%0d", XLEN, translated,
             walks);
  endtask
  initial begin
    fault_packet(0);
    fault_packet(1);
    $finish;
  end
endmodule

`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_fetch_tage_query ----
`include "rapt.svh"
module tb_fetch_tage_query;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] A = XLEN'('h80001000), B = A + XLEN'('h80);
  logic clock = 0, reset = 1, init = 0, ren = 1;
  always #5 clock = ~clock;
  logic [XLEN-1:0] raddr = 0, update_pc = 0, aux_pc = 0;
  logic [63:0] r_ghr = 0, update_ghr = 0, aux_ghr = 0;
  logic [7:0] r_phr = 0, update_phr = 0, aux_phr = 0;
  logic update_en = 0, update_taken = 0, update_mispred = 0;
  logic rd_taken, aux_taken, request_aux_taken;
  logic [3:0] aux_position = 0, request_aux_position = 1;
  rapt_pkg::tage_meta_t rd_meta, aux_meta, held_meta;
  bit retire_held, hold_aux;
  rapt_pkg::tage_meta_t first_observation;
  wire rapt_pkg::tage_meta_t update_meta = retire_held ? held_meta : rd_meta;
  rapt_bpu_tage #(
      .AuxPositions(2)
  ) dut (
      .hold_aux,
      .pair_pc('0),
      .first_pc_bit(1'b0),
      .pair_meta(),
      .pair_taken(),
      .*
  );
  `include "tb_common.svh"
  task automatic train(input logic [XLEN-1:0] pc, input bit taken);
    logic [XLEN-1:0] held_query;
    held_query = raddr;
    raddr = pc;
    tick(1);
    update_en = 1;
    update_pc = pc;
    update_taken = taken;
    tick(4);
    update_en = 0;
    raddr = held_query;
    tick(1);
  endtask
  task automatic directions(input bit first, second);
    aux_position = 0;
    request_aux_position = 1;
    #1;
    check(aux_meta.base[1] == first, "positional training metadata");
    check(aux_taken == first && request_aux_taken == second, "positional directions");
    aux_position = 1;
    request_aux_position = 0;
    #1;
    check(aux_taken == second && request_aux_taken == first, "independent position selects");
  endtask
  task automatic check_matching_providers(input bit warm);
    // Give the short history a strong taken bias, then allocate a longer
    // history for the same PC and train it toward fallthrough.
    init = 1;
    tick(1);
    init = 0;
    r_ghr = 0;
    if (warm) begin
      raddr = B;
      tick(1);
      update_pc = B;
      update_en = 1;
      update_taken = 0;
      update_mispred = 0;
      tick((1 << dut.UResetLog) + 1);
    end
    update_en = 0;
    raddr = A;
    tick(1);
    update_pc = A;
    update_en = 1;
    update_taken = 1;
    update_mispred = 1;
    tick(1);
    update_mispred = 0;
    tick(3);
    update_taken = 0;
    update_mispred = 1;
    tick(1);
    update_mispred = 0;
    tick(6);
    update_en = 0;
    tick(1);
    check(!rd_taken, "long-history provider learns fallthrough");
    r_ghr[8] = 1;
    tick(1);
    check(rd_taken == warm, "shorter matches learn during cold fill and specialize after aging");
  endtask
  task automatic check_overlapping_predictions;
    // Three fetched instances of A carry the same cold observation. Retire
    // them while predicting a different packet, as a tight loop can do.
    init = 1;
    tick(1);
    init = 0;
    r_ghr = 0;
    raddr = A;
    tick(1);
    held_meta = rd_meta;
    check(held_meta.hit == 0 && held_meta.base == 1, "cold observation");
    retire_held = 1;
    raddr = B;
    update_pc = A;
    update_en = 1;
    update_taken = 1;
    update_mispred = 1;
    tick(1);
    // B is also cold and has the same low six index bits as A. Its intervening
    // allocation must not hide A's earlier write from either younger instance.
    update_pc = B;
    tick(1);
    update_pc = A;
    update_mispred = 0;
    tick(2);
    update_en = 0;
    retire_held = 0;
    raddr = A;
    tick(1);
    check(rd_meta.base == 3 && rd_meta.hit[0] && rd_meta.ctr[0] == 2,
          "retiring stale observations accumulate base and tagged counter updates");
    // A is the second halfword after this unaligned packet start. The
    // positional memory read crosses a bank-row boundary.
    raddr = A - XLEN'(4);
    aux_pc = raddr;
    aux_position = 1;
    tick(1);
    check(aux_meta.hit[0] && aux_meta.ctr[0] == 2 && aux_meta.base == 3,
          "wrapped positional row carries the tagged metadata for A");
  endtask
  task automatic check_delayed_update;
    // Snapshot several cold, predicted-not-taken branches. Eight distinct
    // intervening retirements separate two observations of the same PC.
    init = 1;
    tick(1);
    init = 0;
    raddr = A;
    r_ghr = 0;
    tick(1);
    held_meta = rd_meta;
    retire_held = 1;
    update_en = 1;
    update_mispred = 0;
    update_taken = 0;
    for (int i = 0; i <= 8; i++) begin
      update_pc = A + XLEN'(2 * i);
      tick(1);
    end
    // A went from weakly to strongly not taken. Resolve the younger A
    // taken, bringing it back to weakly not taken and allocating T1.
    update_pc = A;
    update_taken = 1;
    update_mispred = 1;
    tick(1);
    check(rd_meta.base == 1 && rd_meta.hit[0] && rd_meta.ctr[0] == 0,
          "delayed update lost the older bimodal decrement");
    held_meta = rd_meta;

    // Replace T1 at the same index with a different tag. The saved A hit
    // must not overwrite the replacement when A next trains.
    retire_held = 0;
    update_en = 0;
    raddr = A ^ (XLEN'(1) << (dut.IDX_LEN + 1));
    tick(1);
    check(!rd_meta.hit[0], "alias must initially miss");
    update_pc = raddr;
    update_en = 1;
    tick(1);
    check(rd_meta.hit[0], "alias did not replace T1");
    retire_held = 1;
    update_pc = A;
    update_mispred = 0;
    tick(1);
    check(rd_meta.hit[0] && rd_meta.ctr[0] == 0, "stale hit rewrote the replacement");
    update_en = 0;
    retire_held = 0;
  endtask
  initial begin
    tick(4);
    reset = 0;
    train(A + XLEN'(2), 1);
    train(A + XLEN'(4), 0);
    train(B + XLEN'(2), 0);
    train(B + XLEN'(4), 1);
    raddr = A;
    aux_pc = A;
    tick(1);
    directions(1, 0);
    aux_position = 0;
    #1;
    first_observation = aux_meta;
    // Query the successor while the cache still holds A. A's directions
    // retain their first lookup even as retirement trains the shared tables.
    raddr = B;
    tick(1);
    directions(1, 0);
    train(A + XLEN'(2), 0);
    train(A + XLEN'(4), 1);
    directions(1, 0);
    aux_pc = B;
    directions(0, 1);
    // The walker can revisit A itself after retirement has changed its rows.
    // Demand retains its complete original observation, while the walk reads live.
    hold_aux = 1;
    aux_pc = A;
    raddr = A;
    aux_position = 0;
    request_aux_position = 1;
    tick(1);
    check(aux_meta == first_observation && aux_taken && request_aux_taken,
          "an aliased lookahead query replaced the held observation");
    hold_aux = 0;
    // A new request sees the newly trained state rather than the saved A.
    raddr = A;
    aux_pc = A;
    tick(1);
    directions(0, 1);
    check_matching_providers(0);
    check_matching_providers(1);
    check_overlapping_predictions();
    check_delayed_update();
    $display("PASS: WFE TAGE query RV%0d, positional address stage and stalled packet ownership",
             XLEN);
    $finish;
  end
endmodule

`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_fetch_branch_pair ----
module tb_fetch_branch_pair;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [`RAPT_PC_BITS_OF(XLEN)-1:0] Base = 'h8000_0000;
  localparam rapt_pkg::tage_meta_t FirstMeta = 18'h2a51e, SecondMeta = 18'h112d9;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rapt_recovery_if recovery ();
  ifu_l1i_if ifu_l1i ();
  ifu_bpu_if ifu_bpu ();
  ifu_idu_if ifu_idu ();
  idu_rnu_if idu_rnu ();
  idu_bpu_if idu_bpu ();
  localparam logic [$bits(
ifu_l1i.pc
)-1:0] TargetA = Base + 'h1080, TargetB = Base + 'h2040, TargetC = Base + 'h3100;
  logic chain, hinted_chain, single_taken;
  logic [$bits(ifu_l1i.pc)-1:0] single_target, query_q;
  always_ff @(posedge clock) if (ifu_bpu.pc_update) query_q <= ifu_bpu.nextpc;
  assign ifu_bpu.taken = chain ? (query_q == Base || (!hinted_chain && query_q inside {TargetA, TargetB}))
                               : single_taken;
  assign ifu_bpu.npc = !chain ? single_target : query_q == Base ? TargetA
      : query_q == TargetA ? TargetB : TargetC;
  rapt_ifu ifu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_bpu,
      .ifu_l1i,
      .ifu_idu,
      .ifu_hazard(),
      .response_pending_o()
  );
  rapt_idu idu (
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .csr_bcast,
      .ifu_idu,
      .idu_rnu,
      .idu_bpu
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  task automatic packet(input bit first_taken, second_taken, jump, available, input bit link = 0);
    int count;
    bit paired;
    reset = 1;
    ifu_l1i.valid = 0;
    ifu_l1i.fdip_ready = 0;
    single_taken = first_taken;
    single_target = Base + 8;
    ifu_bpu.tage_meta = FirstMeta;
    ifu_bpu.aux_meta = SecondMeta;
    ifu_bpu.pair_meta = SecondMeta;
    ifu_bpu.pair_ok = available;
    ifu_bpu.pair_taken = second_taken;
    // The first BNE is 32-bit. The younger C.BEQZ is at +4, followed by C.NOP.
    ifu_l1i.inst_n0 = 32'h00001463;
    ifu_l1i.inst_n1 = link ? 32'h008000ef : jump ? 32'h0080006f : 32'h0001c401;
    ifu_l1i.inst_n2 = 32'h00010001;
    ifu_l1i.inst_n1_valid = 1;
    ifu_l1i.inst_n2_valid = 1;
    idu_rnu.ready = '{default:0};
    tick(3);
    reset = 0;
    cmu_bcast.flush_pipe = 1;
    cmu_bcast.cpc = XLEN'(Base);
    tick(1);
    cmu_bcast.flush_pipe = 0;
    tick(2);
    ifu_l1i.valid = 1;
    #1;
    paired = !first_taken && !jump && available;
    count = first_taken || (!available && !jump) ? 1 : jump || second_taken ? 2 : 4;
    check(ifu.recv_ready && ifu.fetched_count == count, "fetch prefix");
    check(ifu.fetched[0].tage_meta == FirstMeta, "primary metadata");
    check(ifu_bpu.history_valid && ifu_bpu.prior_valid == paired, "fetch history count");
    if (paired) begin
      check(ifu.fetched[1].tage_meta == SecondMeta, "independent positional metadata");
      check(ifu_bpu.history_taken == second_taken && ifu_bpu.history_pc == 15'd2,
            "younger history owner");
    end
    if (count > 1)
      check(ifu.fetched[1].pnpc == Base + (jump ? 12 : second_taken ? 12 : 6), "younger target");
    tick(1);
    ifu_l1i.valid = 0;
    tick(1);
    check(!idu_bpu.history_valid, "blocked decode advanced history");
    idu_rnu.ready = '{default: 1};
    #1;
    check(idu.consumed == (link ? 1 : count), "decode prefix");
    check(idu_bpu.history_valid && idu_bpu.prior_valid == paired, "decode history count");
    check(!ifu_idu.resteer && !idu.redirect, "spurious decode correction");
    if (link) check(!idu_bpu.push_en, "younger link changed the older RAS checkpoint");
    tick(1);
    if (link) begin
      check(idu_bpu.push_en && idu_bpu.push_addr == Base + 8 && !idu_bpu.history_valid,
            "younger link lost its separate decode edge");
      tick(1);
    end
  endtask

  task automatic walk_during_miss;
    logic [$bits(ifu_l1i.pc)-1:0] held_pc, previous_target;
    int distinct_targets;
    reset = 1;
    ifu_l1i.valid = 0;
    single_taken = 0;
    ifu_l1i.inst_n0 = 32'h00010001;
    ifu_l1i.inst_n1 = 32'h00010001;
    ifu_l1i.inst_n2 = 32'h00010001;
    tick(2);
    reset = 0;
    ifu_l1i.valid = 1;
    tick(40);
    ifu_l1i.valid = 0;
    ifu_l1i.fdip_ready = 1;
    held_pc = ifu_l1i.pc;
    previous_target = held_pc;
    distinct_targets = 0;
    for (int i = 0; i < 24; i++) begin
      tick(1);
      check(
          ifu_l1i.pc == held_pc && !ifu_bpu.history_valid && !ifu_bpu.ras_push && !ifu_bpu.ras_pop,
          "lookahead consumed a demand prediction");
      if (ifu_l1i.fdip_valid && previous_target[31:6] != ifu_l1i.fdip_pc[31:6]) begin
        previous_target = ifu_l1i.fdip_pc;
        distinct_targets++;
      end
    end
    check(distinct_targets >= 2 && !ifu_l1i.fdip_valid, "bounded multi-hop refill lookahead");
    recovery.target = Base + 4096;
    recovery.redirect_valid = 1;
    tick(1);
    check(ifu_l1i.pc == Base + 4096 && !ifu_l1i.fdip_valid, "redirect retained an old walk");
    recovery.redirect_valid = 0;
  endtask

  task automatic branch_chain;
    int observed;
    logic [$bits(ifu_l1i.pc)-1:0] targets[3];
    targets = '{TargetA, TargetB, TargetC};
    observed = 0;
    reset = 1;
    chain = 1;
    ifu_l1i.fdip_ready = 0;
    ifu_l1i.valid = 0;
    tick(3);
    reset = 0;
    cmu_bcast.flush_pipe = 1;
    cmu_bcast.cpc = XLEN'(Base);
    tick(1);
    cmu_bcast.flush_pipe = 0;
    tick(4);
    ifu_l1i.fdip_ready = 1;
    for (int i = 0; i < 12; i++) begin
      #1;
      if (ifu_l1i.fdip_valid) begin
        check(observed < 3 && ifu_l1i.fdip_pc == targets[observed], "lost predicted target chain");
        observed++;
      end
      check(ifu_l1i.pc == Base && !ifu_bpu.history_valid && !ifu_bpu.ras_push,
            "branch walk claimed the demand PC");
      tick(1);
    end
    check(observed == 3, "known chain failed to run ahead of missing demand");
    chain = 0;
  endtask
  task automatic walk_auxiliary_hint;
    int observed;
    observed = 0;
    reset = 1;
    chain = 0;
    single_taken = 0;
    ifu_l1i.fdip_ready = 0;
    ifu_l1i.valid = 0;
    tick(3);
    reset = 0;
    cmu_bcast.flush_pipe = 1;
    cmu_bcast.cpc = XLEN'(TargetA);
    tick(1);
    cmu_bcast.flush_pipe = 0;
    tick(3);
    ifu_l1i.inst_n0 = 32'h00000013;
    ifu_l1i.inst_n1 = 32'h10001063;  // BNE at +4 with a +256 target.
    ifu_bpu.aux_taken = 1;
    ifu_l1i.valid = 1;
    #1;
    check(ifu.recv_ready && ifu.nextpc == TargetA + 260, "target hint training");
    tick(1);
    ifu_l1i.valid = 0;
    tick(2);
    chain = 1;
    hinted_chain = 1;
    cmu_bcast.flush_pipe = 1;
    cmu_bcast.cpc = XLEN'(Base);
    tick(1);
    cmu_bcast.flush_pipe = 0;
    // The auxiliary direction for the held demand belongs to another packet.
    ifu_bpu.aux_taken = 0;
    ifu_bpu.request_aux_taken = 0;
    tick(4);
    ifu_l1i.fdip_ready = 1;
    for (int i = 0; i < 12; i++) begin
      #1;
      if (ifu_l1i.fdip_valid) begin
        check(observed < 2 && ifu_l1i.fdip_pc == (observed == 0 ? TargetA : TargetA + 260),
              "walker used the held demand's auxiliary prediction");
        observed++;
      end
      tick(1);
    end
    check(observed == 2, "missed auxiliary target in a remote packet");
    chain = 0;
    hinted_chain = 0;
  endtask
  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    recovery.pending = 0;
    recovery.redirect_valid = 0;
    recovery.preserve_fetch = 0;
    packet(0, 0, 0, 1);
    packet(0, 1, 0, 1);
    packet(1, 0, 0, 1);
    packet(0, 0, 0, 0);
    packet(0, 0, 1, 0);
    packet(0, 0, 1, 0, 1);
    walk_during_miss();
    branch_chain();
    walk_auxiliary_hint();
    $display("PASS: four-wide conditional and jump prefixes RV%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ifetch_io_guard ----
module tb_ifetch_io_guard;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  logic [XLEN-1:0] owner_pc = 'h40000000, frontier_pc = 'h40000000;
  logic
      frontier_advance = 0,
      blocked = 0,
      pipeline_empty = 1,
      memory_idle = 1,
      io_start = 0,
      authorized;
  rapt_ifetch_io_guard dut (.*);
  `include "tb_common.svh"
  initial begin
    tick(3);
    reset = 0;
    #1;
    check(authorized, "empty architectural frontier did not authorize fetch");
    for (int gate = 0; gate < 4; gate++) begin
      owner_pc=frontier_pc+(gate==0 ? XLEN'(4) : XLEN'(0));
      pipeline_empty=gate!=1;
      memory_idle=gate!=2;
      blocked=gate==3;
      #1;
      check(!authorized,
            "wrong path, queued same-PC instruction, memory or redirect gate bypassed");
      tick(3);
    end
    owner_pc=frontier_pc;
    pipeline_empty=1;
    memory_idle=1;
    blocked=0;
    #1;
    check(authorized, "drained frontier remained blocked");
    io_start = 1;
    tick(1);
    io_start = 0;
    repeat (4) begin
      check(!authorized, "same dynamic instruction authorized twice");
      tick(1);
    end
    // A cancel/redirect alone is not a new architectural instruction.
    blocked = 1;
    tick(1);
    blocked = 0;
    #1;
    check(!authorized, "frontend cancellation replenished permission");
    // A self-loop has the same next PC, but an actual retirement is a new epoch.
    frontier_advance = 1;
    #1;
    check(!authorized, "grant raced frontier update");
    tick(1);
    frontier_advance = 0;
    #1;
    check(authorized, "same-PC retirement failed to replenish permission");
    // Even in a new epoch, buffered older instructions must drain first.
    pipeline_empty = 0;
    #1;
    check(!authorized, "older buffered instruction was ignored");
    tick(2);
    pipeline_empty=1;
    io_start=1;
    tick(1);
    io_start=0;
    // Trap entry advances the frontier even with no ordinary commit.
    frontier_advance=1;
    blocked=1;
    tick(1);
    frontier_pc='h80000100;
    frontier_advance=0;
    blocked=0;
    #1;
    check(!authorized, "old IO owner authorized at trap handler frontier");
    owner_pc = frontier_pc;
    #1;
    check(authorized, "trap handler frontier could not fetch");
    $display(
        "PASS: IO fetch architectural frontier, same-PC epochs, pipeline/memory drain and cancellation");
    $finish;
  end
endmodule

// ---- tb_ifetch_translate ----
module tb_ifetch_translate;
  localparam int XLEN   = `RAPT_XLEN;
  localparam int Levels = XLEN == 64 ? 3 : 2;
  logic clock = 0, reset = 1, kill = 0;
  always #5 clock = ~clock;
  logic request_valid = 0, request_ready;
  logic [XLEN-1:0] request_vaddr = 'h40000ffc;
  logic mmu_en = 1, pbmte = 1, sbe = 0;
  logic [1:0] priv=`RAPT_PRIV_S;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn='h80000;
  pmp_state_if pmp_state ();
  logic response_valid, response_fault;
  logic [XLEN-1:0] response_paddr, response_cause;
  logic [1:0] response_pbmt;
  logic bus_arvalid, bus_arready = 0, bus_rvalid = 0, bus_rerror = 0;
  logic [XLEN-1:0] bus_araddr, bus_rdata = 0;
  int responses = 0, requests = 0;
  always @(posedge clock)
    if (!reset) begin
      if (request_valid && request_ready) requests <= requests + 1;
      if (response_valid) responses <= responses + 1;
    end
  rapt_ifetch_translate dut (
      .sv48(1'b0),
      .pmp_addr_o(),
      .pmp_size_m1_o(),
      .pmp_priv_o(),
      .pmp_read_o(),
      .pmp_fault_i(1'b0),
      .pmp_read_fault_i(1'b0),
`ifdef RAPT_H_EXTENSION
      .guest_en(1'b0),
      .vs_en(1'b0),
      .vsatp_ppn('0),
      .vs_sv48(1'b0),
      .g_en(1'b0),
      .hgatp_ppn('0),
      .g_sv48(1'b0),
      .vs_pbmte(1'b0),
      .g_mxr(1'b0),
      .response_gpa(),
      .response_gptw(),
`endif
      .*
  );
  `include "tb_common.svh"
  `include "tb_pmp_state_defaults.svh"
  task automatic allow_all;
    init_pmp_state_defaults(1);
    pmp_state.pmp_mode_off[0]=0;
    pmp_state.pmp_mode_napot[0]=1;
    pmp_state.pmp_raw_addr[0]='1;
    pmp_state.pmp_napot_mask[0]='1;
    pmp_state.pmp_cfg_r[0]=1;
    pmp_state.pmp_cfg_w[0]=1;
    pmp_state.pmp_cfg_x[0]=1;
  endtask
  task automatic start;
    check(request_ready, "translation owner not released");
    request_valid = 1;
    tick(1);
    request_valid = 0;
    tick(1);
  endtask
  task automatic accept_pte;
    check(bus_arvalid, "expected PTE read missing");
    bus_arready = 1;
    tick(1);
    bus_arready = 0;
    tick(2);
    check(!bus_arvalid && !response_valid && !request_ready, "accepted PTE ownership lost");
  endtask
  task automatic respond_pte(input logic [XLEN-1:0] value);
    bus_rdata=value;
    bus_rvalid=1;
    tick(1);
    bus_rvalid = 0;
  endtask
  task automatic leaf(input int attr, input logic [7:0] flags);
    for (int l = 0; l < Levels; l++) begin
      accept_pte();
      respond_pte(
          l==Levels-1
        ? ((XLEN'('h81000000)>>2) | XLEN'(flags) | (XLEN'(attr)<<61))
        : ((XLEN'('h80001000)>>2) | XLEN'(1)));
    end
  endtask
  task automatic finish_case(input bit fault, input int cause);
    for (int n = 0; n < 12 && !response_valid; n++) tick(1);
    check(response_valid && response_fault == fault, "translation completion/fault mismatch");
    if (fault) check(response_cause == XLEN'(cause), "translation fault cause mismatch");
    tick(1);
    check(request_ready && !response_valid, "translation response repeated");
    check(requests == responses, "accepted request did not produce exactly one response");
  endtask
  initial begin
    allow_all();
    tick(3);
    reset = 0;
    tick(1);
    for (int a = 0; a < (XLEN == 64 ? 3 : 1); a++) begin
      start();
      // Accepted privilege and PBMTE survive changes on the live inputs.
      priv=`RAPT_PRIV_U;
      pbmte=0;
      satp_ppn=0;
      leaf(a, 8'h4b);  // V/R/X/A, supervisor page
      finish_case(0, 0);
      check(response_paddr == XLEN'('h81000ffc) && response_pbmt == 2'(a),
            "PA/PBMT capture mismatch");
      priv=`RAPT_PRIV_S;
      pbmte=1;
      satp_ppn='h80000;
    end
    // Missing X and S-mode access to a U page must fault before data access.
    start();
    leaf(0, 8'h43);
    finish_case(1, 12);
    start();
    leaf(0, 8'h5b);
    finish_case(1, 12);
    // Check the complete PTE PPN before an RV32 PA cast or a narrow TLB
    // can turn an unsupported target into a low-memory instruction fetch.
    for (int bit_idx = `RAPT_PADDR_BITS - 12; bit_idx < (XLEN == 64 ? 44 : 22); bit_idx++) begin
      start();
      for (int level = 0; level < Levels; level++) begin
        accept_pte();
        respond_pte(
            level == Levels - 1
            ? ((XLEN'('h81000) | (XLEN'(1) << bit_idx)) << 10) | XLEN'('h4b)
            : (XLEN'('h80001) << 10) | XLEN'(1));
      end
      finish_case(1, 1);
    end
    // PTE bus errors are access faults; arbitrary returned data is discarded.
    start();
    accept_pte();
    bus_rerror = 1;
    respond_pte('1);
    bus_rerror = 0;
    finish_case(1, 1);
    // Reject a PTE read denied by PMP without issuing it externally.
    pmp_state.pmp_cfg_r[0] = 0;
    start();
    check(!bus_arvalid, "PMP-denied PTE read escaped");
    finish_case(1, 1);
    allow_all();
    if (XLEN == 64) begin
      pmp_state.pmp_mode_napot[0] = `RAPT_PMP_GRANULARITY_LOG2 != 2;
      pmp_state.pmp_mode_na4[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
      pmp_state.pmp_raw_addr[0] = ('h80000008 >> 2);
      pmp_state.pmp_napot_mask[0] = (`RAPT_PADDR_BITS - 2)'(
          (1 << (`RAPT_PMP_GRANULARITY_LOG2 - 2)) - 1);
      pmp_state.pmp_cfg_r[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
      start();
      check(!bus_arvalid, "restricted Sv39 PTE read escaped");
      finish_case(1, 1);
      allow_all();
      request_vaddr = XLEN'(64'h0000008000000000);
      start();
      check(!bus_arvalid, "noncanonical VA emitted a PTE read");
      finish_case(1, 12);
      request_vaddr = 'h40000ffc;
    end
    // Reject the translated instruction word when PMP lacks execute permission.
    pmp_state.pmp_cfg_x[0] = 0;
    start();
    leaf(0, 8'h4b);
    finish_case(1, 1);
    allow_all();
    // The platform does not support implicit page-table reads from MMIO,
    // even when PMP grants full access. Reject before device side effects.
    satp_ppn = 'h02000;
    start();
    check(!bus_arvalid, "MMIO root PTE read escaped PMA check");
    finish_case(1, 1);
    satp_ppn = 'h80000;
    for (int depth = 1; depth < Levels; depth++) begin
      start();
      for (int l = 0; l < depth; l++) begin
        accept_pte();
        respond_pte((XLEN'(l == depth - 1 ? 'h02000000 : 'h80001000) >> 2) | XLEN'(1));
      end
      check(!bus_arvalid, "MMIO descendant PTE read escaped PMA check");
      finish_case(1, 1);
    end
    for (int depth = 0; depth < Levels; depth++) begin
      start();
      for (int l = 0; l < depth; l++) begin
        accept_pte();
        respond_pte((XLEN'('h80001000) >> 2) | XLEN'(1));
      end
      accept_pte();
      kill = 1;
      tick(1);
      kill = 0;
      #1;
      repeat (4) begin
        check(!response_valid && !request_ready && !bus_arvalid, "cancelled PTW did not drain");
        tick(1);
      end
      respond_pte('1);
      finish_case(1, 1);
    end
    start();
    accept_pte();
    kill = 1;
    respond_pte('1);
    kill = 0;
    finish_case(1, 1);
    // Cancellation before the PTW request also acknowledges the obligation.
    request_valid = 1;
    tick(1);
    request_valid=0;
    kill=1;
    tick(1);
    kill = 0;
    finish_case(0, 0);
    // Bare still checks physical execute permission and never starts a walker.
    mmu_en=0;
    request_vaddr='h81000000;
    start();
    check(!bus_arvalid, "Bare emitted a page-table request");
    finish_case(0, 0);
    check(response_paddr == request_vaddr && response_pbmt == 0, "Bare translation mismatch");
    // Exhaust all terminal PTE flags in both lower privilege modes. This
    // uses the actual walker and fetch permission/PMP composition. D is
    // deliberately varied even though instruction access only requires A.
    mmu_en=1;
    request_vaddr='h40000ffc;
    pbmte=0;
    satp_ppn='h80000;
    for (int mode = 0; mode < 2; mode++) begin
      priv = mode == 0 ? `RAPT_PRIV_S : `RAPT_PRIV_U;
      for (int flags = 0; flags < 256; flags++) begin
        automatic bit allowed;
        allowed=(flags & 1)!=0 && (flags & 8)!=0 && (flags & 64)!=0
          && !((flags & 4)!=0 && (flags & 2)==0)
          && (((flags & 16)!=0)==(mode==1));
        start();
        leaf(0, 8'(flags));
        finish_case(!allowed, 12);
        if (allowed) check(response_paddr == XLEN'('h81000ffc), "permission matrix PA mismatch");
      end
    end
    $display("PASS: real fetch translation and 512 S/U terminal-PTE permission cases XLEN=%0d",
             XLEN);
    $finish;
  end
endmodule

// ---- tb_ifetch_word ----
module tb_ifetch_word;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1, kill = 0;
  always #5 clock = ~clock;
  logic request_valid, request_ready, io_authorized, io_start;
  logic busy;
  logic [XLEN-1:0] request_pc, owner_pc;
  logic translate_valid, translate_ready, translation_valid, translation_fault;
  logic [XLEN-1:0] translate_vaddr, translation_paddr, translation_cause;
  logic [1:0] translation_pbmt, read_pbmt;
  logic read_valid, read_ready, response_valid, response_error;
  logic [XLEN-1:0] read_paddr;
  logic [31:0] response_word, result_inst;
  logic result_valid, result_ready, result_fault;
  logic [XLEN-1:0] result_cause, result_tval;
  int io_starts;
  always @(posedge clock) begin
    if (reset || (request_valid && request_ready)) io_starts <= 0;
    else if (io_start) io_starts <= io_starts + 1;
  end
  rapt_ifetch_word dut (
`ifdef RAPT_H_EXTENSION
      .translation_gpa('0),
      .translation_gptw(1'b0),
      .result_gpa(),
      .result_gptw(),
`endif
      .*
  );
  `include "tb_common.svh"
  task automatic start(input logic [XLEN-1:0] pc);
    check(request_ready, "controller did not drain previous owner");
    request_pc=pc;
    request_valid=1;
    tick(1);
    request_valid = 0;
  endtask
  task automatic translate(input logic [XLEN-1:0] va, input int attr, input bit fault);
    check(translate_valid && translate_vaddr == va, "wrong independently translated word");
    translate_ready = 1;
    tick(1);
    translate_ready = 0;
    tick(3);
    translation_paddr=va[12] ? 'h82000000 : 'h81000ffc;
    translation_pbmt=2'(attr);
    translation_fault=fault;
    translation_cause=12;
    translation_valid=1;
    tick(1);
    translation_valid=0;
    translation_fault=0;
  endtask
  task automatic data(input int attr, input logic [31:0] value);
    if (attr == 2 && !io_authorized && io_starts == 0) begin
      repeat (4) begin
        check(!read_valid, "speculative IO request escaped");
        tick(1);
      end
      io_authorized = 1;
    end
    #1;
    check(read_valid && read_pbmt == 2'(attr), "read type lost");
    repeat (3) begin
      tick(1);
      check(read_valid, "held read disappeared");
    end
    read_ready = 1;
    tick(1);
    read_ready=0;
    io_authorized=0;
    tick(3);
    response_word=value;
    response_valid=1;
    tick(1);
    response_valid = 0;
  endtask
  initial begin
    request_valid=0;
    request_pc=0;
    io_authorized=0;
    translate_ready=0;
    translation_valid=0;
    translation_fault=0;
    translation_paddr=0;
    translation_pbmt=0;
    translation_cause=0;
    read_ready=0;
    response_valid=0;
    response_error=0;
    response_word=0;
    result_ready=0;
    tick(3);
    reset = 0;
    tick(1);
    for (int a = 0; a < 3; a++)
    for (int b = 0; b < 3; b++) begin
      start('h40000ffe);
      translate('h40000ffc, a, 0);
      data(a, 32'h00930001);
      check(!result_valid, "straddling instruction completed after one word");
      translate('h40001000, b, 0);
      data(b, 32'h00010010);
      check(result_valid && !result_fault && result_inst == 32'h00100093,
            "cross-page instruction assembled wrong");
      check(io_starts == int'(a == 2 || b == 2),
            "IO authorization consumed more than once per instruction");
      repeat (3) begin
        tick(1);
        check(result_valid && result_inst == 32'h00100093, "result not held");
      end
      result_ready = 1;
      tick(1);
      result_ready = 0;
    end
    start('h40000ffe);
    translate('h40000ffc, 2, 0);
    data(2, 32'h00010001);
    check(result_valid && !translate_valid && result_inst == 1,
          "compressed instruction read next page");
    result_ready = 1;
    tick(1);
    result_ready = 0;
    start('h40000ffe);
    translate('h40000ffc, 1, 0);
    data(1, 32'h00930001);
    translate('h40001000, 0, 1);
    check(result_valid && result_fault && result_cause == 12 && result_tval == 'h40001000,
          "second page fault lost VA");
    result_ready = 1;
    tick(1);
    result_ready = 0;
    // Cancellation after an accepted external read must retain ownership until
    // that response arrives; a new owner cannot consume the old response.
    start('h40000ffe);
    translate('h40000ffc, 1, 0);
    read_ready = 1;
    tick(1);
    read_ready=0;
    kill=1;
    tick(1);
    kill = 0;
    repeat (4) begin
      check(!request_ready && !result_valid, "cancelled read did not drain");
      tick(1);
    end
    response_valid=1;
    response_word='1;
    tick(1);
    response_valid = 0;
    check(request_ready && !result_valid, "cancelled response leaked");
    // Cancel an IO request waiting for authorization, before any side effect.
    start('h40000ffe);
    translate('h40000ffc, 2, 0);
    check(!read_valid, "unauthorized IO became valid");
    kill = 1;
    tick(1);
    kill = 0;
    #1;
    check(request_ready && !result_valid, "unissued IO cancel failed");
    // An accepted translation has the same drain obligation as accepted data.
    start('h40000ffe);
    translate_ready = 1;
    tick(1);
    translate_ready=0;
    kill=1;
    tick(1);
    kill = 0;
    #1;
    repeat (4) begin
      check(!request_ready && !read_valid && !result_valid, "cancelled translation lost ownership");
      tick(1);
    end
    translation_valid=1;
    translation_fault=1;
    tick(1);
    translation_valid=0;
    translation_fault=0;
    check(request_ready && !result_valid && !read_valid, "cancelled translation fault escaped");
    // First-piece faults report the original halfword PC, not aligned word VA.
    start('h40000ffe);
    translate('h40000ffc, 0, 1);
    check(result_valid && result_fault && result_cause == 12 && result_tval == 'h40000ffe,
          "first translation fault lost original PC");
    result_ready = 1;
    tick(1);
    result_ready = 0;
    start('h40000ffe);
    translate('h40000ffc, 3, 0);
    check(result_valid && result_fault && result_cause == 12 && !read_valid,
          "reserved PBMT escaped as memory request");
    result_ready = 1;
    tick(1);
    result_ready = 0;
    for (int piece = 0; piece < 2; piece++) begin
      start('h40000ffe);
      translate('h40000ffc, 1, 0);
      if (piece == 1) begin
        data(1, 32'h00930001);
        translate('h40001000, 1, 0);
      end
      response_error = 1;
      data(1, 32'hffffffff);
      response_error = 0;
      check(
          result_valid && result_fault && result_cause==1
          && result_tval==(piece==0 ? XLEN'('h40000ffe) : XLEN'('h40001000)),
          "data access fault lost piece VA");
      result_ready = 1;
      tick(1);
      result_ready = 0;
    end
    // Kill wins over a simultaneous response; it must not launch piece two.
    start('h40000ffe);
    translate('h40000ffc, 1, 0);
    read_ready = 1;
    tick(1);
    read_ready=0;
    response_valid=1;
    response_word=32'h00930001;
    kill=1;
    tick(1);
    response_valid=0;
    kill=0;
    #1;
    check(request_ready && !result_valid && !translate_valid,
          "kill/response race launched another piece");
    $display(
        "PASS: per-word translation, mixed PBMT, IO authorization, straddle, fault VA and kill/drain");
    $finish;
  end
endmodule

// ---- tb_ifu_l1i_stream ----
module tb_ifu_l1i_stream;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i cache_dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_state,
      .ifu_l1i,
      .l1i_bus,
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc()
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  int unsigned requests[$], address;
  ifu_bpu_if ifu_bpu ();
  ifu_idu_if ifu_idu ();
  rapt_recovery_if #(.XLEN(XLEN)) recovery ();
  rapt_ifu dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_bpu,
      .ifu_l1i,
      .ifu_idu,
      .ifu_hazard(),
      .response_pending_o()
  );
  function automatic logic [15:0] half_at(input int unsigned addr);
`ifdef RAPT_TEST_ALL_32
    return addr[1] ? 16'h0000 : 16'h0013;  // ADDI x0,x0,0 at every aligned word.
`else
    case ((addr >> 1) & 3)
      1: return 16'h0093; // ADDI x1,x0,imm starts at halfword offset 2.
      2: return 16'(((addr>>3)&1023)<<4);
      default: return 16'h0001; // C.NOP
    endcase
`endif
  endfunction
  function automatic logic [31:0] word_at(input int unsigned addr);
    return {half_at(addr + 2), half_at(addr)};
  endfunction
  assign l1i_bus.rready = l1i_bus.arvalid;
  always @(posedge clock)
    if (!reset && l1i_bus.arvalid && l1i_bus.rready) begin
      assert (!l1i_bus.ar_ptw)
      else $fatal(1, "unexpected PTW");
      requests.push_back(l1i_bus.araddr);
    end
  always @(negedge clock) begin
    l1i_bus.rvalid = 0;
    if (!reset && requests.size() != 0 && (cycles % 4) == 0) begin
      address = requests.pop_front();
      // AXI word reads occupy the addressed lane of the XLEN-wide data bus.
      l1i_bus.rdata = XLEN'(word_at(address)) << ((XLEN == 64 && address[2]) ? 32 : 0);
      l1i_bus.rvalid = 1;
    end
  end
  int cycles = 0, delivered = 0, compressed = 0, fullword = 0, wide_packets = 0;
`ifdef RAPT_TEST_ALL_32
  int n3_responses = 0, four_fetched = 0;
`endif
  int unsigned expected_pc;
  logic checking=0;
  always @(posedge clock) begin
    if (!reset) begin
      cycles++;
      if (checking && !cmu_bcast.flush_pipe && !recovery.pending) begin
`ifdef RAPT_TEST_ALL_32
        if (ifu_l1i.valid && ifu_l1i.inst_n3_valid) n3_responses++;
        if (dut.recv_ready && dut.fetched_count == 4) four_fetched++;
        if (ifu_idu.valid[3] && ifu_idu.ready[3]) wide_packets++;
`endif
        for (int slot = 0; slot < `RAPT_DECODE_WIDTH; slot++) begin
          if (ifu_idu.valid[slot] && ifu_idu.ready[slot]) begin
            if (ifu_idu.slot[slot].pc != XLEN'(expected_pc))
              $fatal(1, "stream PC got=%h expected=%h", ifu_idu.slot[slot].pc, expected_pc);
            if (ifu_idu.slot[slot].inst[15:0] != half_at(expected_pc))
              $fatal(1, "stream instruction low half mismatch pc=%h", expected_pc);
            if ((half_at(expected_pc) & 16'h3) == 16'h3) begin
              if (ifu_idu.slot[slot].inst[31:16] != half_at(expected_pc + 2))
                $fatal(1, "stream instruction high half mismatch pc=%h", expected_pc);
              expected_pc += 4;
              fullword++;
            end else begin
              expected_pc += 2;
              compressed++;
            end
            delivered++;
          end
        end
      end
    end
  end
  task automatic segment(input int unsigned target, input int kind);
    int start_count;
    @(negedge clock);
    checking=0;
    ifu_idu.ready='{default:0};
    if (kind == 1) begin
      recovery.pending=1;
      recovery.redirect_valid=1;
      recovery.target=XLEN'(target);
    end else begin
      cmu_bcast.flush_pipe=1;
      cmu_bcast.cpc=XLEN'(target);
      cmu_bcast.fence_i=(kind==2);
    end
    @(negedge clock);
    cmu_bcast.flush_pipe=0;
    cmu_bcast.fence_i=0;
    recovery.pending=0;
    recovery.redirect_valid=0;
    expected_pc=target;
    checking=1;
    start_count=delivered;
    while (delivered - start_count < 120) begin
      // Prefix ready masks include stalls and partial held-group acceptance.
`ifdef RAPT_TEST_ALL_32
      ifu_idu.ready = '{default: 1};
`else
      for (int slot = 0; slot < `RAPT_DECODE_WIDTH; slot++)
      ifu_idu.ready[slot] = (slot < (cycles % 5));
`endif
      @(negedge clock);
    end
    checking = 0;
  endtask
  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_bpu.ras_full = 1'b0;
    ifu_bpu.taken=0;
    ifu_bpu.npc=0;
    ifu_bpu.aux_taken=0;
    ifu_idu.ready='{default:0};
    ifu_idu.resteer=0;
    ifu_idu.resteer_pc=0;
    recovery.pending=0;
    recovery.redirect_valid=0;
    recovery.target=0;
    l1i_bus.rvalid=0;
    l1i_bus.rdata=0;
    l1i_bus.ptw_rerr=0;
    l1i_bus.ptw_rvalid=0;
    l1i_bus.rerr=0;
    repeat (4) @(negedge clock);
    reset = 0;
`ifdef RAPT_TEST_ALL_32
    segment('h80000000, 0);
    if (wide_packets == 0 || fullword < 120)
      $fatal(
          1,
          "no 4x32 cache-hit packet wide=%0d fullword=%0d n3=%0d fetched=%0d",
          wide_packets,
          fullword,
          n3_responses,
          four_fetched
      );
`else
    for (int n = 0; n < 9; n++)
    segment('h80000000 + n * 4096 + (n % 3 == 0 ? 2 : n % 3 == 1 ? 62 : 4090), n % 3);
    if (compressed == 0 || fullword == 0) $fatal(1, "missing instruction length coverage");
`endif
`ifdef RAPT_TEST_ALL_32
    $display("PASS: IFU/L1I 4x32 RV%0d delivered=%0d wide_packets=%0d", XLEN, delivered,
             wide_packets);
`else
    $display("PASS: IFU/L1I stream RV%0d segments=9 delivered=%0d compressed=%0d fullword=%0d",
             XLEN, delivered, compressed, fullword);
`endif
    $finish;
  end
  initial begin
    #2000000;
    $fatal(1, "IFU/L1I progress timeout");
  end
endmodule

// ---- tb_ifu_response_stage ----
// An address-driven cache/predictor model checks the visible instruction stream,
// including speculative packet-boundary corrections. It never derives the
// expected stream from IFU state or the currently requested cache address.
module tb_ifu_response_stage;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Width = rapt_pkg::DecodeWidth;
  initial begin
    assert ($bits(dut.held_count) == $clog2(Width + 1))
    else $fatal(1, "IFU count shape");
  end
  localparam logic [XLEN-1:0] Base = XLEN'('h80000000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  ifu_bpu_if ifu_bpu ();
  ifu_l1i_if ifu_l1i ();
  ifu_idu_if ifu_idu ();
  rapt_recovery_if recovery ();
  logic hazard, response_pending, io_authorized;
  rapt_ifu dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_bpu,
      .ifu_l1i,
      .ifu_idu,
      .ifu_hazard(hazard),
      .response_pending_o(response_pending)
  );
  rapt_ifetch_io_guard io_guard (
      .clock,
      .reset,
      .owner_pc(ifu_l1i.pc),
      .frontier_pc(Base),
      .frontier_advance(1'b0),
      .blocked(ifu_l1i.cancel),
      .pipeline_empty(!response_pending && !ifu_idu.valid[0]),
      .memory_idle(1'b1),
      .io_start(1'b0),
      .authorized(io_authorized)
  );
  `include "tb_core_bcast_defaults.svh"

  int phase = 0, cycles = 0, delivered = 0, branches = 0, histories = 0;
  int queue_full_cycles = 0, push_pop_cycles = 0, killed_queued_cycles = 0;
  logic checking = 0, cache_enabled = 1;
  logic force_self_prediction = 0;
  logic late_aux_taken = 0;
  logic ras_full = 0;
  logic [XLEN-1:0] expected_pc, fault_tval, fault_cause;
  logic [31:0] rng = 32'hf38a915c;
  function automatic logic [31:0] random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  function automatic logic [31:0] loop_branch();
    logic [12:0] immediate;
    immediate = -13'(2 * (Width - 1));
    return {
      immediate[12], immediate[10:5], 5'd0, 5'd0, 3'b000, immediate[4:1], immediate[11], 7'b1100011
    };
  endfunction
  function automatic logic [15:0] half_at(input logic [XLEN-1:0] pc);
    if (phase == 10) begin
      if (pc == Base + XLEN'(2 * Width)) return 16'h00ef;  // JAL x1,+4.
      if (pc == Base + XLEN'(2 * Width + 2)) return 16'h0040;
      return 16'h0001;
    end
    if (phase == 8) begin
      if (pc == Base) return 16'h0063;  // BEQ zero,zero,0.
      if (pc == Base + 2) return 16'h0000;
      return 16'h0001;
    end
    if (phase == 9) return (pc - Base) % XLEN'(2 * Width) == 0 ? 16'he009 : 16'h0001;
    if (phase inside {6, 7}) begin
      if (pc == Base + XLEN'(2 * (Width - 1))) return 16'(loop_branch());
      if (pc == Base + XLEN'(2 * Width)) return 16'(loop_branch() >> 16);
      return 16'h0001;
    end
    if (phase == 0) return 16'h0001;
    if (phase == 5) return (pc - Base) % XLEN'(2 * Width) == 0 ? 16'he009 : 16'h0001;
    if (phase == 4) return pc == Base + XLEN'(4 * Width - 2) ? 16'hc419 : 16'h0001;
    if (phase == 3) begin
      case (int'(pc - Base))
        'h02: return 16'hc419; // C.BEQZ s0,+14, predicted taken.
        'h12: return 16'he009; // C.BNEZ s0,+2, predicted not taken.
        'h14: return 16'hb7f5; // C.J -20.
        default: return 16'h0001;
      endcase
    end
    // C.NOP; ADDI; C.NOP; C.NOP; BEQ +22 (taken) ...
    // BEQ +32 (taken) ... ADDI; BEQ +16 (not taken); JAL -72.
    case (int'(pc - Base))
      'h02: return 16'h0093;
      'h04: return 16'h0050;
      'h0a: return 16'h0b63;
      'h0c: return 16'h0000;
      'h20: return 16'h0063;
      'h22: return 16'h0200;
      'h40: return 16'h0093;
      'h42: return 16'h0070;
      'h44: return 16'h0863;
      'h46: return 16'h0000;
      'h48: return 16'hf06f;
      'h4a: return 16'hfb9f;
      default: return 16'h0001;
    endcase
  endfunction
  function automatic logic [31:0] word_at(input logic [XLEN-1:0] pc);
    return {half_at(pc + 2), half_at(pc)};
  endfunction
  function automatic logic predicted_taken(input logic [XLEN-1:0] pc);
    return (phase == 8 && pc == Base)
        || (phase == 6 && pc == Base + XLEN'(2 * (Width - 1)))
        || (phase == 1 && (pc == Base+'ha || pc == Base+'h20 || pc == Base+'h48))
        || (phase == 3 && (pc == Base+2 || pc == Base+'h14))
        || (phase == 4 && pc == Base + XLEN'(4 * Width - 2) && late_aux_taken);
  endfunction
  function automatic logic [XLEN-1:0] following(input logic [XLEN-1:0] pc);
    logic [15:0] first_half;
    first_half = half_at(pc);
    if (phase == 8 && pc == Base) return Base;
    if (phase == 6 && pc == Base + XLEN'(2 * (Width - 1))) return Base;
    if (phase == 4 && pc == Base + XLEN'(4 * Width - 2) && late_aux_taken)
      return Base + XLEN'(4 * Width + 12);
    if (phase == 1) begin
      if (pc == Base + 'ha) return Base + 'h20;
      if (pc == Base + 'h20) return Base + 'h40;
      if (pc == Base + 'h48) return Base;
    end
    if (phase == 3) begin
      if (pc == Base + 2) return Base + 'h10;
      if (pc == Base + 'h14) return Base;
    end
    return pc + (first_half[1:0] == 2'b11 ? XLEN'(4) : XLEN'(2));
  endfunction

  always_comb begin
    ifu_l1i.inst_n0 = word_at(ifu_l1i.pc);
    ifu_l1i.inst_n1 = word_at({ifu_l1i.pc[XLEN-1:2], 2'b00} + 4);
    ifu_l1i.inst_n2 = word_at({ifu_l1i.pc[XLEN-1:2], 2'b00} + 8);
`ifdef RAPT_FETCH_WIDE
    ifu_l1i.inst_n3 = word_at({ifu_l1i.pc[XLEN-1:2], 2'b00} + 12);
    ifu_l1i.inst_n4 = word_at({ifu_l1i.pc[XLEN-1:2], 2'b00} + 16);
    ifu_l1i.inst_n3_valid = !(phase inside {1,3}) || rng[4];
    ifu_l1i.inst_n4_valid = !(phase inside {1,3}) || rng[5];
`endif
    ifu_l1i.inst_n1_valid = !(phase inside {1,3}) || rng[2];
    ifu_l1i.inst_n2_valid = !(phase inside {1,3}) || rng[3];
    ifu_l1i.valid = cache_enabled && (!(phase inside {1,3}) || rng[1:0] != 0);
    ifu_l1i.trap = phase == 2;
    ifu_l1i.cause = fault_cause;
    ifu_l1i.tval = fault_tval;
    ifu_bpu.ras_full = ras_full;
    ifu_bpu.taken = phase == 8 ? 1'b0 : phase == 9 ? 1'b1
        : force_self_prediction || predicted_taken(dut.pc_ifu);
    ifu_bpu.npc = phase == 9 ? dut.pc_ifu
        : force_self_prediction ? Base : following(dut.pc_ifu);
    // Without a response register the IFU sends the block PC and position.
    ifu_bpu.request_aux_taken = predicted_taken(ifu_bpu.aux_pc
        + XLEN'(2 * (int'(ifu_bpu.request_aux_position) + 1)));
    ifu_bpu.aux_taken = ifu_bpu.aux_query && predicted_taken(`RAPT_FETCH_RESPONSE_STAGE
        ? ifu_bpu.aux_pc : ifu_bpu.aux_pc + XLEN'(2 * (int'(ifu_bpu.aux_position) + 1)));
  end
  always @(posedge clock) begin
    if (!reset) begin
      cycles++;
      if (`RAPT_FETCH_RESPONSE_STAGE) begin
        if (dut.response_count_q == 2) queue_full_cycles++;
        if (dut.capture_response && dut.pop_response) push_pop_cycles++;
        if (dut.response_kill_younger && dut.response_count_q == 2) killed_queued_cycles++;
      end
`ifdef RAPT_FETCH_LOOKAHEAD
      if (`RAPT_FETCH_RESPONSE_STAGE && ifu_bpu.aux_query) begin
        assert (ifu_bpu.aux_pc == dut.candidate_pc[dut.secondary_index])
        else $fatal(1, "registered auxiliary PC does not match the buffered branch PC");
      end
      // Positional TAGE reads can be active before a secondary branch exists.
      // Check the decoded branch address only when that direction is selected.
      if (!`RAPT_FETCH_RESPONSE_STAGE && ifu_bpu.aux_query && dut.secondary_query) begin
        assert (ifu_bpu.aux_pc + XLEN'(2 * (int'(ifu_bpu.aux_position) + 1))
            == dut.candidate_pc[dut.secondary_index])
        else $fatal(1, "selected auxiliary PC does not match the decoded branch PC");
      end
`endif
      if (checking) begin
        if (ifu_bpu.history_valid) histories++;
        for (int s = 0; s < Width; s++) begin
          if (ifu_idu.valid[s] && ifu_idu.ready[s]) begin
            assert (ifu_idu.slot[s].pc == expected_pc)
            else $fatal(1, "stream PC got=%h expected=%h", ifu_idu.slot[s].pc, expected_pc);
            assert (ifu_idu.slot[s].inst[15:0] == half_at(
                expected_pc
            ) && (ifu_idu.slot[s].inst[1:0] != 2'b11 || ifu_idu.slot[s].inst == word_at(
                expected_pc
            )))
            else $fatal(1, "response data mixed with a different request");
            assert (!ifu_idu.slot[s].trap && ifu_idu.slot[s].pnpc == following(expected_pc))
            else
              $fatal(
                  1,
                  "response prediction/exception identity mismatch pc=%h pnpc=%h",
                  expected_pc,
                  ifu_idu.slot[s].pnpc
              );
            if ((phase == 1 && (expected_pc == Base+'ha || expected_pc == Base+'h20 || expected_pc == Base+'h44))
                || (phase == 3 && (expected_pc == Base+2 || expected_pc == Base+'h12))) begin
              assert (ifu_idu.slot[s].predicted_taken == predicted_taken(expected_pc))
              else $fatal(1, "primary/auxiliary direction mismatch");
              branches++;
            end
            expected_pc = following(expected_pc);
            delivered++;
          end
        end
      end
    end
  end
  task automatic tick;
    @(posedge clock);
    #1;
  endtask
  task automatic redirect;
    checking = 0;
    cmu_bcast.flush_pipe = 1;
    cmu_bcast.cpc = Base;
    tick();
    cmu_bcast.flush_pipe = 0;
    expected_pc = Base;
  endtask
  initial begin
    init_cmu_bcast_defaults();
    recovery.pending = 0;
    recovery.redirect_valid = 0;
    recovery.preserve_fetch = 0;
    recovery.taken = 0;
    recovery.target = Base;
    ifu_idu.resteer = 0;
    ifu_idu.resteer_pc = Base;
    ifu_idu.ready = '{default: 1};
    fault_tval = 0;
    fault_cause = 0;
    repeat (3) tick();
    reset = 0;
    redirect();
    checking = 1;
    repeat (8) tick();
    begin
      automatic int before_count = delivered;
      repeat (64) tick();
      assert (delivered - before_count == 64 * Width)
      else $fatal(1, "response stage introduced sequential packet bubbles");
      $display("COVER: steady hits delivered=%0d in 64 cycles width=%0d", delivered - before_count,
               Width);
    end

    // A full fetch RAS allows the older non-calls to drain and holds the call.
    phase = 10;
    ras_full = 1;
    redirect();
    checking = 1;
    begin
      automatic int before_count = delivered;
      repeat (10) begin
        tick();
        assert (!ifu_bpu.ras_push)
        else $fatal(1, "call overwrote an unconfirmed fetch slot");
      end
      assert (delivered == before_count + Width && expected_pc == Base + XLEN'(2 * Width))
      else $fatal(1, "full RAS dropped a call or blocked older instructions");
      ras_full = 0;
      #1;
      assert (ifu_bpu.ras_push && ifu_bpu.ras_push_addr == expected_pc + 4)
      else $fatal(1, "held call did not claim the released fetch slot");
      repeat (4) tick();
      assert (delivered > before_count + Width)
      else $fatal(1, "held call never reached decode");
    end

    // One not-taken conditional at the beginning of every packet must not
    // force a response correction just to fetch the rest of its fallthrough.
    phase = 5;
    redirect();
    checking = 1;
    repeat (8) tick();
    begin
      automatic int before_count = delivered;
      automatic int before_history = histories;
      repeat (64) tick();
      $display("COVER: not-taken prefix delivered=%0d histories=%0d in 64 cycles width=%0d",
               delivered - before_count, histories - before_history, Width);
      assert (delivered - before_count == 64 * Width && histories - before_history == 64)
      else $fatal(1, "not-taken packet boundary inserted correction bubbles");
    end

    // A repeated taken branch at the end of a packet should sustain one
    // packet per cycle once its successor hint is warm. The stream checker
    // independently checks every PC, instruction and predicted successor.
    phase = 6;
    redirect();
    checking = 1;
    repeat (16) tick();
    begin
      automatic int before_count = delivered;
      automatic int before_history = histories;
      repeat (64) tick();
      $display("COVER: taken suffix delivered=%0d histories=%0d in 64 cycles width=%0d",
               delivered - before_count, histories - before_history, Width);
      assert (delivered - before_count == 64 * Width && histories - before_history == 64)
      else $fatal(1, "taken suffix lost steady packet throughput");
    end
    // Preserve the trained hint across a redirect but reverse the direction.
    // The stale target must be corrected before it can reach the output.
    phase = 7;
    redirect();
    checking = 1;
    repeat (32) tick();
    assert (expected_pc > Base + XLEN'(32 * Width))
    else $fatal(1, "stale successor did not recover to the fallthrough stream");

`ifdef RAPT_BPU_DIRP_TAGE
`ifdef RAPT_FETCH_LOOKAHEAD
    if (`RAPT_FETCH_RESPONSE_STAGE) begin
      // The early primary result belongs to an older history position. The
      // registered response must use the fresh head-history query instead.
      phase = 8;
      cmu_bcast.fence_i = 1;
      redirect();
      cmu_bcast.fence_i = 0;
      checking = 1;
      repeat (16) tick();
      begin
        automatic int before_count = delivered;
        automatic int before_history = histories;
        repeat (64) tick();
        assert (delivered - before_count == 64 && histories - before_history == 64)
        else $fatal(1, "first conditional did not use refreshed head history");
        $display("COVER: stale not-taken primary refreshed for 64 taken branches");
      end
      phase = 9;
      cmu_bcast.fence_i = 1;
      redirect();
      cmu_bcast.fence_i = 0;
      checking = 1;
      repeat (64) tick();
      assert (expected_pc > Base + XLEN'(32 * Width))
      else $fatal(1, "stale taken primary prevented fresh fallthrough");
      $display("COVER: stale taken primary refreshed to fallthrough");
    end
`endif
`endif
    phase = 1;
    redirect();
    checking = 1;
    branches = 0;
    histories = 0;
    for (int c = 0; c < 3000; c++) begin
      automatic int ready_count = int'(random_word() % (Width + 1));
      for (int s = 0; s < Width; s++) ifu_idu.ready[s] = s < ready_count;
      tick();
    end
    cache_enabled = 0;
    ifu_idu.ready = '{default: 1};
    repeat (8) tick();
    assert (branches > 100 && histories == branches)
    else $fatal(1, "conditional history missing, duplicated or appended for a discarded response");
    $display("COVER: random backpressure/cache availability branches=%0d history=%0d", branches,
             histories);

    phase = 3;
    redirect();
    cache_enabled = 1;
    checking = 1;
    branches = 0;
    histories = 0;
    for (int c = 0; c < 1000; c++) begin
      automatic int ready_count = int'(random_word() % (Width + 1));
      for (int s = 0; s < Width; s++) ifu_idu.ready[s] = s < ready_count;
      tick();
    end
    cache_enabled = 0;
    ifu_idu.ready = '{default: 1};
    repeat (8) tick();
    assert (branches > 100 && histories == branches)
    else $fatal(1, "compressed branch history missing or duplicated");
    $display("COVER: compressed branches=%0d history=%0d", branches, histories);

    // While the held packet stalls, fill the queue behind a not-taken auxiliary
    // branch in its head. Change that direction only after the younger packet
    // is resident: correction must cancel it without relying on downstream ready.
    if (`RAPT_FETCH_RESPONSE_STAGE && Width > 1) begin
      phase = 4;
      // This fixture replaces the instruction image and needs a cold successor
      // table for its exact queue-fill schedule. Stale hints are exercised
      // separately above without FENCE.I.
      cmu_bcast.fence_i = 1;
      redirect();
      cmu_bcast.fence_i = 0;
      cache_enabled = 1;
      ifu_idu.ready = '{default: 0};
      repeat (6) tick();
      assert (dut.response_count_q == 2 && dut.response_q.pc == Base + XLEN'(2 * Width))
      else $fatal(1, "late direction scenario did not fill both queue entries");
      late_aux_taken = 1;
      #1;
      assert (ifu_l1i.cancel && !ifu_l1i.consumed && !dut.recv_ready)
      else $fatal(1, "stalled head correction depended on downstream ready");
      tick();
      checking = 1;
      expected_pc = Base;
      ifu_idu.ready = '{default: 1};
      repeat (20) tick();
      checking = 0;
      late_aux_taken = 0;
    end

    // Fill both the held packet and response slot, then cancel at the same PC.
    // With the cache silent, no old packet may survive the redirect. Fresh
    // responses at the same PC may refill while decode remains fenced.
    cache_enabled = 1;
    phase = 0;
    cmu_bcast.fence_i = 1;
    redirect();
    cmu_bcast.fence_i = 0;
    ifu_idu.ready = '{default: 0};
    repeat (3) tick();
    if (`RAPT_FETCH_RESPONSE_STAGE)
      assert (dut.response_count_q == 2 && dut.held_count != 0)
      else $fatal(1, "response backpressure scenario was not reached");
    cache_enabled = 0;
    recovery.pending = 1;
    recovery.redirect_valid = 1;
    recovery.target = Base;
    tick();
    recovery.redirect_valid = 0;
    repeat (8) begin
      assert (!ifu_l1i.consumed && !ifu_idu.valid[0] && !ifu_bpu.history_valid)
      else $fatal(1, "same-PC recovery leaked a buffered response");
      tick();
    end
    phase = 5;
    cache_enabled = 1;
    repeat (8) tick();
    assert (ifu_idu.valid[0] && ifu_idu.slot[0].pc == Base && ifu_idu.slot[0].inst[15:0] == half_at(
        Base
    ) && ifu_l1i.pc > Base)
    else $fatal(1, "pending recovery did not refill with the fresh same-PC response");
    recovery.pending = 0;
    expected_pc = Base;
    checking = 1;
    ifu_idu.ready = '{default: 1};
    repeat (20) tick();

    // The request PC can equal the retirement frontier while an older dynamic
    // instance of that PC is buffered. PC equality alone cannot authorize IO.
    phase = 0;
    redirect();
    force_self_prediction = 1;
    ifu_idu.ready = '{default: 0};
    tick();
    assert (ifu_l1i.pc == Base && !io_authorized)
    else $fatal(1, "IO fetch bypassed an older same-PC frontend packet");
    if (`RAPT_FETCH_RESPONSE_STAGE)
      assert (response_pending && !ifu_idu.valid[0])
      else $fatal(1, "IO authorization test did not isolate the response boundary");
    force_self_prediction = 0;

    // A fault response owns its PC, cause and tval even when live cache signals
    // change before the packing edge and while the downstream stream is held.
    phase = 2;
    redirect();
    ifu_idu.ready = '{default: 0};
    fault_tval = Base + 2;
    fault_cause = 1;
    tick();
    cache_enabled = 0;
    fault_tval = Base + 'h100;
    fault_cause = 12;
    if (`RAPT_FETCH_RESPONSE_STAGE) tick();
    repeat (8) begin
      assert (ifu_idu.valid[0] && ifu_idu.slot[0].trap
          && ifu_idu.slot[0].pc == Base && ifu_idu.slot[0].fetch_tval_plus2
          && ifu_idu.slot[0].cause == 1 && hazard)
      else $fatal(1, "fault response metadata changed under backpressure");
      tick();
    end
    if (`RAPT_FETCH_RESPONSE_STAGE) begin
      assert (queue_full_cycles > 0 && push_pop_cycles > 100 && (Width == 1 || killed_queued_cycles > 0))
      else $fatal(1, "missing FIFO full/throughput/queued correction coverage");
      $display("COVER: FIFO full=%0d push_pop=%0d killed_queued=%0d", queue_full_cycles,
               push_pop_cycles, killed_queued_cycles);
    end
    $display("PASS: IFU response boundary XLEN=%0d width=%0d stage=%0d delivered=%0d", XLEN, Width,
             `RAPT_FETCH_RESPONSE_STAGE, delivered);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "response-stage test timeout");
  end
endmodule

// ---- tb_frontend_delayed_correction ----
// Feed explicit predicted packets through the real FQU/IDU. The IFU observes
// the same redirect and a controllable cache response, including a miss. This
// permits a bad prediction in every decode slot without relying on BTB aliases.
module tb_frontend_delayed_correction;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Width = rapt_pkg::DecodeWidth;
  localparam logic [XLEN-1:0] Base = XLEN'('h80001000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rapt_recovery_if recovery ();
  ifu_idu_if source ();
  ifu_idu_if fqu_idu ();
  ifu_idu_if ifu_output ();
  ifu_l1i_if ifu_l1i ();
  ifu_bpu_if ifu_bpu ();
  idu_bpu_if idu_bpu ();
  idu_rnu_if idu_rnu ();
  rapt_fqu fqu (
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_in(source),
      .idu_out(fqu_idu)
  );
  rapt_idu idu (
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .recovery,
      .ifu_idu(fqu_idu),
      .idu_rnu,
      .idu_bpu
  );
  rapt_ifu #(
      .WholePacket(1'b1)
  ) ifu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .recovery,
      .ifu_bpu,
      .ifu_l1i,
      .ifu_idu(ifu_output),
      .ifu_hazard(),
      .response_pending_o()
  );
  rapt_bpu #(
      .SharedDecodeTarget(1'b1)
  ) bpu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cmu_bcast,
      .ifu_bpu,
      .idu_bpu,
      .decode_target_q(fqu_idu.resteer_pc[XLEN-1:1]),
      .execute_recover(1'b0),
      .preserve_fetch(recovery.preserve_fetch),
      .execute_ghr('0),
      .execute_phr('0),
      .execute_ras_ckpt('0),
      .snapshot_ghr(),
      .snapshot_phr(),
      .snapshot_ras_ckpt()
  );
  assign ifu_output.resteer = source.resteer;
  assign ifu_output.resteer_pc = source.resteer_pc;
  assign ifu_output.ready = '{default: 1'b0};
  `include "tb_core_bcast_defaults.svh"
  task automatic tick;
    @(posedge clock);
    #1;
  endtask
  task automatic check(input bit condition, input string message);
    if (!condition) $fatal(1, "%s", message);
  endtask
  task automatic clear;
    reset = 1;
    source.valid = '{default: 1'b0};
    source.slot = '{default: '0};
    idu_rnu.ready = '{default: 1'b0};
    init_cmu_bcast_defaults();
    repeat (3) tick();
    reset = 0;
    tick();
  endtask
  task automatic packet(input int position, input logic [31:0] inst, input logic [XLEN-1:0] pc,
                        prediction);
    for (int s = 0; s < Width; s++) begin
      source.slot[s] = '0;
      source.slot[s].pc = pc - XLEN'(4 * (position - s));
      source.slot[s].inst = s == position ? inst : 32'h00000013;
      source.slot[s].pnpc = s == position ? prediction : source.slot[s].pc + XLEN'(4);
      source.valid[s] = s <= position;
    end
    #1;
    check(source.ready[position], "packet source blocked");
    tick();
    source.valid = '{default: 1'b0};
    tick();
    check(idu.count == position + 1, "IDU packet did not arrive");
    // Younger packets must be killed, including those queued during the extra
    // correction cycle. Their destination register marks any accidental escape.
    source.slot[0].pc = Base + XLEN'('h400);
    source.slot[0].inst = 32'h00100f93;
    source.slot[0].pnpc = source.slot[0].pc + XLEN'(4);
    source.valid[0] = 1;
    tick();
    source.valid[0] = 0;
  endtask
  task automatic correct(input logic [XLEN-1:0] target, input bit flush_collision = 0);
    logic [XLEN-1:0] query_before;
    query_before = ifu_bpu.nextpc;
    idu_rnu.ready = '{default: 1'b1};
    #1;
    check(ifu_bpu.nextpc == query_before && ifu_bpu.pc_update,
          "raw decode correction changed the predictor request");
    check(idu.redirect && !source.resteer, "correction was not registered");
    check(!ifu.redirect_event, "decode correction reached IFU before its register");
    tick();
    check(source.resteer && source.resteer_pc == target, "registered correction target");
    check(!idu_rnu.valid[0] && !fqu_idu.valid[0], "younger work was not killed during correction");
    check(idu_bpu.history_recover, "decode history was not aligned with delayed redirect");
    if (flush_collision) begin
      cmu_bcast.flush_pipe = 1;
      cmu_bcast.cpc = Base + XLEN'('h800);
      #1;
    end
    tick();
    check(ifu.pc_ifu == (flush_collision ? Base + XLEN'('h800) : target),
          "IFU redirect priority/target");
    check(fqu.pmu_count == 0 && idu.count == 0, "wrong-path queue survived correction");
    cmu_bcast.flush_pipe = 0;
    repeat (3) begin
      tick();
      check(!idu_rnu.valid[0], "wrong-path instruction escaped after correction");
    end
  endtask
  initial begin
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 0);
    recovery.pending = 0;
    recovery.redirect_valid = 0;
    recovery.preserve_fetch = 0;
    recovery.target = 0;
    ifu_l1i.valid = 0;
    ifu_l1i.inst_n0 = 32'h00010001;
    ifu_l1i.inst_n1 = 32'h00010001;
    ifu_l1i.inst_n2 = 32'h00010001;
    ifu_l1i.inst_n1_valid = 1;
    ifu_l1i.inst_n2_valid = 1;
`ifdef RAPT_FETCH_WIDE
    ifu_l1i.inst_n3 = 32'h00010001;
    ifu_l1i.inst_n4 = 32'h00010001;
    ifu_l1i.inst_n3_valid = 1;
    ifu_l1i.inst_n4_valid = 1;
`endif
    ifu_l1i.trap = 0;
    ifu_l1i.cause = 0;
    ifu_l1i.tval = 0;
    for (int s = 0; s < Width; s++) begin
      clear();
      // JAL x0,+16, including a word straddling a four-byte boundary.
      packet(s, 32'h0100006f, Base + XLEN'(2), Base + XLEN'(6));
      correct(Base + XLEN'(18));
    end
    clear();
    packet(0, 32'h0000a001, Base, Base + XLEN'(2));
    correct(Base);
    clear();
    packet(0, 32'h010000ef, Base, Base + XLEN'(4));  // JAL ra,+16
    correct(Base + XLEN'(16));
    check(idu_bpu.ras_valid && idu_bpu.ras_addr == Base + XLEN'(4), "call push lost");
    idu_rnu.ready = '{default: 1'b0};
    packet(0, 32'h00008067, Base + XLEN'(16), Base + XLEN'(20));  // JALR x0,ra,0
    correct(Base + XLEN'(4));
    check(!idu_bpu.ras_valid, "return pop was lost or repeated");
    clear();
    ifu_l1i.valid = 1;
    packet(Width - 1, 32'h0100006f, Base, Base + XLEN'(4));
    correct(Base + XLEN'(16), 1);
    $display(
        "PASS: delayed correction RV%0d width=%0d, J/JAL/return, compressed/straddle, miss, flush, RAS and younger kill",
        XLEN, Width);
    $finish;
  end
endmodule

// ---- tb_frontend_recovery ----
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
      .WholePacket(1'b1),
      .XLEN(XLEN)
  ) ifu (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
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
    ifu_bpu.ras_full = 1'b0;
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
    // As soon as IFU presents the first registered target packet, IDU captures
    // it on this edge even with a blocked backend.
    for (int wait_cycles = 0; !ifu_fqu.valid[0] && wait_cycles < 6; wait_cycles++) tick();
    assert (fqu.pmu_count == 0 && fqu_idu.valid[0] && fqu_idu.ready[0])
    else $fatal(1, "empty FQU did not forward the first recovery packet");
    tick();
    assert (idu_rnu.valid[0] && idu_rnu.slot[0].uop.pc == RecoveryTarget)
    else $fatal(1, "IDU missed the first recovery packet");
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

// ---- tb_stream_queue ----
`include "stream_queue_shadow.sv"

module stream_queue_case #(
    parameter int Depth = 7,
    InWidth = 3,
    OutWidth = 4,
    parameter bit ReclaimSameCycle = 1'b1
) (
    input  logic clock,
    output logic done
);
  logic reset = 1, flush = 0;
  typedef struct packed {
    logic [31:0] tag;
    logic [31:0] inverse_tag;
    logic [32:0] sequence_id;
  } payload_t;
  payload_t in_data[InWidth], out_data[OutWidth], shadow_data[OutWidth];
  logic in_valid[InWidth], in_ready[InWidth], out_valid[OutWidth], out_ready[OutWidth];
  logic shadow_ready[InWidth], shadow_valid[OutWidth];
  logic [$clog2(Depth+1)-1:0] occupancy;
  logic [$clog2(Depth+1)-1:0] shadow_occupancy;
  payload_t model[$], expected;
  int unsigned sequence_id = 1;
  logic [31:0] random_state = 32'h51a7c001;
  int pushes, pops, simultaneous = 0, full_seen = 0, flush_seen = 0;
  rapt_stream_queue #(
      .ItemT(payload_t),
      .Depth(Depth),
      .InWidth(InWidth),
      .OutWidth(OutWidth),
      .ReclaimSameCycle(ReclaimSameCycle)
  ) dut (
      .*
  );
  stream_queue_shadow #(
      .ItemT(payload_t),
      .Depth(Depth),
      .InWidth(InWidth),
      .OutWidth(OutWidth),
      .ReclaimSameCycle(ReclaimSameCycle)
  ) shadow (
      .clock,
      .reset,
      .flush,
      .in_data,
      .in_valid,
      .in_ready(shadow_ready),
      .out_data(shadow_data),
      .out_valid(shadow_valid),
      .out_ready,
      .occupancy(shadow_occupancy)
  );
  // Check settled outputs on both sides of the accepting edge. The first
  // post-edge check catches empty-queue enqueue visibility without a bypass.
  always @(posedge clock or negedge clock) begin
    #1;
    `RAPT_SVA_IMM(STREAM_SHADOW_OCCUPANCY, occupancy == shadow_occupancy)
    for (int s = 0; s < InWidth; s++) begin
      `RAPT_SVA_IMM(STREAM_SHADOW_READY, in_ready[s] == shadow_ready[s])
    end
    for (int s = 0; s < OutWidth; s++) begin
      `RAPT_SVA_IMM(STREAM_SHADOW_VALID, out_valid[s] == shadow_valid[s])
      if (out_valid[s]) begin
        `RAPT_SVA_IMM(STREAM_SHADOW_PAYLOAD, out_data[s] == shadow_data[s])
      end
    end
  end
  initial begin
    done = 0;
    void'($value$plusargs("SEED=%d", random_state));
    // Exhaust the legal arithmetic domain independently of traffic reachability.
    // Include amount == Depth: truncating an increment before adding is wrong
    // for non-power-of-two depths and must not replace bounded wrapping.
    for (int ptr = 0; ptr < Depth; ptr++) begin
      for (int amount = 0; amount <= Depth; amount++) begin
        assert (dut.advance(ptr, amount) == (ptr + amount) % Depth)
        else $fatal(1, "bounded wrap mismatch Depth=%0d ptr=%0d amount=%0d", Depth, ptr, amount);
      end
    end
    in_valid = '{default: 0};
    out_ready = '{default: 0};
    in_data = '{default: 0};
    repeat (3) @(negedge clock);
    reset = 0;
    for (int cycle = 0; cycle < 2000; cycle++) begin
      random_state = {
        random_state[30:0], random_state[31] ^ random_state[21] ^ random_state[1] ^ random_state[0]
      };
      flush = cycle % 97 == 96 || cycle == 997;
      reset = cycle % 211 == 210 || cycle == 997;
      for (int s = 0; s < InWidth; s++) begin
        in_valid[s] = s < int'(random_state[7:0]) % (InWidth + 1);
        in_data[s]  = {random_state, ~random_state, 33'(sequence_id + s)};
      end
      for (int s = 0; s < OutWidth; s++)
      out_ready[s] = s < int'(random_state[15:8]) % (OutWidth + 1);
      // Force full occupancy, stalled outputs, then repeated full reclaim.
      // In the Depth-wide case this advances both pointers by exactly Depth.
      if (cycle < 2 * Depth + 16) begin
        in_valid = '{default: 1};
        out_ready = '{default: 1};
        if (cycle < Depth + 2) out_ready = '{default: 0};
      end
      @(posedge clock);
      assert (int'(occupancy) == model.size())
      else $fatal(1, "occupancy mismatch");
      for (int s = 0; s < OutWidth; s++) begin
        assert (out_valid[s] == (!flush && !reset && s < model.size()))
        else $fatal(1, "output validity mismatch");
        if (out_valid[s]) begin
          assert (out_data[s] == model[s])
          else $fatal(1, "visible data mismatch, including stalled output");
        end
      end
      if (int'(occupancy) == Depth) full_seen++;
      pushes = 0;
      pops   = 0;
      for (int s = 0; s < OutWidth; s++)
      if (!flush && !reset && s < model.size() && out_ready[s]) pops++;
      for (int s = 0; s < InWidth; s++) begin
        assert (in_ready[s] ==
                (!flush && !reset && s < Depth - model.size() + (ReclaimSameCycle ? pops : 0)))
        else $fatal(1, "input capacity/full reclaim mismatch");
      end
      pops = 0;
      if (flush || reset) begin
        foreach (in_ready[s])
        assert (!in_ready[s])
        else $fatal(1, "flush accepted input");
        model.delete();
        flush_seen++;
      end else begin
        for (int s = 0; s < OutWidth; s++)
        if (out_valid[s] && out_ready[s]) begin
          assert (model.size() != 0)
          else $fatal(1, "underflow");
          expected = model.pop_front();
          assert (out_data[s] == expected)
          else $fatal(1, "stream lost/duplicated/reordered");
          pops++;
        end
        for (int s = 0; s < InWidth; s++)
        if (in_valid[s] && in_ready[s]) begin
          model.push_back(in_data[s]);
          pushes++;
        end
      end
      sequence_id += pushes;
      if (pushes != 0 && pops != 0) simultaneous++;
      @(negedge clock);
    end
    assert (full_seen > 0 && simultaneous > 0 && flush_seen > 0)
    else $fatal(1, "coverage missing");
    flush = 1;
    in_valid = '{default: 0};
    out_ready = '{default: 0};
    @(negedge clock);
    assert (occupancy == 0)
    else $fatal(1, "flush failed");
    done = 1;
  end
endmodule

module tb_stream_queue #(
    parameter int SweepDepth = 0
);
  logic clock = 0;
  always #5 clock = ~clock;
  logic [10:0] done;
  wire [29:0] bank_done;
  wire sweep_done;
  if (SweepDepth > 0) begin : g_sweep
    wire [SweepDepth-1:0] depth_done;
    for (genvar d = 1; d <= SweepDepth; d++) begin : g_depth
      wire [d*d-1:0] case_done;
      for (genvar i = 1; i <= d; i++) begin : g_input
        for (genvar o = 1; o <= d; o++) begin : g_output
          stream_queue_case #(
              .Depth(d),
              .InWidth(i),
              .OutWidth(o)
          ) dut_case (
              .clock(clock),
              .done(case_done[(i-1)*d+o-1])
          );
        end
      end
      assign depth_done[d-1] = &case_done;
    end
    assign sweep_done = &depth_done;
  end else begin : g_no_sweep
    assign sweep_done = 1'b1;
  end
  // Widths 1..4 and 8: power-of-two, divisible non-power-of-two and
  // incompatible geometries, under both reclaim contracts. Width three /
  // depth eight is the default-w3 RNQ; width eight / depth sixteen is w8.
  for (genvar w = 0; w < 5; w++) begin : g_bank_width
    localparam int Width = w == 4 ? 8 : w + 1;
    for (genvar d = 0; d < 3; d++) begin : g_bank_depth
      localparam int Entries = d == 0 ? 2 * Width : d == 1 ? 8 * Width : 2 * Width + 2;
      for (genvar r = 0; r < 2; r++) begin : g_reclaim
        stream_queue_case #(
            .Depth(Entries),
            .InWidth(Width),
            .OutWidth(Width),
            .ReclaimSameCycle(r == 1)
        ) banked (
            .clock,
            .done(bank_done[6*w+2*d+r])
        );
      end
    end
  end
  stream_queue_case #(
      .Depth(7),
      .InWidth(7),
      .OutWidth(7)
  ) full_width (
      .clock(clock),
      .done(done[5])
  );
  stream_queue_case #(
      .Depth(1),
      .InWidth(1),
      .OutWidth(1)
  ) one (
      clock,
      done[0]
  );
  stream_queue_case #(
      .Depth(7),
      .InWidth(3),
      .OutWidth(4)
  ) expand (
      clock,
      done[1]
  );
  stream_queue_case #(
      .Depth(7),
      .InWidth(4),
      .OutWidth(1)
  ) contract (
      clock,
      done[2]
  );
  stream_queue_case #(
      .Depth(9),
      .InWidth(2),
      .OutWidth(3)
  ) odd (
      clock,
      done[3]
  );
  stream_queue_case #(
      .Depth(8),
      .InWidth(4),
      .OutWidth(4)
  ) wide (
      clock,
      done[4]
  );
  stream_queue_case #(
      .Depth(8),
      .InWidth(4),
      .OutWidth(4),
      .ReclaimSameCycle(1'b0)
  ) wide_registered_capacity (
      clock,
      done[6]
  );
  // FP arithmetic pipelines use non-power-of-two credit queues. Exercise
  // both capacity contracts with the single-reader/single-writer storage.
  for (genvar i = 0; i < 4; i++) begin : g_single_lane
    stream_queue_case #(
        .Depth(i < 2 ? 6 : 12),
        .InWidth(1),
        .OutWidth(1),
        .ReclaimSameCycle((i % 2) == 0)
    ) single_lane (
        .clock,
        .done(done[7+i])
    );
  end
  initial begin
    wait ((&done) && (&bank_done) && sweep_done);
    $display("PASS: randomized stream widths, wrap, full reclaim and flush");
    $finish;
  end
  initial begin
    #30000;
    $fatal(1, "timeout");
  end
endmodule
