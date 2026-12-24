// Compare all physical hazard ports with a two-entry, shifting reference FIFO.
module formal_l1d_wb_lines #(
    parameter int Xlen = 64,
    parameter int Words = 64 / (Xlen / 8)
) (
    input logic clock,
    reset,
    capture,
    accept,
    response,
    error_response,
    input logic [Xlen-1:0] addr,
    read_addr,
    miss_addr,
    input logic [Xlen-1:6] store_line,
    fill_line,
    target_line,
    input logic [Words-1:0] dirty
);
  localparam int CountBits = $clog2(Words + 1);
  logic ready, valid, busy, failed;
  logic read_hit, miss_hit, store_hit, fill_hit, target_hit;
  rapt_l1d_writeback #(
      .Xlen(Xlen),
      .LineWords(Words),
      .Entries(2),
      .Pipelined(1)
  ) dut (
      .clock,
      .reset,
      .capture_valid(capture),
      .capture_probe(1'b0),
      .capture_ready(ready),
      .capture_addr(addr),
      .capture_dirty(dirty),
      .capture_data('0),
      .busy,
      .error(failed),
      .retry(1'b0),
      .write_valid(valid),
      .write_addr(),
      .write_data(),
      .write_line(),
      .write_accept(accept),
      .write_ready(response),
      .write_error(error_response),
      .read_addr,
      .miss_addr,
      .store_line,
      .fill_line,
      .target_line,
      .read_match(read_hit),
      .miss_match(miss_hit),
      .store_match(store_hit),
      .fill_match(fill_hit),
      .target_match(target_hit)
  );
  logic [1:0] count;
  logic [Xlen-1:6] first, second;
  logic [CountBits-1:0] first_words, second_words;
  wire push = capture && ready && |dirty;
  wire retire = response && !failed && !error_response && count != 0;
  wire pop = retire && first_words == 1;
  function automatic logic pending(input logic [Xlen-1:6] line);
    return (count != 0 && first == line) || (count == 2 && second == line);
  endfunction
  logic started = 1'b0;
  always_ff @(posedge clock) begin
    if (!started) assume (reset);
    started <= 1;
    if (reset) count <= 0;
    else begin
      assert (count == dut.count);
      assert ((dut.tail == dut.head) == (count != 1));
      assert ((|dut.dirty[dut.head]) == (count != 0));
      assert ((|dut.dirty[!dut.head]) == (count == 2));
      if (count != 0) begin
        assert (dut.line_addr_q[dut.head] == first);
        assert ($countones(dut.dirty[dut.head]) == int'(first_words));
      end
      if (count == 2) begin
        assert (dut.line_addr_q[!dut.head] == second);
        assert ($countones(dut.dirty[!dut.head]) == int'(second_words));
      end
      assert (count <= 2 && busy == (count != 0));
      assert (read_hit == pending(read_addr[Xlen-1:6]));
      assert (miss_hit == pending(miss_addr[Xlen-1:6]));
      assert (store_hit == pending(store_line));
      assert (fill_hit == pending(fill_line));
      assert (target_hit == pending(target_line));
      if (push && !pop) count <= count + 1'b1;
      if (pop && !push) count <= count - 1'b1;
      if (retire) first_words <= first_words - 1'b1;
      if (pop && count == 2) begin
        first <= second;
        first_words <= second_words;
      end
      if (push && (count == 0 || pop)) begin
        first <= addr[Xlen-1:6];
        first_words <= CountBits'($countones(dirty));
      end else if (push) begin
        second <= addr[Xlen-1:6];
        second_words <= CountBits'($countones(dirty));
      end
      cover (count == 2 && first != second && read_hit && !miss_hit);
    end
  end
endmodule
