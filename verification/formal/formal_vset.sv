`include "rapt.svh"

// Compare rename plus the scalar result operation to a head-executed vset
// for every RVV encoding, prior configuration and full-width register AVL.
module formal_vset (
    input logic [31:0] insn,
    input rapt_pkg::xlen_t rs1,
    rs2,
    input rapt_pkg::vector_snapshot_t prior
);
  import rapt_pkg::*;
  vector_snapshot_t post;
  vset_operand_t operand;
  logic fast;
  rapt_vset_rename dut (
      .insn,
      .is_vector(1'b1),
      .prior,
      .post,
      .fast,
      .operand
  );
  wire config_op = insn[6:0] == 7'h57 && insn[14:12] == 7;
  wire immediate = insn[31:30] == 3;
  wire keep = !immediate && insn[19:15] == 0 && insn[11:7] == 0;
  wire max_avl = !immediate && insn[19:15] == 0 && insn[11:7] != 0;
  wire xlen_t requested = !insn[31] ? xlen_t'(insn[30:20]) : immediate ? xlen_t'(insn[29:20])
      : insn[24:20] == 0 ? '0 : rs2;
  xlen_t reference_type, reference_vl, result;
  rapt_vpu_vtype #(
      .XLEN(XLENPkg),
      .VLEN(VectorLength),
      .ELEN(VectorElen)
  ) reference (
      .requested_vtype(requested),
      .avl(immediate ? xlen_t'(insn[19:15]) : rs1),
      .avl_max(max_avl),
      .keep_vl(keep),
      .current_vtype({prior.cfg.vill, {(XLENPkg-9){1'b0}}, prior.cfg.vtype}),
      .current_vl(xlen_t'(prior.cfg.vl)),
      .next_vtype(reference_type),
      .next_vl(reference_vl),
      .vlmax(),
      .vill()
  );
  rapt_ieu_alu alu (
      .s1(operand.dynamic_avl ? rs1 : '0),
      .s2(xlen_t'(operand.cfg.vl)),
      .op(operand.dynamic_avl ? `RAPT_ALU_MINU : `RAPT_ALU_ADD_),
      .word(1'b0),
      .out_r(result)
  );
  wire supported = !insn[31] || immediate || (insn[31:25] == 7'b1000000 && insn[24:20] == 0);
  always_comb begin
    assert (fast == (config_op && supported && (!keep || prior.known)));
    if (fast) begin
      assert (result == reference_vl);
      assert ({operand.cfg.vill, {(XLENPkg - 9) {1'b0}}, operand.cfg.vtype} == reference_type);
      if (post.known) assert (post.cfg == operand.cfg && xlen_t'(post.cfg.vl) == reference_vl);
    end
    if (config_op && !fast) assert (!post.known);
    if (insn[6:0] == 7'h07 && insn[27:26] == 0 && insn[24:20] == 16) assert (!post.known);
  end
endmodule
