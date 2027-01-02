`include "rapt.svh"
`include "rapt_if.svh"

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
  task automatic wait_request(input logic [XLEN-1:0] addr, input bit ordered);
    for (int c = 0; c < 12; c++) begin
      #1;
      if (exu_lsu.rvalid) begin
        check(exu_lsu.raddr == addr && exu_lsu.ordered == ordered, "wrong load owner or permit");
        return;
      end
      tick(1);
    end
    fail("retired-frontier load did not issue");
  endtask
  task automatic retry_uncached(input logic [XLEN-1:0] addr);
    wait_request(addr, 0);
    exu_lsu.rretry = 1;
    check(!exu_ioq_bcast.valid, "PBMT retry completed an unordered load");
    tick(1);
    exu_lsu.rretry = 0;
    tick(5);
    check(!exu_lsu.rvalid && !exu_lsu.rvalid_b, "uncached load retried before ROB head");
  endtask
  task automatic complete_read;
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
    exu_lsu.rretry_b = 0;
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
    // Translation can probe before retirement. L1D returns retry when the
    // resolved page is uncached and this IOQ owner lacks the ordering permit.
    retry_uncached('h40000000);
    cmu_bcast.rob_head = 3;
    wait_request('h40000000, 1);
    enqueue_load(4, 'h40000100, 0);
    tick(5);
    check(exu_lsu.rvalid && exu_lsu.ordered && exu_lsu.raddr == XLEN'('h40000000),
          "younger probe displaced the older ordered request");
    if (exu_lsu.rvalid_b) begin
      check(exu_lsu.raddr_b == XLEN'('h40000100) && !dut.ioq_complete[dut.b_req_idx_q],
            "secondary probe completed an uncached load");
    end
    exu_lsu.rretry_b = exu_lsu.rvalid_b;
    complete_read();
    retry_uncached('h40000100);
    cmu_bcast.rob_head = 4;
    wait_request('h40000100, 1);
    complete_read();
    // An LR sets the reservation when it reads. It must not even probe before
    // it is the oldest instruction.
    enqueue_load(5, 'h40000200, 1);
    repeat (12) begin
      tick(1);
      check(!exu_lsu.rvalid, "LR issued before the ROB head");
    end
    cmu_bcast.rob_head = 5;
    wait_request('h40000200, 1);
    complete_read();
    $display("PASS: translated PBMTE retries and atomics require their ROB-head permit");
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
    // The page offsets differ as both pages may be the same physical one.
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
    drive_load(32'hc000_2040, 5'd1, 6'd2, 32'd4);
    repeat (8) begin
      expect_pending_addr(32'hc000_1000);
      if (exu_lsu.rvalid_b)
        check(exu_lsu.rcontext_b.mmu_en && exu_lsu.raddr_b == 32'hc000_2040,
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
    expect_pending_addr(32'hc000_2040);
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
  // ---- inlined from tb_ioq_store_tasks.svh ----
  // Shared module-local tasks. Intentionally no include guard.
  task automatic boot;
    reset = 1;
    init_ioq_inputs(0);
    tick(3);
    reset = 0;
    tick(1);
    exu_lsu.stq_ready = 0;
  endtask
  task automatic enqueue(input logic [XLEN-1:0] addr, input int dest, input int generation,
                         input int dependency);
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000000) + XLEN'(dest * 4);
    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_SW_WSTRB;
    dispatch[0].op1 = addr;
    dispatch[0].stable_op1 = addr;
    dispatch[0].stable_op1_valid = (dependency == 0);
    dispatch[0].op2 = XLEN'('h1234);
    dispatch[0].pr1 = $bits(dispatch[0].pr1)'(dependency);
    dispatch[0].dest = $bits(dispatch[0].dest)'(dest);
    dispatch[0].generation = $bits(dispatch[0].generation)'(generation);
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
  endtask
  task automatic expect_store(input logic [XLEN-1:0] addr, input int dest, input int generation);
    for (int c = 0; c < 20 && !exu_ioq_bcast.valid; c++) tick(1);
    check(exu_ioq_bcast.valid && !exu_ioq_bcast.trap && exu_ioq_bcast.wen,
          "captured store failed to complete");
    check(exu_ioq_bcast.sq_waddr == addr, "store address belongs to another head");
    check(int'(exu_ioq_bcast.dest) == dest && int'(exu_ioq_bcast.generation) == generation,
          "store completion lost slot/generation identity");
    tick(1);
  endtask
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
    check(dut.u_store_precheck.g_store_utlb.utlb_valid_q == 0,
          "sfence retained store translations");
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

  task automatic translation_tag_alias;
    localparam logic [XLEN-1:0] Va = XLEN'('h40001000);
    localparam logic [XLEN-1:0] Pa = XLEN'('h80003000);
    localparam logic [XLEN-1:0] AliasVa = Va + XLEN'('h01000000);
    localparam logic [XLEN-1:0] AliasPa = Pa + XLEN'('h00200000);
    boot();
    csr_bcast.dmmu_en = 1;
    enqueue(Va, 0, 0, 0);
    exu_l1d.paddr = Pa;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    enqueue(AliasVa, 1, 0, 0);
    enqueue(Va + XLEN'(4), 2, 0, 0);
    tick(6);
    check(!dut.store_prechecked[1] && dut.ioq_mmu_en[1], "low VPN alias accepted a stale PPN");
    check(dut.store_prechecked[2] && !dut.ioq_mmu_en[2], "false tag match starved a warm store");
    exu_lsu.stq_ready = 1;
    #1;
    expect_store(Pa, 0, 0);
    check(exu_l1d.mmu_en && exu_l1d.vaddr == AliasVa, "tag alias lost head translation");
    exu_l1d.paddr = AliasPa;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    expect_store(AliasPa, 1, 0);
    expect_store(Pa + XLEN'(4), 2, 0);
  endtask

  task automatic translation_cache_ownership;
    localparam logic [XLEN-1:0] Va = XLEN'('h40000000);
    localparam logic [XLEN-1:0] Pa = XLEN'('h80006000);
    boot();
    csr_bcast.dmmu_en = 1;
    exu_lsu.stq_ready = 1;
    for (int i = 0; i < 4; i++) refill_page(Va + XLEN'(4096 * i), Pa + XLEN'(4096 * i), 0);
    check(&dut.u_store_precheck.g_store_utlb.utlb_valid_q,
          "four translations did not occupy four ways");
    refill_page(Va, Pa + 4096, 0);
    check(dut.u_store_precheck.g_store_utlb.utlb_rr_q == 0, "duplicate consumed a replacement way");
    refill_page(Va + 16384, Pa, 0);
    check(dut.u_store_precheck.g_store_utlb.utlb_rr_q == 1, "replacement did not advance");
    csr_bcast.satp_ppn += 1'b1;
    tick(1);
    check(dut.u_store_precheck.g_store_utlb.utlb_valid_q == 0, "new root retained old PPNs");
    refill_page(Va, Pa, 0);
    csr_bcast.satp_asid += 1'b1;
    refill_page(Va, Pa + 4096, 0);
    check($countones(dut.u_store_precheck.g_store_utlb.utlb_valid_q) == 2,
          "distinct ASIDs shared a way");
    // Drive the fence's invalidation broadcast as the production CMU does.
    cmu_bcast.fence_time = 1;
    cmu_bcast.mem_context_invalidate = 1;
    tick(1);
    cmu_bcast.fence_time = 0;
    cmu_bcast.mem_context_invalidate = 0;
    check(dut.u_store_precheck.g_store_utlb.utlb_valid_q == 0, "fence retained store translations");
    refill_page(Va, Pa, 1);
    check(dut.u_store_precheck.g_store_utlb.utlb_valid_q == 0, "non-default PBMT populated a way");
`ifdef RAPT_H_EXTENSION
    csr_bcast.eff_data_guest = 1;
    refill_page(Va, Pa, 0);
    check(dut.u_store_precheck.g_store_utlb.utlb_valid_q == 0,
          "guest translation populated a host way");
    csr_bcast.eff_data_guest = 0;
    refill_page(Va, Pa, 0);
    csr_bcast.hgatp_flush = 1;
    tick(1);
    check(dut.u_store_precheck.g_store_utlb.utlb_valid_q == 0,
          "HGATP flush retained store translations");
    csr_bcast.hgatp_flush = 0;
`endif
  endtask

  initial begin
    translation_cache_ownership();
    translation_tag_alias();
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
    dispatch[0].fp_tag[1] = rapt_pkg::fp_wait_tag(6'd53);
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
    exu_rou.fp_prd = 6'd53;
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

// ---- tb_ioq_dispatch_stable ----
module tb_ioq_dispatch_stable;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  task automatic boot;
    reset = 1;
    init_ioq_inputs(0);
    for (int s = 0; s < rapt_pkg::DispatchWidth; s++) dispatch[s] = '0;
    tick(3);
    reset = 0;
    tick(1);
  endtask
  initial begin
    for (int stable = 0; stable < 2; stable++) begin
      boot();
      dispatch[0] = '0;
      dispatch[0].uop.execute.memory.load = 1;
      dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
      dispatch[0].uop.imm = 12;
      dispatch[0].uop.pc = XLEN'('h80000000);
      dispatch[0].op1 = XLEN'('h80004000);
      // Keep the invalid snapshot cacheable so only its valid bit blocks bypass.
      dispatch[0].stable_op1 = stable ? XLEN'('h80004000) : XLEN'('h80005000);
      dispatch[0].stable_op1_valid = 1'(stable);
      dispatch[0].dest = 3;
      dispatch[0].prd = 7;
      dispatch[0].uop.rd = 1;
      cmu_bcast.rob_head = 3;
      disp.accept[0] = 1;
      #1;
      check(dut.dispatch_load_found == 1'(stable), "dispatch bypass accepted an unstable base");
      tick(1);
      disp.accept[0] = 0;
      check(exu_lsu.rvalid == 1'(stable), "dispatch request stage latency");
      for (int n = 0; n < 5 && !exu_lsu.rvalid; n++) tick(1);
      check(exu_lsu.rvalid && exu_lsu.raddr == XLEN'('h8000400c),
            "stable/fallback request address");
      for (int n = 0; n < 4; n++) begin
        dispatch[0].op1 = XLEN'('h90000000+n*16);
        dispatch[0].stable_op1 = XLEN'('ha0000000+n*16);
        tick(1);
        check(exu_lsu.rvalid && exu_lsu.raddr == XLEN'('h8000400c),
              "held request changed with unaccepted dispatch");
      end
      cmu_bcast.flush_pipe = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      check(!exu_lsu.rvalid && dut.ioq_valid == '0, "flush retained a request");
    end
    // A response and a new allocation may share an edge, but the new load
    // must enter through its resident address stage while the old owner exists.
    boot();
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].op1 = XLEN'('h80006000);
    dispatch[0].stable_op1 = dispatch[0].op1;
    dispatch[0].stable_op1_valid = 1;
    dispatch[0].dest = 3;
    dispatch[0].prd = 7;
    dispatch[0].uop.rd = 1;
    cmu_bcast.rob_head = 3;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    check(exu_lsu.rvalid, "initial fast request missing");
    exu_lsu.rready = 1;
    exu_lsu.rdata = XLEN'('h1234);
    dispatch[0].op1 = XLEN'('h80007000);
    dispatch[0].stable_op1 = dispatch[0].op1;
    dispatch[0].dest = 4;
    dispatch[0].prd = 8;
    disp.accept[0] = 1;
    #1;
    check(dut.ioq_valid_found, "old owner did not complete on replacement edge");
    check(!dut.dispatch_load_found, "completion reopened the dispatch bypass");
    tick(1);
    disp.accept[0] = 0;
    exu_lsu.rready = 0;
    check(!exu_lsu.rvalid, "replacement skipped the resident address stage");
    for (int n = 0; n < 5 && !exu_lsu.rvalid; n++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == XLEN'('h80007000),
          "replacement load lost its address");
    $display("PASS: stable dispatch base gate, fallback, request hold and flush XLEN = %0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_forward_nonalias ----
module tb_ioq_forward_nonalias;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  task automatic scenario(input logic [XLEN-1:0] store_addr, input logic [XLEN-1:0] load_addr,
                          input bit unknown_store, input bit atomic_store, input bit expect_request,
                          input logic [4:0] store_alu = `RAPT_SW_WSTRB,
                          input logic [4:0] load_alu = `RAPT_ALU_LW__);
    reset = 1;
    init_ioq_inputs(0);
    tick(3);
    reset = 0;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.memory.atomic = atomic_store;
    dispatch[0].uop.execute.int_op.alu = atomic_store ? `RAPT_ATO_ADD_ : 6'(store_alu);
    dispatch[0].uop.execute.int_op.word = 1;
    dispatch[0].op1 = store_addr;
    dispatch[0].pr1 = unknown_store ? 8 : 0;
    dispatch[0].pr2 = 7;
    dispatch[0].dest = 3;
    disp.accept[0] = 1;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = 6'(load_alu);
    dispatch[0].uop.rd = 5;
    dispatch[0].pr1 = 9;
    dispatch[0].prd = 11;
    dispatch[0].dest = 4;
    tick(1);
    disp.accept[0] = 0;
    tick(2);
    exu_rou = '0;
    exu_rou.valid = 1;
    exu_rou.prd = 9;
    exu_rou.result = load_addr;
    #1;
    check(dut.wake_next_req_valid == expect_request,
          "current forwarded address violated older-store/atomic eligibility");
    tick(1);
    exu_rou.valid = 0;
    #1;
    check(exu_lsu.rvalid == expect_request, "forwarded request capture mismatch");
    check(dut.ioq_overlap[1][0] == !expect_request || unknown_store || atomic_store,
          "resident lane/word overlap disagrees with the byte footprint");
    if (expect_request) begin
      check(exu_lsu.raddr == load_addr, "request captured a stale load address");
      tick(2);
      check(exu_lsu.rvalid && exu_lsu.raddr == load_addr, "request changed under backpressure");
      cmu_bcast.flush_pipe = 1;
      tick(1);
      cmu_bcast.flush_pipe = 0;
      check(!exu_lsu.rvalid, "flush retained forwarded request");
    end
  endtask
  task automatic uncacheable_candidate;
    logic [XLEN-1:0] cached_addr;
    cached_addr = XLEN'(32'h80000000) + XLEN'(rapt_pkg::PmemBytes) - XLEN'(64);
    check(rapt_pkg::addr_cacheable(cached_addr) && !rapt_pkg::addr_cacheable(cached_addr + XLEN'(64)
          ), "forwarded selection fixture must straddle the PMEM boundary");
    reset = 1;
    init_ioq_inputs(0);
    tick(3);
    reset = 0;
    tick(1);
    // Both loads wake on the same tag. Only the younger cacheable load may
    // use the forwarding shortcut. It must make progress without issuing
    // the older device access before that instruction reaches the ROB head.
    for (int n = 0; n < 2; n++) begin
      dispatch[0] = '0;
      dispatch[0].uop.execute.memory.load = 1;
      dispatch[0].uop.execute.int_op.alu = n == 0 ? `RAPT_ALU_LW__ : `RAPT_ALU_LHU_;
      dispatch[0].uop.pc = XLEN'('h80010000 + n * 4);
      dispatch[0].uop.imm = n == 0 ? XLEN'(64) : '0;
      dispatch[0].uop.rd = 5'(5 + n);
      dispatch[0].pr1 = 9;
      dispatch[0].prd = $bits(dispatch[0].prd)'(11 + n);
      dispatch[0].dest = $bits(dispatch[0].dest)'(3 + n);
      disp.accept[0] = 1;
      tick(1);
    end
    disp.accept[0] = 0;
    tick(2);
    check(!exu_lsu.rvalid, "unresolved forwarding candidates issued");
    exu_rou = '0;
    exu_rou.valid = 1;
    exu_rou.prd = 9;
    exu_rou.result = cached_addr;
    #1;
    if (dut.wake_next_req_valid)
      check(dut.wake_next_addr == cached_addr && dut.wake_next_idx == 1,
            "uncacheable candidate entered the forwarding shortcut");
    tick(1);
    exu_rou.valid = 0;
    for (int n = 0; n < 4 && !exu_lsu.rvalid; n++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == cached_addr, "cacheable follower failed to progress");
    check(exu_lsu.pc == XLEN'('h80010004) && exu_lsu.ralu == `RAPT_ALU_LHU_,
          "request selected the wrong metadata");
    tick(3);
    check(exu_lsu.rvalid && exu_lsu.raddr == cached_addr && !exu_lsu.atomic_lock,
          "forwarded candidate corrupted a held request");
    cmu_bcast.flush_pipe = 1;
    tick(1);
    check(!exu_lsu.rvalid, "flush retained forwarded request");
  endtask
  task automatic check_byte_lanes;
    localparam int Bytes = XLEN / 8;
    for (int offset = 0; offset < Bytes; offset++) begin
      for (int size = 1; size <= 8; size *= 2) begin
        automatic logic [Bytes-1:0] expected = '0;
        for (int byte_index = 0; byte_index < size; byte_index++)
        expected[(offset+byte_index)%Bytes] = 1'b1;
        check(dut.access_lanes($clog2(Bytes)'(offset), 4'(size - 1)) == expected,
              "misaligned access lost a byte lane");
      end
    end
  endtask
  initial begin
    check_byte_lanes();
    scenario(XLEN'('h80001000), XLEN'('h80001040), 0, 0, 1);
    scenario(XLEN'('h80001000), XLEN'('h80001000), 0, 0, 0);
    scenario(XLEN'('h80001007), XLEN'('h80001008), 0, 0, 0);
    scenario(XLEN'('h80001008), XLEN'('h80001007), 0, 0, 0);
    scenario(XLEN'('h80001000), XLEN'('h80001040), 1, 0, dut.SpecLoadBypass);
    scenario(XLEN'('h80001000), XLEN'('h80001040), 0, 1, 0);
    scenario(XLEN'('h80001000), XLEN'('h80001003), 0, 0, 0, `RAPT_SW_WSTRB, `RAPT_ALU_LB__);
    if (XLEN == 64)
      scenario(XLEN'('h80001000), XLEN'('h80001007), 0, 0, 0, `RAPT_SD_WSTRB, `RAPT_ALU_LB__);
    scenario(XLEN'('h80001000), XLEN'('h80001001), 0, 0, 1, `RAPT_SB_WSTRB, `RAPT_ALU_LB__);
    scenario(XLEN'('h80001007), XLEN'('h80001008), 0, 0, 0, `RAPT_SH_WSTRB, `RAPT_ALU_LB__);
    scenario(XLEN'('h80001007), XLEN'('h80001009), 0, 0, 1, `RAPT_SH_WSTRB, `RAPT_ALU_LB__);
    uncacheable_candidate();
    $display("PASS: forwarded load fresh-address disambiguation XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_fp_ooo ----
module tb_ioq_fp_ooo;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"
  integer completions = 0;
  logic [63:0] observed = 0;
  always @(posedge clock)
    if (!reset && exu_ioq_bcast.valid && exu_ioq_bcast.dest == 4) begin
      check(exu_ioq_bcast.fp_wen && !exu_ioq_bcast.trap, "FP load lost renamed completion");
      completions++;
      observed = exu_ioq_bcast.fp_result;
    end
  task automatic scenario(input int kind, input bit use_b, cancel, input bit b_becomes_head = 0);
    logic [63:0] expected;
    reset = 1;
    init_ioq_inputs(0);
    completions = 0;
    observed = 0;
    tick(3);
    reset = 0;
    tick(1);
    // Keep the older integer load incomplete, with either a late base or an
    // active A miss. The younger FP load must publish before it completes.
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].pr1 = use_b ? 0 : 9;
    dispatch[0].op1 = XLEN'('h80002000);
    dispatch[0].prd = 10;
    dispatch[0].dest = 3;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.fp.valid = 1;
    dispatch[0].uop.execute.fp.op = kind == 0 ? `RAPT_FP_OP_FLW
        : kind == 1 ? `RAPT_FP_OP_FLD : `RAPT_FP_OP_ZFHMIN;
    dispatch[0].uop.execute.int_op.alu = kind == 0 ? `RAPT_ALU_LW__
        : kind == 1 ? `RAPT_ALU_LD__ : `RAPT_ALU_LH__;
    dispatch[0].op1 = XLEN'('h80003000);
    dispatch[0].dest = 4;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    for (int timeout = 0; timeout < 40 && !(use_b ? exu_lsu.rvalid_b : exu_lsu.rvalid); timeout++)
      tick(1);
    check(use_b ? exu_lsu.rvalid_b : exu_lsu.rvalid, "younger FP load was not issued");
    check((use_b ? exu_lsu.raddr_b : exu_lsu.raddr) == XLEN'('h80003000),
          "FP load used older request address");
    if (b_becomes_head) begin
      // The younger B request can become head before its response arrives.
      // Its live FLD payload must come from B, not an old captured A value.
      exu_lsu.rdata = XLEN'('h11223344);
      exu_lsu.fp_rdata64 = 64'h0123456789abcdef;
      exu_lsu.rready = 1;
      tick(1);
      exu_lsu.rready = 0;
      tick(3);
      check(dut.ioq_head == 1 && exu_lsu.rvalid_b, "B request did not survive transition to head");
    end
    expected = kind == 0 ? 64'hffffffffc1234567
        : kind == 1 ? 64'hfedcba9876543210 : 64'hffffffffffffbeef;
    if (b_becomes_head && kind == 1) expected = 64'h8123456789abcdef;
    exu_lsu.rdata = kind == 0 ? XLEN'('hc1234567) : kind == 1 ? XLEN'(expected) : XLEN'('hbeef);
    exu_lsu.rdata_b = exu_lsu.rdata;
    exu_lsu.fp_rdata64 = expected;
    exu_lsu.rready = !use_b;
    exu_lsu.rready_b = use_b;
    cmu_bcast.flush_pipe = cancel;
    tick(1);
    exu_lsu.rready = 0;
    exu_lsu.rready_b = 0;
    tick(4);
    if (cancel) check(completions == 0, "cancelled FP response escaped");
    else begin
      if (!use_b) begin
        // Without its base, the older load could still read the same bytes.
        check(completions == 0, "FP load published before the older address was known");
        exu_rou.valid = 1;
        exu_rou.prd = 9;
        exu_rou.result = XLEN'('h80002000);
        tick(1);
        exu_rou.valid = 0;
        tick(8);
      end
      if (completions != 1 || observed != expected)
        $display(
            "FP completion kind=%0d B=%0b head=%0b count=%0d got=%016h expected=%016h",
            kind,
            use_b,
            b_becomes_head,
            completions,
            observed,
            expected
        );
      check(completions == 1 && observed == expected,
            "younger FP completion missing or boxing/payload wrong");
      if (b_becomes_head) begin
        check(dut.ioq_valid == 0, "B head completion was not removed");
        return;
      end
      check(dut.ioq_head == 0 && dut.ioq_valid[0], "FP completion removed older owner");
      // Complete the older load and make sure ordered removal of the already
      // published FP entry does not duplicate its completion.
      check(exu_lsu.rvalid && exu_lsu.raddr == XLEN'('h80002000), "missing older request");
      exu_lsu.rready = 1;
      #1;
      if (!dut.ioq_valid_found) begin
        tick(1);
        exu_lsu.rready = 0;
        #1;
      end
      check(dut.ioq_pop_two && exu_ioq_bcast.dest == 3, "second pop lost completion ownership");
      tick(1);
      exu_lsu.rready = 0;
      check(dut.ioq_valid == 0 && int'(dut.ioq_free_q) == $bits(dut.ioq_valid),
            "second pop retained an entry or lost a credit");
      tick(2);
      check(completions == 1 && dut.ioq_valid == 0, "FP load duplicated on ordered removal");
    end
  endtask
  initial begin
    for (int kind = 0; kind < 3; kind++) begin
      scenario(kind, 0, 0);
      scenario(kind, 0, 1);
      if (kind != 1 || XLEN == 64) begin
        scenario(kind, 1, 0);
        scenario(kind, 1, 1);
        scenario(kind, 1, 0, 1);
      end
    end
    $display("PASS: FP load A/B publication, boxing, cancellation and ordered removal XLEN=%0d",
             XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_memory_dependence ----
// Hold the two store operands independently and observe the load request,
// its publication and the older store handoff.
module tb_ioq_memory_dependence;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] Addr = XLEN'('h80001000);
  localparam logic [XLEN-1:0] LoadPC = XLEN'('h80000020);
  `include "tb_ioq_harness.svh"

  int publications, second_publications, lookups, stores;
  logic [XLEN-1:0] published_data, stored_data;
  always @(posedge clock) begin
    if (reset) begin
      publications <= 0;
      second_publications <= 0;
      lookups <= 0;
      stores <= 0;
    end else begin
      if (exu_ioq_bcast.valid && exu_ioq_bcast.dest == 5) begin
        publications <= publications + 1;
        published_data <= exu_ioq_bcast.result;
      end
      if (exu_ioq_bcast.valid && exu_ioq_bcast.dest == 6) begin
        check(stores == 1 && exu_ioq_bcast.result == 'h55, "stale second load escaped");
        second_publications <= second_publications + 1;
      end
      if (exu_lsu.rvalid && exu_lsu.rready) lookups <= lookups + 1;
      if (sq_handoff_valid) begin
        stores <= stores + 1;
        stored_data <= exu_ioq_bcast.sq_wdata;
      end
    end
  end

  task automatic restart;
    reset = 1;
    cancel_pending = 0;
    cancel_valid = 0;
    init_ioq_inputs(0);
    tick(2);
    reset = 0;
    tick(1);
  endtask

  task automatic pair(input logic stall_addr, stall_data,
                      input logic [5:0] load_alu = `RAPT_ALU_LW__);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.int_op.alu = 6'(`RAPT_SW_WSTRB);
    dispatch[0].op1 = Addr;
    dispatch[0].op2 = 'h55;
    dispatch[0].pr1 = stall_addr ? 8 : 0;
    dispatch[0].pr2 = stall_data ? 9 : 0;
    dispatch[0].dest = 3;
    disp.accept[0] = 1;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = load_alu;
    dispatch[0].uop.pc = LoadPC;
    dispatch[0].uop.rd = 5;
    dispatch[0].prd = 11;
    dispatch[0].op1 = Addr;
    dispatch[0].dest = 5;
    tick(1);
    disp.accept[0] = 0;
  endtask

  task automatic wake(input int tag, input logic [XLEN-1:0] data);
    exu_rou.valid = 1;
    exu_rou.prd = $bits(exu_rou.prd)'(tag);
    exu_rou.result = data;
    tick(1);
    exu_rou = '0;
  endtask

  task automatic await_lookup;
    for (int n = 0; n < 18 && !exu_lsu.rvalid; n++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == Addr, "missing owned load request");
  endtask

  task automatic respond(input logic [XLEN-1:0] data);
    await_lookup();
    exu_lsu.rdata = data;
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
  endtask

  task automatic check_zero(input int offset, input bit alias_expected);
    restart();
    // Hold the descriptor in the IOQ until the younger load has had time
    // to issue. Start with an unknown base and wake it after allocation.
    exu_lsu.stq_ready = 0;
    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.int_op.alu = {1'b0, `RAPT_CBO_ZERO_WALU};
    dispatch[0].pr1 = 8;
    dispatch[0].dest = 3;
    disp.accept[0] = 1;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = 6'(`RAPT_ALU_LW__);
    dispatch[0].uop.pc = LoadPC;
    dispatch[0].op1 = Addr + XLEN'(offset);
    dispatch[0].dest = 5;
    tick(1);
    disp.accept[0] = 0;
    tick(8);
    check(!exu_lsu.rvalid && !exu_lsu.rvalid_b, "load passed unresolved CBO.ZERO");
    wake(8, Addr + XLEN'(55));
    tick(10);
    check(stores == 0, "CBO.ZERO escaped SQ backpressure");
    if (alias_expected || dut.SpecLoadBypass)
      check(!exu_lsu.rvalid && !exu_lsu.rvalid_b, "load passed CBO.ZERO barrier");
    else
      check(exu_lsu.rvalid && exu_lsu.raddr == Addr + XLEN'(offset),
            "disjoint load blocked by CBO.ZERO");
  endtask

  task automatic check_pair(input bit aliases);
    restart();
    pair(1, 1);
    if (!dut.SpecLoadBypass) begin
      tick(8);
      check(!exu_lsu.rvalid && publications == 0 && stores == 0, "unknown store address");
      wake(8, aliases ? Addr : Addr + XLEN'(8));
      if (aliases) begin
        tick(8);
        check(!exu_lsu.rvalid && publications == 0, "alias passed a store with pending data");
      end else begin
        respond('h77);
        check(stores == 0, "disjoint load lost its bypass");
      end
      wake(9, 'h55);
      if (aliases) respond('h55);
      tick(8);
      check(stores == 1 && stored_data == 'h55, "wrong store handoff");
      check(lookups == 1 && publications == 1 && published_data == (aliases ? 'h55 : 'h77),
            "wrong or repeated load completion");
    end else begin
      // Speculative load issues past the unresolved store but must not publish yet.
      respond(aliases ? 'hdead : 'h77);
      tick(4);
      check(publications == 0 && stores == 0, "speculative load published before store addr");
      wake(8, aliases ? Addr : Addr + XLEN'(8));
      if (aliases) begin
        tick(8);
        check(!exu_lsu.rvalid && publications == 0,
              "replayed alias passed store with pending data");
        wake(9, 'h55);
        respond('h55);
        tick(8);
        check(stores == 1 && stored_data == 'h55, "wrong store handoff");
        check(lookups == 2 && publications == 1 && published_data == 'h55,
              "aliasing speculative load failed clean replay");
        // Second aliasing iteration at the same PC: MDP now predicts wait (no reset!).
        publications = 0;
        lookups = 0;
        stores = 0;
        pair(1, 1);
        tick(8);
        check(!exu_lsu.rvalid && publications == 0 && stores == 0,
              "MDP did not throttle trained aliasing PC");
        wake(8, Addr);
        tick(4);
        check(!exu_lsu.rvalid && publications == 0, "trained alias bypassed store");
        wake(9, 'h55);
        respond('h55);
        tick(8);
        check(stores == 1 && stored_data == 'h55, "wrong trained store handoff");
        check(lookups == 1 && publications == 1 && published_data == 'h55,
              "wrong trained load completion");
      end else begin
        tick(8);
        check(stores == 0 && lookups == 1 && publications == 1 && published_data == 'h77,
              "disjoint speculative load did not publish immediately after store addr");
        wake(9, 'h55);
        tick(8);
        check(stores == 1 && stored_data == 'h55 && publications == 1,
              "wrong store handoff after disjoint speculative load");
      end
    end
  endtask

  task automatic check_poison_in_flight;
    if (!dut.SpecLoadBypass) return;
    restart();
    pair(1, 0);
    await_lookup();
    // SQ admission would hide this A request from a buffered cache response.
    wake(8, Addr);
    tick(64);
    check(exu_lsu.rvalid && stores == 0 && publications == 0 && !sq_forward_pending,
          "store intercepted a poisoned A request");
    // Now return stale data on A: IOQ must drop it and replay cleanly.
    exu_lsu.rdata = 'hbeef;
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
    tick(2);
    check(publications == 0, "poisoned in-flight load published stale data");
    respond('h55);
    tick(8);
    check(stores == 1 && lookups == 2 && publications == 1 && published_data == 'h55,
          "poisoned in-flight load failed to replay fresh data");
  endtask

`ifdef RAPT_LSU_HUM
  task automatic check_spec_ports(input bit retry_a, flush);
    if (!dut.SpecLoadBypass) return;
    restart();
    // Different virtual pages may name the same physical word. The loads read
    // its two halves as the second one would otherwise wait for the first one.
    csr_bcast.dmmu_en = 1;
    pair(1, 0, `RAPT_ALU_LHU_);
    await_lookup();
    dispatch[0].dest = 6;
    dispatch[0].prd = 12;
    dispatch[0].pr1 = 10;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
    wake(10, Addr + 2);
    for (int n = 0; n < 16 && !exu_lsu.rvalid_b; n++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.rvalid_b && exu_lsu.raddr_b == Addr + 2,
          "missing concurrent speculative requests");
    wake(8, Addr + XLEN'(4096));
    for (int n = 0; n < 16 && !exu_l1d.valid; n++) tick(1);
    check(exu_l1d.valid && exu_l1d.mmu_en, "missing store translation");
    exu_l1d.paddr = Addr;
    exu_l1d.ready = 1;
    tick(1);
    exu_l1d.ready = 0;
    tick($urandom_range(100, 50));
    check(dut.ioq_spec_poison[2:1] == 2'b11 && !sq_forward_pending && stores == 0,
          "page alias lost a held load or intercepted A");

    // Release both owners together. A must replay after a miss or become
    // ordered on retry. B either retries or returns stale data.
    exu_lsu.rretry = retry_a;
    exu_lsu.rmiss = !retry_a;
    exu_lsu.rready_b = retry_a;
    exu_lsu.rretry_b = !retry_a;
    exu_lsu.rdata_b = 'hdead;
    cmu_bcast.flush_pipe = flush;
    tick(1);
    exu_lsu.rretry = 0;
    exu_lsu.rmiss = 0;
    exu_lsu.rready_b = 0;
    exu_lsu.rretry_b = 0;
    cmu_bcast.flush_pipe = 0;
    check(!(|dut.ioq_spec_poison) && !(|dut.ioq_spec_issued) && !(|dut.ioq_complete),
          "stale A/B response or speculation survived release");
    if (flush) begin
      tick(4);
      check(dut.ioq_valid == 0 && dut.ioq_miss_wait == 0 && stores == 0 && publications == 0,
            "flush leaked a speculative owner");
      return;
    end
    check(dut.ioq_needs_ordered[1] == retry_a && dut.ioq_miss_wait[1] == !retry_a,
          "poison changed retry or miss disposition");
    for (int n = 0; n < 16 && stores == 0; n++) tick(1);
    check(stores == 1 && publications == 0, "store blocked after A released");
    cmu_bcast.rob_head = 5;
    exu_lsu.miss_wake = 1;
    tick(1);
    exu_lsu.miss_wake = 0;
    exu_lsu.rdata = 'h55;
    exu_lsu.rdata_b = 'h55;
    exu_lsu.rready = 1;
    exu_lsu.rready_b = 1;
    tick(16);
    check(
        dut.ioq_valid == 0 && publications == 1 && second_publications == 1
              && published_data == 'h55,
        "A/B replay failed to drain with fresh data");
  endtask
`endif

  task automatic rewind_load;
    restart();
    pair(1, 0);
    if (dut.SpecLoadBypass) begin
      // Complete speculative L1D lookup first; IOQ holds result until store addr,
      // and branch rewind must cleanly discard it without publishing.
      respond('h77);
    end
    tick(4);
    cancel_pending = 1;
    cancel_valid = 1;
    cancel_head = 0;
    cancel_owner = 4;
    #1;
    check(!lsu_younger_busy, "waiting load prevented branch rewind");
    tick(1);
    cancel_pending = 0;
    cancel_valid = 0;
    wake(8, Addr);
    tick(12);
    check(
        stores == 1 && stored_data == 'h55 && publications == 0
            && lookups == (dut.SpecLoadBypass ? 1 : 0) && !exu_lsu.rvalid,
        "memory traffic after rewind");
  endtask

  // check_load_order: results of the older and of the younger load.
  localparam int OlderLoad = 7, YoungerLoad = 8;
  int older_results, younger_results, answers;
  logic [XLEN-1:0] older_result, younger_result;
  always @(posedge clock) begin
    if (reset) begin
      older_results   <= 0;
      younger_results <= 0;
    end else if (exu_ioq_bcast.valid && exu_ioq_bcast.dest == OlderLoad) begin
      older_results <= older_results + 1;
      older_result  <= exu_ioq_bcast.result;
    end else if (exu_ioq_bcast.valid && exu_ioq_bcast.dest == YoungerLoad) begin
      younger_results <= younger_results + 1;
      younger_result  <= exu_ioq_bcast.result;
    end
  end

  task automatic enqueue(input logic [XLEN-1:0] addr, input logic [5:0] alu, input int dest,
                         input int addr_tag = 0, input bit store = 0);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = !store;
    dispatch[0].uop.execute.memory.store = store;
    dispatch[0].uop.execute.int_op.alu = alu;
    dispatch[0].op1 = addr;
    dispatch[0].pr1 = addr_tag;
    dispatch[0].pr2 = store ? 9 : 0;
    dispatch[0].dest = dest;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
  endtask

  // Answers all requests except those from `held`. Another hart writes rising
  // numbers to the loaded bytes, so a later answer holds a higher number.
  task automatic serve(input int cycles, input bit hold = 0, input logic [XLEN-1:0] held = '0);
    repeat (cycles) begin
      answers++;
      exu_lsu.rdata = XLEN'(answers);
      exu_lsu.rdata_b = XLEN'(answers);
      exu_lsu.rready = exu_lsu.rvalid && !(hold && exu_lsu.raddr == held);
      exu_lsu.rready_b = exu_lsu.rvalid_b && !(hold && exu_lsu.raddr_b == held);
      tick(1);
      exu_lsu.rready = 0;
      exu_lsu.rready_b = 0;
    end
  endtask

  // What the older load waits for when the younger one can read.
  typedef enum {
    ADDRESS,
    ADDRESS_AND_YOUNGER_READS,
    ANSWER,
    MISS,
    OLDER_STORE
  } wait_t;

  // A load must not return an older value than a preceding load of the same
  // bytes, whatever the preceding one waits for. It must not wait until that
  // load leaves the queue either. The store without data keeps both there.
  task automatic check_load_order(input wait_t older_waits, input bit late_address,
                                  input logic [XLEN-1:0] older, younger,
                                  input logic [5:0] older_alu, younger_alu);
    restart();
    csr_bcast.dmmu_en = older[12] != younger[12];
    answers = 0;
    enqueue(Addr + 64, 6'(`RAPT_SB_WSTRB), 3, older_waits == OLDER_STORE ? 8 : 0, 1);
    enqueue(older, older_alu, OlderLoad,
            older_waits inside {ADDRESS, ADDRESS_AND_YOUNGER_READS} ? 10 : 0);
    enqueue(younger, younger_alu, YoungerLoad, late_address ? 11 : 0);
    if (older_waits == MISS) begin
      for (int n = 0; n < 16 && !exu_lsu.rvalid; n++) tick(1);
      check(exu_lsu.rvalid && exu_lsu.raddr == older, "missing request of the older load");
      exu_lsu.rmiss = 1;
      tick(1);
      exu_lsu.rmiss = 0;
    end
    // Behind a store without address, the older load reads early and again.
    if (older_waits == OLDER_STORE) serve(8);
    if (late_address) wake(11, younger);
    if (older_waits == ADDRESS_AND_YOUNGER_READS) tick(8);
    else serve(8, 1, older);
    case (older_waits)
      ADDRESS, ADDRESS_AND_YOUNGER_READS: wake(10, older);
      MISS: begin
        exu_lsu.miss_wake = 1;
        tick(1);
        exu_lsu.miss_wake = 0;
      end
      OLDER_STORE: begin
        wake(8, older);
        wake(9, 'h55);
      end
      default: ;
    endcase
    serve(16, 1, older);
    serve(16);
    check(older_results == 1 && younger_results == 1, "lost or repeated result of a load");
    check(younger_result >= older_result, "load returned an older value than the preceding load");
    check(stores == (older_waits == OLDER_STORE ? 1 : 0), "wrong store handoff beside two loads");
  endtask

  initial begin
    automatic wait_t w = w.first();
    do begin
      for (int late = 0; late < 2; late++) begin
        check_load_order(w, late, Addr, Addr + 2, `RAPT_ALU_LW__, `RAPT_ALU_LHU_);
        // One load crosses a word boundary. The other one reads its last byte.
        check_load_order(w, late, Addr + XLEN / 8 - 2, Addr + XLEN / 8 + 1, `RAPT_ALU_LW__,
                         `RAPT_ALU_LBU_);
        check_load_order(w, late, Addr + XLEN / 8 + 1, Addr + XLEN / 8 - 2, `RAPT_ALU_LBU_,
                         `RAPT_ALU_LW__);
        // Different virtual pages may name the same physical word.
        if (w != OLDER_STORE)
          check_load_order(w, late, Addr, Addr + 4096, `RAPT_ALU_LW__, `RAPT_ALU_LW__);
      end
      w = w.next();
    end while (w != w.first());
    check_zero(0, 1);
    check_zero(60, 1);
    check_zero(4096, 1);
    check_zero(-2, 1);
    check_zero(64, 0);
    check_pair(1);
    check_pair(0);
    check_poison_in_flight();
`ifdef RAPT_LSU_HUM
    check_spec_ports(0, 0);
    check_spec_ports(1, 0);
    check_spec_ports(0, 1);
`endif
    rewind_load();
    $display("PASS: IOQ memory dependence XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_operand_reads ----
module tb_ioq_operand_reads #(
    parameter int ReadPorts = 1
);
  localparam int Entries = 8;
  localparam int Slots = 2;
  localparam int Xlen = `RAPT_XLEN;
  localparam int PhysBits = 6;
  localparam int IndexBits = 3;
  logic clock = 0;
  always #5 clock = ~clock;
  logic reset, flush, retire;
  logic retire_second = 0;
  logic [Entries-1:0] stored_prepared_o;
  logic [Entries-1:0] entry_valid;
  logic [IndexBits-1:0] head;
  logic alloc_valid[Slots], alloc_addr_valid[Slots];
  logic [IndexBits-1:0] alloc_index[Slots];
  logic [1:0][PhysBits-1:0] alloc_sources[Slots];
  logic [Xlen-1:0] alloc_addr[Slots];
  logic [PhysBits-1:0] base_source[Entries], data_source[Entries];
  logic [11:0] immediate[Entries];
  logic [Entries-1:0] base_ready, data_ready, base_wake, data_wake;
  logic [Entries-1:0] needs_data;
  wire [Entries-1:0] is_store = needs_data;
  wire alloc_is_store[Slots];
  logic relay_valid;
  logic [IndexBits-1:0] relay_index;
  logic [Xlen-1:0] relay_addr;
  logic [PhysBits-1:0] read_address[ReadPorts];
  logic [Xlen-1:0] read_value[ReadPorts];
  logic read_valid[ReadPorts];
  logic [ReadPorts-1:0] grant, agu_valid;
  logic [Xlen-1:0] addr_storage[Entries], addr[Entries];
  logic [Entries-1:0] addr_ready, prepared, addr_cacheable;
  logic head_data_ready;
  logic [Xlen-1:0] head_data;
  logic alloc_base_ready[Slots];
  logic [11:0] alloc_immediate[Slots];
  for (genvar s = 0; s < Slots; s++) begin : g_store_kind
    assign alloc_is_store[s] = needs_data[alloc_index[s]];
  end

  rapt_ioq_operands #(
      .Entries(Entries),
      .Slots(Slots),
      .ReadPorts(ReadPorts),
      .Xlen(Xlen),
      .PhysBits(PhysBits),
      .StoreValues(2),
      .IndexBits(IndexBits)
  ) dut (
      .agu_valid,
      .agu_index(),
      .agu_address(),
      .cancel_mask('0),
      .*
  );

  function automatic logic [Xlen-1:0] value(input logic [PhysBits-1:0] tag);
    return tag == 0 ? Xlen'(0) : Xlen'('h10203040) + Xlen'(tag) * Xlen'('h01010101);
  endfunction
  for (genvar p = 0; p < ReadPorts; p++) begin : g_read
    assign read_value[p] = value(read_address[p]);
    assign read_valid[p] = grant[p];
  end
  task automatic tick;
    @(posedge clock);
    #1;
    if (reset || flush) entry_valid = '0;
    else begin
      if (retire) entry_valid[head] = 0;
      if (retire_second) entry_valid[head+IndexBits'(1)] = 0;
      for (int s = 0; s < Slots; s++) if (alloc_valid[s]) entry_valid[alloc_index[s]] = 1;
    end
    #1;
    for (int e = 0; e < Entries; e++) begin
      if (entry_valid[e] && prepared[e] && addr_cacheable[e] != rapt_pkg::addr_cacheable(addr[e]))
        $fatal(1, "address and PMA classification disagree at entry %0d", e);
    end
  endtask
  task automatic check(input logic condition, input string message);
    if (!condition) $fatal(1, "%s", message);
  endtask
  task automatic clear_alloc;
    for (int s = 0; s < Slots; s++) begin
      alloc_valid[s] = 0;
      alloc_base_ready[s] = 0;
      alloc_immediate[s] = '0;
      alloc_index[s] = '0;
      alloc_sources[s] = '0;
      alloc_addr_valid[s] = 0;
      alloc_addr[s] = '0;
    end
  endtask
  task automatic allocate(input int slot, input int index, input int data_tag,
                          input logic data_available);
    alloc_valid[slot] = 1;
    alloc_index[slot] = IndexBits'(index);
    alloc_sources[slot][1] = PhysBits'(data_tag);
    alloc_addr_valid[slot] = 1;
    alloc_addr[slot] = Xlen'('h80000000 + 8 * index);
    needs_data[index] = 1;
    base_ready[index] = 1;
    data_ready[index] = data_available;
  endtask

  initial begin
    reset = 1;
    flush = 0;
    retire = 0;
    head = 0;
    entry_valid = '0;
    base_ready = '0;
    data_ready = '0;
    base_wake = '0;
    data_wake = '0;
    needs_data = '0;
    relay_valid = 0;
    relay_index = 0;
    relay_addr = 0;
    grant = '1;
    clear_alloc();
    for (int e = 0; e < Entries; e++) immediate[e] = '0;
    tick();
    reset = 0;
    // Fill both cache slots with younger data while the head is pending.
    allocate(0, 0, 20, 0);
    allocate(1, 1, 21, 1);
    tick();
    clear_alloc();
    allocate(0, 2, 22, 1);
    tick();
    clear_alloc();
    tick();
    check(dut.cache_valid == 2'b11, "PRF reads did not prefetch both younger values");
    check(!head_data_ready, "pending head consumed a younger store value");
    data_ready[0] = 1;
    grant = '0;
    #1;
    check(read_address[0] == 20, "oldest store did not obtain the PRF request");
    tick();
    check(!head_data_ready, "denied read grant captured store data");
    grant = '1;
    tick();
    check(head_data_ready && head_data == value(20), "younger cache owners blocked the head");
    retire = 1;
    tick();
    retire = 0;
    entry_valid[0] = 0;
    head = 1;
    repeat (3) tick();
    check(head_data_ready && head_data == value(21), "retirement corrupted the next store");

    // Cache age comparisons must use circular age after the queue wraps.
    flush = 1;
    tick();
    flush = 0;
    entry_valid = '0;
    base_ready = '0;
    data_ready = '0;
    needs_data = '0;
    head = 7;
    allocate(0, 7, 30, 0);
    allocate(1, 0, 31, 1);
    tick();
    clear_alloc();
    allocate(0, 1, 32, 1);
    tick();
    clear_alloc();
    tick();
    data_ready[7] = 1;
    repeat (3) tick();
    check(head_data_ready && head_data == value(30), "wrapped head could not replace younger data");

    retire = 1;
    retire_second = 1;
    tick();
    retire = 0;
    retire_second = 0;
    check(!dut.cached[7] && !dut.cached[0], "two retired owners retained store values");
    check(!stored_prepared_o[7] && !stored_prepared_o[0], "wrapped retirement retained addresses");

    // A relay owns the sum even when its ordinary read is deliberately skipped.
    flush = 1;
    tick();
    flush = 0;
    entry_valid = '0;
    needs_data = '0;
    head = 0;
    alloc_valid[0] = 1;
    alloc_index[0] = 0;
    alloc_sources[0][0] = 9;
    alloc_addr_valid[0] = 0;
    tick();
    clear_alloc();
    entry_valid[0] = 1;
    base_ready[0] = 1;
    immediate[0] = 12'(-12);
    relay_valid = 1;
    relay_addr = value(9) - Xlen'(12);
    // Different entries may prepare in parallel, even in the same allocation bank.
    alloc_valid[0] = 1;
    alloc_index[0] = 2;
    alloc_sources[0][0] = 20;
    alloc_addr_valid[0] = 1;
    alloc_addr[0] = value(20);
    base_ready[2] = 1;
    tick();
    relay_valid = 0;
    clear_alloc();
    check(prepared[0] && addr[0] == value(9) - Xlen'(12), "relay sum lost its entry owner");
    check(prepared[2] && addr[2] == value(20), "concurrent allocation lost its address");
    repeat (3) tick();
    check(prepared[2] && addr[2] == value(20), "displaced allocation lost its physical source");
    check(head_data_ready && head_data == 0, "physical zero data required a PRF read");
    flush = 1;
    tick();
    check(prepared == '0 && dut.cache_valid == '0, "flush retained operand ownership");
    flush = 0;
    clear_alloc();
    alloc_index[1] = 3;
    alloc_sources[1][0] = 13;
    alloc_base_ready[1] = 1;
    alloc_immediate[1] = 12'(-8);
    tick();
    check(agu_valid == 0, "unaccepted pre-read acquired an owner");
    alloc_valid[1] = 1;
    base_ready[3] = 1;
    tick();
    clear_alloc();
    check(prepared[3] && addr[3] == value(13) - Xlen'(8), "accepted pre-read lost its base");
    tick();
    check(stored_prepared_o[3] && addr_storage[3] == value(13) - Xlen'(8),
          "allocation pre-read did not reach address storage");
    $display("PASS: operand reads, denied grants, eviction, wrap, relay RV%0d ports=%0d", Xlen,
             ReadPorts);
    $finish;
  end
endmodule

// ---- tb_hum_request_stage ----
module tb_hum_request_stage;
  localparam int XLEN = `RAPT_XLEN;
  `include "tb_ioq_harness.svh"

  task automatic enqueue(input int slot, input logic [XLEN-1:0] addr, input int dependency = 0,
                         input bit fp64 = 0);
    dispatch[0] = '0;
    dispatch[0].uop.pc = XLEN'('h80000000 + 4*slot);

    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    if (fp64) begin
      dispatch[0].uop.execute.fp.valid = 1;
      dispatch[0].uop.execute.fp.op = `RAPT_FP_OP_FLD;
      dispatch[0].uop.execute.fp.rd = 5;
      dispatch[0].uop.inst = 32'h00003287; // fld f5, 0(x0)
    end
    dispatch[0].uop.rd = 5'(slot+1);
    dispatch[0].op1 = addr;
    dispatch[0].pr1 = `RAPT_PHY_LEN'(dependency);
    dispatch[0].prd = `RAPT_PHY_LEN'(slot+1);
    dispatch[0].dest = $bits(dispatch[0].dest)'(slot);
    dispatch[0].generation = 1;
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
  endtask

  task automatic await_a(input logic [XLEN-1:0] addr);
    for (int n = 0; n < 12 && !exu_lsu.rvalid; n++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == addr, "A request not staged");
    tick(1);
  endtask

  initial begin
`ifndef RAPT_LSU_HUM
    $fatal(1, "test requires RAPT_LSU_HUM");
`endif
    init_ioq_inputs(0);
    for (int s = 0; s < rapt_pkg::DispatchWidth; s++) dispatch[s] = '0;
    tick(3);
    reset = 0;
    tick(1);
    csr_bcast.dmmu_en = 1;
    csr_bcast.priv = `RAPT_PRIV_S;
    // The page offsets differ as these pages may be the same physical one.
    enqueue(0, XLEN'('h80001000));
    await_a(XLEN'('h80001000));
    enqueue(1, XLEN'('h80002020), 9);
    enqueue(2, XLEN'('h80003040));
    check(!exu_lsu.rvalid_b, "B bypassed its request register");
    tick(1);
    check(exu_lsu.rvalid_b && exu_lsu.raddr_b == XLEN'('h80003040),
          "B did not capture the ready younger load");

    check(exu_lsu.rcontext_b.mmu_en && exu_lsu.rcontext_b.eff_priv == `RAPT_PRIV_S,
          "translated B owner lost its dispatch context");

    // Wake an older candidate while B is stalled: the live selector changes,
    // but the held request and its eventual completion owner must not.
    exu_rou='0;
    exu_rou.valid=1;
    exu_rou.prd=9;
    exu_rou.result=XLEN'('h80002020);
    tick(1);
    exu_rou.valid = 0;
    repeat (5) begin
      tick(1);
      check(exu_lsu.rvalid_b && exu_lsu.raddr_b == XLEN'('h80003040),
            "B changed payload under backpressure");
    end
    exu_lsu.rready_b=1;
    exu_lsu.rdata_b=XLEN'('h13579bdf);
    #1;
    // A non-head B response broadcasts its captured owner immediately; the
    // entry stays complete only for in-order retirement.
    check(
        exu_ioq_bcast.valid && exu_ioq_bcast.dest == 2 && exu_ioq_bcast.result == XLEN'('h13579bdf),
        "B response did not complete its owner");
    tick(1);
    exu_lsu.rready_b = 0;
    check(dut.ioq_complete[2] && !dut.ioq_complete[1],
          "B completed the live selector instead of the captured owner");
    check(exu_lsu.rvalid_b && exu_lsu.raddr_b == XLEN'('h80002020),
          "B did not refill with the newly ready older load");
    tick(1);
    check(exu_lsu.rvalid_b && exu_lsu.raddr_b == XLEN'('h80002020),
          "B refill changed under backpressure");

    exu_lsu.rready=1;
    exu_lsu.rdata=XLEN'('h11112222);
    exu_lsu.rready_b=1;
    exu_lsu.rdata_b=XLEN'('h33334444);
    #1;
    check(
        exu_ioq_bcast.valid && exu_ioq_bcast.dest == 0 && exu_ioq_bcast.result == XLEN'('h11112222),
        "A head response missing");
    tick(1);
    exu_lsu.rready=0;
    exu_lsu.rready_b=0;
    check(!exu_lsu.rvalid_b, "B outlived completed A miss");
    check(
        exu_ioq_bcast.valid && exu_ioq_bcast.dest == 1 && exu_ioq_bcast.result == XLEN'('h33334444),
        "wrong simultaneous B result");
    tick(1);
    check(!exu_ioq_bcast.valid, "duplicate completion");

    csr_bcast.dmmu_en = 0;
    csr_bcast.priv = `RAPT_PRIV_M;
    // A flushed B owner must ignore a late response. If A instead completes
    // while B is still pending, B becomes the IOQ head and completes directly
    // without being cancelled and replayed through A.
    for (int scenario = 0; scenario < 2; scenario++) begin
      cmu_bcast.flush_pipe = 1;
      tick(1);
      cmu_bcast.flush_pipe=0;
      cmu_bcast.rob_head=0;
      enqueue(0, XLEN'('h80004000));
      await_a(XLEN'('h80004000));
      enqueue(1, XLEN'('h80005000));
      tick(1);
      check(exu_lsu.rvalid_b, "second B request missing");
      if (scenario == 0) cmu_bcast.flush_pipe = 1;
      else exu_lsu.rready = 1;
      tick(1);
      cmu_bcast.flush_pipe=0;
      exu_lsu.rready=0;
      if (scenario == 0) begin
        check(!exu_lsu.rvalid_b, "flushed B request remained active");
        exu_lsu.rready_b = 1;
        tick(1);
        exu_lsu.rready_b = 0;
        check(!dut.ioq_complete[1], "late B response completed flushed probe");
        check(!exu_ioq_bcast.valid, "flush resurrected completion");
      end else begin
        check(exu_lsu.rvalid_b && exu_lsu.raddr_b == XLEN'('h80005000),
              "B owner was cancelled when it became the IOQ head");
        exu_lsu.rdata_b = XLEN'('h2468ace0);
        exu_lsu.rready_b = 1;
        #1;
        check(
            exu_ioq_bcast.valid && exu_ioq_bcast.dest == 1
              && exu_ioq_bcast.result == XLEN'('h2468ace0),
            "head B response did not complete directly");
        tick(1);
        exu_lsu.rready_b = 0;
        check(!dut.ioq_complete[1], "head B response was redundantly captured");
        check(!exu_ioq_bcast.valid, "head B completion was duplicated");
      end
    end
    cmu_bcast.flush_pipe = 1;
    tick(1);
    cmu_bcast.flush_pipe=0;
    cmu_bcast.rob_head=0;
    enqueue(0, XLEN'('h80006000));
    await_a(XLEN'('h80006000));
    enqueue(1, XLEN'('h80007000), 0, 1);
    if (XLEN == 64) begin
      // RV64 carries the whole FLD payload on either lane, like LD.
      for (int n = 0; n < 8 && !exu_lsu.rvalid_b; n++) tick(1);
      check(exu_lsu.rvalid_b && exu_lsu.raddr_b == XLEN'('h80007000),
            "RV64 FLD did not use the B lane");
      exu_lsu.rdata_b = XLEN'(64'hfedcba9876543210);
      exu_lsu.rready_b = 1;
      #1;
      check(
          exu_ioq_bcast.valid && exu_ioq_bcast.fp_wen && exu_ioq_bcast.dest == 1
            && exu_ioq_bcast.fp_result == 64'hfedcba9876543210,
          "RV64 FLD B response lost FPR write");
      tick(1);
      exu_lsu.rready_b = 0;
      exu_lsu.rready = 1;
      tick(1);
      exu_lsu.rready = 0;
      check(!(exu_ioq_bcast.valid && exu_ioq_bcast.dest == 1), "RV64 FLD write was duplicated");
    end else begin
      repeat (4) begin
        tick(1);
        check(!exu_lsu.rvalid_b, "FLD used B without a FP64 response payload");
      end
      exu_lsu.rready = 1;
      tick(1);
      exu_lsu.rready = 0;
      await_a(XLEN'('h80007000));
      check(exu_lsu.fp_rdata64_req, "FLD fallback lost its 64-bit request");
      exu_lsu.fp_rdata64=64'hfedcba9876543210;
      exu_lsu.rready=1;
      #1;
      // FP load results reach the FPR through the memory completion, which the
      // ROB owner (dest) maps to the architectural FP destination.
      check(exu_ioq_bcast.valid && exu_ioq_bcast.fp_wen && exu_ioq_bcast.dest == 1,
            "FLD fallback lost FPR write identity");
      check(exu_ioq_bcast.fp_result == 64'hfedcba9876543210, "FLD fallback lost FPR data");
      tick(1);
      exu_lsu.rready = 0;
      check(!exu_ioq_bcast.valid, "FLD fallback write was duplicated");
    end
    $display("PASS: registered HUM ownership/backpressure/flush/FP64 XLEN=%0d", XLEN);
    $finish;
  end
  initial begin
    #20000;
    $fatal(1, "HUM request-stage timeout");
  end
endmodule

// ---- tb_mmio_load_retry ----
// Regression for the CU08 Linux hang: a younger translated MMIO load owns
// request A when the older load's address dependency becomes ready.
module tb_mmio_load_retry;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] RamVA = XLEN'('hc0001000);
  localparam logic [XLEN-1:0] IoVA = XLEN'('ha0281004);
  `include "tb_ioq_harness.svh"

  initial begin
    init_ioq_inputs(1'b1);
    tick(3);
    reset = 0;
    csr_bcast.dmmu_en = 1;
    csr_bcast.menvcfg_pbmte = 0;
    cmu_bcast.rob_head = 3;
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].pr1 = 9;
    dispatch[0].prd = 10;
    dispatch[0].uop.rd = 10;
    dispatch[0].dest = 3;
    dispatch[1] = '0;
    dispatch[1].uop.execute.memory.load = 1;
    dispatch[1].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[1].op1 = IoVA;
    dispatch[1].prd = 11;
    dispatch[1].uop.rd = 11;
    dispatch[1].dest = 4;
    disp.accept[0] = 1;
    disp.accept[1] = 1;
    tick(1);
    disp.accept[0] = 0;
    disp.accept[1] = 0;
    for (int c = 0; c < 20 && !exu_lsu.rvalid; c++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == IoVA && !exu_lsu.ordered,
          "younger translated load did not issue out of order");

    // Address-producing completion arrives after the younger request owns A.
    exu_wb_mul.valid = 1;
    exu_wb_mul.prd = 9;
    exu_wb_mul.result = RamVA;
    tick(1);
    exu_wb_mul.valid = 0;
    check(dut.ioq_pr1[0] == 0, "older address dependency did not wake");

    // Translation discovers MMIO: release A, but neither complete nor wake.
    exu_lsu.rretry = 1;
    check(!exu_ioq_bcast.valid, "retry completed MMIO");
    tick(1);
    exu_lsu.rretry = 0;
    check(!dut.ioq_complete[1], "retry marked the entry complete");
    for (int c = 0; c < 40; c++) begin
      if (exu_lsu.rvalid && exu_lsu.raddr == RamVA) begin
        break;
      end
      check(!exu_lsu.ordered, "younger MMIO acquired premature ordering permit");
      check(!exu_ioq_bcast.valid, "blocked MMIO generated an architectural completion or wakeup");
      tick(1);
    end
    check(exu_lsu.rvalid && exu_lsu.raddr == RamVA,
          "older ready RAM load blocked behind younger unordered MMIO request");
    exu_lsu.rdata = XLEN'('h12345678);
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
    for (int c = 0; c < 20 && dut.ioq_head == 0; c++) tick(1);
    check(dut.ioq_head == 1, "older RAM load did not complete");
    repeat (4) begin
      check(!exu_lsu.rvalid, "deferred MMIO retried before ROB head");
      tick(1);
    end
    cmu_bcast.rob_head = 4;
    for (int c = 0; c < 20 && !exu_lsu.rvalid; c++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == IoVA && exu_lsu.ordered,
          "deferred MMIO did not retry with ordering permit");
    exu_lsu.rdata = 7;
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
    for (int c = 0; c < 20 && dut.ioq_valid != 0; c++) tick(1);
    check(dut.ioq_valid == 0, "retried MMIO did not complete");
    $display("PASS: older RAM then ordered MMIO retry XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_retry_order ----
// A load that gives its request back reads again later. A younger load of the
// same bytes must not read before it. A load of other bytes must not wait.
`include "rapt.svh"
`include "rapt_if.svh"
module tb_ioq_retry_order;
  localparam int XLEN = `RAPT_XLEN;
  localparam logic [XLEN-1:0] Same = XLEN'('h80001000);
  localparam logic [XLEN-1:0] Other = XLEN'('h80002040);
  `include "tb_ioq_harness.svh"

  // The second request port only looks up hits. It finds none here.
  assign exu_lsu.rretry_b = exu_lsu.rvalid_b;

  task automatic enqueue(input int owner, input logic [XLEN-1:0] addr, input bit late);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = `RAPT_ALU_LW__;
    dispatch[0].op1 = late ? '0 : addr;
    dispatch[0].pr1 = late ? 9 : 0;
    dispatch[0].prd = 10 + owner;
    dispatch[0].uop.rd = 10 + owner;
    dispatch[0].dest = rapt_pkg::rob_index_t'(owner);
    disp.accept[0] = 1;
    tick(1);
    disp.accept[0] = 0;
  endtask

  task automatic await_request(input logic [XLEN-1:0] addr, input int entry, input string message);
    for (int c = 0; c < 20 && !exu_lsu.rvalid; c++) tick(1);
    check(exu_lsu.rvalid && exu_lsu.raddr == addr && int'(dut.load_req_idx_q) == entry, message);
  endtask

  task automatic complete(input logic [XLEN-1:0] data);
    exu_lsu.rdata = data;
    exu_lsu.rready = 1;
    tick(1);
    exu_lsu.rready = 0;
  endtask

  // The address of the younger load is known before the retry (wake_at < 0),
  // or arrives wake_at cycles after the start of the retry.
  task automatic scenario(input int wake_at);
    reset = 1;
    cmu_bcast.rob_head = 2;
    tick(3);
    reset = 0;
    enqueue(3, Same, 0);
    enqueue(4, Same, wake_at >= 0);
    await_request(Same, 0, "first load did not issue");
    tick(4);
    for (int c = 0; c < 12; c++) begin
      exu_lsu.rretry = c == 0;
      exu_wb_mul.valid = c == wake_at;
      exu_wb_mul.prd = 9;
      exu_wb_mul.result = Same;
      #1;
      check(c == 0 || !exu_lsu.rvalid, "younger load of the same bytes overtook a retry");
      tick(1);
    end
    enqueue(5, Other, 0);
    await_request(Other, 2, "load of other bytes waits for a retry");
    complete(7);
    cmu_bcast.rob_head = 3;
    await_request(Same, 0, "oldest load did not issue again");
    check(exu_lsu.ordered, "retried load issued without its ordering permit");
    complete(1);
    cmu_bcast.rob_head = 4;
    await_request(Same, 1, "younger load did not follow");
    complete(2);
    cmu_bcast.rob_head = 5;
    for (int c = 0; c < 20 && dut.ioq_valid != 0; c++) tick(1);
    check(dut.ioq_valid == 0, "loads did not complete");
  endtask

  initial begin
    init_ioq_inputs(1'b0);
    for (int wake_at = -1; wake_at < 4; wake_at++) scenario(wake_at);
    $display("PASS: loads of the same bytes stay in order around a retry XLEN=%0d", XLEN);
    $finish;
  end
endmodule

// ---- tb_ioq_mshr_alias ----
`include "tb_l1d_unused_release_ports.svh"

// The oldest store resolves on the replay of a younger load. A byte store
// cannot forward the whole word. If the SQ masks the outstanding A request,
// the cache holds its buffered response and the store cannot drain.
module tb_ioq_mshr_alias;
  import rapt_pkg::*;
  localparam int XLEN = `RAPT_XLEN;
  localparam int LastByte = XLEN / 8 - 1;
  localparam int Words = `RAPT_CACHE_LINE_BYTES / (XLEN / 8);
  localparam logic [XLEN-1:0] Addr = XLEN'('h80000000);
  localparam logic [XLEN-1:0] OldData = XLEN'('h12345678);
  completion_t producer;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  l1d_bus_if l1d_bus ();
  rou_lsu_if rou_lsu ();
  dpu_ioq_if disp_ioq ();
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t completion[CompletionPorts], exu_ioq_bcast;
  completion_t local_fp_wake[CompletionPorts];
  logic pmu_sq_full;
  assign local_fp_wake = '{default: '0};
  for (genvar p = 0; p < CompletionPorts; p++) begin : g_completion
    assign completion[p] = p == 0 ? producer : p == completion_memory_port(
        CoreConfig
    ) ? exu_ioq_bcast : '0;
  end
  `include "tb_lsu_integer_reads.svh"
rapt_lsu #(
      .LateOperands(1'b1),
      .WithCoherentDma(1'b1)
  ) dut (
      .int_source_regs(test_int_sources),
      .operand_read_address(test_operand_address),
      .operand_read_value(test_operand_value),
      .operand_read_valid(test_operand_valid),
      .wb_accept(1'b1),
      .cancel_pending(1'b0),
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .lsu_younger_busy(),
      .*
  );
  rapt_l1d #(
      .WriteBack(1),
      .LineRefill(1),
      .L1D_LEN(2),
      .L1D_SIZE(4),
      .L1D_N_WAYS(1)
  ) cache (
      .dma_hold_i(1'b0),
      .dma_busy_o(),
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0),
      .coherent_request(1'b0),
      .coherent_write(1'b0),
      .coherent_ready(),
      .writeback_idle(),
      .writeback_error(),
      .writeback_drain(1'b0),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      `TB_L1D_UNUSED_RELEASE_PORTS,
      .clock,
      .reset,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .exu_l1d,
      .l1d_bus,
      .coherent_addr('0),
      .writeback_cbo_done(),
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0)
  );
  `include "tb_common.svh"
  `include "tb_core_bcast_defaults.svh"

  bit pending, replayed, stored, loaded, split;
  logic [XLEN-1:0] store_addr;
  wire [XLEN-1:0] expected = split ? XLEN'('h56) : XLEN'('h12345655);
  int requests;
  assign l1d_bus.rready = !reset;
  assign l1d_bus.idle = !pending;
  assign l1d_bus.rerr = 0;
  assign l1d_bus.ptw_rerr = 0;
  assign l1d_bus.ptw_rvalid = 0;
  assign l1d_bus.wready = 0;
  assign l1d_bus.werr = 0;
  assign l1d_bus.posted_busy = 0;
  assign l1d_bus.posted_error = 0;
  assign l1d_bus.posted_error_addr = 0;
  assign l1d_bus.difftest_skip = 0;

  always @(posedge clock) begin
    if (reset) begin
      pending <= 0;
      replayed <= 0;
      stored <= 0;
      loaded <= 0;
      requests <= 0;
    end else begin
      if (l1d_bus.arvalid && l1d_bus.rready) begin
        check(l1d_bus.ar_mshr && l1d_bus.araddr == Addr && !pending, "unexpected refill");
        pending <= 1;
        requests <= requests + 1;
      end
      if (l1d_bus.rvalid && l1d_bus.rlast) pending <= 0;
      if (cache.mshr_complete) begin
        // Only the first buffered lookup races the unresolved store. A
        // fresh lookup after the SQ drains must never be poisoned.
        check(dut.u_ioq.spec_kill_live[1] == (!replayed && !split), "wrong byte alias verdict");
        replayed <= 1;
      end
      if (exu_ioq_bcast.valid) begin
        check(!exu_ioq_bcast.trap, "unexpected memory fault");
        if (exu_ioq_bcast.dest == 3) begin
          check(!stored && exu_ioq_bcast.wen, "invalid store completion");
          stored <= 1;
        end else begin
          check(exu_ioq_bcast.dest == 4 && stored && !loaded, "load completion owner");
          check(exu_ioq_bcast.result == expected, "stale MSHR data escaped");
          loaded <= 1;
        end
      end
    end
  end

  task automatic run_case(input bit split_store);
    reset = 1;
    split = split_store;
    store_addr = split ? Addr + XLEN'(LastByte) : Addr;
    producer = '0;
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b0);
    dispatch = '{default: '0};
    disp_ioq.accept = '{default: 0};
    rou_lsu.store = 0;
    rou_lsu.valid = 0;
    rou_lsu.dest = 0;
    rou_lsu.sq_vaddr = 0;
    rou_lsu.pc = 0;
    rou_lsu.second_store = '0;
    rou_lsu.second_dest = '0;
    rou_lsu.second_sq_vaddr = '0;
    pmp_update.addr_we = 0;
    pmp_update.addr_idx = 0;
    pmp_update.raw_addr = 0;
    pmp_update.napot_mask = 0;
    pmp_update.cfg_we = 0;
    pmp_update.cfg_r = 0;
    pmp_update.cfg_w = 0;
    pmp_update.cfg_x = 0;
    pmp_update.cfg_l = 0;
    pmp_update.mode_off = '1;
    pmp_update.mode_tor = 0;
    pmp_update.mode_na4 = 0;
    pmp_update.mode_napot = 0;
    l1d_bus.rvalid = 0;
    l1d_bus.r_mshr = 1;
    l1d_bus.r_mshr_id = 0;
    l1d_bus.rdata = 0;
    l1d_bus.rlast = 0;
    repeat (4) @(negedge clock);
    reset = 0;
    cmu_bcast.rob_head = 3;

    dispatch[0].uop.execute.memory.store = 1;
    dispatch[0].uop.execute.int_op.alu = split ? 6'(`RAPT_SH_WSTRB) : 6'(`RAPT_SB_WSTRB);
    dispatch[0].pr1 = 8;
    dispatch[0].op2 = 'h55;
    dispatch[0].dest = 3;
    disp_ioq.accept[0] = 1;
    tick(1);
    dispatch[0] = '0;
    dispatch[0].uop.execute.memory.load = 1;
    dispatch[0].uop.execute.int_op.alu = split ? 6'(`RAPT_ALU_LBU_) : 6'(`RAPT_ALU_LW__);
    dispatch[0].op1 = Addr + XLEN'(split);
    dispatch[0].prd = 7;
    dispatch[0].uop.rd = 7;
    dispatch[0].dest = 4;
    tick(1);
    disp_ioq.accept[0] = 0;
    tick($urandom_range(100, 50));
    check(pending && dut.u_ioq.ioq_miss_wait[1], "speculative miss did not park");

    // The first beat wakes the parked load. Its replay enters A on the
    // edge that wakes the store base, one cycle before the AGU resolves it.
    l1d_bus.rdata = OldData;
    l1d_bus.rvalid = 1;
    tick(1);
    l1d_bus.rvalid = 0;
    producer.valid = 1;
    producer.prd = 8;
    producer.result = store_addr;
    tick(1);
    producer = '0;
    for (int n = 0; n < 32 && !stored; n++) tick(1);
    check(replayed && stored, "missing buffered alias replay or store");
    rou_lsu.valid = 1;
    rou_lsu.store = 1;
    rou_lsu.dest = 3;
    rou_lsu.sq_vaddr = store_addr;
    tick(1);
    rou_lsu.valid = 0;
    rou_lsu.store = 0;
    cmu_bcast.rob_head = 4;
    for (int w = 1; w < Words; w++) begin
      tick(2);
      l1d_bus.rvalid = 1;
      l1d_bus.rlast = w == Words - 1;
      tick(1);
      l1d_bus.rvalid = 0;
    end
    tick(100);
    if (!rou_lsu.sq_empty || !loaded || pending || requests != 1)
      $fatal(
          1,
          "No progress: L1D=%0d A=%b cache_req=%b store=%b loaded=%b requests=%0d",
          cache.l1d_state,
          dut.exu_lsu.rvalid,
          lsu_l1d.rvalid,
          lsu_l1d.wvalid,
          loaded,
          requests
      );
  endtask

  initial begin
    run_case(0);
    // SH straddles the word boundary. LBU at byte one is independent in
    // the IOQ, but the SQ blocks both words of a split store until drain.
    run_case(1);
    $display("PASS: IOQ speculative alias during MSHR replay RV%0d", XLEN);
    $finish;
  end
endmodule
