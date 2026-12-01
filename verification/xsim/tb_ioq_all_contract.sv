// ---- tb_ioq_acquire_publish ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_acquire_publish;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  bit published, observed_atomic, observed_data;
  logic [XLEN-1:0] data_result;
  bit pending_path, amo_path;
  // External writer publishes data=1 before flag=1. Both locations are
  // ordinary coherent memory. The delayed atomic operand forces it to read the
  // new flag; any previously sampled data must not survive an acquire.
  always @(negedge clock) begin
    exu_lsu.rready = !pending_path || published
        || (amo_path ? exu_lsu.raddr != XLEN'('h80002000) : !exu_lsu.atomic_lock);
    exu_lsu.rdata = XLEN'(published);
    exu_lsu.rdata_b = XLEN'(published);
  end
  always @(posedge clock)
    if (!reset && exu_ioq_bcast.valid) begin
      if (exu_ioq_bcast.dest == 3) begin
        check(exu_ioq_bcast.result == 1, "atomic did not observe published flag");
        observed_atomic = 1;
      end
      if (exu_ioq_bcast.dest == 4) begin
        check(observed_atomic, "younger completion appeared before atomic completion");
        data_result   = exu_ioq_bcast.result;
        observed_data = 1;
      end
    end
  task automatic scenario(input bit aq);
    reset = 1;
    init_ioq_inputs(0);
    exu_lsu.rready = 1;
    exu_lsu.rready_b = 1;
    published = 0;
    observed_atomic = 0;
    observed_data = 0;
    data_result = '1;
    tick(3);
    reset = 0;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000000);

    dispatch[0].uop.inst=(amo_path ? 32'h000322af : 32'h100322af) | (32'(aq)<<26);
    dispatch[0].uop.execute.memory.aq = dispatch[0].uop.inst[26];
    dispatch[0].uop.execute.memory.rl = dispatch[0].uop.inst[25]; // AMOADD.W or LR.W
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.memory.atomic = 1;
    dispatch[0].uop.execute.memory.store = amo_path;
    dispatch[0].uop.execute.int_op.alu = amo_path ? `RAPT_ATO_ADD_ : `RAPT_ATO_LR__;
    dispatch[0].uop.execute.int_op.word = 1;
    dispatch[0].pr1 = pending_path ? 0 : 9;
    dispatch[0].op1 = XLEN'('h80002000);
    dispatch[0].prd = 10;
    dispatch[0].dest = 3;
    cmu_bcast.rob_head = 3;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000004);

    dispatch[0].uop.inst = 32'h00042383;
    dispatch[0].uop.execute.memory.aq = dispatch[0].uop.inst[26];
    dispatch[0].uop.execute.memory.rl = dispatch[0].uop.inst[25];
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].op1 = XLEN'('h80001000);
    dispatch[0].prd = 11;
    dispatch[0].dest = 4;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    tick(8);
    published = 1;
    exu_rou = '0;
    exu_rou.valid = 1;
    exu_rou.prd = 9;
    exu_rou.result = XLEN'('h80002000);
    tick(1);
    exu_rou.valid = 0;
    tick(16);
    check(observed_atomic && observed_data, "missing final architectural completions");
    $display("OBSERVE aq=%0d flag=1 data=%0d", aq, data_result);
    if (aq)
      check(data_result == 1, "atomic.aq observed new flag but younger load retained old data");
    else check(data_result == 0 || data_result == 1, "invalid relaxed load value");
  endtask
  initial begin
    pending_path = $test$plusargs("PENDING");
    amo_path = $test$plusargs("AMO");
    scenario(0);
    scenario(1);
    $display("PASS: acquire publication XLEN=%0d AMO=%0d PENDING=%0d", XLEN, amo_path,
             pending_path);
    $finish;
  end
endmodule

