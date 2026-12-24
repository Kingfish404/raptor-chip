`include "rapt.svh"
`include "rapt_soc_if.svh"

// Keep each memory transaction within the probed line. A stalled DMA reader
// must not retain ownership of the link and prevent CPU or device MMIO.
// Dirty probe responses transfer ownership into a one-line buffer. This lets
// L2 issue its own victim probes while those words subsequently drain via A/B.
module rapt_io_coherent_dma #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int NHARTS = 1,
    parameter bit WriteBack = 1,
    parameter logic [63:0] RamBase = 64'h8000_0000,
    parameter logic [63:0] RamBytes = rapt_pkg::PmemBytes
) (
    input logic clock,
    input logic reset,
    input rapt_pkg::io_dma_req_t dma_i,
    output rapt_pkg::io_dma_rsp_t dma_o,
    input logic block_i,
    output logic idle_o,
    output logic waiting_o,
    input logic start_allowed_i,
    output logic hold_o,
    output logic draining_o,
    input logic drained_i,
    output logic owns_link_o,
    output logic [NHARTS-1:0] probe_valid_o,
    input logic [NHARTS-1:0] probe_ready_i,
    output logic [XLEN-1:0] probe_addr_o,
    input logic release_valid_i,
    input logic [XLEN-1:0] release_addr_i,
    input logic [XLEN-1:0] release_data_i,
    output logic release_ready_o,
    output logic writeback_error_o,
    output logic rd_cacheable_o,
    mem_link_if.master mem
);
  localparam int Bytes = XLEN / 8;
  localparam int ByteBits = $clog2(Bytes);
  localparam int LineBits = $clog2(`RAPT_CACHE_LINE_BYTES);
  localparam int Words = 1 << (LineBits - ByteBits);
  localparam bit PackLine = XLEN == 64 && `RAPT_MEM_DATA_W == 128 && LineBits == 6
      && rapt_pkg::L2LinkConfig.cache && rapt_pkg::L2LinkConfig.store_writeback
      && rapt_pkg::L2LinkConfig.line_offset == 6 && !rapt_pkg::L2LinkConfig.inclusive;
  typedef logic [LineBits-ByteBits-1:0] word_t;
  typedef enum logic [3:0] {
    Idle,
    Drain,
    Probe,
    Flush,
    FlushB,
    Access,
    ReadR,
    ReadNext,
    WriteB,
    Reject,
    ReadDrain
  } state_t;
  state_t state_q;

  typedef struct packed {
    logic [XLEN-1:0] addr;
    logic [11:0] step, mask;
    logic [7:0] left;
    logic [3:0] id;
    logic bad;
  } burst_t;

  function automatic burst_t descriptor(input rapt_pkg::axi_addr_t a);
    burst_t d;
    logic [12:0] span, base, last_byte;
    logic [11:0] first_byte;
    logic [63:0] first_addr, last_addr;
    d.addr = a.addr;
    d.id = a.id;
    d.left = a.len;
    d.step = 12'd1 << a.size;
    span = (13'(a.len) + 1'b1) << a.size;
    base = {1'b0, a.addr[11:0]} & ~(13'(d.step) - 1'b1);
    first_byte = a.addr[11:0];
    case (a.burst)
      2'b00: begin
        d.mask = '0;
        last_byte = base + 13'(d.step) - 1'b1;
      end
      2'b10: begin
        d.mask = 12'(span - 1'b1);
        first_byte &= ~d.mask;
        last_byte = {1'b0, first_byte} + span - 1'b1;
      end
      default: begin
        d.mask = '1;
        last_byte = base + span - 1'b1;
      end
    endcase
    first_addr = 64'({a.addr[XLEN-1:12], first_byte});
    last_addr = 64'({a.addr[XLEN-1:12], last_byte[11:0]});
    d.bad = RamBytes == 0 || a.size > 3'(ByteBits) || a.burst == 2'b11 || last_byte[12]
        || (a.burst == 2'b00 && a.len > 15)
        || (a.burst == 2'b10 && (!(a.len inside {8'd1, 8'd3, 8'd7, 8'd15})
            || base[11:0] != a.addr[11:0]))
        || first_addr < RamBase || last_addr > RamBase + RamBytes - 1'b1;
    return d;
  endfunction

  function automatic logic [11:0] next_offset(input burst_t d);
    logic [11:0] aligned, advanced;
    aligned = d.addr[11:0] & ~(d.step - 1'b1);
    advanced = aligned + d.step;
    return (d.addr[11:0] & ~d.mask) | (advanced & d.mask);
  endfunction

  burst_t rd_q, wr_q;
  logic rd_pending_q, wr_pending_q, prefer_write_q;
  logic write_q, bad_q, wr_error_q, rvalid_q, bvalid_q, rlast_q;
  logic [1:0] rresp_q, bresp_q;
  logic [XLEN-1:0] addr_q, wdata_q, rdata_q;
  logic [Bytes-1:0] wstrb_q;
  logic [NHARTS-1:0] pending_q;
  logic line_q, line_ready, line_bad;
  logic [`RAPT_MEM_DATA_W-1:0] line_data;
  logic [`RAPT_MEM_DATA_W/8-1:0] line_strb;
  wire rd_offer = rd_pending_q && !rvalid_q;
  wire wr_offer = wr_pending_q && (line_q ? line_ready : dma_i.wvalid);
  wire pick_write = wr_offer && (!rd_offer || prefer_write_q);
  wire pick = state_q == Idle && (start_allowed_i || writeback_error_o) && !reset;
  wire start = pick && (rd_offer || wr_offer);
  wire read_space = !rvalid_q || dma_i.rready;
  wire done = (state_q == ReadR && mem.rd_rsp_valid && read_space)
      || (state_q == WriteB && mem.wr_rsp_valid)
      || state_q == Reject;
  wire failed = state_q == Reject || (write_q ? mem.wr_rsp_error : mem.rd_rsp_error);
  wire [11:0] wr_next_off = next_offset(wr_q);
  // A FIXED or short WRAP burst cannot leave its line. Otherwise a
  // carry out of the aligned beat offset changes the probe address.
  function automatic logic stays_in_line(input burst_t d);
    logic [LineBits-1:0] last_byte;
    last_byte = d.addr[LineBits-1:0] | (LineBits'(d.step) - 1'b1);
    return !d.mask[LineBits] || !(&last_byte);
  endfunction
  wire wr_same_line = stays_in_line(wr_q);
  wire rd_same_line = stays_in_line(rd_q);
  wire wr_fast_ok = (state_q == WriteB) && write_q && mem.wr_rsp_valid && !mem.wr_rsp_error
      && !line_q && !bad_q && !wr_q.bad && !writeback_error_o
      && (wr_q.left != 8'd0) && wr_same_line && !reset;
  wire wr_fast_fire = wr_fast_ok && dma_i.wvalid
      && (dma_i.wlast == (wr_q.left == 8'd1));
  wire rd_fast_ok = (state_q == ReadR) && !write_q && mem.rd_rsp_valid && !mem.rd_rsp_error
      && !bad_q && !rd_q.bad && !writeback_error_o
      && (rd_q.left != 8'd0) && rd_same_line && !reset;

  assign waiting_o = rd_offer || wr_offer;
  assign idle_o = state_q == Idle && !rd_pending_q && !wr_pending_q && !rvalid_q && !bvalid_q;
  assign dma_o.arready = !reset && !block_i && !rd_pending_q && !rvalid_q;
  assign dma_o.awready = !reset && !block_i && !wr_pending_q && !bvalid_q;
  assign dma_o.wready = line_q ? !line_ready && !reset
      : (pick && wr_pending_q && (!rd_offer || prefer_write_q)) || wr_fast_fire;
  assign dma_o.rvalid = rvalid_q;
  assign dma_o.rlast = rlast_q;
  assign dma_o.rdata = rdata_q;
  assign dma_o.rresp = rresp_q;
  assign dma_o.rid = rd_q.id;
  assign dma_o.bvalid = bvalid_q;
  assign dma_o.bid = wr_q.id;
  assign dma_o.bresp = bresp_q;

  wire servicing = state_q != Idle && state_q != Reject;
  assign hold_o = servicing || writeback_error_o;
  assign draining_o = state_q == Drain;
  assign owns_link_o = hold_o && !draining_o;
  assign probe_valid_o = state_q == Probe ? pending_q : '0;
  assign probe_addr_o = {addr_q[XLEN-1:LineBits], {LineBits{1'b0}}};
  assign release_ready_o = WriteBack && state_q == Probe;

  // Collect exactly one aligned INCR line before requesting ownership. A
  // stalled W channel cannot hold the harts or interrupt a partially issued
  // L2 burst. Preserve sparse strobes so L2 can fetch any uncovered bytes.
  if (PackLine) begin : g_line
    logic [3:0] count_q;
    logic [511:0] data_q;
    logic [63:0] strb_q;
    assign line_ready = count_q[3];
    assign line_data = data_q[addr_q[5:4]*128+:128];
    assign line_strb = strb_q[addr_q[5:4]*16+:16];
    always_ff @(posedge clock) begin
      if (reset || (done && write_q)) line_q <= 1'b0;
      else if (dma_i.aw.valid && dma_o.awready) begin
        line_q <= dma_i.aw.burst == 2'b01 && dma_i.aw.size == 3 && dma_i.aw.len == 7
            && dma_i.aw.addr[5:0] == 0 && rapt_pkg::addr_cacheable(dma_i.aw.addr)
            && rapt_pkg::addr_cacheable(dma_i.aw.addr | XLEN'(63));
        count_q <= '0;
        line_bad <= 1'b0;
      end else if (line_q && dma_i.wvalid && dma_o.wready) begin
        data_q[count_q[2:0]*64+:64] <= dma_i.wdata;
        strb_q[count_q[2:0]*8+:8] <= dma_i.wstrb;
        count_q <= count_q + 1'b1;
        if (dma_i.wlast != (count_q == 7)) line_bad <= 1'b1;
      end
    end
  end else begin : g_scalar
    assign line_q = 1'b0;
    assign line_ready = 1'b0;
    assign line_bad = 1'b0;
    assign line_data = '0;
    assign line_strb = '0;
  end

  wire flush_response = state_q == FlushB;
  logic [Words-1:0] dirty_q;
  word_t word_idx;
  logic [XLEN-1:0] flush_data;
  if (WriteBack) begin : g_dirty
    logic [XLEN-1:0] data[Words];
    wire word_t release_idx = release_addr_i[ByteBits+:$bits(word_t)];
    always_comb begin
      word_idx = '0;
      for (int w = Words - 1; w >= 0; w--) if (dirty_q[w]) word_idx = word_t'(w);
    end
    assign flush_data = data[word_idx];
    always_ff @(posedge clock) begin
      if (release_valid_i && release_ready_o) data[release_idx] <= release_data_i;
      if (reset) dirty_q <= '0;
      else if (release_valid_i && release_ready_o) dirty_q[release_idx] <= 1'b1;
      else if (flush_response && mem.wr_rsp_valid && !mem.wr_rsp_error) dirty_q[word_idx] <= 1'b0;
    end
  end else begin : g_clean
    assign dirty_q = '0;
    assign word_idx = '0;
    assign flush_data = '0;
  end

  // mem_link uses right-aligned store operands. An aligned RAM word with
  // the original AXI byte lanes represents every legal narrow/unaligned beat.
  wire [XLEN-1:0] word_addr = {addr_q[XLEN-1:ByteBits], {ByteBits{1'b0}}};
  wire flush_word = state_q == Flush;
  assign mem.rd_req_valid = state_q == Access && !write_q;
  assign mem.rd_req_addr = word_addr;
  assign mem.rd_req_size = 3'(ByteBits);
  assign mem.rd_req_id = '0;
  // Only naturally aligned full-width INCR beats map one-to-one to RAM
  // words. Limit the request to the current line even for a longer AXI burst.
  wire word_t last_offset = ~addr_q[LineBits-1:ByteBits];
  wire [7:0] line_left = 8'(last_offset);
  wire burst_read = rd_cacheable_o && (&rd_q.mask) && rd_q.step == 12'(Bytes)
      && addr_q[ByteBits-1:0] == '0;
  assign mem.rd_req_len = burst_read ? (rd_q.left < line_left ? rd_q.left : line_left) : '0;
  assign mem.rd_req_burst = 2'b01;
  assign mem.rd_req_pbmt = '0;
  assign mem.rd_req_noallocate = 1'b0;
  assign rd_cacheable_o = rapt_pkg::addr_cacheable(addr_q);
  assign mem.rd_rsp_ready = state_q == ReadR || state_q == ReadDrain;
  wire send_line = line_q && state_q == Access && write_q;
  assign mem.wr_req_line = send_line;
  assign mem.wr_req_valid = (flush_word && |dirty_q) || (state_q == Access && write_q);
  assign mem.wr_req_addr = flush_word
      ? {addr_q[XLEN-1:LineBits], word_idx, {ByteBits{1'b0}}} : word_addr;
  assign mem.wr_req_data = send_line ? line_data
      : `RAPT_MEM_DATA_W'(flush_word ? flush_data : wdata_q);
  assign mem.wr_req_strb = send_line ? line_strb
      : (`RAPT_MEM_DATA_W/8)'(flush_word ? {Bytes{1'b1}} : wstrb_q);
  assign mem.wr_req_zero = 1'b0;
  assign mem.wr_req_size = send_line ? 3'd4 : 3'(ByteBits);
  assign mem.wr_req_id = '0;
  assign mem.wr_req_pbmt = '0;
  assign mem.wr_rsp_ready = flush_response || state_q == WriteB;

  always_ff @(posedge clock) begin
    if (reset) begin
      state_q <= Idle;
      rd_pending_q <= 1'b0;
      wr_pending_q <= 1'b0;
      prefer_write_q <= 1'b0;
      rvalid_q <= 1'b0;
      bvalid_q <= 1'b0;
      writeback_error_o <= 1'b0;
    end else begin
      if (dma_i.ar.valid && dma_o.arready) begin
        rd_q <= descriptor(dma_i.ar);
        rd_pending_q <= 1'b1;
      end
      if (dma_i.aw.valid && dma_o.awready) begin
        wr_q <= descriptor(dma_i.aw);
        wr_pending_q <= 1'b1;
        wr_error_q <= 1'b0;
      end
      if (rvalid_q && dma_i.rready) rvalid_q <= 1'b0;
      if (bvalid_q && dma_i.bready) bvalid_q <= 1'b0;
      if (done && write_q) begin
        wr_q.addr[11:0] <= next_offset(wr_q);
        wr_q.left <= wr_q.left - 1'b1;
        wr_error_q <= wr_error_q || failed;
        if (line_q || wr_q.left == 0) begin
          wr_pending_q <= 1'b0;
          bvalid_q <= 1'b1;
          bresp_q <= wr_q.bad ? 2'b11 : {wr_error_q || failed, 1'b0};
        end
      end else if (done) begin
        rd_q.addr[11:0] <= next_offset(rd_q);
        rd_q.left <= rd_q.left - 1'b1;
        rd_pending_q <= rd_q.left != 0;
        rvalid_q <= 1'b1;
        rlast_q <= rd_q.left == 0;
        rdata_q <= state_q == Reject ? '0 :
            mem.rd_rsp_data[(int'(rd_q.addr[ByteBits]) % (`RAPT_MEM_DATA_W/XLEN))*XLEN+:XLEN];
        rresp_q <= rd_q.bad ? 2'b11 : {failed, 1'b0};
      end

      case (state_q)
        Idle:
        if (start) begin
          write_q <= pick_write;
          prefer_write_q <= !pick_write;
          if (!writeback_error_o) addr_q <= pick_write ? wr_q.addr : rd_q.addr;
          wdata_q <= dma_i.wdata;
          wstrb_q <= dma_i.wstrb;
          bad_q <= pick_write ? wr_q.bad || (line_q ? line_bad : dma_i.wlast != (wr_q.left == 0))
              : rd_q.bad;
          state_q <= writeback_error_o ? Reject : Drain;
        end
        Drain: begin
          if (bad_q) state_q <= Reject;
          else if (drained_i) begin
            pending_q <= '1;
            state_q <= rd_cacheable_o && (WriteBack || write_q) ? Probe : Access;
          end
        end
        Probe: begin
          pending_q <= pending_q & ~probe_ready_i;
          if ((pending_q & ~probe_ready_i) == '0) state_q <= WriteBack ? Flush : Access;
        end
        Flush: begin
          if (dirty_q == '0) state_q <= Access;
          else if (mem.wr_req_ready) state_q <= FlushB;
        end
        FlushB:
        if (mem.wr_rsp_valid) begin
          // As on an L1 eviction error, retain the sole dirty copy until reset.
          // Complete this and subsequent DMA transactions with an AXI error.
          if (mem.wr_rsp_error) writeback_error_o <= 1'b1;
          state_q <= mem.wr_rsp_error ? Reject : Flush;
        end
        Access:
        if (write_q ? mem.wr_req_ready : mem.rd_req_ready) begin
          if (send_line && !(&addr_q[5:4])) addr_q[5:4] <= addr_q[5:4] + 1'b1;
          else state_q <= write_q ? WriteB : ReadR;
        end
        ReadR:
        if (mem.rd_rsp_valid) begin
          // The response register normally turns over every cycle. On a
          // stall, drain the unused RAM suffix without advancing rd_q. Resume
          // at the first undelivered word after a fresh ownership transfer.
          if (!read_space) state_q <= mem.rd_rsp_last ? Idle : ReadDrain;
          else if (mem.rd_rsp_last) state_q <= rd_fast_ok ? ReadNext : Idle;
        end
        ReadDrain: if (mem.rd_rsp_valid && mem.rd_rsp_last) state_q <= Idle;
        ReadNext: begin
          if (dma_i.rready) begin
            addr_q <= rd_q.addr;
            state_q <= Access;
          end else begin
            state_q <= Idle;
          end
        end
        WriteB: if (done) begin
          if (wr_fast_fire) begin
            addr_q <= {addr_q[XLEN-1:12], wr_next_off};
            wdata_q <= dma_i.wdata;
            wstrb_q <= dma_i.wstrb;
            state_q <= Access;
          end else begin
            state_q <= Idle;
          end
        end
        default: if (done) state_q <= Idle;
      endcase
    end
  end
endmodule
