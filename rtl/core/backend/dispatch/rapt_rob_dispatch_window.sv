`include "rapt.svh"

// Registered ROB dispatch window. This retimes rapt_rob_dispatch_select's
// age ranking across the clock edge: at the end of each cycle the oldest
// pending owners that were not accepted are ranked and captured together
// with their immutable steering payload (domain and spill slot). The next
// cycle steers from registers, so the full-ROB rank/compaction tree is no
// longer in series with domain steering, operand reads and queue writes.
//
// Candidate lanes keep age order:
//   [0, Resident)                 ranked resident owners (registered)
//   [Resident, Resident+Width)    last cycle's unaccepted allocations
//   [Resident+Width, ScanEntries) this cycle's allocations (live)
// Allocation lanes are younger than every resident owner. They are offered
// only when the registered window covered every remaining pending owner, so
// a younger uop never passes an invisible older owner of the same domain.
module rapt_rob_dispatch_window #(
    parameter int unsigned Entries = rapt_pkg::ROBEntries,
    parameter int unsigned Width = rapt_pkg::DispatchWidth,
    parameter int unsigned ScanEntries = 3 * Width,
    parameter int unsigned IndexBits = rapt_pkg::index_bits(Entries),
    parameter int unsigned PayloadBits = 1,
    parameter bit AllocationBypass = 1'b1
) (
    input logic clock,
    input logic reset,
    input logic flush,
    // Raw ROB_DP occupancy ranks the window; the live eligibility vector
    // additionally applies the recovery fence when a lane is offered.
    input logic [Entries-1:0] pending,
    input logic [Entries-1:0] eligible,
    input logic [IndexBits-1:0] head,
    input logic [PayloadBits-1:0] entry_payload[Entries],
    input logic incoming_valid[Width],
    input logic [IndexBits-1:0] incoming_index[Width],
    input logic [PayloadBits-1:0] incoming_payload[Width],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic endpoint_ready[ScanEntries],
    /* verilator lint_on UNUSEDSIGNAL */
    output logic candidate_valid[ScanEntries],
    output logic [IndexBits-1:0] candidate_index[ScanEntries],
    output logic [PayloadBits-1:0] candidate_payload[ScanEntries],
    output logic candidate_incoming[ScanEntries],
    output logic [rapt_pkg::index_bits(Width)-1:0] candidate_source_slot[ScanEntries],
    output logic accepted[ScanEntries],
    output int unsigned candidate_count,
    output int unsigned accepted_count,
    output int unsigned bypass_count,
    output logic oldest_blocked,
    // Immutable payload reads may finish alongside the next owner selection.
    output logic prefetch_valid[ScanEntries-2*Width],
    output logic [PayloadBits-1:0] prefetch_payload[ScanEntries-2*Width]
);
  localparam int unsigned Resident = ScanEntries - 2 * Width;
  localparam int unsigned CarryBase = Resident;
  localparam int unsigned IncomingBase = Resident + Width;
  localparam int unsigned ActiveScanEntries = AllocationBypass ? ScanEntries : IncomingBase;
  localparam int unsigned SourceSlotBits = rapt_pkg::index_bits(Width);
  // One extra rank detects owners beyond the window.
  localparam int unsigned NumRank = Resident + 1;

  if (!(Entries > 0 && Width > 0 && ScanEntries > 2 * Width)) begin : g_invalid_config_0
    $error("Invalid rapt_rob_dispatch_window configuration");
  end
  if (!(Resident <= Entries && (1 << IndexBits) >= Entries)) begin : g_invalid_config_1
    $error("Invalid rapt_rob_dispatch_window configuration");
  end

  logic window_valid_q[Resident];
  logic [IndexBits-1:0] window_index_q[Resident];
  logic [PayloadBits-1:0] window_payload_q[Resident];
  logic carry_valid_q[Width];
  logic [IndexBits-1:0] carry_index_q[Width];
  logic [PayloadBits-1:0] carry_payload_q[Width];
  logic complete_q;

  // ---- Current-cycle lanes: registered state plus live allocations ----
  for (genvar r = 0; r < Resident; r++) begin : g_window_lane
    assign candidate_valid[r] = window_valid_q[r] && eligible[window_index_q[r]];
    assign candidate_index[r] = window_index_q[r];
    assign candidate_payload[r] = window_payload_q[r];
    assign candidate_incoming[r] = 1'b0;
    assign candidate_source_slot[r] = '0;
  end
  for (genvar w = 0; w < Width; w++) begin : g_allocation_lane
    assign candidate_valid[CarryBase+w] = complete_q && carry_valid_q[w]
        && eligible[carry_index_q[w]];
    assign candidate_index[CarryBase+w] = carry_index_q[w];
    assign candidate_payload[CarryBase+w] = carry_payload_q[w];
    assign candidate_incoming[CarryBase+w] = 1'b0;
    assign candidate_source_slot[CarryBase+w] = '0;
    assign candidate_valid[IncomingBase+w] = AllocationBypass && complete_q && incoming_valid[w];
    assign candidate_index[IncomingBase+w] = AllocationBypass ? incoming_index[w] : '0;
    assign candidate_payload[IncomingBase+w] = AllocationBypass ? incoming_payload[w] : '0;
    assign candidate_incoming[IncomingBase+w] = AllocationBypass;
    assign candidate_source_slot[IncomingBase+w] = AllocationBypass ? SourceSlotBits'(w) : '0;
  end

  always_comb begin
    automatic logic blocked_older;
    for (int s = 0; s < ScanEntries; s++) accepted[s] = 1'b0;
    candidate_count = 0;
    accepted_count = 0;
    bypass_count = 0;
    blocked_older = 1'b0;
    for (int s = 0; s < ActiveScanEntries; s++) begin
      accepted[s] = candidate_valid[s] && endpoint_ready[s];
      candidate_count += int'(candidate_valid[s]);
      if (accepted[s]) begin
        accepted_count++;
        if (blocked_older) bypass_count++;
      end
      blocked_older |= candidate_valid[s] && !endpoint_ready[s];
    end
    oldest_blocked = candidate_valid[0] && !endpoint_ready[0];
  end

  // ---- Next window: rank owners that remain pending after this edge ----
  logic [Entries-1:0] fired;
  logic [Entries-1:0] remaining;
  always_comb begin
    fired = '0;
    for (int s = 0; s < IncomingBase; s++) if (accepted[s]) fired[candidate_index[s]] = 1'b1;
  end
  assign remaining = pending & ~fired;

  // Rotate occupancy to age order, with age zero at the head.
  logic [2*Entries-1:0] remaining_doubled, remaining_shifted;
  logic [Entries-1:0] age_pending;
  assign remaining_doubled = {remaining, remaining};
  assign remaining_shifted = remaining_doubled >> head;
  assign age_pending = remaining_shifted[Entries-1:0];

  // Each bit k records whether the prefix contains at least k+1 owners.
  // Merge adjacent prefixes using only threshold tests. There is no carry
  // propagation or saturation comparison between levels.
  localparam int RankLevels = $clog2(Entries);
  typedef logic [NumRank-1:0] thresholds_t;
  function automatic thresholds_t merge_counts(input thresholds_t left, input thresholds_t right);
    thresholds_t merged;
    merged = left | right;
    for (int k = 1; k < NumRank; k++) merged |= {NumRank{left[k-1]}} & (right << k);
    return merged;
  endfunction

  // Sklansky prefix tree. The upper half of each group includes the
  // complete lower half, even when the final group is short.
  for (genvar level = 0; level <= RankLevels; level++) begin : g_prefix
    thresholds_t count[Entries];
    if (level == 0) begin : g_leaf
      for (genvar e = 0; e < Entries; e++) begin : g_entry
        assign count[e] = NumRank'(age_pending[e]);
      end
    end else begin : g_merge
      localparam int Half = 1 << (level - 1);
      for (genvar e = 0; e < Entries; e++) begin : g_entry
        wire thresholds_t partial = g_prefix[level-1].count[e];
        if ((e & Half) == 0) begin : g_lower
          assign count[e] = partial;
        end else begin : g_upper
          localparam int Mid = (e / Half) * Half;
          assign count[e] = merge_counts(g_prefix[level-1].count[Mid-1], partial);
        end
      end
    end
  end

  // The first prefix to reach each threshold identifies that rank.
  logic ranked_found[NumRank];
  logic [IndexBits-1:0] ranked_age[NumRank];
  for (genvar r = 0; r < NumRank; r++) begin : g_rank_hit
    logic [Entries-1:0] reached, hit;
    for (genvar e = 0; e < Entries; e++) begin : g_entry
      assign reached[e] = g_prefix[RankLevels].count[e][r];
    end
    assign ranked_found[r] = reached[Entries-1];
    assign hit = reached & ~(reached << 1);
    always_comb begin
      ranked_age[r] = '0;
      for (int e = 0; e < Entries; e++) ranked_age[r] |= {IndexBits{hit[e]}} & IndexBits'(e);
    end
  end

  logic [IndexBits-1:0] next_index[Resident];
  logic [PayloadBits-1:0] next_payload[Resident];
  for (genvar r = 0; r < Resident; r++) begin : g_rank
    assign prefetch_valid[r] = ranked_found[r];
    assign prefetch_payload[r] = next_payload[r];
    // Invalid ranks may read arbitrary payload; validity is registered separately.
    assign next_payload[r] = entry_payload[next_index[r]];
    always_comb begin
      automatic logic [IndexBits:0] physical_sum;
      physical_sum = {1'b0, head} + {1'b0, ranked_age[r]};
      next_index[r] = physical_sum >= (IndexBits + 1)'(Entries)
          ? IndexBits'(physical_sum - (IndexBits + 1)'(Entries)) : IndexBits'(physical_sum);
    end
  end

  always_ff @(posedge clock) begin
    if (reset || flush) begin
      complete_q <= 1'b1;
      for (int r = 0; r < Resident; r++) window_valid_q[r] <= 1'b0;
      for (int w = 0; w < Width; w++) carry_valid_q[w] <= 1'b0;
    end else begin
      // Owners beyond the window are older than every allocation lane.
      complete_q <= !ranked_found[Resident];
      for (int r = 0; r < Resident; r++) begin
        window_valid_q[r] <= ranked_found[r];
        window_index_q[r] <= next_index[r];
        window_payload_q[r] <= next_payload[r];
      end
      // Allocations become ROB_DP on this edge unless an endpoint took them.
      for (int w = 0; w < Width; w++) begin
        carry_valid_q[w] <= incoming_valid[w] && !(AllocationBypass && accepted[IncomingBase+w]);
        carry_index_q[w] <= incoming_index[w];
        carry_payload_q[w] <= incoming_payload[w];
      end
    end
  end

`ifdef RAPT_SVA_ACTIVE
  // A registered owner must still be pending when offered; only the
  // recovery fence (eligible) may hide it.
  for (genvar r = 0; r < Resident; r++) begin : g_window_contract
    wire owner_valid = window_valid_q[r];
    wire owner_pending = pending[window_index_q[r]];
    `RAPT_SVA_IMPLY(clock, reset || flush, ROB_WINDOW_OWNER_PENDING, owner_valid, owner_pending)
  end
  for (genvar w = 0; w < Width; w++) begin : g_carry_contract
    wire owner_valid = carry_valid_q[w];
    wire owner_pending = pending[carry_index_q[w]];
    `RAPT_SVA_IMPLY(clock, reset || flush, ROB_WINDOW_CARRY_PENDING, owner_valid, owner_pending)
  end
`endif
endmodule
