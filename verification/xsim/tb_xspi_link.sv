`include "rapt_soc_if.svh"

// ---- tb_xspi_link ----
// Directed and randomized checks of rapt_axi_xspi against rapt_xspi_target, at
// several half periods and core/target clock ratios. A byte array behind the
// target is checked against a shadow model.
/* verilator lint_off DECLFILENAME */
// Signals settle after each rising edge, so the value at the falling edge is
// the value the next rising edge samples.
`define TB_XSPI_WAIT(ready) \
  @(negedge clock); \
  while (!(ready)) @(negedge clock); \
  @(posedge clock);

module tb_xspi_link_mem #(
    parameter int XLEN = `RAPT_XLEN
) (
    input logic clock,
    input logic reset,
    axi4_if.slave axi
);
  localparam int Bytes = XLEN / 8;
  logic [7:0] mem[int unsigned];
  logic [31:0] raddr, waddr;
  logic [7:0] rleft;
  logic [3:0] rid, wid;
  logic rbusy, wbusy, bpend;
  logic [3:0] stall_q = 4'b1001;
  logic vector_fault_fired, vector_write_error_q, vector_write_fault;
  int vector_attempts[4], vector_effects[4];
  int vector_write_attempts[4], vector_write_effects[4];

  function automatic logic [31:0] aligned(input logic [31:0] addr);
    return addr & ~32'(Bytes - 1);
  endfunction

  assign axi.arready = !rbusy;
  assign axi.awready = !wbusy && !bpend;
  assign axi.wready = wbusy && stall_q[1:0] != 2'b00;
  assign axi.bvalid = bpend;
  assign axi.bid = wid;
  assign vector_write_fault = $test$plusargs("XSPI_VECTOR_FAULT") &&
      $test$plusargs("XSPI_VECTOR_WRITE") && !$test$plusargs("XSPI_DROP_DECERR") &&
      waddr == 32'h10000448 && !vector_fault_fired;
  assign axi.bresp = vector_write_error_q ? ($test$plusargs("XSPI_SLVERR") ? 2'b10 : 2'b11)
      : waddr[31:28] == 4'hf ? 2'b10 : waddr[31:28] == 4'he ? 2'b11 : 2'b00;
  assign axi.rid = rid;
  assign axi.rresp = $test$plusargs("XSPI_VECTOR_FAULT") &&
      !$test$plusargs("XSPI_VECTOR_WRITE") && !$test$plusargs("XSPI_DROP_DECERR") &&
      raddr == 32'h10000448 && !vector_fault_fired
      ? ($test$plusargs("XSPI_SLVERR") ? 2'b10 : 2'b11) : raddr[31:28] == 4'hf ? 2'b10
      : raddr[31:28] == 4'he && !$test$plusargs("XSPI_DROP_DECERR") ? 2'b11 : 2'b00;
  assign axi.rlast = rleft == 0;
  assign axi.rvalid = rbusy;
  always_comb begin
    axi.rdata = '0;
    for (int i = 0; i < Bytes; i++) begin
      logic [31:0] a;
      a = aligned(raddr) + 32'(i);
      axi.rdata[8*i+:8] = mem.exists(a) ? mem[a] : 8'(a ^ (a >> 8));
    end
  end

  always_ff @(posedge clock) begin
    stall_q <= {stall_q[2:0], stall_q[3] ^ stall_q[2]};
    if (reset) begin
      rbusy <= 1'b0;
      wbusy <= 1'b0;
      bpend <= 1'b0;
      vector_fault_fired <= 1'b0;
      vector_write_error_q <= 1'b0;
      for (int i = 0; i < 4; i++) begin
        vector_attempts[i] <= 0;
        vector_effects[i] <= 0;
        vector_write_attempts[i] <= 0;
        vector_write_effects[i] <= 0;
      end
    end else begin
      if (axi.arvalid && axi.arready) begin
        raddr <= axi.araddr;
        rleft <= axi.arlen;
        rid <= axi.arid;
        rbusy <= 1'b1;
      end else if (rbusy && axi.rready) begin
        if ($test$plusargs(
                "XSPI_VECTOR_FAULT"
            ) && raddr >= 32'h10000440 && raddr < 32'h10000450) begin
          vector_attempts[(raddr-32'h10000440)>>2] <= vector_attempts[(raddr-32'h10000440)>>2] + 1;
          if (axi.rresp == 0)
            vector_effects[(raddr-32'h10000440)>>2] <= vector_effects[(raddr-32'h10000440)>>2] + 1;
          else vector_fault_fired <= 1'b1;
        end
        if (rleft == 0) rbusy <= 1'b0;
        else begin
          raddr <= raddr + 32'(Bytes);
          rleft <= rleft - 1'b1;
        end
      end
      if (axi.awvalid && axi.awready) begin
        waddr <= axi.awaddr;
        wid <= axi.awid;
        wbusy <= 1'b1;
      end else if (wbusy && axi.wvalid && axi.wready) begin
        if ($test$plusargs(
                "XSPI_VECTOR_FAULT"
            ) && $test$plusargs(
                "XSPI_VECTOR_WRITE"
            ) && waddr >= 32'h10000440 && waddr < 32'h10000450) begin
          vector_write_attempts[(waddr-32'h10000440)>>2] <=
              vector_write_attempts[(waddr-32'h10000440)>>2] + 1;
          if (vector_write_fault) begin
            vector_fault_fired <= 1'b1;
            vector_write_error_q <= 1'b1;
          end else
            vector_write_effects[(waddr-32'h10000440)>>2] <=
                vector_write_effects[(waddr-32'h10000440)>>2] + 1;
        end
        if (!vector_write_fault)
          for (int i = 0; i < Bytes; i++)
          if (axi.wstrb[i]) mem[aligned(waddr)+32'(i)] = axi.wdata[8*i+:8];
        waddr <= waddr + 32'(Bytes);
        if (axi.wlast) begin
          wbusy <= 1'b0;
          bpend <= 1'b1;
        end
      end else if (bpend && axi.bready) begin
        bpend <= 1'b0;
        vector_write_error_q <= 1'b0;
      end
    end
  end
endmodule

module tb_xspi_link;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam logic [31:0] CtrlAddr = 32'h0010_0800;
  localparam logic [31:0] SramCtrlAddr = CtrlAddr + 32'd4;
  localparam int CtrlShift = XLEN == 64 ? 32 : 0;
  logic checking_local = 1'b0;

  logic clock = 1'b0, target_clock = 1'b0, reset = 1'b1;
  realtime target_half = 5.0;
  always #5 clock = !clock;
  always #(target_half) target_clock = !target_clock;

  axi4_if #(.XLEN(XLEN)) host ();
  axi4_if #(.XLEN(XLEN)) board ();
  logic sclk, cs_n, master_oe, target_oe;
  rapt_pkg::sram_ctrl_t sram_ctrl;
  logic [7:0] master_dq, target_dq;
  wire [7:0] dq;
  assign dq = master_oe ? master_dq : (target_oe ? target_dq : 8'hzz);

  rapt_axi_xspi #(
      .XLEN(XLEN)
  ) u_master (
      .sram_ctrl_o(sram_ctrl),
      .clock,
      .reset,
      .axi(host),
      .sclk_o(sclk),
      .cs_n_o(cs_n),
      .dq_o(master_dq),
      .dq_oe_o(master_oe),
      .dq_i(dq)
  );
  rapt_xspi_target #(
      .XLEN(XLEN)
  ) u_target (
      .clock(target_clock),
      .reset,
      .sclk_i(sclk),
      .cs_n_i(cs_n),
      .dq_i(dq),
      .dq_o(target_dq),
      .dq_oe_o(target_oe),
      .status_poll_o(),
      .axi(board)
  );
  tb_xspi_link_mem #(
      .XLEN(XLEN)
  ) u_mem (
      .clock(target_clock),
      .reset,
      .axi(board)
  );

  logic [7:0] shadow[int unsigned];
  int checks = 0;

  always @(posedge clock)
    if (!reset) begin
      if (master_oe && target_oe) $fatal(1, "DQ driven from both ends");
      if (checking_local && (!cs_n || sclk || master_oe))
        $fatal(1, "Local SRAM control access reached the pins");
    end

  task automatic axi_write(input logic [31:0] addr, input int len, input logic [XLEN-1:0] data[$],
                           input logic [Bytes-1:0] strb[$], output logic [1:0] resp,
                           input int size = -1, input int response_stall = 0);
    host.awaddr = XLEN'(addr);
    host.awid = 4'h5;
    host.awlen = 8'(len);
    host.awsize = size < 0 ? 3'($clog2(Bytes)) : 3'(size);
    host.awburst = 2'b01;
    host.awcache = 4'h3;
    host.awvalid = 1'b1;
    `TB_XSPI_WAIT(host.awready)
    #1 host.awvalid = 1'b0;
    for (int b = 0; b <= len; b++) begin
      host.wdata = data[b];
      host.wstrb = strb[b];
      host.wlast = b == len;
      host.wvalid = 1'b1;
      `TB_XSPI_WAIT(host.wready)
      #1 host.wvalid = 1'b0;
    end
    host.bready = 1'b0;
    @(negedge clock);
    while (!host.bvalid) @(negedge clock);
    resp = host.bresp;
    if (host.bid != 4'h5) $fatal(1, "bid %h", host.bid);
    repeat (response_stall) begin
      @(negedge clock);
      if (!host.bvalid || host.bresp != resp || host.bid != 4'h5)
        $fatal(1, "Write response changed under backpressure");
    end
    host.bready = 1'b1;
    @(posedge clock);
    #1 host.bready = 1'b0;
  endtask

  task automatic axi_read(input logic [31:0] addr, input int len, output logic [XLEN-1:0] data[$],
                          output logic [1:0] resp, input int size = -1);
    data.delete();
    host.araddr = XLEN'(addr);
    host.arid = 4'ha;
    host.arlen = 8'(len);
    host.arsize = size < 0 ? 3'($clog2(Bytes)) : 3'(size);
    host.arburst = 2'b01;
    host.arcache = 4'h3;
    host.arvalid = 1'b1;
    `TB_XSPI_WAIT(host.arready)
    #1 host.arvalid = 1'b0;
    host.rready = 1'b1;
    for (int b = 0; b <= len; b++) begin
      @(negedge clock);
      while (!host.rvalid) @(negedge clock);
      data.push_back(host.rdata);
      resp = host.rresp;
      if (host.rid != 4'ha) $fatal(1, "rid %h", host.rid);
      if (host.rlast != (b == len)) $fatal(1, "rlast beat %0d of %0d", b, len);
      @(posedge clock);
    end
    #1 host.rready = 1'b0;
  endtask

  function automatic logic [7:0] expected(input logic [31:0] a);
    return shadow.exists(a) ? shadow[a] : 8'(a ^ (a >> 8));
  endfunction

  task automatic burst_round(input int rounds);
    for (int r = 0; r < rounds; r++) begin
      logic [31:0] addr;
      int len;
      logic [XLEN-1:0] wr[$], rd[$];
      logic [Bytes-1:0] st[$];
      logic [1:0] resp;
      addr = 32'h8000_0000 + (($urandom() % 4096) & ~32'(Bytes - 1));
      len = $urandom() % 16;
      wr.delete();
      st.delete();
      for (int b = 0; b <= len; b++) begin
        logic [XLEN-1:0] word;
        logic [Bytes-1:0] strb;
        word = XLEN'({$urandom(), $urandom()});
        strb = Bytes'($urandom());
        wr.push_back(word);
        st.push_back(strb);
        for (int i = 0; i < Bytes; i++) if (strb[i]) shadow[addr+32'(b*Bytes+i)] = word[8*i+:8];
      end
      axi_write(addr, len, wr, st, resp);
      if (resp != 2'b00) $fatal(1, "write resp %b", resp);
      axi_read(addr, len, rd, resp);
      if (resp != 2'b00) $fatal(1, "read resp %b", resp);
      for (int b = 0; b <= len; b++)
      for (int i = 0; i < Bytes; i++) begin
        logic [7:0] want;
        want = expected(addr + 32'(b * Bytes + i));
        if (rd[b][8*i+:8] !== want)
          $fatal(1, "addr %h beat %0d byte %0d got %h want %h", addr, b, i, rd[b][8*i+:8], want);
        checks++;
      end
    end
  endtask

  task automatic set_half_period(input int half);
    logic [XLEN-1:0] data[$], rd[$];
    logic [Bytes-1:0] strb[$];
    logic [1:0] resp;
    data.push_back(XLEN'(half));
    strb.push_back('1);
    axi_write(CtrlAddr, 0, data, strb, resp);
    if (resp != 2'b00) $fatal(1, "ctrl write resp %b", resp);
    axi_read(CtrlAddr, 0, rd, resp);
    if (rd[0] != XLEN'(half)) $fatal(1, "half period reads %0d, want %0d", rd[0], half);
  endtask

  task automatic check_sram_ctrl;
    logic [XLEN-1:0] rd[$], wr[$];
    logic [Bytes-1:0] st[$];
    logic [1:0] resp;
    checking_local = 1'b1;
    axi_read(SramCtrlAddr, 0, rd, resp, 2);
    if (resp != 0 || rd[0] != (XLEN'(rapt_pkg::SramCtrlReset) << CtrlShift))
      $fatal(1, "SRAM control reset read %h resp %b", rd[0], resp);
    // AW alone cannot change the flop, even with write data already on the bus.
    wr.push_back('1);
    st.push_back(Bytes'(4'hf) << (CtrlShift / 8));
    axi_write(SramCtrlAddr, 0, wr, st, resp, 2, 8);
    axi_read(SramCtrlAddr, 0, rd, resp, 2);
    if (resp != 0 || rd[0] != (XLEN'(16'h7fff) << CtrlShift) || sram_ctrl != 16'h7fff)
      $fatal(1, "SRAM control reserved bits/write/read %h", rd[0]);
    // Independent low/high-byte enables; upper bytes and reserved bit are ignored.
    wr[0] = XLEN'(16'h1234) << CtrlShift;
    st[0] = Bytes'(1) << (CtrlShift / 8);
    axi_write(SramCtrlAddr, 0, wr, st, resp, 2);
    if (sram_ctrl != 16'h7f34) $fatal(1, "SRAM control low byte strobe");
    st[0] = Bytes'(2) << (CtrlShift / 8);
    axi_write(SramCtrlAddr, 0, wr, st, resp, 2);
    if (sram_ctrl != 16'h1234) $fatal(1, "SRAM control high byte strobe");
    st[0] = Bytes'(12) << (CtrlShift / 8);
    wr[0] = '1;
    axi_write(SramCtrlAddr, 0, wr, st, resp, 2);
    if (sram_ctrl != 16'h1234) $fatal(1, "SRAM control upper byte strobe");
    st[0] = '1;
    axi_write(SramCtrlAddr, 0, wr, st, resp, 1);
    if (resp != 2'b10 || sram_ctrl != 16'h1234) $fatal(1, "SRAM control narrow write");
    axi_read(SramCtrlAddr, 0, rd, resp, 1);
    if (resp != 2'b10) $fatal(1, "SRAM control narrow read");
    axi_write(SramCtrlAddr + 1, 0, wr, st, resp, 0);
    if (resp != 2'b10 || sram_ctrl != 16'h1234) $fatal(1, "SRAM control unaligned write");
    axi_read(SramCtrlAddr + 1, 0, rd, resp, 0);
    if (resp != 2'b10) $fatal(1, "SRAM control unaligned read");
    wr.push_back('1);
    st.push_back('1);
    axi_write(SramCtrlAddr, 1, wr, st, resp, 2);
    if (resp != 2'b10 || sram_ctrl != 16'h1234) $fatal(1, "SRAM control burst write");
    axi_read(SramCtrlAddr, 1, rd, resp, 2);
    if (resp != 2'b10 || rd.size() != 2) $fatal(1, "SRAM control burst read");
    checking_local = 1'b0;
    $display("PASS: SRAM control local register XLEN=%0d", XLEN);
  endtask

  initial begin
    logic [XLEN-1:0] rd[$], wr[$];
    logic [Bytes-1:0] st[$];
    logic [1:0] resp;
    host.arvalid = 1'b0;
    host.awvalid = 1'b0;
    host.wvalid = 1'b0;
    host.rready = 1'b0;
    host.bready = 1'b0;
    repeat (10) @(posedge clock);
    #1 reset = 1'b0;
    repeat (10) @(posedge clock);
    #1;

    // Reset default, target at the core clock.
    axi_read(CtrlAddr, 0, rd, resp);
    if (rd[0] != XLEN'(4)) $fatal(1, "reset half period %0d", rd[0]);
    check_sram_ctrl();
    burst_round(40);

    // A rejected half period leaves the setting unchanged.
    wr.push_back(XLEN'(1));
    st.push_back('1);
    axi_write(CtrlAddr, 0, wr, st, resp);
    axi_read(CtrlAddr, 0, rd, resp);
    if (rd[0] != XLEN'(4)) $fatal(1, "half period took illegal value %0d", rd[0]);

    // Slower link, same clocks.
    set_half_period(9);
    burst_round(10);

    // The fastest link needs a target clock at least 4x the core clock.
    target_half = 1.25;
    repeat (20) @(posedge clock);
    #1;
    set_half_period(2);
    burst_round(60);
    set_half_period(3);
    burst_round(20);

    // Error response crosses the link.
    axi_read(32'hf000_0000, 1, rd, resp);
    if (resp != 2'b10) $fatal(1, "read error resp %b", resp);
    wr.delete();
    st.delete();
    wr.push_back('0);
    st.push_back('1);
    axi_write(32'hf000_0000, 0, wr, st, resp);
    if (resp != 2'b10) $fatal(1, "write error resp %b", resp);
    axi_read(32'he000_0000, 1, rd, resp);
    if (resp != 2'b11) $fatal(1, "read decode error resp %b", resp);
    axi_write(32'he000_0000, 0, wr, st, resp);
    if (resp != 2'b11) $fatal(1, "write decode error resp %b", resp);

    $display("PASS: xspi link XLEN=%0d, %0d bytes checked", XLEN, checks);
    $finish;
  end

  initial begin
    #40ms;
    $fatal(1, "timeout");
  end
endmodule
`undef TB_XSPI_WAIT
/* verilator lint_on DECLFILENAME */

// ---- tb_xspi_target_release ----
// The target must hold the final byte, then release DQ even if CS stays low
// and the host supplies more clocks. Observe only protocol pins and AXI.
module tb_xspi_target_release;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  logic clock = 0, reset = 1;
  always #5 clock = !clock;

  logic active = 0, valid = 0, write_byte = 0;
  logic [7:0] transmit = 0, received, host_dq, target_dq;
  logic done, sclk, cs_n, host_oe, target_oe;
  wire [7:0] dq = host_oe ? host_dq : (target_oe ? target_dq : 8'h00);
  axi4_if #(.XLEN(XLEN)) board ();

  rapt_xspi_byte host (
      .clock,
      .reset,
      .active_i(active),
      .valid_i(valid),
      .write_i(write_byte),
      .data_i(transmit),
      .half_period_i(4'd4),
      .data_o(received),
      .done_o(done),
      .sclk_o(sclk),
      .cs_n_o(cs_n),
      .dq_o(host_dq),
      .dq_oe_o(host_oe),
      .dq_i(dq)
  );
  rapt_xspi_target #(
      .XLEN(XLEN)
  ) target (
      .clock,
      .reset,
      .sclk_i(sclk),
      .cs_n_i(cs_n),
      .dq_i(dq),
      .dq_o(target_dq),
      .dq_oe_o(target_oe),
      .status_poll_o(),
      .axi(board)
  );

  int frame_number = 0, requested_beats = 0;
  int response_beat = 0, response_left = 0;
  int ar_count = 0, r_count = 0;
  int frames = 0, checked_bytes = 0, payload_errors = 0, release_errors = 0;
  bit require_release = 0;

  function automatic logic [XLEN-1:0] expected_word(input int frame, input int beat);
    return XLEN'(64'h91a2b3c4d5e6f708 ^ (64'h0101010101010101 * 64'(beat))
                 ^ (64'h1010101010101010 * 64'(frame)));
  endfunction

  assign board.arready = 1'b1;
  assign board.awready = 1'b0;
  assign board.wready = 1'b0;
  assign board.bvalid = 1'b0;
  assign board.bid = '0;
  assign board.bresp = '0;

  always @(posedge clock) begin
    if (reset) begin
      board.rvalid <= 1'b0;
      board.rdata <= '0;
      board.rid <= '0;
      board.rresp <= '0;
      board.rlast <= 1'b0;
      response_beat <= 0;
      response_left <= 0;
      ar_count <= 0;
      r_count <= 0;
    end else begin
      if (board.awvalid || board.wvalid) $fatal(1, "Read frame issued a write request");
      if (board.arvalid && board.arready) begin
        if (board.arlen !== 8'(requested_beats - 1) || board.arid !== 4'h3
            || board.arsize !== 3'($clog2(
                Bytes
            )) || board.arburst !== 2'b01 || board.araddr !== XLEN'(32'h20000000))
          $fatal(1, "Read header did not reach AXI unchanged");
        ar_count <= ar_count + 1;
        response_beat <= 0;
        response_left <= requested_beats - 1;
        board.rvalid <= 1'b1;
        board.rdata <= expected_word(frame_number, 0);
        board.rid <= board.arid;
        board.rresp <= 2'b00;
        board.rlast <= requested_beats == 1;
      end else if (board.rvalid && board.rready) begin
        r_count <= r_count + 1;
        if (response_left == 0) board.rvalid <= 1'b0;
        else begin
          response_beat <= response_beat + 1;
          response_left <= response_left - 1;
          board.rdata <= expected_word(frame_number, response_beat + 1);
          board.rlast <= response_left == 1;
        end
      end
    end
  end

  always @(negedge clock) begin
    if (!reset && host_oe && target_oe) $fatal(1, "Both link ends drive DQ");
    if (require_release && target_oe !== 1'b0) release_errors++;
  end

  task automatic tick;
    @(posedge clock);
    #1;
  endtask

  task automatic transfer(input bit writing, input logic [7:0] value, output logic [7:0] result);
    int budget;
    @(negedge clock);
    valid = 1;
    write_byte = writing;
    transmit = value;
    budget = 0;
    while (done !== 1'b1 && budget < 40) begin
      tick();
      budget++;
    end
    if (done !== 1'b1) $fatal(1, "Byte transfer timeout");
    result = received;
    tick();
  endtask

  task automatic read_frame(input int beats);
    logic [7:0] value;
    logic [XLEN-1:0] expected;
    int polls, before_ar, before_r, before_release;
    before_ar = ar_count;
    before_r = r_count;
    before_release = release_errors;
    frame_number++;
    requested_beats = beats;
    @(negedge clock);
    active = 1;
    transfer(1, 8'ha1, value);
    transfer(1, 8'h04, value);
    transfer(1, 8'h03, value);
    transfer(1, 8'(beats - 1), value);
    transfer(1, 8'(8 + $clog2(Bytes)), value);
    transfer(1, 8'h03, value);
    for (int lane = 0; lane < Bytes; lane++) transfer(1, 8'(64'h20000000 >> (8 * lane)), value);
    transfer(0, 8'h00, value);  // Turnaround byte precedes status polling.
    polls = 0;
    while (value[7] !== 1'b1 && polls < 16) begin
      transfer(0, 8'h00, value);
      polls++;
    end
    if (value !== 8'h80) $fatal(1, "Read status did not complete successfully");
    for (int beat = 0; beat < beats; beat++) begin
      expected = expected_word(frame_number, beat);
      for (int lane = 0; lane < Bytes; lane++) begin
        transfer(0, 8'h00, value);
        if (value !== expected[8*lane+:8]) payload_errors++;
        // This also covers the last byte: release must not truncate it.
        if (target_oe !== 1'b1) payload_errors++;
        checked_bytes++;
      end
    end
    @(negedge clock);
    valid = 0;
    // Allow the target's SCLK synchronizer to observe the last trailing edge.
    repeat (5) tick();
    if (cs_n !== 1'b0) $fatal(1, "Host ended CS before the release check");
    require_release = 1;
    repeat (12) tick();
    // Extra full byte clocks must not start a new word or re-enable DQ.
    repeat (2) transfer(0, 8'h00, value);
    @(negedge clock);
    valid = 0;
    repeat (5) tick();
    if (release_errors != before_release)
      $display("FAIL: target drives after requested payload frame=%0d LEN=%0d", frames, beats - 1);
    if (ar_count != before_ar + 1 || r_count != before_r + beats)
      $fatal(1, "Frame generated an unexpected AXI transaction count");
    @(negedge clock);
    active = 0;
    repeat (6) tick();
    require_release = 0;
    if (cs_n !== 1'b1 || target_oe !== 1'b0) $fatal(1, "Frame did not return to idle");
    frames++;
  endtask

  initial begin
    repeat (5) tick();
    @(negedge clock);
    reset = 0;
    repeat (6) tick();
    read_frame(1);  // LEN=0 must terminate after one complete word.
    read_frame(3);
    read_frame(1);  // A formerly buffered next word must not leak into this frame.
    read_frame(2);
    $display("TARGET_RELEASE XLEN=%0d frames=%0d bytes=%0d payload_errors=%0d release_errors=%0d",
             XLEN, frames, checked_bytes, payload_errors, release_errors);
    if (payload_errors != 0 || release_errors != 0)
      $fatal(1, "Target response length or last-byte contract failed");
    $display("PASS: xSPI target final byte and release, RV%0d LEN0/multibeat/CS-low clocks", XLEN);
    $finish;
  end

  initial begin
    #200000;
    $fatal(1, "Target release test timeout");
  end
endmodule
