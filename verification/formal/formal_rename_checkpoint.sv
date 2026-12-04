// Independent transition-system miter for rename checkpoint lifetime,
// ancestry clearing, history snapshots, and restore selection.
module formal_rename_checkpoint #(
    parameter int Entries = 4,
    parameter int RenameWidth = 2,
    parameter int ResolvePorts = 2,
    parameter int CheckpointBits = Entries > 1 ? $clog2(Entries) : 1
) (
    input logic clock,
    reset,
    flush,
    input logic redirect,
    preserve_ahead,
    input logic [Entries-1:0] ahead_mask,
    input logic [3:0] allocate_map[RenameWidth],
    input logic [3:0] allocate_free[RenameWidth],
    input logic [3:0] commit_free_mask,
    input logic allocate_valid[RenameWidth],
    input logic [CheckpointBits-1:0] allocate_id[RenameWidth],
    input logic [63:0] allocate_ghr[RenameWidth],
    input logic [7:0] allocate_phr[RenameWidth],
    input logic [3:0] allocate_ras[RenameWidth],
    input logic allocate_conditional[RenameWidth],
    input logic release_valid[ResolvePorts],
    input logic [CheckpointBits-1:0] release_id[ResolvePorts],
    input logic restore_valid,
    input logic [CheckpointBits-1:0] restore_id,
    output logic correct
);
  logic [Entries-1:0] available, live;
  logic restore_hit;
  logic [3:0] restore_map, restore_free, restore_ras;
  logic [63:0] restore_ghr;
  logic [7:0] restore_phr;
  logic restore_conditional;
  rapt_rename_checkpoint #(
      .Entries(Entries),
      .MapBits(4),
      .FreeBits(4),
      .RasBits(4),
      .RenameWidth(RenameWidth),
      .ResolvePorts(ResolvePorts),
      .CheckpointBits(CheckpointBits)
  ) dut (
      .*
  );

  logic [Entries-1:0] ref_valid, next_valid;
  logic [Entries-1:0] ref_older[Entries], next_older[Entries];
  logic [3:0] ref_map[Entries], next_map[Entries];
  logic [3:0] ref_free[Entries], next_free[Entries];
  logic [3:0] ref_ras[Entries], next_ras[Entries];
  logic [63:0] ref_ghr[Entries], next_ghr[Entries];
  logic [7:0] ref_phr[Entries], next_phr[Entries];
  logic ref_conditional[Entries], next_conditional[Entries];

  always_comb begin
    next_valid = ref_valid;
    for (int e = 0; e < Entries; e++) begin
      next_older[e] = ref_older[e];
      next_map[e] = ref_map[e];
      next_free[e] = ref_free[e] | commit_free_mask;
      next_ras[e] = ref_ras[e];
      next_ghr[e] = ref_ghr[e];
      next_phr[e] = ref_phr[e];
      next_conditional[e] = ref_conditional[e];
    end
    if (redirect) next_valid &= ~ahead_mask;
    if (restore_valid) begin
      for (int e = 0; e < Entries; e++)
      if (e == int'(restore_id) || ref_older[e][restore_id]) next_valid[e] = 0;
    end
    for (int p = 0; p < ResolvePorts; p++)
    if (release_valid[p] && !ahead_mask[release_id[p]]) begin
      next_valid[release_id[p]] = 0;
      for (int e = 0; e < Entries; e++) next_older[e][release_id[p]] = 0;
    end
    for (int s = 0; s < RenameWidth; s++)
    if (allocate_valid[s]) begin
      next_valid[allocate_id[s]] = 1;
      next_older[allocate_id[s]] = ref_valid;
      for (int p = 0; p < ResolvePorts; p++)
      if (release_valid[p] && !ahead_mask[release_id[p]])
        next_older[allocate_id[s]][release_id[p]] = 0;
      for (int prior = 0; prior < s; prior++)
      if (allocate_valid[prior]) next_older[allocate_id[s]][allocate_id[prior]] = 1;
      next_map[allocate_id[s]] = allocate_map[s];
      next_free[allocate_id[s]] = allocate_free[s];
      next_ras[allocate_id[s]] = allocate_ras[s];
      next_ghr[allocate_id[s]] = allocate_ghr[s];
      next_phr[allocate_id[s]] = allocate_phr[s];
      next_conditional[allocate_id[s]] = allocate_conditional[s];
    end
    if (reset || flush) begin
      next_valid = (!reset && preserve_ahead) ? ref_valid & ahead_mask : '0;
    end
    for (int e = 0; e < Entries; e++) next_older[e] &= next_valid;
  end

  always_ff @(posedge clock) begin
    ref_valid <= next_valid;
    for (int e = 0; e < Entries; e++) begin
      ref_older[e] <= next_older[e];
      ref_map[e] <= next_map[e];
      ref_free[e] <= next_free[e];
      ref_ras[e] <= next_ras[e];
      ref_ghr[e] <= next_ghr[e];
      ref_phr[e] <= next_phr[e];
      ref_conditional[e] <= next_conditional[e];
    end
  end

  always_comb begin
    correct = live == ref_valid && available == ~ref_valid;
    for (int e = 0; e < Entries; e++) begin
      // Invalid IDs have no age relation in the compact representation.
      // Compare every live pair against the original full ancestry matrix.
      if (ref_valid[e]) begin
        correct &= (ref_older[e] & ~ref_valid) == '0;
        correct &= dut.older_q[e] == ref_older[e];
        // A reachable age order is transitive. Prove this invariant too, so
        // induction cannot start with a cycle of live checkpoint ancestors.
        for (int a = 0; a < Entries; a++)
        for (int b = 0; b < Entries; b++)
        if (ref_older[e][a] && ref_older[a][b]) correct &= ref_older[e][b];
      end
      if (ref_valid[e]) begin
        correct &= dut.snapshot_q[e].map == ref_map[e];
        correct &= dut.free_q[e] == ref_free[e];
        correct &= dut.snapshot_q[e].ras == ref_ras[e];
        correct &= dut.snapshot_q[e].ghr == ref_ghr[e];
        correct &= dut.snapshot_q[e].phr == ref_phr[e];
        correct &= dut.snapshot_q[e].conditional == ref_conditional[e];
      end
    end
    correct &= restore_hit == (restore_valid && ref_valid[restore_id]);
    if (restore_valid && ref_valid[restore_id]) begin
      correct &= restore_map == ref_map[restore_id];
      correct &= restore_free == (ref_free[restore_id] | commit_free_mask);
      correct &= restore_ras == ref_ras[restore_id];
      correct &= restore_ghr == ref_ghr[restore_id];
      correct &= restore_phr == ref_phr[restore_id];
      correct &= restore_conditional == ref_conditional[restore_id];
    end else begin
      correct &= restore_ghr == '0 && restore_phr == '0 && restore_ras == '0 && !restore_conditional;
    end
  end

`ifdef FORMAL
  always_comb begin
    assume (int'(restore_id) < Entries);
    if (restore_valid) assume (ref_valid[restore_id]);
    for (int s = 0; s < RenameWidth; s++)
    if (allocate_valid[s]) begin
      assume (int'(allocate_id[s]) < Entries && !ref_valid[allocate_id[s]]);
      assume (!restore_valid && !redirect && !flush);
      for (int prior = 0; prior < s; prior++)
      if (allocate_valid[prior]) assume (allocate_id[s] != allocate_id[prior]);
    end
    for (int p = 0; p < ResolvePorts; p++)
    if (release_valid[p]) begin
      assume (int'(release_id[p]) < Entries && ref_valid[release_id[p]]);
      if (restore_valid) assume (release_id[p] != restore_id);
      for (int q = 0; q < p; q++) if (release_valid[q]) assume (release_id[p] != release_id[q]);
      for (int s = 0; s < RenameWidth; s++)
      if (allocate_valid[s]) assume (release_id[p] != allocate_id[s]);
    end
  end
`endif
endmodule
