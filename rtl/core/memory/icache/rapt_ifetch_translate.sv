`include "rapt.svh"
`include "rapt_if.svh"

// Translation adapter for the per-word fetch controller. Every accepted
// request produces one response, even after cancellation. A killed PTW does
// not itself pulse done/fault, so its busy falling is explicitly acknowledged.
// The caller discards the response of a cancelled architectural instruction.
module rapt_ifetch_translate #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit ExternalPmp = 1'b0
) (
    input logic clock,
    reset,
    kill,
    input logic request_valid,
    output logic request_ready,
    input logic [XLEN-1:0] request_vaddr,
    input logic mmu_en,
    pbmte,
    sbe,
    input logic [1:0] priv,
    input logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn,
    input logic sv48,
`ifdef RAPT_H_EXTENSION
    input logic guest_en,
    input logic vs_en,
    input logic [`RAPT_CSR_SATP_PPN_W-1:0] vsatp_ppn,
    input logic vs_sv48,
    input logic g_en,
    input logic [`RAPT_CSR_SATP_PPN_W-1:0] hgatp_ppn,
    input logic g_sv48,
    input logic vs_pbmte,
    input logic g_mxr,
`endif
    pmp_state_if.in pmp_state,
    // The cache may lend its idle checker to this slow-path adapter.
    output logic [XLEN-1:0] pmp_addr_o,
    output logic [3:0] pmp_size_m1_o,
    output logic [1:0] pmp_priv_o,
    output logic pmp_read_o,
    input logic pmp_fault_i,
    pmp_read_fault_i,
    output logic response_valid,
    output logic [XLEN-1:0] response_paddr,
    output logic [1:0] response_pbmt,
    output logic response_fault,
    output logic [XLEN-1:0] response_cause,
`ifdef RAPT_H_EXTENSION
    output logic [XLEN-1:2] response_gpa,
    output logic response_gptw,
`endif
    output logic bus_arvalid,
    output logic [XLEN-1:0] bus_araddr,
    input logic bus_arready,
    bus_rvalid,
    bus_rerror,
    input logic [XLEN-1:0] bus_rdata
);
  typedef enum logic [2:0] {
    IDLE,
    START,
    WALK,
    CHECK,
    DRAIN,
    REPLY
  } state_t;
  state_t state;
  logic [XLEN-1:0] va_q;
  logic [1:0] priv_q;
  logic pbmte_q, sbe_q, sv48_q;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] root_q;
  logic ptw_arvalid, ptw_busy, ptw_done, ptw_fault, ptw_access_fault, ptw_kill;
  logic [XLEN-1:10] ptag;
  rapt_pkg::tlb_flags_t pte;
  logic [1:0] pbmt;
`ifdef RAPT_H_EXTENSION
  logic guest_en_q, vs_en_q, g_en_q, vs_sv48_q, g_sv48_q, vs_pbmte_q, g_mxr_q;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] vsatp_ppn_q, hgatp_ppn_q;
  logic ptw_guest_fault, ptw_fault_ptw;
  logic [XLEN-1:2] ptw_fault_gpa;
  wire [2:0] unused_result_g_perm;
  wire vs_bare_q = guest_en_q && !vs_en_q;
`else
  wire vs_bare_q = 1'b0;
