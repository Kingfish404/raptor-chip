`include "rapt_sva.svh"

// Independent Vector Load/Store Unit (VLSU) pipeline wrapping rapt_vpu_memory
// with its own dedicated element-to-bank VRF adapter, per-row scoreboard gating,
// and monotonic row-completion reporting for VLSU <-> VALU chaining.
module rapt_vpu_vlsu #(
    parameter int XLEN = 64,
    parameter int VLEN = 128,
    parameter int ELEN = 64,
    parameter int MemBits = 64,
    parameter int SizeBits = MemBits == 128 ? 3 : 2,
    parameter int TagBits = 10,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter bit MisalignedMemory = 0,
    parameter bit EnableChaining = 1,
    parameter bit SegTranspose = 1,
    parameter int AddrBits = $clog2(32 * VLEN / 8),
    parameter int IndexBits = $clog2(VLEN) + 1,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
) (
    input  logic                              clock,
    input  logic                              reset,
    // Command launch from VIQ
    input  logic                              cmd_valid,
    output logic                              cmd_ready,
    input  logic [31:0]                       cmd_insn,
    input  logic [TagBits-1:0]                cmd_tag,
    input  logic [XLEN-1:0]                   cmd_base,
    input  logic [XLEN-1:0]                   cmd_stride,
    input  logic [XLEN-1:0]                   cmd_vtype,
    input  logic [XLEN-1:0]                   cmd_vl,
    input  logic [$clog2(VLEN)-1:0]           cmd_vstart,
    // Completion handshake
    output logic                              done_valid,
    input  logic                              done_ready,
    output logic [TagBits-1:0]                done_tag,
    output logic                              done_trap,
    output logic                              done_update,
    output logic                              done_fof,
    output logic [XLEN-1:0]                   done_cause,
    output logic [XLEN-1:0]                   done_tval,
    output logic [XLEN-1:0]                   done_vl,
    output logic [$clog2(VLEN)-1:0]           done_vstart,
    output logic                              busy,
    // Scoreboard per-row hazard check & row-progress reporting
    output logic [4:0]                        sb_rd_reg,
    output logic [4:0]                        sb_wr_reg,
    input  logic                              sb_rd_blocked,
    input  logic                              sb_wr_blocked,
    output logic [31:0]                       row_wr_done_mask,
    output logic [31:0]                       row_rd_done_mask,
    // Bank-level VRF port (to rapt_vpu_vrf_arb)
    output logic [Banks-1:0]                  vrf_rd_valid,
    input  logic [Banks-1:0]                  vrf_rd_ready,
    output logic [Banks-1:0][RowBits-1:0]     vrf_rd_row,
    input  logic [Banks-1:0]                  vrf_rsp_valid,
    output logic [Banks-1:0]                  vrf_rsp_ready,
    input  logic [Banks-1:0][BankBits-1:0]    vrf_rsp_rdata,
    output logic [Banks-1:0]                  vrf_wr_valid,
    input  logic [Banks-1:0]                  vrf_wr_ready,
    output logic [Banks-1:0][RowBits-1:0]     vrf_wr_row,
    output logic [Banks-1:0][BankBits-1:0]    vrf_wr_wdata,
    output logic [Banks-1:0][BankBits/8-1:0]  vrf_wr_be,
    input  logic                              vrf_wr_skid_busy,
    // External memory / VM bridge port
    output logic                              mem_valid,
    input  logic                              mem_ready,
    output logic                              mem_write,
    output logic                              mem_probe,
    output logic                              mem_pair_more,
    output logic [XLEN-1:0]                   mem_addr,
    output logic [SizeBits-1:0]                        mem_size,
    output logic [MemBits-1:0]                       mem_wdata,
    output logic [TagBits-1:0]                mem_tag,
    output logic [IndexBits-1:0]              mem_index,
    output logic [2:0]                        mem_field,
    input  logic                              mem_rsp_valid,
    output logic                              mem_rsp_ready,
    input  logic [TagBits-1:0]                mem_rsp_tag,
    input  logic [IndexBits-1:0]              mem_rsp_index,
    input  logic [2:0]                        mem_rsp_field,
    input  logic                              mem_rsp_probe,
    input  logic [MemBits-1:0]                       mem_rdata,
    input  logic                              mem_retry,
    input  logic                              mem_fault,
    input  logic                              mem_non_idempotent,
    input  logic [XLEN-1:0]                   mem_cause,
    input  logic [XLEN-1:0]                   mem_tval,
    output logic                              mem_response_dropped
);
  localparam int RegByteBits = $clog2(VLEN / 8);

  logic [TagBits-1:0] tag_q;
  logic               active_q;
  logic m_cmd_ready, m_done_valid;
  logic m_vr_valid, m_vr_ready, m_vr_write, m_vr_rsp_valid, m_vr_rsp_ready;
  logic [AddrBits-1:0] m_vr_addr;
  logic [SizeBits-1:0] m_vr_size;
  logic [MemBits-1:0] m_vr_wdata, m_vr_rdata;
  logic [7:0] m_vr_byte_enable;

  logic elem_req_valid, elem_req_ready;
  /* verilator lint_off UNUSEDSIGNAL */
  logic elem_idle;
  // Row events are consumed only in configurations with chaining.
  logic m_vr_wr_last;
  logic [31:0] m_store_row_done;
  /* verilator lint_on UNUSEDSIGNAL */
  logic m_vr_read_valid;
  logic [Banks-1:0] bank_select, bank_ready, bank_write;
  logic [Banks-1:0][RowBits-1:0] bank_row;
  logic [Banks-1:0][BankBits-1:0] bank_wdata;
  logic [Banks-1:0][BankBits/8-1:0] bank_be;

  assign cmd_ready = !active_q && m_cmd_ready;
  assign busy = active_q;
  assign done_tag = tag_q;
  assign done_valid = active_q && m_done_valid && !vrf_wr_skid_busy;

  // Scoreboard per-row hazard check on the current VRF element request.
  wire [4:0] vr_reg = m_vr_addr[RegByteBits+:5];
  assign sb_rd_reg = vr_reg;
  assign sb_wr_reg = vr_reg;
  wire sb_blocked = m_vr_write ? sb_wr_blocked : sb_rd_blocked;
  assign elem_req_valid = m_vr_valid && !sb_blocked;
  assign m_vr_ready = elem_req_ready && !sb_blocked;

  rapt_vpu_memory #(
      .MemBits(MemBits),
      .XLEN(XLEN),
      .VLEN(VLEN),
      .ELEN(ELEN),
      .MisalignedMemory(MisalignedMemory),
      .SegTranspose(SegTranspose),
      .TagBits(TagBits),
      .AddrBits(AddrBits),
      .IndexBits(IndexBits)
  ) u_memory (
      .clock(clock),
      .reset(reset),
      .cmd_valid(cmd_valid && cmd_ready),
      .cmd_ready(m_cmd_ready),
      .cmd_insn(cmd_insn),
      .cmd_tag(cmd_tag),
      .cmd_base(cmd_base),
      .cmd_stride(cmd_stride),
      .cmd_vtype(cmd_vtype),
      .cmd_vl(cmd_vl),
      .cmd_vstart(cmd_vstart),
      .done_valid(m_done_valid),
      .done_ready(done_ready && !vrf_wr_skid_busy),
      .done_trap(done_trap),
      .done_update(done_update),
      .done_fof(done_fof),
      .done_cause(done_cause),
      .done_tval(done_tval),
      .done_vl(done_vl),
      .done_vstart(done_vstart),
      .vr_valid(m_vr_valid),
      .vr_read_valid(m_vr_read_valid),
      .vr_ready(m_vr_ready),
      .vr_write(m_vr_write),
      .vr_addr(m_vr_addr),
      .vr_size(m_vr_size),
      .vr_wdata(m_vr_wdata),
      .vr_byte_enable(m_vr_byte_enable),
      .vr_wr_last(m_vr_wr_last),
      .store_row_done(m_store_row_done),
      .vr_rsp_valid(m_vr_rsp_valid),
      .vr_rsp_ready(m_vr_rsp_ready),
      .vr_rdata(m_vr_rdata),
      .mem_valid(mem_valid),
      .mem_ready(mem_ready),
      .mem_write(mem_write),
      .mem_probe(mem_probe),
      .mem_pair_more(mem_pair_more),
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
      .mem_retry(mem_retry),
      .mem_fault(mem_fault),
      .mem_non_idempotent(mem_non_idempotent),
      .mem_cause(mem_cause),
      .mem_tval(mem_tval),
      .response_dropped(mem_response_dropped)
  );

  rapt_vpu_element #(
      .PortBits(MemBits),
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .AddrBits(AddrBits),
      .RowBits(RowBits)
  ) u_element (
      .clock(clock),
      .reset(reset),
      .req_valid(elem_req_valid),
      .req_ready(elem_req_ready),
      .idle(elem_idle),
      .req_write(m_vr_write),
      .req_addr(m_vr_addr),
      .req_size(m_vr_size),
      .req_wdata(m_vr_wdata),
      .req_byte_enable(m_vr_byte_enable),
      .rsp_valid(m_vr_rsp_valid),
      .rsp_ready(m_vr_rsp_ready),
      .rsp_rdata(m_vr_rdata),
      .bank_select(bank_select),
      .bank_ready(bank_ready),
      .bank_write(bank_write),
      .bank_row(bank_row),
      .bank_wdata(bank_wdata),
      .bank_be(bank_be),
      .bank_rsp_valid(vrf_rsp_valid),
      .bank_rsp_ready(vrf_rsp_ready),
      .bank_rdata(vrf_rsp_rdata)
  );

  assign vrf_rd_valid = bank_select & {Banks{m_vr_read_valid && !sb_rd_blocked}};
  assign vrf_wr_valid = bank_select & bank_write & {Banks{elem_req_valid}};
  assign vrf_rd_row   = bank_row;
  assign vrf_wr_row   = bank_row;
  assign vrf_wr_wdata = bank_wdata;
  assign vrf_wr_be    = bank_be;
  for (genvar b = 0; b < Banks; b++) begin : g_bank_ready
    assign bank_ready[b] = bank_write[b] ? vrf_wr_ready[b] : vrf_rd_ready[b];
  end

  // Record only the addressed field, never a prefix of register numbers.
  // In dual-pipe mode a write first enters a per-bank skid. All banks
  // ready means every previously buffered write drains on this edge. A new
  // final beat accepted on the same edge belongs to the next drain.
  if (EnableChaining) begin : g_progress
    logic [31:0] final_beats_q;
    wire [31:0] accepted_last = m_vr_valid && m_vr_ready && m_vr_wr_last
        ? (32'd1 << vr_reg) : 32'd0;
    assign row_wr_done_mask = (&vrf_wr_ready) ? final_beats_q : 32'd0;
    assign row_rd_done_mask = m_store_row_done;
    always_ff @(posedge clock) begin
      if (reset || !active_q) final_beats_q <= '0;
      else final_beats_q <= (final_beats_q & ~row_wr_done_mask) | accepted_last;
    end
  end else begin : g_no_progress
    assign row_wr_done_mask = '0;
    assign row_rd_done_mask = '0;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      active_q <= 1'b0;
      tag_q <= '0;
    end else if (cmd_valid && cmd_ready) begin
      active_q <= 1'b1;
      tag_q <= cmd_tag;
    end else if (done_valid && done_ready) begin
      active_q <= 1'b0;
    end
  end
endmodule
