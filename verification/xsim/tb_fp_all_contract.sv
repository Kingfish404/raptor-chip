`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_fp_checkpoint ----
// Compare the hardware against a FIFO of available names and an undo log.
// Retire older writers while two checkpoints are live, then refill to capacity.
module tb_fp_checkpoint;
  import rapt_pkg::*;
  localparam int Width   = DispatchWidth;
  localparam int Entries = 32;
  typedef logic [4:0] owner_t;
  typedef struct packed {
    owner_t rd;
    fp_phys_t pr, old_pr;
    logic [63:0] value;
  } writer_t;

  bit clock, reset, rewind;
  logic [Entries-1:0] younger;
  branch_checkpoint_t checkpoint_id[Width], restore_id;
  logic allocate_valid[Width], allocate_ready[Width], checkpoint_valid[Width];
  logic commit_valid[Width], commit_writer[Width];
  owner_t allocate_index[Width], commit_index[Width];
  uop_t allocate_uop[Width];
  rob_generation_t allocate_generation[Width];
  fp_sources_t allocate_source[Width], read_source[Width+1];
  fp_phys_t owner_pr[Entries], speculative[32], committed[32], pool[$];
  logic [63:0] architectural[32], scalar_value;
  owner_t scalar_address;
  logic [2:0] read_used[Width+1];
  logic [2:0][63:0] read_value[Width+1];
  fp_wait_t [2:0] read_wait[Width+1];
  completion_t completion[Width];
  writer_t log_entry[Entries];
  int oldest, tail, serial;

  rapt_fp_registers #(
      .Entries(Entries),
      .AllocateWidth(Width),
      .CommitWidth(Width),
      .CompletionPorts(Width),
      .ReadPorts(Width + 1),
      .StoreDataPorts(Width),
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
      .allocate_valid,
      .allocate_ready,
      .allocate_uop,
      .allocate_index,
      .allocate_generation,
      .allocate_source,
      .checkpoint_valid,
      .checkpoint_id,
      .rewind,
      .restore_id,
      .younger,
      .commit_valid,
      .commit_index,
      .commit_writer,
      .completion,
      .owner_pr,
      .scalar_address,
      .scalar_value,
      .read_source,
      .read_used,
      .read_value,
      .read_wait,
      .source_allocate_index(allocate_index),
      .source_read_index(allocate_index),
      .resident_source()
  );

  task automatic idle;
    rewind = 0;
    younger = '0;
    for (int s = 0; s < Width; s++) begin
      allocate_valid[s] = 0;
      allocate_uop[s] = '0;
      checkpoint_valid[s] = 0;
      commit_valid[s] = 0;
      completion[s] = '0;
    end
  endtask

  task automatic tick;
    #2;
    clock = 1;
    #2;
    clock = 0;
    #1;
  endtask

  task automatic check_state;
    for (int r = 0; r < 32; r++) begin
      scalar_address = owner_t'(r);
      #1;
      if (dut.map_q[r] !== speculative[r] || dut.committed_q[r] !== committed[r]
          || scalar_value !== architectural[r])
        $fatal(1, "FP state mismatch f%0d oldest=%0d tail=%0d", r, oldest, tail);
    end
  endtask

  // A checkpoint at the final lane represents the post-lane FP state.
  task automatic grow(input int count, checkpoint);
    int remaining, lanes;
    remaining = count;
    while (remaining > 0) begin
      lanes = remaining < Width ? remaining : Width;
      idle();
      for (int s = 0; s < lanes; s++) begin
        allocate_valid[s] = 1;
        allocate_index[s] = owner_t'(tail + s);
        allocate_generation[s] = rob_generation_t'((tail + s) / Entries);
        allocate_uop[s].execute.fp.valid = 1;
        allocate_uop[s].execute.fp.op = `RAPT_FP_OP_FADD_D;
        allocate_uop[s].execute.fp.rd = owner_t'((serial + s / 2) % 32);
        allocate_uop[s].execute.fp.rs1 = allocate_uop[s].execute.fp.rd;
        checkpoint_valid[s] = remaining == lanes && s == lanes - 1 && checkpoint >= 0;
        checkpoint_id[s] = branch_checkpoint_t'(checkpoint);
      end
      #1;
      for (int s = 0; s < lanes; s++) begin
        writer_t w;
        w.rd = allocate_uop[s].execute.fp.rd;
        if (!allocate_ready[s] || allocate_source[s][0] !== speculative[w.rd])
          $fatal(1, "FP allocation/source mismatch at %0d", tail + s);
        w.old_pr = speculative[w.rd];
        w.pr = pool.pop_front();
        w.value = {32'hffff_ffff, 32'(serial + s)};
        speculative[w.rd] = w.pr;
        log_entry[allocate_index[s]] = w;
      end
      tick();
      idle();
      for (int r = 0; r <= Width; r++) begin
        for (int k = 0; k < 3; k++) read_source[r][k] = log_entry[owner_t'(tail+(r+k)%lanes)].pr;
      end
      #1;
      for (int r = 0; r <= Width; r++) begin
        for (int k = 0; k < 3; k++)
        if (read_wait[r][k] !== fp_wait_tag(read_source[r][k]))
          $fatal(1, "Missing FP wait tag on read port %0d operand %0d", r, k);
      end
      for (int s = 0; s < lanes; s++) begin
        owner_t owner;
        owner = owner_t'(tail + s);
        if (owner_pr[owner] !== log_entry[owner].pr) $fatal(1, "FP FIFO allocation mismatch");
        completion[s].valid = 1;
        completion[s].fp_wen = 1;
        completion[s].dest = rob_index_t'(owner);
        completion[s].generation = allocate_generation[s];
        completion[s].fp_result = log_entry[owner].value;
      end
      tick();
      idle();
      #1;
      for (int r = 0; r <= Width; r++) begin
        for (int k = 0; k < 3; k++) begin
          if (read_wait[r][k] !== '0) $fatal(1, "FP wait tag survived writeback");
          if ((r == Width || k == 1)
              && read_value[r][k] !== log_entry[owner_t'(tail + (r + k) % lanes)].value)
            $fatal(1, "Wrong FP data on read port %0d operand %0d", r, k);
        end
      end
      tail += lanes;
      serial += lanes;
      remaining -= lanes;
    end
    idle();
  endtask

  task automatic retire(input int count);
    int remaining, lanes;
    remaining = count;
    while (remaining > 0) begin
      lanes = remaining < Width ? remaining : Width;
      idle();
      for (int s = 0; s < lanes; s++) begin
        writer_t w;
        commit_index[s] = owner_t'(oldest + s);
        commit_valid[s] = 1;
        w = log_entry[commit_index[s]];
        if (committed[w.rd] !== w.old_pr) $fatal(1, "FP reference retirement mismatch");
        pool.push_back(committed[w.rd]);
        committed[w.rd] = w.pr;
        architectural[w.rd] = w.value;
      end
      #1;
      for (int s = 0; s < lanes; s++)
      if (!commit_writer[s]) $fatal(1, "FP retirement prefix missing");
      tick();
      oldest += lanes;
      remaining -= lanes;
    end
    idle();
  endtask

  task automatic restore(input int checkpoint, cut);
    idle();
    rewind = 1;
    restore_id = branch_checkpoint_t'(checkpoint);
    while (tail > cut) begin
      writer_t w;
      tail--;
      w = log_entry[owner_t'(tail)];
      younger[owner_t'(tail)] = 1;
      speculative[w.rd] = w.old_pr;
      pool.push_front(w.pr);
    end
    tick();
    idle();
    check_state();
  endtask

  initial begin
    int outer, inner;
    idle();
    foreach (read_used[r]) begin
      read_used[r] = '1;
      read_source[r] = '0;
    end
    for (int r = 0; r < 32; r++) begin
      pool.push_back(fp_phys_t'(32 + r));
      speculative[r] = fp_phys_t'(r);
      committed[r] = fp_phys_t'(r);
      architectural[r] = 0;
    end
    reset = 1;
    tick();
    reset = 0;
    for (int shift = 0; shift < 12; shift++) begin
      grow(1 + shift % Width, -1);
      retire(tail - oldest);
      grow(5 + shift % Width, 0);
      outer = tail;
      grow(5, 1);
      inner = tail;
      grow(32 - (tail - oldest), -1);
      for (int s = 0; s < Width; s++) begin
        allocate_uop[s].execute.fp.valid = 1;
        allocate_uop[s].execute.fp.op = `RAPT_FP_OP_FADD_D;
      end
      #1;
      if (allocate_ready[0]) $fatal(1, "FP freelist accepted a 33rd speculative writer");
      retire(outer - oldest);
      grow(32 - (tail - oldest), -1);
      restore(1, inner);
      grow(9, -1);
      restore(0, outer);
      grow(32, -1);
      retire(32);
      if (pool.size() != 32) $fatal(1, "FP name leaked after nested recovery");
      check_state();
    end
    $display("PASS: %0d FP writes, width %0d, full FIFO, nested rewind and wrap", serial, Width);
    $finish;
  end
endmodule

// ---- tb_fp_registers ----
module tb_fp_registers;
  import rapt_pkg::*;
  localparam int Entries = 8;
  localparam int Bits = 3;
  localparam int GenBits = CoreConfig.rob_generation_bits;
  logic clock = 0, reset = 1, flush = 0;
  always #5 clock = ~clock;
  logic allocate_valid[2], commit_valid[2];
  uop_t allocate_uop[2];
  logic [Bits-1:0] allocate_index[2], commit_index[2], read_index[2];
  logic [GenBits-1:0] allocate_generation[2];
  fp_sources_t allocate_source[2], resident_source[2], read_source[2];
  logic [Bits-1:0] source_allocate_index[2], source_read_index[2];
  fp_wait_t [2:0] resolve_ready_tag[2];
  logic [2:0][63:0] resolve_value[2];
  logic [2:0] read_used[2];
  logic resolve_read = 0;
  logic [4:0] scalar_addr;
  logic [63:0] scalar_value;
  logic allocate_ready[2], commit_writer[2], checkpoint_valid[2];
  branch_checkpoint_t checkpoint_id[2], restore_id;
  logic rewind;
  logic [Entries-1:0] younger;
  for (genvar p = 0; p < 2; p++) begin : g_resolve
    assign read_used[p] = resolve_read ? 3'b111 : fp_sources(allocate_uop[p].execute.fp.valid,
        allocate_uop[p].execute.fp.op, allocate_uop[p].imm);
    assign read_source[p] = resolve_read ? resident_source[p] : allocate_source[p];
`ifdef RAPT_TEST_COMPACT_FP
    assign source_allocate_index[p] = operand_allocate_index[p];
    assign source_read_index[p] = operand_read_index[p];
`else
    assign source_allocate_index[p] = allocate_index[p];
    assign source_read_index[p] = read_index[p];
`endif
  end
  completion_t completion[2];
  rapt_fp_registers #(
      .Entries(Entries),
      .AllocateWidth(2),
      .ReadPorts(2),
      .ScalarRs1Port(1'b1),
      .CommitWidth(2),
      .CompletionPorts(2)
  ) dut (
      .dbg_sel(1'b0),
      .dbg_we(1'b0),
      .dbg_addr('0),
      .dbg_wdata('0),
      .dbg_rdata(),
      .owner_pr(),
      .read_wait(resolve_ready_tag),
      .read_value(resolve_value),
      .scalar_address(scalar_addr),
      .scalar_value,
      .*
  );
`ifdef RAPT_TEST_COMPACT_FP
  // Independent spill allocator models ROU slot ownership. The ROB-owner map
  // intentionally differs from slot indices (the seed repeatedly uses owner 7).
  logic source_allocate_ready[2];
  logic [Bits-1:0] operand_allocate_index[2], operand_read_index[2];
  logic operand_release_valid[2], operand_read_valid[2];
  logic [Bits-1:0] operand_release_index[2], owner_slot[Entries];
  logic allocate_payload[2], read_payload[2], read_valid[2];
  logic update_valid[Entries], update_payload[Entries];
  logic entry_valid[Entries], entry_payload[Entries];
  for (genvar p = 0; p < 2; p++) begin : g_source_lifecycle
    assign allocate_payload[p] = 1'b0;
    assign operand_release_valid[p] = commit_valid[p];
    assign operand_release_index[p] = owner_slot[commit_index[p]];
    assign operand_read_index[p] = owner_slot[read_index[p]];
    // This fixture reads payload only at explicit task checks; idle read ports
    // may name an owner that has already retired.
    assign operand_read_valid[p] = 1'b0;
    always_ff @(posedge clock) begin
      if (!(reset || flush) && allocate_valid[p]) begin
        assert (source_allocate_ready[p])
        else $fatal(1, "reference FP spill full");
        owner_slot[allocate_index[p]] <= operand_allocate_index[p];
      end
    end
  end
  for (genvar e = 0; e < Entries; e++) begin : g_no_update
    assign update_valid[e] = 1'b0;
    assign update_payload[e] = 1'b0;
  end
  rapt_operand_spill #(
      .PayloadT(logic),
      .Entries(Entries),
      .AllocateWidth(2),
      .ReleaseWidth(2),
      .ReadPorts(2),
      .IndexBits(Bits)
  ) reference_slots (
      .clock,
      .reset,
      .flush,
      .allocate_valid,
      .allocate_payload,
      .allocate_ready(source_allocate_ready),
      .allocate_index(operand_allocate_index),
      .release_valid(operand_release_valid),
      .release_index(operand_release_index),
      .read_index(operand_read_index),
      .read_valid,
      .read_payload,
      .update_valid,
      .update_payload,
      .entry_valid,
      .entry_payload
  );
`endif

  task automatic tick;
    @(posedge clock);
    #1;
    @(negedge clock);
  endtask
  task automatic clear_inputs;
    rewind = 0;
    restore_id = '0;
    younger = '0;
    for (int p = 0; p < 2; p++) begin
      checkpoint_valid[p] = 0;
      checkpoint_id[p] = '0;
      allocate_valid[p] = 0;
      allocate_uop[p] = '0;
      allocate_index[p] = '0;
      allocate_generation[p] = '0;
      commit_valid[p] = 0;
      commit_index[p] = '0;
      completion[p] = '0;
      read_index[p] = '0;
    end
  endtask
  task automatic writer(input int lane, owner, rd, generation = 1);
    allocate_valid[lane] = 1;
    allocate_index[lane] = Bits'(owner);
    allocate_generation[lane] = GenBits'(generation);
    allocate_uop[lane] = '0;
    allocate_uop[lane].execute.fp.valid = 1;
    allocate_uop[lane].execute.fp.op = `RAPT_FP_OP_FADD_D;
    allocate_uop[lane].execute.fp.rd = 5'(rd);
    allocate_uop[lane].execute.fp.rs1 = 1;
    allocate_uop[lane].execute.fp.rs2 = 2;
  endtask
  task automatic finish_owner(input int port, owner, input logic [63:0] data,
                              input int generation = 1);
    completion[port] = '0;
    completion[port].valid = 1;
    completion[port].fp_wen = 1;
    completion[port].dest = ROBIndexBits'(owner);
    completion[port].generation = GenBits'(generation);
    completion[port].fp_result = data;
  endtask
  task automatic retire(input int lane, owner);
    commit_valid[lane] = 1;
    commit_index[lane] = Bits'(owner);
  endtask
  task automatic seed(input int reg_index, input logic [63:0] data);
    clear_inputs();
    writer(0, 7, reg_index);
    tick();
    clear_inputs();
    finish_owner(0, 7, data);
    tick();
    clear_inputs();
    retire(0, 7);
    tick();
    clear_inputs();
  endtask
  task automatic read_arch(input int reg_index, input logic [63:0] expected);
    allocate_uop[0] = '0;
    allocate_uop[0].execute.fp.valid = 1;
    allocate_uop[0].execute.fp.op = `RAPT_FP_OP_FCLASS_D;
    allocate_uop[0].execute.fp.rs1 = 5'(reg_index);
    #1;
    if (resolve_ready_tag[0][0] != 0 || resolve_value[0][0] != expected)
      $fatal(
          1,
          "f%0d read tag=%0d value=%h expected=%h",
          reg_index,
          resolve_ready_tag[0][0],
          resolve_value[0][0],
          expected
      );
  endtask
  initial begin
    clear_inputs();
    repeat (3) tick();
    reset = 0;
    scalar_addr = 0;
    #1;
    if (scalar_value !== 0) $fatal(1, "scalar read before first commit");
    seed(0, 64'h0123456789abcdef);
    seed(1, 64'hfedcba9876543210);
    seed(2, 64'hffffffff3f800000);
    scalar_addr = 1;
    read_arch(0, 64'h0123456789abcdef);
    if (scalar_value !== 64'hfedcba9876543210) $fatal(1, "independent scalar address");

    clear_inputs();
    writer(0, 0, 0);
    writer(1, 1, 1);
    allocate_uop[1].execute.fp.op = `RAPT_FP_OP_FMADD_D;
    allocate_uop[1].execute.fp.rs1 = 0;
    allocate_uop[1].execute.fp.rs2 = 2;
    allocate_uop[1].execute.fp.rs3 = 1;
    #1;
    if (resolve_ready_tag[1][0] != fp_wait_tag(
            read_source[1][0]
        ) || resolve_ready_tag[1][2] != 0 || resolve_value[1][2] != 64'hfedcba9876543210)
      $fatal(1, "same-group RAW or FMA third-source WAR capture failed");
    tick();
    clear_inputs();
    writer(0, 2, 0);
    tick();
    clear_inputs();
    finish_owner(0, 2, 64'hbbbbbbbbbbbbbbbb);
    tick();
    clear_inputs();
    scalar_addr = 0;
    read_arch(0, 64'hbbbbbbbbbbbbbbbb);
    if (scalar_value !== 64'h0123456789abcdef) $fatal(1, "speculative scalar write");
    read_index[0] = 1;
    resolve_read = 1;
    #1;
    if (resolve_ready_tag[0][0] != fp_wait_tag(read_source[0][0]))
      $fatal(1, "younger WAW completion woke an older dependency");
    finish_owner(0, 0, 64'haaaaaaaaaaaaaaaa);
    #1;
    if (resolve_ready_tag[0][0] != 0 || resolve_value[0][0] != 64'haaaaaaaaaaaaaaaa)
      $fatal(1, "dispatch/completion bypass lost the old renamed producer");
    tick();
    clear_inputs();
    read_index[0] = 1;
    #1;
    if (resolve_ready_tag[0][0] != 0 || resolve_value[0][0] != 64'haaaaaaaaaaaaaaaa)
      $fatal(1, "completed producer slot did not resolve a resident source");
    resolve_read = 0;
    clear_inputs();
    retire(0, 0);
    tick();
    clear_inputs();
    read_arch(0, 64'hbbbbbbbbbbbbbbbb);
    if (dut.architectural[0] != 64'haaaaaaaaaaaaaaaa)
      $fatal(1, "speculative WAW escaped in-order architectural commit");
    finish_owner(0, 1, 64'hcccccccccccccccc);
    tick();
    clear_inputs();
    retire(0, 1);
    retire(1, 2);
    tick();
    clear_inputs();
    read_arch(0, 64'hbbbbbbbbbbbbbbbb);
    read_arch(1, 64'hcccccccccccccccc);

    clear_inputs();
    writer(0, 3, 3);
    writer(1, 4, 3);
    tick();
    clear_inputs();
    finish_owner(0, 3, 64'h1111111111111111);
    finish_owner(1, 4, 64'h2222222222222222);
    tick();
    clear_inputs();
    retire(0, 3);
    retire(1, 4);
    tick();
    clear_inputs();
    scalar_addr = 3;
    read_arch(3, 64'h2222222222222222);
    if (scalar_value !== 64'h2222222222222222) $fatal(1, "scalar WAW lane priority");

    writer(0, 3, 4, 2);
    writer(1, 4, 4, 2);
    tick();
    clear_inputs();
    finish_owner(0, 3, 64'h3333333333333333, 2);
    finish_owner(1, 4, 64'h4444444444444444, 2);
    tick();
    clear_inputs();
    retire(0, 3);
    flush = 1;
    tick();
    flush = 0;
    clear_inputs();
    read_arch(4, 64'h3333333333333333);

    writer(0, 0, 5, 9);
    tick();
    clear_inputs();
    finish_owner(0, 0, 64'hbadbadbadbadbad0, 8);
    tick();
    clear_inputs();
    allocate_uop[0].execute.fp.valid = 1;
    allocate_uop[0].execute.fp.op = `RAPT_FP_OP_FCLASS_D;
    allocate_uop[0].execute.fp.rs1 = 5;
    #1;
    if (resolve_ready_tag[0][0] != fp_wait_tag(read_source[0][0]))
      $fatal(1, "stale generation completed a reused owner");
    finish_owner(0, 0, 64'h5555555555555555, 9);
    tick();
    clear_inputs();
    retire(0, 0);
    tick();
    clear_inputs();
    read_arch(5, 64'h5555555555555555);
    $display("PASS: FP renaming f0, RAW/WAR/WAW, third source, commit prefix, flush and reuse");
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "FP register test timeout");
  end
endmodule

// ---- tb_feu_ooo ----
// Actual generic FP issue queue, all arithmetic pipelines, result queues and
// completion arbitration. Values are checked by owner, independent of order.
module tb_feu_ooo;
  import rapt_pkg::*;
  localparam int XLEN   = `RAPT_XLEN;
  localparam int Owners = CoreConfig.rob_entries;
  logic clock = 0, reset = 1, cancel_valid = 0;
  logic [ROBIndexBits-1:0] cancel_head = 0, cancel_owner = 0;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  dpu_iq_if #(.RS_SIZE(8)) disp_fpq ();
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t completion[CompletionPorts], external_wake, wb_fpu;
  completion_t local_fp_wake[CompletionPorts] = '{default: '0};
  logic completion_ready = 1, issue_enable;
  logic wb_accept;
  assign wb_accept = wb_fpu.valid && completion_ready;
  for (genvar p = 0; p < CompletionPorts; p++) begin
    if (p == 0)
      always_comb begin
        completion[p] = wb_fpu;
        completion[p].valid = wb_accept;
        completion[p].fp_prd = fp_phys_t'(wb_fpu.dest);
      end
    else if (p == 1) assign completion[p] = external_wake;
    else assign completion[p] = '0;
  end
  for (genvar s = 0; s < DispatchWidth; s++) assign disp_fpq.rs_idx[s] = disp_fpq.free_idx[s];
  // Fixture addresses 32..63 name literal operands. The other addresses
  // name results supplied by the independent completion scoreboard.
  logic [1:0][PLENPkg-1:0] int_source_regs[DispatchWidth];
  fp_sources_t fp_dispatch_source[DispatchWidth], fp_read_source;
  logic [2:0] fp_read_ready;
  logic [2:0][63:0] operand_read_value;
  logic [PLENPkg-1:0] int_operand_address;
  logic [XLEN-1:0] int_operand_value, n1_gpr[CoreConfig.phys_regs];
  logic int_operand_valid = 1;
  completion_t early_completion[CompletionPorts];
  logic [2:0][63:0] n1_literal[32];
  logic [63:0] n1_fp_value[Owners];
  logic [Owners-1:0] n1_fp_valid;
  for (genvar s = 0; s < DispatchWidth; s++) begin : g_n1_source
    for (genvar k = 0; k < 3; k++) begin : g_source
      assign fp_dispatch_source[s][k] = dispatch[s].fp_tag[k] == '0
          ? {1'b1, 5'(dispatch[s].dest)} : fp_phys_t'(dispatch[s].fp_tag[k]);
    end
    assign int_source_regs[s] = {
      '0, dispatch[s].pr1 == '0 ? PLENPkg'(dispatch[s].dest + 1) : dispatch[s].pr1
    };
  end
  for (genvar p = 0; p < CompletionPorts; p++) assign early_completion[p] = completion[p];
  assign int_operand_value = n1_gpr[int_operand_address];
  always_comb begin
    for (int k = 0; k < 3; k++) begin
      if (fp_read_source[k][5]) begin
        operand_read_value[k] = n1_literal[fp_read_source[k][4:0]][k];
        fp_read_ready[k] = 1'b1;
      end else begin
        operand_read_value[k] = n1_fp_value[ROBIndexBits'(fp_read_source[k])];
        fp_read_ready[k] = n1_fp_valid[ROBIndexBits'(fp_read_source[k])];
        for (int p = 0; p < CompletionPorts; p++) begin
          if (completion[p].valid && completion[p].fp_wen
              && fp_read_source[k] == fp_phys_t'(completion[p].dest)) begin
            fp_read_ready[k] = 1'b1;
            operand_read_value[k] = completion[p].fp_result;
          end
        end
      end
    end
  end
  always @(posedge clock) begin
    for (int p = 0; p < CompletionPorts; p++) begin
      if (completion[p].valid && completion[p].fp_wen) begin
        n1_fp_value[completion[p].dest] = completion[p].fp_result;
        n1_fp_valid[completion[p].dest] = 1;
      end
      if (completion[p].valid && completion[p].rd != 0)
        n1_gpr[completion[p].prd] = completion[p].result;
    end
    if (reset || cmu_bcast.flush_pipe) n1_fp_valid = '0;
  end
  // end JOB N
  rapt_feu #(.FPQ_SIZE(8)) dut (.*);
  `include "tb_core_bcast_defaults.svh"
  bit expected_valid[Owners], expected_trap[Owners], expected_fp[Owners];
  logic [63:0] expected_value[Owners];
  logic [4:0] expected_flags[Owners];
  dispatch_slot_t expected_packet[Owners];
  int expected_generation[Owners], issued_at[Owners], finished_at[Owners];
  int cycle = 0, outstanding = 0, finished = 0, max_active = 0, active = 0;
  int consecutive = 0, max_consecutive = 0, last_issue = -2;
  completion_t stalled_packet;
  bit was_stalled = 0;
  always @(posedge clock) begin
    cycle = cycle + 1;
    if (was_stalled && !reset && !cmu_bcast.flush_pipe && !cancel_valid
        && wb_fpu !== stalled_packet)
      $fatal(1, "stalled completion payload changed");
    was_stalled = !reset && !cmu_bcast.flush_pipe && !cancel_valid
        && wb_fpu.valid && !completion_ready;
    stalled_packet = wb_fpu;
    if (!reset && !cmu_bcast.flush_pipe) begin
      if (dut.iss.valid) begin
        if (issued_at[dut.iss.dest] >= 0) $fatal(1, "owner issued twice %0d", dut.iss.dest);
        issued_at[dut.iss.dest] = cycle;
        if (random_stalls && (dut.iss.op1 != (rapt_pkg::fp_from_integer(
                expected_packet[dut.iss.dest].uop.execute.fp.op, 0
            ) ? 64'(expected_packet[dut.iss.dest].op1) : expected_packet[dut.iss.dest].fp_value[0])
                || dut.iss.op2 != expected_packet[dut.iss.dest].fp_value[1] ||
                dut.iss.op3 != expected_packet[dut.iss.dest].fp_value[2]))
          $fatal(1, "random stream operands changed in IQ owner=%0d", dut.iss.dest);
        active++;
        if (active > max_active) max_active = active;
        consecutive = cycle == last_issue + 1 ? consecutive + 1 : 1;
        if (consecutive > max_consecutive) max_consecutive = consecutive;
        last_issue = cycle;
      end
      if (wb_accept) begin
        if (!expected_valid[wb_fpu.dest]) $fatal(1, "unexpected completion owner=%0d", wb_fpu.dest);
        if (wb_fpu.generation != expected_generation[wb_fpu.dest]
            || wb_fpu.trap != expected_trap[wb_fpu.dest]
            || wb_fpu.fp_wen != expected_fp[wb_fpu.dest])
          $fatal(1, "completion metadata mismatch owner=%0d", wb_fpu.dest);
        if (!wb_fpu.trap && (wb_fpu.fp_wen ? wb_fpu.fp_result != expected_value[wb_fpu.dest]
            : wb_fpu.result != XLEN'(expected_value[wb_fpu.dest])))
          $fatal(
              1,
              "owner=%0d op=%0d a=%h b=%h c=%h value=%h integer=%h expected=%h",
              wb_fpu.dest,
              expected_packet[wb_fpu.dest].uop.execute.fp.op,
              expected_packet[wb_fpu.dest].fp_value[0],
              expected_packet[wb_fpu.dest].fp_value[1],
              expected_packet[wb_fpu.dest].fp_value[2],
              wb_fpu.fp_result,
              wb_fpu.result,
              expected_value[wb_fpu.dest]
          );
        if (!wb_fpu.trap && wb_fpu.fp_flags != expected_flags[wb_fpu.dest])
          $fatal(
              1,
              "owner=%0d flags=%h expected=%h",
              wb_fpu.dest,
              wb_fpu.fp_flags,
              expected_flags[wb_fpu.dest]
          );
        if (wb_fpu.trap && wb_fpu.cause != `RAPT_CAUSE_ILLEGAL_INST)
          $fatal(1, "illegal rounding mode lost exception cause");
        expected_valid[wb_fpu.dest] = 0;
        finished_at[wb_fpu.dest] = cycle;
        outstanding--;
        active--;
        finished++;
      end
    end
  end
  task automatic tick(input int count = 1);
    repeat (count) begin
      @(posedge clock);
      #1;
      @(negedge clock);
    end
  endtask
  always @(posedge clock) begin
    if (!reset && !dut.read_ticket.valid && fp_read_source != '0)
      $fatal(1, "invalid FP read ticket exposed stale producer tags");
  end
  task automatic clear_scoreboard;
    outstanding = 0;
    active = 0;
    last_issue = -2;
    max_consecutive = 0;
    for (int e = 0; e < Owners; e++) begin
      expected_valid[e] = 0;
      issued_at[e] = -1;
      finished_at[e] = -1;
    end
  endtask
  function automatic dispatch_slot_t operation(input int owner, op, input logic [63:0] a, b = 0,
                                               c = 0, input int generation = 1);
    dispatch_slot_t packet;
    packet = '0;
    packet.dest = ROBIndexBits'(owner);
    packet.generation = $bits(packet.generation)'(generation);
    packet.uop.pc = XLEN'('h80000000 + 4 * owner);
    packet.uop.execute.fp.valid = 1;
    packet.uop.execute.fp.op = $bits(packet.uop.execute.fp.op)'(op);
    packet.uop.execute.fp.rd = 5'(owner);
    packet.uop.execute.fp.rm = 0;
    packet.fp_value = {c, b, a};
    packet.op1 = XLEN'(a);
    packet.uop.rd = rapt_pkg::fp_writes_register(1, packet.uop.execute.fp.op, 0) ? 0 : 7;
    packet.prd = packet.uop.rd == 0 ? 0 : 41;
    return packet;
  endfunction
  task automatic enqueue(input dispatch_slot_t packet, input logic [63:0] expected,
                         input logic [4:0] flags = 0, input bit trap = 0);
    int timeout;
    timeout = 0;
    while (!disp_fpq.free_found[0]) begin
      tick();
      if (timeout++ > 400) $fatal(1, "enqueue timeout");
    end
    if (expected_valid[packet.dest]) $fatal(1, "test reused live owner");
    expected_valid[packet.dest] = 1;
    expected_packet[packet.dest] = packet;
    expected_value[packet.dest] = expected;
    expected_flags[packet.dest] = flags;
    expected_trap[packet.dest] = trap;
    expected_fp[packet.dest] = !trap && rapt_pkg::fp_writes_register(1,
        packet.uop.execute.fp.op, packet.uop.imm);
    expected_generation[packet.dest] = int'(packet.generation);
    issued_at[packet.dest] = -1;
    finished_at[packet.dest] = -1;
    outstanding++;
    dispatch[0] = packet;
    // JOB N: seed the external RF provider before the allocation edge.
    n1_literal[5'(packet.dest)] = packet.fp_value;
    for (int k = 0; k < 3; k++) begin
      if (packet.fp_tag[k] != '0) n1_fp_valid[ROBIndexBits'(packet.fp_tag[k])] = 0;
    end
    if (rapt_pkg::fp_from_integer(packet.uop.execute.fp.op, packet.uop.imm))
      n1_gpr[packet.pr1=='0?PLENPkg'(packet.dest+1) : packet.pr1] = packet.op1;
    // end JOB N
    disp_fpq.accept[0] = 1;
    tick();
    disp_fpq.accept[0] = 0;
    dispatch[0] = '0;
  endtask
  task automatic drain;
    int timeout;
    timeout = 0;
    while (outstanding != 0) begin
      tick();
      if (timeout++ > 600) $fatal(1, "completion timeout outstanding=%0d", outstanding);
    end
    tick(3);
  endtask
  // Recovery must cancel the transfer without changing the selected payload.
  // Exercise every execution unit with a resident ready to issue at the edge.
  task automatic recovery_selection;
    for (int use_reset = 0; use_reset < 2; use_reset++) begin
      for (int unit_id = 0; unit_id < 10; unit_id++) begin
        dispatch_slot_t packet;
        logic [$bits(dut.iss)-2:0] payload;
        int op;
        case (unit_id)
          0: op = `RAPT_FP_OP_FCLASS_D;
          1: op = `RAPT_FP_OP_FADD_D;
          2: op = `RAPT_FP_OP_FMUL_D;
          3: op = `RAPT_FP_OP_FDIV_D;
          4: op = `RAPT_FP_OP_FCVT_D_S;
          5: op = `RAPT_FP_OP_FCVT_S_D;
          6: op = `RAPT_FP_OP_FCVT_D_W;
          7: op = `RAPT_FP_OP_FCVT_W_D;
          default: op = `RAPT_FP_OP_ZFHMIN;
        endcase
        // Keep entry zero blocked so recovery cannot silently select the same
        // payload through the empty-selector fallback to index zero.
        packet = operation(0, `RAPT_FP_OP_FADD_D, 0, 0);
        packet.fp_tag[0] = fp_wait_tag(6'd7);
        enqueue(packet, 0);
        packet = operation(1, op, 64'h3ff0000000000000, 64'h4000000000000000);
        if (unit_id == 8) packet.uop.imm = 32'h40200053;  // FCVT.S.H
        if (unit_id == 9) packet.uop.imm = 32'h44100053;  // FCVT.H.D
        enqueue(packet, 0);
        // JOB N: observe a populated read ticket before probing its transfer gate.
        for (int wait_cycle = 0; wait_cycle < 4 && !dut.iss.valid; wait_cycle++) tick();
        // end JOB N
        #1;
        if (!dut.iss.valid) $fatal(1, "recovery test has no ready issue");
        payload = dut.iss[$bits(dut.iss)-2:0];
        if (use_reset) reset = 1;
        else cmu_bcast.flush_pipe = 1;
        #1;
        if (dut.iss.valid || dut.fp_launch || wb_fpu.valid || issue_enable)
          $fatal(1, "recovery allowed an FP transfer");
        if (dut.iss[$bits(dut.iss)-2:0] !== payload)
          $fatal(1, "recovery steered FP payload unit=%0d reset=%0d", unit_id, use_reset);
        for (int u = 0; u < 10; u++)
        if (dut.unit_launch[u].valid) $fatal(1, "recovery allocated an FP owner");
        tick();
        reset = 0;
        cmu_bcast.flush_pipe = 0;
        clear_scoreboard();
        tick(20);
      end
    end
  endtask
  logic random_stalls = 0;
  logic [31:0] random_state = 32'hb16b00b5;
  function automatic int random_number;
    random_state ^= random_state << 13;
    random_state ^= random_state >> 17;
    random_state ^= random_state << 5;
    return int'(random_state & 32'h7fffffff);
  endfunction
  function automatic logic [63:0] single_integer(input int number);
    logic [31:0] bits;
    int magnitude, leading;
    bits = number < 0 ? 32'h80000000 : 0;
    magnitude = number < 0 ? -number : number;
    leading = 0;
    for (int bit_index = 0; bit_index < 24; bit_index++)
    if ((magnitude >> bit_index) != 0) leading = bit_index;
    if (magnitude != 0)
      bits |= (32'(127 + leading) << 23) | (32'(magnitude - (1 << leading)) << (23 - leading));
    return {32'hffffffff, bits};
  endfunction
  task automatic random_stream;
    for (int sample = 0; sample < 1200; sample ++) begin
      dispatch_slot_t packet;
      logic [63:0] a, b, c, expected;
      int x, y, z, answer, op, kind, owner;
      bit single_format;
      owner = sample % Owners;
      while (expected_valid[owner]) tick();
      x = random_number() % 31 + 1;
      y = random_number() % 31 + 1;
      z = random_number() % 31 + 1;
      kind = random_number() % 12;
      single_format = (random_number() % 2) != 0;
      case (kind)
        0: begin
          op = single_format ? `RAPT_FP_OP_FADD_S : `RAPT_FP_OP_FADD_D;
          answer = x+y;
        end
        1: begin
          op = single_format ? `RAPT_FP_OP_FSUB_S : `RAPT_FP_OP_FSUB_D;
          answer = x-y;
        end
        2: begin
          op = single_format ? `RAPT_FP_OP_FMUL_S : `RAPT_FP_OP_FMUL_D;
          answer = x*y;
        end
        3: begin
          op = single_format ? `RAPT_FP_OP_FMADD_S : `RAPT_FP_OP_FMADD_D;
          answer = x*y+z;
        end
        4: begin
          op = single_format ? `RAPT_FP_OP_FMSUB_S : `RAPT_FP_OP_FMSUB_D;
          answer = x*y-z;
        end
        5: begin
          op = single_format ? `RAPT_FP_OP_FMIN_S : `RAPT_FP_OP_FMIN_D;
          answer = x<y ? x : y;
        end
        6: begin
          op = single_format ? `RAPT_FP_OP_FMAX_S : `RAPT_FP_OP_FMAX_D;
          answer = x>y ? x : y;
        end
        7: begin
          op = single_format ? `RAPT_FP_OP_FCVT_S_W : `RAPT_FP_OP_FCVT_D_W;
          answer = x;
        end
        8: begin
          op = single_format ? `RAPT_FP_OP_FCVT_W_S : `RAPT_FP_OP_FCVT_W_D;
          answer = x;
        end
        9: begin
          op = single_format ? `RAPT_FP_OP_FCVT_S_D : `RAPT_FP_OP_FCVT_D_S;
          answer = x;
        end
        10: begin
          op = single_format ? `RAPT_FP_OP_FDIV_S : `RAPT_FP_OP_FDIV_D;
          answer = x;
          x=x*y;
        end
        default: begin
          op = single_format ? `RAPT_FP_OP_FSQRT_S : `RAPT_FP_OP_FSQRT_D;
          answer = x;
          x=x*x;
        end
      endcase
      a = single_format ? single_integer(x) : $realtobits(real'(x));
      b = single_format ? single_integer(y) : $realtobits(real'(y));
      c = single_format ? single_integer(z) : $realtobits(real'(z));
      expected = single_format ? single_integer(answer) : $realtobits(real'(answer));
      if (kind == 7) a = 64'(x);
      if (kind == 8) expected = 64'(answer);
      if (kind == 9) a = single_format ? $realtobits(real'(x)) : single_integer(x);
      packet = operation(owner, op, a, b, c, 4 + sample / Owners);
      // Exact operations still change rm every cycle, stressing ownership of
      // pipeline controls and values as different units finish together.
      packet.uop.execute.fp.rm = 3'(random_number() % 5);
      if ((kind == 1 && x == y) || (kind == 4 && x * y == z)) packet.uop.execute.fp.rm = 0;
      enqueue(packet, expected);
    end
    drain();
  endtask
  always @(negedge clock) if (random_stalls) completion_ready = (random_number() % 4) != 0;
  initial begin
    dispatch = '{default:'0};
    disp_fpq.accept = '{default:0};
    external_wake = '0;
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, 0, 0);
    clear_scoreboard();
    tick(3);
    reset = 0;
    recovery_selection();
    enqueue(operation(0, `RAPT_FP_OP_FDIV_D, 64'h401c000000000000, 64'h4008000000000000),
            64'h4002aaaaaaaaaaab, 1);
    enqueue(operation(1, `RAPT_FP_OP_FDIV_D, 64'h4018000000000000, 64'h4008000000000000),
            64'h4000000000000000);
    enqueue(operation(2, `RAPT_FP_OP_FADD_D, 64'h3ff0000000000000, 64'h4000000000000000),
            64'h4008000000000000);
    drain();
    if (!(finished_at[2] < finished_at[0] && issued_at[2] < issued_at[1]))
      $fatal(1, "busy DIV blocked younger ready ADD");
    if (max_active < 2) $fatal(1, "FP execution never overlapped");

    clear_scoreboard();
    for (int n = 0; n < 12; n++)
    enqueue(operation(n, `RAPT_FP_OP_FADD_S, 64'hffffffff3f800000, 64'hffffffff40000000),
            64'hffffffff40400000);
    drain();
    if (max_consecutive < 8)
      $fatal(1, "fixed pipeline did not sustain a launch per cycle: %0d", max_consecutive);

    clear_scoreboard();
    completion_ready = 0;
    enqueue(operation(0, `RAPT_FP_OP_FMUL_D, 64'h4000000000000000, 64'h4008000000000000),
            64'h4018000000000000);
    enqueue(operation(
            1, `RAPT_FP_OP_FMADD_D, 64'h4000000000000000, 64'h4008000000000000, 64'h3ff0000000000000
            ), 64'h401c000000000000);
    enqueue(operation(2, `RAPT_FP_OP_FMUL_S, 64'hffffffff40000000, 64'hffffffff40400000),
            64'hffffffff40c00000);
    enqueue(operation(
            3, `RAPT_FP_OP_FMADD_S, 64'hffffffff40000000, 64'hffffffff40400000, 64'hffffffff3f800000
            ), 64'hffffffff40e00000);
    enqueue(operation(4, `RAPT_FP_OP_FCVT_D_S, 64'hffffffff3fc00000), 64'h3ff8000000000000);
    enqueue(operation(5, `RAPT_FP_OP_FCVT_S_D, 64'h3ff8000000000000), 64'hffffffff3fc00000);
    enqueue(operation(6, `RAPT_FP_OP_FCVT_D_W, 64'hfffffff9), 64'hc01c000000000000);
    enqueue(operation(7, `RAPT_FP_OP_FCVT_S_WU, 7), 64'hffffffff40e00000);
    enqueue(operation(8, `RAPT_FP_OP_FCVT_W_D, 64'h401c000000000000), 7);
    enqueue(operation(9, `RAPT_FP_OP_FCVT_W_S, 64'hffffffff40e00000), 7);
    enqueue(operation(10, `RAPT_FP_OP_FSQRT_D, 64'h4022000000000000), 64'h4008000000000000);
    enqueue(operation(11, `RAPT_FP_OP_FEQ_D, 64'h7ff0000000000001, 64'h3ff0000000000000), 0, 16);
    enqueue(operation(12, `RAPT_FP_OP_FCLASS_S, 64'hffffffff7f800000), 128);
    enqueue(operation(13, `RAPT_FP_OP_FMV_W_X, 64'h12345678), 64'hffffffff12345678);
    enqueue(operation(14, `RAPT_FP_OP_FMV_X_W, 64'hffffffff87654321), 64'hffffffff87654321);
    tick(100);
    if (outstanding != 15) $fatal(1, "completion escaped backpressure");
    completion_ready = 1;
    drain();

    clear_scoreboard();
    enqueue(operation(0, `RAPT_FP_OP_FCVT_S_W, 64'hfffffff9), 64'hffffffffc0e00000);
    enqueue(operation(1, `RAPT_FP_OP_FCVT_D_WU, 7), 64'h401c000000000000);
    if (XLEN == 64) begin
      enqueue(operation(2, `RAPT_FP_OP_FCVT_D_L, 64'hfffffffffffffff9), 64'hc01c000000000000);
      enqueue(operation(3, `RAPT_FP_OP_FCVT_S_L, 64'hfffffffffffffff9), 64'hffffffffc0e00000);
      enqueue(operation(4, `RAPT_FP_OP_FMV_D_X, 64'h0123456789abcdef), 64'h0123456789abcdef);
      enqueue(operation(5, `RAPT_FP_OP_FMV_X_D, 64'hfedcba9876543210), 64'hfedcba9876543210);
    end
    begin
      dispatch_slot_t packet;
      packet = operation(6, `RAPT_FP_OP_ZFHMIN, 64'hffffffffffff3c00);
      packet.uop.imm = 32'h40200053;  // FCVT.S.H
      enqueue(packet, 64'hffffffff3f800000);
      packet = operation(7, `RAPT_FP_OP_ZFHMIN, 64'h3ff0000000000000);
      packet.uop.imm = 32'h44100053;  // FCVT.H.D
      enqueue(packet, 64'hffffffffffff3c00);
      packet = operation(8, `RAPT_FP_OP_FCVT_W_D, 64'h3ff8000000000000);
      packet.uop.execute.fp.rm = 7;
      csr_bcast.frm = 1;
      enqueue(packet, 1, 1);
      drain();
      csr_bcast.frm = 0;
    end

    // A dependent FMA waits for its third FP producer; a GPR dependency with
    // the same numeric tag belongs to a separate namespace.
    clear_scoreboard();
    begin
      dispatch_slot_t packet;
      packet = operation(0, `RAPT_FP_OP_FMADD_D, 64'h4000000000000000, 64'h4008000000000000);
      packet.fp_tag[2] = fp_wait_tag(6'd7);
      enqueue(packet, 64'h401c000000000000);
      packet = operation(1, `RAPT_FP_OP_FCVT_D_W, 0);
      packet.pr1 = 8;
      enqueue(packet, 64'h4020000000000000);
      tick(3);
      if (issued_at[0] >= 0 || issued_at[1] >= 0) $fatal(1, "unready dependency issued");
      external_wake = '0;
      external_wake.valid = 1;
      external_wake.dest = 7;
      external_wake.fp_prd = 6'd7;
      external_wake.fp_wen = 1;
      external_wake.fp_result = 64'h3ff0000000000000;
      tick();
      external_wake = '0;
      tick(3);
      if (issued_at[0] < 0 || issued_at[1] >= 0) $fatal(1, "FP/GPR namespace or third wake failed");
      external_wake.valid = 1;
      external_wake.prd = 8;
      external_wake.rd = 3;
      external_wake.result = 8;
      tick();
      external_wake = '0;
      drain();
      packet = operation(2, `RAPT_FP_OP_FADD_D, 0, 64'h4000000000000000);
      packet.fp_tag[0] = fp_wait_tag(6'd7);
      external_wake.valid = 1;
      external_wake.dest = 7;
      external_wake.fp_prd = 6'd7;
      external_wake.fp_wen = 1;
      external_wake.fp_result = 64'h3ff0000000000000;
      enqueue(packet, 64'h4008000000000000);
      external_wake = '0;
      drain();
      packet = operation(3, `RAPT_FP_OP_FADD_D, 0, 0);
      packet.uop.execute.fp.rm = 5;
      enqueue(packet, 0, 0, 1);
      drain();
    end

    // Cancel completed and still-running younger owners without canceling an
    // older iterative operation. Flush then reuses the same ROB identities.
    clear_scoreboard();
    completion_ready = 0;
    enqueue(operation(0, `RAPT_FP_OP_FDIV_D, 64'h401c000000000000, 64'h4008000000000000),
            64'h4002aaaaaaaaaaab, 1);
    enqueue(operation(
            1, `RAPT_FP_OP_FMADD_D, 64'h4000000000000000, 64'h4008000000000000, 64'h3ff0000000000000
            ), 64'h401c000000000000);
    enqueue(operation(2, `RAPT_FP_OP_FADD_D, 64'h3ff0000000000000, 64'h4000000000000000),
            64'h4008000000000000);
    tick(3);
    cancel_valid = 1;
    cancel_owner = 0;
    tick();
    cancel_valid = 0;
    expected_valid[1] = 0;
    expected_valid[2] = 0;
    outstanding = 1;
    completion_ready = 1;
    drain();
    cmu_bcast.flush_pipe = 1;
    tick();
    cmu_bcast.flush_pipe = 0;
    clear_scoreboard();
    enqueue(operation(0, `RAPT_FP_OP_FMUL_D, 64'h4000000000000000, 64'h4008000000000000, 0, 2),
            64'h4018000000000000);
    tick(2);
    cmu_bcast.flush_pipe = 1;
    tick();
    cmu_bcast.flush_pipe = 0;
    clear_scoreboard();
    enqueue(operation(0, `RAPT_FP_OP_FADD_D, 64'h3ff0000000000000, 64'h4000000000000000, 0, 3),
            64'h4008000000000000);
    drain();
    tick(20);
    clear_scoreboard();
    random_stalls = 1;
    random_stream();
    random_stalls = 0;
    completion_ready = 1;
    $display(
        "PASS: FEU out-of-order, II=1, all result units, FMA/GPR dependencies, stalls, cancel/flush/reuse XLEN=%0d completions=%0d",
        XLEN, finished);
    $finish;
  end
  initial begin
    #2000000;
    $fatal(1, "FEU test timeout");
  end
endmodule

// ---- tb_fpu_multiformat ----
`include "rapt_fp_ops.svh"

// The fixed-format endpoints exercise the original precision-specific window.
// Define the reference module externally to compare against frozen older RTL.
`ifndef RAPT_FPU_MULTIFORMAT_REFERENCE
`define RAPT_FPU_MULTIFORMAT_REFERENCE rapt_fpu_mul_fma
`endif
module tb_fpu_multiformat;
  logic clock = 0;
  logic reset = 1, flush = 0, valid = 0, is_fma = 0, target_double = 0;
  logic ready, result_valid;
  logic [5:0] op = 0;
  logic [63:0] operand_a = 0, operand_b = 0, operand_c = 0, result;
  logic [2:0] rounding_mode = 0;
  logic [4:0] flags;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] mul_result_o;
  logic [4:0] mul_flags_o;
  logic mul_result_valid_o;
  /* verilator lint_on UNUSEDSIGNAL */
  localparam int PipeLatency = 4;
  logic [1:0] reference_ready, reference_valid;
  logic [63:0] reference_result[2];
  logic [4:0] reference_flags[2];
  logic [PipeLatency-1:0] expected_valid = '0, expected_double = '0;
  logic [63:0] history_a[PipeLatency], history_b[PipeLatency], history_c[PipeLatency];
  logic [5:0] history_op[PipeLatency];
  logic [2:0] history_rm[PipeLatency];
  logic [63:0] counts[2][5][5] = '{default: '0};
  logic [63:0] directed = 0, accepted = 0, completed = 0, killed = 0;
  logic [63:0] rng = 64'hac5317e4682f9bd1;
  integer random_vectors = 200000;
  localparam int Corners = 24;
  always #5 clock = ~clock;

  rapt_fpu_fp_product dut (.*);
  for (genvar fmt = 0; fmt < 2; fmt++) begin : g_reference
    `RAPT_FPU_MULTIFORMAT_REFERENCE #(
        .TARGET_DOUBLE(fmt == 1)
    ) reference_unit (
        .clock,
        .reset,
        .flush,
        .valid(valid && target_double == (fmt == 1)),
        .is_fma,
        .ready(reference_ready[fmt]),
        .op,
        .operand_a,
        .operand_b,
        .operand_c,
        .rounding_mode,
        .result(reference_result[fmt]),
        .flags(reference_flags[fmt]),
        .result_valid(reference_valid[fmt])
    );
  end

  function automatic logic [63:0] random_word();
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
  endfunction

  function automatic logic [63:0] corner(input bit fmt, input int index);
    logic [63:0] value;
    case (index)
      0: value = 0;
      1: value = fmt ? 64'h8000000000000000 : 64'h80000000;
      2: value = 1;
      3: value = fmt ? 64'h8000000000000001 : 64'h80000001;
      4: value = fmt ? 64'h000fffffffffffff : 64'h007fffff;
      5: value = fmt ? 64'h800fffffffffffff : 64'h807fffff;
      6: value = fmt ? 64'h0010000000000000 : 64'h00800000;
      7: value = fmt ? 64'h8010000000000000 : 64'h80800000;
      8: value = fmt ? 64'h3ff0000000000000 : 64'h3f800000;
      9: value = fmt ? 64'hbff0000000000000 : 64'hbf800000;
      10: value = fmt ? 64'h3ff0000000000001 : 64'h3f800001;
      11: value = fmt ? 64'h3fefffffffffffff : 64'h3f7fffff;
      12: value = fmt ? 64'h7fefffffffffffff : 64'h7f7fffff;
      13: value = fmt ? 64'hffefffffffffffff : 64'hff7fffff;
      14: value = fmt ? 64'h7ff0000000000000 : 64'h7f800000;
      15: value = fmt ? 64'hfff0000000000000 : 64'hff800000;
      16: value = fmt ? 64'h7ff0000000000001 : 64'h7f800001;
      17: value = fmt ? 64'hfff7ffffffffffff : 64'hffbfffff;
      18: value = fmt ? 64'h7ff8bad012345678 : 64'h7fc12345;
      19: value = fmt ? 64'hfffabcdef1234567 : 64'hffeabcde;
      20: value = fmt ? 64'h001fffffffffffff : 64'h00ffffff;
      21: value = fmt ? 64'h3fe0000000000000 : 64'h3f000000;
      22: value = fmt ? 64'h0020000000000000 : 64'h01000000;
      default: value = fmt ? 64'h3ff8000000000000 : 64'h3fc00000;
    endcase
    if (!fmt) value[63:32] = '1;
    return value;
  endfunction

  function automatic logic [63:0] random_operand(input bit fmt);
    logic [63:0] value;
    value = random_word();
    case (random_word() % 4)
      0: value = corner(fmt, int'(random_word() % Corners));
      1: begin
        if (fmt) value[62:52] = '0;
        else value[30:23] = '0;
      end
      default: ;
    endcase
    if (!fmt && random_word() % 16 != 0) value[63:32] = '1;
    return value;
  endfunction

  // Make the addend almost cancel the product, including deep cancellation.
  task automatic cancellation_operands(input bit fmt, input int variant);
    logic [105:0] exact_product;
    logic [52:0] mant_a, mant_b, mant_c;
    int fraction_bits, bias, exponent_a, exponent_b, exponent_c;
    bit sign_a, sign_b, sign_c;
    fraction_bits = fmt ? 52 : 23;
    bias = fmt ? 1023 : 127;
    exponent_a = int'(random_word() % (fmt ? 901 : 101)) - (fmt ? 450 : 50);
    exponent_b = int'(random_word() % (fmt ? 901 : 101)) - (fmt ? 450 : 50);
    mant_a = (53'b1 << fraction_bits) | (random_word() & ((53'b1 << fraction_bits) - 1));
    mant_b = (53'b1 << fraction_bits) | (random_word() & ((53'b1 << fraction_bits) - 1));
    exact_product = mant_a * mant_b;
    exponent_c = exponent_a + exponent_b;
    if (exact_product[2*fraction_bits+1]) begin
      mant_c = 53'(exact_product >> (fraction_bits + 1));
      exponent_c++;
    end else mant_c = 53'(exact_product >> fraction_bits);
    sign_a = 1'(random_word());
    sign_b = 1'(random_word());
    sign_c = sign_a ^ sign_b ^ (variant == 0 || variant == 3);
    if (fmt) begin
      operand_a = {sign_a, 11'(exponent_a + bias), mant_a[51:0]};
      operand_b = {sign_b, 11'(exponent_b + bias), mant_b[51:0]};
      operand_c = {sign_c, 11'(exponent_c + bias), mant_c[51:0]};
    end else begin
      operand_a = {32'hffff_ffff, sign_a, 8'(exponent_a + bias), mant_a[22:0]};
      operand_b = {32'hffff_ffff, sign_b, 8'(exponent_b + bias), mant_b[22:0]};
      operand_c = {32'hffff_ffff, sign_c, 8'(exponent_c + bias), mant_c[22:0]};
    end
    case (random_word() % 3)
      0: operand_c++;
      1: operand_c--;
      default: ;
    endcase
  endtask

  task automatic sample ();
    bit take;
    int operation_index;
    take = valid && ready && !reset && !flush;
    operation_index = is_fma ? 1 + ((int'(op) - 51) / 2) : 0;
    @(posedge clock);
    if (reset || flush) begin
      killed += 64'($countones(expected_valid[PipeLatency-2:0]));
      expected_valid = '0;
    end else begin
      for (int stage = PipeLatency - 1; stage > 0; stage--) begin
        history_a[stage] = history_a[stage-1];
        history_b[stage] = history_b[stage-1];
        history_c[stage] = history_c[stage-1];
        history_op[stage] = history_op[stage-1];
        history_rm[stage] = history_rm[stage-1];
      end
      history_a[0] = operand_a;
      history_b[0] = operand_b;
      history_c[0] = operand_c;
      history_op[0] = op;
      history_rm[0] = rounding_mode;
      expected_valid = {expected_valid[PipeLatency-2:0], take};
      expected_double = {expected_double[PipeLatency-2:0], target_double};
      if (take) begin
        accepted++;
        counts[int'(target_double)][operation_index][int'(rounding_mode)]++;
      end
    end
    #1;
    assert (ready == (&reference_ready))
    else $fatal(1, "format-dependent launch stall");
    assert (result_valid == expected_valid[PipeLatency-1] && result_valid == (|reference_valid))
    else $fatal(1, "multi-format latency changed");
    if (result_valid) begin
      assert (reference_valid == (expected_double[PipeLatency-1] ? 2'b10 : 2'b01))
      else $fatal(1, "wrong format owner");
      assert (result == reference_result[expected_double[PipeLatency-1]]
              && flags == reference_flags[expected_double[PipeLatency-1]])
      else begin
        $display("fmt=%0d op=%0d rm=%0d a=%h b=%h c=%h", expected_double[PipeLatency-1],
                 history_op[PipeLatency-1], history_rm[PipeLatency-1], history_a[PipeLatency-1],
                 history_b[PipeLatency-1], history_c[PipeLatency-1]);
        $fatal(1, "got=%h/%h expected=%h/%h", result, flags,
               reference_result[expected_double[PipeLatency-1]],
               reference_flags[expected_double[PipeLatency-1]]);
      end
      completed++;
    end
  endtask

  initial begin
    void'($value$plusargs("RANDOM_VECTORS=%d", random_vectors));
    repeat (3) begin
      @(negedge clock);
      sample ();
    end
    reset = 0;
    // Cross all directed operand classes for every operation and rounding mode.
    // Alternate formats each cycle so adjacent owners share no format state.
    for (int rm = 0; rm < 5; rm++)
    for (int operation_index = 0; operation_index < 5; operation_index++)
    for (int a = 0; a < Corners; a++)
    for (int b = 0; b < Corners; b++)
    for (int c = 0; c < (operation_index == 0 ? 1 : Corners); c++)
    for (int fmt = 0; fmt < 2; fmt++) begin
      @(negedge clock);
      valid = 1;
      target_double = 1'(fmt);
      is_fma = operation_index != 0;
      op = 6'(51 + fmt + 2 * (operation_index - 1));
      rounding_mode = 3'(rm);
      operand_a = corner(target_double, a);
      operand_b = corner(target_double, b);
      operand_c = corner(target_double, c);
      #1;
      sample ();
      directed++;
    end
    for (int rm = 0; rm < 5; rm++)
    for (int variant = 0; variant < 4; variant++)
    for (int vector_index = 0; vector_index < 2000; vector_index++)
    for (int fmt = 0; fmt < 2; fmt++) begin
      @(negedge clock);
      target_double = 1'(fmt);
      is_fma = 1;
      op = 6'(51 + fmt + 2 * variant);
      rounding_mode = 3'(rm);
      cancellation_operands(target_double, variant);
      #1;
      sample ();
      directed++;
    end
    for (int cycle = 0; cycle < random_vectors; cycle++) begin
      @(negedge clock);
      reset = cycle % 1009 == 1008;
      flush = random_word() % 127 == 0;
      valid = random_word() % 8 != 0;
      target_double = 1'(random_word());
      is_fma = random_word() % 5 != 0;
      op = 6'(51 + int'(target_double) + 2 * (random_word() % 4));
      rounding_mode = 3'(random_word() % 5);
      operand_a = random_operand(target_double);
      operand_b = random_operand(target_double);
      operand_c = random_operand(target_double);
      #1;
      sample ();
    end
    repeat (10) begin
      @(negedge clock);
      reset = 0;
      flush = 0;
      valid = 0;
      #1;
      sample ();
    end
    assert (accepted == completed + killed)
    else $fatal(1, "lost/duplicate format owner");
    for (int fmt = 0; fmt < 2; fmt++)
    for (int operation_index = 0; operation_index < 5; operation_index++)
    for (int rm = 0; rm < 5; rm++) begin
      assert (counts[fmt][operation_index][rm] > 500)
      else $fatal(1, "coverage gap");
      $display("vectors fmt=%0d operation=%0d rm=%0d count=%0d", fmt, operation_index, rm,
               counts[fmt][operation_index][rm]);
    end
    $display("PASS: multi-format directed=%0d accepted=%0d completed=%0d killed=%0d", directed,
             accepted, completed, killed);
    $finish;
  end
endmodule
`undef RAPT_FPU_MULTIFORMAT_REFERENCE

// ---- tb_fpu_narrow_boundaries ----
// Known IEEE results cover the source-subnormal reduction and each end of the
// bounded shift window. Consecutive launches also check the three-cycle slot.
module tb_fpu_narrow_boundaries;
  logic clock = 0, reset = 1, flush = 0, valid = 0;
  logic [63:0] operand = 0, result;
  logic [2:0] rounding_mode = 0;
  logic ready, result_valid;
  logic [4:0] flags;
  logic [31:0] expected_input = 0;
  logic [4:0] expected_input_flags = 0;
  logic [2:0] expected_valid = '0;
  logic [31:0] expected_result[3];
  logic [4:0] expected_flags[3];
  int accepted = 0, completed = 0, killed = 0;
  always #5 clock = ~clock;
  rapt_fpu_convert_narrow dut (.*);

  task automatic sample ();
    @(posedge clock);
    if (reset || flush) begin
      killed += $countones(expected_valid[1:0]);
      expected_valid = '0;
    end else begin
      for (int stage = 2; stage > 0; stage--) begin
        expected_result[stage] = expected_result[stage-1];
        expected_flags[stage] = expected_flags[stage-1];
      end
      expected_result[0] = expected_input;
      expected_flags[0] = expected_input_flags;
      expected_valid = {expected_valid[1:0], valid};
      if (valid) accepted++;
    end
    #1;
    assert (ready == (!reset && !flush))
    else $fatal(1, "converter stalled");
    assert (result_valid == expected_valid[2])
    else $fatal(1, "converter latency changed");
    if (result_valid) begin
      assert (result == {32'hffff_ffff, expected_result[2]} && flags == expected_flags[2])
      else
        $fatal(
            1,
            "narrow result=%h/%h expected=%h/%h",
            result,
            flags,
            expected_result[2],
            expected_flags[2]
        );
      completed++;
    end
  endtask

  task automatic launch(input logic [63:0] value, input int mode, input logic [31:0] answer,
                        input logic [4:0] exceptions);
    @(negedge clock);
    reset = 0;
    flush = 0;
    valid = 1;
    operand = value;
    rounding_mode = 3'(mode);
    expected_input = answer;
    expected_input_flags = exceptions;
    sample ();
  endtask

  initial begin
    logic [63:0] sign_d;
    logic [31:0] sign_s, directed_tiny, half_tiny, above_half, overflow;
    bit magnitude_up;
    repeat (3) begin
      @(negedge clock);
      sample ();
    end
    for (int mode = 0; mode < 5; mode++)
    for (int negative = 0; negative < 2; negative++) begin
      sign_d = 64'(negative) << 63;
      sign_s = 32'(negative) << 31;
      magnitude_up = (mode == 2 && negative != 0) || (mode == 3 && negative == 0);
      directed_tiny = sign_s | 32'(magnitude_up);
      half_tiny = sign_s | 32'(magnitude_up || mode == 4);
      above_half = sign_s | 32'(magnitude_up || mode == 0 || mode == 4);
      overflow = sign_s | ((mode == 0 || mode == 4 || magnitude_up)
          ? 32'h7f80_0000 : 32'h7f7f_ffff);
      launch(sign_d, mode, sign_s, 0);
      launch(sign_d | 64'h0000_0000_0000_0001, mode, directed_tiny, 5'h03);
      launch(sign_d | 64'h000f_ffff_ffff_ffff, mode, directed_tiny, 5'h03);
      launch(sign_d | 64'h0010_0000_0000_0000, mode, directed_tiny, 5'h03);
      launch(sign_d | 64'h3680_0000_0000_0000, mode, directed_tiny, 5'h03);
      launch(sign_d | 64'h368f_ffff_ffff_ffff, mode, directed_tiny, 5'h03);
      launch(sign_d | 64'h3690_0000_0000_0000, mode, half_tiny, 5'h03);
      launch(sign_d | 64'h3690_0000_0000_0001, mode, above_half, 5'h03);
      launch(sign_d | 64'h36a0_0000_0000_0000, mode, sign_s | 32'h0000_0001, 0);
      launch(sign_d | 64'h3810_0000_0000_0000, mode, sign_s | 32'h0080_0000, 0);
      launch(sign_d | 64'h47ef_ffff_e000_0000, mode, sign_s | 32'h7f7f_ffff, 0);
      launch(sign_d | 64'h47f0_0000_0000_0000, mode, overflow, 5'h05);
      launch(sign_d | 64'h7fef_ffff_ffff_ffff, mode, overflow, 5'h05);
      launch(sign_d | 64'h7ff0_0000_0000_0000, mode, sign_s | 32'h7f80_0000, 0);
      launch(sign_d | 64'h7ff0_0000_0000_0001, mode, 32'h7fc0_0000, 5'h10);
      launch(sign_d | 64'h7ff8_1234_5678_9abc, mode, 32'h7fc0_0000, 0);
      launch(sign_d, mode, sign_s, 0);
      launch(sign_d | 64'h3810_0000_0000_0000, mode, sign_s | 32'h0080_0000, 0);
      @(negedge clock);
      valid = 0;
      flush = 1;
      sample ();
    end
    repeat (4) begin
      @(negedge clock);
      flush = 0;
      valid = 0;
      sample ();
    end
    assert (accepted == 180 && accepted == completed + killed && killed == 20)
    else $fatal(1, "converter coverage/ownership gap");
    $display("PASS: narrow boundary rounding/flags/latency accepted=%0d completed=%0d killed=%0d",
             accepted, completed, killed);
    $finish;
  end
endmodule

// ---- tb_muldiv_flush_reuse ----
module tb_muldiv_flush_reuse #(
    parameter bit CheckOperandIndependence = 0
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int MdqSize = 4;
  localparam int RobBits = $clog2(`RAPT_ROB_SIZE);

  logic clock = 1'b0;
  logic reset = 1'b1;

  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
  logic dispatch_ready[rapt_pkg::DispatchWidth];
  dpu_iq_if #(.RS_SIZE(MdqSize)) disp ();
  rapt_pkg::completion_t exu_rou;
  rapt_pkg::completion_t exu_rou_b;
  rapt_pkg::completion_t exu_ioq_bcast;
  rapt_pkg::completion_t exu_wb_mul;
  rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
  localparam int MemoryPort = rapt_pkg::completion_memory_port(rapt_pkg::CoreConfig);
  localparam int MulPort = rapt_pkg::completion_mul_port(rapt_pkg::CoreConfig);
  for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin : g_completion
    if (p == 0) assign completion[p] = exu_rou;
    else if (p == 1) assign completion[p] = exu_rou_b;
    else if (p == MemoryPort) assign completion[p] = exu_ioq_bcast;
    else if (p == MulPort) assign completion[p] = exu_wb_mul;
    else assign completion[p] = '0;
  end

  // JOB N: independent RF banks for the normal and complemented streams.
  logic [1:0][`RAPT_PHY_LEN-1:0] n1_dispatch_int[rapt_pkg::DispatchWidth];
  logic [`RAPT_PHY_LEN-1:0] n1_read_address[2];
  logic [XLEN-1:0] n1_read_value[2];
  logic n1_read_valid[2];
  logic [XLEN-1:0] n1_rf[rapt_pkg::CoreConfig.phys_regs];
  logic [XLEN-1:0] n1_other_rf[rapt_pkg::CoreConfig.phys_regs];
  int n1_next_source = 40;
  for (genvar r = 0; r < 2; r++) begin : g_n1_read
    assign n1_read_value[r] = n1_rf[n1_read_address[r]];
    assign n1_read_valid[r] = 1'b1;
  end
  always @(posedge clock) begin
    for (int p = 0; p < rapt_pkg::CompletionPorts; p++) begin
      if (!reset && completion[p].valid && completion[p].prd != '0)
        n1_rf[completion[p].prd] = completion[p].result;
    end
  end
  // end JOB N
  rapt_ieu_muldiv #(
      .MDQ_SIZE(MdqSize)
  ) dut (
      // JOB N
      .int_source_regs(n1_dispatch_int),
      .operand_read_address(n1_read_address),
      .operand_read_value(n1_read_value),
      .operand_read_valid(n1_read_valid),
      .early_completion(completion),
      // end JOB N
      .completion(completion),
      .clock(clock),
      .reset(reset),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .cmu_bcast(cmu_bcast),
      .dispatch(dispatch),
      .disp(disp),

      .exu_wb_mul(exu_wb_mul)
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  task automatic init_inputs;
    begin
      init_cmu_bcast_defaults();

      for (int s = 0; s < rapt_pkg::DispatchWidth; s++) begin
        n1_dispatch_int[s] = '0;  // JOB N
        dispatch[s].uop = '0;
        dispatch[s].op1 = '0;
        dispatch[s].op2 = '0;
        dispatch[s].pr1 = '0;
        dispatch[s].pr2 = '0;
        dispatch[s].prd = '0;
        dispatch[s].prs = '0;
        dispatch[s].dest = '0;
        disp.accept[s] = 1'b0;
      end
      disp.rs_idx[1] = '0;

      exu_rou.valid = 1'b0;
      exu_rou.prd = '0;
      exu_rou.result = '0;
      exu_rou_b.valid = 1'b0;
      exu_rou_b.prd = '0;
      exu_rou_b.result = '0;
      exu_ioq_bcast.valid = 1'b0;
      exu_ioq_bcast.prd = '0;
      exu_ioq_bcast.result = '0;
    end
  endtask

  task automatic dispatch_md(
      input logic [4:0] alu, input logic [XLEN-1:0] op1, input logic [XLEN-1:0] op2,
      input logic [$clog2(`RAPT_ROB_SIZE)-1:0] dest, input logic [`RAPT_PHY_LEN-1:0] prd,
      input logic [`RAPT_REG_LEN-1:0] rd, input logic [XLEN-1:0] pc, input logic word_op,
      input logic [`RAPT_PHY_LEN-1:0] wait_pr1);
    begin
      check(disp.free_found[0], "MULDIV queue had no free dispatch slot");
      dispatch[0].uop = '0;
      dispatch[0].uop.pc = pc;

      dispatch[0].uop.execute.int_op.alu = {1'b0, alu};
      dispatch[0].uop.rd = rd;
      dispatch[0].uop.execute.int_op.word = word_op;
      dispatch[0].op1 = op1;
      dispatch[0].op2 = op2;
      dispatch[0].pr1 = wait_pr1;
      dispatch[0].pr2 = '0;
      dispatch[0].prd = prd;
      dispatch[0].dest = dest;
      // JOB N: ready tags may be zero; RF identities remain nonzero.
      n1_dispatch_int[0][0] = wait_pr1 == '0 ? `RAPT_PHY_LEN'(n1_next_source) : wait_pr1;
      n1_dispatch_int[0][1] = `RAPT_PHY_LEN'(n1_next_source + 1);
      n1_rf[n1_dispatch_int[0][0]] = op1;
      n1_rf[n1_dispatch_int[0][1]] = op2;
      n1_other_rf[n1_dispatch_int[0][0]] = ~op1;
      n1_other_rf[n1_dispatch_int[0][1]] = ~op2;
      n1_next_source = n1_next_source >= 62 ? 40 : n1_next_source + 2;
      // end JOB N

      disp.accept[0] = 1'b1;
      tick(1);

      disp.accept[0] = 1'b0;
    end
  endtask

  int paired_mdq_issues = 0, paired_mdq_completions = 0, differing_mdq_issues = 0;
  // Zkt requires data-independent MUL timing only. The divider deliberately
  // skips leading dividend zeros, so pair checks run in the MUL-only phase.
  bit zkt_window = 0;
  if (CheckOperandIndependence) begin : g_pair
    rapt_pkg::dispatch_slot_t other_dispatch[rapt_pkg::DispatchWidth];
    rapt_pkg::completion_t other_completion[rapt_pkg::CompletionPorts];
    rapt_pkg::completion_t other_wb;
    dpu_iq_if #(.RS_SIZE(MdqSize)) other_disp ();
    // JOB N
    logic [`RAPT_PHY_LEN-1:0] other_read_address[2];
    logic [XLEN-1:0] other_read_value[2];
    for (genvar r = 0; r < 2; r++) begin : g_n1_other_read
      assign other_read_value[r] = n1_other_rf[other_read_address[r]];
    end
    always @(posedge clock) begin
      for (int p = 0; p < rapt_pkg::CompletionPorts; p++) begin
        if (!reset && other_completion[p].valid && other_completion[p].prd != '0)
          n1_other_rf[other_completion[p].prd] = other_completion[p].result;
      end
    end
    // end JOB N
    rapt_ieu_muldiv #(
        .MDQ_SIZE(MdqSize)
    ) other (
        // JOB N
        .int_source_regs(n1_dispatch_int),
        .operand_read_address(other_read_address),
        .operand_read_value(other_read_value),
        .operand_read_valid(n1_read_valid),
        .early_completion(other_completion),
        // end JOB N
        .completion(other_completion),
        .clock,
        .reset,
        .cancel_valid(1'b0),
        .cancel_head('0),
        .cancel_owner('0),
        .cmu_bcast,
        .dispatch(other_dispatch),
        .disp(other_disp),
        .exu_wb_mul(other_wb)
    );
    for (genvar s = 0; s < rapt_pkg::DispatchWidth; s++) begin
      assign other_disp.accept[s] = disp.accept[s];
      assign other_disp.rs_idx[s] = disp.rs_idx[s];
      always_comb begin
        other_dispatch[s] = dispatch[s];
        other_dispatch[s].op1 = ~dispatch[s].op1;
        other_dispatch[s].op2 = ~dispatch[s].op2;
      end
    end
    for (genvar p = 0; p < rapt_pkg::CompletionPorts; p++) begin
      if (p == MulPort) assign other_completion[p] = other_wb;
      else
        always_comb begin
          other_completion[p] = completion[p];
          other_completion[p].result = ~completion[p].result;
        end
    end
    always @(posedge clock)
      if (!reset && zkt_window) begin
        for (int s = 0; s < rapt_pkg::DispatchWidth; s++)
        assert ({disp.free_found[s], disp.free_idx[s]} == {other_disp.free_found[s], other_disp.free_idx[s]})
        else $fatal(1, "operand-dependent MDQ capacity/allocation");
        assert ({dut.sel_found, dut.fu_in_ready} == {other.sel_found, other.fu_in_ready})
        else $fatal(1, "operand-dependent MDQ issue timing");
        if (dut.sel_found)
          assert (dut.sel_idx == other.sel_idx)
          else $fatal(1, "operand-dependent MDQ issue identity");
        // JOB N: coverage follows FU acceptance, including dispatch-to-RR bypass.
        assert (dut.read_ticket_fire == other.read_ticket_fire)
        else $fatal(1, "operand-dependent MDQ register-read acceptance");
        if (dut.read_ticket_fire) begin
          assert (dut.read_ticket_index == other.read_ticket_index)
          else $fatal(1, "operand-dependent MDQ register-read identity");
          paired_mdq_issues++;
          if (n1_read_value[0] != other_read_value[0] || n1_read_value[1] != other_read_value[1])
            differing_mdq_issues++;
        end
        // end JOB N
        assert (exu_wb_mul.valid == other_wb.valid)
        else $fatal(1, "operand-dependent MDQ completion timing");
        if (exu_wb_mul.valid) begin
          automatic rapt_pkg::completion_t a = exu_wb_mul, b = other_wb;
          a.result = '0;
          b.result = '0;
          assert (a == b)
          else $fatal(1, "operand-dependent MDQ completion identity");
          paired_mdq_completions++;
        end
      end
  end

  task automatic mdq_wakeup_cases;
    int count;
    zkt_window = 1;
    for (int mode = 0; mode < 3; mode++) begin
      cmu_bcast.flush_pipe = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      if (mode == 0) begin
        exu_rou.valid = 1;
        exu_rou.prd = `RAPT_PHY_LEN'(17);
        exu_rou.result = XLEN'(6);
      end
      if (mode == 2)
        dispatch_md(`RAPT_ALU_MUL___, XLEN'(6), XLEN'(7), RobBits'(20), `RAPT_PHY_LEN'(17), 5'd5,
                    XLEN'('h80003000), 0, '0);
      dispatch_md(`RAPT_ALU_MUL___, XLEN'(0), XLEN'(mode == 2 ? 2 : 7), RobBits'(21),
                  `RAPT_PHY_LEN'(18), 5'd6, XLEN'('h80003004), 0, `RAPT_PHY_LEN'(17));
      exu_rou.valid = 0;
      if (mode == 1) begin
        repeat (3) begin
          tick(1);
          check(!exu_wb_mul.valid, "unready MDQ consumer completed");
        end
        exu_ioq_bcast.valid = 1;
        exu_ioq_bcast.prd = `RAPT_PHY_LEN'(17);
        exu_ioq_bcast.result = XLEN'(6);
        tick(1);
        exu_ioq_bcast.valid = 0;
      end
      count = 0;
      repeat (20) begin
        #1;
        if (exu_wb_mul.valid) begin
          count++;
          check(exu_wb_mul.dest == RobBits'(21) || (mode == 2 && exu_wb_mul.dest == RobBits'(20)),
                "unexpected MDQ wakeup identity");
          check(exu_wb_mul.result == XLEN'(mode == 2 && exu_wb_mul.dest == RobBits'(21) ? 84 : 42),
                "MDQ wakeup/self-forward arithmetic mismatch");
        end
        tick(1);
      end
      check(count == (mode == 2 ? 2 : 1), "MDQ wakeup completion count");
      $display("PASS: MDQ wakeup mode=%0d XLEN=%0d", mode, XLEN);
    end
    // Every Zkt MUL-family op with ready operands; the paired instance sees
    // complemented values, so any data-dependent latency trips the pair checks.
    for (int op = 0; op < 4; op++)
      for (int sample = 0; sample < 2; sample ++) begin
        logic [4:0] alu;
        logic [XLEN-1:0] a, b;
        logic signed [2*XLEN-1:0] product;
        logic [XLEN-1:0] expected;
        alu = op == 0 ? `RAPT_ALU_MUL___ : op == 1 ? `RAPT_ALU_MULH__
          : op == 2 ? `RAPT_ALU_MULHSU : `RAPT_ALU_MULHU_;
        a = sample == 0 ? XLEN'(64'h0000_0000_0000_0003) : XLEN'(64'hfedc_ba98_7654_3210);
        b = sample == 0 ? XLEN'(64'h8000_0000_0000_0001) : XLEN'(64'h0123_4567_89ab_cdef);
        case (op)
          0, 1: product = $signed({{XLEN{a[XLEN-1]}}, a}) * $signed({{XLEN{b[XLEN-1]}}, b});
          2: product = $signed({{XLEN{a[XLEN-1]}}, a}) * $signed({{XLEN{1'b0}}, b});
          default: product = $signed({{XLEN{1'b0}}, a}) * $signed({{XLEN{1'b0}}, b});
        endcase
        expected = op == 0 ? product[XLEN-1:0] : product[2*XLEN-1:XLEN];
        dispatch_md(alu, a, b, RobBits'(24 + op), `RAPT_PHY_LEN'(26 + op), 5'(9 + op),
                    XLEN'('h80007000 + 4 * op), 0, '0);
        count = 0;
        repeat (20) begin
          #1;
          if (exu_wb_mul.valid) begin
            count++;
            check(exu_wb_mul.result == expected, "Zkt MUL sweep result mismatch");
          end
          tick(1);
        end
        check(count == 1, "Zkt MUL sweep completion count");
      end
    zkt_window = 0;
  endtask

  // Each request gets a unique PC. Use it to index the architectural oracle
  // independently of the FU tag and MDQ slot, both of which are reused.
  localparam int StreamSize = 256;
  localparam int GenBits = $bits(dispatch[0].generation);
  bit tracking;
  bit live[StreamSize];
  logic [XLEN-1:0] reference[StreamSize];
  int completions, overtakes;

  always @(posedge clock) begin
    if (tracking && exu_wb_mul.valid) begin
      automatic int n = int'((exu_wb_mul.pc - 'h8000_8000) >> 2);
      check(n < StreamSize && n >= 0 && live[n], "unexpected writeback");
      check(
          exu_wb_mul.generation == GenBits'(n / 4) && exu_wb_mul.dest == RobBits'(n)
            && exu_wb_mul.prd == `RAPT_PHY_LEN'(1 + n % 28)
            && exu_wb_mul.rd == 5'(1 + n % 30),
          "writeback metadata mismatch");
      check(exu_wb_mul.result == reference[n], "mixed MDQ stream arithmetic mismatch");
      if (n > 1 && live[0]) overtakes++;
      live[n] = 0;
      completions++;
    end
  end

  task automatic mixed_mdq_stream;
    logic [XLEN-1:0] a, b;
    logic signed [2*XLEN-1:0] product;
    logic [4:0] op;
    bit word_op;
    tracking = 1;
    for (int n = 0; n < StreamSize; n++) begin
      int choice;
      while (!disp.free_found[0]) tick(1);
      n1_next_source = 40 + 2 * int'(disp.free_idx[0]);
      choice = n < 2 ? 3 : n < 20 ? n % 3 : int'($urandom_range(4));
      a = n < 2 ? '1 : XLEN'({$urandom, $urandom});
      b = n < 2 ? XLEN'(7) : XLEN'({$urandom, $urandom});
      word_op = choice == 2 && XLEN == 64;
      case (choice)
        3: begin
          op = `RAPT_ALU_DIVU__;
          reference[n] = b == 0 ? '1 : a / b;
        end
        4: begin
          op = `RAPT_ALU_REMU__;
          reference[n] = b == 0 ? a : a % b;
        end
        default: begin
          op = choice == 1 ? `RAPT_ALU_MULH__ : `RAPT_ALU_MUL___;
          product = $signed(a) * $signed(b);
          reference[n] = choice == 1 ? product[2*XLEN-1:XLEN] : product[XLEN-1:0];
          if (word_op) reference[n] = XLEN'($signed(product[31:0]));
        end
      endcase
      live[n] = 1;
      dispatch[0].generation = GenBits'(n / 4);
      dispatch_md(op, a, b, RobBits'(n), `RAPT_PHY_LEN'(1 + n % 28), 5'(1 + n % 30),
                  XLEN'('h8000_8000 + 4 * n), word_op, '0);
    end
    tick(3 * XLEN + 16);
    check(completions == StreamSize && overtakes >= 4, "missing MDQ retirements or overtakes");
    $display("PASS mixed MDQ RV%0d completions=%0d overtakes=%0d", XLEN, completions, overtakes);
    tracking = 0;
  endtask

  initial begin
    #500000;
    $fatal(1, "MDQ stream timeout");
  end

  assign disp.rs_idx[0] = disp.free_idx[0];
  initial begin
    int writeback_count;

    init_inputs();
    tick(4);
    reset = 1'b0;
    tick(1);

    dispatch_md(`RAPT_ALU_DIV___, XLEN'(32'h7000_0000), XLEN'(7), RobBits'(3), `RAPT_PHY_LEN'(17),
                5'd5, XLEN'(32'h8000_1000), 1'b0, '0);
    tick(1);
    tick(5);
    check(!exu_wb_mul.valid, "old DIV completed before the flush probe");

    cmu_bcast.flush_pipe = 1'b1;
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    #1;
    check(!exu_wb_mul.valid, "MULDIV leaked writeback during flush");
    check(disp.free_found[0] && disp.free_idx[0] == '0,
          "MULDIV flush did not release the original MDQ slot");

    dispatch_md(`RAPT_ALU_MUL___, XLEN'(6), XLEN'(7), RobBits'(9), `RAPT_PHY_LEN'(21), 5'd8,
                XLEN'(32'h8000_2000), 1'b0, '0);

    writeback_count = 0;
    for (int cycle = 0; cycle < 48; cycle++) begin
      #1;
      if (exu_wb_mul.valid) begin
        writeback_count++;
        check(exu_wb_mul.dest == RobBits'(9),
              "post-flush MULDIV writeback used the old ROB destination");
        check(exu_wb_mul.prd == `RAPT_PHY_LEN'(21),
              "post-flush MULDIV writeback used the old physical destination");
        check(exu_wb_mul.rd == 5'd8,
              "post-flush MULDIV writeback used the old architectural destination");
        check(exu_wb_mul.pc == XLEN'(32'h8000_2000),
              "post-flush MULDIV writeback used the old PC payload");
        check(exu_wb_mul.result == XLEN'(42), "post-flush MULDIV result was corrupted");
      end
      tick(1);
    end

    check(writeback_count == 1,
          "flushed DIV leaked a completion or replacement MUL did not complete");

`ifdef RAPT_RV64
    // W-form DIV/REM must normalize operands to 32 bits before iterating,
    // then sign-extend the 32-bit architectural result to XLEN.
    dispatch_md(`RAPT_ALU_REM___, 64'hf641_b4b4_2611_af1e, 64'hfc6a_47a7_3bc8_996b, RobBits'(10),
                `RAPT_PHY_LEN'(22), 5'd18, 64'h8000_3000, 1'b1, '0);
    writeback_count = 0;
    for (int cycle = 0; cycle < 80; cycle++) begin
      #1;
      if (exu_wb_mul.valid) begin
        writeback_count++;
        check(exu_wb_mul.result == 64'h0000_0000_2611_af1e, "RV64 REMW used upper operand bits");
      end
      tick(1);
    end
    check(writeback_count == 1, "RV64 REMW did not complete exactly once");

    dispatch_md(`RAPT_ALU_DIVU__, 64'h0123_4567_89ab_cdef, 64'hdead_beef_0000_0000, RobBits'(11),
                `RAPT_PHY_LEN'(23), 5'd19, 64'h8000_4000, 1'b1, '0);
    writeback_count = 0;
    for (int cycle = 0; cycle < 80; cycle++) begin
      #1;
      if (exu_wb_mul.valid) begin
        writeback_count++;
        check(exu_wb_mul.result == 64'hffff_ffff_ffff_ffff,
              "RV64 DIVUW did not apply 32-bit divide-by-zero semantics");
      end
      tick(1);
    end
    check(writeback_count == 1, "RV64 DIVUW did not complete exactly once");

    dispatch_md(`RAPT_ALU_REMU__, 64'hffff_ffff_d109_5000, 64'h0000_0000_ffff_ffff, RobBits'(12),
                `RAPT_PHY_LEN'(24), 5'd20, 64'h8000_5000, 1'b1, '0);
    writeback_count = 0;
    for (int cycle = 0; cycle < 80; cycle++) begin
      #1;
      if (exu_wb_mul.valid) begin
        writeback_count++;
        check(exu_wb_mul.result == 64'hffff_ffff_d109_5000,
              "RV64 REMUW did not sign-extend a nonzero remainder");
      end
      tick(1);
    end
    check(writeback_count == 1, "RV64 REMUW did not complete exactly once");

    dispatch_md(`RAPT_ALU_REMU__, 64'hffff_ffff_d109_5000, 64'h1234_5678_0000_0000, RobBits'(13),
                `RAPT_PHY_LEN'(25), 5'd21, 64'h8000_6000, 1'b1, '0);
    writeback_count = 0;
    for (int cycle = 0; cycle < 80; cycle++) begin
      #1;
      if (exu_wb_mul.valid) begin
        writeback_count++;
        check(exu_wb_mul.result == 64'hffff_ffff_d109_5000,
              "RV64 REMUW divide-by-zero result was not sign-extended");
      end
      tick(1);
    end
    check(writeback_count == 1, "RV64 REMUW divide-by-zero did not complete exactly once");
`endif

    if (!CheckOperandIndependence) mixed_mdq_stream();
    if (CheckOperandIndependence) begin
      mdq_wakeup_cases();
      check(paired_mdq_issues >= 6 && paired_mdq_completions >= 5 && differing_mdq_issues >= 6,
            "insufficient paired MDQ coverage");
      $display("PASS: paired MDQ issues=%0d completions=%0d differing=%0d XLEN=%0d",
               paired_mdq_issues, paired_mdq_completions, differing_mdq_issues, XLEN);
    end
    $display("PASS: MULDIV flush-kill and MDQ reuse xsim checks passed");
    $finish;
  end
endmodule

// ---- tb_muldiv_stream ----
// Mixed unsigned arithmetic stresses the shared completion mux and tag reuse.
// Signed arithmetic and exact isolated latencies are covered by div_iterations.
module tb_muldiv_stream;
  localparam int X = `RAPT_XLEN;
  logic clock = 0, reset = 1, flush = 0;
  always #5 clock = ~clock;
  logic [X-1:0] in_a = 0, in_b = 0, out_r;
  logic [4:0] in_op = `RAPT_ALU_MUL___;
  logic in_word = 0, in_valid = 0, in_ready, out_valid;
  logic [3:0] in_tag = 0, out_tag;
  rapt_ieu_mul #(
      .XLEN(X),
      .TAG_W(4)
  ) dut (
      .cancel_tags('0),
      .div_ready(),
      .*
  );

  bit [15:0] pending = 0;
  logic [X-1:0] expected[16];
  bit accepted_last = 0, flushed_last = 0, previous_mul = 0;
  int accepted = 0, retired = 0, killed = 0, mul_count = 0, div_count = 0;
  int back_to_back_mul = 0, simultaneous = 0, stalls = 0, flushes = 0;
  int collisions = 0, overtakes = 0;
  logic [63:0] rng = 64'h6476_3230_2609_0517;
  function automatic logic [63:0] random_bits();
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
  endfunction

  function automatic logic [X-1:0] result_for_request();
    logic [X-1:0] a, b, result_bits;
    a = (X > 32 && in_word) ? X'(in_a[31:0]) : in_a;
    b = (X > 32 && in_word) ? X'(in_b[31:0]) : in_b;
    case (in_op)
      `RAPT_ALU_MUL___: result_bits = a * b;
      `RAPT_ALU_DIVU__: result_bits = b == 0 ? '1 : a / b;
      default: result_bits = b == 0 ? a : a % b;
    endcase
    return (X > 32 && in_word) ? X'($signed(result_bits[31:0])) : result_bits;
  endfunction

  // Account at the consuming edge, before the DUT changes registered outputs.
  always @(posedge clock) begin
    accepted_last = 0;
    flushed_last = reset || flush;
    if (reset || flush) begin
      killed += $countones(pending);
      pending = 0;
      previous_mul = 0;
      if (flush) flushes++;
    end else begin
      if (dut.div_out_valid && dut.m2_v) collisions++;
      if (dut.div_active && out_valid) overtakes++;
      if (out_valid) begin
        assert (pending[out_tag])
        else $fatal(1, "duplicate/stale completion tag=%0d", out_tag);
        assert (out_r == expected[out_tag])
        else
          $fatal(
              1, "result/tag mismatch tag=%0d got=%h expected=%h", out_tag, out_r, expected[out_tag]
          );
        pending[out_tag] = 0;
        retired++;
      end
      accepted_last = in_valid && in_ready;
      if (accepted_last) begin
        assert (!pending[in_tag])
        else $fatal(1, "driver reused a live tag");
        expected[in_tag] = result_for_request();
        pending[in_tag] = 1;
        accepted++;
        if (out_valid) simultaneous++;
        if (in_op == `RAPT_ALU_MUL___) begin
          mul_count++;
          if (previous_mul) back_to_back_mul++;
        end else div_count++;
      end
      previous_mul = accepted_last && in_op == `RAPT_ALU_MUL___;
      if (in_valid && !in_ready) stalls++;
    end
    assert (accepted == retired + killed + $countones(pending))
    else $fatal(1, "transaction accounting failed");
    #1;
    if (reset || flush)
      assert (!out_valid)
      else $fatal(1, "flush failed to clear valid");
  end

  initial begin
    repeat (3) @(negedge clock);
    reset = 0;
    for (int cycle = 0; cycle < 20000; cycle++) begin
      @(negedge clock);
      flush = cycle > 1200 && ((random_bits() & 127) == 0);
      if (flush) in_valid = 0;
      else if (!in_valid || accepted_last || flushed_last) begin
        // A request stays unchanged under backpressure until accepted/flush.
        in_valid = cycle < 200 || ((random_bits() & 7) != 0);
        in_a = X'(random_bits());
        in_b = X'(random_bits());
        if ((random_bits() & 15) == 0) in_b = 0;
        in_word = X > 32 && ((random_bits() & 1) != 0);
        in_op = cycle < 200 || ((random_bits() & 3) != 0) ? `RAPT_ALU_MUL___ :
            ((random_bits() & 1) != 0 ? `RAPT_ALU_DIVU__ : `RAPT_ALU_REMU__);
        in_tag = 4'(accepted);
        while (pending[in_tag]) in_tag++;
      end
    end
    @(negedge clock);
    in_valid = 0;
    flush = 0;
    repeat (X + 8) @(negedge clock);
    assert (collisions > 0 && overtakes > 100)
    else $fatal(1, "missing concurrent writebacks");
    assert (pending == 0)
    else $fatal(1, "completion lost at drain");
    assert (accepted > 500 && mul_count > 300 && div_count > 50 && killed > 0
        && back_to_back_mul > 100 && simultaneous > 100 && stalls > 100 && flushes > 20)
    else $fatal(1, "insufficient mixed-stream coverage");
    $display("PASS: mixed mul/div XLEN=%0d accepted=%0d retired=%0d killed=%0d mul=%0d div=%0d", X,
             accepted, retired, killed, mul_count, div_count);
    $display("consecutive_mul=%0d simultaneous=%0d stalls=%0d flushes=%0d", back_to_back_mul,
             simultaneous, stalls, flushes);
    $display("collisions=%0d overtakes=%0d", collisions, overtakes);
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "mixed stream timeout");
  end
endmodule