// A recovery kills the completion and SQ handoff on the same edge, even if
// a load response or a checked store is ready. Neither may reappear later.
module tb_ioq_completion_kill;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"

  task automatic fresh(input bit store_op);
    reset = 1'b1;
    init_ioq_inputs(1'b0);
    tick(3);
    reset = 1'b0;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000000);
    dispatch[0].uop.execute.memory.load = !store_op;
    dispatch[0].uop.execute.memory.store = store_op;
    dispatch[0].uop.execute.int_op.alu = store_op ? `RAPT_SW_WSTRB : `RAPT_ALU_LW__;
    dispatch[0].op1 = XLEN'('h80001000);
    dispatch[0].op2 = XLEN'('h55);
    dispatch[0].prd = store_op ? '0 : $bits(dispatch[0].prd)'(10);
    dispatch[0].dest = $bits(dispatch[0].dest)'(3);
    disp.accept[0] = 1'b1;
    tick(1);
    disp.accept[0] = 1'b0;
  endtask

  initial begin
    fresh(1'b0);
    for (int c = 0; c < 20 && !exu_lsu.rvalid; c++) tick(1);
    check(exu_lsu.rvalid, "load request missing");
    exu_lsu.rready = 1'b1;
    exu_lsu.trap   = 1'b1;
    exu_lsu.cause  = `RAPT_CAUSE_LOAD_ACC_FAULT;
    exu_lsu.tval   = XLEN'('h80001000);
    #1;
    check(
        exu_ioq_bcast.valid && exu_ioq_bcast.trap
          && exu_ioq_bcast.cause == `RAPT_CAUSE_LOAD_ACC_FAULT,
        "load exception did not reach completion");
    cmu_bcast.flush_pipe = 1'b1;
    #1;
    check(!exu_ioq_bcast.valid && !sq_handoff_valid, "flush leaked load completion");
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    exu_lsu.rready = 1'b0;
    exu_lsu.trap = 1'b0;
    tick(2);
    check(!exu_ioq_bcast.valid, "flushed load completed later");

    fresh(1'b1);
    for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
    check(exu_ioq_bcast.valid && sq_handoff_valid && sq_forward_pending, "checked store missing");

    cmu_bcast.flush_pipe = 1'b1;
    #1;
    check(!exu_ioq_bcast.valid && !sq_handoff_valid, "flush leaked store handoff");
    check(sq_forward_pending, "flush steered the combinational store-conflict hint");
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    tick(2);
    check(!exu_ioq_bcast.valid && !sq_handoff_valid && !sq_forward_pending,
          "flushed store completed later");

    // Select a younger B response while the older A request is still held.
    // Cancellation must suppress every transfer without steering its payload
    // back to the unrelated head entry before the invalidation edge.
    fresh(1'b0);
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000004);
    dispatch[0].uop.execute.memory.load = 1'b1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].uop.rd = 4;
    dispatch[0].op1 = XLEN'('h80002000);
    dispatch[0].prd = 11;
    dispatch[0].dest = 4;
    disp.accept[0] = 1'b1;
    tick(1);
    disp.accept[0] = 1'b0;
    for (int c = 0; c < 20 && !exu_lsu.rvalid_b; c++) tick(1);
    check(exu_lsu.rvalid_b, "younger response cancellation request missing");
    exu_lsu.rdata_b = XLEN'('h12345678);
    exu_lsu.rready_b = 1'b1;
    #1;
    if (`RAPT_IOQ_LOAD_RESPONSE_STAGE) begin
      tick(1);
      exu_lsu.rready_b = 1'b0;
    end
    check(exu_ioq_bcast.valid && exu_ioq_bcast.dest == 4,
          "younger response missing before cancellation");
    cmu_bcast.flush_pipe = 1'b1;
    #1;
    check(!exu_ioq_bcast.valid, "cancelled younger response caused a transfer");
    check(exu_ioq_bcast.dest == 4 && exu_ioq_bcast.result == XLEN'('h12345678),
          "flush steered the unqualified completion payload");
    tick(1);
    cmu_bcast.flush_pipe = 1'b0;
    exu_lsu.rready_b = 1'b0;
    tick(2);
    check(!exu_ioq_bcast.valid && !exu_lsu.rvalid && !exu_lsu.rvalid_b,
          "cancelled younger response or request reappeared");
    $display("PASS: IOQ load/store completion kill XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// A younger hit may reach the ROB CDB while an older ordinary load waits,
// but its IOQ entry must still leave in order and must broadcast only once.

// A B-channel wake sees the forwarded address one cycle before the resident
// IOQ address. An older store must be checked against that forwarded address.

// An accepted operation owns its control mode even if the architectural CSR
// source changes before its held request/translation completes.

// ---- tb_ioq_amo_fault ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_amo_fault;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  int trace_kind, trace_cause;
  bit trace_store_fault;
  wire trace_load_valid = exu_lsu.rvalid;
  wire trace_load_ready = exu_lsu.rready;
  wire trace_load_trap = exu_lsu.trap;
  wire trace_complete_valid = exu_ioq_bcast.valid;
  wire trace_complete_trap = exu_ioq_bcast.trap;
  wire [XLEN-1:0] trace_complete_cause = exu_ioq_bcast.cause;
  string amo_trace;
  initial
    if ($value$plusargs("IOQ_AMO_TRACE=%s", amo_trace)) begin
      $dumpfile(amo_trace);
      $dumpvars(0, tb_ioq_amo_fault);
    end
  task automatic run_case(input int kind, input bit store_fault, input int cause);
    logic [XLEN-1:0] expected;
    bit completion_seen, completion_trap, completion_wen;
    logic [XLEN-1:0] completion_cause, completion_tval, completion_npc;
    trace_kind = kind;
    trace_store_fault = store_fault;
    trace_cause = cause;
    completion_seen = 0;
    completion_trap = 0;
    completion_wen = 0;
    completion_cause = '0;
    completion_tval = '0;
    completion_npc = '0;
    reset = 1;
    init_ioq_inputs(0);
    csr_bcast.dmmu_en = 1;
    tick(3);
    reset = 0;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.pc = 'h80000000;

    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.memory.store = kind == 2;
    dispatch[0].uop.execute.memory.atomic = kind != 0;
    dispatch[0].uop.execute.int_op.alu = kind == 0 ?
    `RAPT_ALU_LW__
    : kind == 1 ? `RAPT_ATO_LR__ : `RAPT_ATO_ADD_;
    dispatch[0].uop.execute.int_op.word = 1;
    dispatch[0].op1 = 'h40000000;
    dispatch[0].op2 = 1;
    dispatch[0].dest = 3;
    cmu_bcast.rob_head = 3;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    if (kind == 2) begin
      repeat (4) begin
        check(!exu_lsu.rvalid, "AMO read escaped before write permission resolved");
        check(!exu_ioq_bcast.valid, "AMO completed before write translation");
        tick(1);
      end
      exu_l1d.ready = 1;
      exu_l1d.paddr = 'h80001000;
      exu_l1d.trap  = store_fault;
      exu_l1d.cause = XLEN'(cause);
      #1;
      if (exu_ioq_bcast.valid) begin
        completion_seen  = 1;
        completion_trap  = exu_ioq_bcast.trap;
        completion_wen   = exu_ioq_bcast.wen;
        completion_cause = exu_ioq_bcast.cause;
        completion_tval  = exu_ioq_bcast.tval;
        completion_npc   = exu_ioq_bcast.npc;
      end
      tick(1);
      exu_l1d.ready = 0;
      exu_l1d.trap  = 0;
    end
    if (!store_fault) begin
      for (int c = 0; c < 20 && !exu_lsu.rvalid; c++) tick(1);
      check(exu_lsu.rvalid, "missing read request");
      exu_lsu.rready = 1;
      exu_lsu.trap   = 1;
      exu_lsu.cause  = XLEN'(cause);
      exu_lsu.tval   = 'h40000000;
      #1;
      if (exu_ioq_bcast.valid) begin
        completion_seen  = 1;
        completion_trap  = exu_ioq_bcast.trap;
        completion_wen   = exu_ioq_bcast.wen;
        completion_cause = exu_ioq_bcast.cause;
        completion_tval  = exu_ioq_bcast.tval;
        completion_npc   = exu_ioq_bcast.npc;
      end
      tick(1);
      exu_lsu.rready = 0;
      exu_lsu.trap   = 0;
    end
    expected = XLEN'(cause);
    if (kind == 2 && !store_fault) begin
      case (cause)
        4:  expected = 6;
        5:  expected = 7;
        13: expected = 15;
      endcase
    end
    for (int c = 0; c < 20 && !completion_seen; c++) begin
      #1;
      if (exu_ioq_bcast.valid) begin
        completion_seen  = 1;
        completion_trap  = exu_ioq_bcast.trap;
        completion_wen   = exu_ioq_bcast.wen;
        completion_cause = exu_ioq_bcast.cause;
        completion_tval  = exu_ioq_bcast.tval;
        completion_npc   = exu_ioq_bcast.npc;
        break;
      end
      check(!exu_ioq_bcast.wen, "pending fault allocated a store queue entry");
      if (store_fault) check(!exu_lsu.rvalid, "write-denied AMO issued a read");
      tick(1);
    end
    check(completion_seen && completion_trap, "fault lost at completion");
    check(completion_cause == expected, "wrong fault class");
    check(completion_tval == 'h40000000, "fault VA lost");
    check(completion_npc == csr_bcast.tvec, "fault completion missed trap target");
    check(!completion_wen, "fault allocated a store queue entry");
    check(!exu_lsu.rvalid, "faulting AMO issued another read");
    tick(3);
  endtask
  initial begin
    for (int k = 0; k < 3; k++) begin
      run_case(k, 0, 4);
      run_case(k, 0, 5);
      run_case(k, 0, 13);
    end
    run_case(2, 1, 7);
    run_case(2, 1, 15);
    $display("PASS: load/LR/AMO fault class, VA, write permission sequencing and no SQ allocation");
    $finish;
  end
endmodule

// ---- tb_ioq_atomic_contract ----
// ---- tb_ioq_atomic_release ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_atomic_release;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  int cases = 0;
  initial begin
    for (int kind = 0; kind < 3; kind++)
    for (int flags = 0; flags < 4; flags++) begin
      reset = 1;
      init_ioq_inputs(0);
      tick(3);
      reset = 0;
      tick(1);
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.inst = (kind == 0 ? 32'h100022af : kind == 1 ? 32'h000022af : 32'h00002283)
          | (32'(flags) << 25);
      dispatch[0].uop.execute.memory.aq = dispatch[0].uop.inst[26];
      dispatch[0].uop.execute.memory.rl = dispatch[0].uop.inst[25];
      dispatch[0].uop.execute.memory.load = 1;
      dispatch[0].uop.execute.memory.store = kind == 1;
      dispatch[0].uop.execute.memory.atomic = kind != 2;
      dispatch[0].uop.execute.int_op.word = 1;
      dispatch[0].uop.execute.int_op.alu = kind == 0 ? `RAPT_ATO_LR__
          : kind == 1 ? `RAPT_ATO_ADD_ : `RAPT_ALU_LW__;
      dispatch[0].op1 = XLEN'('h80002000);
      dispatch[0].op2 = 1;
      dispatch[0].dest = 3;
      dispatch[0].prd = 4;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      repeat (8) if (!exu_lsu.rvalid) tick(1);
      check(exu_lsu.rvalid, "atomic read never staged");
      // Unaccepted dispatch payload changes must not alter the live request.
      dispatch[0] = '0;
      repeat (4) begin
        check(sq_acquire == (kind != 2 && (flags & 2) != 0), "aq store sideband lost");
        check(exu_lsu.atomic_release == (kind != 2 && (flags & 1) != 0),
              "rl flag lost or leaked to ordinary load");
        check(exu_lsu.atomic_lock == (kind == 0),
              "LR reservation flag changed with release metadata");
        check(exu_lsu.raddr == XLEN'('h80002000), "pending release address changed");
        tick(1);
      end
      exu_lsu.rready = 1;
      tick(2);
      cases++;
    end
    $display("PASS: atomic release metadata XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_ioq_atomic_pma ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_atomic_pma;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  initial begin
    for (int translated = 0; translated < 2; translated++)
    for (int sc = 0; sc < 2; sc++) begin
      reset = 1;
      init_ioq_inputs(0);
      csr_bcast.dmmu_en = 1'(translated);
      tick(3);
      reset = 0;
      tick(1);
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.memory.load = (sc == 0);
      dispatch[0].uop.execute.memory.atomic = 1;
      dispatch[0].uop.execute.int_op.alu = (sc != 0) ? `RAPT_ATO_SC__ : `RAPT_ATO_ADD_;
      dispatch[0].uop.execute.int_op.word = 1;
      dispatch[0].op1 = (translated != 0) ? XLEN'('h40000000) : XLEN'('h02000000);
      dispatch[0].op2 = 1;
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      if (translated != 0) begin
        repeat (3) begin
          check(!exu_lsu.rvalid, "AMO read before store translation");
          tick(1);
        end
        exu_l1d.paddr = 'h02000000;
        exu_l1d.ready = 1;
        tick(1);
        exu_l1d.ready = 0;
      end
      for (int c = 0; c < 20; c++) begin
        #1;
        check(!exu_lsu.rvalid, "unsupported atomic PMA issued a device read");
        check(!(exu_ioq_bcast.valid && exu_ioq_bcast.wen), "unsupported atomic PMA allocated SQ");
        if (exu_ioq_bcast.valid) break;
        tick(1);
      end
      check(exu_ioq_bcast.valid && exu_ioq_bcast.trap && exu_ioq_bcast.cause == 7,
            "unsupported AMO/SC must raise store access fault, including failed SC");
      check(exu_ioq_bcast.tval == dispatch[0].op1, "atomic PMA lost fault VA");
      check(!exu_ioq_bcast.difftest_skip, "fault without device access must not skip reference");
    end
    $display("PASS: Bare/translated device AMO and failed SC fault before read/SQ");
    $finish;
  end
endmodule

// ---- tb_ioq_data_span ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_data_span;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  logic [XLEN-1:0] boundary;
  int bytes;
  initial begin
    for (int region = 0; region < 3; region++)
    for (int width = 0; width < 4; width++)
    for (int crossing = 0; crossing < 2; crossing++) begin
      if (width == 0 && crossing != 0) continue;
      reset = 1;
      init_ioq_inputs(0);
      tick(3);
      reset = 0;
      tick(1);
      boundary=region==0 ? XLEN'('h0f002000) : region==1 ? XLEN'('h90000000) : XLEN'('ha2000000);
      bytes = 1 << width;
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      case (width)
        0: dispatch[0].uop.execute.int_op.alu = `RAPT_SB_WSTRB;
        1: dispatch[0].uop.execute.int_op.alu = `RAPT_SH_WSTRB;
        2: dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
        3: begin
`ifdef RAPT_RV64
          dispatch[0].uop.execute.int_op.alu = `RAPT_SD_WSTRB;
`else
          dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
          dispatch[0].uop.execute.fp.valid = 1;
          dispatch[0].uop.execute.fp.op = `RAPT_FP_OP_FSD;
`endif
        end
      endcase
      dispatch[0].op1 = boundary - XLEN'(crossing != 0 ? 1 : bytes);
      dispatch[0].op2 = 1;
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      for (int c = 0; c < 20; c++) begin
        #1;
        if (crossing != 0)
          check(!(exu_ioq_bcast.valid && exu_ioq_bcast.wen),
                "cross-region store allocated SQ before PMA fault");
        if (exu_ioq_bcast.valid) break;
        tick(1);
      end
      check(exu_ioq_bcast.valid, "store failed to complete");
      if (crossing != 0) begin
        check(exu_ioq_bcast.trap && exu_ioq_bcast.cause == 7, "cross-region store did not fault");
        check(exu_ioq_bcast.tval == boundary, "PMA fault lost denied-byte VA");
        check(!exu_ioq_bcast.difftest_skip, "PMA fault skipped reference");
      end else check(!exu_ioq_bcast.trap && exu_ioq_bcast.wen, "last valid store was rejected");
    end
    // Independently translated pages: first fragment ends at SRAM boundary,
    // second either maps RAM or a physical hole. Translation is stubbed here;
    // the owner must validate resolved spans before allocating SQ.
    for (int hole = 0; hole < 2; hole++) begin
      reset = 1;
      init_ioq_inputs(1);
      csr_bcast.dmmu_en = 1;
      tick(3);
      reset = 0;
      tick(1);
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
      dispatch[0].op1 = 'h40000fff;
      dispatch[0].op2 = 1;
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      for (int c = 0; c < 20 && !exu_l1d.mmu_en; c++) tick(1);
      #1;
      check(exu_l1d.mmu_en && exu_l1d.vaddr == 'h40000fff, "missing first translation");
      exu_l1d.paddr = 'h0f001fff;
      exu_l1d.ready = 1;
      tick(1);
      exu_l1d.ready = 0;
      #1;
      check(exu_l1d.mmu_en && exu_l1d.vaddr == 'h40001000, "missing second translation");
      check(!exu_ioq_bcast.valid, "store escaped before second translation");
      exu_l1d.paddr = hole != 0 ? XLEN'('h0f002000) : XLEN'('h80001000);
      exu_l1d.ready = 1;
      tick(1);
      exu_l1d.ready = 0;
      for (int c = 0; c < 20; c++) begin
        #1;
        if (hole != 0)
          check(!(exu_ioq_bcast.valid && exu_ioq_bcast.wen),
                "translated invalid span allocated SQ");
        if (exu_ioq_bcast.valid) break;
        tick(1);
      end
      check(exu_ioq_bcast.valid, "translated store did not complete");
      if (hole != 0) begin
        check(exu_ioq_bcast.trap && exu_ioq_bcast.cause == 7, "translated span did not fault");
        check(exu_ioq_bcast.tval == 'h40001000,
              "second physical fragment fault lost corresponding VA");
      end else
        check(!exu_ioq_bcast.trap && exu_ioq_bcast.wen,
              "noncontiguous valid physical pages rejected");
    end
    $display("PASS: Bare and translated data store spans including noncontiguous pages");
    $finish;
  end
endmodule

`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_ioq_pbmt_order ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_pbmt_order;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  task automatic enqueue_load(input int owner, input logic [XLEN-1:0] addr, input bit atomic_lr);
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000000);

    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.memory.atomic = atomic_lr;
    dispatch[0].uop.execute.int_op.alu = atomic_lr ? `RAPT_ATO_LR__ : `RAPT_ALU_LW__;
    dispatch[0].uop.execute.int_op.word = 1;
    dispatch[0].op1 = addr;
    dispatch[0].dest = rapt_pkg::rob_index_t'(owner);
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
  endtask
  task automatic wait_request(input logic [XLEN-1:0] addr);
    for (int c = 0; c < 12; c++) begin
      #1;
      if (exu_lsu.rvalid) begin
        check(exu_lsu.raddr == addr && exu_lsu.ordered, "wrong owner or ordering on request");
        return;
      end
      tick(1);
    end
    fail("retired-frontier load did not issue");
  endtask
  task automatic complete_read;
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
    tick(3);
  endtask
  initial begin
    init_ioq_inputs(0);
    csr_bcast.dmmu_en = 1;
    csr_bcast.menvcfg_pbmte = 1;
    tick(3);
    reset = 0;
    tick(1);
    enqueue_load(3, 'h40000000, 0);
    enqueue_load(4, 'h40000100, 0);
    tick(5);
    check(!exu_lsu.rvalid && !exu_lsu.rvalid_b, "translated load issued ahead of ROB head");
    cmu_bcast.rob_head = 3;
    wait_request('h40000000);
    tick(5);
    check(!exu_lsu.rvalid_b, "younger translated load bypassed pending older request");
    complete_read();
    check(!exu_lsu.rvalid, "younger request issued before older retirement");
    cmu_bcast.rob_head = 4;
    wait_request('h40000100);
    complete_read();
    enqueue_load(5, 'h40000200, 1);
    tick(5);
    check(!exu_lsu.rvalid, "atomic path bypassed PBMT ordering gate");
    cmu_bcast.rob_head = 5;
    wait_request('h40000200);
    complete_read();
    $display("PASS: translated PBMTE load/atomic issue waits ROB head and blocks younger bypass");
    $finish;
  end
endmodule

// ---- tb_ioq_pending_lock ----
`include "rapt.svh"
`include "rapt_if.svh"

module tb_ioq_pending_lock;
  localparam int XLEN = `RAPT_XLEN;

  `include "tb_ioq_harness.svh"
  string trace_path;
  initial begin
    if ($value$plusargs("trace=%s", trace_path)) begin
      $dumpfile(trace_path);
      $dumpvars(0, tb_ioq_pending_lock);
    end
  end

  bit sampled_load_bcast;
  logic [31:0] sampled_load_result;
  logic [4:0] sampled_load_dest;
  logic [5:0] sampled_load_prd;

  task automatic sample_load_broadcast;
    if (exu_ioq_bcast.valid) begin
      sampled_load_bcast = 1'b1;
      sampled_load_result = exu_ioq_bcast.result;
      sampled_load_dest = exu_ioq_bcast.dest;
      sampled_load_prd = exu_ioq_bcast.prd;
    end
  endtask

  task automatic drive_sc(input logic [31:0] addr, input logic [31:0] data,
                          input logic reservation_is_valid, input logic [31:0] expected_result);
    begin
      exu_l1d.reservation = addr;
      exu_l1d.reservation_valid = reservation_is_valid;
      dispatch[0].uop = '0;
      dispatch[0].uop.pc = 32'h2000_0200;

      dispatch[0].uop.execute.memory.atomic = 1'b1;
      dispatch[0].uop.execute.memory.store = 1'b1;
      dispatch[0].uop.execute.int_op.word = 1'b1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_ATO_SC__;
      dispatch[0].uop.rd = 5'd3;
      dispatch[0].op1 = addr;
      dispatch[0].op2 = data;
      dispatch[0].prd = 3;
      dispatch[0].dest = 5'd3;

      disp.accept[0] = 1'b1;
      tick(1);
      disp.accept[0] = 1'b0;

      for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
      check(exu_ioq_bcast.valid, "SC did not complete at IOQ head");
      check(exu_ioq_bcast.result == expected_result, "SC result mismatch");
      check(exu_ioq_bcast.wen == reservation_is_valid, "SC store enable mismatch");
      check(exu_l1d.reservation_clear, "SC completion did not clear reservation");
      tick(1);
    end
  endtask

  task automatic drive_load(input logic [31:0] addr, input logic [4:0] dest, input logic [5:0] prd,
                            input logic [31:0] offset = '0);
    begin
      dispatch[0].uop = '0;
      dispatch[0].uop.pc = 32'h2000_0100 + {25'h0, dest, 2'b00};

      dispatch[0].uop.execute.memory.load = 1'b1;
      dispatch[0].uop.execute.memory.store = 1'b0;
      dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
      dispatch[0].uop.rd = dest;
      dispatch[0].uop.imm = offset;
      dispatch[0].op1 = addr - offset;
      dispatch[0].op2 = '0;
      dispatch[0].pr1 = '0;
      dispatch[0].pr2 = '0;
      dispatch[0].prd = $bits(dispatch[0].prd)'(prd);
      dispatch[0].prs = '0;
      dispatch[0].dest = dest;

      disp.accept[0] = 1'b1;
      tick(1);
      disp.accept[0] = 1'b0;

    end
  endtask

  task automatic drive_store(input logic [31:0] addr, input logic [4:0] dest);
    begin
      dispatch[0].uop = '0;
      dispatch[0].uop.pc = 32'h2000_0000 + {25'h0, dest, 2'b00};

      dispatch[0].uop.execute.memory.store = 1'b1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
      dispatch[0].op1 = addr;
      dispatch[0].op2 = 32'h55aa_1234;
      dispatch[0].pr1 = '0;
      dispatch[0].pr2 = '0;
      dispatch[0].prd = '0;
      dispatch[0].dest = dest;

      disp.accept[0] = 1'b1;
      tick(1);
      disp.accept[0] = 1'b0;

    end
  endtask

  task automatic expect_pending_addr(input logic [31:0] addr);
    begin
      if (!exu_lsu.rvalid)
        $display(
            "IOQ missing A: head=%0d valid=%b complete=%b ready=%b issue=%b older=%b pbmte=%b",
            dut.ioq_head,
            dut.ioq_valid,
            dut.ioq_complete,
            dut.ioq_addr_ready,
            dut.ioq_load_issue_vec,
            dut.ioq_older_memory_blk,
            dut.ioq_context[dut.ioq_head].pbmte
        );
      check(exu_lsu.rvalid, $sformatf("exu_lsu.rvalid dropped while pending at %h", addr));
      check(exu_lsu.raddr == addr, "exu_lsu.raddr changed while pending");
      check(exu_lsu.ralu == `RAPT_ALU_LW__, "exu_lsu.ralu changed while pending");
    end
  endtask

  task automatic wait_for_addr(input logic [31:0] addr);
    bit found;
    begin
      found = 1'b0;
      for (int wait_cycle = 0; wait_cycle < 32; wait_cycle++) begin
        if (exu_lsu.rvalid && exu_lsu.raddr == addr) begin
          found = 1'b1;
          wait_cycle = 32;
        end else begin
          tick(1);
        end
      end
      if (!found) fail("timed out waiting for expected exu_lsu address");
    end
  endtask

  task automatic expect_load_broadcast(input logic [31:0] data, input string msg);
    bit found;
    begin
      found = sampled_load_bcast;
      if (found) check(sampled_load_result == data, {msg, " broadcast data mismatch"});
      sampled_load_bcast = 1'b0;
      #1;
      if (!found && exu_ioq_bcast.valid) begin
        check(exu_ioq_bcast.result == data, {msg, " broadcast data mismatch"});
        sampled_load_dest = exu_ioq_bcast.dest;
        sampled_load_prd = exu_ioq_bcast.prd;
        found = 1'b1;
      end
      for (int wait_cycle = 0; wait_cycle < 8 && !found; wait_cycle++) begin
        tick(1);
        #1;
        if (exu_ioq_bcast.valid) begin
          check(exu_ioq_bcast.result == data, {msg, " broadcast data mismatch"});
          sampled_load_dest = exu_ioq_bcast.dest;
          sampled_load_prd = exu_ioq_bcast.prd;
          found = 1'b1;
        end
      end
      if (!found) fail({msg, " did not broadcast after LSU completion"});
    end
  endtask

  task automatic complete_lsu_load(input logic [31:0] data);
    begin
      exu_lsu.rdata  = data;
      exu_lsu.rready = 1'b1;
      for (int wait_cycle = 0; wait_cycle < 16; wait_cycle++) begin
        if (exu_lsu.rvalid) begin
          #1;
          sample_load_broadcast();
          tick(1);
          exu_lsu.rready = 1'b0;
          return;
        end
        tick(1);
      end
      exu_lsu.rready = 1'b0;
      fail("timed out waiting for LSU load handshake");
    end
  endtask

  task automatic complete_fast_load(input logic [31:0] data, input logic [5:0] expected_prd);
    begin
      exu_lsu.rdata  = data;
      exu_lsu.rready = 1'b1;
      for (int wait_cycle = 0; wait_cycle < 16; wait_cycle++) begin
        if (exu_lsu.rvalid) begin
          #1;
          if (exu_ioq_bcast.valid) begin
            check(exu_ioq_bcast.result == data, "head load live broadcast data mismatch");
            check(exu_ioq_bcast.prd == $bits(exu_ioq_bcast.prd)'(expected_prd),
                  "head load live broadcast physical destination mismatch");
          end else begin
            // A registered response completes from captured state; queues wake
            // from that completion, never from a speculative fast-wake pair.

          end
          sample_load_broadcast();
          tick(1);
          exu_lsu.rready = 1'b0;
          return;
        end
        tick(1);
      end
      exu_lsu.rready = 1'b0;
      fail("timed out waiting for LSU load handshake");
    end
  endtask

  task automatic expect_flush_drops_late_response;
    begin
      cmu_bcast.flush_pipe = 1'b1;
      tick(1);
      cmu_bcast.flush_pipe = 1'b0;
      tick(1);

      drive_load(32'hc000_3000, 5'd7, 6'd9);
      wait_for_addr(32'hc000_3000);
      tick(1);
      expect_pending_addr(32'hc000_3000);

      cmu_bcast.flush_pipe = 1'b1;
      tick(1);
      cmu_bcast.flush_pipe = 1'b0;
      #1;
      check(!exu_lsu.rvalid, "flushed IOQ load still drove an LSU request");
      check(!exu_ioq_bcast.valid, "flushed IOQ load broadcast during flush");

      exu_lsu.rdata  = 32'hdead_beef;
      exu_lsu.rready = 1'b1;
      tick(1);
      exu_lsu.rready = 1'b0;
      repeat (3) begin
        check(!exu_ioq_bcast.valid, "late LSU response broadcast after its IOQ entry was flushed");
        tick(1);
      end

      drive_load(32'hc000_4000, 5'd8, 6'd10);
      wait_for_addr(32'hc000_4000);
      complete_fast_load(32'h1234_abcd, 6'd10);
      expect_load_broadcast(32'h1234_abcd, "post-flush reused load");
      check(sampled_load_dest == 5'd8, "post-flush reused load broadcast a stale ROB destination");
      check(sampled_load_prd == 10,
            "post-flush reused load broadcast a stale physical destination");
    end
  endtask

  initial begin
    init_ioq_inputs(1'b0);
    tick(5);
    reset = 1'b0;
    tick(2);

    drive_sc(32'h8000_0080, 32'h1234_5678, 1'b0, 32'd1);
    drive_sc(32'h8000_0080, 32'h89ab_cdef, 1'b1, 32'd0);
    $display("PASS: IOQ LR/SC reservation checks passed");

    reset = 1'b1;
    init_ioq_inputs(1'b1);
    tick(2);
    reset = 1'b0;
    tick(2);
    csr_bcast.dmmu_en  = 1'b1;

    // Keep an older translating store at the IOQ/ROB head, then issue a
    // non-aliasing younger MMU load.  Its physical address (and therefore MMIO
    // classification) is only known after DTLB translation.  If L1D discovers
    // MMIO it waits for ordered=1, so the held request must be promoted only
    // after both the IOQ and ROB heads advance to it.
    cmu_bcast.rob_head = 5'd11;
    exu_lsu.stq_ready  = 1'b0;
    drive_store(32'hc000_0000, 5'd11);
    drive_load(32'hc000_0800, 5'd12, 6'd12);
    wait_for_addr(32'hc000_0800);
    check(!exu_lsu.ordered, "out-of-order MMU load started ordered");
    repeat (3) begin
      check(!exu_lsu.ordered, "MMU load promoted before reaching ROB head");
      tick(1);
    end

    // Finish the older store's DTLB request and let it retire.  The pending
    // load is now IOQ head, but must remain unordered until ROB catches up.
    exu_l1d.paddr = 32'h8000_0000;
    exu_l1d.ready = 1'b1;
    tick(1);
    exu_l1d.ready = 1'b0;
    exu_lsu.stq_ready = 1'b1;
    for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
    #1;
    check(exu_ioq_bcast.valid && exu_ioq_bcast.dest == 5'd11,
          "older translated store did not become retireable");
    tick(1);
    #1;
    check(dut.ioq_head == 1, "IOQ head did not advance to pending load");
    check(!exu_lsu.ordered, "MMU load promoted before reaching ROB head");

    cmu_bcast.rob_head = 5'd12;
    tick(1);
    check(!exu_lsu.ordered, "ROB-head change bypassed its release register");
    expect_pending_addr(32'hc000_0800);
    tick(1);
    check(exu_lsu.ordered, "held MMU load did not become ordered at ROB head");
    expect_pending_addr(32'hc000_0800);
    complete_lsu_load(32'hfeed_1200);
    expect_load_broadcast(32'hfeed_1200, "ROB-head promoted MMU load");
    tick(1);
    check(!exu_ioq_bcast.valid, "promoted MMU load completed twice");

    reset = 1'b1;
    init_ioq_inputs(1'b1);
    tick(2);
    reset = 1'b0;
    tick(2);
    csr_bcast.dmmu_en = 1'b1;

    // B can serve Bare cache hits. Exercise simultaneous responses using
    // cacheable physical addresses, as the production B cache port requires.
    csr_bcast.dmmu_en = 1'b0;
    drive_load(32'h8000_1000, 5'd0, 6'd1);
    wait_for_addr(32'h8000_1000);
    tick(1);
    expect_pending_addr(32'h8000_1000);

    // Nonzero offsets require the registered adder stage. Zero-offset loads
    // deliberately use the already-registered operand directly.
    drive_load(32'h8000_2000, 5'd1, 6'd2, 32'd4);
`ifdef RAPT_LSU_HUM
    #1;
    check(dut.ioq_valid[1], "second Bare load was not resident in IOQ entry 1");
    check(!exu_lsu.rvalid_b, "HUM B request bypassed its request register");
    tick(1);
    check(dut.ioq_addr_ready[1], "second Bare load address was not prepared");
    if (dut.LateOperands) begin
      // B captures the stored address on the edge after the AGU writes it.
      if (!dut.late_stored_prepared[1]) begin
        check(!exu_lsu.rvalid_b, "HUM B captured an unregistered AGU address");
        tick(1);
      end
      check(dut.late_stored_prepared[1], "B owner did not store its address");
      if (!exu_lsu.rvalid_b) tick(1);
    end
    check(exu_lsu.rvalid_b, "registered HUM B request missing after capture");
`endif
    for (int i = 0; i < 8; i++) begin
      expect_pending_addr(32'h8000_1000);
      tick(1);
    end

`ifdef RAPT_LSU_HUM
    check(exu_lsu.rvalid_b, "HUM B request missing while A load is pending");
    check(exu_lsu.raddr_b == 32'h8000_2000, "HUM B request address mismatch");
    exu_lsu.rdata = 32'h1111_2222;
    exu_lsu.rdata_b = 32'haaaa_5555;
    exu_lsu.rready = 1'b1;
    exu_lsu.rready_b = 1'b1;
    #1;
    sample_load_broadcast();
    tick(1);
    exu_lsu.rready   = 1'b0;
    exu_lsu.rready_b = 1'b0;
`else
    complete_lsu_load(32'h1111_2222);
`endif
    expect_load_broadcast(32'h1111_2222, "first load");

`ifdef RAPT_LSU_HUM
    #1;
    sample_load_broadcast();
`endif
    tick(1);
`ifdef RAPT_LSU_HUM
    expect_load_broadcast(32'haaaa_5555, "simultaneous HUM load");
    tick(1);
    check(!exu_ioq_bcast.valid, "IOQ did not retire both completed loads");
`else
    wait_for_addr(32'h8000_2000);
    expect_pending_addr(32'h8000_2000);
`endif

    // A translated B probe can retry on a DTLB miss. Release its owner
    // before A completes and require the second load to replace A exactly once.
    reset = 1'b1;
    init_ioq_inputs(1'b1);
    sampled_load_bcast = 1'b0;
    tick(2);
    reset = 1'b0;
    tick(2);
    csr_bcast.dmmu_en = 1'b1;
    drive_load(32'hc000_1000, 5'd0, 6'd1);
    wait_for_addr(32'hc000_1000);
    check(exu_lsu.rcontext.mmu_en, "translated progress test requires an MMU request");
    drive_load(32'hc000_2000, 5'd1, 6'd2, 32'd4);
    repeat (8) begin
      expect_pending_addr(32'hc000_1000);
      if (exu_lsu.rvalid_b)
        check(exu_lsu.rcontext_b.mmu_en && exu_lsu.raddr_b == 32'hc000_2000,
              "translated B probe lost its context or address");
      tick(1);
    end
`ifdef RAPT_LSU_HUM
    check(exu_lsu.rvalid_b, "translated B probe missing");
    exu_lsu.rretry_b = 1;
    tick(1);
    exu_lsu.rretry_b = 0;
`endif
    complete_lsu_load(32'h1122_3344);
    expect_load_broadcast(32'h1122_3344, "first translated load");
    #1;
    expect_pending_addr(32'hc000_2000);
    complete_lsu_load(32'h5566_7788);
    expect_load_broadcast(32'h5566_7788, "second translated load");
    tick(2);
    check(!exu_ioq_bcast.valid, "translated loads completed more than once");

    expect_flush_drops_late_response();

    $display("PASS: IOQ pending-load lock and flush-kill xsim checks passed");
    $finish;
  end
endmodule

// ---- tb_ioq_plic_width ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_plic_width;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  initial begin
    for (int translated = 0; translated < 2; translated++)
    for (int width = 0; width < 4; width++) begin
      reset = 1;
      init_ioq_inputs(translated != 0);
      csr_bcast.dmmu_en = translated != 0;
      tick(3);
      reset = 0;
      tick(1);
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      case (width)
        0: dispatch[0].uop.execute.int_op.alu = `RAPT_SB_WSTRB;
        1: dispatch[0].uop.execute.int_op.alu = `RAPT_SH_WSTRB;
        2: dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
        3: begin
          dispatch[0].uop.execute.int_op.alu = XLEN == 64 ? `RAPT_SD_WSTRB : `RAPT_SW_WSTRB;
          dispatch[0].uop.execute.fp.valid = 1;
          dispatch[0].uop.execute.fp.op = `RAPT_FP_OP_FSD;
        end
      endcase
      dispatch[0].op1 = translated != 0 ? XLEN'('h40000000) : XLEN'('h0c000000);
      dispatch[0].op2 = 0;
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      if (translated != 0) begin
        // Translation follows the registered address stage; wait for the
        // request instead of assuming it appears one cycle after enqueue.
        for (int c = 0; c < 20 && !exu_l1d.mmu_en; c++) tick(1);
        #1;
        check(exu_l1d.mmu_en, "missing store translation request");
        exu_l1d.paddr = 'h0c000000;
        exu_l1d.ready = 1;
        tick(1);
        exu_l1d.ready = 0;
      end
      for (int c = 0; c < 20; c++) begin
        #1;
        if (width != 2)
          check(!(exu_ioq_bcast.valid && exu_ioq_bcast.wen), "unsupported width allocated SQ");
        if (exu_ioq_bcast.valid) break;
        tick(1);
      end
      check(exu_ioq_bcast.valid, "store failed to complete");
      if (width != 2) begin
        check(exu_ioq_bcast.trap && exu_ioq_bcast.cause == 7, "unsupported width did not fault");
        check(exu_ioq_bcast.tval == dispatch[0].op1, "width fault lost original VA");
        check(!exu_ioq_bcast.difftest_skip, "width fault skipped reference");
      end else check(!exu_ioq_bcast.trap && exu_ioq_bcast.wen, "supported word store rejected");
    end
    $display("PASS: IOQ PLIC original store width before SQ allocation XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_readonly_pma ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_readonly_pma;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  initial begin
    for (int region = 0; region < 2; region++)
    for (int kind = 0; kind < 3; kind++) begin
      reset = 1;
      init_ioq_inputs(0);
      tick(3);
      reset = 0;
      tick(1);
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.memory.load = kind == 1;
      dispatch[0].uop.execute.memory.atomic = kind == 1;
      dispatch[0].uop.execute.int_op.alu = kind == 0 ?
      `RAPT_ALU_SW__
      : kind == 1 ? `RAPT_ATO_ADD_ : {1'b0, `RAPT_CBO_ZERO_WALU};
      dispatch[0].uop.execute.int_op.word = 1;
      dispatch[0].op1 = region == 0 ? XLEN'('h20001000) : XLEN'('h30001000);
      dispatch[0].op2 = 1;
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      for (int c = 0; c < 20; c++) begin
        #1;
        check(!exu_lsu.rvalid, "readonly PMA allowed AMO read before write fault");
        check(!exu_ioq_bcast.wen, "readonly PMA allowed SQ allocation");
        if (exu_ioq_bcast.valid) break;
        tick(1);
      end
      check(exu_ioq_bcast.valid && exu_ioq_bcast.trap && exu_ioq_bcast.cause == 7,
            "readonly store/AMO/CBO.ZERO did not report store access fault");
      check(exu_ioq_bcast.tval == dispatch[0].op1, "readonly PMA fault lost original VA");
    end
    $display("PASS: Bare ROM/flash store, AMO and CBO.ZERO fault before read/SQ allocation");
    $finish;
  end
endmodule

// ---- tb_ioq_reservation_extent ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_reservation_extent;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  int cases = 0;
  bit success;
  initial begin
    for (int lrbytes = 4; lrbytes <= XLEN / 8; lrbytes += 4)
    for (int scbytes = 4; scbytes <= XLEN / 8; scbytes += 4)
    for (int different = 0; different < 3; different++)
    for (int flags = 0; flags < 4; flags++) begin
      reset = 1;
      init_ioq_inputs(0);
      tick(3);
      reset = 0;
      tick(1);
      exu_l1d.reservation = XLEN'('h80001000);
      exu_l1d.reservation_valid = 1;
      exu_l1d.reservation_size_m1 = 4'(lrbytes - 1);
      dispatch[0] = '0;
      dispatch[0].uop.inst = 32'h180022af | (32'(flags) << 25);
      dispatch[0].uop.execute.memory.aq = dispatch[0].uop.inst[26];
      dispatch[0].uop.execute.memory.rl = dispatch[0].uop.inst[25];
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.memory.atomic = 1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_ATO_SC__;
      dispatch[0].uop.execute.int_op.word = scbytes == 4;
      dispatch[0].op1 = XLEN'('h80001000) + XLEN'(different == 2 ? 64 : different * scbytes);
      dispatch[0].op2 = XLEN'('h55);
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
      success = (different == 2 ? 64 : different * scbytes) + scbytes <= lrbytes;
      check(exu_ioq_bcast.valid && !exu_ioq_bcast.trap, "SC completion missing");
      check(exu_ioq_bcast.result == XLEN'(!success), "SC byte coverage status wrong");
      check(sq_acquire == ((flags & 2) != 0), "SC aq metadata lost at completion");
      check(exu_ioq_bcast.wen == success, "SC outside reservation could allocate SQ");
      check(exu_l1d.reservation_clear, "SC must consume reservation for both outcomes");
      tick(1);
      check(!exu_ioq_bcast.valid, "SC completed twice");
      cases++;
    end
    $display("PASS: exact LR byte extent XLEN=%0d cases=%0d", XLEN, cases);
    $finish;
  end
endmodule

// ---- tb_ioq_sc_external ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_sc_external;
  localparam int XLEN = `RAPT_XLEN;
  logic sc_accept;
  `define TB_IOQ_WB_ACCEPT sc_accept
  `include "tb_ioq_harness.svh"
  `undef TB_IOQ_WB_ACCEPT
  logic [`RAPT_ROB_SIZE-1:0] owner_live, owner_executing;
  logic [$bits(exu_ioq_bcast.generation)-1:0] owner_generation[`RAPT_ROB_SIZE];
  logic [$bits(exu_ioq_bcast.prd)-1:0] owner_prd[`RAPT_ROB_SIZE];
  logic [$bits(exu_ioq_bcast.rd)-1:0] owner_rd[`RAPT_ROB_SIZE];
  logic identity_match, payload_match;
  rapt_completion_guard #(
      .Entries(`RAPT_ROB_SIZE),
      .IndexBits($bits(exu_ioq_bcast.dest)),
      .GenerationBits($bits(exu_ioq_bcast.generation)),
      .PhysBits($bits(exu_ioq_bcast.prd)),
      .ArchBits($bits(exu_ioq_bcast.rd)),
      .EnforcePayload(0)
  ) guard (
      .candidate_valid(exu_ioq_bcast.valid),
      .candidate_index(exu_ioq_bcast.dest),
      .candidate_generation(exu_ioq_bcast.generation),
      .candidate_prd(exu_ioq_bcast.prd),
      .candidate_rd(exu_ioq_bcast.rd),
      .live(owner_live),
      .executing(owner_executing),
      .owner_generation,
      .owner_prd,
      .owner_rd,
      .accept(sc_accept),
      .identity_match,
      .payload_match
  );
  initial begin
    owner_live = '1;
    owner_executing = '1;
    foreach (owner_generation[i]) begin
      owner_generation[i] = '0;
      owner_prd[i] = '0;
      owner_rd[i] = '0;
    end
    for (int invalidate = 0; invalidate < 2; invalidate++) begin
      reset = 1;
      init_ioq_inputs(0);
      tick(3);
      reset = 0;
      tick(1);
      exu_l1d.reservation = XLEN'('h80001000);
      exu_l1d.reservation_valid = 1;
      exu_l1d.reservation_blocked = 1;
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000000);

      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.memory.atomic = 1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_ATO_SC__;
      dispatch[0].uop.execute.int_op.word = 1;
      dispatch[0].op1 = XLEN'('h80001000);
      dispatch[0].op2 = XLEN'('h55);
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      repeat (5) begin
        check(!exu_ioq_bcast.valid && !sq_handoff_valid && !exu_l1d.reservation_clear,
              "SC completed or consumed reservation before notification drain");
        tick(1);
      end
      exu_l1d.reservation_valid   = (invalidate == 0);
      exu_l1d.reservation_blocked = 0;
      #1;
      for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
      check(exu_ioq_bcast.valid && !exu_ioq_bcast.trap, "SC did not resume");
      check(exu_ioq_bcast.result == XLEN'(invalidate), "SC status did not reflect invalidation");
      check(exu_ioq_bcast.wen == (invalidate == 0), "SC store allocation eligibility incorrect");
      check(exu_l1d.reservation_clear, "completed SC did not consume reservation");
      tick(1);
      check(!exu_ioq_bcast.valid, "SC completed twice");
    end
    // A notification can arrive after the decision is ready but before its
    // accepting edge. Neither a successful SC nor its reservation clear may
    // escape; the decision after draining must reflect the new valid state.
    for (int stalled = 0; stalled < 2; stalled++)
    for (int invalidate = 0; invalidate < 2; invalidate++) begin
      reset = 1;
      init_ioq_inputs(0);
      tick(3);
      reset = 0;
      tick(1);
      exu_l1d.reservation = XLEN'('h80001000);
      exu_l1d.reservation_valid = 1;
      dispatch[0] = '0;
      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.memory.atomic = 1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_ATO_SC__;
      dispatch[0].uop.execute.int_op.word = 1;
      dispatch[0].op1 = XLEN'('h80001000);
      dispatch[0].op2 = XLEN'('h55);
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
      check(exu_ioq_bcast.valid && exu_ioq_bcast.result == '0,
            "SC decision was not prepared before late notification");
      exu_l1d.reservation_blocked = 1;
      exu_l1d.reservation_valid = (invalidate == 0);
      exu_lsu.stq_ready = (stalled == 0);
      #1;
      check(!exu_ioq_bcast.valid && !sq_handoff_valid && !exu_l1d.reservation_clear,
            "late notification did not block SC side effects");
      if (stalled == 0)
        check(sq_forward_pending, "notification steered the prepared SC conflict hint");
      tick(1);

      check(!sq_forward_pending, "notification retained the stale SC conflict hint");
      exu_l1d.reservation_blocked = 0;
      #1;

      check(!exu_ioq_bcast.valid, "SC reused a decision from before notification drain");
      if (stalled != 0) begin
        repeat (3) begin
          tick(1);
          check(!exu_ioq_bcast.valid && !sq_handoff_valid && !exu_l1d.reservation_clear,
                "SC escaped SQ backpressure after notification drain");
        end
        exu_lsu.stq_ready = 1;
        #1;
      end
      for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
      check(exu_ioq_bcast.valid && exu_ioq_bcast.result == XLEN'(invalidate),
            "SC did not resample reservation after late notification");
      check(exu_ioq_bcast.wen == (invalidate == 0) && exu_l1d.reservation_clear,
            "SC side effects did not match resampled decision");
      tick(1);
      check(!exu_ioq_bcast.valid, "resampled SC completed twice");
    end
    for (int flushing = 0; flushing < 2; flushing++) begin
      for (int rejection = 0; rejection < 4; rejection++) begin
        reset = 1;
        init_ioq_inputs(0);
        tick(3);
        reset = 0;
        tick(1);
        owner_live = '1;
        owner_executing = '1;
        owner_generation[3] = '0;
        if (rejection == 1) owner_generation[3] = 1;
        if (rejection == 2) owner_live[3] = 0;
        if (rejection == 3) owner_executing[3] = 0;
        exu_l1d.reservation = XLEN'('h80001000);
        exu_l1d.reservation_valid = 1;
        exu_l1d.reservation_blocked = 0;
        dispatch[0] = '0;
        dispatch[0].uop.execute.memory.store = 1;
        dispatch[0].uop.execute.memory.atomic = 1;
        dispatch[0].uop.execute.int_op.alu = `RAPT_ATO_SC__;
        dispatch[0].uop.execute.int_op.word = 1;
        dispatch[0].op1 = XLEN'('h80001000);
        dispatch[0].op2 = XLEN'('h55);
        dispatch[0].dest = 3;
        cmu_bcast.rob_head = 3;
        disp.accept[0] = 1;
        tick(1);
        disp.accept[0] = 0;
        for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
        cmu_bcast.flush_pipe = (flushing != 0);
        #1;
        check(exu_ioq_bcast.valid == (flushing == 0), "flush did not kill SC candidate");

        check(sc_accept == (flushing == 0 && rejection == 0),
              "completion ownership or flush check incorrect");
        check(exu_l1d.reservation_clear == (flushing == 0 && rejection == 0),
              "rejected or flushed SC consumed reservation");
        tick(1);
        cmu_bcast.flush_pipe = 0;
        #1;
        check(!exu_ioq_bcast.valid, "accepted/stale/flushed candidate not removed");
      end
    end
    $display("PASS: SC notification and actual completion guard, XLEN=%0d cases=14", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_store_contract ----
// ---- tb_ioq_store_pbmt ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_store_pbmt #(
    parameter bit UnacceptedTraffic = 0
);
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  logic [XLEN-1:0] PageVA;
  localparam logic [XLEN-1:0] PagePA = 'h80000000;
  localparam logic [XLEN-1:0] NextPA = 'h81002000;

  // No translation response is accepted here. Give the SQ credit while
  // toggling unrelated PA/PBMT/fault payloads to expose premature publication.
  task automatic wait_with_unaccepted_addresses;
    logic saved_sq_ready;
    saved_sq_ready = exu_lsu.stq_ready;
    exu_lsu.stq_ready = 1'b1;
    for (int delay = 0; delay < 7; delay++) begin
      exu_l1d.ready = 1'b0;
      case (delay % 4)
        0: exu_l1d.paddr = XLEN'('h0f002000);
        1: exu_l1d.paddr = XLEN'('h80007000);
        2: exu_l1d.paddr = '1;
        default: exu_l1d.paddr = XLEN'('h02000001);
      endcase
      exu_l1d.pbmt = 2'(delay);
      exu_l1d.trap = 1'(delay);
      tick(1);
      check(exu_l1d.valid && exu_l1d.mmu_en, "unaccepted payload changed translation ownership");
      check(!exu_ioq_bcast.valid && !sq_handoff_valid,
            "unaccepted address or fault escaped to completion/SQ");
    end
    exu_lsu.stq_ready = saved_sq_ready;
    exu_l1d.trap = 1'b0;
  endtask

  task automatic run_store(input int offset, input int size, input int attr0, input int attr1,
                           input bit second_fault, input bit cancel_second,
                           input bit first_fault = 0);
    logic [XLEN-1:0] va, beatva, expected_pa;
    bit crosses;
    int beats;
    reset = 1;
    init_ioq_inputs(1);
    csr_bcast.dmmu_en = 1;
    tick(3);
    reset = 0;
    tick(1);
    va = PageVA + XLEN'(offset);
    crosses = offset + size > 4096;
    dispatch[0] = '0;
    dispatch[0].uop.pc = 'h20000000;

    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.int_op.alu = size == 1 ?
    `RAPT_SB_WSTRB
    : size == 2 ? `RAPT_SH_WSTRB : size == 4 ? `RAPT_SW_WSTRB : `RAPT_SD_WSTRB;
    if (XLEN == 32 && size == 8) begin
      dispatch[0].uop.execute.fp.valid = 1;
      dispatch[0].uop.execute.fp.op = `RAPT_FP_OP_FSD;
    end
    dispatch[0].op1  = va;
    dispatch[0].op2  = 'h12345678;
    dispatch[0].dest = 3;
    disp.accept[0]   = 1;
    tick(1);
    disp.accept[0] = 0;
    exu_lsu.stq_ready = 0;
    for (int c = 0; c < 20 && !exu_l1d.mmu_en; c++) tick(1);
    #1;
    check(exu_l1d.valid && exu_l1d.mmu_en && exu_l1d.vaddr == va, "missing first-page translation");
    check(exu_l1d.misaligned == ((offset % size) != 0), "original store alignment lost");
    if (UnacceptedTraffic) wait_with_unaccepted_addresses();
    else tick(3);
    check(!exu_ioq_bcast.valid, "store completed before translation");
    exu_l1d.paddr = PagePA + XLEN'(offset);
    exu_l1d.pbmt  = 2'(attr0);
    exu_l1d.trap  = first_fault;
    exu_l1d.cause = `RAPT_CAUSE_STORE_PAGE_FAULT;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    exu_l1d.trap  = 0;
    if (first_fault) check(!exu_l1d.mmu_en, "first-page fault issued a second request");
    if (crosses && !first_fault) begin
      check(exu_l1d.mmu_en && exu_l1d.vaddr == PageVA + 4096, "missing second-page translation");
      check(exu_l1d.misaligned == ((offset % size) != 0), "second page lost original alignment");
      if (UnacceptedTraffic) wait_with_unaccepted_addresses();
      else tick(3);
      check(!exu_ioq_bcast.valid, "store escaped before second-page check");
      if (cancel_second) begin
        cmu_bcast.flush_pipe = 1;
        tick(1);
        cmu_bcast.flush_pipe = 0;
      end
      exu_l1d.paddr = NextPA;
      exu_l1d.pbmt  = 2'(attr1);
      exu_l1d.trap  = second_fault;
      exu_l1d.cause = `RAPT_CAUSE_STORE_PAGE_FAULT;
      exu_l1d.ready = 1;
      tick(1);
      exu_l1d.ready = 0;
      exu_l1d.trap  = 0;
    end
    // Subsequent unrelated translation traffic cannot replace resident attrs.
    exu_l1d.paddr = '1;
    exu_l1d.pbmt  = 3;
    tick(3);
    exu_lsu.stq_ready = 1;
    #1;
    if (cancel_second) begin
      check(!exu_ioq_bcast.valid, "cancelled translation produced completion");
    end else begin
      check(exu_ioq_bcast.valid && exu_ioq_bcast.trap == (second_fault || first_fault),
            "wrong completion after translation");
      if (first_fault) check(exu_ioq_bcast.tval == va, "first-page fault lost original VA");
      if (second_fault) check(exu_ioq_bcast.tval == PageVA + 4096, "second-page fault lost its VA");
      if (!second_fault && !first_fault) begin
        check(exu_ioq_bcast.sq_waddr == PagePA + XLEN'(offset), "first PA changed");
        beats = ((offset % (XLEN / 8)) + size + XLEN / 8 - 1) / (XLEN / 8);
        for (int beat = 0; beat < beats; beat++) begin
          beatva = (va & ~XLEN'(XLEN / 8 - 1)) + XLEN'(beat * (XLEN / 8));
          expected_pa = (beatva[XLEN-1:12] == va[XLEN-1:12] ? PagePA : NextPA)
                        + XLEN'(beatva[11:0]);
          if (beat == 1) check(sq_waddr_hi == expected_pa, "middle-beat PA wrong");
          if (beat == 2) check(sq_waddr_third == expected_pa, "third-beat PA wrong");
          check(sq_wpbmt[beat] == 2'(beatva[XLEN-1:12] == va[XLEN-1:12] ? attr0 : attr1),
                "beat PBMT selected the wrong page or live response");
        end
      end
    end
    tick(1);
  endtask
  initial begin
    PageVA = XLEN'('h40000000);
    for (int size = 1; size <= 8; size *= 2)
    for (int offset = 4088; offset < 4096; offset++)
    for (int a = 0; a < 3; a++) for (int b = 0; b < 3; b++) run_store(offset, size, a, b, 0, 0);
    run_store(4095, 8, 1, 2, 1, 0);
    run_store(4095, 8, 2, 1, 0, 1);
    // Exercise second-page wrap and first-response faults with the same
    // immediate-next-cycle request checks used above.
    for (int page = 0; page < 2; page++) begin
      PageVA = page == 0 ? XLEN'('h60000000) : ~XLEN'(4095);
      for (int size = 1; size <= 8; size *= 2)
      for (int offset = 4088; offset < 4096; offset++) begin
        run_store(offset, size, 0, 1, 0, 0, 0);
        run_store(offset, size, 0, 1, 0, 0, 1);
      end
      run_store(4095, 8, 1, 2, 1, 0, 0);
      run_store(4095, 8, 1, 2, 0, 1, 0);
    end
    if (UnacceptedTraffic)
      $display("PASS: unaccepted IOQ PA/PBMT/fault traffic, SQ credit, pages and cancellation");
    else $display("PASS: IOQ per-beat PA/PBMT, noncontiguous pages, delay, fault and cancellation");
    $finish;
  end
endmodule

// Preserve the directed entry point while sharing all translation checks.

// ---- tb_ioq_store_stage ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_store_stage;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  wire payload_accept = disp.accept[0];
  wire [XLEN-1:0] payload_op1 = dispatch[0].op1;
  wire [XLEN-1:0] payload_stable_op1 = dispatch[0].stable_op1;
  wire payload_stable_op1_valid = dispatch[0].stable_op1_valid;
  string store_trace;
  initial
    if ($value$plusargs("IOQ_STORE_TRACE=%s", store_trace)) begin
      $dumpfile(store_trace);
      $dumpvars(0, tb_ioq_store_stage);
    end
  `include "tb_ioq_store_tasks.svh"
  task automatic translated_store_stream;
    localparam logic [XLEN-1:0] Va = XLEN'('h40001000);
    localparam logic [XLEN-1:0] Pa = XLEN'('h80003000);
    boot();
    csr_bcast.dmmu_en = 1;
    enqueue(Va, 0, 0, 0);
    check(exu_l1d.mmu_en, "cold store skipped translation");
    exu_l1d.paddr = Pa;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    tick(1);
    check(dut.head_store_check_valid_q, "translated head waited for the bare PMP checker");
    for (int i = 1; i < 4; i++) enqueue(Va + XLEN'(4 * i), i, i, 0);
    tick(2);
    for (int i = 1; i < 4; i++) begin
      check(dut.store_prechecked[i] && !dut.ioq_mmu_en[i], "warm writable store missed precheck");
    end
    exu_lsu.stq_ready = 1;
    for (int i = 0; i < 4; i++) begin
      #1;
      if (i > 0) check(!exu_l1d.valid, "prechecked store still owns L1D");
      check(
          sq_handoff_valid && exu_ioq_bcast.sq_waddr == Pa + XLEN'(4 * i)
            && sq_wpbmt[0] == 0 && !exu_l1d.mmu_en,
          "warm stream lost a handoff cycle");
      tick(1);
    end
    // An older cold store holds the head. Deny a second store in the warm
    // page after its descriptor is selected, before its permission edge.
    enqueue(Va + XLEN'(4096), 4, 0, 0);
    enqueue(Va + XLEN'(32), 5, 0, 0);
    tick(1);
    check(dut.store_check_selected && dut.pending_mmu_utlb_q, "missing warm PMP descriptor");
    pmp_state.pmp_cfg_l[0] = 1;
    pmp_state.pmp_cfg_r[0] = 1;
    pmp_state.pmp_mode_napot[0] = 1;
    pmp_state.pmp_raw_addr[0] = (`RAPT_PADDR_BITS - 2)'((Pa + XLEN'(32)) >> 2);
    pmp_state.pmp_napot_mask[0] = '0;
    #1;
    check(!dut.store_utlb_pmp_ok, "physical PMP deny ignored");
    tick(1);
    check(!dut.store_prechecked[dut.ioq_head_plus1] && dut.ioq_mmu_en[dut.ioq_head_plus1],
          "denied descriptor suppressed precise translation");
    cmu_bcast.sfence_valid = 1;
    tick(1);
    cmu_bcast.sfence_valid = 0;
    check(dut.g_store_utlb.utlb_valid_q == 0, "sfence retained store translations");
    exu_l1d.paddr = Pa + XLEN'(4096);
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    expect_store(Pa + XLEN'(4096), 4, 0);
    check(exu_l1d.valid && exu_l1d.mmu_en && exu_l1d.vaddr == Va + XLEN'(32),
          "denied store did not retry its own virtual address at the head");
    exu_l1d.trap = 1;
    exu_l1d.cause = `RAPT_CAUSE_STORE_ACC_FAULT;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    exu_l1d.trap = 0;
    tick(1);
    check(
        exu_ioq_bcast.valid && exu_ioq_bcast.trap && !sq_handoff_valid
          && exu_ioq_bcast.tval == Va + XLEN'(32)
          && exu_ioq_bcast.cause == `RAPT_CAUSE_STORE_ACC_FAULT,
        "fallback lost the precise access fault");
  endtask

  task automatic refill_page(input logic [XLEN-1:0] va, pa, input logic [1:0] pbmt);
    // An empty queue makes the store a cold-path head, including duplicate refills.
    enqueue(va, 0, 0, 0);
    check(exu_l1d.valid && exu_l1d.mmu_en, "expected a head translation");
    exu_l1d.ready = 1;
    exu_l1d.paddr = pa;
    exu_l1d.pbmt = pbmt;
    tick(1);
    exu_l1d.ready = 0;
    expect_store(pa, 0, 0);
  endtask

  task automatic translation_cache_ownership;
    localparam logic [XLEN-1:0] Va = XLEN'('h40000000);
    localparam logic [XLEN-1:0] Pa = XLEN'('h80006000);
    boot();
    csr_bcast.dmmu_en = 1;
    exu_lsu.stq_ready = 1;
    for (int i = 0; i < 4; i++) refill_page(Va + XLEN'(4096 * i), Pa + XLEN'(4096 * i), 0);
    check(&dut.g_store_utlb.utlb_valid_q, "four translations did not occupy four ways");
    refill_page(Va, Pa + 4096, 0);
    check(dut.g_store_utlb.utlb_rr_q == 0, "duplicate consumed a replacement way");
    refill_page(Va + 16384, Pa, 0);
    check(dut.g_store_utlb.utlb_rr_q == 1, "replacement did not advance");
    csr_bcast.satp_ppn += 1'b1;
    tick(1);
    check(dut.g_store_utlb.utlb_valid_q == 0, "new root retained old PPNs");
    refill_page(Va, Pa, 0);
    csr_bcast.satp_asid += 1'b1;
    refill_page(Va, Pa + 4096, 0);
    check($countones(dut.g_store_utlb.utlb_valid_q) == 2, "distinct ASIDs shared a way");
    cmu_bcast.fence_time = 1;
    tick(1);
    cmu_bcast.fence_time = 0;
    check(dut.g_store_utlb.utlb_valid_q == 0, "fence retained store translations");
    refill_page(Va, Pa, 1);
    check(dut.g_store_utlb.utlb_valid_q == 0, "non-default PBMT populated a way");
`ifdef RAPT_H_EXTENSION
    csr_bcast.eff_data_guest = 1;
    refill_page(Va, Pa, 0);
    check(dut.g_store_utlb.utlb_valid_q == 0, "guest translation populated a host way");
    csr_bcast.eff_data_guest = 0;
    refill_page(Va, Pa, 0);
    csr_bcast.hgatp_flush = 1;
    tick(1);
    check(dut.g_store_utlb.utlb_valid_q == 0, "HGATP flush retained store translations");
    csr_bcast.hgatp_flush = 0;
`endif
  endtask

  initial begin
    translation_cache_ownership();
    translated_store_stream();
    boot();
    enqueue(XLEN'('h20000000), 3, 2, 7);
    check(!dut.head_store_check_valid_q, "unready dispatch entered store precheck");
    repeat (3) begin
      check(!exu_ioq_bcast.valid && !exu_ioq_bcast.wen && !exu_l1d.valid,
            "unready address escaped into a store stage");
      tick(1);
    end
    exu_rou = '0;
    exu_rou.valid = 1;
    exu_rou.prd = 7;
    exu_rou.result = XLEN'('h80001000);
    tick(1);
    exu_rou.valid = 0;
    tick(3);
    enqueue(XLEN'('h80002000), 4, 5, 0);
    tick(2);
    check(!exu_ioq_bcast.valid, "SQ backpressure did not retain the head");
    exu_lsu.stq_ready = 1;
    #1;
    expect_store(XLEN'('h80001000), 3, 2);
    // The previous head may precheck the new head on its completion edge.
    // If it does, the registered check must belong to the new address.
    if (exu_ioq_bcast.valid)
      check(dut.head_store_check_valid_q && dut.head_store_check_tval_q == XLEN'('h80002000),
            "new head reused previous permission state");
    expect_store(XLEN'('h80002000), 4, 5);
    for (int stage = 0; stage < 3; stage++) begin
      boot();
      enqueue(XLEN'('h20001000), 3, 2, 0);
      tick(stage);
      cmu_bcast.flush_pipe = 1;
      exu_l1d.ready = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      exu_l1d.ready = 0;
      exu_lsu.stq_ready = 1;
      repeat (3) begin
        check(!exu_ioq_bcast.valid && !exu_l1d.valid,
              "flushed store stage produced a stale request/completion");
        tick(1);
      end
      enqueue(XLEN'('h80003000), 3, 6, 0);
      expect_store(XLEN'('h80003000), 3, 6);
    end
    // Stable and freshly bypassed ROU sources both stop at the IOQ address
    // register.  Permission checking starts only after allocation owns it.
    for (int stable_source = 0; stable_source < 2; stable_source++) begin
      boot();
      dispatch[0] = '0;
      dispatch[0].uop.pc = XLEN'('h80000040);
      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
      dispatch[0].op1 = XLEN'('h80004000);
      dispatch[0].stable_op1 = XLEN'('h80004000);
      dispatch[0].stable_op1_valid = 1'(stable_source);
      dispatch[0].pr1 = '0;
      dispatch[0].pr2 = '0;
      dispatch[0].dest = 5;
      #1;
      check(!dut.head_store_check_valid_q, "store was checked before address allocation");
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      #1;
      check(!dut.head_store_check_valid_q,
            "dispatch-to-PMP path crossed the address-register boundary");
      tick(2);
      check(dut.head_store_check_valid_q && dut.head_store_check_tval_q == XLEN'('h80004000),
            "registered address did not reach the resident store checker");
    end
    // The resident checker retains CBO management's R-or-W PMP policy.
    for (int cmo_mgmt = 0; cmo_mgmt < 2; cmo_mgmt++) begin
      boot();
      pmp_state.pmp_mode_off[0] = 0;
      pmp_state.pmp_mode_na4[0] = `RAPT_PMP_GRANULARITY_LOG2 == 2;
      pmp_state.pmp_mode_napot[0] = `RAPT_PMP_GRANULARITY_LOG2 != 2;
      pmp_state.pmp_napot_mask[0] = (`RAPT_PADDR_BITS - 2)'(
          (1 << (`RAPT_PMP_GRANULARITY_LOG2 - 2)) - 1);
      pmp_state.pmp_raw_addr[0] = 'h20001000;
      pmp_state.pmp_cfg_l[0] = 1'b1;
      pmp_state.pmp_cfg_r[0] = 1'b1;
      dispatch[0] = '0;
      dispatch[0].uop.execute.memory.store = 1'b1;
      dispatch[0].uop.execute.int_op.alu = cmo_mgmt ? `RAPT_CBO_MGMT_WALU : `RAPT_SW_WSTRB;
      dispatch[0].op1 = XLEN'('h80004000);
      dispatch[0].stable_op1 = XLEN'('h80004000);
      dispatch[0].stable_op1_valid = 1'b1;
      disp.accept[0] = 1'b1;
      tick(1);
      disp.accept[0] = 1'b0;
      #1;
      check(!dut.head_store_check_valid_q, "CBO permission result bypassed the address register");
      tick(2);
      check(dut.head_store_check_valid_q && dut.head_store_check_fault_q == !cmo_mgmt,
            "resident store checker changed CBO PMP policy");
    end
    // Credit is an owned-entry count, not a combinational view of the head
    // completion.  Releasing one full-queue entry publishes exactly one
    // credit on the following cycle; flush restores every credit.
    boot();
    for (int e = 0; e < $bits(dut.ioq_valid); e++) begin
      check(disp.ready[0], "IOQ lost a credit before reaching capacity");
      enqueue(XLEN'('h80005000) + XLEN'(e * 4), e + 1, e + 1, 0);
    end
    check(!disp.ready[0] && !disp.ready[1] && dut.ioq_free_q == 0,
          "full IOQ advertised a stale dispatch credit");
    exu_lsu.stq_ready = 1;
    #1;
    check(exu_ioq_bcast.valid && !disp.ready[0],
          "head completion leaked into same-cycle dispatch ready");
    tick(1);
    check(disp.ready[0] && !disp.ready[1] && dut.ioq_free_q == 1,
          "retired head did not publish exactly one registered credit");
    cmu_bcast.flush_pipe = 1;
    tick(1);
    cmu_bcast.flush_pipe = 0;
    #1;
    check(int'(dut.ioq_free_q) == $bits(dut.ioq_valid) && disp.ready[0] && disp.ready[1],
          "flush did not restore dispatch credit ownership");
    // An address-ready ordinary store can cache permission independently
    // of its data. Neither current CDB data nor the older load response may
    // change the selected address, and no store effect precedes data capture.
    boot();
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1'b1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].op1 = XLEN'('h80006000);
    disp.accept[0] = 1'b1;
    tick(1);
    disp.accept[0] = 1'b0;
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.store = 1'b1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
    dispatch[0].op1 = XLEN'('h80007000);
    dispatch[0].pr2 = $bits(dispatch[0].pr2)'(7);
    disp.accept[0] = 1'b1;
    tick(1);
    disp.accept[0] = 1'b0;
    #1;
    check(!dut.store_check_selected, "background check bypassed its descriptor register");
    tick(1);
    check(dut.store_check_selected && dut.store_check_idx == dut.ioq_head + 1'b1,
          "address-ready successor was not selected for precheck");
    check(dut.store_check_vaddr == XLEN'('h80007000), "wrong precheck address");
    exu_rou.valid = 1'b1;
    exu_rou.prd = $bits(exu_rou.prd)'(7);
    exu_rou.result = XLEN'('h1234);
    #1;
    check(dut.store_check_vaddr == XLEN'('h80007000),
          "same-cycle store-data wake changed permission address");
    exu_rou.valid = 1'b0;
    tick(1);
    check(dut.store_prechecked[dut.ioq_head+1'b1], "precheck did not retain owner");
    exu_lsu.rready = 1'b1;
    tick(1);
    exu_lsu.rready = 1'b0;
    #1;
    check(dut.head_store_check_valid_q && !exu_ioq_bcast.valid && !sq_handoff_valid,
          "permission-ready store escaped while data was unavailable");
    exu_rou.valid = 1'b1;
    exu_rou.prd = $bits(exu_rou.prd)'(7);
    exu_rou.result = XLEN'('h1234);
    #1;
    check(!exu_ioq_bcast.valid && !sq_handoff_valid,
          "store-data CDB bypass crossed the registered handoff boundary");
    exu_lsu.stq_ready = 1'b1;
    tick(1);
    exu_rou.valid = 1'b0;
    #1;
    check(
        exu_ioq_bcast.valid && sq_handoff_valid && !exu_ioq_bcast.trap
        && exu_ioq_bcast.sq_waddr == XLEN'('h80007000)
        && exu_ioq_bcast.sq_wdata == XLEN'('h1234),
        "prechecked store lost registered data or address ownership");
    // A floating-point store waits for its renamed producer even when its
    // address permission and SQ are ready. Capture all 64 bits in either XLEN.
    boot();
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.store = 1'b1;
    dispatch[0].uop.execute.int_op.alu = XLEN == 64 ? `RAPT_SD_WSTRB : `RAPT_SW_WSTRB;
    dispatch[0].uop.execute.fp.valid = 1'b1;
    dispatch[0].uop.execute.fp.op = `RAPT_FP_OP_FSD;
    dispatch[0].fp_tag[1] = 8;
    dispatch[0].op1 = XLEN'('h80008000);
    dispatch[0].stable_op1 = dispatch[0].op1;
    dispatch[0].stable_op1_valid = 1'b1;
    dispatch[0].dest = 3;
    disp.accept[0] = 1'b1;
    tick(1);
    disp.accept[0] = 1'b0;
    exu_lsu.stq_ready = 1'b1;
    tick(4);
    check(!exu_ioq_bcast.valid && !sq_handoff_valid,
          "FP store escaped before its renamed producer completed");
    exu_rou = '0;
    exu_rou.valid = 1;
    exu_rou.fp_wen = 1;
    exu_rou.dest = 7;
    exu_rou.fp_result = 64'h1234_5678_9abc_def0;
    tick(1);
    exu_rou.valid = 0;
    #1;
    check(
        exu_ioq_bcast.valid && sq_handoff_valid
        && exu_ioq_bcast.sq_wdata64 == 64'h1234_5678_9abc_def0,
        "FP store did not capture its renamed producer's 64-bit result");
    expect_store(XLEN'('h80008000), 3, 0);
    $display("PASS: IOQ store stages preserve wakeup, identity, backpressure and flush ownership");
    $finish;
  end
endmodule

// ---- tb_ioq_zero_pma ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_zero_pma;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  initial begin
    for (int translated = 0; translated < 2; translated++)
    for (int offset = 0; offset < 2; offset++)
    for (int attr = 0; attr < 3; attr++)
    for (int ram = 0; ram < 2; ram++) begin
      reset = 1;
      init_ioq_inputs(0);
      csr_bcast.dmmu_en = 1'(translated);
      tick(3);
      reset = 0;
      tick(1);
      dispatch[0] = '0;
      dispatch[0].uop.pc = 'h80000000;

      dispatch[0].uop.execute.memory.store = 1;
      dispatch[0].uop.execute.memory.load = 0;
      dispatch[0].uop.execute.memory.atomic = 0;
      dispatch[0].uop.execute.int_op.alu = {1'b0, `RAPT_CBO_ZERO_WALU};
      dispatch[0].uop.execute.int_op.word = 1;
      dispatch[0].op1 = translated ? XLEN'('h40000000)
          : (ram ? XLEN'('h8fffffc0) : XLEN'('h02000000));
      dispatch[0].op1 += XLEN'(offset * 63);
      dispatch[0].op2 = 1;
      dispatch[0].dest = 3;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      tick(1);
      disp.accept[0] = 0;
      if (translated) begin
        repeat (3) begin
          check(!exu_lsu.rvalid, "CBO.ZERO issued a read before translation");
          tick(1);
        end
        exu_l1d.paddr = (ram ? XLEN'('h8fffffc0) : XLEN'('h02000000)) + XLEN'(offset * 63);
        exu_l1d.pbmt  = 2'(attr);
        exu_l1d.ready = 1;
        tick(1);
        exu_l1d.ready = 0;
      end
      for (int c = 0; c < 20; c++) begin
        #1;
        check(!exu_lsu.rvalid, "CBO.ZERO issued a read");
        if (!ram)
          check(!(exu_ioq_bcast.valid && exu_ioq_bcast.wen), "unsupported CBO.ZERO allocated SQ");
        if (exu_ioq_bcast.valid) break;
        tick(1);
      end
      check(
          exu_ioq_bcast.valid && exu_ioq_bcast.trap==!ram
            && (ram ? exu_ioq_bcast.wen : exu_ioq_bcast.cause==7),
          "CBO.ZERO physical capability decision is wrong");
      check(exu_ioq_bcast.tval == dispatch[0].op1, "CBO.ZERO PMA lost operand VA");
      check(!exu_ioq_bcast.difftest_skip, "fault without device access must not skip reference");
    end
    $display(
        "PASS: CBO.ZERO device denial and last RAM block acceptance, Bare/translated PBMT 0/1/2");
    $finish;
  end
endmodule

// Address preparation must not consume stale data on wakeup or slot reuse.

// ---- tb_ioq_store_translation_snapshot ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_store_translation_snapshot;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  task automatic enqueue(input logic [XLEN-1:0] va, input int owner);
    dispatch[0] = '0;
    dispatch[0].uop.pc = 'h20000000;
    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
    dispatch[0].op1 = va;
    dispatch[0].stable_op1 = va;
    dispatch[0].stable_op1_valid = 1;
    dispatch[0].op2 = 'h12345678;
    dispatch[0].dest = $bits(dispatch[0].dest)'(owner);
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
  endtask
  task automatic finish_store(input logic [XLEN-1:0] va, input int owner);
    for (int c = 0; c < 20 && !exu_l1d.mmu_en; c++) tick(1);
    check(exu_l1d.mmu_en && exu_l1d.vaddr == va, "new head has stale first-page address");
    exu_l1d.ready = 1;
    exu_l1d.paddr = XLEN'('h80001fff);
    tick(1);
    exu_l1d.ready = 0;
    check(exu_l1d.mmu_en && exu_l1d.vaddr == (va + XLEN'(1)),
          "new head has stale or delayed second-page address");
    repeat (3) begin
      tick(1);
      check(exu_l1d.mmu_en && exu_l1d.vaddr == (va + XLEN'(1)), "second-page address did not hold");
      check(!exu_ioq_bcast.valid, "pending head completed early");
    end
    exu_l1d.ready = 1;
    exu_l1d.paddr = XLEN'('h81002000);
    tick(1);
    exu_l1d.ready = 0;
    tick(2);
    exu_lsu.stq_ready = 1;
    #1;
    for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
    check(exu_ioq_bcast.valid && !exu_ioq_bcast.trap && int'(exu_ioq_bcast.dest) == owner,
          "wrong completion after shared-snapshot owner changed");
    check(exu_ioq_bcast.sq_waddr == XLEN'('h80001fff), "wrong first physical address");
    tick(1);
    exu_lsu.stq_ready = 0;
  endtask
  initial begin
    reset = 1;
    init_ioq_inputs(1);
    csr_bcast.dmmu_en = 1;
    tick(3);
    reset = 0;
    tick(1);
    exu_lsu.stq_ready = 0;
    enqueue(XLEN'('h40000fff), 3);
    enqueue(XLEN'('h60004fff), 4);
    finish_store(XLEN'('h40000fff), 3);
    finish_store(XLEN'('h60004fff), 4);
    // Wrap the virtual address while changing head ownership without reset.
    enqueue('1, 5);
    enqueue(XLEN'('h50002fff), 6);
    finish_store('1, 5);
    finish_store(XLEN'('h50002fff), 6);
    // Flush an outstanding second request, then reuse the emptied queue.
    enqueue(XLEN'('h40000fff), 7);
    for (int c = 0; c < 20 && !exu_l1d.mmu_en; c++) tick(1);
    exu_l1d.ready = 1;
    exu_l1d.paddr = XLEN'('h80001fff);
    tick(1);
    exu_l1d.ready = 0;
    check(exu_l1d.mmu_en && exu_l1d.vaddr == XLEN'('h40001000), "missing pre-flush second request");
    cmu_bcast.flush_pipe = 1;
    tick(1);
    cmu_bcast.flush_pipe = 0;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    check(!exu_l1d.valid && !exu_ioq_bcast.valid, "late response resurrected flushed owner");
    enqueue(XLEN'('h70008fff), 8);
    finish_store(XLEN'('h70008fff), 8);
    $display("PASS: queued cross-page owners, wrap, flush, late response and reuse without reset");
    $finish;
  end
endmodule

`include "rapt.svh"
`include "rapt_if.svh"

// AMO completion must retain the captured old value while the response bus
// changes and the SQ is backpressured. Flush discards that owner and payload.

`include "rapt.svh"
`include "rapt_if.svh"

`include "rapt.svh"
`include "rapt_if.svh"
