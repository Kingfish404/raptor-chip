`include "rapt.svh"

// Directed verification of W5-1 (2/4-entry VIQ + fast-commit + scoreboard) and
// W5-2 (dual-pipe VLSU<->VALU concurrency + row-level chaining) across RV32/RV64.
module tb_vpu_viq_chaining;
  localparam int XLEN = `RAPT_XLEN;
  localparam int Entries = rapt_pkg::VectorViqEntries;
  localparam int MemBits = `RAPT_VLSU_MEM_BITS;
  localparam int SizeBits = MemBits == 128 ? 3 : 2;
  localparam int VLEN = 128;
  localparam int ELEN = 64;
  localparam int RobBits = 6;
  localparam int GenBits = 4;
  localparam int TagBits = RobBits + GenBits;
  localparam int MetaBits = 16;
  localparam int MemBytes = 1024;
  localparam int MemLatency = 2;

  logic clock = 1'b0;
  always #5 clock = ~clock;

  // Helpers for RVV instruction encoding
  function automatic logic [31:0] enc_vsetvli(input logic [4:0] rd, input logic [4:0] rs1,
                                              input logic [10:0] zimm);
    return {1'b0, zimm, rs1, 3'b111, rd, 7'h57};
  endfunction

  function automatic logic [31:0] enc_opivv(input logic [5:0] f6, input logic vm,
                                            input logic [4:0] vs2, input logic [4:0] vs1,
                                            input logic [4:0] vd);
    return {f6, vm, vs2, vs1, 3'b000, vd, 7'h57};
  endfunction

  function automatic logic [31:0] enc_opivi(input logic [5:0] f6, input logic vm,
                                            input logic [4:0] vs2, input logic [4:0] imm5,
                                            input logic [4:0] vd);
    return {f6, vm, vs2, imm5, 3'b011, vd, 7'h57};
  endfunction

  function automatic logic [31:0] enc_opmvv(input logic [5:0] f6, input logic vm,
                                            input logic [4:0] vs2, input logic [4:0] vs1,
                                            input logic [4:0] vd);
    return {f6, vm, vs2, vs1, 3'b010, vd, 7'h57};
  endfunction

  function automatic logic [31:0] enc_opfvv(input logic [5:0] f6, input logic vm,
                                            input logic [4:0] vs2, input logic [4:0] vs1,
                                            input logic [4:0] vd);
    return {f6, vm, vs2, vs1, 3'b001, vd, 7'h57};
  endfunction

  function automatic logic [31:0] enc_vle(input logic [2:0] width, input logic vm,
                                          input logic [4:0] rs1, input logic [4:0] vd);
    return {3'b000, 1'b0, 2'b00, vm, 5'd0, rs1, width, vd, 7'h07};
  endfunction

  function automatic logic [31:0] enc_vse(input logic [2:0] width, input logic vm,
                                          input logic [4:0] rs1, input logic [4:0] vs3);
    return {3'b000, 1'b0, 2'b00, vm, 5'd0, rs1, width, vs3, 7'h27};
  endfunction

  // ---- Instantiate two DUTs: Chaining=1 (primary) and Chaining=0 (ablation) ----
  logic reset;
  logic [1:0] dut_cmd_valid, dut_cmd_ready;
  logic [1:0][TagBits-1:0] dut_cmd_tag;
  logic [1:0][MetaBits-1:0] dut_cmd_meta;
  logic [1:0][31:0] dut_cmd_insn;
  logic [1:0][XLEN-1:0] dut_cmd_rs1, dut_cmd_rs2;
  logic [1:0] dut_auth_valid, dut_auth_ready, dut_head_safe;
  logic [1:0][TagBits-1:0] dut_auth_tag;
  logic [1:0] dut_auth_head_valid, dut_auth_is_memory, dut_authorized;
  logic [1:0][TagBits-1:0] dut_auth_head_tag;
  logic [1:0][4:0] dut_auth_frs1;
  logic [1:0] dut_kill_valid, dut_flush_spec, dut_rewind_valid;
  logic [1:0][TagBits-1:0] dut_kill_tag;
  logic [1:0][RobBits-1:0] dut_rewind_owner, dut_rewind_head;
  logic [1:0] dut_cancelled, dut_kill_blocked, dut_busy, dut_post_commit_busy;
  logic [1:0] dut_fixed_pending;
  logic [1:0][2:0] dut_viq_count;
  logic [1:0][31:0] dut_vreg_wr_busy;
  logic [1:0] dut_rsp_valid, dut_rsp_ready, dut_rsp_trap, dut_rsp_dirty;
  logic [1:0] dut_rsp_fp_dirty, dut_rsp_fp_write, dut_rsp_dropped;
  logic [1:0][TagBits-1:0] dut_rsp_tag;
  logic [1:0][MetaBits-1:0] dut_rsp_meta;
  logic [1:0][XLEN-1:0] dut_rsp_cause, dut_rsp_tval, dut_rsp_result;
  logic [1:0][4:0] dut_rsp_rd, dut_rsp_fflags;
  logic [1:0][63:0] dut_rsp_fp_result;
  logic [1:0] dut_host_valid, dut_host_ready, dut_host_write;
  logic [1:0][8:0] dut_host_addr;
  logic [1:0][1:0] dut_host_size;
  logic [1:0][63:0] dut_host_wdata, dut_host_rdata;
  logic [1:0] dut_host_rsp_valid, dut_host_rsp_ready;
  logic [1:0] dut_mem_valid, dut_mem_ready, dut_mem_write, dut_mem_probe;
  logic [1:0][TagBits-1:0] dut_mem_tag;
  logic [1:0][XLEN-1:0] dut_mem_addr;
  logic [1:0][SizeBits-1:0] dut_mem_size;
  logic [1:0][MemBits-1:0] dut_mem_wdata;
  logic [1:0][$clog2(VLEN):0] dut_mem_index, dut_mem_rsp_index;
  logic [1:0][2:0] dut_mem_field, dut_mem_rsp_field;
  logic [1:0] dut_mem_rsp_valid, dut_mem_rsp_ready, dut_mem_rsp_probe, dut_mem_rsp_fault;
  logic [1:0][TagBits-1:0] dut_mem_rsp_tag;
  logic [1:0][MemBits-1:0] dut_mem_rsp_rdata;
  logic [1:0][XLEN-1:0] dut_mem_rsp_cause, dut_mem_rsp_tval;
  logic [1:0] dut_mem_rsp_dropped, dut_mem_retry, dut_mem_more;
  bit retry_pairs;
  int pair_loads[2], pair_stores[2], pair_retries[2];
  logic [1:0][$clog2(VLEN)+9:0] dut_arch_cfg;

  // Dual-pipe concurrency & CSR telemetry
  wire [1:0] dut_valu_active = {
      g_dut[1].u_dut.u_vpu.u_scoreboard.valu_active_o,
      g_dut[0].u_dut.u_vpu.u_scoreboard.valu_active_o
  };
  wire [1:0] dut_vlsu_active = {
      g_dut[1].u_dut.u_vpu.u_scoreboard.vlsu_active_o,
      g_dut[0].u_dut.u_vpu.u_scoreboard.vlsu_active_o
  };
  wire [1:0][$clog2(VLEN)-1:0] dut_vstart = {
      g_dut[1].u_dut.u_vpu.vstart,
      g_dut[0].u_dut.u_vpu.vstart
  };

  for (genvar d = 0; d < 2; d++) begin : g_dut
    rapt_vpu_core #(
        .MemBits(MemBits),
        .XLEN(XLEN),
        .VLEN(VLEN),
        .ELEN(ELEN),
        .RobBits(RobBits),
        .GenerationBits(GenBits),
        .MetadataBits(MetaBits),
        .FastHandshake(1'b1),
        .FastResponse(1'b1),
        .ViqEntries(Entries),
        .Chaining(d == 0 ? 1'b1 : 1'b0)
    ) u_dut (
        .sram_ctrl_i('0),
        .clock(clock),
        .reset(reset),
        .vector_enabled(1'b1),
        .retire_cfg_valid(1'b0),
        .retire_cfg('0),
        .arch_cfg(dut_arch_cfg[d]),
        .cmd_valid(dut_cmd_valid[d]),
        .cmd_ready(dut_cmd_ready[d]),
        .cmd_space(),
        .cmd_tag(dut_cmd_tag[d]),
        .cmd_metadata(dut_cmd_meta[d]),
        .cmd_insn(dut_cmd_insn[d]),
        .cmd_rs1(dut_cmd_rs1[d]),
        .cmd_rs2(dut_cmd_rs2[d]),
        .cmd_frs1(64'd0),
        .cmd_frm(3'd0),
        .cmd_fp_enabled(1'b1),
        .authorize_valid(dut_auth_valid[d]),
        .head_safe(dut_head_safe[d]),
        .authorize_ready(dut_auth_ready[d]),
        .authorize_tag(dut_auth_tag[d]),
        .auth_head_valid(dut_auth_head_valid[d]),
        .auth_head_tag(dut_auth_head_tag[d]),
        .auth_is_memory(dut_auth_is_memory[d]),
        .auth_frs1(dut_auth_frs1[d]),
        .authorized(dut_authorized[d]),
        .kill_valid(dut_kill_valid[d]),
        .kill_tag(dut_kill_tag[d]),
        .flush_spec_valid(dut_flush_spec[d]),
        .rewind_valid(dut_rewind_valid[d]),
        .rewind_owner(dut_rewind_owner[d]),
        .rewind_head(dut_rewind_head[d]),
        .cancelled(dut_cancelled[d]),
        .kill_blocked(dut_kill_blocked[d]),
        .busy(dut_busy[d]),
        .post_commit_busy(dut_post_commit_busy[d]),
        .fixed_pending(dut_fixed_pending[d]),
        .viq_count(dut_viq_count[d]),
        .vreg_wr_busy(dut_vreg_wr_busy[d]),
        .rsp_valid(dut_rsp_valid[d]),
        .rsp_ready(dut_rsp_ready[d]),
        .rsp_tag(dut_rsp_tag[d]),
        .rsp_metadata(dut_rsp_meta[d]),
        .rsp_trap(dut_rsp_trap[d]),
        .rsp_cause(dut_rsp_cause[d]),
        .rsp_tval(dut_rsp_tval[d]),
        .rsp_rd(dut_rsp_rd[d]),
        .rsp_result(dut_rsp_result[d]),
        .rsp_dirty(dut_rsp_dirty[d]),
        .rsp_fflags(dut_rsp_fflags[d]),
        .rsp_fp_dirty(dut_rsp_fp_dirty[d]),
        .rsp_fp_write(dut_rsp_fp_write[d]),
        .rsp_fp_result(dut_rsp_fp_result[d]),
        .response_dropped(dut_rsp_dropped[d]),
        .host_valid(dut_host_valid[d]),
        .host_ready(dut_host_ready[d]),
        .host_write(dut_host_write[d]),
        .host_addr(dut_host_addr[d]),
        .host_size(dut_host_size[d]),
        .host_wdata(dut_host_wdata[d]),
        .host_rsp_valid(dut_host_rsp_valid[d]),
        .host_rsp_ready(dut_host_rsp_ready[d]),
        .host_rdata(dut_host_rdata[d]),
        .mem_valid(dut_mem_valid[d]),
        .mem_ready(dut_mem_ready[d]),
        .mem_tag(dut_mem_tag[d]),
        .mem_index(dut_mem_index[d]),
        .mem_field(dut_mem_field[d]),
        .mem_write(dut_mem_write[d]),
        .mem_probe(dut_mem_probe[d]),
        .mem_pair_more(dut_mem_more[d]),
        .mem_addr(dut_mem_addr[d]),
        .mem_size(dut_mem_size[d]),
        .mem_wdata(dut_mem_wdata[d]),
        .mem_rsp_valid(dut_mem_rsp_valid[d]),
        .mem_rsp_ready(dut_mem_rsp_ready[d]),
        .mem_rsp_tag(dut_mem_rsp_tag[d]),
        .mem_rsp_index(dut_mem_rsp_index[d]),
        .mem_rsp_field(dut_mem_rsp_field[d]),
        .mem_rsp_probe(dut_mem_rsp_probe[d]),
        .mem_rdata(dut_mem_rsp_rdata[d]),
        .mem_retry(dut_mem_retry[d]),
        .mem_fault(dut_mem_rsp_fault[d]),
        .mem_non_idempotent(1'b0),
        .mem_cause(dut_mem_rsp_cause[d]),
        .mem_tval(dut_mem_rsp_tval[d]),
        .mem_response_dropped(dut_mem_rsp_dropped[d])
    );
  end

  // Per-DUT pipelined memory model (supports configurable fault injection)
  byte unsigned mem_arr[2][MemBytes];
  logic fault_inject_en[2];
  logic [XLEN-1:0] fault_inject_addr[2];
  int mem_req_cnt[2];

  typedef struct packed {
    logic                   valid;
    logic [TagBits-1:0]     tag;
    logic [$clog2(VLEN):0]  index;
    logic [2:0]             field;
    logic                   probe;
    logic [MemBits-1:0]     rdata;
    logic                   retry;
    logic                   fault;
    logic [XLEN-1:0]        cause;
    logic [XLEN-1:0]        tval;
  } mem_pipe_t;

  mem_pipe_t mem_pipe[2][MemLatency];

  for (genvar d = 0; d < 2; d++) begin : g_mem_wire
    assign dut_mem_retry[d] = mem_pipe[d][MemLatency-1].retry;
    // In T5b alternate immediate acceptance and three-cycle request stalls.
    // A prefetched operand may return before the current pair is accepted.
    logic [1:0] retry_wait;
    assign dut_mem_ready[d] = !retry_pairs || pair_retries[d][0] || (&retry_wait);
    always_ff @(posedge clock) begin
      if (reset || dut_mem_ready[d]) retry_wait <= '0;
      else if (dut_mem_valid[d]) retry_wait <= retry_wait + 1'b1;
    end
    assign dut_mem_rsp_valid[d] = mem_pipe[d][MemLatency-1].valid;
    assign dut_mem_rsp_tag[d] = mem_pipe[d][MemLatency-1].tag;
    assign dut_mem_rsp_index[d] = mem_pipe[d][MemLatency-1].index;
    assign dut_mem_rsp_field[d] = mem_pipe[d][MemLatency-1].field;
    assign dut_mem_rsp_probe[d] = mem_pipe[d][MemLatency-1].probe;
    assign dut_mem_rsp_rdata[d] = mem_pipe[d][MemLatency-1].rdata;
    assign dut_mem_rsp_fault[d] = mem_pipe[d][MemLatency-1].fault;
    assign dut_mem_rsp_cause[d] = mem_pipe[d][MemLatency-1].cause;
    assign dut_mem_rsp_tval[d] = mem_pipe[d][MemLatency-1].tval;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      for (int d = 0; d < 2; d++) begin
        mem_req_cnt[d] <= 0;
        pair_loads[d] <= 0;
        pair_stores[d] <= 0;
        pair_retries[d] <= 0;
        for (int s = 0; s < MemLatency; s++) mem_pipe[d][s] <= '0;
      end
    end else begin
      for (int d = 0; d < 2; d++) begin
        for (int s = MemLatency - 1; s > 0; s--) mem_pipe[d][s] <= mem_pipe[d][s-1];
        mem_pipe[d][0] <= '0;
        if (dut_mem_valid[d] && dut_mem_ready[d]) begin
          automatic int unsigned addr_i = int'(dut_mem_addr[d][9:0]);
          automatic int unsigned nbytes = (1 << dut_mem_size[d]);
          automatic logic hit_fault = fault_inject_en[d]
              && (fault_inject_addr[d] >= dut_mem_addr[d])
              && (fault_inject_addr[d] < (dut_mem_addr[d] + XLEN'(nbytes)));
          automatic logic [MemBits-1:0] rval = '0;
          automatic bit pair = !dut_mem_probe[d] && nbytes == 16;
          automatic bit retry = pair && retry_pairs && !hit_fault;
          mem_req_cnt[d] <= mem_req_cnt[d] + 1;
          if (dut_mem_more[d] && (!pair || dut_mem_write[d])) $fatal(1, "Invalid continuation");
          if (retry) pair_retries[d] <= pair_retries[d] + 1;
          if (!hit_fault && !retry) begin
            if (pair && dut_mem_write[d]) pair_stores[d] <= pair_stores[d] + 1;
            if (pair && !dut_mem_write[d]) pair_loads[d] <= pair_loads[d] + 1;
            if (dut_mem_write[d] && !dut_mem_probe[d]) begin
              for (int b = 0; b < MemBits / 8; b++) begin
                if (b < int'(nbytes) && (addr_i + b) < MemBytes)
                  mem_arr[d][addr_i+b] <= dut_mem_wdata[d][b*8+:8];
              end
            end else if (!dut_mem_write[d]) begin
              for (int b = 0; b < MemBits / 8; b++) begin
                if (b < int'(nbytes) && (addr_i + b) < MemBytes)
                  rval[b*8+:8] = mem_arr[d][addr_i+b];
              end
            end
          end
          mem_pipe[d][0].retry <= retry;
          mem_pipe[d][0].valid <= 1'b1;
          mem_pipe[d][0].tag   <= dut_mem_tag[d];
          mem_pipe[d][0].index <= dut_mem_index[d];
          mem_pipe[d][0].field <= dut_mem_field[d];
          mem_pipe[d][0].probe <= dut_mem_probe[d];
          mem_pipe[d][0].rdata <= rval;
          mem_pipe[d][0].fault <= hit_fault;
          mem_pipe[d][0].cause <= hit_fault ? (dut_mem_write[d] ? XLEN'(7) : XLEN'(5)) : '0;
          mem_pipe[d][0].tval  <= hit_fault ? dut_mem_addr[d] : '0;
        end
      end
    end
  end

  int cycle_cnt = 0;
  always_ff @(posedge clock) begin
    if (reset) cycle_cnt <= 0;
    else cycle_cnt <= cycle_cnt + 1;
  end

  // ---- Helper tasks ----
  task automatic step();
    @(posedge clock);
    #1;
  endtask

  task automatic clear_inputs();
    dut_cmd_valid = '0;
    dut_cmd_tag = '0;
    dut_cmd_meta = '0;
    dut_cmd_insn = '0;
    dut_cmd_rs1 = '0;
    dut_cmd_rs2 = '0;
    dut_auth_valid = '0;
    dut_auth_tag = '0;
    dut_head_safe = 2'b11;
    dut_kill_valid = '0;
    dut_kill_tag = '0;
    dut_flush_spec = '0;
    dut_rewind_valid = '0;
    dut_rewind_owner = '0;
    dut_rewind_head = '0;
    dut_rsp_ready = 2'b11;
    dut_host_valid = '0;
    dut_host_write = '0;
    dut_host_addr = '0;
    dut_host_size = '0;
    dut_host_wdata = '0;
    dut_host_rsp_ready = 2'b11;
  endtask

  task automatic do_reset();
    clear_inputs();
    for (int d = 0; d < 2; d++) begin
      fault_inject_en[d] = 1'b0;
      fault_inject_addr[d] = '0;
      for (int i = 0; i < MemBytes; i++) mem_arr[d][i] = 8'd0;
    end
    reset = 1'b1;
    repeat (4) step();
    reset = 1'b0;
    step();
  endtask

  task automatic wait_idle(input int d);
    int guard = 0;
    while (dut_busy[d] || dut_post_commit_busy[d] || (dut_vreg_wr_busy[d] != 32'd0)) begin
      step();
      guard++;
      if (guard > 500) $fatal(1, "wait_idle timeout on dut %0d", d);
    end
  endtask

  task automatic host_write_vreg(input int d, input int vreg, input logic [127:0] val);
    wait_idle(d);
    for (int half = 0; half < 2; half++) begin
      dut_host_valid[d] = 1'b1;
      dut_host_write[d] = 1'b1;
      dut_host_addr[d] = 9'(vreg * 16 + half * 8);
      dut_host_size[d] = 2'd3;
      dut_host_wdata[d] = val[half*64+:64];
      dut_host_rsp_ready[d] = 1'b1;
      #1;
      if (!dut_host_ready[d]) $fatal(1, "host_write not ready dut=%0d vreg=%0d", d, vreg);
      step();
      dut_host_valid[d] = 1'b0;
      while (!dut_host_rsp_valid[d]) step();
      step();
    end
  endtask

  task automatic host_read_vreg(input int d, input int vreg, output logic [127:0] val);
    val = '0;
    wait_idle(d);
    for (int half = 0; half < 2; half++) begin
      dut_host_valid[d] = 1'b1;
      dut_host_write[d] = 1'b0;
      dut_host_addr[d] = 9'(vreg * 16 + half * 8);
      dut_host_size[d] = 2'd3;
      dut_host_rsp_ready[d] = 1'b1;
      #1;
      if (!dut_host_ready[d]) $fatal(1, "host_read not ready dut=%0d vreg=%0d", d, vreg);
      step();
      dut_host_valid[d] = 1'b0;
      while (!dut_host_rsp_valid[d]) step();
      val[half*64+:64] = dut_host_rdata[d];
      step();
    end
  endtask

  task automatic check_vreg(input int d, input int vreg, input logic [127:0] exp,
                            input string label);
    logic [127:0] got;
    host_read_vreg(d, vreg, got);
    if (got !== exp) begin
      $fatal(1, "FAIL [%s] dut=%0d v%0d got=%032h exp=%032h", label, d, vreg, got, exp);
    end
  endtask

  task automatic exec_single(input int d, input logic [TagBits-1:0] tag, input logic [31:0] insn,
                             input logic [XLEN-1:0] rs1, input logic [XLEN-1:0] rs2);
    int guard = 0;
    dut_cmd_valid[d] = 1'b1;
    dut_cmd_tag[d] = tag;
    dut_cmd_meta[d] = MetaBits'(tag);
    dut_cmd_insn[d] = insn;
    dut_cmd_rs1[d] = rs1;
    dut_cmd_rs2[d] = rs2;
    #1;
    while (!dut_cmd_ready[d]) begin
      step();
      guard++;
      if (guard > 200) $fatal(1, "exec_single cmd_ready timeout");
    end
    step();
    dut_cmd_valid[d] = 1'b0;

    dut_auth_valid[d] = 1'b1;
    dut_auth_tag[d] = tag;
    dut_head_safe[d] = 1'b1;
    #1;
    while (!dut_auth_ready[d]) begin
      step();
      guard++;
      if (guard > 200) $fatal(1, "exec_single auth_ready timeout");
    end
    step();
    dut_auth_valid[d] = 1'b0;
    while (!dut_rsp_valid[d]) begin
      step();
      guard++;
      if (guard > 200) $fatal(1, "exec_single rsp timeout");
    end
    if (dut_rsp_trap[d]) $fatal(1, "exec_single unexpected trap cause=%0d", dut_rsp_cause[d]);
    step();
    wait_idle(d);
  endtask

  // Keep the response for each tag since a CSR can complete later than a
  // fast integer instruction. Check for duplicate or missing responses.
  logic [XLEN-1:0] stream_result[16];
  int fast_count, fixed_wait;

  // Stream a sequence of commands into VIQ with continuous ROB-head authorization.
  task automatic run_stream(input int d, input int count, input logic [31:0] insns[16],
                            input logic [XLEN-1:0] rs1s[16], input int base_tag,
                            output int elapsed_cycles, output int overlap_cycles);
    int enq_i = 0;
    int rsp_i = 0;
    int t_start = cycle_cnt;
    int guard = 0;
    logic [15:0] seen = '0;
    overlap_cycles = 0;
    fast_count = 0;
    fixed_wait = 0;
    dut_rsp_ready[d] = 1'b1;
    dut_head_safe[d] = 1'b1;

    while (rsp_i < count || dut_busy[d] || dut_post_commit_busy[d]
           || (dut_vreg_wr_busy[d] != 32'd0)) begin
      // Enqueue next instruction if VIQ has space
      if (enq_i < count) begin
        dut_cmd_valid[d] = 1'b1;
        dut_cmd_tag[d] = TagBits'(base_tag + enq_i);
        dut_cmd_meta[d] = MetaBits'(base_tag + enq_i);
        dut_cmd_insn[d] = insns[enq_i];
        dut_cmd_rs1[d] = rs1s[enq_i];
        dut_cmd_rs2[d] = '0;
      end else begin
        dut_cmd_valid[d] = 1'b0;
      end

      // Authorize VIQ speculative head continuously (simulates ROB head advancing)
      dut_auth_valid[d] = dut_auth_head_valid[d];
      dut_auth_tag[d] = dut_auth_head_tag[d];
      #1;
      if (dut_cmd_valid[d] && dut_cmd_ready[d]) enq_i++;
      if (dut_fixed_pending[d] && dut_auth_valid[d]) begin
        automatic int a = int'(dut_auth_tag[d]) - base_tag;
        if (insns[a][6:0] == 7'h73) begin
          if (dut_auth_ready[d]) $fatal(1, "CSR overtook fixed-point completion");
          fixed_wait++;
        end
      end
      if (dut_rsp_valid[d] && dut_rsp_ready[d]) begin
        automatic int slot = int'(dut_rsp_tag[d]) - base_tag;
        if (slot < 0 || slot >= count || seen[slot]) $fatal(1, "Unexpected response %0d", slot);
        seen[slot] = 1'b1;
        stream_result[slot] = dut_rsp_result[d];
        if (dut_auth_valid[d] && dut_auth_ready[d] && dut_rsp_tag[d] == dut_auth_tag[d])
          fast_count++;
        if (dut_rsp_trap[d])
          $fatal(
              1,
              "run_stream unexpected trap dut=%0d tag=%0d cause=%0d",
              d,
              dut_rsp_tag[d],
              dut_rsp_cause[d]
          );
        rsp_i++;
      end
      if (dut_valu_active[d] && dut_vlsu_active[d]) overlap_cycles++;
      step();
      guard++;
      if (guard > 1000) $fatal(1, "run_stream timeout dut=%0d enq=%0d rsp=%0d", d, enq_i, rsp_i);
    end
    dut_cmd_valid[d] = 1'b0;
    dut_auth_valid[d] = 1'b0;
    if (dut_fixed_pending[d]) $fatal(1, "Leaked fixed-point fence after drain");
    elapsed_cycles = cycle_cnt - t_start;
  endtask

  function automatic logic [127:0] add_e32(input logic [127:0] a, input logic [127:0] b);
    logic [127:0] r;
    for (int i = 0; i < 4; i++) r[i*32+:32] = a[i*32+:32] + b[i*32+:32];
    return r;
  endfunction

  // ---- Main directed test suite ----
  initial begin
    logic [31:0] seq_insns[16];
    logic [XLEN-1:0] seq_rs1s[16];
    int cyc_m1, ov_m1, cyc_m4, ov_m4, cyc_c1, ov_c1, cyc_c0, ov_c0;
    automatic int t_seq = 1;

    do_reset();

    // =========================================================================
    // Test 1: Back-to-back vadd.vv e32/m1 throughput (8 ops via 2/4-entry VIQ)
    // =========================================================================
    exec_single(0, TagBits'(t_seq++), enc_vsetvli(5'd1, 5'd1, 11'h010), XLEN'(4), '0);
    host_write_vreg(0, 1, 128'h0000_0004_0000_0003_0000_0002_0000_0001);
    host_write_vreg(0, 2, 128'h0000_0010_0000_0020_0000_0030_0000_0040);
    for (int i = 0; i < 8; i++) begin
      seq_insns[i] = enc_opivv(6'h00, 1'b1, 5'd1, 5'd2, 5'(8 + i));
      seq_rs1s[i] = '0;
    end
    run_stream(0, 8, seq_insns, seq_rs1s, 10, cyc_m1, ov_m1);
    for (int i = 0; i < 8; i++) begin
      check_vreg(
          0, 8 + i, add_e32(
          128'h0000_0004_0000_0003_0000_0002_0000_0001, 128'h0000_0010_0000_0020_0000_0030_0000_0040
          ), "T1_vadd_m1");
    end
    if (cyc_m1 > 28)
      $fatal(1, "FAIL [T1_vadd_m1] throughput regression: 8 ops took %0d cyc", cyc_m1);
    $display("PASS T1 back-to-back 8x vadd.vv e32/m1: %0d cycles (%.2f c/op)", cyc_m1,
             real'(cyc_m1) / 8.0);

    // =========================================================================
    // Test 2: Back-to-back vadd.vv e32/m4 throughput (4 ops, 16 rows total)
    // =========================================================================
    exec_single(0, TagBits'(t_seq++), enc_vsetvli(5'd1, 5'd1, 11'h012), XLEN'(16), '0);
    for (int r = 0; r < 4; r++) begin
      host_write_vreg(0, 4 + r, {4{32'(32'h0100_0000 + r)}});
      host_write_vreg(0, 8 + r, {4{32'(32'h0000_0010 + r)}});
    end
    for (int i = 0; i < 4; i++) begin
      seq_insns[i] = enc_opivv(6'h00, 1'b1, 5'd4, 5'd8, 5'(12 + i * 4));
      seq_rs1s[i] = '0;
    end
    run_stream(0, 4, seq_insns, seq_rs1s, 20, cyc_m4, ov_m4);
    for (int i = 0; i < 4; i++) begin
      for (int r = 0; r < 4; r++) begin
        check_vreg(0, 12 + i * 4 + r, {4{32'(32'h0100_0010 + 2 * r)}}, "T2_vadd_m4");
      end
    end
    if (cyc_m4 > 40)
      $fatal(1, "FAIL [T2_vadd_m4] throughput regression: 4 ops took %0d cyc", cyc_m4);
    $display("PASS T2 back-to-back 4x vadd.vv e32/m4: %0d cycles (%.2f c/op)", cyc_m4,
             real'(cyc_m4) / 4.0);

    // =========================================================================
    // Test 3: RAW + WAW + WAR + in-place vd==vs2 + v0 mask hazard chain
    // =========================================================================
    exec_single(0, TagBits'(t_seq++), enc_vsetvli(5'd1, 5'd1, 11'h010), XLEN'(4), '0);
    host_write_vreg(0, 0, 128'h0000_0000_0000_0000_0000_0000_0000_0000);
    host_write_vreg(0, 4, 128'h0000_0001_0000_0002_0000_0003_0000_0004);
    host_write_vreg(0, 5, 128'h0000_0010_0000_0020_0000_0030_0000_0040);
    host_write_vreg(0, 6, 128'hFFFF_0000_00FF_0000_0000_FF00_0000_00FF);
    host_write_vreg(0, 7, 128'hDEAD_BEEF_CAFE_BABE_1111_2222_3333_4444);
    // 0: vadd v4, v4, v5   (in-place vd==vs2)
    // 1: vxor v4, v4, v6   (RAW + WAW on v4)
    // 2: vadd v5, v4, v5   (RAW on v4, WAR on v5)
    // 3: vadd.vi v0, v0, 5 (writes mask register v0 = 0x5 -> lanes 0,2 active)
    // 4: vadd.vv v7, v4, v5, v0.t (masked consumer waiting on v0)
    seq_insns[0] = enc_opivv(6'h00, 1'b1, 5'd4, 5'd5, 5'd4);
    seq_insns[1] = enc_opivv(6'h0b, 1'b1, 5'd4, 5'd6, 5'd4);
    seq_insns[2] = enc_opivv(6'h00, 1'b1, 5'd4, 5'd5, 5'd5);
    seq_insns[3] = enc_opivi(6'h00, 1'b1, 5'd0, 5'd5, 5'd0);
    seq_insns[4] = enc_opivv(6'h00, 1'b0, 5'd4, 5'd5, 5'd7);
    for (int i = 0; i < 5; i++) seq_rs1s[i] = '0;
    begin
      automatic logic [127:0] exp_v4_1 = add_e32(
          128'h0000_0001_0000_0002_0000_0003_0000_0004,
          128'h0000_0010_0000_0020_0000_0030_0000_0040);
      automatic logic [127:0] exp_v4_2 = exp_v4_1 ^ 128'hFFFF_0000_00FF_0000_0000_FF00_0000_00FF;
      automatic logic [127:0] exp_v5 = add_e32(exp_v4_2,
                                               128'h0000_0010_0000_0020_0000_0030_0000_0040);
      automatic logic [127:0] sum_45 = add_e32(exp_v4_2, exp_v5);
      automatic logic [127:0] exp_v7 = {
          32'hDEAD_BEEF, sum_45[95:64], 32'h1111_2222, sum_45[31:0]
      };
      int c3, o3;
      run_stream(0, 5, seq_insns, seq_rs1s, 30, c3, o3);
      check_vreg(0, 4, exp_v4_2, "T3_raw_waw_v4");
      check_vreg(0, 5, exp_v5, "T3_war_v5");
      check_vreg(0, 7, exp_v7, "T3_v0_mask_v7");
      $display("PASS T3 RAW/WAW/WAR + in-place + v0 mask hazard (%0d cycles)", c3);
    end

    // =========================================================================
    // Test 4: Speculative 2/4-entry VIQ fill, rewind, kill, and flush cancellation
    // =========================================================================
    host_write_vreg(0, 16, 128'h1111_1111_1111_1111_1111_1111_1111_1111);
    host_write_vreg(0, 17, 128'h2222_2222_2222_2222_2222_2222_2222_2222);
    host_write_vreg(0, 18, 128'h3333_3333_3333_3333_3333_3333_3333_3333);
    host_write_vreg(0, 19, 128'h4444_4444_4444_4444_4444_4444_4444_4444);
    begin
      automatic int reqs_before = mem_req_cnt[0];
      // Fill the configured queue, including one speculative load.
      for (int i = 0; i < Entries; i++) begin
        dut_cmd_valid[0] = 1'b1;
        dut_cmd_tag[0] = TagBits'(40 + i);
        dut_cmd_meta[0] = MetaBits'(40 + i);
        dut_cmd_insn[0] = (i == Entries - 1) ? enc_vle(3'b110, 1'b1, 5'd1, 5'd18)
            : enc_opivi(6'h00, 1'b1, 5'(16 + i), 5'd1, 5'(16 + i));
        dut_cmd_rs1[0] = XLEN'(64);
        #1;
        if (!dut_cmd_ready[0]) $fatal(1, "T4 cmd_ready=0 at slot %0d", i);
        step();
      end
      dut_cmd_valid[0] = 1'b0;
      #1;
      if (dut_viq_count[0] != 3'(Entries) || dut_cmd_ready[0]) $fatal(1, "T4 queue not full");

      // Cancel the younger half. Refill slot 41 for the two-entry queue.
      dut_rewind_valid[0] = 1'b1;
      dut_rewind_owner[0] = RobBits'(Entries == 2 ? 40 : 41);
      dut_rewind_head[0] = RobBits'(40);
      step();
      dut_rewind_valid[0] = 1'b0;
      #1;
      if (dut_viq_count[0] != 3'(Entries / 2)) $fatal(1, "T4 bad rewind count");
      if (Entries == 2) begin
        dut_cmd_valid[0] = 1'b1;
        dut_cmd_insn[0] = enc_opivi(6'h00, 1'b1, 5'd17, 5'd1, 5'd17);
        #1;
        if (!dut_cmd_ready[0]) $fatal(1, "T4 rewind did not release slot");
        step();
        dut_cmd_valid[0] = 1'b0;
      end

      // Authorize tag 40 while killing speculative tag 41
      dut_auth_valid[0] = 1'b1;
      dut_auth_tag[0] = TagBits'(40);
      dut_kill_valid[0] = 1'b1;
      dut_kill_tag[0] = TagBits'(41);
      step();
      dut_auth_valid[0] = 1'b0;
      dut_kill_valid[0] = 1'b0;
      wait_idle(0);

      if (mem_req_cnt[0] != reqs_before)
        $fatal(1, "T4 cancelled speculative vle leaked memory request!");
      check_vreg(0, 16, 128'h1111_1112_1111_1112_1111_1112_1111_1112, "T4_auth_v16");
      check_vreg(0, 17, 128'h2222_2222_2222_2222_2222_2222_2222_2222, "T4_killed_v17");
      check_vreg(0, 18, 128'h3333_3333_3333_3333_3333_3333_3333_3333, "T4_rewound_v18");
      check_vreg(0, 19, 128'h4444_4444_4444_4444_4444_4444_4444_4444, "T4_rewound_v19");
      $display("PASS T4 %0d-entry VIQ speculative rewind/kill isolation", Entries);
    end

    // =========================================================================
    // Test 5: vle8.v -> vxor.vv -> vse8.v Row-Level Chaining (Chaining=1 vs 0)
    // =========================================================================
    for (int d = 0; d < 2; d++) begin
      exec_single(d, TagBits'(50), enc_vsetvli(5'd1, 5'd1, 11'h002), XLEN'(64), '0);  // e8/m4
      for (int i = 0; i < 64; i++) begin
        mem_arr[d][i] = byte'(8'h10 + i);
        mem_arr[d][256+i] = 8'h00;
      end
      for (int r = 0; r < 4; r++) begin
        host_write_vreg(d, 12 + r, {16{8'hA5}});
      end
    end
    // 2 back-to-back iterations of vle -> vxor -> vse (64B each, e8/m4 = 4 rows)
    seq_insns[0] = enc_vle(3'b000, 1'b1, 5'd1, 5'd4);           // vle8.v v4, (0)
    seq_rs1s[0]  = XLEN'(0);
    seq_insns[1] = enc_opivv(6'h0b, 1'b1, 5'd4, 5'd12, 5'd8);   // vxor.vv v8, v4, v12
    seq_rs1s[1]  = '0;
    seq_insns[2] = enc_vse(3'b000, 1'b1, 5'd1, 5'd8);           // vse8.v v8, (256)
    seq_rs1s[2]  = XLEN'(256);

    run_stream(0, 3, seq_insns, seq_rs1s, 60, cyc_c1, ov_c1);
    run_stream(1, 3, seq_insns, seq_rs1s, 60, cyc_c0, ov_c0);

    for (int d = 0; d < 2; d++) begin
      for (int i = 0; i < 64; i++) begin
        automatic byte unsigned exp_b = byte'(8'h10 + i) ^ 8'hA5;
        if (mem_arr[d][256+i] !== exp_b)
          $fatal(
              1,
              "FAIL [T5_chain] dut=%0d byte=%0d got=%02h exp=%02h",
              d,
              i,
              mem_arr[d][256+i],
              exp_b
          );
      end
    end
    if (ov_c1 == 0)
      $fatal(1, "FAIL [T5_chain] Chaining=1 did not overlap VALU & VLSU (overlap=0)!");
    if (cyc_c1 >= cyc_c0)
      $fatal(
          1,
          "FAIL [T5_chain] Chaining=1 (%0d cyc) not faster than Chaining=0 (%0d cyc)!",
          cyc_c1,
          cyc_c0
      );
    $display(
        "PASS T5 vle->vxor->vse e8/m4 chaining: Chain1=%0d cyc (overlap=%0d) vs Chain0=%0d cyc",
        cyc_c1, ov_c1, cyc_c0);

    // Every full row takes exactly one data request. Decline all four
    // stores on a second pass, racing a younger write to the same registers.
    if (XLEN == 64) begin
      automatic logic [127:0] loaded_row;
      for (int d = 0; d < 2; d++) begin
        if (pair_loads[d] != 4 || pair_stores[d] != 4) $fatal(1, "T5 wrong paired beat count");
      end
      retry_pairs = 1;
      seq_insns[0] = enc_vse(3'b000, 1'b1, 5'd1, 5'd8);
      seq_rs1s[0] = XLEN'(768);
      seq_insns[1] = enc_opivv(6'h0b, 1'b1, 5'd4, 5'd4, 5'd8);
      seq_rs1s[1] = '0;
      run_stream(0, 2, seq_insns, seq_rs1s, 64, cyc_c1, ov_c1);
      retry_pairs = 0;
      if (pair_retries[0] != 4) $fatal(1, "T5 missing pair retries");
      for (int i = 0; i < 64; i++) begin
        if (mem_arr[0][768+i] !== mem_arr[0][256+i]) $fatal(1, "T5 replay WAR at %0d", i);
      end
      for (int r = 0; r < 4; r++) check_vreg(0, 8 + r, '0, "T5 younger write");
      $display("PASS T5b paired store retries preserve WAR ordering");

      // Decline a load whose register write waits for an older division.
      exec_single(0, TagBits'(66), enc_vsetvli(5'd1, 5'd1, 11'h010), XLEN'(4), '0);  // e32/m1
      retry_pairs = 1;
      seq_insns[0] = enc_opmvv(6'h20, 1'b1, 5'd4, 5'd12, 5'd8);  // vdivu.vv v8, v4, v12
      seq_rs1s[0] = '0;
      seq_insns[1] = enc_vle(3'b110, 1'b1, 5'd1, 5'd8);  // vle32.v v8, (256)
      seq_rs1s[1] = XLEN'(256);
      run_stream(0, 2, seq_insns, seq_rs1s, 67, cyc_c1, ov_c1);
      retry_pairs = 0;
      if (pair_retries[0] != 5) $fatal(1, "T5 missing load retry");
      for (int i = 0; i < 16; i++) loaded_row[i*8+:8] = mem_arr[0][256+i];
      check_vreg(0, 8, loaded_row, "T5 older write");
      $display("PASS T5c paired load retries preserve WAW ordering");
    end

    // =========================================================================
    // Test 6: Mid-stream load fault precision (vstart exact) + younger cancel
    // =========================================================================
    exec_single(0, TagBits'(70), enc_vsetvli(5'd1, 5'd1, 11'h012), XLEN'(16), '0);  // e32/m4
    for (int i = 0; i < 16; i++) begin
      automatic logic [31:0] w = 32'hA000_0000 + i;
      mem_arr[0][512+i*4+0] = w[7:0];
      mem_arr[0][512+i*4+1] = w[15:8];
      mem_arr[0][512+i*4+2] = w[23:16];
      mem_arr[0][512+i*4+3] = w[31:24];
    end
    host_write_vreg(0, 4, 128'hCCCC_CCCC_CCCC_CCCC_CCCC_CCCC_CCCC_CCCC);
    host_write_vreg(0, 5, 128'hDDDD_DDDD_DDDD_DDDD_DDDD_DDDD_DDDD_DDDD);
    host_write_vreg(0, 20, 128'h5555_5555_5555_5555_5555_5555_5555_5555);
    fault_inject_en[0] = 1'b1;
    fault_inject_addr[0] = XLEN'(512 + 5 * 4);  // fault on element 5 (v5 lane 1)

    // Enqueue vle32.v v4 + speculative younger vadd.vv v20, v4, v5
    dut_cmd_valid[0] = 1'b1;
    dut_cmd_tag[0] = TagBits'(71);
    dut_cmd_meta[0] = MetaBits'(71);
    dut_cmd_insn[0] = enc_vle(3'b110, 1'b1, 5'd1, 5'd4);
    dut_cmd_rs1[0] = XLEN'(512);
    step();
    dut_cmd_tag[0] = TagBits'(72);
    dut_cmd_meta[0] = MetaBits'(72);
    dut_cmd_insn[0] = enc_opivv(6'h00, 1'b1, 5'd4, 5'd5, 5'd20);
    dut_cmd_rs1[0] = '0;
    step();
    dut_cmd_valid[0] = 1'b0;

    // Authorize only vle32.v (tag 71); keep vadd (tag 72) speculative
    dut_auth_valid[0] = 1'b1;
    dut_auth_tag[0] = TagBits'(71);
    step();
    dut_auth_valid[0] = 1'b0;

    while (!dut_rsp_valid[0]) step();
    if (!dut_rsp_trap[0] || dut_rsp_cause[0] != XLEN'(5))
      $fatal(
          1,
          "FAIL [T6_fault] expected trap cause=5 got trap=%0d cause=%0d",
          dut_rsp_trap[0],
          dut_rsp_cause[0]
      );
    // Trap flushes younger speculative VIQ entries
    dut_flush_spec[0] = 1'b1;
    step();
    dut_flush_spec[0] = 1'b0;
    fault_inject_en[0] = 1'b0;
    wait_idle(0);

    if (dut_vstart[0] != 7'd5)
      $fatal(1, "FAIL [T6_fault] expected vstart=5 got %0d", dut_vstart[0]);
    check_vreg(0, 4, 128'hA000_0003_A000_0002_A000_0001_A000_0000, "T6_fault_v4_prefix");
    check_vreg(0, 5, 128'hDDDD_DDDD_DDDD_DDDD_DDDD_DDDD_A000_0004, "T6_fault_v5_partial");
    check_vreg(0, 20, 128'h5555_5555_5555_5555_5555_5555_5555_5555, "T6_fault_flushed_v20");
    $display("PASS T6 mid-stream vle fault precision (vstart=5) + younger VIQ flush");

    // =========================================================================
    // Test 7: Scalar-vector memory ordering (head_safe=0 blocks VLSU authorize)
    // =========================================================================
    exec_single(0, TagBits'(80), enc_vsetvli(5'd1, 5'd1, 11'h010), XLEN'(4), '0);  // e32/m1
    for (int b = 0; b < 16; b++) mem_arr[0][768+b] = byte'(8'h30 + b);
    dut_head_safe[0] = 1'b0;
    dut_cmd_valid[0] = 1'b1;
    dut_cmd_tag[0] = TagBits'(81);
    dut_cmd_meta[0] = MetaBits'(81);
    dut_cmd_insn[0] = enc_vle(3'b110, 1'b1, 5'd1, 5'd24);
    dut_cmd_rs1[0] = XLEN'(768);
    step();
    dut_cmd_valid[0] = 1'b0;

    dut_auth_valid[0] = 1'b1;
    dut_auth_tag[0] = TagBits'(81);
    for (int k = 0; k < 8; k++) begin
      #1;
      if (dut_auth_ready[0] || dut_mem_valid[0])
        $fatal(1, "FAIL [T7_order] memory authorized/issued while head_safe=0!");
      step();
    end
    // Simulate older scalar store completing to memory before raising head_safe
    for (int b = 0; b < 16; b++) mem_arr[0][768+b] = byte'(8'h90 + b);
    dut_head_safe[0] = 1'b1;
    #1;
    if (!dut_auth_ready[0]) $fatal(1, "FAIL [T7_order] auth_ready did not assert when head_safe=1");
    step();
    dut_auth_valid[0] = 1'b0;
    while (!dut_rsp_valid[0]) step();
    step();
    check_vreg(0, 24, 128'h9F9E_9D9C_9B9A_9998_9796_9594_9392_9190, "T7_scalar_vec_order");
    $display("PASS T7 scalar-vector memory ordering (head_safe gating)");

    // =========================================================================
    // Test 8: Chaining deadlock regression (vs1-dependent ROW_B_REQ sb_rd_blocked,
    //         WAW ROW_WRITE sb_wr_blocked, and VLSU+FP/mul/reduce/move overlap)
    // =========================================================================
    for (int d = 0; d < 2; d++) begin
      exec_single(d, TagBits'(90), enc_vsetvli(5'd1, 5'd1, 11'h002), XLEN'(64), '0);  // e8/m4
      for (int i = 0; i < 64; i++) begin
        mem_arr[d][i] = byte'(8'h20 + i);
        mem_arr[d][384+i] = 8'h00;
      end
      for (int r = 0; r < 4; r++) begin
        host_write_vreg(d, 12 + r, {16{8'h5A}});
        host_write_vreg(d, 16 + r, {16{8'h33}});
      end
    end
    // 8a: vle8.v v4 -> vxor.vv v8, v12, v4 (vs2=v12 ready, vs1=v4 still loading -> ROW_B_REQ sb_rd_blocked!)
    // 8b: vle8.v v20 -> vadd.vv v20, v12, v16 (WAW on vd=v20 -> ROW_WRITE sb_wr_blocked!)
    // 8c: vse8.v v8 -> vadd.vv v8, v12, v16 (WAR on vd=v8 -> ROW_WRITE sb_wr_blocked!)
    seq_insns[0] = enc_vle(3'b000, 1'b1, 5'd1, 5'd4);            // vle8.v v4, (0)
    seq_rs1s[0]  = XLEN'(0);
    seq_insns[1] = enc_opivv(6'h0b, 1'b1, 5'd12, 5'd4, 5'd8);    // vxor.vv v8, v12, v4
    seq_rs1s[1]  = '0;
    seq_insns[2] = enc_vle(3'b000, 1'b1, 5'd1, 5'd20);           // vle8.v v20, (0)
    seq_rs1s[2]  = XLEN'(0);
    seq_insns[3] = enc_opivv(6'h00, 1'b1, 5'd12, 5'd16, 5'd20);  // vadd.vv v20, v12, v16 (WAW)
    seq_rs1s[3]  = '0;
    seq_insns[4] = enc_vse(3'b000, 1'b1, 5'd1, 5'd8);            // vse8.v v8, (384)
    seq_rs1s[4]  = XLEN'(384);
    seq_insns[5] = enc_opivv(6'h00, 1'b1, 5'd12, 5'd16, 5'd8);   // vadd.vv v8, v12, v16 (WAR)
    seq_rs1s[5]  = '0;

    run_stream(0, 6, seq_insns, seq_rs1s, 100, cyc_c1, ov_c1);
    run_stream(1, 6, seq_insns, seq_rs1s, 100, cyc_c0, ov_c0);
    for (int d = 0; d < 2; d++) begin
      for (int i = 0; i < 64; i++) begin
        automatic byte unsigned exp_b = byte'(8'h20 + i) ^ 8'h5A;
        if (mem_arr[d][384+i] !== exp_b)
          $fatal(
              1,
              "FAIL [T8_chain_deadlock] dut=%0d byte=%0d got=%02h exp=%02h",
              d,
              i,
              mem_arr[d][384+i],
              exp_b
          );
      end
      for (int r = 0; r < 4; r++) begin
        check_vreg(d, 20 + r, {16{8'h8D}}, "T8_waw_v20");
        check_vreg(d, 8 + r, {16{8'h8D}}, "T8_war_v8");
      end
    end
    $display("PASS T8 chaining sb_rd_blocked/sb_wr_blocked deadlock regression (%0d vs %0d cyc)",
             cyc_c1, cyc_c0);

    // =========================================================================
    // Test 9: Extended chaining & serialization matrix (masked data_be==0,
    //         ROW_RESIZE vwadd/vnsrl/vzext, ROW_SLIDE_NEXT, vrgather.vv,
    //         masked vle + vadd, and VLSU + vmul/vredsum/vmv4r/vfadd overlap)
    // =========================================================================
    for (int d = 0; d < 2; d++) begin
      exec_single(d, TagBits'(110), enc_vsetvli(5'd1, 5'd1, 11'h002), XLEN'(64), '0);  // e8/m4
      for (int r = 0; r < 32; r++) host_write_vreg(d, r, 128'd0);
      for (int i = 0; i < 64; i++) begin
        mem_arr[d][i] = byte'(8'h40 + i);
      end
      for (int r = 0; r < 4; r++) begin
        host_write_vreg(d, 4 + r, {16{8'h11 + 8'(r)}});
        host_write_vreg(d, 8 + r, {16{8'h22 + 8'(r)}});
        host_write_vreg(d, 12 + r, {16{8'h33 + 8'(r)}});
        host_write_vreg(d, 16 + r, {16{8'hAA}});
        host_write_vreg(d, 20 + r, {16{8'hBB}});
        host_write_vreg(d, 24 + r, {16{8'hCC}});
      end
    end
    // 9a: Masked data_be==0 ROW_WRITE + ROW_SLIDE_NEXT + masked vle + serial ops (e8/m4)
    //   0: vle8.v v4, (0)                    (VLSU load)
    //   1: vadd.vv v16, v12, v4, v0.t        (masked data_be==0 ROW_WRITE with prefetch)
    //   2: vle8.v v8, (0), v0.t              (masked VLSU load reading v0!)
    //   3: vslidedown.vi v20, v4, 3          (ROW_SLIDE_NEXT chaining)
    //   4: vle8.v v12, (0)                   (VLSU load overlapped with serial ops)
    //   5: vmul.vv v24, v4, v12              (chainable ROW_MUL)
    //   6: vredsum.vs v28, v12, v4           (a_serial_exec=1 ROW_REDUCE)
    //   7: vmv4r.v v16, v12                  (a_serial_exec=1 MOVE_RUN)
    seq_insns[0] = enc_vle(3'b000, 1'b1, 5'd1, 5'd4);
    seq_rs1s[0]  = XLEN'(0);
    seq_insns[1] = enc_opivv(6'h00, 1'b0, 5'd12, 5'd4, 5'd16);
    seq_rs1s[1]  = '0;
    seq_insns[2] = enc_vle(3'b000, 1'b0, 5'd1, 5'd8);
    seq_rs1s[2]  = XLEN'(0);
    seq_insns[3] = enc_opivi(6'h0f, 1'b1, 5'd4, 5'd3, 5'd20);
    seq_rs1s[3]  = '0;
    seq_insns[4] = enc_vle(3'b000, 1'b1, 5'd1, 5'd12);
    seq_rs1s[4]  = XLEN'(0);
    seq_insns[5] = enc_opmvv(6'h25, 1'b1, 5'd4, 5'd12, 5'd24);
    seq_rs1s[5]  = '0;
    seq_insns[6] = enc_opmvv(6'h00, 1'b1, 5'd12, 5'd4, 5'd28);
    seq_rs1s[6]  = '0;
    seq_insns[7] = {6'h27, 1'b1, 5'd12, 5'd3, 3'b011, 5'd16, 7'h57};  // vmv4r.v v16, v12
    seq_rs1s[7]  = '0;
    run_stream(0, 8, seq_insns, seq_rs1s, 120, cyc_c1, ov_c1);
    run_stream(1, 8, seq_insns, seq_rs1s, 120, cyc_c0, ov_c0);
    for (int r = 0; r < 32; r++) begin
      logic [127:0] r0, r1;
      host_read_vreg(0, r, r0);
      host_read_vreg(1, r, r1);
      if (r0 !== r1) $fatal(1, "FAIL [T9a_matrix] v%0d mismatch c1=%032h c0=%032h", r, r0, r1);
    end

    // 9b: ROW_RESIZE (vwaddu.vv, vnsrl.wi, vzext.vf2) + vrgather.vv + vfadd.vv
    for (int d = 0; d < 2; d++) begin
      exec_single(d, TagBits'(130), enc_vsetvli(5'd1, 5'd1, 11'h009), XLEN'(16), '0);  // e16/m2
      for (int i = 0; i < 64; i++) mem_arr[d][i] = byte'(8'h05 + i);
      for (int r = 0; r < 4; r++) begin
        host_write_vreg(d, 4 + r, {8{16'h0010 + 16'(r)}});
        host_write_vreg(d, 8 + r, {8{16'h0002}});
      end
    end
    //   0: vle16.v v4, (0)                   (VLSU load e16/m2 -> v4..v5)
    //   1: vwaddu.vv v12, v4, v8             (ROW_RESIZE widening -> v12..v15)
    //   2: vle16.v v8, (0)                   (VLSU load e16/m2 -> v8..v9)
    //   3: vnsrl.wi v16, v12, 1              (ROW_RESIZE narrowing -> v16..v17)
    //   4: vzext.vf2 v20, v8                 (ROW_RESIZE extend -> v20..v21)
    //   5: vle16.v v24, (0)                  (VLSU load e16/m2 -> v24..v25)
    //   6: vfadd.vv v28, v24, v4             (chainable FP_STREAM)
    seq_insns[0] = enc_vle(3'b101, 1'b1, 5'd1, 5'd4);
    seq_rs1s[0]  = XLEN'(0);
    seq_insns[1] = enc_opmvv(6'h30, 1'b1, 5'd4, 5'd8, 5'd12);
    seq_rs1s[1]  = '0;
    seq_insns[2] = enc_vle(3'b101, 1'b1, 5'd1, 5'd8);
    seq_rs1s[2]  = XLEN'(0);
    seq_insns[3] = enc_opivi(6'h2c, 1'b1, 5'd12, 5'd1, 5'd16);
    seq_rs1s[3]  = '0;
    seq_insns[4] = enc_opmvv(6'h12, 1'b1, 5'd8, 5'd6, 5'd20);  // vzext.vf2 v20, v8
    seq_rs1s[4]  = '0;
    seq_insns[5] = enc_vle(3'b101, 1'b1, 5'd1, 5'd24);
    seq_rs1s[5]  = XLEN'(0);
    seq_insns[6] = enc_opfvv(6'h00, 1'b1, 5'd24, 5'd4, 5'd28);
    seq_rs1s[6]  = '0;
    // Note: vfadd at e16 requires Zvfh (illegal -> trap), so switch to e32/m1 for vfadd+vrgather
    run_stream(0, 5, seq_insns, seq_rs1s, 140, cyc_c1, ov_c1);
    run_stream(1, 5, seq_insns, seq_rs1s, 140, cyc_c0, ov_c0);
    for (int r = 0; r < 32; r++) begin
      logic [127:0] r0, r1;
      host_read_vreg(0, r, r0);
      host_read_vreg(1, r, r1);
      if (r0 !== r1) $fatal(1, "FAIL [T9b_resize] v%0d mismatch c1=%032h c0=%032h", r, r0, r1);
    end

    // 9c: e32/m1 vle + vrgather.vv + vle + vfadd.vv (FP_STREAM)
    for (int d = 0; d < 2; d++) begin
      exec_single(d, TagBits'(150), enc_vsetvli(5'd1, 5'd1, 11'h010), XLEN'(4), '0);  // e32/m1
      host_write_vreg(d, 1, 128'h0000_0000_0000_0001_0000_0002_0000_0003);  // reverse indices
      host_write_vreg(d, 2, {4{32'h3f80_0000}});  // 1.0f
      for (int i = 0; i < 4; i++) begin
        automatic logic [31:0] f = 32'h4000_0000;  // 2.0f
        mem_arr[d][i*4+0] = f[7:0];
        mem_arr[d][i*4+1] = f[15:8];
        mem_arr[d][i*4+2] = f[23:16];
        mem_arr[d][i*4+3] = f[31:24];
      end
    end
    seq_insns[0] = enc_vle(3'b110, 1'b1, 5'd1, 5'd4);
    seq_rs1s[0]  = XLEN'(0);
    seq_insns[1] = enc_opivv(6'h0c, 1'b1, 5'd4, 5'd1, 5'd5);   // vrgather.vv v5, v4, v1
    seq_rs1s[1]  = '0;
    seq_insns[2] = enc_vle(3'b110, 1'b1, 5'd1, 5'd6);
    seq_rs1s[2]  = XLEN'(0);
    seq_insns[3] = enc_opfvv(6'h00, 1'b1, 5'd6, 5'd2, 5'd7);   // vfadd.vv v7, v6, v2 (3.0f)
    seq_rs1s[3]  = '0;
    run_stream(0, 4, seq_insns, seq_rs1s, 160, cyc_c1, ov_c1);
    run_stream(1, 4, seq_insns, seq_rs1s, 160, cyc_c0, ov_c0);
    for (int r = 0; r < 8; r++) begin
      logic [127:0] r0, r1;
      host_read_vreg(0, r, r0);
      host_read_vreg(1, r, r1);
      if (r0 !== r1) $fatal(1, "FAIL [T9c_gather_fp] v%0d mismatch c1=%032h c0=%032h", r, r0, r1);
    end
    check_vreg(0, 7, {4{32'h4040_0000}}, "T9c_vfadd_3f");
    $display(
        "PASS T9 extended chaining/serialization matrix (masked, resize, slide, gather, mul/red/mv/fp)");

    // Four independent e8/m2 fields. The first row of v10 must never
    // release the second row of v8. End in a partial, unaligned chunk.
    for (int d = 0; d < 2; d++) begin
      exec_single(d, 170, enc_vsetvli(1, 1, 11'h001), XLEN'(29), '0);
      for (int r = 4; r < 18; r++) host_write_vreg(d, r, '0);
      for (int r = 0; r < 2; r++) begin
        host_write_vreg(d, 4 + r, {16{8'd3}});
        host_write_vreg(d, 6 + r, {16{8'd2}});
      end
      for (int i = 0; i < 116; i++) mem_arr[d][1+i] = 8'(i + 1);
      seq_insns[0] = enc_vle(0, 1, 1, 8) | (32'd3 << 29);
      seq_rs1s[0] = 1;
      seq_insns[1] = enc_opmvv(6'h25, 1, 8, 4, 16);  // vmul
      seq_rs1s[1] = '0;
      run_stream(d, 2, seq_insns, seq_rs1s, 171, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vlseg -> vmul overlap %0d", ov_c1);
      for (int r = 0; r < 2; r++) begin
        automatic logic [127:0] exp = '0;
        for (int b = 0; b < 16; b++)
        if (16 * r + b < 29) exp[8*b+:8] = 8'(3 * (4 * (16 * r + b) + 1));
        check_vreg(d, 16 + r, exp, "T10 vlseg -> vmul");
      end
      $display("T10 vlseg -> vmul dut=%0d cycles=%0d overlap=%0d", d, cyc_c1, ov_c1);

      // WAR on the accumulator. The store must preserve its original data
      // while the first VMACC result stalls in the multiplier pipeline.
      seq_insns[0] = enc_vse(0, 1, 1, 8) | (32'd3 << 29);
      seq_rs1s[0] = 259;
      seq_insns[1] = enc_opmvv(6'h2d, 1, 4, 6, 8);
      run_stream(d, 2, seq_insns, seq_rs1s, 173, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vsseg -> vmacc overlap %0d", ov_c1);
      for (int i = 0; i < 116; i++)
      if (mem_arr[d][259+i] !== 8'(i + 1)) $fatal(1, "vsseg overwritten byte %0d", i);
      for (int r = 0; r < 2; r++) begin
        automatic logic [127:0] exp = '0;
        for (int b = 0; b < 16; b++) if (16 * r + b < 29) exp[8*b+:8] = 8'(4 * (16 * r + b) + 7);
        check_vreg(d, 8 + r, exp, "T10 vsseg -> vmacc");
      end
      $display("T10 vsseg -> vmacc dut=%0d cycles=%0d overlap=%0d", d, cyc_c1, ov_c1);

      // Unaligned single-field load into the second multiplier operand.
      // Check both halves of every widened product, including bank one.
      exec_single(d, 175, enc_vsetvli(1, 1, 11'h001), XLEN'(32), '0);
      seq_insns[0] = enc_vle(0, 1, 1, 8);
      seq_rs1s[0] = 5;
      seq_insns[1] = enc_opmvv(6'h38, 1, 4, 8, 20);  // vwmulu
      run_stream(d, 2, seq_insns, seq_rs1s, 176, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vle -> vwmulu overlap %0d", ov_c1);
      for (int r = 0; r < 4; r++) begin
        logic [127:0] exp;
        for (int b = 0; b < 8; b++) exp[16*b+:16] = 16'(3 * (8 * r + b + 5));
        check_vreg(d, 20 + r, exp, "T10 unaligned vle -> vwmulu");
      end
      seq_insns[0] = enc_vse(0, 1, 1, 8);
      seq_rs1s[0] = 517;
      seq_insns[1] = enc_opmvv(6'h25, 1, 4, 6, 8);
      run_stream(d, 2, seq_insns, seq_rs1s, 178, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vse -> vmul overlap %0d", ov_c1);
      for (int i = 0; i < 32; i++)
      if (mem_arr[d][517+i] !== 8'(i + 5)) $fatal(1, "vse overwritten byte %0d", i);
      for (int r = 0; r < 2; r++) check_vreg(d, 8 + r, {16{8'd6}}, "T10 stalled vmul");

      // WAW without a source dependency. The load must drain its write
      // skid before either multiplier bank can replace the same row.
      seq_insns[0] = enc_vle(0, 1, 1, 8);
      seq_rs1s[0] = 5;
      run_stream(d, 2, seq_insns, seq_rs1s, 193, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vle -> vmul overlap %0d", ov_c1);
      for (int r = 0; r < 2; r++) check_vreg(d, 8 + r, {16{8'd6}}, "T10 WAW vmul");
    end
    $display("PASS T10 segmented and unaligned RAW/WAR/WAW with multiply backpressure");

    // Fast retirement must preserve sticky saturation across a later
    // non-saturating operation. CSRRW reads the old value before clearing it.
    for (int r = 0; r < 2; r++) host_write_vreg(0, 8 + r, '1);
    for (int r = 0; r < 4; r++) host_write_vreg(0, 20 + r, {8{16'd5}});
    for (int i = 0; i < 10; i++) seq_rs1s[i] = '0;
    seq_insns[0] = enc_opivv(6'h20, 1, 8, 4, 10);  // vsaddu
    seq_insns[1] = enc_opivv(6'h20, 1, 4, 6, 12);
    seq_insns[2] = {12'h00f, 5'd1, 3'd1, 5'd2, 7'h73};
    seq_rs1s[2] = 4;  // RDN
    seq_insns[3] = enc_opivi(6'h2e, 1, 20, 1, 14);  // vnclipu.wi
    seq_insns[4] = {12'h00f, 5'd1, 3'd1, 5'd2, 7'h73};  // RNU
    seq_insns[5] = enc_opivi(6'h2e, 1, 20, 1, 16);
    seq_insns[6] = enc_opivv(6'h20, 1, 8, 4, 18);
    seq_insns[7] = {12'h009, 5'd1, 3'd1, 5'd2, 7'h73};
    seq_insns[8] = {12'h009, 5'd0, 3'd2, 5'd2, 7'h73};
    run_stream(0, 9, seq_insns, seq_rs1s, 180, cyc_c1, ov_c1);
    if (fast_count != 5 || fixed_wait == 0)
      $fatal(1, "Fixed fast responses=%0d CSR wait=%0d", fast_count, fixed_wait);
    if (stream_result[2] != 1 || stream_result[4] != 4
        || stream_result[7] != 1 || stream_result[8] != 0)
      $fatal(1, "vxsat/vcsr read-modify-write order");
    for (int r = 0; r < 2; r++) begin
      check_vreg(0, 10 + r, '1, "T11 saturation");
      check_vreg(0, 12 + r, {16{8'd5}}, "T11 exact");
      check_vreg(0, 14 + r, {16{8'd2}}, "T11 RDN");
      check_vreg(0, 16 + r, {16{8'd3}}, "T11 RNU");
    end
    $display("PASS T11 fast fixed operations, sticky vxsat, vcsr and vxrm snapshots");

    // The element divider also interlocks upper-bank reads with the VLSU.
    exec_single(0, 190, enc_vsetvli(1, 1, 11'h011), XLEN'(8), '0);
    for (int i = 0; i < 8; i++) begin
      for (int b = 0; b < 4; b++) mem_arr[0][4*i+b] = b == 0 ? 8'(6 * i) : 0;
    end
    for (int r = 0; r < 2; r++) host_write_vreg(0, 6 + r, {4{32'd3}});
    seq_insns[0] = enc_vle(3'b110, 1, 1, 8);
    seq_insns[1] = enc_opmvv(6'h20, 1, 8, 6, 12);
    run_stream(0, 2, seq_insns, seq_rs1s, 191, cyc_c1, ov_c1);
    if (ov_c1 == 0) $fatal(1, "Serialized divide");
    check_vreg(0, 12, {32'd6, 32'd4, 32'd2, 32'd0}, "T12 div low");
    check_vreg(0, 13, {32'd14, 32'd12, 32'd10, 32'd8}, "T12 div high");
    $display("PASS T12 divide behind load");

    // Eight fields force the element path. The last field must be tracked
    // even when the transpose hardware handles only two to four fields.
    for (int d = 0; d < 2; d++) begin
      exec_single(d, 200, enc_vsetvli(1, 1, 11'h000), XLEN'(5), '0);
      host_write_vreg(d, 4, {16{8'd3}});
      host_write_vreg(d, 16, '0);
      for (int i = 0; i < 40; i++) mem_arr[d][3+i] = 8'(i + 1);
      seq_insns[0] = enc_vle(0, 1, 1, 8) | (32'd7 << 29);
      seq_rs1s[0] = 3;
      seq_insns[1] = enc_opmvv(6'h25, 1, 15, 4, 16);
      run_stream(d, 2, seq_insns, seq_rs1s, 201, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vlseg8 overlap %0d", ov_c1);
      check_vreg(d, 16, {88'd0, 8'd120, 8'd96, 8'd72, 8'd48, 8'd24}, "T13 vlseg8");
      seq_insns[0] = enc_vse(0, 1, 1, 8) | (32'd7 << 29);
      seq_rs1s[0] = 261;
      seq_insns[1] = enc_opmvv(6'h25, 1, 4, 4, 15);
      run_stream(d, 2, seq_insns, seq_rs1s, 203, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vsseg8 overlap %0d", ov_c1);
      for (int i = 0; i < 40; i++)
      if (mem_arr[d][261+i] !== 8'(i + 1)) $fatal(1, "vsseg8 overwritten byte %0d", i);

      // Reverse the producer and consumer. Read both widened register halves
      // from the VLSU while the multiplier is still issuing later products.
      exec_single(d, 205, enc_vsetvli(1, 1, 11'h001), XLEN'(32), '0);
      for (int r = 0; r < 2; r++) begin
        host_write_vreg(d, 4 + r, {16{8'hfd}});
        host_write_vreg(d, 6 + r, {16{8'(r + 2)}});
      end
      seq_insns[0] = enc_opmvv(6'h3b, 1, 4, 6, 20);  // vwmul
      seq_insns[1] = enc_vse(3'b101, 1, 1, 20);
      seq_rs1s[1] = 514;
      run_stream(d, 2, seq_insns, seq_rs1s, 206, cyc_c1, ov_c1);
      if ((ov_c1 != 0) != (d == 0)) $fatal(1, "vwmul -> vse overlap %0d", ov_c1);
      for (int i = 0; i < 32; i++) begin
        if ({mem_arr[d][515+2*i], mem_arr[d][514+2*i]} !== 16'(-3 * (2 + i / 16)))
          $fatal(1, "vwmul -> vse mismatch at element %0d", i);
      end
    end
    $display("PASS T13 eight-field load/store and signed widening producer");

    // At e32,m4, ei16 reads only v24..v25. Wait for those indices, then
    // allow a disjoint load to v28..v31 to overlap the source row sweep.
    seq_insns[0] = enc_vle(3'b101, 1'b1, 5'd1, 5'd24);
    seq_rs1s[0]  = XLEN'(0);
    seq_insns[1] = enc_opivv(6'h0e, 1'b1, 5'd16, 5'd24, 5'd8);
    seq_rs1s[1]  = '0;
    seq_insns[2] = enc_vle(3'b110, 1'b1, 5'd1, 5'd28);
    seq_rs1s[2]  = XLEN'(128);
    for (int d = 0; d < 2; d++) begin
      exec_single(d, TagBits'(170), enc_vsetvli(5'd1, 5'd1, 11'h012), XLEN'(16), '0);
      for (int i = 0; i < 16; i++) begin
        mem_arr[d][2*i] = byte'(15 - i);
        mem_arr[d][2*i+1] = 0;
      end
      for (int r = 0; r < 4; r++) begin
        logic [127:0] source;
        for (int i = 0; i < 4; i++) source[i*32+:32] = 32'h1234_0000 + 4 * r + i;
        host_write_vreg(d, 16 + r, source);
        for (int i = 0; i < 16; i++) mem_arr[d][128+16*r+i] = byte'(r + 1);
      end
      run_stream(d, 3, seq_insns, seq_rs1s, 180, cyc_c1, ov_c1);
      if (ov_c1 == 0) $fatal(1, "T14 independent load serialized behind ei16");
      for (int r = 0; r < 4; r++) begin
        logic [127:0] reversed;
        for (int i = 0; i < 4; i++) reversed[i*32+:32] = 32'h1234_000f - 4 * r - i;
        check_vreg(d, 8 + r, reversed, "T14_ei16");
        check_vreg(d, 28 + r, {16{8'(r + 1)}}, "T14_load");
      end
      $display("PASS T14 ei16 e32/m4 DUT=%0d cycles=%0d overlap=%0d", d, cyc_c1, ov_c1);
    end

    $display("PASS: tb_vpu_viq_chaining XLEN=%0d", XLEN);
    $finish;
  end
endmodule
