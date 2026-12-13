// Elementwise integer execution cluster, sub-engines, host idle port,
// predicate cache, operand unpacker, and element VRF arbiter: slide, scalar
// fixed-point, ALU, mask write, integer mul/div/MAC (+ SIMD lane core), mask
// scan, whole-reg move, integer reduction, memory sequencer, and element adapter.
module rapt_vpu_elem_subsys #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int TagBits = 10,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit CachePredicate = 1,
    parameter bit PackLogic = 1,
    parameter bit Zvbb = 0,
    parameter bit Zvkt = 0,
    parameter bit MisalignedMemory = 0,
    parameter int AddrBits = $clog2(32 * VLEN / 8),
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
) (
    input logic clock,
    input logic reset,
    input logic [TagBits+3:0] elem_owner_in,
    input logic [64+2*XLEN+9:0] elem_cmd_in,
    input logic [20:0] elem_dec_flags,
    input logic [2*XLEN+$clog2(VLEN)+IndexBits+4:0] elem_csr_in,
    input logic [2*IndexBits+328:0] elem_exec_in,
    input logic [79:0] elem_packed_in,
    input logic [6:0] elem_fp_in,
    input logic [AddrBits+3*IndexBits+68:0] fp_elem_links,
    input logic [192:0] md_simd_req,
    input logic [31:0] elem_state_oh,
    input logic [AddrBits+68:0] host_req,
    output logic [66:0] host_rsp,
    output logic [XLEN+TagBits+IndexBits+73:0] mem_req_out,
    input logic mem_ready,
    input logic [2*XLEN+TagBits+IndexBits+70:0] mem_rsp,
    output logic [3*Banks+Banks*RowBits+Banks*BankBits+Banks*(BankBits/8)-1:0] elem_bank_req,
    input logic [2*Banks+Banks*BankBits-1:0] elem_bank_fb,
    output logic elem_ready,
    output logic [31:0] elem_ctrl_out,
    output logic [136:0] elem_row_links,
    output logic [5*XLEN+2*RowBits+$clog2(VLEN)+463:0] elem_data_out
);
  localparam bit RowPort128 = Banks == 2 && BankBits == 64 && VLEN >= 128;
  localparam bit RowSimd = PackLogic && RowPort128 && (VLEN == 128);

  logic owner_ready, owner_busy, engine_valid, engine_ready;
  logic [TagBits-1:0] tag_q;
  assign {owner_ready, owner_busy, engine_valid, engine_ready, tag_q} = elem_owner_in;

  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] insn;
  logic [31:0] engine_insn;
  logic [XLEN-1:0] rs1, rs2;
  logic [3:0] d_fixed_op;
  logic [5:0] d_alu_op;
  /* verilator lint_on UNUSEDSIGNAL */
  assign {insn, engine_insn, rs1, rs2, d_fixed_op, d_alu_op} = elem_cmd_in;

  wire d_narrow, d_widen, d_fixed, d_fraction, d_carry, d_muldiv, d_mac;
  wire d_mask_result, d_mask_logic, d_mask_prefix, d_iota, d_compress;
  wire d_slide, d_gather, d_gather16, d_src_vector, d_extend, d_element_index;
  wire d_a_signed, d_b_signed, fp_recognized;
  assign {d_narrow, d_widen, d_fixed, d_fraction, d_carry, d_muldiv, d_mac, d_mask_result,
          d_mask_logic, d_mask_prefix, d_iota, d_compress, d_slide, d_gather, d_gather16,
          d_src_vector, d_extend, d_element_index, d_a_signed, d_b_signed,
          fp_recognized} = elem_dec_flags;

  logic vtype_vill;
  logic [1:0] vtype_sew, vxrm;
  logic [XLEN-1:0] sub_vtype, vl;
  logic [$clog2(VLEN)-1:0] vstart;
  logic [IndexBits-1:0] element_vlmax;
  assign {vtype_vill, vtype_sew, sub_vtype, vl, vstart, vxrm, element_vlmax} = elem_csr_in;

  logic [1:0] sew_q, a_size_q, d_size_q;
  logic [IndexBits-1:0] index_q, iota_count_q;
  logic [63:0] a_q, b_q, old_q, md_result_q, fp_result_q;
  logic mask_q, prefix_seen_q, packed_q;
  assign {sew_q, a_size_q, d_size_q, index_q, iota_count_q, a_q, b_q, old_q, md_result_q,
          fp_result_q, mask_q, prefix_seen_q, packed_q} = elem_exec_in;

  logic [7:0] packed_mask_data, packed_byte_enable;
  logic [63:0] packed_result;
  assign {packed_mask_data, packed_result, packed_byte_enable} = elem_packed_in;

  logic [2:0] fp_wb_count_q;
  logic fp_pipe_op, selected_fp_valid, ft_recognized, fr_active;
  assign {fp_wb_count_q, fp_pipe_op, selected_fp_valid, ft_recognized, fr_active} = elem_fp_in;

  logic fr_vr_valid, fr_vr_write, fr_vr_rsp_ready;
  logic [AddrBits-1:0] fr_vr_addr;
  logic [1:0] fr_vr_size;
  logic [63:0] fr_vr_wdata;
  logic [IndexBits-1:0] fp_wb_addr_idx_q, ft_source_index, ft_destination_index;
  assign {fr_vr_valid, fr_vr_write, fr_vr_rsp_ready, fr_vr_addr, fr_vr_size, fr_vr_wdata,
          fp_wb_addr_idx_q, ft_source_index, ft_destination_index} = fp_elem_links;

  logic md_simd_valid;
  logic [63:0] md_simd_a, md_simd_b, md_simd_addend;
  assign {md_simd_valid, md_simd_a, md_simd_b, md_simd_addend} = md_simd_req;

  wire in_idle, in_next_elem, in_mask_req, in_mask_rsp;
  wire in_a_req, in_a_rsp, in_b_req, in_b_rsp;
  wire in_old_req, in_old_rsp, in_fill_word, in_write_req, in_write_rsp;
  wire in_scalar_req, in_scalar_rsp, in_ft_req, in_ft_rsp, in_fp_pipe_wb;
  wire in_muldiv_start, in_muldiv_run, in_mask_write_start, in_mask_write_run;
  wire in_scan_start, in_scan_run, in_move_start, in_move_run;
  wire in_reduce_start, in_reduce_run, in_memory_start, in_memory_run;
  wire decode_memory_start, idle_memory_start;
  assign {idle_memory_start, decode_memory_start, in_memory_run, in_memory_start, in_reduce_run,
          in_reduce_start, in_move_run, in_move_start, in_scan_run, in_scan_start,
          in_mask_write_run, in_mask_write_start, in_muldiv_run, in_muldiv_start, in_fp_pipe_wb,
          in_ft_rsp, in_ft_req, in_scalar_rsp, in_scalar_req, in_write_rsp, in_write_req,
          in_fill_word, in_old_rsp, in_old_req, in_b_rsp, in_b_req, in_a_rsp, in_a_req,
          in_mask_rsp, in_mask_req, in_next_elem, in_idle} = elem_state_oh;

  logic host_valid, host_write, host_rsp_ready;
  logic [AddrBits-1:0] host_addr;
  logic [1:0] host_size;
  logic [63:0] host_wdata;
  assign {host_valid, host_write, host_addr, host_size, host_wdata, host_rsp_ready} = host_req;

  logic mem_rsp_valid, mem_rsp_probe, mem_fault, mem_non_idempotent;
  logic [TagBits-1:0] mem_rsp_tag;
  logic [IndexBits-1:0] mem_rsp_index;
  logic [2:0] mem_rsp_field;
  logic [63:0] mem_rdata;
  logic [XLEN-1:0] mem_cause, mem_tval;
  assign {mem_rsp_valid, mem_rsp_tag, mem_rsp_index, mem_rsp_field, mem_rsp_probe, mem_rdata,
          mem_fault, mem_non_idempotent, mem_cause, mem_tval} = mem_rsp;

  logic [Banks-1:0] bank_ready, bank_rsp_valid;
  logic [Banks-1:0][BankBits-1:0] bank_rdata;
  assign {bank_ready, bank_rsp_valid, bank_rdata} = elem_bank_fb;

  logic host_ready, host_pending, host_rsp_valid;
  logic [63:0] host_rdata;
  logic mem_valid, mem_write, mem_probe, mem_rsp_ready, mem_response_dropped;
  logic [XLEN-1:0] mem_addr;
  logic [1:0] mem_size;
  logic [63:0] mem_wdata;
  logic [TagBits-1:0] mem_tag;
  logic [IndexBits-1:0] mem_index;
  logic [2:0] mem_field;
  logic [Banks-1:0] bank_valid, bank_write, bank_rsp_ready;
  logic [Banks-1:0][RowBits-1:0] bank_row;
  logic [Banks-1:0][BankBits-1:0] bank_wdata;
  logic [Banks-1:0][BankBits/8-1:0] bank_be;
  logic elem_valid, elem_idle, elem_write, elem_rsp_valid, elem_rsp_ready;
  logic [AddrBits-1:0] elem_addr;
  logic [1:0] elem_size;
  logic [63:0] elem_wdata, elem_rdata;
  logic slide_write, slide_read, slide_scalar;
  logic [IndexBits-1:0] slide_index;
  logic [63:0] fixed_result, alu_result;
  logic fixed_saturated;
  logic [127:0] md_full_product;
  logic md_ready, md_valid, md_simd_rsp_valid;
  logic [63:0] md_a, md_result, md_addend, md_simd_result;
  logic [7:0] md_simd_saturated;
  logic prefix_value;
  logic mw_ready, mw_done, mw_vr_valid, mw_vr_write, mw_vr_rsp_ready;
  logic [AddrBits-1:0] mw_vr_addr;
  logic [7:0] mw_vr_wdata;
  logic s_ready, s_done, s_trap, s_vr_valid, s_vr_rsp_ready;
  logic [AddrBits-1:0] s_vr_addr;
  logic [XLEN-1:0] s_value;
  logic c_row_access, c_row_write, c_row_rd_valid;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [AddrBits-1:0] c_row_rd_addr;
  /* verilator lint_on UNUSEDSIGNAL */
  logic c_ready, c_done, c_trap, c_vr_valid, c_vr_write, c_vr_rsp_ready;
  logic [AddrBits-1:0] c_vr_addr;
  logic [1:0] c_vr_size;
  logic [63:0] c_vr_wdata;
  logic [RowBits-1:0] c_copy_row, c_copy_rd_row;
  logic r_ready, r_done, r_trap, r_vr_valid, r_vr_write, r_vr_rsp_ready;
  logic [AddrBits-1:0] r_vr_addr;
  logic [1:0] r_vr_size;
  logic [63:0] r_vr_wdata;
  logic m_ready, m_done, m_trap, m_update, m_fof;
  logic m_vr_valid, m_vr_write, m_vr_rsp_ready;
  logic [AddrBits-1:0] m_vr_addr;
  logic [1:0] m_vr_size;
  logic [63:0] m_vr_wdata;
  logic [7:0] m_vr_byte_enable;
  logic [XLEN-1:0] m_cause, m_tval, m_vl;
  logic [$clog2(VLEN)-1:0] m_vstart;
  logic mask_cache_hit, mask_cache_bit, mask_event, mask_value;
  logic [7:0] live_mask_byte, cached_predicate;

  function automatic logic [63:0] resize_operand(input logic [63:0] value, input logic [1:0] size,
                                                 input logic sign_extend);
    case (size)
      2'd0: return {{56{sign_extend && value[7]}}, value[7:0]};
      2'd1: return {{48{sign_extend && value[15]}}, value[15:0]};
      2'd2: return {{32{sign_extend && value[31]}}, value[31:0]};
      default: return value;
    endcase
  endfunction

  wire elem_bit = elem_rdata[{3'b0, index_q[2:0]}];
  wire [63:0] a_input = packed_q ? elem_rdata
      : (d_mask_logic || d_iota) ? {63'b0, elem_bit}
      : resize_operand(elem_rdata, a_size_q, d_a_signed);
  wire [1:0] b_size = d_gather16 ? 2'd1 : vtype_sew;
  wire [63:0] gather_index = d_src_vector ? b_q : insn[14:12] == 3
      ? 64'(insn[19:15]) : 64'(rs1);
  wire [63:0] b_input = packed_q ? elem_rdata
      : d_mask_logic ? {63'b0, elem_bit}
      : resize_operand(elem_rdata, b_size, d_b_signed);
  logic [63:0] scalar_b;
  always_comb begin
    // RV32 scalar operands sign-extend when a vector element is wider.
    scalar_b = 64'($signed(rs1));
    if (insn[14:12] == 3'b011) begin
      scalar_b = 64'($signed(insn[19:15]));
      if (Zvbb && d_alu_op == 6'h14) scalar_b = 64'({insn[26], insn[19:15]});
      else if (d_alu_op == 6'h25 || insn[31:26] == 6'h28
          || insn[31:26] == 6'h29 || d_narrow || (d_fixed && d_fixed_op >= 8))
        scalar_b = 64'(insn[19:15]);
    end
  end
  wire [63:0] b_init = d_widen ? resize_operand(scalar_b, vtype_sew, d_b_signed) : scalar_b;
  wire [XLEN-1:0] scalar_rd_val = XLEN'(resize_operand(elem_rdata, sew_q, 1'b1));

  rapt_vpu_slide #(
      .XLEN(XLEN),
      .VLEN(VLEN)
  ) u_slide (
      .up(!insn[26]),
      .single(insn[14:12] == 6),
      .mask_active(1'b1),
      .index(index_q),
      .vl(IndexBits'(vl)),
      .vlmax(element_vlmax),
      .vstart(IndexBits'(vstart)),
      .offset(insn[14:12] == 3 ? XLEN'(insn[19:15]) : rs1),
      .write_element(slide_write),
      .read_source(slide_read),
      .scalar_select(slide_scalar),
      .source_index(slide_index)
  );
  if (!RowSimd) begin : g_scalar_fixed
    logic [127:0] fixed_product_q;
    always_ff @(posedge clock) begin
      if (in_muldiv_run && md_valid && d_fraction) fixed_product_q <= md_full_product;
    end
    rapt_vpu_fixed u_fixed (
        .op(d_fixed_op),
        .sew(d_size_q),
        .vxrm(vxrm),
        .a(a_q),
        .b(b_q),
        .product(fixed_product_q),
        .result(fixed_result),
        .saturated(fixed_saturated)
    );
  end else begin : g_no_scalar_fixed
    assign fixed_result = '0;
    assign fixed_saturated = 1'b0;
    wire unused_product = ^md_full_product;
  end
  rapt_vpu_alu #(
      .Zvbb(Zvbb)
  ) u_alu (
      .funct6(d_alu_op),
      .sew(d_narrow ? a_size_q : d_size_q),
      .a(a_q),
      .b(b_q),
      .mask_bit(d_carry && insn[25] ? 1'b0 : mask_q),
      .mask_logic(d_mask_logic),
      .result(alu_result)
  );

  assign prefix_value = !prefix_seen_q && (insn[16:15] == 3
      || (insn[16:15] == 2 ? a_q[0] : !a_q[0]));
  rapt_vpu_mask_write #(
      .AddrBits(AddrBits)
  ) u_mask_write (
      .clock(clock),
      .reset(reset),
      .req_valid(in_mask_write_start),
      .req_ready(mw_ready),
      .req_addr(AddrBits'(int'(insn[11:7]) * (VLEN / 8) + (int'(index_q) >> 3))),
      .req_bit(index_q[2:0]),
      .req_value(fp_recognized ? fp_result_q[0] : d_mask_prefix ? prefix_value : alu_result[0]),
      .done_valid(mw_done),
      .done_ready(in_mask_write_run),
      .vr_valid(mw_vr_valid),
      .vr_ready(elem_ready),
      .vr_write(mw_vr_write),
      .vr_addr(mw_vr_addr),
      .vr_wdata(mw_vr_wdata),
      .vr_rsp_valid(elem_rsp_valid),
      .vr_rsp_ready(mw_vr_rsp_ready),
      .vr_rdata(elem_rdata[7:0])
  );
  assign md_a = d_mac && !d_widen && !insn[28] ? old_q : a_q;
  assign md_addend = (d_widen || insn[28]) ? old_q : a_q;
  rapt_vpu_muldiv_core #(
      .MultiplyEarlyOut(!Zvkt)
  ) u_muldiv (
      .clock(clock),
      .reset(reset),
      .req_valid(in_muldiv_start),
      .req_ready(md_ready),
      .op(d_fraction ? 3'd7 : d_mac || d_widen ? 3'd5 : insn[28:26]),
      .sew(d_size_q),
      .a(md_a),
      .b(b_q),
      .rsp_valid(md_valid),
      .rsp_ready(in_muldiv_run),
      .result(md_result),
      .full_product(md_full_product),
      .simd_valid(md_simd_valid),
      .simd_op(d_widen ? {1'b0, d_a_signed, d_b_signed} : d_mac ? 3'd5 : insn[28:26]),
      .simd_sew(vtype_sew),
      .simd_widen(d_widen),
      .simd_fraction(d_fraction),
      .simd_vxrm(vxrm),
      .simd_saturated(md_simd_saturated),
      .simd_mac(d_mac),
      .simd_sub(!d_widen && insn[27]),
      .simd_a(md_simd_a),
      .simd_b(md_simd_b),
      .simd_addend(md_simd_addend),
      .simd_rsp_valid(md_simd_rsp_valid),
      .simd_result(md_simd_result)
  );

  rapt_vpu_mask_scan #(
      .XLEN(XLEN),
      .VLEN(VLEN)
  ) u_mask_scan (
      .clock(clock),
      .reset(reset),
      .cmd_valid(!RowSimd && in_scan_start),
      .cmd_ready(s_ready),
      .cmd_first(insn[15]),
      .cmd_masked(!insn[25]),
      .cmd_src(insn[24:20]),
      .cmd_vill(vtype_vill),
      .cmd_vl(vl),
      .cmd_vstart(vstart),
      .done_valid(s_done),
      .done_ready(in_scan_run),
      .done_trap(s_trap),
      .done_value(s_value),
      .vr_valid(s_vr_valid),
      .vr_ready(elem_ready),
      .vr_addr(s_vr_addr),
      .vr_rsp_valid(elem_rsp_valid),
      .vr_rsp_ready(s_vr_rsp_ready),
      .vr_rdata(elem_rdata[7:0])
  );
  rapt_vpu_move #(
      .VLEN(VLEN),
      .RowCopy(RowPort128),
      .ELEN(ELEN)
  ) u_move (
      .clock(clock),
      .reset(reset),
      .cmd_valid(in_move_start),
      .cmd_ready(c_ready),
      .cmd_insn(insn),
      .cmd_sew(vtype_sew),
      .cmd_vill(vtype_vill),
      .cmd_vstart(vstart),
      .done_valid(c_done),
      .done_ready(in_move_run),
      .done_trap(c_trap),
      .row_access(c_row_access),
      .row_write(c_row_write),
      .row_rd_valid(c_row_rd_valid),
      .row_rd_addr(c_row_rd_addr),
      .vr_valid(c_vr_valid),
      .vr_ready(elem_ready),
      .vr_write(c_vr_write),
      .vr_addr(c_vr_addr),
      .vr_size(c_vr_size),
      .vr_wdata(c_vr_wdata),
      .vr_rsp_valid(elem_rsp_valid),
      .vr_rsp_ready(c_vr_rsp_ready),
      .vr_rdata(elem_rdata)
  );
  assign c_copy_row = RowBits'(c_vr_addr >> 4);
  assign c_copy_rd_row = RowBits'(c_row_rd_addr >> 4);
  rapt_vpu_reduce #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN)
  ) u_reduce (
      .clock(clock),
      .reset(reset),
      .cmd_valid(in_reduce_start),
      .cmd_ready(r_ready),
      .cmd_insn(insn),
      .cmd_vtype(sub_vtype),
      .cmd_vl(vl),
      .cmd_vstart(vstart),
      .done_valid(r_done),
      .done_ready(in_reduce_run),
      .done_trap(r_trap),
      .vr_valid(r_vr_valid),
      .vr_ready(elem_ready),
      .vr_write(r_vr_write),
      .vr_addr(r_vr_addr),
      .vr_size(r_vr_size),
      .vr_wdata(r_vr_wdata),
      .vr_rsp_valid(elem_rsp_valid),
      .vr_rsp_ready(r_vr_rsp_ready),
      .vr_rdata(elem_rdata)
  );
  rapt_vpu_memory #(
      .XLEN(XLEN),
      .VLEN(VLEN),
      .MisalignedMemory(MisalignedMemory),
      .ELEN(ELEN),
      .TagBits(TagBits)
  ) u_memory (
      .clock(clock),
      .reset(reset),
      .cmd_valid(in_memory_start || decode_memory_start || idle_memory_start),
      .cmd_ready(m_ready),
      .cmd_insn(engine_insn),
      .cmd_tag(tag_q),
      .cmd_base(rs1),
      .cmd_stride(rs2),
      .cmd_vtype(sub_vtype),
      .cmd_vl(vl),
      .cmd_vstart(vstart),
      .done_valid(m_done),
      .done_ready(in_memory_run),
      .done_trap(m_trap),
      .done_update(m_update),
      .done_fof(m_fof),
      .done_cause(m_cause),
      .done_tval(m_tval),
      .done_vl(m_vl),
      .done_vstart(m_vstart),
      .vr_valid(m_vr_valid),
      .vr_ready(elem_ready),
      .vr_write(m_vr_write),
      .vr_addr(m_vr_addr),
      .vr_size(m_vr_size),
      .vr_wdata(m_vr_wdata),
      .vr_byte_enable(m_vr_byte_enable),
      .vr_rsp_valid(elem_rsp_valid),
      .vr_rsp_ready(m_vr_rsp_ready),
      .vr_rdata(elem_rdata),
      .mem_valid(mem_valid),
      .mem_ready(mem_ready),
      .mem_write(mem_write),
      .mem_probe(mem_probe),
      .mem_addr(mem_addr),
      .mem_size(mem_size),
      .mem_wdata(mem_wdata),
      .mem_tag(mem_tag),
      .mem_index(mem_index),
      .mem_field(mem_field),
      .mem_rsp_valid(mem_rsp_valid),
      .mem_rsp_ready(mem_rsp_ready),
      .mem_rsp_tag(mem_rsp_tag),
      .mem_rsp_index(mem_rsp_index),
      .mem_rsp_field(mem_rsp_field),
      .mem_rsp_probe(mem_rsp_probe),
      .mem_rdata(mem_rdata),
      .mem_fault(mem_fault),
      .mem_non_idempotent(mem_non_idempotent),
      .mem_cause(mem_cause),
      .mem_tval(mem_tval),
      .response_dropped(mem_response_dropped)
  );

  // Idle host traffic and the authorized engine share the same element port.
  // An accepted host request excludes commands until its response is consumed.
  // In the idle host slot the element adapter cannot drain a pending response.
  // Check the addressed bank directly, off the execution scheduler's ready path.
  wire host_bank_empty = host_write || !bank_rsp_valid[(int'(host_addr)/(BankBits/8))%Banks];
  assign host_ready = owner_ready && !host_pending && elem_idle && host_bank_empty;
  assign host_rsp_valid = host_pending && elem_rsp_valid;
  assign host_rdata = elem_rdata;
  // Mask-result instructions may write v0. Bypass caching for vd=v0 so the
  // current instruction always observes the architectural predicate there.
  // Compression's selection register cannot overlap vd after geometry checks.
  localparam bit WideMaskFetch = VLEN >= 64;
  wire [2:0] mask_byte_sel = WideMaskFetch ? index_q[5:3] : 3'd0;
  assign live_mask_byte = elem_rdata[mask_byte_sel*8+:8];
  rapt_vpu_predicate_cache #(
      .IndexBits(IndexBits),
      .Enable(CachePredicate),
      .WideWord(WideMaskFetch)
  ) u_predicate_cache (
      .clock(clock),
      .reset(reset),
      .clear(in_idle && engine_valid && engine_ready),
      .index(index_q),
      .fill(in_mask_rsp && elem_rsp_valid && insn[11:7] != 0),
      .fill_data(elem_rdata),
      .hit(mask_cache_hit),
      .byte_value(cached_predicate),
      .bit_value(mask_cache_bit)
  );
  assign mask_event = (in_mask_rsp && elem_rsp_valid)
      || (in_next_elem
          && !(fp_pipe_op && (selected_fp_valid || fp_wb_count_q == 3'd4))
          && XLEN'(index_q) < vl
          && (d_compress || !insn[25]) && insn[11:7] != 0 && mask_cache_hit);
  assign mask_value = in_mask_rsp ? live_mask_byte[index_q[2:0]] : mask_cache_bit;
  always_ff @(posedge clock) begin
    if (reset) host_pending <= 0;
    else begin
      if (host_valid && host_ready) host_pending <= 1;
      if (host_rsp_valid && host_rsp_ready) host_pending <= 0;
    end
  end

  always_comb begin
    elem_valid = 0;
    elem_write = in_write_req || in_fill_word || in_fp_pipe_wb;
    elem_size = d_size_q;
    elem_addr = '0;
    elem_wdata = fp_recognized ? fp_result_q : (d_compress || d_slide || d_gather) ? a_q
        : d_iota ? 64'(iota_count_q) : d_element_index ? 64'(index_q) : d_fixed
        ? fixed_result : d_extend ? a_q : d_muldiv ? md_result_q : alu_result;
    elem_rsp_ready = in_mask_rsp || in_a_rsp || in_b_rsp
        || in_old_rsp || in_fill_word || in_write_rsp || in_scalar_rsp
        || in_ft_rsp || in_next_elem || in_fp_pipe_wb;
    if (in_fp_pipe_wb) begin
      elem_valid = 1;
      elem_addr = AddrBits'(int'(insn[11:7]) * (VLEN / 8)
          + (int'(fp_wb_addr_idx_q) << d_size_q));
    end else if (in_ft_req) begin
      elem_valid = 1;
      elem_write = 0;
      elem_size = sew_q;
      elem_addr = AddrBits'(int'(insn[24:20]) * (VLEN / 8) + (int'(ft_source_index) << sew_q));
    end else if (in_scalar_req) begin
      elem_valid = 1;
      elem_write = insn[14];
      elem_size = sew_q;
      elem_addr = AddrBits'((insn[14] ? int'(insn[11:7]) : int'(insn[24:20])) * (VLEN / 8));
      elem_wdata = 64'($signed(rs1));
    end else if (in_mask_req) begin
      elem_valid = 1;
      elem_size = WideMaskFetch ? 2'd3 : 2'd0;
      elem_addr = AddrBits'((d_compress ? int'(insn[19:15]) * (VLEN / 8) : 0)
          + (WideMaskFetch ? ((int'(index_q) >> 6) << 3) : (int'(index_q) >> 3)));
    end else if (in_a_req) begin
      elem_valid = 1;
      elem_addr = AddrBits'(int'(insn[24:20]) * (VLEN / 8)
          + ((d_mask_logic || d_iota) ? (int'(index_q) >> 3)
              : ((d_gather ? int'(gather_index) : d_slide ? int'(slide_index)
                  : int'(index_q)) << a_size_q)));
      elem_size = packed_q ? 2'd3 : (d_mask_logic || d_iota) ? 0 : a_size_q;
    end else if (in_b_req) begin
      elem_valid = 1;
      elem_addr = AddrBits'(int'(insn[19:15]) * (VLEN / 8)
          + (d_mask_logic ? (int'(index_q) >> 3) : (int'(index_q) << b_size)));
      elem_size = packed_q ? 2'd3 : d_mask_logic ? 0 : b_size;
    end else if (in_old_req || in_fill_word || in_write_req) begin
      elem_valid = 1;
      elem_addr = AddrBits'(int'(insn[11:7]) * (VLEN / 8)
          + ((ft_recognized ? int'(ft_destination_index) : d_compress
              ? int'(iota_count_q) : int'(index_q)) << d_size_q));
      if (packed_q) begin
        elem_size = d_mask_result ? 2'd0 : 2'd3;
        elem_wdata = d_mask_result ? {56'b0, packed_mask_data} : packed_result;
        if (d_mask_result)
          elem_addr = AddrBits'(int'(insn[11:7]) * (VLEN / 8) + (int'(index_q) >> 3));
      end
    end
    if (in_memory_start || in_memory_run) begin
      elem_valid = m_vr_valid;
      elem_write = m_vr_write;
      elem_addr = m_vr_addr;
      elem_size = m_vr_size;
      elem_wdata = m_vr_wdata;
      elem_rsp_ready = m_vr_rsp_ready;
    end
    if (!RowSimd && (in_scan_start || in_scan_run)) begin
      elem_valid = s_vr_valid;
      elem_write = 0;
      elem_size = 0;
      elem_addr = s_vr_addr;
      elem_wdata = 0;
      elem_rsp_ready = s_vr_rsp_ready;
    end
    if (in_move_start || in_move_run) begin
      elem_valid = c_vr_valid;
      elem_write = c_vr_write;
      elem_size = c_vr_size;
      elem_addr = c_vr_addr;
      elem_wdata = c_vr_wdata;
      elem_rsp_ready = c_vr_rsp_ready;
    end
    if (fr_active) begin
      elem_valid = fr_vr_valid;
      elem_write = fr_vr_write;
      elem_size = fr_vr_size;
      elem_addr = fr_vr_addr;
      elem_wdata = fr_vr_wdata;
      elem_rsp_ready = fr_vr_rsp_ready;
    end
    if (in_reduce_start || in_reduce_run) begin
      elem_valid = r_vr_valid;
      elem_write = r_vr_write;
      elem_size = r_vr_size;
      elem_addr = r_vr_addr;
      elem_wdata = r_vr_wdata;
      elem_rsp_ready = r_vr_rsp_ready;
    end
    if (in_mask_write_start || in_mask_write_run) begin
      elem_valid = mw_vr_valid;
      elem_write = mw_vr_write;
      elem_size = 0;
      elem_addr = mw_vr_addr;
      elem_wdata = {56'b0, mw_vr_wdata};
      elem_rsp_ready = mw_vr_rsp_ready;
    end
    if (!owner_busy) begin
      elem_valid = host_valid && !host_pending;
      elem_write = host_write;
      elem_addr = host_addr;
      elem_size = host_size;
      elem_wdata = host_wdata;
      elem_rsp_ready = host_pending && host_rsp_ready;
    end
  end
  wire packed_write = packed_q && !d_mask_result && (in_write_req || in_fill_word);
  rapt_vpu_element #(
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .AddrBits(AddrBits)
  ) u_element (
      .clock(clock),
      .reset(reset),
      .req_valid(elem_valid),
      .req_ready(elem_ready),
      .idle(elem_idle),
      .req_write(elem_write),
      .req_addr(elem_addr),
      .req_size(elem_size),
      .req_wdata(elem_wdata),
      .req_byte_enable(in_memory_run ? m_vr_byte_enable : packed_write ? packed_byte_enable : '1),
      .rsp_valid(elem_rsp_valid),
      .rsp_ready(elem_rsp_ready),
      .rsp_rdata(elem_rdata),
      .bank_valid(bank_valid),
      .bank_ready(bank_ready),
      .bank_write(bank_write),
      .bank_row(bank_row),
      .bank_wdata(bank_wdata),
      .bank_be(bank_be),
      .bank_rsp_valid(bank_rsp_valid),
      .bank_rsp_ready(bank_rsp_ready),
      .bank_rdata(bank_rdata)
  );

  assign host_rsp = {host_ready, host_pending, host_rsp_valid, host_rdata};
  assign mem_req_out = {mem_valid, mem_write, mem_probe, mem_addr, mem_size, mem_wdata, mem_tag,
      mem_index, mem_field, mem_rsp_ready, mem_response_dropped};
  assign elem_bank_req = {bank_valid, bank_write, bank_row, bank_wdata, bank_be, bank_rsp_ready};
  assign elem_ctrl_out = {elem_valid, elem_write, elem_rsp_valid, elem_rsp_ready,
      mask_cache_hit, mask_event, mask_value, fixed_saturated, slide_write, slide_read,
      slide_scalar, md_ready, md_valid, mw_ready, mw_done, s_ready, s_done, s_trap, c_ready,
      c_done, c_trap, c_row_access, c_row_write, c_row_rd_valid, r_ready, r_done, r_trap, m_ready,
      m_done, m_trap, m_update, m_fof};
  assign elem_row_links = {md_simd_rsp_valid, md_simd_result, md_simd_saturated, gather_index};
  assign elem_data_out = {elem_rdata, live_mask_byte, cached_predicate, md_result, md_addend,
      a_input, b_input, scalar_b, b_init, scalar_rd_val, s_value, c_copy_row, c_copy_rd_row,
      m_cause, m_tval, m_vl, m_vstart};
endmodule
