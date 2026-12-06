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
  logic [DataBits-1:0] reference, read_data[ReadPorts];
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
  assign correct = !known || ((&match) && (&state_ok));
endmodule

// A partial update can merge with an earlier counter or usefulness write. Compare
// both fields against a reference row while the circular history wraps and ages.
module formal_tage_forward (
    input logic clock,
    reset,
    retire,
    write_data_valid,
    write_u_valid,
    write_u,
    input logic [2:0] index,
    choose_row,
    write_data,
    output logic correct
);
  localparam int SlotBits = 2;
  localparam int Slots = 1 << SlotBits;
  logic [SlotBits-1:0] slot;
  logic full, epoch, data_hit, u_hit, u;
  logic [2:0] data, watched, ref_data;
  logic ref_data_valid, ref_u_valid, ref_u;
  logic [SlotBits:0] data_age, u_age;
  wire advance = retire && !reset;
  wire age = &slot;
  rapt_tage_forward #(
      .IndexBits(3),
      .DataBits(3),
      .SlotBits(SlotBits)
  ) dut (
      .*
  );
  always_ff @(posedge clock) begin
    if (reset) begin
      watched <= choose_row;
      slot <= 0;
      full <= 0;
      epoch <= 0;
      ref_data_valid <= 0;
      ref_u_valid <= 0;
      ref_u <= 0;
      data_age <= Slots;
      u_age <= Slots;
    end else if (advance) begin
      slot <= slot + 1'b1;
      if (age) begin
        full <= 1;
        epoch <= !epoch;
      end
      if (data_age < Slots) data_age <= data_age + 1'b1;
      if (u_age < Slots) u_age <= u_age + 1'b1;
      if (index == watched && write_data_valid) begin
        ref_data_valid <= 1;
        ref_data <= write_data;
        data_age <= 0;
      end
      if (index == watched && write_u_valid) begin
        ref_u_valid <= 1;
        ref_u <= write_u;
        u_age <= 0;
      end
      if (age) ref_u <= 0;
    end
  end
  assign correct = index != watched ||
      ((!data_hit || (ref_data_valid && data == ref_data)) &&
       (!u_hit || (ref_u_valid && u == ref_u)) &&
       (data_age >= Slots || data_hit) && (u_age >= Slots || u_hit));
endmodule
