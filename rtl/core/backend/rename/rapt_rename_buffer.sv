`include "rapt.svh"

// Registered output lanes for ROB allocation. Full groups pass directly from
// rename to these registers. A stalled or partially consumed group can have
// two younger groups buffered in arrival order, each written without rotation.
module rapt_rename_buffer #(
    parameter type ItemT = logic [31:0],
    parameter int Width = rapt_pkg::RenameWidth
) (
    input logic clock,
    reset,
    flush,
    input ItemT in_data[Width],
    input logic in_valid[Width],
    output logic in_ready[Width],
    output ItemT out_data[Width],
    output logic out_valid[Width],
    input logic out_ready[Width],
    output logic empty
);
  localparam int CountBits = rapt_pkg::index_bits(Width + 1);
  typedef logic [CountBits-1:0] count_t;
  typedef struct packed {
    count_t count;
    ItemT [Width-1:0] lane;
  } group_t;

  group_t incoming, oldest;
  count_t count, consumed, kept, space, available, refill;
  count_t read_offset;
  logic [Width-1:0] accepted, retired;
  logic spill_valid, spill_ready;
  logic [1:0] spill_count;
  logic read_row, write_row;
  group_t spill[2];

  assign empty = count == 0 && spill_count == 0;
  assign spill_valid = spill_count != 0;
  assign spill_ready = spill_count < 2;
  assign oldest = spill_valid ? spill[read_row] : incoming;
  assign incoming.count = count_t'($countones(accepted));
  assign consumed = count_t'($countones(retired));
  assign kept = count - consumed;
  assign space = count_t'(Width) - kept;
  assign available = oldest.count - read_offset;
  assign refill = available < space ? available : space;
  wire load_group = spill_valid && refill == available;
  // Save a partially bypassed group with its read offset. While a group is
  // queued, all newly accepted lanes go behind it at their original positions.
  wire save_group = accepted[0] && (spill_valid || refill < incoming.count);

  for (genvar s = 0; s < Width; s++) begin : g_lane
    assign incoming.lane[s] = in_data[s];
    assign in_ready[s] = !reset && !flush && spill_ready;
    assign accepted[s] = in_valid[s] && in_ready[s];
    assign out_valid[s] = !reset && !flush && count > count_t'(s);
    assign retired[s] = out_valid[s] && out_ready[s];
    // Only a partial transfer moves an existing suffix. The allocation cone
    // sees a fixed register for every field, including the physical tags.
    localparam int LaneBits = rapt_pkg::index_bits(Width);
    wire [LaneBits-1:0] refill_lane = LaneBits'(read_offset + count_t'(s) - kept);
    always_ff @(posedge clock) begin
      if (count_t'(s) < kept) begin
        if (consumed != 0) out_data[s] <= out_data[int'(consumed)+s];
      end else if (count_t'(s) < kept + refill) begin
        out_data[s] <= oldest.lane[refill_lane];
      end
    end
  end

  always_ff @(posedge clock) begin
    if (save_group) spill[write_row] <= incoming;
    if (reset || flush) begin
      count <= '0;
      spill_count <= '0;
      read_offset <= '0;
      read_row <= 1'b0;
      write_row <= 1'b0;
    end else begin
      count <= kept + refill;
      if (load_group || (!spill_valid && !save_group)) read_offset <= '0;
      else read_offset <= read_offset + refill;
      spill_count <= spill_count + 2'(save_group) - 2'(load_group);
      if (save_group) write_row <= !write_row;
      if (load_group) read_row <= !read_row;
    end
  end
  `RAPT_SVA(clock, reset, RENAME_BUFFER_SPILL_CAPACITY, spill_count <= 2)
endmodule
