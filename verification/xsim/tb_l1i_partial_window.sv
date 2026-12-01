`include "rapt.svh"
`include "rapt_if.svh"

module tb_l1i_partial_window;
  localparam int XLEN = `RAPT_XLEN;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_state_if pmp_state ();
  ifu_l1i_if ifu_l1i ();
  l1i_bus_if l1i_bus ();
  rapt_l1i #(
      .L1I_LEN(2),
      .L1I_LINE_LEN(4),
      .L1I_N_WAYS(4),
      .CacheLru(0)
  ) dut (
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
  logic [XLEN-1:0] requests[$], response_addr;
  localparam logic [XLEN-1:0] BurstBase = XLEN'(32'h80000200);
  localparam logic [XLEN-1:0] FaultBase = XLEN'(32'h80000480);
  int target_bursts, fault_bursts;
  bit hold_tail, inject_error;
  function automatic logic [31:0] word_at(input logic [XLEN-1:0] addr);
    // Both halfwords begin a 32-bit instruction, including at sector end.
    return {addr[15:2], 2'b11, 16'h0013};
  endfunction
  assign l1i_bus.rready = 1;
  always @(posedge clock) begin
    if (reset) begin
      target_bursts = 0;
      fault_bursts = 0;
    end else if (l1i_bus.arvalid && l1i_bus.rready) begin
      assert (!l1i_bus.ar_ptw)
      else $fatal(1, "unexpected page walk");
      if (l1i_bus.arburst) begin
        assert (l1i_bus.arburst64 && l1i_bus.araddr[5:0] == 0)
        else $fatal(1, "expected an aligned 64-byte refill");
        if (l1i_bus.araddr == BurstBase) target_bursts++;
        if (l1i_bus.araddr == FaultBase) fault_bursts++;
        for (int beat = 0; beat < 8; beat++) requests.push_back(l1i_bus.araddr + XLEN'(8 * beat));
      end else requests.push_back(l1i_bus.araddr);
    end
  end
  always @(negedge clock) begin
    l1i_bus.rvalid = 0;
    l1i_bus.rerr = 0;
    if (!reset && requests.size() != 0 && !(hold_tail && requests[0] == FaultBase + 24)) begin
      response_addr = requests.pop_front();
      l1i_bus.rerr = inject_error && response_addr == FaultBase + 56;
      if (l1i_bus.burst_capable)
        l1i_bus.rdata = XLEN'({word_at(response_addr + XLEN'(4)), word_at(response_addr)});
      else if (XLEN == 64 && response_addr[2]) l1i_bus.rdata = XLEN'(word_at(response_addr)) << 32;
      else l1i_bus.rdata = XLEN'(word_at(response_addr));
      l1i_bus.rvalid = 1;
    end
  end
  task automatic fetch(input logic [XLEN-1:0] pc);
    logic [31:0] first_word, second_word, expected_inst;
    bit seen;
    @(negedge clock);
    ifu_l1i.pc = pc;
    first_word = word_at(pc & ~XLEN'(3));
    second_word = word_at((pc & ~XLEN'(3)) + XLEN'(4));
    expected_inst = pc[1] ? {second_word[15:0], first_word[31:16]} : first_word;
    seen = 0;
    for (int cycle = 0; cycle < 100; cycle++) begin
      @(posedge clock);
      if (ifu_l1i.valid) begin
        assert (!ifu_l1i.trap && ifu_l1i.inst_n0 == expected_inst)
        else $fatal(1, "partial-line instruction mismatch pc=%h", pc);
        seen = 1;
      end
      if (seen && dut.l1i_state == 3'b000 && !dut.install_valid_q) begin
        repeat (3) @(negedge clock);
        return;
      end
    end
    $fatal(1, "partial-line fetch stalled pc=%h", pc);
  endtask
  task automatic expect_burst_hit(input logic [XLEN-1:0] pc);
    @(negedge clock);
    ifu_l1i.pc = pc;
    for (int cycle = 0; cycle < 80; cycle++) begin
      @(posedge clock);
      if (ifu_l1i.valid && dut.burst_inflight_q) begin
        assert (!ifu_l1i.trap && ifu_l1i.inst_n0 == word_at(pc))
        else $fatal(1, "wrong hit under refill pc=%h", pc);
        return;
      end
    end
    $fatal(1, "no hit while demand burst tail held pc=%h", pc);
  endtask
  initial begin
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1);
    init_pmp_state_defaults(1);
    ifu_l1i.pc = 'h80000000;
    ifu_l1i.consumed = 1;
    ifu_l1i.cancel = 0;
    ifu_l1i.invalid = 0;
    ifu_l1i.prefetch_valid = 0;
    ifu_l1i.prefetch_pc = 0;
    l1i_bus.rvalid = 0;
    l1i_bus.burst_capable = 0;
    l1i_bus.rdata = 0;
    l1i_bus.ptw_rvalid = 0;
    l1i_bus.ptw_rerr = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    // The target line occupies way one. Only its first eight-word sector
    // is present when a split instruction needs the missing second sector.
    fetch('h80000000);
    fetch('h80000100);
    assert (dut.hit_way_sel == 1)
    else $fatal(1, "target did not occupy a nondefault way");
    fetch('h8000011e);
    fetch('h80000120);
    fetch('h8000013e);
    fetch('h80000140);
    if (XLEN == 64) begin
      l1i_bus.burst_capable = 1;
      // Hold a demand on the first pair through the last beat. All sixteen
      // words must be present once that beat passes the install register.
      fork
        fetch(BurstBase);
        begin
          bit last_seen;
          for (int cycle = 0; cycle < 100 && !last_seen; cycle++) begin
            @(posedge clock);
            last_seen = l1i_bus.rvalid && response_addr == BurstBase + 56;
          end
          assert (last_seen)
          else $fatal(1, "last burst beat did not arrive");
          @(posedge clock);
          @(negedge clock);
          assert (&dut.valid_curr[dut.hit_way_sel])
          else $fatal(1, "last burst beat left word holes in the demand line");
        end
      join
      for (int word_idx = 0; word_idx < 16; word_idx++) fetch(BurstBase + XLEN'(4 * word_idx));
      assert (target_bursts == 1)
      else $fatal(1, "installed line required %0d bursts", target_bursts);
      // Hold one demand burst after its critical words arrive. Switch to a
      // resident line, then fail the final beat of the outstanding burst.
      hold_tail = 1;
      inject_error = 1;
      expect_burst_hit(FaultBase);
      expect_burst_hit(BurstBase);
      @(negedge clock);
      hold_tail = 0;
      fetch(BurstBase);
      inject_error = 0;
      fetch(FaultBase + 60);
      assert (fault_bursts == 2 && (&dut.valid_curr[dut.hit_way_sel]))
      else $fatal(1, "failed speculative beat was not retried by demand");
    end
    $display("PASS: partial nondefault-way sector and cross-line fetch progress");
    $finish;
  end
endmodule
