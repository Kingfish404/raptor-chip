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
  logic valid, store, ready, rsp_valid, fault;
  logic [XLEN-1:0] base, cause, tval;

  rapt_backend_vm_bridge dut (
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
      .vector_mem_addr(base),
      .vector_mem_size(2'd3),
      .vector_mem_wdata('1),
      .vector_mem_tag('0),
      .vector_mem_index('0),
      .vector_mem_field('0),
      .vector_mem_rsp_ready(1'b1),
      .vector_response_valid(1'b0),
      .hmem_issue('0),
      .bridge_head_valid(1'b0),
      .head_tag('0),
      .sq_empty(1'b1),
      .writeback_done(1'b1),
      .hmem_completion_accepted(1'b0),
      .hmem_issue_ready(),
      .hmem_drain_request(),
      .hmem_response_valid(),
      .hmem_completion(),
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
      .vector_mem_rdata(),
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
    valid = 0;
    tick(3);
    reset = 0;
    split_fault(0, 0);
    split_fault(1, 0);
    split_fault(0, 1);
    split_fault(1, 1);
    $display("PASS: VM bridge retains PMM through stalled Sv48 and G-only Sv48x4 splits");
    $finish;
  end
endmodule
