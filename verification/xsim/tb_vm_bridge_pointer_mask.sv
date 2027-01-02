`include "rapt.svh"
`include "rapt_if.svh"

// Change the live CSR controls after acceptance and stall each byte transfer.
// A second-page fault must use the address computed with the original PMM.
module tb_vm_bridge_pointer_mask;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;

  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d (), scalar_l1d ();
  lsu_l1d_mmu_if exu_l1d (), scalar_mmu ();
  logic valid, store, ready, rsp_valid, fault, vec_resp;
  logic pair, more, rsp_ready, retry, irq_wait;
  logic [rapt_pkg::ROBIndexBits+rapt_pkg::CoreConfig.rob_generation_bits-1:0] tag;
  logic [127:0] rdata;
  logic [XLEN-1:0] base, cause, tval;
  rapt_pkg::issue_packet_t hmem_issue;
  rapt_pkg::completion_t hmem_completion;

  rapt_backend_vm_bridge #(
      .MemBits(128)
  ) dut (
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .scalar_l1d,
      .exu_l1d,
      .scalar_mmu,
      .vector_mem_valid(valid),
      .vector_mem_write(store),
      .vector_mem_probe(1'b0),
      .vector_mem_pair_more(more),
      .vector_mem_addr(base),
      .vector_mem_size(pair ? 3'd4 : 3'd3),
      .vector_mem_wdata('1),
      .vector_mem_tag(tag),
      .vector_mem_index('0),
      .vector_mem_field('0),
      .vector_mem_rsp_ready(rsp_ready),
      .vector_irq_wait(irq_wait),
      .vector_response_valid(vec_resp),
      .hmem_issue,
      .bridge_head_valid(1'b1),
      .head_tag('0),
      .sq_empty(1'b1),
      .writeback_done(1'b1),
      .hmem_completion_accepted(1'b1),
      .hmem_issue_ready(),
      .hmem_drain_request(),
      .hmem_response_valid(),
      .hmem_completion,
      .vm_active_o(),
      .vm_bridge_idle_o(),
      .vm_state_o(),
      .vm_gpaddr_o(),
      .vm_gptw_o(),
      .vector_mem_ready(ready),
      .vector_mem_rsp_valid(rsp_valid),
      .vector_mem_rsp_tag(),
      .vector_mem_rsp_index(),
      .vector_mem_rsp_field(),
      .vector_mem_rsp_probe(),
      .vector_mem_rdata(rdata),
      .vector_mem_retry(retry),
      .vector_mem_fault(fault),
      .vector_mem_nonidempotent(),
      .vector_mem_cause(cause),
      .vector_mem_tval(tval)
  );

  wire piece_valid = store ? exu_l1d.valid : lsu_l1d.rvalid;
  wire [XLEN-1:0] piece_addr = store ? exu_l1d.vaddr : lsu_l1d.raddr;
  assign exu_l1d.paddr = {52'h80000, exu_l1d.vaddr[11:0]};

  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  task automatic split_fault(input bit write, input bit guest);
    logic [XLEN-1:0] second, expected;
    base = guest ? 64'h0000_ffff_ffff_fffc : 64'h0000_7fff_ffff_fffc;
    second = guest ? '0 : 64'hffff_8000_0000_0000;
    store = write;
    csr_bcast.eff_data_guest = guest;
    csr_bcast.hgatp_en = guest;
    csr_bcast.hgatp_sv48 = guest;
    csr_bcast.satp_sv48 = !guest;
    csr_bcast.data_pmm = 2'b11;
    csr_bcast.data_pmm_sext = !guest;
    exu_l1d.cause = guest ? `RAPT_CAUSE_STORE_GUEST_PAGE_FAULT : `RAPT_CAUSE_STORE_PAGE_FAULT;
    lsu_l1d.cause = guest ? `RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT : `RAPT_CAUSE_LOAD_PAGE_FAULT;
    valid = 1;
    #1;
    check(ready, "bridge did not accept vector request");
    tick(1);
    valid = 0;
    csr_bcast.data_pmm = 0;
    csr_bcast.data_pmm_sext = guest;
    for (int b = 0; b <= 4; b++) begin
      expected = b == 4 ? second : base + XLEN'(b);
      for (int wait_cycle = 0; wait_cycle < 4 && !piece_valid; wait_cycle++) tick(1);
      repeat (2) begin
        check(piece_valid && piece_addr == expected, "wrong or unstable masked byte address");
        check(!lsu_l1d.wvalid && !rsp_valid, "split operation escaped preflight");
        tick(1);
      end
      exu_l1d.trap = store && b == 4;
      lsu_l1d.trap = !store && b == 4;
      exu_l1d.ready = store;
      lsu_l1d.rready = !store;
      tick(1);
      exu_l1d.ready = 0;
      lsu_l1d.rready = 0;
    end
    check(rsp_valid && fault && tval == second, "masked second-page tval lost");
    check(cause == (store ? exu_l1d.cause : lsu_l1d.cause), "wrong split fault cause");
    exu_l1d.trap = 0;
    lsu_l1d.trap = 0;
    tick(1);
  endtask

  // HLV.W and HSV.W end in a page with the given PBMT or a page fault. Faults
  // report this page. NC pages raise misaligned exceptions, which report the
  // address of the access.
  task automatic hmem_second_page(input bit write, input logic [1:0] pbmt, input bit page_fault);
    logic [5:0] expected;
    init_csr_bcast_defaults(`RAPT_PRIV_S, '0, 1'b1);
    csr_bcast.hgatp_en = 1;
    store = write;
    base = 64'h4000_1ffe;
    exu_l1d.cause = `RAPT_CAUSE_STORE_GUEST_PAGE_FAULT;
    lsu_l1d.cause = `RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT;
    expected = page_fault ? 6'(`RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT)
        : pbmt == 2 ? 6'(`RAPT_CAUSE_LOAD_ACC_FAULT) : 6'(`RAPT_CAUSE_LOAD_MISALIGNED);
    if (write) expected += 2;
    hmem_issue = '0;
    hmem_issue.valid = 1;
    hmem_issue.uop.imm = write ? 32'h6a00_4073 : 32'h6800_4073;
    hmem_issue.op1 = base;
    tick(1);
    hmem_issue.valid = 0;
    for (int b = 0; b <= 2; b++) begin
      for (int wait_cycle = 0; wait_cycle < 8 && !piece_valid; wait_cycle++) tick(1);
      check(piece_valid && piece_addr == base + XLEN'(b), "wrong HLV/HSV byte address");
      check(!lsu_l1d.wvalid && !hmem_completion.valid, "HLV/HSV escaped preflight");
      exu_l1d.pbmt = b == 2 ? pbmt : 0;
      lsu_l1d.rpbmt = b == 2 ? pbmt : 0;
      lsu_l1d.rnonidempotent = b == 2 && pbmt == 2;
      exu_l1d.trap = write && b == 2 && page_fault;
      lsu_l1d.trap = !write && b == 2 && page_fault;
      exu_l1d.ready = write;
      lsu_l1d.rready = !write;
      tick(1);
      exu_l1d.ready = 0;
      lsu_l1d.rready = 0;
    end
    for (int wait_cycle = 0; wait_cycle < 4 && !hmem_completion.valid; wait_cycle++) tick(1);
    check(hmem_completion.valid && hmem_completion.trap, "missing HLV/HSV exception");
    check(hmem_completion.cause == expected, "wrong HLV/HSV cause");
    check(hmem_completion.tval == (pbmt == 1 && !page_fault ? base : base + 2),
          "wrong HLV/HSV tval");
    exu_l1d.pbmt = 0;
    lsu_l1d.rpbmt = 0;
    lsu_l1d.rnonidempotent = 0;
    exu_l1d.trap = 0;
    lsu_l1d.trap = 0;
    tick(2);
  endtask

  // Prime the page entry with an ordinary load. Hold the first pair at
  // writeback, then change PMP on the exact edge that would issue the next.
  task automatic pair_lookahead(input bit invalidate);
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b0);
    csr_bcast.dmmu_en = 0;
    store = 0;
    base = 64'h8000_1000;
    pair = 0;
    valid = 1;
    tick(1);
    valid = 0;
    check(lsu_l1d.rvalid && !lsu_l1d.rpair, "missing page fill");
    lsu_l1d.rready = 1;
    tick(1);
    lsu_l1d.rready = 0;
    pair = 1;
    more = 1;
    valid = 1;
    tick(1);
    valid = 0;
    check(lsu_l1d.rvalid && lsu_l1d.rpair && lsu_l1d.raddr == base, "pair lookup failed");
    lsu_l1d.rdata = 64'h1234;
    lsu_l1d.rdata_hi = 64'h5678;
    lsu_l1d.rpair_hit = 1;
    lsu_l1d.rready = 1;
    rsp_ready = 0;
    tick(1);
    lsu_l1d.rready = 0;
    lsu_l1d.rdata = '0;
    repeat (2) begin
      check(rsp_valid && !fault && !retry && rdata == {64'h5678, 64'h1234}, "lost held row");
      check(!lsu_l1d.rvalid && !lsu_l1d.rpair, "issued while stalled");
      tick(1);
    end
    rsp_ready = 1;
    pmp_update.cfg_we[0] = invalidate;
    #1;
    check(lsu_l1d.rvalid == !invalidate && lsu_l1d.rpair == !invalidate, "PMP issue gate");
    if (!invalidate) check(lsu_l1d.raddr == base + 16, "wrong lookahead address");
    tick(1);
    pmp_update.cfg_we = '0;
    more = 0;
    base += 16;
    if (!invalidate) begin
      lsu_l1d.rready = 1;
      tick(1);
      lsu_l1d.rready = 0;
      check(!rsp_valid, "lookahead escaped before the promised descriptor");
    end
    valid = 1;
    #1;
    check(ready, "missing next descriptor credit");
    tick(1);
    valid = 0;
    check(rsp_valid && !fault && retry == invalidate, "stale permission or lost pair");
    tick(1);
  endtask

  // An interrupt that waits for older vector results flushes the ROB head, which
  // runs again after the trap. It must not access memory before the flush.
  task automatic interrupt_wait(input bit write);
    init_csr_bcast_defaults(`RAPT_PRIV_S, '0, 1'b1);
    csr_bcast.hgatp_en = 1;
    store = write;
    base = 64'h4000_1000;
    scalar_l1d.ordered = 1;
    irq_wait = 1;
    #1;
    check(!lsu_l1d.ordered, "device load may start while an interrupt waits");
    hmem_issue = '0;
    hmem_issue.valid = 1;
    hmem_issue.uop.imm = write ? 32'h6a00_4073 : 32'h6800_4073;
    hmem_issue.op1 = base;
    tick(1);
    hmem_issue.valid = 0;
    repeat (8) begin
      check(!piece_valid, "HLV/HSV started while an interrupt waits");
      tick(1);
    end
    // Without the interrupt, the same accesses start.
    irq_wait = 0;
    #1;
    check(lsu_l1d.ordered, "device load blocked although no interrupt waits");
    for (int wait_cycle = 0; wait_cycle < 8 && !piece_valid; wait_cycle++) tick(1);
    check(piece_valid && piece_addr == base, "HLV/HSV blocked although no interrupt waits");
    exu_l1d.trap = write;
    lsu_l1d.trap = !write;
    exu_l1d.ready = write;
    lsu_l1d.rready = !write;
    tick(1);
    exu_l1d.ready = 0;
    lsu_l1d.rready = 0;
    exu_l1d.trap = 0;
    lsu_l1d.trap = 0;
    scalar_l1d.ordered = 0;
    tick(4);
  endtask


  // Populate vm_pf_buf_valid_q via Port-B prefetch on addr + 8, then verify
  // stale data is never returned after vector completion, scalar store, or a
  // different ROB tag, while same-instruction hits remain fast.
  task automatic pf_prime_word(
      input logic [XLEN-1:0] addr, input logic [63:0] cur_val, input logic [63:0] stale_next,
      input logic [rapt_pkg::ROBIndexBits+rapt_pkg::CoreConfig.rob_generation_bits-1:0] t);
    store = 0;
    pair = 0;
    more = 0;
    tag = t;
    base = addr;
    valid = 1;
    #1;
    check(ready, "pf_prime: bridge not ready");
    tick(1);
    valid = 0;
    check(lsu_l1d.rvalid && lsu_l1d.raddr == addr, "pf_prime: missing load req");
    lsu_l1d.rdata = cur_val;
    lsu_l1d.rready = 1;
    #1;
    check(rsp_valid && rdata[63:0] == cur_val, "pf_prime: missing direct return");
    tick(1);
    lsu_l1d.rready = 0;
    // Port-B prefetch now runs for addr + 8; return stale_next into vm_pf_buf.
    check(lsu_l1d.rvalid_b && lsu_l1d.raddr_b == addr + 8, "pf_prime: missing port-B prefetch");
    lsu_l1d.rdata_b = stale_next;
    lsu_l1d.rready_b = 1;
    tick(1);
    lsu_l1d.rready_b = 0;
  endtask

  task automatic pf_expect_fresh(
      input logic [XLEN-1:0] addr, input logic [63:0] fresh_val,
      input logic [rapt_pkg::ROBIndexBits+rapt_pkg::CoreConfig.rob_generation_bits-1:0] t);
    store = 0;
    pair = 0;
    more = 0;
    tag = t;
    base = addr;
    valid = 1;
    #1;
    check(ready, "pf_expect_fresh: bridge not ready");
    check(!rsp_valid, "pf_expect_fresh: hit stale vm_pf_buf instead of L1D");
    tick(1);
    valid = 0;
    check(lsu_l1d.rvalid && lsu_l1d.raddr == addr, "pf_expect_fresh: missing L1D refetch");
    lsu_l1d.rdata = fresh_val;
    lsu_l1d.rready = 1;
    #1;
    check(rsp_valid && rdata[63:0] == fresh_val, "pf_expect_fresh: wrong fresh data");
    tick(1);
    lsu_l1d.rready = 0;
    // Drain any armed port-B prefetch with vector_response_valid asserted.
    vec_resp = 1;
    lsu_l1d.rready_b = 1;
    tick(1);
    lsu_l1d.rready_b = 0;
    vec_resp = 0;
  endtask

  task automatic pf_buf_coherence();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b0);
    csr_bcast.dmmu_en = 0;
    // Warm page cache for 0x8000_1000.
    store = 0;
    pair = 0;
    more = 0;
    tag = 1;
    base = 64'h8000_1000;
    valid = 1;
    tick(1);
    valid = 0;
    lsu_l1d.rdata = 64'haaaa_bbbb_cccc_dddd;
    lsu_l1d.rready = 1;
    tick(1);
    lsu_l1d.rready = 0;
    vec_resp = 1;
    tick(1);
    vec_resp = 0;

    // 1. Masked trailing-element completion: vm_pf_buf filled, then vector_response_valid clears it.
    pf_prime_word(64'h8000_1010, 64'h1111_1111_1111_1111, 64'h0, 2);
    vec_resp = 1;
    tick(1);
    vec_resp = 0;
    pf_expect_fresh(64'h8000_1018, 64'h1122_3344_5566_7788, 3);

    // 2. Scalar store while bridge is idle must clear vm_pf_buf even without vector_response_valid.
    pf_prime_word(64'h8000_1020, 64'h2222_2222_2222_2222, 64'hdead_beef_0000_0000, 4);
    scalar_l1d.wvalid = 1;
    tick(1);
    scalar_l1d.wvalid = 0;
    pf_expect_fresh(64'h8000_1028, 64'hcafe_babe_1234_5678, 4);

    // 3. Cross-tag vector load must not hit another instruction's vm_pf_buf entry.
    pf_prime_word(64'h8000_1030, 64'h3333_3333_3333_3333, 64'hbad0_bad0_bad0_bad0, 5);
    pf_expect_fresh(64'h8000_1038, 64'h9988_7766_5544_3322, 6);

    // 4. Same-instruction beat still hits vm_pf_buf in zero cycles.
    pf_prime_word(64'h8000_1000, 64'h4444_4444_4444_4444, 64'h5566_7788_99aa_bbcc, 7);
    store = 0;
    pair = 0;
    more = 0;
    tag = 7;
    base = 64'h8000_1008;
    valid = 1;
    #1;
    check(ready && rsp_valid && rdata[63:0] == 64'h5566_7788_99aa_bbcc,
          "same-instruction vm_pf_buf hit regressed");
    vec_resp = 1;
    tick(1);
    valid = 0;
    vec_resp = 0;
  endtask

  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_S, '0, 1'b1);
    csr_bcast.dmmu_en = 1;
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = '0;
    scalar_l1d.rvalid = 0;
    scalar_l1d.rvalid_b = 0;
    scalar_l1d.wvalid = 0;
    scalar_mmu.valid = 0;
    lsu_l1d.rready = 0;
    lsu_l1d.rnonidempotent = 0;
    lsu_l1d.trap = 0;
    exu_l1d.ready = 0;
    exu_l1d.trap = 0;
    exu_l1d.pbmt = 0;
    hmem_issue = '0;
    valid = 0;
    vec_resp = 0;
    irq_wait = 0;
    scalar_l1d.ordered = 0;
    tag = '0;
    pair = 0;
    more = 0;
    rsp_ready = 1;
    lsu_l1d.rready_b = 0;
    lsu_l1d.rdata_b = '0;
    tick(3);
    reset = 0;
    split_fault(0, 0);
    split_fault(1, 0);
    split_fault(0, 1);
    split_fault(1, 1);
    for (int write = 0; write < 2; write++) begin
      hmem_second_page(write[0], 1, 0);
      hmem_second_page(write[0], 2, 0);
      hmem_second_page(write[0], 1, 1);
    end
    pair_lookahead(1);
    pair_lookahead(0);
    interrupt_wait(0);
    interrupt_wait(1);
    pf_buf_coherence();
    $display("PASS: HLV/HSV tval for misaligned exceptions and faults in the second page");
    $display("PASS: vm_pf_buf coherence across completion, scalar store, and ROB tags");
    $display("PASS: pair lookahead under backpressure and PMP invalidation");
    $display("PASS: VM bridge retains PMM through stalled Sv48 and G-only Sv48x4 splits");
    $display("PASS: no device load, HLV or HSV starts while an interrupt waits");
    $finish;
  end
endmodule
