`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"
`include "tb_l1d_unused_release_ports.svh"

// ---- tb_l1d_byte_rom ----

module tb_l1d_byte_rom;
  localparam int XLEN = 32;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic bus_rd_pending;
  logic [31:0] bus_rd_addr;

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
      .clock(clock),
      .cmu_bcast(cmu_bcast),
      .lsu_l1d(lsu_l1d),
      .l1d_bus(l1d_bus),
      .csr_bcast(csr_bcast),
      .pmp_update(pmp_update),
      .exu_l1d(exu_l1d),
      .reset(reset),
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_addr('0),
      .probe_valid_i(1'b0),
      .probe_addr_i('0),
      .probe_release_ready_i(1'b0),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .writeback_drain(1'b0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0)
  );

  always #5 clock = ~clock;

  function automatic logic [31:0] rom_word(input logic [31:0] addr);
    logic [31:0] aligned;
    begin
      aligned = {addr[31:2], 2'b00};
      unique case (aligned)
        32'h2000_336c: rom_word = 32'h6d31_5b1b; // ESC [ 1 m
        32'h2000_3370: rom_word = 32'h2020_2020;
        32'h2000_3374: rom_word = 32'h2020_2020;
        32'h2000_3378: rom_word = 32'h2020_5f5f;
        32'h2000_337c: rom_word = 32'h5f205f20;
        32'h2000_3380: rom_word = 32'h20205f5f;
        32'h2000_3384: rom_word = 32'h5f202020;
        32'h2000_3388: rom_word = 32'h1b5f5f20;
        default:       rom_word = 32'hbad0_0000 ^ aligned;
      endcase
    end
  endfunction

  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic read_byte_addr(input logic [31:0] addr);
    logic [31:0] expected;
    begin
      expected = rom_word(addr);
      lsu_l1d.raddr = addr;
      lsu_l1d.ralu = `RAPT_ALU_LBU_;
      lsu_l1d.rvalid = 1'b1;
      for (int wait_cycle = 0; wait_cycle < 32; wait_cycle++) begin
        @(posedge clock);
        #1;
        if (lsu_l1d.rready) begin
          check(!lsu_l1d.trap, "L1D trapped on cacheable ROM byte read");
          check(lsu_l1d.rdata == expected, $sformatf(
                "ROM word mismatch addr=%08x got=%08x expected=%08x", addr, lsu_l1d.rdata, expected
                ));
          lsu_l1d.rvalid = 1'b0;
          tick(1);
          return;
        end
      end
      fail($sformatf("timed out waiting for L1D read addr=%08x", addr));
    end
  endtask

  assign l1d_bus.rready = !reset && l1d_bus.arvalid && !bus_rd_pending;

  always_ff @(posedge clock) begin : fake_rom_bus
    if (reset) begin
      bus_rd_pending <= 1'b0;
      bus_rd_addr <= '0;
      l1d_bus.rdata <= '0;
      l1d_bus.rvalid <= 1'b0;
      l1d_bus.rlast <= 1'b1;
      l1d_bus.difftest_skip <= 1'b0;
      l1d_bus.rerr <= 1'b0;
    end else begin
      l1d_bus.rvalid <= bus_rd_pending;
      // An unaligned AXI beat returns only the lanes from ARADDR upwards.
      l1d_bus.rdata <= rom_word(bus_rd_addr) & (32'hffff_ffff << (8 * bus_rd_addr[1:0]));
      l1d_bus.rlast <= 1'b1;
      l1d_bus.difftest_skip <= 1'b0;
      l1d_bus.rerr <= 1'b0;
      if (bus_rd_pending) begin
        bus_rd_pending <= 1'b0;
      end
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        bus_rd_addr <= l1d_bus.araddr;
        bus_rd_pending <= 1'b1;
      end
    end
  end

  initial begin
    init_l1d_inputs();
    lsu_l1d.ralu = `RAPT_ALU_LBU_;
    tick(5);
    reset = 1'b0;
    tick(2);

    for (int i = 0; i < 30; i++) begin
      read_byte_addr(32'h2000_336c + 32'(i));
    end

    cmu_bcast.fence_time = 1'b1;
    tick(1);
    cmu_bcast.fence_time = 1'b0;
    tick(2);

    for (int i = 0; i < 30; i++) begin
      read_byte_addr(32'h2000_336c + 32'(i));
    end

    cmu_bcast.fence_time = 1'b1;
    tick(1);
    cmu_bcast.fence_time = 1'b0;
    tick(2);

    // Last byte first: the miss still has to install the whole word.
    for (int i = 29; i >= 0; i--) begin
      read_byte_addr(32'h2000_336c + 32'(i));
    end

    $display("PASS: L1D byte-ROM xsim checks passed");
    $finish;
  end
endmodule

// ---- tb_l1d_cmo_permissions ----

module tb_l1d_cmo_permissions;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = 64;
  localparam logic [63:0] Vaddr = 64'h0000_0000_4000_0123;
  logic [63:0] Paddr = 64'h0000_0000_8000_0123;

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

  task automatic expect_cmo_success(input string name);
    begin
      exu_l1d.vaddr = Vaddr;
      exu_l1d.walu = `RAPT_CBO_MGMT_WALU;
      exu_l1d.cmo_mgmt = 1'b1;
      exu_l1d.mmu_en = 1'b1;
      exu_l1d.valid = 1'b1;
      #1;
      check(!lsu_l1d.idle, "incoming CMO translation advertised L1D idle");
      check(!exu_l1d.ready, {name, " bypassed registered translation"});
      tick(1);
      check(exu_l1d.ready && !exu_l1d.trap, {name, " did not authorize"});
      tick(1);
      exu_l1d.valid = 1'b0;
      exu_l1d.mmu_en = 1'b0;
      exu_l1d.cmo_mgmt = 1'b0;
      tick(1);
    end
  endtask

  task automatic expect_store_page_fault(
      input logic cmo, input string name,
      input logic [63:0] expected_cause = `RAPT_CAUSE_STORE_PAGE_FAULT);
    begin
      exu_l1d.vaddr = Vaddr;
      exu_l1d.walu = cmo ? `RAPT_CBO_MGMT_WALU : `RAPT_SW_WSTRB;
      exu_l1d.cmo_mgmt = cmo;
      exu_l1d.mmu_en = 1'b1;
      exu_l1d.valid = 1'b1;
      tick(1);
      #1;
      check(exu_l1d.ready && exu_l1d.trap, {name, " did not trap"});
      check(exu_l1d.cause == expected_cause, {name, " reported wrong fault cause"});
      check(!l1d_bus.arvalid && !l1d_bus.awvalid, {
            name, " rejected translated store emitted a bus request"});
      exu_l1d.valid = 1'b0;
      exu_l1d.mmu_en = 1'b0;
      exu_l1d.cmo_mgmt = 1'b0;
      tick(2);
    end
  endtask

  initial begin
    init_l1d_inputs();
    tick(4);
    reset = 1'b0;
    tick(1);
    csr_bcast.dmmu_en = 1'b1;

    // {D,A,G,U,X,W,R}: read-only, A=1, D=0.  CMO management must
    // succeed via load permission while an ordinary store faults.
    install_store_tlb(7'b010_0001);
    expect_cmo_success("read-only A=1,D=0 CMO");
    expect_store_page_fault(1'b0, "ordinary store on read-only D=0 PTE");

    // A=0 is always a CMO page fault, even when R permission is present.
    install_store_tlb(7'b000_0001);
    expect_store_page_fault(1'b1, "CMO with A=0");

    // Execute-only becomes load-permitted under MXR and therefore also
    // authorizes a cache-block management operation.
    install_store_tlb(7'b010_0100);
    expect_store_page_fault(1'b1, "execute-only CMO with MXR=0");
    csr_bcast.mxr = 1'b1;
    expect_cmo_success("execute-only CMO with MXR=1");

    // A/D/R/W in a hot TLB do not override physical ROM/flash write PMA.
    // Cache maintenance still succeeds through ordinary read permission.
    for (int region = 0; region < 2; region++) begin
      Paddr = region == 0 ? 64'h20000123 : 64'h30000123;
      install_store_tlb(7'b110_0011);
      expect_store_page_fault(0, "writable PTE mapped to physical ROM", 7);
      expect_cmo_success("physical ROM CMO via read permission");
    end

    // An older store translation must not wait for a load's stalled bus AR.
    Paddr = 64'h80000123;
    install_store_tlb(7'b110_0011);
    csr_bcast.dmmu_en = 0;
    lsu_l1d.rvalid = 1;
    lsu_l1d.raddr = 'h80002000;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    l1d_bus.rready = 0;
    tick(1);
    check(l1d_bus.arvalid, "load did not hold a pending bus request");
    csr_bcast.dmmu_en = 1;
    expect_cmo_success("CMO concurrent with stalled load");
    check(l1d_bus.arvalid && !lsu_l1d.rready, "translation disturbed stalled load");
    cmu_bcast.flush_pipe = 1;
    lsu_l1d.rvalid = 0;
    tick(1);
    cmu_bcast.flush_pipe = 0;

    // Cancel both before capture and while a translated response is pending.
    for (int after_capture = 0; after_capture < 2; after_capture++) begin
      exu_l1d.vaddr = Vaddr;
      exu_l1d.walu = `RAPT_CBO_MGMT_WALU;
      exu_l1d.cmo_mgmt = 1;
      exu_l1d.mmu_en = 1;
      exu_l1d.valid = 1;
      if (after_capture != 0) tick(1);
      cmu_bcast.flush_pipe = 1;
      #1;
      check(!exu_l1d.ready && !l1d_bus.awvalid, "flushed translation completed a store");
      tick(1);
      exu_l1d.valid = 0;
      exu_l1d.mmu_en = 0;
      cmu_bcast.flush_pipe = 0;
      #1;
      check(!dut.store_check_valid && !exu_l1d.ready, "cancelled response survived flush");
      tick(1);
    end
    expect_cmo_success("CMO retry after response cancellation");

    // A response no longer depends on its CAM entry, nor may an eviction
    // start a duplicate walk for the request completing on this edge.
    exu_l1d.vaddr = Vaddr;
    exu_l1d.walu = `RAPT_CBO_MGMT_WALU;
    exu_l1d.cmo_mgmt = 1;
    exu_l1d.mmu_en = 1;
    exu_l1d.valid = 1;
    tick(1);
    dut.u_dtlb.valid = '0;
    #1;
    check(exu_l1d.ready && !exu_l1d.trap && exu_l1d.paddr == Paddr,
          "TLB eviction changed the captured response");
    check(!dut.ptw_req, "completed translation started a duplicate walk");
    tick(1);
    exu_l1d.valid = 0;
    exu_l1d.mmu_en = 0;
    tick(1);

    $display("PASS: Zicbom R-or-W, A-only PTE permission and store-fault semantics");
    $finish;
  end
endmodule

// diagonal SRAM scoreboard, including partial groups and port conflicts.

// ---- tb_l1d_flush_ordered ----

module tb_l1d_flush_ordered;
  localparam int XLEN = 32;
  localparam logic [31:0] CacheAddr = 32'h8000_0000;
  localparam logic [31:0] MmioAddr = 32'h1000_0000;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic bus_accept;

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
      .clock(clock),
      .cmu_bcast(cmu_bcast),
      .lsu_l1d(lsu_l1d),
      .l1d_bus(l1d_bus),
      .csr_bcast(csr_bcast),
      .pmp_update(pmp_update),
      .exu_l1d(exu_l1d),
      .reset(reset),
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_addr('0),
      .probe_valid_i(1'b0),
      .probe_addr_i('0),
      .probe_release_ready_i(1'b0),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .writeback_drain(1'b0),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0)
  );

  always #5 clock = ~clock;
  assign l1d_bus.rready = bus_accept && l1d_bus.arvalid;

  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"

  task automatic begin_load(input logic [31:0] addr, input logic ordered);
    begin
      lsu_l1d.raddr = addr;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.ordered = ordered;
      lsu_l1d.rvalid = 1'b1;
      tick(1);
      if (addr != MmioAddr || ordered)
        for (int c = 0; c < 20 && !l1d_bus.arvalid && !lsu_l1d.rready; c++) tick(1);
    end
  endtask

  initial begin
    init_l1d_inputs();
    bus_accept = 1'b0;
    tick(5);
    reset = 1'b0;
    tick(2);

    begin_load(MmioAddr, 1'b0);
    check(!l1d_bus.arvalid, "unordered MMIO load issued a bus request");
    for (int c = 0; c < 20 && !lsu_l1d.rretry; c++) tick(1);
    check(lsu_l1d.rretry && !lsu_l1d.rready && !l1d_bus.arvalid,
          "unordered MMIO did not retry without completion or bus side effect");
    tick(1);
    lsu_l1d.rvalid = 0;
    tick(1);
    begin_load(MmioAddr, 1'b1);
    check(l1d_bus.arvalid, "ordered MMIO load did not become issuable");

    lsu_l1d.rvalid = 1'b0;
    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    check(!l1d_bus.arvalid, "flush did not cancel an unaccepted MMIO load");

    begin_load(CacheAddr, 1'b0);
    check(l1d_bus.arvalid, "cacheable load was incorrectly blocked by ordered permit");
    lsu_l1d.rvalid = 1'b0;
    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    check(!l1d_bus.arvalid, "flush did not cancel an unaccepted cacheable load");

    bus_accept = 1'b1;
    begin_load(CacheAddr, 1'b0);
    check(l1d_bus.arvalid && l1d_bus.rready, "cacheable load was not offered for acceptance");
    tick(1);
    bus_accept = 1'b0;
    lsu_l1d.rvalid = 1'b0;
    check(!l1d_bus.arvalid, "accepted load request was reissued");

    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    tick(2);
    check(!l1d_bus.arvalid, "killed accepted load escaped its drain state");

    l1d_bus.rdata = 32'hdead_beef;
    l1d_bus.rvalid = 1'b1;
    tick(1);
    check(!lsu_l1d.rready, "killed load produced architectural completion");
    l1d_bus.rvalid = 1'b0;
    tick(1);

    begin_load(CacheAddr, 1'b0);
    check(l1d_bus.arvalid, "killed refill populated the cache");
    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    lsu_l1d.rvalid = 1'b0;

    lsu_l1d.atomic_lock = 1'b1;
    begin_load(CacheAddr + 32'h40, 1'b0);
    check(l1d_bus.arvalid, "LR miss did not issue a bus request");
    check(!exu_l1d.reservation_valid, "LR established reservation before AR acceptance");
    bus_accept = 1'b1;
    tick(1);
    bus_accept = 1'b0;
    check(!exu_l1d.reservation_valid, "LR established reservation before its response");

    lsu_l1d.atomic_lock = 1'b0;
    l1d_bus.rdata = 32'h1234_5678;
    l1d_bus.rvalid = 1'b1;
    tick(1);
    l1d_bus.rvalid = 1'b0;
    lsu_l1d.rvalid = 1'b0;
    check(exu_l1d.reservation_valid, "LR ownership was lost while awaiting its response");
    check(exu_l1d.reservation == CacheAddr + 32'h40, "LR reserved the wrong address");
    tick(1);

    exu_l1d.reservation_clear = 1'b1;
    tick(1);
    exu_l1d.reservation_clear = 1'b0;
    check(!exu_l1d.reservation_valid, "reservation clear did not take effect");

    lsu_l1d.atomic_lock = 1'b1;
    begin_load(CacheAddr + 32'h40, 1'b0);
    lsu_l1d.atomic_lock = 1'b0;
    tick(1);
    check(exu_l1d.reservation_valid, "LR cache-hit ownership was not latched");
    check(exu_l1d.reservation == CacheAddr + 32'h40, "LR cache hit reserved the wrong address");
    lsu_l1d.rvalid = 1'b0;

    exu_l1d.reservation_clear = 1'b1;
    tick(1);
    exu_l1d.reservation_clear = 1'b0;
    lsu_l1d.atomic_lock = 1'b1;
    bus_accept = 1'b1;
    begin_load(CacheAddr + 32'h80, 1'b0);
    tick(1);
    bus_accept = 1'b0;
    lsu_l1d.atomic_lock = 1'b0;
    lsu_l1d.rvalid = 1'b0;
    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    l1d_bus.rvalid = 1'b1;
    tick(1);
    l1d_bus.rvalid = 1'b0;
    check(!exu_l1d.reservation_valid, "killed LR established a reservation");

    $display("PASS: L1D flush and ordered-access xsim checks passed");
    $finish;
  end
endmodule

// ---- tb_l1d_io_size ----
module tb_l1d_io_size;
  localparam int XLEN = 64;
  logic [63:0] physical_page;
  // The first PTW read returns a 1 GiB leaf for VA[38:30] == 1. RAM maps to
  // the gigapage at 0x80000000; the device case uses the gigapage at 0 and
  // offsets VA into the UART/peripheral window at 0x10000000.
  localparam logic [63:0] RamVa = 64'h40000000;
  localparam logic [63:0] DeviceVa = 64'h50000000;
  logic [63:0] va;
  logic clock = 0, reset = 1;
  `include "tb_l1d_harness.svh"
  always #5 clock = ~clock;
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"
  logic [1:0] pte_pbmt;
  logic allow_data;
  logic pending_ptw;
  logic [63:0] response_data, data_value;
  int delay_count, data_reads, ptw_reads;
  assign l1d_bus.rready = l1d_bus.arvalid && delay_count == 0 && (l1d_bus.ar_ptw || allow_data);
  always_ff @(posedge clock) begin
    if (reset) begin
      delay_count <= 0;
      data_reads <= 0;
      ptw_reads <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        pending_ptw <= l1d_bus.ar_ptw;
        response_data <= l1d_bus.ar_ptw
            ? ((physical_page >> 2) | 64'hcf | (64'(pte_pbmt) << 61)) : data_value;
        if (l1d_bus.ar_ptw) ptw_reads <= ptw_reads + 1;
        else data_reads <= data_reads + 1;
        delay_count <= 4;
      end else if (delay_count > 0) begin
        delay_count <= delay_count - 1;
        if (delay_count == 1) begin
          l1d_bus.rdata <= response_data;
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
        end
      end
    end
  end
  task automatic run_case(input int attr, input bit store, input bit misaligned, input bit device);
    int before_data, before_ptw;
    reset = 1;
    init_l1d_inputs();
    allow_data = 1;
    pte_pbmt = 2'(attr);
    physical_page = device ? 64'h00000000 : 64'h80000000;
    va = device ? DeviceVa : RamVa;
    data_value = 64'h1122334455667788;
    tick(4);
    reset = 0;
    pmp_update.addr_we = 1;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 1;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.cfg_x = 1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_napot = 1;
    tick(1);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    tick(2);
    csr_bcast.mprv = 1;
    csr_bcast.mpp = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.menvcfg_pbmte = 1;
    csr_bcast.satp_ppn = 'h80001;
    for (int hit = 0; hit < 2; hit++) begin
      before_data = data_reads;
      before_ptw = ptw_reads;
      // Aligned address represents a split beat of an unaligned instruction.
      lsu_l1d.raddr = va;
      lsu_l1d.ralu = `RAPT_ALU_LD__;
      lsu_l1d.rmisaligned = misaligned;
      lsu_l1d.ordered = 1;
      lsu_l1d.rvalid = !store;
      exu_l1d.vaddr = va;
      exu_l1d.walu = `RAPT_SD_WSTRB;
      exu_l1d.misaligned = misaligned;
      exu_l1d.mmu_en = store;
      exu_l1d.valid = store;
      for (int c = 0; c < 100; c++) begin
        #1;
        if ((store && exu_l1d.ready) || (!store && lsu_l1d.rready)) begin
          check((store ? exu_l1d.trap : lsu_l1d.trap) == ((attr == 2 || device) && misaligned),
                "wrong IO size fault decision");
          if ((attr == 2 || device) && misaligned) begin
            check((store ? exu_l1d.cause : lsu_l1d.cause) == (store ? 7 : 5),
                  "IO misalignment must raise access fault");
            check(data_reads == before_data, "faulting IO issued a data read");
          end
          check(!l1d_bus.wvalid, "translation issued a write");
          check(ptw_reads == before_ptw + (hit == 0 ? 1 : 0), "missing PTW/TLB coverage");
          tick(1);
          lsu_l1d.rvalid = 0;
          exu_l1d.valid = 0;
          exu_l1d.mmu_en = 0;
          tick(4);
          break;
        end
        if ((attr == 2 || device) && misaligned)
          check(!l1d_bus.arvalid || l1d_bus.ar_ptw, "IO over-read request presented");
        if (c == 99) fail("IO size check timeout");
        tick(1);
      end
    end
  endtask
  initial begin
    for (int device = 0; device < 2; device++)
    for (int attr = 0; attr <= 2; attr++)
    for (int store = 0; store < 2; store++)
    for (int misaligned = 0; misaligned < 2; misaligned++)
    run_case(attr, 1'(store), 1'(misaligned), 1'(device));
    $display("PASS: RAM/device PMA/NC/IO load/store original alignment, PTW/TLB, no IO over-read");
    $finish;
  end
endmodule

// ---- tb_l1d_load_contract ----
// ---- tb_l1d_load_pbmt ----
module tb_l1d_load_pbmt;
  localparam int XLEN = 64;
  localparam logic [63:0] PA = 64'h80000000;
  localparam logic [63:0] VA = 64'h40000000;
  logic clock = 0, reset = 1;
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
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_error(),
      .writeback_idle(),
      .writeback_drain(1'b0),
      .probe_valid_i(1'b0),
      .probe_addr_i('0),
      .probe_ready_o(),
      .probe_release_valid_o(),
      .probe_release_addr_o(),
      .probe_release_data_o(),
      .probe_release_ready_i(1'b0),
      .release_valid_o(),
      .release_addr_o(),
      .release_data_o(),
      .release_has_data_o(),
      .release_mask_o(),
      .release_last_o(),
      .release_ready_i(1'b0),
      .release_ack_i(1'b0),
      .probe_window_i(1'b0),
      .writeback_bus_pending_o(),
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
  logic [1:0] pte_pbmt;
  logic allow_data;
  logic pending_ptw;
  logic [63:0] response_data, data_value;
  int delay_count, data_reads, ptw_reads;
  assign l1d_bus.rready = l1d_bus.arvalid && delay_count == 0 && (l1d_bus.ar_ptw || allow_data);
  always_ff @(posedge clock) begin
    if (reset) begin
      delay_count <= 0;
      data_reads <= 0;
      ptw_reads <= 0;
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      l1d_bus.rdata <= 0;
    end else begin
      l1d_bus.rvalid <= 0;
      l1d_bus.ptw_rvalid <= 0;
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        pending_ptw <= l1d_bus.ar_ptw;
        response_data <= l1d_bus.ar_ptw ? ((PA >> 2) | 64'hcf | (64'(pte_pbmt) << 61)) : data_value;
        if (l1d_bus.ar_ptw) ptw_reads <= ptw_reads + 1;
        else data_reads <= data_reads + 1;
        delay_count <= 4;
      end else if (delay_count > 0) begin
        delay_count <= delay_count - 1;
        if (delay_count == 1) begin
          l1d_bus.rdata <= response_data;
          l1d_bus.rvalid <= !pending_ptw;
          l1d_bus.ptw_rvalid <= pending_ptw;
        end
      end
    end
  end
  task automatic finish_read(input logic [63:0] expected);
    for (int c = 0; c < 100; c++) begin
      #1;
      if (lsu_l1d.rready) begin
        check(!lsu_l1d.trap && lsu_l1d.rdata == expected, "read returned cache data or fault");
        tick(1);
        lsu_l1d.rvalid = 0;
        tick(4);
        return;
      end
      tick(1);
    end
    fail("load response timeout");
  endtask
  task automatic run_case(input int attr, input bit hot, input bit byte_load, input bit cancel);
    int before_data, before_ptw;
    reset = 1;
    init_l1d_inputs();
    allow_data = 1;
    pte_pbmt = 2'(attr);
    data_value = 64'h1122334455667788;
    tick(4);
    reset = 0;
    // Permit data and PTW access in S effective privilege.
    pmp_update.addr_we = 1;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 1;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.cfg_x = 1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_napot = 1;
    tick(1);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    tick(2);
    if (hot) begin
      lsu_l1d.raddr = PA;
      lsu_l1d.ralu = `RAPT_ALU_LD__;
      lsu_l1d.rvalid = 1;
      finish_read(data_value);
    end
    before_data = data_reads;
    before_ptw = ptw_reads;
    csr_bcast.mprv = 1;
    csr_bcast.mpp = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.menvcfg_pbmte = 1;
    csr_bcast.satp_ppn = 'h80001;
    lsu_l1d.raddr = VA;
    lsu_l1d.ralu = byte_load ? `RAPT_ALU_LBU_ : `RAPT_ALU_LD__;
    lsu_l1d.ordered = 0;
    lsu_l1d.rvalid = 1;
    allow_data = 0;
    for (int c = 0; c < 100 && !lsu_l1d.rretry; c++) tick(1);
    check(lsu_l1d.rretry, "typed unordered request did not release ownership");
    check(ptw_reads == before_ptw + 1, "test did not perform one real page walk");
    check(data_reads == before_data && !l1d_bus.arvalid && !lsu_l1d.rready,
          "unretired typed request accessed memory or hit a cached alias");
    // A deferred request has no data-side effect. Its TLB payload retains
    // the original type even if the backing PTE changes before replay.
    pte_pbmt = 2'(3 - attr);
    if (cancel) begin
      cmu_bcast.flush_pipe = 1;
      tick(1);
      lsu_l1d.rvalid = 0;
      cmu_bcast.flush_pipe = 0;
      tick(5);
      check(data_reads == before_data, "cancelled IO request caused a data read");
      return;
    end
    tick(1);
    lsu_l1d.rvalid = 0;
    tick(1);
    lsu_l1d.ordered = 1;
    lsu_l1d.rvalid = 1;
    for (int c = 0; c < 20 && !l1d_bus.arvalid; c++) tick(1);
    // Change the live enable only after the replay captured translation.
    csr_bcast.menvcfg_pbmte = 0;
    for (int c = 0; c < 5; c++) begin
      #1;
      check(
          l1d_bus.arvalid && !l1d_bus.ar_ptw && l1d_bus.rpbmt == 2'(attr)
            && l1d_bus.araddr == PA && l1d_bus.rstrb == (byte_load ? 8'h01 : 8'hff),
          "held request lost PBMT, PA or access size");
      l1d_bus.arlen = 0;
      l1d_bus.noallocate = 0;
      tick(1);
    end
    data_value = 64'h99;
    allow_data = 1;
    finish_read(data_value);
    check(data_reads == before_data + 1, "typed read was duplicated or skipped");
    // A second request hits the TLB, but still must miss the data cache.
    lsu_l1d.rvalid = 1;
    data_value = 64'h77;
    finish_read(data_value);
    check(ptw_reads == before_ptw + 1 && data_reads == before_data + 2,
          "TLB hit lost type or NC/IO response allocated cache data");
  endtask
  initial begin
    for (int attr = 1; attr <= 2; attr++)
    for (int hot = 0; hot < 2; hot++)
    for (int bytes = 0; bytes < 2; bytes++) run_case(attr, 1'(hot), 1'(bytes), 0);
    run_case(2, 1, 1, 1);
    $display(
        "PASS: PTW/TLB typed loads bypass cold/hot cache, retain attrs, await order and cancel safely");
    $finish;
  end
endmodule

// ---- tb_l1d_page_permissions ----
module tb_l1d_page_permissions;
  localparam int XLEN = `RAPT_XLEN;
  csr_bcast_if csr_bcast ();
  rapt_pkg::mem_context_t check_context;
  assign check_context = '{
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
  pmp_state_if pmp_state ();
  logic tlb_hit, stlb_hit;
  logic [6:0] dtlb_pte, dstlb_pte, ptw_result_pte;
  logic pf_load_tlb, pf_store_tlb, pf_load_ptw, pf_store_ptw;
  rapt_l1d_access #(
      .XLEN(XLEN)
  ) dut (
      .load_context(check_context),
      .store_context(check_context),
      .ptw_context(check_context),
      .pmp_state(pmp_state),
      .load_addr(XLEN'('h80000000)),
      .store_addr(XLEN'('h80000000)),
      .ptw_addr(XLEN'('h80001000)),
      .ptw_check_active(1'b0),
      .load_size_m1(4'd1),
      .store_walu(8'(`RAPT_SH_WSTRB)),
      .cmo_mgmt(1'b0),
`ifdef RAPT_H_EXTENSION
      .load_exec(1'b0),
      .ptw_exec(1'b0),
`endif
      .tlb_hit(tlb_hit),
      .stlb_hit(stlb_hit),
      .dtlb_pte(dtlb_pte),
      .dstlb_pte(dstlb_pte),
      .ptw_result_pte(ptw_result_pte),
      .pmp_load_fault(),
      .load_unmapped_fault(),
      .pmp_store_fault_mmu(),
      .store_unmapped_fault_mmu(),
      .pmp_ptw_fault(),
      .pf_load_tlb(pf_load_tlb),
      .pf_store_tlb(pf_store_tlb),
      .pf_load_ptw(pf_load_ptw),
      .pf_store_ptw(pf_store_ptw)
  );
  function automatic bit allowed(input logic [6:0] flags, input bit store, input int effective,
                                 input bit sum, mxr);
    bit domain;
    domain = effective == 0 ? flags[3] : (effective == 1 ? (!flags[3] || sum) : 1'b1);
    return domain && flags[5] && (store ? (flags[1] && flags[6]) : (flags[0] || (mxr && flags[2])));
  endfunction
  int cases = 0;
  initial begin
    int effective;
    pmp_state.pmp_raw_addr = '{default:'0};
    pmp_state.pmp_napot_mask = '{default:1};
    pmp_state.pmp_cfg_r='0;
    pmp_state.pmp_cfg_w='0;
    pmp_state.pmp_cfg_x='0;
    pmp_state.pmp_cfg_l='0;
    pmp_state.pmp_mode_off='1;
    pmp_state.pmp_mode_tor='0;
    pmp_state.pmp_mode_na4='0;
    pmp_state.pmp_mode_napot='0;
    for (int current_priv = 0; current_priv < 3; current_priv++)
    for (int previous_priv = 0; previous_priv < 3; previous_priv++)
    for (int mprv = 0; mprv < 2; mprv++)
    for (int sum = 0; sum < 2; sum++)
    for (int mxr = 0; mxr < 2; mxr++)
    for (int hits = 0; hits < 4; hits++)
    for (int flags = 0; flags < 128; flags++) begin
      csr_bcast.priv = current_priv == 2 ? 2'd3 : 2'(current_priv);
      csr_bcast.mpp = previous_priv == 2 ? 2'd3 : 2'(previous_priv);
      csr_bcast.mprv = 1'(mprv);
      csr_bcast.sum = 1'(sum);
      csr_bcast.mxr = 1'(mxr);
      effective = current_priv == 2 && mprv != 0 ? int'(csr_bcast.mpp) : int'(csr_bcast.priv);
      tlb_hit=hits[0];
      stlb_hit=hits[1];
      // Different patterns expose accidental wiring between ports.
      dtlb_pte=7'(flags);
      dstlb_pte=7'(flags)^7'h55;
      ptw_result_pte=7'(flags)^7'h2a;
      #1;
      if (pf_load_tlb !== (tlb_hit && !allowed(
              dtlb_pte, 0, effective, 1'(sum), 1'(mxr)
          )) || pf_store_tlb !== (stlb_hit && !allowed(
              dstlb_pte, 1, effective, 1'(sum), 1'(mxr)
          )) || pf_load_ptw !== !allowed(
              ptw_result_pte, 0, effective, 1'(sum), 1'(mxr)
          ) || pf_store_ptw !== !allowed(
              ptw_result_pte, 1, effective, 1'(sum), 1'(mxr)
          ))
        $fatal(
            1,
            "page permissions priv=%0d mpp=%0d mprv=%0d SUM=%0d MXR=%0d hits=%0d flags=%h",
            csr_bcast.priv,
            csr_bcast.mpp,
            mprv,
            sum,
            mxr,
            hits,
            flags
        );
      cases++;
    end
    if (cases != 36864) $fatal(1, "permission coverage count");
    $display("PASS: L1D half page permissions XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_l1d_pma ----
module tb_l1d_pma;
  function automatic int tlb_slot(input logic [`RAPT_XLEN-1:0] vpn);
    return `RAPT_DTLB_WAYS == 0 ? 0
        : int'(vpn) % (`RAPT_DTLB_ENTRIES / (`RAPT_DTLB_WAYS == 0 ? 1 : `RAPT_DTLB_WAYS));
  endfunction
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `include "tb_l1d_defaults.svh"
  logic [XLEN-1:0] pa, va;
  bit sram_path;
  initial begin
    sram_path = $test$plusargs("SRAM");
    for (int translated = 0; translated < 2; translated++)
    for (int region = 0; region < (sram_path ? 2 : 3); region++)
    for (int kind = 0; kind < (sram_path ? 3 : 1); kind++) begin
      if (sram_path && kind == 2 && !translated) continue;
      reset = 1;
      init_l1d_inputs();
      lsu_l1d.rvalid_b=0;
      l1d_bus.rready=1;
      tick(3);
      reset = 0;
      tick(1);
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
      if (sram_path) pa = region == 0 ? XLEN'('h0f002000) : XLEN'('h0f00f000);
      else
        pa = region == 0 ? XLEN'('h02000000) : region == 1 ? XLEN'('h20001000) : XLEN'('h30001000);
      va=translated ? XLEN'('h40000000) : pa;
      csr_bcast.dmmu_en=1'(translated);
      if (translated) begin
        csr_bcast.priv=`RAPT_PRIV_S;
        dut.u_dtlb.valid[tlb_slot(va>>12)]=1;
        dut.u_dtlb.vtags[tlb_slot(va>>12)]=$bits(dut.u_dtlb.vtags[tlb_slot(va>>12)])'(va>>12);
        dut.u_dtlb.ptags[tlb_slot(va>>12)]=$bits(dut.u_dtlb.ptags[tlb_slot(va>>12)])'(pa>>12);
        dut.u_dtlb.asids[tlb_slot(va>>12)]='0;
        dut.u_dtlb.ptes[tlb_slot(va>>12)]=7'b1100011;
        dut.u_dtlb.verdicts[tlb_slot(va>>12)] = '0;

      end
      lsu_l1d.raddr=va;
      lsu_l1d.ralu=2'b10;
      lsu_l1d.atomic_lock=sram_path ? kind==1 : 1;
      lsu_l1d.ordered=1;
      lsu_l1d.rvalid=!sram_path || kind!=2;
      exu_l1d.vaddr=va;
      exu_l1d.walu=`RAPT_SW_WSTRB;
      exu_l1d.valid=sram_path && kind==2;
      exu_l1d.mmu_en=sram_path && kind==2;
      for (int n = 0; n < 30; n++) begin
        #1;
        check(!l1d_bus.arvalid && !l1d_bus.awvalid,
              sram_path ? "SRAM hole access issued external access" : "unsupported LR issued external access");
        check(!exu_l1d.reservation_valid,
              sram_path ? "SRAM hole access established reservation" : "unsupported LR established reservation");
        if (sram_path && kind == 2 ? exu_l1d.trap : lsu_l1d.trap) break;
        tick(1);
      end
      if (sram_path) begin
        check(
            kind == 2 ? (exu_l1d.trap && exu_l1d.cause == 7) : (lsu_l1d.trap && lsu_l1d.cause == 5),
            "SRAM hole must raise access fault");
      end else
        check(lsu_l1d.trap && lsu_l1d.cause == 5, "LR PMA denial did not report load access fault");
    end
    $display("PASS: %s L1D PMA denial before bus/reservation",
             sram_path ? "SRAM-hole" : "LR-device");
    $finish;
  end
endmodule
