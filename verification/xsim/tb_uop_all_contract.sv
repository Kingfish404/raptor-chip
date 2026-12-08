`include "rapt.svh"
`include "rapt_if.svh"

// ---- tb_completion_packets ----
`include "rapt.svh"

// Native completion stages must preserve owner identity and live effects while
// dropping poisoned sidebands that their physical producer cannot generate.
module tb_completion_packets;
  import rapt_pkg::*;
  localparam int Kinds = 6;
  localparam int PacketBits = $bits(completion_t);
  logic clock = 0, reset = 1, flush = 0;
  always #5 clock = ~clock;
  completion_t source[Kinds], actual[Kinds], expected[Kinds], allowed[Kinds];
  logic [PacketBits-1:0] pattern;
  int unsigned rng = 32'hcdf01234;
  int accepted_count = 0;
  // ---- inlined from tb_completion_helpers.svh ----
  // Native completion projections use the same registered-stage wiring.
  `define TB_COMPLETION_STAGE(kind, index) \
  kind``_completion_t kind``_input, kind``_output; \
  assign kind``_input = pack_``kind``_completion(source[index]); \
  assign actual[index] = expand_``kind``_completion(kind``_output); \
  rapt_completion_stage #(.CompletionT(kind``_completion_t)) kind``_stage ( \
      .clock, .reset, .flush, .accepted(kind``_input), .completion(kind``_output));
  `TB_COMPLETION_STAGE(alu, 0)
  `TB_COMPLETION_STAGE(branch, 1)
  `TB_COMPLETION_STAGE(mdu, 2)
  `TB_COMPLETION_STAGE(system, 3)
  `TB_COMPLETION_STAGE(fpu, 4)
  `TB_COMPLETION_STAGE(lsu, 5)
  `undef TB_COMPLETION_STAGE

  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  initial begin
    for (int k = 0; k < Kinds; k++) begin
      source[k] = '0;
      allowed[k] = '0;
      allowed[k].updates = '1;
      allowed[k].pc = '1;
      allowed[k].npc = '1;
      allowed[k].dest = '1;
      allowed[k].generation = '1;
      allowed[k].valid = 1'b1;
      if (k != 1) begin
        allowed[k].result = '1;
        allowed[k].prd = '1;
        allowed[k].rd = '1;
      end
      if (k >= 3) begin
        allowed[k].trap = 1'b1;
        allowed[k].tval = '1;
        allowed[k].cause = '1;
      end
    end
    allowed[1].btaken = 1'b1;
    allowed[3].csr_wen = 1'b1;
    allowed[3].csr_wdata = '1;
    allowed[3].difftest_skip = 1'b1;
    allowed[4].fp_prd = '1;
    allowed[4].fp_wen = 1'b1;
    allowed[4].fp_result = '1;
    allowed[4].fp_flags = '1;
    allowed[4].fp_flags_valid = 1'b1;
    allowed[5].fp_prd = '1;
    allowed[5].fp_wen = 1'b1;
    allowed[5].fp_result = '1;
    allowed[5].wen = 1'b1;
    allowed[5].alu = '1;
    allowed[5].sq_waddr = '1;
    allowed[5].sq_wdata = '1;
    allowed[5].sq_wdata64 = '1;
    allowed[5].sq_fp64 = 1'b1;
    allowed[5].difftest_skip = 1'b1;
    repeat (2) @(negedge clock);
    for (int cycle = 0; cycle < 1024; cycle++) begin
      reset = cycle % 127 == 0;
      flush = cycle % 19 < 2;
      for (int k = 0; k < Kinds; k++) begin
        for (int bit_id = 0; bit_id < PacketBits; bit_id++) begin
          if (bit_id % 32 == 0) void'(random_word());
          pattern[bit_id] = rng[bit_id%32];
        end
        source[k] = completion_t'(pattern);
        source[k].valid = (cycle + k) % 4 != 0;
        expected[k] = source[k] & allowed[k];
        expected[k].valid = source[k].valid && !reset && !flush;
      end
      @(posedge clock);
      #1;
      for (int k = 0; k < Kinds; k++) begin
        assert (actual[k].valid == expected[k].valid)
        else $fatal(1, "native valid mismatch kind=%0d cycle=%0d", k, cycle);
        if (expected[k].valid) begin
          assert (actual[k] == expected[k])
          else $fatal(1, "native payload mismatch kind=%0d cycle=%0d", k, cycle);
          accepted_count++;
        end
      end
      @(negedge clock);
    end
    assert (accepted_count > 4000)
    else $fatal(1, "insufficient native packet coverage");
    $display("BITS RV%0d generic=%0d alu=%0d branch=%0d mdu=%0d system=%0d fpu=%0d lsu=%0d",
             `RAPT_XLEN, $bits(completion_t), $bits(alu_completion_t), $bits(branch_completion_t),
             $bits(mdu_completion_t), $bits(system_completion_t), $bits(fpu_completion_t),
             $bits(lsu_completion_t));
    $display("PASS: native completion packets RV%0d kinds=6 cycles=1024 accepted=%0d", `RAPT_XLEN,
             accepted_count);
    $finish;
  end
endmodule


// ---- tb_uop_instruction_metadata ----
`include "rapt.svh"
`include "rapt_if.svh"
module tb_uop_instruction_metadata;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  rapt_pkg::issue_packet_t issued;
  rapt_pkg::completion_t completed;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  cmu_bcast_if #(.XLEN(X)) cmu_bcast ();
  exu_csr_if #(.XLEN(X)) exu_csr ();
  rapt_decode_slot #(
      .XLEN(X),
      .DerivedConstants(1)
  ) decode (
      .*
  );
  rapt_ieu_pipe_alu_csr #(
      .XLEN(X)
  ) execute (
      .iss(issued),
      .csr_bcast(csr_bcast),
      .cmu_bcast(cmu_bcast),
      .exu_csr(exu_csr),
      .wb_alu_csr(completed)
  );
  int checks = 0;
  logic [31:0] encoding;
  task automatic load_instruction(input logic [31:0] instruction);
    fetched.inst = instruction;
    #1;
    issued = '0;
    issued.valid = 1;
    issued.uop = decoded.uop;
    issued.op1 = rapt_pkg::derive_op1(decoded.op1, decoded.uop.pc,
        decoded.uop.imm, decoded.uop.imm[16:12]);
    #1;
  endtask
  initial begin
    fetched = '0;
    fetched.pc = rapt_pkg::pc_t'('h80004000);
    fetched.pnpc = fetched.pc + 4;
    issued = '0;
    csr_bcast.priv = 3;
    csr_bcast.fs = 3;
    csr_bcast.tvm = 0;
    csr_bcast.tw = 0;
    csr_bcast.tsr = 0;
    csr_bcast.menvcfg_cbie = 3;
    csr_bcast.senvcfg_cbie = 3;
    csr_bcast.menvcfg_cbcfe = 1;
    csr_bcast.senvcfg_cbcfe = 1;
    csr_bcast.menvcfg_cbze = 1;
    csr_bcast.senvcfg_cbze = 1;
    exu_csr.rdata = 0;
    exu_csr.rmw_data = 0;
    // CSR address and encoded source survive independently, including x0/uimm0.
    for (int funct3 = 1; funct3 < 8; funct3++) begin
      if (funct3 == 4) continue;
      for (int source = 0; source < 32; source++) begin
        load_instruction(32'h340000f3 | (32'(funct3) << 12) | (32'(source) << 15));
        if (decoded.uop.trap || exu_csr.raddr != 12'h340
            || completed.csr_wen != (funct3 == 1 || funct3 == 5 || source != 0)
            || (funct3 >= 5 && issued.op1 != X'(source)))
          $fatal(1, "CSR metadata source=%0d funct3=%0d", source, funct3);
        checks++;
      end
    end
    // The immediate equals the CSR address here; selector derivation must not
    // confuse the packed payload with the operand immediate.
    load_instruction(32'h0010d0f3);
    if (decoded.uop.trap || issued.op1 != X'(1) || exu_csr.raddr != 12'h001)
      $fatal(1, "CSR uimm/address selector alias");
    checks++;
    for (int kind = 0; kind < 2; kind++)
    for (int rs1 = 0; rs1 < 32; rs1++)
    for (int rs2 = 0; rs2 < 32; rs2++) begin
      load_instruction(
          (kind == 0 ? 32'h12000073 : 32'h16000073) | (32'(rs1) << 15) | (32'(rs2) << 20));
      if (decoded.uop.trap || decoded.uop.execute.sys.kind != rapt_pkg::SYS_TRANSLATION
          || decoded.uop.imm[1:0] != {1'(rs2 == 0), 1'(rs1 == 0)})
        $fatal(1, "translation metadata kind=%0d rs1=%0d rs2=%0d", kind, rs1, rs2);
      checks++;
    end
    for (int flags = 0; flags < 4; flags++) begin
      load_instruction(32'h000322af | (32'(flags) << 25));
      if ({decoded.uop.execute.memory.aq, decoded.uop.execute.memory.rl} != 2'(flags))
        $fatal(1, "atomic metadata flags=%0d", flags);
      checks++;
    end
    for (int rd = 0; rd < 32; rd++)
    for (int rs1 = 0; rs1 < 32; rs1++) begin
      load_instruction(32'h00000067 | (32'(rd) << 7) | (32'(rs1) << 15));
      if (decoded.uop.execute.branch.ras != rapt_pkg::ras_action(fetched.inst))
        $fatal(1, "JALR metadata rd=%0d rs1=%0d", rd, rs1);
      checks++;
    end
    // The immediate union preserves FP subencodings and dynamic-rm trap bits;
    // half loads/stores retain their displacement instead.
    for (int form = 0; form < 11; form++) begin
      case (form)
        0: encoding = 32'h003170d3;
        1: encoding = 32'he40000d3;
        2: encoding = 32'hf40000d3;
        3: encoding = 32'h402000d3;
        4: encoding = 32'h422000d3;
        5: encoding = 32'h440000d3;
        6: encoding = 32'h441000d3;
        7: encoding = 32'hfc001087;
        8: encoding = 32'hfc101027;
        9: encoding = 32'hfc002087;
        default: encoding = 32'hfc102027;
      endcase
      load_instruction(encoding);
      if (decoded.uop.trap) $fatal(1, "unexpected FP trap inst=%h", encoding);
      if (!decoded.uop.execute.memory.load && !decoded.uop.execute.memory.store
          && decoded.uop.imm != encoding)
        $fatal(1, "FP instruction loss");
      if (rapt_pkg::fp_sources(
              decoded.uop.execute.fp.valid,
              decoded.uop.execute.fp.op,
              rapt_pkg::fp_instruction(
                  decoded.uop.execute.memory.load,
                  decoded.uop.execute.memory.store,
                  decoded.uop.imm)
          ) != rapt_pkg::fp_sources(
              decoded.uop.execute.fp.valid, decoded.uop.execute.fp.op, encoding
          ) || rapt_pkg::fp_writes_register(
              decoded.uop.execute.fp.valid,
              decoded.uop.execute.fp.op,
              rapt_pkg::fp_instruction(
                  decoded.uop.execute.memory.load,
                  decoded.uop.execute.memory.store,
                  decoded.uop.imm)
          ) != rapt_pkg::fp_writes_register(
              decoded.uop.execute.fp.valid, decoded.uop.execute.fp.op, encoding
          ))
        $fatal(1, "FP dependency metadata inst=%h", encoding);
      checks++;
    end
    for (int kind = 0; kind < 6; kind++) begin
      case (kind)
        0: encoding = 32'h0000000f;
        1: encoding = 32'h0000100f;
        2: encoding = 32'h0010200f;
        3: encoding = 32'h0000200f;
        4: encoding = 32'h0020200f;
        default: encoding = 32'h0040200f;
      endcase
      load_instruction(encoding);
      if (decoded.uop.trap || decoded.uop.execute.sys.kind !=
          (kind == 0 ? rapt_pkg::SYS_FENCE : kind == 1 ? rapt_pkg::SYS_FENCE_I
          : kind == 2 ? rapt_pkg::SYS_CBO_CLEAN : kind == 5 ? rapt_pkg::SYS_CBO_ZERO
          : rapt_pkg::SYS_CBO_INVAL))
        $fatal(1, "fence/CBO metadata");
      checks++;
    end
    $display("PASS: uop instruction metadata RV%0d checks=%0d uop_bits=%0d", X, checks,
             $bits(rapt_pkg::uop_t));
    $finish;
  end
endmodule


// ---- tb_uop_payload ----
`include "rapt.svh"
`include "rapt_if.svh"

// Compare packed constant operands against the generated decoder's full values.
// Check xtval reconstruction independently at both halves of a fetch boundary.
module tb_uop_payload;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t values, packed_values;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(
      .XLEN(X),
      .DerivedConstants(1'b0)
  ) value_decoder (
      .fetched,
      .csr_bcast,
      .decoded(values)
  );
  rapt_decode_slot #(
      .XLEN(X),
      .DerivedConstants(1'b1)
  ) packed_decoder (
      .fetched,
      .csr_bcast,
      .decoded(packed_values)
  );
  int checks = 0;
  logic [31:0] instruction;
  logic [X-1:0] expected, fetch_address;
  task automatic check(input logic condition, input string message);
    if (!condition) $fatal(1, "%s RV%0d inst=%h", message, X, fetched.inst);
    checks++;
  endtask
  task automatic operands(input logic [31:0] insn);
    fetched.inst = insn;
    #1;
    check(values.uop.trap == packed_values.uop.trap, "legality changed");
    if (!values.uop.trap) begin
      check(rapt_pkg::derive_op1(
            packed_values.op1,
            packed_values.uop.pc,
            packed_values.uop.imm,
            packed_values.uop.imm[16:12]
            ) == values.op1, "packed op1 differs from generated value");
      check(rapt_pkg::derive_op2(packed_values.op2, packed_values.uop.imm) == values.op2,
            "packed op2 differs from generated value");
    end else begin
      check(rapt_pkg::uop_tval(packed_values.uop
            ) == X'(insn[1:0] == 3 ? insn : {16'b0, insn[15:0]}),
            "illegal instruction raw bits lost");
    end
  endtask
  initial begin
    fetched = '0;
    csr_bcast.priv = `RAPT_PRIV_M;
    csr_bcast.fs = 2'b11;
    csr_bcast.tvm = 0;
    csr_bcast.tw = 0;
    csr_bcast.tsr = 0;
    csr_bcast.menvcfg_cbie = 2'b11;
    csr_bcast.menvcfg_cbcfe = 1;
    csr_bcast.menvcfg_cbze = 1;
    fetched.pc = rapt_pkg::pc_t'(64'hffff_ffff_8000_1000);
    // Full signed 12-bit range: I/load/store, including both extreme offsets.
    for (int i = 0; i < 4096; i++) begin
      operands({12'(i), 5'd1, 3'b000, 5'd2, 7'h13});
      check(packed_values.uop.imm == 32'($signed(12'(i))), "I sign extension");
      operands({7'(i >> 5), 5'd2, 5'd1, 3'b010, 5'(i), 7'h23});
      check(packed_values.uop.imm == 32'($signed(12'(i))), "S sign extension");
      operands({12'(i), 5'd1, 3'b010, 5'd2, 7'h03});
    end
    for (int i = 0; i < 64; i++) begin
      operands({6'b0, 6'(i), 5'd1, 3'b001, 5'd2, 7'h13});
      operands({6'b010000, 6'(i), 5'd1, 3'b101, 5'd2, 7'h13});
    end
    // U/J/B extremes and negative offsets that would fail zero extension on RV64.
    operands(32'h8000_00b7);
    check(rapt_pkg::derive_op1(
          packed_values.op1, fetched.pc, packed_values.uop.imm, packed_values.uop.imm[16:12]
          ) == X'($signed(32'h8000_0000)), "LUI upper sign");
    operands(32'h8000_0097);
    check(X'($signed(packed_values.uop.imm)) == X'($signed(32'h8000_0000)), "AUIPC upper sign");
    operands(32'hffdff0ef);
    check(X'($signed(packed_values.uop.imm)) == X'(-4), "JAL negative offset");
    operands(32'hfe208ee3);
    check(X'($signed(packed_values.uop.imm)) == X'(-4), "branch negative offset");
    // Every compressed encoding, including raw illegal values and C.LUI.
    for (int i = 0; i < 65536; i++) if ((i & 3) != 3) operands({16'b0, 16'(i)});
    // Fetch faults win over illegal decode and reconstruct either halfword.
    for (int high = 0; high < 2; high++) begin
      fetch_address = high != 0 ? X'(64'hffff_ffff_ffff_fffe) : X'(64'h0000_0000_3fff_fffe);
      fetched.pc = rapt_pkg::pc_t'(fetch_address);
      fetched.inst = 32'hffff_ffff;
      fetched.trap = 1;
      for (int page_fault = 0; page_fault < 2; page_fault++) begin
        fetched.cause = page_fault != 0 ? 6'd12 : 6'd1;
        for (int halfword = 0; halfword < 2; halfword++) begin
          fetched.fetch_tval_plus2 = 1'(halfword);
          expected = fetch_address + X'(2 * halfword);
          #1;
          check(packed_values.uop.cause == fetched.cause, "fetch cause priority");
          check(rapt_pkg::uop_tval(packed_values.uop) == expected, "fetch xtval halfword");
        end
      end
    end
    $display("PASS: compact uop payload RV%0d checks=%0d", X, checks);
    $finish;
  end
endmodule

// ---- tb_completion_guard ----
module completion_guard_case #(
    parameter int Entries = 7,
    parameter int GenerationBits = 3,
    parameter int PhysBits = 6,
    parameter int ArchBits = 5,
    parameter int Iterations = 10000,
    parameter int Seed = 1,
    parameter int IndexBits = Entries > 1 ? $clog2(Entries) : 1
) (
    output logic done
);
  logic candidate_valid;
  logic [IndexBits-1:0] candidate_index;
  logic [GenerationBits-1:0] candidate_generation;
  logic [PhysBits-1:0] candidate_prd;
  logic [ArchBits-1:0] candidate_rd;
  logic [Entries-1:0] live, executing;
  logic [GenerationBits-1:0] owner_generation[Entries];
  logic [PhysBits-1:0] owner_prd[Entries];
  logic [ArchBits-1:0] owner_rd[Entries];
  logic accept, identity_match, payload_match;
  logic identity_accept, identity_only_match, identity_payload_match;
  int unsigned random_state = Seed;

  rapt_completion_guard #(
      .Entries(Entries),
      .IndexBits(IndexBits),
      .GenerationBits(GenerationBits),
      .PhysBits(PhysBits),
      .ArchBits(ArchBits)
  ) dut (
      .*
  );
  rapt_completion_guard #(
      .Entries(Entries),
      .IndexBits(IndexBits),
      .GenerationBits(GenerationBits),
      .PhysBits(PhysBits),
      .ArchBits(ArchBits),
      .EnforcePayload(1'b0)
  ) identity_dut (
      .*,
      .accept(identity_accept),
      .identity_match(identity_only_match),
      .payload_match(identity_payload_match)
  );

  function automatic int unsigned random_word();
    random_state = random_state * 32'd1664525 + 32'd1013904223;
    return random_state;
  endfunction

  task automatic check_outputs(input string case_name);
    logic exp_identity, exp_payload, exp_accept, exp_identity_accept;
    begin
      exp_identity = 1'b0;
      exp_payload = 1'b0;
      exp_accept = 1'b0;
      exp_identity_accept = 1'b0;
      if (candidate_valid && int'(candidate_index) < Entries) begin
        exp_identity = live[candidate_index]
            && owner_generation[candidate_index] == candidate_generation;
        exp_payload = owner_prd[candidate_index] == candidate_prd
            && owner_rd[candidate_index] == candidate_rd;
        exp_accept = exp_identity && executing[candidate_index] && exp_payload;
        exp_identity_accept = exp_identity && executing[candidate_index];
      end
      #1;
      assert (identity_match == exp_identity && payload_match == exp_payload
              && accept == exp_accept)
      else
        $fatal(
            1,
            "%s: got id=%0b payload=%0b accept=%0b expected %0b/%0b/%0b",
            case_name,
            identity_match,
            payload_match,
            accept,
            exp_identity,
            exp_payload,
            exp_accept
        );
      assert (identity_only_match == exp_identity
              && identity_payload_match == exp_payload
              && identity_accept == exp_identity_accept)
      else $fatal(1, "%s: identity-only mode disagrees with reference", case_name);
    end
  endtask

  initial begin
    done = 1'b0;
    candidate_valid = 1'b0;
    candidate_index = '0;
    candidate_generation = '0;
    candidate_prd = '0;
    candidate_rd = '0;
    live = '0;
    executing = '0;
    for (int e = 0; e < Entries; e++) begin
      owner_generation[e] = GenerationBits'(e + 1);
      owner_prd[e] = PhysBits'(e + 3);
      owner_rd[e] = ArchBits'(e + 5);
    end

    candidate_valid = 1'b1;
    candidate_index = IndexBits'((Entries > 1) ? Entries - 1 : 0);
    live[candidate_index] = 1'b1;
    executing[candidate_index] = 1'b1;
    candidate_generation = owner_generation[candidate_index];
    candidate_prd = owner_prd[candidate_index];
    candidate_rd = owner_rd[candidate_index];
    check_outputs("exact owner");
    candidate_generation ^= GenerationBits'(1);
    check_outputs("stale generation");
    candidate_generation = owner_generation[candidate_index];
    candidate_prd ^= PhysBits'(1);
    check_outputs("wrong physical destination");
    candidate_prd = owner_prd[candidate_index];
    candidate_rd ^= ArchBits'(1);
    check_outputs("wrong architectural destination");
    candidate_rd = owner_rd[candidate_index];
    executing[candidate_index] = 1'b0;
    check_outputs("already completed owner");
    executing[candidate_index] = 1'b1;
    live[candidate_index] = 1'b0;
    check_outputs("dead owner");
    live[candidate_index] = 1'b1;
    candidate_valid = 1'b0;
    check_outputs("invalid candidate");
    if ((1 << IndexBits) > Entries) begin
      candidate_valid = 1'b1;
      candidate_index = IndexBits'(Entries);
      check_outputs("unused index encoding");
    end

    for (int iteration = 0; iteration < Iterations; iteration++) begin
      candidate_valid = random_word() & 1;
      candidate_index = IndexBits'(random_word());
      candidate_generation = GenerationBits'(random_word());
      candidate_prd = PhysBits'(random_word());
      candidate_rd = ArchBits'(random_word());
      live = Entries'(random_word());
      executing = Entries'(random_word());
      for (int e = 0; e < Entries; e++) begin
        owner_generation[e] = GenerationBits'(random_word());
        owner_prd[e] = PhysBits'(random_word());
        owner_rd[e] = ArchBits'(random_word());
      end
      check_outputs("random");
    end
    done = 1'b1;
  end
endmodule

module tb_completion_guard;
  logic done1, done7, done8, done64;
  completion_guard_case #(
      .Entries(1),
      .GenerationBits(1),
      .Iterations(10000),
      .Seed(11)
  ) c1 (
      done1
  );
  completion_guard_case #(
      .Entries(7),
      .GenerationBits(3),
      .Iterations(10000),
      .Seed(17)
  ) c7 (
      done7
  );
  completion_guard_case #(
      .Entries(8),
      .GenerationBits(4),
      .Iterations(10000),
      .Seed(23)
  ) c8 (
      done8
  );
  completion_guard_case #(
      .Entries(64),
      .GenerationBits(4),
      .Iterations(10000),
      .Seed(29)
  ) c64 (
      done64
  );
  initial begin
    wait (done1 && done7 && done8 && done64);
    $display(
        "PASS: completion ownership guard exact/stale/dead/payload/non-power-of-two randomized checks");
    $finish;
  end
