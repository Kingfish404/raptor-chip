`include "rapt.svh"

module formal_debug_trigger_decode #(
    parameter int Width = rapt_pkg::DecodeWidth,
    parameter int PcW = `RAPT_PC_BITS_OF(`RAPT_XLEN)
) (
    input logic clock,
    reset,
    input logic [1:0] enable,
    input logic [1:0][PcW-1:0] address,
    input logic valid[Width],
    input rapt_pkg::fetch_slot_t slots[Width],
    input rapt_pkg::decoded_slot_t decoded[Width]
);
  logic sampled = 0;
  always_ff @(posedge clock) begin
    if (!sampled) assume (reset);
    sampled <= 1;
  end
  for (genvar s = 0; s < Width; s++) begin : g_lane
    wire hit = (enable[0] && address[0] == slots[s].pc)
        || (enable[1] && address[1] == slots[s].pc);
    wire breakpoint = decoded[s].uop.trap && decoded[s].uop.cause == `RAPT_CAUSE_BREAKPOINT;
    wire side_effect = decoded[s].uop.execute.memory.load || decoded[s].uop.execute.memory.store
        || decoded[s].uop.rd != 0;
    always_ff @(posedge clock) begin
      if (!reset && valid[s]) begin
        if (hit) begin
          EXACT_PC : assert (breakpoint && !side_effect && decoded[s].uop.pc == slots[s].pc);
        end
        if (!slots[s].trap && breakpoint) NO_FALSE_HIT : assert (hit);
      end
    end
    if (s == 0) begin : g_oldest
      wire low_alias = enable[0] && address[0][5:1] == slots[s].pc[5:1];
      always_ff @(posedge clock) begin
        HIT_WITNESS : cover (sampled && !reset && valid[s] && hit && breakpoint);
        ALIAS_WITNESS : cover (sampled && !reset && valid[s] && low_alias && !hit && !breakpoint);
      end
    end
  end
endmodule

bind rapt_idu formal_debug_trigger_decode #(
    .Width(Width),
    .PcW(PcW)
) trigger_contract (
    .clock,
    .reset,
    .enable(csr_bcast.trigger_enable),
    .address(csr_bcast.trigger_pc),
    .valid(idu_rnu.valid),
    .slots,
    .decoded
);
