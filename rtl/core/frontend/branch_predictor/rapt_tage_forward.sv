// The index directory names the last write to a row. The circular history
// holds one slot per retirement, long enough for every older branch to retire.
// An expired pointer can only forward a record with the same full row key.
module rapt_tage_forward #(
    parameter int IndexBits = 10,
    parameter int DataBits = 3,
    parameter int SlotBits = 6
) (
    input logic clock,
    advance,
    full,
    epoch,
    input logic [SlotBits-1:0] slot,
    input logic [IndexBits-1:0] index,
    input logic write_data_valid,
    write_u_valid,
    write_u,
    input logic [DataBits-1:0] write_data,
    output logic data_hit,
    u_hit,
    u,
    output logic [DataBits-1:0] data
);
  typedef struct packed {
    logic [IndexBits-1:0] key;
    logic data_known, u_known, epoch, u;
    logic [DataBits-1:0] data;
  } entry_t;
  logic [SlotBits-1:0] latest[1<<IndexBits];
  entry_t words[1<<SlotBits], previous, next_entry;
  wire [SlotBits-1:0] last = latest[index];
  assign previous = words[last];
  // Until the first wrap only slots below the write pointer are initialized.
  // For a never-written index the directory is arbitrary. No live record
  // with that key can have known data.
  always_comb begin
    data_hit = 1'b0;
    u_hit = 1'b0;
    if ((full || last < slot) && previous.key == index) begin
      data_hit = previous.data_known;
      u_hit = previous.u_known;
    end
  end
  assign data = previous.data;
  assign u = previous.u && previous.epoch == epoch;
  always_comb begin
    next_entry = '0;
    next_entry.key = index;
    if (write_data_valid || write_u_valid) begin
      next_entry.data_known = write_data_valid || data_hit;
      next_entry.data = write_data_valid ? write_data : data;
      next_entry.u_known = write_u_valid || u_hit;
      next_entry.u = write_u_valid ? write_u : u;
      next_entry.epoch = epoch;
    end
  end
  always_ff @(posedge clock) begin
    if (advance) begin
      words[slot] <= next_entry;
      if (write_data_valid || write_u_valid) latest[index] <= slot;
    end
  end
endmodule
