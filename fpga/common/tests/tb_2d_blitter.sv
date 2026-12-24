`timescale 1ns / 1ps

module tb_2d_blitter;
  localparam int X = `RAPT_XLEN;
  localparam int Step = X / 8;
  localparam int BeatSize = $clog2(Step);
  localparam int Ring = 'h400;
  localparam int Fb = 'h4004;
  localparam int Src = 'h1003c;
  localparam int Hash = 'h18004;
  localparam int Bits = 'h19004;
  localparam int Notify = 'h10, LargeTile = 'h20, Update = 'h40, Premul = 'h80;

  logic clk, reset;
  initial begin
    clk = 0;
    forever #5 clk = ~clk;
  end

  axi4_if #(
      .XLEN(X),
      .DataW(X)
  ) dma ();
  logic valid, wr, resp, err, irq;
  logic [11:0] addr;
  logic [1:0] size;
  logic [63:0] wdata, rdata;
  logic [7:0] strb;
  rapt_2d_blitter #(
      .XLEN(X)
  ) dut (
      .clk(clk),
      .reset(reset),
      .req_valid_i(valid),
      .req_write_i(wr),
      .req_addr_i(addr),
      .req_size_i(size),
      .req_wdata_i(wdata),
      .req_wstrb_i(strb),
      .resp_valid_o(resp),
      .resp_rdata_o(rdata),
      .resp_err_o(err),
      .irq_o(irq),
      .dma(dma)
  );

  // AXI RAM with independent AW/W acceptance, R bubbles and delayed B.
  logic [31:0] mem[32768];
  logic host_wr, bad_read, bad_write, hold_w, hold_ar, hold_b;
  int host_addr;
  logic [31:0] host_data;
  logic [31:0] rand_q, seed;
  logic [63:0] window;
  logic rd_busy, aw_seen, w_seen, b_pending;
  int read_addr, beats_left, write_base, write_len, beat;
  int nread, nwrite, nfull, ndata_first, nstall, nbytes;
  wire [63:0] wd = 64'(dma.wdata);
  wire [7:0] ws = 8'(dma.wstrb);
  wire aw_fire = dma.awvalid && dma.awready;
  wire w_fire = dma.wvalid && dma.wready;
  wire [31:0] wa = aw_seen ? write_base : 32'(64'(dma.awaddr) - window);
  wire [31:0] wl = aw_seen ? write_len : 32'(dma.awlen);
  wire [31:0] wi = (wa + beat * Step) / 4;
  assign dma.arready = !rd_busy && rand_q[1] && !hold_ar;
  assign dma.rid = 1;
  assign dma.rlast = beats_left == 1;
  assign dma.rdata = X'({mem[read_addr/4+1], mem[read_addr/4]});
  assign dma.rresp = bad_read && !dma.rlast ? 2'b10 : 0;
  assign dma.awready = !aw_seen && !b_pending && rand_q[3] && rand_q[4];
  assign dma.wready = (aw_seen || dma.awvalid) && !w_seen && rand_q[6] && !hold_w;
  assign dma.bid = 1;
  assign dma.bresp = bad_write ? 2'b10 : 0;

  assert property (@(posedge clk) disable iff (reset)
      dma.awvalid && !dma.awready |=> dma.awvalid && $stable(
      {dma.awaddr, dma.awlen}
  ));
  assert property (@(posedge clk) disable iff (reset)
      dma.arvalid && !dma.arready |=> dma.arvalid && $stable(
      {dma.araddr, dma.arlen}
  ));
  assert property (@(posedge clk) disable iff (reset)
      dma.wvalid && !dma.wready |=> dma.wvalid && $stable(
      {dma.wdata, dma.wstrb, dma.wlast}
  ));

  task automatic check_burst(input logic [X-1:0] a, input logic [7:0] len, input logic [2:0] sz,
                             input logic [1:0] burst, input logic [3:0] cache, id);
    int span;
    span = int'(a[5:0]) + Step * (int'(len) + 1);
    if (64'(a) - window >= 'h20000 || (int'(a) % Step) != 0 || int'(sz) != BeatSize ||
        burst != 1 || cache != 2 || id != 1 || span > 64)
      $fatal(1, "Illegal AXI burst %h len=%d size=%d", a, len, sz);
  endtask

  always_ff @(posedge clk) begin
    if (reset) begin
      rand_q <= seed;
      dma.rvalid <= 0;
      dma.bvalid <= 0;
      rd_busy <= 0;
      aw_seen <= 0;
      w_seen <= 0;
      b_pending <= 0;
      beat <= 0;
      nread <= 0;
      nwrite <= 0;
      nfull <= 0;
      ndata_first <= 0;
      nstall <= 0;
      nbytes <= 0;
    end else begin
      rand_q <= {rand_q[30:0], rand_q[31] ^ rand_q[21] ^ rand_q[1] ^ rand_q[0]};
      if (host_wr) mem[host_addr/4] <= host_data;
      if ((dma.arvalid && !dma.arready) || (dma.awvalid && !dma.awready) ||
          (dma.wvalid && !dma.wready))
        nstall <= nstall + 1;
      if (dma.arvalid && dma.arready) begin
        check_burst(dma.araddr, dma.arlen, dma.arsize, dma.arburst, dma.arcache, dma.arid);
        nread <= nread + 1;
        rd_busy <= 1;
        read_addr <= int'(64'(dma.araddr) - window);
        beats_left <= 1 + int'(dma.arlen);
      end
      if (rd_busy && (!dma.rvalid || dma.rready)) dma.rvalid <= rand_q[7];
      if (dma.rvalid && dma.rready) begin
        nbytes <= nbytes + Step;
        read_addr <= read_addr + Step;
        beats_left <= beats_left - 1;
        if (dma.rlast) begin
          rd_busy <= 0;
          dma.rvalid <= 0;
        end
      end
      if (aw_fire) begin
        check_burst(dma.awaddr, dma.awlen, dma.awsize, dma.awburst, dma.awcache, dma.awid);
        write_base <= int'(64'(dma.awaddr) - window);
        write_len <= int'(dma.awlen);
        aw_seen <= 1;
        nwrite <= nwrite + 1;
        if ((int'(dma.awlen) + 1) * Step == 64) nfull <= nfull + 1;
      end
      if (w_fire) begin
        if (host_wr || dma.wlast != (wl == beat)) $fatal(1, "Bad WLAST or concurrent write");
        if (!(ws inside {8'h0f, 8'hf0, 8'hff})) $fatal(1, "Bad WSTRB %h", ws);
        if (!aw_seen && !aw_fire) ndata_first <= ndata_first + 1;
        if (ws[0]) mem[wi] <= wd[31:0];
        if (ws[4]) mem[wi+1] <= wd[63:32];
        nbytes <= nbytes + $countones(ws);
        beat <= beat + 1;
        if (dma.wlast) w_seen <= 1;
      end
      if ((aw_seen || aw_fire) && (w_seen || (w_fire && dma.wlast))) b_pending <= 1;
      if (b_pending && rand_q[10] && !hold_b) dma.bvalid <= 1;
      if (dma.bvalid && dma.bready) begin
        dma.bvalid <= 0;
        b_pending <= 0;
        aw_seen <= 0;
        w_seen <= 0;
        beat <= 0;
      end
    end
  end

  function automatic logic [31:0] peek(input int a);
    return mem[a/4];
  endfunction

  task automatic put(input int a, input logic [31:0] data);
    @(negedge clk);
    host_addr = a;
    host_data = data;
    host_wr = 1;
    @(negedge clk);
    host_wr = 0;
  endtask

  task automatic mmio(input bit write, input logic [11:0] a, input logic [31:0] d,
                      output logic [31:0] v);
    @(negedge clk);
    addr = a;
    wr = write;
    wdata = a[2] ? {d, 32'd0} : {32'd0, d};
    strb = a[2] ? 8'hf0 : 8'h0f;
    valid = 1;
    @(negedge clk);
    valid = 0;
    while (!resp) @(negedge clk);
    if (err) $fatal(1, "MMIO error at %h", a);
    v = a[2] ? rdata[63:32] : rdata[31:0];
  endtask

  task automatic reg_write(input logic [11:0] a, input logic [31:0] d);
    logic [31:0] unused_result;
    mmio(1, a, d, unused_result);
  endtask

  task automatic check_reg(input logic [11:0] a, input logic [31:0] want);
    logic [31:0] v;
    mmio(0, a, 0, v);
    if (v !== want) $fatal(1, "Reg %h expected %h got %h", a, want, v);
  endtask

  int producer, entries;
  task automatic setup_ring(input int length);
    reg_write('h00c, 4);
    check_reg('h00c, 0);
    check_reg('h010, 0);
    check_reg('h024, 0);
    check_reg('h028, 0);
    check_reg('h040, 0);
    entries = length;
    producer = 0;
    reg_write('h018, window[31:0] + Ring);
    reg_write('h01c, window[63:32]);
    reg_write('h020, length);
    reg_write('h00c, 3);
  endtask

  task automatic put_address(input int p, offset);
    logic [63:0] physical;
    physical = window + 64'(offset);
    put(p, physical[31:0]);
    put(p + 4, physical[63:32]);
  endtask

  task automatic queue_cmd(input int op, flags, sf, df, w, h, alpha, dst, src, aux, dp, sp, color);
    int p;
    p = Ring + (producer % entries) * 64;
    producer++;
    put(p, op | flags | (sf << 8) | (df << 12) | (w << 16));
    put(p + 4, h | (alpha << 16));
    put_address(p + 8, dst);
    put_address(p + 16, src);
    put_address(p + 24, aux);
    put(p + 32, dp);
    put(p + 36, sp);
    put(p + 40, color);
    put(p + 44, 0);
    put(p + 48, 'hba00_0000 | producer);
    for (int i = 52; i < 64; i += 4) put(p + i, 0);
  endtask

  task automatic run_queue(input bit notify);
    logic [31:0] head, status;
    reg_write('h028, producer);
    do begin
      mmio(0, 'h010, 0, status);
      if (status[1]) $fatal(1, "Unexpected command error %h", status);
      mmio(0, 'h024, 0, head);
    end while (head != producer);
    check_reg('h02c, 'hba00_0000 | producer);
    check_reg('h010, 0);
    check_reg('h014, notify ? 3 : 2);
    if (!irq) $fatal(1, "Missing IRQ");
    reg_write('h014, 2);
    if (irq != notify) $fatal(1, "Bad W1C");
    reg_write('h014, 1);
    if (irq) $fatal(1, "Stuck IRQ");
  endtask

  task automatic test_fill;
    int nr, nf;
    logic [31:0] v;
    nr = nread;
    nf = nfull;
    for (int k = -1; k < 130; k++) put(Fb + 4 * k, 'hcafed00d);
    queue_cmd(1, Notify, 0, 3, 39, 3, 255, Fb, 0, 0, 172, 0, 'h1122_3344);
    run_queue(1);
    if (nread != nr + 1 || nf == nfull) $fatal(1, "Fill read payload or missed full burst");
    for (int k = -1; k < 130; k++) begin
      v = k >= 0 && k < 129 && k % 43 < 39 ? 'h1122_3344 : 'hcafed00d;
      if (peek(Fb + 4 * k) !== v) $fatal(1, "Fill mismatch at %d", k);
    end
  endtask

  function automatic logic [31:0] pattern(input int k);
    return 32'h3e29_0873 + k * 32'h5b15_172d;
  endfunction

  // Compute expectations from the original image, independent of DMA direction.
  task automatic test_copy(input int dst, src, dp, sp, width, height);
    int rel, original;
    for (int k = 0; k < 560; k++) put(Fb + k * 4, pattern(k));
    queue_cmd(2, 0, 0, 0, width, height, 0, Fb + dst * 4, Fb + src * 4, 0, dp * 4, sp * 4, 0);
    run_queue(0);
    for (int k = 0; k < 560; k++) begin
      rel = k - dst;
      original = k;
      if (rel >= 0 && rel / dp < height && rel % dp < width)
        original = src + (rel / dp) * sp + rel % dp;
      if (peek(Fb + k * 4) !== pattern(original))
        $fatal(
            1,
            "Copy %d <- %d at %d expected %h got %h",
            dst,
            src,
            k,
            pattern(
                original
            ),
            peek(
                Fb + k * 4
            )
        );
    end
  endtask

  function automatic logic [31:0] pack_pixel(input logic [31:0] p, input int fmt);
    case (fmt)
      1: return {p[31:24], p[7:0], p[15:8], p[23:16]};
      2: return {p[7:0], p[15:8], p[23:16], p[31:24]};
      3: return {p[23:0], p[31:24]};
      default: return p;
    endcase
  endfunction

  function automatic logic [7:0] clamp(input int v);
    if (v < 0) return 0;
    if (v > 255) return 255;
    return 8'(v);
  endfunction

  function automatic logic [31:0] yuv_pixel(input logic [31:0] pair, input int k);
    int c, d, e;
    c = (k % 2 == 0 ? int'(pair[7:0]) : int'(pair[23:16])) - 16;
    d = int'(pair[15:8]) - 128;
    e = int'(pair[31:24]) - 128;
    return {
      8'hff,
      clamp((298 * c + 409 * e + 128) >>> 8),
      clamp((298 * c - 100 * d - 208 * e + 128) >>> 8),
      clamp((298 * c + 516 * d + 128) >>> 8)
    };
  endfunction

  function automatic logic [31:0] over(input logic [31:0] s, d, input int alpha, input bit pre);
    int a, m, value;
    logic [31:0] result;
    a = int'(s[31:24]) * alpha / 255;
    m = pre ? alpha : a;
    for (int j = 0; j < 3; j++) begin
      value = int'(s[j*8+:8]) * m + int'(d[j*8+:8]) * (255 - a);
      result[j*8+:8] = clamp(value / 255);
    end
    result[31:24] = 8'(a + int'(d[31:24]) * (255 - a) / 255);
    return result;
  endfunction

  task automatic test_expand(input int dst, src);
    int rel, i;
    logic [31:0] want;
    for (int k = 0; k < 256; k++) put(Fb + 4 * k, pattern(k));
    queue_cmd(2, 0, 4, 0, 47, 4, 255, Fb + 4 * dst, Fb + 4 * src, 0, 204, 100, 0);
    run_queue(0);
    for (int k = 0; k < 256; k++) begin
      rel = k - dst;
      i = rel % 51;
      want = pattern(k);
      if (rel >= 0 && rel / 51 < 4 && i < 47)
        want = yuv_pixel(pattern(src + (rel / 51) * 25 + i / 2), i);
      if (peek(Fb + 4 * k) !== want) $fatal(1, "Overlapping YUYV expansion at %d", k);
    end
  endtask

  task automatic test_pixel(input int op, sf, df, alpha, input bit pre);
    logic [31:0] s, d, want;
    int nr, writes_before;
    nr = nread;
    writes_before = nwrite;
    for (int row = 0; row < 2; row++) begin
      for (int i = 0; i < 39; i++) begin
        s = pattern(row * 41 + i);
        d = pattern(row * 41 + i + 120);
        if (sf == 4) begin
          if (i < 20) put(Src + row * 84 + i * 4, s);
        end else put(Src + row * 164 + i * 4, pack_pixel(s, sf));
        put(Fb + row * 172 + i * 4, pack_pixel(d, df));
      end
    end
    queue_cmd(op, pre ? Premul : 0, sf, df, 39, 2, alpha, Fb, Src, 0, 172, sf == 4 ? 84 : 164, 0);
    run_queue(0);
    if ((op == 2 || (sf == 4 && alpha == 255)) && nread != nr + 1 + (nwrite - writes_before))
      $fatal(1, "Unexpected destination read");
    for (int row = 0; row < 2; row++) begin
      for (int i = 0; i < 39; i++) begin
        s = sf == 4 ? yuv_pixel(pattern(row * 41 + i / 2), i) : pattern(row * 41 + i);
        d = pattern(row * 41 + i + 120);
        want = pack_pixel(op == 2 ? s : over(s, d, alpha, pre), df);
        if (peek(Fb + row * 172 + i * 4) !== want)
          $fatal(
              1,
              "Pixel %d -> %d at %d,%d expected %h got %h",
              sf,
              df,
              i,
              row,
              want,
              peek(
                  Fb + row * 172 + i * 4
              )
          );
      end
    end
  endtask

  // Independent byte-wise reflected IEEE CRC, excluding row padding.
  function automatic logic [31:0] tile_crc(input int x, y, side, w, h, pitch);
    logic [31:0] crc, p;
    crc = '1;
    for (int j = y; j < y + side && j < h; j++) begin
      for (int i = x; i < x + side && i < w; i++) begin
        p = peek(Fb + j * pitch + i * 4);
        for (int b = 0; b < 4; b++) begin
          crc ^= 32'(p[b*8+:8]);
          for (int k = 0; k < 8; k++) crc = (crc >> 1) ^ (crc[0] ? 'hedb8_8320 : 0);
        end
      end
    end
    return ~crc;
  endfunction

  task automatic test_tiles(input int side, w, h);
    int nx, ny, pitch, nt, edit, flags, n;
    logic [31:0] old, want;
    nx = (w + side - 1) / side;
    ny = (h + side - 1) / side;
    nt = nx * ny;
    pitch = (w + 2) * 4;
    flags = side == 64 ? LargeTile : 0;
    edit = Fb + (h - 1) * pitch + (w - 1) * 4;
    for (int i = 0; i < (w + 2) * h; i++) put(Fb + i * 4, pattern(i));
    for (int i = 0; i < nt; i++) put(Hash + i * 4, 0);
    put(Hash - 4, 'hface_cafe);
    put(Hash + nt * 4, 'hfeed_beef);
    put(Bits - 4, 'habba_1234);
    old = 0;
    // Initial, clean, edited (no update), same edit (update), clean.
    for (int pass = 0; pass < 5; pass++) begin
      if (pass == 2) begin
        old = peek(Hash + (nt - 1) * 4);
        put(edit, peek(edit) ^ 32'h0100_0000);
      end
      for (int i = 0; i < (nt + 31) / 32; i++) put(Bits + i * 4, '1);
      queue_cmd(4, flags | (pass == 2 ? 0 : Update), 0, 0, w, h, 0, Fb, Hash, Bits, pitch, 0, 0);
      run_queue(0);
      n = pass == 0 ? nt : (pass == 2 || pass == 3) ? 1 : 0;
      check_reg('h030, n);
      for (int i = 0; i < (nt + 31) / 32; i++) begin
        want = 0;
        for (int j = 0; j < 32; j++) begin
          if (i * 32 + j < nt && (pass == 0 || (n == 1 && i * 32 + j == nt - 1))) want[j] = 1;
        end
        if (peek(Bits + i * 4) !== want) $fatal(1, "Bitmap pass %d word %d", pass, i);
      end
      for (int i = 0; i < nt; i++) begin
        want = tile_crc((i % nx) * side, (i / nx) * side, side, w, h, pitch);
        if (pass == 2 && i == nt - 1) want = old;
        if (peek(Hash + i * 4) !== want) $fatal(1, "CRC pass %d tile %d", pass, i);
      end
      if (peek(
              Hash - 4
          ) != 'hface_cafe || peek(
              Hash + nt * 4
          ) != 'hfeed_beef || peek(
              Bits - 4
          ) != 'habba_1234)
        $fatal(1, "Metadata overwrite");
    end
  endtask

  task automatic expect_error(input int code);
    logic [31:0] status;
    reg_write('h028, producer);
    do mmio(0, 'h010, 0, status); while (!status[1]);
    if (status[15:0] != 16'((code << 8) | 2)) $fatal(1, "Error code %h want %d", status, code);
    check_reg('h024, 0);
    check_reg('h014, 4);
    if (!irq) $fatal(1, "Missing fault IRQ");
    reg_write('h014, 4);
    if (irq) $fatal(1, "Fault IRQ didn't clear");
  endtask

  task automatic reset_stalled(input int channel);
    int nr, nw;
    setup_ring(1);
    queue_cmd(1, Notify, 0, 0, 48, 2, 0, Fb - 4, 0, 0, 192, 0, 'h4567_89ab);
    nr = nread;
    nw = nwrite;
    hold_ar = channel == 0;
    hold_w = channel == 1;
    hold_b = channel == 2;
    reg_write('h028, 1);
    case (channel)
      0: while (!dma.arvalid) @(negedge clk);
      1: while (!dma.wvalid) @(negedge clk);
      default: while (!dma.bready) @(negedge clk);
    endcase
    // Keep the slave stalled beyond the reset request. No premature ACK.
    addr = 'h00c;
    wr = 1;
    strb = 'hf0;
    wdata = 64'd4 << 32;
    valid = 1;
    @(negedge clk);
    valid = 0;
    repeat (5) begin
      if (resp) $fatal(1, "Reset returned during AXI stall");
      @(negedge clk);
    end
    hold_ar = 0;
    hold_w = 0;
    hold_b = 0;
    while (!resp) @(negedge clk);
    if (rd_busy || b_pending || aw_seen || w_seen || nread != nr + 1 ||
        nwrite != nw + (channel == 0 ? 0 : 1))
      $fatal(1, "Reset drain failed");
    if (channel != 0 && peek(Fb - 4 + 60) != 'h4567_89ab) $fatal(1, "Lost final W beat");
    check_reg('h024, 0);
    check_reg('h014, 0);
    check_reg('h020, 0);
    check_reg('h038, 0);
  endtask

  initial begin
    #50_000_000;
    $fatal(1, "Blitter watchdog");
  end

  initial begin
    logic [31:0] v;
    if (!$value$plusargs("seed=%h", seed) || seed == 0) seed = 32'h1432_a9bf;
    // On RV64 the image crosses a carry into the high address word.
    window = X == 64 ? 64'h0001_0320_ffff_bfc0 : 0;
    reset = 1;
    valid = 0;
    wr = 0;
    size = 2;
    host_wr = 0;
    hold_ar = 0;
    hold_w = 0;
    hold_b = 0;
    bad_read = 0;
    bad_write = 0;
    repeat (5) @(negedge clk);
    reset = 0;
    check_reg(0, 'h5242_4c54);
    check_reg(4, 'h0001_0000);
    check_reg(8, (X << 24) | 'h03401e);
    setup_ring(4);
    size = 1;
    reg_write('h00c, 0);
    size = 2;
    check_reg('h00c, 3);
    test_fill();
    test_copy(1, 0, 64, 64, 53, 5);
    test_copy(0, 1, 64, 64, 53, 5);
    test_copy(64, 0, 64, 64, 51, 6);
    test_copy(0, 64, 64, 64, 51, 6);
    test_copy(73, 5, 48, 80, 45, 6);
    test_copy(5, 73, 80, 48, 45, 6);
    test_copy(0, 0, 64, 64, 1, 1);
    for (int sf = 0; sf < 5; sf++) begin
      for (int df = 0; df < 4; df++) begin
        test_pixel(2, sf, df, 255, 0);
        test_pixel(3, sf, df, 173, 0);
        test_pixel(3, sf, df, 219, 1);
      end
    end
    test_expand(0, 0);
    test_expand(0, 11);
    test_expand(0, 16);
    test_expand(0, 52);
    test_expand(5, 0);
    test_pixel(3, 4, 0, 255, 0);
    test_pixel(3, 2, 1, 0, 0);
    test_tiles(32, 67, 65);
    test_tiles(64, 67, 65);
    test_tiles(32, 1025, 1);
    check_reg('h040, nbytes);
    check_reg('h044, 0);
    mmio(0, 'h038, 0, v);
    if (v == 0 || nstall == 0 || ndata_first == 0) $fatal(1, "No stalls/cycles/W before AW");
    $display("Pixels, tiles and %0d commands passed in %0d busy cycles (%0d bytes)", producer, v,
             nbytes);

    // A full ring, multiple wrapped slots, and masked pending interrupts.
    setup_ring(2);
    repeat (3) begin
      queue_cmd(0, Notify, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
      queue_cmd(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
      run_queue(1);
    end
    setup_ring(1);
    reg_write('h00c, 1);
    queue_cmd(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    reg_write('h028, 1);
    do mmio(0, 'h024, 0, v); while (v == 0);
    if (irq) $fatal(1, "IRQ despite mask");
    reg_write('h00c, 3);
    if (!irq) $fatal(1, "Lost masked event");
    reg_write('h014, 2);
    queue_cmd(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    run_queue(0);

    for (int channel = 0; channel < 3; channel++) reset_stalled(channel);
    setup_ring(3);
    producer = 1;
    expect_error(1);
    setup_ring(1);
    producer = 2;
    expect_error(1);
    for (int code = 2; code <= 7; code++) begin
      setup_ring(4);
      queue_cmd(code == 2 ? 15 : 1, 0, 0, code == 4 ? 4 : 0, code == 3 ? 0 : 17, 2, 0,
                code == 5 ? Fb + 1 : Fb, 0, 0, 80, 0, 1234);
      bad_read = code == 6;
      bad_write = code == 7;
      expect_error(code);
      bad_read = 0;
      bad_write = 0;
    end
    if (X == 32) begin
      setup_ring(1);
      queue_cmd(1, 0, 0, 0, 1, 1, 0, Fb, 0, 0, 0, 0, 0);
      put(Ring + 12, 1);
      expect_error(5);
    end
    window = 0;
    setup_ring(256);
    test_fill();
    $display("PASS tb_2d_blitter XLEN=%0d reads=%0d writes=%0d stalls=%0d W-before-AW=%0d", X,
             nread, nwrite, nstall, ndata_first);
    $finish;
  end
endmodule
