// Unified Raptor FPGA SoC interconnect.
//
// Features:
//   - Bounded multi-outstanding DDR reads (ReadOutstanding) and posted writes
//     (WriteOutstanding) with full address-overlap tracking.
//   - Synchronous BRAM boot ROM, scratch SRAM, and optional BRAM main RAM.
//   - Built-in NS16550 console UART (rapt_uart) and optional Goldfish RTC.
//   - Optional board peripheral aperture (0x1800_0000).
//   - Optional local virtio-mmio NIC, 2D blitter, VirtIO block and FPGA-to-QEMU RQIO
//     I/O + DMA bridge (0x1000_1000..0x1000_8fff, 0x4100_0000..0x5fff_ffff)
//     with coherent-DMA sideband MMIO parking (`io_mmio`) to prevent DMA-on-MMIO
//     deadlocks while preserving Debug Module SBA access.
//   - Optional non-coherent `dma` slave port (used only when CoherentDma == 0
//     in standalone device unit tests).
// Note: CLINT (0x0200_0000), PLIC (0x0c00_0000), and DesignWare APB Watchdog +
// Sticky Flight Recorder (0x1000_a000) live inside `rapt` behind `rapt_router`.
module rapt_soc_bus #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit WithDdr = 0,
    parameter int ReadOutstanding = 8,
    parameter int WriteOutstanding = 4,
    parameter bit WithPeripheral = 0,
    parameter bit WithRtc = 1,
    parameter bit WithLocalVirtioNet = 0,
    parameter bit WithQemuBridge = 0,
    parameter bit With2dBlitter = 0,
    parameter bit WithLocalVirtioBlk = 0,
    parameter logic [63:0] VblkBackingBase = 64'h9000_0000,
    parameter logic [63:0] VblkCapacitySectors = 64'd32768,
    parameter bit VblkReadOnly = 1'b0,
    localparam bit WithIo = WithLocalVirtioNet || WithQemuBridge || With2dBlitter
        || WithLocalVirtioBlk,
    parameter bit CoherentDma = WithIo,
    parameter logic [31:0] PeripheralBase = 32'h1800_0000,
    parameter int RamBytes = 131072,
    parameter int ClockHz = 50_000_000,
    parameter string RomFile = "boot.hex"
) (
    input logic clk,
    input logic reset,
    input logic cold_reset_i,
    input logic quiesce_req_i,
    input logic [31:0] reset_cause_i,
    input logic uart_rx,
    output logic uart_tx,
    output logic uart_irq,
    output logic rtc_irq,
    output logic sw_reset_req_o,
    output logic sw_poweroff_o,
    // Optional board peripheral window (0x1800_0000)
    output logic peripheral_rd,
    output logic peripheral_wr,
    output logic [15:0] peripheral_raddr,
    output logic [15:0] peripheral_waddr,
    output logic [31:0] peripheral_wdata,
    output logic [3:0] peripheral_wstrb,
    input logic [31:0] peripheral_rdata,
    // Integrated DMA devices share the local MMIO request sequencer with the NIC.
    output logic blitter_irq_o,
    output logic vblk_irq_o,
    axi4_if.master dma_blitter,
    axi4_if.master dma_vblk,
    // Local pure-RTL virtio-mmio NIC window (0x1000_2000..0x1000_2fff)
    output logic vnet_req_valid_o,
    output logic vnet_req_write_o,
    output logic [11:0] vnet_req_addr_o,
    output logic [1:0] vnet_req_size_o,
    output logic [63:0] vnet_req_wdata_o,
    output logic [7:0] vnet_req_wstrb_o,
    input logic vnet_resp_valid_i,
    input logic [63:0] vnet_resp_rdata_i,
    input logic vnet_resp_err_i,
    // Remote QEMU I/O bridge window (0x1000_1000..0x1000_8fff & 0x4100_0000..0x5fff_ffff)
    output logic bridge_req_valid_o,
    output logic bridge_req_write_o,
    output logic [31:0] bridge_req_addr_o,
    output logic [1:0] bridge_req_size_o,
    output logic [63:0] bridge_req_wdata_o,
    output logic [7:0] bridge_req_wstrb_o,
    input logic bridge_resp_valid_i,
    input logic [63:0] bridge_resp_rdata_i,
    input logic bridge_resp_err_i,
    // External write notification toward rapt core (active only when CoherentDma == 0)
    output logic external_write_valid_o,
    output logic external_write_pending_o,
    output logic [XLEN-1:0] external_write_first_o,
    output logic [XLEN-1:0] external_write_last_o,
    output logic idle_o,
    input rapt_pkg::io_mmio_req_t io_mmio_i,
    output rapt_pkg::io_mmio_rsp_t io_mmio_o,
    axi4_if.slave cpu,
    axi4_if.slave dma,
    axi4_if.master ddr
);
  import rapt_fpga_map_pkg::*;
  localparam int Bytes = XLEN / 8;
  localparam int ByteBits = $clog2(Bytes);
  localparam int RomWords = int'(RomBytes) / Bytes;
  localparam int SramWords = int'(SramBytes) / Bytes;
  localparam int RamWords = RamBytes / Bytes;
  localparam int ReadCountBits = $clog2(ReadOutstanding + 1);
  localparam int WriteIndexBits = WriteOutstanding > 1 ? $clog2(WriteOutstanding) : 1;
  localparam int WriteCountBits = $clog2(WriteOutstanding + 1);

  typedef enum logic [3:0] {
    Bad,
    Rom,
    Sram,
    Ram,
    Uart,
    Rtc,
    Finisher,
    Ddr,
    Peripheral,
    VirtioNet,
    IoBridge,
    VectorDevice,
    Blitter,
    VirtioBlk
  } target_t;

  typedef enum logic [2:0] {
    RIdle,
    RIssue,
    RIoWait,
    RReply,
    RDrainDdr
  } read_state_t;

  typedef enum logic [2:0] {
    WIdle,
    WAddr,
    WData,
    WIoIssue,
    WIoWait,
    WReply
  } write_state_t;

  typedef enum logic [2:0] {
    DmaRIdle,
    DmaRRam,
    DmaRRamReply,
    DmaRDdrAr,
    DmaRDdrR
  } dma_rstate_t;

  typedef enum logic [2:0] {
    DmaWIdle,
    DmaWRamW,
    DmaWRamB,
    DmaWDdrAw,
    DmaWDdrW,
    DmaWDdrB
  } dma_wstate_t;

  read_state_t rs_q;
  write_state_t ws_q;
  dma_rstate_t dma_rs_q;
  dma_wstate_t dma_ws_q;
  target_t rt_q, wt_q;
  logic [XLEN-1:0] ra_q, wa_q;
  logic [7:0] rleft_q, wleft_q, rlen_q, wlen_q;
  logic [2:0] rsize_q, wsize_q;
  logic [1:0] rburst_q, wburst_q;
  logic [3:0] rid_q, wid_q, rcache_q, wcache_q;
  logic [XLEN-1:0] wdata_hold_q;
  logic [Bytes-1:0] wstrb_hold_q;
  logic [XLEN-1:0] rdata_mux, rom_q, sram_q, ram_q, uart_q, rtc_q, io_rdata_q;
  logic [1:0] rresp_q, bresp_q;
  logic io_req_pulsed_q;
  logic [31:0] finisher_status_q, warm_reset_cnt_q;
  logic sw_reset_armed_q, sw_poweroff_q;

  (* ram_style = "block" *) logic [XLEN-1:0] rom [RomWords];
  (* ram_style = "block" *) logic [XLEN-1:0] sram [SramWords];

  // Multi-outstanding DDR read & write trackers.
  logic [ReadCountBits-1:0] ddr_rd_count;
  typedef struct packed {
    logic [3:0] id;
    logic [XLEN-1:0] first_addr, last_addr;
  } read_range_t;
  read_range_t read_ranges[ReadOutstanding];
  read_range_t issued_range;
  logic ddr_ar_fire, ddr_rlast_fire, ddr_retire_found;
  int ddr_retire_idx;

  logic [WriteIndexBits-1:0] write_head, write_tail, write_active;
  logic [WriteCountBits-1:0] write_count;
  logic [WriteOutstanding-1:0] write_valid, write_error;
  logic [3:0] write_id[WriteOutstanding];
  logic [XLEN-1:0] write_first[WriteOutstanding], write_last[WriteOutstanding];
  logic enqueue_write, retire_write, read_blocked, write_blocked;
  logic [XLEN-1:0] ar_first, ar_last, aw_first, aw_last;
  target_t ar_target, aw_target;

  // Non-coherent legacy DMA state (synthesized away when CoherentDma == 1).
  logic [XLEN-1:0] dma_ra_q, dma_wa_q, dma_ram_q;
  logic [3:0] dma_rid_q, dma_wid_q;
  logic [7:0] dma_rlen_q, dma_rleft_q, dma_wlen_q, dma_wleft_q;
  logic [2:0] dma_rsize_q, dma_wsize_q;
  logic [1:0] dma_rburst_q, dma_wburst_q;
  logic [3:0] dma_rcache_q, dma_wcache_q;
  logic [1:0] dma_rresp_q, dma_bresp_q;
  logic dma_r_valid_t_q, dma_w_valid_t_q;

