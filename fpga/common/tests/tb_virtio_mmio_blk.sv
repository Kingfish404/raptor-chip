// Standalone directed block DMA test. Run once per RAPT_XLEN with --timing --assert.
module tb_virtio_mmio_blk;
  localparam int X = `RAPT_XLEN;
  localparam int Bytes = X / 8;
  localparam int Desc = 'h100;
  localparam int Avail = 'h1506;
  localparam int Used = 'h1800;
  localparam int Hdr = 'h1c00;
  localparam int Status = 'h1d37;
  localparam int Disk = 'hc000;
  localparam int Sectors = 16;
  localparam logic [63:0] Base = X == 64 ? 64'h1_8000_0000 : 64'h8000_0000;
  localparam logic [63:0] Aperture = Base + 64'(Disk);
  localparam logic [95:0] Serial = "raptor-vblk0";
  logic [31:0] stall_seed;
  initial begin
    if (!$value$plusargs("stall_seed=%h", stall_seed) || stall_seed == 0)
      stall_seed = 32'h8315_5a8d;
  end
  logic clk;
  logic [2:0] done;
  initial begin
    clk = 0;
    forever #5 clk = !clk;
  end

  initial begin
    #5_000_000;
    $fatal(1, "Block DMA watchdog, done=%b", done);
  end
  initial begin
    wait (&done);
    $display("PASS tb_virtio_mmio_blk XLEN=%0d", X);
    $finish;
  end

  for (genvar env = 0; env < 3; env++) begin : gen_env
    localparam bit Axi = env != 1;
    localparam bit Ro = env == 2;
    localparam logic [31:0] Features = Ro ? 'h266 : 'h246;
    // Exercise the high capacity register independently of the small modeled medium.
    localparam logic [63:0] Capacity = Axi ? 64'(Sectors) : 64'h1_0000_0010;
    logic reset = 1;
    logic req_valid, req_write, resp_valid, resp_err, irq;
    logic [11:0] req_addr;
    logic [1:0] req_size;
    logic [63:0] req_data, resp_data;
    logic [7:0] req_mask;
    logic cmd_valid, cmd_ready, wvalid, wready, rvalid, rready, ack, ack_err;
    logic [1:0] cmd;
    logic [63:0] sector, wdata, rdata;
    logic [15:0] count;
    axi4_if #(
        .XLEN(X),
        .DataW(X)
    ) dma ();

    rapt_virtio_mmio_blk #(
        .XLEN(X),
        .BackingAxiMode(Axi),
        .BackingBase(Aperture),
        .CapacitySectors(Capacity),
        .ReadOnly(Ro)
    ) dut (
        .clk(clk),
        .reset(reset),
        .req_valid_i(req_valid),
        .req_write_i(req_write),
        .req_addr_i(req_addr),
        .req_size_i(req_size),
        .req_wdata_i(req_data),
        .req_wstrb_i(req_mask),
        .resp_valid_o(resp_valid),
        .resp_rdata_o(resp_data),
        .resp_err_o(resp_err),
        .irq_o(irq),
        .dma(dma),
        .blk_cmd_valid_o(cmd_valid),
        .blk_cmd_ready_i(cmd_ready),
        .blk_cmd_op_o(cmd),
        .blk_cmd_sector_o(sector),
        .blk_cmd_count_o(count),
        .blk_wdata_valid_o(wvalid),
        .blk_wdata_ready_i(wready),
        .blk_wdata_o(wdata),
        .blk_rdata_valid_i(rvalid),
        .blk_rdata_ready_o(rready),
        .blk_rdata_i(rdata),
        .blk_resp_valid_i(ack),
        .blk_resp_err_i(ack_err)
    );

    // The scoreboard, AXI target and external backend share one byte-addressed model.
    logic [7:0] mem[65536];
    int put_addr, put_len;
    logic [63:0] put_data;
    logic [31:0] rnd;
    logic [2:0] stalls;
    logic full_read, full_write, early_w;
    logic prev_read, prev_write, consecutive_r, consecutive_w;
    int fail_read, fail_write;

    function automatic logic [63:0] load_bytes(input int addr, input int len);
      logic [63:0] value;
      value = 0;
      for (int i = 0; i < len; i++) value[i*8+:8] = mem[addr+i];
      return value;
    endfunction

    function automatic int byte_addr(input logic [X-1:0] addr);
      return int'(64'(addr) - Base) & ~(Bytes - 1);
    endfunction

    task automatic check_burst(input logic [X-1:0] addr, input logic [2:0] size,
                               input logic [7:0] len, input logic [1:0] kind, input logic [3:0] id,
                               input logic [3:0] cache);
      int span;
      span = (int'(len) + 1) << size;
      if (kind != 1 || id != 1 || cache != 2 || len >= 8 || (1 << size) > Bytes ||
          int'(addr[5:0]) + span > 64 || (int'(addr) & ((1 << size) - 1)) != 0 ||
          64'(addr) < Base || 64'(addr) + 64'(span) > Base + 65536)
        $fatal(1, "Bad AXI burst addr=%h size=%0d len=%0d", addr, size, len);
      if (64'(addr) >= Aperture && (!Axi || len != 7 || (int'(addr) & (8 * Bytes - 1)) != 0))
        $fatal(1, "Unexpected backing burst at %h", addr);
    endtask

    // Check the master holds every channel until acceptance.
    wire [X+11:0] ar = {dma.arvalid, dma.araddr, dma.arlen, dma.arsize};
    wire [X+11:0] aw = {dma.awvalid, dma.awaddr, dma.awlen, dma.awsize};
    wire [X+Bytes+1:0] wd = {dma.wvalid, dma.wdata, dma.wstrb, dma.wlast};
    wire ar_wait = dma.arvalid && !dma.arready;
    wire aw_wait = dma.awvalid && !dma.awready;
    wire w_wait = dma.wvalid && !dma.wready;
    // Keep independent samples for each generated instance.
    logic [X+11:0] prev_ar, prev_aw;
    logic [X+Bytes+1:0] prev_wd;
    logic [82:0] prev_cmd;
    logic [64:0] prev_out;
    logic [4:0] stalled;
    always_ff @(posedge clk) begin
      if (reset) stalled <= 0;
      else begin
        if (stalled[0] && ar !== prev_ar) $fatal(1, "Unstable AR");
        if (stalled[1] && aw !== prev_aw) $fatal(1, "Unstable AW");
        if (stalled[2] && wd !== prev_wd) $fatal(1, "Unstable W");
        if (stalled[3] && {cmd_valid, cmd, sector, count} !== prev_cmd) $fatal(1, "Unstable cmd");
        if (stalled[4] && {wvalid, wdata} !== prev_out) $fatal(1, "Unstable stream write");
        stalled <= {wvalid && !wready, cmd_valid && !cmd_ready, w_wait, aw_wait, ar_wait};
        prev_ar <= ar;
        prev_aw <= aw;
        prev_wd <= wd;
        prev_cmd <= {cmd_valid, cmd, sector, count};
        prev_out <= {wvalid, wdata};
      end
    end

    // Accept W independently, including before AW. Delay reads and B responses.
    logic rd, wr, buffered, b_pending;
    int ra, wa, rleft, wleft;
    logic [X-1:0] saved_data;
    logic [Bytes-1:0] saved_mask;
    logic saved_last, error_b;
    assign dma.arready = !rd && rnd[0];
    assign dma.awready = !wr && !b_pending && !dma.bvalid && rnd[1] && (dma.wvalid || buffered);
    assign dma.wready = (!buffered || wr) && rnd[2];
    assign dma.rid = 1;
    assign dma.bid = 1;
    assign dma.rdata = X'(load_bytes(ra, Bytes));
    assign dma.rresp = ra == fail_read ? 2'b10 : 0;
    assign dma.rlast = rleft == 0;
    assign dma.bresp = error_b ? 2'b10 : 0;
    always_ff @(posedge clk) begin
      rnd <= reset ? stall_seed : {rnd[30:0], rnd[31] ^ rnd[21] ^ rnd[1] ^ rnd[0]};
      if (reset) begin
        rd <= 0;
        wr <= 0;
        buffered <= 0;
        b_pending <= 0;
        dma.rvalid <= 0;
        dma.bvalid <= 0;
        stalls <= 0;
        full_read <= 0;
        full_write <= 0;
        early_w <= 0;
        prev_read <= 0;
        prev_write <= 0;
        consecutive_r <= 0;
        consecutive_w <= 0;
        ra <= 0;
        wa <= 0;
      end else begin
        prev_read <= dma.rvalid && dma.rready;
        prev_write <= dma.wvalid && dma.wready;
        if (prev_read && dma.rvalid && dma.rready) consecutive_r <= 1;
        if (prev_write && dma.wvalid && dma.wready) consecutive_w <= 1;
        if (dma.arvalid && !dma.arready) stalls[0] <= 1;
        if (dma.awvalid && !dma.awready) stalls[1] <= 1;
        if (dma.wvalid && !dma.wready) stalls[2] <= 1;
        if (dma.arvalid && dma.arready) begin
          check_burst(dma.araddr, dma.arsize, dma.arlen, dma.arburst, dma.arid, dma.arcache);
          ra <= byte_addr(dma.araddr);
          rleft <= int'(dma.arlen);
          rd <= 1;
          if (dma.arlen == 7 && 64'(dma.araddr) < Aperture) full_read <= 1;
        end
        if (rd && !dma.rvalid && rnd[3]) dma.rvalid <= 1;
        if (dma.rvalid && dma.rready) begin
          dma.rvalid <= !dma.rlast && rnd[5];
          if (dma.rlast) rd <= 0;
          else begin
            ra <= ra + Bytes;
            rleft <= rleft - 1;
          end
        end
        if (dma.awvalid && dma.awready) begin
          check_burst(dma.awaddr, dma.awsize, dma.awlen, dma.awburst, dma.awid, dma.awcache);
          if (Ro && 64'(dma.awaddr) >= Aperture) $fatal(1, "Read-only disk write");
          wa <= byte_addr(dma.awaddr);
          wleft <= int'(dma.awlen);
          wr <= 1;
          error_b <= byte_addr(dma.awaddr) == fail_write;
          if (dma.awlen == 7 && 64'(dma.awaddr) < Aperture) full_write <= 1;
        end
        if (dma.wvalid && dma.wready) begin
          if (!wr && !dma.awready) early_w <= 1;
          saved_data <= dma.wdata;
          saved_mask <= dma.wstrb;
          saved_last <= dma.wlast;
          buffered <= 1;
        end
        if (buffered && wr) begin
          if (saved_last != (wleft == 0) || saved_mask == 0) $fatal(1, "Bad WLAST or WSTRB");
          buffered <= dma.wvalid && dma.wready;
          if (saved_last) begin
            wr <= 0;
            b_pending <= 1;
          end else begin
            wa <= wa + Bytes;
            wleft <= wleft - 1;
          end
        end
        if (b_pending && rnd[4]) begin
          b_pending <= 0;
          dma.bvalid <= 1;
        end
        if (dma.bvalid && dma.bready) dma.bvalid <= 0;
      end
    end

    // Sector stream. Vary the command and beat timing, and exercise responses
    // coincident with the last transfer as well as delayed acknowledgments.
    logic stream_active, stream_write, inject_error, fast_ack;
    logic [2:0] stream_stalls;
    int stream_addr, remaining, delay_count, reads, writes, flushes;
    assign cmd_ready = !stream_active && delay_count == 0 && rnd[6] && stream_stalls[0];
    assign wready = stream_active && stream_write && rnd[7];
    assign rvalid = stream_active && !stream_write && rnd[8];
    assign rdata = load_bytes(stream_addr, 8);
    wire transfer = (rvalid && rready) || (wvalid && wready);
    assign ack = delay_count == 1 || (fast_ack && transfer && remaining == 1);
    assign ack_err = ack && inject_error;

    always_ff @(posedge clk) begin
      if (reset) begin
        stream_active <= 0;
        stream_stalls <= 0;
        stream_addr <= 0;
        delay_count <= 0;
        reads <= 0;
        writes <= 0;
        flushes <= 0;
      end else begin
        if (Axi && (cmd_valid || wvalid || rready)) $fatal(1, "Unexpected stream activity");
        if (cmd_valid && !cmd_ready) stream_stalls[0] <= 1;
        if (wvalid && !wready) stream_stalls[1] <= 1;
        if (rready && !rvalid) stream_stalls[2] <= 1;
        if (delay_count != 0) delay_count <= delay_count - 1;
        if (cmd_valid && cmd_ready) begin
          if (cmd == 2) begin
            if (count != 0 || sector != 0) $fatal(1, "Invalid FLUSH");
            flushes <= flushes + 1;
            delay_count <= 9;
          end else begin
            if (cmd > 1 || count != 1 || sector >= 64'(Sectors))
              $fatal(1, "Bad stream command op=%0d sector=%0d", cmd, sector);
            if (cmd == 0) reads <= reads + 1;
            else writes <= writes + 1;
            stream_write <= cmd == 1;
            stream_addr <= Disk + 512 * int'(sector);
            remaining <= 64;
            stream_active <= 1;
          end
        end
        if (transfer) begin
          if (remaining == 1) begin
            stream_active <= 0;
            if (!fast_ack) delay_count <= 7;
          end else begin
            remaining <= remaining - 1;
            stream_addr <= stream_addr + 8;
          end
        end
        if ((stream_active || delay_count != 0) && (dma.awvalid || dma.arvalid || dma.wvalid))
          $fatal(1, "DMA before backend completion");
        if ((wvalid && (!stream_active || !stream_write)) ||
            (rready && (!stream_active || stream_write)))
          $fatal(1, "Invalid stream direction");
      end
    end

    always_ff @(posedge clk) begin
      if (put_len != 0) begin
        for (int i = 0; i < 8; i++) begin
          if (i < put_len) mem[put_addr+i] <= put_data[i*8+:8];
        end
      end
      if (wr && buffered) begin
        for (int i = 0; i < Bytes; i++) begin
          if (saved_mask[i]) mem[wa+i] <= saved_data[i*8+:8];
        end
      end
      if (wvalid && wready) begin
        for (int i = 0; i < 8; i++) mem[stream_addr+i] <= wdata[i*8+:8];
      end
    end

    // Guest operations are synchronous and use the native 64-bit MMIO lanes on both widths.
    task automatic put(input int addr, input int len, input logic [63:0] value);
      @(negedge clk);
      put_addr = addr;
      put_len = len;
      put_data = value;
      @(negedge clk);
      put_len = 0;
    endtask

    task automatic mmio(input logic [11:0] addr, input bit writing, input logic [31:0] data);
      logic [31:0] actual;
      @(negedge clk);
      req_valid = 1;
      req_addr = addr;
      req_write = writing;
      req_data = addr[2] ? {data, 32'd0} : {32'd0, data};
      req_mask = addr[2] ? 8'hf0 : 8'h0f;
      req_size = 2;
      @(negedge clk);
      req_valid = 0;
      while (!resp_valid) @(negedge clk);
      if (resp_err) $fatal(1, "MMIO error at %h", addr);
      actual = addr[2] ? resp_data[63:32] : resp_data[31:0];
      if (!writing && actual !== data)
        $fatal(1, "env=%0d MMIO %h expected=%h actual=%h", env, addr, data, actual);
    endtask

    task automatic reg_write(input logic [11:0] addr, input logic [31:0] value);
      mmio(addr, 1, value);
    endtask

    task automatic check_reg(input logic [11:0] addr, input logic [31:0] expected);
      mmio(addr, 0, expected);
    endtask

    int posted, ring_num;
    task automatic init_queue(input int qnum);
      put(Avail, 4, 0);
      put(Used, 4, 0);
      posted = 0;
      ring_num = qnum;
      reg_write('h030, 0);
      check_reg('h034, 256);
      check_reg('h044, 0);
      reg_write('h038, qnum);
      reg_write('h080, 32'(Base) + Desc);
      reg_write('h084, Base[63:32]);
      reg_write('h090, 32'(Base) + Avail);
      reg_write('h094, Base[63:32]);
      reg_write('h0a0, 32'(Base) + Used);
      reg_write('h0a4, Base[63:32]);
      reg_write('h044, 1);
      check_reg('h044, 1);
    endtask

    task automatic negotiate(input logic [31:0] f0, input logic [31:0] f1, input bit accept);
      reg_write('h070, 1);
      reg_write('h070, 3);
      reg_write('h024, 0);
      reg_write('h020, f0);
      reg_write('h024, 1);
      reg_write('h020, f1);
      reg_write('h070, 11);
      check_reg('h070, accept ? 11 : 3);
    endtask

    task automatic enable_device(input logic [31:0] f0, input logic [31:0] f1);
      reg_write('h070, 0);
      check_reg('h070, 0);
      check_reg('h060, 0);
      negotiate(f0, f1, 1);
      init_queue(8);
      reg_write('h070, 15);
      check_reg('h070, 15);
    endtask

    task automatic descriptor(input int idx, input int addr, input int len,
                              input logic [15:0] flags, input logic [15:0] next_idx);
      put(Desc + 16 * idx, 8, Base + 64'(addr));
      put(Desc + 16 * idx + 8, 8, {next_idx, flags, len});
    endtask

    task automatic header(input int op, input logic [63:0] lba, input logic [15:0] next_idx);
      put(Hdr, 8, {32'd0, op});
      put(Hdr + 8, 8, lba);
      descriptor(5, Hdr, 16, 1, next_idx);
      descriptor(4, Status, 1, 2, 0);
      put(Status - 1, 3, 'h7e_ff_9a);
    endtask

    task automatic submit(input int head);
      put(Avail + 4 + 2 * (posted % ring_num), 2, 64'(head));
      posted++;
      put(Avail + 2, 2, 64'(posted));
      reg_write('h050, 0);
    endtask

    task automatic check_used(input int number, input int head, input int status_ptr,
                              input int result, input int len);
      int entry;
      entry = Used + 4 + 8 * ((number - 1) % ring_num);
      if (load_bytes(entry, 8) !== {len, head} || int'(mem[status_ptr]) != result)
        $fatal(
            1,
            "env=%0d used #%0d expected=%0d/%0d/%0d got=%h/%h",
            env,
            number,
            head,
            len,
            result,
            load_bytes(
                entry, 8
            ),
            mem[status_ptr]
        );
      if (status_ptr == Status && {mem[Status+1], mem[Status-1]} != 16'h7e9a)
        $fatal(1, "Status write corrupted an adjacent byte");
    endtask

    task automatic finish_request(input int status_ptr, input int result, input int len);
      wait (irq);
      check_reg('h060, 1);
      if (load_bytes(Used, 4) != (64'(posted) << 16)) $fatal(1, "used.idx or flags mismatch");
      check_used(posted, 5, status_ptr, result, len);
      reg_write('h064, 2);
      if (!irq) $fatal(1, "ACK of unrelated IRQ cleared completion");
      reg_write('h064, 1);
      if (irq) $fatal(1, "IRQ stuck after ACK");
    endtask

    task automatic request(input int result, input int len);
      submit(5);
      finish_request(Status, result, len);
    endtask

    function automatic logic [7:0] pattern(input int i);
      return 8'(i * 47 + (i >> 4) + (i >> 9) + 7);
    endfunction

    function automatic int src(input int i);
      if (i < 3) return 'h203f + i;
      if (i < 524) return 'h2ffd + i - 3;
      return 'h37c9 + i - 524;
    endfunction

    function automatic int dst(input int i);
      if (i < 257) return 'h403e + i;
      if (i == 257) return 'h5067;
      return 'h5fff + i - 258;
    endfunction

    task automatic read_chain(input logic [63:0] lba);
      header(0, lba, 0);
      descriptor(0, dst(0), 257, 3, 7);
      descriptor(7, dst(257), 1, 3, 3);
      descriptor(3, dst(258), 1278, 3, 4);
    endtask

    task automatic write_chain(input logic [63:0] lba);
      header(1, lba, 0);
      descriptor(0, src(0), 3, 1, 7);
      descriptor(7, src(3), 521, 1, 3);
      descriptor(3, src(524), 1012, 1, 4);
    endtask

    task automatic check_framing();
      // Fragment the header, and append the status to the last writable segment.
      put(Hdr + 3, 8, 0);
      put(Hdr + 11, 8, 3);
      put('h7461, 1, 'hff);
      descriptor(5, Hdr + 3, 5, 1, 2);
      descriptor(2, Hdr + 8, 11, 1, 6);
      descriptor(6, 'h7261, 513, 2, 0);
      submit(5);
      finish_request('h7461, 0, 513);
      for (int i = 0; i < 512; i++) begin
        if (mem['h7261+i] !== pattern(512 + i)) $fatal(1, "Split header byte %0d", i);
      end

      // An aligned 16-byte header can start on the final word of a page.
      put('h7ff8, 8, 4);
      put('h8000, 8, 0);
      descriptor(5, 'h7ff8, 16, 1, 4);
      put(Status, 1, 'hff);
      request(0, 1);
    endtask

    task automatic check_read_errors();
      read_chain(2);
      if (Axi) begin
        // The first sector succeeds. An intermediate R beat fails in the second.
        fail_read = Disk + 3 * 512 + 2 * Bytes;
        request(1, 513);
        fail_read = -1;
        fail_write = dst(0) & ~(Bytes - 1);
        request(1, 1);
        fail_write = -1;
      end else begin
        inject_error = 1;
        request(1, 1);
        write_chain(2);
        request(1, 1);
        header(4, 0, 4);
        request(1, 1);
        inject_error = 0;
      end
    endtask

    task automatic check_bad_requests();
      put(Disk + (Sectors - 2) * 512, 1, 'h5a);
      write_chain(Capacity - 2);
      request(1, 1);
      if (mem[Disk+(Sectors-2)*512] != 'h5a) $fatal(1, "Partial out-of-bounds write");
      header(0, 0, 3);
      descriptor(3, 'h10000, 66048, 3, 4);
      request(1, 1);
      descriptor(3, 'h3000, 512, 1, 4);
      request(1, 1);
      header(0, 0, 4);
      request(0, 1);
    endtask

    task automatic check_quiet();
      if (rd || wr || buffered || dma.bvalid || b_pending || stream_active || delay_count != 0)
        $fatal(1, "Reset acknowledged with a pending transfer");
      repeat (30) begin
        @(posedge clk);
        if (dma.arvalid || dma.awvalid || dma.wvalid || cmd_valid || rready || wvalid || irq)
          $fatal(1, "Device not quiescent after reset");
      end
      if (load_bytes(Used + 2, 2) != 64'(posted - 1) || mem[Status] != 'hff)
        $fatal(1, "Cancelled transfer completed");
    endtask

    task automatic check_reset();
      // Stop the queue while a guest write burst is outstanding.
      read_chain(2);
      submit(5);
      wait (dma.wvalid && dma.awlen == 7);
      reg_write('h044, 0);
      check_reg('h044, 0);
      check_reg('h070, 15);
      check_quiet();
      init_queue(8);
      header(4, 0, 4);
      request(0, 1);

      // Reset the device while a backing sector read is in flight.
      read_chain(2);
      submit(5);
      if (Axi) wait (dma.arvalid && 64'(dma.araddr) >= Aperture);
      else wait (rready && rvalid);
      reg_write('h070, 0);
      check_reg('h070, 0);
      check_reg('h044, 0);
      check_reg('h060, 0);
      check_quiet();
      enable_device(Features, 1);
    endtask

    task automatic check_polling();
      // NO_INTERRUPT and two pending heads with one doorbell.
      put(Avail, 2, 1);
      header(4, 0, 4);
      put(Hdr + 32, 8, 99);
      put(Hdr + 40, 8, 0);
      descriptor(1, Hdr + 32, 16, 1, 2);
      descriptor(2, Status + 4, 1, 2, 0);
      put(Avail + 4, 4, 'h0001_0005);
      put(Avail + 2, 2, 2);
      posted = 2;
      reg_write('h050, 0);
      do @(negedge clk); while (load_bytes(Used + 2, 2) != 2);
      repeat (60) @(negedge clk);
      check_reg('h060, 0);
      if (irq) $fatal(1, "IRQ while suppressed");
      check_used(1, 5, Status, 0, 1);
      check_used(2, 1, Status + 4, 2, 1);
      put(Avail, 2, 0);

      // A cycle with no status descriptor must stop after at most QueueNum hops.
      descriptor(5, Hdr, 16, 1, 5);
      submit(5);
      wait (irq);
      check_reg('h070, 'h4f);
      check_reg('h060, 2);
      if (load_bytes(Used + 2, 2) != 2) $fatal(1, "Fabricated completion for cyclic chain");
      enable_device(Features & ~32'h200, 1);
    endtask

    function automatic int fragment_addr(input int i);
      return 'h8000 + 128 * i + 63 - (i % 8);
    endfunction

    function automatic int fragment_len(input int i);
      // Each set of 16 fragments covers 128 contiguous bytes in the sector.
      return i % 16 == 15 ? 8 : i % 16 + 1;
    endfunction

    task automatic check_max_segments();
      int offset, old_flushes;
      reg_write('h044, 0);
      init_queue(256);
      header(0, 2, 6);
      for (int i = 0; i < 64; i++) begin
        descriptor(6 + i, fragment_addr(i), fragment_len(i), 3, i == 63 ? 4 : 16'(7 + i));
      end
      request(0, 513);
      offset = 0;
      for (int i = 0; i < 64; i++) begin
        for (int j = 0; j < fragment_len(i); j++) begin
          if (mem[fragment_addr(i)+j] !== pattern(offset)) $fatal(1, "Scatter byte %0d", offset);
          offset++;
        end
      end
      // Split one more segment while keeping the aggregate length sector-aligned.
      descriptor(69, fragment_addr(63), 7, 3, 70);
      descriptor(70, fragment_addr(63) + 7, 1, 3, 4);
      request(1, 1);

      old_flushes = flushes;
      header(1, 15, 6);
      for (int i = 0; i < 64; i++) begin
        descriptor(6 + i, fragment_addr(i), fragment_len(i), 1, i == 63 ? 4 : 16'(7 + i));
      end
      request(Ro ? 1 : 0, 1);
      if (!Axi && flushes != old_flushes + 1) $fatal(1, "Missing write-through flush");
      if (!Ro) begin
        for (int i = 0; i < 512; i++) begin
          if (mem[Disk+15*512+i] !== pattern(i)) $fatal(1, "Gather byte %0d", i);
        end
      end
    endtask

    initial begin
      req_valid = 0;
      put_len = 0;
      done[env] = 0;
      inject_error = 0;
      fast_ack = 0;
      fail_read = -1;
      fail_write = -1;
      repeat (6) @(negedge clk);
      reset = 0;
      check_reg('h000, 'h74726976);
      check_reg('h004, 2);
      check_reg('h008, 2);
      check_reg('h00c, 'h52415054);
      reg_write('h014, 0);
      check_reg('h010, Features);
      reg_write('h014, 1);
      check_reg('h010, 3);
      reg_write('h014, 2);
      check_reg('h010, 0);
      check_reg('h0fc, 0);
      check_reg('h100, Capacity[31:0]);
      check_reg('h104, Capacity[63:32]);
      check_reg('h108, 65536);
      check_reg('h10c, 64);
      check_reg('h110, 0);
      check_reg('h114, 512);
      reg_write('h030, 1);
      check_reg('h034, 0);
      check_reg('h044, 0);
      reg_write('h030, 0);
      reg_write('h038, 7);
      reg_write('h044, 1);
      check_reg('h044, 0);
      negotiate(Features, 2, 0);
      reg_write('h070, 0);
      negotiate(Features | 'h1000, 3, 0);
      enable_device(Features, 3);

      for (int i = 0; i < 1536; i++) begin
        put(src(i), 1, 64'(pattern(i)));
        if (Ro) put(Disk + 2 * 512 + i, 1, 64'(pattern(i)));
      end
      write_chain(2);
      request(Ro ? 1 : 0, 1);
      if (!Axi && writes != 3) $fatal(1, "Expected three sector writes");
      for (int i = 0; i < 1536; i++) begin
        if (mem[Disk+1024+i] !== pattern(i))
          $fatal(1, "env=%0d OUT byte %0d=%h expected %h", env, i, mem[Disk+1024+i], pattern(i));
      end
      header(4, 0, 4);
      request(0, 1);
      if (!Axi && flushes != 1) $fatal(1, "Missing stream flush");

      // Guard all six ends of the unaligned IN segments. Re-enable callbacks mid-DMA.
      put(dst(0) - 1, 1, 'haa);
      put(dst(256) + 1, 1, 'hbb);
      put(dst(257) - 1, 1, 'hcc);
      put(dst(257) + 1, 1, 'hdd);
      put(dst(258) - 1, 1, 'hee);
      put(dst(1535) + 1, 1, 'hff);
      read_chain(2);
      fast_ack = 1;
      put(Avail, 2, 1);
      submit(5);
      wait (dma.awvalid);
      put(Avail, 2, 0);
      finish_request(Status, 0, 1537);
      fast_ack = 0;
      if (!Axi && reads != 3) $fatal(1, "Expected three sector reads");
      for (int i = 0; i < 1536; i++) begin
        if (mem[dst(i)] !== pattern(i))
          $fatal(1, "env=%0d IN byte %0d=%h expected %h", env, i, mem[dst(i)], pattern(i));
      end
      if (mem[dst(
              0
          )-1] != 'haa || mem[dst(
              256
          )+1] != 'hbb || mem[dst(
              257
          )-1] != 'hcc || mem[dst(
              257
          )+1] != 'hdd || mem[dst(
              258
          )-1] != 'hee || mem[dst(
              1535
          )+1] != 'hff)
        $fatal(1, "DMA overwrote a guard byte");

      header(8, 0, 3);
      descriptor(3, 'h701d, 20, 3, 4);
      for (int i = 0; i < 20; i++) put('h701d + i, 1, 'hff);
      request(0, 21);
      for (int i = 0; i < 20; i++) begin
        if (mem['h701d+i] !== (i < 12 ? Serial[95-i*8-:8] : 8'd0)) $fatal(1, "ID byte %0d", i);
      end
      read_chain(Capacity - 2);
      request(1, 1);
      read_chain('1);
      request(1, 1);
      header(1, 1, 3);
      descriptor(3, src(0), 511, 1, 4);
      request(1, 1);
      header('h10008, 0, 4);
      request(2, 1);

      check_framing();
      check_bad_requests();
      check_read_errors();
      check_reset();
      check_polling();
      check_max_segments();
      if (!consecutive_r || !consecutive_w) $fatal(1, "Missing consecutive AXI beats");
      if (stalls != 7 || !early_w || !full_write || (!Ro && !full_read))
        $fatal(1, "Missing AXI coverage");
      if (!Axi && stream_stalls != 7) $fatal(1, "Missing backend stalls");
      $display("PASS XLEN=%0d AXI=%b RO=%b", X, Axi, Ro);
      done[env] = 1;
    end
  end
endmodule
