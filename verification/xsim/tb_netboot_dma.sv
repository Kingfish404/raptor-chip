`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// Drive the LSU and retiring CBO owner like receive(), dma_post_rx() and download().
// The RX engine and CPU share bytes only at DDR. Nothing writes either cache from the bench.
module tb_netboot_dma;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam int Slots = 4, SlotBytes = 1536, Header = 46, Block = 1024;
  localparam int LineBytes = `RAPT_CACHE_LINE_BYTES;
  localparam int SetStride = LineBytes << `RAPT_L2_LEN;
  localparam int FileBytes = (2 * `RAPT_L2_N_WAYS + 1) * SetStride + 37;
  localparam int MemBytes = 32 * 1024 * 1024;
  typedef logic [XLEN-1:0] addr_t;
  localparam addr_t Base = 'h8000_0000, Ring = Base, Rx = Base + 'h10000;
  localparam addr_t Dst = Base + 'h20003, Root = Base + 'h8000, Regs = 'h1800_0000;
  localparam addr_t CrcTable = Base + 'hc000;
  localparam addr_t Scratch = Base + MemBytes - (2 * `RAPT_L2_N_WAYS + 2) * SetStride;
  typedef logic [Header*8-1:0] header_t;

  bit clock, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  ifu_l1i_if ifu_l1i ();
  l2_client_if client ();
  axi4_if cpu (), ddr ();

  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  logic drain, cbo, drained, wb_error;
  logic [XLEN-1:6] block_addr;
  logic pending, pending_q;
  logic [63:0] first, last;
  addr_t first_q, last_q;
  wire dma_done = pending_q && !pending;
  always_ff @(posedge clock) begin
    pending_q <= !reset && pending;
    if (pending) begin
      first_q <= addr_t'(first);
      last_q <= addr_t'(last);
    end
  end

  rapt_memory memory (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .ifu_l1i,
      .lsu_l1d,
      .exu_l1d,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .l2_client(client),
      .ifetch_io_authorized_i(1'b0),
      .ifetch_io_start_o(),
      .ifetch_io_owner_pc_o(),
      .data_idle_o(),
      .writeback_idle_o(),
      .writeback_done_o(drained),
      .stores_empty_i(!lsu_l1d.wvalid),
      .writeback_drain_i(drain),
      .writeback_clean_i(1'b0),
      .writeback_cbo_i(cbo),
      .writeback_cbo_invalidate_i(cbo),
      .writeback_block_i(block_addr),
      .writeback_error_o(wb_error),
      .external_write_valid_i(dma_done),
      .external_write_pending_i(pending),
      .external_write_first_i(first_q),
      .external_write_last_i(last_q)
  );
  rapt_l2_subsystem subsystem (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .client,
      .io_master(cpu)
  );

  logic rd, wr;
  logic [15:0] raddr, waddr;
  logic [31:0] rdata, wdata;
  logic [3:0] wstrb;
  rapt_native_bus #(
      .WithDdr(1),
      .WithPeripheral(1),
      .RomFile("")
  ) bridge (
      .clk(clock),
      .reset,
      .uart_rx(1'b1),
      .uart_tx(),
      .uart_irq(),
      .idle_o(),
      .peripheral_rd(rd),
      .peripheral_wr(wr),
      .peripheral_raddr(raddr),
      .peripheral_waddr(waddr),
      .peripheral_rdata(rdata),
      .peripheral_wdata(wdata),
      .peripheral_wstrb(wstrb),
      .cpu,
      .ddr
  );
  native_ddr_model #(
      .MemBytes(MemBytes)
  ) ram (
      .clk(clock),
      .reset,
      .axi(ddr)
  );

  logic [7:0] mac_data;
  logic mac_valid, mac_last, mac_ready;
  axi4_if #(.XLEN(64)) dma ();
  rapt_eth_axi_dma #(
      .RingDepth(64)
  ) ethernet (
      .clk(clock),
      .reset,
      .clocks_ready(1'b1),
      .rd,
      .wr,
      .raddr,
      .waddr,
      .wdata,
      .wstrb,
      .rdata,
      .irq(),
      .enabled(),
      .mdio_control(),
      .mdio_input(1'b1),
      .mac_rx_data(mac_data),
      .mac_rx_valid(mac_valid),
      .mac_rx_last(mac_last),
      .mac_rx_error(1'b0),
      .mac_rx_ready(mac_ready),
      .mac_tx_data(),
      .mac_tx_valid(),
      .mac_tx_last(),
      .mac_tx_ready(1'b1),
      .m_axi_awid(dma.awid),
      .m_axi_awaddr(dma.awaddr),
      .m_axi_awlen(dma.awlen),
      .m_axi_awsize(dma.awsize),
      .m_axi_awburst(dma.awburst),
      .m_axi_awcache(dma.awcache),
      .m_axi_awvalid(dma.awvalid),
      .m_axi_awready(dma.awready),
      .m_axi_wdata(dma.wdata),
      .m_axi_wstrb(dma.wstrb),
      .m_axi_wlast(dma.wlast),
      .m_axi_wvalid(dma.wvalid),
      .m_axi_wready(dma.wready),
      .m_axi_bid(dma.bid),
      .m_axi_bresp(2'b00),
      .m_axi_bvalid(dma.bvalid),
      .m_axi_bready(dma.bready),
      .m_axi_arid(),
      .m_axi_araddr(),
      .m_axi_arlen(),
      .m_axi_arsize(),
      .m_axi_arburst(),
      .m_axi_arcache(),
      .m_axi_arvalid(),
      .m_axi_arready(1'b0),
      .m_axi_rid('0),
      .m_axi_rdata('0),
      .m_axi_rresp('0),
      .m_axi_rlast(1'b0),
      .m_axi_rvalid(1'b0),
      .m_axi_rready(),
      .ext_wr_valid_o(pending),
      .ext_wr_first_o(first),
      .ext_wr_last_o(last)
  );

  // The board DMA always has 64 data bits, including when testing a 32-bit cache client.
  // Its independent DDR write port accepts only RX ring bursts and honors the last WSTRB.
  int cycles, write_offset, beats_left;
  assign dma.awready = beats_left == 0 && !dma.bvalid;
  assign dma.wready = beats_left != 0 && cycles[1:0] != 0;
  always @(posedge clock) begin
    cycles <= cycles + 1;
    if (dma.bready) dma.bvalid <= 0;
    if (dma.awvalid && dma.awready) begin
      if (dma.awsize != 3 || dma.awburst != 1 || dma.awaddr[2:0] != 0
          || dma.awaddr + 8 * (64'(dma.awlen) + 1) > Slots * SlotBytes)
        $fatal(1, "bad RX burst addr=%h len=%d", dma.awaddr, dma.awlen);
      write_offset <= int'(dma.awaddr);
      beats_left <= int'(dma.awlen) + 1;
      dma.bid <= dma.awid;
    end
    if (dma.wvalid && dma.wready) begin
      if (dma.wlast != (beats_left == 1)) $fatal(1, "RX WLAST");
      for (int b = 0; b < 8; b++) begin
        if (dma.wstrb[b]) ram.mem[write_offset+b] <= dma.wdata[b*8+:8];
      end
      write_offset <= write_offset + 8;
      beats_left <= beats_left - 1;
      if (dma.wlast) dma.bvalid <= 1;
    end
  end

  // Include high bits of the file offset so congruent lines in different ways are distinct.
  function automatic byte unsigned payload(input int offset);
    int unsigned x;
    x = unsigned'(offset) * 32'h9e37_79b1;
    return 8'(x ^ (x >> 11) ^ (x >> 23));
  endfunction

  function automatic addr_t byte_at(input addr_t base, input int offset);
    return base + addr_t'(offset);
  endfunction

  function automatic header_t data_header(input int packet, count);
    localparam logic [31:0] Server = 32'hc000_0201, Client = 32'hc000_0202;
    logic [15:0] ip_length, udp_length, check;
    int unsigned sum;
    ip_length = 16'(32 + count);
    udp_length = 16'(12 + count);
    sum = 'h4500 + 32'(ip_length) + 'h4011 + 32'(Server[31:16]) + 32'(Server[15:0])
        + 32'(Client[31:16]) + 32'(Client[15:0]);
    sum = (sum >> 16) + (sum & 'hffff);
    check = ~16'(sum + (sum >> 16));
    return {
      48'h020000000002,
      48'h020000000001,
      16'h0800,
      16'h4500,
      ip_length,
      32'b0,
      16'h4011,
      check,
      Server,
      Client,
      16'd20000,
      16'd49152,
      udp_length,
      16'b0,
      16'd3,
      16'(packet)
    };
  endfunction

  function automatic byte unsigned frame_byte(input header_t hdr, input int offset, index);
    return index < Header ? hdr[(Header-1-index)*8+:8] : payload(offset + index - Header);
  endfunction

  function automatic int unsigned crc_byte(input int unsigned crc, input byte unsigned v);
    int unsigned c;
    c = crc ^ 32'(v);
    repeat (8) c = (c >> 1) ^ (c[0] ? 32'hedb8_8320 : 0);
    return c;
  endfunction

  task automatic store(input addr_t a, data, input logic [7:0] mask);
    lsu_l1d.waddr = a;
    lsu_l1d.wdata = data;
    lsu_l1d.walu = mask;
    lsu_l1d.wvalid = 1;
    do @(posedge clock); while (!lsu_l1d.wready);
    if (lsu_l1d.werr) $fatal(1, "store error at %h", a);
    @(negedge clock);
    lsu_l1d.wvalid = 0;
  endtask

  task automatic load(input addr_t a, input logic [4:0] op, output addr_t value);
    bit woke;
    lsu_l1d.raddr = a;
    lsu_l1d.ralu = op;
    lsu_l1d.rvalid = 1;
    while (1) begin
      @(posedge clock);
      if (lsu_l1d.rready) break;
      if (lsu_l1d.rmiss) begin
        woke = lsu_l1d.miss_wake;
        @(negedge clock);
        lsu_l1d.rvalid = 0;
        if (!woke) do @(posedge clock); while (!lsu_l1d.miss_wake);
        @(negedge clock);
        lsu_l1d.rvalid = 1;
      end
    end
    if (lsu_l1d.trap) $fatal(1, "load trap at %h cause=%h", a, lsu_l1d.cause);
    value = lsu_l1d.rdata >> (8 * int'(a[$clog2(Bytes)-1:0]));
    @(negedge clock);
    lsu_l1d.rvalid = 0;
  endtask

  // Both INVAL and FLUSH select SYS_CBO_INVAL in decode. Hold the ROB drain request
  // until its real completion, then publish the single retirement pulse to L2.
  task automatic maintenance(input addr_t a, input bit line_op);
    block_addr = a[XLEN-1:6];
    drain = 1;
    cbo = line_op;
    do @(posedge clock); while (!drained);
    @(negedge clock);
    drain = 0;
    cbo = 0;
    cmu_bcast.cbo_inval = line_op;
    cmu_bcast.cbo_block = block_addr;
    @(negedge clock);
    cmu_bcast.cbo_inval = 0;
  endtask

  task automatic cbo_range(input addr_t a, input int size);
    for (addr_t p = a & ~addr_t'(63); p < a + addr_t'(size); p += 64) maintenance(p, 1);
    maintenance('0, 0);  // fence rw,rw
  endtask

  task automatic post(input addr_t slot);
    cbo_range(slot, SlotBytes);
    store(Regs + 'h80, slot, 8'h0f);
    store(Regs + 'h84, 0, 8'h0f);
    store(Regs + 'h88, 1, 8'h0f);
  endtask

  int notifications, merged, captures, evictions, installs, aw_hits, conflicts, prefetches, ptes;
  localparam int DrainCyclesPerWay = 128 + 16 * LineBytes / Bytes;
  localparam int MaxDrainCycles = (1 << `RAPT_L2_LEN) * `RAPT_L2_N_WAYS * DrainCyclesPerWay;
  int quiet_cycles, request_cycles, longest_request, cbo_completed;
  wire front_progress = (lsu_l1d.rvalid && lsu_l1d.rready) || (lsu_l1d.wvalid && lsu_l1d.wready)
      || (drain && drained) || (mac_valid && mac_ready);
  wire cache_progress = subsystem.l2.cbo_apply || (cpu.rvalid && cpu.rready)
      || (cpu.bvalid && cpu.bready) || (cpu.wvalid && cpu.wready);
  always @(posedge clock) begin
    if (dma_done) notifications++;
    if (memory.l1d_cache.store_mshr_fire && memory.l1d_cache.store_mshr_match) merged++;
    if (memory.l1d_cache.writeback.push) captures++;
    if (subsystem.l2.evict_valid && subsystem.l2.evict_phase == 0 && cpu.awvalid && cpu.awready)
      evictions++;
    if (subsystem.l2.dir_install_read && subsystem.l2.dir_read_ready) installs++;
    if (subsystem.l2.aw_during_hit && subsystem.l2_axi.awvalid && subsystem.l2_axi.awready)
      aw_hits++;
    if (subsystem.l2.hit_valid && subsystem.l2.hit_phase == 1 && subsystem.l2.stream_put_conflict
        && subsystem.l2.w_hit_update && subsystem.l2.r_len != 0)
      conflicts++;
    if (memory.l1d_cache.pf_accept) prefetches++;
    if (memory.l1d_cache.dptw_accept) ptes++;
    if (wb_error) $fatal(1, "writeback error");
    if (subsystem.l2.cbo_apply) cbo_completed++;
    // An ordered MMIO read can wait for all 1024 queued CBO sets. Count completed
    // maintenance and real outer transfers, and also bound the total request latency.
    if (reset || front_progress || cache_progress) quiet_cycles = 0;
    else quiet_cycles++;
    if (reset || front_progress) request_cycles = 0;
    else request_cycles++;
    if (request_cycles > longest_request) longest_request = request_cycles;
    if (quiet_cycles > 8192 || request_cycles > MaxDrainCycles)
      $fatal(
          1,
          "timeout r=%h w=%h L1=%h L2=%h CBO=%h sets=%0d quiet=%0d age=%0d",
          lsu_l1d.raddr,
          lsu_l1d.waddr,
          memory.l1d_cache.l1d_state,
          subsystem.l2.rs,
          subsystem.l2.cbo_state,
          $countones(
              subsystem.l2.cbo_pending
          ),
          quiet_cycles,
          request_cycles
      );
  end

  task automatic frame(input header_t hdr, input int offset, count);
    for (int i = 0; i < Header + count; i++) begin
      mac_valid = 1;
      mac_last = i == Header + count - 1;
      mac_data = frame_byte(hdr, offset, i);
      do @(posedge clock); while (!mac_ready);
      @(negedge clock);
    end
    mac_valid = 0;
    mac_last = 0;
  endtask

  // The two streams alias in L1D, but use different L2 sets. Keep the read working
  // set resident in L2 while byte stores cycle through more than twice its ways.
  task automatic dirty_conflicts;
    localparam int ReadTags = `RAPT_L2_N_WAYS - 1;
    localparam int WriteTags = 2 * `RAPT_L2_N_WAYS + 1;
    localparam addr_t ReadBase = Scratch + (LineBytes << `RAPT_L1D_LEN);
    addr_t value;
    for (int tag = 0; tag < ReadTags; tag++) begin
      store(byte_at(ReadBase, tag * SetStride), addr_t'(tag + 1), 1);
    end
    fork
      begin
        for (int n = 0; n < 16 * WriteTags; n++) begin
          int tag;
          addr_t got;
          tag = n % ReadTags;
          load(byte_at(ReadBase, tag * SetStride), `RAPT_ALU_LBU_, got);
          if (8'(got) != 8'(tag + 1)) $fatal(1, "concurrent read tag %d got %h", tag, got);
        end
      end
      begin
        for (int n = 0; n < 12 * WriteTags; n++) begin
          int tag;
          tag = n % WriteTags;
          for (int b = 0; b < LineBytes; b += Bytes) begin
            store(byte_at(Scratch, tag * SetStride + b), addr_t'(payload(tag * LineBytes + b)), 1);
          end
        end
      end
    join
    for (int tag = 0; tag < WriteTags; tag++) begin
      for (int b = 0; b < LineBytes; b += Bytes) begin
        load(byte_at(Scratch, tag * SetStride + b), `RAPT_ALU_LBU_, value);
        if (8'(value) != payload(tag * LineBytes + b)) $fatal(1, "concurrent store tag %d", tag);
      end
    end
  endtask

  task automatic check_ptw;
    localparam addr_t Va = 'h4000_0000;
    localparam addr_t Pte = Root + (XLEN == 64 ? 8 : 'h400);
    addr_t value;
    // A dirty root leaf is visible to the resident PTE path before it is published to DDR.
    store(Pte, (Base >> 2) | 'hcf, 8'({Bytes{1'b1}}));
    pmp_update.addr_we = 1;
    pmp_update.raw_addr = '1;
    pmp_update.napot_mask = '1;
    pmp_update.cfg_we = 1;
    pmp_update.cfg_r = 1;
    pmp_update.cfg_w = 1;
    pmp_update.cfg_x = 1;
    pmp_update.mode_off[0] = 0;
    pmp_update.mode_napot[0] = 1;
    @(negedge clock);
    pmp_update.addr_we = 0;
    pmp_update.cfg_we = 0;
    csr_bcast.priv = `RAPT_PRIV_S;
    csr_bcast.mpp = `RAPT_PRIV_S;
    csr_bcast.dmmu_en = 1;
    csr_bcast.satp_ppn = `RAPT_CSR_SATP_PPN_W'(Root >> 12);
    load(Va + Dst - Base - 1, `RAPT_ALU_LBU_, value);
    if (8'(value) != 8'h52 || ptes == 0) $fatal(1, "cached PTE translation");
  endtask

  initial begin
    addr_t slot, v, entry;
    header_t hdr;
    int offset, count, packets, size, poll_start;
    int unsigned crc, stored_crc, expected;
    size = FileBytes;
    void'($value$plusargs("FILE_BYTES=%d", size));
    if (size < 0 || size >= int'(Scratch - Dst) - LineBytes) $fatal(1, "file size");
    if (!memory.l1d_cache.MergeStores || subsystem.l2.Inclusive || !subsystem.l2.BoomBankedStore
        || !memory.l1d_cache.BestOffset || !memory.l1d_cache.L2Tlb)
      $fatal(1, "cache preset");
    init_l1d_inputs();
    ifu_l1i.invalid = 1;
    lsu_l1d.replay_allowed = 1;
    repeat (5) @(negedge clock);
    reset = 0;
    store(Regs + 8, 3, 8'h0f);
    store(Dst - 1, 'h52, 1);
    store(Dst + addr_t'(size), 'ha9, 1);
    for (int s = 0; s < Slots; s++) begin
      slot = byte_at(Ring, s * SlotBytes);
      store(slot, 'hbadc0de, 8'h0f);
      post(slot);
      if (ram.mem[int'(slot-Base)] != 8'hde) $fatal(1, "RX post passed dirty flush");
    end
    for (int i = 0; i < 256; i++) begin
      store(byte_at(CrcTable, 4 * i), addr_t'(crc_byte(0, 8'(i))), 8'h0f);
    end

    crc = '1;
    expected = '1;
    offset = 0;
    packets = 0;
    do begin
      count = (size - offset > Block) ? Block : size - offset;
      hdr = data_header(packets + 1, count);
      slot = byte_at(Ring, (packets % Slots) * SlotBytes);
      poll_start = cycles;
      fork
        begin
          frame(hdr, offset, count);
        end
        begin
          do begin
            load(Regs + 'h8c, `RAPT_ALU_LW__, v);
            if (cycles - poll_start > 8192) $fatal(1, "RX completion timeout packet %d", packets);
          end while (16'(v) == 0);
        end
      join
      if (16'(v) != 16'(count + Header) || notifications != packets + 1 || first_q != slot
          || last_q != byte_at(
              slot, count + Header - 1
          ))
        $fatal(1, "RX completion/range");
      store(Regs + 'h8c, 1, 8'h0f);
      cbo_range(slot, count + Header);
      for (int i = 0; i < count + Header; i++) begin
        load(slot + addr_t'(i), `RAPT_ALU_LBU_, v);
        if (8'(v) != frame_byte(hdr, offset, i))
          $fatal(1, "RX packet %d byte %d got %h", packets, i, v);
        store(Rx + addr_t'(i), addr_t'(8'(v)), 1);
      end
      post(slot);
      for (int i = 0; i < count; i++) begin
        load(byte_at(Rx, Header + i), `RAPT_ALU_LBU_, v);
        store(byte_at(Dst, offset + i), addr_t'(8'(v)), 1);
        load(byte_at(CrcTable, 4 * int'(8'(crc ^ 32'(v)))), `RAPT_ALU_LW__, entry);
        crc = (crc >> 8) ^ 32'(entry);
        expected = crc_byte(expected, payload(offset + i));
      end
      if (crc != expected) $fatal(1, "download CRC after packet %d got %h", packets, ~crc);
      offset += count;
      packets++;
      if (packets % 1024 == 0) $display("RV%0d received %0d bytes", XLEN, offset);
    end while (count == Block);
    if (offset != size || crc != expected) $fatal(1, "download size/CRC %d %h", offset, ~crc);
    // Independent reference CRCs from zlib for this byte pattern.
    if ((size == FileBytes && ~crc != 32'hb4b5_6d51)
        || (size == 24 * 1024 * 1024 && ~crc != 32'hbb75_bebe))
      $fatal(1, "reference CRC32");

    // Read back before flushing, then check DDR from a noncoherent observer after a device
    // transaction. The queued CBO must order that transaction even with a delayed outer B.
    stored_crc = '1;
    for (int i = 0; i < size; i++) begin
      load(Dst + addr_t'(i), `RAPT_ALU_LBU_, v);
      if (8'(v) != payload(i)) $fatal(1, "destination byte %d got %h", i, v);
      stored_crc = crc_byte(stored_crc, 8'(v));
    end
    cbo_range(Dst - 1, size + 2);
    load(Regs + 'h38, `RAPT_ALU_LW__, v);
    if (32'(v) != 0 || stored_crc != expected) $fatal(1, "DMA errors or readback CRC");
    for (int i = 0; i < size; i++) begin
      if (ram.mem[int'(Dst-Base)+i] != payload(i)) $fatal(1, "DDR byte %d", i);
    end
    if (ram.mem[int'(Dst-Base)-1] != 8'h52 || ram.mem[int'(Dst-Base)+size] != 8'ha9)
      $fatal(1, "store changed adjacent bytes");
    dirty_conflicts();
    check_ptw();
    $display("RV%0d bytes=%0d packets=%0d CRC32=%08h merge=%0d wb=%0d evict=%0d install=%0d", XLEN,
             size, packets, ~crc, merged, captures, evictions, installs);
    $display("AW during hit=%0d Put conflicts=%0d BOP=%0d cached PTE=%0d", aw_hits, conflicts,
             prefetches, ptes);
    $display("DMA notifications=%0d completed CBO=%0d longest wait=%0d", notifications,
             cbo_completed, longest_request);
    if (merged == 0 || captures == 0 || evictions == 0 || installs == 0 || aw_hits == 0
        || conflicts == 0 || prefetches == 0)
      $fatal(1, "missing cache traffic");
    $display("PASS: RV%0d netboot RX, byte copy, download and DDR publication", XLEN);
    $finish;
  end
endmodule
