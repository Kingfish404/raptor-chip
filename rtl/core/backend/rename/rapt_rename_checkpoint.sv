`include "rapt.svh"

// Post-branch speculative map and predictor history share a checkpoint ID.
//
// One age bit per unordered pair represents the order of live checkpoints.
// Reallocation overwrites every pair involving that ID, so an old incarnation
// cannot make a still-live branch look younger than a later numeric-ID reuse.
module rapt_rename_checkpoint #(
    parameter int unsigned Entries = rapt_pkg::CoreConfig.branch_checkpoints,
    parameter int unsigned RenameWidth = rapt_pkg::RenameWidth,
    parameter int unsigned ResolvePorts = rapt_pkg::CompletionPorts,
    parameter int unsigned CheckpointBits = rapt_pkg::index_bits(Entries),
    parameter int unsigned GhrBits = 64,
    parameter int unsigned PhrBits = 8,
    parameter int unsigned RasBits = 16,
    parameter int unsigned MapBits = (rapt_pkg::RNUMPkg - 1) * rapt_pkg::PLENPkg,
    parameter int unsigned FreeBits = rapt_pkg::PNUMPkg
) (
    input logic clock,
    input logic reset,
    input logic flush,
    input logic redirect,
    input logic preserve_ahead,
    input logic [Entries-1:0] ahead_mask,

    output logic [Entries-1:0] available,
    input logic allocate_valid[RenameWidth],
    input logic [CheckpointBits-1:0] allocate_id[RenameWidth],
    input logic [GhrBits-1:0] allocate_ghr[RenameWidth],
    input logic [PhrBits-1:0] allocate_phr[RenameWidth],
    input logic [RasBits-1:0] allocate_ras[RenameWidth],
    input logic [MapBits-1:0] allocate_map[RenameWidth],
    input logic [FreeBits-1:0] allocate_free[RenameWidth],
    input logic allocate_conditional[RenameWidth],
    input logic [FreeBits-1:0] commit_free_mask,

    input logic release_valid[ResolvePorts],
    input logic [CheckpointBits-1:0] release_id[ResolvePorts],
    input logic restore_valid,
    input logic [CheckpointBits-1:0] restore_id,
    output logic restore_hit,
    output logic [GhrBits-1:0] restore_ghr,
    output logic [PhrBits-1:0] restore_phr,
    output logic [RasBits-1:0] restore_ras,
    output logic [MapBits-1:0] restore_map,
    output logic [FreeBits-1:0] restore_free,
    output logic restore_conditional,
    output logic [Entries-1:0] live
);
  logic [Entries-1:0] valid_q;
  logic [Entries-1:0] older_q[Entries];
  typedef struct packed {
    logic [MapBits-1:0] map;
    logic [GhrBits-1:0] ghr;
    logic [PhrBits-1:0] phr;
    logic [RasBits-1:0] ras;
    logic conditional;
  } snapshot_t;
  snapshot_t allocate_snapshot[RenameWidth], selected_snapshot;
  snapshot_t snapshot_q[Entries];
  logic [FreeBits-1:0] free_q[Entries];
  logic [Entries-1:0] release_mask;

  if (!(Entries > 0 && RenameWidth > 0 && ResolvePorts > 0 && FreeBits > 0)) begin : g_invalid_config_0
    $error("Invalid rapt_rename_checkpoint configuration");
  end
  if (CheckpointBits < rapt_pkg::index_bits(Entries)) begin : g_invalid_index_width
    $error("Invalid rapt_rename_checkpoint configuration: insufficient index width");
  end

  assign available = ~valid_q;
  assign live = valid_q;
  assign restore_hit = restore_valid && int'(restore_id) < Entries && valid_q[restore_id];
  // Decode the restore and allocation targets once into one-hot vectors. The
  // per-entry storage below then keys off a wire bit instead of repeating a
  // full wide compare for every entry, which keeps the entry enable cone flat
  // in `Entries`.
  logic [Entries-1:0] restore_target;
  logic [Entries-1:0] allocate_target[RenameWidth];
  always_comb begin
    restore_target = '0;
    if (restore_valid && int'(restore_id) < Entries) restore_target[restore_id] = 1'b1;
  end
  for (genvar s = 0; s < RenameWidth; s++) begin : g_allocate_decode
    assign allocate_snapshot[s] = {
      allocate_map[s], allocate_ghr[s], allocate_phr[s], allocate_ras[s], allocate_conditional[s]
    };
    always_comb begin
      allocate_target[s] = '0;
      if (allocate_valid[s] && int'(allocate_id[s]) < Entries)
        allocate_target[s][allocate_id[s]] = 1'b1;
    end
  end

  // The map and free bitmap are consumed only on a restore hit.
  assign restore_map = selected_snapshot.map;
  assign {restore_ghr, restore_phr, restore_ras, restore_conditional} = restore_hit ?
      {
        selected_snapshot.ghr,
        selected_snapshot.phr,
        selected_snapshot.ras,
        selected_snapshot.conditional
      } : '0;

  if (`RAPT_FPGA_LUTRAM && Entries > 1) begin : g_snapshot_ram
    // One write address per RAM. The owner table selects the last lane that
    // allocated the requested ID, including reuse after release or flush.
    localparam int LaneBits = rapt_pkg::index_bits(RenameWidth);
    logic [LaneBits-1:0] owner[Entries];
    typedef struct packed {
      snapshot_t snapshot;
      logic [FreeBits-1:0] free_at_alloc;
    } row_t;
    row_t read_data[RenameWidth], selected;
    logic [FreeBits-1:0] released_q[Entries];
    for (genvar s = 0; s < RenameWidth; s++) begin : g_lane
      logic [$bits(row_t)-1:0] words[Entries];
      always_ff @(posedge clock) begin
        if (allocate_valid[s] && int'(allocate_id[s]) < Entries)
          words[allocate_id[s]] <= {allocate_snapshot[s], allocate_free[s]};
      end
      assign read_data[s] = words[restore_id];
    end
    assign selected = read_data[owner[restore_id]];
    assign selected_snapshot = selected.snapshot;
    assign restore_free = selected.free_at_alloc | released_q[restore_id] | commit_free_mask;
    for (genvar e = 0; e < Entries; e++) begin : g_owner
      // The RAM captures each lane's initial bitmap. Only frees that arrive
      // after this allocation need a write port in every checkpoint.
      wire [RenameWidth-1:0] writers;
      for (genvar s = 0; s < RenameWidth; s++) begin : g_writer
        assign writers[s] = allocate_target[s][e];
      end
      always_ff @(posedge clock) begin
        if (|writers) released_q[e] <= '0;
        else released_q[e] <= released_q[e] | commit_free_mask;
      end
      always_ff @(posedge clock) begin
        for (int s = 0; s < RenameWidth; s++) if (allocate_target[s][e]) owner[e] <= LaneBits'(s);
      end
`ifdef FORMAL
      row_t stored[RenameWidth];
      for (genvar s = 0; s < RenameWidth; s++) begin : g_view
        assign stored[s] = g_lane[s].words[e];
      end
      assign snapshot_q[e] = stored[owner[e]].snapshot;
      assign free_q[e] = stored[owner[e]].free_at_alloc | released_q[e];
`endif
    end
  end else begin : g_snapshot_flops
    for (genvar e = 0; e < Entries; e++) begin : g_word
      always_ff @(posedge clock) begin
        for (int s = 0; s < RenameWidth; s++)
        if (allocate_target[s][e]) snapshot_q[e] <= allocate_snapshot[s];
      end
    end
    assign selected_snapshot = snapshot_q[restore_id];
    assign restore_free = free_q[restore_id] | commit_free_mask;
    // Per-checkpoint free bitmap stays in flops so older commits can reclaim
    // registers into every live snapshot in one cycle without extra RAM ports.
    for (genvar e = 0; e < Entries; e++) begin : g_free_word
      always_ff @(posedge clock) begin
        automatic logic allocated;
        automatic logic [FreeBits-1:0] next_free;
        allocated = 1'b0;
        next_free = free_q[e] | commit_free_mask;
        for (int s = 0; s < RenameWidth; s++) begin
          if (allocate_target[s][e]) begin
            allocated = 1'b1;
            next_free = allocate_free[s];
          end
        end
        if (allocated || (|commit_free_mask)) free_q[e] <= next_free;
      end
    end
  end

  // Decode releases once. Invalidation also hides the released age pairs.
  always_comb begin
    release_mask = '0;
    for (int p = 0; p < ResolvePorts; p++)
    if (release_valid[p] && int'(release_id[p]) < Entries) release_mask[release_id[p]] = 1'b1;
  end
  // Only live pairs have an age relation. Slot priority handles two newly
  // allocated IDs on the same edge; the later slot is the younger checkpoint.
  for (genvar lo = 0; lo < Entries; lo++) begin : g_age_lo
    assign older_q[lo][lo] = 1'b0;
    for (genvar hi = lo + 1; hi < Entries; hi++) begin : g_age_hi
      logic lo_older;
      always_ff @(posedge clock) begin
        if (!reset && !flush) begin
          for (int s = 0; s < RenameWidth; s++) begin
            if (allocate_target[s][lo]) lo_older <= 1'b0;
            if (allocate_target[s][hi]) lo_older <= 1'b1;
          end
        end
      end
      assign older_q[hi][lo] = valid_q[hi] && valid_q[lo] && lo_older;
      assign older_q[lo][hi] = valid_q[hi] && valid_q[lo] && !lo_older;
    end
  end

  // Each checkpoint owns its validity bit.
  // Restore removes its owner and descendants; release invalidates its pairs.
  // Allocation retains last-slot priority, though legal IDs are unique.
  for (genvar e = 0; e < Entries; e++) begin : g_entry
    logic [RenameWidth-1:0] writers;
    for (genvar s = 0; s < RenameWidth; s++) begin : g_writer
      assign writers[s] = allocate_target[s][e];
    end
    // A stale ROB completion can release an ID already reused by a buffered
    // correct-path branch. Only redirects may discard these buffered owners.
    wire discard = (ahead_mask[e] ? redirect : release_mask[e]) || (restore_hit
        && (restore_target[e] || |(older_q[e] & restore_target)));
    always_ff @(posedge clock) begin
      if (reset) valid_q[e] <= 1'b0;
      else if (flush) valid_q[e] <= preserve_ahead && ahead_mask[e] && valid_q[e];
      else valid_q[e] <= (|writers) || (valid_q[e] && !discard);
    end

  end

  for (genvar s = 0; s < RenameWidth; s++) begin : g_allocate_contract
    `RAPT_SVA_IMPLY(clock, reset || flush, RENAME_CHECKPOINT_ALLOC_FREE, allocate_valid[s],
                    int'(allocate_id[s]) < Entries && available[allocate_id[s]])
    for (genvar t = s + 1; t < RenameWidth; t++) begin : g_unique
      `RAPT_SVA_IMPLY(clock, reset || flush, RENAME_CHECKPOINT_ALLOC_UNIQUE,
                      allocate_valid[s] && allocate_valid[t], allocate_id[s] != allocate_id[t])
    end
  end
  `RAPT_SVA_IMPLY(clock, reset || flush, RENAME_CHECKPOINT_RESTORE_INDEX, restore_valid,
                  int'(restore_id) < Entries)
endmodule
