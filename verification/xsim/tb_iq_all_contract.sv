`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_iq_cdb_wake ----
// Compare BRQ-style same-cycle wake with ALQ-style registered wake. Both
// consume the producer's CDB value, but only ComboCdbWake may issue before
// the capture edge. A mismatched CDB tag must leave the operand blocked.
module tb_iq_cdb_wake #(
    parameter bit ComboCdbWake = 1'b1,
    parameter int HoldCycles = 1
);
  import rapt_pkg::*;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t completion[CompletionPorts];
  issue_packet_t issue[1];
  dpu_iq_if #(.RS_SIZE(4)) disp ();
  cmu_bcast_if cmu_bcast ();
  logic issue_enable;
  logic [2:0] occupancy;
  rapt_iq #(
      .IQ_SIZE(4),
      .NumIssuePorts(1),
      .ComboCdbWake(ComboCdbWake)
  ) dut (
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .clock,
      .reset,
      .dispatch,
      .completion,
      .disp,
      .cmu_bcast,
      .combo_source(completion),
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .local_operand_wake('{default: '0}),
      .resource_ready('1)
  );
  assign disp.rs_idx[0] = disp.free_idx[0];
  assign disp.rs_idx[1] = disp.free_idx[1];
  task automatic tick;
    @(negedge clock);
  endtask
  initial begin
    disp.accept = '{default: 0};
    dispatch = '{default: '0};
    completion = '{default: '0};
    issue_enable = 1;
    cmu_bcast.flush_pipe = 0;
    repeat (3) tick();
    reset = 0;

    dispatch[0] = '0;
    dispatch[0].uop.schedule.issue_ports = 1;
    dispatch[0].pr1 = phys_reg_t'(5);
    dispatch[0].pr2 = '0;
    dispatch[0].op1 = '0;
    dispatch[0].op2 = $bits(dispatch[0].op2)'('h1111);
    dispatch[0].prd = '0;
    dispatch[0].dest = 3;
    dispatch[0].generation = 1;
    disp.accept[0] = 1;
    tick();
    disp.accept[0] = 0;
    dispatch[0] = '0;
    tick();
    #1;
    if (issue[0].valid) $fatal(1, "issued before producer CDB");
    completion[0].valid = 1;
    completion[0].prd = phys_reg_t'(6);
    #1;
    if (issue[0].valid) $fatal(1, "wrong CDB tag released operand");

    completion[0].valid = 1;
    completion[0].prd = phys_reg_t'(5);
    completion[0].result = $bits(completion[0].result)'('h1234_5678);
    completion[0].dest = 7;
    completion[0].generation = 1;
    #1;
    if (ComboCdbWake) begin
      if (!issue[0].valid) $fatal(1, "CDB wake did not issue this cycle");
    end else begin
      if (issue[0].valid) $fatal(1, "registered wake issued before the capture edge");
      tick();
      completion[0].valid = 0;
      #1;
      if (!issue[0].valid) $fatal(1, "registered wake did not issue after the capture edge");
    end
    if (issue[0].op1 != $bits(issue[0].op1)'('h1234_5678))
      $fatal(1, "CDB value missing on issue op1");
    if (issue[0].op2 != $bits(issue[0].op2)'('h1111)) $fatal(1, "ready op2 was overwritten");
    if (issue[0].dest != 3) $fatal(1, "issue identity changed");

    tick();
    completion = '{default: '0};
    tick();
    dispatch[0] = '0;
    dispatch[0].uop.schedule.issue_ports = 1;
    dispatch[0].pr1 = phys_reg_t'(11);
    dispatch[0].dest = 10;
    disp.accept[0] = 1;
    tick();
    disp.accept[0] = 0;
    issue_enable = 0;
    completion[0].valid = 1;
    completion[0].prd = phys_reg_t'(11);
    completion[0].result = 'h13572468;
    tick();
    completion[0].valid = 0;
    repeat (HoldCycles) tick();
    issue_enable = 1;
    #1;
    if (!issue[0].valid || issue[0].op1 != `RAPT_XLEN'('h13572468))
      $fatal(1, "unselected consumer lost a one-cycle CDB wake");
    $display("PASS: IQ CDB wake XLEN=%0d combo=%0d hold=%0d", `RAPT_XLEN, ComboCdbWake, HoldCycles);
    $finish;
  end
endmodule

// ---- tb_iq_local_wake ----
// A local producer is seen by resident data registers one edge before the
// global broadcast. A coincident integer write also bypasses into allocation.
module tb_iq_local_wake;
  import rapt_pkg::*;
`ifdef RAPT_TEST_LOCAL_MEMORY_WAKE
  localparam int LocalWakePort = rapt_pkg::completion_memory_port(rapt_pkg::CoreConfig);
`else
  localparam int LocalWakePort = 0;
`endif

  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t accepted[CompletionPorts], completion[CompletionPorts];
  completion_t local_operand_wake[CompletionPorts];
  issue_packet_t issue[1];
  dpu_iq_if #(.RS_SIZE(4)) disp ();
  cmu_bcast_if cmu_bcast ();
  logic issue_enable = 0, resource_ready = 1;
  rob_index_t head = 0;
  logic [2:0] occupancy;
  for (genvar p = 0; p < CompletionPorts; p++) begin : g_completion
    rapt_completion_stage stage (
        .clock,
        .reset,
        .flush(cmu_bcast.flush_pipe),
        .accepted(accepted[p]),
        .completion(completion[p])
    );
    assign local_operand_wake[p] = (p < IntegerIssuePorts || p == LocalWakePort) ? accepted[p] : '0;
  end
  for (genvar s = 0; s < DispatchWidth; s++) assign disp.rs_idx[s] = disp.free_idx[s];
  rapt_iq #(
      .IQ_SIZE(4),
      .NumIssuePorts(1),
      .ComboCdbWake(1'b0),
      .HeadVectorIssue(1'b1),
      .LocalOperandWake(1'b1)
  ) dut (
      .clock,
      .reset,
      .completion,
      .local_operand_wake,
      .dispatch,
      .disp,
      .cmu_bcast,
      .cancel_valid(1'b0),
      .cancel_head(head),
      .cancel_owner('0),
      .combo_source(completion),
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .resource_ready
  );
  task automatic tick;
    @(negedge clock);
  endtask
  task automatic offer(input int tag1, input int tag2, input int owner);
    dispatch[0] = '0;
    dispatch[0].uop.schedule.issue_ports = 1;
    dispatch[0].dest = $bits(dispatch[0].dest)'(owner);
    dispatch[0].generation = 1;
    dispatch[0].pr1 = phys_reg_t'(tag1);
    dispatch[0].pr2 = phys_reg_t'(tag2);
    dispatch[0].op1 = 'h55;
    dispatch[0].op2 = 'h66;
    disp.accept[0] = 1;
    #1;
    if (!disp.free_found[0]) $fatal(1, "local-wake fixture exhausted queue");
  endtask
  task automatic producer(input int port_id, input int tag, input logic [`RAPT_XLEN-1:0] value,
                          input int owner = 12);
    accepted[port_id] = '0;
    accepted[port_id].valid = 1;
    accepted[port_id].prd = phys_reg_t'(tag);
    accepted[port_id].rd = arch_reg_t'(tag == 0 ? 0 : 1);
    accepted[port_id].result = value;
    accepted[port_id].dest = $bits(dispatch[0].dest)'(owner);
    accepted[port_id].generation = 1;
  endtask
  task automatic stop_offer;
    disp.accept = '{default: 0};
    dispatch = '{default: '0};
  endtask
  task automatic expect_issue(input int owner, input logic [`RAPT_XLEN-1:0] op1,
                              input logic [`RAPT_XLEN-1:0] op2);
    #1;
    if (!issue[0].valid || issue[0].dest != $bits(
            dispatch[0].dest
        )'(owner) || issue[0].op1 != op1 || issue[0].op2 != op2)
      $fatal(
          1,
          "incorrect issue owner/data: valid=%b owner=%0d op1=%h op2=%h",
          issue[0].valid,
          issue[0].dest,
          issue[0].op1,
          issue[0].op2
      );
  endtask
  task automatic retire_and_empty;
    tick();
    tick();
    #1;
    if (occupancy != 0 || issue[0].valid) $fatal(1, "late global copy resurrected owner");
    issue_enable = 0;
  endtask
  initial begin
    stop_offer();
    accepted = '{default: '0};
    cmu_bcast.flush_pipe = 0;
    repeat (3) tick();
    reset = 0;

    offer(5, 0, 3);
    tick();
    stop_offer();
    issue_enable = 1;
    producer(LocalWakePort, 5, 'h12345678);
    #1;
    if (issue[0].valid) $fatal(1, "local wake entered combinational issue selection");
    tick();
    accepted = '{default: '0};
    expect_issue(3, 'h12345678, 'h66);
    retire_and_empty();

    // Integer allocation captures its concurrent local write. The memory
    // port waits for the registered completion to avoid a load-to-issue path.
    offer(6, 0, 4);
    producer(LocalWakePort, 6, 'habcdef01);
    issue_enable = 1;
    tick();
    stop_offer();
    accepted = '{default: '0};
    if (LocalWakePort == rapt_pkg::completion_memory_port(rapt_pkg::CoreConfig)) begin
      #1;
      if (issue[0].valid) $fatal(1, "allocation bypassed the registered load completion");
      tick();
    end
    expect_issue(4, 'habcdef01, 'h66);
    retire_and_empty();

    offer(7, 8, 5);
    tick();
    stop_offer();
    producer(LocalWakePort, 7, 'h7777);
    tick();
    accepted = '{default: '0};
    producer(1, 8, 'h8888);
    tick();
    accepted = '{default: '0};
    repeat (2) tick();
    issue_enable = 1;
    expect_issue(5, 'h7777, 'h8888);
    retire_and_empty();

    offer(9, 0, 6);
    tick();
    stop_offer();
    producer(LocalWakePort, 9, 'hdead);
    cmu_bcast.flush_pipe = 1;
    tick();
    accepted = '{default: '0};
    cmu_bcast.flush_pipe = 0;
    issue_enable = 1;
    repeat (2) tick();
    #1;
    if (occupancy != 0 || issue[0].valid || completion[LocalWakePort].valid)
      $fatal(1, "flush retained local/global completion or queue owner");
    issue_enable = 0;
    offer(9, 0, 7);
    tick();
    stop_offer();
    producer(LocalWakePort, 9, 'hbeef);
    tick();
    accepted = '{default: '0};
    issue_enable = 1;
    expect_issue(7, 'hbeef, 'h66);
    retire_and_empty();

    offer(10, 0, 8);
    dispatch[0].dep_valid[0] = 1;
    dispatch[0].dep_tag[0] = $bits(dispatch[0].dest)'(11);
    dispatch[0].dep_generation[0] = 1;
    tick();
    stop_offer();
    producer(LocalWakePort, 10, 'h1010, 11);
    issue_enable = 1;
    tick();
    accepted = '{default: '0};
    #1;
    if (issue[0].valid) $fatal(1, "local data wake bypassed global completion dependency");
    tick();
    expect_issue(8, 'h1010, 'h66);
    retire_and_empty();

    offer(0, 0, 9);
    tick();
    stop_offer();
    producer(LocalWakePort, 0, 'hbad);
    tick();
    accepted = '{default: '0};
    issue_enable = 1;
    expect_issue(9, 'h55, 'h66);
    retire_and_empty();
`ifdef RAPT_V_EXTENSION
    // A ready scalar can pass a vector whose head grant is still pending.
    head = 10;
    offer(0, 0, 11);
    dispatch[0].uop.execute.vector = 1;
    tick();
    stop_offer();
    issue_enable = 1;
    #1;
    if (issue[0].valid) $fatal(1, "vector issued before reaching the ROB head");
    offer(0, 0, 12);
    tick();
    stop_offer();
    expect_issue(12, 'h55, 'h66);
    tick();
    head = 11;
    resource_ready = 0;
    #1;
    if (issue[0].valid) $fatal(1, "vector issued while the VPU was busy");
    resource_ready = 1;
    expect_issue(11, 'h55, 'h66);
    retire_and_empty();
`endif
    $display(
        "PASS: resident local wake, allocation handoff, duplicate global packet, backpressure, flush/reuse, control dependency and zero tag XLEN=%0d",
        `RAPT_XLEN);
    $finish;
  end
endmodule

// ---- tb_iq_reclaim_random ----
module tb_iq_reclaim_random #(
    parameter int Entries = 7,
    parameter bit Rebalance = 0,
    parameter bit InOrder = 0,
    parameter bit CheckOperandIndependence = 0,
    parameter bit ReclaimOnIssue = 1,
    parameter int Ports = rapt_pkg::IntegerIssuePorts,
    parameter int LastIssuePort = Ports - 1
);
  import rapt_pkg::*;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t completion[CompletionPorts];
  issue_packet_t issue[Ports];
  dpu_iq_if #(.RS_SIZE(Entries)) disp ();
  cmu_bcast_if cmu_bcast ();
  logic [Ports-1:0] issue_enable;
  logic [$clog2(Entries):0] occupancy;
  rapt_iq #(
      .IQ_SIZE(Entries),
      .NumIssuePorts(Ports),
      .LastIssuePort(LastIssuePort),
      .IN_ORDER_ISSUE(InOrder),
      .RebalancePorts(Rebalance),
      .ReclaimOnIssue(ReclaimOnIssue)
  ) dut (
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .clock,
      .reset,
      .dispatch,
      .completion,
      .disp,
      .cmu_bcast,
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .local_operand_wake('{default: '0}),
      .combo_source('{default: '0}),
      .resource_ready('1)
  );
  for (genvar s = 0; s < DispatchWidth; s++) assign disp.rs_idx[s] = disp.free_idx[s];
  int paired_issues = 0;
  if (CheckOperandIndependence) begin : g_pair
    dispatch_slot_t shadow_dispatch[DispatchWidth];
    completion_t shadow_completion[CompletionPorts];
    issue_packet_t shadow_issue[Ports];
    dpu_iq_if #(.RS_SIZE(Entries)) shadow_disp ();
    logic [$clog2(Entries):0] shadow_occupancy;
    rapt_iq #(
        .IQ_SIZE(Entries),
        .NumIssuePorts(Ports),
        .LastIssuePort(LastIssuePort),
        .IN_ORDER_ISSUE(InOrder),
        .RebalancePorts(Rebalance),
        .ReclaimOnIssue(ReclaimOnIssue)
    ) shadow (
        .cancel_valid(1'b0),
        .cancel_head('0),
        .cancel_owner('0),
        .clock,
        .reset,
        .dispatch(shadow_dispatch),
        .completion(shadow_completion),
        .disp(shadow_disp),
        .cmu_bcast,
        .issue_enable,
        .issue(shadow_issue),
        .occ_o(shadow_occupancy),
        .pmu_iq_full()
    ,
        .local_operand_wake('{default: '0}),
        .combo_source('{default: '0}),
        .resource_ready('1)
    );
    for (genvar s = 0; s < DispatchWidth; s++) begin
      assign shadow_disp.accept[s] = disp.accept[s];
      assign shadow_disp.rs_idx[s] = disp.rs_idx[s];
      always_comb begin
        shadow_dispatch[s] = dispatch[s];
        shadow_dispatch[s].op1 = ~dispatch[s].op1;
        shadow_dispatch[s].op2 = ~dispatch[s].op2;
      end
    end
    for (genvar p = 0; p < CompletionPorts; p++)
    always_comb begin
      shadow_completion[p] = completion[p];
      shadow_completion[p].result = ~completion[p].result;
    end
    always @(posedge clock)
      if (!reset) begin
        assert (occupancy == shadow_occupancy)
        else $fatal(1, "operand-dependent IQ occupancy");
        for (int s = 0; s < DispatchWidth; s++) begin
          assert (disp.free_found[s] == shadow_disp.free_found[s]
            && disp.free_idx[s] == shadow_disp.free_idx[s])
          else $fatal(1, "operand-dependent IQ allocation");
        end
        for (int p = 0; p < Ports; p++) begin
          assert (issue[p].valid == shadow_issue[p].valid)
          else $fatal(1, "operand-dependent IQ issue timing");
          if (issue[p].valid) begin
            automatic issue_packet_t a = issue[p], b = shadow_issue[p];
            assert (a.op1 == ~b.op1 && a.op2 == ~b.op2)
            else $fatal(1, "shadow data capture/wakeup did not preserve differing operands");
            a.op1 = '0;
            a.op2 = '0;
            b.op1 = '0;
            b.op2 = '0;
            assert (a == b)
            else $fatal(1, "operand-dependent IQ issue identity");
            paired_issues++;
          end
        end
      end
  end
  typedef struct packed {
    bit valid, ready;
    int age;
    phys_reg_t source;
    issue_packet_t packet;
  } entry_t;
  entry_t model[Entries];
  int issued_per_port[Ports];
  int repair_count = 0, repair_reclaim_cycles = 0;
  int waiting_head_reads = 0, waiting_nonzero_head_reads = 0;
  int flush_head_reads = 0, reset_head_checks = 0;
  logic [31:0] rng = 32'h695f32b1;
  int
      next_id = 0,
      issued_count = 0,
      reclaimed_count = 0,
      multi_reclaimed = 0,
      flush_count = 0,
      wake_count = 0;
  function automatic logic [31:0] random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction
  function automatic xlen_t source_value(input phys_reg_t tag);
    return xlen_t'(64'hcdef_1234_0000_0000) | (xlen_t'(tag) * 13);
  endfunction
  always @(posedge clock)
    if (!reset) begin
      automatic logic [Entries-1:0] selected = '0, available = '0, reusable = '0;
      automatic int best = -1, free_index = -1, reclaims = 0;
      automatic int choice[Ports];
      automatic bit repaired = 0;
      for (int e = 0; e < Entries; e++) available[e] = !model[e].valid;
      // Check the pre-read contract even when no transfer is permitted. An
      // issued-packet-only scoreboard would also pass the old late-ready mux.
      if (InOrder && Ports == 1) begin
        automatic int head = -1;
        for (int e = 0; e < Entries; e++)
        if (model[e].valid && (head < 0 || model[e].age < model[head].age)) head = e;
        if (head >= 0) begin
          assert (issue[0].uop == model[head].packet.uop
              && issue[0].dest == model[head].packet.dest
              && issue[0].generation == model[head].packet.generation
              && issue[0].prd == model[head].packet.prd)
          else $fatal(1, "ordered head identity depends on issue readiness");
          if (cmu_bcast.flush_pipe) flush_head_reads++;
          if (!issue[0].valid) begin
            waiting_head_reads++;
            if (head != 0) waiting_nonzero_head_reads++;
          end
        end
      end
      // Independent age-number scheduler; no DUT age/selected state is read.
      for (int rank = 0; rank < Ports; rank++) begin
        int p;
        p = rank == Ports - 1 ? LastIssuePort : rank < LastIssuePort ? rank : rank + 1;
        best = -1;
        for (int e = 0; e < Entries; e++)
        if(!cmu_bcast.flush_pipe && model[e].valid && !selected[e]
            && (InOrder || (model[e].ready && issue_enable[p]
                && model[e].packet.uop.schedule.issue_ports[p]))
            && (best<0 || model[e].age<model[best].age))
          best = e;
        if (InOrder && best >= 0)
          if (!model[best].ready || !issue_enable[p]
              || !model[best].packet.uop.schedule.issue_ports[p])
            best = -1;
        choice[p] = best;
        if (best >= 0) selected[best] = 1;
      end
      // Model bounded augmentation using integer entry identities and ages,
      // not the DUT's age matrix, candidate vectors or generated stages.
      if (Rebalance && !InOrder && !cmu_bcast.flush_pipe)
        for (int p = 0; p < Ports; p++)
        if (issue_enable[p] && choice[p] < 0) begin
          automatic int replacement = -1, donor = -1;
          for (int e = 0; e < Entries; e++)
          if (model[e].valid && model[e].ready && !selected[e]) begin
            automatic int candidate_donor = -1;
            for (int d = 0; d < Ports; d++)
            if (candidate_donor < 0 && d != p && choice[d] >= 0)
              if (model[choice[d]].packet.uop.schedule.issue_ports[p] &&
                        model[e].packet.uop.schedule.issue_ports[d])
                candidate_donor = d;
            if (candidate_donor >= 0 &&
                    (replacement < 0 || model[e].age < model[replacement].age)) begin
              replacement = e;
              donor = candidate_donor;
            end
          end
          if (replacement >= 0) begin
            choice[p] = choice[donor];
            choice[donor] = replacement;
            selected[replacement] = 1;
            repair_count++;
            repaired = 1;
          end
        end
      for (int p = 0; p < Ports; p++) begin
        best = choice[p];
        assert (issue[p].valid == (best >= 0))
        else $fatal(1, "issue eligibility/order mismatch");
        if (best >= 0) begin
          assert (issue[p] == model[best].packet)
          else $fatal(1, "issued payload/value mismatch");
          selected[best] = 1;
          issued_count++;
          issued_per_port[p]++;
        end
      end
      reusable = ReclaimOnIssue ? selected : '0;
      // The free identity contract prefers old free entries over issuing ones.
      for (int s = 0; s < DispatchWidth; s++) begin
        free_index = -1;
        for (int e = Entries - 1; e >= 0; e--) if (available[e]) free_index = e;
        if (free_index >= 0) available[free_index] = 0;
        else begin
          for (int e = Entries - 1; e >= 0; e--) if (reusable[e]) free_index = e;
          if (free_index >= 0) reusable[free_index] = 0;
        end
        assert (disp.free_found[s] == (free_index >= 0))
        else $fatal(1, "free/reclaim capacity mismatch");
        if (free_index >= 0)
          assert (int'(disp.free_idx[s]) == free_index)
          else $fatal(1, "free/reclaim rank mismatch");
      end
      if (cmu_bcast.flush_pipe) begin
        foreach (model[e]) model[e] = '0;
        flush_count++;
      end else begin
        for (int s = 0; s < DispatchWidth; s++)
        if (disp.accept[s] && model[disp.rs_idx[s]].valid) begin
          assert (ReclaimOnIssue && selected[disp.rs_idx[s]])
          else $fatal(1, "overwrote non-issuing resident");
          reclaims++;
        end
        reclaimed_count += reclaims;
        if (repaired && reclaims > 0) repair_reclaim_cycles++;
        if (reclaims > 1) multi_reclaimed++;
        for (int e = 0; e < Entries; e++) begin
          if (selected[e]) model[e].valid = 0;
          if (model[e].valid && !model[e].ready)
            foreach (completion[p])
            if (completion[p].valid && completion[p].prd == model[e].source) begin
              model[e].packet.op1 = completion[p].result;
              model[e].ready = 1;
              wake_count++;
            end
        end
        for (int s = 0; s < DispatchWidth; s++)
        if (disp.accept[s]) begin
          automatic int e = int'(disp.rs_idx[s]);
          assert (!model[e].valid)
          else $fatal(1, "allocation collided with live entry");
          model[e] = '0;
          model[e].valid = 1;
          model[e].ready = dispatch[s].pr1 == 0;
          model[e].age = int'(dispatch[s].uop.pc);
          model[e].source = dispatch[s].pr1;
          model[e].packet.valid = 1;
          model[e].packet.uop = dispatch[s].uop;
          model[e].packet.op1 = dispatch[s].op1;
          model[e].packet.op2 = dispatch[s].op2;
          model[e].packet.prd = dispatch[s].prd;
          model[e].packet.dest = dispatch[s].dest;
          model[e].packet.generation = dispatch[s].generation;
        end
      end
      #1;
      best = 0;
      foreach (model[e]) best += int'(model[e].valid);
      assert (int'(occupancy) == best)
      else $fatal(1, "allocation/issue occupancy mismatch");
    end
  initial begin
    assert (Entries > 0 && Ports > 0 && Ports <= 16)
    else $fatal(1, "unsupported random harness dimensions");
    void'($value$plusargs("SEED=%d", rng));
    assert (rng != 0)
    else $fatal(1, "SEED must be nonzero");
    foreach (model[e]) model[e] = '0;
    disp.accept = '{default: 0};
    dispatch = '{default: '0};
    completion = '{default: '0};
    issue_enable = 0;
    cmu_bcast.flush_pipe = 0;
    repeat (3) @(negedge clock);
    reset = 0;
    for (int cycle = 0; cycle < 5000; cycle++) begin
      @(negedge clock);
      cmu_bcast.flush_pipe = cycle % 97 == 96;
      issue_enable = Ports'(random_word());
      completion = '{default: '0};
      // Wake a random waiting source; simultaneous allocation sees the same
      // forwarding that UOQ performs before passing a packet to the real IQ.
      begin
        automatic int e = int'(random_word() % Entries);
        if (model[e].valid && !model[e].ready) begin
          completion[0].valid = 1;
          completion[0].prd = model[e].source;
          completion[0].result = source_value(model[e].source);
        end
      end
      disp.accept = '{default: 0};
      #1;
      for (int s = 0; s < DispatchWidth; s++) begin
        dispatch[s] = '0;
        if (!cmu_bcast.flush_pipe && disp.free_found[s] && random_word() % 5 != 0) begin
          dispatch[s].uop.pc = xlen_t'(64'h1234_5678_0000_0000) | xlen_t'(next_id++);
          dispatch[s].uop.schedule.issue_ports = $bits(dispatch[s].uop.schedule.issue_ports)'(
              1 + random_word() % (2**Ports - 1));
          dispatch[s].op1 = xlen_t'(64'h1357_9bdf_0000_0000) | (xlen_t'(next_id) * xlen_t'(3));
          dispatch[s].op2 = xlen_t'(64'h2468_ace0_0000_0000) | (xlen_t'(next_id) + xlen_t'(1));
          dispatch[s].prd = phys_reg_t'(next_id % 97 + 1);
          dispatch[s].dest = rob_index_t'(next_id);
          dispatch[s].generation = $bits(dispatch[s].generation)'(next_id);
          dispatch[s].pr1 = random_word() % 3 == 0 ? phys_reg_t'(next_id % 97 + 1) : '0;
          if(dispatch[s].pr1!=0 && completion[0].valid && completion[0].prd==dispatch[s].pr1) begin
            dispatch[s].op1 = completion[0].result;
            dispatch[s].pr1 = 0;
          end
          disp.accept[s] = 1;
        end
      end
      if (InOrder && Ports == 1) begin
        // Pulse reset entirely between clock edges. It must suppress valid
        // immediately without steering the unqualified payload back to slot 0.
        automatic issue_packet_t before_reset = issue[0];
        reset = 1;
        #1;
        assert (!issue[0].valid && issue[0].uop == before_reset.uop
            && issue[0].dest == before_reset.dest
            && issue[0].generation == before_reset.generation
            && issue[0].prd == before_reset.prd)
        else $fatal(1, "reset steered ordered pre-read payload or allowed issue");
        if (occupancy != 0) reset_head_checks++;
        reset = 0;
        #1;
      end
      @(posedge clock);
      #2;
    end
    @(negedge clock);
    cmu_bcast.flush_pipe = 1;
    disp.accept = '{default: 0};
    @(posedge clock);
    #2;
    assert(issued_count>1000 &&
        (ReclaimOnIssue ? reclaimed_count>100 : reclaimed_count == 0) &&
        (!ReclaimOnIssue || (Ports == 1 || Entries == 1 || DispatchWidth == 1) || multi_reclaimed>10) &&
        wake_count>100 && flush_count>20)
    else $fatal(1, "insufficient random lifecycle coverage");
    foreach (issued_per_port[p]) begin
      assert (issued_per_port[p] > 10)
      else $fatal(1, "issue port %0d was not sufficiently exercised", p);
      $display("COVER: issue port %0d issued=%0d", p, issued_per_port[p]);
    end
    if (Rebalance && !InOrder && Ports > 1) begin
      assert (repair_count > 10 && (!ReclaimOnIssue || repair_reclaim_cycles > 10))
      else $fatal(1, "insufficient repair/reclaim overlap coverage");
    end
    if (InOrder && Ports == 1) begin
      assert (waiting_head_reads > 100 && (Entries == 1 || waiting_nonzero_head_reads > 100))
      else $fatal(1, "insufficient waiting-head pre-read coverage");
      $display("COVER: waiting-head reads=%0d nonzero-slot=%0d", waiting_head_reads,
               waiting_nonzero_head_reads);
      assert (flush_head_reads > 20 && reset_head_checks > 1000)
      else $fatal(1, "insufficient reset/flush pre-read coverage");
      $display("COVER: flush-head reads=%0d reset-head checks=%0d", flush_head_reads,
               reset_head_checks);
    end
    $display("COVER: repairs=%0d repair-with-reclaim-cycles=%0d", repair_count,
             repair_reclaim_cycles);
    $display(
        "CONFIG: XLEN=%0d entries=%0d ports=%0d dispatch=%0d rebalance=%0d ordered=%0d cycles=5000",
        XLENPkg, Entries, Ports, DispatchWidth, Rebalance, InOrder);
    if (CheckOperandIndependence) begin
      assert (paired_issues > 100)
      else $fatal(1, "insufficient paired issue coverage");
      $display("PASS: IQ operand-independence paired issues=%0d", paired_issues);
    end
    $display("PASS: IQ reclaim random issued=%0d reused=%0d multi-reuse=%0d wakes=%0d flushes=%0d",
             issued_count, reclaimed_count, multi_reclaimed, wake_count, flush_count);
    $finish;
  end
  initial begin
    #60000;
    $fatal(1, "IQ random timeout");
  end
