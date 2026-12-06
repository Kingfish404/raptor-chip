`include "rapt.svh"

// Bounded transaction on the actual 64-word FPRF. All destinations, the
// checkpoint lane, and the observed architectural register are symbolic.
module formal_fp_checkpoint #(
    parameter int Width = 2,
    localparam int LaneBits = rapt_pkg::index_bits(Width)
) (
    input logic clock,
    reset,
    input logic [Width-1:0][4:0] rd,
    input logic [4:0] query,
    input logic [LaneBits-1:0] pick,
    output logic correct,
    observed
);
  import rapt_pkg::*;
  localparam int Entries = 1 << $clog2(2 * Width + 1);
  typedef logic [index_bits(Entries)-1:0] owner_t;
  logic [2:0] phase;
  logic [Width-1:0][4:0] names;
  logic [LaneBits-1:0] saved_lane;
  wire [LaneBits-1:0] lane = int'(pick) < Width ? pick : '0;
  always_ff @(posedge clock) begin
    if (reset) phase <= '0;
    else if (phase != 5) phase <= phase + 1'b1;
    if (phase == 0) begin
      names <= rd;
      saved_lane <= lane;
    end
  end

  uop_t uops[Width];
  logic valid[Width], ready[Width], save[Width], commit[Width];
  owner_t owner[Width], retired[Width];
  rob_generation_t generation[Width];
  branch_checkpoint_t id[Width];
  completion_t wb[Width];
  fp_sources_t sources[Width], read_source[1];
  fp_phys_t destination[Entries], expected;
  logic [Entries-1:0] younger;
  logic [2:0] read_used[1];
  logic [63:0] scalar;
  for (genvar i = 0; i < Width; i++) begin : g_stimulus
    always_comb begin
      uops[i] = '0;
      uops[i].execute.fp.valid = 1;
      uops[i].execute.fp.op = `RAPT_FP_OP_FADD_D;
      uops[i].execute.fp.rd = rd[i];
      uops[i].execute.fp.rs1 = query;
      wb[i] = '0;
      wb[i].valid = phase == 1 || phase == 2;
      wb[i].dest = phase == 1 ? rob_index_t'(i) : rob_index_t'(Width + i);
      wb[i].fp_wen = 1'b1;
      wb[i].fp_result = phase == 1 ? 64'(i + 1) : '1;
    end
    assign valid[i] = phase < 2 || (phase == 4 && i == 0);
    assign owner[i] = phase == 0 ? owner_t'(i)
        : phase == 1 ? owner_t'(Width + i) : owner_t'(2 * Width);
    assign save[i] = phase == 0 && lane == LaneBits'(i);
    assign id[i] = '0;
    assign generation[i] = '0;
    assign commit[i] = phase == 3 && i == 0;
    assign retired[i] = owner_t'(i);
  end
  for (genvar e = 0; e < Entries; e++) begin : g_kill
    assign younger[e] = e > int'(saved_lane);
  end
  assign read_used[0] = '0;
  assign read_source[0] = '0;

  rapt_fp_registers #(
      .Entries(Entries),
      .AllocateWidth(Width),
      .CommitWidth(Width),
      .CompletionPorts(Width),
      .ReadPorts(1),
      .StoreSources(1'b0),
      .ScalarRs1Port(1'b1)
  ) dut (
      .dbg_sel(1'b0),
      .dbg_we(1'b0),
      .dbg_addr('0),
      .dbg_wdata('0),
      .dbg_rdata(),
      .clock,
      .reset,
      .flush(1'b0),
      .allocate_uop(uops),
      .allocate_valid(valid),
      .allocate_ready(ready),
      .allocate_index(owner),
      .allocate_source(sources),
      .allocate_generation(generation),
      .source_allocate_index(owner),
      .source_read_index(owner),
      .resident_source(),
      .checkpoint_valid(save),
      .checkpoint_id(id),
      .rewind(phase == 3),
      .restore_id('0),
      .younger,
      .owner_pr(destination),
      .read_source,
      .read_used,
      .read_wait(),
      .read_value(),
      .scalar_address(query),
      .scalar_value(scalar),
      .completion(wb),
      .commit_valid(commit),
      .commit_index(retired),
      .commit_writer()
  );

  always_comb begin
    expected = fp_phys_t'(query);
    for (int i = 0; i < Width; i++) begin
      if (i <= int'(saved_lane) && names[i] == query) expected = fp_phys_t'(32 + i);
    end
    correct = phase != 4 || (ready[0] && sources[0][0] == expected
        && scalar == (names[0] == query ? 64'd1 : 64'd0));
    if (phase == 5) correct &= destination[2*Width] == fp_phys_t'(33 + int'(saved_lane));
  end
  assign observed = phase == 5;
endmodule