`endif
  wire pmp_fault, pmp_read_fault;
  wire [XLEN-1:12] unused_result_vtag;
  wire [2:0] unused_result_level;
  wire check_target = state == CHECK;
  logic pte_access_fault, target_access_fault;

  assign request_ready = state == IDLE && !kill;
  assign response_valid = state == REPLY;
  assign pte_access_fault = pmp_read_fault || !rapt_pkg::addr_ptw_readable(
      bus_araddr, 4'(XLEN / 8 - 1)
  );
  assign target_access_fault = pmp_fault || !rapt_pkg::addr_executable(response_paddr, 4'd3);
  // Do not derive kill from ptw_arvalid: PTW gates arvalid with kill.
  assign ptw_kill = kill || state == DRAIN
      || (state == WALK && ptw_busy && (pte_access_fault || (bus_rvalid && bus_rerror)));
  assign bus_arvalid = state == WALK && ptw_arvalid && !pte_access_fault && !kill;

  // WALK consumes only the PTE verdict; CHECK consumes only the target
  // verdict. Both use one checker in their original cycles.
  assign pmp_addr_o = check_target ? response_paddr : bus_araddr;
  assign pmp_size_m1_o = check_target ? 4'd3 : 4'(XLEN / 8 - 1);
  // Implicit page-table reads use supervisor privilege even for U fetch.
  assign pmp_priv_o = check_target ? priv_q : `RAPT_PRIV_S;
  assign pmp_read_o = !check_target;
  if (ExternalPmp) begin : g_external_pmp
    assign pmp_fault = pmp_fault_i;
    assign pmp_read_fault = pmp_read_fault_i;
  end else begin : g_local_pmp
    assign pmp_read_fault = pmp_fault;
    rapt_pmp_check #(
        .XLEN(XLEN)
    ) u_pmp (
        .addr(pmp_addr_o),
        .size_m1(pmp_size_m1_o),
        .priv(pmp_priv_o),
        .op_r(pmp_read_o),
        .op_w(1'b0),
        .op_x(!pmp_read_o),
        .state(pmp_state),
        .fault(pmp_fault),
        /* verilator lint_off PINCONNECTEMPTY */
        .fault_lo_o(),
        .fault_read_o(),
        .fault_write_o()
        /* verilator lint_on PINCONNECTEMPTY */
    );
  end

  rapt_ptw #(
      .XLEN(XLEN)
  ) u_ptw (
      .clock(clock),
      .reset(reset),
      .asid('0),
      .sfence_valid(1'b0),
      .sfence_vpn('0),
      .sfence_asid('0),
      .sfence_all_vpn(1'b1),
      .sfence_all_asid(1'b1),
      .flush_pwc(1'b1),
      .req_valid(state == START && !kill),
      .kill(ptw_kill),
      .vaddr(va_q),
      .satp_ppn(root_q),
      .sv48(sv48_q),
      .mmu_en(1'b1),
      .pbmte(pbmte_q),
      .sbe(sbe_q),
      .req_store(1'b0),
`ifdef RAPT_H_EXTENSION
      .guest_en(guest_en_q),
      .vs_en(vs_en_q),
      .vsatp_ppn(vsatp_ppn_q),
      .vs_sv48(vs_sv48_q),
      .g_en(g_en_q),
      .hgatp_ppn(hgatp_ppn_q),
      .g_sv48(g_sv48_q),
      .vs_priv_s(priv_q == `RAPT_PRIV_S),
      .vs_sum(1'b0),
      .vs_mxr(1'b0),
      .vs_pbmte(vs_pbmte_q),
      .g_mxr(g_mxr_q),
      .req_exec(1'b1),
`endif
      .bus_arvalid(ptw_arvalid),
      .bus_araddr(bus_araddr),
      .bus_arready(bus_arready && bus_arvalid),
      .bus_rvalid(bus_rvalid),
      .bus_rdata(bus_rdata),
      .done(ptw_done),
      .fault(ptw_fault),
      .access_fault(ptw_access_fault),
`ifdef RAPT_H_EXTENSION
      .guest_fault(ptw_guest_fault),
      .fault_gpa(ptw_fault_gpa),
      .fault_ptw(ptw_fault_ptw),
      .result_g_perm(unused_result_g_perm),
`endif
      .result_ptag(ptag),
      .result_vtag(unused_result_vtag),
      .result_pte(pte),
      .result_pbmt(pbmt),
      .result_level(unused_result_level),
      .busy(ptw_busy)
  );

  wire walk_bus_fault = ptw_busy && (pte_access_fault || (bus_rvalid && bus_rerror));
  wire fetch_priv_denied = (priv_q == `RAPT_PRIV_U && !pte.user_page)
      || (priv_q == `RAPT_PRIV_S && pte.user_page);
  wire walk_leaf_denied = ptw_done && !vs_bare_q
      && (!pte.execute || !pte.accessed || fetch_priv_denied);

  always_ff @(posedge clock) begin
    if (reset) begin
      state <= IDLE;
      va_q <= '0;
      priv_q <= `RAPT_PRIV_M;
      root_q <= '0;
      pbmte_q <= 0;
      sbe_q <= 0;
      sv48_q <= 0;
      response_paddr <= '0;
      response_pbmt <= 0;
      response_fault <= 0;
      response_cause <= 0;
`ifdef RAPT_H_EXTENSION
      guest_en_q <= 0;
      vs_en_q <= 0;
      g_en_q <= 0;
      vs_sv48_q <= 0;
      g_sv48_q <= 0;
      vs_pbmte_q <= 0;
      g_mxr_q <= 0;
      vsatp_ppn_q <= '0;
      hgatp_ppn_q <= '0;
      response_gpa <= '0;
      response_gptw <= 0;
`endif
    end else begin
      case (state)
        IDLE:
        if (request_valid && request_ready) begin
          va_q <= request_vaddr;
          priv_q <= priv;
          root_q <= satp_ppn;
          pbmte_q <= pbmte;
          sbe_q <= sbe;
          sv48_q <= sv48;
`ifdef RAPT_H_EXTENSION
          guest_en_q <= guest_en;
          vs_en_q <= vs_en;
          vsatp_ppn_q <= vsatp_ppn;
          vs_sv48_q <= vs_sv48;
          g_en_q <= g_en;
          hgatp_ppn_q <= hgatp_ppn;
          g_sv48_q <= g_sv48;
          vs_pbmte_q <= vs_pbmte;
          g_mxr_q <= g_mxr;
          response_gpa <= '0;
          response_gptw <= 0;
`endif
          response_paddr <= rapt_pkg::canonical_paddr(request_vaddr);
          response_pbmt <= 0;
          response_fault <= 0;
          response_cause <= 0;
          state <= mmu_en ? START : CHECK;
        end
        START: state <= kill ? REPLY : WALK;
        WALK: begin
          if (kill || ptw_access_fault || walk_bus_fault) begin
            response_fault <= 1;
            response_cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            state <= DRAIN;
          end else if (ptw_fault || walk_leaf_denied) begin
            response_fault <= 1;
`ifdef RAPT_H_EXTENSION
            if (ptw_fault && ptw_guest_fault) begin
              response_cause <= `RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT;
              response_gpa <= ptw_fault_gpa;
              response_gptw <= ptw_fault_ptw;
            end else begin
              response_cause <= `RAPT_CAUSE_INSTR_PAGE_FAULT;
            end
`else
            response_cause <= `RAPT_CAUSE_INSTR_PAGE_FAULT;
`endif
            state <= REPLY;
          end else if (ptw_done) begin
            response_fault <= !rapt_pkg::tlb_ppn_fits(ptag);
            response_paddr <= XLEN'({ptag, va_q[11:0]});
            response_pbmt <= pbmt;
            state <= CHECK;
          end
        end
        CHECK: begin
          response_fault <= response_fault || target_access_fault;
          response_cause <= (response_fault || target_access_fault)
              ? `RAPT_CAUSE_INSTR_ACC_FAULT : XLEN'(0);
          state <= REPLY;
        end
        DRAIN: if (!ptw_busy) state <= REPLY;
        REPLY: state <= IDLE;
        default: state <= IDLE;
      endcase
    end
  end
endmodule
