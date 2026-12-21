`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_ptw_global ----
`include "rapt.svh"

module tb_ptw_global;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Levels = XLEN == 64 ? 3 : 2;
  localparam int VpnBits = XLEN == 64 ? 9 : 10;
  logic clock = 0, reset = 1;
  logic flush_pwc = 0;
  logic req_valid = 0, kill = 0, mmu_en = 1, sbe = 0, req_store = 0;
  logic [XLEN-1:0] vaddr = 'h12345000;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn = 'h100;
  logic bus_arvalid, bus_arready = 0, bus_rvalid = 0;
  logic [XLEN-1:0] bus_araddr, bus_rdata = 0;
  logic done, fault, busy;
  logic [XLEN-1:10] result_ptag;
  logic [XLEN-1:12] result_vtag;
  logic [6:0] result_pte;
  logic pbmte = 0, sv48 = 0;
  logic [1:0] result_pbmt;
  logic [2:0] result_level;
  logic access_fault;
`ifdef RAPT_H_EXTENSION
  logic guest_en = 0, vs_en = 0, vs_sv48 = 0, g_sv48 = 0;
  logic [43:0] vsatp_ppn = 0;
  logic guest_fault, fault_ptw;
  logic [63:2] fault_gpa;
  logic [2:0] result_g_perm;
  localparam logic [63:0] GRoot = 64'h0040_0000;
`endif
  rapt_ptw #(
      .XLEN(XLEN)
  ) dut (
      .asid('0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1),
      .access_fault,
`ifdef RAPT_H_EXTENSION
      .guest_en,
      .vs_en,
      .vsatp_ppn,
      .vs_sv48,
      .g_en(guest_en),
      .hgatp_ppn(GRoot[55:12]),
      .g_sv48,
      .vs_priv_s(1'b1),
      .vs_sum(1'b0),
      .vs_mxr(1'b0),
      .vs_pbmte(1'b0),
      .g_mxr(1'b0),
      .req_exec(1'b0),
      .guest_fault,
      .fault_gpa,
      .fault_ptw,
      .result_g_perm,
`endif
      .clock,
      .reset,
      .flush_pwc,
      .req_valid,
      .kill,
      .vaddr,
      .satp_ppn,
      .sv48,
      .mmu_en,
      .pbmte,
      .sbe,
      .req_store,
      .bus_arvalid,
      .bus_araddr,
      .bus_arready,
      .bus_rvalid,
      .bus_rdata,
      .done,
      .fault,
      .result_ptag,
      .result_vtag,
      .result_pte,
      .result_pbmt,
      .result_level,
      .busy
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"

  task automatic start_walk;
    req_valid = 1;
    tick(1);
    req_valid = 0;
    check(busy && bus_arvalid, "walk did not start");
  endtask

  task automatic respond(input logic [XLEN-1:0] pte);
    check(bus_arvalid, "missing next-level PTE request");
    bus_arready = 1;
    tick(1);
    bus_arready = 0;
    tick(2);
    check(busy && !bus_arvalid, "PTW did not hold response ownership");
    bus_rdata = pte;
    bus_rvalid = 1;
    tick(1);
    bus_rvalid = 0;
  endtask

`ifdef RAPT_H_EXTENSION
  // Check each implicit G-stage walk independently. The x4 root consumes
  // eleven bits, while all subsequent levels consume nine.
  task automatic g_walk(input logic [63:0] gpa, input logic [63:0] host_page,
                        input bit implicit_read);
    logic [63:0] base, slot;
    int top;
    top = g_sv48 ? 3 : 2;
    base = GRoot;
    for (int level = top; level >= 0; level--) begin
      slot = (gpa >> (12 + 9 * level)) & (level == top ? 64'h7ff : 64'h1ff);
      check(bus_araddr == base + 8 * slot, $sformatf(
            "G PTE address level=%0d GPA=%h got=%h expected=%h",
            level,
            gpa,
            bus_araddr,
            base + 8 * slot
            ));
      base = GRoot + ((64'(top) - 64'(level) + 1) << 16);
      if (level != 0) respond((base >> 2) | 1);
      else respond((host_page >> 2) | (implicit_read ? 64'h53 : 64'hd7));
    end
  endtask

  task automatic check_g_fault(input logic [63:0] gpa, input bit implicit_read);
    check(fault && guest_fault && !access_fault && !done && !busy && !bus_arvalid,
          "GPA overflow issued a read or raised the wrong fault");
    check(fault_ptw == implicit_read && fault_gpa == gpa[63:2], "wrong guest trap payload");
    tick(1);
    check(!fault && !guest_fault, "guest fault was not a pulse");
  endtask

  task automatic two_stage(input bit vs48, input bit g48, input bit overflow);
    logic [63:0] prefix, vs_page, host_page, offset, target;
    vs_sv48 = vs48;
    g_sv48 = g48;
    vs_en = 1;
    req_store = 1;
    vaddr = vs48 ? 64'hffff_c2aa_abcd_53ac : 64'h0000_002a_abcd_53ac;
    prefix = 64'h603 << (g48 ? 39 : 30);
    vs_page = prefix | 64'h0240_1000;
    vsatp_ppn = vs_page[55:12];
    host_page = 64'h8100_0000;
    target = (overflow ? (64'd1 << 50) : prefix) | 64'h0356_7000;
    start_walk();
    for (int level = vs48 ? 3 : 2; level >= 0; level--) begin
      offset = ((vaddr >> (12 + 9 * level)) & 64'h1ff) * 8;
      g_walk(vs_page + offset, host_page, 1);
      check(bus_araddr == host_page + offset, "wrong translated VS PTE address");
      vs_page += 64'h1000;
      host_page += 64'h1000;
      if (level != 0) respond((vs_page >> 2) | 1);
      else respond((target >> 2) | 64'hcf);
    end
    target |= 64'(vaddr[11:0]);
    if (overflow) check_g_fault(target, 0);
    else begin
      g_walk(target, 64'h8234_5000, 0);
      check(done && !busy && !fault && !guest_fault && !access_fault, "two-stage walk failed");
      check(result_ptag == 'h82345 && result_vtag == vaddr[63:12] && result_level == 0,
            "wrong VS/G translation");
      check(result_pte == 7'h67 && result_g_perm == 3'b101, "VS/G permissions confused");
    end
  endtask
`endif

  initial begin
    tick(4);
    reset = 0;
    tick(1);
    // Every leaf size, and each placement/combination of G along its path.
    // Alternate global/local requests to expose leaked state between walks.
    for (int leaf = 0; leaf < Levels; leaf++) begin
      for (int mask = (1 << Levels) - 1; mask >= 0; mask--) begin
        automatic logic expected_g = 0;
        automatic logic [XLEN-1:0] page_mask = (XLEN'(1) << (12 + VpnBits*leaf)) - 1;
        start_walk();
        for (int level = Levels - 1; level >= leaf; level--) begin
          automatic logic g = ((mask >> level) & 1) != 0;
          expected_g |= g;
          if (level == leaf) respond((XLEN'('h80000000) >> 2) | XLEN'('hcf) | (XLEN'(g) << 5));
          else respond((XLEN'('h200000) >> 2) | XLEN'(1) | (XLEN'(g) << 5));
        end
        check(done && !fault && !busy, "legal global/local walk failed");
        check(result_pte[4] == expected_g, "ancestor/leaf G was lost or leaked");
        check(XLEN'(result_ptag) == ((XLEN'('h80000000) | (vaddr & page_mask)) >> 12),
              "superpage physical translation changed");
        check(result_vtag == vaddr[XLEN-1:12], "walk returned the wrong virtual tag");
        flush_pwc = 1;
        tick(1);
        flush_pwc = 0;
      end
    end
    // D/A/U are reserved on non-leaves even if G is valid there.
    for (int badbit = 4; badbit <= 7; badbit++) begin
      if (badbit != 5) begin
        for (int badlevel = 1; badlevel < Levels; badlevel++) begin
          start_walk();
          for (int level = Levels - 1; level > badlevel; level--)
          respond((XLEN'('h200000) >> 2) | XLEN'('h21));
          respond((XLEN'('h200000) >> 2) | XLEN'('h21) | (XLEN'(1) << badbit));
          check(fault && !done && !busy, "reserved non-leaf D/A/U did not fault");
          tick(1);
        end
      end
    end
    // Cancel after accumulating G; drain the already accepted leaf response.
    start_walk();
    for (int level = Levels - 1; level > 0; level--) respond((XLEN'('h200000) >> 2) | XLEN'('h21));
    bus_arready = 1;
    tick(1);
    bus_arready = 0;
    kill = 1;
    tick(1);
    kill = 0;
    tick(2);
    bus_rvalid = 1;
    bus_rdata = (XLEN'('h80000000) >> 2) | XLEN'('hcf);
    tick(1);
    bus_rvalid = 0;
    check(!done && !fault && !busy, "killed walk published a translation");
    flush_pwc = 1;
    tick(1);
    flush_pwc = 0;
    start_walk();
    respond((XLEN'('h80000000) >> 2) | XLEN'('hcf));
    check(done && !fault && !result_pte[4], "killed ancestor G leaked into next walk");
    if (XLEN == 64) begin
      // Exercise Sv39 non-leaf LVL1 PDE Page Walk Cache hit and flush_pwc.
      flush_pwc = 1;
      tick(1);
      flush_pwc = 0;
      vaddr = XLEN'('h12345000);
      start_walk();
      respond((XLEN'('h200000) >> 2) | XLEN'('h21));
      respond((XLEN'('h300000) >> 2) | XLEN'('h01));
      respond((XLEN'('h80000000) >> 2) | XLEN'('hcf));
      check(done && !fault && result_pte[4], "initial PWC warm walk lost ancestor G");
      tick(1);
      // Neighboring 4 KiB page in same 2 MiB region jumps directly to LVL0_REQ.
      vaddr = XLEN'('h12346000);
      start_walk();
      check(bus_araddr == XLEN'('h300000 + 8 * 'h146), "PWC hit did not issue LVL0 PTE address");
      respond((XLEN'('h80001000) >> 2) | XLEN'('hcf));
      check(done && !fault && result_pte[4], "PWC hit did not complete in 1 read with G");
      // Architectural flush_pwc invalidates PWC so next walk re-reads LVL2.
      flush_pwc = 1;
      tick(1);
      flush_pwc = 0;
      start_walk();
      check(bus_araddr == XLEN'('h100000), "flush_pwc did not invalidate cached LVL1 PDE");
      respond((XLEN'('h80000000) >> 2) | XLEN'('hcf));
      check(done && !fault && !result_pte[4], "post-flush walk retained stale PWC state");

      // Sv48 dual-mode walks: 4-level 4 KiB, 2 MiB, 1 GiB, 512 GiB terapage,
      // misaligned terapage fault, non-canonical bit-47 fault, and 3-level PWC skip.
      sv48 = 1'b1;
      flush_pwc = 1;
      tick(1);
      flush_pwc = 0;
      // 48-bit user VA outside Sv39 range (VPN[3] = 0x55 -> bit 45 set).
      vaddr = XLEN'(64'h0000_2a80_1234_5000);
      start_walk();
      check(bus_araddr == XLEN'('h100000 + 8 * 'h55), "Sv48 LVL3 root PTE address mismatch");
      respond((XLEN'('h200000) >> 2) | XLEN'('h21));  // LVL3 non-leaf with G=1
      check(bus_araddr == XLEN'('h200000 + 8 * 'h00), "Sv48 LVL2 PTE address mismatch");
      respond((XLEN'('h300000) >> 2) | XLEN'('h01));  // LVL2 non-leaf
      check(bus_araddr == XLEN'('h300000 + 8 * 'h91), "Sv48 LVL1 PTE address mismatch");
      respond((XLEN'('h400000) >> 2) | XLEN'('h01));  // LVL1 non-leaf (populates PWC)
      check(bus_araddr == XLEN'('h400000 + 8 * 'h145), "Sv48 LVL0 PTE address mismatch");
      respond((XLEN'('h80005000) >> 2) | XLEN'('hcf));
      check(
          done && !fault && result_pte[4] && result_level == 3'd0
          && XLEN'(result_ptag) == (XLEN'('h80005000) >> 12) && result_vtag == vaddr[XLEN-1:12],
          "Sv48 4-level 4 KiB walk failed");
      tick(1);
      // Neighboring 4 KiB page in same 2 MiB region hits Sv48 PWC (skips 3 levels!).
      vaddr = XLEN'(64'h0000_2a80_1234_6000);
      start_walk();
      check(bus_araddr == XLEN'('h400000 + 8 * 'h146), "Sv48 PWC hit did not jump to LVL0");
      respond((XLEN'('h80006000) >> 2) | XLEN'('hcf));
      check(done && !fault && result_pte[4] && XLEN'(result_ptag) == (XLEN'('h80006000) >> 12),
            "Sv48 PWC hit failed");
      tick(1);
      // Same VPN[2:0] in Sv39 must fail canonical check (not alias Sv48 PWC).
      sv48 = 1'b0;
      req_valid = 1;
      tick(1);
      req_valid = 0;
      check(fault && !done && !busy, "Sv48-only VA did not fault in Sv39 mode");
      tick(1);
      // Non-canonical Sv48 VA (bit 47 != bit 48) must fault immediately.
      sv48 = 1'b1;
      vaddr = XLEN'(64'h0000_8000_1234_5000);
      req_valid = 1;
      tick(1);
      req_valid = 0;
      check(fault && !done && !busy, "non-canonical Sv48 VA did not fault");
      tick(1);
      // High canonical Sv48 VA (kernel half) + 512 GiB terapage leaf at LVL3.
      vaddr = XLEN'(64'hffff_8000_0001_2000);
      start_walk();
      check(bus_araddr == XLEN'('h100000 + 8 * 'h100), "Sv48 upper-half LVL3 address mismatch");
      respond((XLEN'('h8000_0000_00) >> 2) | XLEN'('hcf));  // PPN[26:0] == 0 -> aligned 512 GiB
      check(
          done && !fault && result_level == 3'd4
          && XLEN'(result_ptag) == ((XLEN'('h8000_0000_00) | (vaddr & XLEN'('h7f_ffff_ffff))) >> 12)
          && result_vtag == vaddr[XLEN-1:12],
          "Sv48 512 GiB terapage walk failed");
      tick(1);
      // Misaligned 512 GiB terapage (PPN[26:0] != 0) must fault.
      start_walk();
      respond((XLEN'('h8000_0000_00) >> 2) | (XLEN'(1) << 28) | XLEN'('hcf));
      check(fault && !done && !busy, "misaligned Sv48 512 GiB terapage did not fault");
      sv48 = 1'b0;
`ifdef RAPT_H_EXTENSION
      guest_en = 1;
      two_stage(1, 1, 0);
      two_stage(0, 1, 0);
      two_stage(1, 0, 0);
      two_stage(0, 0, 0);
      two_stage(1, 1, 1);

      // An unrepresentable VS root faults on the implicit access itself.
      vsatp_ppn = 44'd1 << 38;
      req_valid = 1;
      tick(1);
      req_valid = 0;
      check_g_fault((64'd1 << 50) | (64'(vaddr[47:39]) << 3), 1);
      vs_en = 0;
      vaddr = 64'h0004_0000_0000_1234;
      req_valid = 1;
      tick(1);
      req_valid = 0;
      check_g_fault(vaddr, 0);
      // Last x4 root slot, with both extra GPA bits set, maps a terapage.
      vaddr = 64'h0003_ff80_8123_4568;
      start_walk();
      check(bus_araddr == GRoot + 64'h3ff8, "Sv48x4 root lost upper GPA bits");
      respond(64'hdf);
      check(
          done && !fault && result_level == 4 && result_ptag == 'h81234
            && result_vtag == vaddr[63:12],
          "Sv48x4 root leaf failed");
      $display("PASS: Sv39/Sv48 VS x Sv39x4/Sv48x4 G walks and GPA overflow");
`endif
    end
    $display("PASS: Sv%0d%s global inheritance, non-leaf reserved bits and kill isolation",
             XLEN == 64 ? 39 : 32, XLEN == 64 ? "/Sv48" : "");
    $finish;
  end
endmodule


// ---- tb_ptw_sv48_fetch ----
`ifdef RAPT_RV64
module tb_ptw_sv48_fetch;
  localparam bit L2Tlb = 1;
  localparam int PcW = `RAPT_PC_BITS_OF(64);
  localparam logic [63:0] Base = 64'hffff_c000_8000_1000;
  localparam logic [63:0] Overflow = Base | (64'd1 << `RAPT_PADDR_BITS);
  `include "tb_l1i_epoch_tasks.svh"

  task automatic expect_overflow(input bit from_l2, input logic [XLEN-1:0] expected_cause);
    bit saw_l2;
    saw_l2 = 0;
    ifu_l1i.pc = PcW'(Overflow);
    cmu_bcast.flush_pipe = 0;
    #1;
    check(dut.l1_tlb_hit != from_l2, "unexpected ITLB residency");
    for (int n = 0; n < 40 && !ifu_l1i.trap; n++) begin
      check(!l1i_bus.arvalid && !ifu_l1i.valid, "overflow escaped to the bus or fetch queue");
      if (l2_rsp[0].valid && l2_rsp[0].hit) begin
        saw_l2 = 1;
        check(l2_rsp[0].level == 4 && l2_rsp[0].ptag == 54'(Overflow[38:12]),
              "shared TLB truncated the overflowing subpage");
      end
      tick(1);
    end
    check(saw_l2 == from_l2, "wrong TLB supplied the overflowing subpage");
    check(ifu_l1i.trap && ifu_l1i.cause == expected_cause && ifu_l1i.tval == Overflow,
          "wrong terapage fault cause or VA");
    cmu_bcast.flush_pipe = 1;
    tick(1);
  endtask

  initial begin
    init_inputs();
    csr_bcast.satp_sv48 = 1;
    ifu_l1i.pc = PcW'(Base);
    tick(3);
    reset = 0;
    wait_for_ptw_request("Sv48 fetch failed to walk");
    check(l1i_bus.araddr == 64'h8000_0c00, "wrong upper-half root PTE");
    accept_ptw_request();
    return_ptw_pte(64'h4b);
    for (int n = 0; n < 32 && !dut.itlb_fill_valid; n++) tick(1);
    check(dut.itlb_fill_valid, "terapage did not fill the ITLB");
    tick(1);
    cmu_bcast.flush_pipe = 1;
    tick(1);
    ifu_l1i.pc = PcW'(Base + 64'h234000);
    #1;
    check(dut.l1_tlb_hit && dut.l1_itlb_ptag == 'h80235, "ITLB reused the fill PPN");
    expect_overflow(0, 1);
    // U-mode may not execute this S-mode leaf, even on an overflowing subpage.
    csr_bcast.priv = `RAPT_PRIV_U;
    expect_overflow(0, 12);
    csr_bcast.priv = `RAPT_PRIV_S;
    // Drop the private TLB only. The same VA must also fault on L2 replay.
    csr_bcast.mmu_mode_flush = 1;
    tick(1);
    csr_bcast.mmu_mode_flush = 0;
    expect_overflow(1, 1);
    $display("PASS: Sv48 ITLB and shared TLB terapage subpage and access faults");
    $finish;
  end
endmodule
`endif

// ---- tb_ptw_kill_drain ----
`include "rapt.svh"

module tb_ptw_kill_drain;
  localparam int XLEN   = `RAPT_XLEN;
  localparam int Levels = XLEN == 64 ? 3 : 2;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic flush_pwc = 1'b0;
  logic req_valid;
  logic kill;
  logic [XLEN-1:0] vaddr;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn;
  logic mmu_en;
  logic sbe;
  logic req_store;
  logic bus_arvalid;
  logic [XLEN-1:0] bus_araddr;
  logic bus_arready;
  logic bus_rvalid;
  logic [XLEN-1:0] bus_rdata;
  logic done;
  logic fault;
  logic [XLEN-1:10] result_ptag;
  logic [XLEN-1:12] result_vtag;
  logic [6:0] result_pte;
  logic busy;

  logic pbmte = 0;
  logic [1:0] result_pbmt;
  logic [2:0] result_level;
  rapt_ptw #(
      .XLEN(XLEN)
  ) dut (
      .asid('0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1),
      .access_fault(),
`ifdef RAPT_H_EXTENSION
      .guest_en(1'b0),
      .vs_en(1'b0),
      .vsatp_ppn('0),
      .vs_sv48(1'b0),
      .g_en(1'b0),
      .hgatp_ppn('0),
      .g_sv48(1'b0),
      .vs_priv_s(1'b0),
      .vs_sum(1'b0),
      .vs_mxr(1'b0),
      .vs_pbmte(1'b0),
      .g_mxr(1'b0),
      .req_exec(1'b0),
      .guest_fault(),
      .fault_gpa(),
      .fault_ptw(),
      .result_g_perm(),
`endif
      .clock,
      .reset,
      .flush_pwc,
      .req_valid,
      .kill,
      .vaddr,
      .satp_ppn,
      .sv48(1'b0),
      .mmu_en,
      .pbmte,
      .sbe,
      .req_store,
      .bus_arvalid,
      .bus_araddr,
      .bus_arready,
      .bus_rvalid,
      .bus_rdata,
      .done,
      .fault,
      .result_ptag,
      .result_vtag,
      .result_pte,
      .result_pbmt,
      .result_level,
      .busy
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic start_walk;
    begin
      req_valid = 1'b1;
      tick(1);
      req_valid = 1'b0;
      check(bus_arvalid, "PTW did not enter request state");
    end
  endtask

  task automatic accept_read;
    check(bus_arvalid, "missing PTE request");
    bus_arready = 1;
    tick(1);
    bus_arready = 0;
    check(busy && !bus_arvalid, "PTE request did not retain response ownership");
  endtask

  task automatic return_pte(input logic [XLEN-1:0] pte);
    bus_rdata=pte;
    bus_rvalid=1;
    tick(1);
    bus_rvalid = 0;
  endtask

  task automatic cancel_at_level(input int level, input int timing, input int payload);
    logic [XLEN-1:0] old_pte, expected_root;
    begin
      reset=1;
      req_valid=0;
      kill=0;
      bus_arready=0;
      bus_rvalid=0;
      satp_ppn='h100;
      vaddr=XLEN'('h40001000);
      tick(3);
      reset = 0;
      tick(1);
      start_walk();
      // Accumulate G in every old ancestor; the replacement walk is local.
      for (int n = Levels - 1; n > level; n--) begin
        accept_read();
        return_pte((XLEN'('h200000) >> 2) | XLEN'('h21));
        check(bus_arvalid && !done && !fault, "old walk stopped before selected level");
      end
      if (timing == 0) begin
        // Even READY high cannot accept an address suppressed by kill.
        kill=1;
        bus_arready=1;
        #1;
        check(!bus_arvalid, "killed unaccepted request escaped with READY high");
        tick(1);
        kill=0;
        bus_arready=0;
        check(!busy && !done && !fault, "unaccepted cancellation did not finish");
        vaddr=XLEN'('h40002000);
        satp_ppn='h300;
        req_valid=1;
      end else begin
        accept_read();
        vaddr=XLEN'('h40002000);
        satp_ppn='h300;
        req_valid=1;
        // Queue a new translation while old ownership drains. These data
        // include a valid global leaf, an invalid PTE and a global pointer.
        case (payload)
          0:old_pte=(XLEN'('h80000000)>>2)|XLEN'('hef);
          1:old_pte='0;
          default:old_pte=(XLEN'('h200000)>>2)|XLEN'('h21);
        endcase
        kill = 1;
        if (timing == 2) begin
          tick(1);
          kill = 0;
          repeat (3) begin
            check(busy && !bus_arvalid && !done && !fault, "new walk overtook cancelled response");
            tick(1);
          end
        end
        return_pte(old_pte);
        kill = 0;
        check(!busy && !done && !fault, "cancelled response escaped as translation/fault");
      end
      tick(1);
      req_valid=0;
      expected_root=XLEN'('h300000)+XLEN'(XLEN==64 ? 8 : 'h400);
      check(bus_arvalid && bus_araddr == expected_root, "replacement used the old root/VA");
      for (int n = Levels - 1; n >= 0; n--) begin
        accept_read();
        return_pte(
            n == 0 ? (XLEN'('h90000000) >> 2) | XLEN'('hcf) : (XLEN'('h400000) >> 2) | XLEN'(1));
        if (n != 0) check(!done && !fault && bus_arvalid, "replacement walk stopped early");
      end
      check(done && !fault && !busy, "replacement walk did not complete");
      check(
          result_ptag==((XLEN'('h90000000))>>12)
          && result_vtag==vaddr[XLEN-1:12] && !result_pte[4],
          "cancelled root/address/global state contaminated replacement");
      tick(1);
      check(!done && !fault, "completion was not a single pulse");
      $display("PASS KILL LEVEL XLEN=%0d level=%0d timing=%0d payload=%0d", XLEN, level, timing,
               payload);
    end
  endtask

  initial begin
    req_valid = 1'b0;
    kill = 1'b0;
    vaddr = 32'h8040_1000;
    satp_ppn = 'h100;
    mmu_en = 1'b1;
    sbe = 1'b0;
    req_store = 1'b0;
    bus_arready = 1'b0;
    bus_rvalid = 1'b0;
    bus_rdata = '0;
    tick(4);
    reset = 1'b0;
    tick(1);

    start_walk();
    kill = 1'b1;
    #1;
    check(!bus_arvalid, "kill did not suppress an unaccepted PTW request");
    tick(1);
    kill = 1'b0;
    check(!busy && !done && !fault, "REQ-killed PTW did not cancel cleanly");

    start_walk();
    bus_arready = 1'b1;
    tick(1);
    bus_arready = 1'b0;
    check(busy && !bus_arvalid, "accepted PTW request did not enter wait state");
    kill = 1'b1;
    tick(1);
    kill = 1'b0;
    check(busy, "WAIT-killed PTW forgot its outstanding response");
    bus_rdata = 32'h1230_0043;
    bus_rvalid = 1'b1;
    tick(1);
    bus_rvalid = 1'b0;
    check(!busy && !done && !fault, "WAIT-killed PTW completed architecturally");

    start_walk();
    bus_arready = 1'b1;
    tick(1);
    bus_arready = 1'b0;
    // Svade: an otherwise-valid megapage leaf with A=0 must fault.  The PTW
    // must not enter the former hardware A/D writeback state.
    bus_rdata = 32'h2000_0003;
    bus_rvalid = 1'b1;
    tick(1);
    bus_rvalid = 1'b0;
    check(fault && !done && !busy, "Sv32 A=0 leaf did not raise a page fault");

    for (int level = 0; level < Levels; level++) begin
      cancel_at_level(level, 0, 0);
      for (int timing = 1; timing <= 2; timing++)
      for (int payload = 0; payload < 3; payload++) cancel_at_level(level, timing, payload);
    end
    $display("PASS: PTW kill/drain every level, replacement ownership, and Svade XLEN=%0d", XLEN);
    $finish;
  end
