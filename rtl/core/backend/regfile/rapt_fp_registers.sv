`include "rapt.svh"

// The speculative and retirement RATs name the same FLEN=64 physical file.
// Only narrow retirement metadata and completion identity are indexed by ROB.
module rapt_fp_registers #(
    parameter type UopT = rapt_pkg::uop_t,
    parameter type CompletionT = rapt_pkg::completion_t,
    parameter int Entries = rapt_pkg::CoreConfig.rob_entries,
    parameter int AllocateWidth = rapt_pkg::DispatchWidth,
    parameter int ReadPorts = AllocateWidth,
    parameter int CommitWidth = rapt_pkg::CommitWidth,
    parameter int CompletionPorts = rapt_pkg::CompletionPorts,
    parameter int IndexBits = rapt_pkg::index_bits(Entries),
    parameter int GenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int SourceEntries = Entries,
    parameter int SourceBits = rapt_pkg::index_bits(SourceEntries),
    parameter bit StoreSources = 1'b1,
    parameter int Checkpoints = rapt_pkg::CoreConfig.branch_checkpoints,
    parameter int CheckpointBits = rapt_pkg::index_bits(Checkpoints),
    parameter bit FastRewind = 1'b1,
    // The integrated operand bus already checked the ROB allocation identity.
    parameter bit AcceptedWake = 1'b0,
    parameter logic [31:0] WritePorts = '1,
    parameter bit ScalarRs1Port = 0,
    // Leading dispatch lanes read only store data (rs2), but need all three wait tags.
    parameter int StoreDataPorts = 0
) (
    input logic clock,
    input logic reset,
    input logic flush,
    input logic dbg_sel,
    input logic dbg_we,
    input logic [4:0] dbg_addr,
    input logic [63:0] dbg_wdata,
    output logic [63:0] dbg_rdata,
    input logic allocate_valid[AllocateWidth],
    input UopT allocate_uop[AllocateWidth],
    input logic [IndexBits-1:0] allocate_index[AllocateWidth],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [GenerationBits-1:0] allocate_generation[AllocateWidth],
    /* verilator lint_on UNUSEDSIGNAL */
    output logic allocate_ready[AllocateWidth],
    output rapt_pkg::fp_sources_t allocate_source[AllocateWidth],
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [SourceBits-1:0] source_allocate_index[AllocateWidth],
    input logic [SourceBits-1:0] source_read_index[AllocateWidth],
    /* verilator lint_on UNUSEDSIGNAL */
    output rapt_pkg::fp_sources_t resident_source[AllocateWidth],
    input logic checkpoint_valid[AllocateWidth],
    input logic [CheckpointBits-1:0] checkpoint_id[AllocateWidth],
    input logic rewind,
    input logic [CheckpointBits-1:0] restore_id,
    input logic [Entries-1:0] younger,
    input rapt_pkg::fp_sources_t read_source[ReadPorts],
    input logic [2:0] read_used[ReadPorts],
    output logic [2:0][63:0] read_value[ReadPorts],
    output rapt_pkg::fp_wait_t [2:0] read_wait[ReadPorts],
    output rapt_pkg::fp_phys_t owner_pr[Entries],
    input logic [4:0] scalar_address,
    output logic [63:0] scalar_value,
    input CompletionT completion[CompletionPorts],
    input logic commit_valid[CommitWidth],
    input logic [IndexBits-1:0] commit_index[CommitWidth],
    output logic commit_writer[CommitWidth]
);
  import rapt_pkg::fp_phys_t;
  localparam int PhysRegs = rapt_pkg::FpPhysRegs;
  localparam int ArchRegs = 32;
  localparam int FreeEntries = PhysRegs - ArchRegs;
  typedef logic [$clog2(FreeEntries):0] cursor_t;
  typedef logic [$clog2(FreeEntries)-1:0] row_t;
  typedef fp_phys_t [ArchRegs-1:0] map_t;
  typedef struct packed {
    map_t map;
    cursor_t cursor;
  } checkpoint_t;
  map_t map_q, committed_q, committed_next;
  map_t post_map[AllocateWidth];
  fp_phys_t free_pool[FreeEntries], allocated[AllocateWidth];
  cursor_t head_q, retired_q, post_head[AllocateWidth], retired_next;
  checkpoint_t restored;
  logic [AllocateWidth-1:0] demand, take;
  logic [CommitWidth-1:0] release_pr;
  fp_phys_t old_pr[CommitWidth], commit_pr[CommitWidth];
  logic [4:0] commit_rd[CommitWidth];
  row_t release_row[CommitWidth];
  logic [4:0] owner_rd[Entries];
  logic [Entries-1:0] owner_valid;

  // Each FP writer pops one of 32 free names. In-order retirement appends
  // exactly one replaced mapping. The low five cursor bits address the pool,
  // and the wrap bit distinguishes full from empty. An older retirement can
  // only overwrite a popped row belonging to itself or an older instruction.
  // Thus restoring the pop cursor retains every intervening retirement.
  for (genvar s = 0; s < AllocateWidth; s++) begin : g_rename
    wire [4:0] rd = allocate_uop[s].execute.fp.rd;
    wire [31:0] inst = rapt_pkg::fp_instruction(
        allocate_uop[s].execute.memory.load, allocate_uop[s].execute.memory.store,
        allocate_uop[s].imm);
    logic vector_writer;
    if ($bits(UopT) == $bits(rapt_pkg::uop_t)) begin : g_vector
      assign vector_writer = rapt_pkg::vector_writes_fpr(allocate_uop[s]);
    end else begin : g_scalar
      assign vector_writer = 1'b0;
    end
    assign demand[s] = !allocate_uop[s].trap && (vector_writer || rapt_pkg::fp_writes_register(
        allocate_uop[s].execute.fp.valid, allocate_uop[s].execute.fp.op, inst));
    assign take[s] = allocate_valid[s] && demand[s];
    // Admission considers the offered prefix. Only accepted older writers
    // advance the read address used for this lane's physical allocation.
    cursor_t rank;
    if (s == 0) begin : g_first
      assign rank = '0;
    end else begin : g_later
      assign rank = cursor_t'($countones(demand[s-1:0]));
    end
    row_t row;
    if (s == 0) begin : g_head
      assign row = row_t'(head_q);
    end else begin : g_after_take
      assign row = row_t'(post_head[s-1]);
    end
    wire cursor_t used = head_q - retired_q;
    assign allocate_ready[s] = !demand[s] || rank < cursor_t'(FreeEntries) - used;
    assign allocated[s] = free_pool[row];
    assign post_head[s] = head_q + cursor_t'($countones(take[s:0]));
    wire [2:0][4:0] rs = {
      allocate_uop[s].execute.fp.rs3, allocate_uop[s].execute.fp.rs2, allocate_uop[s].execute.fp.rs1
    };
    for (genvar k = 0; k < 3; k++) begin : g_source
      always_comb begin
        allocate_source[s][k] = map_q[rs[k]];
        for (int a = 0; a < s; a++) begin
          if (take[a] && allocate_uop[a].execute.fp.rd == rs[k])
            allocate_source[s][k] = allocated[a];
        end
      end
    end
    for (genvar r = 0; r < ArchRegs; r++) begin : g_post_map
      fp_phys_t prior;
      if (s == 0) begin : g_first
        assign prior = map_q[r];
      end else begin : g_later
        assign prior = post_map[s-1][r];
      end
      assign post_map[s][r] = take[s] && rd == 5'(r) ? allocated[s] : prior;
    end
    `RAPT_SVA_IMPLY(clock, reset, FP_RENAME_CAPACITY, allocate_valid[s], allocate_ready[s])
  end

  if (StoreSources) begin : g_sources
    rapt_pkg::fp_sources_t words[SourceEntries];
    always_ff @(posedge clock) begin
      for (int s = 0; s < AllocateWidth; s++)
      if (allocate_valid[s]) words[source_allocate_index[s]] <= allocate_source[s];
    end
    for (genvar s = 0; s < AllocateWidth; s++) begin : g_resident_source
      assign resident_source[s] = words[source_read_index[s]];
    end
  end else begin : g_direct
    for (genvar s = 0; s < AllocateWidth; s++) begin : g_resident_source
      assign resident_source[s] = '0;
    end
  end

  for (genvar c = 0; c < CommitWidth; c++) begin : g_retire
    assign commit_pr[c] = owner_pr[commit_index[c]];
    assign commit_rd[c] = owner_rd[commit_index[c]];
    assign commit_writer[c] = commit_valid[c] && owner_valid[commit_index[c]];
    assign release_pr[c] = commit_writer[c];
    if (c == 0) begin : g_first
      assign release_row[c] = row_t'(retired_q);
    end else begin : g_later
      assign release_row[c] = row_t'(retired_q + cursor_t'($countones(release_pr[c-1:0])));
    end
    always_comb begin
      old_pr[c] = committed_q[commit_rd[c]];
      for (int i = 0; i < c; i++) begin
        if (release_pr[i] && commit_rd[i] == commit_rd[c]) old_pr[c] = commit_pr[i];
      end
    end
  end
  assign retired_next = retired_q + cursor_t'($countones(release_pr));
  // Releases occupy consecutive FIFO rows, so each bank has at most one
  // write. A reset bit per row supplies the initial free name until written.
  localparam int FreeBanks = 1 << $clog2(CommitWidth);
  localparam int BankRows  = FreeEntries / FreeBanks;
  typedef logic [rapt_pkg::index_bits(BankRows)-1:0] bank_row_t;
  for (genvar b = 0; b < FreeBanks; b++) begin : g_free_bank
    fp_phys_t words[BankRows], data;
    bank_row_t row;
    logic write_enable;
    always_comb begin
      write_enable = 1'b0;
      data = '0;
      row = '0;
      for (int c = 0; c < CommitWidth; c++) begin
        if (release_pr[c] && int'(release_row[c]) % FreeBanks == b) begin
          write_enable = 1'b1;
          row = bank_row_t'(int'(release_row[c]) / FreeBanks);
          data = old_pr[c];
        end
      end
    end
    always_ff @(posedge clock) if (write_enable) words[row] <= data;
    for (genvar i = 0; i < BankRows; i++) begin : g_free_row
      localparam int Index = i * FreeBanks + b;
      logic initialized;
      always_ff @(posedge clock) begin
        if (reset) initialized <= 1'b0;
        else if (write_enable && row == bank_row_t'(i)) initialized <= 1'b1;
      end
      assign free_pool[Index] = initialized ? words[i] : fp_phys_t'(ArchRegs + Index);
    end
  end
  for (genvar r = 0; r < ArchRegs; r++) begin : g_map
    always_comb begin
      committed_next[r] = committed_q[r];
      for (int c = 0; c < CommitWidth; c++)
      if (release_pr[c] && commit_rd[c] == 5'(r)) committed_next[r] = commit_pr[c];
    end
    always_ff @(posedge clock) begin
      committed_q[r] <= reset ? fp_phys_t'(r) : committed_next[r];
      if (reset) map_q[r] <= fp_phys_t'(r);
      else if (flush) map_q[r] <= committed_next[r];
      else if (rewind) map_q[r] <= restored.map[r];
      else map_q[r] <= post_map[AllocateWidth-1][r];
    end
  end
  always_ff @(posedge clock) begin
    retired_q <= reset ? '0 : retired_next;
    if (reset) head_q <= '0;
    else if (flush) head_q <= retired_next;
    else if (rewind) head_q <= restored.cursor;
    else head_q <= post_head[AllocateWidth-1];
  end
  if (FastRewind) begin : g_checkpoint
    // Each branch checkpoints its FP rename cursor. Every aligned group of
    // writes shares one full RAT snapshot, with a short log for the prefix
    // between snapshots. At most one boundary is crossed per allocation edge.
    // The log spans two freelist revolutions: retiring the first writer of a
    // group cannot overwrite a base still needed by a live younger branch.
    localparam int OffsetBits = rapt_pkg::index_bits(AllocateWidth);
    localparam int Stride = 1 << OffsetBits;
    localparam int Rows = (2 * FreeEntries) / Stride;
    typedef logic [OffsetBits-1:0] offset_t;
    typedef logic [rapt_pkg::index_bits(Rows)-1:0] group_t;
    typedef struct packed {
      logic [4:0] rd;
      fp_phys_t pr;
    } change_t;
    cursor_t cursors[Checkpoints], position[AllocateWidth];
    logic [$bits(map_t)-1:0] bases[Rows];
    map_t base_data, initial_map, base_read;
    change_t changes[Stride-1];
    wire cursor_t saved = cursors[restore_id];
    wire group_t group = group_t'(saved >> OffsetBits);
    wire offset_t offset = offset_t'(saved);
    logic [AllocateWidth-1:0] boundary;
    if (Stride > FreeEntries) begin : g_invalid_stride
      $error("FP checkpoint stride exceeds the freelist capacity");
    end
    for (genvar s = 0; s < AllocateWidth; s++) begin : g_save
      assign position[s] = post_head[s] - 1'b1;
      assign boundary[s] = take[s] && offset_t'(position[s]) == '1;
    end
    always_ff @(posedge clock) begin
      for (int s = 0; s < AllocateWidth; s++)
      if (allocate_valid[s] && checkpoint_valid[s]) cursors[checkpoint_id[s]] <= post_head[s];
    end
    assign base_read = map_t'(bases[group]);
    for (genvar r = 0; r < ArchRegs; r++) begin : g_base
      assign initial_map[r] = fp_phys_t'(r);
      always_comb begin
        base_data[r] = '0;
        for (int s = 0; s < AllocateWidth; s++)
        base_data[r] |= post_map[s][r] & {$bits(fp_phys_t) {boundary[s]}};
      end
      always_comb begin
        restored.map[r] = base_read[r];
        for (int k = 0; k < Stride - 1; k++)
        if (offset > offset_t'(k) && changes[k].rd == 5'(r)) restored.map[r] = changes[k].pr;
      end
    end
    wire group_t next_group = group_t'(head_q >> OffsetBits) + 1'b1;
    wire base_we = reset || (|boundary);
    wire group_t base_waddr = reset ? '0 : next_group;
    wire [$bits(map_t)-1:0] base_wdata = reset ? initial_map : base_data;
    always_ff @(posedge clock) begin
      if (base_we) bases[base_waddr] <= base_wdata;
    end
    for (genvar k = 0; k < Stride - 1; k++) begin : g_change
      logic [$bits(change_t)-1:0] words[Rows];
      change_t data;
      group_t row;
      logic [AllocateWidth-1:0] writers;
      for (genvar s = 0; s < AllocateWidth; s++) begin : g_lane
        assign writers[s] = take[s] && offset_t'(position[s]) == offset_t'(k);
      end
      always_comb begin
        data = '0;
        row = '0;
        for (int s = 0; s < AllocateWidth; s++) begin
          if (writers[s]) begin
            data = {allocate_uop[s].execute.fp.rd, allocated[s]};
            row = group_t'(position[s] >> OffsetBits);
          end
        end
      end
      always_ff @(posedge clock) if (|writers) words[row] <= data;
      assign changes[k] = change_t'(words[group]);
    end
    assign restored.cursor = saved;
  end else begin : g_no_checkpoint
    assign restored = '0;
  end

  for (genvar e = 0; e < Entries; e++) begin : g_owner
    always_ff @(posedge clock) begin
      for (int c = 0; c < CommitWidth; c++)
      if (commit_valid[c] && commit_index[c] == IndexBits'(e)) owner_valid[e] <= 1'b0;
      for (int s = 0; s < AllocateWidth; s++) begin
        if (allocate_valid[s] && allocate_index[s] == IndexBits'(e)) begin
          owner_valid[e] <= demand[s];
          owner_pr[e] <= allocated[s];
          owner_rd[e] <= allocate_uop[s].execute.fp.rd;
        end
      end
      if (reset || flush || (rewind && younger[e])) owner_valid[e] <= 1'b0;
    end
  end
  logic [CompletionPorts-1:0] write_en;
  fp_phys_t write_pr[CompletionPorts];
  logic [63:0] write_value[CompletionPorts];
  // Borrow one real completion bank and one operand port on a drained hart.
  localparam int DebugPort = $clog2(WritePorts & -WritePorts);
  fp_phys_t dbg_pr;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [GenerationBits-1:0] generation[Entries];
  /* verilator lint_on UNUSEDSIGNAL */
  if (!AcceptedWake) begin : g_identity
    always_ff @(posedge clock) begin
      for (int s = 0; s < AllocateWidth; s++)
      if (allocate_valid[s]) generation[allocate_index[s]] <= allocate_generation[s];
    end
  end
  for (genvar p = 0; p < CompletionPorts; p++) begin : g_write
    logic current;
    fp_phys_t dest;
    if (AcceptedWake) begin : g_accepted
      assign current = 1'b1;
      assign dest = completion[p].fp_prd;
    end else begin : g_validate
      wire [IndexBits-1:0] owner = IndexBits'(completion[p].dest);
      assign current = int'(completion[p].dest) < Entries && owner_valid[owner]
          && generation[owner] == completion[p].generation;
      assign dest = owner_pr[owner];
    end
    wire debug_write = p == DebugPort && rapt_pkg::FpuEnable && dbg_we;
    assign write_en[p] = WritePorts[p] && (debug_write || (completion[p].valid
        && completion[p].fp_wen && !completion[p].trap && current));
    assign write_pr[p] = debug_write ? dbg_pr : dest;
    assign write_value[p] = debug_write ? dbg_wdata : completion[p].fp_result;
  end

  // Both value-carrying and tag-only dispatch read the first lane's FP store data.
  localparam int DebugReadPort = StoreDataPorts > 0 ? 0 : 1;
  localparam int Reads = 3 * ReadPorts - 2 * StoreDataPorts + int'(ScalarRs1Port);
  fp_phys_t address[Reads];
  logic [63:0] stored[Reads];
  logic [PhysRegs-1:0] pending, written;
  for (genvar i = 0; i < PhysRegs; i++) begin : g_state
    always_ff @(posedge clock) begin
      for (int p = 0; p < CompletionPorts; p++) begin
        if (write_en[p] && write_pr[p] == fp_phys_t'(i)) begin
          written[i] <= 1'b1;
          pending[i] <= 1'b0;
        end
      end
      for (int s = 0; s < AllocateWidth; s++) begin
        if (take[s] && allocated[s] == fp_phys_t'(i)) begin
          pending[i] <= 1'b1;
        end
      end
      if (reset) begin
        written[i] <= 1'b0;
        pending[i] <= 1'b0;
      end
    end
  end
`ifndef SYNTHESIS
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] physical[PhysRegs];
  // The host difftest and checkpoint readers access this array through C++.
  logic [63:0] architectural[ArchRegs]  /* verilator public_flat_rd */;
  /* verilator lint_on UNUSEDSIGNAL */
  for (genvar r = 0; r < ArchRegs; r++) begin : g_architectural
    assign architectural[r] = physical[committed_q[r]];
  end
`endif
  if (`RAPT_FPGA_LUTRAM) begin : g_lutram
    // Decode the last writer on the narrow side of each data read port.
    // All FLEN-bit banks have a single write address and no payload reset.
    localparam int WriterBits = rapt_pkg::index_bits(CompletionPorts);
    logic [WriterBits-1:0] last[PhysRegs];
    logic [63:0] banks[Reads][CompletionPorts];
`ifndef SYNTHESIS
    logic [63:0] debug_banks[PhysRegs][CompletionPorts];
`endif
    for (genvar p = 0; p < CompletionPorts; p++) begin : g_bank
      if (WritePorts[p]) begin : g_writer
        logic [63:0] words[PhysRegs];
        always_ff @(posedge clock) if (write_en[p]) words[write_pr[p]] <= write_value[p];
        for (genvar r = 0; r < Reads; r++) begin : g_read
          assign banks[r][p] = words[address[r]];
        end
`ifndef SYNTHESIS
        for (genvar i = 0; i < PhysRegs; i++) begin : g_debug
          assign debug_banks[i][p] = words[i];
        end
`endif
      end else begin : g_unused
        for (genvar r = 0; r < Reads; r++) begin : g_read
          assign banks[r][p] = '0;
        end
`ifndef SYNTHESIS
        for (genvar i = 0; i < PhysRegs; i++) begin : g_debug
          assign debug_banks[i][p] = '0;
        end
`endif
      end
    end
    for (genvar i = 0; i < PhysRegs; i++) begin : g_last
      always_ff @(posedge clock) begin
        for (int p = 0; p < CompletionPorts; p++)
        if (write_en[p] && write_pr[p] == fp_phys_t'(i)) last[i] <= WriterBits'(p);
      end
`ifndef SYNTHESIS
      assign physical[i] = written[i] ? debug_banks[i][last[i]] : '0;
`endif
    end
    for (genvar r = 0; r < Reads; r++) begin : g_select
      always_comb begin
        stored[r] = '0;
        for (int p = 0; p < CompletionPorts; p++) begin
          if (WritePorts[p] && last[address[r]] == WriterBits'(p) && written[address[r]])
            stored[r] |= banks[r][p];
        end
      end
    end
  end else begin : g_flops
    logic [63:0] words[PhysRegs];
    for (genvar i = 0; i < PhysRegs; i++) begin : g_word
      always_ff @(posedge clock) begin
        for (int p = 0; p < CompletionPorts; p++)
        if (write_en[p] && write_pr[p] == fp_phys_t'(i)) words[i] <= write_value[p];
      end
`ifndef SYNTHESIS
      assign physical[i] = written[i] ? words[i] : '0;
`endif
    end
    for (genvar r = 0; r < Reads; r++) begin : g_read
      assign stored[r] = written[address[r]] ? words[address[r]] : '0;
    end
  end
  for (genvar r = 0; r < ReadPorts; r++) begin : g_resolve
    for (genvar k = 0; k < 3; k++) begin : g_operand
      localparam int Port = r < StoreDataPorts ? r : 3 * r + k - 2 * StoreDataPorts;
      wire fp_phys_t pr = read_source[r][k];
      logic [CompletionPorts-1:0] hit;
      logic [CompletionPorts-1:0] forward;
      logic [AllocateWidth-1:0] allocating;
      for (genvar p = 0; p < CompletionPorts; p++) begin : g_hit
        assign hit[p] = write_en[p] && write_pr[p] == pr;
        if (p + 1 == CompletionPorts) begin : g_last
          assign forward[p] = hit[p];
        end else begin : g_prior
          assign forward[p] = hit[p] && !(|hit[CompletionPorts-1:p+1]);
        end
      end
      for (genvar s = 0; s < AllocateWidth; s++) begin : g_allocating
        assign allocating[s] = take[s] && allocated[s] == pr;
      end
      wire waiting = (pending[pr] && !(|hit)) || (|allocating);
      assign read_wait[r][k] = read_used[r][k] && waiting ? rapt_pkg::fp_wait_tag(pr) : '0;
      if (r >= StoreDataPorts || k == 1) begin : g_value
        if (Port == DebugReadPort && !ScalarRs1Port && rapt_pkg::FpuEnable) begin : g_debug
          assign address[Port] = dbg_sel ? dbg_pr : pr;
        end else begin : g_source
          assign address[Port] = pr;
        end
        always_comb begin
          read_value[r][k] = read_used[r][k] && !(|hit) ? stored[Port] : '0;
          for (int p = 0; p < CompletionPorts; p++)
          if (read_used[r][k] && forward[p]) read_value[r][k] |= completion[p].fp_result;
        end
      end else begin : g_tag_only
        assign read_value[r][k] = '0;
      end
    end
  end
  if (ScalarRs1Port) begin : g_scalar_read
    // A halted hart can borrow the vector unit's committed scalar FPR lookup.
    wire debug_lookup = rapt_pkg::FpuEnable && (dbg_sel || dbg_we);
    wire [4:0] rd = debug_lookup ? dbg_addr : scalar_address;
    assign address[Reads-1] = committed_q[rd];
    assign dbg_pr = address[Reads-1];
    assign dbg_rdata = stored[Reads-1];
    assign scalar_value = stored[Reads-1];
  end else begin : g_no_scalar_read
    assign dbg_pr = committed_q[dbg_addr];
    assign dbg_rdata = stored[DebugReadPort];
    assign scalar_value = '0;
  end
  for (genvar c = 0; c < CommitWidth; c++) begin : g_commit_contract
    `RAPT_SVA_IMPLY(clock, reset, FP_COMMIT_HAS_RESULT, commit_writer[c],
                    written[commit_pr[c]] && !pending[commit_pr[c]])
  end
endmodule
