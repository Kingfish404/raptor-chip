`include "rapt.svh"

// Common owner transport for pipelined and iterative execution units. Arithmetic
// returns results in launch order, but different units may complete in any order.
// Credits reserve room for every launched operation before the arithmetic starts;
// an output stall therefore never loses a one-cycle result pulse. Metadata and
// results share one owner ring with registered launch and completion boundaries.
module rapt_fu_result_queue #(
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int Depth = 8,
    parameter int Entries = rapt_pkg::CoreConfig.rob_entries,
    parameter int IndexBits = rapt_pkg::index_bits(Entries)
) (
    input logic clock,
    reset,
    flush,
    input logic cancel_valid,
    input logic [IndexBits-1:0] cancel_head,
    cancel_owner,
    input CompletionT launch,
    output logic ready,
    output logic credit_available,
    input logic result_valid,
    input logic [63:0] result,
    input logic [4:0] flags,
    output CompletionT completion,
    input logic completion_ready
);
  localparam int CountBits = $clog2(Depth + 1);
  localparam int PtrBits   = rapt_pkg::index_bits(Depth);
  localparam int WordBits  = $bits(launch.result);
  localparam int OwnerBits = $bits(launch.dest);
  logic [PtrBits-1:0] head, tail, result_head;
  logic [CountBits-1:0] count, completed;
  CompletionT owner_input;
`ifdef SYNTHESIS
  localparam int PhysDepth = (`RAPT_FPGA_LUTRAM && Depth < 32) ? 32 : Depth;
`else
  localparam int PhysDepth = Depth;
`endif
  localparam int PhysPtrBits = PhysDepth > 1 ? $clog2(PhysDepth) : 1;
  CompletionT owners[PhysDepth];
  logic [68:0] results[PhysDepth];
  logic [OwnerBits-1:0] destinations[Depth];
  logic [Depth-1:0] killed;
  logic push, capture, bypass, pop;

  function automatic logic [PtrBits-1:0] advance(input logic [PtrBits-1:0] ptr);
    return ptr == PtrBits'(Depth - 1) ? '0 : ptr + 1'b1;
  endfunction
  function automatic logic killed_now(input logic [IndexBits-1:0] owner);
    return cancel_valid && `RAPT_ROB_YOUNGER(owner, cancel_owner, cancel_head);
  endfunction

  // A credit covers an owner from launch through completion acceptance. Full
  // queues do not reclaim a departing credit until the following cycle.
  // Selection may observe capacity during recovery; only ready permits a push.
  assign ready = !reset && !flush && credit_available;
  assign push = launch.valid && ready;
  assign capture = !reset && !flush && result_valid && count > completed;
  // When no older completed entry is buffered, fall through directly to the
  // completion output without adding a registered result-queue cycle. If the
  // output is backpressured, capture still stores the result for next cycle.
  assign bypass = completed == '0 && capture;
  assign pop = !reset && !flush && (completed != '0 || bypass)
      && (completion_ready || !completion.valid);
  wire [PhysPtrBits-1:0] phys_head = PhysPtrBits'(head);
  wire [PhysPtrBits-1:0] phys_tail = PhysPtrBits'(tail);
  wire [PhysPtrBits-1:0] phys_result_head = PhysPtrBits'(result_head);
  always_comb begin
    owner_input = launch;
    // These fields are supplied by the arithmetic pulse, not stored twice.
    owner_input.dest = '0;
    owner_input.result = '0;
    owner_input.fp_result = '0;
    owner_input.fp_flags = '0;
    completion = owners[phys_head];
    completion.dest = destinations[head];
    completion.result = WordBits'(bypass ? result : results[phys_head][68:5]);
    completion.fp_result = bypass ? result : results[phys_head][68:5];
    completion.fp_flags = bypass ? flags : results[phys_head][4:0];
    // Same-cycle flush/cancellation remains the consumer's responsibility.
    completion.valid = !reset && (completed != '0 || bypass) && !killed[head];
  end

  // Completed entries form a prefix of the owner FIFO. Result arrival writes
  // only the 69-bit side-band at the oldest still-pending owner; delivery reads
  // the oldest completed owner or bypasses the registered unit output when empty.
  always_ff @(posedge clock) begin
    if (reset || flush) begin
      head <= '0;
      tail <= '0;
      result_head <= '0;
      count <= '0;
      credit_available <= 1'b1;
      completed <= '0;
    end else begin
      // Independent cursors keep occupancy arithmetic off the RAM address ports.
      if (push) tail <= advance(tail);
      if (capture) result_head <= advance(result_head);
      if (pop) head <= advance(head);
      // Mirror next occupancy so selection does not wait on a count comparison.
      if (push && !pop) credit_available <= int'(count) < Depth - 1;
      else if (pop && !push) credit_available <= 1'b1;
      count <= count + CountBits'(push) - CountBits'(pop);
      completed <= completed + CountBits'(capture) - CountBits'(pop);
    end
    if (launch.valid && credit_available) begin
      owners[phys_tail] <= owner_input;
      destinations[tail] <= launch.dest;
    end
    if (result_valid && count > completed) results[phys_result_head] <= {result, flags};
  end
  // Owner numbers need parallel recovery reads. Keep them separate so the
  // remaining metadata retains one read port and can map to FPGA LUTRAM.
  for (genvar e = 0; e < Depth; e++) begin : g_cancel
    always_ff @(posedge clock) begin
      if (reset || flush) killed[e] <= 1'b0;
      else if (push && tail == PtrBits'(e)) killed[e] <= killed_now(launch.dest);
      else if (killed_now(destinations[e])) killed[e] <= 1'b1;
    end
  end
  `RAPT_SVA_IMPLY(clock, reset || flush, FU_LAUNCH_HAS_CREDIT, launch.valid, ready)
  `RAPT_SVA_IMPLY(clock, reset || flush, FU_RESULT_HAS_OWNER, result_valid, count > completed)
  `RAPT_SVA(clock, reset || flush, FU_CREDIT_MIRRORS_COUNT,
            credit_available == (int'(count) < Depth))
  `RAPT_SVA(clock, reset || flush, FU_RESULT_CREDITS, int'(count) <= Depth && completed <= count)
  `RAPT_SVA_IMPLY(clock, reset || flush, FU_EMPTY_HEAD_MATCH, completed == '0, head == result_head)
endmodule
