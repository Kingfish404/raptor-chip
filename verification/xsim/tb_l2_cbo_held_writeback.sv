`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"
`include "rapt_soc_if.svh"

// A pending CBO makes the L2 refuse reads, and the bus holds an L1D writeback
// behind a refused read of its line. So the CBO must not wait for a writeback
// that the L1D announces, neither of another block nor of its own block.
// Writebacks of its own block hold younger stores, which must not merge with
// the copy that the CBO removes.
module tb_l2_cbo_held_writeback;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam int BeatBytes = `RAPT_MEM_DATA_W / 8;
  localparam int LineBytes = `RAPT_CACHE_LINE_BYTES;
  localparam int RamBytes = 4096;
  localparam int Limit = 3000;
  localparam int Runs = 4;
  localparam int Kinds = 3;
  localparam string Name[Kinds] = '{
      "another block",
      "the stored block",
      "the stored block after a device write"
  };
  localparam logic [7:0] Full = 8'(2 ** Bytes - 1);
  localparam logic [XLEN-1:0] Base = XLEN'('h80000000);
  // The L2 starts pending CBOs in the order of their sets.
  localparam logic [XLEN-1:0] Dirty = Base;
  localparam logic [XLEN-1:0] Clean = Base + XLEN'(LineBytes);
  localparam logic [XLEN-1:0] Other = Base + XLEN'(6 * LineBytes);
  localparam logic [XLEN-1:0] Target = Base + XLEN'(8 * LineBytes);
  localparam logic [XLEN-1:0] Older = XLEN'('h11223344);
  localparam logic [XLEN-1:0] Younger = XLEN'('h13579bdf);

  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  ifu_l1i_if ifu_l1i ();
  l2_client_if l2_client ();
  axi4_if io_master ();
  logic writeback_drain_i = 0, writeback_cbo_i = 0;
  logic [XLEN-1:6] writeback_block_i = '0;
  logic writeback_done_o, writeback_error_o;
  rapt_memory #(
      .L1dWriteBack(1)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .ifetch_io_authorized_i(1'b0),
      .ifetch_io_start_o(),
      .ifetch_io_owner_pc_o(),
      .data_idle_o(),
      .writeback_idle_o(),
      .stores_empty_i(!lsu_l1d.wvalid),
      .writeback_clean_i(!writeback_cbo_i),
      .writeback_cbo_invalidate_i(1'b1),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      .*
  );
  rapt_l2_subsystem l2_subsystem (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .client(l2_client),
      .io_master
  );
  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  function automatic logic [XLEN-1:0] at(input logic [XLEN-1:0] block, input int index);
    return block + XLEN'(index * Bytes);
  endfunction

  // Memory with one read and one write at a time.
  logic [7:0] ram[RamBytes];
  logic reading, writing, responding;
  logic hold_memory = 0;
  logic [XLEN-1:0] read_addr, write_addr;
  logic [3:0] read_id, write_id;
  int beats_left, read_step, write_step;
  function automatic int offset_of(input logic [XLEN-1:0] addr);
    return int'(addr - Base) % RamBytes;
  endfunction
  function automatic logic [XLEN-1:0] memory_word(input logic [XLEN-1:0] addr);
    for (int b = 0; b < Bytes; b++) memory_word[b*8+:8] = ram[offset_of(addr)+b];
  endfunction
  assign io_master.arready = !reading;
  assign io_master.rvalid = reading && !hold_memory;
  assign io_master.rid = read_id;
  assign io_master.rresp = 0;
  assign io_master.rlast = beats_left == 1;
  assign io_master.awready = !writing && !responding;
  assign io_master.wready = writing;
  assign io_master.bvalid = responding && !hold_memory;
  assign io_master.bid = write_id;
  assign io_master.bresp = 0;
  always_comb
    for (int b = 0; b < BeatBytes; b++)
      io_master.rdata[b*8+:8] = ram[offset_of(read_addr)/BeatBytes*BeatBytes+b];
  always @(posedge clock) begin
    if (reset) begin
      reading <= 0;
      writing <= 0;
      responding <= 0;
    end else begin
      if (io_master.arvalid && io_master.arready) begin
        reading <= 1;
        read_addr <= io_master.araddr;
        read_id <= io_master.arid;
        read_step <= 1 << io_master.arsize;
        beats_left <= int'(io_master.arlen) + 1;
      end else if (io_master.rvalid && io_master.rready) begin
        beats_left <= beats_left - 1;
        read_addr <= read_addr + XLEN'(read_step);
        if (beats_left == 1) reading <= 0;
      end
      if (io_master.awvalid && io_master.awready) begin
        writing <= 1;
        write_addr <= io_master.awaddr;
        write_id <= io_master.awid;
        write_step <= 1 << io_master.awsize;
      end
      if (io_master.wvalid && io_master.wready) begin
        for (int b = 0; b < BeatBytes; b++)
        if (io_master.wstrb[b])
          ram[offset_of(write_addr)/BeatBytes*BeatBytes+b] <= io_master.wdata[b*8+:8];
        write_addr <= write_addr + XLEN'(write_step);
        writing <= !io_master.wlast;
        responding <= io_master.wlast;
      end
      if (io_master.bvalid && io_master.bready) responding <= 0;
      if (writeback_error_o) $fatal(1, "unexpected writeback error");
    end
  end

  // An access that does not finish ends its run.
  bit stopped, wrong, asleep;
  task automatic store(input logic [XLEN-1:0] addr, input logic [XLEN-1:0] data,
                       input logic [7:0] mask);
    if (stopped) return;
    @(negedge clock);
    lsu_l1d.waddr = addr;
    lsu_l1d.wdata = data;
    lsu_l1d.walu = mask;
    lsu_l1d.wvalid = 1;
    stopped = 1;
    for (int n = 0; n < Limit && stopped; n++) begin
      @(posedge clock);
      if (lsu_l1d.wready) stopped = 0;
    end
    @(negedge clock);
    lsu_l1d.wvalid = 0;
  endtask
  // A load that misses leaves the L1D and returns after a wake-up.
  task automatic load(input logic [XLEN-1:0] addr);
    if (stopped) return;
    @(negedge clock);
    lsu_l1d.raddr = addr;
    lsu_l1d.ralu = XLEN == 64 ? `RAPT_ALU_LD__ : `RAPT_ALU_LW__;
    lsu_l1d.rvalid = 1;
    stopped = 1;
    for (int n = 0; n < Limit && stopped; n++) begin
      @(posedge clock);
      asleep = (asleep || (lsu_l1d.rvalid && lsu_l1d.rmiss)) && !lsu_l1d.miss_wake;
      if (lsu_l1d.rvalid && lsu_l1d.rready) begin
        stopped = 0;
        if (lsu_l1d.trap || lsu_l1d.rdata != memory_word(addr)) wrong = 1;
      end
      @(negedge clock);
      lsu_l1d.rvalid = stopped && !asleep;
    end
    lsu_l1d.rvalid = 0;
    asleep = 0;
  endtask
  // The L1D writes one block back before a CBO retires, or all blocks (FENCE.I).
  task automatic clean(input bit cbo, input logic [XLEN-1:0] addr);
    if (stopped) return;
    @(negedge clock);
    writeback_block_i = addr[XLEN-1:6];
    writeback_cbo_i = cbo;
    writeback_drain_i = 1;
    stopped = 1;
    for (int n = 0; n < Limit && stopped; n++) begin
      @(negedge clock);
      if (writeback_done_o) stopped = 0;
    end
    writeback_drain_i = 0;
    writeback_cbo_i = 0;
    if (stopped) return;
    cmu_bcast.cbo_block = addr[XLEN-1:6];
    cmu_bcast.cbo_inval = cbo;
    cmu_bcast.flush_pipe = 1;
    @(negedge clock);
    cmu_bcast.cbo_inval = 0;
    cmu_bcast.flush_pipe = 0;
  endtask

  // Kind 0: The last CBO targets another block, which holds an older store.
  // Kind 1: It targets the stored block, which holds an older store.
  // Kind 2: It targets the stored block, which a device has changed in memory.
  int stops[Kinds], losses[Kinds];
  task automatic run(input int kind, input int cleans);
    logic [XLEN-1:0] block;
    logic [XLEN-1:0] expected[3];
    block = kind == 0 ? Other : Target;
    reset = 1;
    stopped = 0;
    wrong = 0;
    hold_memory = 0;
    for (int i = 0; i < RamBytes; i++) ram[i] = 8'(i * 7 + (i >> 8));
    repeat (5) @(negedge clock);
    reset = 0;
    if (kind == 2) begin
      load(Target);
      ram[offset_of(at(Target, 2))] ^= 8'hff;
    end else begin
      store(at(block, 4), Older, Full);
      clean(0, block);
    end
    expected[0] = ~Younger;
    expected[1] = memory_word(at(Target, 1));
    expected[1][7:0] = 8'ha5;
    expected[2] = memory_word(at(Target, 2));
    // The writeback of the first block keeps the other CBOs pending. CBOs of
    // clean blocks then delay the last one.
    store(Dirty, Older, Full);
    clean(1, Dirty);
    hold_memory = 1;
    for (int i = 0; i < cleans; i++) clean(1, Clean + XLEN'(i * LineBytes));
    clean(1, block);
    fork
      begin
        // The byte store misses in the partly valid line, which causes a
        // writeback and a read. The next store makes the line dirty again.
        // The load needs another writeback, which the bus holds behind the read.
        store(at(Target, 0), Younger, Full);
        store(at(Target, 1), XLEN'('ha5), 8'h01);
        store(at(Target, 0), ~Younger, Full);
        load(at(Target, 2));
      end
      begin
        repeat (40) @(negedge clock);
        hold_memory = 0;
      end
    join
    repeat (200) @(negedge clock);
    if (kind != 2 && memory_word(at(block, 4)) != Older) wrong = 1;
    clean(1, Target);
    repeat (200) @(negedge clock);
    for (int i = 0; i < 3; i++) if (memory_word(at(Target, i)) != expected[i]) wrong = 1;
    if (stopped) stops[kind]++;
    else if (wrong) losses[kind]++;
  endtask

  initial begin
    init_l1d_inputs();
    lsu_l1d.rvalid_b = 0;
    lsu_l1d.replay_allowed = 1;
    ifu_l1i.pc = 0;
    ifu_l1i.invalid = 1;
    ifu_l1i.consumed = 0;
    ifu_l1i.cancel = 0;
    ifu_l1i.prefetch_pc = 0;
    ifu_l1i.prefetch_valid = 0;
    if (!rapt_pkg::L2LinkConfig.cache || rapt_pkg::L2LinkConfig.inclusive)
      $fatal(1, "requires a non-inclusive L2");
    for (int kind = 0; kind < Kinds; kind++) begin
      for (int cleans = 0; cleans < Runs; cleans++) run(kind, cleans);
      $display("CBO of %s: %0d of %0d runs stopped, %0d lost data", Name[kind], stops[kind], Runs,
               losses[kind]);
    end
    if (stops.sum() + losses.sum() != 0) $fatal(1, "pending CBOs and L1D writebacks collide");
    $display("PASS: RV%0d pending CBOs do not wait for L1D writebacks", XLEN);
    $finish;
  end
endmodule
