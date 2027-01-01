`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

/* verilator lint_off PINCONNECTEMPTY */
module rapt_l1i #(
    localparam int InstallW = `RAPT_MEM_DATA_W > 64 ? `RAPT_MEM_DATA_W : 64,
    parameter int XLEN = `RAPT_XLEN,
    parameter unsigned IFQ_SIZE = `RAPT_L1I_REFILL_WORDS,
    parameter int L1I_LINE_LEN = `RAPT_L1I_LINE_LEN,
    parameter int unsigned L1I_LINE_SIZE = 2 ** L1I_LINE_LEN,
    parameter int L1I_LEN = `RAPT_L1I_LEN,
    parameter unsigned L1I_N_WAYS = `RAPT_L1I_N_WAYS,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter bit L2Tlb = 0,
    // L2 subsystem capabilities (rapt_pkg::L2LinkConfig): whether it holds a
    // cache, and the log2 byte size of the lines that cache allocates.
    parameter bit L2Cache = rapt_pkg::L2LinkConfig.cache,
    parameter int L2LineOffset = rapt_pkg::L2LinkConfig.line_offset,
    // True LRU for 2-16 ways instead of the 2-way fill toggle / NRU.
    parameter bit CacheLru = `RAPT_CACHE_LRU != 0
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input clock,

    cmu_bcast_if.in cmu_bcast,

    ifu_l1i_if.slave  ifu_l1i,
    l1i_bus_if.master l1i_bus,

    csr_bcast_if.in csr_bcast,
    pmp_state_if.in pmp_state,

    input reset,
    input logic pmp_flush,
    input logic io_authorized,
    output logic io_start,
    output logic [`RAPT_PC_BITS_OF(XLEN)-1:0] io_owner_pc,
    output rapt_pkg::l2tlb_req_t l2tlb_req_o,
    input logic l2tlb_ready_i,
    input rapt_pkg::l2tlb_rsp_t l2tlb_rsp_i
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  // Fetch PCs arrive narrowed; physical and translation paths use the architectural value.
  wire [XLEN-1:0] fetch_pc = `RAPT_PC_SEXT(XLEN, ifu_l1i.pc);

  localparam logic [2:0] IDLE   = 3'b000;
  localparam logic [2:0] PTWAIT = 3'b100;  // waiting for PTW to complete
  localparam logic [2:0] TRAP   = 3'b101;
  localparam logic [2:0] RD_A   = 3'b001;  // re-check hit after PTW/MMU
  localparam logic [2:0] RD_0   = 3'b010;
  localparam logic [2:0] RD_1   = 3'b110;
  localparam logic [2:0] FINA   = 3'b111;

  logic [2:0] l1i_state  /* verilator public_flat_rd */;

  localparam int unsigned LineWords = int'(L1I_LINE_SIZE);
  // Never permit a refill to cross the configured cache-line boundary. This
  // keeps VFLAGS experiments safe for the 16B small/formal presets too.
  localparam int unsigned RefillWords = (`RAPT_L1I_REFILL_WORDS < LineWords)
                                     ? `RAPT_L1I_REFILL_WORDS : LineWords;
  localparam int unsigned RefillIdxW = (RefillWords <= 1) ? 1 : $clog2(RefillWords);
  localparam int unsigned RefillBytes = RefillWords * 4;
  localparam unsigned L1iSize = 2 ** L1I_LEN;
  localparam unsigned L1iTagW = PADDR_BITS - L1I_LEN - L1I_LINE_LEN - 2;
  if (PADDR_BITS > XLEN || PADDR_BITS <= L1I_LEN + L1I_LINE_LEN + 2) begin : g_invalid_paddr_width
    $error("L1I physical address width must fit its request and cache geometry");
  end
  localparam unsigned L1iWayW = L1I_N_WAYS > 1 ? $clog2(L1I_N_WAYS) : 1;
  localparam bit L1iViptSafe = (L1I_LEN + L1I_LINE_LEN + 2) <= 12;
  localparam bit Burst64Capable = (XLEN == 64) && (L1I_LINE_LEN >= 4);
  localparam int LineOffBits = L1I_LINE_LEN + 2;
  localparam int TagLsb = L1I_LEN + LineOffBits;
  localparam bit SharedFetchPmp = `RAPT_PMP_GRANULARITY_LOG2 >= 12;
  localparam int MaxPending = (IFQ_SIZE > 8) ? int'(IFQ_SIZE) : 8;
  localparam int PendingBits = $clog2(MaxPending + 1) + 1;

  logic [RefillIdxW-1:0] l1i_fill_issue_idx;

  // Simulation PMU probes. Registered alongside the IFU's probes so C++ can
  // attribute no-response cycles without relying on a post-update FSM state.
  /* verilator lint_off UNUSEDSIGNAL */
  logic pmu_l1i_refill_active;
  logic pmu_l1i_sram_warmup;
  logic pmu_l1i_tag_miss;
  logic pmu_l1i_nextword_miss;
  logic pmu_l1i_refill_start_line_miss;
  logic pmu_l1i_refill_start_current_hole;
  logic pmu_l1i_refill_start_next_line_miss;
  logic pmu_l1i_refill_start_next_hole;

  logic raddr_valid;
  logic [XLEN-1:0] pc_ifu, pc_ifu_next, pc_ifu_next4, l1i_addr;
  logic [PcW-1:0] rec_addr, rec_tval;
  logic invalid_l1i, wait_invalid, fetch_addr_valid;
  logic is_c;
  logic [15:0] inst_lo, inst_hi;
  logic [L1I_LINE_SIZE-1:0] valid_curr[L1I_N_WAYS], valid_next[L1I_N_WAYS];
  logic [L1I_LINE_SIZE-1:0] valid_next4[L1I_N_WAYS];
  logic [31:0] data_bank_rdata[L1I_N_WAYS][L1I_LINE_SIZE];
  logic [L1I_LEN-1:0] data_bank_raddr_d1[L1I_N_WAYS][L1I_LINE_SIZE];
  logic data_bank_rvalid_d1[L1I_N_WAYS][L1I_LINE_SIZE];
  logic [L1I_N_WAYS-1:0] way_hit, way_hit_next;
  logic [L1I_N_WAYS-1:0] way_tag_match, way_tag_match_next, way_tag_match_next4;
  logic [L1I_N_WAYS-1:0] demand_match_next4;
  logic [L1iWayW-1:0] hit_way_sel, hit_next_way_sel;
  logic [L1iSize-1:0] replace_bit;
  logic [L1iWayW-1:0] fill_way_r, fill_way_calc, fill_way_next_calc, fill_way_pf_calc;
  logic [L1iWayW-1:0] fill_victims[2];
  logic [L1iTagW-1:0] addr_tag, addr_tag_next4, demand_tag_next4, tag_fetch;
  logic [L1I_LEN-1:0] addr_idx, addr_idx_next, addr_idx_next4, idx_fetch;
  logic [L1I_LINE_LEN-1:0] addr_offset, addr_offset_next, offset_fetch;
  logic hit, hit_next;
  logic mmu_en, tlb_hit, l1_tlb_hit, itlb_fill_valid, itlb_flush, ptw_cancel;
  logic l1_pte_ok;
  logic [XLEN-1:10] itlb_ptag, l1_itlb_ptag;
  logic [6:0] itlb_pte;
  logic [1:0] itlb_pbmt;
  logic [11:0] tlb_offset;
  logic [XLEN-1:0] cause;
  logic [IFQ_SIZE-1:0] ifq_valid;
  logic ptw_req, ptw_busy, ptw_done, ptw_fault, ptw_access_fault, ptw_arvalid;
  logic [XLEN-1:0] ptw_araddr;
  logic [XLEN-1:10] ptw_result_ptag;
  logic [XLEN-1:12] ptw_result_vtag;
  logic [6:0] ptw_result_pte;
  logic [1:0] ptw_result_pbmt;
  logic [2:0] ptw_result_level;
  logic pf_fetch_tlb, pf_fetch_ptw;
  logic pmp_iptw_fault, pmp_fetch_fault_lo, pmp_fetch_pmp_fault, pmp_fetch_fault;
  logic l1i_fill_en, l1i_tag_valid_set, l1i_tag_inv, cache_ar_accept;
  logic cache_detached_q, install_stale_q, install_valid_q, install_replace_q;
  logic [PADDR_BITS-1:2] install_addr_q, prev_install_addr_q;
  logic [L1I_LEN-1:0] install_valid_idx_q;
  logic [L1I_LINE_LEN-1:0] install_valid_off_q;
  logic [XLEN-1:0] cache_refill_addr;
  logic [L1iWayW-1:0] install_way_q;
  logic [InstallW-1:0] install_data_q, prev_install_data_q;
  logic install_pair_q, prev_install_valid_q, prev_install_pair_q;
  logic [PendingBits-1:0] cache_pending;
  logic cache_return, cache_orphan, cache_cancel;
  logic cache_error_current, cache_error_second, second_error_pending;
  logic l1i_prefetch_active, l1i_pf_trigger, l1i_fdip_trigger;
  logic burst64_mode, overlap_request, overlap_handoff;
  logic burst_inflight_q, burst_finishing, burst_install_en, burst_first_q;
  logic [PADDR_BITS-1:2] burst_install_paddr;
  logic [L1iWayW-1:0] burst_way_q;
  logic burst_resp_owned, burst_req_match_curr, burst_req_match_next;
  logic [XLEN-1:0] fdip_head_va, fdip_head_pa, pf_probe_pa;
  logic fdip_same_page, fdip_xlate_hit, fdip_xlate_allowed;
  logic [PADDR_BITS-1:12] fdip_ppn;
  logic current_bank_ready, next_bank_ready;
  logic first_half_ready, first_word_ready, sram_data_ready, fetch_data_ready;
  /* verilator lint_on UNUSEDSIGNAL */

  assign mmu_en = csr_bcast.immu_en;
  assign pc_ifu = mmu_en ? XLEN'({itlb_ptag, tlb_offset}) : rapt_pkg::canonical_paddr(fetch_pc);
  assign invalid_l1i = ifu_l1i.invalid;
  assign pc_ifu_next = pc_ifu + 2;
  assign tlb_offset = fetch_pc[11:0];

  logic quad_end;
  if (L1I_LINE_LEN >= 3) begin : g_quad_end
    assign quad_end = &addr_offset[L1I_LINE_LEN-1:2];
  end else begin : g_quad_end_narrow
    assign quad_end = &addr_offset;
  end

  wire next_crosses_line = fetch_pc[1] && (&addr_offset);
  assign addr_tag = pc_ifu[PADDR_BITS-1:TagLsb];
  assign addr_idx = L1iViptSafe ? fetch_pc[TagLsb-1:LineOffBits] : pc_ifu[TagLsb-1:LineOffBits];
  assign addr_offset = L1iViptSafe ? fetch_pc[LineOffBits-1:2] : pc_ifu[LineOffBits-1:2];
  assign addr_offset_next = addr_offset + L1I_LINE_LEN'(fetch_pc[1]);
  assign addr_idx_next = addr_idx + L1I_LEN'(next_crosses_line);

  assign tag_fetch = install_addr_q[PADDR_BITS-1:L1I_LEN+L1I_LINE_LEN+2];
  assign offset_fetch = install_addr_q[L1I_LINE_LEN+2-1:2];
  assign idx_fetch = install_addr_q[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];

  assign fetch_addr_valid = csr_bcast.immu_en || rapt_pkg::addr_cacheable(pc_ifu);
  assign raddr_valid = rapt_pkg::addr_executable(l1i_addr, 4'd3);

  // A speculative SRAM read cannot publish a packet. Redirects steer SRAM
  // immediately; predicted-successor read-ahead steers only after the current
  // PC's SRAM banks are already warmed in IDLE (registered state only).
  logic addr_valid_r;
  logic target_read_ahead;
  logic [L1I_LEN-1:0] sram_read_idx, sram_read_idx_next4;
  logic [L1I_LINE_LEN-1:0] sram_read_offset;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [L1I_LEN-1:0] sram_read_idx_next;
  logic [L1I_LINE_LEN-1:0] sram_read_offset_next;
  /* verilator lint_on UNUSEDSIGNAL */
  logic sram_read_half, sram_quad_end;
  wire sram_base_warmed = addr_valid_r && (l1i_state == IDLE || l1i_prefetch_active)
      && current_bank_ready && (!fetch_pc[1] || next_bank_ready);
  assign target_read_ahead = ifu_l1i.prefetch_valid && (!mmu_en || L1iViptSafe)
      && (ifu_l1i.cancel || sram_base_warmed);
  assign sram_read_idx = target_read_ahead
                       ? ifu_l1i.prefetch_pc[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2]
                       : addr_idx;
  assign sram_read_offset = target_read_ahead
                          ? ifu_l1i.prefetch_pc[L1I_LINE_LEN+1:2]
                          : addr_offset;
  assign sram_read_half = target_read_ahead ? ifu_l1i.prefetch_pc[1] : pc_ifu[1];
  // +2 crosses into the next word only from an upper-halfword PC; quad-aligned
  // 64B diagonal banks wrap words 0..3 into the next line for words 12..15.
  if (L1I_LINE_LEN >= 3) begin : g_sram_quad_end
    assign sram_quad_end = &sram_read_offset[L1I_LINE_LEN-1:2];
  end else begin : g_sram_quad_end_narrow
    assign sram_quad_end = &sram_read_offset;
  end
  assign sram_read_offset_next = sram_read_offset + L1I_LINE_LEN'(sram_read_half);
  assign sram_read_idx_next = sram_read_idx + L1I_LEN'(sram_read_half && (&sram_read_offset));
  assign sram_read_idx_next4 = sram_read_idx + L1I_LEN'(sram_quad_end);

  always_ff @(posedge clock) begin
    if (reset) addr_valid_r <= 1'b0;
    else
      addr_valid_r <= fetch_addr_valid && !invalid_l1i && !wait_invalid
                        && (l1i_state == IDLE || l1i_state == RD_A || l1i_state == FINA
                            || l1i_prefetch_active);
  end

  // --- Tag Arrays, Word-Valid Masks, Way Hit & Fill-Way Selection ---
  rapt_l1i_tag_array #(
      .InstallW(InstallW),
      .L1I_LEN(L1I_LEN),
      .L1I_LINE_LEN(L1I_LINE_LEN),
      .L1I_LINE_SIZE(L1I_LINE_SIZE),
      .L1I_N_WAYS(L1I_N_WAYS),
      .L1iTagW(L1iTagW),
      .L1iSize(L1iSize),
      .L1iWayW(L1iWayW)
  ) u_tag_array (
      .clock(clock),
      .reset(reset),
      .addr_idx(addr_idx),
      .addr_idx_next4(addr_idx_next4),
      .addr_offset(addr_offset),
      .addr_offset_next(addr_offset_next),
      .addr_tag(addr_tag),
      .addr_tag_next4(addr_tag_next4),
      .demand_tag_next4(demand_tag_next4),
      .next_crosses_line(next_crosses_line),
      .l1i_fill_en(l1i_fill_en),
      .l1i_tag_valid_set(l1i_tag_valid_set),
      .l1i_tag_inv(l1i_tag_inv),
      .install_way_q(install_way_q),
      .idx_fetch(idx_fetch),
      .tag_fetch(tag_fetch),
      .install_valid_idx_q(install_valid_idx_q),
      .install_valid_off_q(install_valid_off_q),
      .install_pair_q(install_pair_q),
      .fill_victims(fill_victims),
      .valid_curr(valid_curr),
      .valid_next(valid_next),
      .valid_next4(valid_next4),
      .way_tag_match(way_tag_match),
      .way_tag_match_next(way_tag_match_next),
      .way_tag_match_next4(way_tag_match_next4),
      .demand_match_next4(demand_match_next4),
      .way_hit(way_hit),
      .way_hit_next(way_hit_next),
      .hit_way_sel(hit_way_sel),
      .hit_next_way_sel(hit_next_way_sel),
      .fill_way_calc(fill_way_calc),
      .fill_way_next_calc(fill_way_next_calc),
      .fill_way_pf_calc(fill_way_pf_calc)
  );

  // Word fetch owns the bus exclusively after all cache reads and the
  // previous walker have drained. Page-end instructions cannot assume that
  // the next virtual page maps to the next physical page.
  logic slow_select, slow_active, slow_cancel, slow_request, slow_ready, slow_busy;
  logic slow_result_valid, slow_fault;
  logic [31:0] slow_inst, slow_data;
  logic [XLEN-1:0] slow_cause, slow_tval;
  logic slow_xvalid, slow_xready, slow_xresponse, slow_xfault;
  logic [XLEN-1:0] slow_va, slow_pa, slow_xcause;
  logic [1:0] slow_pbmt;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] slow_xgpa, slow_gpa, ptw_fault_gpa, rec_gpa;
  logic slow_xgptw, slow_gptw, ptw_guest_fault, ptw_fault_ptw, rec_gptw;
  wire [2:0] unused_iptw_g_perm;
  wire vs_bare_fetch = csr_bcast.virt && !csr_bcast.vsatp_en;
  wire [1:0] itlb_mode = !csr_bcast.virt ? 2'b00 : (csr_bcast.vsatp_en ? 2'b01 : 2'b10);
  wire itlb_sv48 = csr_bcast.virt
      ? (csr_bcast.vsatp_en ? csr_bcast.vsatp_sv48 : csr_bcast.hgatp_sv48)
      : csr_bcast.satp_sv48;
  wire [8:0] itlb_asid = csr_bcast.virt
      ? (csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0)
      : csr_bcast.satp_asid;
  wire hgatp_itlb_flush = csr_bcast.hgatp_flush || csr_bcast.mmu_mode_flush;
