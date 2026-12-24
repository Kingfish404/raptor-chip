`include "rapt.svh"
`include "rapt_soc_if.svh"
`include "rapt_soc.svh"

// ---- tb_rapt_smp_smoke ----
// Dual-hart cluster smoke test (`NHARTS = 2`).
// Boots both harts from 0x2000_0000, checks distinct `mhartid` (0 vs 1),
// verifies bidirectional CLINT MSIP IPI handshake and concurrent RAM stores
// through `rapt_l2_client_arbiter` and `rapt_router`.
module tb_rapt_smp_smoke;
  localparam int XLEN = `RAPT_XLEN;
  localparam int NHARTS = 2;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int WordBytes = DataW / 8;

  logic clock = 1'b0;
  logic reset = 1'b1;

  always #5 clock = ~clock;

  // AXI4 signals
  logic [       3:0] io_master_arcache;
  logic [       1:0] io_master_arburst;
  logic [       2:0] io_master_arsize;
  logic [       7:0] io_master_arlen;
  logic [       3:0] io_master_arid;
  logic [  XLEN-1:0] io_master_araddr;
  logic              io_master_arvalid;
  logic              io_master_arready;

  logic [       3:0] io_master_rid;
  logic              io_master_rlast;
  logic [DataW-1:0] io_master_rdata;
  logic [       1:0] io_master_rresp;
  logic              io_master_rvalid;
  logic              io_master_rready;

  logic [       3:0] io_master_awcache;
  logic [       1:0] io_master_awburst;
  logic [       2:0] io_master_awsize;
  logic [       7:0] io_master_awlen;
  logic [       3:0] io_master_awid;
  logic [  XLEN-1:0] io_master_awaddr;
  logic              io_master_awvalid;
  logic              io_master_awready;

  logic              io_master_wlast;
  logic [DataW-1:0] io_master_wdata;
  logic [WordBytes-1:0] io_master_wstrb;
  logic              io_master_wvalid;
  logic              io_master_wready;

  logic [       3:0] io_master_bid;
  logic [       1:0] io_master_bresp;
  logic              io_master_bvalid;
  logic              io_master_bready;

  logic              writeback_error_o;
  logic              core_reset_o;
  logic              jtag_tdo;

  rapt #(
      .XLEN        (XLEN),
      .NHARTS      (NHARTS),
      .L1dWriteBack(1'b0)
  ) dut (
      .io_dma_i('0),
      .io_dma_o(),
      .io_mmio_i('0),
      .io_mmio_o(),
      .sram_ctrl_i             (rapt_pkg::SramCtrlReset),
      .clock                   (clock),
      .writeback_error_o       (writeback_error_o),
      .cold_reset_i            (reset),
      .wdt_reset_req_o         (),
      .core_reset_o            (core_reset_o),
      .external_write_valid_i  (1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i  ('0),
      .external_write_last_i   ('0),
      .io_master_arcache       (io_master_arcache),
      .io_master_arburst       (io_master_arburst),
      .io_master_arsize        (io_master_arsize),
      .io_master_arlen         (io_master_arlen),
      .io_master_arid          (io_master_arid),
      .io_master_araddr        (io_master_araddr),
      .io_master_arvalid       (io_master_arvalid),
      .io_master_arready       (io_master_arready),
      .io_master_rid           (io_master_rid),
      .io_master_rlast         (io_master_rlast),
      .io_master_rdata         (io_master_rdata),
      .io_master_rresp         (io_master_rresp),
      .io_master_rvalid        (io_master_rvalid),
      .io_master_rready        (io_master_rready),
      .io_master_awcache       (io_master_awcache),
      .io_master_awburst       (io_master_awburst),
      .io_master_awsize        (io_master_awsize),
      .io_master_awlen         (io_master_awlen),
      .io_master_awid          (io_master_awid),
      .io_master_awaddr        (io_master_awaddr),
      .io_master_awvalid       (io_master_awvalid),
      .io_master_awready       (io_master_awready),
      .io_master_wlast         (io_master_wlast),
      .io_master_wdata         (io_master_wdata),
      .io_master_wstrb         (io_master_wstrb),
      .io_master_wvalid        (io_master_wvalid),
      .io_master_wready        (io_master_wready),
      .io_master_bid           (io_master_bid),
      .io_master_bresp         (io_master_bresp),
      .io_master_bvalid        (io_master_bvalid),
      .io_master_bready        (io_master_bready),
      .io_interrupt            (1'b0),
      .ext_irq_i               ('0),
      .jtag_trst_n             (1'b0),
      .jtag_tck_en             (1'b0),
      .jtag_tms                (1'b0),
      .jtag_tdi                (1'b0),
      .jtag_tdo                (jtag_tdo),
      .reset                   (reset)
  );

  // ------------------------------------------------------------------
  // Boot ROM (0x2000_0000) and RAM (0x8000_0000) + Finisher (0x0010_0000)
  // ------------------------------------------------------------------
  logic [31:0] rom[32];
  logic [ 7:0] ram[4096];
  logic        finisher_hit;
  logic [31:0] finisher_val;

  initial begin
    for (int i = 0; i < 32; i++) rom[i] = 32'h0000_0013;  // nop
    for (int i = 0; i < 4096; i++) ram[i] = 8'h00;

    rom[0]  = 32'hf1402573;  // csrr a0, mhartid
    rom[1]  = 32'h020002b7;  // lui  t0, 0x02000 (CLINT)
    rom[2]  = 32'h40000337;  // lui  t1, 0x40000
    rom[3]  = 32'h00630333;  // add  t1, t1, t1  (0x8000_0000 on RV32 & RV64)
    rom[4]  = 32'h02051263;  // bnez a0, hart1_entry (0x34)
    // Hart 0:
    rom[5]  = 32'h00100393;  // li   t2, 1
    rom[6]  = 32'h00732023;  // sw   t2, 0(t1)   (RAM[0] = 1)
    rom[7]  = 32'h0072a223;  // sw   t2, 4(t0)   (msip[1] = 1 -> IPI to hart 1)
    // hart0_wait (0x20):
    rom[8]  = 32'h34402e73;  // csrr t3, mip
    rom[9]  = 32'h008e7e13;  // andi t3, t3, 8
    rom[10] = 32'hfe0e0ce3;  // beqz t3, hart0_wait
    rom[11] = 32'h0002a023;  // sw   zero, 0(t0) (clear msip[0])
    rom[12] = 32'h0280006f;  // j    hart0_pass (0x58)
    // hart1_entry (0x34):
    rom[13] = 32'h34402e73;  // csrr t3, mip
    rom[14] = 32'h008e7e13;  // andi t3, t3, 8
    rom[15] = 32'hfe0e0ce3;  // beqz t3, hart1_entry
    rom[16] = 32'h0002a223;  // sw   zero, 4(t0) (clear msip[1])
    rom[17] = 32'h00200393;  // li   t2, 2
    rom[18] = 32'h00732423;  // sw   t2, 8(t1)   (RAM[8] = 2)
    rom[19] = 32'h00100393;  // li   t2, 1
    rom[20] = 32'h0072a023;  // sw   t2, 0(t0)   (msip[0] = 1 -> IPI to hart 0)
    // hart1_done (0x54):
    rom[21] = 32'h0000006f;  // j    hart1_done
    // hart0_pass (0x58):
    rom[22] = 32'h00100eb7;  // lui  t4, 0x00100 (Finisher)
    rom[23] = 32'h00005f37;  // lui  t5, 0x00005
    rom[24] = 32'h555f0f13;  // addi t5, t5, 0x555 (0x5555)
    rom[25] = 32'h01eea023;  // sw   t5, 0(t4)
    // hart0_done (0x68):
    rom[26] = 32'h0000006f;  // j    hart0_done
  end

  function automatic logic [DataW-1:0] read_mem_word(input logic [XLEN-1:0] addr);
    logic [XLEN-1:0] base;
    logic [DataW-1:0] val;
    base = addr & ~XLEN'(WordBytes - 1);
    val  = '0;
    if (base >= XLEN'(32'h2000_0000) && base < XLEN'(32'h2000_0080)) begin
      for (int w = 0; w < WordBytes / 4; w++) begin
        automatic int idx = int'((base - XLEN'(32'h2000_0000)) >> 2) + w;
        if (idx >= 0 && idx < 32) val[32*w+:32] = rom[idx];
      end
    end else if (base >= XLEN'(32'h8000_0000) && base < XLEN'(32'h8000_1000)) begin
      for (int b = 0; b < WordBytes; b++) begin
        automatic int off = int'(base - XLEN'(32'h8000_0000)) + b;
        if (off >= 0 && off < 4096) val[8*b+:8] = ram[off];
      end
    end
    return val;
  endfunction

  // Simple single-outstanding AXI4 read responder (supports bursts)
  logic            rd_active;
  logic [     3:0] rd_id_q;
  logic [XLEN-1:0] rd_addr_q;
  logic [     7:0] rd_rem_q;
  logic [     2:0] rd_size_q;

  assign io_master_arready = !rd_active;
  assign io_master_rvalid  = rd_active;
  assign io_master_rid     = rd_id_q;
  assign io_master_rdata   = read_mem_word(rd_addr_q);
  assign io_master_rlast   = (rd_rem_q == 8'd0);
  assign io_master_rresp   = 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      rd_active <= 1'b0;
      rd_id_q   <= '0;
      rd_addr_q <= '0;
      rd_rem_q  <= '0;
      rd_size_q <= '0;
    end else begin
      if (!rd_active && io_master_arvalid) begin
        rd_active <= 1'b1;
        rd_id_q   <= io_master_arid;
        rd_addr_q <= io_master_araddr;
        rd_rem_q  <= io_master_arlen;
        rd_size_q <= io_master_arsize;
      end else if (rd_active && io_master_rready) begin
        if (rd_rem_q == 8'd0) begin
          rd_active <= 1'b0;
        end else begin
          rd_rem_q  <= rd_rem_q - 8'd1;
          rd_addr_q <= rd_addr_q + (XLEN'(1) << rd_size_q);
        end
      end
    end
  end

  // Simple AXI4 write responder
  logic            wr_aw_seen;
  logic            wr_w_seen;
  logic [     3:0] wr_id_q;
  logic [XLEN-1:0] wr_addr_q;
  logic [DataW-1:0] wr_data_q;
  logic [WordBytes-1:0] wr_strb_q;
  logic            wr_b_valid;

  logic wr_last_q;
  logic [2:0] wr_size_q;
  assign io_master_awready = !wr_aw_seen && !wr_b_valid;
  assign io_master_wready  = !wr_w_seen && !wr_b_valid;
  assign io_master_bvalid  = wr_b_valid;
  assign io_master_bid     = wr_id_q;
  assign io_master_bresp   = 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      wr_aw_seen   <= 1'b0;
      wr_w_seen    <= 1'b0;
      wr_b_valid   <= 1'b0;
      wr_id_q      <= '0;
      wr_addr_q    <= '0;
      wr_data_q    <= '0;
      wr_strb_q    <= '0;
      finisher_hit <= 1'b0;
      finisher_val <= '0;
    end else begin
      automatic logic take_aw = io_master_awvalid && io_master_awready;
      automatic logic take_w  = io_master_wvalid && io_master_wready;
      automatic logic last = take_w ? io_master_wlast : wr_last_q;
      automatic logic [2:0] size = take_aw ? io_master_awsize : wr_size_q;
      automatic logic [XLEN-1:0] eff_addr = take_aw ? io_master_awaddr : wr_addr_q;
      automatic logic [DataW-1:0] eff_data = take_w ? io_master_wdata : wr_data_q;
      automatic logic [WordBytes-1:0] eff_strb = take_w ? io_master_wstrb : wr_strb_q;

      if (take_aw) begin
        wr_size_q <= io_master_awsize;
        wr_aw_seen <= 1'b1;
        wr_id_q    <= io_master_awid;
        wr_addr_q  <= io_master_awaddr;
      end
      if (take_w) begin
        wr_last_q <= io_master_wlast;
        wr_w_seen <= 1'b1;
        wr_data_q <= io_master_wdata;
        wr_strb_q <= io_master_wstrb;
      end
      if ((wr_aw_seen || take_aw) && (wr_w_seen || take_w) && !wr_b_valid) begin
        wr_aw_seen <= !last;
        wr_w_seen <= 1'b0;
        wr_b_valid <= last;
        if (!last) wr_addr_q <= eff_addr + (XLEN'(1) << size);
        if (eff_addr == XLEN'(32'h0010_0000)) begin
          finisher_hit <= 1'b1;
          finisher_val <= eff_data[31:0];
        end else if (eff_addr >= XLEN'(32'h8000_0000) && eff_addr < XLEN'(32'h8000_1000)) begin
          automatic logic [XLEN-1:0] base = eff_addr & ~XLEN'(WordBytes - 1);
          for (int b = 0; b < WordBytes; b++) begin
            if (eff_strb[b]) begin
              automatic int off = int'(base - XLEN'(32'h8000_0000)) + b;
              if (off >= 0 && off < 4096) ram[off] <= eff_data[8*b+:8];
            end
          end
        end
      end else if (wr_b_valid && io_master_bready) begin
        wr_b_valid <= 1'b0;
      end
    end
  end

  initial begin
    int cycles = 0;
    repeat (8) @(posedge clock);
    reset = 1'b0;

    while (!finisher_hit && cycles < 50000) begin
      @(posedge clock);
      cycles++;
    end

    if (!finisher_hit) begin
      $fatal(1, "TIMEOUT: dual-hart SMP smoke did not finish in %0d cycles", cycles);
    end
    if (finisher_val != 32'h0000_5555) begin
      $fatal(1, "FAIL: unexpected finisher value 0x%08x", finisher_val);
    end
    if ({ram[3], ram[2], ram[1], ram[0]} != 32'd1) begin
      $fatal(1, "FAIL: hart 0 RAM signature mismatch: 0x%08x", {ram[3], ram[2], ram[1], ram[0]});
    end
    if ({ram[11], ram[10], ram[9], ram[8]} != 32'd2) begin
      $fatal(1, "FAIL: hart 1 RAM signature mismatch: 0x%08x", {ram[11], ram[10], ram[9], ram[8]});
    end
    $display("PASS: dual-hart SMP smoke (NHARTS=%0d, XLEN=%0d, cycles=%0d)", NHARTS, XLEN, cycles);
    $finish;
  end
endmodule

// ---- tb_rapt_smp_coherence_atomics ----
// Dual-hart SMP coherence & atomics stress test (`NHARTS = 2`).
// Exercises three concurrent workloads on real `rapt` cores:
//   1. True-sharing Message-Passing (MP) cache-line ping-pong (32 rounds)
//      across two words in the same 64B cache line (verifies back-invalidation
//      probes deliver fresh data without stale L1D hits).
//   2. Concurrent `amoadd.w.aqrl` (+1) x 64 iterations per hart -> final == 128.
//   3. Concurrent `lr.w.aq` / `sc.w.rl` (+1) x 32 iterations per hart -> final == 64.
module tb_rapt_smp_coherence_atomics;
  localparam int XLEN = `RAPT_XLEN;
  localparam int NHARTS = 2;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int WordBytes = DataW / 8;

  logic clock = 1'b0;
  logic reset = 1'b1;

  always #5 clock = ~clock;

  // AXI4 signals
  logic [       3:0] io_master_arcache;
  logic [       1:0] io_master_arburst;
  logic [       2:0] io_master_arsize;
  logic [       7:0] io_master_arlen;
  logic [       3:0] io_master_arid;
  logic [  XLEN-1:0] io_master_araddr;
  logic              io_master_arvalid;
  logic              io_master_arready;

  logic [       3:0] io_master_rid;
  logic              io_master_rlast;
  logic [DataW-1:0] io_master_rdata;
  logic [       1:0] io_master_rresp;
  logic              io_master_rvalid;
  logic              io_master_rready;

  logic [       3:0] io_master_awcache;
  logic [       1:0] io_master_awburst;
  logic [       2:0] io_master_awsize;
  logic [       7:0] io_master_awlen;
  logic [       3:0] io_master_awid;
  logic [  XLEN-1:0] io_master_awaddr;
  logic              io_master_awvalid;
  logic              io_master_awready;

  logic              io_master_wlast;
  logic [DataW-1:0] io_master_wdata;
  logic [WordBytes-1:0] io_master_wstrb;
  logic              io_master_wvalid;
  logic              io_master_wready;

  logic [       3:0] io_master_bid;
  logic [       1:0] io_master_bresp;
  logic              io_master_bvalid;
  logic              io_master_bready;

  logic              writeback_error_o;
  logic              core_reset_o;
  logic              jtag_tdo;

  rapt #(
      .XLEN  (XLEN),
      .NHARTS(NHARTS)
  ) dut (
      .io_dma_i('0),
      .io_dma_o(),
      .io_mmio_i('0),
      .io_mmio_o(),
      .sram_ctrl_i             (rapt_pkg::SramCtrlReset),
      .clock                   (clock),
      .writeback_error_o       (writeback_error_o),
      .cold_reset_i            (reset),
      .wdt_reset_req_o         (),
      .core_reset_o            (core_reset_o),
      .external_write_valid_i  (1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i  ('0),
      .external_write_last_i   ('0),
      .io_master_arcache       (io_master_arcache),
      .io_master_arburst       (io_master_arburst),
      .io_master_arsize        (io_master_arsize),
      .io_master_arlen         (io_master_arlen),
      .io_master_arid          (io_master_arid),
      .io_master_araddr        (io_master_araddr),
      .io_master_arvalid       (io_master_arvalid),
      .io_master_arready       (io_master_arready),
      .io_master_rid           (io_master_rid),
      .io_master_rlast         (io_master_rlast),
      .io_master_rdata         (io_master_rdata),
      .io_master_rresp         (io_master_rresp),
      .io_master_rvalid        (io_master_rvalid),
      .io_master_rready        (io_master_rready),
      .io_master_awcache       (io_master_awcache),
      .io_master_awburst       (io_master_awburst),
      .io_master_awsize        (io_master_awsize),
      .io_master_awlen         (io_master_awlen),
      .io_master_awid          (io_master_awid),
      .io_master_awaddr        (io_master_awaddr),
      .io_master_awvalid       (io_master_awvalid),
      .io_master_awready       (io_master_awready),
      .io_master_wlast         (io_master_wlast),
      .io_master_wdata         (io_master_wdata),
      .io_master_wstrb         (io_master_wstrb),
      .io_master_wvalid        (io_master_wvalid),
      .io_master_wready        (io_master_wready),
      .io_master_bid           (io_master_bid),
      .io_master_bresp         (io_master_bresp),
      .io_master_bvalid        (io_master_bvalid),
      .io_master_bready        (io_master_bready),
      .io_interrupt            (1'b0),
      .ext_irq_i               ('0),
      .jtag_trst_n             (1'b0),
      .jtag_tck_en             (1'b0),
      .jtag_tms                (1'b0),
      .jtag_tdi                (1'b0),
      .jtag_tdo                (jtag_tdo),
      .reset                   (reset)
  );

  // ------------------------------------------------------------------
  // Boot ROM (0x2000_0000), RAM (0x8000_0000), Finisher (0x0010_0000)
  // ------------------------------------------------------------------
  logic [31:0] rom[64];
  logic [ 7:0] ram[4096];
  logic        finisher_hit;
  logic [31:0] finisher_val;

  initial begin
    for (int i = 0; i < 64; i++) rom[i] = 32'h0000_0013;
    for (int i = 0; i < 4096; i++) ram[i] = 8'h00;

    // _start (0x00)
    rom[0]  = 32'hf1402573;  // csrr a0, mhartid
    rom[1]  = 32'h40000437;  // lui  s0, 0x40000
    rom[2]  = 32'h00840433;  // add  s0, s0, s0 (0x8000_0000)
    rom[3]  = 32'h02051663;  // bnez a0, hart1_start (0x38)
    // Hart 0: MP ping-pong (32 rounds)
    rom[4]  = 32'h00100293;  // li   t0, 1
    rom[5]  = 32'h02100313;  // li   t1, 33
    rom[6]  = 32'h00542023;  // sw   t0, 0(s0)
    rom[7]  = 32'h0330000f;  // fence rw, rw
    rom[8]  = 32'h00542223;  // sw   t0, 4(s0)
    rom[9]  = 32'h00442383;  // lw   t2, 4(s0)
    rom[10] = 32'hfe039ee3;  // bnez t2, 0x24
    rom[11] = 32'h00128293;  // addi t0, t0, 1
    rom[12] = 32'hfe6294e3;  // bne  t0, t1, 0x18
    rom[13] = 32'h02c0006f;  // j    common_atomics (0x60)
    // hart1_start (0x38)
    rom[14] = 32'h00100293;  // li   t0, 1
    rom[15] = 32'h02100313;  // li   t1, 33
    rom[16] = 32'h00442383;  // lw   t2, 4(s0)
    rom[17] = 32'hfe539ee3;  // bne  t2, t0, 0x40
    rom[18] = 32'h0330000f;  // fence rw, rw
    rom[19] = 32'h00042e03;  // lw   t3, 0(s0)
    rom[20] = 32'h085e1a63;  // bne  t3, t0, fail_trap (0xe4)
    rom[21] = 32'h00042223;  // sw   zero, 4(s0)
    rom[22] = 32'h00128293;  // addi t0, t0, 1
    rom[23] = 32'hfe6292e3;  // bne  t0, t1, 0x40
    // common_atomics (0x60): amoadd.w.aqrl x 64 each
    rom[24] = 32'h04000293;  // li   t0, 64
    rom[25] = 32'h00100313;  // li   t1, 1
    rom[26] = 32'h04040e93;  // addi t4, s0, 64
    rom[27] = 32'h066ea02f;  // amoadd.w.aqrl zero, t1, (t4)
    rom[28] = 32'hfff28293;  // addi t0, t0, -1
    rom[29] = 32'hfe029ce3;  // bnez t0, 0x6c
    // lr.w.aq / sc.w.rl x 32 each
    rom[30] = 32'h02000293;  // li   t0, 32
    rom[31] = 32'h04840e93;  // addi t4, s0, 72
    rom[32] = 32'h140ea3af;  // lr.w.aq t2, (t4)
    rom[33] = 32'h00138393;  // addi t2, t2, 1
    rom[34] = 32'h1a7eae2f;  // sc.w.rl t3, t2, (t4)
    rom[35] = 32'hfe0e1ae3;  // bnez t3, 0x80
    rom[36] = 32'hfff28293;  // addi t0, t0, -1
    rom[37] = 32'hfe0296e3;  // bnez t0, 0x80
    // Barrier
    rom[38] = 32'h00100313;  // li   t1, 1
    rom[39] = 32'h05040e93;  // addi t4, s0, 80
    rom[40] = 32'h066ea02f;  // amoadd.w.aqrl zero, t1, (t4)
    rom[41] = 32'h04051a63;  // bnez a0, hart1_park (0xf8)
    // Hart 0 verify
    rom[42] = 32'h00200313;  // li   t1, 2
    rom[43] = 32'h05042383;  // lw   t2, 80(s0)
    rom[44] = 32'hfe639ee3;  // bne  t2, t1, 0xac
    rom[45] = 32'h0330000f;  // fence rw, rw
    rom[46] = 32'h04042383;  // lw   t2, 64(s0)
    rom[47] = 32'h08000e13;  // li   t3, 128
    rom[48] = 32'h03c39263;  // bne  t2, t3, fail_trap (0xe4)
    rom[49] = 32'h04842383;  // lw   t2, 72(s0)
    rom[50] = 32'h04000e13;  // li   t3, 64
    rom[51] = 32'h01c39c63;  // bne  t2, t3, fail_trap (0xe4)
    rom[52] = 32'h00100eb7;  // lui  t4, 0x100
    rom[53] = 32'h00005f37;  // lui  t5, 0x5
    rom[54] = 32'h555f0f13;  // addi t5, t5, 0x555
    rom[55] = 32'h01eea023;  // sw   t5, 0(t4)
    rom[56] = 32'h0000006f;  // j    .
    // fail_trap (0xe4)
    rom[57] = 32'h00100eb7;  // lui  t4, 0x100
    rom[58] = 32'h00003f37;  // lui  t5, 0x3
    rom[59] = 32'h333f0f13;  // addi t5, t5, 0x333
    rom[60] = 32'h01eea023;  // sw   t5, 0(t4)
    rom[61] = 32'h0000006f;  // j    .
    // hart1_park (0xf8)
    rom[62] = 32'h0000006f;  // j    .
  end

  function automatic logic [DataW-1:0] read_mem_word(input logic [XLEN-1:0] addr);
    logic [XLEN-1:0] base;
    logic [DataW-1:0] val;
    base = addr & ~XLEN'(WordBytes - 1);
    val  = '0;
    if (base >= XLEN'(32'h2000_0000) && base < XLEN'(32'h2000_0100)) begin
      for (int w = 0; w < WordBytes / 4; w++) begin
        automatic int idx = int'((base - XLEN'(32'h2000_0000)) >> 2) + w;
        if (idx >= 0 && idx < 64) val[32*w+:32] = rom[idx];
      end
    end else if (base >= XLEN'(32'h8000_0000) && base < XLEN'(32'h8000_1000)) begin
      for (int b = 0; b < WordBytes; b++) begin
        automatic int off = int'(base - XLEN'(32'h8000_0000)) + b;
        if (off >= 0 && off < 4096) val[8*b+:8] = ram[off];
      end
    end
    return val;
  endfunction

  // Simple AXI4 read responder
  logic            rd_active;
  logic [     3:0] rd_id_q;
  logic [XLEN-1:0] rd_addr_q;
  logic [     7:0] rd_rem_q;
  logic [     2:0] rd_size_q;

  assign io_master_arready = !rd_active;
  assign io_master_rvalid  = rd_active;
  assign io_master_rid     = rd_id_q;
  assign io_master_rdata   = read_mem_word(rd_addr_q);
  assign io_master_rlast   = (rd_rem_q == 8'd0);
  assign io_master_rresp   = 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      rd_active <= 1'b0;
      rd_id_q   <= '0;
      rd_addr_q <= '0;
      rd_rem_q  <= '0;
      rd_size_q <= '0;
    end else begin
      if (!rd_active && io_master_arvalid) begin
        rd_active <= 1'b1;
        rd_id_q   <= io_master_arid;
        rd_addr_q <= io_master_araddr;
        rd_rem_q  <= io_master_arlen;
        rd_size_q <= io_master_arsize;
      end else if (rd_active && io_master_rready) begin
        if (rd_rem_q == 8'd0) begin
          rd_active <= 1'b0;
        end else begin
          rd_rem_q  <= rd_rem_q - 8'd1;
          rd_addr_q <= rd_addr_q + (XLEN'(1) << rd_size_q);
        end
      end
    end
  end

  // Simple AXI4 write responder
  logic                 wr_aw_seen;
  logic                 wr_w_seen;
  logic [          3:0] wr_id_q;
  logic [     XLEN-1:0] wr_addr_q;
  logic [DataW-1:0] wr_data_q;
  logic [WordBytes-1:0] wr_strb_q;
  logic                 wr_b_valid;

  logic wr_last_q;
  logic [2:0] wr_size_q;
  assign io_master_awready = !wr_aw_seen && !wr_b_valid;
  assign io_master_wready  = !wr_w_seen && !wr_b_valid;
  assign io_master_bvalid  = wr_b_valid;
  assign io_master_bid     = wr_id_q;
  assign io_master_bresp   = 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      wr_aw_seen   <= 1'b0;
      wr_w_seen    <= 1'b0;
      wr_b_valid   <= 1'b0;
      wr_id_q      <= '0;
      wr_addr_q    <= '0;
      wr_data_q    <= '0;
      wr_strb_q    <= '0;
      finisher_hit <= 1'b0;
      finisher_val <= '0;
    end else begin
      automatic logic take_aw = io_master_awvalid && io_master_awready;
      automatic logic take_w  = io_master_wvalid && io_master_wready;
      automatic logic last = take_w ? io_master_wlast : wr_last_q;
      automatic logic [2:0] size = take_aw ? io_master_awsize : wr_size_q;
      automatic logic [XLEN-1:0] eff_addr = take_aw ? io_master_awaddr : wr_addr_q;
      automatic logic [DataW-1:0] eff_data = take_w ? io_master_wdata : wr_data_q;
      automatic logic [WordBytes-1:0] eff_strb = take_w ? io_master_wstrb : wr_strb_q;

      if (take_aw) begin
        wr_size_q <= io_master_awsize;
        wr_aw_seen <= 1'b1;
        wr_id_q    <= io_master_awid;
        wr_addr_q  <= io_master_awaddr;
      end
      if (take_w) begin
        wr_last_q <= io_master_wlast;
        wr_w_seen <= 1'b1;
        wr_data_q <= io_master_wdata;
        wr_strb_q <= io_master_wstrb;
      end
      if ((wr_aw_seen || take_aw) && (wr_w_seen || take_w) && !wr_b_valid) begin
        wr_aw_seen <= !last;
        wr_w_seen <= 1'b0;
        wr_b_valid <= last;
        if (!last) wr_addr_q <= eff_addr + (XLEN'(1) << size);
        if (eff_addr == XLEN'(32'h0010_0000)) begin
          finisher_hit <= 1'b1;
          finisher_val <= eff_data[31:0];
        end else if (eff_addr >= XLEN'(32'h8000_0000) && eff_addr < XLEN'(32'h8000_1000)) begin
          automatic logic [XLEN-1:0] base = eff_addr & ~XLEN'(WordBytes - 1);
          for (int b = 0; b < WordBytes; b++) begin
            if (eff_strb[b]) begin
              automatic int off = int'(base - XLEN'(32'h8000_0000)) + b;
              if (off >= 0 && off < 4096) ram[off] <= eff_data[8*b+:8];
            end
          end
        end
      end else if (wr_b_valid && io_master_bready) begin
        wr_b_valid <= 1'b0;
      end
    end
  end

  initial begin
    int cycles = 0;
    logic [31:0] amo_cnt, lrsc_cnt, bar_cnt;
    repeat (8) @(posedge clock);
    reset = 1'b0;

    while (!finisher_hit && cycles < 200000) begin
      @(posedge clock);
      cycles++;
    end

    amo_cnt  = {ram[67], ram[66], ram[65], ram[64]};
    lrsc_cnt = {ram[75], ram[74], ram[73], ram[72]};
    bar_cnt  = {ram[83], ram[82], ram[81], ram[80]};

    if (!finisher_hit) begin
      $fatal(1, "TIMEOUT after %0d cycles (amo=%0d, lrsc=%0d, bar=%0d)", cycles, amo_cnt, lrsc_cnt,
             bar_cnt);
    end
    if (finisher_val != 32'h0000_5555) begin
      $fatal(1, "FAIL: finisher=0x%08x (amo=%0d, lrsc=%0d, bar=%0d)", finisher_val, amo_cnt,
             lrsc_cnt, bar_cnt);
    end
    $display("PASS: dual-hart SMP coherence+atomics (XLEN=%0d, cycles=%0d, amo=%0d, lrsc=%0d)",
             XLEN, cycles, amo_cnt, lrsc_cnt);
    $finish;
  end
endmodule

// ---- tb_rapt_smp4_stress ----
// Quad-hart (`NHARTS = 4`) SMP coherence & atomics stress test.
//   1. 4-core ring message passing (32 hops across harts 0->1->2->3->0)
//      on a shared 64B cache line.
//   2. 4-core concurrent `amoadd.w.aqrl` (+1) x 32 each -> final == 128.
//   3. 4-core concurrent `lr.w.aq` / `sc.w.rl` (+1) x 16 each -> final == 64.
//   4. 4-core atomic barrier + final check.
module tb_rapt_smp4_stress;
  localparam int XLEN = `RAPT_XLEN;
  localparam int NHARTS = 4;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int WordBytes = DataW / 8;

  logic clock = 1'b0;
  logic reset = 1'b1;
  always #5 clock = ~clock;

  logic [       3:0] io_master_arcache;
  logic [       1:0] io_master_arburst;
  logic [       2:0] io_master_arsize;
  logic [       7:0] io_master_arlen;
  logic [       3:0] io_master_arid;
  logic [  XLEN-1:0] io_master_araddr;
  logic              io_master_arvalid;
  logic              io_master_arready;

  logic [       3:0] io_master_rid;
  logic              io_master_rlast;
  logic [DataW-1:0] io_master_rdata;
  logic [       1:0] io_master_rresp;
  logic              io_master_rvalid;
  logic              io_master_rready;

  logic [       3:0] io_master_awcache;
  logic [       1:0] io_master_awburst;
  logic [       2:0] io_master_awsize;
  logic [       7:0] io_master_awlen;
  logic [       3:0] io_master_awid;
  logic [  XLEN-1:0] io_master_awaddr;
  logic              io_master_awvalid;
  logic              io_master_awready;

  logic              io_master_wlast;
  logic [DataW-1:0] io_master_wdata;
  logic [WordBytes-1:0] io_master_wstrb;
  logic              io_master_wvalid;
  logic              io_master_wready;

  logic [       3:0] io_master_bid;
  logic [       1:0] io_master_bresp;
  logic              io_master_bvalid;
  logic              io_master_bready;

  logic              writeback_error_o;
  logic              core_reset_o;
  logic              jtag_tdo;

  rapt #(
      .XLEN  (XLEN),
      .NHARTS(NHARTS)
  ) dut (
      .io_dma_i('0),
      .io_dma_o(),
      .io_mmio_i('0),
      .io_mmio_o(),
      .sram_ctrl_i             (rapt_pkg::SramCtrlReset),
      .clock                   (clock),
      .writeback_error_o       (writeback_error_o),
      .cold_reset_i            (reset),
      .wdt_reset_req_o         (),
      .core_reset_o            (core_reset_o),
      .external_write_valid_i  (1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i  ('0),
      .external_write_last_i   ('0),
      .io_master_arcache       (io_master_arcache),
      .io_master_arburst       (io_master_arburst),
      .io_master_arsize        (io_master_arsize),
      .io_master_arlen         (io_master_arlen),
      .io_master_arid          (io_master_arid),
      .io_master_araddr        (io_master_araddr),
      .io_master_arvalid       (io_master_arvalid),
      .io_master_arready       (io_master_arready),
      .io_master_rid           (io_master_rid),
      .io_master_rlast         (io_master_rlast),
      .io_master_rdata         (io_master_rdata),
      .io_master_rresp         (io_master_rresp),
      .io_master_rvalid        (io_master_rvalid),
      .io_master_rready        (io_master_rready),
      .io_master_awcache       (io_master_awcache),
      .io_master_awburst       (io_master_awburst),
      .io_master_awsize        (io_master_awsize),
      .io_master_awlen         (io_master_awlen),
      .io_master_awid          (io_master_awid),
      .io_master_awaddr        (io_master_awaddr),
      .io_master_awvalid       (io_master_awvalid),
      .io_master_awready       (io_master_awready),
      .io_master_wlast         (io_master_wlast),
      .io_master_wdata         (io_master_wdata),
      .io_master_wstrb         (io_master_wstrb),
      .io_master_wvalid        (io_master_wvalid),
      .io_master_wready        (io_master_wready),
      .io_master_bid           (io_master_bid),
      .io_master_bresp         (io_master_bresp),
      .io_master_bvalid        (io_master_bvalid),
      .io_master_bready        (io_master_bready),
      .io_interrupt            (1'b0),
      .ext_irq_i               ('0),
      .jtag_trst_n             (1'b0),
      .jtag_tck_en             (1'b0),
      .jtag_tms                (1'b0),
      .jtag_tdi                (1'b0),
      .jtag_tdo                (jtag_tdo),
      .reset                   (reset)
  );

  logic [31:0] rom[64];
  logic [ 7:0] ram[4096];
  logic        finisher_hit;
  logic [31:0] finisher_val;

  initial begin
    for (int i = 0; i < 64; i++) rom[i] = 32'h0000_0013;
    for (int i = 0; i < 4096; i++) ram[i] = 8'h00;

    rom[ 0] = 32'hf1402573;  // csrr a0, mhartid
    rom[ 1] = 32'h40000437;  // lui  s0, 0x40000
    rom[ 2] = 32'h00840433;  // add  s0, s0, s0
    rom[ 3] = 32'h00800293;  // li   t0, 8
    rom[ 4] = 32'h00400f13;  // li   t5, 4
    rom[ 5] = 32'h00442303;  // lw   t1, 4(s0)
    rom[ 6] = 32'h00337393;  // andi t2, t1, 3
    rom[ 7] = 32'hfea39ce3;  // bne  t2, a0, ring_wait
    rom[ 8] = 32'h0330000f;  // fence rw, rw
    rom[ 9] = 32'h00042e03;  // lw   t3, 0(s0)
    rom[10] = 32'h0a6e1663;  // bne  t3, t1, fail_trap
    rom[11] = 32'h00130313;  // addi t1, t1, 1
    rom[12] = 32'h00642023;  // sw   t1, 0(s0)
    rom[13] = 32'h0330000f;  // fence rw, rw
    rom[14] = 32'h00642223;  // sw   t1, 4(s0)
    rom[15] = 32'hfff28293;  // addi t0, t0, -1
    rom[16] = 32'hfc029ae3;  // bnez t0, ring_wait
    rom[17] = 32'h02000293;  // li   t0, 32
    rom[18] = 32'h00100313;  // li   t1, 1
    rom[19] = 32'h04040e93;  // addi t4, s0, 64
    rom[20] = 32'h066ea02f;  // amoadd.w.aqrl zero, t1, (t4)
    rom[21] = 32'hfff28293;  // addi t0, t0, -1
    rom[22] = 32'hfe029ce3;  // bnez t0, amo_loop
    rom[23] = 32'h01000293;  // li   t0, 16
    rom[24] = 32'h04840e93;  // addi t4, s0, 72
    rom[25] = 32'h140ea3af;  // lr.w.aq t2, (t4)
    rom[26] = 32'h00138393;  // addi t2, t2, 1
    rom[27] = 32'h1a7eae2f;  // sc.w.rl t3, t2, (t4)
    rom[28] = 32'hfe0e1ae3;  // bnez t3, lrsc_loop
    rom[29] = 32'hfff28293;  // addi t0, t0, -1
    rom[30] = 32'hfe0296e3;  // bnez t0, lrsc_loop
    rom[31] = 32'h00100313;  // li   t1, 1
    rom[32] = 32'h05040e93;  // addi t4, s0, 80
    rom[33] = 32'h066ea02f;  // amoadd.w.aqrl zero, t1, (t4)
    rom[34] = 32'h06051063;  // bnez a0, park_loop
    rom[35] = 32'h00400313;  // li   t1, 4
    rom[36] = 32'h05042383;  // lw   t2, 80(s0)
    rom[37] = 32'hfe639ee3;  // bne  t2, t1, bar_wait
    rom[38] = 32'h0330000f;  // fence rw, rw
    rom[39] = 32'h00042383;  // lw   t2, 0(s0)
    rom[40] = 32'h02000e13;  // li   t3, 32
    rom[41] = 32'h03c39863;  // bne  t2, t3, fail_trap
    rom[42] = 32'h04042383;  // lw   t2, 64(s0)
    rom[43] = 32'h08000e13;  // li   t3, 128
    rom[44] = 32'h03c39263;  // bne  t2, t3, fail_trap
    rom[45] = 32'h04842383;  // lw   t2, 72(s0)
    rom[46] = 32'h04000e13;  // li   t3, 64
    rom[47] = 32'h01c39c63;  // bne  t2, t3, fail_trap
    rom[48] = 32'h00100eb7;  // lui  t4, 0x100
    rom[49] = 32'h00005f37;  // lui  t5, 0x5
    rom[50] = 32'h555f0f13;  // addi t5, t5, 0x555
    rom[51] = 32'h01eea023;  // sw   t5, 0(t4)
    rom[52] = 32'h0000006f;  // j    .
    rom[53] = 32'h00100eb7;  // lui  t4, 0x100
    rom[54] = 32'h00003f37;  // lui  t5, 0x3
    rom[55] = 32'h333f0f13;  // addi t5, t5, 0x333
    rom[56] = 32'h01eea023;  // sw   t5, 0(t4)
    rom[57] = 32'h0000006f;  // j    .
    rom[58] = 32'h0000006f;  // j    .
  end

  function automatic logic [DataW-1:0] read_mem_word(input logic [XLEN-1:0] addr);
    logic [XLEN-1:0] base;
    logic [DataW-1:0] val;
    base = addr & ~XLEN'(WordBytes - 1);
    val  = '0;
    if (base >= XLEN'(32'h2000_0000) && base < XLEN'(32'h2000_0100)) begin
      for (int w = 0; w < WordBytes / 4; w++) begin
        automatic int idx = int'((base - XLEN'(32'h2000_0000)) >> 2) + w;
        if (idx >= 0 && idx < 64) val[32*w+:32] = rom[idx];
      end
    end else if (base >= XLEN'(32'h8000_0000) && base < XLEN'(32'h8000_1000)) begin
      for (int b = 0; b < WordBytes; b++) begin
        automatic int off = int'(base - XLEN'(32'h8000_0000)) + b;
        if (off >= 0 && off < 4096) val[8*b+:8] = ram[off];
      end
    end
    return val;
  endfunction

  logic            rd_active;
  logic [     3:0] rd_id_q;
  logic [XLEN-1:0] rd_addr_q;
  logic [     7:0] rd_rem_q;
  logic [     2:0] rd_size_q;

  assign io_master_arready = !rd_active;
  assign io_master_rvalid  = rd_active;
  assign io_master_rid     = rd_id_q;
  assign io_master_rdata   = read_mem_word(rd_addr_q);
  assign io_master_rlast   = (rd_rem_q == 8'd0);
  assign io_master_rresp   = 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      rd_active <= 1'b0;
      rd_id_q   <= '0;
      rd_addr_q <= '0;
      rd_rem_q  <= '0;
      rd_size_q <= '0;
    end else begin
      if (!rd_active && io_master_arvalid) begin
        rd_active <= 1'b1;
        rd_id_q   <= io_master_arid;
        rd_addr_q <= io_master_araddr;
        rd_rem_q  <= io_master_arlen;
        rd_size_q <= io_master_arsize;
      end else if (rd_active && io_master_rready) begin
        if (rd_rem_q == 8'd0) rd_active <= 1'b0;
        else begin
          rd_rem_q  <= rd_rem_q - 8'd1;
          rd_addr_q <= rd_addr_q + (XLEN'(1) << rd_size_q);
        end
      end
    end
  end

  logic                 wr_aw_seen;
  logic                 wr_w_seen;
  logic [          3:0] wr_id_q;
  logic [     XLEN-1:0] wr_addr_q;
  logic [DataW-1:0] wr_data_q;
  logic [WordBytes-1:0] wr_strb_q;
  logic                 wr_b_valid;

  logic wr_last_q;
  logic [2:0] wr_size_q;
  assign io_master_awready = !wr_aw_seen && !wr_b_valid;
  assign io_master_wready  = !wr_w_seen && !wr_b_valid;
  assign io_master_bvalid  = wr_b_valid;
  assign io_master_bid     = wr_id_q;
  assign io_master_bresp   = 2'b00;

  always_ff @(posedge clock) begin
    if (reset) begin
      wr_aw_seen   <= 1'b0;
      wr_w_seen    <= 1'b0;
      wr_b_valid   <= 1'b0;
      wr_id_q      <= '0;
      wr_addr_q    <= '0;
      wr_data_q    <= '0;
      wr_strb_q    <= '0;
      finisher_hit <= 1'b0;
      finisher_val <= '0;
    end else begin
      automatic logic take_aw = io_master_awvalid && io_master_awready;
      automatic logic take_w  = io_master_wvalid && io_master_wready;
      automatic logic last = take_w ? io_master_wlast : wr_last_q;
      automatic logic [2:0] size = take_aw ? io_master_awsize : wr_size_q;
      automatic logic [XLEN-1:0] eff_addr = take_aw ? io_master_awaddr : wr_addr_q;
      automatic logic [DataW-1:0] eff_data = take_w ? io_master_wdata : wr_data_q;
      automatic logic [WordBytes-1:0] eff_strb = take_w ? io_master_wstrb : wr_strb_q;

      if (take_aw) begin
        wr_size_q <= io_master_awsize;
        wr_aw_seen <= 1'b1;
        wr_id_q    <= io_master_awid;
        wr_addr_q  <= io_master_awaddr;
      end
      if (take_w) begin
        wr_last_q <= io_master_wlast;
        wr_w_seen <= 1'b1;
        wr_data_q <= io_master_wdata;
        wr_strb_q <= io_master_wstrb;
      end
      if ((wr_aw_seen || take_aw) && (wr_w_seen || take_w) && !wr_b_valid) begin
        wr_aw_seen <= !last;
        wr_w_seen <= 1'b0;
        wr_b_valid <= last;
        if (!last) wr_addr_q <= eff_addr + (XLEN'(1) << size);
        if (eff_addr == XLEN'(32'h0010_0000)) begin
          finisher_hit <= 1'b1;
          finisher_val <= eff_data[31:0];
        end else if (eff_addr >= XLEN'(32'h8000_0000) && eff_addr < XLEN'(32'h8000_1000)) begin
          automatic logic [XLEN-1:0] base = eff_addr & ~XLEN'(WordBytes - 1);
          for (int b = 0; b < WordBytes; b++) begin
            if (eff_strb[b]) begin
              automatic int off = int'(base - XLEN'(32'h8000_0000)) + b;
              if (off >= 0 && off < 4096) ram[off] <= eff_data[8*b+:8];
            end
          end
        end
      end else if (wr_b_valid && io_master_bready) begin
        wr_b_valid <= 1'b0;
      end
    end
  end

  initial begin
    int cycles = 0;
    logic [31:0] ring_cnt, amo_cnt, lrsc_cnt, bar_cnt;
    repeat (8) @(posedge clock);
    reset = 1'b0;

    while (!finisher_hit && cycles < 300000) begin
      @(posedge clock);
      cycles++;
    end

    ring_cnt = {ram[3], ram[2], ram[1], ram[0]};
    amo_cnt  = {ram[67], ram[66], ram[65], ram[64]};
    lrsc_cnt = {ram[75], ram[74], ram[73], ram[72]};
    bar_cnt  = {ram[83], ram[82], ram[81], ram[80]};

    if (!finisher_hit) begin
      $fatal(1, "TIMEOUT after %0d cycles (ring=%0d, amo=%0d, lrsc=%0d, bar=%0d)", cycles,
             ring_cnt, amo_cnt, lrsc_cnt, bar_cnt);
    end
    if (finisher_val != 32'h0000_5555) begin
      $fatal(1, "FAIL: finisher=0x%08x (ring=%0d, amo=%0d, lrsc=%0d, bar=%0d)", finisher_val,
             ring_cnt, amo_cnt, lrsc_cnt, bar_cnt);
    end
    $display("PASS: quad-hart SMP stress (XLEN=%0d, cycles=%0d, ring=%0d, amo=%0d, lrsc=%0d)",
             XLEN, cycles, ring_cnt, amo_cnt, lrsc_cnt);
    $finish;
  end
endmodule
