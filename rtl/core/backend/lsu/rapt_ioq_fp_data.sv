`include "rapt.svh"

// IOQ floating-point store data capture, wake snooping, and FLD replay buffer.
//
// Captures renamed FP store operands at dispatch or via registered completion /
// live local FEU wakeup, and shares the 64-bit per-entry storage with FLD
// replay data (stored in banked LUTRAM rows on FPGA or per-entry registers).
module rapt_ioq_fp_data #(
    parameter type          SlotT           = rapt_pkg::dispatch_slot_t,
    parameter type          CompletionT     = rapt_pkg::completion_t,
    parameter int unsigned  NumSlots        = 2,
    parameter int unsigned  NumCompletions  = 4,
    parameter int unsigned  IOQ_SIZE        = 8,
    parameter int unsigned  XLEN            = 64,
    localparam int unsigned IOQLen          = $clog2(IOQ_SIZE),
    localparam int          AllocationBanks = 1 << $clog2(NumSlots),
    localparam int          LaneBits        = (NumSlots > 1) ? $clog2(NumSlots) : 1,
    localparam int          FpTagBits       = $bits(rapt_pkg::fp_wait_t)
) (
    input logic clock,
    input logic reset,
    input logic flush_pipe,
    input logic [IOQLen-1:0] ioq_head,
    input logic [IOQ_SIZE-1:0] ioq_valid,
    input logic [IOQ_SIZE-1:0] ioq_fp_valid,
    input logic [5:0] ioq_fp_op[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] ioq_retiring_mask,
    input logic [IOQ_SIZE-1:0] spec_kill_live,
    input logic disp_accept[NumSlots],
    input SlotT dispatch[NumSlots],
    input logic [IOQ_SIZE-1:0] alloc_valid_mask,
    input logic [LaneBits-1:0] allocation_lane[AllocationBanks],
    input CompletionT completion[NumCompletions],
    input CompletionT local_fp_wake[NumCompletions],
    input logic lsu_rvalid,
    input logic lsu_rready,
    input logic [63:0] lsu_fp_rdata64,
    input logic [IOQLen-1:0] active_idx,
    input logic load_req_valid_q,
    input logic lsu_rvalid_b,
    input logic lsu_rready_b,
    input logic [XLEN-1:0] lsu_rdata_b,
    input logic [IOQLen-1:0] b_req_idx_q,
    input logic [IOQLen-1:0] early_idx_r,
    output logic [FpTagBits-1:0] ioq_fp_store_tag[IOQ_SIZE],
    output logic [63:0] ioq_fp_store_data[IOQ_SIZE],
    output logic [63:0] head_fp_word,
    output logic [63:0] replay_fp_word
);
  logic [FpTagBits-1:0] alloc_fp_tag[NumSlots];
  logic [63:0] alloc_fp_value[NumSlots];
  logic [FpTagBits-1:0] bank_fp_tag[AllocationBanks];
  wire [63:0] fp_wake_data[2*NumCompletions];

  for (genvar p = 0; p < NumCompletions; p++) begin : g_fp_wake_data
    assign fp_wake_data[2*p] = completion[p].fp_result;
    assign fp_wake_data[2*p+1] = local_fp_wake[p].fp_result;
  end

  // Allocation snoops each lane once. Resolve narrow priority before the
  // 64-bit mux so duplicate tags retain the original last-port precedence.
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_fp_wake
    wire [NumCompletions-1:0] hit, selected;
    for (genvar p = 0; p < NumCompletions; p++) begin : g_port
      assign hit[p] = completion[p].valid && completion[p].fp_wen && !completion[p].trap
          && dispatch[s].fp_tag[1] == rapt_pkg::fp_wait_tag(
          completion[p].fp_prd
      );
      if (p == NumCompletions - 1) begin : g_last
        assign selected[p] = hit[p];
      end else begin : g_older
        assign selected[p] = hit[p] && !(|hit[NumCompletions-1:p+1]);
      end
    end
    always_comb begin
      alloc_fp_tag[s] = (|hit) ? '0 : dispatch[s].fp_tag[1];
      alloc_fp_value[s] = dispatch[s].fp_value[1] & {64{!(|hit)}};
      for (int p = 0; p < NumCompletions; p++)
      alloc_fp_value[s] |= completion[p].fp_result & {64{selected[p]}};
    end
  end

  for (genvar b = 0; b < AllocationBanks; b++) begin : g_bank_fp_tag
    assign bank_fp_tag[b] = alloc_fp_tag[allocation_lane[b]];
  end

  localparam int WakeBase = NumSlots;
  localparam int LoadA = WakeBase + 2 * NumCompletions;
  localparam int LoadB = LoadA + 1;
  localparam int FpSources = LoadB + 1;
  typedef logic [$clog2(FpSources)-1:0] fp_source_t;
  wire [63:0] fp_values[FpSources];
  wire [FpSources-1:0] fp_writes;
  fp_source_t capture_source[IOQ_SIZE];
  logic [IOQ_SIZE-1:0] fp_capture;

  for (genvar p = 0; p < FpSources; p++) begin : g_fp_input
    if (p < WakeBase) begin : g_alloc
      assign fp_writes[p] = disp_accept[p];
      assign fp_values[p] = alloc_fp_value[p];
    end else if (p < LoadA) begin : g_wake
      localparam int Port = (p - WakeBase) / 2;
      if ((p - WakeBase) % 2 == 0) begin : g_global
        assign fp_writes[p] = completion[Port].valid && completion[Port].fp_wen
            && !completion[Port].trap;
      end else begin : g_local
        assign fp_writes[p] = local_fp_wake[Port].valid && local_fp_wake[Port].fp_wen
            && !local_fp_wake[Port].trap;
      end
      assign fp_values[p] = fp_wake_data[p-WakeBase];
    end else if (p == LoadA) begin : g_load_a
      assign fp_writes[p] = lsu_rvalid && lsu_rready;
      assign fp_values[p] = lsu_fp_rdata64;
    end else begin : g_load_b
      assign fp_writes[p] = XLEN == 64 && lsu_rvalid_b && lsu_rready_b;
      assign fp_values[p] = 64'(lsu_rdata_b);
    end
  end

  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_fp_store_operand
    wire [2*NumCompletions-1:0] hit;
    for (genvar p = 0; p < NumCompletions; p++) begin : g_match
      assign hit[2*p] = completion[p].valid && completion[p].fp_wen && !completion[p].trap
          && ioq_fp_store_tag[e] == rapt_pkg::fp_wait_tag(completion[p].fp_prd);
      assign hit[2*p+1] = local_fp_wake[p].valid && local_fp_wake[p].fp_wen
          && !local_fp_wake[p].trap
          && ioq_fp_store_tag[e] == rapt_pkg::fp_wait_tag(local_fp_wake[p].fp_prd);
    end
    wire allocating = alloc_valid_mask[e];
    wire waking = ioq_valid[e] && ioq_fp_store_tag[e] != '0 && (|hit);
    wire fld = ioq_fp_valid[e] && ioq_fp_op[e] == `RAPT_FP_OP_FLD && !ioq_retiring_mask[e];
    wire load_a = fld && fp_writes[LoadA] && active_idx == IOQLen'(e) && !spec_kill_live[e];
