`include "rapt.svh"
`include "rapt_soc_if.svh"

// Fill and dirty all ways of one set. The next miss must evict a complete,
// ordered line, irrespective of which way the replacement policy selects.
module tb_l2_mem_width;
  localparam int XLEN = `RAPT_XLEN;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int IdW = 4;
  localparam int Beats = 512 / DataW;
  localparam logic [2:0] Size = 3'($clog2(DataW / 8));
  localparam logic [7:0] Len = 8'(Beats - 1);
  localparam logic [XLEN-1:0] Base = XLEN'('h80000100);
  localparam logic [XLEN-1:0] Stride = XLEN'(64) << `RAPT_L2_LEN;
  logic clock = 0, reset = 1;
  always #5 clock = !clock;
  axi4_if axi_s ();
  axi4_if axi_m ();
  rapt_l2 #(
      .Inclusive(0)
  ) dut (
      .clock,
      .reset,
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .axi_s,
      .axi_m,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_valid_o(),
      .probe_addr_o(),
      .probe_ready_i(1'b1),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .probe_release_ready_o(),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i('0),
      .release_last_i(1'b0),
      .release_ready_o(),
      .release_ack_o(),
      .l1d_writeback_pending_i(1'b0),
      .probe_window_o()
  );
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  function automatic logic [DataW-1:0] pattern(input logic [XLEN-1:0] line, input int beat);
    logic [DataW-1:0] value;
    for (int j = 0; j < DataW / 32; j++)
    value[j*32+:32] = 32'(line) + 32'(beat * (DataW / 8) + 4 * j);
    return value;
  endfunction

  task automatic read_line(input logic [XLEN-1:0] line, input bit hit);
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr;
    logic [7:0] len;
    axi_s.rready = 0;
    send_l2_ar_len(line, 4'h8, Len, 2'b01, 4'hf, Size);
    if (!hit) begin
      accept_l2_downstream_ar(id, addr, len);
      check(addr == line && len == Len && axi_m.arsize == Size && axi_m.arburst == 1,
            "wrong outer refill shape");
      for (int i = 0; i < Beats; i++) begin
        axi_m.rvalid = 1;
        axi_m.rid = id;
        axi_m.rdata = pattern(line, i);
        axi_m.rlast = i == Beats - 1;
        do @(posedge clock); while (!axi_m.rready);
        #1;
      end
      axi_m.rvalid = 0;
    end
    for (int i = 0; i < Beats; i++) begin
      if (!hit || i == 0) while (!axi_s.rvalid) tick(1);
      check(axi_s.rvalid && !axi_m.arvalid, "resident read bubble or second refill");
      check(axi_s.rid == 8 && axi_s.rresp == 0 && axi_s.rlast == (i == Beats - 1), "read framing");
      check(axi_s.rdata == (hit ? ~pattern(line, i) : pattern(line, i)), "read data or lane");
      axi_s.rready = 1;
      tick(1);
    end
    tick(32);
  endtask

  task automatic dirty_line(input logic [XLEN-1:0] line);
    axi_s.bready = 0;
    axi_s.awvalid = 1;
    axi_s.awaddr = line;
    axi_s.awsize = Size;
    axi_s.awlen = Len;
    axi_s.awid = 5;
    do @(posedge clock); while (!axi_s.awready);
    #1;
    axi_s.awvalid = 0;
    for (int i = 0; i < Beats; i++) begin
      axi_s.wvalid = 1;
      axi_s.wdata = ~pattern(line, i);
      axi_s.wstrb = '1;
      axi_s.wlast = i == Beats-1;
      do @(posedge clock); while (!axi_s.wready);
      #1;
    end
    axi_s.wvalid = 0;
    while (!axi_s.bvalid) tick(1);
    check(axi_s.bid == 5 && axi_s.bresp == 0, "inner write response");
    axi_s.bready = 1;
    tick(24);
  endtask

  task automatic check_victim();
    logic [XLEN-1:0] line;
    logic [IdW-1:0] id;
    axi_m.awready = 1;
    do @(posedge clock); while (!axi_m.awvalid);
    line = axi_m.awaddr;
    id = axi_m.awid;
    check(line >= Base && line < Base + Stride * `RAPT_L2_N_WAYS && (line - Base) % Stride == 0,
          "victim address");
    check(axi_m.awlen == Len && axi_m.awsize == Size && axi_m.awburst == 1, "victim shape");
    #1;
    axi_m.awready = 0;
    while (!axi_m.wvalid) tick(1);
    // Hold the first beat, then consume the entire line at one beat per clock.
    tick(3);
    axi_m.wready = 1;
    for (int i = 0; i < Beats; i++) begin
      check(axi_m.wvalid && axi_m.wstrb == '1 && axi_m.wlast == (i == Beats - 1), "victim framing");
      check(axi_m.wdata == ~pattern(line, i), "victim data");
      tick(1);
    end
    axi_m.wready = 0;
    return_l2_downstream_b(id, 0);
  endtask

  initial begin
    tick(10000);
    $fatal(1, "L2 width test timed out");
  end
  initial begin
    init_l2_axi(1);
    tick(4);
    reset = 0;
    while (!axi_s.awready) tick(1);
    for (int way = 0; way < `RAPT_L2_N_WAYS; way++) begin
      read_line(Base + Stride * XLEN'(way), 0);
      dirty_line(Base + Stride * XLEN'(way));
      read_line(Base + Stride * XLEN'(way), 1);
    end
    send_l2_ar_len(Base + Stride * `RAPT_L2_N_WAYS, 8, Len, 1, 4'hf, Size);
    check_victim();
    $display("PASS: RV%0d L2 refill, resident stream, dirty eviction, %0d x %0d", XLEN, Beats,
             DataW);
    $finish;
  end
endmodule
