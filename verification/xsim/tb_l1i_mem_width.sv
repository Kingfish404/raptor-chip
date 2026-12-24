`include "rapt.svh"
`include "rapt_if.svh"

// Hold a critical instruction in the high lane while the rest of a line
// arrives. Check every installed word, including unaligned 32-bit fetches
// spanning a bank or beat. A failed speculative beat must be retried.
module tb_l1i_mem_width;
  localparam int XLEN = `RAPT_XLEN;
  localparam int BeatBytes = `RAPT_MEM_DATA_W / 8;
  localparam logic [XLEN-1:0] Base = XLEN'('h80000000);
  logic clock = 0, reset = 1;
  always #5 clock = !clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i dut (
      .pmp_flush(1'b0),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .io_authorized(1'b0),
      .io_start(),
      .io_owner_pc(),
      .*
  );
  `include "tb_core_bcast_defaults.svh"
  `include "tb_pmp_state_defaults.svh"
  `include "tb_common.svh"

  function automatic logic [31:0] word_at(input logic [XLEN-1:0] addr);
    return {addr[15:2], 2'b11, ~addr[15:2], 2'b11};
  endfunction

  logic [XLEN-1:0] beats[$];
  int starts = 0, returns = 0;
  assign l1i_bus.rready = 1;
  always @(posedge clock) begin
    if (!reset && l1i_bus.arvalid) begin
      check(l1i_bus.arburst && l1i_bus.arburst64 && l1i_bus.araddr[5:0] == 0, "refill framing");
      if (l1i_bus.araddr == Base) starts++;
      for (int i = 0; i < 64; i += BeatBytes) beats.push_back(l1i_bus.araddr + XLEN'(i));
    end
  end
  always @(negedge clock) begin
    l1i_bus.rvalid = 0;
    l1i_bus.rerr = 0;
    if (!reset && beats.size() != 0) begin
      automatic logic [XLEN-1:0] addr = beats.pop_front();
      l1i_bus.rvalid = 1;
      l1i_bus.rerr = addr == Base + XLEN'(64-BeatBytes) && starts == 1;
      for (int w = 0; w < BeatBytes / 4; w++)
      l1i_bus.rdata[32*w+:32] = l1i_bus.rerr ? '0 : word_at(addr + XLEN'(4 * w));
      if (addr[XLEN-1:6] == Base[XLEN-1:6]) returns++;
    end
  end

  task automatic fetch(input int offset);
    logic [31:0] lo, hi, expected;
    @(negedge clock);
    ifu_l1i.pc = Base + XLEN'(offset);
    lo = word_at(ifu_l1i.pc);
    hi = word_at(ifu_l1i.pc + 4);
    expected = ifu_l1i.pc[1] ? {hi[15:0],lo[31:16]} : lo;
    for (int i = 0; i < 100; i++) begin
      @(posedge clock);
      if (ifu_l1i.valid) begin
        if (ifu_l1i.trap || ifu_l1i.inst_n0 != expected)
          $fatal(1, "bad fetch at +%0d, got %h expected %h", offset, ifu_l1i.inst_n0, expected);
        return;
      end
    end
    $fatal(1, "fetch stalled at +%0d", offset);
  endtask

  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = Base + 12;
    ifu_l1i.consumed = 1;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    l1i_bus.burst_capable = 1;
    l1i_bus.ptw_rvalid = 0;
    l1i_bus.ptw_rerr = 0;
    tick(4);
    reset = 0;
    fetch(12);
    tick(20);
    check(starts == 1 && returns == 64 / BeatBytes, "initial refill length");
    fetch(60);
    tick(20);
    for (int offset = 0; offset <= 60; offset += 2) fetch(offset);
    check(starts == 2 && returns == 128 / BeatBytes, "unexpected refetch count");
    $display("PASS: L1I %0d-bit refill, high lane, split fetches and error retry",
             `RAPT_MEM_DATA_W);
    $finish;
  end
endmodule
