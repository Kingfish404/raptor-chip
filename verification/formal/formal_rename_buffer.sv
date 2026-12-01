// Ordered stream model for the registered rename output. Handshakes are
// prefix transfers; each payload bit can independently take either value.
module formal_rename_buffer #(
    parameter int Width = 4,
    localparam int Depth = 3 * Width,
    localparam int CountBits = $clog2(Depth + 1)
) (
    input logic clock,
    reset,
    flush,
    input logic in_data[Width],
    input logic in_valid[Width],
    input logic out_ready[Width],
    output logic correct
);
  logic out_valid[Width], out_data[Width], in_ready[Width], empty;
  rapt_rename_buffer #(
      .ItemT(logic),
      .Width(Width)
  ) dut (
      .*
  );

  logic [Depth-1:0] fifo, next_fifo;
  logic [CountBits-1:0] count;
  int unsigned pop, push;
  always_comb begin
    pop = 0;
    push = 0;
    for (int s = 0; s < Width; s++) begin
      pop += int'(out_valid[s] && out_ready[s]);
      push += int'(in_valid[s] && in_ready[s]);
    end
    next_fifo = fifo >> pop;
    for (int s = 0; s < Width; s++) if (s < push) next_fifo[int'(count)-pop+s] = in_data[s];
  end
  always_ff @(posedge clock) begin
    if (reset || flush) count <= '0;
    else begin
      count <= CountBits'(int'(count) + push - pop);
      fifo  <= next_fifo;
    end
  end
  for (genvar s = 1; s < Width; s++) begin : g_prefix
    always_comb begin
      assume (!in_valid[s] || in_valid[s-1]);
      assume (!out_ready[s] || out_ready[s-1]);
    end
  end

  // Relate all occupied lanes to the flat FIFO, including groups waiting
  // behind the front registers. This strengthens induction after pointer wrap.
  wire second_row = !dut.read_row;
  int unsigned front, first, second;
  logic past_valid = 0;
  always_ff @(posedge clock) past_valid <= 1;
  always_comb begin
    front = int'(dut.count);
    first = dut.spill_count > 0 ? int'(dut.spill[dut.read_row].count) - int'(dut.read_offset) : 0;
    second = dut.spill_count > 1 ? int'(dut.spill[second_row].count) : 0;
    correct = front <= Width && first <= Width && second <= Width && dut.spill_count <= 2;
    correct &= dut.spill_count != 0 || dut.read_offset == 0;
    correct &= int'(count) == front + first + second && empty == (count == 0);
    correct &= (front != 0 || empty) && (dut.read_row != dut.write_row) == (dut.spill_count == 1);
    correct &= (first != 0) == (dut.spill_count != 0) && (second != 0) == (dut.spill_count == 2);
    for (int s = 0; s < Width; s++) begin
      correct &= in_ready[s] == (!reset && !flush && dut.spill_count < 2);
      correct &= out_valid[s] == (!reset && !flush && s < front);
      if (s < front) correct &= out_data[s] == fifo[s];
      if (s < first)
        correct &= dut.spill[dut.read_row].lane[s+int'(dut.read_offset)] == fifo[front+s];
      if (s < second) correct &= dut.spill[second_row].lane[s] == fifo[front+first+s];
    end
    correct |= !past_valid;
  end
endmodule
