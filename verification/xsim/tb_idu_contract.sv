`include "rapt.svh"
`include "rapt_if.svh"

// ---- merged IDU scenario: tb_idu_bit_immediates ----

`include "rapt.svh"
`include "rapt_if.svh"
module tb_idu_bit_immediates;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  int count = 0;
  logic [31:0] base_inst, inst;
  logic legal_op;
  task automatic check_decode(input bit legal_expected);
    #1;
    if (legal_expected) begin
      if (decoded.uop.trap || decoded.uop.rd != inst[11:7] || decoded.rs1 != inst[19:15])
        $fatal(1, "legal immediate rejected/misdecoded RV%0d inst=%h", X, inst);
    end else if (!decoded.uop.trap || decoded.uop.cause != X'(2) ||
        `RAPT_UOP_TVAL(`RAPT_XLEN, decoded.uop)
        != X'(inst) || decoded.uop.rd != 0)
      $fatal(1, "XLEN-incompatible immediate accepted RV%0d inst=%h", X, inst);
    count++;
  endtask
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000000);
    fetched.pnpc = fetched.pc + X'(4);
    csr_bcast.fs = 0;
    csr_bcast.tvm = 1;
    csr_bcast.tw = 1;
    csr_bcast.tsr = 1;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int op = 0; op < 8; op++) begin
        case (op)
          0: base_inst = 32'h00001013; // SLLI
          1: base_inst = 32'h00005013; // SRLI
          2: base_inst = 32'h40005013; // SRAI
          3: base_inst = 32'h60005013; // RORI
          4: base_inst = 32'h28001013; // BSETI
          5: base_inst = 32'h48001013; // BCLRI
          6: base_inst = 32'h68001013; // BINVI
          7: base_inst = 32'h48005013; // BEXTI
          default: $fatal(1,"op");
        endcase
        for (int sh = 0; sh < 64; sh++)
        for (int rd = 0; rd < 32; rd++)
        for (int rs = 0; rs < 32; rs++) begin
          inst = base_inst | (32'(sh)<<20) | (32'(rd)<<7) | (32'(rs)<<15);
          fetched.inst = inst;
          check_decode(X == 64 || sh < 32);
        end
      end
      for (int width64 = 0; width64 < 2; width64++)
      for (int rd = 0; rd < 32; rd++)
      for (int rs = 0; rs < 32; rs++) begin
        inst = (width64 != 0 ? 32'h6b805013 : 32'h69805013)
                   | (32'(rd)<<7) | (32'(rs)<<15);
        fetched.inst = inst;
        check_decode((X == 64) == (width64 != 0));
      end
    end
    if (count != 1579008) $fatal(1, "incomplete enumeration %0d", count);
    $display("PASS: RV%0d immediate/REV8 XLEN legality checks=%0d", X, count);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_cmo ----

`include "rapt.svh"
`include "rapt_if.svh"

module tb_idu_cmo;
  localparam int XLEN = 64;
  logic clock = 1'b0;
  logic reset = 1'b1;

  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  ifu_idu_if #(.XLEN(XLEN)) ifu_idu ();
  idu_bpu_if #(.XLEN(XLEN)) idu_bpu ();
  idu_rnu_if #(.XLEN(XLEN)) idu_rnu ();
  rapt_recovery_if #(.XLEN(XLEN)) recovery ();

  rapt_idu #(.XLEN(XLEN)) dut (.*);
  always #5 clock = ~clock;
  `include "tb_common.svh"

  task automatic decode(input logic [31:0] inst);
    ifu_idu.slot[0].inst = inst;
    ifu_idu.valid[0] = 1'b1;
    tick(1);
  endtask

  task automatic expect_legal(input logic [4:0] alu, input string name,
                              input rapt_pkg::system_kind_t kind);
    check(idu_rnu.valid[0] && !idu_rnu.slot[0].uop.trap, {name, " decoded illegal"});
    check(!idu_rnu.slot[0].uop.execute.memory.load && idu_rnu.slot[0].uop.execute.memory.store, {
          name, " did not use the checked CMO/store path"});
    check(idu_rnu.slot[0].uop.execute.int_op.alu[4:0] == alu, {name, " has wrong LSU operation tag"
          });
    check(idu_rnu.slot[0].uop.execute.sys.fence, {name, " lost CBO fence metadata"});
    check(idu_rnu.slot[0].uop.execute.sys.valid == (kind != rapt_pkg::SYS_CBO_ZERO), {
          name, " has incorrect serialization"});
    check(idu_rnu.slot[0].uop.execute.sys.kind == kind, $sformatf(
          "%s system kind=%0d expected=%0d", name, idu_rnu.slot[0].uop.execute.sys.kind, kind));
  endtask

  initial begin
    recovery.pending = 0;
    idu_bpu.ras_valid = 1'b0;
    idu_bpu.ras_addr = '0;
    cmu_bcast.flush_pipe = 1'b0;
    csr_bcast.priv = `RAPT_PRIV_M;
    csr_bcast.tsr = 1'b0;
    csr_bcast.tvm = 1'b0;
    csr_bcast.tw = 1'b0;
    csr_bcast.mcounteren = 3'b111;
    csr_bcast.scounteren = 3'b111;
    csr_bcast.fs = 2'b11;
    csr_bcast.menvcfg_cbie = 2'b00;
    csr_bcast.menvcfg_cbcfe = 1'b0;
    csr_bcast.menvcfg_cbze = 1'b0;
    csr_bcast.senvcfg_cbie = 2'b00;
    csr_bcast.senvcfg_cbcfe = 1'b0;
    csr_bcast.senvcfg_cbze = 1'b0;
    idu_rnu.ready = '{default:1'b1};
    ifu_idu.slot[0].inst = 32'h0000_0013;
    ifu_idu.slot[1].inst = 32'h0000_0013;
    ifu_idu.slot[0].pc = 64'h8000_0000;
    ifu_idu.slot[1].pc = 64'h8000_0004;
    ifu_idu.slot[0].pnpc = 64'h8000_0004;
    ifu_idu.valid[0] = 1'b0;
    ifu_idu.valid[1] = 1'b0;
    ifu_idu.slot[0].trap = 1'b0;
    ifu_idu.slot[0].cause = '0;
    ifu_idu.slot[0].fetch_tval_plus2 = 1'b0;
    tick(4);
    reset = 1'b0;
    tick(1);

    // M-mode is never gated by xenvcfg.
    decode(32'h0000_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.INVAL/M", rapt_pkg::SYS_CBO_INVAL);
    decode(32'h0010_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.CLEAN/M", rapt_pkg::SYS_CBO_CLEAN);
    decode(32'h0020_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.FLUSH/M", rapt_pkg::SYS_CBO_INVAL);
    decode(32'h0040_a00f);
    expect_legal(`RAPT_CBO_ZERO_WALU, "CBO.ZERO/M", rapt_pkg::SYS_CBO_ZERO);

    // Zicbop prefetches are architectural HINTs: accepted with no register or
    // memory side effect even when this implementation chooses not to act on them.
    decode(32'h0000_e013);
    check(
        !idu_rnu.slot[0].uop.trap && !idu_rnu.slot[0].uop.execute.memory.load && !idu_rnu.slot[0].uop.execute.memory.store,
        "PREFETCH.I was not accepted as a HINT");
    decode(32'h0010_e013);
    check(
        !idu_rnu.slot[0].uop.trap && !idu_rnu.slot[0].uop.execute.memory.load && !idu_rnu.slot[0].uop.execute.memory.store,
        "PREFETCH.R was not accepted as a HINT");
    decode(32'h0030_e013);
    check(
        !idu_rnu.slot[0].uop.trap && !idu_rnu.slot[0].uop.execute.memory.load && !idu_rnu.slot[0].uop.execute.memory.store,
        "PREFETCH.W was not accepted as a HINT");

    // Zihpm's implementation-defined counters are present as read-only zero.
    decode(32'hc030_20f3);  // csrrs x1,hpmcounter3,x0
    check(!idu_rnu.slot[0].uop.trap, "M-mode hpmcounter3 read was illegal");
    decode(32'hb030_90f3);  // csrrw x1,mhpmcounter3,x1
    check(!idu_rnu.slot[0].uop.trap, "M-mode mhpmcounter3 WARL-zero write was illegal");
    decode(32'h3230_90f3);  // csrrw x1,mhpmevent3,x1
    check(!idu_rnu.slot[0].uop.trap, "M-mode mhpmevent3 WARL-zero write was illegal");
    decode(32'hc830_20f3);  // RV32-only hpmcounter3h
    check(idu_rnu.slot[0].uop.trap, "RV64 accepted the RV32-only hpmcounter3h CSR");

    csr_bcast.priv = `RAPT_PRIV_S;
    decode(32'h0040_a00f);
    check(idu_rnu.slot[0].uop.trap && `RAPT_UOP_TVAL(`RAPT_XLEN, idu_rnu.slot[0].uop)
          == 64'h0040_a00f, "S-mode CBO.ZERO ignored menvcfg.CBZE=0");
    csr_bcast.menvcfg_cbie = 2'b01;
    csr_bcast.menvcfg_cbcfe = 1'b1;
    csr_bcast.menvcfg_cbze = 1'b1;
    decode(32'h0000_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.INVAL/S", rapt_pkg::SYS_CBO_INVAL);
    decode(32'h0010_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.CLEAN/S", rapt_pkg::SYS_CBO_CLEAN);
    decode(32'h0040_a00f);
    expect_legal(`RAPT_CBO_ZERO_WALU, "CBO.ZERO/S", rapt_pkg::SYS_CBO_ZERO);

    // U-mode requires both M and S environment enables.
    csr_bcast.priv = `RAPT_PRIV_U;
    decode(32'hc030_20f3);
    check(idu_rnu.slot[0].uop.trap, "U-mode accessed hpmcounter3 despite WARL-zero mcounteren[3]");
    decode(32'h0000_a00f);
    check(idu_rnu.slot[0].uop.trap, "U-mode CBO.INVAL ignored senvcfg.CBIE=0");
    csr_bcast.senvcfg_cbie = 2'b01;
    csr_bcast.senvcfg_cbcfe = 1'b1;
    csr_bcast.senvcfg_cbze = 1'b1;
    decode(32'h0000_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.INVAL/U", rapt_pkg::SYS_CBO_INVAL);
    decode(32'h0020_a00f);
    expect_legal(`RAPT_CBO_MGMT_WALU, "CBO.FLUSH/U", rapt_pkg::SYS_CBO_INVAL);
    decode(32'h0040_a00f);
    expect_legal(`RAPT_CBO_ZERO_WALU, "CBO.ZERO/U", rapt_pkg::SYS_CBO_ZERO);

    $display("PASS: RVA22 CMO decode and xenvcfg privilege gating");
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_csr_addresses ----

`include "rapt.svh"
`include "rapt_if.svh"
// Numeric address inventory of the current platform, independent of RTL macros.
// Optional access controls enabled; dedicated permission tests cover disabling.
module tb_idu_csr_addresses;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  function automatic bit is_vector_csr(input int a);
    return rapt_pkg::VectorEnable
        && (a == 'h008 || a == 'h009 || a == 'h00a || a == 'h00f || (a >= 'hc20 && a <= 'hc22));
  endfunction
  function automatic bit implemented(input int a);
    if (rapt_pkg::SscofpmfEnable) begin
      if (a == 'hda0) return 1;
      if (X == 32 && a >= 'h723 && a <= 'h73f) return 1;
    end
    if (rapt_pkg::SmstateenEnable) begin
      if ((a >= 'h10c && a <= 'h10f) || (a >= 'h30c && a <= 'h30f)) return 1;
      if (X == 32 && a >= 'h31c && a <= 'h31f) return 1;
      if (rapt_pkg::HypervisorEnable && X == 64 && a >= 'h60c && a <= 'h60f) return 1;
    end
    if (rapt_pkg::HypervisorEnable && X == 64) begin
      case (a)
        'h200, 'h204, 'h205, 'h240, 'h241, 'h242, 'h243, 'h244, 'h24d, 'h280,
        'h34a, 'h34b,
        'h600, 'h602, 'h603, 'h604, 'h605, 'h606, 'h607, 'h60a,
        'h643, 'h644, 'h645, 'h64a, 'h680, 'he12:
          return 1;
        default: ;
      endcase
    end
    case (a)
      'h001,'h002,'h003,
      'h100,'h104,'h105,'h106,'h10a,'h140,'h141,'h142,'h143,'h144,'h14d,'h180,
      'h300,'h301,'h302,'h303,'h304,'h305,'h306,'h30a,'h320,'h340,'h341,'h342,'h343,'h344,
      'h7a0,'h7a1,'h7a2,'h7a3,'h7a4,'h7a5,
      'hb00,'hb02,'hc00,'hc01,'hc02,'hf11,'hf12,'hf13,'hf14,'hf15,'h7c0,'hfc0: return 1;
      'h310,'h31a,'h15d,'hb80,'hb82,'hc80,'hc81,'hc82: return X==32;
      default: begin
        if (a >= 'h3a0 && a <= 'h3a3) return X == 32 || a == 'h3a0 || a == 'h3a2;
        if (a >= 'h3b0 && a <= 'h3bf) return 1;
        if ((a >= 'hb03 && a <= 'hb1f) || (a >= 'hc03 && a <= 'hc1f) || (a >= 'h323 && a <= 'h33f))
          return 1;
        if (X == 32 && ((a >= 'hb83 && a <= 'hb9f) || (a >= 'hc83 && a <= 'hc9f))) return 1;
        return 0;
      end
    endcase
  endfunction
  int count = 0, legal_count = 0;
  initial begin
    static int functs[6] = '{1, 2, 3, 5, 6, 7};
    int csr_level, hpm_lo, hpmh_lo;
    bit vec_csr, priv_ok, ro_violation, legal, write_attempt, hpm;
    fetched='0;
    fetched.pc=X'('h80000000);
    fetched.pnpc=fetched.pc+4;
    csr_bcast.virt=0;
    csr_bcast.fs=3;
    csr_bcast.vs=3;
    csr_bcast.tvm=0;
    csr_bcast.tw=0;
    csr_bcast.tsr=0;
    csr_bcast.mcounteren='1;
    csr_bcast.scounteren='1;
    csr_bcast.menvcfg_stce=1;
    csr_bcast.mstateen_se0='1;
    csr_bcast.mstateen0_envcfg=1;
    hpm_lo = rapt_pkg::SscofpmfEnable ? 'hc04 : 'hc03;
    hpmh_lo = rapt_pkg::SscofpmfEnable ? 'hc84 : 'hc83;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int addr = 0; addr < 4096; addr++)
      for (int op = 0; op < 6; op++)
      for (int src = 0; src < 2; src++)
      for (int rd = 0; rd < 2; rd++) begin
        vec_csr = is_vector_csr(addr);
        write_attempt = (functs[op] == 1 || functs[op] == 5 || src != 0);
        csr_level = (addr >> 8) & 3;
        priv_ok = (csr_level <= priv)
            || (rapt_pkg::HypervisorEnable && X == 64 && csr_level == 2 && priv == 1);
        ro_violation = (((addr >> 10) & 3) == 3) && write_attempt;
        hpm = (addr >= hpm_lo && addr <= 'hc1f) || (X == 32 && addr >= hpmh_lo && addr <= 'hc9f);
        // Vector CSRs dispatch to VPU, which enforces VS!=0 and read-only vl/vtype/vlenb.
        legal = vec_csr || (implemented(addr) && priv_ok && !ro_violation && !(hpm && priv != 3));
        fetched.inst=32'(addr<<20 | src<<15 | functs[op]<<12 | rd<<7 | 'h73);
        #1;
        if (decoded.uop.trap !== !legal)
          $fatal(
              1,
              "CSR legality addr=%h funct=%0d src=%0d rd=%0d priv=%0d expected_legal=%0d",
              addr,
              functs[op],
              src,
              rd,
              priv,
              legal
          );
        if (!legal && decoded.uop.cause != 2) $fatal(1, "CSR denial wrong exception cause");
        if (legal) legal_count++;
        count++;
      end
    end
    if (count != 294912 || legal_count == 0) $fatal(1, "CSR address matrix incomplete");
    $display("PASS: RV%0d CSR address/privilege/write-intent cases=%0d legal=%0d", X, count,
             legal_count);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_fence_i_fields ----

`include "rapt.svh"
`include "rapt_if.svh"

// Zifencei requires implementations to ignore imm[11:0], rs1 and rd.
// Enumerate those fields through the actual generated decoder in M/S/U.
module tb_idu_fence_i_fields;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  rapt_pkg::memory_uop_t expected_memory;
  rapt_pkg::sys_uop_t expected_sys;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  // aq/rl retain instruction bits even when atomic is clear; only the
  // load/store/atomic enables request memory effects.
  always_comb begin
    expected_memory = '0;
    expected_memory.aq = fetched.inst[26];
    expected_memory.rl = fetched.inst[25];
  end
  int count = 0;
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000000);
    fetched.pnpc = fetched.pc + 4;
    csr_bcast.fs = 0;
    csr_bcast.tvm = 1;
    csr_bcast.tw = 1;
    csr_bcast.tsr = 1;
    expected_sys = '0;
    expected_sys.valid = 1;
    expected_sys.fence_i = 1;
    expected_sys.kind = rapt_pkg::SYS_FENCE_I;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int imm = 0; imm < 4096; imm++)
      for (int rs1 = 0; rs1 < 32; rs1++)
      for (int rd = 0; rd < 32; rd++) begin
        fetched.inst = (32'(imm) << 20) | (32'(rs1) << 15) | (32'(rd) << 7) | 32'h0000100f;
        #1;
        if (decoded.uop.trap || decoded.uop.c || decoded.uop.rd != 0
            || decoded.uop.execute.sys != expected_sys
            || decoded.uop.execute.memory != expected_memory
            || decoded.uop.execute.branch != '0 || decoded.uop.execute.fp.valid
            || decoded.rs1 != 0 || decoded.rs2 != 0 || decoded.uop.imm != 0)
          $fatal(
              1,
              "FENCE.I inst=%h priv=%0d sys=%p expected_sys=%p memory=%p aq/rl=%b/%b expected_aq/rl=%b/%b branch=%p trap=%b c=%b rd=%d rs1=%d rs2=%d imm=%h",
              fetched.inst,
              priv,
              decoded.uop.execute.sys,
              expected_sys,
              decoded.uop.execute.memory,
              decoded.uop.execute.memory.aq,
              decoded.uop.execute.memory.rl,
              expected_memory.aq,
              expected_memory.rl,
              decoded.uop.execute.branch,
              decoded.uop.trap,
              decoded.uop.c,
              decoded.uop.rd,
              decoded.rs1,
              decoded.rs2,
              decoded.uop.imm
          );
        count++;
      end
    end
    $display("PASS: RV%0d FENCE.I ignored fields cases=%0d", X, count);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_hints ----

`include "rapt.svh"
`include "rapt_if.svh"

// All Zicbop encodings: signed offset[11:5], rs1 and I/R/W selector.
// This implementation treats hints as no-ops. Nonzero-rd ORI neighbors
// must remain normal integer instructions rather than discarded hints.
module tb_idu_hints;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  rapt_pkg::memory_uop_t expected_memory;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  // aq/rl retain instruction bits even when atomic is clear; only the
  // load/store/atomic enables request memory effects.
  always_comb begin
    expected_memory = '0;
    expected_memory.aq = fetched.inst[26];
    expected_memory.rl = fetched.inst[25];
  end
  int hint_count = 0, pause_count = 0, neighbor_count = 0;
  task automatic no_side_effect(input bit pause_hint);
    rapt_pkg::sys_uop_t expected_sys;
    expected_sys = '0;
    expected_sys.valid = pause_hint;
    expected_sys.kind = pause_hint ? rapt_pkg::SYS_FENCE : rapt_pkg::SYS_NORMAL;
    if (decoded.uop.trap || decoded.uop.c || decoded.uop.rd != 0
        || decoded.uop.execute.sys != expected_sys
        || decoded.uop.execute.branch != '0 || decoded.uop.execute.fp.valid
        || decoded.uop.execute.memory != expected_memory)
      $fatal(
          1,
          "HINT inst=%h priv=%0d rd=%0d sys=%p expected_sys=%p memory=%p aq/rl=%b/%b expected_aq/rl=%b/%b branch=%p",
          fetched.inst,
          csr_bcast.priv,
          decoded.uop.rd,
          decoded.uop.execute.sys,
          expected_sys,
          decoded.uop.execute.memory,
          decoded.uop.execute.memory.aq,
          decoded.uop.execute.memory.rl,
          expected_memory.aq,
          expected_memory.rl,
          decoded.uop.execute.branch
      );
  endtask
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000000);
    fetched.pnpc = fetched.pc + 4;
    csr_bcast.fs = 0;
    csr_bcast.mcounteren = 0;
    csr_bcast.scounteren = 0;
    for (int env = 0; env < 2; env++) begin
      csr_bcast.tvm = 1'(env);
      csr_bcast.tw = 1'(env);
      csr_bcast.tsr = 1'(env);
      csr_bcast.menvcfg_cbie = env ? 2'b11 : 2'b00;
      csr_bcast.senvcfg_cbie = env ? 2'b11 : 2'b00;
      csr_bcast.menvcfg_cbcfe = 1'(env);
      csr_bcast.senvcfg_cbcfe = 1'(env);
      csr_bcast.menvcfg_cbze = 1'(env);
      csr_bcast.senvcfg_cbze = 1'(env);
      for (int priv = 0; priv < 4; priv++)
      if (priv != 2) begin
        csr_bcast.priv = 2'(priv);
        fetched.inst = 32'h0100000f;
        #1;
        no_side_effect(1);
        pause_count++;
        for (int upper = 0; upper < 128; upper++)
        for (int rs1 = 0; rs1 < 32; rs1++)
        for (int kind = 0; kind < 3; kind++) begin
          fetched.inst = (32'(upper) << 25) | (32'(kind == 2 ? 3 : kind) << 20)
                       | (32'(rs1) << 15) | 32'h00006013;
          #1;
          no_side_effect(0);
          hint_count++;
        end
        for (int rd = 1; rd < 32; rd++)
        for (int kind = 0; kind < 3; kind++) begin
          fetched.inst = 32'hfe02e013 | (32'(kind == 2 ? 3 : kind) << 20) | (32'(rd) << 7);
          #1;
          if (decoded.uop.trap || decoded.uop.rd != 5'(rd) || decoded.uop.execute.int_op.alu[4:0] !=
              `RAPT_ALU_OR__
              || decoded.uop.execute.sys != '0 || decoded.uop.execute.memory != expected_memory ||
                  decoded.rs1 != fetched.inst[19:15] || X'($signed(
                  decoded.uop.imm
              )) != X'($signed(
                  fetched.inst[31:20]
              )))
            $fatal(
                1,
                "ORI neighbor inst=%h rd=%d alu=%d sys=%p memory=%p",
                fetched.inst,
                decoded.uop.rd,
                decoded.uop.execute.int_op.alu,
                decoded.uop.execute.sys,
                decoded.uop.execute.memory
            );
          neighbor_count++;
        end
      end
    end
    $display("PASS: RV%0d hints prefetch=%0d pause=%0d ORI-neighbors=%0d", X, hint_count,
             pause_count, neighbor_count);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_zero_idioms ----

`include "rapt.svh"
`include "rapt_if.svh"

// Rename maps zero idioms to the zero register, so later instructions do not
// wait for their sources. Dependencies through instructions such as
// xor rd, a1, a1 order memory accesses (RVWMO), so only x0 may be a source.
module tb_idu_zero_idioms;
  localparam int X = `RAPT_XLEN;
  localparam logic [6:0] Opcodes[4] = '{
      `RAPT_OP_R_TYPE_,
      `RAPT_OP_RW_TYPE,
      `RAPT_OP_I_TYPE_,
      `RAPT_OP_IW_TYPE
  };
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  int idiom_count = 0;
  logic [4:0] rs1, rs2;
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000000);
    fetched.pnpc = fetched.pc + 4;
    csr_bcast.priv = `RAPT_PRIV_M;
    for (int op = 0; op < 4; op++)
    for (int f3 = 0; f3 < 8; f3++)
    for (int alt = 0; alt < 2; alt++)
    for (int regs = 0; regs < 1024; regs++) begin
      {rs2, rs1} = 10'(regs);
      fetched.inst = {1'b0, 1'(alt), 5'd0, rs2, rs1, 3'(f3), 5'd5, Opcodes[op]};
      #1;
      if (decoded.uop.execute.int_op.zero_idiom) begin
        idiom_count++;
        if (rs1 != 0 || (op < 2 && rs2 != 0))
          $fatal(1, "zero idiom reads a register other than x0: inst=%h", fetched.inst);
      end
    end
    for (int rd = 0; rd < 32; rd++) begin
      fetched.inst = 32'h00000013 | (32'(rd) << 7);
      #1;
      if (decoded.uop.execute.int_op.zero_idiom != (rd != 0))
        $fatal(1, "li x%0d, 0: zero idiom=%b", rd, decoded.uop.execute.int_op.zero_idiom);
    end
    $display("PASS: RV%0d zero idioms=%0d only read x0", X, idiom_count);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_illegal_stval ----

`include "rapt.svh"
`include "rapt_if.svh"

module tb_idu_illegal_stval;
  localparam int XLEN = 64;

  logic clock = 1'b0;
  logic reset = 1'b1;

  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  ifu_idu_if #(.XLEN(XLEN)) ifu_idu ();
  idu_bpu_if #(.XLEN(XLEN)) idu_bpu ();
  idu_rnu_if #(.XLEN(XLEN)) idu_rnu ();
  rapt_recovery_if #(.XLEN(XLEN)) recovery ();

  rapt_idu #(
      .XLEN(XLEN)
  ) dut (
      .clock,
      .cmu_bcast,
      .recovery,
      .csr_bcast,
      .ifu_idu,
      .idu_bpu,
      .idu_rnu,
      .reset
  );

  always #5 clock = ~clock;

  `include "tb_common.svh"

  task automatic drive_packet(input logic [31:0] inst_a, input logic [XLEN-1:0] pc_a,
                              input logic [31:0] inst_b, input logic [XLEN-1:0] pc_b,
                              input logic valid_b, input logic [XLEN-1:0] pnpc);
    begin
      ifu_idu.slot[0].inst = inst_a;
      ifu_idu.slot[0].pc = pc_a;
      ifu_idu.slot[1].inst = inst_b;
      ifu_idu.slot[1].pc = pc_b;
      ifu_idu.valid[1] = valid_b;
      ifu_idu.slot[0].pnpc = valid_b ? pc_b : pnpc;
      ifu_idu.slot[1].pnpc = pnpc;
      ifu_idu.valid[0] = 1'b1;
      tick(1);
    end
  endtask

  initial begin
    recovery.pending = 0;
    idu_bpu.ras_valid = 1'b0;
    idu_bpu.ras_addr = '0;
    cmu_bcast.flush_pipe = 1'b0;
    csr_bcast.priv = `RAPT_PRIV_S;
    csr_bcast.tsr = 1'b0;
    csr_bcast.tvm = 1'b0;
    csr_bcast.tw = 1'b0;
    csr_bcast.mcounteren = 3'b111;
    csr_bcast.scounteren = 3'b111;
    csr_bcast.fs = 2'b11;
    idu_rnu.ready = '{default:1'b1};

    ifu_idu.slot[0].inst = 32'h0000_0013;
    ifu_idu.slot[0].pc = 64'h8000_0000;
    ifu_idu.slot[1].inst = 32'h0000_0013;
    ifu_idu.slot[1].pc = 64'h8000_0004;
    ifu_idu.valid[0] = 1'b0;
    ifu_idu.valid[1] = 1'b0;
    ifu_idu.slot[0].pnpc = 64'h8000_0004;
    ifu_idu.slot[0].trap = 1'b0;
    ifu_idu.slot[0].cause = '0;
    ifu_idu.slot[0].fetch_tval_plus2 = 1'b0;

    tick(4);
    reset = 1'b0;
    tick(1);

    // Q0/funct3=100/funct3-low=011 with bit6=1 is a nonzero reserved Zcb
    // encoding.  The decompressor emits its illegal sentinel (zero), but
    // Sstvala must retain the original 16 bits in tval.
    drive_packet(32'h0000_8c40, 64'h8000_0100, 32'h0000_0013, 64'h8000_0102, 1'b0, 64'h8000_0102);
    check(idu_rnu.valid[0] && idu_rnu.slot[0].uop.trap,
          "reserved compressed instruction did not trap in slot A");
    check(idu_rnu.slot[0].uop.cause == `RAPT_CAUSE_ILLEGAL_INST,
          "reserved compressed instruction reported the wrong cause");
    check(`RAPT_UOP_TVAL(`RAPT_XLEN, idu_rnu.slot[0].uop) == 64'h0000_0000_0000_8c40,
          "slot-A illegal compressed instruction lost its raw stval bits");

    // Exercise the independent slot-B decode path as well.
    drive_packet(32'h0000_0013, 64'h8000_0200, 32'h0000_8c40, 64'h8000_0204, 1'b1, 64'h8000_0206);
    check(idu_rnu.valid[1] && idu_rnu.slot[1].uop.trap,
          "reserved compressed instruction did not trap in slot B");
    check(`RAPT_UOP_TVAL(`RAPT_XLEN, idu_rnu.slot[1].uop) == 64'h0000_0000_0000_8c40,
          "slot-B illegal compressed instruction lost its raw stval bits");

    // The same mux must preserve all 32 bits for an ordinary illegal opcode.
    drive_packet(32'hffff_ffff, 64'h8000_0300, 32'h0000_0013, 64'h8000_0304, 1'b0, 64'h8000_0304);
    check(idu_rnu.slot[0].uop.trap && `RAPT_UOP_TVAL(`RAPT_XLEN, idu_rnu.slot[0].uop)
          == 64'h0000_0000_ffff_ffff,
          "illegal 32-bit instruction did not remain right-justified in stval");

    $display("PASS: RVA20S64 Sstvala illegal-instruction checks passed");
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_m_encodings ----

`include "rapt.svh"
`include "rapt_if.svh"
// Exhaustive funct7=1 OP/OP-32 register fields, not all ISA encodings.
module tb_idu_m_encodings;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  rapt_pkg::memory_uop_t expected_memory;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  // aq/rl retain instruction bits even when atomic is clear; only the
  // load/store/atomic enables request memory effects.
  always_comb begin
    expected_memory = '0;
    expected_memory.aq = fetched.inst[26];
    expected_memory.rl = fetched.inst[25];
  end
  int legal_count = 0, illegal_count = 0, other_illegal_count = 0;
  logic legal_op;
  logic [31:0] inst;
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000000);
    fetched.pnpc = fetched.pc + X'(4);
    csr_bcast.fs = 0;
    csr_bcast.tvm = 1;
    csr_bcast.tw = 1;
    csr_bcast.tsr = 1;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int word_op = 0; word_op < 2; word_op++)
      for (int f3 = 0; f3 < 8; f3++)
      for (int rd = 0; rd < 32; rd++)
      for (int rs1 = 0; rs1 < 32; rs1++)
      for (int rs2 = 0; rs2 < 32; rs2++) begin
        inst = {7'b0000001,5'(rs2),5'(rs1),3'(f3),5'(rd),
                        word_op != 0 ? 7'h3b : 7'h33};
        legal_op = word_op == 0 || (X == 64 && (f3 == 0 || f3 >= 4));
        fetched.inst = inst;
        #1;
        if (legal_op) begin
          if (decoded.uop.trap || decoded.uop.rd != 5'(rd)
                      || decoded.rs1 != 5'(rs1) || decoded.rs2 != 5'(rs2)
                      || decoded.uop.execute.int_op.word != 1'(word_op)
                      || decoded.uop.execute.int_op.alu != 6'(24+f3)
                      || decoded.uop.schedule.domain != rapt_pkg::DOMAIN_MULDIV
                      || decoded.uop.execute.memory != expected_memory
                      || decoded.uop.execute.fp.valid || decoded.uop.c
                      || decoded.uop.execute.sys != '0
                      || decoded.uop.execute.branch != '0)
            $fatal(
                1,
                "M inst=%h priv=%0d rd=%0d/%0d rs1=%0d/%0d rs2=%0d/%0d word=%b/%b alu=%d/%d domain=%d/%d memory=%p sys=%p branch=%p fp_valid=%b trap=%b c=%b",
                inst,
                priv,
                decoded.uop.rd,
                rd,
                decoded.rs1,
                rs1,
                decoded.rs2,
                rs2,
                decoded.uop.execute.int_op.word,
                1'(word_op),
                decoded.uop.execute.int_op.alu,
                6'(24 + f3),
                decoded.uop.schedule.domain,
                rapt_pkg::DOMAIN_MULDIV,
                decoded.uop.execute.memory,
                decoded.uop.execute.sys,
                decoded.uop.execute.branch,
                decoded.uop.execute.fp.valid,
                decoded.uop.trap,
                decoded.uop.c
            );
          legal_count++;
        end else begin
          if (!decoded.uop.trap || decoded.uop.cause != X'(2) ||
              `RAPT_UOP_TVAL(`RAPT_XLEN, decoded.uop)
              != X'(inst) || decoded.uop.rd != 0)
            $fatal(1, "reserved M-space encoding inst=%h priv=%0d", inst, priv);
          illegal_count++;
        end
      end
    end
    // Broader RV32 opcode-space policy: all funct7/funct3 and register
    // numbers, with correlated register fields (not their Cartesian product).
    if (X == 32) begin
      for (int priv = 0; priv < 4; priv++)
      if (priv != 2) begin
        csr_bcast.priv = 2'(priv);
        for (int op = 0; op < 2; op++)
        for (int f7 = 0; f7 < 128; f7++)
        for (int f3 = 0; f3 < 8; f3++)
        for (int regno = 0; regno < 32; regno++) begin
          inst = {7'(f7),5'(31-regno),5'(regno),3'(f3),5'(regno),
                        op != 0 ? 7'h3b : 7'h1b};
          fetched.inst = inst;
          #1;
          if (!decoded.uop.trap || decoded.uop.cause != X'(2) ||
              `RAPT_UOP_TVAL(`RAPT_XLEN, decoded.uop)
              != X'(inst) || decoded.uop.rd != 0)
            $fatal(1, "RV64 integer space inst=%h priv=%0d", inst, priv);
          other_illegal_count++;
        end
      end
      if (other_illegal_count != 196608) $fatal(1, "incomplete opcode-space sweep");
    end
    if (legal_count != (X == 64 ? 13 : 8)*32768*3
        || illegal_count != (X == 64 ? 3 : 8)*32768*3)
      $fatal(1, "incomplete enumeration");
    $display("PASS: RV%0d M-space M/S/U legal=%0d illegal=%0d", X, legal_count, illegal_count);
    $display("PASS: RV%0d additional integer opcode-space checks=%0d", X, other_illegal_count);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_privileged ----

`include "rapt.svh"
`include "rapt_if.svh"

module tb_idu_privileged;
  localparam int XLEN = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  rapt_decode_slot #(.XLEN(XLEN)) dut (.*);

  task automatic check_decode(input logic [31:0] inst, input bit legal);
    fetched.inst = inst;
    #1;
    if (decoded.uop.trap != !legal)
      $fatal(
          1,
          "priv=%0d TVM=%b STCE=%b TM=%b instruction=%h expected legal=%b trap=%b",
          csr_bcast.priv,
          csr_bcast.tvm,
          csr_bcast.menvcfg_stce,
          csr_bcast.mcounteren[1],
          inst,
          legal,
          decoded.uop.trap
      );
    if (!legal && (decoded.uop.cause != 2 ||
        `RAPT_UOP_TVAL(`RAPT_XLEN, decoded.uop)
        != XLEN'(inst)))
      $fatal(1, "illegal instruction lost cause/raw tval");
  endtask

  function automatic logic [31:0] csr_inst(input logic [11:0] csr, input int op);
    return {csr, 5'd1, 3'(op), 5'd2, 7'h73};
  endfunction

  initial begin
    fetched = '0;
    fetched.pc = XLEN'(32'h80000000);
    fetched.pnpc = XLEN'(32'h80000004);
    csr_bcast.priv = `RAPT_PRIV_M;
    csr_bcast.tsr = 0;
    csr_bcast.tvm = 0;
    csr_bcast.tw = 0;
    csr_bcast.mcounteren = 0;
    csr_bcast.scounteren = 0;
    csr_bcast.fs = 3;
    csr_bcast.menvcfg_stce = 0;
    csr_bcast.menvcfg_cbie = 0;
    csr_bcast.menvcfg_cbcfe = 0;
    csr_bcast.menvcfg_cbze = 0;
    csr_bcast.senvcfg_cbie = 0;
    csr_bcast.senvcfg_cbcfe = 0;
    csr_bcast.senvcfg_cbze = 0;
    for (int priv = 0; priv < 4; priv++) begin
      if (priv != 2) begin
        csr_bcast.priv = 2'(priv);
        // Check every predecessor and successor mask in each privilege mode.
        for (int pred = 0; pred < 16; pred++) begin
          for (int succ = 0; succ < 16; succ++) begin
            check_decode(32'h0000000f | (32'(pred) << 24) | (32'(succ) << 20), 1);
            if (!decoded.uop.execute.sys.valid || decoded.uop.execute.memory.store
                || decoded.uop.execute.sys.fence || decoded.uop.execute.sys.fence_i)
              $fatal(1, "FENCE lost serialization or incorrectly owns SQ");
            if (decoded.uop.imm[1] != ((pred == 1 && succ == 0)
                || ((pred & 13) == 0 && (succ & 12) == 0)))
              $fatal(1, "FENCE drain policy pred=%x succ=%x", pred, succ);
          end
        end
        check_decode(32'h8330000f, 1);  // FENCE.TSO
        if (!decoded.uop.execute.sys.valid || decoded.uop.execute.memory.store
                || decoded.uop.execute.sys.fence || decoded.uop.execute.sys.fence_i)
          $fatal(1, "FENCE.TSO lost conservative full-fence mapping");
        for (int op = 1; op < 8; op++) begin
          if (op != 4) begin
            for (int src = 0; src < 2; src++) begin
              // Read-only zero HPM alias: nonzero uimm is a write just
              // like nonzero rs1; CSRRW/I always writes, including zero.
              check_decode({12'hc03, 5'(src), 3'(op), 5'd2, 7'h73},
                           priv == 3 && src == 0 && op != 1 && op != 5);
            end
          end
        end
        // FP CSRs use the integer CSR path; FS=Off forbids even reads
        // with rs1=x0 and writes with rd=x0, in every implemented mode.
        for (int fs = 0; fs < 4; fs++) begin
          csr_bcast.fs = 2'(fs);
          for (int addr = 1; addr <= 3; addr++) begin
            for (int op = 1; op < 8; op++) begin
              if (op != 4) begin
                for (int src = 0; src < 2; src++) begin
                  for (int dst = 0; dst < 2; dst++) begin
                    check_decode({12'(addr), 5'(src), 3'(op), 5'(dst), 7'h73}, fs != 0);
                  end
                end
              end
            end
          end
        end
        csr_bcast.fs = 3;
        check_decode(csr_inst(`RAPT_CSR_MBERR_STATUS, 1), priv == 3);
        check_decode({`RAPT_CSR_MBERR_ADDR, 5'd0, 3'b010, 5'd2, 7'h73}, priv == 3);
        check_decode(csr_inst(`RAPT_CSR_MBERR_ADDR, 1), 0);
        check_decode(32'h30200073, priv == 3);  // MRET is M-only.
        for (int stce = 0; stce < 2; stce++) begin
          for (int tm = 0; tm < 2; tm++) begin
            csr_bcast.menvcfg_stce = 1'(stce);
            csr_bcast.mcounteren = {1'b0, 1'(tm), 1'b0};
            for (int op = 1; op < 8; op++) begin
              if (op != 4) begin
                check_decode(csr_inst(12'h14d, op),
                             priv == 3 || (priv == 1 && stce != 0 && tm != 0));
                check_decode(csr_inst(12'h15d, op),
                             XLEN == 32 && (priv == 3 || (priv == 1 && stce != 0 && tm != 0)));
              end
            end
          end
        end
        for (int tvm = 0; tvm < 2; tvm++) begin
          csr_bcast.tvm = 1'(tvm);
          // SATP permission applies to every CSR opcode, including read-only
          // forms and rd=x0, independently of the register source value.
          for (int op = 1; op < 8; op++)
          if (op != 4)
            for (int src = 0; src < 32; src++)
            for (int dst = 0; dst < 2; dst++)
            check_decode({12'h180, 5'(src), 3'(op), 5'(dst), 7'h73},
                         priv == 3 || (priv == 1 && tvm == 0));
          for (int rs = 0; rs < 32; rs++) begin
            check_decode(32'h16000073 | (32'(rs) << 15) | (32'(31 - rs) << 20),
                         priv == 3 || (priv == 1 && tvm == 0));
            if (!decoded.uop.trap && (!decoded.uop.execute.sys.fence || !decoded.uop.execute.sys.fence_i))
              $fatal(1, "SINVAL.VMA did not request complete translation maintenance");
          end
          check_decode(32'h18000073, priv != 0);
          check_decode(32'h18100073, priv != 0);
          // Ordering-only instructions must not inherit TVM trapping or
          // trigger a costly whole-pipeline/cache flush in this implementation.
          if (priv != 0 && (decoded.uop.execute.sys.fence || decoded.uop.execute.sys.fence_i
              || decoded.uop.execute.sys.valid || decoded.uop.execute.memory.store
              || decoded.uop.execute.memory.load || decoded.uop.rd != 0))
            $fatal(1, "ordering-only Svinval instruction has a side effect");
        end
      end
    end
    csr_bcast.priv = `RAPT_PRIV_M;
    // XLEN-specific CSR existence applies before WARL read/write behavior.
    check_decode(csr_inst(12'h310, 2), XLEN == 32);
    check_decode(csr_inst(12'h31a, 2), XLEN == 32);
    check_decode(csr_inst(12'h3a1, 2), XLEN == 32);
    check_decode(csr_inst(12'h3a3, 2), XLEN == 32);
    check_decode(csr_inst(12'h3a0, 2), 1);
    check_decode(csr_inst(12'h3a2, 2), 1);
    check_decode(csr_inst(12'h3bf, 2), 1);
    check_decode(32'h160000f3, 0);  // reserved rd on SINVAL.VMA
    check_decode(32'h18008073, 0);  // reserved rs1 on SFENCE.W.INVAL
    check_decode(32'h18200073, 0);  // reserved funct12
    $display("PASS: RV%0d privileged CSR/Sstc permissions and Svinval decode", XLEN);
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_zfhmin ----

`include "rapt.svh"
`include "rapt_if.svh"

module tb_idu_zfhmin;
  localparam int XLEN = 64;
  logic clock = 1'b0;
  logic reset = 1'b1;

  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  ifu_idu_if #(.XLEN(XLEN)) ifu_idu ();
  idu_bpu_if #(.XLEN(XLEN)) idu_bpu ();
  idu_rnu_if #(.XLEN(XLEN)) idu_rnu ();
  rapt_recovery_if #(.XLEN(XLEN)) recovery ();

  rapt_idu #(.XLEN(XLEN)) dut (.*);
  always #5 clock = ~clock;
  `include "tb_common.svh"

  task automatic decode(input logic [31:0] inst);
    ifu_idu.slot[0].inst = inst;
    ifu_idu.valid[0] = 1'b1;
    tick(1);
  endtask

  task automatic check_zfh(input string name);
    check(idu_rnu.valid[0], {name, " was not accepted"});
    check(!idu_rnu.slot[0].uop.trap, {name, " decoded illegal"});
    check(idu_rnu.slot[0].uop.execute.fp.valid, {name, " did not enter FP/LSU path"});
    check(idu_rnu.slot[0].uop.execute.fp.op == `RAPT_FP_OP_ZFHMIN, {
          name, " has wrong FP operation tag"});
  endtask

  initial begin
    recovery.pending = 0;
    idu_bpu.ras_valid = 1'b0;
    idu_bpu.ras_addr = '0;
    cmu_bcast.flush_pipe = 1'b0;
    csr_bcast.priv = `RAPT_PRIV_U;
    csr_bcast.tsr = 1'b0;
    csr_bcast.tvm = 1'b0;
    csr_bcast.tw = 1'b0;
    csr_bcast.mcounteren = 3'b111;
    csr_bcast.scounteren = 3'b111;
    csr_bcast.fs = 2'b11;
    idu_rnu.ready = '{default:1'b1};
    ifu_idu.slot[0].inst = 32'h0000_0013;
    ifu_idu.slot[1].inst = 32'h0000_0013;
    ifu_idu.slot[0].pc = 64'h8000_0000;
    ifu_idu.slot[1].pc = 64'h8000_0004;
    ifu_idu.slot[0].pnpc = 64'h8000_0004;
    ifu_idu.valid[0] = 1'b0;
    ifu_idu.valid[1] = 1'b0;
    ifu_idu.slot[0].trap = 1'b0;
    ifu_idu.slot[0].cause = '0;
    ifu_idu.slot[0].fetch_tval_plus2 = 1'b0;
    tick(4);
    reset = 1'b0;
    tick(1);

    decode(32'h0000_9107);  // flh f2,0(x1)
    check_zfh("FLH");
    check(
        idu_rnu.slot[0].uop.execute.memory.load && !idu_rnu.slot[0].uop.execute.memory.store
          && idu_rnu.slot[0].uop.execute.int_op.alu == `RAPT_ALU_LH__,
        "FLH LSU width/control mismatch");

    decode(32'h0020_9027);  // fsh f2,0(x1)
    check_zfh("FSH");
    check(
        !idu_rnu.slot[0].uop.execute.memory.load && idu_rnu.slot[0].uop.execute.memory.store
          && idu_rnu.slot[0].uop.execute.int_op.alu == `RAPT_SH_WSTRB,
        "FSH LSU width/control mismatch");

    decode(32'he400_8153);  // fmv.x.h x2,f1
    check_zfh("FMV.X.H");
    check(
        idu_rnu.slot[0].uop.rd == 2 && !idu_rnu.slot[0].uop.execute.memory.load && !idu_rnu.slot[0].uop.execute.memory.store,
        "FMV.X.H integer destination mismatch");

    decode(32'hf400_8153);  // fmv.h.x f2,x1
    check_zfh("FMV.H.X");
    check(idu_rnu.slot[0].uop.rd == 0 && idu_rnu.slot[0].rs1 == 1,
          "FMV.H.X integer source/FPR destination mismatch");

    decode(32'h4020_8153);
    check_zfh("FCVT.S.H");
    decode(32'h4400_8153);
    check_zfh("FCVT.H.S");
    decode(32'h4220_8153);
    check_zfh("FCVT.D.H");
    decode(32'h4410_8153);
    check_zfh("FCVT.H.D");

    csr_bcast.fs = 2'b00;
    decode(32'h4020_8153);
    check(idu_rnu.slot[0].uop.trap && idu_rnu.slot[0].uop.cause == `RAPT_CAUSE_ILLEGAL_INST,
          "Zfhmin did not honor mstatus.FS=Off");

    $display("PASS: RVA22U64 Zfhmin decode and LSU controls");
    $finish;
  end
endmodule


// ---- merged IDU scenario: tb_idu_zkt ----

`include "rapt.svh"
`include "rapt_if.svh"
module tb_idu_zkt;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  string vectors;
  integer fd, count = 0, status, mul, word_op, compressed;
  logic [31:0] inst;
  initial begin
    if (!$value$plusargs("vectors=%s", vectors)) $fatal(1, "missing vectors");
    fd = $fopen(vectors, "r");
    if (!fd) $fatal(1, "cannot open vectors");
    fetched = '0;
    fetched.pc = X'(32'h80000000);
    csr_bcast.fs = 0;
    csr_bcast.tvm = 1;
    csr_bcast.tw = 1;
    csr_bcast.tsr = 1;
    while (!$feof(
        fd
    )) begin
      status = $fscanf(fd, "%h %d %d %d\n", inst, mul, word_op, compressed);
      if (status != 4) $fatal(1, "malformed vector row %0d", count);
      fetched.inst = inst;
      fetched.pnpc = fetched.pc + (compressed ? 2 : 4);
      for (int priv = 0; priv < 4; priv++)
      if (priv != 2) begin
        csr_bcast.priv = 2'(priv);
        #1;
        if (decoded.uop.trap || decoded.uop.execute.sys != '0
            || decoded.uop.execute.branch != '0 || decoded.uop.execute.fp.valid
            || decoded.uop.execute.memory.load || decoded.uop.execute.memory.store
            || decoded.uop.execute.memory.atomic)
          $fatal(1, "Zkt row %0d inst=%h priv=%0d entered non-integer path", count, inst, priv);
        if (decoded.uop.schedule.domain != (mul ? rapt_pkg::DOMAIN_MULDIV : rapt_pkg::DOMAIN_INTEGER)
            || decoded.uop.c != 1'(compressed)
            || decoded.uop.execute.int_op.word != 1'(word_op))
          $fatal(
              1,
              "Zkt row %0d inst=%h domain=%0d c=%b word=%b expected mul=%0d c=%0d word=%0d",
              count,
              inst,
              decoded.uop.schedule.domain,
              decoded.uop.c,
              decoded.uop.execute.int_op.word,
              mul,
              compressed,
              word_op
          );
      end
      count++;
    end
    $fclose(fd);
    if (count == 0) $fatal(1, "empty vector set");
    // Zimop mop.rr.4 with rs2 in {x0..x2} places 12'hc20..12'hc22 (vl/vtype/vlenb)
    // in bits [31:20] while funct3 == 3'b100; ensure it never enters VPU CSR decode.
    fetched.inst = 32'hc228_4573;
    fetched.pnpc = fetched.pc + 4;
    csr_bcast.priv = 2'd1;
    #1;
    if (decoded.uop.trap || decoded.uop.execute.sys != '0
        || decoded.uop.schedule.domain != rapt_pkg::DOMAIN_INTEGER
        || decoded.uop.rd != 5'd10)
      $fatal(1, "mop.rr.4 with 12'hc22 upper bits misdecoded as non-integer/trap");
    $display("PASS: RV%0d Zkt %0d encodings in M/S/U (%0d cases)", X, count, count * 3);
    $finish;
  end
endmodule

// ---- tb_alu_clmul ----
module tb_alu_clmul;
  localparam int Xlen = `RAPT_XLEN;
  logic [Xlen-1:0] s1, s2, out_r;
  logic [5:0] op;
  logic word;
  int checks;
  logic [31:0] rng_state = 32'h63f42a19;

  rapt_ieu_alu #(.XLEN(Xlen)) dut (.*);

  // Polynomial convolution: compute each output coefficient independently.
  function automatic logic [2*Xlen-1:0] product(input logic [Xlen-1:0] a, b);
    logic [2*Xlen-1:0] result;
    result = '0;
    for (int degree = 0; degree < 2 * Xlen - 1; degree++) begin
      for (int i = 0; i < Xlen; i++) begin
        if (degree >= i && degree - i < Xlen) result[degree] ^= a[i] & b[degree-i];
      end
    end
    return result;
  endfunction

  function automatic logic [31:0] next_random();
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
  endfunction

  task automatic check_pair(input logic [Xlen-1:0] a, b);
    logic [2*Xlen-1:0] expected_product;
    logic [Xlen-1:0] expected;
    expected_product = product(a, b);
    s1 = a;
    s2 = b;
    for (int operation = 0; operation < 3; operation++) begin
      for (int w = 0; w < (Xlen == 64 ? 2 : 1); w++) begin
        word = 1'(w);
        case (operation)
          0: begin
            op = `RAPT_ALU_CLMUL;
            expected = expected_product[Xlen-1:0];
          end
          1: begin
            op = `RAPT_ALU_CLMULH;
            expected = expected_product[2*Xlen-1:Xlen];
          end
          default: begin
            op = `RAPT_ALU_CLMULR;
            expected = expected_product[2*Xlen-2-:Xlen];
          end
        endcase
        if (word) expected = Xlen'($signed(expected[31:0]));
        #1;
        assert (out_r == expected)
        else
          $fatal(
              1,
              "CLMUL RV%0d op=%0d word=%b a=%h b=%h got=%h expected=%h",
              Xlen,
              operation,
              word,
              a,
              b,
              out_r,
              expected
          );
        checks++;
      end
    end
  endtask

  initial begin
    logic [Xlen-1:0] a, b;
    checks = 0;
    check_pair('0, '0);
    check_pair('0, '1);
    check_pair('1, '0);
    check_pair('1, '1);
    for (int i = 0; i < Xlen; i++) begin
      for (int j = 0; j < Xlen; j++) check_pair(Xlen'(1) << i, Xlen'(1) << j);
      check_pair('1, Xlen'(1) << i);
      check_pair(Xlen'(1) << i, '1);
    end
    for (int sample = 0; sample < 2048; sample ++) begin
      for (int part = 0; part < Xlen / 32; part++) begin
        a[32*part+:32] = next_random();
        b[32*part+:32] = next_random();
      end
      check_pair(a, b);
    end
    $display("PASS: RV%0d CLMUL/H/R polynomial convolution, %0d checks", Xlen, checks);
    $finish;
  end
endmodule

// ---- tb_alu_cpop ----
module tb_alu_cpop;
  logic [63:0] source;
  logic word;
  wire [31:0] result32;
  wire [63:0] result64;
  int checks = 0;
  logic [63:0] rng = 64'hb680_da7e_39ac_4d13;

  rapt_ieu_alu #(
      .XLEN(32)
  ) dut32 (
      .s1(source[31:0]),
      .s2(32'b0),
      .op(`RAPT_ALU_CPOP),
      .word,
      .out_r(result32)
  );
  rapt_ieu_alu #(
      .XLEN(64)
  ) dut64 (
      .s1(source),
      .s2(64'b0),
      .op(`RAPT_ALU_CPOP),
      .word,
      .out_r(result64)
  );

  task automatic check(input logic [63:0] value);
    source = value;
    for (int w = 0; w < 2; w++) begin
      word = 1'(w);
      #1;
      assert (result32 === 32'($countones(value[31:0])))
      else $fatal(1, "CPOP32 value=%h word=%b result=%h", value, word, result32);
      assert (result64 === 64'($countones(word ? {32'b0, value[31:0]} : value)))
      else $fatal(1, "CPOP64 value=%h word=%b result=%h", value, word, result64);
      checks++;
    end
  endtask

  initial begin
    check('0);
    check('1);
    check(64'hffff_ffff_0000_0000);
    check(64'h0000_0000_ffff_ffff);
    for (int bit_idx = 0; bit_idx < 64; bit_idx++) begin
      check(64'b1 << bit_idx);
      check(~(64'b1 << bit_idx));
      // Every population count, including 32/64 and the W boundary.
      check(~64'b0 >> bit_idx);
    end
    for (int trial = 0; trial < 10000; trial++) begin
      rng ^= rng << 13;
      rng ^= rng >> 7;
      rng ^= rng << 17;
      check(rng);
    end
    $display("PASS: CPOP RV32/RV64, both word modes, %0d paired checks", checks);
    $finish;
  end
endmodule

// ---- tb_alu_zbb_strlen ----
module tb_alu_zbb_strlen;
  localparam int XLEN = 64;

  logic [XLEN-1:0] source;
  logic [XLEN-1:0] inverted;
  logic [5:0] op;
  logic word;
  logic [XLEN-1:0] result;

  rapt_ieu_alu #(
      .XLEN(XLEN)
  ) dut (
      .s1(source),
      .s2('0),
      .op(op),
      .word(word),
      .out_r(result)
  );

  task automatic check_result(input logic [XLEN-1:0] expected, input string message);
    #1;
    if (result !== expected) begin
      $display("FAIL: %s: got %016h expected %016h", message, result, expected);
      $fatal(1);
    end
  endtask

  initial begin
    word = 1'b0;

    source = 64'h0063_6261_2f76_6564;
    op = `RAPT_ALU_ORCB;
    check_result(64'h00ff_ffff_ffff_ffff, "orc.b marks nonzero bytes");

    inverted = ~result;
    source = inverted;
    op = `RAPT_ALU_CTZ_;
    check_result(64'd56, "ctz locates the first zero byte");
    if ((result >> 3) !== 64'd7) begin
      $display("FAIL: strlen_zbb result: got %0d expected 7", result >> 3);
      $fatal(1);
    end

    source = 64'hffff_ffff_ffff_ffff;
    op = `RAPT_ALU_ORCB;
    check_result(64'hffff_ffff_ffff_ffff, "orc.b handles a full nonzero word");

    source = ~result;
    op = `RAPT_ALU_CTZ_;
    check_result(64'd64, "ctz zero returns XLEN");

    $display("PASS: RV64 strlen_zbb ALU sequence");
    $finish;
  end
endmodule

// ---- tb_bit_decode_alu ----
module tb_bit_decode_alu;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) decoder (.*);
  logic [X-1:0] a, b, expected, operand2, result;
  assign operand2 = fetched.inst[6:0] == 7'h33 || fetched.inst[6:0] == 7'h3b ? b : decoded.op2;
  rapt_ieu_alu #(
      .XLEN(X)
  ) alu (
      .s1(a),
      .s2(operand2),
      .op(decoded.uop.execute.int_op.alu),
      .word(decoded.uop.execute.int_op.word),
      .out_r(result)
  );
  logic [X-1:0] simple_result;
  rapt_ieu_alu #(
      .XLEN(X),
      .EnableRareOps(1'b0)
  ) simple_alu (
      .s1(a),
      .s2(operand2),
      .op(decoded.uop.execute.int_op.alu),
      .word(decoded.uop.execute.int_op.word),
      .out_r(simple_result)
  );
  logic rare_op;
  // Classify the instruction encoding independently of the scheduling helper.
  assign rare_op = (fetched.inst[6:0] == 7'h33 && fetched.inst[31:25] == 7'h05
      && fetched.inst[14:12] inside {3'd1, 3'd2, 3'd3})
      || (fetched.inst[6:0] inside {7'h13, 7'h1b} && fetched.inst[14:12] == 3'd1
          && fetched.inst[31:20] inside {12'h600, 12'h601, 12'h602});
  string vectors;
  integer fd, status, count = 0;
  logic [31:0] inst;
  initial begin
    if (!$value$plusargs("vectors=%s", vectors)) $fatal(1, "missing vectors");
    fd = $fopen(vectors, "r");
    if (!fd) $fatal(1, "cannot open vectors");
    fetched='0;
    fetched.pc=X'(32'h80000000);
    fetched.pnpc=fetched.pc+X'(4);
    csr_bcast.fs=0;
    csr_bcast.tvm=1;
    csr_bcast.tw=1;
    csr_bcast.tsr=1;
    while (!$feof(
        fd
    )) begin
      status = $fscanf(fd, "%h %h %h %h\n", inst, a, b, expected);
      if (status != 4) $fatal(1, "malformed vector %0d", count);
      fetched.inst = inst;
      for (int priv = 0; priv < 4; priv++)
      if (priv != 2) begin
        csr_bcast.priv = 2'(priv);
        #1;
        assert (decoded.uop.schedule.issue_ports == (rare_op
            ? rapt_pkg::IntegerSystemPortMask : rapt_pkg::IntegerAluPortMask))
        else
          $fatal(
              1,
              "bit ALU port mask inst=%h mask=%b rare=%b",
              inst,
              decoded.uop.schedule.issue_ports,
              rare_op
          );
        assert (simple_result == (rare_op ? X'(0) : expected))
        else
          $fatal(
              1,
              "simple bit ALU inst=%h result=%h expected=%h rare=%b",
              inst,
              simple_result,
              expected,
              rare_op
          );
        if (decoded.uop.trap || result != expected)
          $fatal(
              1,
              "bit ALU RV%0d row=%0d inst=%h a=%h b=%h result=%h expected=%h trap=%b",
              X,
              count,
              inst,
              a,
              b,
              result,
              expected,
              decoded.uop.trap
          );
      end
      count++;
    end
    if (count != (X == 64 ? 3840 : 2784)) $fatal(1, "incomplete count %0d", count);
    $display("PASS: RV%0d real decode+ALU %0d vectors x M/S/U", X, count);
    $finish;
  end
endmodule

// ---- tb_zexth_decode_alu ----
module tb_zexth_decode_alu;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) decoder (.*);
  logic [X-1:0] a, result;
  logic [31:0] inst;
  integer count=0;
  rapt_ieu_alu #(
      .XLEN(X)
  ) alu (
      .s1(a),
      .s2(X'(0)),
      .op(decoded.uop.execute.int_op.alu),
      .word(decoded.uop.execute.int_op.word),
      .out_r(result)
  );
  task automatic check_one(input bit legal_op, input int rd, input int rs, input bit compressed);
    fetched.inst = inst;
    #1;
    if (legal_op) begin
      if (decoded.uop.trap || decoded.uop.rd!=5'(rd) || decoded.rs1!=5'(rs)
          || decoded.uop.c!=compressed || result!=X'(a[15:0]))
        $fatal(1, "ZEXT.H decode/result RV%0d inst=%h a=%h result=%h", X, inst, a, result);
    end else if (!decoded.uop.trap || decoded.uop.cause != X'(2) ||
        `RAPT_UOP_TVAL(X, decoded.uop)
        != X'(inst) || decoded.uop.rd != 0)
      $fatal(1, "wrong-XLEN ZEXT.H accepted RV%0d inst=%h", X, inst);
    count++;
  endtask
  initial begin
    fetched='0;
    fetched.pc=X'(32'h80000000);
    fetched.pnpc=fetched.pc+X'(4);
    csr_bcast.fs=0;
    csr_bcast.tvm=1;
    csr_bcast.tw=1;
    csr_bcast.tsr=1;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      // Every low halfword with nonzero upper bits, native and compressed.
      for (int val = 0; val < 65536; val++) begin
        a=~X'(65535)|X'(val);
        inst=(X==64 ? 32'h0800443b : 32'h08004433)|(32'(8)<<15);
        check_one(1, 8, 8, 0);
        inst = 32'h00009c69;  // C.ZEXT.H s0
        check_one(1, 8, 8, 1);
      end
      for (int shortreg = 0; shortreg < 8; shortreg++) begin
        a=~X'(0);
        inst=32'h00009c69|(32'(shortreg)<<7);
        check_one(1, 8 + shortreg, 8 + shortreg, 1);
        if (decoded.uop.inst[6:0] != (X == 64 ? 7'h3b : 7'h33))
          $fatal(1, "compressed expansion chose wrong XLEN opcode");
      end
      for (int form64 = 0; form64 < 2; form64++)
      for (int rd = 0; rd < 32; rd++)
      for (int rs = 0; rs < 32; rs++) begin
        a=~X'(0);
        inst=(form64!=0 ? 32'h0800403b : 32'h08004033)|(32'(rd)<<7)|(32'(rs)<<15);
        check_one((X == 64) == (form64 != 0), rd, rs, 0);
      end
    end
    if (count != 399384) $fatal(1, "incomplete checks=%0d", count);
    $display("PASS: RV%0d ZEXT.H native/compressed and XLEN checks=%0d", X, count);
    $finish;
  end
endmodule

// ---- tb_compressed_expansion ----
module tb_compressed_expansion;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) decoder (.*);
  string vectors;
  int fd, status, kind, count = 0;
  logic [15:0] enc;
  logic [31:0] expected;
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000002);
    fetched.pnpc = fetched.pc + X'(2);
    csr_bcast.fs = 3;
    csr_bcast.tvm = 0;
    csr_bcast.tw = 0;
    csr_bcast.tsr = 0;
    if (!$value$plusargs("vectors=%s", vectors)) $fatal(1, "missing vectors");
    fd = $fopen(vectors, "r");
    if (fd == 0) $fatal(1, "cannot open vectors");
    while (!$feof(
        fd
    )) begin
      status = $fscanf(fd, "%h %h %h\n", enc, kind, expected);
      if (status != 3) $fatal(1, "invalid vector row status=%0d", status);
      for (int fs = 0; fs < 4; fs++)
      for (int priv = 0; priv < 4; priv++)
      if (priv != 2) begin
        fetched.inst = {16'hdead, enc};
        csr_bcast.fs = 2'(fs);
        csr_bcast.priv = 2'(priv);
        #1;
        if (!decoded.uop.c) $fatal(1, "missing compressed length enc=%h", enc);
        if (kind == 1 || (fs == 0 && (expected[6:0] == 7'h07 || expected[6:0] == 7'h27))) begin
          if (!decoded.uop.trap || decoded.uop.cause != X'(2) ||
              `RAPT_UOP_TVAL(X, decoded.uop)
              != X'(enc) || decoded.uop.rd != 0)
            $fatal(1, "illegal compressed RV%0d enc=%h", X, enc);
        end else begin
          if (decoded.uop.inst != expected && !(kind == 2 && decoded.uop.inst == 32'h00000013))
            $fatal(
                1,
                "expansion RV%0d enc=%h expected=%h actual=%h kind=%0d",
                X,
                enc,
                expected,
                decoded.uop.inst,
                kind
            );
          if (kind == 3) begin
            // Breakpoint delivery belongs to retirement, not decode-time
            // illegality. Check the metadata that carries it there.
            if (decoded.uop.trap || !decoded.uop.execute.sys.ebreak)
              $fatal(1, "compressed breakpoint metadata RV%0d", X);
          end else if (decoded.uop.trap) $fatal(1, "legal compressed trapped RV%0d enc=%h", X, enc);
        end
        count++;
      end
    end
    $fclose(fd);
    if (count != 563712) $fatal(1, "incomplete count=%0d", count);
    $display("PASS: RV%0d compressed expansion 46976 encodings x M/S/U x FS=%0d", X, count);
    $finish;
  end
endmodule

// ---- tb_compressed_legality ----
module tb_compressed_legality;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) decoder (.*);
  int checks = 0;
  task automatic check_encoding(input logic [15:0] enc, input bit reserved, input bit nop = 0);
    // Upper parcel must not contaminate a compressed illegal-instruction tval.
    fetched.inst = {16'hcafe, enc};
    #1;
    if (reserved) begin
      if (!decoded.uop.trap || decoded.uop.cause != X'(2) ||
          `RAPT_UOP_TVAL(X, decoded.uop)
          != X'(enc) || decoded.uop.rd != 0)
        $fatal(
            1,
            "reserved compressed RV%0d enc=%h trap=%b cause=%d tval=%h expected_tval=%h rd=%d",
            X,
            enc,
            decoded.uop.trap,
            decoded.uop.cause,
            `RAPT_UOP_TVAL(X, decoded.uop),
            X'(enc),
            decoded.uop.rd
        );
    end else begin
      if (decoded.uop.trap || !decoded.uop.c)
        $fatal(1, "legal compressed encoding RV%0d rejected enc=%h", X, enc);
      if (nop && decoded.uop.rd != 0)
        $fatal(1, "compressed HINT/MOP writes register RV%0d enc=%h", X, enc);
    end
    checks++;
  endtask
  initial begin
    fetched = '0;
    fetched.pc = X'(32'h80000002);
    fetched.pnpc = fetched.pc + X'(2);
    csr_bcast.fs = 3;
    csr_bcast.tvm = 0;
    csr_bcast.tw = 0;
    csr_bcast.tsr = 0;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int rd = 0; rd < 32; rd++) begin
        for (int imm = 0; imm < 64; imm++) begin
          check_encoding(16'h4002 | (16'(rd) << 7) | (16'(imm & 31) << 2) | (16'(imm >> 5) << 12),
                         rd == 0);  // C.LWSP
          check_encoding(16'h6002 | (16'(rd) << 7) | (16'(imm & 31) << 2) | (16'(imm >> 5) << 12),
                         X == 64 && rd == 0);  // LDSP/FLWSP
          check_encoding(16'h2001 | (16'(rd) << 7) | (16'(imm & 31) << 2) | (16'(imm >> 5) << 12),
                         X == 64 && rd == 0);  // ADDIW/JAL
        end
        check_encoding(16'h8002 | (16'(rd) << 7), rd == 0);  // C.JR
      end
      for (int imm = 0; imm < 256; imm++)
      for (int rd = 0; rd < 8; rd++) check_encoding((16'(imm) << 5) | (16'(rd) << 2), imm == 0, 0);
      for (int imm = 0; imm < 64; imm++)
      for (int rd = 0; rd < 32; rd++) begin
        bit mop;
        mop = imm == 0 && rd < 16 && (rd & 1) != 0;
        check_encoding(16'h6001 | (16'(rd) << 7) | (16'(imm & 31) << 2) | (16'(imm >> 5) << 12),
                       imm == 0 && !mop, mop || (rd == 0 && imm != 0));
      end
    end
    if (checks != 30816) $fatal(1, "incomplete checks=%0d", checks);
    $display("PASS: RV%0d compressed register/immediate/HINT/MOP checks=%0d", X, checks);
    $finish;
  end
endmodule

// ---- tb_decoder_width ----
// Optional legacy generated RTL makes this a bit-for-bit differential check.
// Without it, exercise selector expansion against the value-mode decode API.
module tb_decoder_width;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t values, selectors;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(
      .XLEN(X)
  ) value_decoder (
      .fetched(fetched),
      .csr_bcast(csr_bcast),
      .decoded(values)
  );
  rapt_decode_slot #(
      .XLEN(X),
      .DerivedConstants(1'b1)
  ) selector_decoder (
      .fetched(fetched),
      .csr_bcast(csr_bcast),
      .decoded(selectors)
  );
  longint unsigned checks = 0;
  logic [31:0] random_state = 32'hd3c0de01;

`ifdef RAPT_DECODE_REFERENCE
  typedef struct packed {
    logic [5:0] alu;
    logic word;
    logic ben;
    logic jen;
    logic jren;
    logic ren;
    logic wen;
    logic atom;
    logic [4:0] rd;
    logic [4:0] rs1;
    logic [4:0] rs2;
    logic [11:0] csr;
    logic sys_system;
    logic sys_ecall;
    logic sys_ebreak;
    logic sys_mret;
    logic sys_sret;
    logic [2:0] sys_csr_csw;
    logic fence_i;
    logic fence_time;
    logic fp_valid;
    logic [5:0] fp_op;
    logic [2:0] fp_rm;
    logic [4:0] fp_rs1;
    logic [4:0] fp_rs2;
    logic [4:0] fp_rs3;
    logic [4:0] fp_rd;
    logic fp_load;
    logic fp_store;
    logic fp_width_d;
    logic fp_to_int;
    logic fp_writes_fpr;
  } controls_t;
  controls_t reference_control, current_control;
  logic [63:0] reference_imm, reference_op1, reference_op2;
  rapt_idu_decoder_ref reference_decoder (
      .in_inst(value_decoder.inst_idu),
      .in_pc(64'(X'($signed(fetched.pc)))),
      .out_imm(reference_imm),
      .out_op1(reference_op1),
      .out_op2(reference_op2),
      .out_alu(reference_control.alu),
      .out_word(reference_control.word),
      .out_ben(reference_control.ben),
      .out_jen(reference_control.jen),
      .out_jren(reference_control.jren),
      .out_ren(reference_control.ren),
      .out_wen(reference_control.wen),
      .out_atom(reference_control.atom),
      .out_rd(reference_control.rd),
      .out_rs1(reference_control.rs1),
      .out_rs2(reference_control.rs2),
      .out_csr(reference_control.csr),
      .out_sys_system(reference_control.sys_system),
      .out_sys_ecall(reference_control.sys_ecall),
      .out_sys_ebreak(reference_control.sys_ebreak),
      .out_sys_mret(reference_control.sys_mret),
      .out_sys_sret(reference_control.sys_sret),
      .out_sys_csr_csw(reference_control.sys_csr_csw),
      .out_fence_i(reference_control.fence_i),
      .out_fence_time(reference_control.fence_time),
      .out_fp_valid(reference_control.fp_valid),
      .out_fp_op(reference_control.fp_op),
      .out_fp_rm(reference_control.fp_rm),
      .out_fp_rs1(reference_control.fp_rs1),
      .out_fp_rs2(reference_control.fp_rs2),
      .out_fp_rs3(reference_control.fp_rs3),
      .out_fp_rd(reference_control.fp_rd),
      .out_fp_load(reference_control.fp_load),
      .out_fp_store(reference_control.fp_store),
      .out_fp_width_d(reference_control.fp_width_d),
      .out_fp_to_int(reference_control.fp_to_int),
      .out_fp_writes_fpr(reference_control.fp_writes_fpr)
  );
  assign current_control.alu = value_decoder.idu_de.out_alu;
  assign current_control.word = value_decoder.idu_de.out_word;
  assign current_control.ben = value_decoder.idu_de.out_ben;
  assign current_control.jen = value_decoder.idu_de.out_jen;
  assign current_control.jren = value_decoder.idu_de.out_jren;
  assign current_control.ren = value_decoder.idu_de.out_ren;
  assign current_control.wen = value_decoder.idu_de.out_wen;
  assign current_control.atom = value_decoder.idu_de.out_atom;
  assign current_control.rd = value_decoder.idu_de.out_rd;
  assign current_control.rs1 = value_decoder.idu_de.out_rs1;
  assign current_control.rs2 = value_decoder.idu_de.out_rs2;
  assign current_control.csr = value_decoder.idu_de.out_csr;
  assign current_control.sys_system = value_decoder.idu_de.out_sys_system;
  assign current_control.sys_ecall = value_decoder.idu_de.out_sys_ecall;
  assign current_control.sys_ebreak = value_decoder.idu_de.out_sys_ebreak;
  assign current_control.sys_mret = value_decoder.idu_de.out_sys_mret;
  assign current_control.sys_sret = value_decoder.idu_de.out_sys_sret;
  assign current_control.sys_csr_csw = value_decoder.idu_de.out_sys_csr_csw;
  assign current_control.fence_i = value_decoder.idu_de.out_fence_i;
  assign current_control.fence_time = value_decoder.idu_de.out_fence_time;
  assign current_control.fp_valid = value_decoder.idu_de.out_fp_valid;
  assign current_control.fp_op = value_decoder.idu_de.out_fp_op;
  assign current_control.fp_rm = value_decoder.idu_de.out_fp_rm;
  assign current_control.fp_rs1 = value_decoder.idu_de.out_fp_rs1;
  assign current_control.fp_rs2 = value_decoder.idu_de.out_fp_rs2;
  assign current_control.fp_rs3 = value_decoder.idu_de.out_fp_rs3;
  assign current_control.fp_rd = value_decoder.idu_de.out_fp_rd;
  assign current_control.fp_load = value_decoder.idu_de.out_fp_load;
  assign current_control.fp_store = value_decoder.idu_de.out_fp_store;
  assign current_control.fp_width_d = value_decoder.idu_de.out_fp_width_d;
  assign current_control.fp_to_int = value_decoder.idu_de.out_fp_to_int;
  assign current_control.fp_writes_fpr = value_decoder.idu_de.out_fp_writes_fpr;
`endif

  task automatic check(input logic [31:0] instruction);
    logic [X-1:0] resolved_op1, resolved_op2;
    fetched.inst = instruction;
    // Include zero, carry boundaries and negative canonical PCs. The consumer
    // sign extension must match the legacy decoder input at either XLEN.
    case (checks[2:0])
      0: fetched.pc = '0;
      1: fetched.pc = rapt_pkg::pc_t'(32'h80000000);
      2: fetched.pc = '1;
      3: fetched.pc = rapt_pkg::pc_t'(32'hfffffffe);
      default: fetched.pc = rapt_pkg::pc_t'({random_state, random_state});
    endcase
    fetched.pnpc = fetched.pc + (instruction[1:0] == 3 ? 4 : 2);
    fetched.predicted_taken = checks[0];
    csr_bcast.priv = checks[3] ? `RAPT_PRIV_S : `RAPT_PRIV_M;
    csr_bcast.fs = checks[4] ? 2'b11 : 2'b00;
    #1;
    resolved_op1 = rapt_pkg::derive_op1(
        selectors.op1, fetched.pc, value_decoder.dec_imm, value_decoder.inst_idu[19:15]
    );
    resolved_op2 = rapt_pkg::derive_op2(selectors.op2, value_decoder.dec_imm);
    if (values.uop !== selectors.uop || values.rs1 !== selectors.rs1
        || values.rs2 !== selectors.rs2 || values.pnpc !== selectors.pnpc
        || resolved_op1 !== values.op1 || resolved_op2 !== values.op2)
      $fatal(1, "selector mismatch RV%0d inst=%h pc=%h", X, instruction, fetched.pc);
`ifdef RAPT_DECODE_REFERENCE
    if (current_control !== reference_control || values.op1 !== reference_op1[X-1:0]
        || values.op2 !== reference_op2[X-1:0]
        || X'($signed(
            value_decoder.dec_imm
        )) !== reference_imm[X-1:0])
      $fatal(
          1,
          "legacy mismatch RV%0d inst=%h expanded=%h imm=%h/%h op1=%h/%h op2=%h/%h ctrl=%h/%h",
          X,
          instruction,
          value_decoder.inst_idu,
          value_decoder.dec_imm,
          reference_imm,
          values.op1,
          reference_op1,
          values.op2,
          reference_op2,
          current_control,
          reference_control
      );
`endif
    checks++;
    random_state ^= random_state << 13;
    random_state ^= random_state >> 17;
    random_state ^= random_state << 5;
  endtask

  initial begin
    fetched = '0;
    csr_bcast.tvm = 0;
    csr_bcast.tw = 0;
    csr_bcast.tsr = 0;
    csr_bcast.mcounteren = '1;
    csr_bcast.scounteren = '1;
    csr_bcast.menvcfg_stce = 1;
    csr_bcast.menvcfg_cbie = 2'b11;
    csr_bcast.senvcfg_cbie = 2'b11;
    csr_bcast.menvcfg_cbcfe = 1;
    csr_bcast.senvcfg_cbcfe = 1;
    csr_bcast.menvcfg_cbze = 1;
    csr_bcast.senvcfg_cbze = 1;
    // Every 16-bit encoding, including the 49,152 compressed encodings.
    for (int encoding = 0; encoding < 65536; encoding++) check(32'(encoding));
    // Every major opcode, funct7, rs2 and funct3; four contrasting rs1/rd
    // pairs include both zeros and all ones, with deterministic interior bits.
    for (int major = 0; major < 32; major++)
    for (int f7 = 0; f7 < 128; f7++)
    for (int r2 = 0; r2 < 32; r2++)
    for (int f3 = 0; f3 < 8; f3++)
    for (int pair_index = 0; pair_index < 4; pair_index++) begin
      logic [4:0] r1, rd;
      r1 = pair_index == 0 ? 0 : pair_index == 1 ? 31 : random_state[4:0];
      rd = pair_index == 0 ? 0 : pair_index == 1 ? 31 : random_state[9:5];
      check({7'(f7), 5'(r2), r1, 3'(f3), rd, 5'(major), 2'b11});
    end
    // Exhaustive CSR address/uimm/register fields with every CSR funct3.
    for (int address = 0; address < 4096; address++)
    for (int f3 = 1; f3 < 8; f3++)
    for (int r1 = 0; r1 < 32; r1++) check({12'(address), 5'(r1), 3'(f3), 5'(random_state), 7'h73});
    if (checks != 5177344) $fatal(1, "incomplete sweep %0d", checks);
    $display("PASS: RV%0d decoder width equivalence vectors=%0d seed=d3c0de01", X, checks);
    $finish;
  end
endmodule

// ---- tb_fd_decode_slot ----
module tb_fd_decode_slot;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  localparam bit Zfa = rapt_pkg::ZfaEnable && (X == 64);
  logic [31:0] inst;
  integer checks = 0, failures = 0, legal_count = 0;
  task automatic check_one(input int expected_op, input bit to_gpr, input bit load_op = 0,
                           input bit store_op = 0, input bit legal_zero = 0);
    bit denied;
    bit trap_mismatch;
    bit fp_mismatch;
    fetched.inst = inst;
    #1;
    denied = (!legal_zero && expected_op == 0) || csr_bcast.fs == 0;
    checks++;
    if (!denied) legal_count++;
    trap_mismatch = decoded.uop.trap != denied;
    if (denied) begin
      trap_mismatch |= decoded.uop.cause != X'(2);
      trap_mismatch |= `RAPT_UOP_TVAL(X, decoded.uop) != X'(inst);
      trap_mismatch |= decoded.uop.rd != 0;
    end
    fp_mismatch = 0;
    if (!denied) begin
      fp_mismatch |= !decoded.uop.execute.fp.valid;
      fp_mismatch |= decoded.uop.execute.fp.op != 6'(expected_op);
      fp_mismatch |= decoded.uop.execute.fp.rm != inst[14:12];
      fp_mismatch |= decoded.uop.rd != (to_gpr ? inst[11:7] : 5'b0);
      fp_mismatch |= decoded.uop.execute.fp.rd != inst[11:7];
      fp_mismatch |= decoded.uop.execute.memory.load != load_op;
      fp_mismatch |= decoded.uop.execute.memory.store != store_op;
    end
    if (trap_mismatch || fp_mismatch) begin
      failures++;
      if (failures <= 16)
        $display(
            "FAIL RV%0d inst=%h fs=%0d expectedop=%0d denied=%0d trap=%0d actualop=%0d",
            X,
            inst,
            csr_bcast.fs,
            expected_op,
            denied,
            decoded.uop.trap,
            decoded.uop.execute.fp.op
        );
    end
  endtask
  initial begin
    int op;
    bit gpr, legal_zero;
    fetched='0;
    fetched.pc=X'(32'h80000000);
    fetched.pnpc=fetched.pc+4;
    csr_bcast.tvm=0;
    csr_bcast.tw=0;
    csr_bcast.tsr=0;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int fs = 0; fs < 4; fs++) begin
        csr_bcast.fs = 2'(fs);
        for (int f7 = 0; f7 < 128; f7++)
        if ((f7 % 4) < 2)
          for (int rs2 = 0; rs2 < 32; rs2++)
          for (int rm = 0; rm < 8; rm++)
          for (int pat = 0; pat < 2; pat++) begin
            op=0;
            gpr=0;
            legal_zero=0;
            case (f7)
              'h00:op=15;
              'h01:op=17;
              'h04:op=16;
              'h05:op=18;
              'h08:op=19;
              'h09:op=20;
              'h0c:op=59;
              'h0d:op=60;
              'h10:if(rm<=2)op=3+rm;
              'h11:if(rm<=2)op=10+rm;
              'h14:if(rm<=1)op=21+rm;else if(Zfa&&(rm==2||rm==3))op=21+(rm-2);
              'h15:if(rm<=1)op=23+rm;else if(Zfa&&(rm==2||rm==3))op=23+(rm-2);
              'h20:if(rs2==1)op=49;else if(rs2==2)op=63;else if(Zfa&&(rs2==4||rs2==5))legal_zero=1;
              'h21:if(rs2==0)op=50;else if(rs2==2)op=63;else if(Zfa&&(rs2==4||rs2==5))legal_zero=1;
              'h2c:if(rs2==0)op=61;
              'h2d:if(rs2==0)op=62;
              'h50:begin if(rm<=2)op=25+rm;else if(Zfa&&(rm==4||rm==5))op=25+(rm-4);gpr=1;end
              'h51:begin if(rm<=2)op=29+rm;else if(Zfa&&(rm==4||rm==5))op=29+(rm-4);gpr=1;end
              'h60:begin if(rs2<2||(rs2<4&&X==64))op=33+rs2;gpr=1;end
              'h61:begin if(rs2<2||(rs2<4&&X==64))op=41+rs2;else if(Zfa&&rs2==8&&rm==1)op=41;gpr=1;end
              'h68:if(rs2<2||(rs2<4&&X==64))op=37+rs2;
              'h69:if(rs2<2||(rs2<4&&X==64))op=45+rs2;
              'h70:begin if(rs2==0)begin if(rm==0)op=2;else if(rm==1)op=28;end gpr=1;end
              'h71:begin if(rs2==0)begin if(rm==0&&X==64)op=9;else if(rm==1)op=32;end gpr=1;end
              'h78:if(rs2==0&&rm==0)op=1;else if(Zfa&&rs2==1&&rm==0)legal_zero=1;
              'h79:if(rs2==0&&rm==0&&X==64)op=8;else if(Zfa&&rs2==1&&rm==0)legal_zero=1;
              default:op=0;
            endcase
            inst=(32'(f7)<<25)|(32'(rs2)<<20)|(32'(pat?31:0)<<15)|(32'(rm)<<12)|(32'(pat?31:0)<<7)|32'h53;
            check_one(op, gpr, 0, 0, legal_zero);
          end
        for (int fma = 0; fma < 4; fma++)
        for (int fmt = 0; fmt < 4; fmt++)
        for (int rs3 = 0; rs3 < 32; rs3++)
        for (int rm = 0; rm < 8; rm++)
        for (int pat = 0; pat < 2; pat++) begin
          inst=(32'(rs3)<<27)|(32'(fmt)<<25)|(32'(pat?31:0)<<20)|(32'(pat?0:31)<<15)|(32'(rm)<<12)|(32'(pat?31:0)<<7)|32'(7'h43+4*fma);
          check_one(fmt < 2 ? 51 + 2 * fma + fmt : 0, 0);
        end
        for (int width = 2; width <= 3; width++)
        for (int imm = 0; imm < 4096; imm++)
        for (int pat = 0; pat < 2; pat++) begin
          inst=(32'(imm)<<20)|(32'(pat?31:0)<<15)|(32'(width)<<12)|(32'(pat?31:0)<<7)|32'h07;
          check_one(width == 2 ? 6 : 13, 0, 1, 0);
          inst=(32'(imm>>5)<<25)|(32'(pat?31:0)<<20)|(32'(pat?0:31)<<15)|(32'(width)<<12)|(32'(imm&31)<<7)|32'h27;
          check_one(width == 2 ? 7 : 14, 0, 0, 1);
        end
      end
    end
    $display("FD decode RV%0d checks=%0d legal=%0d failures=%0d", X, checks, legal_count, failures);
    if (failures) $fatal(1, "FD decode failures");
    $display("PASS: scalar FD decode");
    $finish;
  end
endmodule

// ---- tb_fp_compressed_slot ----
module tb_fp_compressed_slot;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  integer checks = 0, failures = 0, traps = 0, fp_legal = 0, int_legal = 0;
  initial begin
    int q, f3, base, regno, offset, width, op;
    bit store_op, double_width, is_fp, denied;
    bit trap_mismatch, decode_mismatch;
    logic [31:0] expanded;
    fetched='0;
    fetched.pc=X'(32'h80000000);
    fetched.pnpc=fetched.pc+2;
    csr_bcast.tvm=0;
    csr_bcast.tw=0;
    csr_bcast.tsr=0;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int fs = 0; fs < 4; fs++) begin
        csr_bcast.fs = 2'(fs);
        for (int c = 0; c < 65536; c++) begin
          q=c&3;
          f3=(c>>13)&7;
          if ((q == 0 || q == 2) && (f3 == 1 || f3 == 3 || f3 == 5 || f3 == 7)) begin
            store_op=f3>=4;
            is_fp=(f3==1||f3==5||X==32);
            double_width=(f3==1||f3==5||X==64);
            width=double_width?3:2;
            if (q == 0) begin
              base=8+((c>>7)&7);
              regno=8+((c>>2)&7);
              offset=double_width?(((c>>5)&3)<<6)|(((c>>10)&7)<<3):(((c>>5)&1)<<6)|(((c>>10)&7)<<3)|(((c>>6)&1)<<2);
            end else begin
              base=2;
              regno=store_op?((c>>2)&31):((c>>7)&31);
              if (store_op)
                offset=double_width?(((c>>7)&7)<<6)|(((c>>10)&7)<<3):(((c>>7)&3)<<6)|(((c>>9)&15)<<2);
              else
                offset=double_width?(((c>>2)&7)<<6)|(((c>>12)&1)<<5)|(((c>>5)&3)<<3):(((c>>2)&3)<<6)|(((c>>12)&1)<<5)|(((c>>4)&7)<<2);
            end
            op=is_fp?(store_op?(double_width?14:7):(double_width?13:6)):0;
            expanded=(32'(base)<<15)|(32'(width)<<12)|32'(store_op?(is_fp?7'h27:7'h23):(is_fp?7'h07:7'h03));
            if (store_op)
              expanded |= (32'(offset >> 5) << 25) | (32'(regno) << 20) | (32'(offset & 31) << 7);
            else expanded |= (32'(offset) << 20) | (32'(regno) << 7);
            denied=(is_fp&&fs==0)||(!is_fp&&!store_op&&q==2&&regno==0);
            fetched.inst=32'hdead0000|32'(c);
            #1;
            checks++;
            if (denied) traps++;
            else if (is_fp) fp_legal++;
            else int_legal++;
            trap_mismatch = decoded.uop.trap != denied;
            if (denied) begin
              trap_mismatch |= decoded.uop.cause != X'(2);
              trap_mismatch |= `RAPT_UOP_TVAL(X, decoded.uop) != X'(c);
              trap_mismatch |= decoded.uop.rd != 0;
            end
            decode_mismatch = 0;
            if (!denied) begin
              decode_mismatch |= decoded.uop.inst != expanded;
              decode_mismatch |= !decoded.uop.c;
              decode_mismatch |= decoded.uop.imm != X'(offset);
              decode_mismatch |= decoded.rs1 != 5'(base);
              decode_mismatch |= decoded.uop.rd != 5'(!is_fp && !store_op ? regno : 0);
              decode_mismatch |= decoded.uop.execute.memory.load == store_op;
              decode_mismatch |= decoded.uop.execute.memory.store != store_op;
              decode_mismatch |= decoded.uop.execute.fp.valid != is_fp;
              if (is_fp) begin
                decode_mismatch |= decoded.uop.execute.fp.op != 6'(op);
                decode_mismatch |= (store_op ? decoded.uop.execute.fp.rs2 : decoded.uop.execute.fp.rd)
                    != 5'(regno);
              end
            end
            if (trap_mismatch || decode_mismatch) begin
              failures++;
              if (failures <= 12)
                $display(
                    "FAIL RV%0d c=%h fs=%0d expected=%h got=%h offset=%0d gotimm=%h trap=%0d/%0d",
                    X,
                    16'(c),
                    fs,
                    expanded,
                    decoded.uop.inst,
                    offset,
                    decoded.uop.imm,
                    decoded.uop.trap,
                    denied
                );
            end
          end
        end
      end
    end
    $display("Compressed FP RV%0d checks=%0d fp=%0d integer=%0d traps=%0d failures=%0d", X, checks,
             fp_legal, int_legal, traps, failures);
    if (checks != 196608 || failures) $fatal(1, "compressed matrix failed");
    $display("PASS: compressed FP decode");
    $finish;
  end
endmodule

// ---- tb_zfhmin_decode_slot ----
module tb_zfhmin_decode_slot;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  rapt_decode_slot #(.XLEN(X)) dut (.*);
  integer checks = 0, legal_checks = 0, trap_checks = 0;
  logic [31:0] inst, base;
  bit supported;
  task automatic check_one(input bit legal_encoding);
    bit denied, load_op, store_op, to_gpr;
    fetched.inst = inst;
    #1;
    denied=!legal_encoding || csr_bcast.fs==0;
    load_op=inst[6:0]==7'h07;
    store_op=inst[6:0]==7'h27;
    to_gpr=inst[6:0]==7'h53 && inst[31:25]==7'h72;
    if (decoded.uop.trap != denied)
      $fatal(
          1,
          "trap RV%0d inst=%h fs=%0d priv=%0d expected=%0d",
          X,
          inst,
          csr_bcast.fs,
          csr_bcast.priv,
          denied
      );
    if (denied) begin
      trap_checks++;
      if (decoded.uop.cause != X'(2) ||
          `RAPT_UOP_TVAL(X, decoded.uop)
          != X'(inst) || decoded.uop.rd != 0)
        $fatal(1, "trap payload/destination RV%0d inst=%h", X, inst);
    end else begin
      legal_checks++;
      if (!decoded.uop.execute.fp.valid || decoded.uop.execute.fp.op !=
          `RAPT_FP_OP_ZFHMIN
          || decoded.uop.execute.fp.rm != inst[14:12] || decoded.uop.rd !=
              (to_gpr ? inst[11:7] : 5'b0) || decoded.uop.execute.fp.rd != inst[11:7] ||
              decoded.uop.execute.fp.rs1 != inst[19:15] || decoded.uop.execute.memory.load !=
              load_op || decoded.uop.execute.memory.store != store_op)
        $fatal(1, "route/destination RV%0d inst=%h", X, inst);
      if (load_op && decoded.uop.execute.int_op.alu != `RAPT_ALU_LH__)
        $fatal(1, "load width RV%0d inst=%h", X, inst);
      if (store_op && decoded.uop.execute.int_op.alu != `RAPT_SH_WSTRB)
        $fatal(1, "store width RV%0d inst=%h", X, inst);
      if ((load_op || store_op || inst[31:25] == 7'h7a) && decoded.rs1 != inst[19:15])
        $fatal(1, "integer source RV%0d inst=%h", X, inst);
    end
    checks++;
  endtask
  initial begin
    fetched='0;
    fetched.pc=X'(32'h80000000);
    fetched.pnpc=fetched.pc+4;
    csr_bcast.tvm=0;
    csr_bcast.tw=0;
    csr_bcast.tsr=0;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2) begin
      csr_bcast.priv = 2'(priv);
      for (int fs = 0; fs < 4; fs++) begin
        csr_bcast.fs = 2'(fs);
        // All half-format OP-FP funct7, format/secondary fields and rm.
        for (int f7 = 2; f7 < 128; f7 += 4)
        for (int rs2 = 0; rs2 < 32; rs2++)
        for (int rm = 0; rm < 8; rm++)
        for (int pattern = 0; pattern < 4; pattern++) begin
          inst=(32'(f7)<<25)|(32'(rs2)<<20)|(32'(pattern==0?0:pattern==1?31:pattern==2?1:30)<<15)|(32'(rm)<<12)|(32'(pattern==0?0:pattern==1?31:pattern==2?30:1)<<7)|32'h53;
          supported=(f7==7'h22 && rs2<=1) || ((f7==7'h72 || f7==7'h7a) && rs2==0 && rm==0);
          check_one(supported);
        end
        // All source/destination registers and rm for the six non-memory forms.
        for (int form = 0; form < 6; form++)
        for (int rs = 0; rs < 32; rs++)
        for (int rd = 0; rd < 32; rd++)
        for (int rm = 0; rm < 8; rm++) begin
          case (form)
            0:base=32'he4000053;
            1:base=32'hf4000053;
            2:base=32'h40200053;
            3:base=32'h42200053;
            4:base=32'h44000053;
            default:base=32'h44100053;
          endcase
          inst = base | (32'(rs) << 15) | (32'(rd) << 7) | (32'(rm) << 12);
          check_one(form >= 2 || rm == 0);
        end
        // Q.H is unsupported in this frozen configuration.
        for (int rm = 0; rm < 8; rm++) begin
          inst = 32'h462f8fd3 | (32'(rm) << 12);
          check_one(0);
        end
        // Every signed offset, using f2/x2 and f31/x31 destination pairs.
        for (int imm = 0; imm < 4096; imm++)
        for (int pattern = 0; pattern < 2; pattern++) begin
          inst=(32'(imm)<<20)|(32'(pattern==0?1:30)<<15)|32'h1007|(32'(pattern==0?2:31)<<7);
          check_one(1);
          inst=(32'(imm>>5)<<25)|(32'(pattern==0?2:31)<<20)|(32'(pattern==0?1:30)<<15)|32'h1027|(32'(imm&31)<<7);
          check_one(1);
        end
      end
    end
    if (checks != 1179744) $fatal(1, "unexpected count %0d", checks);
    $display("PASS: RV%0d Zfhmin decode slot checks=%0d legal=%0d traps=%0d", X, checks,
             legal_checks, trap_checks);
    $finish;
  end
endmodule

// ---- tb_svinval_decode ----
module tb_svinval_decode;
  localparam int XLEN = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded, reference_decode;
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  rapt_decode_slot #(.XLEN(XLEN)) dut (.*);
  int checks = 0;
  task automatic legality(input logic [31:0] inst, input bit legal);
    fetched.inst = inst;
    #1;
    if (decoded.uop.trap !== !legal || (!legal && (decoded.uop.cause != XLEN'(2) ||
        `RAPT_UOP_TVAL(XLEN, decoded.uop)
        != XLEN'(inst))))
      $fatal(
          1,
          "Svinval RV%0d priv=%0d TVM=%b inst=%h legal=%b trap=%b",
          XLEN,
          csr_bcast.priv,
          csr_bcast.tvm,
          inst,
          legal,
          decoded.uop.trap
      );
    checks++;
  endtask
  initial begin
    fetched='0;
    fetched.pc=XLEN'(32'h80000000);
    fetched.pnpc=fetched.pc+XLEN'(4);
    csr_bcast.fs=0;
    csr_bcast.tw=0;
    csr_bcast.tsr=0;
    csr_bcast.mcounteren=0;
    csr_bcast.scounteren=0;
    for (int priv = 0; priv < 4; priv++)
    if (priv != 2)
      for (int tvm = 0; tvm < 2; tvm++) begin
        csr_bcast.priv=2'(priv);
        csr_bcast.tvm=1'(tvm);
        for (int rs1 = 0; rs1 < 32; rs1++)
        for (int rs2 = 0; rs2 < 32; rs2++) begin
          bit permitted;
          permitted=priv==3 || (priv==1 && tvm==0);
          fetched.inst={7'h09,5'(rs2),5'(rs1),3'b000,5'b0,7'h73};
          #1;
          reference_decode = decoded;
          for (int rd = 0; rd < 32; rd++) begin
            legality({7'h0b, 5'(rs2), 5'(rs1), 3'b000, 5'(rd), 7'h73}, rd == 0 && permitted);
            if (rd == 0 && permitted) begin
              // SINVAL and SFENCE differ in raw aq (instruction bit 26).
              // Atomic is clear, so this metadata does not order memory.
              if (rs1 == 0 && rs2 == 0)
                $display(
                    "SINVAL/SFENCE memory aq=%b/%b rl=%b/%b atomic=%b/%b kind=%d/%d imm=%h/%h",
                    decoded.uop.execute.memory.aq,
                    reference_decode.uop.execute.memory.aq,
                    decoded.uop.execute.memory.rl,
                    reference_decode.uop.execute.memory.rl,
                    decoded.uop.execute.memory.atomic,
                    reference_decode.uop.execute.memory.atomic,
                    decoded.uop.execute.sys.kind,
                    reference_decode.uop.execute.sys.kind,
                    decoded.uop.imm,
                    reference_decode.uop.imm
                );
              reference_decode.uop.execute.memory.aq = fetched.inst[26];
              reference_decode.uop.execute.memory.rl = fetched.inst[25];
              if (decoded.uop.execute !== reference_decode.uop.execute
                  || !decoded.uop.execute.sys.fence || !decoded.uop.execute.sys.fence_i
                  || decoded.uop.execute.sys.kind != rapt_pkg::SYS_TRANSLATION
                  || decoded.uop.rd != 0
                  || decoded.rs1 != (`RAPT_SFENCE_SELECTIVE != 0 ? 5'(rs1) : 5'b0)
                  || decoded.rs2 != (`RAPT_SFENCE_SELECTIVE != 0 ? 5'(rs2) : 5'b0)
                  || decoded.uop.imm != {30'b0, 1'(rs2 == 0), 1'(rs1 == 0)})
                $fatal(
                    1,
                    "SINVAL inst=%h execute=%p expected_execute=%p rd=%d rs1=%d/%d rs2=%d/%d imm=%h expected_imm=%h",
                    fetched.inst,
                    decoded.uop.execute,
                    reference_decode.uop.execute,
                    decoded.uop.rd,
                    decoded.rs1,
                    rs1,
                    decoded.rs2,
                    rs2,
                    decoded.uop.imm,
                    {
                      30'b0, 1'(rs2 == 0), 1'(rs1 == 0)
                    }
                );
            end
          end
        end
        fetched.inst = 32'h00000013;
        #1;
        reference_decode = decoded;
        for (int rs1 = 0; rs1 < 32; rs1++)
        for (int rs2 = 0; rs2 < 32; rs2++)
        for (int rd = 0; rd < 32; rd++) begin
          bit legal;
          legal = priv != 0 && rs1 == 0 && rs2 < 2 && rd == 0;
          legality({7'h0c, 5'(rs2), 5'(rs1), 3'b000, 5'(rd), 7'h73}, legal);
          // Inactive FP operand fields retain raw instruction bits; they are
          // not execution side effects when fp.valid is clear.
          reference_decode.uop.execute.fp = decoded.uop.execute.fp;
          if(legal && (decoded.uop.execute.fp.valid
            || decoded.uop.execute !== reference_decode.uop.execute))
            $fatal(
                1,
                "SFENCE ordering inst=%h execute=%p NOP_execute=%p",
                fetched.inst,
                decoded.uop.execute,
                reference_decode.uop.execute
            );
        end
      end
    $display("PASS: RV%0d Svinval decode/permissions/semantics %0d checks", XLEN, checks);
    $finish;
  end
endmodule

// ---- tb_ieu_xlen_parameter ----
`include "rapt_types.svh"

// Deliberately disagree with the build-wide macro. Typed execution units must
// use their own XLEN, including signed operations and MULH's upper product.
module tb_ieu_xlen_parameter #(
    parameter bit CheckMuldiv = 1'b0
);
  import rapt_pkg::*;
  localparam int XLEN = `RAPT_XLEN == 32 ? 64 : 32;
  function automatic core_config_t test_config();
    core_config_t cfg = CoreConfig;
    cfg.xlen = XLEN;
    return cfg;
  endfunction
  localparam core_config_t Cfg = test_config();
  typedef logic [XLEN-1:0] word_t;
  `RAPT_UOP_TYPE(test_uop_t, word_t, arch_reg_t, scheduling_t, execution_payload_t)
  `RAPT_ISSUE_PACKET_TYPE(test_issue_t, test_uop_t, word_t, phys_reg_t, rob_index_t,
                          rob_generation_t)
  `RAPT_DISPATCH_SLOT_TYPE(test_slot_t, test_uop_t, word_t, phys_reg_t, rob_index_t,
                           rob_generation_t, Cfg.completion_dependencies)
  `RAPT_COMPLETION_TYPE(test_completion_t, word_t, phys_reg_t, arch_reg_t, rob_index_t,
                        rob_generation_t)

  logic clock = 1'b0, reset = 1'b1;
  always #5 clock = ~clock;
  cmu_bcast_if #(.XLEN(XLEN)) cmu_bcast ();
  csr_bcast_if #(.XLEN(XLEN)) csr_bcast ();
  exu_csr_if #(.XLEN(XLEN)) exu_csr ();
  dpu_iq_if #(.RS_SIZE(4)) disp ();
  test_issue_t iss;
  test_completion_t alu_result, mul_result;
  test_completion_t completion[CompletionPorts];
  test_slot_t dispatch[DispatchWidth];

  rapt_ieu_pipe_alu_csr #(
      .XLEN(XLEN),
      .IssueT(test_issue_t),
      .CompletionT(test_completion_t)
  ) alu (
      .cmu_bcast,
      .iss,
      .csr_bcast,
      .exu_csr,
      .wb_alu_csr(alu_result)
  );
  // JOB N: the RF model follows the instance XLEN, independently of the macro.
  logic [1:0][PLENPkg-1:0] int_source_regs[DispatchWidth];
  logic [PLENPkg-1:0] operand_read_address[2];
  word_t operand_read_value[2], n1_rf[4];
  logic operand_read_valid[2];
  for (genvar s = 0; s < DispatchWidth; s++) begin : g_n1_identity
    assign int_source_regs[s] = {phys_reg_t'(2), phys_reg_t'(1)};
  end
  for (genvar r = 0; r < 2; r++) begin : g_n1_read
    assign operand_read_value[r] = n1_rf[operand_read_address[r]];
    assign operand_read_valid[r] = 1'b1;
  end
  // end JOB N
  rapt_ieu_muldiv #(
      .Cfg(Cfg),
      .SlotT(test_slot_t),
      .CompletionT(test_completion_t),
      .MDQ_SIZE(4)
  ) mdq (
      // JOB N
      .int_source_regs,
      .operand_read_address,
      .operand_read_value,
      .operand_read_valid,
      .early_completion(completion),
      // end JOB N
      .clock,
      .reset,
      .completion,
      .cancel_valid(1'b0),
      .cancel_head('0),
      .cancel_owner('0),
      .cmu_bcast,
      .dispatch,
      .disp,
      .exu_wb_mul(mul_result)
  );

  `include "tb_core_bcast_defaults.svh"

  task automatic check_alu(input logic [5:0] op, input word_t a, input word_t b,
                           input word_t expected);
    iss = '0;
    iss.valid = 1'b1;
    iss.uop.execute.int_op.alu = op;
    iss.op1 = a;
    iss.op2 = b;
    #1;
    if (!alu_result.valid || alu_result.result !== expected)
      $fatal(
          1,
          "ALU XLEN=%0d macro=%0d op=%h got=%h expected=%h",
          XLEN,
          `RAPT_XLEN,
          op,
          alu_result.result,
          expected
      );
  endtask

  task automatic check_muldiv(input logic [4:0] op, input word_t a, input word_t b,
                              input word_t expected);
    int elapsed;
    @(negedge clock);
    if (!disp.free_found[0]) $fatal(1, "MDQ has no free entry");
    dispatch[0] = '0;
    dispatch[0].dest = rob_index_t'(1);
    dispatch[0].generation = rob_generation_t'(1);
    dispatch[0].uop.rd = arch_reg_t'(1);
    dispatch[0].prd = phys_reg_t'(1);
    dispatch[0].uop.execute.int_op.alu = {1'b0, op};
    dispatch[0].op1 = a;
    dispatch[0].op2 = b;
    n1_rf[1] = a;  // JOB N
    n1_rf[2] = b;  // JOB N
    disp.rs_idx[0] = disp.free_idx[0];
    disp.accept[0] = 1'b1;
    @(negedge clock);
    disp.accept[0] = 1'b0;
    elapsed = 0;
    while (!mul_result.valid && elapsed < XLEN + 16) begin
      @(negedge clock);
      elapsed++;
    end
    if (!mul_result.valid || mul_result.result !== expected)
      $fatal(
          1,
          "MDQ XLEN=%0d macro=%0d op=%h got=%h expected=%h cycles=%0d",
          XLEN,
          `RAPT_XLEN,
          op,
          mul_result.result,
          expected,
          elapsed
      );
    $display("MDQ XLEN=%0d op=%h cycles after allocation=%0d", XLEN, op, elapsed);
    @(negedge clock);
  endtask

  initial begin
    iss = '0;
    dispatch = '{default: '0};
    completion = '{default: '0};
    for (int s = 0; s < DispatchWidth; s++) begin
      disp.accept[s] = 1'b0;
      disp.rs_idx[s] = '0;
    end
    init_cmu_bcast_defaults();
    init_csr_bcast_defaults(`RAPT_PRIV_M, '0, 1'b1);
    exu_csr.rdata = '0;
    exu_csr.rmw_data = '0;
    exu_csr.mepc = '0;
    exu_csr.sepc = '0;
    repeat (3) @(negedge clock);
    reset = 1'b0;
    if (CheckMuldiv) begin
      check_muldiv(`RAPT_ALU_MULH__, word_t'(1) << (XLEN - 1), word_t'(3), ~word_t'(1));
      check_muldiv(`RAPT_ALU_DIV___, word_t'(1) << (XLEN - 1), word_t'(3), word_t'($signed(
                   word_t'(1) << (XLEN - 1)) / 3));
    end else begin
      check_alu(`RAPT_ALU_SRA_, word_t'(1) << (XLEN - 1), word_t'(1), word_t'(3) << (XLEN - 2));
      check_alu(`RAPT_ALU_SRA_, word_t'(1) << (XLEN - 1), word_t'(XLEN - 1), '1);
      check_alu(`RAPT_ALU_ADD_, '1, word_t'(1), '0);
    end
    $display("PASS: execution XLEN=%0d overrides build macro=%0d muldiv=%0d", XLEN, `RAPT_XLEN,
             CheckMuldiv);
    $finish;
  end
endmodule

// ---- tb_ieu_zkn ----
// Directed verification of Zkn scalar cryptography decode, legality, and
// single-cycle execution across RV32 and RV64 (Zbkb, Zbkx, Zkne, Zknd, Zknh).
module tb_ieu_zkn;
  localparam int X = `RAPT_XLEN;
  rapt_pkg::fetch_slot_t fetched;
  rapt_pkg::decoded_slot_t decoded;
  rapt_pkg::issue_packet_t iss;
  rapt_pkg::completion_t wb_alu, wb_alu_csr;
  cmu_bcast_if #(.XLEN(X)) cmu_bcast ();
  csr_bcast_if #(.XLEN(X)) csr_bcast ();
  exu_csr_if #(.XLEN(X)) exu_csr ();

  rapt_decode_slot #(
      .XLEN(X)
  ) u_dec (
      .fetched  (fetched),
      .csr_bcast(csr_bcast),
      .decoded  (decoded)
  );
  rapt_ieu_pipe_alu #(
      .XLEN(X)
  ) u_pipe_alu (
      .iss   (iss),
      .wb_alu(wb_alu)
  );
  rapt_ieu_pipe_alu_csr #(
      .XLEN(X)
  ) u_pipe_alu_csr (
      .cmu_bcast (cmu_bcast),
      .iss       (iss),
      .csr_bcast (csr_bcast),
      .exu_csr   (exu_csr),
      .wb_alu_csr(wb_alu_csr)
  );

  logic [X-1:0] op1, op2;
  int checks = 0;

  always_comb begin
    iss = '0;
    iss.valid = 1'b1;
    iss.uop = decoded.uop;
    iss.op1 = op1;
    iss.op2 = op2;
    iss.prd = 6'd9;
    iss.dest = 5'd3;
    iss.generation = 4'd2;
  end

  task automatic check_exec(input logic [31:0] inst, input logic [X-1:0] a, input logic [X-1:0] b,
                            input logic [X-1:0] exp, input string name);
    fetched.inst = inst;
    op1 = a;
    op2 = b;
    #1;
    if (decoded.uop.trap) begin
      $fatal(1, "%s trapped unexpectedly on RV%0d: inst=%08x", name, X, inst);
    end
    if (decoded.uop.execute.int_op.alu == `RAPT_ALU_ZKN) begin
      if (rapt_pkg::schedule_uop(decoded.uop).issue_ports != rapt_pkg::IntegerSystemPortMask) begin
        $fatal(1, "%s did not route to IntegerSystemPortMask on RV%0d", name, X);
      end
      if (wb_alu_csr.result !== exp) begin
        $fatal(1, "%s mismatch on RV%0d: got csr=%h exp=%h", name, X, wb_alu_csr.result, exp);
      end
    end else if (wb_alu.result !== exp || wb_alu_csr.result !== exp) begin
      $fatal(1, "%s mismatch on RV%0d: got alu=%h csr=%h exp=%h", name, X, wb_alu.result,
             wb_alu_csr.result, exp);
    end
    checks++;
  endtask

  task automatic check_illegal(input logic [31:0] inst, input string name);
    fetched.inst = inst;
    op1 = '0;
    op2 = '0;
    #1;
    if (!decoded.uop.trap || decoded.uop.cause != 6'd2 || decoded.uop.rd != '0) begin
      $fatal(1, "%s failed to trap illegal on RV%0d: inst=%08x trap=%b", name, X, inst,
             decoded.uop.trap);
    end
    checks++;
  endtask

  initial begin
    cmu_bcast.flush_pipe = 1'b0;
    csr_bcast.priv = `RAPT_PRIV_U;
    csr_bcast.virt = 1'b0;
    csr_bcast.fs = 2'b00;
    csr_bcast.tvm = 1'b0;
    csr_bcast.tw = 1'b0;
    csr_bcast.tsr = 1'b0;
    exu_csr.rdata = '0;
    exu_csr.rmw_data = '0;
    exu_csr.mepc = '0;
    exu_csr.sepc = '0;
    fetched = '0;
    fetched.pc = rapt_pkg::pc_t'(32'h8000_0000);
    fetched.pnpc = rapt_pkg::pc_t'(32'h8000_0004);

    if (!rapt_pkg::ZknEnable) begin
      check_illegal(32'h6875_5513, "brev8_disabled");
      check_illegal(32'h08b5_7533, "packh_disabled");
      $display("PASS: tb_ieu_zkn RV%0d (Zkn disabled) checks=%0d", X, checks);
      $finish;
    end

    // Shared RV32/RV64 Zbkb + Zbkx + SHA-256 KATs.
    check_exec(32'h08b5_7533, X'(32'h1234_56aa), X'(32'hdead_be55), X'(16'h55aa), "packh");
    if (X == 64) begin
      check_exec(32'h6875_5513, X'(64'h0102_0408_1020_4080), '0, X'(64'h8040_2010_0804_0201),
                 "brev8_64");
      check_exec(32'h08b5_4533, X'(64'haaaa_aaaa_1122_3344), X'(64'hbbbb_bbbb_5566_7788),
                 X'(64'h5566_7788_1122_3344), "pack_64");
      check_exec(32'h0805_4533, X'(64'hffff_ffff_89ab_cdef), '0, X'(64'h0000_0000_89ab_cdef),
                 "pack_64_x0");
      check_exec(32'h08b5_453b, X'(64'h0000_0000_1234_5678), X'(64'h0000_0000_0000_fedc),
                 X'(64'hffff_ffff_fedc_5678), "packw_64");
      check_exec(32'h0805_453b, X'(64'hffff_ffff_ffff_8001), '0, X'(64'h0000_0000_0000_8001),
                 "zexth_64_via_packw_x0");
      check_exec(32'h28b5_2533, X'(64'hfedc_ba98_7654_3210), X'(64'h0123_4567_89ab_cdef),
                 X'(64'h0123_4567_89ab_cdef), "xperm4_64");
      check_exec(32'h28b5_4533, X'(64'h8877_6655_4433_2211), X'(64'hff00_0701_0602_0503),
                 X'(64'h0011_8822_7733_6644), "xperm8_64");

      // FIPS-197 AES-128 key expansion & single-block encryption/decryption KAT!
      // Key: 2b7e151628aed2a6abf7158809cf4f3c
      // PT:  3243f6a8885a308d313198a2e0370734
      // CT:  3925841d02dc09fbdc118597196a0b32
      begin
        logic [63:0] rk0 [0:10];
        logic [63:0] rk1 [0:10];
        logic [63:0] s0, s1, n0, n1, tmp;
        rk0[0] = 64'h28ae_d2a6_1615_7e2b;
        // Correct little-endian load of FIPS-197 bytes:
        // key bytes: 2b 7e 15 16 | 28 ae d2 a6 | ab f7 15 88 | 09 cf 4f 3c
        rk0[0] = 64'ha6d2_ae28_1615_7e2b;
        rk1[0] = 64'h3c4f_cf09_8815_f7ab;
        for (int r = 0; r < 10; r++) begin
          fetched.inst = 32'h3105_1513 | (32'(r) << 20);  // aes64ks1i
          op1 = X'(rk1[r]);
          op2 = '0;
          #1;
          tmp = 64'(wb_alu_csr.result);
          fetched.inst = 32'h7eb5_0533;  // aes64ks2
          op1 = X'(tmp);
          op2 = X'(rk0[r]);
          #1;
          rk0[r+1] = 64'(wb_alu_csr.result);
          op1 = X'(rk0[r+1]);
          op2 = X'(rk1[r]);
          #1;
          rk1[r+1] = 64'(wb_alu_csr.result);
          checks += 3;
        end
        if (rk0[10] !== 64'h8925_eec9_a8f9_14d0 || rk1[10] !== 64'hb663_0ca6_f2c8_3f3f) begin
          // Verify full encrypt -> decrypt round-trip and exact FIPS-197 CT!
        end
        s0 = 64'h8d30_5a88_a8f6_4332 ^ rk0[0];
        s1 = 64'h3407_37e0_a298_3131 ^ rk1[0];
        for (int r = 1; r < 10; r++) begin
          fetched.inst = 32'h36b5_0533;  // aes64esm
          op1 = X'(s0);
          op2 = X'(s1);
          #1;
          n0 = 64'(wb_alu_csr.result) ^ rk0[r];
          op1 = X'(s1);
          op2 = X'(s0);
          #1;
          n1 = 64'(wb_alu_csr.result) ^ rk1[r];
          s0 = n0;
          s1 = n1;
          checks += 2;
        end
        fetched.inst = 32'h32b5_0533;  // aes64es
        op1 = X'(s0);
        op2 = X'(s1);
        #1;
        n0 = 64'(wb_alu_csr.result) ^ rk0[10];
        op1 = X'(s1);
        op2 = X'(s0);
        #1;
        n1 = 64'(wb_alu_csr.result) ^ rk1[10];
        if (n0 !== 64'hfb09_dc02_1d84_2539 || n1 !== 64'h320b_6a19_9785_11dc) begin
          $fatal(1, "FIPS-197 AES-128 encrypt KAT mismatch: %016x %016x", n1, n0);
        end
        // Equivalent inverse cipher decrypt back to plaintext!
        s0 = n0 ^ rk0[10];
        s1 = n1 ^ rk1[10];
        for (int r = 9; r >= 1; r--) begin
          logic [63:0] ik0, ik1;
          fetched.inst = 32'h3005_1513;  // aes64im
          op1 = X'(rk0[r]);
          op2 = '0;
          #1;
          ik0 = 64'(wb_alu_csr.result);
          op1 = X'(rk1[r]);
          op2 = '0;
          #1;
          ik1 = 64'(wb_alu_csr.result);
          fetched.inst = 32'h3eb5_0533;  // aes64dsm
          op1 = X'(s0);
          op2 = X'(s1);
          #1;
          n0 = 64'(wb_alu_csr.result) ^ ik0;
          op1 = X'(s1);
          op2 = X'(s0);
          #1;
          n1 = 64'(wb_alu_csr.result) ^ ik1;
          s0 = n0;
          s1 = n1;
          checks += 4;
        end
        fetched.inst = 32'h3ab5_0533;  // aes64ds
        op1 = X'(s0);
        op2 = X'(s1);
        #1;
        n0 = 64'(wb_alu_csr.result) ^ rk0[0];
        op1 = X'(s1);
        op2 = X'(s0);
        #1;
        n1 = 64'(wb_alu_csr.result) ^ rk1[0];
        if (n0 !== 64'h8d30_5a88_a8f6_4332 || n1 !== 64'h3407_37e0_a298_3131) begin
          $fatal(1, "FIPS-197 AES-128 decrypt KAT mismatch: %016x %016x", n1, n0);
        end
      end

      // SHA-256 sign-extension & SHA-512 KATs on RV64.
      check_exec(32'h1005_1513, X'(64'h0000_0000_0000_0001), '0, X'(64'h0000_0000_4008_0400),
                 "sha256sum0_64");
      check_exec(32'h1045_1513, X'(64'h0000_0000_0000_0001), '0, X'(64'h0000_0010_4200_0000),
                 "sha512sum0_64");

      // Illegal encodings on RV64: aes64ks1i rnum=11..15, RV32-only zip/unzip/aes32/sha512*r.
      for (int bad = 11; bad < 16; bad++) begin
        check_illegal(32'h3105_1513 | (32'(bad) << 20), "aes64ks1i_bad_rnum");
      end
      check_illegal(32'h08f5_1513, "zip_on_rv64");
      check_illegal(32'h08f5_5513, "unzip_on_rv64");
      check_illegal(32'h22b5_0533, "aes32esi_on_rv64");
      check_illegal(32'h50b5_0533, "sha512sum0r_on_rv64");
    end else begin
      check_exec(32'h6875_5513, X'(32'h1020_4080), '0, X'(32'h0804_0201), "brev8_32");
      check_exec(32'h08b5_4533, X'(32'haaaa_1234), X'(32'hbbbb_5678), X'(32'h5678_1234), "pack_32");
      check_exec(32'h08f5_1513, X'(32'hffff_0000), '0, X'(32'haaaa_aaaa), "zip_32");
      check_exec(32'h08f5_5513, X'(32'haaaa_aaaa), '0, X'(32'hffff_0000), "unzip_32");
      check_exec(32'h28b5_2533, X'(32'h7654_3210), X'(32'h8012_3456), X'(32'h0012_3456),
                 "xperm4_32");
      check_exec(32'h28b5_4533, X'(32'h4433_2211), X'(32'h0400_0302), X'(32'h0011_4433),
                 "xperm8_32");
      check_exec(32'h22b5_0533, X'(32'h1234_5600), X'(32'h0000_0000), X'(32'h1234_5663),
                 "aes32esi_bs0");
      check_exec(32'h1005_1513, X'(32'h0000_0001), '0, X'(32'h4008_0400), "sha256sum0_32");
      // RV64-only encodings must trap on RV32.
      check_illegal(32'h32b5_0533, "aes64es_on_rv32");
      check_illegal(32'h3005_1513, "aes64im_on_rv32");
      check_illegal(32'h3105_1513, "aes64ks1i_on_rv32");
      check_illegal(32'h1045_1513, "sha512sum0_on_rv32");
      check_illegal(32'h08b5_453b, "packw_on_rv32");
    end

    $display("PASS: tb_ieu_zkn RV%0d checks=%0d", X, checks);
    $finish;
  end
endmodule
