`include "rapt.svh"
`include "rapt_soc_if.svh"

// An arbitrary sequence of overlapping reads/writes, with arbitrary release
// beats for each probe. Track one symbolic word of each line and the complete
// set of outstanding dirty words, including a stalled or failed writeback.
module formal_io_dma_bytes #(
    parameter int NHARTS = 1,
    parameter bit OrderedCover = 0
) (
    input logic clk,
    input rapt_pkg::io_dma_req_t input_req,
    input logic release_valid,
    mem_ready,
    mem_respond,
    mem_error,
    input logic blocked,
    admitted,
    drained,
    input logic [NHARTS-1:0] probe_done,
    input logic [$clog2(`RAPT_CACHE_LINE_BYTES/(`RAPT_XLEN/8))-1:0] release_idx,
    watch_i,
    input logic [`RAPT_XLEN-1:0] release_data
);
  localparam int X = `RAPT_XLEN;
  localparam int ByteBits = $clog2(X / 8);
  localparam int LineBits = $clog2(`RAPT_CACHE_LINE_BYTES);
  localparam int Words = 1 << (LineBits - ByteBits);
  typedef logic [LineBits-ByteBits-1:0] index_t;
  logic reset = 1;
  always_ff @(posedge clk) reset <= 0;
  rapt_pkg::io_dma_req_t req;
  always_comb begin
    req = input_req;
    // The word/line offset, addresses of concurrent transactions, burst
    // metadata, strobes and channel handshakes may all vary independently.
    req.ar.addr[X-1:12] = (X-12)'('h80000);
    req.aw.addr[X-1:12] = (X-12)'('h80000);
  end
  rapt_pkg::io_dma_rsp_t rsp;
  mem_link_if #(.XLEN(X)) mem ();
  logic [NHARTS-1:0] probe;
  logic ready, failed;
  logic [X-1:0] line;
  if (OrderedCover) begin : g_cover
    // Produce the full-line witness in word order. Safety and progress proofs
    // allow any release index on every beat.
    index_t next_word;
    always_ff @(posedge clk) begin
      if (reset || !ready) next_word <= '0;
      else if (release_valid) next_word <= next_word + 1'b1;
      if (!reset && ready && release_valid) assume (release_idx == next_word);
    end
  end
  rapt_io_coherent_dma #(
      .XLEN(X),
      .NHARTS(NHARTS),
      .WriteBack(NHARTS == 1)
  ) dut (
      .clock(clk),
      .reset,
      .dma_i(req),
      .dma_o(rsp),
      .block_i(blocked),
      .idle_o(),
      .waiting_o(),
      .start_allowed_i(admitted),
      .hold_o(),
      .draining_o(),
      .drained_i(drained),
      .owns_link_o(),
      .probe_valid_o(probe),
      .probe_ready_i(probe_done),
      .probe_addr_o(line),
      .release_valid_i(release_valid),
      .release_ready_o(ready),
      .release_addr_i({line[X-1:LineBits], release_idx, {ByteBits{1'b0}}}),
      .release_data_i(release_data),
      .writeback_error_o(failed),
      .rd_cacheable_o(),
      .mem
  );
  logic read_q, write_q;
  index_t read_left;
  assign mem.rd_req_ready = mem_ready && !read_q;
  assign mem.wr_req_ready = mem_ready && !write_q;
  assign mem.rd_rsp_valid = read_q && mem_respond;
  assign mem.wr_rsp_valid = write_q && mem_respond;
  assign mem.rd_rsp_error = 0;
  assign mem.wr_rsp_error = mem_error;
  assign mem.rd_rsp_last = read_left == 0;
  assign mem.rd_rsp_data = 0;
  assign mem.rd_rsp_id = 0;
  assign mem.wr_rsp_id = 0;

  logic [Words-1:0] owed;
  logic [X-1:LineBits] tag;
  logic [X-1:0] value;
  index_t watch, issued;
  wire index_t output_idx = mem.wr_req_addr[ByteBits+:$bits(index_t)];
  logic flush_pending;
  if (NHARTS == 1) begin : g_wb
    always_ff @(posedge clk) if (!reset && owed[watch]) assert (dut.g_dirty.data[watch] == value);
  end
  always_ff @(posedge clk) begin
    if (reset) begin
      owed <= '0;
      watch <= watch_i;
      read_q <= 0;
      write_q <= 0;
      flush_pending <= 0;
    end else begin
      if (mem.rd_req_valid && mem.rd_req_ready) begin
        assert (mem.rd_req_len <= dut.rd_q.left);
        assert (mem.rd_req_len <= 8'(Words - 1) - 8'(mem.rd_req_addr[LineBits-1:ByteBits]));
        read_q <= 1;
        read_left <= index_t'(mem.rd_req_len);
      end
      if (mem.rd_rsp_valid && mem.rd_rsp_ready) begin
        read_q <= !mem.rd_rsp_last;
        read_left <= read_left - 1'b1;
      end
      if (mem.wr_req_valid && mem.wr_req_ready) begin
        write_q <= 1;
        flush_pending <= |owed;
        issued <= output_idx;
      end
      if (mem.wr_rsp_valid && mem.wr_rsp_ready) begin
        write_q <= 0;
        flush_pending <= 0;
        if (flush_pending && !mem_error) owed[issued] <= 0;
      end
      if (release_valid && ready) begin
        tag <= line[X-1:LineBits];
        owed[release_idx] <= 1;
        if (release_idx == watch) value <= release_data;
      end

      // Induction relates the independent handshake scoreboard to storage.
      if (failed) assert (!dut.servicing);
      assert (owed == dut.dirty_q);
      assert (flush_pending == dut.flush_response);
      if (flush_pending) assert (write_q && owed[issued] && issued == dut.word_idx);
      if (|owed) begin
        assert (failed || (|probe) || dut.flush_word || dut.flush_response);
        assert (line[X-1:LineBits] == tag);
        assert (!mem.rd_req_valid);
        if (mem.wr_req_valid) begin
          assert (owed[output_idx] && (&mem.wr_req_strb));
          assert (mem.wr_req_addr[X-1:LineBits] == tag);
          if (output_idx == watch) assert (mem.wr_req_data == value);
        end
      end
      cover ((&owed) && flush_pending && !mem_error);
      cover (failed && owed[watch]);
    end
  end

  // A held cache-line burst has a finite, strictly decreasing lexicographic rank:
  // (effective remaining beats in the burst, phase, sub-phase remaining mask).
  // Continuing a same-line beat reduces effective remaining beats by 1 while
  // retaining the link. Discarding a stalled suffix decreases read_left
  // even when the upstream descriptor and held AXI response cannot advance.
  wire in_read_next = dut.state_q == 4'd7;
  logic [2:0] phase;
  logic [Words+NHARTS:0] remaining;
  wire [8:0] eff_left = dut.write_q ? {1'b0, dut.wr_q.left}
      : (in_read_next ? ({1'b0, dut.rd_q.left} + 9'd1) : {1'b0, dut.rd_q.left});
  wire [Words+NHARTS+12:0] rank = (phase == 0) ? '0 : {eff_left, phase, remaining};
  logic advance;
  always_comb begin
    phase = 0;
    remaining = '0;
    advance = 1;
    if (dut.draining_o) begin
      phase = 6;
      advance = drained || dut.bad_q;
    end else if (|probe) begin
      phase = 5;
      remaining[1+:NHARTS] = probe;
      advance = |(probe & probe_done);
    end else if (dut.flush_word || dut.flush_response) begin
      phase = 4;
      remaining[1+:Words] = owed;
      remaining[0] = dut.flush_word;
      advance = dut.flush_word ? owed == '0 || mem.wr_req_ready : mem.wr_rsp_valid;
    end else if (mem.rd_req_valid || mem.wr_req_valid) begin
      phase = 3;
      advance = dut.write_q ? mem.wr_req_ready : mem.rd_req_ready;
    end else if (mem.rd_rsp_ready || mem.wr_rsp_ready || dut.done) begin
      phase = 2;
      if (mem.rd_rsp_ready) remaining[0+:$bits(index_t)] = read_left;
      advance = dut.done || (mem.rd_rsp_valid && mem.rd_rsp_ready);
    end else if (in_read_next) begin
      phase = 1;
      advance = 1'b1;
    end
  end
  wire idle = !dut.servicing && !dut.done;
  logic past_valid = 0;
  always_ff @(posedge clk) begin
    past_valid <= !reset;
    if (past_valid) begin
      assert (dut.state_q <= 4'd10);
      assert (read_q == mem.rd_rsp_ready);
      if (read_q) assert (!dut.write_q && read_left <= dut.rd_q.left);
      if ($past(rsp.rvalid && !req.rready)) begin
        assert (rsp.rvalid);
        assert ($stable({rsp.rid, rsp.rdata, rsp.rresp, rsp.rlast}));
      end
      assert ((rank == 0) == idle);
      assert (!(dut.wr_pending_q && rsp.bvalid));
      if (dut.state_q == 4'd6) assert (!dut.write_q);
      if (dut.state_q == 4'd8) assert (dut.write_q);
      if (in_read_next) assert (!dut.write_q && rsp.rvalid && dut.rd_pending_q);
      if (!idle && dut.write_q) assert (dut.wr_pending_q);
      if (!idle && !dut.write_q)
        assert (dut.rd_pending_q && (in_read_next ? rsp.rvalid : read_q || !rsp.rvalid));
      if ($past(rank != 0)) begin
        assert (rank <= $past(rank));
        if ($past(advance)) assert (rank < $past(rank));
      end
      if ($past(dut.start)) begin
        assert (rank != 0 && dut.prefer_write_q != $past(dut.pick_write));
      end
      if ($past(idle && (admitted || failed) && (dut.rd_offer || dut.wr_offer))) assert (rank != 0);
      if (dut.start && dut.rd_offer && dut.wr_offer) assert (dut.pick_write == dut.prefer_write_q);
      if ($past(dut.done && dut.write_q)) begin
        assert (dut.wr_q.left == $past(dut.wr_q.left) - 1'b1);
        assert (rsp.bvalid == ($past(dut.wr_q.left) == 0));
      end
      if ($past(dut.done && !dut.write_q)) begin
        assert (dut.rd_q.left == $past(dut.rd_q.left) - 1'b1);
        assert (rsp.rvalid && rsp.rlast == ($past(dut.rd_q.left) == 0));
      end
    end
  end
endmodule
