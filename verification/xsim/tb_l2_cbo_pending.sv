`include "rapt.svh"

// Stress the tag store independently of the L2 directory and the core's CBO rate.
module tb_l2_cbo_pending #(
    parameter int SetBits = 10
);
  localparam int Xlen = `RAPT_XLEN;
  localparam int LineBits = $clog2(512 / Xlen);
  localparam logic [17:0] TagA = 18'h8123;
  // With a wide PA use tags that differ only in the top stored bit.
  localparam logic [17:0] TagB = `RAPT_PADDR_BITS >= SetBits + 24 ? 18'h28123 : 18'h8234;

  logic clock = 0;
  logic reset = 1;
  logic inval = 0;
  logic [Xlen-1:6] block_addr = '0;
  logic [8*22-1:0] entries;
  logic [2*SetBits+3+LineBits+50-1:0] bus;
  logic [(1<<SetBits)-1:0] pending, mask;

  always #5 clock = ~clock;

  rapt_l2_cbo_ctrl #(
      .XLEN(Xlen),
      .L2_LEN(SetBits),
      .L2_LINE_LEN(LineBits)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .cbo_inval_i(inval),
      .cbo_block_i(block_addr),
      .idle_ready_i(1'b1),
      .dir_scan_ready_i(1'b1),
      .dir_scan_result_valid_i(1'b1),
      .dir_scan_entries_i(entries),
      .dir_clear_ready_i(1'b1),
      .dir_write_ready_i(1'b1),
      .rel_bus_i('0),
      .probe_ready_i(1'b1),
      .probe_release_fire_i(1'b0),
      .dir_write_state_i('0),
      .l2_sram_wblock_i(1'b0),
      .m_aw_fire_i(1'b0),
      .m_w_fire_i(1'b0),
      .m_b_fire_i(1'b0),
      .m_bresp_i('0),
      .cbo_bus_o(bus),
      .cbo_pending_o(pending),
      .cbo_mask_o(mask)
  );

  `include "tb_common.svh"

  task automatic send(input int idx, input logic [17:0] tag);
    block_addr = (Xlen - 6)'({tag, SetBits'(idx)});
    inval = 1;
    tick(1);
    inval = 0;
  endtask

  task automatic scan(input int idx, input logic [17:0] tag, input bit broad);
    check(dut.cbo_scan_valid_o, "scan was not issued on time");
    check(dut.cbo_active_set == SetBits'(idx), "incorrect priority");
    check(dut.cbo_active_tag == tag, "lost first pending tag");
    check(dut.cbo_active_broad == broad, "wrong coalescing decision");
    // Two clean resident ways. An exact scan must stop at the matching way.
    tick(2);
    tick(broad ? 8 : (tag == TagA ? 1 : 2));
    check(dut.cbo_apply, "wrong clear cycle");
    check(dut.cbo_exact_invalidate_o == !broad, "wrong invalidation granularity");
  endtask

  initial begin
    entries = '0;
    entries[0+:22] = {1'b0, 2'b01, 1'b0, TagA};
    entries[22+:22] = {1'b0, 2'b01, 1'b0, TagB};
    tick(2);
    reset = 0;

    // Last possible duplicate before SELECT, then enqueue another set during SELECT.
    send(5, TagA);
    send(5, TagB);
    send(7, TagB);
    scan(5, TagA, 1);
    tick(1);

    // Reuse the broadened row. A new lower member wins in the already chosen group.
    send(5, TagB);
    send(7, TagA);
    scan(5, TagB, 0);
    send(5, TagB);  // Invalidate on the very edge that would retire the row.
    tick(2);
    scan(5, TagB, 1);
    tick(3);
    scan(7, TagB, 1);
    tick(1);
    check(pending == '0, "failed to drain coalesced rows");

    // An identical duplicate before SELECT stays exact. An arrival on SELECT
    // must leave that scan intact and force a subsequent broad scan.
    send(31, TagA);
    send(31, TagA);
    send(31, TagA);
    scan(31, TagA, 0);
    tick(3);
    scan(31, TagA, 1);
    tick(1);
    check(pending == '0, "selection collision lost or stuck");

    send((1 << SetBits) - 1, TagB);
    reset = 1;
    tick(1);
    reset = 0;
    check(pending == '0, "pending invalidations survived reset");
    send((1 << SetBits) - 1, TagA);
    tick(2);
    scan((1 << SetBits) - 1, TagA, 0);
    tick(1);
    check(pending == '0, "highest set did not retire");
    $display("PASS: CBO pending tags and replay XLEN=%0d sets=%0d", Xlen, 1 << SetBits);
    $finish;
  end
endmodule
