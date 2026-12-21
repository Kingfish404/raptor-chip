// Packet hints read the pre-edge word even on a simultaneous update to that row.
// The logical write updates validity immediately. Retire its payload to SRAM
// one edge later, so the only newer word missing from RAM is in pending_data.
// On a hit there, suppress the physical read and forward that word instead.
module rapt_ifu_hint_table #(
    parameter int IndexBits = 11,
    parameter int DataBits = 42
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    input logic clear,
    input logic [IndexBits-1:0] read_index,
    output logic read_valid,
    output logic [DataBits-1:0] read_data,
    input logic write_valid,
    input logic [IndexBits-1:0] write_index,
    input logic [DataBits-1:0] write_data
);
  if (IndexBits < 9 || IndexBits > 11) begin : g_bad_depth
    $error("RAPT_IFU_HINT_BITS must be 9, 10 or 11");
  end

  wire [IndexBits-1:0] valid_index[1];
  logic valid_bit[1];
  wire unused_old_valid;
  assign valid_index[0] = read_index;
  rapt_bulk_clear_bits #(
      .Entries(1 << IndexBits),
      .GroupBits(5)
  ) hint_valids (
      .clock,
      .clear,
      .read_index(valid_index),
      .read_bit(valid_bit),
      .write_valid,
      .write_index,
      .write_bit(1'b1),
      .write_old_bit(unused_old_valid)
  );

  logic pending_valid, forward_q;
  logic [IndexBits-1:0] pending_index;
  logic [DataBits-1:0] pending_data, forward_data_q, ram_data;
  wire forward = pending_valid && read_index == pending_index;
  always_ff @(posedge clock) begin
    read_valid <= valid_bit[0];
    forward_q <= forward;
    forward_data_q <= pending_data;
    // Clear cancels this edge's write. An older write may drain, but cannot
    // restore validity or change the pre-clear response sampled at this edge.
    pending_valid <= write_valid && !clear;
    pending_index <= write_index;
    pending_data <= write_data;
  end
  assign read_data = forward_q ? forward_data_q : ram_data;

  rapt_sram_1r1w #(
      .ADDR_WIDTH(IndexBits),
      .DATA_WIDTH(DataBits)
  ) payload (
      .sram_ctrl_i,
      .clock,
      .ren(!forward),
      .raddr(read_index),
      .rdata(ram_data),
      .wen(pending_valid),
      .waddr(pending_index),
      .wdata(pending_data),
      .bwe('1)
  );
endmodule
