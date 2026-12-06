// Absolute vset operations can start a new known configuration even after a
// fault-only-first load or a register-sourced vtype. A keep-VL operation with
// an unresolved predecessor uses the architectural VPU path at the ROB head.
module rapt_vset_rename (
    input logic [31:0] insn,
    input logic is_vector,
    input rapt_pkg::vector_snapshot_t prior,
    output rapt_pkg::vector_snapshot_t post,
    output logic fast,
    output rapt_pkg::vset_operand_t operand
);
  localparam int XLEN = rapt_pkg::XLENPkg;
  wire config_op = is_vector && insn[6:0] == 7'h57 && insn[14:12] == 7;
  wire imm_avl = insn[31:30] == 3;
  wire reg_type = insn[31:25] == 7'b1000000;
  wire known_type = !insn[31] || imm_avl || (reg_type && insn[24:20] == 0);
  wire keep = !imm_avl && insn[19:15] == 0 && insn[11:7] == 0;
  wire dynamic_avl = !imm_avl && insn[19:15] != 0;
  wire [10:0] requested = reg_type ? '0 : {(!imm_avl && insn[30]), insn[29:20]};
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0] next_type, next_vl, vlmax;
  /* verilator lint_on UNUSEDSIGNAL */
  logic vill;
  rapt_vpu_vtype #(
      .XLEN(XLEN),
      .VLEN(rapt_pkg::VectorLength),
      .ELEN(rapt_pkg::VectorElen)
  ) vtype_calc (
      .requested_vtype(XLEN'(requested)),
      .avl(XLEN'(insn[19:15])),
      .avl_max(!imm_avl && !keep),
      .keep_vl(keep),
      .current_vtype({prior.cfg.vill, {(XLEN-9){1'b0}}, prior.cfg.vtype}),
      .current_vl(XLEN'(prior.cfg.vl)),
      .next_vtype(next_type),
      .next_vl(next_vl),
      .vlmax(vlmax),
      .vill
  );

  always_comb begin
    fast = config_op && known_type && (!keep || prior.known);
    operand.cfg = {vill, next_type[7:0], next_vl[rapt_pkg::VectorVlBits-1:0]};
    operand.dynamic_avl = dynamic_avl && !vill;
    post = prior;
    if (config_op) begin
      post.cfg = operand.cfg;
      post.known = fast && !operand.dynamic_avl;
    end else if (is_vector && insn[6:0] == 7'h07 && insn[27:26] == 0 && insn[24:20] == 16)
      post.known = 1'b0;
  end
endmodule
