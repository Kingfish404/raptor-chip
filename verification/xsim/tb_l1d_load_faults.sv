`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// ---- tb_l1d_ptw_axi_error ----
module tb_l1d_ptw_axi_error;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] VA = 'h40000120, PA = 'h80000120;
  localparam logic [XLEN-1:0] Root = 'h80001000 + (XLEN == 64 ? 8 : 1024);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  lsu_l1d_if lsu_l1d ();
  l1d_bus_if l1d_bus ();
  l1i_bus_if l1i_bus ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  // This manual AXI harness carries the same captured-request context as
  // the common L1D harness; the architectural CSR source is not the request.
  assign lsu_l1d.rcontext = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv:
          (
          csr_bcast.priv == `RAPT_PRIV_M && csr_bcast.mprv
          ) ?
          csr_bcast.mpp
          :
          csr_bcast.priv,
          sum: csr_bcast.sum,
          mxr: csr_bcast.mxr,
          pbmte: csr_bcast.menvcfg_pbmte,
          asid: csr_bcast.satp_asid,
          version: 8'd0
      };
  assign lsu_l1d.rcontext_b = lsu_l1d.rcontext;
  assign exu_l1d.mem_context = lsu_l1d.rcontext;
  mem_link_if #(
      .XLEN(XLEN),
      .ID_W(4)
  ) mem ();
  axi4_if #(
      .XLEN(XLEN),
      .ID_W(4)
  ) axi ();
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
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_error(),
      .writeback_idle(),
      .writeback_drain(1'b0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .writeback_cbo_done(),
      .coherent_addr('0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .*
  );
  rapt_bus #(
      .XLEN(XLEN)
  ) bus_dut (
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .l1d_bus,
      .l1i_bus,
      .mem,
      .coherent_ready(1'b1)
  );
  rapt_axi_master #(
      .XLEN(XLEN),
      .ID_W(4)
  ) adapter (
      .clock,
      .reset,
      .mem,
      .axi,
      .rd_req_cacheable(1'b0)
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  task automatic request(input int kind, input bit valid_req);
    lsu_l1d.rvalid=kind==0 && valid_req;
    exu_l1d.valid=kind!=0 && valid_req;
  endtask

  task automatic accept_ar(input bit ptw, input int delay_cycles);
    for (int n = 0; n < 60; n++) begin
      #1;
      check(!lsu_l1d.trap && !exu_l1d.trap, "orphan trap before AXI request");
      if (axi.arvalid) begin
        repeat (delay_cycles) begin
          check(axi.araddr == (ptw ? Root : PA) && axi.arid == (ptw ? 4 : 2),
                "stalled AR owner changed");
          tick(1);
        end
        check(axi.araddr == (ptw ? Root : PA) && axi.arid == (ptw ? 4 : 2),
              "incorrect AXI translation/address");
        check(axi.arlen == 0 && axi.arsize == (XLEN == 64 ? 3 : 2),
              "PTE/cacheable refill AXI span incorrect");
        axi.arready = 1;
        tick(1);
        axi.arready = 0;
        return;
      end
      tick(1);
    end
    fail("AXI request timeout");
  endtask

  task automatic response(input bit ptw, input logic [1:0] resp, input logic [XLEN-1:0] data);
    axi.rid=ptw ? 4 : 2;
    axi.rdata=data;
    axi.rlast=1;
    axi.rresp=resp;
    axi.rvalid=1;
    for (int n = 0; n < 30; n++) begin
      #1;
      if (axi.rready) begin
        tick(1);
        axi.rvalid = 0;
        return;
      end
      tick(1);
    end
    fail("AXI error response did not drain");
  endtask

  task automatic run_case(input int kind, input int cancel, input logic [1:0] resp,
                          input int delay_cycles);
    reset = 1;
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_cmu_bcast_defaults();
    lsu_l1d.raddr=VA;
    lsu_l1d.ralu=`RAPT_ALU_LW__;
    lsu_l1d.rmisaligned=0;
    lsu_l1d.rvalid=0;
    lsu_l1d.rvalid_b=0;
    lsu_l1d.raddr_b=0;
    lsu_l1d.ralu_b=0;
    lsu_l1d.atomic_lock=0;
    lsu_l1d.ordered=1;
    lsu_l1d.waddr=0;
    lsu_l1d.wpbmt=0;
    lsu_l1d.walu=0;
    lsu_l1d.wzero = 0;
    lsu_l1d.wvalid=0;
    lsu_l1d.wdata=0;
    exu_l1d.valid=0;
    exu_l1d.vaddr=VA;
    exu_l1d.mmu_en=kind!=0;
    exu_l1d.cmo_mgmt=kind==2;
    exu_l1d.misaligned=0;
    exu_l1d.reservation_clear=0;
    exu_l1d.walu=kind==2 ? `RAPT_CBO_MGMT_WALU : `RAPT_SW_WSTRB;
    rou_cmu.slot[0].valid=0;
    rou_cmu.atomic_sc=0;
    rou_cmu.fence_time=0;
    rou_cmu.cbo_inval = 0;
    rou_cmu.cbo_block = '0;
    rou_cmu.flush_pipe=0;
    l1i_bus.arvalid=0;
    l1i_bus.araddr=0;
    l1i_bus.arburst=0;
    l1i_bus.ar_ptw=0;
    l1i_bus.rpbmt=0;
    l1i_bus.noallocate = 0;
    axi.arready=0;
    axi.rvalid=0;
    axi.rid=0;
    axi.rdata=0;
    axi.rresp=0;
    axi.rlast=0;
    axi.awready=0;
    axi.wready=0;
    axi.bvalid=0;
    axi.bid=0;
    axi.bresp=0;
    pmp_update.addr_we=0;
    pmp_update.addr_idx=0;
    pmp_update.raw_addr='1;
    pmp_update.napot_mask='1;
    pmp_update.cfg_we=0;
    pmp_update.cfg_r=0;
    pmp_update.cfg_w=0;
    pmp_update.cfg_x=0;
    pmp_update.cfg_l=0;
    pmp_update.mode_off='1;
    pmp_update.mode_napot=0;
    pmp_update.mode_na4=0;
    pmp_update.mode_tor=0;
    tick(3);
    reset = 0;
    tick(1);
    pmp_update.addr_we=1;
    pmp_update.cfg_we[0]=1;
    pmp_update.mode_off[0]=0;
    pmp_update.mode_napot[0]=1;
    pmp_update.cfg_r[0]=1;
    pmp_update.cfg_w[0]=1;
    pmp_update.cfg_x[0]=1;
    tick(1);
    pmp_update.addr_we=0;
    pmp_update.cfg_we=0;
    csr_bcast.priv=`RAPT_PRIV_S;
    csr_bcast.dmmu_en=1;
    csr_bcast.satp_ppn='h80001;
    request(kind, 1);
    accept_ar(1, delay_cycles);
    if (cancel == 1) begin
      cmu_bcast.flush_pipe = 1;
      request(kind, 0);
      tick(1);
      cmu_bcast.flush_pipe = 0;
      request(kind, 1);
      tick(3);
      check(!axi.arvalid && dut.ptw_busy, "cancelled PTW owner reused before AXI response");
    end else if (cancel == 2) begin
      cmu_bcast.flush_pipe = 1;
      request(kind, 0);
    end
    response(1, resp, XLEN'('h200000cf));
    // Adapter exposes the R beat directly; the accepting edge must end this
    // walk, either with the original access fault or as a cancelled drain.
    check(!dut.ptw_done && !dut.ptw_fault, "AXI error became a PTE result");
    check(dut.u_dtlb.valid == 0, "AXI error polluted TLB");
    cmu_bcast.flush_pipe = 0;
    if (cancel == 0) begin
      if (kind == 0)
        check(lsu_l1d.trap && lsu_l1d.cause == 5, "AXI PTE read did not raise load access fault");
      else
        check(exu_l1d.trap && exu_l1d.cause == 7,
              "AXI PTE read did not raise store/CMO access fault");
      check(dut.rec_addr == VA, "AXI PTE fault lost VA");
      request(kind, 0);
      tick(2);
    end else check(!lsu_l1d.trap && !exu_l1d.trap, "cancelled AXI error escaped");
    request(kind, 1);
    accept_ar(1, delay_cycles);
    response(1, 0, XLEN'('h200000cf));
    if (kind == 0) begin
      accept_ar(0, delay_cycles);
      axi.rid=2;
      axi.rdata='h12345678;
      axi.rlast=1;
      axi.rresp=0;
      axi.rvalid=1;
      #1;
      check(lsu_l1d.rready && !lsu_l1d.trap && lsu_l1d.rdata == 'h12345678,
            "clean AXI retry failed");
      tick(1);
      axi.rvalid = 0;
    end else begin
      for (int n = 0; n < 20 && !exu_l1d.ready; n++) tick(1);
      check(exu_l1d.ready && !exu_l1d.trap && exu_l1d.paddr == PA,
            "store AXI retry translation failed");
    end
    request(kind, 0);
    tick(2);
    check(l1d_bus.idle && !dut.ptw_busy, "AXI error/retry left outstanding ownership");
  endtask

  initial begin
    for (int kind = 0; kind < 3; kind++)
    for (int cancel = 0; cancel < 3; cancel++)
    for (int resp = 2; resp < 4; resp++)
    for (int delay_sel = 0; delay_sel < 2; delay_sel++)
    run_case(kind, cancel, 2'(resp), delay_sel * 7);
    $display("PASS: AXI SLVERR/DECERR through bus and D PTW, cancellation, retry and drain");
    $finish;
  end
endmodule

// ---- tb_l1d_ptw_pma ----
module tb_l1d_ptw_pma;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"
  initial begin
    for (int kind = 0; kind < 3; kind++) begin
      reset = 1;
      init_l1d_inputs();
      lsu_l1d.rvalid_b=0;
      l1d_bus.rready=1;
      tick(3);
      reset = 0;
      tick(1);
      // Permit the entire physical address space in PMP. PMA alone must
      // stop a root table in CLINT for loads, stores and CMO translation.
      pmp_update.addr_we=1;
      pmp_update.addr_idx=0;
      pmp_update.raw_addr='1;
      pmp_update.napot_mask='1;
      pmp_update.cfg_we[0]=1;
      pmp_update.mode_off[0]=0;
      pmp_update.mode_napot[0]=1;
      pmp_update.cfg_r[0]=1;
      pmp_update.cfg_w[0]=1;
      pmp_update.cfg_x[0]=1;
      tick(1);
      pmp_update.addr_we=0;
      pmp_update.cfg_we=0;
      csr_bcast.priv=`RAPT_PRIV_S;
      csr_bcast.dmmu_en=1;
      csr_bcast.satp_ppn='h02000;
      lsu_l1d.raddr='h40000120;
      lsu_l1d.ralu=2'b10;
      lsu_l1d.rvalid=kind==0;
      exu_l1d.vaddr='h40000120;
      exu_l1d.mmu_en=kind!=0;
      exu_l1d.valid=kind!=0;
      exu_l1d.cmo_mgmt=kind==2;
      exu_l1d.walu=kind==2 ? `RAPT_CBO_MGMT_WALU : `RAPT_SW_WSTRB;
      for (int n = 0; n < 30; n++) begin
        #1;
        check(!l1d_bus.arvalid && !l1d_bus.awvalid,
              "implicit physical device access escaped L1D PMA");
        if (kind == 0 ? lsu_l1d.trap : exu_l1d.trap) break;
        tick(1);
      end
      if (kind == 0)
        check(lsu_l1d.trap && lsu_l1d.cause == 5,
              "load PTE PMA denial did not produce load access fault");
      else
        check(exu_l1d.trap && exu_l1d.cause == 7,
              "store/CMO PTE PMA denial did not produce store access fault");
    end
    $display("PASS: L1D load/store/CMO implicit MMIO PTE reads denied before bus issue");
    $finish;
  end
endmodule

// ---- tb_l1d_read_error ----
module tb_l1d_read_error;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] PA = 'h80000000, VA = 'h40000000;
  localparam logic [XLEN-1:0] Good = 'h12345678, Bad = 'hdeadbeef;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic accept_read;
    for (int n = 0; n < 40; n++) begin
      #1;
      check(!lsu_l1d.rready && !lsu_l1d.trap, "failed response became cached data or a new trap");
      if (l1d_bus.arvalid) begin
        check(!l1d_bus.ar_ptw && l1d_bus.araddr == PA, "wrong retry address/owner");
        l1d_bus.rready = 1;
        tick(1);
        l1d_bus.rready = 0;
        return;
      end
      tick(1);
    end
    fail("read AR timeout");
  endtask

  task automatic good_response;
    l1d_bus.rdata=Good;
    l1d_bus.rvalid=1;
    l1d_bus.rerr=0;
    #1;
    check(lsu_l1d.rready && !lsu_l1d.trap && lsu_l1d.rdata == Good,
          "successful retry did not return clean data");
    tick(1);
    lsu_l1d.rvalid=0;
    l1d_bus.rvalid=0;
    tick(3);
  endtask

  task automatic run_case(input int attr, input bit lr, input int cancel);
    reset = 1;
    init_l1d_inputs();
    lsu_l1d.rvalid_b=0;
    l1d_bus.rready=0;
    tick(3);
    reset = 0;
    tick(1);
    pmp_update.addr_we=1;
    pmp_update.raw_addr='1;
    pmp_update.napot_mask='1;
    pmp_update.cfg_we[0]=1;
    pmp_update.mode_off[0]=0;
    pmp_update.mode_napot[0]=1;
    pmp_update.cfg_r[0]=1;
    pmp_update.cfg_w[0]=1;
    pmp_update.cfg_x[0]=1;
    tick(1);
    pmp_update.addr_we=0;
    pmp_update.cfg_we=0;
    // Observe the PMP flush before manually installing a test translation.
    tick(1);
    if (attr != 0) begin
      csr_bcast.priv=`RAPT_PRIV_S;
      csr_bcast.dmmu_en=1;
      csr_bcast.menvcfg_pbmte=1;
      dut.u_dtlb.valid[tlb_slot(VA>>12)]=1;
      dut.u_dtlb.vtags[tlb_slot(VA>>12)]=$bits(dut.u_dtlb.vtags[tlb_slot(VA>>12)])'(VA>>12);
      dut.u_dtlb.ptags[tlb_slot(VA>>12)]=$bits(dut.u_dtlb.ptags[tlb_slot(VA>>12)])'(PA>>12);
      dut.u_dtlb.asids[tlb_slot(VA>>12)]=0;
      dut.u_dtlb.ptes[tlb_slot(VA>>12)]=7'b1100011;
      dut.u_dtlb.pbmts[tlb_slot(VA>>12)]=2'(attr);
      dut.u_dtlb.verdicts[tlb_slot(VA>>12)] = '0;
    end
    lsu_l1d.raddr=attr==0 ? PA : VA;
    lsu_l1d.ralu=`RAPT_ALU_LW__;
    lsu_l1d.atomic_lock=lr;
    lsu_l1d.ordered=1;
    lsu_l1d.rvalid=1;
    accept_read();
    // An error indication without a valid response must be ignored.
    l1d_bus.rerr = 1;
    repeat (3) begin
      #1;
      check(!lsu_l1d.rready && !lsu_l1d.trap, "stray error consumed without response");
      tick(1);
    end
    l1d_bus.rerr = 0;
    if (cancel == 1) begin
      cmu_bcast.flush_pipe=1;
      lsu_l1d.rvalid=0;
      tick(1);
      cmu_bcast.flush_pipe=0;
      // A new dynamic request at the same VA must not consume the old beat.
      lsu_l1d.rvalid=1;
      tick(2);
      check(!l1d_bus.arvalid && !lsu_l1d.rready, "cancelled response owner reused before drain");
    end else if (cancel == 2) begin
      cmu_bcast.flush_pipe=1;
      lsu_l1d.rvalid=0;
    end
    l1d_bus.rdata=Bad;
    l1d_bus.rerr=1;
    l1d_bus.rvalid=1;
    l1d_bus.difftest_skip=1;
    #1;
    check(!(lsu_l1d.rready && !lsu_l1d.trap), "bus error completed as successful load");
    tick(1);
    l1d_bus.rvalid=0;
    l1d_bus.rerr=0;
    l1d_bus.difftest_skip=0;
    cmu_bcast.flush_pipe=0;
    check(!exu_l1d.reservation_valid, "errored LR established reservation");
    if (cancel == 0) begin
      check(lsu_l1d.rready && lsu_l1d.trap && lsu_l1d.cause == 5,
            "live read error lost access fault");
      check(!lsu_l1d.difftest_skip, "access fault skipped reference");
      tick(1);
      lsu_l1d.rvalid = 0;
      tick(3);
    end else check(!lsu_l1d.trap && !lsu_l1d.rready, "cancelled read error leaked to new owner");
    lsu_l1d.rvalid = 1;
    accept_read();
    good_response();
    check(exu_l1d.reservation_valid == lr, "retry LR reservation state incorrect");
    // Failed data must not poison the cache; successful cacheable retry may fill.
    lsu_l1d.atomic_lock=0;
    lsu_l1d.rvalid=1;
    if (attr == 0) begin
      for (int n = 0; n < 20; n++) begin
        #1;
        check(!l1d_bus.arvalid, "successful retry did not populate cache");
        if (lsu_l1d.rready) break;
        tick(1);
      end
      check(lsu_l1d.rready && !lsu_l1d.trap && lsu_l1d.rdata == Good, "retry cache data corrupted");
    end else begin
      accept_read();
      good_response();
    end
  endtask
  initial begin
    for (int attr = 0; attr < 3; attr++)
    for (int lr = 0; lr < 2; lr++)
    for (int cancel = 0; cancel < 3; cancel++) run_case(attr, 1'(lr), cancel);
    $display("PASS: L1D read error, LR, typed bypass, cancellation drain and clean retry");
    $finish;
  end
endmodule

// ---- tb_l1d_reservation_external ----
module tb_l1d_reservation_external;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  logic external_write_valid_i = 0, external_write_pending_i = 0;
  logic [XLEN-1:0] external_write_first_i = '0, external_write_last_i = '0;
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
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_error(),
      .writeback_idle(),
      .writeback_drain(1'b0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .writeback_cbo_done(),
      .coherent_addr('0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .*
  );
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"
  localparam logic [XLEN-1:0] PA = XLEN'('h80001000);
  int cases = 0;
  task automatic boot;
    reset = 1;
    init_l1d_inputs();
    lsu_l1d.rvalid_b=0;
    l1d_bus.rready=0;
    external_write_valid_i=0;
    external_write_pending_i=0;
    tick(3);
    reset = 0;
    tick(1);
  endtask
  task automatic event_at(input logic [XLEN-1:0] first, last);
    external_write_first_i=first;
    external_write_last_i=last;
    external_write_valid_i=1;
    #1;
    check(exu_l1d.reservation_blocked, "valid event must block SC admission");
  endtask
  task automatic start_lr(input logic [XLEN-1:0] addr, input int bytes);
    lsu_l1d.raddr=addr;
    lsu_l1d.ralu=bytes==8 ? 5'b00011 : 5'b00010;
    lsu_l1d.atomic_lock=1;
    lsu_l1d.rvalid=1;
    tick(1);
    for (int n = 0; n < 20 && !l1d_bus.arvalid; n++) tick(1);
    check(l1d_bus.arvalid, "cold LR did not request memory");
    l1d_bus.rready = 1;
    tick(1);
    l1d_bus.rready = 0;
  endtask
  task automatic finish_lr;
    l1d_bus.rdata=XLEN'('h12345678);
    l1d_bus.rvalid=1;
    tick(1);
    l1d_bus.rvalid=0;
    lsu_l1d.rvalid=0;
    lsu_l1d.atomic_lock=0;
  endtask
  task automatic flush_cycle(input bit atomic_retired);
    cmu_bcast.atomic_retired = atomic_retired;
    cmu_bcast.flush_pipe = 1;
    tick(1);
    cmu_bcast.atomic_retired = 0;
    cmu_bcast.flush_pipe = 0;
    #1;
  endtask
  initial begin
    for (int bytes = 4; bytes <= XLEN / 8; bytes += 4) begin
      // Established reservation: first/last byte overlaps; adjacent bytes do not.
      for (int mode = 0; mode < 4; mode++) begin
        boot();
        start_lr(PA, bytes);
        finish_lr();
        check(exu_l1d.reservation_valid, "completed LR did not reserve");
        case (mode)
          0: event_at(PA,PA);
          1: event_at(PA+XLEN'(bytes-1),PA+XLEN'(bytes-1));
          2: event_at(PA-1,PA-1);
          3: event_at(PA+XLEN'(bytes),PA+XLEN'(bytes));
        endcase
        check(exu_l1d.reservation_valid == (mode >= 2), "event overlap combinational visibility");
        tick(1);
        external_write_valid_i = 0;
        #1;
        check(exu_l1d.reservation_valid == (mode >= 2), "event overlap registered invalidation");
        cases++;
      end
      // Events during an outstanding miss must survive until LR completion.
      for (int mode = 0; mode < 3; mode++) begin
        boot();
        start_lr(PA, bytes);
        event_at(mode == 2 ? PA + 64 : PA, mode == 2 ? PA + 64 : PA);
        if (mode != 1) begin
          tick(1);
          external_write_valid_i = 0;
          tick(2);
        end
        finish_lr();
        external_write_valid_i = 0;
        #1;
        check(exu_l1d.reservation_valid == (mode == 2), "in-flight/response-edge interference");
        cases++;
      end
      // Invalidating an old range must not poison a different LR's response.
      boot();
      start_lr(PA, bytes);
      finish_lr();
      tick(3);
      start_lr(PA + 64, bytes);
      event_at(PA, PA);
      finish_lr();
      external_write_valid_i = 0;
      #1;
      check(exu_l1d.reservation_valid && exu_l1d.reservation == PA + 64,
            "old-range invalidation overrode unrelated new LR");
      cases++;
      // Explicit SC completion clear wins over a simultaneous LR response.
      boot();
      start_lr(PA, bytes);
      exu_l1d.reservation_clear = 1;
      finish_lr();
      exu_l1d.reservation_clear = 0;
      #1;
      check(!exu_l1d.reservation_valid, "SC clear lost to LR install");
      cases++;
      // Real refill first, then an LR cache hit with event on installation edge.
      for (int overlap = 0; overlap < 2; overlap++) begin
        boot();
        start_lr(PA, bytes);
        finish_lr();
        tick(3);
        exu_l1d.reservation_clear = 1;
        tick(1);
        exu_l1d.reservation_clear=0;
        lsu_l1d.raddr=PA;
        lsu_l1d.ralu=bytes==8 ? 5'd3 : 5'd2;
        lsu_l1d.atomic_lock=1;
        lsu_l1d.rvalid=1;
        tick(1);
        for (int n = 0; n < 20 && !dut.tag_hit; n++) tick(1);
        lsu_l1d.rvalid = 0;
        check(dut.tag_hit && !l1d_bus.arvalid, "hot LR did not hit actual filled cache");
        event_at(overlap == 1 ? PA : PA + 64, overlap == 1 ? PA : PA + 64);
        tick(1);
        external_write_valid_i = 0;
        #1;
        check(exu_l1d.reservation_valid == (overlap == 0), "hot LR event-install race");
        cases++;
      end
      // A flush takes back the reservation of an LR that has not retired. The
      // flush of the retiring LR itself and all later ones keep it.
      for (int hot = 0; hot < 2; hot++) begin
        for (int retired = 0; retired < 2; retired++) begin
          boot();
          start_lr(PA, bytes);
          finish_lr();
          if (hot == 1) begin
            flush_cycle(1);
            tick(3);
            lsu_l1d.raddr = PA;
            lsu_l1d.ralu = bytes == 8 ? 5'd3 : 5'd2;
            lsu_l1d.atomic_lock = 1;
            lsu_l1d.rvalid = 1;
            tick(1);
            for (int n = 0; n < 20 && !dut.tag_hit; n++) tick(1);
            lsu_l1d.rvalid = 0;
            check(dut.tag_hit && !l1d_bus.arvalid, "second LR did not hit the filled cache");
            tick(1);
            lsu_l1d.atomic_lock = 0;
          end
          tick(2);
          check(exu_l1d.reservation_valid, "LR did not reserve before the flush");
          flush_cycle(retired == 1);
          check(retired == 1 || !exu_l1d.reservation_valid, "squashed LR kept its reservation");
          check(retired == 0 || exu_l1d.reservation_valid, "retiring LR lost its reservation");
          tick(2);
          flush_cycle(0);
          check(exu_l1d.reservation_valid == (retired == 1), "later flush changed the reservation");
          cases++;
        end
      end
      // Isolated hot-TLB setup: the external writer reports PA, never VA.
      boot();
      pmp_update.addr_we=1;
      pmp_update.addr_idx=0;
      pmp_update.raw_addr='1;
      pmp_update.napot_mask='1;
      pmp_update.cfg_we[0]=1;
      pmp_update.mode_off[0]=0;
      pmp_update.mode_napot[0]=1;
      pmp_update.cfg_r[0]=1;
      pmp_update.cfg_w[0]=1;
      pmp_update.cfg_x[0]=1;
      tick(1);
      pmp_update.addr_we=0;
      pmp_update.cfg_we=0;
      // Observe the PMP flush before manually installing a test translation.
      tick(1);
      csr_bcast.dmmu_en=1;
      csr_bcast.priv=`RAPT_PRIV_S;
      dut.u_dtlb.valid[tlb_slot('h40000)]=1;
      dut.u_dtlb.vtags[tlb_slot('h40000)]=$bits(dut.u_dtlb.vtags[tlb_slot('h40000)])'('h40000);
      dut.u_dtlb.ptags[tlb_slot('h40000)]=$bits(dut.u_dtlb.ptags[tlb_slot('h40000)])'(PA>>12);
      dut.u_dtlb.asids[tlb_slot('h40000)]='0;
      dut.u_dtlb.ptes[tlb_slot('h40000)]=7'b1100011;
      dut.u_dtlb.verdicts[tlb_slot('h40000)] = '0;
      start_lr(XLEN'('h40000000), bytes);
      finish_lr();
      check(exu_l1d.reservation == PA && exu_l1d.reservation_valid,
            "translated LR did not reserve physical address");
      event_at(XLEN'('h40000000), XLEN'('h40000000));
      tick(1);
      external_write_valid_i = 0;
      #1;
      check(exu_l1d.reservation_valid, "VA-only event incorrectly invalidated PA");
      event_at(PA, PA);
      tick(1);
      external_write_valid_i = 0;
      #1;
      check(!exu_l1d.reservation_valid, "physical event missed translated LR");
      cases++;
      boot();
      external_write_pending_i=1;
      lsu_l1d.raddr=PA;
      lsu_l1d.ralu=bytes==8 ? 5'b00011 : 5'b00010;
      lsu_l1d.atomic_lock=1;
      lsu_l1d.rvalid=1;
      repeat (4) begin
        tick(1);
        check(exu_l1d.reservation_blocked && !l1d_bus.arvalid, "pending event did not hold new LR");
      end
      external_write_pending_i = 0;
      tick(1);
      for (int n = 0; n < 20 && !l1d_bus.arvalid; n++) tick(1);
      lsu_l1d.rvalid = 0;
      check(l1d_bus.arvalid, "LR did not resume after event drain");
      cases++;
      // Finite unrelated bursts must hold a pending cold LR, then allow its
      // response to install a reservation. Later unrelated events preserve it;
      // a final overlapping event still invalidates it immediately.
      for (int burst = 1; burst <= 257; burst = burst == 1 ? 17 : burst + 240) begin
        boot();
        lsu_l1d.raddr=PA;
        lsu_l1d.ralu=bytes==8 ? 5'd3 : 5'd2;
        lsu_l1d.atomic_lock=1;
        lsu_l1d.rvalid=1;
        external_write_pending_i=1;
        event_at(PA + 64, PA + 71);
        repeat (burst) begin
          tick(1);
          check(!l1d_bus.arvalid && exu_l1d.reservation_blocked,
                "LR escaped finite pending notification burst");
        end
        external_write_valid_i = 0;
        tick(2);  // A hidden queued event still keeps pending asserted.
        check(!l1d_bus.arvalid, "LR escaped pending-only notification tail");
        external_write_pending_i = 0;
        tick(1);
        for (int n = 0; n < 20 && !l1d_bus.arvalid; n++) tick(1);
        check(l1d_bus.arvalid, "LR failed to resume after finite notification burst");
        l1d_bus.rready = 1;
        tick(1);
        l1d_bus.rready = 0;
        finish_lr();
        check(exu_l1d.reservation_valid, "post-burst LR did not install reservation");
        event_at(PA + 64, PA + 71);
        repeat (burst) begin
          tick(1);
          check(exu_l1d.reservation_valid, "unrelated burst invalidated reservation");
        end
        event_at(PA, PA + XLEN'(bytes - 1));
        check(!exu_l1d.reservation_valid, "overlap hidden by unrelated burst");
        tick(1);
        external_write_valid_i = 0;
        #1;
        check(!exu_l1d.reservation_valid && !exu_l1d.reservation_blocked,
              "post-overlap reservation/block state incorrect");
        cases++;
      end
    end
    $display("PASS: external reservation XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
  initial begin
    #60000;
    $fatal(1, "external reservation watchdog");
  end
endmodule