`else
  wire vs_bare_fetch = 1'b0;
  wire [1:0] itlb_mode = 2'b00;
  wire itlb_sv48 = csr_bcast.satp_sv48;
  wire [8:0] itlb_asid = csr_bcast.satp_asid;
  wire hgatp_itlb_flush = csr_bcast.mmu_mode_flush;
`endif
  logic slow_read, slow_ptw;
  logic [XLEN-1:0] slow_read_addr, slow_ptw_addr;
  logic [1:0] slow_read_pbmt;
  logic [XLEN-1:0] slow_pmp_addr;
  logic [3:0] slow_pmp_size_m1;
  logic [1:0] slow_pmp_priv;
  logic slow_pmp_read, slow_pmp_fault, slow_pmp_read_fault;

  // Same-context flush_redirect repeats the flush_pipe prefetch PC. Keep that
  // read. Privilege, SATP, PMP, fence.i, and sfence still cancel here.
  wire flush_redirect_kills_fetch = cmu_bcast.flush_redirect && !cmu_bcast.fetch_context_stable;
  assign cache_cancel = invalid_l1i || cmu_bcast.flush_pipe || flush_redirect_kills_fetch
      || (l1i_prefetch_active && (pmp_flush || hgatp_itlb_flush || cmu_bcast.sfence_valid
          || cmu_bcast.fence_time));

  assign hit = !slow_active && !slow_select && (!invalid_l1i && !wait_invalid)
    && (mmu_en ? tlb_hit : 1'b1)
    && (l1i_state == IDLE || l1i_prefetch_active || rec_addr == ifu_l1i.pc)
    && |way_hit;
  assign hit_next = (!invalid_l1i && !wait_invalid) && (mmu_en ? tlb_hit : 1'b1) && |way_hit_next;

  // Bare page ends also need instruction-length discovery before accessing
  // the next physical region. C instructions use only the first word.
  assign slow_select = (fetch_pc[11:0] == 12'hffe) || (mmu_en && tlb_hit && itlb_pbmt != 0);
  assign slow_cancel = ifu_l1i.cancel || invalid_l1i || cmu_bcast.flush_pipe
      || flush_redirect_kills_fetch || cmu_bcast.fence_time
      || (slow_active && io_owner_pc != ifu_l1i.pc);
  assign slow_request = slow_select && !slow_active && l1i_state == IDLE
      && !ptw_busy && cache_pending == 0 && ifq_valid == 0 && !burst_inflight_q
      && !wait_invalid && !slow_cancel;
  always_ff @(posedge clock) begin
    if (reset) slow_active <= 0;
    else if (slow_request && slow_ready) slow_active <= 1;
    else if (slow_active && ((slow_result_valid && ifu_l1i.consumed) || !slow_busy))
      slow_active <= 0;
  end
`ifdef RAPT_RV64
  assign slow_data = l1i_bus.rdata[slow_read_addr[$clog2(InstallW/8)-1:2]*32+:32];
`else
  assign slow_data = l1i_bus.rdata[31:0];
`endif
  rapt_ifetch_word #(
      .XLEN(XLEN)
  ) u_word_fetch (
      .clock(clock),
      .reset(reset),
      .kill(slow_cancel),
      .request_valid(slow_request),
      .request_ready(slow_ready),
      .request_pc(ifu_l1i.pc),
      .busy(slow_busy),
      .io_authorized(io_authorized),
      .io_start(io_start),
      .owner_pc(io_owner_pc),
      .translate_valid(slow_xvalid),
      .translate_ready(slow_xready),
      .translate_vaddr(slow_va),
      .translation_valid(slow_xresponse),
      .translation_paddr(slow_pa),
      .translation_pbmt(slow_pbmt),
      .translation_fault(slow_xfault),
      .translation_cause(slow_xcause),
`ifdef RAPT_H_EXTENSION
      .translation_gpa(slow_xgpa),
      .translation_gptw(slow_xgptw),
`endif
      .read_valid(slow_read),
      .read_ready(slow_active && !slow_ptw && l1i_bus.rready),
      .read_paddr(slow_read_addr),
      .read_pbmt(slow_read_pbmt),
      .response_valid(slow_active && l1i_bus.rvalid),
      .response_word(slow_data),
      .response_error(l1i_bus.rerr),
      .result_valid(slow_result_valid),
      .result_ready(ifu_l1i.consumed),
      .result_inst(slow_inst),
      .result_fault(slow_fault),
      .result_cause(slow_cause),
`ifdef RAPT_H_EXTENSION
      .result_gpa(slow_gpa),
      .result_gptw(slow_gptw),
`endif
      .result_tval(slow_tval)
  );
  logic ptw_upper;
  always_ff @(posedge clock)
    if (l1i_bus.arvalid && l1i_bus.ar_ptw && l1i_bus.rready)
      ptw_upper <= l1i_bus.araddr[$clog2(XLEN/8)];
  wire [XLEN-1:0] ptw_data = l1i_bus.rdata[(int'(ptw_upper)%(`RAPT_MEM_DATA_W/XLEN))*XLEN+:XLEN];

  rapt_ifetch_translate #(
      .XLEN(XLEN),
      .ExternalPmp(SharedFetchPmp)
  ) u_word_translate (
      .clock(clock),
      .reset(reset),
      .kill(slow_cancel),
      .request_valid(slow_xvalid),
      .request_ready(slow_xready),
      .request_vaddr(slow_va),
      .mmu_en(mmu_en),
      .pbmte(csr_bcast.menvcfg_pbmte),
      .sbe(csr_bcast.sbe),
      .priv(csr_bcast.priv),
      .satp_ppn(csr_bcast.satp_ppn),
      .sv48(csr_bcast.satp_sv48),
`ifdef RAPT_H_EXTENSION
      .guest_en(csr_bcast.virt),
      .vs_en(csr_bcast.vsatp_en),
      .vsatp_ppn(csr_bcast.vsatp_ppn),
      .vs_sv48(csr_bcast.vsatp_sv48),
      .g_en(csr_bcast.hgatp_en),
      .hgatp_ppn(csr_bcast.hgatp_ppn),
      .g_sv48(csr_bcast.hgatp_sv48),
      .vs_pbmte(csr_bcast.henvcfg_pbmte),
      .g_mxr(1'b0),
`endif
      .pmp_state(pmp_state),
      .pmp_addr_o(slow_pmp_addr),
      .pmp_size_m1_o(slow_pmp_size_m1),
      .pmp_priv_o(slow_pmp_priv),
      .pmp_read_o(slow_pmp_read),
      .pmp_fault_i(slow_pmp_fault),
      .pmp_read_fault_i(slow_pmp_read_fault),
      .response_valid(slow_xresponse),
      .response_paddr(slow_pa),
      .response_pbmt(slow_pbmt),
      .response_fault(slow_xfault),
      .response_cause(slow_xcause),
`ifdef RAPT_H_EXTENSION
      .response_gpa(slow_xgpa),
      .response_gptw(slow_xgptw),
`endif
      .bus_arvalid(slow_ptw),
      .bus_araddr(slow_ptw_addr),
      .bus_arready(slow_active && slow_ptw && l1i_bus.rready),
      .bus_rvalid(slow_active && l1i_bus.ptw_rvalid),
      .bus_rerror(l1i_bus.ptw_rerr),
      .bus_rdata(ptw_data)
  );

  // Bus mux: PTW takes priority over cache fill.
  // An L2 cache allocates whole L2 lines; a fetch whose L2 line is not
  // PMP-uniform must not allocate one.
  assign cache_refill_addr = burst64_mode ? {l1i_addr[XLEN-1:6], 6'b0}
      : (RefillWords == 2)
        ? ((l1i_state == RD_0) ? (l1i_addr & ~'h4) : (l1i_addr | 'h4))
        : ((l1i_addr & ~XLEN'(RefillBytes - 1)) + (XLEN'(l1i_fill_issue_idx) << 2));
  // In FINA only a reserved FDIP burst can request the cache AR channel.
  // Present its address while the permission and tag checks qualify ARVALID.
  wire overlap_slot = Burst64Capable && `RAPT_FDIP_RUNAHEAD != 0 && `RAPT_FDIP_OVERLAP != 0
      && l1i_state == FINA;
  wire [XLEN-1:0] bus_araddr_w = slow_active ? (slow_ptw ? slow_ptw_addr : slow_read_addr)
      : ptw_arvalid ? ptw_araddr
      : overlap_slot ? {fdip_head_pa[XLEN-1:6], 6'b0} : cache_refill_addr;
  wire bus_arvalid_w = slow_active ? (slow_ptw || slow_read) : ptw_arvalid
      ? !pmp_iptw_fault
      : overlap_request || (!cache_cancel && raddr_valid && ((RefillWords == 2)
        ? (l1i_state == RD_0 || l1i_state == RD_1)
        : (l1i_state == RD_0)));
  wire bus_ar_ptw_w = slow_active ? slow_ptw : ptw_arvalid;
  wire bus_arburst_w = !slow_active && !ptw_arvalid && (burst64_mode || overlap_slot);

  logic downstream_pmp_uniform;
  if (!L2Cache || L2LineOffset <= `RAPT_PMP_GRANULARITY_LOG2) begin : g_downstream_page
    assign downstream_pmp_uniform = 1'b1;
  end else begin : g_downstream_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(L2LineOffset)
    ) u_l2_pmp (
        .addr(bus_araddr_w),
        .state(pmp_state),
        .uniform_o(downstream_pmp_uniform)
    );
  end
  wire [XLEN-1:0] i_ptw_first = bus_araddr_w & ~XLEN'((1 << L2LineOffset) - 1);
  wire [XLEN-1:0] i_ptw_last = bus_araddr_w | XLEN'((1 << L2LineOffset) - 1);
  wire i_ptw_alloc_safe = L2Cache && rapt_pkg::refill_ram_span(i_ptw_first, i_ptw_last);

  assign l1i_bus.araddr = bus_araddr_w;
  assign l1i_bus.arvalid = bus_arvalid_w;
  assign l1i_bus.ar_ptw = bus_ar_ptw_w;
  assign l1i_bus.noallocate = (bus_ar_ptw_w && !i_ptw_alloc_safe) || !downstream_pmp_uniform;
  assign l1i_bus.rpbmt = slow_active && !slow_ptw ? slow_read_pbmt : 2'b00;
  assign l1i_bus.arburst = bus_arburst_w;
  assign l1i_bus.arburst64 = bus_arburst_w;

  // --- Next-Line / FDIP Prefetcher & 64B Burst Engine ---
  rapt_l1i_prefetcher #(
      .XLEN(XLEN),
      .PADDR_BITS(PADDR_BITS),
      .L1I_LEN(L1I_LEN),
      .L1I_LINE_LEN(L1I_LINE_LEN),
      .L1I_LINE_SIZE(L1I_LINE_SIZE),
      .L1I_N_WAYS(L1I_N_WAYS),
      .L1iWayW(L1iWayW),
      .RefillBytes(RefillBytes),
      .L2Cache(L2Cache),
      .L2LineOffset(L2LineOffset),
      .PcW(PcW)
  ) u_prefetcher (
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .pmp_state(pmp_state),
      .ifu_pc(ifu_l1i.pc),
      .ifu_cancel(ifu_l1i.cancel),
      .ifu_prefetch_pc(ifu_l1i.prefetch_pc),
      .ifu_prefetch_valid(ifu_l1i.prefetch_valid),
      .ifu_fdip_pc(ifu_l1i.fdip_pc),
      .ifu_fdip_valid(ifu_l1i.fdip_valid),
      .fetch_pc(fetch_pc),
      .pc_ifu(pc_ifu),
      .pc_ifu_next(pc_ifu_next),
      .l1i_addr(l1i_addr),
      .fill_way_r(fill_way_r),
      .fill_way_pf_calc(fill_way_pf_calc),
      .quad_end(quad_end),
      .mmu_en(mmu_en),
      .tlb_hit(tlb_hit),
      .itlb_pbmt(itlb_pbmt),
      .vs_bare_fetch(vs_bare_fetch),
      .pf_fetch_tlb(pf_fetch_tlb),
      .pmp_fetch_fault(pmp_fetch_fault),
      .fdip_xlate_hit(fdip_xlate_hit),
      .fdip_xlate_allowed(fdip_xlate_allowed),
      .fdip_ppn(fdip_ppn),
      .way_tag_match_next4(way_tag_match_next4),
      .valid_next4(valid_next4),
      .hit(hit),
      .hit_next(hit_next),
      .sram_data_ready(sram_data_ready),
      .in_idle(l1i_state == IDLE),
      .in_fina(l1i_state == FINA),
      .in_refill_busy(l1i_state inside {RD_0, RD_1, FINA}),
      .l1i_prefetch_active(l1i_prefetch_active),
      .slow_select(slow_select),
      .slow_active(slow_active),
      .ptw_arvalid(ptw_arvalid),
      .cache_ar_accept(cache_ar_accept),
      .cache_return(cache_return),
      .cache_cancel(cache_cancel),
      .cache_detached_q(cache_detached_q),
      .install_stale_q(install_stale_q),
      .invalid_l1i(invalid_l1i),
      .wait_invalid(wait_invalid),
      .itlb_flush(itlb_flush),
      .bus_burst_capable(l1i_bus.burst_capable),
      .bus_arburst(bus_arburst_w),
      .bus_rvalid(l1i_bus.rvalid),
      .bus_rerr(l1i_bus.rerr),
      .fdip_ready(ifu_l1i.fdip_ready),
      .fdip_head_va(fdip_head_va),
      .fdip_same_page(fdip_same_page),
      .fdip_head_pa(fdip_head_pa),
      .pf_probe_pa(pf_probe_pa),
      .pc_ifu_next4(pc_ifu_next4),
      .addr_idx_next4(addr_idx_next4),
      .addr_tag_next4(addr_tag_next4),
      .demand_tag_next4(demand_tag_next4),
      .l1i_pf_trigger(l1i_pf_trigger),
      .l1i_fdip_trigger(l1i_fdip_trigger),
      .burst64_mode(burst64_mode),
      .overlap_request(overlap_request),
      .overlap_handoff(overlap_handoff),
      .burst_inflight_q(burst_inflight_q),
      .burst_finishing(burst_finishing),
      .burst_install_en(burst_install_en),
      .burst_install_paddr(burst_install_paddr),
      .burst_first_q(burst_first_q),
      .burst_way_q(burst_way_q),
      .burst_resp_owned(burst_resp_owned),
      .burst_req_match_curr(burst_req_match_curr),
      .burst_req_match_next(burst_req_match_next)
  );

  // --- Refill Queue (IFQ), Install Pipeline & Error Attribution ---
  rapt_l1i_install #(
      .InstallW(InstallW),
      .XLEN(XLEN),
      .PADDR_BITS(PADDR_BITS),
      .IFQ_SIZE(IFQ_SIZE),
      .L1I_LEN(L1I_LEN),
      .L1I_LINE_LEN(L1I_LINE_LEN),
      .L1iWayW(L1iWayW),
      .RefillIdxW(RefillIdxW),
      .PendingBits(PendingBits),
      .PcW(PcW)
  ) u_install (
      .clock(clock),
      .reset(reset),
      .slow_active(slow_active),
      .bus_arvalid(bus_arvalid_w),
      .bus_rready(l1i_bus.rready),
      .bus_ar_ptw(bus_ar_ptw_w),
      .bus_arburst(bus_arburst_w),
      .bus_rvalid(l1i_bus.rvalid),
      .bus_rerr(l1i_bus.rerr),
      .bus_rdata(l1i_bus.rdata),
      .in_idle(l1i_state == IDLE),
      .l1i_prefetch_active(l1i_prefetch_active),
      .invalid_l1i(invalid_l1i),
      .wait_invalid(wait_invalid),
      .cache_cancel(cache_cancel),
      .mmu_en(mmu_en),
      .tlb_hit(tlb_hit),
      .ifu_pc(ifu_l1i.pc),
      .pc_ifu(pc_ifu),
      .pc_ifu_next(pc_ifu_next),
      .cache_refill_addr(cache_refill_addr),
      .fill_way_r(fill_way_r),
      .first_half_ready(first_half_ready),
      .is_c(is_c),
      .burst_inflight_q(burst_inflight_q),
      .burst_install_en(burst_install_en),
      .burst_install_paddr(burst_install_paddr),
      .burst_first_q(burst_first_q),
      .burst_way_q(burst_way_q),
      .burst_resp_owned(burst_resp_owned),
      .burst_req_match_curr(burst_req_match_curr),
      .burst_req_match_next(burst_req_match_next),
      .ifq_valid(ifq_valid),
      .cache_pending(cache_pending),
      .cache_return(cache_return),
      .cache_orphan(cache_orphan),
      .cache_ar_accept(cache_ar_accept),
      .cache_error_current(cache_error_current),
      .cache_error_second(cache_error_second),
      .second_error_pending(second_error_pending),
      .install_valid_q(install_valid_q),
      .install_replace_q(install_replace_q),
      .install_addr_q(install_addr_q),
      .install_valid_idx_q(install_valid_idx_q),
      .install_valid_off_q(install_valid_off_q),
      .install_way_q(install_way_q),
      .install_data_q(install_data_q),
      .install_pair_q(install_pair_q),
      .prev_install_valid_q(prev_install_valid_q),
      .prev_install_pair_q(prev_install_pair_q),
      .prev_install_addr_q(prev_install_addr_q),
      .prev_install_data_q(prev_install_data_q),
      .cache_detached_q(cache_detached_q),
      .install_stale_q(install_stale_q),
      .l1i_fill_en(l1i_fill_en),
      .l1i_tag_valid_set(l1i_tag_valid_set),
      .l1i_tag_inv(l1i_tag_inv)
  );

  // --- ITLB & Micro-TLB ---
  rapt_l1i_itlb #(
      .XLEN(XLEN),
      .PADDR_BITS(PADDR_BITS)
  ) u_itlb_sub (
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .csr_bcast(csr_bcast),
      .fetch_vpn(fetch_pc[XLEN-1:12]),
      .fdip_head_vpn(fdip_head_va[XLEN-1:12]),
      .fdip_same_page(fdip_same_page),
      .mmu_en(mmu_en),
      .vs_bare_fetch(vs_bare_fetch),
      .itlb_mode(itlb_mode),
      .itlb_sv48(itlb_sv48),
      .itlb_asid(itlb_asid),
      .hgatp_itlb_flush(hgatp_itlb_flush),
      .pmp_flush(pmp_flush),
      .in_idle(l1i_state == IDLE),
      .in_ptwait(l1i_state == PTWAIT),
      .ifu_consumed(ifu_l1i.consumed),
      .ifu_cancel(ifu_l1i.cancel),
      .cache_cancel(cache_cancel),
      .pf_fetch_tlb(pf_fetch_tlb),
      .pf_fetch_ptw(pf_fetch_ptw),
      .ptw_req(ptw_req),
      .ptw_done(ptw_done),
      .ptw_result_ptag(ptw_result_ptag),
      .ptw_result_vtag(ptw_result_vtag),
      .ptw_result_pte(ptw_result_pte),
      .ptw_result_pbmt(ptw_result_pbmt),
      .ptw_result_level(ptw_result_level),
      .tlb_hit(tlb_hit),
      .itlb_ptag(itlb_ptag),
      .itlb_pte(itlb_pte),
      .itlb_pbmt(itlb_pbmt),
      .l1_tlb_hit(l1_tlb_hit),
      .l1_pte_ok(l1_pte_ok),
      .l1_itlb_ptag(l1_itlb_ptag),
      .itlb_fill_valid(itlb_fill_valid),
      .itlb_flush(itlb_flush),
      .ptw_cancel(ptw_cancel),
      .fdip_xlate_hit(fdip_xlate_hit),
      .fdip_ppn(fdip_ppn),
      .fdip_xlate_allowed(fdip_xlate_allowed)
  );

  // --- PTW ---
  rapt_cached_ptw #(
      .XLEN(XLEN),
      .Enable(L2Tlb)
  ) u_iptw (
      .asid(itlb_asid),
      .l2_req_o(l2tlb_req_o),
      .l2_ready_i(l2tlb_ready_i),
      .l2_rsp_i(l2tlb_rsp_i),
      .clock(clock),
      .reset(reset),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .flush_pwc(itlb_flush),
      .req_valid(ptw_req),
      // A refused page-table read gets no response, so the fault ends its walk.
      .kill(ptw_cancel || l1i_state == TRAP || (!slow_active && l1i_bus.ptw_rerr)),
      .vaddr(fetch_pc),
      .satp_ppn(csr_bcast.satp_ppn),
      .sv48(csr_bcast.satp_sv48),
      .mmu_en(mmu_en),
      .pbmte(csr_bcast.menvcfg_pbmte),
      .sbe(csr_bcast.sbe),
      .req_store(1'b0),
`ifdef RAPT_H_EXTENSION
      .guest_en(csr_bcast.virt),
      .vs_en(csr_bcast.vsatp_en),
      .vsatp_ppn(csr_bcast.vsatp_ppn),
      .vs_sv48(csr_bcast.vsatp_sv48),
      .g_en(csr_bcast.hgatp_en),
      .hgatp_ppn(csr_bcast.hgatp_ppn),
      .g_sv48(csr_bcast.hgatp_sv48),
      .vs_priv_s(csr_bcast.priv == `RAPT_PRIV_S),
      .vs_sum(1'b0),
      .vs_mxr(1'b0),
      .vs_pbmte(csr_bcast.henvcfg_pbmte),
      .g_mxr(1'b0),
      .req_exec(1'b1),
`endif
      .bus_arvalid(ptw_arvalid),
      .bus_araddr(ptw_araddr),
      .bus_arready(!slow_active && l1i_bus.rready),
      .bus_rvalid(!slow_active && l1i_bus.ptw_rvalid),
      .bus_rdata(ptw_data),
      .done(ptw_done),
      .fault(ptw_fault),
      .access_fault(ptw_access_fault),
`ifdef RAPT_H_EXTENSION
      .guest_fault(ptw_guest_fault),
      .fault_gpa(ptw_fault_gpa),
      .fault_ptw(ptw_fault_ptw),
      .result_g_perm(unused_iptw_g_perm),
`endif
      .result_ptag(ptw_result_ptag),
      .result_vtag(ptw_result_vtag),
      .result_pte(ptw_result_pte),
      .result_pbmt(ptw_result_pbmt),
      .result_level(ptw_result_level),
      .busy(ptw_busy)
  );

`ifdef RAPT_FETCH_LOOKAHEAD
  logic [XLEN-1:0] lookahead_n1_addr, lookahead_n2_addr;
  logic pmp_n1_fetch_fault, pmp_n2_fetch_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic n1_wraps, n2_wraps, hit_n2, sram_n2_ready;
  /* verilator lint_on UNUSEDSIGNAL */
`ifdef RAPT_FETCH_WIDE
  logic [XLEN-1:0] lookahead_n3_addr, lookahead_n4_addr;
  logic pmp_n3_fetch_fault, pmp_n4_fetch_fault;
  /* verilator lint_off UNUSEDSIGNAL */
  logic n3_wraps, n4_wraps, hit_n3, hit_n4, sram_n3_ready, sram_n4_ready;
  /* verilator lint_on UNUSEDSIGNAL */
`endif
`endif

  rapt_l1i_access #(
      .XLEN(XLEN),
      .ShareSlowPath(SharedFetchPmp),
`ifdef RAPT_FETCH_WIDE
      .WideLookahead(1'b1),
`endif
`ifdef RAPT_FETCH_LOOKAHEAD
      .Lookahead(1'b1)
`else
      .Lookahead(1'b0)
`endif
  ) u_access (
      .csr_bcast(csr_bcast),
      .pmp_state(pmp_state),
      .shared_check_active(slow_active),
      .shared_check_addr(slow_pmp_addr),
      .shared_check_size_m1(slow_pmp_size_m1),
      .shared_check_priv(slow_pmp_priv),
      .shared_check_read(slow_pmp_read),
      .shared_check_fault(slow_pmp_fault),
      .shared_check_read_fault(slow_pmp_read_fault),
      .pc_ifu(pc_ifu),
      .ptw_araddr(ptw_araddr),
      .sram_data_ready(first_word_ready),
      .is_c(is_c),
      .tlb_hit(tlb_hit),
      .itlb_pte(itlb_pte),
      .ptw_result_pte(ptw_result_pte),
      .pf_fetch_tlb(pf_fetch_tlb),
      .pf_fetch_ptw(pf_fetch_ptw),
      .pmp_fetch_pmp_fault(pmp_fetch_pmp_fault),
      .pmp_fetch_fault_lo(pmp_fetch_fault_lo),
      .pmp_iptw_fault(pmp_iptw_fault),
`ifdef RAPT_FETCH_LOOKAHEAD
      .lookahead_n1_addr,
      .lookahead_n2_addr(lookahead_n2_addr),
      .pmp_n1_fetch_fault(pmp_n1_fetch_fault),
      .pmp_n2_fetch_fault,
`else
      .lookahead_n1_addr('0),
      .lookahead_n2_addr('0),
      .pmp_n1_fetch_fault(),
      .pmp_n2_fetch_fault(),
`endif
`ifdef RAPT_FETCH_WIDE
      .lookahead_n3_addr,
      .lookahead_n4_addr,
      .pmp_n3_fetch_fault,
      .pmp_n4_fetch_fault
`else
      .lookahead_n3_addr('0),
      .lookahead_n4_addr('0),
      .pmp_n3_fetch_fault(),
      .pmp_n4_fetch_fault()
`endif
  );

  // The focused word reads the current set. Every other word uses pc+4's
  // set: the former pc+2 tier has that same index whenever it is not focused.
`ifdef RAPT_SVA_ACTIVE
  if (L1I_LINE_LEN < 3) begin : g_two_index_sva
    for (genvar gi = 0; gi < L1I_LINE_SIZE; gi++) begin : gen_addr
      wire [L1I_LEN-1:0] original_index;
      wire index_matches;
      assign original_index =
          (sram_read_offset == L1I_LINE_LEN'(gi))
          ? sram_read_idx
          : (sram_read_offset_next == L1I_LINE_LEN'(gi))
            ? sram_read_idx_next
            : sram_read_idx_next4;
      assign index_matches = original_index == ((sram_read_offset == L1I_LINE_LEN'(gi))
          ? sram_read_idx : sram_read_idx_next4);
      `RAPT_SVA(clock, reset, L1I_TWO_INDEX_EQUIVALENCE, index_matches)
    end
  end
`endif

  if (L1I_N_WAYS > 2 || (CacheLru && L1I_N_WAYS == 2)) begin : g_replacement
    logic [L1I_LEN-1:0] read_set[2];
    logic hit_accepted;
    assign read_set[0] = addr_idx;
    assign read_set[1] = addr_idx_next;
    // Track the word accepted by IFU even when the PC changes every cycle
    // or the hit arrives while the remainder of a burst is outstanding.
    assign hit_accepted = hit && !slow_select && !slow_active && l1i_state != TRAP
        && ifu_l1i.valid && ifu_l1i.consumed;
    if (CacheLru && L1I_N_WAYS <= 16) begin : g_lru
      logic [L1I_LEN-1:0] update_set[3];
      logic [L1iWayW-1:0] update_way[3];
      logic [2:0] update_valid;
      assign update_valid = {l1i_fill_en, hit_accepted && !is_c && pc_ifu[1], hit_accepted};
      assign update_set[0] = addr_idx;
      assign update_set[1] = addr_idx_next;
      assign update_set[2] = idx_fetch;
      assign update_way[0] = hit_way_sel;
      assign update_way[1] = hit_next_way_sel;
      assign update_way[2] = install_way_q;
      rapt_cache_lru #(
          .Ways(L1I_N_WAYS),
          .SetBits(L1I_LEN),
          .UpdatePorts(3)
      ) u_policy (
          .clock(clock),
          .reset(reset),
          .invalidate(invalid_l1i),
          .read_set(read_set),
          .victim(fill_victims),
          .update_valid(update_valid),
          .update_set(update_set),
          .update_way(update_way)
      );
    end else begin : g_nru
      // Refills take priority over hit touches at the single indexed writer.
      // A crossing instruction touches the second line; same-line windows
      // need only the primary touch. Replacement history is advisory, so a
      // simultaneous install may discard a hit touch without losing data.
      logic touch_next;
      assign touch_next = hit_next && !is_c && pc_ifu[1] && addr_idx_next != addr_idx;
      rapt_cache_nru #(
          .Ways(L1I_N_WAYS),
          .SetBits(L1I_LEN)
      ) u_policy (
          .clock(clock),
          .reset(reset),
          .invalidate(invalid_l1i),
          .read_set(read_set),
          .victim(fill_victims),
          .update_valid(l1i_fill_en || hit_accepted),
          .update_set(install_valid_q ? idx_fetch : (touch_next ? addr_idx_next : addr_idx)),
          .update_way(install_valid_q ? install_way_q
                      : (touch_next ? hit_next_way_sel : hit_way_sel))
      );
    end
  end else begin : g_toggle
    assign fill_victims[0] = L1iWayW'(L1I_N_WAYS == 2 && replace_bit[addr_idx]);
    assign fill_victims[1] = L1iWayW'(L1I_N_WAYS == 2 && replace_bit[addr_idx_next]);
  end

  // rec_addr already records the previous IDLE request. The hint only
  // steers speculative SRAM reads; actual tags/permissions still gate every
  // response. A word hole must return to the all-way window: its default
  // way-zero read discovers instruction length before the refill can start.
  // Requiring SRAM readiness makes an unavailable fallback clear the hint.
  // Clearing on installs prevents a replaced way from persisting.
  logic read_line_hint_valid, read_line_hint;
  logic [L1iWayW-1:0] read_line_hint_way;
  always_ff @(posedge clock) begin
    read_line_hint_valid <= hit && sram_data_ready && l1i_state == IDLE
        && !cache_orphan && !cache_cancel && !l1i_fill_en && !cmu_bcast.fence_time;
    if (hit && l1i_state == IDLE) read_line_hint_way <= hit_way_sel;
    if (reset) read_line_hint_valid <= 1'b0;
  end
  assign read_line_hint = read_line_hint_valid && !target_read_ahead && !(&sram_read_offset)
      && rec_addr[PcW-1:L1I_LINE_LEN+2] == ifu_l1i.pc[PcW-1:L1I_LINE_LEN+2];

  rapt_l1i_data #(
      .InstallW(InstallW),
      .SetBits(L1I_LEN),
      .WordBits(L1I_LINE_LEN),
      .Ways(L1I_N_WAYS)
  ) u_data (
      .sram_ctrl_i(sram_ctrl_i),
      .clock(clock),
      .reset(reset),
      .read_set(sram_read_idx),
      .read_next_set(sram_read_idx_next4),
      .read_focus_word(sram_read_offset),
      .read_line(read_line_hint),
      .read_way(read_line_hint_way),
      .write_valid(install_valid_q),
      .write_set(idx_fetch),
      .write_word(offset_fetch),
      .write_way(install_way_q),
      .write_data(install_data_q),
      .write_pair(install_pair_q),
      .read_data(data_bank_rdata),
      .read_index(data_bank_raddr_d1),
      .read_valid(data_bank_rvalid_d1)
  );

  wire bypass_allow = !slow_active && !slow_select && !cache_cancel && !cache_detached_q
      && !wait_invalid && (!mmu_en || tlb_hit) && (l1i_state != PTWAIT) && (l1i_state != TRAP)
      && (l1i_state == IDLE || l1i_prefetch_active || rec_addr == ifu_l1i.pc);

  // --- Fetch Window, Refill Bypass & Lookahead ---
  rapt_l1i_window #(
      .InstallW(InstallW),
      .XLEN(XLEN),
      .PADDR_BITS(PADDR_BITS),
      .L1I_LEN(L1I_LEN),
      .L1I_LINE_LEN(L1I_LINE_LEN),
      .L1I_LINE_SIZE(L1I_LINE_SIZE),
      .L1I_N_WAYS(L1I_N_WAYS),
      .L1iWayW(L1iWayW)
  ) u_window (
      .clock(clock),
      .reset(reset),
      .fetch_pc(fetch_pc),
      .pc_ifu(pc_ifu),
      .pc_ifu_next(pc_ifu_next),
      .pc_ifu_next4(pc_ifu_next4),
      .addr_idx(addr_idx),
      .addr_idx_next(addr_idx_next),
      .addr_idx_next4(addr_idx_next4),
      .addr_offset(addr_offset),
      .addr_offset_next(addr_offset_next),
      .quad_end(quad_end),
      .mmu_en(mmu_en),
      .addr_valid_r(addr_valid_r),
      .hit(hit),
      .hit_next(hit_next),
      .hit_way_sel(hit_way_sel),
      .hit_next_way_sel(hit_next_way_sel),
      .way_tag_match(way_tag_match),
      .demand_match_next4(demand_match_next4),
      .valid_curr(valid_curr),
      .valid_next4(valid_next4),
      .data_bank_rdata(data_bank_rdata),
      .data_bank_raddr_d1(data_bank_raddr_d1),
      .data_bank_rvalid_d1(data_bank_rvalid_d1),
      .bypass_allow(bypass_allow),
      .l1i_fill_en(l1i_fill_en),
      .install_pair_q(install_pair_q),
      .install_addr_q(install_addr_q),
      .install_data_q(install_data_q),
      .prev_install_valid_q(prev_install_valid_q),
      .prev_install_pair_q(prev_install_pair_q),
      .prev_install_addr_q(prev_install_addr_q),
      .prev_install_data_q(prev_install_data_q),
      .slow_active(slow_active),
      .slow_select(slow_select),
`ifdef RAPT_FETCH_LOOKAHEAD
      .pmp_n1_fetch_fault(pmp_n1_fetch_fault),
      .pmp_n2_fetch_fault(pmp_n2_fetch_fault),
`ifdef RAPT_FETCH_WIDE
      .pmp_n3_fetch_fault(pmp_n3_fetch_fault),
      .pmp_n4_fetch_fault(pmp_n4_fetch_fault),
`endif
`endif
      .inst_lo(inst_lo),
      .inst_hi(inst_hi),
      .is_c(is_c),
      .current_bank_ready(current_bank_ready),
      .next_bank_ready(next_bank_ready),
      .first_half_ready(first_half_ready),
      .first_word_ready(first_word_ready),
      .sram_data_ready(sram_data_ready),
`ifdef RAPT_FETCH_LOOKAHEAD
      .lookahead_n1_addr(lookahead_n1_addr),
      .lookahead_n2_addr(lookahead_n2_addr),
      .inst_n1(ifu_l1i.inst_n1),
      .inst_n1_valid(ifu_l1i.inst_n1_valid),
      .inst_n2(ifu_l1i.inst_n2),
      .inst_n2_valid(ifu_l1i.inst_n2_valid),
      .n1_wraps(n1_wraps),
      .n2_wraps(n2_wraps),
      .hit_n2(hit_n2),
      .sram_n2_ready(sram_n2_ready),
`ifdef RAPT_FETCH_WIDE
      .lookahead_n3_addr(lookahead_n3_addr),
      .lookahead_n4_addr(lookahead_n4_addr),
      .inst_n3(ifu_l1i.inst_n3),
      .inst_n3_valid(ifu_l1i.inst_n3_valid),
      .inst_n4(ifu_l1i.inst_n4),
      .inst_n4_valid(ifu_l1i.inst_n4_valid),
      .n3_wraps(n3_wraps),
      .n4_wraps(n4_wraps),
      .hit_n3(hit_n3),
      .hit_n4(hit_n4),
      .sram_n3_ready(sram_n3_ready),
      .sram_n4_ready(sram_n4_ready),
`endif
`endif
      .fetch_data_ready(fetch_data_ready)
  );

  assign ifu_l1i.inst_n0 = slow_active ? slow_inst : (l1i_state == TRAP)
      ? 'h00000013 : {{inst_hi}, {inst_lo}};
  assign ifu_l1i.trap = slow_active ? slow_fault : (l1i_state == TRAP && rec_addr == ifu_l1i.pc);
  assign ifu_l1i.cause = slow_active ? slow_cause : cause;
  assign ifu_l1i.tval = slow_active ? slow_tval : `RAPT_PC_SEXT(XLEN, rec_tval);
`ifdef RAPT_H_EXTENSION
  assign ifu_l1i.gpf_gpa = slow_active ? slow_gpa : rec_gpa;
  assign ifu_l1i.gpf_ptw = slow_active ? slow_gptw : rec_gptw;
`endif
  // PMP and TLB page permissions must gate cache-hit delivery as well: without
  // this, a hit in IDLE streams the instruction to IFU the same cycle the FSM
  // transitions to TRAP, letting the forbidden fetch execute.
  assign ifu_l1i.valid = slow_active ? slow_result_valid : slow_select ? 1'b0
      : l1i_state == TRAP ? rec_addr == ifu_l1i.pc
      : (!pmp_fetch_fault && !(mmu_en && !vs_bare_fetch && pf_fetch_tlb)
          && fetch_data_ready && !wait_invalid);

  // --- L1I Refill / PTW / Trap Control FSM & Fetch PMA ---
  rapt_l1i_ctrl #(
      .XLEN(XLEN),
      .IFQ_SIZE(IFQ_SIZE),
      .L1I_LEN(L1I_LEN),
      .L1I_N_WAYS(L1I_N_WAYS),
      .L1iSize(L1iSize),
      .L1iWayW(L1iWayW),
      .RefillWords(RefillWords),
      .RefillIdxW(RefillIdxW),
      .PcW(PcW)
  ) u_ctrl (
      .clock(clock),
      .reset(reset),
      .cmu_bcast(cmu_bcast),
      .ifu_pc(ifu_l1i.pc),
      .fetch_pc(fetch_pc),
      .pc_ifu(pc_ifu),
      .pc_ifu_next(pc_ifu_next),
      .pc_ifu_next4(pc_ifu_next4),
      .fdip_head_pa(fdip_head_pa),
      .ifu_valid(ifu_l1i.valid),
      .ifu_consumed(ifu_l1i.consumed),
      .invalid_l1i(invalid_l1i),
      .flush_redirect_kills_fetch(flush_redirect_kills_fetch),
      .mmu_en(mmu_en),
      .vs_bare_fetch(vs_bare_fetch),
      .tlb_hit(tlb_hit),
      .l1_tlb_hit(l1_tlb_hit),
      .l1_pte_ok(l1_pte_ok),
      .l1_ppn_overflow(!rapt_pkg::tlb_ppn_fits(l1_itlb_ptag)),
      .pf_fetch_tlb(pf_fetch_tlb),
      .pf_fetch_ptw(pf_fetch_ptw),
      .pmp_fetch_pmp_fault(pmp_fetch_pmp_fault),
      .pmp_fetch_fault_lo(pmp_fetch_fault_lo),
      .pmp_iptw_fault(pmp_iptw_fault),
      .hit(hit),
      .hit_next(hit_next),
      .is_c(is_c),
      .addr_valid_r(addr_valid_r),
      .first_word_ready(first_word_ready),
      .sram_data_ready(sram_data_ready),
      .fetch_data_ready(fetch_data_ready),
      .slow_select(slow_select),
      .slow_active(slow_active),
      .cache_orphan(cache_orphan),
      .cache_cancel(cache_cancel),
      .cache_detached_q(cache_detached_q),
      .cache_ar_accept(cache_ar_accept),
      .cache_error_current(cache_error_current),
      .cache_error_second(cache_error_second),
      .bus_arburst(bus_arburst_w),
      .bus_ptw_rerr(l1i_bus.ptw_rerr),
      .raddr_valid(raddr_valid),
      .ifq_valid(ifq_valid),
      .l1i_fill_en(l1i_fill_en),
      .install_replace_q(install_replace_q),
      .idx_fetch(idx_fetch),
      .fill_way_calc(fill_way_calc),
      .fill_way_next_calc(fill_way_next_calc),
      .fill_way_pf_calc(fill_way_pf_calc),
      .l1i_pf_trigger(l1i_pf_trigger),
      .l1i_fdip_trigger(l1i_fdip_trigger),
      .overlap_handoff(overlap_handoff),
      .burst_inflight_q(burst_inflight_q),
      .burst_finishing(burst_finishing),
      .ptw_busy(ptw_busy),
      .ptw_cancel(ptw_cancel),
      .ptw_arvalid(ptw_arvalid),
      .ptw_done(ptw_done),
      .ptw_fault(ptw_fault),
      .ptw_access_fault(ptw_access_fault),
      .ptw_result_ptag(ptw_result_ptag),
`ifdef RAPT_H_EXTENSION
      .ptw_guest_fault(ptw_guest_fault),
      .ptw_fault_gpa(ptw_fault_gpa),
      .ptw_fault_ptw(ptw_fault_ptw),
      .rec_gpa(rec_gpa),
      .rec_gptw(rec_gptw),
`endif
      .l1i_state(l1i_state),
      .l1i_prefetch_active(l1i_prefetch_active),
      .l1i_addr(l1i_addr),
      .rec_addr(rec_addr),
      .rec_tval(rec_tval),
      .cause(cause),
      .fill_way_r(fill_way_r),
      .l1i_fill_issue_idx(l1i_fill_issue_idx),
      .wait_invalid(wait_invalid),
      .replace_bit(replace_bit),
      .pmp_fetch_fault(pmp_fetch_fault),
      .ptw_req(ptw_req)
  );

`ifdef RAPT_SVA_ACTIVE
  if (L1I_LINE_LEN >= 3) begin : g_check_probe
`ifdef RAPT_FETCH_LOOKAHEAD
    wire near_wrap = n1_wraps || n2_wraps;
    wire near_probe = (ifu_l1i.inst_n1_valid && n1_wraps) || (ifu_l1i.inst_n2_valid && n2_wraps);
`ifdef RAPT_FETCH_WIDE
    wire far_wrap = n3_wraps || n4_wraps;
    wire far_probe = (ifu_l1i.inst_n3_valid && n3_wraps) || (ifu_l1i.inst_n4_valid && n4_wraps);
`else
    wire far_wrap = 1'b0, far_probe = 1'b0;
`endif
`else
    wire near_wrap = 1'b0, near_probe = 1'b0;
    wire far_wrap = 1'b0, far_probe = 1'b0;
`endif
    wire wraps = next_crosses_line || near_wrap || far_wrap;
    wire demand_probe = !slow_select && next_crosses_line && (!mmu_en || tlb_hit);
    wire consumed_probe = demand_probe || near_probe || far_probe
        || l1i_pf_trigger || l1i_fdip_trigger;
    wire probe_matches = {addr_tag_next4, addr_idx_next4} == pf_probe_pa[PADDR_BITS-1:LineOffBits];
    `RAPT_SVA_IMPLY(clock, reset, L1I_WRAP_IN_LAST_QUAD, wraps, quad_end)
    `RAPT_SVA_IMPLY(clock, reset, L1I_VIPT_NEXT4_EQUIVALENCE, consumed_probe, probe_matches)
  end
`endif

  // Attribute the same pre-edge L1I conditions observed by IFU. A current-word
  // miss under translation enters RD_A before RD_0, so the refill-start probe
  // must fire in RD_A (not prematurely in IDLE). This also counts a real cache
  // miss following an ITLB walk without classifying every ITLB miss as an L1I
  // miss.
  logic pmu_refill_start_current;
  logic pmu_refill_start_next;
  assign pmu_refill_start_current =
      (((l1i_state == IDLE) && !mmu_en) || (l1i_state == RD_A))
      && fetch_addr_valid && !invalid_l1i && !wait_invalid
      && !cmu_bcast.flush_pipe && (!mmu_en || tlb_hit) && !pmp_fetch_fault
      && sram_data_ready && !hit;
  assign pmu_refill_start_next =
      ((l1i_state == IDLE) || (l1i_state == RD_A))
      && fetch_addr_valid && !invalid_l1i && !wait_invalid
      && !cmu_bcast.flush_pipe && (!mmu_en || tlb_hit) && !pmp_fetch_fault
      && sram_data_ready && hit && !hit_next;

  always_ff @(posedge clock) begin
    if (reset) begin
      pmu_l1i_refill_active <= 1'b0;
      pmu_l1i_sram_warmup <= 1'b0;
      pmu_l1i_tag_miss <= 1'b0;
      pmu_l1i_nextword_miss <= 1'b0;
      pmu_l1i_refill_start_line_miss <= 1'b0;
      pmu_l1i_refill_start_current_hole <= 1'b0;
      pmu_l1i_refill_start_next_line_miss <= 1'b0;
      pmu_l1i_refill_start_next_hole <= 1'b0;
    end else begin
      pmu_l1i_refill_active <= (l1i_state == RD_A) || (l1i_state == RD_0)
                            || (l1i_state == RD_1) || (l1i_state == FINA)
                            || (l1i_state == PTWAIT);
      pmu_l1i_sram_warmup <= (l1i_state == IDLE) && fetch_addr_valid
                           && !invalid_l1i && !wait_invalid
                           && (!mmu_en || tlb_hit) && !pmp_fetch_fault
                           && hit && (hit_next || is_c) && !sram_data_ready;
      pmu_l1i_tag_miss <= (l1i_state == IDLE) && fetch_addr_valid
                        && !invalid_l1i && !wait_invalid
                        && (!mmu_en || tlb_hit) && !pmp_fetch_fault
                        && sram_data_ready && !hit;
      pmu_l1i_nextword_miss <= (l1i_state == IDLE) && fetch_addr_valid
                             && !invalid_l1i && !wait_invalid
                             && (!mmu_en || tlb_hit) && !pmp_fetch_fault
                             && sram_data_ready && hit && !hit_next;
      // These are the current-word and next-word conditions that start RD_0,
      // including the translated-address recheck in RD_A.
      // Split them by whether a matching line tag already exists: a matching
      // tag with an invalid word is a partial-fill sector hole; no matching
      // tag is a cold/conflict line miss.
      pmu_l1i_refill_start_line_miss <= pmu_refill_start_current && !(|way_tag_match);
      pmu_l1i_refill_start_current_hole <= pmu_refill_start_current && (|way_tag_match);
      pmu_l1i_refill_start_next_line_miss <= pmu_refill_start_next && !(|way_tag_match_next);
      pmu_l1i_refill_start_next_hole <= pmu_refill_start_next && (|way_tag_match_next);
    end
  end

endmodule
/* verilator lint_on PINCONNECTEMPTY */
