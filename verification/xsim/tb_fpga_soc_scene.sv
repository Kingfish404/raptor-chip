`timescale 1ns / 1ps
`include "rapt.svh"
`include "rapt_soc.svh"
`include "rapt_soc_if.svh"

// Whole-SoC FPGA-realistic directed check (`SYNTHESIS`, LUTRAM, 34-bit PA):
//   - `rapt_native_soc` + `rapt_cu08_eth_dma` (`rapt_axi4_dma_arb` + `rapt_eth_axi_dma`)
//     streaming live CM005 Ethernet RX packets into High-PA (`0x1_0040_0000`) while
//     pulsing `ext_wr_valid_i` cache-invalidation handshakes into the cluster.
//   - Multi-ID out-of-order AXI4 DDR4 model with randomized per-request read latency,
//     mid-burst R bubbles, delayed B responses, and 34-bit High-PA (`>= 0x1_0000_0000`).
//   - Sv39 User/Kernel separation (`pc[39]==0` U-mode mapped to High-PA `0x1_0100_2000`,
//     `pc[39]==1` S-mode trap vector at `0xffffffff_8000_1000`, per-CPU `sscratch` at
//     `0xffffffd6_8020_0780` -> High-PA `0x1_0020_0780`) with Sstc timer preemption
//     across RVV `vle8ff.v`/`csrr vl`/`vfirst.m`, Zkn scalar crypto, variadic stack
//     frame store/reload, and kernel `irqentry_exit` RVV save/restore + `sret`.
module tb_fpga_soc_scene;
  logic clk = 1'b0;
  logic reset = 1'b1;
  always #10 clk = ~clk;

  wire uart_tx, writeback_error;
  logic peripheral_rd, peripheral_wr, dma_irq, eth_ext_wr_valid;
  logic [15:0] peripheral_raddr, peripheral_waddr;
  logic [31:0] peripheral_wdata, dma_rdata;
  logic [3:0] peripheral_wstrb;
  logic [63:0] eth_ext_wr_first, eth_ext_wr_last;

  logic [31:0] cm_cpu_rx_data = 32'd0;
  logic [3:0] cm_cpu_rx_last_be = 4'hf;
  logic cm_cpu_rx_valid = 1'b0;
  logic cm_cpu_rx_last = 1'b0;
  wire cm_cpu_rx_ready;
  wire [31:0] cm_cpu_tx_data;
  wire [3:0] cm_cpu_tx_last_be;
  wire cm_cpu_tx_valid, cm_cpu_tx_last;

  axi4_if #(.XLEN(64)) soc_ddr ();
  axi4_if #(.XLEN(64)) ddr ();

  rapt_native_soc #(
      .XLEN(64),
      .WithDdr(1'b1),
      .WithPeripheral(1'b1),
      .ClockHz(50_000_000),
      .RomFile("")
  ) soc (
      .clk(clk),
      .reset(reset),
      .uart_rx(1'b1),
      .uart_tx(uart_tx),
      .writeback_error(writeback_error),
      .ext_wr_valid_i(eth_ext_wr_valid),
      .ext_wr_first_i(eth_ext_wr_first),
      .ext_wr_last_i(eth_ext_wr_last),
      .peripheral_rd(peripheral_rd),
      .peripheral_wr(peripheral_wr),
      .peripheral_raddr(peripheral_raddr),
      .peripheral_waddr(peripheral_waddr),
      .peripheral_wdata(peripheral_wdata),
      .peripheral_wstrb(peripheral_wstrb),
      .peripheral_rdata(dma_rdata),
      .peripheral_irq(dma_irq),
      .ddr(soc_ddr)
  );

  rapt_cu08_eth_dma dma (
      .clk(clk),
      .reset(reset),
      .peripheral_rd(peripheral_rd),
      .peripheral_wr(peripheral_wr),
      .peripheral_raddr(peripheral_raddr),
      .peripheral_waddr(peripheral_waddr),
      .peripheral_wdata(peripheral_wdata),
      .peripheral_wstrb(peripheral_wstrb),
      .rdata(dma_rdata),
      .irq(dma_irq),
      .eth_ext_wr_valid(eth_ext_wr_valid),
      .eth_ext_wr_first(eth_ext_wr_first),
      .eth_ext_wr_last(eth_ext_wr_last),
      .cm_cpu_rx_data(cm_cpu_rx_data),
      .cm_cpu_rx_last_be(cm_cpu_rx_last_be),
      .cm_cpu_rx_valid(cm_cpu_rx_valid),
      .cm_cpu_rx_last(cm_cpu_rx_last),
      .cm_cpu_rx_ready(cm_cpu_rx_ready),
      .cm_cpu_tx_data(cm_cpu_tx_data),
      .cm_cpu_tx_last_be(cm_cpu_tx_last_be),
      .cm_cpu_tx_valid(cm_cpu_tx_valid),
      .cm_cpu_tx_last(cm_cpu_tx_last),
      .cm_cpu_tx_ready(1'b1),
      .cpu_ddr(soc_ddr),
      .ddr(ddr)
  );

  // Sparse DDR4 backing windows:
  //   - Low PA  `0x0_8000_0000 + [0 .. 256 KiB)` (DDR offset `0x0000_0000`)
  //   - High PA `0x1_0020_0000 + [0 .. 128 KiB)` (DDR offset `0x8020_0000`, kbase)
  //   - High PA `0x1_0040_0000 + [0 .. 128 KiB)` (DDR offset `0x8040_0000`, eth RX DMA)
  //   - High PA `0x1_0100_0000 + [0 .. 128 KiB)` (DDR offset `0x8100_0000`, U-mode VMA A)
  //   - High PA `0x1_0120_0000 + [0 .. 128 KiB)` (DDR offset `0x8120_0000`, U-mode VMA B)
  logic [63:0] ddr_low[0:32767];
  logic [63:0] ddr_kbase[0:16383];
  logic [63:0] ddr_dma_rx[0:16383];
  logic [63:0] ddr_umode[0:32767];

  function automatic logic [63:0] ddr_read(input logic [31:0] off);
    if (off < 32'h0004_0000) return ddr_low[off[17:3]];
    if (off >= 32'h8020_0000 && off < 32'h8022_0000) return ddr_kbase[off[16:3]];
    if (off >= 32'h8040_0000 && off < 32'h8042_0000) return ddr_dma_rx[off[16:3]];
    if (off >= 32'h8100_0000 && off < 32'h8102_0000) return ddr_umode[{1'b0, off[16:3]}];
    if (off >= 32'h8120_0000 && off < 32'h8122_0000) return ddr_umode[{1'b1, off[16:3]}];
    return 64'd0;
  endfunction

  task automatic ddr_write(input logic [31:0] off, input logic [63:0] word, input logic [7:0] strb);
    for (int b = 0; b < 8; b++) begin
      if (strb[b]) begin
        if (off < 32'h0004_0000) ddr_low[off[17:3]][b*8+:8] = word[b*8+:8];
        else if (off >= 32'h8020_0000 && off < 32'h8022_0000)
          ddr_kbase[off[16:3]][b*8+:8] = word[b*8+:8];
        else if (off >= 32'h8040_0000 && off < 32'h8042_0000)
          ddr_dma_rx[off[16:3]][b*8+:8] = word[b*8+:8];
        else if (off >= 32'h8100_0000 && off < 32'h8102_0000)
          ddr_umode[{1'b0, off[16:3]}][b*8+:8] = word[b*8+:8];
        else if (off >= 32'h8120_0000 && off < 32'h8122_0000)
          ddr_umode[{1'b1, off[16:3]}][b*8+:8] = word[b*8+:8];
      end
    end
  endtask

  // Multi-ID OoO AXI4 DDR4 responder with randomized per-ID latency & mid-burst bubbles.
  localparam int RdSlots = 8;
  logic [RdSlots-1:0] rd_valid;
  logic [RdSlots-1:0] rd_older[RdSlots];
  logic [3:0] rd_id[RdSlots];
  logic [31:0] rd_addr[RdSlots];
  logic [7:0] rd_rem[RdSlots];
  logic [2:0] rd_size[RdSlots];
  int rd_wait[RdSlots];
  int rd_count, rd_rr, rd_active, rd_free, rd_pick;
  logic rd_pick_found;

  logic wr_active;
  logic [3:0] wr_id;
  logic [31:0] wr_addr;
  logic [7:0] wr_rem;
  logic [2:0] wr_size;
  int wr_b_wait;
  logic wr_b_pending;

  logic [31:0] lfsr = 32'h1357_9bdf;
  int dma_rx_beats = 0;
  int s_irq_entries = 0;

  wire ar_fire = ddr.arvalid && ddr.arready;
  wire r_fire = ddr.rvalid && ddr.rready;
  wire r_last_fire = r_fire && ddr.rlast;
  wire aw_fire = ddr.awvalid && ddr.awready;
  wire w_fire = ddr.wvalid && ddr.wready;
  wire b_fire = ddr.bvalid && ddr.bready;

  assign ddr.arready = !reset && rd_count < RdSlots && lfsr[0];
  assign ddr.awready = !reset && !wr_active && !wr_b_pending && !ddr.bvalid && lfsr[1];
  assign ddr.wready  = !reset && wr_active && lfsr[2];

  always_comb begin
    rd_free = 0;
    for (int i = RdSlots - 1; i >= 0; i--) begin
      if (!rd_valid[i]) rd_free = i;
    end
    rd_pick_found = 1'b0;
    rd_pick = 0;
    for (int off = 1; off <= RdSlots; off++) begin
      int idx;
      logic same_id_older;
      idx = (rd_rr + off) % RdSlots;
      same_id_older = 1'b0;
      for (int j = 0; j < RdSlots; j++) begin
        if (rd_older[idx][j] && rd_valid[j] && rd_id[j] == rd_id[idx]) same_id_older = 1'b1;
      end
      if (!rd_pick_found && rd_valid[idx] && rd_wait[idx] == 0 && !same_id_older) begin
        rd_pick_found = 1'b1;
        rd_pick = idx;
      end
    end
  end

  int rx_beat = 0;
  always_ff @(posedge clk) begin
    lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    if (reset) begin
      cm_cpu_rx_valid <= 1'b0;
      rx_beat <= 0;
      dma_rx_beats <= 0;
      rd_valid <= '0;
      rd_count <= 0;
      rd_rr <= 0;
      rd_active <= 0;
      for (int i = 0; i < RdSlots; i++) begin
        rd_older[i] <= '0;
        rd_wait[i] <= 0;
      end
      wr_active <= 1'b0;
      wr_b_pending <= 1'b0;
      wr_b_wait <= 0;
      ddr.rvalid <= 1'b0;
      ddr.rlast <= 1'b0;
      ddr.rid <= '0;
      ddr.rdata <= '0;
      ddr.rresp <= 2'b00;
      ddr.bvalid <= 1'b0;
      ddr.bid <= '0;
      ddr.bresp <= 2'b00;
    end else begin
      cm_cpu_rx_valid <= 1'b1;
      cm_cpu_rx_data <= 32'hdead_0000 + rx_beat;
      cm_cpu_rx_last <= (rx_beat == 31);
      if (cm_cpu_rx_valid && cm_cpu_rx_ready) begin
        rx_beat <= (rx_beat == 31) ? 0 : (rx_beat + 1);
        dma_rx_beats <= dma_rx_beats + 1;
      end

      case ({
        ar_fire, r_last_fire
      })
        2'b10: rd_count <= rd_count + 1;
        2'b01: rd_count <= rd_count - 1;
        default: ;
      endcase

      for (int i = 0; i < RdSlots; i++) begin
        if (rd_valid[i] && rd_wait[i] > 0) rd_wait[i] <= rd_wait[i] - 1;
      end

      if (ar_fire) begin
        rd_valid[rd_free] <= 1'b1;
        rd_id[rd_free] <= ddr.arid;
        rd_addr[rd_free] <= ddr.araddr[31:0];
        rd_rem[rd_free] <= ddr.arlen;
        rd_size[rd_free] <= ddr.arsize;
        rd_wait[rd_free] <= 4 + int'(lfsr[6:3]);
        for (int j = 0; j < RdSlots; j++) begin
          rd_older[rd_free][j] <= rd_valid[j] && !(r_last_fire && rd_active == j);
        end
      end

      if (!ddr.rvalid && rd_pick_found && lfsr[7]) begin
        rd_active <= rd_pick;
        rd_rr <= rd_pick;
        ddr.rid <= rd_id[rd_pick];
        ddr.rdata <= ddr_read(rd_addr[rd_pick]);
        ddr.rlast <= rd_rem[rd_pick] == 8'd0;
        ddr.rresp <= 2'b00;
        ddr.rvalid <= 1'b1;
      end

      if (r_fire) begin
        ddr.rvalid <= 1'b0;
        if (rd_rem[rd_active] == 8'd0) begin
          rd_valid[rd_active] <= 1'b0;
          for (int i = 0; i < RdSlots; i++) rd_older[i][rd_active] <= 1'b0;
        end else begin
          rd_rem[rd_active] <= rd_rem[rd_active] - 8'd1;
          rd_addr[rd_active] <= ((rd_addr[rd_active] >> rd_size[rd_active]) + 32'd1)
              << rd_size[rd_active];
        end
      end

      if (aw_fire) begin
        wr_active <= 1'b1;
        wr_id <= ddr.awid;
        wr_addr <= ddr.awaddr[31:0];
        wr_rem <= ddr.awlen;
        wr_size <= ddr.awsize;
      end
      if (w_fire) begin
        ddr_write(wr_addr, ddr.wdata, ddr.wstrb);
        if (ddr.wlast || wr_rem == 8'd0) begin
          wr_active <= 1'b0;
          wr_b_pending <= 1'b1;
          wr_b_wait <= 3 + int'(lfsr[10:8]);
        end else begin
          wr_rem <= wr_rem - 8'd1;
          wr_addr <= ((wr_addr >> wr_size) + 32'd1) << wr_size;
        end
      end
      if (wr_b_pending) begin
        if (wr_b_wait > 0) wr_b_wait <= wr_b_wait - 1;
        else if (!ddr.bvalid) begin
          wr_b_pending <= 1'b0;
          ddr.bid <= wr_id;
          ddr.bresp <= 2'b00;
          ddr.bvalid <= 1'b1;
        end
      end
      if (b_fire) ddr.bvalid <= 1'b0;
    end
  end

  // Watch finisher word at Scratch SRAM `0x0f00_1ff8` (`sram[1023]`) and trap diagnostics.
  always_ff @(posedge clk) begin
    if (!reset) begin
      if (writeback_error) $fatal(1, "FAIL: CPU writeback_error asserted");
      if (soc.bus.sram[1023] != 64'd0) begin
        if (soc.bus.sram[1023] == 64'h0000_0000_0000_55aa) begin
          if (dma_rx_beats < 16)
            $fatal(1, "FAIL: expected concurrent Ethernet DMA RX traffic (got %0d)", dma_rx_beats);
          $display("PASS: FPGA SoC Sv39+RVV+Zkn+DMA scene passed (dma_rx_beats=%0d)", dma_rx_beats);
          $finish;
        end else begin
          $fatal(1, "FAIL: unexpected trap/finisher code 0x%016x", soc.bus.sram[1023]);
        end
      end
    end
  end

  initial begin
    for (int i = 0; i < 32768; i++) begin
      ddr_low[i] = 64'd0;
      ddr_umode[i] = 64'd0;
    end
    for (int i = 0; i < 16384; i++) begin
      ddr_kbase[i] = 64'd0;
      ddr_dma_rx[i] = 64'd0;
    end

    // Boot ROM trampoline at 0x2000_0000 -> jump to 0x0000_0000_8000_0000:
    //   li t0, 1; slli t0, t0, 31; jr t0; nop
    #1;
    soc.bus.rom[0] = 64'h01f29293_00100293;
    soc.bus.rom[1] = 64'h00000013_00028067;
    soc.bus.sram[1023] = 64'd0;

    // Pre-assembled RV64GCV+Zba/Zbb/Zbs+Zkn Sv39 User/Kernel + Sstc + DMA scene:
    ddr_low[0] = 64'h4002829300000297;
    ddr_low[1] = 64'h829b629930529073;
    ddr_low[2] = 64'h52fd3002a0736002;
    ddr_low[3] = 64'h3b02907330c29073;
    ddr_low[4] = 64'h02933a02907342fd;
    ddr_low[5] = 64'h62ad303290732220;
    ddr_low[6] = 64'h302290731042829b;
    ddr_low[7] = 64'h90733062907352fd;
    ddr_low[8] = 64'he29312fe42851062;
    ddr_low[9] = 64'h811730a2a0730302;
    ddr_low[10] = 64'h00effb2101130000;
    ddr_low[11] = 64'h00000013a00141a0;
    ddr_low[12] = 64'h0000001300000013;
    ddr_low[13] = 64'h0000001300000013;
    ddr_low[14] = 64'h0000001300000013;
    ddr_low[15] = 64'h0000001300000013;
    ddr_low[16] = 64'h0000001300000013;
    ddr_low[17] = 64'h0000001300000013;
    ddr_low[18] = 64'h0000001300000013;
    ddr_low[19] = 64'h0000001300000013;
    ddr_low[20] = 64'h0000001300000013;
    ddr_low[21] = 64'h0000001300000013;
    ddr_low[22] = 64'h0000001300000013;
    ddr_low[23] = 64'h0000001300000013;
    ddr_low[24] = 64'h0000001300000013;
    ddr_low[25] = 64'h0000001300000013;
    ddr_low[26] = 64'h0000001300000013;
    ddr_low[27] = 64'h0000001300000013;
    ddr_low[28] = 64'h0000001300000013;
    ddr_low[29] = 64'h0000001300000013;
    ddr_low[30] = 64'h0000001300000013;
    ddr_low[31] = 64'h0000001300000013;
    ddr_low[32] = 64'h0022302314021273;
    ddr_low[33] = 64'h00a2382300123423;
    ddr_low[34] = 64'h02c2302300b23c23;
    ddr_low[35] = 64'h02e2382302d23423;
    ddr_low[36] = 64'h0502342302f23c23;
    ddr_low[37] = 64'h04523c2305123823;
    ddr_low[38] = 64'h0672342306623023;
    ddr_low[39] = 64'hc2102673008026f3;
    ddr_low[40] = 64'h04d23023c2002773;
    ddr_low[41] = 64'h04e23c2304c23823;
    ddr_low[42] = 64'h0c3076d710020713;
    ddr_low[43] = 64'h0807071302070027;
    ddr_low[44] = 64'h0807071302070427;
    ddr_low[45] = 64'h0807071302070827;
    ddr_low[46] = 64'h1420257302070c27;
    ddr_low[47] = 64'h0c6342a106054063;
    ddr_low[48] = 64'h0393100003370255;
    ddr_low[49] = 64'h0393007300230210;
    ddr_low[50] = 64'h2337007300230540;
    ddr_low[51] = 64'h020c939333610f00;
    ddr_low[52] = 64'hc522829b00bae2b7;
    ddr_low[53] = 64'h007330230053e3b3;
    ddr_low[54] = 64'h0337a0010000100f;
    ddr_low[55] = 64'h0023050003931000;
    ddr_low[56] = 64'h33610f0023370073;
    ddr_low[57] = 64'h30235aa3839b6395;
    ddr_low[58] = 64'ha0010000100f0073;
    ddr_low[59] = 64'h7d000393c01022f3;
    ddr_low[60] = 64'h879214d29073929e;
    ddr_low[61] = 64'h0c3076d710078713;
    ddr_low[62] = 64'h0807071302070007;
    ddr_low[63] = 64'h0807071302070407;
    ddr_low[64] = 64'h0807071302070807;
    ddr_low[65] = 64'h0400071302070c07;
    ddr_low[66] = 64'h6f186b106314973e;
    ddr_low[67] = 64'h0086907380c77057;
    ddr_low[68] = 64'hb50397ba67050001;
    ddr_low[69] = 64'h308300023103c207;
    ddr_low[70] = 64'h3583010235030082;
    ddr_low[71] = 64'h3683020236030182;
    ddr_low[72] = 64'h3783030237030282;
    ddr_low[73] = 64'h3883048238030382;
    ddr_low[74] = 64'h3303058232830502;
    ddr_low[75] = 64'h1273068233830602;
    ddr_low[76] = 64'h0013102000731402;
    ddr_low[77] = 64'h0013000000130000;
    ddr_low[78] = 64'h0013000000130000;
    ddr_low[79] = 64'h0001000000130000;
    ddr_low[80] = 64'h0fb78986892e84aa;
    ddr_low[81] = 64'h1fe10fb22f8d03f8;
    ddr_low[82] = 64'h000f80e70c007757;
    ddr_low[83] = 64'h000f80e70c007757;
    ddr_low[84] = 64'h051b01fc85374c81;
    ddr_low[85] = 64'h8005051305361015;
    ddr_low[86] = 64'h203f8f9b03f90fb7;
    ddr_low[87] = 64'h0c0077571fe10fb2;
    ddr_low[88] = 64'h85ca8526000f80e7;
    ddr_low[89] = 64'h105c9163428580ce;
    ddr_low[90] = 64'h8726892e84aa4421;
    ddr_low[91] = 64'h76d747818e4a864a;
    ddr_low[92] = 64'h03060087963e0c00;
    ddr_low[93] = 64'hc20027f362103057;
    ddr_low[94] = 64'h0107973e4208a857;
    ddr_low[95] = 64'h661101d79e3e020e;
    ddr_low[96] = 64'h4208a8d76a01a057;
    ddr_low[97] = 64'h87aa8526fc084be3;
    ddr_low[98] = 64'h030780870c007757;
    ddr_low[99] = 64'hc20026f362103057;
    ddr_low[100] = 64'h45e397b64208a757;
    ddr_low[101] = 64'h8f8997ba8f95fe07;
    ddr_low[102] = 64'h0c007757953e17ed;
    ddr_low[103] = 64'he42a713903050087;
    ddr_low[104] = 64'h829b000922b7e82e;
    ddr_low[105] = 64'h3c52829302b2a2b2;
    ddr_low[106] = 64'h02b2abd2829302b6;
    ddr_low[107] = 64'hfff6e337def28293;
    ddr_low[108] = 64'h031303325d53031b;
    ddr_low[109] = 64'h543303130336c3b3;
    ddr_low[110] = 64'h83b3210303130332;
    ddr_low[111] = 64'h9e933a638e333262;
    ddr_low[112] = 64'hc3b3687e5f131002;
    ddr_low[113] = 64'h806301e3c3b301d3;
    ddr_low[114] = 64'h775787ae65a20403;
    ddr_low[115] = 64'h3057030780870c00;
    ddr_low[116] = 64'ha757c20026f36210;
    ddr_low[117] = 64'hfe0745e397b64208;
    ddr_low[118] = 64'h42958f8d97ba8f95;
    ddr_low[119] = 64'h65c2652200579b63;
    ddr_low[120] = 64'h147d85ca85266121;
    ddr_low[121] = 64'h000000000073f409;
    ddr_low[122] = 64'h0000001300000013;
    ddr_low[123] = 64'h0000001300000013;
    ddr_low[124] = 64'h0000001300000013;
    ddr_low[125] = 64'h0000001300000013;
    ddr_low[126] = 64'h0000001300000013;
    ddr_low[127] = 64'h0000001300000013;
    ddr_low[128] = 64'h04d0039310000337;
    ddr_low[129] = 64'h34202e7300730023;
    ddr_low[130] = 64'h00730023030e0393;
    ddr_low[131] = 64'h23f333610f002337;
    ddr_low[132] = 64'h01c3e3b31e423410;
    ddr_low[133] = 64'h0000100f00733023;
    ddr_low[134] = 64'h000000000000a001;
    ddr_low[142] = 64'hb907071300002717;
    ddr_low[143] = 64'h100005b700c75793;
    ddr_low[144] = 64'h06b707aa05300513;
    ddr_low[145] = 64'h461700a580232000;
    ddr_low[146] = 64'h8693b72606130000;
    ddr_low[147] = 64'h0813000038170ef6;
    ddr_low[148] = 64'he7930e700593b668;
    ddr_low[149] = 64'h3823fed638230017;
    ddr_low[150] = 64'h302300d83823acf6;
    ddr_low[151] = 64'h05130000251700b8;
    ddr_low[152] = 64'h001005b74681bc65;
    ddr_low[153] = 64'h00c6d79300200637;
    ddr_low[154] = 64'h0c77e79307aa97ae;
    ddr_low[155] = 64'h17e396b20721e31c;
    ddr_low[156] = 64'h869300001697fea7;
    ddr_low[157] = 64'h07aa00c6d793b1e6;
    ddr_low[158] = 64'h00c857130017e793;
    ddr_low[159] = 64'h40480637404005b7;
    ddr_low[160] = 64'h0df606130df58593;
    ddr_low[161] = 64'h000767937ef83823;
    ddr_low[162] = 64'h979340c6b423e28c;
    ddr_low[163] = 64'h0073180790732bf7;
    ddr_low[164] = 64'he737300027f31200;
    ddr_low[165] = 64'h8ff97ff70713fffb;
    ddr_low[166] = 64'h2927979328b79793;
    ddr_low[167] = 64'h0000029730079073;
    ddr_low[168] = 64'hfff0031b01a28293;
    ddr_low[169] = 64'h90730062e2b31302;
    ddr_low[170] = 64'h577d302000733412;
    ddr_low[171] = 64'h0613100006b71702;
    ddr_low[172] = 64'h87930000079704b0;
    ddr_low[173] = 64'h00c680238fd9b9e7;
    ddr_low[174] = 64'heb4017b710579073;
    ddr_low[175] = 64'h077d07a6ad004737;
    ddr_low[176] = 64'h8023071e78078793;
    ddr_low[177] = 64'hfee79de307850007;
    ddr_low[178] = 64'h1f86b68300000697;
    ddr_low[179] = 64'h20178793fd6807b7;
    ddr_low[180] = 64'h072607b2eb401737;
    ddr_low[181] = 64'h780707933ad7b023;
    ddr_low[182] = 64'h0000059714079073;
    ddr_low[183] = 64'h00000797e1c58593;
    ddr_low[184] = 64'h02f58063cc478793;
    ddr_low[185] = 64'h0636060501fc0637;
    ddr_low[186] = 64'h07330007c6838e1d;
    ddr_low[187] = 64'h00d70023078500f6;
    ddr_low[188] = 64'h03f80637fef599e3;
    ddr_low[189] = 64'h3837030508b7060d;
    ddr_low[190] = 64'h0632040005376210;
    ddr_low[191] = 64'h0578081308788893;
    ddr_low[192] = 64'hff162c2306f50513;
    ddr_low[193] = 64'h0793c208ff062e23;
    ddr_low[194] = 64'h46cd040607130046;
    ddr_low[195] = 64'hfee79ee30791c394;
    ddr_low[196] = 64'h05136f2103f90537;
    ddr_low[197] = 64'h0eb7067f0f132035;
    ddr_low[198] = 64'h933762103e370305;
    ddr_low[199] = 64'h0532c20028b7001c;
    ddr_low[200] = 64'h087e8e9301e7a023;
    ddr_low[201] = 64'hc9330313057e0e13;
    ddr_low[202] = 64'hffd52c2377388893;
    ddr_low[203] = 64'h00652223ffc52e23;
    ddr_low[204] = 64'h0085079301152023;
    ddr_low[205] = 64'hc39446cd04050713;
    ddr_low[206] = 64'h6721fee79ee30791;
    ddr_low[207] = 64'h100fc39806770713;
    ddr_low[208] = 64'h060503f806370000;
    ddr_low[209] = 64'h069506320fe006b7;
    ddr_low[210] = 64'h4ec4f5b77ffff537;
    ddr_low[211] = 64'h051b06aa42a60613;
    ddr_low[212] = 64'h4869c4f58593c005;
    ddr_low[213] = 64'h0807873b00a687bb;
    ddr_low[214] = 64'h930d068502b70733;
    ddr_low[215] = 64'h879b9f9902e8073b;
    ddr_low[216] = 64'h8fa30ff7f7930417;
    ddr_low[217] = 64'h9de30ef683a3fef6;
    ddr_low[218] = 64'h073705a00593fcc6;
    ddr_low[219] = 64'h263700b6802303f8;
    ddr_low[220] = 64'h24230705480d1800;
    ddr_low[221] = 64'h05a3853207320106;
    ddr_low[222] = 64'h2823500709234207;
    ddr_low[223] = 64'h0693080605930106;
    ddr_low[224] = 64'h07b7084606130885;
    ddr_low[225] = 64'h28b0181347050040;
    ddr_low[226] = 64'hc218c19c00410537;
    ddr_low[227] = 64'h9be3010787bbc298;
    ddr_low[228] = 64'h8793c01027f3fea7;
    ddr_low[229] = 64'h079314d790737d07;
    ddr_low[230] = 64'h07b71047a0730200;
    ddr_low[231] = 64'h8023055007131000;
    ddr_low[232] = 64'h07b71000277300e7;
    ddr_low[233] = 64'h01fc06b7078503f8;
    ddr_low[234] = 64'hedf777130fe00637;
    ddr_low[235] = 64'h67130615068507b2;
    ddr_low[236] = 64'h06b64e8787930207;
    ddr_low[237] = 64'h907310071073062a;
    ddr_low[238] = 64'h013785be85321416;
    ddr_low[239] = 64'h00730132217d03f8;
    ddr_low[240] = 64'h00000000a0011020;
    ddr_low[241] = 64'h1122334455667788;
    repeat (20) @(posedge clk);
    reset <= 1'b0;

    repeat (400_000) @(posedge clk);
    $fatal(1, "FAIL: FPGA SoC scene watchdog timeout");
  end
endmodule
