// Run with the original arbiter and +legacy to measure the serialized baseline.
package dma_arb_test;
  localparam int Requests = 144;
  localparam int Xlen = `RAPT_XLEN;
  localparam int Bytes = Xlen / 8;
  localparam logic [2:0] Size = 3'($clog2(Bytes));
  typedef struct packed {
    int seq;
    bit owner;
    bit [3:0] id;
    int beat_idx;
    int due;
  } burst_t;

  function automatic bit [3:0] upstream_id(input int seq, input bit owner);
    if (seq < 32) return 4'(seq % 8);
    if (seq < 64) return 0;
    // All 16 IDs, including simultaneous contention for a mapped ID.
    return 4'(seq / 3) ^ (owner ? 4'h8 : 0);
  endfunction

  function automatic int beats(input int seq);
    return 1 + seq % 3;
  endfunction

  function automatic logic [Xlen-1:0] payload(input int seq, input bit owner, input int beat_idx);
    return Xlen'({16'hd41a, 32'(seq), owner, 15'(beat_idx)});
  endfunction
endpackage

module dma_arb_master #(
    parameter bit Owner = 0
) (
    input bit clk,
    input bit reset,
    axi4_if.master bus,
    output int reads,
    output int writes,
    output int reads_done,
    output int writes_done
);
  import dma_arb_test::*;
  int wseq, wbeat;
  int read_q[16][$], write_q[16][$];
  int rbeat[16];

  assign bus.arvalid = reads < Requests;
  assign bus.arid = upstream_id(reads, Owner);
  assign bus.araddr = Xlen'({reads, Owner, 5'b0});
  assign bus.arlen = 8'(beats(reads) - 1);
  assign bus.arsize = Size;
  assign bus.arburst = 1;
  assign bus.arcache = 4'(reads);
  assign bus.awvalid = writes < Requests;
  assign bus.awid = upstream_id(writes, Owner);
  assign bus.awaddr = Xlen'({writes, Owner, 5'b0});
  assign bus.awlen = 8'(beats(writes) - 1);
  assign bus.awsize = Size;
  assign bus.awburst = 1;
  assign bus.awcache = 4'(writes);
  // CPU waits for AW acceptance. DMA can present data before AW acceptance.
  assign bus.wvalid = wseq < Requests && (Owner || writes > wseq);
  assign bus.wdata = payload(wseq, Owner, wbeat);
  assign bus.wstrb = Bytes'('1) >> wbeat;
  assign bus.wlast = wbeat + 1 == beats(wseq);

  always @(negedge clk) begin
    bus.rready = $urandom_range(5) != 0;
    bus.bready = $urandom_range(4) != 0;
  end

  always @(posedge clk) begin
    if (!reset) begin
      if (bus.arvalid && bus.arready) begin
        read_q[bus.arid].push_back(reads);
        reads <= reads + 1;
      end
      if (bus.awvalid && bus.awready) begin
        write_q[bus.awid].push_back(writes);
        writes <= writes + 1;
      end
      if (bus.wvalid && bus.wready) begin
        wbeat <= bus.wlast ? 0 : wbeat + 1;
        if (bus.wlast) wseq <= wseq + 1;
      end
      if (bus.rvalid && bus.rready) begin
        automatic int id = int'(bus.rid);
        automatic int seq = read_q[id][0];
        if (read_q[id].size() == 0 || bus.rdata != payload(
                seq, Owner, rbeat[id]
            ) || bus.rlast != (rbeat[id] + 1 == beats(
                seq
            )) || bus.rresp != 2'(seq))
          $fatal(1, "read identity/order/data mismatch owner=%d seq=%d", Owner, seq);
        rbeat[id] = bus.rlast ? 0 : rbeat[id] + 1;
        if (bus.rlast) begin
          void'(read_q[id].pop_front());
          reads_done <= reads_done + 1;
        end
      end
      if (bus.bvalid && bus.bready) begin
        automatic int id = int'(bus.bid);
        if (write_q[id].size() == 0 || bus.bresp != 2'(write_q[id][0]))
          $fatal(1, "unexpected write response owner=%d id=%d", Owner, id);
        void'(write_q[id].pop_front());
        writes_done <= writes_done + 1;
      end
    end
  end
endmodule

module tb_axi4_dma_arb;
  import dma_arb_test::*;
  bit clk, reset = 1;
  always #5 clk = !clk;
  axi4_if #(.DataW(`RAPT_XLEN)) cpu ();
  axi4_if #(.DataW(`RAPT_XLEN)) dma ();
  axi4_if #(.DataW(`RAPT_XLEN)) ddr ();
  rapt_axi4_dma_arb dut (
      .clk,
      .reset,
      .m0(cpu),
      .m1(dma),
      .out(ddr)
  );

  int ar[2], aw[2], r[2], b[2];
  dma_arb_master cpu_driver (
      .clk,
      .reset,
      .bus(cpu),
      .reads(ar[0]),
      .writes(aw[0]),
      .reads_done(r[0]),
      .writes_done(b[0])
  );
  dma_arb_master #(
      .Owner(1)
  ) dma_driver (
      .clk,
      .reset,
      .bus(dma),
      .reads(ar[1]),
      .writes(aw[1]),
      .reads_done(r[1]),
      .writes_done(b[1])
  );

  burst_t read_q[16][$], response_q[16][$], data_q[$];
  int cycle, arseq[2], awseq[2], r_cycles, b_cycles;
  int peak_cpu_reads, peak_dma_reads, peak_writes, peak_per_id, peak_w_fifo;
  bit legacy;
  function automatic burst_t address(input bit write_ch);
    burst_t txn;
    int addr, len;
    bit [3:0] expected_id, cache_attr;
    addr = int'(write_ch ? ddr.awaddr : ddr.araddr);
    txn.seq = addr / 64;
    txn.owner = addr[5];
    txn.id = write_ch ? ddr.awid : ddr.arid;
    txn.beat_idx = 0;
    txn.due = cycle + 20;
    expected_id = upstream_id(txn.seq, txn.owner) ^ (txn.owner && !legacy ? 4'h8 : 0);
    len = write_ch ? int'(ddr.awlen) : int'(ddr.arlen);
    cache_attr = write_ch ? ddr.awcache : ddr.arcache;
    if (txn.id != expected_id || len + 1 != beats(
            txn.seq
        ) || cache_attr != 4'(txn.seq) || (write_ch ? ddr.awburst : ddr.arburst) != 1 ||
            (write_ch ? ddr.awsize : ddr.arsize) != Size || addr % 32 != 0 ||
            txn.seq != (write_ch ? awseq[txn.owner] : arseq[txn.owner]))
      $fatal(1, "corrupt address channel: write=%b seq=%d id=%d", write_ch, txn.seq, txn.id);
    return txn;
  endfunction

  // Interleave different read IDs beat by beat. Randomize B independently.
  // Each per-ID queue preserves the ordering required of a DDR target.
  task automatic offer_response(input bit write_ch);
    int start_id, id;
    burst_t txn;
    start_id = int'($urandom_range(15));
    for (int offset = 0; offset < 16; offset++) begin
      id = (start_id + offset) % 16;
      if (write_ch && response_q[id].size() != 0 && response_q[id][0].due <= cycle) begin
        ddr.bid = 4'(id);
        ddr.bresp = 2'(response_q[id][0].seq);
        ddr.bvalid = 1;
        return;
      end
      if (!write_ch && read_q[id].size() != 0 && read_q[id][0].due <= cycle) begin
        txn = read_q[id][0];
        ddr.rid = 4'(id);
        ddr.rresp = 2'(txn.seq);
        ddr.rdata = payload(txn.seq, txn.owner, txn.beat_idx);
        ddr.rlast = txn.beat_idx + 1 == beats(txn.seq);
        ddr.rvalid = 1;
        return;
      end
    end
  endtask

  assert property (@(posedge clk) disable iff (reset) ddr.arvalid && !ddr.arready |=>
      ddr.arvalid && $stable(
      {ddr.arid, ddr.araddr, ddr.arlen, ddr.arcache}
  ));
  assert property (@(posedge clk) disable iff (reset) ddr.awvalid && !ddr.awready |=>
      ddr.awvalid && $stable(
      {ddr.awid, ddr.awaddr, ddr.awlen, ddr.awcache}
  ));
  assert property (@(posedge clk) disable iff (reset) ddr.wvalid && !ddr.wready |=>
      ddr.wvalid && $stable(
      {ddr.wdata, ddr.wstrb, ddr.wlast}
  ));

  // In a separate transaction, a CPU which waits for AWREADY before WVALID
  // talks to a target which waits for WLAST before AWREADY. A contender
  // appears on both address channels while the downstream offers are stalled.
  axi4_if #(.DataW(`RAPT_XLEN)) first ();
  axi4_if #(.DataW(`RAPT_XLEN)) second ();
  axi4_if #(.DataW(`RAPT_XLEN)) target ();
  rapt_axi4_dma_arb #(
      .IdBit(2)
  ) early (
      .clk,
      .reset,
      .m0(first),
      .m1(second),
      .out(target)
  );
  bit early_done;
  initial begin
    if (!$test$plusargs("legacy")) begin
      @(negedge clk);
      second.arvalid = 1;
      second.awvalid = 1;
      second.arid = 4'h9;
      second.awid = 4'h1;
      second.awaddr = 'h200;
      second.araddr = 'h100;
      @(posedge clk);
      if (!second.awready) $fatal(1, "AW blocked on W or downstream AWREADY");
      @(negedge clk);
      second.awvalid = 0;
      first.arvalid = 1;
      first.arid = 4'h3;
      first.awvalid = 1;
      first.awid = 4'h7;
      second.wvalid = 1;
      second.wlast = 1;
      second.wdata = 'hdead;
      target.wready = 1;
      @(posedge clk);
      if (!target.wvalid || target.wdata != 'hdead || !second.wready)
        $fatal(1, "W did not precede downstream AW");
      @(negedge clk);
      second.wvalid = 0;
      target.awready = 1;
      target.arready = 1;
      @(posedge clk);
      if (!target.awvalid || target.awaddr != 'h200 || !target.arvalid || target.araddr != 'h100)
        $fatal(1, "address payload changed during stall");
      if (target.arid != 4'hd || target.awid != 4'h5) $fatal(1, "leaf ID mapping");
      if (!first.awready || first.arready) $fatal(1, "contender grant during release");
      @(negedge clk);
      first.awvalid = 0;
      first.wvalid = 1;
      first.wlast = 1;
      second.arvalid = 0;
      second.rready = 1;
      second.bready = 1;
      target.rid = 4'hd;
      target.rlast = 1;
      target.rvalid = 1;
      target.bid = 4'h5;
      target.bvalid = 1;
      @(posedge clk);
      if (!target.rready || !target.bready || !second.rvalid || second.rid != 4'h9 ||
          !second.bvalid || second.bid != 4'h1 || first.rvalid || first.bvalid)
        $fatal(1, "leaf response routing");
      if (!first.arready || !first.wready || !target.awvalid ||
          target.arid != 4'h3 || target.awid != 4'h7)
        $fatal(1, "contender address or data lost");
      @(negedge clk);
      first.arvalid = 0;
      first.wvalid = 0;
      first.rready = 1;
      first.bready = 1;
      target.rid = 4'h3;
      target.bid = 4'h7;
      @(posedge clk);
      if (!target.rready || !target.bready || !first.rvalid || first.rid != 4'h3 ||
          !first.bvalid || first.bid != 4'h7 || second.rvalid || second.bvalid)
        $fatal(1, "contender response routing");
      @(negedge clk);
      target.rvalid = 0;
      target.bvalid = 0;
      early_done = 1;
    end
  end

  initial begin
    bit r_fire, b_fire, cpu_parallel;
    int data_bursts_done, owners;
    legacy = $test$plusargs("legacy");
    @(negedge clk);
    reset = 0;
    while (cycle < 15000) begin
      ddr.arready = $urandom_range(5) != 0;
      ddr.awready = $urandom_range(4) != 0;
      // Fill the W FIFO while AW continues. Subsequent W beats stall randomly.
      ddr.wready = cycle >= 20 && data_q.size() != 0 && $urandom_range(7) != 0;
      if (r_fire) ddr.rvalid = 0;
      if (b_fire) ddr.bvalid = 0;
      if (!ddr.rvalid) offer_response(0);
      if (!ddr.bvalid) offer_response(1);
      @(posedge clk);
      owners = aw.sum() - data_bursts_done;
      if (!legacy && owners == 8 && (cpu.awready || dma.awready))
        $fatal(1, "accepted AW with a full W owner FIFO");
      if (owners > peak_w_fifo) peak_w_fifo = owners;
      r_fire = ddr.rvalid && ddr.rready;
      b_fire = ddr.bvalid && ddr.bready;
      if (r_fire) begin
        if (ddr.rlast) void'(read_q[ddr.rid].pop_front());
        else read_q[ddr.rid][0].beat_idx++;
      end
      if (b_fire) void'(response_q[ddr.bid].pop_front());
      if (ddr.arvalid && ddr.arready) begin
        automatic burst_t txn = address(0);
        read_q[txn.id].push_back(txn);
        if (read_q[txn.id].size() > peak_per_id) peak_per_id = read_q[txn.id].size();
        arseq[txn.owner]++;
      end
      if (ddr.awvalid && ddr.awready) begin
        automatic burst_t txn = address(1);
        data_q.push_back(txn);
        awseq[txn.owner]++;
      end
      if (ddr.wvalid && ddr.wready) begin
        automatic burst_t txn = data_q[0];
        if (ddr.wdata != payload(
                txn.seq, txn.owner, txn.beat_idx
            ) || ddr.wlast != (txn.beat_idx + 1 == beats(
                txn.seq
            )) || ddr.wstrb != (Bytes'('1) >> txn.beat_idx))
          $fatal(1, "write data/owner mismatch seq=%d beat=%d", txn.seq, txn.beat_idx);
        if (ddr.wlast) begin
          data_bursts_done++;
          void'(data_q.pop_front());
          txn.due = cycle + 20;
          response_q[txn.id].push_back(txn);
        end else data_q[0].beat_idx++;
      end
      @(negedge clk);
      cycle++;
      if (ar[0] - r[0] >= 8 && ar[1] > r[1]) cpu_parallel = 1;
      if (ar[0] - r[0] > peak_cpu_reads) peak_cpu_reads = ar[0] - r[0];
      if (ar[1] - r[1] > peak_dma_reads) peak_dma_reads = ar[1] - r[1];
      if (aw.sum() - b.sum() > peak_writes) peak_writes = aw.sum() - b.sum();
      if (r_cycles == 0 && r.sum() == 2 * Requests) r_cycles = cycle;
      if (b_cycles == 0 && b.sum() == 2 * Requests) b_cycles = cycle;
      if (r_cycles != 0 && b_cycles != 0) begin
        $display("DDR cycles R=%0d B=%0d peak CPU/DMA R=%0d/%0d writes=%0d per-ID R=%0d FIFO=%0d",
                 r_cycles, b_cycles, peak_cpu_reads, peak_dma_reads, peak_writes, peak_per_id,
                 peak_w_fifo);
        if (!legacy) begin
          if (!early_done || !cpu_parallel || peak_per_id != 8)
            $fatal(1, "missing independent address or read concurrency coverage");
          if (peak_w_fifo != 8 || peak_writes < 8) $fatal(1, "missing write credit coverage");
        end
        // Serialized bursts each incur at least 20 cycles before the response.
        if (!legacy && 5 * cycle > 2 * Requests * 20) $fatal(1, "bandwidth regression");
        $display("PASS tb_axi4_dma_arb");
        $finish;
        break;
      end
    end
    if (r_cycles == 0 || b_cycles == 0) $fatal(1, "DDR timeout");
  end
endmodule