`ifdef RAPT_LSU_HUM
    wire load_b = fld && fp_writes[LoadB] && b_req_idx_q == IOQLen'(e)
        && (!load_req_valid_q || b_req_idx_q != active_idx) && !spec_kill_live[e];
`else
    wire load_b = 1'b0;
`endif
    always_ff @(posedge clock) begin
      if (allocating) ioq_fp_store_tag[e] <= bank_fp_tag[e%AllocationBanks];
      else if (waking) ioq_fp_store_tag[e] <= '0;
    end
    assign fp_capture[e] = load_b || load_a || allocating
        || (waking && ioq_fp_op[e] != `RAPT_FP_OP_FLD);
    always_comb begin
      capture_source[e] = '0;
      for (int p = 0; p < 2 * NumCompletions; p++)
      if (hit[p]) capture_source[e] = fp_source_t'(WakeBase + p);
      if (allocating) capture_source[e] = fp_source_t'(allocation_lane[e%AllocationBanks]);
      if (load_a) capture_source[e] = fp_source_t'(LoadA);
      if (load_b) capture_source[e] = fp_source_t'(LoadB);
    end
  end

  if (`RAPT_FPGA_LUTRAM) begin : g_fp_ram
    // Each producer writes once, even if several resident stores wake on
    // its tag. Consumers capture a narrow pointer to the same immutable row.
    localparam int Rows = IOQ_SIZE + 2;
    typedef logic [$clog2(Rows)-1:0] row_t;
    (* max_fanout = 96 *) row_t write_row_q;
    row_t row[IOQ_SIZE];
    fp_source_t source[IOQ_SIZE];
    logic [Rows-1:0] available;
    for (genvar r = 0; r < Rows; r++) begin : g_free
      logic [IOQ_SIZE-1:0] referenced;
      for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_ref
        assign referenced[e] = ioq_valid[e] && row[e] == row_t'(r);
      end
      assign available[r] = !(|referenced) && write_row_q != row_t'(r);
    end
    // At most IOQ_SIZE old rows are live. Today's write row can acquire
    // owners on this edge. One more row is therefore always free for tomorrow.
    wire [Rows-1:0] next_row = available & (~available + 1'b1);
    row_t next_index;
    always_comb begin
      next_index = '0;
      for (int r = 0; r < Rows; r++) next_index |= row_t'(r) & {$bits(row_t) {next_row[r]}};
    end
    always_ff @(posedge clock) write_row_q <= reset ? '0 : next_index;
    wire [63:0] head_words[FpSources], replay_words[2], entry_words[IOQ_SIZE][FpSources];
    for (genvar p = 0; p < FpSources; p++) begin : g_bank
      // Cover every binary read address, including the unused LUTRAM rows.
      logic [63:0] words[1 << $bits(row_t)];
      always_ff @(posedge clock) begin
        if (fp_writes[p]) words[write_row_q] <= fp_values[p];
      end
      assign head_words[p] = words[row[ioq_head]];
      // An early FLD replay only consumes an A/B response. Wake and
      // dispatch banks therefore each need a single wide read port.
      if (p >= LoadA) begin : g_replay
        assign replay_words[p-LoadA] = words[row[early_idx_r]];
      end
      // The per-entry view is used only by external ownership contracts.
      for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_entry_word
        assign entry_words[e][p] = words[row[e]];
      end
    end
    assign head_fp_word = head_words[source[ioq_head]];
    assign replay_fp_word = replay_words[XLEN == 64 && source[early_idx_r] == fp_source_t'(LoadB)];
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_pointer
      always_ff @(posedge clock) begin
        if (fp_capture[e]) begin
          source[e] <= capture_source[e];
          row[e] <= write_row_q;
        end
      end
      assign ioq_fp_store_data[e] = entry_words[e][source[e]];
    end
  end else begin : g_fp_registers
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_data
      logic [63:0] value;
      always_ff @(posedge clock) begin
        if (fp_capture[e]) value <= fp_values[capture_source[e]];
      end
      assign ioq_fp_store_data[e] = value;
    end
    assign head_fp_word = ioq_fp_store_data[ioq_head];
    assign replay_fp_word = ioq_fp_store_data[early_idx_r];
    wire unused_fp_writes = &{1'b0, fp_writes};
  end

  // Resident FP store data captures from the registered completion and the
  // live FEU view. They never name the same FP destination in one cycle.
  for (genvar p = 0; p < NumCompletions; p++) begin : g_fp_wake_unique
    for (genvar q = 0; q < NumCompletions; q++) begin : g_local
`ifdef RAPT_SVA_ACTIVE
      wire fp_wake_dup = completion[p].valid && completion[p].fp_wen && !completion[p].trap
          && local_fp_wake[q].valid && local_fp_wake[q].fp_wen && !local_fp_wake[q].trap
          && completion[p].dest == local_fp_wake[q].dest;
      `RAPT_SVA(clock, reset || flush_pipe, IOQ_FP_WAKE_UNIQUE, !fp_wake_dup)
`endif
    end
  end

`ifndef RAPT_SVA_ACTIVE
  wire unused_sva = &{1'b0, reset, flush_pipe};
`endif
`ifndef RAPT_LSU_HUM
  wire unused_hum = &{1'b0, load_req_valid_q, b_req_idx_q};
`endif
endmodule
