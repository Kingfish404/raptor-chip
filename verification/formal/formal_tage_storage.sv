// All query positions must read the same word as an independently indexed table.
// The watched bank/row relation makes that property inductive across writes.
module formal_tage_banks #(
    parameter int ReadPorts = 3,
    parameter bit Arbitrary = 0,
    parameter int IndexBits = 5,
    parameter int DataBits = 3
) (
    input logic clock,
    reset,
    write_valid,
    input logic [IndexBits-1:0] read_pc,
    hash,

    write_index,
    choose_index,
    input logic [IndexBits-1:0] arbitrary_index[ReadPorts],
    input logic [DataBits-1:0] write_data,
    output logic correct
);
  localparam int BankBits = $clog2(ReadPorts);
  localparam int Banks = 1 << BankBits;
  logic [IndexBits-1:0] watched, read_index[ReadPorts];
  logic [DataBits-1:0] reference, read_data[ReadPorts], write_old_data;
  logic known;
  logic [ReadPorts-1:0] match;
  logic [Banks-1:0] state_ok;
  rapt_tage_table #(
      .IndexBits(IndexBits),
      .DataBits(DataBits),
      .ReadPorts(ReadPorts),
      .Positional(!Arbitrary)
  ) dut (
      .*
  );
  for (genvar r = 0; r < ReadPorts; r++) begin : g_read
    assign read_index[r] = Arbitrary ? arbitrary_index[r] : (read_pc + IndexBits'(r)) ^ hash;
    assign match[r] = read_index[r] != watched || read_data[r] == reference;
  end
  for (genvar b = 0; b < Banks; b++) begin : g_relation
    if (Arbitrary) begin : g_independent
      assign state_ok[b] = dut.g_independent.words[watched] == reference;
    end else begin : g_positional
      assign state_ok[b] = watched[BankBits-1:0] != BankBits'(b)
        || dut.g_positional.g_bank[b].words[watched[IndexBits-1:BankBits]] == reference;
    end
  end
  always_ff @(posedge clock) begin
    if (reset) begin
      known <= 0;
      watched <= choose_index;
    end else if (write_valid && write_index == watched) begin
      known <= 1;
      reference <= write_data;
    end
  end
  // Even a write to the watched row must expose the previous payload
  // combinationally. The next cycle must see the new value on every port.
  wire write_match = write_index != watched || write_old_data == reference;
  assign correct = !known || ((&match) && (&state_ok) && write_match);
endmodule

// Compare the pre-write validity/usefulness bit and an independent prediction
// read against a flat resettable bitmap. Include clears coincident with writes.
module formal_tage_bits (
    input logic clock,
    reset,
    clear,
    write_valid,
    write_bit,
    input logic [3:0] query,
    write_index,
    output logic correct
);
  logic [3:0] read_index[1];
  logic read_bit[1], write_old_bit;
  logic [15:0] expected;
  logic [3:0] group_ok[2];
  assign read_index[0] = query;
  rapt_bulk_clear_bits #(
      .Entries(16),
      .GroupBits(2)
  ) dut (
      .clear(reset || clear),
      .*
  );
  always_ff @(posedge clock) begin
    if (reset || clear) expected <= '0;
    else if (write_valid) expected[write_index] <= write_bit;
  end
  for (genvar r = 0; r < 2; r++) begin : g_copy
    for (genvar g = 0; g < 4; g++) begin : g_group
      wire [3:0] word = dut.group_live[g] ? dut.g_copy[r].words[g] : '0;
      assign group_ok[r][g] = word == expected[4*g+:4];
    end
  end
  assign correct = reset || ((&group_ok[0]) && (&group_ok[1])
      && read_bit[0] == expected[query] && write_old_bit == expected[write_index]);
endmodule