endmodule

// ---- tb_iq_recovery_window ----
// Compare identical resident windows with/without an early cancellation event.
// The producer is modeled here; full ROU integration is a separate check.
module iq_recovery_window_case #(
    parameter bit InOrder = 0,
    parameter int Ports = 2,
    parameter bit Cancel = 0,
    parameter bit CheckDependencyCases = 0,
    parameter bit CheckOperandIndependence = 0
) (
    output bit done
);
  import rapt_pkg::*;
  localparam int Entries = 7;
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  dispatch_slot_t dispatch[DispatchWidth];
  completion_t completion[CompletionPorts];
  issue_packet_t issue[Ports];
  dpu_iq_if #(.RS_SIZE(Entries)) disp ();
  cmu_bcast_if cmu_bcast ();
  logic [Ports-1:0] issue_enable;
  logic [$clog2(Entries):0] occupancy;
  logic cancel_valid;
  int head, owner, old_dest, young_issued, old_issued;
  rapt_iq #(
      .IQ_SIZE(Entries),
      .NumIssuePorts(Ports),
      .IN_ORDER_ISSUE(InOrder),
      .ReclaimOnIssue(1'b1)
  ) dut (
      .cancel_valid,
      .cancel_head($clog2(ROBEntries)'(head)),
      .cancel_owner($clog2(ROBEntries)'(owner)),
      .clock,
      .reset,
      .dispatch,
      .completion,
      .disp,
      .cmu_bcast,
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .local_operand_wake('{default: '0}),
      .combo_source('{default: '0}),
      .resource_ready('1)
  );
  int paired_issues = 0;
  if (CheckOperandIndependence) begin : g_pair
    dispatch_slot_t shadow_dispatch[DispatchWidth];
    completion_t shadow_completion[CompletionPorts];
    issue_packet_t shadow_issue[Ports];
    dpu_iq_if #(.RS_SIZE(Entries)) shadow_disp ();
    logic [$clog2(Entries):0] shadow_occupancy;
    rapt_iq #(
        .IQ_SIZE(Entries),
        .NumIssuePorts(Ports),
        .IN_ORDER_ISSUE(InOrder),
        .ReclaimOnIssue(1)
    ) shadow (
        .cancel_valid,
        .cancel_head($clog2(ROBEntries)'(head)),
        .cancel_owner($clog2(ROBEntries)'(owner)),
        .clock,
        .reset,
        .dispatch(shadow_dispatch),
        .completion(shadow_completion),
        .disp(shadow_disp),
        .cmu_bcast,
        .issue_enable,
        .issue(shadow_issue),
        .occ_o(shadow_occupancy),
        .pmu_iq_full()
    ,
        .local_operand_wake('{default: '0}),
        .combo_source('{default: '0}),
        .resource_ready('1)
    );
    for (genvar s = 0; s < DispatchWidth; s++) begin
      assign shadow_disp.accept[s] = disp.accept[s];
      assign shadow_disp.rs_idx[s] = disp.rs_idx[s];
      always_comb begin
        shadow_dispatch[s] = dispatch[s];
        shadow_dispatch[s].op1 = ~dispatch[s].op1;
        shadow_dispatch[s].op2 = ~dispatch[s].op2;
      end
    end
    for (genvar p = 0; p < CompletionPorts; p++)
    always_comb begin
      shadow_completion[p] = completion[p];
      shadow_completion[p].result = ~completion[p].result;
    end
    always @(posedge clock)
      if (!reset) begin
        assert (occupancy == shadow_occupancy)
        else $fatal(1, "operand-dependent IQ occupancy");
        for (int s = 0; s < DispatchWidth; s++) begin
          assert (disp.free_found[s] == shadow_disp.free_found[s]
            && disp.free_idx[s] == shadow_disp.free_idx[s])
          else $fatal(1, "operand-dependent IQ allocation");
        end
        for (int p = 0; p < Ports; p++) begin
          assert (issue[p].valid == shadow_issue[p].valid)
          else $fatal(1, "operand-dependent IQ issue timing");
          if (issue[p].valid) begin
            automatic issue_packet_t a = issue[p], b = shadow_issue[p];
            assert (a.op1 == ~b.op1 && a.op2 == ~b.op2)
            else $fatal(1, "shadow data capture/wakeup did not preserve differing operands");
            a.op1 = '0;
            a.op2 = '0;
            b.op1 = '0;
            b.op2 = '0;
            assert (a == b)
            else $fatal(1, "operand-dependent IQ issue identity");
            paired_issues++;
          end
        end
      end
  end
  bit measuring;
  always @(posedge clock)
    if (measuring && !reset && !cmu_bcast.flush_pipe)
      foreach (issue[p])
        if (issue[p].valid) begin
          if (int'(issue[p].dest) == old_dest) begin
            old_issued++;
            assert (issue[p].op1 == `RAPT_XLEN'('h55))
            else $fatal(1, "older operand was lost while recovery waited");
          end else begin
            assert ((int'(issue[p].dest) + ROBEntries - head) % ROBEntries
            > (owner + ROBEntries - head) % ROBEntries)
            else $fatal(1, "unexpected resident identity in recovery-window fixture");
            young_issued++;
          end
        end

  task automatic tick;
    @(posedge clock);
    #1;
  endtask

  task automatic enqueue(input int tag, input bit waiting);
    @(negedge clock);
    dispatch[0] = '0;
    dispatch[0].dest = $bits(dispatch[0].dest)'(tag);
    dispatch[0].uop.pc = `RAPT_XLEN'('h1000 + 4 * tag);
    dispatch[0].uop.schedule.issue_ports = '1;
    dispatch[0].pr1 = waiting ? `RAPT_PHY_LEN'(5) : '0;
    #1;
    assert (disp.free_found[0])
    else $fatal(1, "fixture IQ unexpectedly full");
    disp.rs_idx[0] = disp.free_idx[0];
    disp.accept[0] = 1;
    tick();
    disp.accept[0] = 0;
  endtask

  task automatic measure_window(input int start, input int branch);
    measuring = 0;
    issue_enable = '0;
    cancel_valid = 0;
    head = start;
    owner = branch;
    old_dest = (owner + ROBEntries - 1) % ROBEntries;
    young_issued = 0;
    old_issued = 0;
    cmu_bcast.flush_pipe = 0;
    enqueue(old_dest, 1);
    for (int n = 1; n <= 4; n++) enqueue((owner + n) % ROBEntries, 0);
    assert (occupancy == 5)
    else $fatal(1, "resident setup failed");

    // Marker corresponds to the start of the registered recovery-fence
    // interval. No new dispatch is accepted during the measurement window.
    @(negedge clock);
    measuring = 1;
    issue_enable = '1;
    cancel_valid = Cancel;
    #1;
    if (Cancel)
      foreach (issue[p])
        assert (!issue[p].valid)
        else $fatal(1, "young resident issued in the cancellation cycle");
    tick();
    cancel_valid = 0;
    if (Cancel)
      assert (occupancy == 1)
      else $fatal(1, "cancellation did not retain only the older resident");
    repeat (3) tick();
    assert (old_issued == 0)
    else $fatal(1, "unready older resident issued");
    assert (young_issued == ((InOrder || Cancel) ? 0 : 4))
    else $fatal(1, "current recovery-window behavior changed; review baseline");
    $display(
        "MEASURE: cancel=%0d in_order=%0d ports=%0d head=%0d owner=%0d window=4 younger_issued=%0d",
        Cancel, InOrder, Ports, head, owner, young_issued);

    @(negedge clock);
    completion[0].valid = 1;
    completion[0].prd = `RAPT_PHY_LEN'(5);
    completion[0].result = `RAPT_XLEN'('h55);
    tick();
    completion[0].valid = 0;
    tick();
    assert (old_issued == 1)
    else $fatal(1, "older useful work could not progress");
    cmu_bcast.flush_pipe = 1;
    #1;
    foreach (issue[p])
      assert (!issue[p].valid)
      else $fatal(1, "precise flush did not suppress issue immediately");
    tick();
    assert (occupancy == 0)
    else $fatal(1, "precise flush left a resident alive");
    measuring = 0;
  endtask

  task automatic cancellation_edges;
    measuring = 0;
    issue_enable = '0;
    cmu_bcast.flush_pipe = 0;
    cancel_valid = 0;
    head = ROBEntries - 2;
    owner = 0;
    enqueue(1, 1);  // younger resident, also test delayed wakeup after removal
    enqueue(ROBEntries - 1, 0);  // older resident must survive
    cancel_valid = 1;
    enqueue(2, 1);  // accepted young incoming must also be discarded
    cancel_valid = 0;
    assert (occupancy == 1)
    else $fatal(1, "young incoming escaped cancellation");
    cancel_valid = 1;
    enqueue(ROBEntries - 2, 0);  // older incoming is not a global enqueue flush
    cancel_valid = 0;
    assert (occupancy == 2)
    else $fatal(1, "older incoming was cancelled");
    cancel_valid = 1;
    enqueue(0, 0);  // exact owner is excluded from the strictly-younger set
    cancel_valid = 0;
    assert (occupancy == 3)
    else $fatal(1, "recovery owner was incorrectly cancelled");
    completion[0].valid = 1;
    completion[0].prd = `RAPT_PHY_LEN'(5);
    tick();
    completion[0].valid = 0;
    tick();
    assert (occupancy == 3)
    else $fatal(1, "late wakeup recreated a cancelled resident");
    cmu_bcast.flush_pipe = 1;
    tick();
    assert (occupancy == 0)
    else $fatal(1, "global flush priority failed");
    $display("PASS: cancellation incoming/owner/late-wakeup edges in_order=%0d", InOrder);
  endtask

  task automatic cancellation_data_wake;
    localparam logic [`RAPT_XLEN-1:0] Value = `RAPT_XLEN'(64'h1234_5678_aa55_55aa);
    measuring = 0;
    for (int mode = 0; mode < 3; mode++) begin
      issue_enable = '0;
      cancel_valid = 0;
      cmu_bcast.flush_pipe = 0;
      head = 4;
      owner = 8;
      enqueue(6, 1);
      enqueue(10, 1);
      // Exercise a matching, mismatched or absent data wake at cancellation.
      cancel_valid = 1;
      issue_enable = '1;
      completion[0].valid = mode != 2;
      completion[0].prd = `RAPT_PHY_LEN'(mode == 1 ? 7 : 5);
      completion[0].result = Value;
      #1;
      for (int p = 0; p < Ports; p++)
      assert (!issue[p].valid)
      else $fatal(1, "data wake bypassed capture at cancellation");
      tick();
      cancel_valid = 0;
      completion[0].valid = 0;
      if (mode != 0) begin
        assert (occupancy == 1 && !issue[0].valid)
        else $fatal(1, "older blocked consumer was cancelled or released");
        completion[0].valid = 1;
        completion[0].prd = `RAPT_PHY_LEN'(5);
        tick();
        completion[0].valid = 0;
      end
      #1;
      assert (issue[0].valid && int'(issue[0].dest) == 6 && issue[0].op1 == Value)
      else $fatal(1, "older consumer lost registered completion");
      tick();
      // A repeated completion cannot recreate either removed consumer.
      completion[0].valid = 1;
      completion[0].prd = `RAPT_PHY_LEN'(5);
      repeat (2) tick();
      completion[0].valid = 0;
      assert (occupancy == 0)
      else $fatal(1, "late wake recreated a removed resident");
      $display("PASS: cancel data-wake mode=%0d in_order=%0d", mode, InOrder);
    end
  endtask

  task automatic cancellation_reclaim;
    int reclaimed;
    int expected_count;
    bit [ROBEntries-1:0] expected;
    measuring = 0;
    // Fill every entry: incoming allocation must use an issuing old slot,
    // not a cancelled slot. Exercise kept and discarded replacement identities.
    for (int discard = 0; discard < 2; discard++) begin
      issue_enable = '0;
      cancel_valid = 0;
      cmu_bcast.flush_pipe = 0;
      head = 7;
      owner = 13;
      for (int tag = 7; tag <= 11; tag++) enqueue(tag, 0);
      enqueue(14, 0);
      enqueue(15, 0);
      assert (int'(occupancy) == Entries)
      else $fatal(1, "reclaim setup did not fill IQ");
      @(negedge clock);
      cancel_valid = 1;
      issue_enable = '1;
      #1;
      for (int p = 0; p < Ports; p++)
      assert (issue[p].valid && int'(issue[p].dest) == 7 + p)
      else $fatal(1, "older selection changed during cancel/reclaim");
      for (int s = 0; s < DispatchWidth; s++)
      assert (disp.free_found[s] == (s < Ports))
      else $fatal(1, "cancelled slots leaked into same-cycle free capacity");
      reclaimed = int'(disp.free_idx[0]);
      assert (int'(dut.iq_dest[reclaimed]) == 7)
      else $fatal(1, "allocation did not reclaim oldest issuing slot");
      dispatch[0] = '0;
      dispatch[0].dest = $bits(dispatch[0].dest)'(discard != 0 ? 16 : 12);
      dispatch[0].generation = rob_generation_t'(3);
      dispatch[0].uop.schedule.issue_ports = '1;
      dispatch[0].op1 = `RAPT_XLEN'('hace);
      disp.rs_idx[0] = $bits(disp.rs_idx[0])'(reclaimed);
      disp.accept[0] = 1;
      tick();
      disp.accept[0] = 0;
      cancel_valid = 0;
      expected_count = Entries - 2 - Ports + (discard != 0 ? 0 : 1);
      assert (int'(occupancy) == expected_count)
      else $fatal(1, "cancel/reclaim allocation priority lost an owner");
      expected = '0;
      for (int tag = 7 + Ports; tag <= 11; tag++) expected[tag] = 1;
      if (discard == 0) expected[12] = 1;
      while (|expected) begin
        @(negedge clock);
        foreach (issue[p])
        if (issue[p].valid) begin
          assert (expected[issue[p].dest])
          else $fatal(1, "unexpected or duplicate reclaimed owner");
          expected[issue[p].dest] = 0;
          if (int'(issue[p].dest) == 12)
            assert (issue[p].generation == rob_generation_t'(3) && issue[p].op1 == `RAPT_XLEN'('hace))
            else $fatal(1, "reclaimed payload/generation was overwritten by old issue clear");
        end
        tick();
      end
      assert (occupancy == 0)
      else $fatal(1, "cancel/reclaim drain left an owner alive");
      $display("PASS: cancel with issue-slot reclaim discard=%0d in_order=%0d", discard, InOrder);
    end
  endtask

  task automatic cancellation_supersession;
    measuring = 0;
    cmu_bcast.flush_pipe = 0;
    issue_enable = '0;
    cancel_valid = 0;
    head = 7;
    owner = 13;
    enqueue(9, 0);
    enqueue(11, 0);
    enqueue(14, 0);
    cancel_valid = 1;
    tick();
    cancel_valid = 0;
    assert (occupancy == 2)
    else $fatal(1, "first recovery boundary was not applied");
    @(negedge clock);
    owner = 10; // validated older recovery supersedes the first request
    cancel_valid = 1;
    issue_enable = '1;
    #1;
    assert (issue[0].valid && int'(issue[0].dest) == 9)
    else $fatal(1, "older supersession blocked surviving useful work");
    for (int p = 1; p < Ports; p++)
      assert (!issue[p].valid)
      else $fatal(1, "newly younger survivor escaped older recovery");
    repeat (2) tick();  // repeated event must not recreate either removed item
    assert (occupancy == 0)
    else $fatal(1, "supersession left a younger survivor");
    issue_enable = '0;
    cancel_valid = 0;
    head = 10;
    owner = 10;
    enqueue(10, 0);
    enqueue(11, 0);
    cancel_valid = 1;
    tick();
    cancel_valid = 0;
    assert (occupancy == 1)
    else $fatal(1, "head-equals-owner boundary failed");
    issue_enable = '1;
    #1;
    assert (issue[0].valid && int'(issue[0].dest) == 10)
    else $fatal(1, "exact recovery owner was not preserved");
    tick();
    assert (occupancy == 0)
    else $fatal(1, "owner drain failed");
    $display("PASS: older recovery supersession and head=owner in_order=%0d", InOrder);
  endtask

  // Exercise every physical dispatch slot, including lanes above the default
  // width. Rotate the age classes to detect accidental slot-zero-only gating.
  task automatic cancellation_batch;
    logic [ROBEntries-1:0] remaining;
    int tags[DispatchWidth];
    for (int rotation = 0; rotation < DispatchWidth; rotation++) begin
      measuring = 0;
      issue_enable = '0;
      cancel_valid = 0;
      head = ROBEntries - 3;
      owner = 0;
      remaining = '0;
      @(negedge clock);
      cmu_bcast.flush_pipe = 1;
      tick();
      @(negedge clock);
      cmu_bcast.flush_pipe = 0;
      cancel_valid = 1;
      for (int s = 0; s < DispatchWidth; s++) begin
        int age_class;
        age_class = (s + rotation) % DispatchWidth;
        tags[s] = age_class == 1 ? owner : (head + 2 * age_class) % ROBEntries;
        dispatch[s] = '0;
        dispatch[s].dest = rob_index_t'(tags[s]);
        dispatch[s].generation = rob_generation_t'(tags[s] + rotation);
        dispatch[s].op1 = `RAPT_XLEN'(64'h7654_3210_0000_0000) + `RAPT_XLEN'(tags[s]);
        dispatch[s].uop.schedule.issue_ports = '1;
        if ((tags[s] + ROBEntries - head) % ROBEntries <= (owner + ROBEntries - head) % ROBEntries)
          remaining[tags[s]] = 1;
      end
      #1;
      for (int s = 0; s < DispatchWidth; s++) begin
        assert (disp.free_found[s])
        else $fatal(1, "batch slot lacks capacity");
        disp.rs_idx[s] = disp.free_idx[s];
        disp.accept[s] = 1;
        for (int older = 0; older < s; older++)
        assert (disp.free_idx[s] != disp.free_idx[older])
        else $fatal(1, "batch allocation aliases another slot");
      end
      tick();
      foreach (disp.accept[s]) disp.accept[s] = 0;
      cancel_valid = 0;
      assert (int'(occupancy) == $countones(remaining))
      else $fatal(1, "batch cancellation retained wrong occupancy");
      @(negedge clock);
      issue_enable = '1;
      for (int cycle = 0; cycle < Entries; cycle++) begin
        #1;
        foreach (issue[p])
        if (issue[p].valid) begin
          int tag;
          tag = int'(issue[p].dest);
          assert (remaining[tag])
          else $fatal(1, "batch issued young/duplicate identity");
          assert (issue[p].generation == rob_generation_t'(tag + rotation)
              && issue[p].op1 == `RAPT_XLEN'(64'h7654_3210_0000_0000) + `RAPT_XLEN'(tag))
          else $fatal(1, "batch survivor payload/identity mismatch");
          remaining[tag] = 0;
        end
        tick();
        @(negedge clock);
      end
      issue_enable = '0;
      assert (remaining == '0 && occupancy == '0)
      else $fatal(1, "batch survivor omitted or queue not drained");
    end
    $display("PASS: all-slot cancellation batches width=%0d in_order=%0d XLEN=%0d", DispatchWidth,
             InOrder, `RAPT_XLEN);
  endtask

  task automatic dependency_cases;
    localparam int Deps = $bits(dispatch[0].dep_valid);
    assert (CompletionPorts >= Deps)
    else $fatal(1, "dependency fixture needs distinct completion ports");
    measuring = 0;
    for (int mode = 0; mode < 4; mode++) begin
      @(negedge clock);
      issue_enable = '0;
      cancel_valid = 0;
      cmu_bcast.flush_pipe = 1;
      foreach (completion[p]) completion[p] = '0;
      tick();
      @(negedge clock);
      cmu_bcast.flush_pipe = 0;
      head = ROBEntries - 4;
      owner = 2;
      dispatch[0] = '0;
      dispatch[0].dest = 3;
      dispatch[0].generation = rob_generation_t'(7);
      dispatch[0].uop.pc = `RAPT_XLEN'('h2000 + mode * 4);
      dispatch[0].uop.schedule.issue_ports = '1;
      dispatch[0].op1 = 'h42;
      dispatch[0].op2 = 'h24;
      dispatch[0].dep_valid = '1;
      for (int d = 0; d < Deps; d++) begin
        dispatch[0].dep_tag[d] = $bits(dispatch[0].dest)'((ROBEntries - 1 + d) % ROBEntries);
        dispatch[0].dep_generation[d] = rob_generation_t'(3 + d);
        if (mode == 1) begin
          completion[d].valid = 1;
          completion[d].dest = dispatch[0].dep_tag[d];
          completion[d].generation = dispatch[0].dep_generation[d];
          completion[d].result = 'h66;
        end
      end
      #1;
      assert (disp.free_found[0])
      else $fatal(1, "dependency allocation unavailable");
      disp.rs_idx[0] = disp.free_idx[0];
      disp.accept[0] = 1;
      tick();
      @(negedge clock);
      disp.accept[0] = 0;
      foreach (completion[p]) completion[p] = '0;
      issue_enable = '1;
      #1;
      assert (issue[0].valid == (mode == 1))
      else $fatal(1, "same-cycle dependency completion eligibility mode=%0d", mode);
      if (mode == 0) begin
        for (int d = 0; d < Deps; d++) begin
          // Wrong generation, wrong tag and invalid identity must not release
          // this dependency, even after earlier dependencies have completed.
          for (int wrong = 0; wrong < 3; wrong++) begin
            @(negedge clock);
            completion[d].valid = wrong != 2;
            completion[d].dest = wrong == 1 ? $bits(completion[d].dest)'(12) : dispatch[0].dep_tag[d];
            completion[d].generation = dispatch[0].dep_generation[d] + rob_generation_t'(wrong == 0);
            completion[d].result = 'h66;
            tick();
            assert (!issue[0].valid)
            else $fatal(1, "stale/invalid dependency released d=%0d wrong=%0d", d, wrong);
          end
          @(negedge clock);
          completion[d].valid = 1;
          completion[d].dest = dispatch[0].dep_tag[d];
          completion[d].generation = dispatch[0].dep_generation[d];
          tick();
          assert (issue[0].valid == (d == Deps - 1))
          else $fatal(1, "partial dependency release eligibility d=%0d", d);
          @(negedge clock);
          completion[d] = '0;
        end
      end else if (mode >= 2) begin
        @(negedge clock);
        cancel_valid = mode == 2;
        cmu_bcast.flush_pipe = mode == 3;
        for (int d = 0; d < Deps; d++) begin
          completion[d].valid = 1;
          completion[d].dest = dispatch[0].dep_tag[d];
          completion[d].generation = dispatch[0].dep_generation[d];
          completion[d].result = 'h66;
        end
        tick();
        @(negedge clock);
        cancel_valid = 0;
        cmu_bcast.flush_pipe = 0;
        // Leave all matching completions asserted after removal.
        repeat (2) begin
          tick();
          assert (occupancy == 0 && !issue[0].valid)
          else $fatal(1, "completion resurrected cancelled/flushed dependency consumer");
        end
      end
      if (mode < 2) begin
        #1;
        assert (issue[0].valid && issue[0].dest == 3 && issue[0].op1 == 'h42 && issue[0].op2 == 'h24)
        else $fatal(1, "dependency survivor payload/identity");
        tick();
        assert (occupancy == 0)
        else $fatal(1, "dependency consumer failed to reclaim");
      end
      @(negedge clock);
      foreach (completion[p]) completion[p] = '0;
      issue_enable = '0;
      $display("PASS: dependency mode=%0d ordered=%0d cancel_fixture=%0d deps=%0d XLEN=%0d", mode,
               InOrder, Cancel, Deps, `RAPT_XLEN);
    end
  endtask

  task automatic capacity_observation;
    measuring = 0;
    issue_enable = '0;
    cancel_valid = 0;
    cmu_bcast.flush_pipe = 1;
    tick();
    cmu_bcast.flush_pipe = 0;
    for (int n = 0; n < Entries; n++) enqueue(n + 1, 1);
    tick();
    assert (dut.pmu_capacity_reason == 3)
    else $fatal(1, "capacity dependency classification");
    completion[0].valid = 1;
    completion[0].prd = `RAPT_PHY_LEN'(5);
    tick();
    completion[0].valid = 0;
    tick();
    assert (dut.pmu_capacity_reason == 4)
    else $fatal(1, "capacity disabled-port classification");
    issue_enable = '1;
    tick();
    assert (dut.pmu_capacity_reason == 0)
    else $fatal(1, "issuing entry must supply reclaim token");
    issue_enable = '0;
    cmu_bcast.flush_pipe = 1;
    tick();
    cmu_bcast.flush_pipe = 0;
    for (int n = 0; n < Entries; n++) enqueue(n + 1, 0);
    head = 0;
    owner = 0;
    cancel_valid = 1;
    tick();
    assert (dut.pmu_capacity_reason == 2)
    else $fatal(1, "capacity cancellation classification");
    cancel_valid = 0;
    tick();
    assert (dut.pmu_capacity_reason == 0)
    else $fatal(1, "cancelled entries must become free");
    for (int n = 0; n < Entries; n++) enqueue(n + 1, 0);
    cmu_bcast.flush_pipe = 1;
    tick();
    assert (dut.pmu_capacity_reason == 1)
    else $fatal(1, "capacity flush classification");
    cmu_bcast.flush_pipe = 0;
    $display("PASS: capacity observation in_order=%0d ports=%0d", InOrder, Ports);
  endtask

  initial begin
    done = 0;
    measuring = 0;
    cancel_valid = 0;
    issue_enable = '0;
    cmu_bcast.flush_pipe = 0;
    foreach (dispatch[s]) begin
      dispatch[s] = '0;
      disp.accept[s] = 0;
      disp.rs_idx[s] = '0;
    end
    foreach (completion[p]) completion[p] = '0;
    tick();
    reset = 0;
    measure_window(10, 12);
    measure_window(ROBEntries - 2, 0);
    if (Cancel) begin
      cancellation_edges();
      cancellation_data_wake();
      cancellation_reclaim();
      cancellation_supersession();
      cancellation_batch();
    end
    capacity_observation();
    if (CheckDependencyCases) dependency_cases();
    if (CheckOperandIndependence) begin
      assert (paired_issues > 0)
      else $fatal(1, "no paired recovery issues");
      $display("PASS: paired recovery cancel=%0d ordered=%0d ports=%0d issues=%0d XLEN=%0d",
               Cancel, InOrder, Ports, paired_issues, `RAPT_XLEN);
    end
    done = 1;
  end
endmodule

module tb_iq_recovery_window #(
    parameter bit CheckDependencyCases = 0,
    parameter bit CheckOperandIndependence = 0
);
  wire unordered_done, ordered_done, cancel_unordered_done, cancel_ordered_done;
  iq_recovery_window_case #(
      .CheckDependencyCases(CheckDependencyCases),
      .CheckOperandIndependence(CheckOperandIndependence),
      .InOrder(0),
      .Ports(2)
  ) unordered_case (
      .done(unordered_done)
  );
  iq_recovery_window_case #(
      .CheckDependencyCases(CheckDependencyCases),
      .CheckOperandIndependence(CheckOperandIndependence),
      .InOrder(1),
      .Ports(1)
  ) ordered_case (
      .done(ordered_done)
  );
  iq_recovery_window_case #(
      .CheckDependencyCases(CheckDependencyCases),
      .CheckOperandIndependence(CheckOperandIndependence),
      .InOrder(0),
      .Ports(2),
      .Cancel(1)
  ) cancel_unordered_case (
      .done(cancel_unordered_done)
  );
  iq_recovery_window_case #(
      .CheckDependencyCases(CheckDependencyCases),
      .CheckOperandIndependence(CheckOperandIndependence),
      .InOrder(1),
      .Ports(1),
      .Cancel(1)
  ) cancel_ordered_case (
      .done(cancel_ordered_done)
  );
  initial begin
    wait (unordered_done && ordered_done && cancel_unordered_done && cancel_ordered_done);
    $display("PASS: IQ recovery-window baseline and older-progress checks");
    $finish;
  end
  initial begin
    #10000;
    $fatal(1, "recovery-window fixture timed out");
  end
endmodule

// ---- tb_iq_type_family ----
`include "rapt_types.svh"

module tb_iq_type_family;
  import rapt_pkg::*;
  function automatic core_config_t wide_config();
    core_config_t c = CoreConfig;
    c.xlen = 64;
    c.phys_regs = 512;
    c.rob_entries = 128;
    c.completion_ports = 7;
    c.completion_dependencies = 4;
    return c;
  endfunction
  localparam core_config_t Cfg = wide_config();
  typedef logic [63:0] word_t;
  typedef logic [8:0] physical_t;
  typedef logic [6:0] tag_t;
  typedef logic [5:0] generation_t;
  // This queue has never heard of this payload and must not interpret it.
  typedef logic [95:0] opaque_execute_t;
  typedef struct packed {
    execution_domain_t domain;
    logic [2:0] issue_ports;
  } wide_schedule_t;
  `RAPT_UOP_TYPE(wide_uop_t, word_t, arch_reg_t, wide_schedule_t, opaque_execute_t)
  `RAPT_DISPATCH_SLOT_TYPE(wide_slot_t, wide_uop_t, word_t, physical_t, tag_t, generation_t, 4)
  `RAPT_ISSUE_PACKET_TYPE(wide_issue_t, wide_uop_t, word_t, physical_t, tag_t, generation_t)
  `RAPT_COMPLETION_TYPE(wide_completion_t, word_t, physical_t, arch_reg_t, tag_t, generation_t)

  logic clock = 0;
  logic reset = 1;
  always #5 clock = ~clock;
  wide_slot_t dispatch[DispatchWidth];
  wide_completion_t completion[7];
  wide_issue_t iss, iss_b;
  wide_issue_t issue[3];
  logic [2:0] issue_enable = 3'b111;
  assign iss = issue[0];
  assign iss_b = '0;
  cmu_bcast_if cmu_bcast ();

  dpu_iq_if #(.RS_SIZE(4)) disp ();
  logic [2:0] occupancy;
  int issued_count = 0;
  wide_uop_t expected_uop[4];
  generation_t expected_generation[4];
  physical_t expected_prd[4];
  always @(posedge clock)
    if (!reset && !cmu_bcast.flush_pipe)
      for (int s = 0; s < DispatchWidth; s++)
        if (disp.accept[s]) begin
          expected_uop[disp.rs_idx[s]] <= dispatch[s].uop;
          expected_generation[disp.rs_idx[s]] <= dispatch[s].generation;
          expected_prd[disp.rs_idx[s]] <= dispatch[s].prd;
        end
  // Compare the complete output against independently captured dispatch data,
  // including invalid outputs. Fast confirmation is captured at the edge.
  always @(negedge clock) begin
    #2;
    for (int p = 0; p < 3; p++) begin
      automatic int idx=0;
      automatic wide_issue_t legacy = '0;
      for (int e = 0; e < 4; e++) if (dut.selected[p][e]) idx |= e;
      legacy.valid=|dut.selected[p];
      legacy.uop=expected_uop[idx];
      legacy.op1=dut.iq_vj[idx];
      legacy.op2=dut.iq_vk[idx];
      legacy.dest=dut.iq_dest[idx];
      legacy.generation=expected_generation[idx];
      legacy.prd=expected_prd[idx];
      assert (issue[p] === legacy)
      else $fatal(1, "stored onehot/indexed output mismatch");
    end
  end
  wide_issue_t issued[16];
  rapt_iq #(
      .Cfg(Cfg),
      .IQ_SIZE(4),
      .NumIssuePorts(3),
      .RebalancePorts(1),
      .ReclaimOnIssue(1),
      .UopT(wide_uop_t),
      .SlotT(wide_slot_t),
      .IssueT(wide_issue_t),
      .CompletionT(wide_completion_t)
  ) dut (
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .clock,
      .reset,
      .dispatch,
      .disp,
      .completion,
      .cmu_bcast,
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .local_operand_wake('{default: '0}),
      .combo_source('{default: '0}),
      .resource_ready('1)
  );
  always @(posedge clock)
    if (!reset) begin
      for (int p = 0; p < 3; p++)
      if (issue[p].valid) begin
        issued[issued_count] = issue[p];
        issued_count++;
      end
    end

  task automatic tick;
    @(negedge clock);
  endtask
  task automatic allocate_a(input physical_t source, input logic [2:0] ports = 3'b111);
    dispatch[0] = '0;
    dispatch[0].uop.schedule.issue_ports = ports;
    dispatch[0].uop.execute = 96'hfedc_ba98_7654_3210_0123_4567;
    dispatch[0].uop.pc = 64'hffff_ffff_8000_0000;
    dispatch[0].prd = 9'h101;
    dispatch[0].pr1 = source;
    dispatch[0].op2 = 64'hf000_0000_0000_0007;
    dispatch[0].dest = 7'h62;
    disp.accept[0] = 1;
    tick();
    disp.accept[0] = 0;
  endtask

  assign disp.rs_idx[0] = disp.free_idx[0];
  initial begin
    cmu_bcast.flush_pipe = 0;
    foreach (dispatch[s]) dispatch[s] = '0;
    foreach (completion[p]) completion[p] = '0;
    disp.accept[0] = 0;
    disp.accept[1] = 0;
    disp.rs_idx[1] = 0;
    repeat (3) tick();
    reset = 0;

    // Distinct A/B completion dependencies, including a fourth dependency
    // absent from the production configuration.
    dispatch[0].uop.schedule.issue_ports = '1;
    dispatch[1].uop.schedule.issue_ports = '1;
    dispatch[0].uop.execute = 96'haaaa_bbbb_cccc_dddd_eeee_ffff;
    dispatch[0].dep_valid[0] = 1;
    dispatch[0].dep_tag[0] = 12;
    dispatch[1].uop.execute = 96'h1234_5678_9abc_def0_1234_5678;
    dispatch[1].dep_valid[0] = 1;
    dispatch[1].dep_tag[0] = 33;
    dispatch[1].dep_valid[3] = 1;
    dispatch[1].dep_tag[3] = 77;
    dispatch[1].pr1 = 9'h155;
    dispatch[1].prd = 9'h101;
    dispatch[1].dest = 7'h62;
    disp.rs_idx[1] = disp.free_idx[1];
    disp.accept[0] = 1;
    disp.accept[1] = 1;
    tick();
    disp.accept[0] = 0;
    disp.accept[1] = 0;
    completion[0].valid = 1;
    completion[0].dest = 12;
    tick();
    completion[0].valid = 0;
    repeat (2) tick();
    assert (issued_count == 1 && issued[0].uop.execute == dispatch[0].uop.execute)
    else $fatal(1, "slot A payload/dependency");
    completion[6].valid = 1;
    completion[6].dest = 33;
    completion[6].prd = 9'h155;
    completion[6].result = 64'hfedc_ba98_7654_3210;
    tick();
    completion[6].valid = 0;
    repeat (2) tick();
    assert (issued_count == 1)
    else $fatal(1, "fourth dependency ignored");
    completion[6].valid = 1;
    completion[6].dest = 77;
    completion[6].prd = 0;
    tick();
    completion[6].valid = 0;
    repeat (2) tick();
    assert (issued_count == 2 && issued[1].uop.execute == dispatch[1].uop.execute
            && issued[1].op1 == 64'hfedc_ba98_7654_3210
            && issued[1].prd == 9'h101 && issued[1].dest == 7'h62)
    else $fatal(1, "slot B dependencies/type widths/payload");

    allocate_a(9'h188);
    tick();
    assert (issued_count == 2)
    else $fatal(1, "operand issued without completion");
    completion[6].valid = 1;
    completion[6].prd = 9'h189;
    completion[6].result = 64'h1234_5678_abcd_ef01;
    tick();
    assert (issued_count == 2)
    else $fatal(1, "wrong physical register released operand");
    completion[6].prd = 9'h188;
    tick();
    assert (issued_count == 2)
    else $fatal(1, "completion issued before operand register capture");
    completion[6].valid = 0;
    tick();
    assert (issued_count == 3 && issued[2].op1 == 64'h1234_5678_abcd_ef01)
    else $fatal(1, "registered completion did not issue");

    allocate_a(9'h188);
    repeat (2) tick();
    assert (issued_count == 3)
    else $fatal(1, "blocked source became ready without a new completion");
    completion[6].valid = 1;
    completion[6].prd = 9'h188;
    completion[6].result = 64'hffff_eeee_dddd_cccc;
    tick();
    completion[6].valid = 0;
    repeat (2) tick();
    assert (issued_count == 4 && issued[3].op1 == 64'hffff_eeee_dddd_cccc)
    else $fatal(1, "ordinary completion lost value");

    issue_enable = 3'b011;
    allocate_a(0, 3'b100);
    tick();
    assert (issued_count == 4)
    else $fatal(1, "unsupported/disabled execution port selected");
    issue_enable = 3'b111;
    #1;
    assert (issue[2].valid && !issue[0].valid && !issue[1].valid)
    else $fatal(1, "third execution port capability mask");
    tick();
    issue_enable = 0;
    allocate_a(0);
    allocate_a(0);
    allocate_a(0);
    issue_enable = 3'b111;
    #1;
    assert (issue[0].valid && issue[1].valid && issue[2].valid)
    else $fatal(1, "three-port oldest-ready selection");
    tick();
    assert (issued_count == 8)
    else $fatal(1, "multiport issue count");
    issue_enable = 0;
    allocate_a(0, 3'b011);
    allocate_a(0, 3'b001);
    issue_enable = 3'b011;
    #1;
    assert (issue[0].valid && issue[1].valid
        && issue[0].uop.schedule.issue_ports == 3'b001
        && issue[1].uop.schedule.issue_ports == 3'b011)
    else $fatal(1, "port repair did not preserve restricted/flexible payloads");
    tick();
    assert (issued_count == 10)
    else $fatal(1, "port repair duplicated/lost uop");
    allocate_a(9'h111);
    cmu_bcast.flush_pipe = 1;
    tick();
    cmu_bcast.flush_pipe = 0;
    assert (occupancy == 0)
    else $fatal(1, "flush");
    issue_enable = 0;
    allocate_a(0);
    cmu_bcast.flush_pipe = 1;
    issue_enable = '1;
    #1;
    foreach (issue[p])
    assert (!issue[p].valid)
    else $fatal(1, "ready wrong-path uop escaped flush");
    tick();
    cmu_bcast.flush_pipe = 0;
    assert (occupancy == 0 && issued_count == 10)
    else $fatal(1, "flush issued a cancelled uop");
    issue_enable = 0;
    repeat (4) allocate_a(0, 3'b001);
    #1;
    assert (occupancy == 4 && !disp.free_found[0])
    else $fatal(1, "queue not full before reclaim");
    issue_enable = 3'b001;
    #1;
    assert (disp.free_found[0] && !disp.free_found[1])
    else $fatal(1, "issuing slot not available for reclaim");
    dispatch[0].uop.execute = 96'h0123_4567_89ab_cdef_dead_beef;
    disp.accept[0] = 1;
    tick();
    disp.accept[0] = 0;
    issue_enable = 0;
    #1;
    assert (occupancy == 4)
    else $fatal(1, "issue-clear erased replacement allocation");
    issue_enable = 3'b001;
    repeat (5) tick();
    assert (issued_count == 15 && issued[14].uop.execute == 96'h0123_4567_89ab_cdef_dead_beef)
    else $fatal(1, "reclaimed entry lost payload or became older than residents");
    $display("PASS: typed IQ payloads, CDB wake, port repair, flush and issue-slot reclaim");
    $finish;
  end
  initial begin
    #5000;
    $fatal(1, "type-family test timeout");
  end
endmodule

// ---- tb_mdq_selective_recovery ----
module tb_mdq_selective_recovery;
  localparam int Xlen = `RAPT_XLEN;
  localparam int XLEN = Xlen;
  localparam int RobBits = $clog2(`RAPT_ROB_SIZE);
  logic clock = 0, reset = 1;
  logic cancel_valid = 0;
  logic [RobBits-1:0] cancel_head = RobBits'(28), cancel_owner = RobBits'(31);
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  rapt_pkg::dispatch_slot_t dispatch[rapt_pkg::DispatchWidth];
  rapt_pkg::completion_t completion[rapt_pkg::CompletionPorts];
  rapt_pkg::completion_t wb, external_wb;
  dpu_iq_if #(.RS_SIZE(4)) disp ();
  assign completion[0] = external_wb;
  assign completion[1] = wb;
  for (genvar p = 2; p < rapt_pkg::CompletionPorts; p++) assign completion[p] = '0;
  // JOB N: immutable source identities and an independent late-read RF model.
  logic [1:0][`RAPT_PHY_LEN-1:0] int_source_regs[rapt_pkg::DispatchWidth];
  logic [`RAPT_PHY_LEN-1:0] operand_read_address[2];
  logic [Xlen-1:0] operand_read_value[2];
  logic operand_read_valid[2];
  logic [Xlen-1:0] source_rf[rapt_pkg::CoreConfig.phys_regs];
  int next_source = 16;
  for (genvar r = 0; r < 2; r++) begin : g_n1_read
    assign operand_read_value[r] = source_rf[operand_read_address[r]];
    assign operand_read_valid[r] = 1'b1;
  end
  always @(posedge clock) begin
    for (int p = 0; p < rapt_pkg::CompletionPorts; p++) begin
      if (!reset && completion[p].valid && completion[p].prd != '0)
        source_rf[completion[p].prd] = completion[p].result;
    end
  end
  // end JOB N
  rapt_ieu_muldiv #(
      .MDQ_SIZE(4)
  ) dut (
      // JOB N
      .int_source_regs,
      .operand_read_address,
      .operand_read_value,
      .operand_read_valid,
      .early_completion(completion),
      // end JOB N
      .clock,
      .reset,
      .cancel_valid,
      .cancel_head,
      .cancel_owner,
      .cmu_bcast,
      .completion,
      .dispatch,
      .disp,
      .exu_wb_mul(wb)
  );
  always #5 clock = ~clock;
  `include "tb_core_bcast_defaults.svh"

  bit expected[`RAPT_ROB_SIZE];
  logic [Xlen-1:0] result[`RAPT_ROB_SIZE];
  logic [3:0] generation[`RAPT_ROB_SIZE];
  int returned = 0;
  always @(posedge clock) begin
    if (!reset && !cmu_bcast.flush_pipe && wb.valid) begin
      assert (expected[wb.dest])
      else $fatal(1, "unexpected/stale completion dest=%0d", wb.dest);
      assert (wb.result == result[wb.dest] && wb.generation == generation[wb.dest])
      else $fatal(1, "completion payload/identity mismatch dest=%0d", wb.dest);
      expected[wb.dest] = 0;
      returned++;
    end
  end
  task automatic tick;
    @(posedge clock);
    #1;
    @(negedge clock);
    #1;
  endtask
  task automatic enqueue(input int dest, input logic [4:0] op, input logic [Xlen-1:0] a, b, answer,
                         input int wait_tag = 0, input bit survives = 1, input int gen = 1);
    assert (disp.free_found[0])
    else $fatal(1, "MDQ full");
    dispatch[0] = '0;
    dispatch[0].dest = RobBits'(dest);
    dispatch[0].generation = 4'(gen);
    dispatch[0].prd = `RAPT_PHY_LEN'(40 + (dest % 16));
    dispatch[0].uop.rd = 5'(dest);
    dispatch[0].uop.pc = Xlen'('h80000000 + dest * 4);
    dispatch[0].uop.execute.int_op.alu = {1'b0, op};
    dispatch[0].op1 = a;
    dispatch[0].op2 = b;
    dispatch[0].pr1 = `RAPT_PHY_LEN'(wait_tag);
    // JOB N: ready operands still retain their immutable, nonzero RF identities.
    int_source_regs[0][0] = `RAPT_PHY_LEN'(wait_tag == 0 ? next_source : wait_tag);
    int_source_regs[0][1] = `RAPT_PHY_LEN'(next_source + 1);
    source_rf[int_source_regs[0][0]] = a;
    source_rf[int_source_regs[0][1]] = b;
    next_source = next_source >= 38 ? 16 : next_source + 2;
    // end JOB N
    disp.accept[0] = 1;
    disp.rs_idx[0] = disp.free_idx[0];
    expected[dest] = survives;
    result[dest] = answer;
    generation[dest] = 4'(gen);
    tick();
    disp.accept[0] = 0;
  endtask
  task automatic wait_returns(input int target);
    for (int cycle = 0; cycle < 4 * Xlen + 32 && returned < target; cycle++) tick();
    assert (returned == target)
    else $fatal(1, "missing surviving completion");
  endtask
  task automatic cancel_younger(input int dest);
    expected[dest] = 0;
    cancel_valid = 1;
    #1;
    assert (!wb.valid || wb.dest != RobBits'(dest))
    else $fatal(1, "same-cycle cancelled output");
    tick();
    cancel_valid = 0;
  endtask

  initial begin
    init_cmu_bcast_defaults();
    external_wb = '0;
    foreach (source_rf[p]) source_rf[p] = '0;  // JOB N
    foreach (dispatch[s]) begin
      int_source_regs[s] = '0;  // JOB N
      dispatch[s] = '0;
      disp.accept[s] = 0;
      disp.rs_idx[s] = '0;
    end
    foreach (expected[e]) expected[e] = 0;
    repeat (3) tick();
    reset = 0;
    tick();

    // Ring wrap: head 28, older 30, owner 31, younger 1.
    enqueue(30, `RAPT_ALU_MUL___, 0, 6, 42, 5);
    enqueue(1, `RAPT_ALU_DIVU__, '1, 3, Xlen'('1) / 3, 5);
    cancel_younger(1);
    assert ($countones(dut.mdq_valid) == 1)
    else
      $fatal(
          1,
          "queued cancellation age valid=%b head=%0d owner=%0d d0=%0d d1=%0d issued=%b",
          dut.mdq_valid,
          cancel_head,
          cancel_owner,
          dut.mdq_dest[0],
          dut.mdq_dest[1],
          dut.mdq_issued
      );
    external_wb.valid = 1;
    external_wb.prd = 5;
    external_wb.result = 7;
    tick();
    external_wb = '0;
    wait_returns(1);

    // A younger running divider must release the FU before normal completion.
    enqueue(1, `RAPT_ALU_DIVU__, '1, 3, Xlen'('1) / 3);
    tick();
    assert (!dut.div_ready)
    else $fatal(1, "divider did not start");
    enqueue(30, `RAPT_ALU_MUL___, 6, 7, 42);
    cancel_younger(1);
    assert (dut.div_ready)
    else $fatal(1, "cancel did not abort divider");
    enqueue(2, `RAPT_ALU_MUL___, 7, 8, 56, 0, 1, 2);
    wait_returns(3);
    repeat (2 * Xlen + 8) tick();
    assert (returned == 3)
    else $fatal(1, "late cancelled producer survived tag reuse");

    // Preserve an older divider while deleting a younger queued multiply.
    enqueue(30, `RAPT_ALU_DIVU__, '1, 3, Xlen'('1) / 3);
    tick();
    enqueue(1, `RAPT_ALU_MUL___, 6, 7, 42);
    cancel_younger(1);
    assert (!dut.div_ready)
    else $fatal(1, "older divider was incorrectly cancelled");
    wait_returns(4);

    // A result becoming visible on the recovery cycle must be suppressed.
    enqueue(1, `RAPT_ALU_MUL___, 6, 7, 42);
    for (int cycle = 0; cycle < 3 * Xlen + 16 && !wb.valid; cycle++) tick();
    assert (wb.valid && returned == 4)
    else $fatal(1, "completion collision not exercised");
    cancel_younger(1);
    repeat (3) tick();
    assert (returned == 4 && dut.mdq_valid == 0)
    else $fatal(1, "cancelled output retained");

    // Admission concurrent with recovery rejects younger but preserves older.
    cancel_valid = 1;
    enqueue(1, `RAPT_ALU_MUL___, 6, 7, 42, 0, 0);
    assert (dut.mdq_valid == 0)
    else $fatal(1, "same-edge younger allocation survived");
    enqueue(30, `RAPT_ALU_MUL___, 6, 7, 42);
    cancel_valid = 0;
    wait_returns(5);

    // Cancel between MUL input capture and output visibility, then reuse.
    enqueue(1, `RAPT_ALU_MUL___, 6, 7, 42);
    tick();
    cancel_younger(1);
    enqueue(2, `RAPT_ALU_MUL___, 9, 7, 63, 0, 1, 3);
    wait_returns(6);

    // The recovery owner itself is retained (strictly younger cancellation).
    enqueue(31, `RAPT_ALU_DIVU__, '1, 3, Xlen'('1) / 3);
    tick();
    cancel_valid = 1;
    tick();
    cancel_valid = 0;
    wait_returns(7);

    // Exercise normalizer and several active radix-8 divider iterations, each
    // followed immediately by reuse with a different generation and payload.
    for (int cut = 0; cut < Xlen / 3; cut += 3) begin
      enqueue(1, `RAPT_ALU_DIVU__, '1, 3, Xlen'('1) / 3, 0, 0);
      repeat (cut + 1) tick();
      cancel_younger(1);
      enqueue(2, `RAPT_ALU_MUL___, Xlen'(cut + 2), 7, Xlen'((cut + 2) * 7), 0, 1, cut % 15 + 1);
      wait_returns(8 + cut / 3);
    end
    repeat (2 * Xlen + 8) tick();
    assert (dut.mdq_valid == 0)
    else $fatal(1, "cancelled divider leaked an owner");
    $display(
        "PASS: MDQ selective recovery, abort, wrap, late-output suppression and reuse XLEN=%0d",
        Xlen);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "timeout");
  end
endmodule
