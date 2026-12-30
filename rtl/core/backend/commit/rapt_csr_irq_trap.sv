`include "rapt.svh"
`include "rapt_if.svh"

module rapt_csr_irq_trap #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit HypEn64 = rapt_pkg::HypervisorEnable && (XLEN == 64),
    parameter logic [XLEN-1:0] SscofpmfIrqMask =
        rapt_pkg::SscofpmfEnable ? (XLEN'(1) << `RAPT_CSR_MIE_LCOFIE) : '0,
    parameter logic [XLEN-1:0] VirtIrqMask = HypEn64 ? XLEN'(12'h444) : '0
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input logic clock,
    input logic reset,
    /* verilator lint_on UNUSEDSIGNAL */
    rou_csr_if.in rou_csr,
    input logic [1:0] priv_mode,
    input logic virt_q,
    input logic [XLEN-1:0] mstatus,
    input logic vsstatus_spp,
    input logic vsstatus_sie,
    input logic hstatus_spv,
    input logic [XLEN-1:0] medeleg,
    input logic [XLEN-1:0] mideleg,
    input logic [XLEN-1:0] hedeleg_q,
    input logic [XLEN-1:0] hideleg_q,
    input logic [XLEN-1:0] mie,
    input logic [XLEN-1:0] mip_raw,
    input logic [XLEN-1:0] hvip_q,
    input logic [XLEN-1:0] mtvec,
    input logic [XLEN-1:0] stvec,
    input logic [XLEN-1:0] vstvec_q,
    input logic sstc_en,
    input logic timer_irq_i,
    input logic sw_irq_i,
    input logic m_ext_irq_i,
    input logic s_ext_irq_i,
    input logic stime_irq,
    input logic vstime_irq,
    input logic bus_error_pending,
    output logic trap_enter,
    output logic trap_to_s,
    output logic trap_to_vs,
    output logic [XLEN-1:0] trap_cause,
    output logic [XLEN-1:0] vs_trap_cause,
    output logic [XLEN-1:0] trap_tval,
    output logic [XLEN-1:1] trap_epc_half,
    output logic is_guest_pf,
    output logic is_data_gva_cause,
    output logic is_any_gva_cause,
    output logic d_mprv_guest,
    output logic [XLEN-1:0] mret_mstatus_next,
    output logic [XLEN-1:0] sret_mstatus_next,
    output logic [1:0] priv_next,
    output logic virt_next,
    output logic [XLEN-1:0] tvec,
    output logic timer_int_en,
    output logic sw_int_en,
    output logic ext_int_en,
    output logic bus_error_int,
    output logic [XLEN-1:0] mip_eff,
    output logic wrs_irq_pending,
    output logic s_int_pending,
    output logic [XLEN-1:0] s_int_cause
);
  localparam int MpvBit = XLEN == 64 ? 39 : 0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [63:0] mstatus64 = 64'(mstatus);
  /* verilator lint_on UNUSEDSIGNAL */

  logic smode_medeleg;
  logic smode_mideleg;
  logic smode_handle;
  logic final_is_int;
  logic [5:0] final_code;
  logic [XLEN-1:0] trap_epc;
  assign trap_epc_half = trap_epc[XLEN-1:1];

  assign final_is_int = trap_cause[XLEN-1];
  assign final_code   = trap_cause[5:0];
  // medeleg/hedeleg only apply to synchronous exceptions (cause MSB=0) and
  // mideleg/hideleg only to interrupts (cause MSB=1): both cause spaces share
  // the low index bits, e.g. M-timer (7) versus store/AMO access fault (7).
  // ecall/ebreak causes are resolved first, so they use the same delegation.
  assign smode_medeleg = !final_is_int && (7'(final_code) < 7'(XLEN))
      && medeleg[final_code[$clog2(XLEN)-1:0]];
  assign smode_mideleg = final_is_int && (7'(final_code) < 7'(XLEN))
      && mideleg[final_code[$clog2(XLEN)-1:0]];
  assign smode_handle = (priv_mode == `RAPT_PRIV_S || priv_mode == `RAPT_PRIV_U)
      && (smode_medeleg || smode_mideleg);
  assign trap_to_vs = HypEn64 && virt_q && smode_handle
      && (final_is_int ? hideleg_q[final_code[$clog2(XLEN)-1:0]]
                       : hedeleg_q[final_code[$clog2(XLEN)-1:0]]);
  assign trap_to_s = smode_handle && !trap_to_vs;
  assign vs_trap_cause = (final_is_int
      && (final_code == 6'd2 || final_code == 6'd6 || final_code == 6'd10))
      ? ((XLEN'(1) << (XLEN - 1)) | XLEN'(final_code - 6'd1)) : trap_cause;
  assign is_guest_pf = !final_is_int
      && (final_code == 6'd20 || final_code == 6'd21 || final_code == 6'd23);
  assign is_data_gva_cause = !final_is_int && (
      final_code == 6'd4 || final_code == 6'd5 || final_code == 6'd6 || final_code == 6'd7
      || final_code == 6'd13 || final_code == 6'd15
      || final_code == 6'd21 || final_code == 6'd23);
  assign is_any_gva_cause = is_data_gva_cause || (!final_is_int && (
      final_code == 6'd0 || final_code == 6'd1 || final_code == 6'd3
      || final_code == 6'd12 || final_code == 6'd20));
  assign d_mprv_guest = HypEn64 && (priv_mode == `RAPT_PRIV_M)
      && mstatus[`RAPT_CSR_MSTATUS_MPRV]
      && (mstatus[`RAPT_CSR_MSTATUS_MPP_] != `RAPT_PRIV_M)
      && mstatus64[39];

  always_comb begin
    trap_enter = 1'b0;
    trap_cause = rou_csr.cause;
    trap_tval  = rou_csr.tval;
    trap_epc   = `RAPT_PC_SEXT(XLEN, rou_csr.pc);
    if (rou_csr.ecall) begin
      trap_enter = 1'b1;
      trap_cause = priv_mode == `RAPT_PRIV_M ? `RAPT_CAUSE_ECALL_M
          : priv_mode == `RAPT_PRIV_S
            ? ((HypEn64 && virt_q) ? `RAPT_CAUSE_ECALL_VS : `RAPT_CAUSE_ECALL_S)
            : `RAPT_CAUSE_ECALL_U;
      trap_tval = '0;
    end else if (!rou_csr.mret && !rou_csr.sret) begin
      if (rou_csr.ebreak) begin
        trap_enter = 1'b1;
        trap_cause = `RAPT_CAUSE_BREAKPOINT;
        trap_tval  = trap_epc;
      end else if (rou_csr.trap) begin
        trap_enter = 1'b1;
      end
    end
  end

  always_comb begin
    mret_mstatus_next = mstatus;
    mret_mstatus_next[`RAPT_CSR_MSTATUS_MPP_] = `RAPT_PRIV_U;
    mret_mstatus_next[`RAPT_CSR_MSTATUS_MPIE] = 1'b1;
    mret_mstatus_next[`RAPT_CSR_MSTATUS_MIE_] = mstatus[`RAPT_CSR_MSTATUS_MPIE];
    if (HypEn64) mret_mstatus_next[MpvBit] = 1'b0;
    if (mstatus[`RAPT_CSR_MSTATUS_MPP_] != `RAPT_PRIV_M) begin
      mret_mstatus_next[`RAPT_CSR_MSTATUS_MPRV] = 1'b0;
    end

    sret_mstatus_next = mstatus;
    sret_mstatus_next[`RAPT_CSR_MSTATUS_SPP_] = 1'b0;
    sret_mstatus_next[`RAPT_CSR_MSTATUS_SPIE] = 1'b1;
    sret_mstatus_next[`RAPT_CSR_MSTATUS_SIE_] = mstatus[`RAPT_CSR_MSTATUS_SPIE];
    sret_mstatus_next[`RAPT_CSR_MSTATUS_MPRV] = 1'b0;
  end

  always_comb begin
    priv_next = priv_mode;
    virt_next = virt_q;
    if (rou_csr.debug_resume) begin
      priv_next = rou_csr.resume_prv;
      virt_next = HypEn64 && rou_csr.resume_virt && rou_csr.resume_prv != `RAPT_PRIV_M;
    end else if (rou_csr.valid) begin
      if (trap_enter) begin
        priv_next = (trap_to_vs || trap_to_s) ? `RAPT_PRIV_S : `RAPT_PRIV_M;
        virt_next = trap_to_vs;
      end else if (rou_csr.mret) begin
        priv_next = mstatus[`RAPT_CSR_MSTATUS_MPP_];
        virt_next = HypEn64 && priv_next != `RAPT_PRIV_M && mstatus64[39];
      end else if (rou_csr.sret) begin
        priv_next = ((HypEn64 && virt_q) ? vsstatus_spp : mstatus[`RAPT_CSR_MSTATUS_SPP_])
            ? `RAPT_PRIV_S : `RAPT_PRIV_U;
        virt_next = HypEn64 && (virt_q || hstatus_spv);
      end
    end
  end

  // Trap target PC:
  //   - Exceptions (cause[MSB]=0) always go to BASE (MODE ignored).
  //   - Interrupts in Vectored mode (MODE=01) go to BASE + 4*cause. VS-level
  //     interrupts taken in VS-mode use the VS cause (VSEI/VSSI/VSTI - 1).
  //   - Reserved MODE values coerced to Direct by the tvec write mask.
  // BASE is tvec with [1:0] stripped (4-byte aligned).
  logic [XLEN-1:0] mtvec_base, stvec_base, vstvec_base;
  logic [1:0] mtvec_mode, stvec_mode, vstvec_mode;
  logic [XLEN-1:0] vec_offset, vs_vec_offset;
  assign mtvec_base    = {mtvec[XLEN-1:2], 2'b00};
  assign stvec_base    = {stvec[XLEN-1:2], 2'b00};
  assign vstvec_base   = {vstvec_q[XLEN-1:2], 2'b00};
  assign mtvec_mode    = mtvec[1:0];
  assign stvec_mode    = stvec[1:0];
  assign vstvec_mode   = vstvec_q[1:0];
  assign vec_offset    = {trap_cause[XLEN-3:0], 2'b00};
  assign vs_vec_offset = {vs_trap_cause[XLEN-3:0], 2'b00};
  assign tvec = trap_to_vs
      ? (final_is_int && (vstvec_mode == `RAPT_TVEC_MODE_VECTORED)
          ? (vstvec_base + vs_vec_offset) : vstvec_base)
      : trap_to_s
      ? (final_is_int && (stvec_mode == `RAPT_TVEC_MODE_VECTORED)
          ? (stvec_base + vec_offset) : stvec_base)
      : (final_is_int && (mtvec_mode == `RAPT_TVEC_MODE_VECTORED)
          ? (mtvec_base + vec_offset) : mtvec_base);

  // Interrupt eligibility (RISC-V priv spec 1.12 Sec.3.1.9):
  //   An M-mode interrupt i is taken iff mip[i] && mie[i] && !mideleg[i]
  //   AND (priv < M) OR (priv == M && mstatus.MIE).
  //   M-timer/M-sw are NOT delegatable (WARL 0 in mideleg), so the
  //   source-level is always M.
  // CLINT drives only MTIP/MSIP (no S-timer source); we gate them here.
  logic m_int_mask;
  assign m_int_mask    = (priv_mode != `RAPT_PRIV_M)
      || (priv_mode == `RAPT_PRIV_M && mstatus[`RAPT_CSR_MSTATUS_MIE_]);
  assign timer_int_en  = m_int_mask && mie[`RAPT_CSR_MIE_MTIE];
  assign sw_int_en     = m_int_mask && mie[`RAPT_CSR_MIE_MSIE];
  assign ext_int_en    = m_int_mask && mie[`RAPT_CSR_MIE_MEIE];
  assign bus_error_int = bus_error_pending && m_int_mask && mie[`RAPT_BUS_ERROR_IRQ];

  // mip read-back: CLINT and PLIC levels are reflected as hardware-pending
  // bits. SSIP/STIP/SEIP remain software-writable in mip_raw; SEIP is
  // ORed with the PLIC S-context line so M-mode can still inject S external
  // interrupts if needed.
  assign mip_eff = (mip_raw
                    & ~((XLEN'(1) << `RAPT_CSR_MIE_MSIE)
                      | (XLEN'(1) << `RAPT_CSR_MIE_MTIE)
                      | (XLEN'(1) << `RAPT_CSR_MIE_MEIE)
                      | (sstc_en ? (XLEN'(1) << `RAPT_CSR_MIE_STIE) : XLEN'(0))
                      | VirtIrqMask))
                 | ({{(XLEN-1){1'b0}}, sw_irq_i} << `RAPT_CSR_MIE_MSIE)
                 | ({{(XLEN-1){1'b0}}, timer_irq_i} << `RAPT_CSR_MIE_MTIE)
                 | ({{(XLEN-1){1'b0}}, stime_irq} << `RAPT_CSR_MIE_STIE)
                 | ({{(XLEN-1){1'b0}}, m_ext_irq_i} << `RAPT_CSR_MIE_MEIE)
                 | ({{(XLEN-1){1'b0}}, s_ext_irq_i} << `RAPT_CSR_MIE_SEIE)
                 | (HypEn64 ? ((hvip_q & VirtIrqMask)
                     | (XLEN'(vstime_irq) << `RAPT_CSR_MIE_VSTIE)) : '0)
                 | (XLEN'(bus_error_pending) << `RAPT_BUS_ERROR_IRQ);
`ifdef RAPT_ZAWRS
  // WRS resumes on an individually enabled pending interrupt (mip & mie != 0).
  assign wrs_irq_pending = |(mip_eff & mie);
`else
  assign wrs_irq_pending = 1'b0;
`endif

  // ----- S-level interrupt source evaluation (Priv Sec.3.1.9, H Sec.9.2) ----
  // SEI/SSI/STI/LCOFI and the VS-level sources trap to the mode selected by
  // mideleg and hideleg:
  //   * mideleg[i]=0: M-mode target, gated like MEI/MSI/MTI by m_int_mask.
  //   * mideleg[i]=1, hideleg[i]=0: HS-mode target. Taken iff mip[i] && mie[i]
  //     && ((priv<S) || V=1 || (HS-mode && sstatus.SIE)). M-mode is never
  //     preempted by an S-mode target.
  //   * mideleg[i]=1, hideleg[i]=1 (VS sources only): VS-mode target, taken
  //     only while V=1 and (VU-mode || vsstatus.SIE).
  // M targets win over HS targets, which win over VS targets; within a target
  // the order is SEI > SSI > STI > VSEI > VSSI > VSTI > LCOFI. ROU ranks the
  // bus-error, MEI, MSI and MTI sources above this cause. The trap router
  // consults mideleg/hideleg[cause] to pick the handler.
  // Note: with sstc absent, OpenSBI manually sets mip.STIP from M-mode to
  // signal pending S-timer; mip.STIP/SSIP remain software-writable.
  localparam logic [XLEN-1:0] SLevelIrqMask = (XLEN'(1) << `RAPT_CSR_MIE_SEIE)
                                            | (XLEN'(1) << `RAPT_CSR_MIE_SSIE)
                                            | (XLEN'(1) << `RAPT_CSR_MIE_STIE)
                                            | SscofpmfIrqMask
                                            | VirtIrqMask;
  logic s_int_global_en, vs_int_global_en;
  logic [XLEN-1:0] s_int_enabled;
  logic [XLEN-1:0] s_int_to_m;
  logic [XLEN-1:0] s_int_to_s;
  logic [XLEN-1:0] s_int_to_vs;
  logic [XLEN-1:0] s_int_active;
  assign s_int_global_en = (HypEn64 && virt_q)
      || (priv_mode == `RAPT_PRIV_U)
      || ((priv_mode == `RAPT_PRIV_S) && mstatus[`RAPT_CSR_MSTATUS_SIE_]);
  assign vs_int_global_en = HypEn64 && virt_q && (
      (priv_mode == `RAPT_PRIV_U)
      || ((priv_mode == `RAPT_PRIV_S) && vsstatus_sie));
  assign s_int_enabled = mip_eff & mie & SLevelIrqMask;
  assign s_int_to_m = s_int_enabled & ~mideleg & {XLEN{m_int_mask}};
  assign s_int_to_s = s_int_enabled & mideleg
      & ~(HypEn64 ? (hideleg_q & VirtIrqMask) : '0) & {XLEN{s_int_global_en}};
  assign s_int_to_vs = HypEn64
      ? (s_int_enabled & mideleg & hideleg_q & VirtIrqMask & {XLEN{vs_int_global_en}})
      : '0;
  assign s_int_active = (|s_int_to_m) ? s_int_to_m : (|s_int_to_s) ? s_int_to_s : s_int_to_vs;
  assign s_int_pending = |s_int_active;
  assign s_int_cause = (XLEN'(1) << (XLEN - 1)) | (
      s_int_active[`RAPT_CSR_MIE_SEIE]  ? XLEN'(`RAPT_CAUSE_SEI)
    : s_int_active[`RAPT_CSR_MIE_SSIE]  ? XLEN'(`RAPT_CAUSE_SSI)
    : s_int_active[`RAPT_CSR_MIE_STIE]  ? XLEN'(`RAPT_CAUSE_STI)
    : s_int_active[`RAPT_CSR_MIE_VSEIE] ? XLEN'(`RAPT_CAUSE_VSEI)
    : s_int_active[`RAPT_CSR_MIE_VSSIE] ? XLEN'(`RAPT_CAUSE_VSSI)
    : s_int_active[`RAPT_CSR_MIE_VSTIE] ? XLEN'(`RAPT_CAUSE_VSTI)
    :                                     XLEN'(`RAPT_CAUSE_LCOFI)
  );
`ifdef RAPT_SVA_ACTIVE
  // The selected cause must be one of the active sources, and its mideleg bit
  // must agree with the chosen target: an M-mode target always wins, and an
  // S-mode target is never taken while running in M-mode.
  logic [$clog2(XLEN)-1:0] s_int_cause_bit;
  logic s_int_cause_active, s_int_cause_deleg;
  assign s_int_cause_bit = s_int_cause[$clog2(XLEN)-1:0];
  assign s_int_cause_active = s_int_active[s_int_cause_bit];
  assign s_int_cause_deleg = mideleg[s_int_cause_bit];
`endif
  `RAPT_SVA_IMPLY(clock, reset, CSR_S_INT_CAUSE_ACTIVE, s_int_pending, s_int_cause_active)
  `RAPT_SVA_IMPLY(clock, reset, CSR_S_INT_M_TARGET_FIRST, |s_int_to_m, !s_int_cause_deleg)
  `RAPT_SVA_IMPLY(clock, reset, CSR_S_INT_S_TARGET_BELOW_M, s_int_pending && s_int_cause_deleg,
                  priv_mode != `RAPT_PRIV_M)
endmodule
