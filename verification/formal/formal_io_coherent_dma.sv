`include "rapt.svh"
`include "rapt_soc_if.svh"

// A complete two-beat AXI transaction spanning two L1 lines. The first
// downstream store belongs to an older hart. Each probed WB line can own an
// arbitrary dirty word. The memory model merges actual downstream strobes;
// the independent reference merges the DMA strobes into the CPU-visible word.
module formal_io_coherent_dma #(
    parameter int NHARTS = 1,
    parameter bit Nested = 0
) (
    input logic clk,
    input logic [NHARTS-1:0] probe_enable,
    input logic [3:0] advance,
    input logic write_i,
    input logic [1:0] dirty_i,
    input logic [1:0][`RAPT_XLEN-1:0] original_i,
    local_i,
    data_i,
    input logic [1:0][`RAPT_XLEN/8-1:0] strobe_i,
    input logic [`RAPT_XLEN-1:0] hart_i
);
  localparam int X = `RAPT_XLEN;
  localparam int Bytes = X / 8;
  localparam int Line = `RAPT_CACHE_LINE_BYTES;
  localparam bit WB = NHARTS == 1;
  localparam logic [X-1:0] Base = X'('h80000100);
  localparam logic [X-1:0] First = Base + X'(Line - Bytes);
  localparam logic [X-1:0] Second = Base + X'(Line);
  logic write_dma;
  logic [1:0] dirty;
  logic [1:0][X-1:0] original, local_data, dma_data;
  logic [1:0][Bytes-1:0] strobe;
  logic [X-1:0] hart_data;
  // Start another independently symbolic transaction after the completion bound.
  // Every induction window contains a reset and a complete experiment.
  logic [5:0] age = 0;
  wire reset = age == 0;
  always_ff @(posedge clk) age <= age >= 46 ? '0 : age + 1'b1;

  always_ff @(posedge clk) begin
    if (reset) begin
      write_dma <= write_i;
      dirty <= dirty_i;
      original <= original_i;
      local_data <= local_i;
      dma_data <= data_i;
      strobe <= strobe_i;
      hart_data <= hart_i;
    end
  end
  rapt_pkg::io_dma_req_t req;
  rapt_pkg::io_dma_rsp_t rsp;
  rapt_pkg::io_mmio_req_t device;
  rapt_pkg::io_mmio_rsp_t reply;
  logic aw_sent, ar_sent, w_sent, finished;
  wire dma_enabled = !reset && (!Nested || device.valid);
  logic [1:0] reads, stores;
  always_comb begin
    req = '0;
    req.aw.valid = dma_enabled && write_dma && !aw_sent;
    req.aw.addr = First;
    req.aw.id = 4'd13;
    req.aw.burst = 2'b01;
    req.aw.size = 3'($clog2(Bytes));
    req.aw.len = 1;
    req.ar = req.aw;
    req.ar.valid = dma_enabled && !write_dma && !ar_sent;
    req.wvalid = !reset && write_dma && !w_sent && aw_sent;
    req.wdata = dma_data[stores[0]];
    req.wstrb = strobe[stores[0]];
    req.wlast = stores == 1;
    req.bready = age[0] || advance[0];
    req.rready = age[0] || advance[1];
  end

  logic [NHARTS-1:0] probe, ack, wr_ready, wr_rsp;
  logic [X-1:0] probe_addr[NHARTS];
  logic [NHARTS-1:0] lock_grant;
  logic dma_probe, release_ready;
  logic [1:0] released, cleaned;
  logic [NHARTS-1:0] acknowledged[2];
  logic hart_sent, hart_written, hart_done;
  wire line_sel = probe_addr[0] == Second;
  wire release_valid = WB && dma_probe && probe[0] && dirty[line_sel] && !released[line_sel];
  for (genvar h = 0; h < NHARTS; h++) begin : g_ack
    assign ack[h] = probe[h] && (age[0] || probe_enable[h])
        && (!dma_probe || !WB || !dirty[line_sel] || released[line_sel]);
  end

  wire [NHARTS-1:0] hart_req = NHARTS'(!reset && !hart_sent);
  // A host store can wait for DMA before acknowledging the CPU. Request the
  // atomic lock concurrently on a direct port, or from the waiting peer just
  // after a shared port accepts the store. Keep requesting until granted.
  localparam logic [X-1:0] Doorbell = X'('h10002000);
  logic lock_done;
  wire lock_wanted = Nested && !reset && !lock_done && (WB || hart_sent);
  wire [NHARTS-1:0] lock_req = NHARTS'(lock_wanted) << (NHARTS - 1);
  wire transfer_ordered = Nested ? device.valid && !hart_done : hart_done;
  always_comb begin
    reply = '0;
    reply.select_write = Nested && device.write_addr == Doorbell;
    reply.done = Nested && device.valid && finished;
  end
  logic [3:0] ids[NHARTS];
  logic [X-1:0] addrs[NHARTS], data[NHARTS];
  logic [Bytes-1:0] strbs[NHARTS];
  logic [2:0] sizes[NHARTS];
  logic [7:0] lens[NHARTS];
  logic [1:0] attrs[NHARTS];
  logic [X-1:6] blocks[NHARTS];
  for (genvar h = 0; h < NHARTS; h++) begin : g_inputs
    assign ids[h] = 4'd2;
    assign addrs[h] = Nested ? Doorbell : First;
    assign data[h] = hart_data;
    assign strbs[h] = '1;
    assign sizes[h] = 3'($clog2(Bytes));
    assign lens[h] = 0;
    assign attrs[h] = 0;
    assign blocks[h] = '0;
  end
  mem_link_if #(.XLEN(X)) mem ();
  rapt_coherence_hub #(
      .XLEN(X),
      .NHARTS(NHARTS),
      .L1dWriteBack(WB),
      .WithIoDma(1),
      .PerHartReadCredits(2),
      .CboFifoDepth(2)
  ) hub (
      .clock(clk),
      .reset,
      .io_dma_i(req),
      .io_dma_o(rsp),
      .io_mmio_i(reply),
      .io_mmio_o(device),
      .dma_hold_o(),
      .dma_busy_i(1'b0),
      .dma_block_i(1'b0),
      .dma_idle_o(),
      .dma_probe_o(dma_probe),
      .dma_release_valid_i(release_valid),
      .dma_release_addr_i(line_sel ? Second : First),
      .dma_release_data_i(local_data[line_sel]),
      .dma_release_ready_o(release_ready),
      .dma_writeback_error_o(),
      .l2_probe_window_i(1'b0),
      .l2_probe_valid_i(1'b0),
      .l2_probe_addr_i('0),
      .l2_probe_ready_o(),
      .rd_req_valid_i('0),
      .rd_req_ready_o(),
      .rd_req_id_i(ids),
      .rd_req_addr_i(addrs),
      .rd_req_size_i(sizes),
      .rd_req_len_i(lens),
      .rd_req_burst_i(attrs),
      .rd_req_pbmt_i(attrs),
      .rd_req_noallocate_i('0),
      .rd_req_cacheable_i('0),
      .rd_rsp_valid_o(),
      .rd_rsp_ready_i('1),
      .rd_rsp_id_o(),
      .rd_rsp_data_o(),
      .rd_rsp_last_o(),
      .rd_rsp_error_o(),
      .wr_req_valid_i(hart_req),
      .wr_req_ready_o(wr_ready),
      .wr_req_zero_i('0),
      .wr_req_id_i(ids),
      .wr_req_addr_i(addrs),
      .wr_req_size_i(sizes),
      .wr_req_pbmt_i(attrs),
      .wr_req_data_i(data),
      .wr_req_strb_i(strbs),
      .wr_rsp_valid_o(wr_rsp),
      .wr_rsp_ready_i('1),
      .wr_rsp_id_o(),
      .wr_rsp_error_o(),
      .probe_valid_o(probe),
      .probe_addr_o(probe_addr),
      .probe_ready_i(ack),
      .probe_window_o(),
      .atomic_lock_req_i(lock_req),
      .atomic_lock_grant_o(lock_grant),
      .cbo_inval_i('0),
      .cbo_block_i(blocks),
      .cbo_stall_o(),
      .out_cbo_inval_o(),
      .out_cbo_block_o(),
      .out_mem(mem),
      .out_rd_req_cacheable_o()
  );

  logic [1:0][X-1:0] ram, expected;
  for (genvar w = 0; w < 2; w++) begin : g_word
    for (genvar b = 0; b < Bytes; b++) begin : g_byte
      wire [X-1:0] backing = !Nested && w == 0 ? hart_data : original[w];
      wire [X-1:0] before_dma = WB && dirty[w] ? local_data[w] : backing;
      assign expected[w][8*b+:8] = write_dma && strobe[w][b]
          ? dma_data[w][8*b+:8] : before_dma[8*b+:8];
    end
  end
  logic read_line, read_valid, write_valid;
  assign mem.rd_req_ready = !read_valid && (age[0] || advance[2]);
  assign mem.wr_req_ready = !write_valid && (age[0] || advance[3]);
  assign mem.rd_rsp_valid = read_valid;
  assign mem.rd_rsp_data = ram[read_line];
  assign mem.rd_rsp_last = 1'b1;
  assign mem.rd_rsp_id = 0;
  assign mem.rd_rsp_error = 0;
  assign mem.wr_rsp_valid = write_valid;
  assign mem.wr_rsp_id = 0;
  assign mem.wr_rsp_error = 0;
  wire wi = mem.wr_req_addr == Second;
  wire ri = mem.rd_req_addr == Second;
  logic [1:0] committed;

  always_ff @(posedge clk) begin
    if (reset) begin
      aw_sent <= 0;
      ar_sent <= 0;
      w_sent <= 0;
      finished <= 0;
      stores <= 0;
      reads <= 0;
      hart_sent <= 0;
      hart_done <= 0;
      hart_written <= Nested;
      lock_done <= 0;
      released <= 0;
      cleaned <= 0;
      committed <= 0;
      acknowledged[0] <= '0;
      acknowledged[1] <= '0;
      ram <= original_i;
      read_valid <= 0;
      write_valid <= 0;
    end else begin
      if (req.aw.valid && rsp.awready) aw_sent <= 1;
      if (req.ar.valid && rsp.arready) ar_sent <= 1;
      if (req.wvalid && rsp.wready) begin
        stores <= stores + 1'b1;
        if (req.wlast) w_sent <= 1;
      end
      if (hart_req[0] && wr_ready[0]) hart_sent <= 1;
      if (wr_rsp[0]) hart_done <= 1;
      if (|lock_grant) begin
        assert (Nested && finished && !device.valid);
        lock_done <= 1;
      end
      if (release_valid && release_ready) released[line_sel] <= 1;
      if (dma_probe) begin
        assert (transfer_ordered);
        assert (probe_addr[0] == Base || probe_addr[0] == Second);
        acknowledged[line_sel] <= acknowledged[line_sel] | ack;
      end
      if (mem.wr_req_valid && mem.wr_req_ready) begin
        assert (mem.wr_req_addr == First || wi);
        write_valid <= 1;
        if (!hart_written) begin
          assert (!wi && mem.wr_req_data == hart_data && (&mem.wr_req_strb));
          hart_written <= 1;
        end else begin
          assert (&acknowledged[wi]);
          if (WB && dirty[wi] && !cleaned[wi]) begin
            assert (released[wi] && mem.wr_req_data == local_data[wi] && (&mem.wr_req_strb));
            cleaned[wi] <= 1;
          end else begin
            assert (write_dma && !committed[wi]);
            assert (mem.wr_req_data == dma_data[wi] && mem.wr_req_strb == strobe[wi]);
            committed[wi] <= 1;
          end
        end
        for (int b = 0; b < Bytes; b++)
        if (mem.wr_req_strb[b]) ram[wi][8*b+:8] <= mem.wr_req_data[8*b+:8];
      end
      if (write_valid && mem.wr_rsp_ready) write_valid <= 0;
      if (mem.rd_req_valid && mem.rd_req_ready) begin
        assert (!write_dma && transfer_ordered && !write_valid);
        assert (mem.rd_req_addr == First || ri);
        assert (!WB || ((&acknowledged[ri]) && (!dirty[ri] || cleaned[ri])));
        read_line <= ri;
        read_valid <= 1;
      end
      if (read_valid && mem.rd_rsp_ready) read_valid <= 0;
      if (rsp.rvalid) begin
        assert (!write_dma && rsp.rid == 13 && rsp.rresp == 0 && rsp.rlast == (reads == 1));
        assert (rsp.rdata == expected[reads[0]]);
        if (req.rready) begin
          reads <= reads + 1'b1;
          if (rsp.rlast) finished <= 1;
        end
      end
      if (rsp.bvalid) begin
        assert (write_dma && rsp.bid == 13 && rsp.bresp == 0 && (&committed) && !write_valid);
        assert (ram == expected);
        if (req.bready) finished <= 1;
      end
      // All peers and the memory accept an offer at least every other cycle.
      // Both the read and write experiments must terminate under these stalls.
      if (age >= 44) assert (finished);
      if (Nested && age == 46) assert (hart_done && lock_done);
      cover (finished && write_dma && (!WB || dirty == 3) && strobe[0] == 1);
      cover (finished && !write_dma && (!WB || dirty == 3));
    end
  end
endmodule
