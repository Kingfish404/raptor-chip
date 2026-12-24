`include "rapt.svh"

// Directed functional and cycle-count regression for VPU segment load/store
// transpose (W5-5), integer extension row-SIMD (W4-7a-1), and row-SIMD
// vrgather.vv / vrgatherei16.vv (W4-7a-2).
module tb_vpu_seg_gather;
  import rapt_pkg::*;
  localparam int XLEN = `RAPT_XLEN;
  localparam int MemBits = XLEN == 64 ? 128 : 64;
  localparam int SizeBits = MemBits == 128 ? 3 : 2;
  localparam int VLEN = 128;
  localparam int ELEN = 64;
  localparam int VlenBytes = VLEN / 8;
  localparam int TagBits = 10;
  localparam int AddrBits = $clog2(32 * VLEN / 8);
  localparam int IndexBits = $clog2(VLEN) + 1;
  localparam int MemBytes = 8192;

  bit clock;
  logic reset;
  logic vector_enabled;
  logic cmd_valid, cmd_ready;
  logic [TagBits-1:0] cmd_tag;
  logic [31:0] cmd_insn;
  logic [XLEN-1:0] cmd_rs1, cmd_rs2;
  logic authorize_valid, authorize_ready;
  logic [TagBits-1:0] authorize_tag;
  logic cancelled, kill_blocked, busy, post_commit_busy, authorized;
  logic auth_head_valid, auth_is_memory, response_dropped;
  logic [TagBits-1:0] auth_head_tag;
  logic [4:0] auth_frs1;
  logic [31:0] vreg_wr_busy;
  logic [2:0] viq_count;
  logic [63:0] rsp_metadata;
  logic rsp_valid, rsp_ready;
  logic [TagBits-1:0] rsp_tag;
  logic rsp_trap, rsp_dirty, rsp_fp_dirty, rsp_fp_write;
  logic [XLEN-1:0] rsp_cause, rsp_tval, rsp_result;
  logic [4:0] rsp_rd, rsp_fflags;
  logic [63:0] rsp_fp_result;
  logic [$clog2(VLEN)+9:0] arch_cfg;

  logic mem_valid, mem_ready, mem_write, mem_probe;
  logic [XLEN-1:0] mem_addr;
  logic [SizeBits-1:0] mem_size;
  logic [MemBits-1:0] mem_wdata;
  logic [TagBits-1:0] mem_tag;
  logic [IndexBits-1:0] mem_index;
  logic [2:0] mem_field;
  logic mem_rsp_valid, mem_rsp_ready;
  logic [TagBits-1:0] mem_rsp_tag;
  logic [IndexBits-1:0] mem_rsp_index;
  logic [2:0] mem_rsp_field;
  logic mem_rsp_probe;
  logic [MemBits-1:0] mem_rdata;
  logic mem_fault, mem_non_idempotent;
  logic [XLEN-1:0] mem_cause, mem_tval;
  logic mem_response_dropped;
  logic mem_pend_q, pend_retry_q;

  logic host_valid, host_ready, host_write;
  logic [AddrBits-1:0] host_addr;
  logic [1:0] host_size;
  logic [63:0] host_wdata;
  logic host_rsp_valid, host_rsp_ready;
  logic [63:0] host_rdata;

  rapt_vpu #(
      .FastHandshake(1'b1),
      .FastResponse(1'b1),
      .XLEN(XLEN),
      .MemBits(MemBits),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .TagBits(TagBits),
      .MisalignedMemory(1'b1),
      .Zvbb(1'b1),
      .Zvfhmin(1'b1)
  ) dut (
      .sram_ctrl_i('0),
      .clock(clock),
      .reset(reset),
      .vector_enabled(vector_enabled),
      .retire_cfg_valid(1'b0),
      .retire_cfg('0),
      .arch_cfg(arch_cfg),
      .cmd_valid(cmd_valid),
      .cmd_ready(cmd_ready),
      .cmd_space(),
      .cmd_tag(cmd_tag),
      .cmd_metadata(64'd0),
      .cmd_insn(cmd_insn),
      .cmd_rs1(cmd_rs1),
      .cmd_rs2(cmd_rs2),
      .cmd_frs1(64'd0),
      .cmd_frm(3'd0),
      .cmd_fp_enabled(1'b1),
      .authorize_valid(authorize_valid),
      .authorize_ready(authorize_ready),
      .authorize_tag(authorize_tag),
      .kill_valid(1'b0),
      .kill_tag('0),
      .flush_spec_valid(1'b0),
      .rewind_valid(1'b0),
      .rewind_owner('0),
      .rewind_head('0),
      .authorized(authorized),
      .auth_head_valid(auth_head_valid),
      .auth_head_tag(auth_head_tag),
      .auth_is_memory(auth_is_memory),
      .auth_frs1(auth_frs1),
      .cancelled(cancelled),
      .kill_blocked(kill_blocked),
      .busy(busy),
      .post_commit_busy(post_commit_busy),
      .fixed_pending(),
      .vreg_wr_busy(vreg_wr_busy),
      .viq_count(viq_count),
      .rsp_valid(rsp_valid),
      .rsp_ready(rsp_ready),
      .rsp_tag(rsp_tag),
      .rsp_metadata(rsp_metadata),
      .rsp_trap(rsp_trap),
      .rsp_cause(rsp_cause),
      .rsp_tval(rsp_tval),
      .rsp_rd(rsp_rd),
      .rsp_result(rsp_result),
      .rsp_dirty(rsp_dirty),
      .rsp_fflags(rsp_fflags),
      .rsp_fp_dirty(rsp_fp_dirty),
      .rsp_fp_write(rsp_fp_write),
      .rsp_fp_result(rsp_fp_result),
      .response_dropped(response_dropped),
      .mem_valid(mem_valid),
      .mem_ready(mem_ready),
      .mem_write(mem_write),
      .mem_probe(mem_probe),
      .mem_pair_more(),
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
      .mem_retry(mem_pend_q && pend_retry_q),
      .mem_fault(mem_fault),
      .mem_non_idempotent(mem_non_idempotent),
      .mem_cause(mem_cause),
      .mem_tval(mem_tval),
      .mem_response_dropped(mem_response_dropped),
      .host_valid(host_valid),
      .host_ready(host_ready),
      .host_write(host_write),
      .host_addr(host_addr),
      .host_size(host_size),
      .host_wdata(host_wdata),
      .host_rsp_valid(host_rsp_valid),
      .host_rsp_ready(host_rsp_ready),
      .host_rdata(host_rdata)
  );

  // Byte-addressed memory model with configurable page/range faults and
  // zero-cycle cached probe response (mirroring rapt_backend_vm_bridge).
  byte unsigned ram[0:MemBytes-1];
  bit fault_range_en;
  int unsigned fault_start_addr;
  int unsigned fault_end_addr;
  bit fault_is_page;
  bit nonidem_en;
  int unsigned nonidem_addr;
  int unsigned mem_write_effects;
  int unsigned mem_req_count;
  int unsigned pair_count, data_count;
  bit retry_pairs;
  wire retry_req = retry_pairs && 3'(mem_size) == 4 && !mem_probe;
  int unsigned tag_counter;

  function automatic bit addr_faults(input logic [XLEN-1:0] addr, input logic [SizeBits-1:0] sz);
    int unsigned nbytes;
    int unsigned a;
    nbytes = 1 << sz;
    a = int'(addr);
    if (a + nbytes > MemBytes) return 1'b1;
    if (fault_range_en) begin
      if ((a < fault_end_addr) && ((a + nbytes) > fault_start_addr)) return 1'b1;
    end
    return 1'b0;
  endfunction

  function automatic bit addr_nonidem(input logic [XLEN-1:0] addr, input logic [SizeBits-1:0] sz);
    int unsigned nbytes;
    int unsigned a;
    nbytes = 1 << sz;
    a = int'(addr);
    if (nonidem_en) begin
      if ((a <= nonidem_addr) && ((a + nbytes) > nonidem_addr)) return 1'b1;
    end
    return 1'b0;
  endfunction

  // 1-cycle memory response; probes respond in 0 cycles (like vm_cached_probe)
  // when non-faulting and idempotent, or 1 cycle otherwise.
  logic [TagBits-1:0] pend_tag_q;
  logic [IndexBits-1:0] pend_index_q;
  logic [2:0] pend_field_q;
  logic pend_probe_q, pend_fault_q, pend_nonidem_q;
  logic [MemBits-1:0] pend_rdata_q;
  logic [XLEN-1:0] pend_cause_q, pend_tval_q;

  wire zero_cyc_resp = !reset && !mem_pend_q && mem_valid && mem_probe;
  assign mem_ready = !reset && !mem_pend_q;

  always_comb begin
    if (mem_pend_q) begin
      mem_rsp_valid = 1'b1;
      mem_rsp_tag = pend_tag_q;
      mem_rsp_index = pend_index_q;
      mem_rsp_field = pend_field_q;
      mem_rsp_probe = pend_probe_q;
      mem_rdata = pend_rdata_q;
      mem_fault = pend_fault_q;
      mem_non_idempotent = pend_nonidem_q;
      mem_cause = pend_cause_q;
      mem_tval = pend_tval_q;
    end else if (zero_cyc_resp) begin
      mem_rsp_valid = 1'b1;
      mem_rsp_tag = mem_tag;
      mem_rsp_index = mem_index;
      mem_rsp_field = mem_field;
      mem_rsp_probe = mem_probe;
      mem_rdata = '0;
      mem_fault = addr_faults(mem_addr, mem_size);
      mem_non_idempotent = addr_nonidem(mem_addr, mem_size);
      mem_cause = fault_is_page ? (mem_write ? XLEN'(15) : XLEN'(13))
          : (mem_write ? XLEN'(7) : XLEN'(5));
      mem_tval = mem_addr;
    end else begin
      mem_rsp_valid = 1'b0;
      mem_rsp_tag = '0;
      mem_rsp_index = '0;
      mem_rsp_field = '0;
      mem_rsp_probe = 1'b0;
      mem_rdata = '0;
      mem_fault = 1'b0;
      mem_non_idempotent = 1'b0;
      mem_cause = '0;
      mem_tval = '0;
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      mem_pend_q <= 1'b0;
      pend_tag_q <= '0;
      pend_index_q <= '0;
      pend_field_q <= '0;
      pend_probe_q <= 1'b0;
      pend_fault_q <= 1'b0;
      pend_nonidem_q <= 1'b0;
      pend_rdata_q <= '0;
      pend_cause_q <= '0;
      pend_tval_q <= '0;
      mem_write_effects <= 0;
      mem_req_count <= 0;
      pair_count <= 0;
      data_count <= 0;
      pend_retry_q <= 0;
    end else begin
      if (mem_pend_q && mem_rsp_ready) mem_pend_q <= 1'b0;
      if (mem_valid && mem_ready) begin
        mem_req_count <= mem_req_count + 1;
        if (!zero_cyc_resp) begin
          logic flt, nid;
          logic [MemBits-1:0] rval;
          int unsigned nbytes;
          int unsigned a;
          flt = addr_faults(mem_addr, mem_size);
          nid = addr_nonidem(mem_addr, mem_size);
          nbytes = 1 << mem_size;
          a = int'(mem_addr);
          rval = '0;
          pend_retry_q <= retry_req;
          if (!flt && !mem_probe && !retry_req) begin
            data_count <= data_count + 1;
            if (nbytes == 16) begin
              if (XLEN != 64 || a % 16 != 0) $fatal(1, "Invalid pair at %h", a);
              pair_count <= pair_count + 1;
            end
            if (mem_write) begin
              mem_write_effects <= mem_write_effects + 1;
              for (int b = 0; b < nbytes; b++) begin
                ram[a+b] <= mem_wdata[b*8+:8];
              end
            end else begin
              for (int b = 0; b < nbytes; b++) begin
                rval[b*8+:8] = ram[a+b];
              end
            end
          end
          mem_pend_q <= 1'b1;
          pend_tag_q <= mem_tag;
          pend_index_q <= mem_index;
          pend_field_q <= mem_field;
          pend_probe_q <= mem_probe;
          pend_fault_q <= flt;
          pend_nonidem_q <= nid;
          pend_rdata_q <= rval;
          pend_cause_q <= fault_is_page ? (mem_write ? XLEN'(15) : XLEN'(13))
              : (mem_write ? XLEN'(7) : XLEN'(5));
          pend_tval_q <= mem_addr;
        end
      end
    end
  end

  task automatic tick_one();
    #1;
    clock = 1'b1;
    #1;
    clock = 1'b0;
    #1;
    if (mem_response_dropped) begin
      $error("FAIL: unexpected mem_response_dropped");
      $finish;
    end
  endtask

  task automatic check_cond(input bit ok, input string msg);
    if (!ok) begin
      $error("FAIL: %s", msg);
      $finish;
    end
  endtask

  task automatic vrf_write64(input int regno, input int half, input logic [63:0] val);
    int timeout;
    host_valid = 1'b1;
    host_write = 1'b1;
    host_addr = AddrBits'(regno * VlenBytes + half * 8);
    host_size = 2'd3;
    host_wdata = val;
    host_rsp_ready = 1'b1;
    timeout = 0;
    while (!host_ready) begin
      tick_one();
      timeout++;
      check_cond(timeout < 50, "host_write ready timeout");
    end
    tick_one();
    host_valid = 1'b0;
    timeout = 0;
    while (!host_rsp_valid) begin
      tick_one();
      timeout++;
      check_cond(timeout < 50, "host_write rsp timeout");
    end
    tick_one();
    host_rsp_ready = 1'b0;
  endtask

  task automatic vrf_read64(input int regno, input int half, output logic [63:0] val);
    int timeout;
    host_valid = 1'b1;
    host_write = 1'b0;
    host_addr = AddrBits'(regno * VlenBytes + half * 8);
    host_size = 2'd3;
    host_wdata = 64'd0;
    host_rsp_ready = 1'b0;
    timeout = 0;
    while (!host_ready) begin
      tick_one();
      timeout++;
      check_cond(timeout < 50, "host_read ready timeout");
    end
    tick_one();
    host_valid = 1'b0;
    timeout = 0;
    while (!host_rsp_valid) begin
      tick_one();
      timeout++;
      check_cond(timeout < 50, "host_read rsp timeout");
    end
    val = host_rdata;
    host_rsp_ready = 1'b1;
    tick_one();
    host_rsp_ready = 1'b0;
  endtask

  task automatic vrf_write_reg(input int regno, input logic [127:0] val);
    vrf_write64(regno, 0, val[63:0]);
    vrf_write64(regno, 1, val[127:64]);
  endtask

  task automatic vrf_read_reg(input int regno, output logic [127:0] val);
    logic [63:0] lo, hi;
    vrf_read64(regno, 0, lo);
    vrf_read64(regno, 1, hi);
    val = {hi, lo};
  endtask

  task automatic exec_insn(input logic [31:0] insn, input logic [XLEN-1:0] rs1_val,
                           input logic [XLEN-1:0] rs2_val, output logic trap_o,
                           output logic [XLEN-1:0] cause_o, output logic [XLEN-1:0] tval_o,
                           output logic [XLEN-1:0] res_o, output int cyc_o);
    int cyc;
    tag_counter = tag_counter + 1;
    cmd_tag = TagBits'(tag_counter);
    cmd_insn = insn;
    cmd_rs1 = rs1_val;
    cmd_rs2 = rs2_val;
    cmd_valid = 1'b1;
    authorize_valid = 1'b1;
    authorize_tag = cmd_tag;
    rsp_ready = 1'b1;
    cyc = 0;
    while (!cmd_ready) begin
      tick_one();
      cyc++;
      check_cond(cyc < 500, "cmd_ready timeout");
    end
    tick_one();
    cmd_valid = 1'b0;
    cyc = 1;
    while (!rsp_valid) begin
      tick_one();
      cyc++;
      check_cond(cyc < 4000, $sformatf("rsp_valid timeout insn=%08h", insn));
    end
    trap_o = rsp_trap;
    cause_o = rsp_cause;
    tval_o = rsp_tval;
    res_o = rsp_result;
    cyc_o = cyc;
    tick_one();
    authorize_valid = 1'b0;
    rsp_ready = 1'b0;
  endtask

  // Instruction encoders
  function automatic logic [31:0] enc_vsetvli(input logic [2:0] sew, input logic [2:0] lmul,
                                              input logic [1:0] policy = 2'b00);
    logic [10:0] vtypei;
    vtypei = {3'b000, policy, sew, lmul};
    return {1'b0, vtypei, 5'd1, 3'b111, 5'd1, 7'h57};
  endfunction

  function automatic logic [31:0] enc_csrrw(input logic [11:0] csr, input logic [4:0] rs1,
                                            input logic [4:0] rd);
    return {csr, rs1, 3'b001, rd, 7'h73};
  endfunction

  function automatic logic [31:0] enc_csrrs(input logic [11:0] csr, input logic [4:0] rs1,
                                            input logic [4:0] rd);
    return {csr, rs1, 3'b010, rd, 7'h73};
  endfunction

  function automatic logic [31:0] enc_vseg_unit(input bit is_store, input int nf, input int eew,
                                                input bit vm, input int vd);
    logic [2:0] width_bits;
    case (eew)
      0: width_bits = 3'b000;
      1: width_bits = 3'b101;
      2: width_bits = 3'b110;
      default: width_bits = 3'b111;
    endcase
    return {3'(nf - 1), 1'b0, 2'b00, vm, 5'd0, 5'd1, width_bits, 5'(vd), is_store ? 7'h27 : 7'h07};
  endfunction

  function automatic logic [31:0] enc_vext(input int factor, input bit is_signed, input bit vm,
                                           input int vd, input int vs2);
    logic [4:0] vs1_enc;
    case (factor)
      2: vs1_enc = is_signed ? 5'd7 : 5'd6;
      4: vs1_enc = is_signed ? 5'd5 : 5'd4;
      default: vs1_enc = is_signed ? 5'd3 : 5'd2;
    endcase
    return {6'h12, vm, 5'(vs2), vs1_enc, 3'b010, 5'(vd), 7'h57};
  endfunction

  function automatic logic [31:0] enc_vrgather_vv(input bit is_ei16, input bit vm, input int vd,
                                                  input int vs2, input int vs1);
    return {is_ei16 ? 6'h0e : 6'h0c, vm, 5'(vs2), 5'(vs1), 3'b000, 5'(vd), 7'h57};
  endfunction

  function automatic logic [31:0] enc_opivv(input logic [5:0] funct6, input bit vm, input int vd,
                                            input int vs2, input int vs1);
    return {funct6, vm, 5'(vs2), 5'(vs1), 3'b000, 5'(vd), 7'h57};
  endfunction

  function automatic logic [31:0] enc_opivx(input logic [5:0] funct6, input bit vm, input int vd,
                                            input int vs2);
    return {funct6, vm, 5'(vs2), 5'd1, 3'b100, 5'(vd), 7'h57};
  endfunction

  function automatic logic [31:0] enc_opivi(input logic [5:0] funct6, input bit vm, input int vd,
                                            input int vs2, input logic [4:0] imm5);
    return {funct6, vm, 5'(vs2), imm5, 3'b011, 5'(vd), 7'h57};
  endfunction

  function automatic logic [31:0] enc_opmvv(input logic [5:0] funct6, input bit vm, input int vd,
                                            input int vs2, input int vs1);
    return {funct6, vm, 5'(vs2), 5'(vs1), 3'b010, 5'(vd), 7'h57};
  endfunction

  task automatic set_cfg(input int sew, input int lmul_enc, input int avl,
                         input logic [1:0] policy = 2'b00);
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int cyc;
    exec_insn(enc_vsetvli(3'(sew), 3'(lmul_enc), policy), XLEN'(avl), '0, trap, cause, tval, res,
              cyc);
    check_cond(!trap, $sformatf("vsetvli failed sew=%0d lmul=%0d avl=%0d", sew, lmul_enc, avl));
  endtask

  task automatic set_vstart(input int val);
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int cyc;
    exec_insn(enc_csrrw(12'h008, 5'd1, 5'd0), XLEN'(val), '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "set_vstart failed");
  endtask

  task automatic get_vstart(output int val);
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int cyc;
    exec_insn(enc_csrrs(12'h008, 5'd0, 5'd1), '0, '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "get_vstart failed");
    val = int'(res);
  endtask

  task automatic init_ram_pattern(input int unsigned seed);
    for (int i = 0; i < MemBytes; i++) begin
      ram[i] = byte'(((i * 37) ^ (i >> 3) ^ seed) & 8'hff);
    end
  endtask

  // ---- Test Group 1: vlseg{2,3,4} & vsseg{2,3,4} ----
  task automatic test_segment_case(input bit is_store, input int nf, input int eew,
                                   input int lmul_enc, input int vl, input int base_addr,
                                   input bit vm, input int vstart_val,
                                   input logic [127:0] mask_bits, output int cyc_o);
    int unsigned pair_start, data_start;
    int emul_regs;
    int elem_bytes;
    int vd_base;
    logic [127:0] orig_vrf[0:7];
    logic [127:0] exp_vrf[0:7];
    byte unsigned exp_ram[0:255];
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int vstart_after;

    emul_regs = (lmul_enc == 0) ? 1 : (lmul_enc == 1) ? 2 : (lmul_enc == 2) ? 4 : 1;
    elem_bytes = 1 << eew;
    vd_base = 8;

    fault_range_en = 1'b0;
    nonidem_en = 1'b0;
    init_ram_pattern(32'h13 + nf * 7 + eew * 11 + base_addr);
    vrf_write_reg(0, mask_bits);

    for (int r = 0; r < nf * emul_regs; r++) begin
      logic [127:0] pat;
      for (int b = 0; b < 16; b++) begin
        pat[b*8+:8] = 8'((8'ha0 + r * 17 + b * 3) & 8'hff);
      end
      orig_vrf[r] = pat;
      exp_vrf[r] = pat;
      vrf_write_reg(vd_base + r, pat);
    end

    for (int i = 0; i < 256; i++) begin
      if (base_addr + i < MemBytes) exp_ram[i] = ram[base_addr+i];
      else exp_ram[i] = 8'd0;
    end

    // Compute exact architectural reference
    for (int e = vstart_val; e < vl; e++) begin
      bit active;
      active = vm || mask_bits[e];
      if (active) begin
        for (int f = 0; f < nf; f++) begin
          int reg_off;
          int byte_in_reg;
          reg_off = f * emul_regs + ((e * elem_bytes) >> 4);
          byte_in_reg = (e * elem_bytes) & 15;
          for (int b = 0; b < elem_bytes; b++) begin
            int mem_off;
            mem_off = (e * nf + f) * elem_bytes + b;
            if (is_store) begin
              exp_ram[mem_off] = orig_vrf[reg_off][(byte_in_reg+b)*8+:8];
            end else begin
              exp_vrf[reg_off][(byte_in_reg+b)*8+:8] = ram[base_addr+mem_off];
            end
          end
        end
      end
    end

    set_cfg(eew, lmul_enc, vl);
    if (vstart_val != 0) set_vstart(vstart_val);
    pair_start = pair_count;
    data_start = data_count;
    exec_insn(enc_vseg_unit(is_store, nf, eew, vm, vd_base), XLEN'(base_addr), '0, trap, cause,
              tval, res, cyc_o);
    check_cond(!trap, $sformatf(
               "seg op trapped store=%0d nf=%0d eew=%0d lmul=%0d base=%0h cause=%0d",
               is_store,
               nf,
               eew,
               lmul_enc,
               base_addr,
               cause
               ));
    if (XLEN == 64 && (nf == 2 || nf == 4) && vm && vstart_val == 0 &&
        base_addr == 256 && vl * elem_bytes == 16) begin
      check_cond(pair_count - pair_start == (retry_pairs ? 0 : nf), "wrong number of pairs");
      check_cond(data_count - data_start == (retry_pairs ? 2 * nf : nf), "wrong beat count");
    end
    get_vstart(vstart_after);
    check_cond(vstart_after == 0, "vstart not cleared after seg op");

    if (is_store) begin
      for (int i = 0; i < 256; i++) begin
        if (base_addr + i < MemBytes) begin
          check_cond(ram[base_addr+i] == exp_ram[i], $sformatf(
                     "vsseg%0de%0d lmul=%0d base=%0h off=%0d got=%02h exp=%02h",
                     nf,
                     8 << eew,
                     lmul_enc,
                     base_addr,
                     i,
                     ram[base_addr+i],
                     exp_ram[i]
                     ));
        end
      end
    end else begin
      for (int r = 0; r < nf * emul_regs; r++) begin
        logic [127:0] got;
        vrf_read_reg(vd_base + r, got);
        check_cond(got == exp_vrf[r], $sformatf(
                   "vlseg%0de%0d lmul=%0d base=%0h r=%0d got=%032h exp=%032h",
                   nf,
                   8 << eew,
                   lmul_enc,
                   base_addr,
                   r,
                   got,
                   exp_vrf[r]
                   ));
      end
    end
  endtask

  task automatic test_segment_faults();
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int cyc, vstart_after;
    logic [127:0] got;

    // 1. Cross-page fault on vlseg4e8 (base=0x0FF0, page 1 0x1000..0x1FFF faults)
    init_ram_pattern(32'h55);
    for (int f = 0; f < 4; f++) vrf_write_reg(8 + f, 128'hdeadbeef_cafebabe_11223344_55667788);
    fault_range_en = 1'b1;
    fault_start_addr = 32'h1000;
    fault_end_addr = 32'h2000;
    fault_is_page = 1'b1;
    set_cfg(0, 0, 16);
    exec_insn(enc_vseg_unit(1'b0, 4, 0, 1'b1, 8), XLEN'(32'h0ff0), '0, trap, cause, tval, res, cyc);
    check_cond(trap && cause == XLEN'(13) && tval == XLEN'(32'h1000), $sformatf(
               "vlseg4e8 page fault mismatch trap=%0d cause=%0d tval=%0h", trap, cause, tval));
    get_vstart(vstart_after);
    check_cond(vstart_after == 4, $sformatf("vlseg4e8 page fault vstart=%0d exp=4", vstart_after));
    for (int f = 0; f < 4; f++) begin
      vrf_read_reg(8 + f, got);
      for (int e = 0; e < 4; e++) begin
        check_cond(got[e*8+:8] == ram[32'h0ff0+e*4+f], "vlseg4e8 page fault prefix byte");
      end
      check_cond(got[127:32] == 96'hdeadbeef_cafebabe_11223344, "vlseg4e8 page fault tail intact");
    end

    // Resume after mapping page 1
    fault_range_en = 1'b0;
    exec_insn(enc_vseg_unit(1'b0, 4, 0, 1'b1, 8), XLEN'(32'h0ff0), '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "vlseg4e8 resume trapped");
    get_vstart(vstart_after);
    check_cond(vstart_after == 0, "vlseg4e8 resume vstart");
    for (int f = 0; f < 4; f++) begin
      vrf_read_reg(8 + f, got);
      for (int e = 0; e < 16; e++) begin
        check_cond(got[e*8+:8] == ram[32'h0ff0+e*4+f], "vlseg4e8 resume full byte");
      end
    end

    // 2. Cross-page fault on vsseg4e8 (base=0x0FF0, page 1 faults)
    init_ram_pattern(32'h66);
    for (int f = 0; f < 4; f++) vrf_write_reg(8 + f, {16{8'(8'h30 + f)}});
    fault_range_en = 1'b1;
    fault_start_addr = 32'h1000;
    fault_end_addr = 32'h2000;
    fault_is_page = 1'b1;
    set_cfg(0, 0, 16);
    exec_insn(enc_vseg_unit(1'b1, 4, 0, 1'b1, 8), XLEN'(32'h0ff0), '0, trap, cause, tval, res, cyc);
    check_cond(trap && cause == XLEN'(15) && tval == XLEN'(32'h1000), $sformatf(
               "vsseg4e8 page fault mismatch trap=%0d cause=%0d tval=%0h", trap, cause, tval));
    get_vstart(vstart_after);
    check_cond(vstart_after == 4, $sformatf("vsseg4e8 page fault vstart=%0d exp=4", vstart_after));
    for (int e = 0; e < 4; e++) begin
      for (int f = 0; f < 4; f++) begin
        check_cond(ram[32'h0ff0+e*4+f] == 8'(8'h30 + f), "vsseg4e8 page fault prefix stored");
      end
    end
    set_vstart(0);

    // 3. Mid-page sub-chunk fault (NA4-style) on vlseg4e8 and vsseg4e8
    init_ram_pattern(32'h77);
    for (int f = 0; f < 4; f++) vrf_write_reg(8 + f, 128'h11111111_22222222_33333333_44444444);
    fault_range_en = 1'b1;
    fault_start_addr = 32'h020c;
    fault_end_addr = 32'h0210;
    fault_is_page = 1'b0;
    set_cfg(0, 0, 16);
    exec_insn(enc_vseg_unit(1'b0, 4, 0, 1'b1, 8), XLEN'(32'h0200), '0, trap, cause, tval, res, cyc);
    check_cond(trap && cause == XLEN'(5) && tval == XLEN'(32'h020c), "vlseg4e8 mid-page fault");
    get_vstart(vstart_after);
    check_cond(vstart_after == 3, $sformatf("vlseg4e8 mid-page vstart=%0d exp=3", vstart_after));
    for (int f = 0; f < 4; f++) begin
      vrf_read_reg(8 + f, got);
      for (int e = 0; e < 3; e++) begin
        check_cond(got[e*8+:8] == ram[32'h0200+e*4+f], "vlseg4e8 mid-page prefix");
      end
      check_cond(got[31:24] == 8'h44, "vlseg4e8 mid-page elem3 untouched");
    end

    set_vstart(0);
    init_ram_pattern(32'h88);
    for (int f = 0; f < 4; f++) vrf_write_reg(8 + f, {16{8'(8'h90 + f)}});
    exec_insn(enc_vseg_unit(1'b1, 4, 0, 1'b1, 8), XLEN'(32'h0200), '0, trap, cause, tval, res, cyc);
    check_cond(trap && cause == XLEN'(7) && tval == XLEN'(32'h020c), "vsseg4e8 mid-page fault");
    get_vstart(vstart_after);
    check_cond(vstart_after == 3, $sformatf("vsseg4e8 mid-page vstart=%0d exp=3", vstart_after));
    for (int e = 0; e < 3; e++) begin
      for (int f = 0; f < 4; f++) begin
        check_cond(ram[32'h0200+e*4+f] == 8'(8'h90 + f), "vsseg4e8 mid-page prefix");
      end
    end
    set_vstart(0);

    // 4. Illegal EMUL * nf > 8 (vlseg4e8 with LMUL=4 -> 16 > 8)
    fault_range_en = 1'b0;
    set_cfg(0, 2, 32);
    exec_insn(enc_vseg_unit(1'b0, 4, 0, 1'b1, 8), XLEN'(32'h0100), '0, trap, cause, tval, res, cyc);
    check_cond(trap && cause == XLEN'(2), "vlseg4e8 EMUL*nf>8 must trap illegal");
  endtask

  // ---- Test Group 2: vzext.vf{2,4,8} & vsext.vf{2,4,8} ----
  task automatic test_extend_case(input int factor, input bit is_signed, input int dst_sew,
                                  input int lmul_enc, input int vl, input bit vm, input int vd_base,
                                  input int vs2_base, input int vstart_val,
                                  input logic [127:0] mask_bits, output int cyc_o);
    int dst_regs, src_regs, src_sew, dst_bits, src_bits;
    logic [127:0] src_vrf[0:7];
    logic [127:0] exp_vrf[0:7];
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int vstart_after;

    dst_regs = 1 << lmul_enc;
    src_sew = dst_sew - (factor == 2 ? 1 : factor == 4 ? 2 : 3);
    src_regs = (dst_regs >= factor) ? (dst_regs / factor) : 1;
    dst_bits = 8 << dst_sew;
    src_bits = 8 << src_sew;

    vrf_write_reg(0, mask_bits);
    for (int r = 0; r < dst_regs; r++) begin
      logic [127:0] pat;
      for (int b = 0; b < 16; b++) pat[b*8+:8] = 8'((8'h5a + r * 19 + b * 7) & 8'hff);
      exp_vrf[r] = pat;
      vrf_write_reg(vd_base + r, pat);
    end
    for (int r = 0; r < src_regs; r++) begin
      logic [127:0] spat;
      for (int b = 0; b < 16; b++) begin
        // Mix positive and negative (MSB=1) source values
        spat[b*8+:8] = 8'((b[0] ? 8'h80 : 8'h00) | ((r * 23 + b * 5 + factor) & 8'h7f));
      end
      src_vrf[r] = spat;
      vrf_write_reg(vs2_base + r, spat);
      if (vs2_base + r >= vd_base && vs2_base + r < vd_base + dst_regs) begin
        exp_vrf[vs2_base+r-vd_base] = spat;
      end
    end

    for (int e = vstart_val; e < vl; e++) begin
      if (vm || mask_bits[e]) begin
        int s_reg, s_bit, d_reg, d_bit;
        logic [63:0] raw, ext;
        s_reg = (e * src_bits) / 128;
        s_bit = (e * src_bits) % 128;
        d_reg = (e * dst_bits) / 128;
        d_bit = (e * dst_bits) % 128;
        raw = 64'd0;
        for (int k = 0; k < src_bits; k++) raw[k] = src_vrf[s_reg][s_bit+k];
        ext = raw;
        if (is_signed && raw[src_bits-1]) begin
          for (int k = src_bits; k < dst_bits; k++) ext[k] = 1'b1;
        end
        for (int k = 0; k < dst_bits; k++) exp_vrf[d_reg][d_bit+k] = ext[k];
      end
    end

    set_cfg(dst_sew, lmul_enc, vl);
    if (vstart_val != 0) set_vstart(vstart_val);
    exec_insn(enc_vext(factor, is_signed, vm, vd_base, vs2_base), '0, '0, trap, cause, tval, res,
              cyc_o);
    check_cond(!trap, $sformatf(
               "v%cext.vf%0d e%0d m%0d trapped cause=%0d",
               is_signed ? "s" : "z",
               factor,
               dst_bits,
               dst_regs,
               cause
               ));
    get_vstart(vstart_after);
    check_cond(vstart_after == 0, "vext vstart not cleared");

    for (int r = 0; r < dst_regs; r++) begin
      logic [127:0] got;
      vrf_read_reg(vd_base + r, got);
      check_cond(got == exp_vrf[r], $sformatf(
                 "v%cext.vf%0d e%0d m%0d r=%0d got=%032h exp=%032h",
                 is_signed ? "s" : "z",
                 factor,
                 dst_bits,
                 dst_regs,
                 r,
                 got,
                 exp_vrf[r]
                 ));
    end
  endtask

  // ---- Test Group 3: vrgather.vv & vrgatherei16.vv ----
  task automatic test_gather_case(
      input bit is_ei16, input int sew, input int lmul_enc, input int vl, input bit vm,
      input int vstart_val, input bit self_idx, input logic [127:0] mask_bits, output int cyc_o,
      input bit measure = 1'b0, input logic [1:0] policy = 2'b00);
    int regs, idx_regs, ebits, ibits, vlmax;
    int vd_base, vs2_base, vs1_base;
    logic [127:0] src_vrf[0:7];
    logic [127:0] idx_vrf[0:7];
    logic [127:0] exp_vrf[0:7];
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int vstart_after;

    ebits = 8 << sew;
    ibits = is_ei16 ? 16 : ebits;
    regs = lmul_enc < 4 ? 1 << lmul_enc : 1;
    vlmax = (128 / ebits) * regs;
    if (lmul_enc > 4) vlmax >>= 8 - lmul_enc;
    idx_regs = (vlmax * ibits + 127) / 128;
    check_cond(idx_regs <= 8, "illegal gather EMUL in positive test");

    vd_base = 8;
    vs2_base = 16;
    vs1_base = self_idx ? 16 : 24;

    vrf_write_reg(0, mask_bits);
    for (int r = 0; r < regs; r++) begin
      logic [127:0] dpat, spat;
      for (int b = 0; b < 16; b++) begin
        dpat[b*8+:8] = 8'((8'hc0 + r * 13 + b) & 8'hff);
        spat[b*8+:8] = 8'((8'h10 + r * 29 + b * 3) & 8'hff);
      end
      exp_vrf[r] = dpat;
      src_vrf[r] = spat;
      vrf_write_reg(vd_base + r, dpat);
      vrf_write_reg(vs2_base + r, spat);
    end

    if (self_idx) begin
      // Put a mix of in-range and out-of-range indices inside vs2 itself
      for (int e = 0; e < vlmax; e++) begin
        int r, bo;
        logic [63:0] iv;
        r = (e * ebits) / 128;
        bo = (e * ebits) % 128;
        iv = (e == vlmax - 1) ? 64'(vlmax + 3) : 64'((vlmax - 1 - e) ^ 1);
        for (int k = 0; k < ebits; k++) src_vrf[r][bo+k] = iv[k];
      end
      for (int r = 0; r < regs; r++) begin
        idx_vrf[r] = src_vrf[r];
        vrf_write_reg(vs2_base + r, src_vrf[r]);
      end
    end else begin
      for (int r = 0; r < idx_regs; r++) idx_vrf[r] = 128'd0;
      for (int e = 0; e < vlmax; e++) begin
        int r, bo;
        logic [63:0] iv;
        r = (e * ibits) / 128;
        bo = (e * ibits) % 128;
        // Avoid data-dependent zero shortcuts in the element baseline.
        if (measure) iv = 64'((e * 5 + 1) % vlmax);
        else if (e == 0 && vl < vlmax) iv = 64'(vlmax - 1);  // vl is not the source bound
        else if (e == 0 || e == 3) iv = 64'(vlmax);
        else if (e == vlmax - 1) iv = (64'd1 << (ibits - 1)) | 64'd1;
        else if (sew == 0 && regs == 1) begin
          // RGBA <-> BGRA channel swap within each 4-byte pixel
          case (e & 3)
            0: iv = 64'(e + 2);
            1: iv = 64'(e);
            2: iv = 64'(e - 2);
            default: iv = 64'(e);
          endcase
        end else begin
          iv = 64'((e * 5 + 1) % vlmax);
        end
        for (int k = 0; k < ibits; k++) idx_vrf[r][bo+k] = iv[k];
      end
      for (int r = 0; r < idx_regs; r++) vrf_write_reg(vs1_base + r, idx_vrf[r]);
    end

    for (int e = vstart_val; e < vl; e++) begin
      if (vm || mask_bits[e]) begin
        int ir, ib, dr, db;
        logic [63:0] idx_val, elem_val;
        ir = (e * ibits) / 128;
        ib = (e * ibits) % 128;
        idx_val = 64'd0;
        for (int k = 0; k < ibits; k++) idx_val[k] = idx_vrf[ir][ib+k];
        elem_val = 64'd0;
        if (idx_val < 64'(vlmax)) begin
          int sr, sb;
          sr = (int'(idx_val) * ebits) / 128;
          sb = (int'(idx_val) * ebits) % 128;
          for (int k = 0; k < ebits; k++) elem_val[k] = src_vrf[sr][sb+k];
        end
        dr = (e * ebits) / 128;
        db = (e * ebits) % 128;
        for (int k = 0; k < ebits; k++) exp_vrf[dr][db+k] = elem_val[k];
      end
    end

    set_cfg(sew, lmul_enc, vl, policy);
    check_cond(arch_cfg == {1'b0, policy, 3'(sew), 3'(lmul_enc), 8'(vl)}, "gather vtype/vl");
    if (vstart_val != 0) set_vstart(vstart_val);
    exec_insn(enc_vrgather_vv(is_ei16, vm, vd_base, vs2_base, vs1_base), '0, '0, trap, cause, tval,
              res, cyc_o);
    check_cond(!trap, $sformatf(
               "vrgather ei16=%0d sew=%0d lmul=%0d trapped cause=%0d", is_ei16, sew, lmul_enc, cause
               ));
    get_vstart(vstart_after);
    check_cond(vstart_after == 0, "vrgather vstart not cleared");

    for (int r = 0; r < regs; r++) begin
      logic [127:0] got;
      vrf_read_reg(vd_base + r, got);
      check_cond(got == exp_vrf[r], $sformatf(
                 "ei16=%0d e%0d m%0d vm=%b p=%b vl=%0d start=%0d r=%0d got=%032h exp=%032h",
                 is_ei16,
                 sew,
                 lmul_enc,
                 vm,
                 policy,
                 vl,
                 vstart_val,
                 r,
                 got,
                 exp_vrf[r]
                 ));
    end
  endtask

  task automatic test_illegal_gather(input logic [31:0] insn);
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int cycles;
    exec_insn(insn, '0, '0, trap, cause, tval, res, cycles);
    check_cond(trap && cause == XLEN'(2) && tval == XLEN'(insn), $sformatf(
               "expected illegal gather %08h, cfg=%h", insn, arch_cfg));
  endtask

  task automatic test_gather_matrix(input logic [127:0] mask);
    int cycles, vlmax, cases, traps;
    cases = 0;
    traps = 0;
    for (int sew = 0; sew < 4; sew++) begin
      for (int lm = -3; lm <= 3; lm++) begin
        vlmax = (16 << (lm + 3)) >> (sew + 3);
        for (int ei = 0; ei < 2; ei++) begin
          // ELEN=64 requires SEW <= LMUL*64. At e8,m8 only the ei16
          // instruction is illegal (16 index registers), not vsetvli.
          for (int p = 0; p < 4; p++) begin
            for (int vm = 0; vm < 2; vm++) begin
              if (lm < sew - 3 || (ei == 1 && vlmax > 64)) begin
                set_cfg(sew, lm & 7, vlmax, p[1:0]);
                check_cond(arch_cfg[16] == (lm < sew - 3), "incorrect gather vill");
                test_illegal_gather(enc_vrgather_vv(ei[0], vm[0], 8, 16, 24));
                traps++;
                continue;
              end
              for (int scenario = 0; scenario < 6; scenario++) begin
                int vl, start;
                vl = vlmax;
                start = 0;
                case (scenario)
                  2: vl = vlmax - 1;
                  3: vl = 0;
                  4: start = 1;
                  5: begin
                    vl = vlmax - 1;
                    start = vlmax / 2;
                  end
                  default: ;
                endcase
                test_gather_case(ei[0], sew, lm & 7, vl, vm[0], start, 0, mask, cycles,
                                 scenario == 0, p[1:0]);
                cases++;
                if (scenario == 0 && p == 0 && vm == 1)
                  $display(
                      "GATHER XLEN=%0d ei16=%0d sew=%0d log2_lmul=%0d vl=%0d cycles=%0d",
                      XLEN,
                      ei,
                      8 << sew,
                      lm,
                      vlmax,
                      cycles
                  );
              end
            end
          end
        end
      end
    end
    check_cond(cases == 2064 && traps == 104, "incomplete gather matrix");
    $display("GATHER_MATRIX XLEN=%0d legal=%0d illegal=%0d", XLEN, cases, traps);
  endtask

  // ---- Test Group 4: Pixman/Cairo RGBA32 SRC_OVER 16-pixel loop ----
  // Formula per channel c in {R,G,B,A}:
  //   out_c = min(255, src_c + ((dst_c * (255 - src_a) + 128) >> 8))
  // Exercises vlseg4e8 + vzext.vf2 + vmul/vadd/vnsrl + vsseg4e8!
  task automatic test_pixman_rgba32_over(output int total_cyc);
    int src_base, dst_base, out_base;
    logic trap;
    logic [XLEN-1:0] cause, tval, res;
    int cyc;

    src_base = 32'h0400;
    dst_base = 32'h0480;
    out_base = 32'h0500;
    fault_range_en = 1'b0;
    nonidem_en = 1'b0;

    for (int p = 0; p < 16; p++) begin
      ram[src_base+p*4+0] = byte'((p * 13 + 20) & 8'hff);  // R
      ram[src_base+p*4+1] = byte'((p * 17 + 40) & 8'hff);  // G
      ram[src_base+p*4+2] = byte'((p * 7 + 60) & 8'hff);   // B
      ram[src_base+p*4+3] = byte'((p * 15 + 32) & 8'hff);  // A
      ram[dst_base+p*4+0] = byte'((255 - p * 9) & 8'hff);
      ram[dst_base+p*4+1] = byte'((200 - p * 5) & 8'hff);
      ram[dst_base+p*4+2] = byte'((180 - p * 3) & 8'hff);
      ram[dst_base+p*4+3] = byte'((240 - p * 4) & 8'hff);
      for (int c = 0; c < 4; c++) ram[out_base+p*4+c] = 8'h00;
    end

    total_cyc = 0;
    // 1. Load 16 RGBA pixels of src into v4..v7 and dst into v8..v11
    set_cfg(0, 0, 16);  // e8, m1, vl=16
    exec_insn(enc_vseg_unit(1'b0, 4, 0, 1'b1, 4), XLEN'(src_base), '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "pixman vlseg4e8 src");
    total_cyc += cyc;
    exec_insn(enc_vseg_unit(1'b0, 4, 0, 1'b1, 8), XLEN'(dst_base), '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "pixman vlseg4e8 dst");
    total_cyc += cyc;

    // 2. Widen src_a (v7) -> v12..v13 (e16, m2), compute inv_a = 255 - src_a
    set_cfg(1, 1, 16);  // e16, m2, vl=16
    exec_insn(enc_vext(2, 1'b0, 1'b1, 12, 7), '0, '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "pixman vzext.vf2 src_a");
    total_cyc += cyc;
    // vrsub.vx v12, v12, 255
    exec_insn(enc_opivx(6'h03, 1'b1, 12, 12), XLEN'(255), '0, trap, cause, tval, res, cyc);
    check_cond(!trap, "pixman vrsub.vx inv_a");
    total_cyc += cyc;

    // 3. For each channel c in 0..3:
    //    vzext.vf2 v14, dst[c]  (e16 m2)
    //    vmul.vv   v14, v14, v12
    //    vadd.vx   v14, v14, 128
    //    set e8, m1
    //    vnsrl.wi  v16+c, v14, 8
    //    vsaddu.vv v16+c, v16+c, src[c]
    for (int c = 0; c < 4; c++) begin
      set_cfg(1, 1, 16);
      exec_insn(enc_vext(2, 1'b0, 1'b1, 14, 8 + c), '0, '0, trap, cause, tval, res, cyc);
      check_cond(!trap, "pixman vzext.vf2 dst_c");
      total_cyc += cyc;
      exec_insn(enc_opmvv(6'h25, 1'b1, 14, 14, 12), '0, '0, trap, cause, tval, res, cyc);
      check_cond(!trap, "pixman vmul.vv");
      total_cyc += cyc;
      exec_insn(enc_opivx(6'h00, 1'b1, 14, 14), XLEN'(128), '0, trap, cause, tval, res, cyc);
      check_cond(!trap, "pixman vadd.vx");
      total_cyc += cyc;

      set_cfg(0, 0, 16);
      exec_insn(enc_opivi(6'h2c, 1'b1, 16 + c, 14, 5'd8), '0, '0, trap, cause, tval, res, cyc);
      check_cond(!trap, "pixman vnsrl.wi");
      total_cyc += cyc;
      exec_insn(enc_opivv(6'h20, 1'b1, 16 + c, 16 + c, 4 + c), '0, '0, trap, cause, tval, res, cyc);
      check_cond(!trap, "pixman vsaddu.vv");
      total_cyc += cyc;
    end

    // 4. Store 16 RGBA pixels from v16..v19
    exec_insn(enc_vseg_unit(1'b1, 4, 0, 1'b1, 16), XLEN'(out_base), '0, trap, cause, tval, res,
              cyc);
    check_cond(!trap, "pixman vsseg4e8 out");
    total_cyc += cyc;

    // Verify all 64 output bytes against scalar golden formula
    for (int p = 0; p < 16; p++) begin
      int inv_a;
      inv_a = 255 - int'(ram[src_base+p*4+3]);
      for (int c = 0; c < 4; c++) begin
        int s, d, prod, sum, exp_b;
        s = int'(ram[src_base+p*4+c]);
        d = int'(ram[dst_base+p*4+c]);
        prod = (d * inv_a + 128) >> 8;
        sum = s + prod;
        exp_b = (sum > 255) ? 255 : sum;
        check_cond(int'(ram[out_base+p*4+c]) == exp_b, $sformatf(
                   "pixman p=%0d c=%0d got=%0d exp=%0d", p, c, int'(ram[out_base+p*4+c]), exp_b));
      end
    end
  endtask

  initial begin
    int c_vlseg2e8, c_vlseg2e8_u, c_vlseg3e8, c_vlseg4e8, c_vlseg4e8_u;
    int c_vlseg2e32, c_vlseg4e32, c_vsseg2e8, c_vsseg3e8, c_vsseg4e8, c_vsseg4e32;
    int c_vzext2, c_vsext4, c_vzext8, c_gather_vv, c_gather_ei16, c_pixman;
    int tmp_cyc;
    logic [127:0] mask_pat;

    clock = 1'b0;
    reset = 1'b1;
    vector_enabled = 1'b1;
    cmd_valid = 1'b0;
    cmd_tag = '0;
    cmd_insn = '0;
    cmd_rs1 = '0;
    cmd_rs2 = '0;
    authorize_valid = 1'b0;
    authorize_tag = '0;
    rsp_ready = 1'b0;
    host_valid = 1'b0;
    host_write = 1'b0;
    host_addr = '0;
    host_size = 2'd3;
    host_wdata = 64'd0;
    host_rsp_ready = 1'b0;
    fault_range_en = 1'b0;
    fault_start_addr = 0;
    fault_end_addr = 0;
    fault_is_page = 1'b0;
    nonidem_en = 1'b0;
    nonidem_addr = 0;
    tag_counter = 0;
    mask_pat = 128'h5a3c_96a5_33cc_55aa_0f0f_f0f0_a5a5_5a5a;

    repeat (4) tick_one();
    reset = 1'b0;
    repeat (2) tick_one();

    // 1. Segment loads & stores (aligned, unaligned, e8/e16/e32, nf=2/3/4, m1/m2)
    test_segment_case(1'b0, 2, 0, 0, 16, 32'h0100, 1'b1, 0, mask_pat, c_vlseg2e8);
    test_segment_case(1'b0, 2, 0, 0, 16, 32'h0103, 1'b1, 0, mask_pat, c_vlseg2e8_u);
    test_segment_case(1'b0, 3, 0, 0, 16, 32'h0100, 1'b1, 0, mask_pat, c_vlseg3e8);
    test_segment_case(1'b0, 3, 0, 0, 16, 32'h0105, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 0, 0, 16, 32'h0100, 1'b1, 0, mask_pat, c_vlseg4e8);
    test_segment_case(1'b0, 4, 0, 0, 16, 32'h0101, 1'b1, 0, mask_pat, c_vlseg4e8_u);
    test_segment_case(1'b0, 2, 1, 0, 8, 32'h0100, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 3, 1, 0, 8, 32'h0102, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 1, 0, 8, 32'h0103, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 2, 2, 0, 4, 32'h0100, 1'b1, 0, mask_pat, c_vlseg2e32);
    test_segment_case(1'b0, 3, 2, 0, 4, 32'h0101, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 2, 0, 4, 32'h0100, 1'b1, 0, mask_pat, c_vlseg4e32);
    test_segment_case(1'b0, 4, 2, 0, 4, 32'h0106, 1'b1, 0, mask_pat, tmp_cyc);
    // Stores
    test_segment_case(1'b1, 2, 0, 0, 16, 32'h0100, 1'b1, 0, mask_pat, c_vsseg2e8);
    test_segment_case(1'b1, 2, 0, 0, 16, 32'h0103, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 3, 0, 0, 16, 32'h0100, 1'b1, 0, mask_pat, c_vsseg3e8);
    test_segment_case(1'b1, 3, 0, 0, 16, 32'h0105, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 4, 0, 0, 16, 32'h0100, 1'b1, 0, mask_pat, c_vsseg4e8);
    test_segment_case(1'b1, 4, 0, 0, 16, 32'h0101, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 2, 1, 0, 8, 32'h0101, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 3, 1, 0, 8, 32'h0100, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 4, 2, 0, 4, 32'h0100, 1'b1, 0, mask_pat, c_vsseg4e32);
    test_segment_case(1'b1, 4, 2, 0, 4, 32'h0107, 1'b1, 0, mask_pat, tmp_cyc);
    // LMUL=2, partial vl < VLMAX, masked vm=0, vstart != 0, cross-page safe
    test_segment_case(1'b0, 4, 0, 1, 27, 32'h0100, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 4, 0, 1, 27, 32'h0103, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 2, 1, 1, 13, 32'h0102, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 3, 0, 0, 7, 32'h0101, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 3, 0, 0, 7, 32'h0101, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 0, 0, 10, 32'h0100, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 0, 0, 16, 32'h0100, 1'b0, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 4, 0, 0, 16, 32'h0100, 1'b0, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 0, 0, 16, 32'h0100, 1'b1, 3, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 2, 2, 0, 4, 32'h0100, 1'b1, 1, mask_pat, tmp_cyc);
    test_segment_case(1'b0, 4, 0, 0, 16, 32'h0ff0, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 4, 0, 0, 16, 32'h0ff0, 1'b1, 0, mask_pat, tmp_cyc);
    if (XLEN == 64) begin
      test_segment_case(1'b0, 2, 3, 0, 2, 256, 1'b1, 0, mask_pat, tmp_cyc);
      test_segment_case(1'b1, 2, 3, 0, 2, 256, 1'b1, 0, mask_pat, tmp_cyc);
      test_segment_case(1'b0, 4, 3, 0, 2, 256, 1'b1, 0, mask_pat, tmp_cyc);
      test_segment_case(1'b1, 4, 3, 0, 2, 256, 1'b1, 0, mask_pat, tmp_cyc);
    end
    retry_pairs = 1;
    test_segment_case(1'b0, 4, 0, 0, 16, 256, 1'b1, 0, mask_pat, tmp_cyc);
    test_segment_case(1'b1, 4, 0, 0, 16, 256, 1'b1, 0, mask_pat, tmp_cyc);
    retry_pairs = 0;
    test_segment_faults();

    // 2. vzext.vf{2,4,8} & vsext.vf{2,4,8}
    test_extend_case(2, 1'b0, 1, 1, 16, 1'b1, 8, 16, 0, mask_pat, c_vzext2);
    test_extend_case(2, 1'b1, 1, 1, 16, 1'b1, 8, 16, 0, mask_pat, tmp_cyc);
    test_extend_case(2, 1'b0, 2, 0, 4, 1'b1, 8, 16, 0, mask_pat, tmp_cyc);
    test_extend_case(2, 1'b1, 2, 2, 13, 1'b0, 8, 16, 0, mask_pat, tmp_cyc);
    test_extend_case(2, 1'b0, 3, 1, 4, 1'b1, 8, 16, 0, mask_pat, tmp_cyc);
    test_extend_case(2, 1'b1, 3, 2, 7, 1'b0, 8, 16, 1, mask_pat, tmp_cyc);
    // Legal high-end overlap (vd_end == vs2_end): vd=v8..v9, vs2=v9
    test_extend_case(2, 1'b1, 1, 1, 16, 1'b1, 8, 9, 0, mask_pat, tmp_cyc);
    test_extend_case(4, 1'b1, 2, 2, 16, 1'b1, 8, 16, 0, mask_pat, c_vsext4);
    test_extend_case(4, 1'b0, 2, 1, 7, 1'b0, 8, 16, 0, mask_pat, tmp_cyc);
    test_extend_case(4, 1'b0, 3, 2, 8, 1'b1, 8, 16, 0, mask_pat, tmp_cyc);
    test_extend_case(4, 1'b1, 3, 2, 8, 1'b1, 8, 11, 0, mask_pat,
                     tmp_cyc);  // overlap vd=v8..11, vs2=v11
    test_extend_case(8, 1'b0, 3, 2, 8, 1'b1, 8, 16, 0, mask_pat, c_vzext8);
    test_extend_case(8, 1'b1, 3, 3, 15, 1'b0, 8, 15, 0, mask_pat,
                     tmp_cyc);  // overlap vd=v8..15, vs2=v15

    // 3. vrgather.vv & vrgatherei16.vv
    test_gather_matrix(mask_pat);
    test_gather_case(1'b0, 0, 0, 16, 1'b1, 0, 1'b0, mask_pat, c_gather_vv);
    test_gather_case(1'b0, 0, 0, 11, 1'b0, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 0, 0, 16, 1'b1, 3, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 0, 0, 16, 1'b1, 0, 1'b1, mask_pat, tmp_cyc);  // vs2 == vs1
    test_gather_case(1'b0, 0, 7, 8, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);  // mf2 VLMAX=8
    test_gather_case(1'b0, 1, 0, 8, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 1, 0, 6, 1'b0, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 2, 0, 4, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 3, 0, 2, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 0, 1, 29, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b0, 2, 1, 7, 1'b0, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b1, 0, 0, 16, 1'b1, 0, 1'b0, mask_pat, c_gather_ei16);
    test_gather_case(1'b1, 0, 0, 7, 1'b0, 0, 1'b0, mask_pat, tmp_cyc);  // e8 m1 vl<=8
    test_gather_case(1'b1, 0, 0, 13, 1'b0, 2, 1'b0, mask_pat, tmp_cyc);  // e8 m1 masked vstart
    test_gather_case(1'b1, 1, 0, 8, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b1, 2, 0, 4, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b1, 0, 1, 25, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    // Only the low half of the final index pair is live after prefetch.
    test_gather_case(1'b1, 0, 2, 17, 1'b1, 0, 1'b0, mask_pat, tmp_cyc);
    test_gather_case(1'b1, 0, 2, 40, 1'b0, 19, 1'b0, mask_pat, tmp_cyc);
    // vs1 and vs2 may share a group at equal EEW. With a different EEW,
    // even partial overlap is reserved. The predicate has EEW=1.
    test_gather_case(1'b1, 1, 2, 32, 1'b1, 0, 1'b1, mask_pat, tmp_cyc);
    set_cfg(0, 2, 64);
    test_illegal_gather(enc_vrgather_vv(1'b1, 1'b1, 8, 20, 16));
    test_illegal_gather(enc_vrgather_vv(1'b1, 1'b0, 8, 16, 0));
    test_illegal_gather(enc_vrgather_vv(1'b0, 1'b0, 8, 0, 24));

    // 4. Pixman/Cairo RGBA32 SRC_OVER kernel
    test_pixman_rgba32_over(c_pixman);

    $display(
        "CYCLES XLEN=%0d vlseg2e8=%0d vlseg2e8_u=%0d vlseg3e8=%0d vlseg4e8=%0d vlseg4e8_u=%0d vlseg2e32=%0d vlseg4e32=%0d",
        XLEN, c_vlseg2e8, c_vlseg2e8_u, c_vlseg3e8, c_vlseg4e8, c_vlseg4e8_u, c_vlseg2e32,
        c_vlseg4e32);
    $display(
        "CYCLES XLEN=%0d vsseg2e8=%0d vsseg3e8=%0d vsseg4e8=%0d vsseg4e32=%0d vzext_vf2=%0d vsext_vf4=%0d vzext_vf8=%0d vrgather_vv=%0d vrgatherei16_vv=%0d pixman_rgba32=%0d",
        XLEN, c_vsseg2e8, c_vsseg3e8, c_vsseg4e8, c_vsseg4e32, c_vzext2, c_vsext4, c_vzext8,
        c_gather_vv, c_gather_ei16, c_pixman);
    $display("PASS: tb_vpu_seg_gather XLEN=%0d", XLEN);
    $finish;
  end
endmodule