endmodule

// ---- tb_completion_stage ----
module tb_completion_stage;
  localparam int Ports = rapt_pkg::CompletionPorts;
  localparam int PacketBits = $bits(rapt_pkg::completion_t);
  logic clock = 0, reset = 1, flush = 0;
  always #5 clock = ~clock;
  rapt_pkg::completion_t accepted[Ports], completion[Ports], expected[Ports];
  logic [PacketBits-1:0] pattern;
  int received[Ports];
  int flushes = 0;
  int unsigned rng = 32'hc0db2026;

  for (genvar p = 0; p < Ports; p++) begin : g_port
    rapt_completion_stage dut (
        .clock(clock),
        .reset(reset),
        .flush(flush),
        .accepted(accepted[p]),
        .completion(completion[p])
    );
  end

  function automatic int unsigned random_word();
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  initial begin
    for (int p = 0; p < Ports; p++) begin
      accepted[p] = '0;
      expected[p] = '0;
      received[p] = 0;
    end
    repeat (2) @(negedge clock);
    for (int cycle = 0; cycle < 4096; cycle++) begin
      reset = cycle % 257 == 0;
      flush = cycle % 19 < 2;
      if (flush) flushes++;
      for (int p = 0; p < Ports; p++) begin
        // Different full-width packets at every port catch crossed identities,
        // field skew, and cross-instance assertion-history aliasing.
        for (int b = 0; b < PacketBits; b++) begin
          if (b % 32 == 0) void'(random_word());
          pattern[b] = rng[b%32];
        end
        accepted[p] = rapt_pkg::completion_t'(pattern);
        accepted[p].valid = (cycle + p) % 4 != 0;
        expected[p] = accepted[p];
        expected[p].valid = accepted[p].valid && !reset && !flush;
      end
      @(posedge clock);
      #1;
      for (int p = 0; p < Ports; p++) begin
        assert (completion[p].valid == expected[p].valid)
        else $fatal(1, "valid mismatch cycle=%0d port=%0d", cycle, p);
        if (expected[p].valid) begin
          assert (completion[p] == expected[p])
          else $fatal(1, "packet mismatch cycle=%0d port=%0d", cycle, p);
          received[p]++;
        end
      end
      @(negedge clock);
    end
    for (int p = 0; p < Ports; p++)
    assert (received[p] > 2000)
    else $fatal(1, "insufficient port coverage");
    assert (flushes > 400)
    else $fatal(1, "insufficient flush coverage");
    $display("PASS: completion stage RV%0d ports=%0d cycles=4096 flushes=%0d", `RAPT_XLEN, Ports,
             flushes);
    $finish;
  end
endmodule

// ---- tb_cdb_streaming ----
module tb_cdb_streaming;
  typedef rapt_pkg::completion_t PacketT;
  logic clock = 0, reset = 1, flush = 0;
  always #5 clock = ~clock;
  PacketT integer_raw, fp_raw, shared_result, executing, packet;
  PacketT integer_expected[$], fp_expected[$];
  logic integer_accept, fp_accept, integer_enable, fp_ready;
  logic pipe_enable = 1, fp_issue_enable = 1;
  logic [31:0] random_state = 32'h4e231799;
  int serial = 1, emitted = 0, consecutive = 0, collisions = 0, fp_age = 0;
  bit previous_integer = 0, bypass = 0;
  rapt_cdb_arb dut (
      .clock,
      .reset,
      .flush,
      .integer_system_pipe_enable(pipe_enable),
      .fpu_issue_enable(fp_issue_enable),
      .wb_integer_system_raw(integer_raw),
      .wb_fpu(fp_raw),
      .wb_integer_system_accept(integer_accept),
      .wb_fpu_accept(fp_accept),
      .wb_shared(shared_result),
      .integer_system_issue_enable(integer_enable),
      .fpu_completion_ready(fp_ready)
  ,
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0)
  );
  task automatic random_next;
    random_state ^= random_state << 13;
    random_state ^= random_state >> 17;
    random_state ^= random_state << 5;
  endtask
  task automatic make_packet(output PacketT p);
    p = '0;
    p.valid = 1;
    p.result = `RAPT_XLEN'(serial);
    p.dest = $bits(p.dest)'(serial);
    p.generation = $bits(p.generation)'(serial >> 3);
    p.prd = $bits(p.prd)'(serial + 7);
    p.rd = $bits(p.rd)'(serial + 9);
    p.fp_flags_valid = (serial % 2) != 0;
    p.fp_flags = 5'(serial);
    serial++;
  endtask
  initial begin
    integer_raw = '0;
    fp_raw = '0;
    executing = '0;
    integer_accept = 0;
    fp_accept = 0;
    for (int cycle = 0; cycle < 10010; cycle++) begin
      @(negedge clock);
      random_next();
      reset = cycle < 2 || (cycle < 10000 && cycle % 1009 == 0);
      flush = cycle < 10000 && cycle % 137 == 0;
      pipe_enable = random_state[0] || random_state[1];
      fp_issue_enable = random_state[2] || random_state[3];
      integer_raw = executing;
      integer_accept = random_state[4] || random_state[5];
      fp_accept = random_state[6] || random_state[7];
      fp_raw = '0;
      #1;
      if (!reset && !flush && cycle < 10000 && fp_ready && random_state[15:13] == 0)
        make_packet(fp_raw);
      #1;
      if (reset || flush) begin
        integer_expected.delete();
        fp_expected.delete();
        executing = '0;
        fp_age = 0;
        previous_integer = 0;
        assert (!shared_result.valid && !integer_enable && !fp_ready)
        else $fatal(1, "reset/flush leaked a transfer");
      end else begin
        bypass = integer_raw.valid && integer_accept && fp_expected.size() == 0;
        assert (shared_result.valid == (bypass || integer_expected.size() + fp_expected.size() > 0))
        else $fatal(1, "lost or duplicated result at cycle %0d", cycle);
        if (shared_result.valid) begin
          if (bypass) begin
            packet = integer_raw;
            if (previous_integer) consecutive++;
            previous_integer = 1;
          end else if (integer_expected.size() != 0) begin
            packet = integer_expected.pop_front();
            if (previous_integer) consecutive++;
            previous_integer = 1;
          end else begin
            packet = fp_expected.pop_front();
            previous_integer = 0;
          end
          assert (shared_result === packet)
          else $fatal(1, "completion payload/identity corruption at cycle %0d", cycle);
          emitted++;
        end else previous_integer = 0;
        if (fp_expected.size() != 0) fp_age++;
        else fp_age = 0;
        assert (fp_age <= 2)
        else $fatal(1, "FP starvation");
        if (integer_raw.valid && integer_accept && !bypass) integer_expected.push_back(integer_raw);
        if (fp_raw.valid && fp_accept) fp_expected.push_back(fp_raw);
        if (bypass && fp_raw.valid && fp_accept) collisions++;
        if (integer_expected.size() != 0 && fp_expected.size() != 0) collisions++;
        assert (integer_expected.size() <= 1 && fp_expected.size() <= 1)
        else $fatal(1, "completion buffer overflow");
        executing = '0;
        if (integer_enable && cycle < 10000 && random_state[9:8] != 0) make_packet(executing);
      end
      @(posedge clock);
      #1;
    end
    assert (integer_expected.size() == 0 && fp_expected.size() == 0);
    assert (consecutive > 500 && collisions > 50 && emitted > 1000)
    else
      $fatal(
          1,
          "insufficient coverage: consecutive=%0d collisions=%0d emitted=%0d",
          consecutive,
          collisions,
          emitted
      );
    $display("PASS: CDB streaming XLEN=%0d emitted=%0d consecutive=%0d collisions=%0d", `RAPT_XLEN,
             emitted, consecutive, collisions);
    $finish;
  end
endmodule

// ---- tb_port_priority ----
module port_priority_case #(
    parameter int Ports = 2,
    LastPort = 0,
    parameter bit UniformSimplePorts = 0
) (
    output logic done = 0
);
  localparam int Entries = 7;
  logic [Entries-1:0] valid, ready, older[Entries], selected[Ports], claimed, baseline;
  logic [Ports-1:0] compatible[Entries], enabled;
  logic [31:0] random_state = 32'h7587319 ^ (Ports << 8) ^ LastPort;
  logic [Entries-1:0] expected[Ports], used;
  int p;
  rapt_issue_select #(
      .Entries(Entries),
      .Ports(Ports),
      .LastPort(LastPort),
      .UniformSimplePorts(UniformSimplePorts),
      .Rebalance(0)
  ) dut (
      .valid,
      .ready,
      .older,
      .compatible,
      .enabled,
      .selected,
      .claimed,
      .baseline_claimed(baseline)
  );
  task automatic random_next;
    random_state ^= random_state << 13;
    random_state ^= random_state >> 17;
    random_state ^= random_state << 5;
  endtask
  initial begin
    for (int cycle = 0; cycle < 2000; cycle++) begin
      random_next();
      valid = Entries'(random_state);
      random_next();
      ready = Entries'(random_state);
      random_next();
      enabled = Ports'(random_state);
      for (int e = 0; e < Entries; e++) begin
        random_next();
        compatible[e] = Ports'(random_state);
        if (UniformSimplePorts) begin
          compatible[e] = {Ports{random_state[0]}};
          compatible[e][LastPort] = random_state[1];
        end
        for (int o = 0; o < Entries; o++) older[o][e] = o < e;
      end
      used = '0;
      for (int port = 0; port < Ports; port++) expected[port] = '0;
      // Independent oracle builds a physical-port list with the deferred
      // port appended, then assigns the oldest remaining compatible entry.
      for (int rank = 0; rank < Ports; rank++) begin
        p = -1;
        if (rank == Ports - 1) p = LastPort;
        else begin
          int seen;
          seen = 0;
          for (int port = 0; port < Ports; port++)
          if (port != LastPort) begin
            if (seen == rank) p = port;
            seen++;
          end
        end
        for (int e = 0; e < Entries; e++)
        if (enabled[p] && valid[e] && ready[e] && compatible[e][p]
              && !used[e] && expected[p] == '0) begin
          expected[p][e] = 1;
          used[e] = 1;
        end
      end
      #1;
      for (int port = 0; port < Ports; port++)
      assert (selected[port] === expected[port])
      else
        $fatal(
            1, "priority Ports=%0d LastPort=%0d cycle=%0d port=%0d", Ports, LastPort, cycle, port
        );
      assert (claimed === used && baseline === used)
      else $fatal(1, "claim mismatch");
    end
    $display("PASS: static port priority Ports=%0d LastPort=%0d UniformSimplePorts=%0d", Ports,
             LastPort, UniformSimplePorts);
    done = 1;
  end
endmodule

module tb_port_priority;
  wire [19:0] done;
  for (genvar uniform_ports = 0; uniform_ports < 2; uniform_ports++) begin : g_uniform
    for (genvar n = 1; n <= 4; n++) begin : g_ports
      for (genvar last = 0; last < n; last++) begin : g_last
        port_priority_case #(
            .Ports(n),
            .LastPort(last),
            .UniformSimplePorts(uniform_ports != 0)
        ) test (
            .done(done[uniform_ports*10+n*(n-1)/2+last])
        );
      end
    end
  end
  initial begin
    wait (&done);
    $finish;
  end
endmodule

// ---- tb_backend_extensibility ----
`include "rapt_types.svh"

// An integration-only execution domain: no changes to rename, ROB, IQ or PRF
// are needed to route its uops, preserve its payload, or consume its results.
module tb_backend_extensibility #(
    parameter bit RecoveryExercise = 0
);
  import rapt_pkg::*;
  localparam int XLEN = CoreConfig.xlen;
  function automatic core_config_t extended_config();
    core_config_t c = CoreConfig;
    c.execution_domains = 6;
    c.completion_ports = 7;
    return c;
  endfunction
  localparam core_config_t Cfg = extended_config();
  localparam execution_domain_t CustomDomain = execution_domain_t'(5);

  typedef struct packed {
    int_op_uop_t int_op;
    branch_uop_t branch;
    memory_uop_t memory;
    fp_uop_t fp;
    sys_uop_t sys;
    logic [79:0] custom_control;
  } extended_execute_t;
  `RAPT_UOP_TYPE(extended_uop_t, xlen_t, arch_reg_t, scheduling_t, extended_execute_t)
  `RAPT_DISPATCH_SLOT_TYPE(extended_slot_t, extended_uop_t, xlen_t, phys_reg_t, rob_index_t,
                           rob_generation_t, CoreConfig.completion_dependencies)
  `RAPT_ISSUE_PACKET_TYPE(extended_issue_t, extended_uop_t, xlen_t, phys_reg_t, rob_index_t,
                          rob_generation_t)

  logic clock = 0;
  logic reset = 1;
  always #5 clock = ~clock;
  logic issue_enable = 0;
  idu_rnu_if #(.UopT(extended_uop_t)) idu_rnu ();
  rnu_rou_if #(.UopT(extended_uop_t)) rnu_rou ();
  rapt_recovery_if #(.RobEntries(Cfg.rob_entries)) recovery ();
  checkpoint_release_if #(.Ports(Cfg.completion_ports)) checkpoint_release ();
  execution_domain_t dispatch_candidate_domain[Cfg.steer_scan_entries];
  logic dispatch_candidate_valid[Cfg.steer_scan_entries];
  logic dispatch_candidate_ready[Cfg.steer_scan_entries];
  logic [index_bits(Cfg.steer_scan_entries)-1:0] dispatch_selected_candidate[DispatchWidth];
  extended_slot_t dispatch[DispatchWidth];
  logic dispatch_valid[rapt_pkg::DispatchWidth];
  completion_t completion[Cfg.completion_ports];
  rob_completion_owner_if #(.ENTRIES(Cfg.rob_entries)) completion_owner ();
  dispatch_capacity_t capacity[Cfg.execution_domains];
  dispatch_grant_t grant[Cfg.execution_domains];
  extended_issue_t iss, iss_b;
  extended_issue_t issue[1];
  assign iss = issue[0];
  assign iss_b = '0;
  dpu_iq_if #(.RS_SIZE(4)) queue ();
  exu_prf_if prf_rd ();
  rou_cmu_if rou_cmu ();
  rou_csr_if rou_csr ();
  rou_lsu_if rou_lsu ();
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  phys_reg_t map_snapshot[RNUMPkg], rat_snapshot[RNUMPkg];
  xlen_t rf[RNUMPkg], rf_map[RNUMPkg];
  logic [2:0] occupancy;

  `define TB_BACKEND_VALIDATE_COMPLETIONS RecoveryExercise
  `include "tb_backend_domain_dut.svh"
rapt_iq #(
      .Cfg(Cfg),
      .IQ_SIZE(4),
      .UopT(extended_uop_t),
      .SlotT(extended_slot_t),
      .IssueT(extended_issue_t)
  ) iq (
      .cancel_valid(recovery.redirect_valid),
      .cancel_head(recovery.head),
      .cancel_owner(recovery.owner),
      .clock,
      .reset,
      .cmu_bcast,
      .dispatch,
      .disp(queue),
      .completion,
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .local_operand_wake('{default: '0}),
      .combo_source('{default: '0}),
      .resource_ready('1)
  );

  `include "tb_core_bcast_defaults.svh"
  extended_issue_t issued[8];
  int issued_count = 0;
  int retired_count = 0;
  always @(posedge clock) begin
    if (!reset) begin
      if (iss.valid) begin
        issued[issued_count] = iss;
        issued_count++;
      end
      if (iss_b.valid) begin
        issued[issued_count] = iss_b;
        issued_count++;
      end
      if (rou_cmu.slot[0].valid) begin
        retired_count++;
        assert (RecoveryExercise || rou_cmu.slot[0].rd == retired_count)
        else $fatal(1, "retirement order A");
      end
      if (rou_cmu.slot[1].valid) begin
        retired_count++;
        assert (RecoveryExercise || rou_cmu.slot[1].rd == retired_count)
        else $fatal(1, "retirement order B");
      end
      assert (RecoveryExercise || !cmu_bcast.flush_pipe)
      else $fatal(1, "unexpected flush");
    end
  end

  function automatic extended_uop_t make_uop(input int rd);
    extended_uop_t u = '0;
    u.schedule.domain = CustomDomain;
    u.schedule.issue_ports = '1;
    u.pc = 'h8000_0000 + xlen_t'(4 * (rd - 1));

    u.inst = 32'h0000_0013;
    u.rd = arch_reg_t'(rd);
    if (RecoveryExercise && rd == 2) begin
      u.rd = '0;
      u.inst = 32'h0000_0863;
      u.execute.branch.conditional = 1;
    end
    u.execute.custom_control = 80'hfedc_ba98_7654_3210_0000 | 80'(rd);
    return u;
  endfunction

  task automatic send_one(input int rd, input int rs1, input xlen_t a, input xlen_t b);
    @(negedge clock);
    idu_rnu.slot[0].uop = make_uop(rd);
    idu_rnu.slot[0].pnpc = idu_rnu.slot[0].uop.pc + XLEN'(idu_rnu.slot[0].uop.c ? 2 : 4);
    idu_rnu.slot[0].rs1 = arch_reg_t'(rs1);
    idu_rnu.slot[0].op1 = a;
    idu_rnu.slot[0].op2 = b;
    idu_rnu.valid[0] = 1;
    do @(posedge clock); while (!idu_rnu.ready[0]);
    @(negedge clock);
    idu_rnu.valid[0] = 0;
  endtask

  task automatic respond(input int port, input int entry);
    completion[port] = '0;
    completion[port].valid = 1;
    completion[port].dest = issued[entry].dest;
    completion[port].generation = issued[entry].generation;
    completion[port].prd = issued[entry].prd;
    completion[port].rd = issued[entry].uop.rd;
    completion[port].result = issued[entry].op1 + issued[entry].op2;
    completion[port].npc = issued[entry].uop.pc + 4;
    // Job R: custom arithmetic on a fixed FP endpoint is not control flow.
    completion[port].updates.control_flow = issued[entry].uop.execute.branch.conditional
        || issued[entry].uop.execute.branch.jump || issued[entry].uop.execute.branch.indirect;
    // end Job R
  endtask

  initial begin
    init_csr_bcast_defaults(`RAPT_PRIV_M, 'h8000_1000, 0);
    rou_lsu.sq_ready = 1;
    rou_lsu.sq_empty = 1;
    foreach (completion[p]) completion[p] = '0;
    foreach (idu_rnu.slot[s]) begin
      idu_rnu.slot[s] = '0;
      idu_rnu.valid[s] = 0;
    end
    repeat (3) @(negedge clock);
    reset = 0;
    if (RecoveryExercise) begin
      issue_enable = 1;
      send_one(1, 0, 30, 3);
      wait (issued_count == 1);
      @(negedge clock);
      issue_enable = 0;
      send_one(2, 0, 0, 0);
      send_one(3, 0, 40, 4);
      wait (occupancy == 2);
      @(negedge clock);
      issue_enable = 1;
      wait (issued_count == 2);
      @(negedge clock);
      issue_enable = 0;
      assert (occupancy == 1)
      else $fatal(1, "young resident setup failed");
      respond(6, 1);
      completion[6].mispredict = 1;
      completion[6].npc = 'h8000_1000;
      completion[6].generation = issued[1].generation - rob_generation_t'(1);
      @(negedge clock);
      assert (!recovery.pending && occupancy == 1)
      else $fatal(1, "stale recovery changed IQ ownership");
      completion[6].generation = issued[1].generation;
      @(negedge clock);
      completion[6].valid = 0;
      assert (recovery.redirect_valid && recovery.owner == issued[1].dest
          && recovery.generation == issued[1].generation)
      else $fatal(1, "valid branch did not publish current recovery identity");
      issue_enable = 1;
      #1;
      assert (!iss.valid)
      else $fatal(1, "young IQ resident issued on real ROU redirect");
      repeat (3) @(negedge clock);
      assert (occupancy == 0 && issued_count == 2 && recovery.pending)
      else $fatal(1, "early cancellation lost pending fence or retained younger work");
      respond(5, 0);
      @(negedge clock);
      completion[5].valid = 0;
      wait (retired_count == 2);
      @(negedge clock);
      assert (!recovery.pending && rf[1] == 33 && issued_count == 2)
      else $fatal(1, "older retirement or precise cleanup failed after cancellation");
      $display(
          "PASS: RNU/ROU/IQ/PRF recovery: stale rejected, younger cancelled, older retired XLEN=%0d",
          XLEN);
      $finish;
    end
    send_one(1, 0, 'h1200, 'h34);
    send_one(2, 1, 0, 7);
    wait (occupancy == 2);
    @(negedge clock);
    issue_enable = 1;
    wait (issued_count == 1);
    repeat (3) @(negedge clock);
    assert (issued_count == 1)
    else $fatal(1, "dependent uop issued before completion");
    // Port 6 is beyond every production completion source.
    respond(6, 0);
    @(negedge clock);
    completion[6].valid = 0;
    wait (issued_count == 2);
    @(negedge clock);
    assert (issued[1].op1 == 'h1234)
    else $fatal(1, "new completion port did not wake IQ");
    respond(5, 1);
    @(negedge clock);
    completion[5].valid = 0;
    wait (retired_count == 2);
    @(negedge clock);
    assert (rf[1] == 'h1234 && rf[2] == 'h123b)
    else $fatal(1, "new ports did not write PRF");

    send_one(3, 0, 30, 3);
    send_one(4, 0, 40, 4);
    wait (issued_count == 4);
    @(negedge clock);
    respond(5, 2);
    respond(6, 3);
    @(negedge clock);
    completion[5].valid = 0;
    completion[6].valid = 0;
    wait (retired_count == 4);
    @(negedge clock);
    assert (rf[3] == 33 && rf[4] == 44)
    else $fatal(1, "simultaneous completion lost");
    for (int i = 0; i < 4; i++)
    assert (issued[i].uop.execute.custom_control == (80'hfedc_ba98_7654_3210_0000 | 80'(i + 1)))
    else $fatal(1, "extended payload lost in rename/dispatch/IQ");
    $display(
        "PASS: extra execution domain, extended uop, seven completion ports, IQ/ROB/PRF integration");
    $finish;
  end
  initial begin
    #20000;
    $fatal(1, "backend extension timeout: issued=%0d retired=%0d occupancy=%0d", issued_count,
           retired_count, occupancy);
  end
endmodule
`undef TB_BACKEND_VALIDATE_COMPLETIONS

// ---- tb_superscalar_widths ----
`include "rapt_types.svh"

// An integration-only execution domain: no changes to rename, ROB, IQ or PRF
// are needed to route its uops, preserve its payload, or consume its results.
module tb_superscalar_widths;
  import rapt_pkg::*;
  localparam int XLEN = CoreConfig.xlen;
  function automatic core_config_t extended_config();
    core_config_t c = CoreConfig;
    c.execution_domains = 6;
    c.completion_ports  = 7;
`ifdef RAPT_TEST_ODD_DEPTHS
    c.rename_entries = 7;
    c.dispatch_entries = 7;
    // Keep the odd capacity representable by the preset's shared ROB index
    // types (default now uses 32 entries rather than 64).
    c.rob_entries = CoreConfig.rob_entries - 1;
`endif
    return c;
  endfunction
  localparam core_config_t Cfg = extended_config();
  localparam int unsigned TestIssuePorts = Cfg.integer_issue_ports;
  localparam execution_domain_t CustomDomain = execution_domain_t'(5);

  typedef struct packed {
    int_op_uop_t int_op;
    branch_uop_t branch;
    memory_uop_t memory;
    fp_uop_t fp;
    sys_uop_t sys;
    logic [79:0] custom_control;
  } extended_execute_t;
  `RAPT_UOP_TYPE(extended_uop_t, xlen_t, arch_reg_t, scheduling_t, extended_execute_t)
  `RAPT_DISPATCH_SLOT_TYPE(extended_slot_t, extended_uop_t, xlen_t, phys_reg_t, rob_index_t,
                           rob_generation_t, CoreConfig.completion_dependencies)
  `RAPT_ISSUE_PACKET_TYPE(extended_issue_t, extended_uop_t, xlen_t, phys_reg_t, rob_index_t,
                          rob_generation_t)

  logic clock = 0;
  logic reset = 1;
  always #5 clock = ~clock;
  logic [TestIssuePorts-1:0] issue_enable;
  idu_rnu_if #(.UopT(extended_uop_t)) idu_rnu ();
  rnu_rou_if #(.UopT(extended_uop_t)) rnu_rou ();
  rapt_recovery_if #(.RobEntries(Cfg.rob_entries)) recovery ();
  checkpoint_release_if #(.Ports(Cfg.completion_ports)) checkpoint_release ();
  execution_domain_t dispatch_candidate_domain[Cfg.steer_scan_entries];
  logic dispatch_candidate_valid[Cfg.steer_scan_entries];
  logic dispatch_candidate_ready[Cfg.steer_scan_entries];
  logic [index_bits(Cfg.steer_scan_entries)-1:0] dispatch_selected_candidate[DispatchWidth];
  extended_slot_t dispatch[DispatchWidth];
  logic dispatch_valid[rapt_pkg::DispatchWidth];
  completion_t completion[Cfg.completion_ports];
  rob_completion_owner_if #(.ENTRIES(Cfg.rob_entries)) completion_owner ();
  dispatch_capacity_t capacity[Cfg.execution_domains];
  dispatch_grant_t grant[Cfg.execution_domains];
  extended_issue_t issue[TestIssuePorts];
  dpu_iq_if #(.RS_SIZE(8)) queue ();
  exu_prf_if prf_rd ();
  rou_cmu_if rou_cmu ();
  rou_csr_if rou_csr ();
  rou_lsu_if rou_lsu ();
  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  phys_reg_t map_snapshot[RNUMPkg], rat_snapshot[RNUMPkg];
  xlen_t rf[RNUMPkg], rf_map[RNUMPkg];
  logic [3:0] occupancy;

  `include "tb_backend_domain_dut.svh"
rapt_iq #(
      .Cfg(Cfg),
      .IQ_SIZE(8),
      .NumIssuePorts(TestIssuePorts),
      .UopT(extended_uop_t),
      .SlotT(extended_slot_t),
      .IssueT(extended_issue_t)
  ) iq (
      .cancel_valid(recovery.redirect_valid),
      .cancel_head(recovery.head),
      .cancel_owner(recovery.owner),
      .clock,
      .reset,
      .cmu_bcast,
      .dispatch,
      .disp(queue),
      .completion,
      .issue_enable,
      .issue,
      .occ_o(occupancy),
      .pmu_iq_full()
  ,
      .local_operand_wake('{default: '0}),
      .combo_source('{default: '0}),
      .resource_ready('1)
  );

  // Compare registered observations with real pre-edge handshakes, not with
  // post-edge queue state.  The dispatch PMU observes ordered UOQ-to-ROB
  // allocation; endpoint acceptance is intentionally a separate, potentially
  // sparse handshake in buffered mode.
  always @(posedge clock)
    if (!reset) begin
      automatic int allocation_count = 0;
      automatic int stopped_domain = 0;
      automatic dispatch_stop_t reason_before = rob.dispatch_stop;
      for (int s = 0; s < DispatchWidth; s++) allocation_count += int'(rob.deq_fire[s]);
      if (reason_before == DispatchStopEndpoint)
        stopped_domain = int'(rob.uoq_uops[rob.deq_index[allocation_count]].schedule.domain);
      #1;
      assert (rob.pmu_dispatch_count == allocation_count && rob.pmu_dispatch_reason == reason_before)
      else $fatal(1, "dispatch PMU sampled the wrong handshake edge");
      if (reason_before == DispatchStopEndpoint)
        assert (rob.pmu_dispatch_stop_domain == stopped_domain)
        else $fatal(1, "dispatch PMU used the wrong stopped-slot domain");
    end

  `include "tb_core_bcast_defaults.svh"
  localparam int Instructions = 192;
  int cycle = 0, sent = 0, retired = 0, issued_total = 0;
  int max_rename = 0, max_dispatch = 0, max_commit = 0;
  extended_issue_t pending  [$];
  extended_issue_t returned;
  always @(posedge clock)
    if (!reset) begin
      automatic int count;
      cycle++;
      for (int p = 0; p < TestIssuePorts; p++)
      if (issue[p].valid) begin
        automatic int id = int'((issue[p].uop.pc - 'h8000_0000) >> 2);
        assert (issue[p].op1 + issue[p].op2 == xlen_t'(2 + id / 7))
        else
          $fatal(
              1,
              "RAW/WAW value id=%0d got=%0d expected=%0d",
              id,
              issue[p].op1 + issue[p].op2,
              2 + id / 7
          );
        assert (issue[p].uop.execute.custom_control == 80'(id))
        else $fatal(1, "payload reordered");
        pending.push_back(issue[p]);
        issued_total++;
      end
      count = 0;
      for (int s = 0; s < RenameWidth; s++) count += int'(rnu_rou.valid[s] && rnu_rou.ready[s]);
      if (count > max_rename) max_rename = count;
      count = 0;
      for (int s = 0; s < DispatchWidth; s++) count += int'(dispatch_valid[s]);
      if (count > max_dispatch) max_dispatch = count;
      count = 0;
      for (int c = 0; c < CommitWidth; c++)
      if (rou_cmu.slot[c].valid) begin
        assert (rou_cmu.slot[c].pc == xlen_t'('h8000_0000 + 4 * retired))
        else $fatal(1, "retirement lost/duplicated/reordered at %0d", retired);
        retired++;
        count++;
      end
      if (count > max_commit) max_commit = count;
      assert (!cmu_bcast.flush_pipe)
      else $fatal(1, "unexpected flush");
    end
  // Finite bursts force completed instructions to accumulate for wide commit;
  // periodic issue pauses force partial dispatch and queue full/reclaim cases.
  always @(negedge clock) begin
    // Periodic stalls plus one long pause: the pause builds a dispatch backlog so
    // the multi-slot dispatch check below holds even when rename supplies one
    // uop per cycle and a deep window would otherwise drain it every cycle.
    issue_enable = (cycle % 11 < 4 || (cycle >= 20 && cycle < 50)) ? '0 : '1;
    for (int p = 0; p < Cfg.completion_ports; p++) completion[p] = '0;
    if (!reset && cycle % 5 == 0) begin
      for (int p = 0; p < Cfg.completion_ports; p++)
      if (pending.size() != 0) begin
        returned = pending.pop_front();
        completion[p].valid = 1'b1;
        completion[p].dest = returned.dest;
        completion[p].generation = returned.generation;
        completion[p].prd = returned.prd;
        completion[p].rd = returned.uop.rd;
        completion[p].result = returned.op1 + returned.op2;
        completion[p].npc = returned.uop.pc + 4;
      end
    end
  end
  initial begin
    init_csr_bcast_defaults(2'b11, 'h8000_1000, 1'b0);
    rou_lsu.sq_ready = 1;
    rou_lsu.sq_empty = 1;
    idu_rnu.valid = '{default: 0};
    idu_rnu.slot = '{default: '0};
    repeat (4) @(negedge clock);
    reset = 0;
    while (sent < Instructions) begin
      @(negedge clock);
      for (int s = 0; s < DecodeWidth; s++) begin
        automatic int id = sent + s;
        idu_rnu.slot[s] = '0;
        idu_rnu.valid[s] = id < Instructions;
        idu_rnu.slot[s].uop.schedule.domain = CustomDomain;
        idu_rnu.slot[s].uop.schedule.issue_ports = '1;
        idu_rnu.slot[s].uop.pc = xlen_t'('h8000_0000 + 4 * id);
        idu_rnu.slot[s].pnpc = idu_rnu.slot[s].uop.pc + 4;
        idu_rnu.slot[s].uop.inst = 32'h00000013;
        idu_rnu.slot[s].uop.rd = arch_reg_t'(1 + id % 7);
        idu_rnu.slot[s].uop.execute.custom_control = 80'(id);
        idu_rnu.slot[s].rs1 = id < 7 ? '0 : arch_reg_t'(1 + id % 7);
        idu_rnu.slot[s].op1 = id < 7 ? 1 : 0;
        idu_rnu.slot[s].op2 = 1;
      end
      @(posedge clock);
      for (int s = 0; s < DecodeWidth; s++) if (idu_rnu.valid[s] && idu_rnu.ready[s]) sent++;
    end
    @(negedge clock);
    idu_rnu.valid = '{default: 0};
    wait (retired == Instructions);
    repeat (3) @(negedge clock);
    assert (issued_total == Instructions)
    else $fatal(1, "issue count");
    for (int r = 1; r <= 7; r++)
    assert (rf[r] == xlen_t'(2 + (Instructions - r) / 7))
    else $fatal(1, "architectural value x%0d", r);
    assert ($countones(rename.free_q) == CoreConfig.phys_regs - CoreConfig.arch_regs)
    else $fatal(1, "physical register leak after WAW retirement");
    if (RenameWidth > 1)
      assert (max_rename > 1)
      else $fatal(1, "rename never multi-slot");
    if (DispatchWidth > 1)
      assert (max_dispatch > 1)
      else $fatal(1, "dispatch never multi-slot");
    if (CommitWidth > 1)
      assert (max_commit > 1)
      else $fatal(1, "commit never multi-slot");
    $display(
        "PASS: widths decode=%0d rename=%0d dispatch=%0d commit=%0d issue_ports=%0d; max=%0d/%0d/%0d; %0d uops",
        DecodeWidth, RenameWidth, DispatchWidth, CommitWidth, TestIssuePorts, max_rename,
        max_dispatch, max_commit, retired);
    $finish;
  end
  initial begin
    #200000;
    $fatal(1, "width test timeout sent=%0d issued=%0d retired=%0d", sent, issued_total, retired);
  end
endmodule
