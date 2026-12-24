`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// A translated eight-byte store at page offset 0xffb. Its first five bytes lie at Paddr..page end, the other three belong to the next
// virtual page, which has its own translation. PMP entry 0 (TOR, RWX) ends either with this physical page (case 0) or one page later
// (case 1), entry 1 (NAPOT, RWX) covers everything. Every byte of the store is writable in both cases.
module tb_l1d_store_page_pmp;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = 64;
  localparam logic [63:0] Vaddr = 64'h0000_0000_4000_0ffb;
  logic [63:0] Paddr = 64'h0000_0000_8001_affb;
  int faults = 0;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic coherent_request = 1'b0;
  logic coherent_write = 1'b0;
  logic coherent_ready;
  logic writeback_error;
  logic writeback_idle;
  logic writeback_drain = 1'b0;
  cmu_bcast_if cmu_bcast ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();

  rapt_l1d #(
      .LineRefill(0)
  ) dut (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .writeback_cbo_done(),
      .coherent_addr('0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .*
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic install_store_tlb(input logic [6:0] pte);
    begin
      dut.u_dtlb.valid[tlb_slot(Vaddr >> 12)] = 1'b1;
      dut.u_dtlb.vtags[tlb_slot(Vaddr >> 12)] = $bits(dut.u_dtlb.vtags[0])'(Vaddr >> 12);
      dut.u_dtlb.ptags[tlb_slot(Vaddr >> 12)] = $bits(dut.u_dtlb.ptags[0])'(Paddr >> 12);
      dut.u_dtlb.asids[tlb_slot(Vaddr >> 12)] = '0;
      dut.u_dtlb.ptes[tlb_slot(Vaddr >> 12)] = pte;
      dut.u_dtlb.verdicts[tlb_slot(Vaddr >> 12)] = '0;
    end
  endtask

  task automatic set_pmp(input logic [63:0] end0);
    begin
      pmp_update.addr_we = 1;
      pmp_update.addr_idx = 0;
      pmp_update.raw_addr = $bits(pmp_update.raw_addr)'(end0 >> 2);
      pmp_update.napot_mask = '0;
      tick(1);
      pmp_update.addr_idx = 1;
      pmp_update.raw_addr = '1;
      pmp_update.napot_mask = '1;
      pmp_update.cfg_we = '1;
      pmp_update.mode_off = ~`RAPT_PMP_NUM'(3);
      pmp_update.mode_tor = `RAPT_PMP_NUM'(1);
      pmp_update.mode_napot = `RAPT_PMP_NUM'(2);
      pmp_update.cfg_r = `RAPT_PMP_NUM'(3);
      pmp_update.cfg_w = `RAPT_PMP_NUM'(3);
      pmp_update.cfg_x = `RAPT_PMP_NUM'(3);
      tick(1);
      pmp_update.addr_we = 0;
      pmp_update.cfg_we = 0;
      tick(1);
    end
  endtask

  task automatic store(input string name);
    begin
      exu_l1d.vaddr = Vaddr;
      exu_l1d.walu = `RAPT_SD_WSTRB;
      exu_l1d.cmo_mgmt = 1'b0;
      exu_l1d.mmu_en = 1'b1;
      exu_l1d.valid = 1'b1;
      tick(1);
      check(exu_l1d.ready, {name, ": no answer"});
      $display("%s: trap=%0d cause=%0d", name, exu_l1d.trap, exu_l1d.trap ? exu_l1d.cause : 0);
      if (exu_l1d.trap) faults++;
      exu_l1d.valid = 1'b0;
      exu_l1d.mmu_en = 1'b0;
      tick(2);
    end
  endtask

  initial begin
    init_l1d_inputs();
    tick(4);
    reset = 1'b0;
    tick(1);
    csr_bcast.dmmu_en = 1'b1;
    csr_bcast.priv = `RAPT_PRIV_S;
    // A PMP write flushes the TLB, so the entry goes in behind it.
    set_pmp(64'h8001_c000);
    install_store_tlb(7'b110_0011);
    store("PMP entry 0 ends one page after the store's page");
    set_pmp(64'h8001_b000);
    install_store_tlb(7'b110_0011);
    store("PMP entry 0 ends with the store's page          ");
    check(faults == 0, "a store whose bytes are all writable reported an access fault");
    $display("PASS: tb_l1d_store_page_pmp");
    $finish;
  end
endmodule