`ifdef FPGA_VECTOR_DEVICE_TEST
  // Isolated MMIO fault-test peripheral: each completed data read/write has a
  // counted side effect; control registers arm one-shot AXI errors.
  logic [3:0] vector_index, vector_after;
  logic vector_read_enable, vector_write_enable, vector_read_failed, vector_write_failed;
  logic [3:0] vector_read_attempts[16], vector_read_effects[16];
  logic [3:0] vector_write_attempts[16], vector_write_effects[16];
  logic [31:0] vector_last_write, vector_read_word;
  logic [15:0] vector_read_mask, vector_write_mask;
  logic [7:0] vector_read_total, vector_write_total;
  logic [7:0] vector_read_attempt_total, vector_write_attempt_total;
  logic vector_read_fault, vector_write_fault;
  logic [31:0] vector_write_word;
  logic [XLEN-1:0] vector_q;
`endif

  assign idle_o = (rs_q == RIdle) && (ddr_rd_count == 0) && (ws_q == WIdle)
               && (write_count == 0) && (dma_rs_q == DmaRIdle) && (dma_ws_q == DmaWIdle);

  initial begin
    if (ReadOutstanding < 1) $fatal(1, "ReadOutstanding must be positive");
    if (WriteOutstanding < 1) $fatal(1, "WriteOutstanding must be positive");
    for (int i = 0; i < RomWords; i++) rom[i] = '0;
    if (RomFile != "") $readmemh(RomFile, rom);
  end

  function automatic logic [WriteIndexBits-1:0] next_write(input logic [WriteIndexBits-1:0] index);
    return int'(index) == WriteOutstanding - 1 ? '0 : index + 1'b1;
  endfunction

  function automatic logic [XLEN-1:0] last_byte(input logic [XLEN-1:0] addr, input logic [7:0] len,
                                                input logic [2:0] size, input logic [1:0] burst);
    return (addr & ~((XLEN'(1) << size) - 1'b1)) +
        ((burst == 2'd1 ? XLEN'(len) : '0) << size) + (XLEN'(1) << size) - 1'b1;
  endfunction

  function automatic logic overlaps(input logic [XLEN-1:0] first_a, last_a, first_b, last_b);
    return first_a <= last_b && first_b <= last_a;
  endfunction

  function automatic logic is_local(input target_t dest);
    return dest == VirtioNet || (With2dBlitter && dest == Blitter)
        || (WithLocalVirtioBlk && dest == VirtioBlk);
  endfunction

  function automatic target_t decode(input logic [XLEN-1:0] addr);
    logic [63:0] a;
    a = 64'(addr);
    if (a >= RomBase && a < RomBase + RomBytes) return Rom;
    if (a >= SramBase && a < SramBase + SramBytes) return Sram;
    if (a >= UartBase && a < UartBase + 64'd8) return Uart;
`ifdef FPGA_VECTOR_DEVICE_TEST
    if (a >= UartBase + 64'h40 && a < UartBase + 64'ha0) return VectorDevice;
`endif
    if (a >= 64'h0010_0000 && a < 64'h0010_1000) return Finisher;
    if (WithRtc && ((a >= 64'h0010_1000 && a < 64'h0010_2000)
                 || (a >= 64'h1000_9000 && a < 64'h1000_a000)))
      return Rtc;
    if (WithLocalVirtioNet && a >= 64'h1000_2000 && a < 64'h1000_3000) return VirtioNet;
    if (With2dBlitter && a >= BlitterBase && a < BlitterBase + BlitterBytes) return Blitter;
    if (WithLocalVirtioBlk && a >= VblkBase && a < VblkBase + VblkBytes) return VirtioBlk;
    if (WithQemuBridge && ((a >= 64'h1000_1000 && a < 64'h1000_9000)
                        || (a >= 64'h4100_0000 && a < 64'h6000_0000)))
      return IoBridge;
    if (WithPeripheral && a >= 64'(PeripheralBase) && a < 64'(PeripheralBase) + 64'h10000)
      return Peripheral;
    if (a >= RamBase && (a - RamBase) < (WithDdr ? DdrBytes : 64'(RamBytes)))
      return WithDdr ? Ddr : Ram;
    return Bad;
  endfunction

  function automatic target_t request_target(input logic [XLEN-1:0] addr, input logic [7:0] len,
                                             input logic [2:0] size, input logic [1:0] burst);
    logic [XLEN:0] aligned_addr, last_addr;
    target_t dest;
    dest = decode(addr);
    aligned_addr = {1'b0, addr} & ~(((XLEN + 1)'(1) << size) - 1'b1);
    last_addr = aligned_addr + ((burst == 2'd1 ? (XLEN + 1)'(len) : '0) << size)
                + ((XLEN + 1)'(1) << size) - 1'b1;
    if (int'(size) > ByteBits || burst > 2'd1 || last_addr[XLEN] || decode(
            last_addr[XLEN-1:0]
        ) != dest || last_addr[XLEN-1:12] != addr[XLEN-1:12])
      return Bad;
    if (dest == Uart && (len != 8'd0 || size != 3'd0)) return Bad;
    if (dest == Rtc && (len != 8'd0 || size != 3'd2 || addr[1:0] != 2'd0)) return Bad;
    if (dest == Finisher && (len != 8'd0 || size != 3'd2 || addr[1:0] != 2'd0)) return Bad;
    if (dest == Peripheral && (len != 8'd0 || size != 3'd2 || addr[1:0] != 2'd0)) return Bad;
`ifdef FPGA_VECTOR_DEVICE_TEST
    if (dest == VectorDevice && (len != 8'd0 || size != 3'd2 || addr[1:0] != 2'd0)) return Bad;
`endif
    if ((is_local(dest) || dest == IoBridge) && len != 8'd0) return Bad;
    if ((is_local(dest) || dest == IoBridge) && ((addr & ((XLEN'(1) << size) - 1'b1)) != '0))
      return Bad;
    return dest;
  endfunction

  function automatic logic dma_addr_ok(input logic [XLEN-1:0] addr, input logic [7:0] len,
                                       input logic [2:0] size, input logic [1:0] burst);
    logic [63:0] a, last_a;
    a = 64'(addr);
    last_a = (a & ~((64'd1 << size) - 64'd1))
           + ((burst == 2'd1 ? 64'(len) : 64'd0) << size) + (64'd1 << size) - 64'd1;
    if (int'(size) > ByteBits || burst > 2'd1) return 1'b0;
    return (a >= RamBase) && ((last_a - RamBase) < (WithDdr ? DdrBytes : 64'(RamBytes)));
  endfunction

  assign ar_target = request_target(cpu.araddr, cpu.arlen, cpu.arsize, cpu.arburst);
  assign aw_target = request_target(cpu.awaddr, cpu.awlen, cpu.awsize, cpu.awburst);
  assign ar_first  = cpu.araddr;
  assign ar_last   = last_byte(cpu.araddr, cpu.arlen, cpu.arsize, cpu.arburst);
  assign aw_first  = cpu.awaddr;
  assign aw_last   = last_byte(cpu.awaddr, cpu.awlen, cpu.awsize, cpu.awburst);

  wire dma_owns_ddr_ar = (dma_rs_q == DmaRDdrAr);
  wire dma_owns_ddr_r  = (dma_rs_q == DmaRDdrR);
  wire cpu_wants_ddr_ar = (rs_q == RIssue) && (rt_q == Ddr) && !dma_owns_ddr_ar && !dma_owns_ddr_r;
  wire cpu_ddr_r_active = (ddr_rd_count != 0) && !dma_owns_ddr_r;

  assign issued_range = {rid_q, ra_q, last_byte(ra_q, rlen_q, rsize_q, rburst_q)};
  assign ddr_ar_fire = cpu_wants_ddr_ar && ddr.arready;
  assign ddr_rlast_fire = cpu_ddr_r_active && ddr.rvalid && ddr.rready && ddr.rlast;

  wire reads_draining = ddr_rd_count != 0 && !(ddr_rd_count == 1 && ddr_rlast_fire);

  always_comb begin
    ddr_retire_found = 1'b0;
    ddr_retire_idx = 0;
    for (int i = 0; i < ReadOutstanding; i++) begin
      if (!ddr_retire_found && i < int'(ddr_rd_count) && read_ranges[i].id == ddr.rid) begin
        ddr_retire_found = 1'b1;
        ddr_retire_idx = i;
      end
    end

    read_blocked = (ws_q != WIdle && wt_q != Ddr)
        || (ar_target == Ddr && ddr_rd_count == ReadCountBits'(ReadOutstanding));
    for (int i = 0; i < WriteOutstanding; i++) begin
      read_blocked |= write_valid[i] &&
          (ar_target != Ddr || overlaps(ar_first, ar_last, write_first[i], write_last[i]));
    end
    // Give a simultaneously presented write priority over a conflicting read.
    read_blocked |= cpu.awvalid && (ar_target != Ddr || aw_target != Ddr || overlaps(
        ar_first, ar_last, aw_first, aw_last
    ));

    // Preserve older accepted reads when the master presents a later write.
    write_blocked = (dma_ws_q != DmaWIdle)
        || (rs_q != RIdle && (aw_target != Ddr || rt_q != Ddr || overlaps(
        aw_first, aw_last, ra_q, last_byte(ra_q, rlen_q, rsize_q, rburst_q))));
    for (int i = 0; i < ReadOutstanding; i++) begin
      write_blocked |= (i < int'(ddr_rd_count)) &&
          (aw_target != Ddr ||
           overlaps(aw_first, aw_last, read_ranges[i].first_addr, read_ranges[i].last_addr));
    end
  end

  wire bus_quiesce = sw_reset_armed_q || quiesce_req_i;

  assign cpu.arready = !reset && !bus_quiesce && (rs_q == RIdle) && !read_blocked;
  assign cpu.rid     = (rs_q == RReply) ? rid_q : ddr.rid;
  assign cpu.rdata   = (rs_q == RReply) ? rdata_mux : ddr.rdata;
  assign cpu.rresp   = (rs_q == RReply) ? rresp_q : ddr.rresp;
  assign cpu.rlast   = (rs_q == RReply) ? (rleft_q == 8'd0) : ddr.rlast;
  assign cpu.rvalid  = (rs_q == RReply) || (cpu_ddr_r_active && ddr.rvalid);

  assign cpu.awready = !reset && !bus_quiesce && (ws_q == WIdle) && !write_blocked &&
      (aw_target == Ddr ? write_count < WriteCountBits'(WriteOutstanding) : write_count == 0);
  assign enqueue_write = cpu.awvalid && cpu.awready && (aw_target == Ddr);
  wire dma_owns_ddr_b = (dma_ws_q == DmaWDdrB);
  assign retire_write = (write_count != 0) && !dma_owns_ddr_b && ddr.bvalid && cpu.bready;

  wire uart_rd = (rs_q == RIssue) && (rt_q == Uart);
  wire rtc_rd  = WithRtc && (rs_q == RIssue) && (rt_q == Rtc);
  wire ram_write_collision = (wt_q == Ram) && (dma_rs_q == DmaRRam || dma_ws_q == DmaWRamW);
  logic ext_wr_valid_q;
  logic [2:0] ext_wr_cooldown_q, cpu_b_cooldown_q;
  logic [XLEN-1:0] ext_wr_first_q, ext_wr_last_q;
  wire dma_commit_beat = ((dma_ws_q == DmaWRamW) && dma_w_valid_t_q && dma.wvalid && dma.wready)
                      || ((dma_ws_q == DmaWDdrW) && dma_w_valid_t_q && dma.wvalid && dma.wready);

  assign cpu.wready = (ws_q == WData)
      && ((wt_q == Ddr) ? (ddr.wready && dma_ws_q != DmaWDdrW)
                        : (!uart_rd && !rtc_rd && !ram_write_collision));
  assign cpu.bid    = (write_count != 0) ? write_id[write_head] : wid_q;
  assign cpu.bresp  = (write_count != 0)
      ? ((ddr.bresp == 2'b00 && write_error[write_head]) ? 2'b10 : ddr.bresp)
      : bresp_q;
  assign cpu.bvalid = (write_count != 0)
      ? (!dma_owns_ddr_b && ddr.bvalid)
      : ((ws_q == WReply) && (dma_ws_q == DmaWIdle)
         && !dma_commit_beat && (ext_wr_cooldown_q == 3'd0));

  // DDR4 port arbitration between CPU and optional non-coherent DMA.
  assign ddr.arvalid = dma_owns_ddr_ar || cpu_wants_ddr_ar;
  assign ddr.araddr  = (dma_owns_ddr_ar ? dma_ra_q : ra_q) - XLEN'(RamBase);
  assign ddr.arid    = dma_owns_ddr_ar ? dma_rid_q : rid_q;
  assign ddr.arlen   = dma_owns_ddr_ar ? dma_rlen_q : rlen_q;
  assign ddr.arsize  = dma_owns_ddr_ar ? dma_rsize_q : rsize_q;
  assign ddr.arburst = dma_owns_ddr_ar ? dma_rburst_q : rburst_q;
  assign ddr.arcache = dma_owns_ddr_ar ? dma_rcache_q : rcache_q;
  assign ddr.rready  = dma_owns_ddr_r ? dma.rready : (cpu_ddr_r_active && cpu.rready);

  wire dma_owns_ddr_aw = (dma_ws_q == DmaWDdrAw);
  wire dma_owns_ddr_w  = (dma_ws_q == DmaWDdrW);
  wire cpu_wants_ddr_aw = (ws_q == WAddr) && (wt_q == Ddr) && (dma_ws_q == DmaWIdle);

  assign ddr.awvalid = dma_owns_ddr_aw || cpu_wants_ddr_aw;
  assign ddr.awaddr  = (dma_owns_ddr_aw ? dma_wa_q : wa_q) - XLEN'(RamBase);
  assign ddr.awid    = dma_owns_ddr_aw ? dma_wid_q : 4'd0;
  assign ddr.awlen   = dma_owns_ddr_aw ? dma_wlen_q : wlen_q;
  assign ddr.awsize  = dma_owns_ddr_aw ? dma_wsize_q : wsize_q;
  assign ddr.awburst = dma_owns_ddr_aw ? dma_wburst_q : wburst_q;
  assign ddr.awcache = dma_owns_ddr_aw ? dma_wcache_q : wcache_q;

  assign ddr.wvalid  = dma_owns_ddr_w ? (dma.wvalid && dma_w_valid_t_q)
                                      : ((ws_q == WData) && (wt_q == Ddr) && cpu.wvalid);
  assign ddr.wdata   = dma_owns_ddr_w ? dma.wdata : cpu.wdata;
  assign ddr.wstrb   = dma_owns_ddr_w ? dma.wstrb : cpu.wstrb;
  assign ddr.wlast   = dma_owns_ddr_w ? (dma_wleft_q == 8'd0) : (wleft_q == 8'd0);
  assign ddr.bready  = (dma_owns_ddr_b && dma_w_valid_t_q)
      ? 1'b1
      : ((write_count != 0) && !dma_owns_ddr_b && cpu.bready);

  // Non-coherent DMA slave port (idle when CoherentDma == 1).
  assign dma.arready = !CoherentDma && !reset && !bus_quiesce && (dma_rs_q == DmaRIdle)
                    && (ddr_rd_count == 0)
                    && !((rs_q == RIssue) && (rt_q == Ddr))
                    && !(cpu.arvalid && cpu.arready && (ar_target == Ddr));
  assign dma.rid     = (WithDdr && dma_r_valid_t_q) ? ddr.rid : dma_rid_q;
  assign dma.rdata   = (WithDdr && dma_r_valid_t_q) ? ddr.rdata : dma_ram_q;
  assign dma.rresp   = (WithDdr && dma_r_valid_t_q) ? ddr.rresp : dma_rresp_q;
  assign dma.rlast   = (WithDdr && dma_r_valid_t_q) ? ddr.rlast : (dma_rleft_q == 8'd0);
  assign dma.rvalid  = (dma_rs_q == DmaRRamReply)
                    || (dma_rs_q == DmaRDdrR && (!dma_r_valid_t_q || ddr.rvalid));

  assign dma.awready = !CoherentDma && !reset && !bus_quiesce && (dma_ws_q == DmaWIdle)
                    && (write_count == 0) && !enqueue_write
                    && (ws_q != WReply) && (cpu_b_cooldown_q == 3'd0)
                    && !((ws_q == WAddr || ws_q == WData) && (wt_q == Ddr));
  assign dma.wready  = (dma_ws_q == DmaWRamW)
                    || (dma_ws_q == DmaWDdrW && (!dma_w_valid_t_q || ddr.wready));
  assign dma.bid     = dma_wid_q;
  assign dma.bresp   = dma_bresp_q;
  assign dma.bvalid  = (dma_ws_q == DmaWRamB) || (dma_ws_q == DmaWDdrB && !dma_w_valid_t_q);

  assign external_write_valid_o   = !CoherentDma && ext_wr_valid_q;
  assign external_write_pending_o = !CoherentDma && (dma_ws_q != DmaWIdle);
  assign external_write_first_o   = ext_wr_first_q;
  assign external_write_last_o    = ext_wr_last_q;

  always_ff @(posedge clk) begin
    if (reset || CoherentDma) begin
      ext_wr_valid_q    <= 1'b0;
      ext_wr_cooldown_q <= 3'd0;
      cpu_b_cooldown_q  <= 3'd0;
      ext_wr_first_q    <= '0;
      ext_wr_last_q     <= '0;
    end else begin
      ext_wr_valid_q <= dma_commit_beat && (dma.wstrb != '0);
      if (dma_commit_beat && (dma.wstrb != '0)) ext_wr_cooldown_q <= 3'd4;
      else if (ext_wr_cooldown_q != 3'd0) ext_wr_cooldown_q <= ext_wr_cooldown_q - 3'd1;
      if (cpu.bvalid && cpu.bready) cpu_b_cooldown_q <= 3'd4;
      else if (cpu_b_cooldown_q != 3'd0) cpu_b_cooldown_q <= cpu_b_cooldown_q - 3'd1;
      if (dma_commit_beat) begin
        automatic logic [XLEN-1:0] base_w = dma_wa_q & ~XLEN'(Bytes - 1);
        ext_wr_first_q <= base_w;
        ext_wr_last_q  <= base_w + XLEN'(Bytes - 1);
      end
    end
  end

  // Local UART & optional board peripheral signals.
  logic [2:0] uart_addr;
  logic [7:0] uart_wdata, uart_rdata;
  wire uart_wr = (ws_q == WData) && (wt_q == Uart) && cpu.wvalid && cpu.wready
               && cpu.wstrb[wa_q[ByteBits-1:0]];
  assign uart_addr  = uart_rd ? ra_q[2:0] : wa_q[2:0];
  assign uart_wdata = cpu.wdata[8*wa_q[ByteBits-1:0]+:8];

  assign peripheral_rd    = !reset && (rs_q == RIssue) && (rt_q == Peripheral);
  assign peripheral_wr    = !reset && (ws_q == WData) && (wt_q == Peripheral)
                          && cpu.wvalid && cpu.wready;
  assign peripheral_raddr = ra_q[15:0];
  assign peripheral_waddr = wa_q[15:0];
  assign peripheral_wdata = 32'(cpu.wdata >> (8 * wa_q[ByteBits-1:0]));
  assign peripheral_wstrb = 4'(cpu.wstrb >> wa_q[ByteBits-1:0]);

  rapt_uart #(
`ifdef RAPT_SAMPLING
      .QuietFifoIds(1'b1),
`endif
      .ClockHz(ClockHz)
  ) uart (
      .clk,
      .reset,
      .rx(uart_rx),
      .tx(uart_tx),
      .irq(uart_irq),
      .rd(uart_rd),
      .wr(uart_wr),
      .addr(uart_addr),
      .wdata(uart_wdata),
      .rdata(uart_rdata)
  );

  // Optional Goldfish RTC (0x0010_1000..0x0010_1fff / 0x1000_9000..0x1000_9fff).
  logic [31:0] rtc_rdata;
  if (WithRtc) begin : g_rtc
    logic [4:0] rtc_addr;
    logic [31:0] rtc_wdata;
    wire rtc_wr = (ws_q == WData) && (wt_q == Rtc) && cpu.wvalid && cpu.wready;
    assign rtc_addr  = rtc_rd ? ra_q[4:0] : wa_q[4:0];
    assign rtc_wdata = 32'(cpu.wdata >> (8 * wa_q[ByteBits-1:0]));

    rapt_goldfish_rtc #(
        .ClockHz(ClockHz)
    ) u_rtc (
        .clk(clk),
        .reset(reset),
        .rd_i(rtc_rd),
        .wr_i(rtc_wr),
        .addr_i(rtc_addr),
        .wdata_i(rtc_wdata),
        .rdata_o(rtc_rdata),
        .irq_o(rtc_irq)
    );
  end else begin : g_no_rtc
    assign rtc_rdata = 32'd0;
    assign rtc_irq   = 1'b0;
  end

  // Variable-latency local DMA devices and IoBridge share the same byte lane convention.
  wire [63:0] wdata64_aligned = (XLEN == 64)
      ? 64'(wdata_hold_q)
      : (wa_q[2] ? {32'(wdata_hold_q), 32'd0} : {32'd0, 32'(wdata_hold_q)});
  wire [7:0] wstrb8_aligned = (XLEN == 64)
      ? 8'(wstrb_hold_q)
      : (wa_q[2] ? {4'(wstrb_hold_q), 4'b0000} : {4'b0000, 4'(wstrb_hold_q)});

  wire rd_local_pulse = rs_q == RIssue && is_local(rt_q);
  wire wr_local_pulse = ws_q == WIoIssue && is_local(wt_q);
  wire bridge_rd_active = ((rs_q == RIssue) || (rs_q == RIoWait && !io_req_pulsed_q))
                       && (rt_q == IoBridge);
  wire bridge_wr_active = ((ws_q == WIoIssue) || (ws_q == WIoWait && !io_req_pulsed_q))
                       && (wt_q == IoBridge);

  // Local resets and queue stops may wait for DMA. Park CPU MMIO outside
  // the cache/memory path while allowing debug SBA access through AXI.
  wire target_t io_target = decode(io_mmio_i.addr);
  wire io_addr_is_bridge = WithQemuBridge && (io_target == IoBridge);
  wire bus_bridge_req = bridge_rd_active || bridge_wr_active;
  logic bridge_busy_q, bridge_parked_q;
  wire parked_bridge = CoherentDma && WithQemuBridge
      && (bridge_busy_q ? bridge_parked_q : (io_mmio_i.valid && io_addr_is_bridge));
  wire bus_bridge_done = bridge_resp_valid_i && !parked_bridge;

  // The local devices accept a single pulse and may delay their response.
  // Hold the owner until completion so an SBA access cannot consume a parked reply.
  wire bus_local_req = rd_local_pulse || wr_local_pulse;
  logic local_busy_q, local_parked_q;
  wire parked_local_start = CoherentDma && !local_busy_q && !bus_local_req
      && io_mmio_i.valid && is_local(io_target);
  wire parked_local_active = CoherentDma && local_busy_q && local_parked_q;
  wire local_valid = !reset && (parked_local_start || (!local_busy_q && bus_local_req));
  wire target_t local_target = parked_local_start ? io_target : wr_local_pulse ? wt_q : rt_q;
  wire local_write = parked_local_start ? io_mmio_i.write : wr_local_pulse;
  wire [11:0] local_addr = parked_local_start ? io_mmio_i.addr[11:0]
      : (wr_local_pulse ? wa_q[11:0] : ra_q[11:0]);
  wire [1:0] local_size = parked_local_start ? io_mmio_i.size[1:0]
      : (wr_local_pulse ? wsize_q[1:0] : rsize_q[1:0]);
  wire [63:0] local_wdata = parked_local_start
      ? (64'(io_mmio_i.data) << (8 * io_mmio_i.addr[2:0])) : wdata64_aligned;
  wire [7:0] local_wstrb = parked_local_start
      ? (8'(io_mmio_i.strb) << io_mmio_i.addr[2:0]) : wstrb8_aligned;

  assign vnet_req_valid_o = local_valid && local_target == VirtioNet;
  assign vnet_req_write_o = local_write;
  assign vnet_req_addr_o  = local_addr;
  assign vnet_req_size_o  = local_size;
  assign vnet_req_wdata_o = local_wdata;
  assign vnet_req_wstrb_o = local_wstrb;

  logic blitter_valid, blitter_err, vblk_valid, vblk_err;
  logic [63:0] blitter_rdata, vblk_rdata;
  if (With2dBlitter) begin : g_blitter
    rapt_2d_blitter #(
        .XLEN(XLEN)
    ) u_blitter (
        .clk,
        .reset,
        .req_valid_i(local_valid && local_target == Blitter),
        .req_write_i(local_write),
        .req_addr_i(local_addr),
        .req_size_i(local_size),
        .req_wdata_i(local_wdata),
        .req_wstrb_i(local_wstrb),
        .resp_valid_o(blitter_valid),
        .resp_rdata_o(blitter_rdata),
        .resp_err_o(blitter_err),
        .irq_o(blitter_irq_o),
        .dma(dma_blitter)
    );
  end else begin : g_no_blitter
    assign blitter_valid = 1'b0;
    assign blitter_rdata = '0;
    assign blitter_err = 1'b0;
    assign blitter_irq_o = 1'b0;
    rapt_axi4_dma_idle idle (.dma(dma_blitter));
  end

  if (WithLocalVirtioBlk) begin : g_vblk
    logic unused_cmd_valid, unused_wdata_valid, unused_rdata_ready;
    logic [1:0] unused_op;
    logic [63:0] unused_sector, unused_wdata;
    logic [15:0] unused_count;
    rapt_virtio_mmio_blk #(
        .XLEN(XLEN),
        .BackingAxiMode(1'b1),
        .BackingBase(VblkBackingBase),
        .CapacitySectors(VblkCapacitySectors),
        .ReadOnly(VblkReadOnly)
    ) u_vblk (
        .clk,
        .reset,
        .req_valid_i(local_valid && local_target == VirtioBlk),
        .req_write_i(local_write),
        .req_addr_i(local_addr),
        .req_size_i(local_size),
        .req_wdata_i(local_wdata),
        .req_wstrb_i(local_wstrb),
        .resp_valid_o(vblk_valid),
        .resp_rdata_o(vblk_rdata),
        .resp_err_o(vblk_err),
        .irq_o(vblk_irq_o),
        .dma(dma_vblk),
        .blk_cmd_valid_o(unused_cmd_valid),
        .blk_cmd_ready_i(1'b0),
        .blk_cmd_op_o(unused_op),
        .blk_cmd_sector_o(unused_sector),
        .blk_cmd_count_o(unused_count),
        .blk_wdata_valid_o(unused_wdata_valid),
        .blk_wdata_ready_i(1'b0),
        .blk_wdata_o(unused_wdata),
        .blk_rdata_valid_i(1'b0),
        .blk_rdata_ready_o(unused_rdata_ready),
        .blk_rdata_i('0),
        .blk_resp_valid_i(1'b0),
        .blk_resp_err_i(1'b0)
    );
  end else begin : g_no_vblk
    assign vblk_valid = 1'b0;
    assign vblk_rdata = '0;
    assign vblk_err = 1'b0;
    assign vblk_irq_o = 1'b0;
    rapt_axi4_dma_idle idle (.dma(dma_vblk));
  end

  wire local_done = (WithLocalVirtioNet && vnet_resp_valid_i) || blitter_valid || vblk_valid;
  wire bus_local_done = local_done && !parked_local_active;
  wire [63:0] local_rdata = blitter_valid ? blitter_rdata : vblk_valid ? vblk_rdata
      : vnet_resp_rdata_i;
  wire local_err = blitter_valid ? blitter_err : vblk_valid ? vblk_err : vnet_resp_err_i;
  wire [63:0] io_mmio_rdata64 = parked_local_active ? local_rdata : bridge_resp_rdata_i;
  wire target_t io_read = decode(io_mmio_i.read_addr);
  wire target_t io_write = decode(io_mmio_i.write_addr);
  assign io_mmio_o.select_read = CoherentDma && (io_read == IoBridge || is_local(io_read));
  assign io_mmio_o.select_write = CoherentDma && (io_write == IoBridge || is_local(io_write));
  assign io_mmio_o.done = (parked_bridge && bridge_resp_valid_i)
      || (parked_local_active && local_done);
  assign io_mmio_o.error = parked_local_active ? local_err : bridge_resp_err_i;
  assign io_mmio_o.data = (XLEN == 32 && io_mmio_i.addr[2])
      ? XLEN'(io_mmio_rdata64[63:32]) : XLEN'(io_mmio_rdata64);

  assign bridge_req_valid_o = !reset && (parked_bridge || bus_bridge_req);
  assign bridge_req_write_o = parked_bridge ? io_mmio_i.write : bridge_wr_active;
  assign bridge_req_addr_o  = parked_bridge ? io_mmio_i.addr[31:0]
      : (bridge_wr_active ? wa_q[31:0] : ra_q[31:0]);
  assign bridge_req_size_o  = parked_bridge ? io_mmio_i.size[1:0]
      : (bridge_wr_active ? wsize_q[1:0] : rsize_q[1:0]);
  assign bridge_req_wdata_o = parked_bridge ? (64'(io_mmio_i.data) << (8 * io_mmio_i.addr[2:0]))
      : wdata64_aligned;
  assign bridge_req_wstrb_o = parked_bridge ? (8'(io_mmio_i.strb) << io_mmio_i.addr[2:0])
      : wstrb8_aligned;

  always_ff @(posedge clk) begin
    if (reset || bridge_resp_valid_i) begin
      bridge_busy_q <= 1'b0;
      bridge_parked_q <= 1'b0;
    end else if (bridge_req_valid_o && !bridge_busy_q) begin
      bridge_busy_q <= 1'b1;
      bridge_parked_q <= parked_bridge;
    end
  end

  always_ff @(posedge clk) begin
    if (reset || local_done) begin
      local_busy_q <= 1'b0;
      local_parked_q <= 1'b0;
    end else if (local_valid) begin
      local_busy_q <= 1'b1;
      local_parked_q <= parked_local_start;
    end
  end

  wire finisher_wr = !reset && (ws_q == WData) && (wt_q == Finisher)
                   && cpu.wvalid && cpu.wready && (wa_q[11:2] == 10'd0);
  wire [31:0] finisher_wdata = 32'(cpu.wdata >> (8 * wa_q[ByteBits-1:0]));
  wire [31:0] finisher_rdata = (ra_q[11:2] == 10'd0) ? finisher_status_q
                             : (ra_q[11:2] == 10'd1) ? warm_reset_cnt_q
                             : (ra_q[11:2] == 10'd2) ? reset_cause_i : 32'd0;

  assign sw_reset_req_o = sw_reset_armed_q;
  assign sw_poweroff_o  = sw_poweroff_q;

  always_ff @(posedge clk) begin
    if (cold_reset_i) begin
      finisher_status_q <= 32'd0;
      warm_reset_cnt_q  <= 32'd0;
    end else if (finisher_wr) begin
      finisher_status_q <= finisher_wdata;
      if (finisher_wdata[15:0] == 16'h7777) warm_reset_cnt_q <= warm_reset_cnt_q + 32'd1;
    end
  end

  always_ff @(posedge clk) begin
    if (reset) begin
      sw_reset_armed_q <= 1'b0;
      sw_poweroff_q    <= 1'b0;
    end else if (finisher_wr) begin
      if (finisher_wdata[15:0] == 16'h7777) sw_reset_armed_q <= 1'b1;
      else if (finisher_wdata[15:0] == 16'h5555 || finisher_wdata[15:0] == 16'h3333)
        sw_poweroff_q <= 1'b1;
    end
  end

  always_comb begin
    case (rt_q)
      Rom:        rdata_mux = rom_q;
      Sram:       rdata_mux = sram_q;
      Ram:        rdata_mux = ram_q;
      Uart:       rdata_mux = uart_q;
      Rtc:        rdata_mux = rtc_q;
      Finisher:   rdata_mux = XLEN'(finisher_rdata) << (8 * ra_q[ByteBits-1:0]);
      Peripheral: rdata_mux = XLEN'(peripheral_rdata) << (8 * ra_q[ByteBits-1:0]);
      VirtioNet, Blitter, VirtioBlk,
      IoBridge:   rdata_mux = io_rdata_q;
`ifdef FPGA_VECTOR_DEVICE_TEST
      VectorDevice: rdata_mux = vector_q;
`endif
      default:    rdata_mux = '0;
    endcase
  end

`ifdef FPGA_VECTOR_DEVICE_TEST
  assign vector_read_fault = vector_read_enable && !vector_read_failed
      && ra_q[7:6] == 2'b01 && ra_q[5:2] == vector_index
      && vector_read_attempts[ra_q[5:2]] >= vector_after;
  assign vector_write_fault = vector_write_enable && !vector_write_failed
      && wa_q[7:6] == 2'b01 && wa_q[5:2] == vector_index
      && vector_write_attempts[wa_q[5:2]] >= vector_after;
  assign vector_write_word = 32'(cpu.wdata >> (8 * wa_q[ByteBits-1:0]));
  always_comb begin
    vector_read_mask = 0;
    vector_write_mask = 0;
    vector_read_total = 0;
    vector_write_total = 0;
    vector_read_attempt_total = 0;
    vector_write_attempt_total = 0;
    for (int i = 0; i < 16; i++) begin
      vector_read_mask[i] = vector_read_effects[i] != 0;
      vector_write_mask[i] = vector_write_effects[i] != 0;
      vector_read_total += 8'(vector_read_effects[i]);
      vector_write_total += 8'(vector_write_effects[i]);
      vector_read_attempt_total += 8'(vector_read_attempts[i]);
      vector_write_attempt_total += 8'(vector_write_attempts[i]);
    end
    vector_read_word = 0;
    if (ra_q[7:6] == 2'b01) begin
      vector_read_word = 32'h4141_0000 + 32'(ra_q[5:2]) + (32'(vector_read_effects[ra_q[5:2]]) << 8);
    end else begin
      case (ra_q[7:0])
        8'h84: vector_read_word = {vector_write_mask, vector_read_mask};
        8'h88: vector_read_word = {4'b0, vector_write_attempts[vector_index],
                                   4'b0, vector_write_effects[vector_index],
                                   4'b0, vector_read_attempts[vector_index],
                                   4'b0, vector_read_effects[vector_index]};
        8'h8c: vector_read_word = vector_last_write;
        8'h90: vector_read_word = {8'b0, vector_write_total, 8'b0, vector_read_total};
        8'h94: vector_read_word = {8'b0, vector_write_attempt_total,
                                   8'b0, vector_read_attempt_total};
        default: vector_read_word = 0;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    if (reset) begin
      vector_index <= 0;
      vector_after <= 0;
      vector_read_enable <= 0;
      vector_write_enable <= 0;
      vector_read_failed <= 0;
      vector_write_failed <= 0;
      vector_q <= 0;
      vector_last_write <= 0;
      for (int i = 0; i < 16; i++) begin
        vector_read_attempts[i] <= 0;
        vector_read_effects[i] <= 0;
        vector_write_attempts[i] <= 0;
        vector_write_effects[i] <= 0;
      end
    end else begin
      if (rs_q == RIssue && rt_q == VectorDevice) begin
        vector_q <= XLEN'(vector_read_word) << (8 * ra_q[ByteBits-1:0]);
        if (ra_q[7:6] == 2'b01) begin
          vector_read_attempts[ra_q[5:2]] <= vector_read_attempts[ra_q[5:2]] + 1'b1;
          if (vector_read_fault) vector_read_failed <= 1'b1;
          else vector_read_effects[ra_q[5:2]] <= vector_read_effects[ra_q[5:2]] + 1'b1;
        end
      end
      if (ws_q == WData && wt_q == VectorDevice && cpu.wvalid && cpu.wready) begin
        if (wa_q[7:6] == 2'b01) begin
          vector_write_attempts[wa_q[5:2]] <= vector_write_attempts[wa_q[5:2]] + 1'b1;
          if (vector_write_fault) vector_write_failed <= 1'b1;
          else begin
            vector_write_effects[wa_q[5:2]] <= vector_write_effects[wa_q[5:2]] + 1'b1;
            if (wa_q[5:2] == vector_index) vector_last_write <= vector_write_word;
          end
        end else if (wa_q[7:0] == 8'h80) begin
          vector_index <= vector_write_word[3:0];
          vector_after <= vector_write_word[7:4];
          vector_read_enable <= vector_write_word[8];
          vector_write_enable <= vector_write_word[9];
          vector_read_failed <= 0;
          vector_write_failed <= 0;
          vector_last_write <= 0;
          for (int i = 0; i < 16; i++) begin
            vector_read_attempts[i] <= 0;
            vector_read_effects[i] <= 0;
            vector_write_attempts[i] <= 0;
            vector_write_effects[i] <= 0;
          end
        end
      end
    end
  end
`endif

  // Keep synchronous BRAM data paths outside control reset so Vivado absorbs
  // output registers into block RAM primitives.
  always_ff @(posedge clk) begin
    if (rs_q == RIssue && rt_q == Rom) rom_q <= rom[ra_q[$clog2(RomBytes)-1:ByteBits]];
    if (rs_q == RIssue && rt_q == Uart) uart_q <= XLEN'(uart_rdata) << (8 * ra_q[ByteBits-1:0]);
    if (WithRtc && rs_q == RIssue && rt_q == Rtc)
      rtc_q <= XLEN'(rtc_rdata) << (8 * ra_q[ByteBits-1:0]);
  end

  always_ff @(posedge clk) begin
    if (rs_q == RIssue && rt_q == Sram) sram_q <= sram[ra_q[$clog2(SramBytes)-1:ByteBits]];
    if (!reset && ws_q == WData && wt_q == Sram && cpu.wvalid && cpu.wready) begin
      for (int b = 0; b < Bytes; b++) begin
        if (cpu.wstrb[b]) sram[wa_q[$clog2(SramBytes)-1:ByteBits]][b*8+:8] <= cpu.wdata[b*8+:8];
      end
    end
  end

  if (!WithDdr) begin : g_ram
    (* ram_style = "block" *) logic [XLEN-1:0] ram[RamWords];
    always_ff @(posedge clk) begin
      if (dma_rs_q == DmaRRam && dma_r_valid_t_q)
        dma_ram_q <= ram[dma_ra_q[$clog2(RamBytes)-1:ByteBits]];
      else if (rs_q == RIssue && rt_q == Ram) ram_q <= ram[ra_q[$clog2(RamBytes)-1:ByteBits]];

      if (!reset && dma_ws_q == DmaWRamW && dma_w_valid_t_q && dma.wvalid && dma.wready) begin
        for (int b = 0; b < Bytes; b++) begin
          if (dma.wstrb[b]) ram[dma_wa_q[$clog2(RamBytes)-1:ByteBits]][b*8+:8] <= dma.wdata[b*8+:8];
        end
      end else if (!reset && ws_q == WData && wt_q == Ram && cpu.wvalid && cpu.wready) begin
        for (int b = 0; b < Bytes; b++) begin
          if (cpu.wstrb[b]) ram[wa_q[$clog2(RamBytes)-1:ByteBits]][b*8+:8] <= cpu.wdata[b*8+:8];
        end
      end
    end
  end else begin : g_no_ram
    assign ram_q = '0;
    assign dma_ram_q = '0;
  end

  // Posted DDR write queue.
  always_ff @(posedge clk) begin
    if (reset) begin
      write_head <= '0;
      write_tail <= '0;
      write_active <= '0;
      write_count <= '0;
      write_valid <= '0;
      write_error <= '0;
    end else begin
      if (retire_write) begin
        write_valid[write_head] <= 1'b0;
        write_head <= next_write(write_head);
      end
      if (enqueue_write) begin
        write_valid[write_tail] <= 1'b1;
        write_error[write_tail] <= 1'b0;
        write_id[write_tail] <= cpu.awid;
        write_first[write_tail] <= aw_first;
        write_last[write_tail] <= aw_last;
        write_active <= write_tail;
        write_tail <= next_write(write_tail);
      end
      if (ws_q == WData && wt_q == Ddr && cpu.wvalid && cpu.wready
          && cpu.wlast != (wleft_q == 8'd0))
        write_error[write_active] <= 1'b1;
      case ({
        enqueue_write, retire_write
      })
        2'b10:   write_count <= write_count + 1'b1;
        2'b01:   write_count <= write_count - 1'b1;
        default: ;
      endcase
    end
  end

  // CPU Read/Write + optional non-coherent DMA state machines.
  always_ff @(posedge clk) begin
    if (reset) begin
      rs_q <= RIdle;
      ws_q <= WIdle;
      dma_rs_q <= DmaRIdle;
      dma_ws_q <= DmaWIdle;
      rt_q <= Bad;
      wt_q <= Bad;
      ra_q <= '0;
      wa_q <= '0;
      rid_q <= '0;
      wid_q <= '0;
      rlen_q <= '0;
      wlen_q <= '0;
      rleft_q <= '0;
      wleft_q <= '0;
      rsize_q <= '0;
      wsize_q <= '0;
      rburst_q <= '0;
      wburst_q <= '0;
      rcache_q <= '0;
      wcache_q <= '0;
      wdata_hold_q <= '0;
      wstrb_hold_q <= '0;
      io_rdata_q <= '0;
      rresp_q <= '0;
      bresp_q <= '0;
      io_req_pulsed_q <= 1'b0;
      ddr_rd_count <= '0;
      dma_ra_q <= '0;
      dma_wa_q <= '0;
      dma_rid_q <= '0;
      dma_wid_q <= '0;
      dma_rlen_q <= '0;
      dma_rleft_q <= '0;
      dma_wlen_q <= '0;
      dma_wleft_q <= '0;
      dma_rsize_q <= '0;
      dma_wsize_q <= '0;
      dma_rburst_q <= '0;
      dma_wburst_q <= '0;
      dma_rcache_q <= '0;
      dma_wcache_q <= '0;
      dma_rresp_q <= '0;
      dma_bresp_q <= '0;
      dma_r_valid_t_q <= 1'b0;
      dma_w_valid_t_q <= 1'b0;
    end else begin
      if (ddr_rlast_fire) begin
        for (int i = 0; i < ReadOutstanding - 1; i++) begin
          if (i >= ddr_retire_idx) read_ranges[i] <= read_ranges[i+1];
        end
      end
      if (ddr_ar_fire) begin
        read_ranges[int'(ddr_rd_count)-int'(ddr_rlast_fire)] <= issued_range;
      end
      if (ddr_ar_fire && !ddr_rlast_fire) ddr_rd_count <= ddr_rd_count + 1'b1;
      if (!ddr_ar_fire && ddr_rlast_fire) ddr_rd_count <= ddr_rd_count - 1'b1;

      // CPU Read FSM.
      case (rs_q)
        RIdle: begin
          if (cpu.arvalid && cpu.arready) begin
            ra_q <= cpu.araddr;
            rid_q <= cpu.arid;
            rlen_q <= cpu.arlen;
            rleft_q <= cpu.arlen;
            rsize_q <= cpu.arsize;
            rburst_q <= cpu.arburst;
            rcache_q <= cpu.arcache;
            rt_q <= ar_target;
            io_req_pulsed_q <= 1'b0;
            rs_q <= ((ar_target != Ddr) && reads_draining) ? RDrainDdr : RIssue;
          end
        end
        RIssue: begin
          if (rt_q == Ddr) begin
            if (ddr_ar_fire) rs_q <= RIdle;
          end else if (rt_q == Ram && (dma_rs_q == DmaRRam || dma_ws_q == DmaWRamW)) begin
            rs_q <= RIssue;
          end else if (is_local(rt_q) && local_busy_q) begin
            rs_q <= RIssue;
          end else if (is_local(rt_q) || rt_q == IoBridge) begin
            io_req_pulsed_q <= 1'b0;
            rs_q <= RIoWait;
          end else begin
            rresp_q <= (rt_q == Bad) ? 2'b11 : 2'b00;
`ifdef FPGA_VECTOR_DEVICE_TEST
            if (rt_q == VectorDevice && vector_read_fault) rresp_q <= 2'b10;
`endif
            rs_q <= RReply;
          end
        end
        RIoWait: begin
          if (is_local(rt_q) && bus_local_done) begin
            io_rdata_q <= (XLEN == 64) ? XLEN'(local_rdata)
                        : (ra_q[2] ? XLEN'(local_rdata[63:32])
                                   : XLEN'(local_rdata[31:0]));
            rresp_q <= local_err ? 2'b10 : 2'b00;
            rs_q <= RReply;
          end else if (rt_q == IoBridge && bus_bridge_done) begin
            io_rdata_q <= (XLEN == 64) ? XLEN'(bridge_resp_rdata_i)
                        : (ra_q[2] ? XLEN'(bridge_resp_rdata_i[63:32])
                                   : XLEN'(bridge_resp_rdata_i[31:0]));
            rresp_q <= bridge_resp_err_i ? 2'b10 : 2'b00;
            io_req_pulsed_q <= 1'b1;
            rs_q <= RReply;
          end
        end
        RReply: begin
          if (cpu.rready) begin
            if (rleft_q == 8'd0) rs_q <= RIdle;
            else begin
              rleft_q <= rleft_q - 8'd1;
              if (rburst_q == 2'd1)
                ra_q <= (ra_q & ~((XLEN'(1) << rsize_q) - 1'b1)) + (XLEN'(1) << rsize_q);
              rs_q <= RIssue;
            end
          end
        end
        RDrainDdr: begin
          if (!reads_draining) rs_q <= RIssue;
        end
        default: rs_q <= RIdle;
      endcase

      // CPU Write FSM.
      case (ws_q)
        WIdle: begin
          if (cpu.awvalid && cpu.awready) begin
            wa_q <= cpu.awaddr;
            wid_q <= cpu.awid;
            wlen_q <= cpu.awlen;
            wleft_q <= cpu.awlen;
            wsize_q <= cpu.awsize;
            wburst_q <= cpu.awburst;
            wcache_q <= cpu.awcache;
            wt_q <= aw_target;
            bresp_q <= 2'b00;
            io_req_pulsed_q <= 1'b0;
            ws_q <= WAddr;
          end
        end
        WAddr: begin
          if (wt_q != Ddr || (cpu_wants_ddr_aw && ddr.awready)) ws_q <= WData;
        end
        WData: begin
          if (cpu.wvalid && cpu.wready) begin
            wdata_hold_q <= cpu.wdata;
            wstrb_hold_q <= cpu.wstrb;
            if (wt_q == Bad) bresp_q <= 2'b11;
            else if (wt_q == Rom || cpu.wlast != (wleft_q == 8'd0)) bresp_q <= 2'b10;
`ifdef FPGA_VECTOR_DEVICE_TEST
            if (wt_q == VectorDevice && vector_write_fault) bresp_q <= 2'b10;
`endif
            if (wleft_q == 8'd0) begin
              if (is_local(wt_q) || wt_q == IoBridge) ws_q <= WIoIssue;
              else if (wt_q == Ddr) ws_q <= WIdle;
              else ws_q <= WReply;
            end else begin
              wleft_q <= wleft_q - 8'd1;
              if (wburst_q == 2'd1)
                wa_q <= (wa_q & ~((XLEN'(1) << wsize_q) - 1'b1)) + (XLEN'(1) << wsize_q);
            end
          end
        end
        WIoIssue: begin
          if (is_local(wt_q) && local_busy_q) ws_q <= WIoIssue;
          else begin
            io_req_pulsed_q <= 1'b0;
            ws_q <= WIoWait;
          end
        end
        WIoWait: begin
          if (is_local(wt_q) && bus_local_done) begin
            bresp_q <= local_err ? 2'b10 : 2'b00;
            ws_q <= WReply;
          end else if (wt_q == IoBridge && bus_bridge_done) begin
            bresp_q <= bridge_resp_err_i ? 2'b10 : 2'b00;
            io_req_pulsed_q <= 1'b1;
            ws_q <= WReply;
          end
        end
        WReply: begin
          if (cpu.bvalid && cpu.bready) ws_q <= WIdle;
        end
        default: ws_q <= WIdle;
      endcase

      // Non-coherent DMA Read FSM (unused when CoherentDma == 1).
      case (dma_rs_q)
        DmaRIdle: begin
          if (dma.arvalid && dma.arready) begin
            automatic logic ok = dma_addr_ok(dma.araddr, dma.arlen, dma.arsize, dma.arburst);
            dma_ra_q <= dma.araddr;
            dma_rid_q <= dma.arid;
            dma_rlen_q <= dma.arlen;
            dma_rleft_q <= dma.arlen;
            dma_rsize_q <= dma.arsize;
            dma_rburst_q <= dma.arburst;
            dma_rcache_q <= dma.arcache;
            dma_r_valid_t_q <= ok;
            dma_rresp_q <= ok ? 2'b00 : 2'b11;
            if (!ok) dma_rs_q <= DmaRRamReply;
            else if (WithDdr) dma_rs_q <= DmaRDdrAr;
            else dma_rs_q <= DmaRRam;
          end
        end
        DmaRRam: dma_rs_q <= DmaRRamReply;
        DmaRRamReply: begin
          if (dma.rready) begin
            if (dma_rleft_q == 8'd0) dma_rs_q <= DmaRIdle;
            else begin
              dma_rleft_q <= dma_rleft_q - 8'd1;
              if (dma_rburst_q == 2'd1)
                dma_ra_q <= (dma_ra_q & ~((XLEN'(1) << dma_rsize_q) - 1'b1))
                          + (XLEN'(1) << dma_rsize_q);
              dma_rs_q <= dma_r_valid_t_q ? DmaRRam : DmaRRamReply;
            end
          end
        end
        DmaRDdrAr: if (ddr.arready) dma_rs_q <= DmaRDdrR;
        DmaRDdrR: if (ddr.rvalid && dma.rready && ddr.rlast) dma_rs_q <= DmaRIdle;
        default: dma_rs_q <= DmaRIdle;
      endcase

      // Non-coherent DMA Write FSM (unused when CoherentDma == 1).
      case (dma_ws_q)
        DmaWIdle: begin
          if (dma.awvalid && dma.awready) begin
            automatic logic ok = dma_addr_ok(dma.awaddr, dma.awlen, dma.awsize, dma.awburst);
            dma_wa_q <= dma.awaddr;
            dma_wid_q <= dma.awid;
            dma_wlen_q <= dma.awlen;
            dma_wleft_q <= dma.awlen;
            dma_wsize_q <= dma.awsize;
            dma_wburst_q <= dma.awburst;
            dma_wcache_q <= dma.awcache;
            dma_w_valid_t_q <= ok;
            dma_bresp_q <= ok ? 2'b00 : 2'b11;
            if (!ok) dma_ws_q <= DmaWRamW;
            else if (WithDdr) dma_ws_q <= DmaWDdrAw;
            else dma_ws_q <= DmaWRamW;
          end
        end
        DmaWRamW: begin
          if (dma.wvalid && dma.wready) begin
            if (dma_wleft_q == 8'd0) dma_ws_q <= DmaWRamB;
            else begin
              dma_wleft_q <= dma_wleft_q - 8'd1;
              if (dma_wburst_q == 2'd1)
                dma_wa_q <= (dma_wa_q & ~((XLEN'(1) << dma_wsize_q) - 1'b1))
                          + (XLEN'(1) << dma_wsize_q);
            end
          end
        end
        DmaWRamB: if (dma.bready) dma_ws_q <= DmaWIdle;
        DmaWDdrAw: if (ddr.awready) dma_ws_q <= DmaWDdrW;
        DmaWDdrW: begin
          if (dma.wvalid && dma.wready) begin
            if (dma_wleft_q == 8'd0) dma_ws_q <= DmaWDdrB;
            else begin
              dma_wleft_q <= dma_wleft_q - 8'd1;
              if (dma_wburst_q == 2'd1)
                dma_wa_q <= (dma_wa_q & ~((XLEN'(1) << dma_wsize_q) - 1'b1))
                          + (XLEN'(1) << dma_wsize_q);
            end
          end
        end
        DmaWDdrB: begin
          if (dma_w_valid_t_q && ddr.bvalid) begin
            dma_bresp_q <= ddr.bresp;
            dma_w_valid_t_q <= 1'b0;
          end else if (!dma_w_valid_t_q && dma.bready) begin
            dma_ws_q <= DmaWIdle;
          end
        end
        default: dma_ws_q <= DmaWIdle;
      endcase
    end
  end
`ifdef RAPT_SVA_ACTIVE
  always_ff @(posedge clk) begin
    if (!reset) begin
      if (ddr_rlast_fire) assert (ddr_retire_found);
      if (ddr_ar_fire) assert (int'(ddr_rd_count) < ReadOutstanding);
      if (dma_owns_ddr_r || rs_q == RReply) assert (ddr_rd_count == 0);
    end
  end
`endif
endmodule