endmodule


// ---- tb_ptw_pbmt ----
`include "rapt.svh"

module tb_ptw_pbmt;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Levels = XLEN == 64 ? 3 : 2;
  localparam int VpnBits = XLEN == 64 ? 9 : 10;
  logic clock = 0, reset = 1;
  logic flush_pwc = 0;
  logic req_valid = 0, kill = 0, mmu_en = 1, sbe = 0, req_store = 0;
  logic [XLEN-1:0] vaddr = 'h12345000;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn = 'h100;
  logic bus_arvalid, bus_arready = 0, bus_rvalid = 0;
  logic [XLEN-1:0] bus_araddr, bus_rdata = 0;
  logic done, fault, busy;
  logic [XLEN-1:10] result_ptag;
  logic [XLEN-1:12] result_vtag;
  logic [6:0] result_pte;
  logic pbmte = 0, sv48 = 0;
  logic [1:0] result_pbmt;
  logic [2:0] result_level;
  rapt_ptw #(
      .XLEN(XLEN)
  ) dut (
      .asid('0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1),
      .access_fault(),
`ifdef RAPT_H_EXTENSION
      .guest_en(1'b0),
      .vs_en(1'b0),
      .vsatp_ppn('0),
      .vs_sv48(1'b0),
      .g_en(1'b0),
      .hgatp_ppn('0),
      .g_sv48(1'b0),
      .vs_priv_s(1'b0),
      .vs_sum(1'b0),
      .vs_mxr(1'b0),
      .vs_pbmte(1'b0),
      .g_mxr(1'b0),
      .req_exec(1'b0),
      .guest_fault(),
      .fault_gpa(),
      .fault_ptw(),
      .result_g_perm(),
`endif
      .clock,
      .reset,
      .flush_pwc,
      .req_valid,
      .kill,
      .vaddr,
      .satp_ppn,
      .sv48,
      .mmu_en,
      .pbmte,
      .sbe,
      .req_store,
      .bus_arvalid,
      .bus_araddr,
      .bus_arready,
      .bus_rvalid,
      .bus_rdata,
      .done,
      .fault,
      .result_ptag,
      .result_vtag,
      .result_pte,
      .result_pbmt,
      .result_level,
      .busy
  );
  always #5 clock = ~clock;
  `include "tb_common.svh"

  task automatic start_walk;
    req_valid = 1;
    tick(1);
    req_valid = 0;
    check(busy && bus_arvalid, "walk did not start");
  endtask

  task automatic respond(input logic [XLEN-1:0] pte);
    check(bus_arvalid, "missing next-level PTE request");
    bus_arready = 1;
    tick(1);
    bus_arready = 0;
    tick(2);
    check(busy && !bus_arvalid, "PTW did not hold response ownership");
    bus_rdata = pte;
    bus_rvalid = 1;
    tick(1);
    bus_rvalid = 0;
  endtask

  task automatic finish_case(input bit expect_fault, input logic [1:0] expected_pbmt);
    check(!busy, "walk did not terminate");
    check(fault == expect_fault && done != expect_fault, "PBMT legality/fault mismatch");
    if (!expect_fault) begin
      check(result_pbmt == expected_pbmt, "leaf PBMT was lost or corrupted");
      check(result_pte[4], "ancestor G did not survive PBMT parsing");
      check(result_ptag == ((64'h80000000 | (vaddr & page_mask_q)) >> 12),
            "PBMT leaked into physical page number");
    end
    flush_pwc = 1;
    tick(1);
    flush_pwc = 0;
  endtask

  logic [63:0] page_mask_q;
  initial begin
    tick(4);
    reset = 0;
    tick(1);
    // All leaf sizes, PBMTE states, PBMT encodings and load/store A/D states.
    for (int leaf = 0; leaf < 3; leaf++) begin
      page_mask_q = (64'd1 << (12 + 9 * leaf)) - 1;
      for (int en = 0; en < 2; en++) begin
        for (int attr = 0; attr < 4; attr++) begin
          for (int ad = 0; ad < 4; ad++) begin
            for (int store_op = 0; store_op < 2; store_op++) begin
              automatic
              bit
              bad = (attr == 3 || (attr != 0 && en == 0)
                                    || (ad & 1) == 0 || (store_op != 0 && (ad & 2) == 0));
              pbmte = 1'(en);
              req_store = 1'(store_op);
              start_walk();
              // Change the live CSR input before any response: the walk owns
              // its accepted PBMTE, not the current value on the interface.
              pbmte = !pbmte;
              for (int level = 2; level > leaf; level--) respond((64'h200000 >> 2) | 64'h21);
              respond((64'h80000000 >> 2) | 64'h2f | (64'(ad) << 6) | (64'(attr) << 61));
              finish_case(bad, 2'(attr));
            end
          end
        end
      end
    end
    req_store = 0;
    pbmte = 1;
    // PBMT is reserved on each non-leaf level even when enabled.
    for (int level = 1; level <= 2; level++) begin
      for (int attr = 1; attr < 4; attr++) begin
        start_walk();
        if (level == 1) respond((64'h200000 >> 2) | 64'h21);
        respond((64'h200000 >> 2) | 64'h21 | (64'(attr) << 61));
        finish_case(1, 0);
      end
    end
    // Svnapot and all other reserved upper bits remain illegal.
    for (int bitnum = 54; bitnum < 64; bitnum++) begin
      if (bitnum != 61 && bitnum != 62) begin
        start_walk();
        respond((64'h80000000 >> 2) | 64'hef | (64'd1 << bitnum) | (64'd1 << 61));
        finish_case(1, 0);
      end
    end
    // Kill each response owner, including the leaf, then alternate IO/PMA.
    for (int level = 0; level < 3; level++) begin
      pbmte = 1;
      start_walk();
      for (int ancestor = 2; ancestor > level; ancestor--) respond((64'h200000 >> 2) | 64'h21);
      bus_arready = 1;
      tick(1);
      bus_arready = 0;
      kill = 1;
      tick(1);
      kill = 0;
      tick(3);
      bus_rvalid = 1;
      bus_rdata = (64'h80000000 >> 2) | 64'hef | (64'd2 << 61);
      tick(1);
      bus_rvalid = 0;
      check(!done && !fault && !busy, "killed PBMT response was published");
      flush_pwc = 1;
      tick(1);
      flush_pwc = 0;
      pbmte = 0;
      start_walk();
      page_mask_q = (64'd1 << 30) - 1;
      respond((64'h80000000 >> 2) | 64'hef);
      finish_case(0, 0);
    end
    $display("PASS: Svpbmt leaf/enable/A-D matrix, reserved bits, capture and kill isolation");
    $finish;
  end
endmodule


// ---- tb_ptw_pmp_span ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ptw_pmp_span;
  localparam int XLEN = `RAPT_XLEN;
  logic [XLEN-1:0] PteAddr = XLEN'('h80000008);
  csr_bcast_if csr_bcast ();
  rapt_pkg::mem_context_t d_check_context;
  assign d_check_context = '{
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
  logic i_fault, d_fault;
  rapt_l1i_access #(
      .XLEN(XLEN),
      .Lookahead(0)
  ) i_access (
      .csr_bcast,
      .pmp_state,
      .pc_ifu(PteAddr),
      .ptw_araddr(PteAddr),
      .lookahead_n1_addr('0),
      .lookahead_n2_addr('0),
      .lookahead_n3_addr('0),
      .lookahead_n4_addr('0),
      .sram_data_ready(1'b0),
      .is_c(1'b0),
      .tlb_hit(1'b0),
      .itlb_pte('0),
      .ptw_result_pte('0),
      .pf_fetch_tlb(),
      .pf_fetch_ptw(),
      .pmp_fetch_pmp_fault(),
      .pmp_fetch_fault_lo(),
      .pmp_iptw_fault(i_fault),
      .pmp_n1_fetch_fault(),
      .pmp_n2_fetch_fault(),
      .pmp_n3_fetch_fault(),
      .pmp_n4_fetch_fault(),
      .shared_check_fault(),
      .shared_check_read_fault(),
      .shared_check_active(1'b0),
      .shared_check_addr('0),
      .shared_check_size_m1('0),
      .shared_check_priv('0),
      .shared_check_read(1'b0)
  );
  rapt_l1d_access #(
      .XLEN(XLEN)
  ) d_access (
      .load_context(d_check_context),
      .store_context(d_check_context),
      .ptw_context(d_check_context),
      .pmp_state,
      .load_addr(PteAddr),
      .store_addr(PteAddr),
      .ptw_addr(PteAddr),
      .ptw_check_active(1'b0),
      .load_size_m1(4'd3),
      .store_walu(8'h0f),
      .cmo_mgmt(1'b0),
`ifdef RAPT_H_EXTENSION
      .load_exec(1'b0),
      .ptw_exec(1'b0),
`endif
      .tlb_hit(1'b0),
      .stlb_hit(1'b0),
      .dtlb_pte('0),
      .dstlb_pte('0),
      .ptw_result_pte('0),
      .pmp_load_fault(),
      .load_unmapped_fault(),
      .pmp_store_fault_mmu(),
      .store_unmapped_fault_mmu(),
      .pmp_ptw_fault(d_fault),
      .pf_load_tlb(),
      .pf_store_tlb(),
      .pf_load_ptw(),
      .pf_store_ptw()
  );
  `include "tb_pmp_state_defaults.svh"
  initial begin
    csr_bcast.priv=`RAPT_PRIV_S;
    csr_bcast.mprv=0;
    csr_bcast.mpp=`RAPT_PRIV_S;
    csr_bcast.sum=0;
    csr_bcast.mxr=0;
    init_pmp_state_defaults(1);
    // A higher-priority denied page overrides a permissive background.
    // At legacy grain, retain the half-authorized Sv39 PTE test instead.
    pmp_state.pmp_mode_off[0]=0;
    pmp_state.pmp_mode_na4[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
    pmp_state.pmp_mode_napot[0] = `RAPT_PMP_GRANULARITY_LOG2 != 2;
    pmp_state.pmp_napot_mask[0] = (`RAPT_PADDR_BITS - 2)'(
        (1 << (`RAPT_PMP_GRANULARITY_LOG2 - 2)) - 1);
    pmp_state.pmp_raw_addr[0]=$bits(pmp_state.pmp_raw_addr[0])'(PteAddr>>2);
    pmp_state.pmp_cfg_r[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
    pmp_state.pmp_mode_off[1]=0;
    pmp_state.pmp_mode_napot[1]=1;
    pmp_state.pmp_raw_addr[1]='1;
    pmp_state.pmp_napot_mask[1]='1;
    pmp_state.pmp_cfg_r[1]=1;
    #2;
    assert (i_fault == (`RAPT_PMP_GRANULARITY_LOG2 != 2 || XLEN == 64))
    else $fatal(1, "instruction PTW PMP checked wrong PTE span");
    assert (d_fault == (`RAPT_PMP_GRANULARITY_LOG2 != 2 || XLEN == 64))
    else $fatal(1, "data PTW PMP checked wrong PTE span");
    // A complete readable minimum NAPOT region permits both PTE formats.
    pmp_state.pmp_mode_na4[0]=0;
    pmp_state.pmp_mode_napot[0]=1;
    pmp_state.pmp_napot_mask[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2 ? 1 :
        (`RAPT_PADDR_BITS - 2)'((1 << (`RAPT_PMP_GRANULARITY_LOG2 - 2)) - 1);
    pmp_state.pmp_cfg_r[0] = 1;
    #2;
    assert (!i_fault && !d_fault)
    else $fatal(1, "complete PTE PMP region rejected");
    pmp_state.pmp_cfg_r[0] = 0;
    #2;
    assert (i_fault && d_fault)
    else $fatal(1, "PTE PMP read permission ignored");
    // PMP allow-all cannot authorize implicit reads from physical devices.
    pmp_state.pmp_raw_addr[0]='1;
    pmp_state.pmp_napot_mask[0]='1;
    pmp_state.pmp_cfg_r[0]=1;
    PteAddr='h02000000;
    #2;
    assert (i_fault && d_fault)
    else $fatal(1, "MMIO PTE read bypassed PMA");
    PteAddr = 'h10001000;
    #2;
    assert (i_fault && d_fault)
    else $fatal(1, "UART PTE read bypassed PMA");
    PteAddr = XLEN'('h90000000);
    #2;
    assert (i_fault && d_fault)
    else $fatal(1, "unmapped PTE read bypassed PMA");
    PteAddr = 'h20000000;
    #2;
    assert (!i_fault && !d_fault)
    else $fatal(1, "read-only memory PTE rejected");
    PteAddr = XLEN'('h8ffffff8);
    #2;
    assert (!i_fault && !d_fault)
    else $fatal(1, "last complete RAM PTE rejected");
    PteAddr = XLEN'('h8ffffffe);
    #2;
    assert (i_fault && d_fault)
    else $fatal(1, "invalid PTE span accepted");
    $display("PASS: I/D PTW PMP checks complete Sv32/Sv39 PTE with first-match priority");
    $finish;
  end
endmodule


// ---- tb_ptw_profile_negative ----
`include "rapt.svh"

module tb_ptw_profile_negative;
  localparam int XLEN = 64;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic flush_pwc = 1'b0;
  logic req_valid;
  logic kill;
  logic [XLEN-1:0] vaddr;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn;
  logic mmu_en;
  logic sbe;
  logic req_store;
  logic bus_arvalid;
  logic [XLEN-1:0] bus_araddr;
  logic bus_arready;
  logic bus_rvalid;
  logic [XLEN-1:0] bus_rdata;
  logic done;
  logic fault;
  logic [XLEN-1:10] result_ptag;
  logic [XLEN-1:12] result_vtag;
  logic [6:0] result_pte;
  logic busy;

  int matrix_cases = 0;

  logic pbmte = 0;
  logic [1:0] result_pbmt;
  logic [2:0] result_level;
  rapt_ptw #(
      .XLEN(XLEN)
  ) dut (
      .asid('0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1),
      .access_fault(),
`ifdef RAPT_H_EXTENSION
      .guest_en(1'b0),
      .vs_en(1'b0),
      .vsatp_ppn('0),
      .vs_sv48(1'b0),
      .g_en(1'b0),
      .hgatp_ppn('0),
      .g_sv48(1'b0),
      .vs_priv_s(1'b0),
      .vs_sum(1'b0),
      .vs_mxr(1'b0),
      .vs_pbmte(1'b0),
      .g_mxr(1'b0),
      .req_exec(1'b0),
      .guest_fault(),
      .fault_gpa(),
      .fault_ptw(),
      .result_g_perm(),
`endif
      .clock,
      .reset,
      .flush_pwc,
      .req_valid,
      .kill,
      .vaddr,
      .satp_ppn,
      .sv48(1'b0),
      .mmu_en,
      .pbmte,
      .sbe,
      .req_store,
      .bus_arvalid,
      .bus_araddr,
      .bus_arready,
      .bus_rvalid,
      .bus_rdata,
      .done,
      .fault,
      .result_ptag,
      .result_vtag,
      .result_pte,
      .result_pbmt,
      .result_level,
      .busy
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic start_walk(input logic [XLEN-1:0] addr, input logic store);
    begin
      vaddr = addr;
      req_store = store;
      req_valid = 1'b1;
      tick(1);
      req_valid = 1'b0;
    end
  endtask

  task automatic accept_root_leaf(input logic [63:0] pte);
    begin
      check(bus_arvalid, "Sv39 PTW did not request the root PTE");
      bus_arready = 1'b1;
      tick(1);
      bus_arready = 1'b0;
      check(busy && !bus_arvalid, "Sv39 PTW did not wait for the root PTE");
      bus_rdata = pte;
      bus_rvalid = 1'b1;
      tick(1);
      bus_rvalid = 1'b0;
    end
  endtask

  task automatic clear_result;
    begin
      flush_pwc = 1'b1;
      tick(1);
      flush_pwc = 1'b0;
      check(!done && !fault, "PTW result pulse did not clear");
    end
  endtask

  initial begin
    req_valid = 1'b0;
    kill = 1'b0;
    vaddr = '0;
    satp_ppn = 'h100;
    mmu_en = 1'b1;
    sbe = 1'b0;
    req_store = 1'b0;
    bus_arready = 1'b0;
    bus_rvalid = 1'b0;
    bus_rdata = '0;
    tick(4);
    reset = 1'b0;
    tick(1);

    // bit39=1 while bit38=0: not a sign-extended Sv39 address.
    start_walk(64'h0000_0080_0000_1000, 1'b0);
    check(fault && !busy, "non-canonical Sv39 address did not fault immediately");
    check(!bus_arvalid, "non-canonical Sv39 address issued a PTE read");
    clear_result();

    // bit38=1 but the upper bits are zero: the opposite non-canonical form.
    start_walk(64'h0000_0040_0000_1000, 1'b0);
    check(fault && !busy, "non-sign-extended negative Sv39 address did not fault");
    check(!bus_arvalid, "negative non-canonical Sv39 address issued a PTE read");
    clear_result();

    // Valid level-2 leaf, D=1 but A=0.  A load must page-fault under Svade.
    start_walk(64'h0000_0000_4000_1000, 1'b0);
    accept_root_leaf(64'h0000_0000_0000_008f);
    check(fault && !done && !busy, "Sv39 A=0 load leaf did not fault");
    clear_result();

    // Valid level-2 leaf with A=1/D=0.  A store must page-fault under Svade.
    start_walk(64'h0000_0000_8000_1000, 1'b1);
    accept_root_leaf(64'h0000_0000_0000_004f);
    check(fault && !done && !busy, "Sv39 D=0 store leaf did not fault");
    clear_result();

    // D is irrelevant to a load when A is already set.
    start_walk(64'hffff_ffff_c000_1000, 1'b0);
    accept_root_leaf(64'h0000_0000_0000_004f);
    check(done && !fault && !busy, "Sv39 A=1 load was incorrectly rejected for D=0");
    clear_result();

    // A=1/D=1 is the legal store baseline.
    start_walk(64'h0000_0000_0000_1000, 1'b1);
    accept_root_leaf(64'h0000_0000_0000_00cf);
    check(done && !fault && !busy, "Sv39 A=1/D=1 store leaf did not complete");

    clear_result();
    // Three leaf levels, all V/R/W/X/U/G/A/D flag combinations except
    // R=W=X=0 (nonleaf descriptors), and read/store walk requests.
    // This checks walker legality/A-D handling, not downstream S/U/MXR/SUM
    // permissions. The same flags must be preserved for those consumers.
    for (int depth = 0; depth < 3; depth++) begin
      for (int flags = 0; flags < 256; flags++) begin
        if ((flags & 14) != 0) begin
          for (int store = 0; store < 2; store++) begin
            automatic bit legal;
            legal = ((flags & 1) != 0)
                && !((flags & 4) != 0 && (flags & 2) == 0)
                && ((flags & 10) != 0)
                && ((flags & 64) != 0)
                && (store == 0 || (flags & 128) != 0);
            start_walk(64'h40001234, 1'(store));
            for (int level = 0; level < depth; level++)
            accept_root_leaf((64'h80001000 >> 2) | 64'h1);
            accept_root_leaf((64'h80000000 >> 2) | 64'(flags));
            check(done == legal && fault == !legal && !busy, $sformatf(
                  "leaf matrix depth=%0d flags=%02x store=%0d", depth, flags, store));
            if (legal) check(result_pte == 7'(flags >> 1), "leaf flag preservation");
            matrix_cases++;
            clear_result();
          end
        end
      end
    end
    check(matrix_cases == 1344, "incomplete leaf flag matrix");
    $display("PASS: RVA22S64 Sv39 canonical/Svade checks and %0d leaf flag cases", matrix_cases);
    $finish;
  end
endmodule

// ---- tb_cached_ptw ----
module tb_cached_ptw;
  localparam int XLEN = `RAPT_XLEN;
  // Distinct superpage stride: 1 GiB in Sv39 (level=2), 4 MiB in Sv32 (level=1).
  localparam logic [XLEN-1:0] SuperStride = XLEN == 64
      ? XLEN'(64'h4000_0000) : XLEN'(32'h0040_0000);
  logic clock = 0;
  always #5 clock = ~clock;
  logic reset = 1, flush = 0, sfence_valid = 0;
  logic [1:0] request = 0, kill = 0, store_req = 0, arvalid, done, fault, access_fault, busy;
  logic [1:0] pending = 0, rvalid = 0;
  logic hold_response = 0;
  logic [XLEN-1:0] va[2], araddr[2], rdata[2];
  logic [8:0] asid [2];
  logic [`RAPT_CSR_SATP_PPN_W-1:0] root [2];
  logic [1:0] pbmte = 0;
  logic [XLEN-1:10] ptag [2];
  logic [XLEN-1:12] vtag [2];
  logic [6:0] flags [2];
  logic [1:0] pbmt [2];
  int reads [2];
  logic [XLEN-1:0] leaf = XLEN'((64'h40000 << 10) | 64'hcf);
  rapt_pkg::l2tlb_req_t l2req [2];
  rapt_pkg::l2tlb_rsp_t l2rsp [2];
  logic [1:0] ready;
  rapt_l2tlb cache (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clock),
      .reset(reset),
      .flush(flush),
      .sfence_valid(sfence_valid),
      .req_i(l2req),
      .ready_o(ready),
      .rsp_o(l2rsp)
  ,
      .cancel(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1)
  );
  for (genvar p = 0; p < 2; p++) begin : g_ports
    rapt_cached_ptw #(
        .Enable(1)
    ) dut (
        .clock(clock),
        .reset(reset),
        .sfence_valid(sfence_valid),
        .sfence_vpn('0),
        .sfence_asid('0),
        .sfence_all_vpn(1'b1),
        .sfence_all_asid(1'b1),
        .flush_pwc(flush),
        .req_valid(request[p]),
        .kill(kill[p] || flush || sfence_valid),
        .vaddr(va[p]),
        .satp_ppn(root[p]),
        .sv48(1'b0),
        .asid(asid[p]),
        .mmu_en(1'b1),
        .pbmte(pbmte[p]),
        .sbe(1'b0),
        .req_store(store_req[p]),
`ifdef RAPT_H_EXTENSION
        .guest_en(1'b0),
        .vs_en(1'b0),
        .vsatp_ppn('0),
        .vs_sv48(1'b0),
        .g_en(1'b0),
        .hgatp_ppn('0),
        .g_sv48(1'b0),
        .vs_priv_s(1'b0),
        .vs_sum(1'b0),
        .vs_mxr(1'b0),
        .vs_pbmte(1'b0),
        .g_mxr(1'b0),
        .req_exec(1'b0),
        .guest_fault(),
        .fault_gpa(),
        .fault_ptw(),
        .result_g_perm(),
`endif
        .result_level(),
        .l2_req_o(l2req[p]),
        .l2_ready_i(ready[p]),
        .l2_rsp_i(l2rsp[p]),
        .bus_arvalid(arvalid[p]),
        .bus_araddr(araddr[p]),
        .bus_arready(1'b1),
        .bus_rvalid(rvalid[p]),
        .bus_rdata(rdata[p]),
        .done(done[p]),
        .fault(fault[p]),
        .access_fault(access_fault[p]),
        .result_ptag(ptag[p]),
        .result_vtag(vtag[p]),
        .result_pte(flags[p]),
        .result_pbmt(pbmt[p]),
        .busy(busy[p])
    );
    always @(posedge clock) begin
      if (reset) begin
        reads[p] <= 0;
        pending[p] <= 0;
        rvalid[p] <= 0;
        rdata[p] <= 0;
      end else begin
        rvalid[p] <= 0;
        if (arvalid[p]) begin
          if (pending[p]) $fatal(1, "multiple outstanding walker reads");
          reads[p] <= reads[p] + 1;
          pending[p] <= 1;
          rdata[p] <= leaf;
        end
        if (pending[p] && !hold_response) begin
          pending[p] <= 0;
          rvalid[p] <= 1;
        end
      end
    end
  end
  task automatic tick;
    @(posedge clock);
    #1;
  endtask
  task automatic check(input logic ok, input string msg);
    if (!ok) $fatal(1, "%s", msg);
  endtask
  task automatic start(input int p, input logic [XLEN-1:0] addr, input logic store_access);
    @(negedge clock);
    va[p] = addr;
    store_req[p] = store_access;
    request[p] = 1;
    tick();
    @(negedge clock);
    request[p] = 0;
  endtask
  task automatic finish(input int p, input logic expect_fault, input logic expect_access);
    int cycles;
    cycles = 0;
    while (!done[p] && !fault[p] && !access_fault[p] && cycles < 100) begin
      tick();
      cycles++;
    end
    check(cycles < 100, "translation timeout");
    check(
        fault[p] == expect_fault && access_fault[p] == expect_access
        && done[p] == !(expect_fault || expect_access),
        "wrong translation outcome");
    if (!expect_fault && !expect_access) begin
      check(vtag[p] == va[p][XLEN-1:12], "wrong accepted virtual page");
`ifdef RAPT_RV64
      check(ptag[p] == (XLEN - 10)'('h40000 | va[p][29:12]), "wrong superpage PPN");
`else
      check(ptag[p] == (XLEN - 10)'('h40000 | va[p][21:12]), "wrong superpage PPN");
`endif
    end
    tick();
  endtask
  task automatic translate(input int p, input logic [XLEN-1:0] addr, input logic store_access,
                           input logic expect_fault, input int expected_reads,
                           input logic expect_access);
    int before_reads;
    before_reads = reads[p];
    start(p, addr, store_access);
    finish(p, expect_fault, expect_access);
    check(reads[p] - before_reads == expected_reads, "wrong number of page-table reads");
  endtask
  initial begin
    va[0] = 0;
    va[1] = 0;
    asid[0] = 3;
    asid[1] = 3;
    root[0] = 1;
    root[1] = 1;
    tick();
    tick();
    reset = 0;
    while (ready == 0) tick();
    translate(0, 'h12345000, 0, 0, 1, 0);
    translate(1, 'h12345000, 1, 0, 0, 0);  // I-side walk warms data-side translation.
    translate(1, 'h12355000, 0, 0, 0, 0);  // Subpage inside same superpage hits L2TLB CAM.
    translate(1, 'h12345000 + SuperStride, 0, 0, 1,
              0);  // Distinct superpage uses separate CAM slot.
    translate(0, 'h12345000, 0, 0, 0, 0);
    asid[1] = 4;
    translate(1, 'h12345000, 0, 0, 1, 0);
    root[1] = 2;
    translate(1, 'h12345000, 0, 0, 1, 0);
    // An unsupported root faults before any bus read. A valid non-leaf
    // pointing outside PA width faults before the second PTE read.
    root[0] = `RAPT_CSR_SATP_PPN_W'(1) << (`RAPT_PADDR_BITS - 12);
    translate(0, 'h12352000 + 2 * SuperStride, 0, 0, 0, 1);
    root[0] = 1;
    leaf = (XLEN'(1) << (`RAPT_PADDR_BITS - 2)) | XLEN'(1);
    translate(0, 'h12353000 + 3 * SuperStride, 0, 0, 1, 1);
    leaf = XLEN'((64'h40000 << 10) | 64'hcf);
    // A read may cache D=0, but a later store must fault without a walk.
    leaf = XLEN'((64'h40000 << 10) | 64'h4f);
    translate(0, 'h12346000 + 4 * SuperStride, 0, 0, 1, 0);
    translate(0, 'h12346000 + 4 * SuperStride, 1, 1, 0, 0);
    // Invalid and A=0 leaves must never populate the shared table.
    leaf = 0;
    translate(0, 'h12347000 + 5 * SuperStride, 0, 1, 1, 0);
    translate(0, 'h12347000 + 5 * SuperStride, 0, 1, 1, 0);
    leaf = XLEN'((64'h40000 << 10) | 64'h0f);
    translate(0, 'h12347000 + 5 * SuperStride, 0, 1, 1, 0);
    leaf = XLEN'((64'h40000 << 10) | 64'hef);  // Global leaf.
    translate(0, 'h12348000 + 6 * SuperStride, 0, 0, 1, 0);
    root[1] = 1;
    translate(1, 'h12348000 + 6 * SuperStride, 0, 0, 0, 0);
`ifdef RAPT_RV64
    translate(0, 64'h0000010012348000, 0, 1, 0, 0);
    leaf = XLEN'((64'h40000 << 10) | 64'hcf | (64'h2 << 61));
    pbmte[0] = 1;
    translate(0, 'h12349000 + 7 * SuperStride, 0, 0, 1, 0);
    check(pbmt[0] == 2, "PBMT lost after walk");
    translate(0, 'h12349000 + 7 * SuperStride, 0, 0, 0, 0);
    check(pbmt[0] == 2, "PBMT lost on L2 hit");
    pbmte[0] = 0;
    translate(0, 'h12349000 + 7 * SuperStride, 0, 1, 1, 0);
`endif
    leaf = XLEN'((64'h40000 << 10) | 64'hcf);
    // Kill an accepted bus read, then release its response. It must drain,
    // produce no completion, and never install a stale translation.
    hold_response = 1;
    start(0, 'h1234a000 + 8 * SuperStride, 0);
    while (!pending[0]) tick();
    @(negedge clock);
    flush = 1;
    tick();
    check(busy[0], "accepted PTE read was abandoned");
    @(negedge clock);
    flush = 0;
    hold_response = 0;
    repeat (8) begin
      tick();
      check(!done[0] && !fault[0], "cancelled walk completed");
    end
    check(!busy[0], "cancelled walk did not drain");
    translate(0, 'h1234a000 + 8 * SuperStride, 0, 0, 1, 0);
    // An SFENCE also cancels a walk accepted before the fence. Its delayed
    // response must drain without filling either level or completing the L1.
    hold_response = 1;
    start(0, 'h12350000 + 9 * SuperStride, 0);
    while (!pending[0]) tick();
    @(negedge clock);
    sfence_valid = 1;
    tick();
    check(busy[0], "SFENCE abandoned an accepted read");
    @(negedge clock);
    sfence_valid = 0;
    while (ready == 0) tick();
    hold_response = 0;
    repeat (8) begin
      tick();
      check(!done[0] && !fault[0], "pre-SFENCE walk completed");
    end
    check(!busy[0], "pre-SFENCE walk did not drain");
    translate(0, 'h12350000 + 9 * SuperStride, 0, 0, 1, 0);
    // Cancel a lookup; its registered response must not complete a new owner.
    start(0, 'h1234a000 + 8 * SuperStride, 0);
    kill[0] = 1;
    tick();
    @(negedge clock);
    kill[0] = 0;
    translate(0, 'h1234b000 + 10 * SuperStride, 0, 0, 1, 0);
    // A flush between PTW completion and fill acceptance must discard both
    // the pending L2 fill and the completion destined for the L1 TLB.
    start(0, 'h1234e000 + 11 * SuperStride, 0);
    while (!l2req[0].fill) tick();
    @(negedge clock);
    flush = 1;
    tick();
    check(!done[0], "flushed pending fill completed");
    @(negedge clock);
    flush = 0;
    while (ready == 0) tick();
    translate(0, 'h1234e000 + 11 * SuperStride, 0, 0, 1, 0);
    // A SATP write serializes the pipeline and cancels an old-root walk.
    // Delayed data must not refill the new address space after that barrier.
    hold_response = 1;
    start(0, 'h12351000 + 12 * SuperStride, 0);
    while (!pending[0]) tick();
    @(negedge clock);
    flush = 1;
    root[0] = 5;
    tick();
    @(negedge clock);
    flush = 0;
    while (ready == 0) tick();
    hold_response = 0;
    repeat (8) begin
      tick();
      check(!done[0] && !fault[0], "pre-SATP walk completed");
    end
    translate(0, 'h12351000 + 12 * SuperStride, 0, 0, 1, 0);
    root[0] = 1;
    // Live CSR inputs may change after acceptance; fill ownership must stay
    // with the captured ASID/root, even when the return is delayed.
    hold_response = 1;
    start(0, 'h1234f000 + 13 * SuperStride, 0);
    while (!pending[0]) tick();
    @(negedge clock);
    asid[0] = 7;
    root[0] = 9;
    hold_response = 0;
    finish(0, 0, 0);
    asid[0] = 3;
    root[0] = 1;
    translate(0, 'h1234f000 + 13 * SuperStride, 0, 0, 0, 0);
    // Simultaneous misses exercise independent walkers and shared fill arbitration.
    @(negedge clock);
    va[0] = 'h1234c000 + 14 * SuperStride;
    va[1] = 'h1234d000 + 15 * SuperStride;
    request = 3;
    tick();
    @(negedge clock);
    request = 0;
    fork
      finish(0, 0, 0);
      finish(1, 0, 0);
    join
    translate(0, 'h1234d000 + 15 * SuperStride, 0, 0, 1, 0);  // Other ASID must miss.
    @(negedge clock);
    flush = 1;
    tick();
    @(negedge clock);
    flush = 0;
    while (ready == 0) tick();
    translate(0, 'h1234d000, 0, 0, 1, 0);
    $display(
        "PASS: cached PTWs cross-fill, permissions, collisions, faults, cancellation and concurrent requests");
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "timeout");
  end
endmodule

// ---- tb_l2tlb ----
module tb_l2tlb #(
    parameter int Entries = 256
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int LowerHalfVpn = (1 << (XLEN == 64 ? 26 : 19)) - 1;
  logic clock = 0;
  always #5 clock = ~clock;
  logic reset = 1, flush = 0;
  rapt_pkg::l2tlb_req_t req [2];
  rapt_pkg::l2tlb_rsp_t rsp [2];
  logic [1:0] ready;
  rapt_l2tlb #(
      .Entries(Entries)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock(clock),
      .reset(reset),
      .flush(flush),
      .req_i(req),
      .ready_o(ready),
      .rsp_o(rsp)
  ,
      .cancel(1'b0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1)
  );
  task automatic tick;
    @(posedge clock);
    #1;
  endtask
  task automatic check(input logic ok, input string msg);
    if (!ok) $fatal(1, "%s", msg);
  endtask
  task automatic transfer(input int port_id, input logic fill, input int vpn, input int asid,
                          input logic global_bit, input logic expected);
    @(negedge clock);
    req[port_id] = '0;
    req[port_id].valid = 1;
    req[port_id].fill = fill;
    req[port_id].vtag = (XLEN-12)'(vpn);
    req[port_id].asid = 9'(asid);
    req[port_id].root = 1;
    req[port_id].ptag = (XLEN-10)'(vpn + 1024);
    req[port_id].pte = 7'b110_1111 | (global_bit ? 7'h10 : 7'h0);
    req[port_id].pbmt = 2'(vpn % 3);
    #1;
    check(ready[port_id], "single requester was not granted");
    tick();
    if (!fill) begin
      check(rsp[port_id].valid && rsp[port_id].hit == expected, "lookup hit mismatch");
      check(!rsp[1-port_id].valid, "response sent to wrong port");
      if (expected) begin
        check(rsp[port_id].ptag == (XLEN - 10)'(vpn + 1024), "PPN corrupted");
        check(rsp[port_id].pbmt == 2'(vpn % 3), "PBMT corrupted");
      end
    end
    @(negedge clock);
    req[port_id] = '0;
  endtask
  initial begin
    req[0] = '0;
    req[1] = '0;
    tick();
    tick();
    reset = 0;
    while (ready == 0) tick();
    // Exercise every row, then read from the other client.
    for (int n = 0; n < Entries; n++) transfer(0, 1, n, 3, 0, 0);
    for (int n = 0; n < Entries; n++) transfer(1, 0, n, 3, 0, 1);
    transfer(1, 0, 5, 4, 0, 0);
    transfer(1, 1, Entries + 5, 3, 0, 0);
    transfer(0, 0, 5, 3, 0, 0);
    transfer(0, 0, Entries + 5, 3, 0, 1);
    transfer(0, 1, 7, 3, 1, 0);
    transfer(1, 0, 7, 500, 0, 1);
    // Context changes cannot reuse a result decoded under another root/PBMTE/SBE.
    @(negedge clock);
    req[0] = '0;
    req[0].valid = 1;
    req[0].vtag = 7;
    req[0].root = 2;
    tick();
    check(rsp[0].valid && !rsp[0].hit, "root alias");
    @(negedge clock);
    req[0].root = 1;
    req[0].pbmte = 1;
    tick();
    check(!rsp[0].hit, "PBMTE alias");
    @(negedge clock);
    req[0].pbmte = 0;
    req[0].sbe = 1;
    tick();
    check(!rsp[0].hit, "SBE alias");
    @(negedge clock);
    req[0] = '0;
    // A compact root tag must reject high root bits before comparing low
    // bits, and an unrepresentable root fill must preserve the legal row.
    for (int bit_idx = `RAPT_PADDR_BITS - 12; bit_idx < `RAPT_CSR_SATP_PPN_W; bit_idx++) begin
      req[0].valid = 1;
      req[0].vtag = 7;
      req[0].root = (`RAPT_CSR_SATP_PPN_W'(1) << bit_idx) | `RAPT_CSR_SATP_PPN_W'(1);
      req[0].fill = 0;
      tick();
      check(rsp[0].valid && !rsp[0].hit, "high root PPN aliased compact context");
      @(negedge clock);
      req[0].fill = 1;
      tick();
      @(negedge clock);
    end
    req[0].root = 1;
    req[0].fill = 0;
    tick();
    check(rsp[0].hit && rsp[0].ptag == (XLEN - 10)'(1031), "bad root fill replaced legal row");
    @(negedge clock);
    req[0] = '0;
`ifdef RAPT_RV64
    req[0].valid = 1;
    req[0].vtag = (52'(1) << 40) | 7;
    req[0].root = 1;
    tick();
    check(!rsp[0].hit, "noncanonical alias");
    @(negedge clock);
    req[0] = '0;
    // Unsupported physical PPN bits must not be truncated into the cache.
    req[0].valid = 1;
    req[0].fill = 1;
    req[0].vtag = 8;
    req[0].ptag = 54'(1) << 43;
    tick();
    @(negedge clock);
    req[0].fill = 0;
    tick();
    check(!rsp[0].hit, "unsupported high PPN cached");
    @(negedge clock);
    req[0].fill = 1;
    req[0].vtag = 9;
    req[0].ptag = 54'(1) << 44;
    tick();
    @(negedge clock);
    req[0].fill = 0;
    tick();
    check(!rsp[0].hit, "invalid PPN padding cached");
    @(negedge clock);
    req[0] = '0;
`endif
    // These canonical VPNs differ only in the highest stored tag bit.
    transfer(0, 1, LowerHalfVpn, 3, 0, 0);
    transfer(1, 0, -1, 3, 0, 0);
    transfer(1, 1, -1, 3, 0, 0);
    transfer(0, 0, LowerHalfVpn, 3, 0, 0);
    transfer(0, 0, -1, 3, 0, 1);
    // Continuous contention must alternate grants, including fill traffic.
    req[0].valid = 1;
    req[1].valid = 1;
    req[0].fill = 1;
    req[1].fill = 1;
    for (int n = 0; n < 8; n++) begin
      logic [1:0] previous_ready;
      #1;
      previous_ready = ready;
      check($onehot(ready), "multiple grants");
      tick();
      check(ready == ~previous_ready, "arbiter starvation");
      @(negedge clock);
    end
    flush = 1;
    #1;
    check(ready == 0 && !rsp[0].valid && !rsp[1].valid, "flush did not suppress traffic");
    tick();
    @(negedge clock);
    req[0] = '0;
    req[1] = '0;
    flush = 0;
    transfer(0, 0, 7, 3, 0, 0);
    transfer(1, 0, 0, 0, 0, 0);
    // Superpage coverage: one CAM entry must cover >16 distinct 4 KiB subpages
    // and synthesize the exact subpage PPN for both RV64 (2M/1G/64K NAPOT) and RV32 (4M).
    begin
      localparam int SuperShift = XLEN == 64 ? 9 : 10;
      localparam int SuperBaseVpn = 3 << SuperShift;
      localparam int SuperBasePpn = 12 << SuperShift;
      @(negedge clock);
      req[0] = '0;
      req[0].valid = 1;
      req[0].fill = 1;
      req[0].vtag = (XLEN - 12)'(SuperBaseVpn + 5);
      req[0].asid = 9'd7;
      req[0].root = 1;
      req[0].ptag = (XLEN - 10)'(SuperBasePpn + 5);
      req[0].pte = 7'b110_1111;
      req[0].pbmt = 2'd1;
      req[0].level = 2'd1;
      tick();
      @(negedge clock);
      req[0] = '0;
      tick();
      for (int sub = 0; sub < 32; sub++) begin
        @(negedge clock);
        req[1] = '0;
        req[1].valid = 1;
        req[1].fill = 0;
        req[1].vtag = (XLEN - 12)'(SuperBaseVpn + sub * 7);
        req[1].asid = 9'd7;
        req[1].root = 1;
        tick();
        check(rsp[1].valid && rsp[1].hit, "superpage subpage missed L2TLB CAM");
        check(rsp[1].level == 2'd1, "superpage level mismatch");
        check(rsp[1].ptag == (XLEN - 10)'(SuperBasePpn + sub * 7),
              "superpage synthesized PPN mismatch");
        @(negedge clock);
        req[1] = '0;
      end
`ifdef RAPT_RV64
      // 64 KiB Svnapot (level=3) and 1 GiB gigapage (level=2).
      @(negedge clock);
      req[0] = '0;
      req[0].valid = 1;
      req[0].fill = 1;
      req[0].vtag = 52'h10023;
      req[0].asid = 9'd7;
      req[0].root = 1;
      req[0].ptag = 54'h20023;
      req[0].pte = 7'b110_1111;
      req[0].level = 2'd3;
      tick();
      @(negedge clock);
      req[0] = '0;
      tick();
      @(negedge clock);
      req[1] = '0;
      req[1].valid = 1;
      req[1].vtag = 52'h1002d;
      req[1].asid = 9'd7;
      req[1].root = 1;
      tick();
      check(rsp[1].valid && rsp[1].hit && rsp[1].level == 2'd3 && rsp[1].ptag == 54'h2002d,
            "Svnapot 64 KiB superpage lookup/PPN mismatch");
      @(negedge clock);
      req[1] = '0;
      @(negedge clock);
      req[0] = '0;
      req[0].valid = 1;
      req[0].fill = 1;
      req[0].vtag = 52'h004_1234;
      req[0].asid = 9'd7;
      req[0].root = 1;
      req[0].ptag = 54'h008_1234;
      req[0].pte = 7'b110_1111;
      req[0].level = 2'd2;
      tick();
      @(negedge clock);
      req[0] = '0;
      tick();
      @(negedge clock);
      req[1] = '0;
      req[1].valid = 1;
      req[1].vtag = 52'h004_3a5c;
      req[1].asid = 9'd7;
      req[1].root = 1;
      tick();
      check(rsp[1].valid && rsp[1].hit && rsp[1].level == 2'd2 && rsp[1].ptag == 54'h008_3a5c,
            "1 GiB gigapage lookup/PPN mismatch");
      @(negedge clock);
      req[1] = '0;
`endif
    end
    $display("PASS: shared %0d-entry L2 TLB capacity, collisions, context, arbitration and flush",
             Entries);
    $finish;
  end
  initial begin
    #(1000 * Entries);
    $fatal(1, "timeout");
  end
endmodule

// ---- tb_tlb_flush_asid ----
module tb_tlb_flush_asid #(
    parameter int Entries = `RAPT_ITLB_ENTRIES
);
  localparam int XLEN = `RAPT_XLEN;

  logic clock = 1'b0;
  logic reset = 1'b1;
  logic flush;
  logic [XLEN-1:12] lookup_vtag;
  logic [8:0] lookup_asid;
  logic hit;
  logic [XLEN-1:10] ptag;
  logic [6:0] pte_flags;
  logic fill_valid;
  logic [XLEN-1:10] fill_ptag;
  logic [XLEN-1:12] fill_vtag;
  logic [8:0] fill_asid;
  logic [6:0] fill_pte;
  logic [1:0] pbmt, fill_pbmt = 0;
  logic [2:0] fill_level = 0;
  logic sv48 = 0;
  logic sfence_valid = 0;
  logic [35:0] sfence_vpn = 0;
`ifdef RAPT_H_EXTENSION
  logic [1:0] mode = 0;
`endif

  // The capacity check expects round-robin wrap order.
  logic lookup_valid = 0;
  rapt_tlb #(
      .XLEN(XLEN),
      .ENTRIES(Entries),
      .TlbLru(0),
      .TlbPlru(0)
  ) dut (
      .lookup_hit_idx(),
      .fill_idx(),
      .lookup_level(),
      .lookup_sv48(sv48),
      .fill_sv48(sv48),
      .sfence_valid,
      .sfence_vpn,
      .sfence_asid('0),
      .sfence_all_vpn(1'b0),
      .sfence_all_asid(1'b1),
`ifdef RAPT_H_EXTENSION
      .lookup_mode(mode),
      .fill_mode(mode),
`endif
      .fill_level,
      .clock,
      .reset,
      .flush,
      .lookup_valid,
      .lookup_vtag,
      .lookup_asid,
      .hit,
      .ptag,
      .pte_flags,
      .pbmt,
      .fill_valid,
      .fill_ptag,
      .fill_vtag,
      .fill_asid,
      .fill_pte,
      .fill_pbmt
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic check_leaf(input logic [2:0] level, input int vpn_bits);
    logic [XLEN-1:10] span, base_ppn, offset;
    span = (XLEN - 10)'(1) << vpn_bits;
    base_ppn = level == 4 ? '0 : (XLEN - 10)'('h80000);
    flush = 1;
    tick(1);
    flush = 0;
    fill_asid = 7;
    lookup_asid = 7;
    fill_pte = 7'h63;
    // Two existing 4 KiB mappings lie inside a new, larger leaf.
    fill_level = 0;
    fill_valid = 1;
    for (int i = 1; i <= 2; i++) begin
      fill_vtag = (XLEN-12)'(i);
      fill_ptag = (XLEN-10)'(100 + i);
      tick(1);
    end
    fill_level = level;
    fill_vtag = (XLEN-12)'(3);
    fill_ptag = base_ppn + 3;
    tick(1);
    fill_valid = 0;
    lookup_vtag = (XLEN-12)'(span-1);
    #1;
    check(hit && ptag == base_ppn + span - 1 && $countones(dut.valid) == 1,
          "superpage coverage, PPN splice or overlapping fill");
    lookup_vtag = (XLEN - 12)'(span);
    #1;
    check(!hit, "superpage hit across its upper boundary");
    lookup_vtag = 0;
    lookup_asid = 8;
    #1;
    check(!hit, "superpage matched a foreign ASID");
    lookup_asid = 7;
    // Only the zero-based terapage fits this PA width. Refill it from a
    // representable sibling and change PBMT to detect a stale entry.
    base_ppn = level == 4 ? '0 : (XLEN - 10)'('h40000);
    offset = level == 4 ? (XLEN - 10)'('h80000) : span - 2;
    fill_vtag = (XLEN - 12)'(offset);
    fill_ptag = base_ppn + offset;
    fill_pbmt = fill_pbmt == 1 ? 2 : 1;
    fill_valid = 1;
    tick(1);
    fill_valid = 0;
    check(hit && ptag == base_ppn && pbmt == fill_pbmt && $countones(dut.valid) == 1,
          "cross-subpage refill left a duplicate or stale translation");
    sfence_vpn = 1;
    sfence_valid = 1;
    tick(1);
    sfence_valid = 0;
    check(!hit, "interior SFENCE missed a superpage");
    fill_level = 0;
  endtask

  initial begin
    check($bits(dut.vtags[0]) == (XLEN == 64 ? 36 : 20),
          "TLB tag width does not match the largest supported VPN");
    check($bits(dut.ptags[0]) == (`RAPT_PADDR_BITS - 12),
          "TLB PPN width does not match implemented PA width");
    flush = 1'b0;
    lookup_vtag = (XLEN-12)'('h12345);
    lookup_asid = 9'h12;
    fill_valid = 1'b0;
    fill_ptag = (XLEN-10)'('h2abcd);
    fill_vtag = lookup_vtag;
    fill_asid = lookup_asid;
    fill_pte = 7'b110_0011;
    tick(3);
    reset = 1'b0;
    tick(1);
    check(!hit, "reset TLB unexpectedly hit");

    fill_valid = 1'b1;
    tick(1);
    fill_valid = 1'b0;
    check(hit, "TLB fill did not produce a hit");
    check(ptag == fill_ptag && pte_flags == fill_pte, "TLB hit returned wrong payload");

    lookup_asid = 9'h13;
    #1;
    check(!hit, "TLB ignored ASID separation");
    lookup_asid = fill_asid;
    flush = 1'b1;
    tick(1);
    flush = 1'b0;
    check(!hit, "TLB flush did not invalidate an entry");

    fill_valid = 1'b1;
    flush = 1'b1;
    tick(1);
    fill_valid = 1'b0;
    flush = 1'b0;
    check(!hit, "simultaneous flush and fill did not prioritize flush");

    fill_valid = 1'b1;
    tick(1);
    fill_valid = 1'b0;
    check(hit, "TLB did not accept a fill after flush");

    // A fill must be compared with fill_vtag, not the active lookup. Keep the
    // original entry hitting while inserting a distinct translation.
    fill_vtag = (XLEN-12)'('h54321);
    fill_ptag = (XLEN-10)'('h15555);
    fill_valid = 1'b1;
    tick(1);
    fill_valid = 1'b0;
    lookup_vtag = fill_vtag;
    #1;
    check(hit && ptag == fill_ptag, "unrelated lookup hit incorrectly suppressed a TLB fill");

    // Global PTEs ignore ASID on lookup.
    fill_vtag = (XLEN-12)'('h67890);
    fill_ptag = (XLEN-10)'('h2aaaa);
    fill_asid = 9'h21;
    fill_pte = 7'b111_0011; // G bit is pte_flags[4]
    fill_valid = 1'b1;
    tick(1);
    fill_valid = 1'b0;
    lookup_vtag = fill_vtag;
    lookup_asid = 9'h1fe;
    #1;
    check(hit && ptag == fill_ptag, "global TLB entry did not match another ASID");

    // A global refill must update PBMT despite a different lookup ASID.
    for (int attr = 0; attr < 3; attr++) begin
      fill_pbmt = 2'(attr);
      fill_valid = 1'b1;
      tick(1);
      fill_valid = 1'b0;
      check(hit && pbmt == fill_pbmt, "duplicate refill lost updated PBMT");
    end
    flush = 1'b1;
    tick(1);
    flush = 1'b0;
    check(!hit && pbmt == 0, "flushed PBMT remained visible");

    // Overlapping local/global refills must return one complete resident tuple.
    for (int global_first = 0; global_first < 2; global_first++) begin
      for (int owner = 0; owner < 2; owner++) begin
        fill_vtag = (XLEN-12)'('h40001);
        fill_asid = 9'(owner == global_first ? 4 : 3);
        fill_pte = owner == global_first ? 7'h73 : 7'h63;
        fill_ptag = (XLEN-10)'('h80001 + owner);
        fill_pbmt = 2'(owner + 1);
        fill_valid = 1;
        tick(1);
      end
      fill_valid = 0;
      lookup_vtag = fill_vtag;
      lookup_asid = 3;
      #1;
      check(hit && ptag == fill_ptag && pte_flags == fill_pte && pbmt == fill_pbmt,
            "overlapping local/global entries mixed translation payloads");
      flush = 1;
      tick(1);
      flush = 0;
    end

    // Fill past capacity with alternating attributes and unrelated lookup.
    fill_pte = 7'b110_0011;
    for (int entry = 0; entry < 2 * Entries + 1; entry++) begin
      fill_vtag = (XLEN-12)'(entry + 1);
      fill_ptag = (XLEN-10)'(entry + 256);
      fill_asid = 9'(entry);
      fill_pbmt = 2'(entry % 3);
      fill_valid = 1'b1;
      tick(1);
      fill_valid = 1'b0;
      lookup_vtag = fill_vtag;
      lookup_asid = fill_asid;
      #1;
      check(hit && pbmt == fill_pbmt && ptag == fill_ptag,
            "replacement/fill mixed translation and PBMT payloads");
      // Before the first eviction, every filled entry must remain reachable.
      // Afterwards exactly the newest Entries translations must be resident.
      for (int resident = 0; resident <= entry; resident++) begin
        lookup_vtag = (XLEN-12)'(resident + 1);
        lookup_asid = 9'(resident);
        #1;
        check(hit == (resident > entry - Entries), "TLB capacity or replacement wrap mismatch");
        if (hit)
          check(
              ptag == (XLEN-10)'(resident + 256) && pbmt == 2'(resident % 3)
              && pte_flags == fill_pte,
              "resident TLB payload changed during replacement");
      end
    end

    flush = 1'b1;
    fill_valid = 1'b1;
    fill_pbmt = 2;
    tick(1);
    flush = 1'b0;
    fill_valid = 1'b0;
    check(!hit && pbmt == 0, "simultaneous PBMT fill defeated flush");

    if (XLEN == 64) begin
      // Both canonical halves use compact tags; unsupported PPNs are rejected
      // rather than truncated into a mapping of low physical memory.
      fill_vtag = (XLEN-12)'(64'hffffffc012345000 >> 12);
      fill_ptag = (XLEN-10)'(64'h12345);
      fill_pte = 7'b110_0011;
      fill_asid = 9'h17;
      fill_pbmt = 1;
      fill_valid = 1;
      tick(1);
      fill_valid = 0;
      lookup_vtag = fill_vtag;
      lookup_asid = fill_asid;
      #1;
      check(hit && ptag == fill_ptag && pbmt == 1, "compact TLB lost canonical high VA");
      // A noncanonical Sv39 address cannot hit, even if it is valid in Sv48.
      for (int bit_idx = 39; bit_idx < XLEN; bit_idx++) begin
        lookup_vtag = fill_vtag ^ ((XLEN - 12)'(1) << (bit_idx - 12));
        #1;
        check(!hit, "non-canonical VA aliased a compact VPN");
      end
      lookup_vtag = fill_vtag;
      // Invalid fills must not overwrite an existing legal entry either.
      fill_vtag ^= (XLEN - 12)'(1) << 30;
      fill_ptag = 1;
      fill_valid = 1;
      tick(1);
      fill_valid = 0;
      check(hit && ptag == (XLEN - 10)'(64'h12345), "non-canonical fill overwrote a legal VPN");
      fill_vtag = lookup_vtag;
      fill_ptag = (XLEN-10)'(1) << (`RAPT_PADDR_BITS - 12);
      fill_valid = 1;
      tick(1);
      fill_valid = 0;
      check(hit && ptag == (XLEN - 10)'(64'h12345), "unsupported PA bits were silently truncated");

      sv48 = 1;
      fill_vtag = (XLEN - 12)'(64'hffff_a000_1234_5000 >> 12);
      fill_ptag = 1;
      fill_valid = 1;
      tick(1);
      fill_valid = 0;
      lookup_vtag = fill_vtag;
      #1;
      check(hit && ptag == 1, "Sv48 high VA missed");
      for (int b = 47; b < XLEN; b++) begin
        lookup_vtag = fill_vtag ^ ((XLEN - 12)'(1) << (b - 12));
        #1;
        check(!hit, "noncanonical Sv48 VA hit");
      end
      lookup_vtag = fill_vtag;
      sv48 = 0;
      #1;
      check(!hit, "Sv48-only address hit in Sv39 mode");
    end

    check_leaf(1, XLEN == 64 ? 9 : 10);
    if (XLEN == 64) begin
      check_leaf(2, 18);
      check_leaf(3, 4);
      sv48 = 1;
      check_leaf(4, 27);
      sv48 = 0;
    end
`ifdef RAPT_H_EXTENSION
    // A large VS leaf may compose with unrelated 4 KiB G-stage mappings.
    mode = 2'b01;
    fill_level = 1;
    fill_vtag = 9;
    lookup_vtag = fill_vtag;
    fill_ptag = 'h80231;
    fill_valid = 1;
    tick(1);
    fill_valid = 0;
    check(hit && ptag == fill_ptag, "two-stage translation changed the resolved PPN");
    lookup_vtag = 10;
    #1;
    check(!hit, "VS leaf overrode the unknown G-stage page size");
    sfence_vpn = 10;
    sfence_valid = 1;
    tick(1);
    sfence_valid = 0;
    lookup_vtag = fill_vtag;
    #1;
    check(!hit, "selective fence ignored the original VS leaf size");
`endif
    $display("PASS: TLB %0d entries, compact tags, canonical lookup, flush and ASID checks passed",
             Entries);
    $finish;
  end
endmodule

// ---- tb_tlb_ppn_fault ----
`include "tb_l1d_unused_release_ports.svh"

module tb_tlb_ppn_fault;
  localparam int XLEN = `RAPT_XLEN;
  localparam int PpnBits = XLEN == 64 ? 44 : 22;
  localparam logic [XLEN-1:0] VA = 'h40001000;
  localparam logic [XLEN-1:0] PA = XLEN'('h80001000);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  `include "tb_l1d_harness.svh"
  `include "tb_common.svh"
  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS
  logic [XLEN-1:0] leaf;
  bit bare = 0;
  int cases = 0;
  int ptw_reads = 0;
  assign l1d_bus.rready = 1;
  assign l1d_bus.idle = 1;
  assign l1d_bus.rerr = 0;
  assign l1d_bus.ptw_rerr = 0;
  assign l1d_bus.rlast = 1;
  assign l1d_bus.r_mshr = 0;
  assign l1d_bus.r_mshr_id = 0;
  assign l1d_bus.wready = 1;
  assign l1d_bus.werr = 0;
  assign l1d_bus.difftest_skip = 0;
  assign l1d_bus.posted_busy = 0;
  assign l1d_bus.posted_error = 0;
  assign l1d_bus.posted_error_addr = 0;
  always @(posedge clock) begin
    l1d_bus.rvalid <= 0;
    l1d_bus.ptw_rvalid <= 0;
    if (!reset && l1d_bus.arvalid && l1d_bus.rready) begin
      if (l1d_bus.ar_ptw) begin
        ptw_reads <= ptw_reads + 1;
        l1d_bus.rdata <= leaf;
        l1d_bus.ptw_rvalid <= 1;
      end else begin
        check(bare && l1d_bus.araddr == PA, "unsupported PPN escaped as a low-memory read");
        l1d_bus.rdata <= 'h12345678;
        l1d_bus.rvalid <= 1;
      end
    end
  end
  task automatic fence;
    @(negedge clock);
    cmu_bcast.fence_time = 1;
    cmu_bcast.sfence_valid = 1;
    cmu_bcast.sfence_all_vpn = 1;
    cmu_bcast.sfence_all_asid = 1;
    tick(1);
    @(negedge clock);
    cmu_bcast.fence_time = 0;
    cmu_bcast.sfence_valid = 0;
  endtask
  task automatic target(input bit store, input int high_bit, input logic [7:0] flags,
                        input int expected_cause, input int kind);
    fence();
    csr_bcast.satp_ppn = `RAPT_CSR_SATP_PPN_W'('h80000)
        | (kind == 1 ? (`RAPT_CSR_SATP_PPN_W'(1) << high_bit) : '0);
    leaf = (XLEN'('h80000) << 10) | (kind == 1 ? XLEN'(0) : (XLEN'(1) << (high_bit + 10))) | XLEN'(flags);
    @(negedge clock);
    if (store) begin
      exu_l1d.mmu_en = 1;
      exu_l1d.vaddr = VA;
      exu_l1d.walu = `RAPT_SW_WSTRB;
      exu_l1d.valid = 1;
    end else begin
      lsu_l1d.raddr = VA;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = 1;
    end
    tick(1);
    for (int n = 0; n < 100 && !(store ? exu_l1d.ready : lsu_l1d.rready); n++) tick(1);
    check(store ? exu_l1d.ready : lsu_l1d.rready, "high-PPN translation timed out");
    check(store ? exu_l1d.trap : lsu_l1d.trap, "high PPN did not fault");
    check((store ? exu_l1d.cause : lsu_l1d.cause) == XLEN'(expected_cause),
          "high PPN changed access/page-fault priority");
    check(dut.rec_addr == VA, "high PPN changed virtual tval");
    check(dut.u_dtlb.valid == 0, "unsupported PPN entered compact data TLB");
    @(negedge clock);
    exu_l1d.valid = 0;
    exu_l1d.mmu_en = 0;
    lsu_l1d.rvalid = 0;
    tick(3);
    cases++;
  endtask
  task automatic bare_load(input logic [XLEN-1:0] address, input bit denied);
    @(negedge clock);
    lsu_l1d.raddr = address;
    lsu_l1d.ralu = `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    tick(1);
    for (int n = 0; n < 100 && !lsu_l1d.rready; n++) tick(1);
    check(lsu_l1d.rready && lsu_l1d.trap == denied, "Bare alias/fault changed");
    if (denied) check(lsu_l1d.cause == 5 && dut.rec_addr == address, "Bare cause/tval changed");
    else check(lsu_l1d.rdata == 'h12345678, "Bare alias returned wrong data");
    @(negedge clock);
    lsu_l1d.rvalid = 0;
    tick(3);
    cases++;
  endtask
`ifdef RAPT_RV64
  // The store translation port warms the DTLB without requiring a cache fill.
  task automatic terapage_store(input logic [63:0] va, input bit hit, input bit denied);
    @(negedge clock);
    exu_l1d.mmu_en = 1;
    exu_l1d.vaddr = va;
    exu_l1d.walu = `RAPT_SW_WSTRB;
    exu_l1d.valid = 1;
    #1;
    check(dut.raw_stlb_hit == hit, "wrong store TLB residency");
    if (hit) check(dut.dstlb_ptag == 54'(va[38:12]), "wrong store subpage PPN");
    tick(1);
    for (int n = 0; n < 100 && !exu_l1d.ready; n++) tick(1);
    check(exu_l1d.ready && exu_l1d.trap == denied, "wrong terapage store outcome");
    if (denied) check(exu_l1d.cause == 7, "wrong terapage store cause");
    else check(exu_l1d.paddr == 64'(va[38:0]), "wrong terapage store PA");
    @(negedge clock);
    exu_l1d.valid = 0;
    exu_l1d.mmu_en = 0;
    tick(3);
    cases++;
  endtask

  task automatic terapage_access;
    localparam logic [63:0] Base = 64'h0000_2000_8000_1000;
    logic [63:0] va;
    int prior_reads;
    fence();
    csr_bcast.satp_sv48 = 1;
    csr_bcast.satp_ppn = 'h80000;
    leaf = 64'hcf;
    prior_reads = ptw_reads;
    terapage_store(Base, 0, 0);
    terapage_store(Base + 64'h246000, 1, 0);
    for (int b = `RAPT_PADDR_BITS; b < 39; b++) begin
      va = Base | (64'd1 << b);
      terapage_store(va, 1, 1);
      @(negedge clock);
      lsu_l1d.raddr = va;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = 1;
      #1;
      check(dut.raw_tlb_hit && dut.dtlb_ptag == 54'(va[38:12]), "wrong load subpage PPN");
      tick(1);
      for (int n = 0; n < 100 && !lsu_l1d.rready; n++) tick(1);
      check(lsu_l1d.rready && lsu_l1d.trap && lsu_l1d.cause == 5 && dut.rec_addr == va,
            "wrong terapage load cause or VA");
      @(negedge clock);
      lsu_l1d.rvalid = 0;
      tick(3);
      cases++;
    end
    check(ptw_reads == prior_reads + 1, "terapage subpages triggered another walk");
    csr_bcast.satp_sv48 = 0;
  endtask
`endif
  initial begin
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    l1d_bus.rvalid = 0;
    l1d_bus.ptw_rvalid = 0;
    l1d_bus.rdata = 0;
    tick(3);
    reset = 0;
    pmp_update.addr_we = 1;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 1;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.mode_off = '1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_napot = 1;
    tick(1);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    csr_bcast.priv = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = 'h80000;
    check($bits(dut.u_dtlb.ptags[0]) == `RAPT_PADDR_BITS - 12, "data TLB stores excess PPN bits");
    for (int bit_idx = `RAPT_PADDR_BITS - 12; bit_idx < PpnBits; bit_idx++) begin
      target(0, bit_idx, 8'hcf, 5, 0);
      target(1, bit_idx, 8'hcf, 7, 0);
      target(0, bit_idx, 8'hc9, 13, 0);  // X-only, MXR=0: page fault wins over high PA.
      target(1, bit_idx, 8'hc3, 15, 0);  // Read-only leaf: store page fault wins.
      target(0, bit_idx, 8'h8f, 13, 0);  // Svade: A=0 remains a page fault.
      target(0, bit_idx, 8'hcf, 5, 1);  // Unsupported SATP root.
      target(1, bit_idx, 8'hcf, 7, 1);
      target(0, bit_idx, 8'h01, 5, 2);  // Unsupported non-leaf PPN.
      target(1, bit_idx, 8'h01, 7, 2);
    end
`ifdef RAPT_RV64
    terapage_access();
`endif
    bare = 1;
    csr_bcast.dmmu_en = 0;
    csr_bcast.priv = `RAPT_PRIV_M;
    bare_load(PA, 0);
    if (XLEN == 64) begin
      bare_load(XLEN'(64'hffffffff80001000), 0);
      bare_load(XLEN'(64'h0000000180001000), 1);
    end
    $display(
        "PASS: PPN overflow cause/tval/permission priority and Bare aliases XLEN=%0d PA=%0d cases=%0d",
        XLEN, `RAPT_PADDR_BITS, cases);
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "PPN fault timeout");
  end
endmodule

// ---- tb_data_page_permissions ----
module tb_data_page_permissions;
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
  int flag_set[80];
  int flag_count = 0, cases = 0;
  rapt_l1d_access #(
      .XLEN(XLEN)
  ) dut (
      .load_context(check_context),
      .store_context(check_context),
      .ptw_context(check_context),
      .pmp_state,
      .load_addr(XLEN'('h80000000)),
      .store_addr(XLEN'('h80001000)),
      .ptw_addr(XLEN'('h80002000)),
      .ptw_check_active(1'b0),
      .load_size_m1(4'd3),
      .store_walu(8'h0f),
      .cmo_mgmt(1'b0),
`ifdef RAPT_H_EXTENSION
      .load_exec(1'b0),
      .ptw_exec(1'b0),
`endif
      .tlb_hit,
      .stlb_hit,
      .dtlb_pte,
      .dstlb_pte,
      .ptw_result_pte,
      .pmp_load_fault(),
      .load_unmapped_fault(),
      .pmp_store_fault_mmu(),
      .store_unmapped_fault_mmu(),
      .pmp_ptw_fault(),
      .pf_load_tlb,
      .pf_store_tlb,
      .pf_load_ptw,
      .pf_store_ptw
  );
  `include "tb_pmp_state_defaults.svh"
  // Independent access table for legal leaf encodings. Flags are
  // {D,A,G,U,X,W,R}; invalid/nonleaf PTE rejection belongs to the PTW.
  function automatic bit allowed(input int flags, input bit write_access, input bit user_mode,
                                 input bit sum_enabled, input bit mxr_enabled);
    bit mode_ok, type_ok;
    mode_ok = user_mode ? ((flags & 8) != 0) : (((flags & 8) == 0) || sum_enabled);
    case (flags & 7)
      1, 5: type_ok = !write_access;
      3, 7: type_ok = 1;
      4: type_ok = !write_access && mxr_enabled;
      default: type_ok = 0;
    endcase
    return mode_ok && type_ok && ((flags & 32) != 0) && (!write_access || (flags & 64) != 0);
  endfunction
  initial begin
    init_pmp_state_defaults(1);
    // Valid leaf flag payloads only; all U/G/A/D combinations retained.
    for (int f = 0; f < 128; f++) begin
      if ((f & 7) == 1 || (f & 7) == 3 || (f & 7) == 4 || (f & 7) == 5 || (f & 7) == 7) begin
        flag_set[flag_count] = f;
        flag_count++;
      end
    end
    assert (flag_count == 80)
    else $fatal(1, "leaf enumeration incomplete");
    for (int origin = 0; origin < 6; origin++) begin
      // Direct S/U, MPRV->S/U, then S/U with MPRV=1 and opposite MPP.
      // MPRV must be ignored outside M mode.
      csr_bcast.priv = origin<2 || origin>=4
          ? (origin%2==0 ? `RAPT_PRIV_S : `RAPT_PRIV_U) : `RAPT_PRIV_M;
      csr_bcast.mprv = origin>=2;
      csr_bcast.mpp = origin==2 ? `RAPT_PRIV_S : origin==3 ? `RAPT_PRIV_U
          : (origin%2==0 ? `RAPT_PRIV_U : `RAPT_PRIV_S);
      for (int controls = 0; controls < 4; controls++) begin
        csr_bcast.sum=1'(controls & 1);
        csr_bcast.mxr=1'(controls >> 1);
        for (int n = 0; n < 80; n++) begin
          // Distinct payloads prevent identical-input wiring from hiding
          // accidental use of the wrong TLB/PTW permission source.
          dtlb_pte=7'(flag_set[n]);
          dstlb_pte=7'(flag_set[(n+7)%80]);
          ptw_result_pte=7'(flag_set[(n+13)%80]);
          for (int hits = 0; hits < 4; hits++) begin
            tlb_hit=1'(hits & 1);
            stlb_hit=1'(hits >> 1);
            #1;
            assert (pf_load_tlb == (tlb_hit && !allowed(
                int'(dtlb_pte), 0, 1'(origin % 2), csr_bcast.sum, csr_bcast.mxr
            )) && pf_store_tlb == (stlb_hit && !allowed(
                int'(dstlb_pte), 1, 1'(origin % 2), csr_bcast.sum, csr_bcast.mxr
            )) && pf_load_ptw == !allowed(
                int'(ptw_result_pte), 0, 1'(origin % 2), csr_bcast.sum, csr_bcast.mxr
            ) && pf_store_ptw == !allowed(
                int'(ptw_result_pte), 1, 1'(origin % 2), csr_bcast.sum, csr_bcast.mxr
            ))
            else
              $fatal(
                  1,
                  "permission origin=%0d controls=%0d leaf=%0d hits=%0d",
                  origin,
                  controls,
                  n,
                  hits
              );
            cases++;
          end
        end
      end
    end
    assert (cases == 7680)
    else $fatal(1, "permission matrix incomplete");
    $display("PASS: data page permissions XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_data_tlb_ports ----
module data_tlb_ports_case #(
    parameter int Ways = 0
) (
    output bit finished = 0
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int LeafPages = XLEN == 64 ? 512 : 1024;
  logic clock = 0, reset = 1, flush = 0, sfence_valid = 0;
  always #5 clock = ~clock;
  logic lookup_valid = 1, lookup_b_valid = 1;
  logic [XLEN-1:12] lookup_vtag = 1, lookup_b_vtag = 2, fill_vtag = 0;
  logic [8:0] lookup_asid = 7, lookup_b_asid = 8, fill_asid = 0;
  logic hit, hit_b, superpage, fill_valid = 0;
  logic [2:0] fill_level = 0;
  logic [XLEN-1:10] ptag, ptag_b, fill_ptag = 0;
  logic [6:0] pte_flags, pte_flags_b, fill_pte = 0;
  logic [1:0] pbmt, pbmt_b, fill_pbmt = 0;
  logic [9:0] verdict, verdict_b, fill_verdict = 0;
  rapt_data_tlb #(
      .ENTRIES(16),
      .WAYS(Ways),
      .SecondPort(1)
  ) dut (
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1),
      .lookup_sv48(1'b0),
      .lookup_b_sv48(1'b0),
      .fill_sv48(1'b0),
`ifdef RAPT_H_EXTENSION
      .lookup_mode(2'b00),
      .g_perm(),
      .lookup_b_mode(2'b00),
      .g_perm_b(),
      .fill_mode(2'b00),
      .fill_g_perm(3'b111),
`endif
      .fill_level,
      .clock,
      .reset,
      .flush,
      .sfence_valid,
      .lookup_valid,
      .lookup_vtag,
      .lookup_asid,
      .hit,
      .ptag,
      .pte_flags,
      .pbmt,
      .superpage,
      .verdict,
      .lookup_b_valid,
      .lookup_b_vtag,
      .lookup_b_asid,
      .hit_b,
      .ptag_b,
      .pte_flags_b,
      .pbmt_b,
      .verdict_b,
      .fill_valid,
      .fill_ptag,
      .fill_vtag,
      .fill_asid,
      .fill_pte,
      .fill_verdict,
      .fill_pbmt
  );
  `include "tb_tick.svh"
  task automatic check(input bit ok, input string why);
    if (!ok) $fatal(1, "XLEN=%0d ways=%0d: %s", XLEN, Ways, why);
  endtask
  task automatic put(input int vpn, input int asid, input bit global_bit);
    @(negedge clock);
    fill_valid = 1;
    fill_vtag = (XLEN-12)'(vpn);
    fill_ptag = (XLEN-10)'('h80000 + vpn);
    fill_asid = 9'(asid);
    fill_pte = 7'h63 | (global_bit ? 7'h10 : 7'h00);
    fill_pbmt = 2'(vpn % 3);
    fill_verdict = 10'(vpn + 512);
    tick();
    @(negedge clock);
    fill_valid = 0;
  endtask
  task automatic probe_both(input int a, input int b, input bit expect_a, input bit expect_b);
    lookup_vtag = (XLEN-12)'(a);
    lookup_b_vtag = (XLEN-12)'(b);
    #1;
    check(hit == expect_a && hit_b == expect_b, $sformatf(
          "ports a=%x/%0d b=%x/%0d hits=%b%b expected=%b%b valid=%x",
          a,
          lookup_asid,
          b,
          lookup_b_asid,
          hit,
          hit_b,
          expect_a,
          expect_b,
          dut.valid
          ));
    if (expect_a) begin
      check(!superpage, "base page allowed a cross-page load prefetch");
      check(ptag == (XLEN - 10)'('h80000 + a), "port A PPN");
      check(pbmt == 2'(a % 3) && verdict == 10'(a + 512), "port A attributes");
    end
    if (expect_b) begin
      check(ptag_b == (XLEN - 10)'('h80000 + b), "port B PPN");
      check(pbmt_b == 2'(b % 3) && verdict_b == 10'(b + 512), "port B attributes");
    end
  endtask
  initial begin
    tick();
    tick();
    @(negedge clock);
    reset = 0;
    lookup_asid = 7;
    lookup_b_asid = 8;
    put(1, 7, 0);
    put(2, 8, 0);
    probe_both(1, 2, 1, 1);
    lookup_asid = 8;
    lookup_b_asid = 7;
    probe_both(1, 2, 0, 0);
    probe_both(2, 1, 1, 1);
    // A fill is independent of both lookup addresses and may update the
    // row currently read by the other port, without duplicating that row.
    put(3, 8, 1);
    probe_both(2, 3, 1, 1);
    put(2, 8, 0);
    probe_both(3, 2, 1, 0);
    lookup_b_asid = 8;
    probe_both(2, 2, 1, 1);
    check(pte_flags == pte_flags_b && pbmt == pbmt_b && verdict == verdict_b,
          "same row disagrees between lookup ports");
    for (int n = 0; n < 3; n++) begin
      @(negedge clock);
      sfence_valid = 1;
      tick();
      @(negedge clock);
      sfence_valid = 0;
      probe_both(2, 3, 0, 0);
      put(2, 8, 0);
      put(3, 8, 1);
      probe_both(2, 3, 1, 1);
    end
    // A local/global overlap may hit two CAM rows or two indexed ways.
    // Both ports must select the same complete tuple rather than merge fields.
    for (int global_first = 0; global_first < 2; global_first++) begin
      @(negedge clock);
      flush = 1;
      tick();
      @(negedge clock);
      flush = 0;
      for (int owner = 0; owner < 2; owner++) begin
        fill_valid = 1;
        fill_vtag = (XLEN-12)'('h40001);
        fill_asid = 9'(owner == global_first ? 4 : 3);
        fill_pte = owner == global_first ? 7'h73 : 7'h63;
        fill_ptag = (XLEN-10)'('h80001 + owner);
        fill_pbmt = 2'(owner + 1);
        fill_verdict = owner == 0 ? 10'h155 : 10'h2aa;
        tick();
        @(negedge clock);
      end
      fill_valid = 0;
      lookup_vtag = fill_vtag;
      lookup_b_vtag = fill_vtag;
      lookup_asid = 3;
      lookup_b_asid = 3;
      #1;
      check(hit && hit_b && !superpage && ptag == fill_ptag && ptag_b == fill_ptag,
            "overlapping entries mixed PPNs");
      check(
          pte_flags == fill_pte && pte_flags_b == fill_pte
            && pbmt == fill_pbmt && pbmt_b == fill_pbmt
            && verdict == fill_verdict && verdict_b == fill_verdict,
          "overlapping entries mixed permissions/PBMT/verdict");
    end
    // SATP/PMP invalidation wins a simultaneous fill on both ports.
    flush = 1;
    put(2, 8, 0);
    flush = 0;
    probe_both(2, 3, 0, 0);
    // The two ports address different 4 KiB subpages and different base sets.
    lookup_asid = 7;
    lookup_b_asid = 7;
    put(1, 7, 0);
    put(2, 7, 0);
    fill_level = 1;
    put(3, 7, 0);
    lookup_vtag = 1;
    lookup_b_vtag = (XLEN-12)'(XLEN == 64 ? 511 : 1023);
    #1;
    check(
        hit && hit_b && superpage && ptag == (XLEN-10)'('h80001)
          && ptag_b == (XLEN-10)'('h80000 + lookup_b_vtag),
        "dual-port superpage PPN");
    check($countones(dut.valid) == 1, "promotion retained overlapping base pages");
    check(verdict == 0 && verdict_b == 0, "another 4 KiB page reused the fill PMP/PMA verdict");
    lookup_vtag = fill_vtag;
    #1;
    check(hit && verdict == fill_verdict && verdict_b == 0, "port A physical verdict scope");
    lookup_vtag = 1;
    lookup_b_vtag = fill_vtag;
    #1;
    check(hit_b && verdict == 0 && verdict_b == fill_verdict, "port B physical verdict scope");
    fill_level = 0;
    put(1, 7, 0);
    probe_both(1, 2, 1, 0);
    fill_level = 1;
    for (int n = 1; n <= 6; n++) put(n * LeafPages + 3, 7, 0);
    for (int n = 1; n <= 6; n++) begin
      lookup_vtag = (XLEN-12)'(n * LeafPages + 1);
      lookup_b_vtag = (XLEN-12)'((7 - n) * LeafPages + 5);
      #1;
      check(
          hit && hit_b && superpage && ptag == (XLEN-10)'('h80000 + lookup_vtag)
            && ptag_b == (XLEN-10)'('h80000 + lookup_b_vtag),
          "disjoint resident leaves collided on their common 4 KiB fill offset");
    end
    $display("PASS: shared data TLB dual lookup/fill/invalidation XLEN=%0d ways=%0d", XLEN, Ways);
    finished = 1;
  end
endmodule

module tb_data_tlb_ports;
  wire [2:0] finished;
  for (genvar w = 0; w < 3; w++) begin : g_ways
    data_tlb_ports_case #(.Ways(w)) test_case (finished[w]);
  end
  initial begin
    wait (&finished);
    $display("PASS: shared CAM/direct/two-way data TLB ports");
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "shared data TLB timeout");
  end
endmodule
