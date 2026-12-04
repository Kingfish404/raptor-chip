`include "rapt.svh"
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
