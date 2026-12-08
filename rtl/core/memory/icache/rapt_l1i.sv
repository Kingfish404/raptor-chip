`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

/* verilator lint_off PINCONNECTEMPTY */
module rapt_l1i #(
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
  typedef enum logic [2:0] {
    IDLE   = 3'b000,
    PTWAIT = 3'b100,  // waiting for PTW to complete
    TRAP   = 3'b101,
    RD_A   = 3'b001,  // re-check hit after PTW/MMU
    RD_0   = 3'b010,
    RD_1   = 3'b110,
    FINA   = 3'b111
  } l1i_state_t;

  l1i_state_t l1i_state;

  localparam int unsigned LineWords = int'(L1I_LINE_SIZE);
  // Never permit a refill to cross the configured cache-line boundary. This
  // keeps VFLAGS experiments safe for the 16B small/formal presets too.
  localparam int unsigned RefillWords = (`RAPT_L1I_REFILL_WORDS < LineWords)
                                     ? `RAPT_L1I_REFILL_WORDS : LineWords;
  localparam int unsigned RefillIdxW = (RefillWords <= 1) ? 1 : $clog2(RefillWords);
  localparam int unsigned RefillBytes = RefillWords * 4;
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
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off UNUSEDSIGNAL */
  logic raddr_valid;
  logic [XLEN-1:0] pc_ifu;
  logic [XLEN-1:0] vaddr;
  logic invalid_l1i;

  logic is_c;
  logic [15:0] inst_lo, inst_hi;
  logic [XLEN-1:0] pc_ifu_next;
  logic [XLEN-1:0] l1i_addr;
  logic [PcW-1:0] rec_addr;
  logic [PcW-1:0] rec_tval;
  logic [XLEN-1:0] fetch_addr;
  // Cache size/tag parameters and per-way line-level tag arrays.
  localparam unsigned L1iSize = 2 ** L1I_LEN;
  localparam unsigned L1iTagW = PADDR_BITS - L1I_LEN - L1I_LINE_LEN - 2;
  if (PADDR_BITS > XLEN || PADDR_BITS <= L1I_LEN + L1I_LINE_LEN + 2) begin : g_invalid_paddr_width
    $error("L1I physical address width must fit its request and cache geometry");
  end
  localparam unsigned L1iWayW = L1I_N_WAYS > 1 ? $clog2(L1I_N_WAYS) : 1;
  // Tag validity owns reset/fence.i liveness. Word masks have one refill
  // writer per way; a matching live tag qualifies every mask use.
  logic [L1I_LINE_SIZE-1:0] valid_curr[L1I_N_WAYS], valid_next[L1I_N_WAYS];
  logic [L1I_LINE_SIZE-1:0] valid_next4[L1I_N_WAYS];

  // Per-way data SRAM bank signals.
  logic [31:0] data_bank_rdata[L1I_N_WAYS][L1I_LINE_SIZE];

  // Per-way tag reads for the current line and pc+4.
  logic [L1iTagW-1:0] tag_rdata_curr[L1I_N_WAYS];
  logic [L1iTagW-1:0] tag_rdata_next4[L1I_N_WAYS];
  logic [L1I_N_WAYS-1:0] tag_valid_curr, tag_valid_next4;
  logic [L1I_N_WAYS-1:0] fill_tag_match;
  logic [L1I_LINE_SIZE-1:0] fill_word_mask;

  // Way hit logic
  logic [L1I_N_WAYS-1:0] way_hit, way_hit_next;
  logic [L1I_N_WAYS-1:0] way_tag_match, way_tag_match_next, way_tag_match_next4;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [L1iWayW-1:0] hit_way_sel, hit_next_way_sel;
  /* verilator lint_on UNUSEDSIGNAL */

  // Replacement: NRU for >2 ways, toggle for 2-way
  logic [L1iSize-1:0] replace_bit;
  logic [L1iWayW-1:0] fill_way_r;
  logic [L1iWayW-1:0] fill_way_calc, fill_way_next_calc;

  logic [L1iTagW-1:0] addr_tag;
  logic [L1I_LEN-1:0] addr_idx;
  logic [L1I_LINE_LEN-1:0] addr_offset;

  logic [L1I_LEN-1:0] addr_idx_next;
  logic [L1I_LINE_LEN-1:0] addr_offset_next;

  logic [L1iTagW-1:0] addr_tag_next4, demand_tag_next4;
  logic [L1I_N_WAYS-1:0] demand_match_next4;

  logic [L1iTagW-1:0] tag_fetch;
  logic [L1I_LEN-1:0] idx_fetch;
  logic [L1I_LINE_LEN-1:0] offset_fetch;

  logic hit, hit_next;
  logic fetch_addr_valid;
  logic wait_invalid;

  // A predicted target can hide the synchronous data-SRAM latency by using
  // the next read slot. For a VIPT-safe geometry every SRAM index bit lies in
  // the 4 KiB page offset, so a virtual target is also safe under translation;
  // the physical tag is still checked only after the normal TLB lookup. Large
  // PIPT-style configurations retain the physical-address-only behavior.
  localparam bit L1iViptSafe = (L1I_LEN + L1I_LINE_LEN + 2) <= 12;
  logic target_read_ahead;
  logic [L1I_LEN-1:0] sram_read_idx;
  logic [L1I_LEN-1:0] sram_read_idx_next;
  logic [L1I_LEN-1:0] sram_read_idx_next4;
  logic [L1I_LINE_LEN-1:0] sram_read_offset;
  logic [L1I_LINE_LEN-1:0] sram_read_offset_next;
  logic sram_read_half;

  logic mmu_en;
  logic tlb_hit;
  logic [XLEN-1:10] itlb_ptag;
  logic [6:0] itlb_pte;
  logic [11:0] tlb_offset;

  logic [XLEN-1:0] cause;

  logic [$clog2(IFQ_SIZE)-1:0] ifq_head;
  logic [$clog2(IFQ_SIZE)-1:0] ifq_tail;
  logic [IFQ_SIZE-1:0] ifq_valid;
  // All outstanding cache words belong to one refill; FINA/recovery drains
  // it before another starts. Keep one full upper transport address and a
  // word offset per slot, retaining exact error/owner matching on RV64.
  localparam int IfqBaseLsb = RefillIdxW + 2;
  logic [XLEN-1:IfqBaseLsb] ifq_base_addr;
  logic [RefillIdxW-1:0] ifq_word_offset[IFQ_SIZE];
  /* verilator lint_on UNUSEDSIGNAL */

  // PTW instance signals
  logic ptw_req;
  /* verilator lint_off UNUSEDSIGNAL */
  logic ptw_busy;
  /* verilator lint_on UNUSEDSIGNAL */
  logic ptw_done, ptw_fault, ptw_access_fault;
  logic ptw_arvalid;
  logic [XLEN-1:0] ptw_araddr;
  logic [XLEN-1:10] ptw_result_ptag;
  logic [XLEN-1:12] ptw_result_vtag;
  logic [6:0] ptw_result_pte;
  logic pmp_iptw_fault;  // forward-declared; driven by u_pmp_iptw below

  logic l1i_fill_en;
  logic l1i_tag_valid_set;
  logic cache_ar_accept;
  logic l1i_tag_inv;
  logic ifq_push_en;
  logic cache_detached_q, install_stale_q;
  logic install_valid_q, install_replace_q;
  logic [PADDR_BITS-1:2] install_addr_q;
  logic [L1I_LEN-1:0] install_valid_idx_q;
  logic [L1I_LINE_LEN-1:0] install_valid_off_q;
  logic [XLEN-1:0] cache_refill_addr;
  logic [L1iWayW-1:0] install_way_q;
  logic [63:0] install_data_q;
  logic install_pair_q;

  assign mmu_en = csr_bcast.immu_en;
  assign pc_ifu = mmu_en ? XLEN'({itlb_ptag, tlb_offset}) : rapt_pkg::canonical_paddr(fetch_pc);
  assign invalid_l1i = ifu_l1i.invalid;
  assign pc_ifu_next = pc_ifu + 2;

  // +4 lookahead: when the fetch stride is +4 (32-bit insn or dual C-pair),
  // the SRAM bank that will be needed next cycle is the one for pc+4, not
  // pc+2.  Pre-reading this address in idle banks eliminates the 1-cycle
  // SRAM-ready bubble that otherwise occurs at every cache-line crossing.
  // Only the index/tag bits of pc_ifu_next4 are consumed; the byte-offset
  // bits feed nothing because the SRAM banks are word-aligned by construction.
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0] pc_ifu_next4;
  logic [XLEN-1:0] pc_ifu_next6;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [L1I_LEN-1:0] addr_idx_next4;

  // --- PMP check on fetch physical address (instruction access-fault) ---
  // `pc_ifu` already multiplexes between the bare PC and the MMU-translated
  // physical address (post-TLB-hit), so we can pass it directly.  The FSM
  // only samples `pmp_fetch_fault` in states where `pc_ifu` is meaningful
  // (bare mode: always; MMU: after tlb_hit).
  logic pmp_fetch_fault_lo;
  logic pmp_fetch_pmp_fault;
  logic pmp_fetch_fault;

  logic quad_end;
  if (L1I_LINE_LEN >= 3) begin : g_quad_end
    assign quad_end = &addr_offset[L1I_LINE_LEN-1:2];
  end else begin : g_quad_end_narrow
    assign quad_end = &addr_offset;
  end
  localparam bit Burst64Capable = (XLEN == 64) && (L1I_LINE_LEN >= 4);
  localparam bit L1iPrefetchEnable = (`RAPT_L1I_PREFETCH != 0) && (L1I_LINE_LEN >= 3);
  // --- Lightweight 8-entry pure-DFF FDIP Target Prefetch Queue ---
  // Captures predicted cross-line branch/jump targets from IFU and probes L1I
  // tags via the idle next4 port when !quad_end, launching background refills
  // with hit-under-prefetch enabled.
  localparam int FdipDepth = 8;
  localparam int FdipBits = $clog2(FdipDepth);
  localparam int LineOffBits = L1I_LINE_LEN + 2;
  localparam int SectorOffBits = (RefillBytes < (4 * L1I_LINE_SIZE)) ? $clog2(
      RefillBytes
  ) : LineOffBits;
  localparam int FdipTagW = PcW - SectorOffBits;
  logic [PcW-1:SectorOffBits] fdip_q_line[FdipDepth];
  logic [FdipBits-1:0] fdip_head, fdip_tail;
  logic [FdipBits:0] fdip_count;
  logic [PcW-1:SectorOffBits] fdip_last_line_q;
  logic fdip_last_valid_q;

  wire fdip_burst_align = Burst64Capable && l1i_bus.burst_capable && (SectorOffBits < 6);
  wire [PcW-1:SectorOffBits] fdip_unit_mask = fdip_burst_align
      ? ~FdipTagW'(63 >> SectorOffBits) : '1;
  wire room = fdip_count < (FdipBits + 1)'(FdipDepth);
  assign ifu_l1i.fdip_ready = L1iPrefetchEnable && room && (l1i_state inside {RD_0, RD_1, FINA});
  wire walk_valid = `RAPT_FDIP_RUNAHEAD != 0 && ifu_l1i.fdip_valid;
  wire [PcW-1:SectorOffBits] fdip_hint = walk_valid ? ifu_l1i.fdip_pc[PcW-1:SectorOffBits]
      : ifu_l1i.prefetch_pc[PcW-1:SectorOffBits];
  wire [PcW-1:SectorOffBits] fdip_in_line = fdip_hint & fdip_unit_mask;
  wire [PcW-1:SectorOffBits] curr_v_line = ifu_l1i.pc[PcW-1:SectorOffBits] & fdip_unit_mask;
  wire fdip_enq = L1iPrefetchEnable && (walk_valid || ifu_l1i.prefetch_valid)
      && (fdip_in_line != curr_v_line)
      && (!fdip_last_valid_q || (fdip_in_line != (fdip_last_line_q & fdip_unit_mask)))
      && room;
  wire fdip_head_valid = (fdip_count != '0);
  wire [PcW-1:SectorOffBits] fdip_head_sec = fdip_q_line[fdip_head] & fdip_unit_mask;
  wire [PcW-1:0] fdip_head_pc = {fdip_head_sec, {SectorOffBits{1'b0}}};
  wire [XLEN-1:0] fdip_head_va = `RAPT_PC_SEXT(XLEN, fdip_head_pc);
  wire fdip_same_page = (fdip_head_va[XLEN-1:12] == fetch_pc[XLEN-1:12]);
  logic fdip_xlate_hit, fdip_xlate_allowed;
  logic [PADDR_BITS-1:12] fdip_ppn;
  wire [XLEN-1:0] fdip_head_pa = mmu_en
      ? XLEN'({fdip_ppn, fdip_head_va[11:0]}) : rapt_pkg::canonical_paddr(fdip_head_va);
  wire fdip_probe_active = L1iPrefetchEnable && !quad_end && fdip_head_valid
      && (!mmu_en || (tlb_hit && fdip_xlate_hit));
  localparam int TagLsb = L1I_LEN + LineOffBits;
  wire next_crosses_line = fetch_pc[1] && (&addr_offset);
  function automatic logic [XLEN-1:0] next4_address(input logic [XLEN-1:0] addr,
                                                    input logic last_quad);
    if (L1I_LINE_LEN >= 3 && last_quad)
      return {addr[XLEN-1:LineOffBits] + 1'b1, {LineOffBits{1'b0}}};
    return addr + XLEN'(4);
  endfunction
  wire [XLEN-1:0] pf_probe_pa = fdip_probe_active ? fdip_head_pa : next4_address(pc_ifu, quad_end);
  logic l1i_pf_same_page;
  if (L1iViptSafe && L1I_LINE_LEN >= 3) begin : g_vipt_next4
    wire [12:0] fetch_next4_va_low = quad_end
        ? {({1'b0, fetch_pc[11:LineOffBits]} + 1'b1), {LineOffBits{1'b0}}}
        : {1'b0, fetch_pc[11:0]} + 13'd4;
    // The idle port may probe any queued index. FDIP consumes it only after
    // translation succeeds. Wrapping demand words own it in the last quad.
    wire fdip_idx_steer = L1iPrefetchEnable && !quad_end && fdip_head_valid;
    wire [11:0] probe_offset = fdip_idx_steer ? fdip_head_va[11:0] : fetch_next4_va_low[11:0];
    wire [PADDR_BITS-1:0] mmu_probe_pa = {pc_ifu[PADDR_BITS-1:12], probe_offset};
    wire [XLEN-1:0] bare_next4_pa = next4_address(rapt_pkg::canonical_paddr(fetch_pc), quad_end);
    wire [XLEN-1:0] bare_probe_pa = fdip_idx_steer ? fdip_head_va : bare_next4_pa;
    assign addr_idx_next4 = probe_offset[TagLsb-1:LineOffBits];
    assign addr_tag_next4 = mmu_en ? (fdip_idx_steer ? fdip_head_pa[PADDR_BITS-1:TagLsb]
                                                   : mmu_probe_pa[PADDR_BITS-1:TagLsb])
                                   : bare_probe_pa[PADDR_BITS-1:TagLsb];
    assign pc_ifu_next4 = mmu_en ? {pc_ifu[XLEN-1:12], fetch_next4_va_low[11:0]} : bare_next4_pa;
    assign demand_tag_next4 = pc_ifu_next4[PADDR_BITS-1:TagLsb];
    assign l1i_pf_same_page = !fetch_next4_va_low[12];
  end else begin : g_physical_next4
    assign addr_idx_next4 = pf_probe_pa[TagLsb-1:LineOffBits];
    assign addr_tag_next4 = pf_probe_pa[PADDR_BITS-1:TagLsb];
    assign pc_ifu_next4 = next4_address(pc_ifu, quad_end);
    assign demand_tag_next4 = addr_tag_next4;
    assign l1i_pf_same_page = pc_ifu_next4[XLEN-1:12] == pc_ifu[XLEN-1:12];
  end
  assign pc_ifu_next6 = pc_ifu + 6;
  assign tlb_offset = fetch_pc[11:0];

  assign addr_tag = pc_ifu[PADDR_BITS-1:TagLsb];
  assign addr_idx = L1iViptSafe ? fetch_pc[TagLsb-1:LineOffBits] : pc_ifu[TagLsb-1:LineOffBits];
  assign addr_offset = L1iViptSafe ? fetch_pc[LineOffBits-1:2] : pc_ifu[LineOffBits-1:2];
  assign addr_offset_next = addr_offset + L1I_LINE_LEN'(fetch_pc[1]);
  assign addr_idx_next = addr_idx + L1I_LEN'(next_crosses_line);

  assign fetch_addr = {ifq_base_addr, ifq_word_offset[ifq_tail], 2'b00};
  assign tag_fetch = install_addr_q[PADDR_BITS-1:L1I_LEN+L1I_LINE_LEN+2];
  assign offset_fetch = install_addr_q[L1I_LINE_LEN+2-1:2];
  assign idx_fetch = install_addr_q[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];

  assign fetch_addr_valid = csr_bcast.immu_en || rapt_pkg::addr_cacheable(pc_ifu);
  assign raddr_valid = rapt_pkg::addr_executable(l1i_addr, 4'd3);
  // A speculative SRAM read cannot publish a packet. Redirects steer SRAM
  // immediately; predicted-successor read-ahead steers only after the current
  // PC's SRAM banks are already warmed in IDLE (registered state only).
  logic addr_valid_r;
  logic [L1I_LEN-1:0] window_read_index[L1I_LINE_SIZE];
  logic window_read_valid[L1I_LINE_SIZE];
`ifdef RAPT_FETCH_LOOKAHEAD
`ifdef RAPT_FETCH_WIDE
  localparam int WindowPorts = 6;
`else
  localparam int WindowPorts = 4;
`endif
`else
  localparam int WindowPorts = 2;
`endif
  logic [L1I_LINE_LEN-1:0] port_offset[WindowPorts];
  logic [31:0] port_word[WindowPorts];
  logic [L1I_LEN-1:0] port_index[WindowPorts];
  logic port_valid[WindowPorts];
  logic l1i_prefetch_active;
  logic l1i_pf_page_pmp_uniform;
  logic [L1iWayW-1:0] fill_way_pf_calc;
  logic current_bank_ready, next_bank_ready;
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
  logic sram_quad_end;
  if (L1I_LINE_LEN >= 3) begin : g_sram_quad_end
    assign sram_quad_end = &sram_read_offset[L1I_LINE_LEN-1:2];
  end else begin : g_sram_quad_end_narrow
    assign sram_quad_end = &sram_read_offset;
  end
  assign sram_read_offset_next = sram_read_offset + L1I_LINE_LEN'(sram_read_half);
  assign sram_read_idx_next = sram_read_idx + L1I_LEN'(sram_read_half && (&sram_read_offset));
  assign sram_read_idx_next4 = sram_read_idx + L1I_LEN'(sram_quad_end);

  // Pipeline tracking: valid address was presented in previous cycle
  always_ff @(posedge clock) begin
    if (reset) addr_valid_r <= 1'b0;
    else
      addr_valid_r <= fetch_addr_valid && !invalid_l1i && !wait_invalid
                        && (l1i_state == IDLE || l1i_state == RD_A || l1i_state == FINA
                            || l1i_prefetch_active);
  end

  // A refill either sets its word or replaces the line's whole mask.
  // Bit enables express that directly, without a third mask read port or
  // a full-vector read/modify/write path. Tag validity owns bulk clears.
  for (genvar w = 0; w < L1I_N_WAYS; w++) begin : g_valid_way
    wire fill_write = l1i_fill_en && install_way_q == L1iWayW'(w);
    for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_word
      logic words[L1iSize];
      wire selected_word = install_valid_off_q == L1I_LINE_LEN'(word_idx)
          || (install_pair_q && install_valid_off_q == L1I_LINE_LEN'(word_idx & ~1));
      always_ff @(posedge clock) begin
        if (fill_write && (!fill_tag_match[w] || selected_word))
          words[install_valid_idx_q] <= selected_word;
      end
      assign valid_curr[w][word_idx] = words[addr_idx];
      assign valid_next4[w][word_idx] = words[addr_idx_next4];
    end
    assign valid_next[w] = next_crosses_line ? valid_next4[w] : valid_curr[w];
`ifdef RAPT_SVA_ACTIVE
    logic [L1I_LINE_SIZE-1:0] reference_words[L1iSize];
    logic mask_curr_matches, mask_next_matches;
    always_ff @(posedge clock) begin
      if (fill_write)
        reference_words[idx_fetch] <= fill_tag_match[w]
          ? reference_words[idx_fetch] | fill_word_mask : fill_word_mask;
    end
    assign mask_curr_matches = valid_curr[w] == reference_words[addr_idx];
    assign mask_next_matches = valid_next4[w] == reference_words[addr_idx_next4];
    `RAPT_SVA_IMPLY(clock, reset, L1I_WORD_MASK_CURRENT, tag_valid_curr[w], mask_curr_matches)
    `RAPT_SVA_IMPLY(clock, reset, L1I_WORD_MASK_NEXT, tag_valid_next4[w], mask_next_matches)
`endif
  end

  // --- L1I Tag Comparison (N-way set-associative, line-level tags) ---
  generate
    for (genvar w = 0; w < L1I_N_WAYS; w++) begin : gen_way_hit
      assign way_tag_match[w] = tag_valid_curr[w] && (tag_rdata_curr[w] == addr_tag);
      assign way_tag_match_next4[w] = tag_valid_next4[w] && tag_rdata_next4[w] == addr_tag_next4;
      // Wrapped demand words own the next-line port. Compare their tag in
      // parallel with FDIP translation, which only steers non-wrapping probes.
      assign demand_match_next4[w] = tag_valid_next4[w] && tag_rdata_next4[w] == demand_tag_next4;
      assign way_tag_match_next[w] = next_crosses_line ? demand_match_next4[w] : way_tag_match[w];
      assign way_hit[w] = way_tag_match[w] && valid_curr[w][addr_offset];
      assign way_hit_next[w] = way_tag_match_next[w] && valid_next[w][addr_offset_next];
    end
  endgenerate
  always_comb begin
    hit_way_sel = '0;
    for (int w = int'(L1I_N_WAYS) - 1; w >= 0; w--) if (way_hit[w]) hit_way_sel = L1iWayW'(w);
    hit_next_way_sel = '0;
    for (int w = int'(L1I_N_WAYS) - 1; w >= 0; w--)
    if (way_hit_next[w]) hit_next_way_sel = L1iWayW'(w);
  end
  // Independent replacement queries for the current and crossing line.
  logic [L1iWayW-1:0] fill_victims[2];
  rapt_cache_fill_select #(
      .Ways(L1I_N_WAYS)
  ) u_fill_current (
      .match_way(way_tag_match),
      .valid_way(tag_valid_curr),
      .victim(fill_victims[0]),
      .selected(fill_way_calc)
  );
  rapt_cache_fill_select #(
      .Ways(L1I_N_WAYS)
  ) u_fill_next (
      .match_way(way_tag_match_next),
      .valid_way(next_crosses_line ? tag_valid_next4 : tag_valid_curr),
      .victim(fill_victims[1]),
      .selected(fill_way_next_calc)
  );
  rapt_cache_fill_select #(
      .Ways(L1I_N_WAYS)
  ) u_fill_pf (
      .match_way(way_tag_match_next4),
      .valid_way(tag_valid_next4),
      .victim(fill_victims[1]),
      .selected(fill_way_pf_calc)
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
  wire [8:0] itlb_asid = csr_bcast.virt
      ? (csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0)
      : csr_bcast.satp_asid;
  wire hgatp_itlb_flush = csr_bcast.hgatp_flush;
`else
  wire vs_bare_fetch = 1'b0;
  wire [1:0] itlb_mode = 2'b00;
  wire [8:0] itlb_asid = csr_bcast.satp_asid;
  wire hgatp_itlb_flush = 1'b0;
`endif
  logic slow_read, slow_ptw;
  logic [XLEN-1:0] slow_read_addr, slow_ptw_addr;
  logic [1:0] slow_read_pbmt;
  localparam bit SharedFetchPmp = `RAPT_PMP_GRANULARITY_LOG2 >= 12;
  logic [XLEN-1:0] slow_pmp_addr;
  logic [3:0] slow_pmp_size_m1;
  logic [1:0] slow_pmp_priv;
  logic slow_pmp_read, slow_pmp_fault, slow_pmp_read_fault;
  localparam int MaxPending  = (IFQ_SIZE > 8) ? int'(IFQ_SIZE) : 8;
  localparam int PendingBits = $clog2(MaxPending + 1) + 1;
  logic [PendingBits-1:0] cache_pending;
  logic cache_issue, cache_return, cache_orphan, cache_cancel;
  logic burst64_mode;
  logic overlap_request, overlap_handoff;
  logic l1i_fdip_trigger;
  logic burst_inflight_q;
  logic burst_finishing;
  logic burst_install_en;
  logic [PADDR_BITS-1:2] burst_install_paddr;
  logic burst_first_q;
  logic [L1iWayW-1:0] burst_way_q;
  logic burst_resp_owned;
  logic burst_req_match_curr;
  logic burst_req_match_next;
  // Same-context flush_redirect repeats the flush_pipe prefetch PC. Keep that
  // read. Privilege, SATP, PMP, fence.i, and sfence still cancel here.
  wire flush_redirect_kills_fetch = cmu_bcast.flush_redirect && !cmu_bcast.fetch_context_stable;
  assign cache_cancel = invalid_l1i || cmu_bcast.flush_pipe || flush_redirect_kills_fetch
      || (l1i_prefetch_active && (pmp_flush || hgatp_itlb_flush || cmu_bcast.sfence_valid
          || cmu_bcast.fence_time));
  logic [1:0] itlb_pbmt;

  assign hit = !slow_active && !slow_select && (!invalid_l1i && !wait_invalid)
    && (mmu_en ? tlb_hit : 1'b1)
    && (l1i_state == IDLE || l1i_prefetch_active || rec_addr == ifu_l1i.pc)
    && |way_hit;
  assign hit_next = (!invalid_l1i && !wait_invalid) && (mmu_en ? tlb_hit : 1'b1) && |way_hit_next;

  assign cache_issue = !slow_active && l1i_bus.arvalid && l1i_bus.rready && !l1i_bus.ar_ptw;
  assign cache_return = !slow_active && l1i_bus.rvalid;
  assign cache_orphan = (cache_detached_q && (cache_pending != 0))
      || ((l1i_state == IDLE) && burst_inflight_q);
  wire [PendingBits-1:0] issue_beats =
      l1i_bus.arburst ? PendingBits'((XLEN == 64) ? 8 : 2) : PendingBits'(1);
  always_ff @(posedge clock) begin
    if (reset) cache_pending <= 0;
    else
      cache_pending <= cache_pending
        + (cache_issue ? issue_beats : PendingBits'(0))
        - (cache_return ? PendingBits'(1) : PendingBits'(0));
  end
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
  assign slow_data = slow_read_addr[2] ? l1i_bus.rdata[63:32] : l1i_bus.rdata[31:0];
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
`ifdef RAPT_H_EXTENSION
      .guest_en(csr_bcast.virt),
      .vs_en(csr_bcast.vsatp_en),
      .vsatp_ppn(csr_bcast.vsatp_ppn),
      .g_en(csr_bcast.hgatp_en),
      .hgatp_ppn(csr_bcast.hgatp_ppn),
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
      .bus_rdata(l1i_bus.rdata)
  );

  // Bus mux: PTW takes priority over cache fill
  // An L2 cache allocates whole L2 lines; a fetch whose L2 line is not
  // PMP-uniform must not allocate one.
  logic downstream_pmp_uniform;
  if (!L2Cache || L2LineOffset <= `RAPT_PMP_GRANULARITY_LOG2) begin : g_downstream_page
    assign downstream_pmp_uniform = 1'b1;
  end else begin : g_downstream_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(L2LineOffset)
    ) u_l2_pmp (
        .addr(l1i_bus.araddr),
        .state(pmp_state),
        .uniform_o(downstream_pmp_uniform)
    );
  end
  wire [XLEN-1:0] i_ptw_first = l1i_bus.araddr & ~XLEN'((1 << L2LineOffset) - 1);
  wire [XLEN-1:0] i_ptw_last = l1i_bus.araddr | XLEN'((1 << L2LineOffset) - 1);
  wire i_ptw_alloc_safe = L2Cache && rapt_pkg::refill_ram_span(i_ptw_first, i_ptw_last);
  assign l1i_bus.noallocate = (l1i_bus.ar_ptw && !i_ptw_alloc_safe) || !downstream_pmp_uniform;
  assign cache_refill_addr = burst64_mode ? {l1i_addr[XLEN-1:6], 6'b0}
      : (RefillWords == 2)
        ? ((l1i_state == RD_0) ? (l1i_addr & ~'h4) : (l1i_addr | 'h4))
        : ((l1i_addr & ~XLEN'(RefillBytes - 1)) + (XLEN'(l1i_fill_issue_idx) << 2));
  // In FINA only a reserved FDIP burst can request the cache AR channel.
  // Present its address while the permission and tag checks qualify ARVALID.
  wire overlap_slot = Burst64Capable && `RAPT_FDIP_RUNAHEAD != 0 && `RAPT_FDIP_OVERLAP != 0
      && l1i_state == FINA;
  assign l1i_bus.araddr = slow_active ? (slow_ptw ? slow_ptw_addr : slow_read_addr) : ptw_arvalid
    ? ptw_araddr
    : overlap_slot ? {fdip_head_pa[XLEN-1:6], 6'b0} : cache_refill_addr;
  assign l1i_bus.arvalid = slow_active ? (slow_ptw || slow_read) : ptw_arvalid
    ? !pmp_iptw_fault
    : overlap_request || (!cache_cancel && raddr_valid && ((RefillWords == 2)
      ? (l1i_state == RD_0 || l1i_state == RD_1)
      : (l1i_state == RD_0)));
  assign l1i_bus.ar_ptw = slow_active ? slow_ptw : ptw_arvalid;

  assign l1i_bus.rpbmt = slow_active && !slow_ptw ? slow_read_pbmt : 2'b00;
  assign l1i_bus.arburst = !slow_active && !ptw_arvalid && (burst64_mode || overlap_slot);
  assign l1i_bus.arburst64 = l1i_bus.arburst;

  if (Burst64Capable) begin : g_burst64
    localparam int BurstLineGuard = (L2Cache && (L2LineOffset > 6)) ? L2LineOffset : 6;
    logic b64_pmp_uniform;
    if (BurstLineGuard <= `RAPT_PMP_GRANULARITY_LOG2) begin : g_b64_pmp_page
      assign b64_pmp_uniform = 1'b1;
    end else begin : g_b64_pmp_fine
      rapt_pmp_line_uniform #(
          .XLEN(XLEN),
          .LineOffset(BurstLineGuard)
      ) u_b64_pmp (
          .addr({l1i_addr[XLEN-1:6], 6'b0}),
          .state(pmp_state),
          .uniform_o(b64_pmp_uniform)
      );
    end
    wire [XLEN-1:0] b64_base = {l1i_addr[XLEN-1:6], 6'b0};
    wire [XLEN-1:0] b64_last = {l1i_addr[XLEN-1:6], 6'h3f};
    wire b64_in_ram = rapt_pkg::refill_ram_span(b64_base, b64_last);
    assign burst64_mode = l1i_bus.burst_capable && b64_in_ram && b64_pmp_uniform;

    logic b64_inflight_q, b64_first_q;
    logic [XLEN-1:6] b64_base_q;
    logic [L1iWayW-1:0] b64_way_q;
    logic [3:0] b64_rx_cnt_q;
    logic next_valid_q, background_q;
    // The immediate SRAM steering hint may be a cold packet fallthrough.
    // Only predictions admitted by the lookahead walker can overlap demand.
    logic [FdipDepth-1:0] fdip_walk_entry;
    always_ff @(posedge clock) if (fdip_enq) fdip_walk_entry[fdip_tail] <= walk_valid;
    logic [PADDR_BITS-1:6] next_base_q;
    logic [L1iWayW-1:0] next_way_q;
    wire b64_start = cache_ar_accept && l1i_bus.arburst && !overlap_request;
    // L1I responses share one ordered bus ID. Reserve a second destination
    // before issuing its AR. Never reserve a victim in the active fill's set.
    wire [XLEN-1:0] pf_end = fdip_head_pa | XLEN'(63);
    wire other_set = fdip_head_pa[TagLsb-1:LineOffBits] != b64_base_q[TagLsb-1:LineOffBits];
    wire demand_served = !background_q || (hit && hit_next)
        || b64_base_q == pc_ifu[XLEN-1:6];
    assign overlap_request = `RAPT_FDIP_RUNAHEAD != 0 && `RAPT_FDIP_OVERLAP != 0
        && BurstLineGuard <= `RAPT_PMP_GRANULARITY_LOG2 && l1i_bus.burst_capable
        && l1i_state == FINA && b64_inflight_q && b64_rx_cnt_q < 7 && !next_valid_q
        && !cache_detached_q && !slow_select && !slow_active && !ptw_arvalid && other_set
        && fdip_walk_entry[fdip_head] && demand_served && l1i_fdip_trigger
        && rapt_pkg::refill_ram_span(fdip_head_pa, pf_end);
    assign overlap_handoff = next_valid_q && cache_return && b64_rx_cnt_q == 7;
    wire reserve = overlap_request && cache_ar_accept;
    always_ff @(posedge clock) begin
      if (reset || overlap_handoff) next_valid_q <= 1'b0;
      else if (reserve) next_valid_q <= 1'b1;
      if (reserve) begin
        next_base_q <= fdip_head_pa[PADDR_BITS-1:6];
        next_way_q <= fill_way_pf_calc;
      end
    end
    wire b64_beat_fire = cache_return && b64_inflight_q && (b64_rx_cnt_q < 4'd8);
    wire [2:0] b64_beat_idx = b64_rx_cnt_q[2:0];
    // Each 64-bit response fits one diagonal SRAM row. Publish both word
    // valid bits on the same edge as that row's byte-enabled write.
    assign burst_inflight_q = b64_inflight_q;
    assign burst_finishing = !b64_inflight_q || b64_rx_cnt_q == 4'd8;
    assign burst_install_en = b64_beat_fire && !l1i_bus.rerr && !invalid_l1i && !install_stale_q;
    assign burst_install_paddr = {b64_base_q[PADDR_BITS-1:6], b64_beat_idx, 1'b0};
    assign burst_first_q = b64_first_q;
    assign burst_way_q = b64_way_q;
    assign burst_resp_owned = !slow_active && !background_q && b64_inflight_q && !cache_cancel
        && !cache_detached_q && l1i_bus.rvalid && (b64_rx_cnt_q < 4'd8);
    assign burst_req_match_curr = ({b64_base_q, b64_beat_idx} == pc_ifu[XLEN-1:3]);
    assign burst_req_match_next = ({b64_base_q, b64_beat_idx} == pc_ifu_next[XLEN-1:3]);

    always_ff @(posedge clock) begin
      if (reset) begin
        b64_inflight_q <= 1'b0;
        background_q   <= 1'b0;
        b64_first_q    <= 1'b0;
        b64_base_q     <= '0;
        b64_way_q      <= '0;
        b64_rx_cnt_q   <= 4'd0;
      end else if (b64_start) begin
        b64_inflight_q <= 1'b1;
        background_q   <= l1i_prefetch_active;
        b64_first_q    <= 1'b1;
        b64_base_q     <= l1i_addr[XLEN-1:6];
        b64_way_q      <= fill_way_r;
        b64_rx_cnt_q   <= 4'd0;
      end else if (overlap_handoff) begin
        background_q <= 1'b1;
        b64_base_q <= (XLEN-6)'(next_base_q);
        b64_way_q <= next_way_q;
        b64_first_q <= 1'b1;
        b64_rx_cnt_q <= '0;
      end else if (b64_inflight_q) begin
        if (b64_beat_fire) b64_rx_cnt_q <= b64_rx_cnt_q + 4'd1;
        if (burst_install_en) b64_first_q <= 1'b0;
        if (b64_rx_cnt_q == 4'd8) b64_inflight_q <= 1'b0;
      end
    end
  end else begin : g_no_burst64
    assign overlap_request = 1'b0;
    assign overlap_handoff = 1'b0;
    assign burst64_mode         = 1'b0;
    assign burst_inflight_q     = 1'b0;
    assign burst_finishing      = 1'b1;
    assign burst_install_en     = 1'b0;
    assign burst_install_paddr  = '0;
    assign burst_first_q        = 1'b0;
    assign burst_way_q          = '0;
    assign burst_resp_owned     = 1'b0;
    assign burst_req_match_curr = 1'b0;
    assign burst_req_match_next = 1'b0;
  end

  // Cache refills and IPTW reads have distinct AXI IDs. A cache response may
  // therefore complete while the walker is busy and must still be consumed.
  logic sram_data_ready, fetch_data_ready, first_word_ready;
  logic prev_install_valid_q, prev_install_pair_q;
  logic [PADDR_BITS-1:2] prev_install_addr_q;
  logic [63:0] prev_install_data_q;
  logic cache_response_owned, cache_error_current, cache_error_second;
  logic first_half_ready, second_error_seen, second_error_pending;
  logic [PcW-1:0] second_error_pc;
  wire scalar_resp_owned = !slow_active && !burst_inflight_q && !cache_cancel
      && !cache_detached_q && l1i_bus.rvalid && ifq_valid[ifq_tail];
  wire req_match_curr = burst_inflight_q
      ? burst_req_match_curr : (fetch_addr[XLEN-1:2] == pc_ifu[XLEN-1:2]);
  wire req_match_next = burst_inflight_q
      ? burst_req_match_next : (fetch_addr[XLEN-1:2] == pc_ifu_next[XLEN-1:2]);
  assign cache_response_owned = scalar_resp_owned || burst_resp_owned;
  // A failed prefetched word is consumed but never installed. Only bytes
  // needed by the current instruction can raise its fetch exception.
  // Instruction length needs only the first halfword, not the errored second
  // bank. A back-to-back response can precede even that SRAM read: retain its
  // ownership until length is known instead of dropping the one-cycle error.
  assign second_error_seen = cache_response_owned && l1i_bus.rerr
      && (!mmu_en || tlb_hit) && pc_ifu[1]
      && req_match_next && !req_match_curr;
  assign cache_error_second = !cache_cancel && first_half_ready && !is_c
      && (second_error_seen || (second_error_pending && second_error_pc == ifu_l1i.pc));
  assign cache_error_current = !l1i_prefetch_active && ((cache_response_owned && l1i_bus.rerr
      && (!mmu_en || tlb_hit)
      && req_match_curr) || cache_error_second);
  always_ff @(posedge clock) begin
    if (reset) begin
      second_error_pending <= 1'b0;
      // Both PC comparisons are pending-gated; a new pending error records
      // its PC on the same edge. Retaining stale payload cannot raise a trap.
    end else if (cache_cancel || cache_error_current) begin
      second_error_pending <= 1'b0;
    end else begin
      second_error_pending <= second_error_pending
          && second_error_pc == ifu_l1i.pc && !first_half_ready;
      if (second_error_seen && !first_half_ready) begin
        second_error_pending <= 1'b1;
        second_error_pc <= ifu_l1i.pc;
      end
    end
  end
`ifdef RAPT_RV64
  logic [31:0] l1i_fill_data;
  assign l1i_fill_data = fetch_addr[2] ? l1i_bus.rdata[63:32] : l1i_bus.rdata[31:0];
`else
  logic [31:0] l1i_fill_data;
  assign l1i_fill_data = l1i_bus.rdata[31:0];
`endif

  // Transport ownership survives recovery. Memory content can install even
  // after its IFU consumer is killed, but no pre-fence beat may become live.
  // The registered install select drives the single-port data RAM address mux;
  // a current invalidate clears tag/word validity, not the RAM address.
  wire [PADDR_BITS-1:2] next_install_addr =
      burst_install_en ? burst_install_paddr : fetch_addr[PADDR_BITS-1:2];
  wire scalar_install_en =
      !burst_inflight_q && cache_return && ifq_valid[ifq_tail] && !l1i_bus.rerr;
  always_ff @(posedge clock) begin
    install_addr_q <= next_install_addr;
    install_valid_idx_q <= next_install_addr[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];
    install_valid_off_q <= next_install_addr[L1I_LINE_LEN+2-1:2];
    install_way_q <= burst_inflight_q ? burst_way_q : fill_way_r;
    install_pair_q <= burst_install_en;
    install_data_q <= burst_install_en ? 64'(l1i_bus.rdata) : {2{l1i_fill_data}};
    install_replace_q <= burst_install_en ? burst_first_q : (ifq_valid[0] == 0);
    install_valid_q <= (burst_install_en || scalar_install_en)
        && !install_stale_q && !invalid_l1i && !reset;
    if ((cache_pending == 0) && !burst_inflight_q) begin
      cache_detached_q <= 1'b0;
      install_stale_q <= 1'b0;
    end
    if (cache_cancel || cache_error_current) cache_detached_q <= 1'b1;
    if (invalid_l1i) install_stale_q <= 1'b1;
    if (reset) begin
      cache_detached_q <= 1'b0;
      install_stale_q <= 1'b0;
    end
  end
  // Retain the just-installed beat for one extra cycle so a follow-on fetch
  // hitting the 1RW SRAM bank that was busy writing does not stall for a re-read.
  always_ff @(posedge clock) begin
    if (reset || cache_cancel || wait_invalid) begin
      prev_install_valid_q <= 1'b0;
    end else begin
      prev_install_valid_q <= l1i_fill_en && !cache_detached_q;
      if (l1i_fill_en) begin
        prev_install_addr_q <= install_addr_q;
        prev_install_data_q <= install_data_q;
        prev_install_pair_q <= install_pair_q;
      end
    end
  end
  assign l1i_fill_en = install_valid_q && !invalid_l1i;
  assign l1i_tag_valid_set = l1i_fill_en && install_replace_q;
  assign l1i_tag_inv = invalid_l1i || (wait_invalid && (l1i_state == IDLE) && !burst_inflight_q);
  assign fill_word_mask = (install_pair_q ? L1I_LINE_SIZE'(3) : L1I_LINE_SIZE'(1)) << offset_fetch;
  assign cache_ar_accept = cache_issue;
  assign ifq_push_en = cache_ar_accept && !l1i_bus.arburst;

  logic [1:0] ptw_result_pbmt;
  logic [1:0] ptw_result_level;
  // --- ITLB ---
  if (`RAPT_ITLB_POLICY < 0 || `RAPT_ITLB_POLICY > 2) begin : g_invalid_itlb_policy
    initial $fatal(1, "RAPT_ITLB_POLICY must be 0, 1 or 2");
  end
  wire itlb_flush = (`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time)
      || hgatp_itlb_flush || pmp_flush;
  logic pf_fetch_tlb, pf_fetch_ptw;
  logic [8:0] ptw_asid_q;
  logic [1:0] ptw_mode_q;
  localparam int ItlbIdxW = `RAPT_ITLB_ENTRIES <= 1 ? 1 : $clog2(`RAPT_ITLB_ENTRIES);
  logic [ItlbIdxW-1:0] itlb_hit_idx, itlb_fill_idx;
  logic [1:0] itlb_lookup_level;
  wire ptw_context_changed = l1i_state == PTWAIT
      && (itlb_asid != ptw_asid_q || itlb_mode != ptw_mode_q || !mmu_en);
  wire ptw_cancel = cmu_bcast.flush_pipe || cmu_bcast.fence_time || cmu_bcast.sfence_valid
      || hgatp_itlb_flush || pmp_flush || ptw_context_changed;
  wire itlb_fill_valid = l1i_state == PTWAIT && ptw_done && !ptw_cancel
      && (vs_bare_fetch || !pf_fetch_ptw) && rapt_pkg::tlb_ppn_fits(ptw_result_ptag);
  always_ff @(posedge clock) begin
    if (ptw_req) begin
      ptw_asid_q <= itlb_asid;
      ptw_mode_q <= itlb_mode;
    end
  end
  logic l1_tlb_hit, l1_lookup_valid;
  logic [XLEN-1:10] l1_itlb_ptag;
  logic [6:0] l1_itlb_pte;
  logic [1:0] l1_itlb_pbmt;

  localparam int ItlbReadPorts = `RAPT_ITLB_ENTRIES > 4 ? 2 : 1;
  logic [ItlbReadPorts-1:0][XLEN-1:12] lookup_vpn;
  logic [ItlbReadPorts-1:0] lookup_hit;
  logic [ItlbReadPorts-1:0][XLEN-1:10] lookup_ppn;
  logic [ItlbReadPorts-1:0][6:0] lookup_pte;
  logic [ItlbReadPorts-1:0][1:0] lookup_pbmt;
  assign lookup_vpn[0] = fetch_pc[XLEN-1:12];
  assign l1_tlb_hit = lookup_hit[0];
  assign l1_itlb_ptag = lookup_ppn[0];
  assign l1_itlb_pte = lookup_pte[0];
  assign l1_itlb_pbmt = lookup_pbmt[0];
  if (`RAPT_ITLB_ENTRIES > 4) begin : g_utlb
    localparam int UtlbEntries = (`RAPT_ITLB_ENTRIES >= 16) ? 8 : 4;
    localparam int UtlbIdxW = $clog2(UtlbEntries);
    logic [UtlbEntries-1:0] utlb_valid, utlb_match;
    logic [XLEN-1:12] utlb_vtag[UtlbEntries];
    logic [PADDR_BITS-1:12] utlb_ptag[UtlbEntries];
    logic [6:0] utlb_pte[UtlbEntries];
    logic [1:0] utlb_pbmt[UtlbEntries];
    logic [8:0] utlb_asid[UtlbEntries];
    logic [1:0] utlb_mode[UtlbEntries], utlb_level[UtlbEntries];
    logic [ItlbIdxW-1:0] utlb_backing_idx[UtlbEntries];
    logic [UtlbEntries-1:0] fence_clear, fill_clear;
    logic [UtlbIdxW-1:0] utlb_rr_q, fill_slot;
    wire utlb_refill_en = !reset && !itlb_flush && !cmu_bcast.sfence_valid
        && l1i_state == IDLE && mmu_en && !(|utlb_match) && l1_tlb_hit;

    for (genvar i = 0; i < UtlbEntries; i++) begin : g_match
      wire entry_global = utlb_pte[i][4];
`ifdef RAPT_H_EXTENSION
      // A matching entry already has the demand mode. Use its stored mode
      // to select the ASID comparison while the live mode is checked.
      wire local_match = utlb_mode[i] == 2'b00 ? utlb_asid[i] == csr_bcast.satp_asid
          : utlb_mode[i] == 2'b01 ? utlb_asid[i] == csr_bcast.vsatp_asid : utlb_asid[i] == 0;
`else
      wire local_match = utlb_asid[i] == itlb_asid;
`endif
      assign utlb_match[i] = utlb_valid[i] && utlb_mode[i] == itlb_mode
          && (entry_global || local_match) && utlb_vtag[i] == fetch_pc[XLEN-1:12];
      assign fence_clear[i] = rapt_pkg::tlb_sfence_match(
          27'(utlb_vtag[i]), utlb_level[i], utlb_asid[i], entry_global, cmu_bcast.sfence_vpn,
          cmu_bcast.sfence_asid, cmu_bcast.sfence_all_vpn, cmu_bcast.sfence_all_asid, XLEN == 64
      );
      // A larger refill can replace several backing rows. Drop every
      // overlapping cached fragment, even if its backing index was not reused.
      wire [26:0] cached_vpn = 27'(utlb_vtag[i]);
      wire [26:0] fill_vpn = 27'(ptw_result_vtag);
      wire fill_overlaps = rapt_pkg::tlb_vpn_match(cached_vpn, fill_vpn, utlb_level[i], XLEN == 64)
          || rapt_pkg::tlb_vpn_match(cached_vpn, fill_vpn, ptw_result_level, XLEN == 64);
      assign fill_clear[i] = utlb_backing_idx[i] == itlb_fill_idx
          || (fill_overlaps && utlb_mode[i] == ptw_mode_q
              && (entry_global || ptw_result_pte[4] || utlb_asid[i] == ptw_asid_q));
    end
    assign tlb_hit = |utlb_match;
    // FDIP reads its own VPN while demand checks the micro-TLB. Only a
    // demand miss can refill the micro-TLB, update replacement or start a walk.
    assign lookup_vpn[1] = fdip_head_va[XLEN-1:12];
    assign fdip_xlate_hit = fdip_same_page || lookup_hit[1];
    assign fdip_ppn = (PADDR_BITS-12)'(fdip_same_page ? itlb_ptag : lookup_ppn[1]);
    wire target_pte_ok = lookup_pte[1][2] && lookup_pte[1][5]
        && (csr_bcast.priv != `RAPT_PRIV_U || lookup_pte[1][3])
        && (csr_bcast.priv != `RAPT_PRIV_S || !lookup_pte[1][3]);
    assign fdip_xlate_allowed = fdip_same_page ? itlb_pbmt == 0 && (vs_bare_fetch || !pf_fetch_tlb)
        : lookup_pbmt[1] == 0 && (vs_bare_fetch || target_pte_ok);
    assign l1_lookup_valid = utlb_refill_en;
    always_comb begin
      itlb_ptag = '0;
      itlb_pte = '0;
      itlb_pbmt = '0;
      fill_slot = utlb_rr_q;
      for (int i = UtlbEntries - 1; i >= 0; i--) begin
        itlb_ptag |= utlb_match[i] ? (XLEN - 10)'(utlb_ptag[i]) : '0;
        itlb_pte |= utlb_match[i] ? utlb_pte[i] : '0;
        itlb_pbmt |= utlb_match[i] ? utlb_pbmt[i] : '0;
        if (!utlb_valid[i] || (itlb_fill_valid && fill_clear[i])) fill_slot = UtlbIdxW'(i);
      end
    end

    always_ff @(posedge clock) begin
      if (reset || itlb_flush) begin
        utlb_valid <= '0;
        utlb_rr_q <= '0;
      end else if (cmu_bcast.sfence_valid) begin
        utlb_valid <= utlb_valid & ~fence_clear;
      end else if (itlb_fill_valid || utlb_refill_en) begin
        if (itlb_fill_valid) utlb_valid <= utlb_valid & ~fill_clear;
        utlb_valid[fill_slot] <= 1'b1;
        utlb_rr_q <= fill_slot + 1'b1;
        utlb_asid[fill_slot] <= itlb_fill_valid ? ptw_asid_q : itlb_asid;
        utlb_mode[fill_slot] <= itlb_fill_valid ? ptw_mode_q : itlb_mode;
        utlb_level[fill_slot] <= itlb_fill_valid ? ptw_result_level : itlb_lookup_level;
        utlb_backing_idx[fill_slot] <= itlb_fill_valid ? itlb_fill_idx : itlb_hit_idx;
        utlb_vtag[fill_slot] <= itlb_fill_valid ? ptw_result_vtag : fetch_pc[XLEN-1:12];
        utlb_ptag[fill_slot] <= (PADDR_BITS-12)'(itlb_fill_valid ? ptw_result_ptag : l1_itlb_ptag);
        utlb_pte[fill_slot] <= itlb_fill_valid ? ptw_result_pte : l1_itlb_pte;
        utlb_pbmt[fill_slot] <= itlb_fill_valid ? ptw_result_pbmt : l1_itlb_pbmt;
      end
    end
    `RAPT_SVA(clock, reset, L1I_UTLB_ONEHOT0, $onehot0(utlb_match))
`ifdef RAPT_SVA_ACTIVE
    wire backing_matches = l1_tlb_hit && itlb_ptag == l1_itlb_ptag
        && itlb_pte == l1_itlb_pte && itlb_pbmt == l1_itlb_pbmt;
    `RAPT_SVA_IMPLY(clock, reset, L1I_UTLB_SUBSET_OF_ITLB, mmu_en && tlb_hit, backing_matches)
`endif
  end else begin : g_direct_itlb
    // A single-port leaf supplies another 4 KiB fragment only within its
    // guaranteed coverage. A composed VS/G entry has exact-page coverage.
    wire [1:0] level = itlb_mode == 2'b01 ? 2'd0 : itlb_lookup_level;
    wire leaf_match = rapt_pkg::tlb_vpn_match(
        27'(fetch_pc >> 12), 27'(fdip_head_va >> 12), level, XLEN == 64
    ) && (fetch_pc >> 39) == (fdip_head_va >> 39);
    assign fdip_xlate_hit = tlb_hit && leaf_match;
    assign fdip_ppn = rapt_pkg::tlb_resolve_ppn(
        rapt_pkg::tlb_ppn_t'(itlb_ptag), fdip_head_va[29:12], level, XLEN == 64
    );
    assign fdip_xlate_allowed = itlb_pbmt == 0 && (vs_bare_fetch || !pf_fetch_tlb);
    assign tlb_hit = l1_tlb_hit;
    assign itlb_ptag = l1_itlb_ptag;
    assign itlb_pte = l1_itlb_pte;
    assign itlb_pbmt = l1_itlb_pbmt;
    assign l1_lookup_valid = mmu_en && ifu_l1i.consumed && !ifu_l1i.cancel && !cache_cancel;
  end

  rapt_tlb #(
      .XLEN(XLEN),
      .ENTRIES(`RAPT_ITLB_ENTRIES),
      .ExclusiveGlobal(`RAPT_ITLB_ENTRIES > 4),
      .ReadPorts(ItlbReadPorts),
      .TlbLru(`RAPT_ITLB_POLICY == 1),
      .TlbPlru(`RAPT_ITLB_POLICY == 2)
  ) u_itlb (
      .clock(clock),
      .reset(reset),
      .flush(itlb_flush),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .lookup_vtag(lookup_vpn),
      .lookup_valid(l1_lookup_valid),
      .lookup_asid(itlb_asid),
`ifdef RAPT_H_EXTENSION
      .lookup_mode(itlb_mode),
`endif
      .lookup_hit_idx(itlb_hit_idx),
      .lookup_level(itlb_lookup_level),
      .fill_idx(itlb_fill_idx),
      .hit(lookup_hit),
      .ptag(lookup_ppn),
      .pte_flags(lookup_pte),
      .pbmt(lookup_pbmt),
      .fill_valid(itlb_fill_valid),
      .fill_ptag(ptw_result_ptag),
      .fill_vtag(ptw_result_vtag),
      .fill_asid(ptw_asid_q),
`ifdef RAPT_H_EXTENSION
      .fill_mode(ptw_mode_q),
`endif
      .fill_pbmt(ptw_result_pbmt),
      .fill_level(ptw_result_level),
      .fill_pte(ptw_result_pte)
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
      .kill(ptw_cancel || (!slow_active && l1i_bus.ptw_rerr)),
      .vaddr(fetch_pc),
      .satp_ppn(csr_bcast.satp_ppn),
      .mmu_en(mmu_en),
      .pbmte(csr_bcast.menvcfg_pbmte),
      .sbe(csr_bcast.sbe),
      .req_store(1'b0),
`ifdef RAPT_H_EXTENSION
      .guest_en(csr_bcast.virt),
      .vs_en(csr_bcast.vsatp_en),
      .vsatp_ppn(csr_bcast.vsatp_ppn),
      .g_en(csr_bcast.hgatp_en),
      .hgatp_ppn(csr_bcast.hgatp_ppn),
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
      .bus_rdata(l1i_bus.rdata),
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
  logic [12:0] lookahead_n1_page, lookahead_n2_page;
  logic [XLEN-13:0] lookahead_bare_next_page;
  logic pmp_n1_fetch_fault, pmp_n2_fetch_fault;
`endif
`ifdef RAPT_FETCH_WIDE
  logic [XLEN-1:0] lookahead_n3_addr, lookahead_n4_addr;
  logic [12:0] lookahead_n3_page, lookahead_n4_page;
  logic pmp_n3_fetch_fault, pmp_n4_fetch_fault;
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

  // The second tag read tracks the line containing pc+4, which also
  // covers pc+2 when pc[1]==1.
  generate
    for (genvar w = 0; w < L1I_N_WAYS; w++) begin : gen_way_tag
      rapt_l1i_tagmem #(
          .L1I_LEN(L1I_LEN),
          .TAG_W(L1iTagW),
          .L1I_SIZE(L1iSize)
      ) u_tagmem (
          .clock(clock),
          .reset(reset),
          .raddr_curr(addr_idx),
          .rtag_curr(tag_rdata_curr[w]),
          .rvalid_curr(tag_valid_curr[w]),
          .raddr_next4(addr_idx_next4),
          .rtag_next4(tag_rdata_next4[w]),
          .rvalid_next4(tag_valid_next4[w]),
          .wen(l1i_fill_en && (install_way_q == L1iWayW'(w))),
          .waddr_idx(idx_fetch),
          .wtag(tag_fetch),
          .wtag_match(fill_tag_match[w]),
          .valid_set(l1i_tag_valid_set && (install_way_q == L1iWayW'(w))),
          .valid_set_idx(idx_fetch),
          .inv(l1i_tag_inv)
      );
    end
  endgenerate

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

  logic [L1I_LEN-1:0] data_bank_raddr_d1[L1I_N_WAYS][L1I_LINE_SIZE];
  logic data_bank_rvalid_d1[L1I_N_WAYS][L1I_LINE_SIZE];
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

  // Select the way once per column and share the selected words across the fetch window.
  logic [31:0] fetch_window[L1I_LINE_SIZE];
  logic [L1iWayW-1:0] window_way_sel[L1I_LINE_SIZE];
  for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_window
    wire next_line = (L1I_LINE_LEN >= 3)
        ? (quad_end && word_idx < 4)
        : ((&addr_offset) && word_idx != L1I_LINE_SIZE - 1);
    wire [L1I_N_WAYS-1:0] column_hit;
    for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_hit
      assign column_hit[way] = next_line
          ? demand_match_next4[way] && valid_next4[way][word_idx]
          : way_tag_match[way] && valid_curr[way][word_idx];
    end
    always_comb begin
      window_way_sel[word_idx] = '0;
      for (int way = int'(L1I_N_WAYS) - 1; way >= 0; way--)
      if (column_hit[way]) window_way_sel[word_idx] = L1iWayW'(way);
    end
    assign fetch_window[word_idx] = data_bank_rdata[window_way_sel[word_idx]][word_idx];
    assign window_read_index[word_idx] = data_bank_raddr_d1[window_way_sel[word_idx]][word_idx];
    assign window_read_valid[word_idx] = data_bank_rvalid_d1[window_way_sel[word_idx]][word_idx];
  end

  assign port_offset[0] = addr_offset;
  assign port_offset[1] = addr_offset_next;
  for (genvar port = 0; port < WindowPorts; port++) begin : g_window_port
    wire [L1I_LINE_LEN-1:0] offset = port_offset[port];
    assign port_word[port] = fetch_window[offset];
    assign port_index[port] = window_read_index[offset];
    assign port_valid[port] = window_read_valid[offset];
  end
  // Check the SRAM row before the physical tag picks a way. Only the two
  // one-bit readiness signals follow that late select.
  logic [L1I_N_WAYS-1:0] current_ready_way, next_ready_way;
  for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_demand_ready
    assign current_ready_way[way] = data_bank_rvalid_d1[way][addr_offset]
        && data_bank_raddr_d1[way][addr_offset] == addr_idx;
    assign next_ready_way[way] = data_bank_rvalid_d1[way][addr_offset_next]
        && data_bank_raddr_d1[way][addr_offset_next] == addr_idx_next;
  end
  assign current_bank_ready = current_ready_way[hit_way_sel];
  assign next_bank_ready = next_ready_way[hit_next_way_sel];

  // Critical-word refill bypass from registered install buffers (current and
  // just-installed beat). Eliminates the 1RW SRAM write-then-re-read bubble
  // without exposing a combinational path from the bus into IFU.
  function automatic logic install_word_match(input logic valid, input logic pair,
                                              input logic [PADDR_BITS-1:2] inst_addr,
                                              input logic [PADDR_BITS-1:2] query_addr);
    return valid && (pair
        ? (inst_addr[PADDR_BITS-1:3] == query_addr[PADDR_BITS-1:3])
        : (inst_addr == query_addr));
  endfunction
  function automatic logic [31:0] install_word_data(input logic pair, input logic [63:0] data,
                                                    input logic word_odd);
    return (pair && word_odd) ? data[63:32] : data[31:0];
  endfunction

  wire bypass_allow = !slow_active && !slow_select && !cache_cancel && !cache_detached_q
      && !wait_invalid && (!mmu_en || tlb_hit) && (l1i_state != PTWAIT) && (l1i_state != TRAP)
      && (l1i_state == IDLE || l1i_prefetch_active || rec_addr == ifu_l1i.pc);
  function automatic logic [32:0] refill_word(input logic [PADDR_BITS-1:2] pword);
    logic current_hit, previous_hit;
    logic [31:0] word_data;
    current_hit = install_word_match(l1i_fill_en, install_pair_q, install_addr_q, pword);
    previous_hit = install_word_match(prev_install_valid_q, prev_install_pair_q,
                                      prev_install_addr_q, pword);
    word_data = current_hit ? install_word_data(install_pair_q, install_data_q, pword[2])
        : install_word_data(prev_install_pair_q, prev_install_data_q, pword[2]);
    return {bypass_allow && (current_hit || previous_hit), word_data};
  endfunction

  logic bypass_curr_hit, bypass_next_hit;
  logic [31:0] bypass_curr_word, bypass_next_word;
  assign {bypass_curr_hit, bypass_curr_word} = refill_word(pc_ifu[PADDR_BITS-1:2]);
  assign {bypass_next_hit, bypass_next_word} = refill_word(pc_ifu_next[PADDR_BITS-1:2]);
  wire sram_curr_ready = hit && addr_valid_r && current_bank_ready;
  wire sram_next_ready = hit_next && addr_valid_r && next_bank_ready;
  wire use_bypass_curr = !sram_curr_ready && bypass_curr_hit;
  wire use_bypass_next = !sram_next_ready && bypass_next_hit;
  wire [31:0] l1i_word_current = use_bypass_curr ? bypass_curr_word : port_word[0];
  wire [31:0] l1i_word_next = use_bypass_next ? bypass_next_word : port_word[1];

  assign inst_lo = pc_ifu[1] ? l1i_word_current[31:16] : l1i_word_current[15:0];
  assign inst_hi = pc_ifu[1] ? l1i_word_next[15:0] : l1i_word_current[31:16];
  // Decode length before the late physical hit selects a way. Only one
  // classification bit crosses that select, rather than a full data word
  // followed by the word/halfword muxes and then the two-bit length decode.
  logic [L1I_N_WAYS-1:0] way_is_c;
  for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_length_way
    logic [L1I_LINE_SIZE-1:0] word_is_c;
    for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_word
      assign word_is_c[word_idx] = pc_ifu[1]
          ? data_bank_rdata[way][word_idx][17:16] != 2'b11
          : data_bank_rdata[way][word_idx][1:0] != 2'b11;
    end
    assign way_is_c[way] = word_is_c[addr_offset];
  end
  wire bypass_is_c = pc_ifu[1]
      ? (bypass_curr_word[17:16] != 2'b11)
      : (bypass_curr_word[1:0] != 2'b11);
  assign is_c = use_bypass_curr ? bypass_is_c : way_is_c[hit_way_sel];
`ifdef RAPT_SVA_ACTIVE
  logic length_class_matches;
  assign length_class_matches = is_c == !(inst_lo[1:0] == 2'b11);
  `RAPT_SVA_IMPLY(clock, reset, L1I_LENGTH_CLASS_EQUIVALENCE, first_half_ready,
                  length_class_matches)
`endif

  // SRAM data readiness: per-bank address tracking.
  //
  // Each bank gi drives raddr = addr_idx when addr_offset==gi, else addr_idx_next.
  // Non-current banks pre-read the next set every cycle, so for sequential fetch
  // the target bank has already loaded the right data in the previous cycle
  // (sram_data_ready = 1 with zero bubble). Branches/redirects still incur the
  // one-cycle SRAM latency, as the banks were reading a different index.
  //
  // inst_lo comes from bank[addr_offset]  -> check data_bank_raddr_d1[addr_offset] == addr_idx
  // The upper half comes from the next bank, whose saved index must equal addr_idx_next.
  //   (skipped when is_c=1, since only inst_lo is needed for 16-bit instructions)
  assign first_half_ready = sram_curr_ready;
  assign sram_data_ready = addr_valid_r && current_bank_ready && (is_c || next_bank_ready);
  assign first_word_ready = sram_curr_ready || bypass_curr_hit;
  assign fetch_data_ready = first_word_ready && (is_c || sram_next_ready || bypass_next_hit);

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

`ifdef RAPT_FETCH_LOOKAHEAD
  // --- Word lookahead, independent of frontend instruction-slot count ---
  // When pc[1]=0: bank[addr_offset+1] holds the word at pc+4.
  // When pc[1]=1: bank[addr_offset_next] already has pc+2..pc+5; reuse l1i_word_next.
  logic [L1I_LINE_LEN-1:0] addr_offset_n1;
  logic [L1I_LINE_LEN-1:0] addr_offset_n2;
  logic [L1I_N_WAYS-1:0] way_hit_n1;
  logic [L1I_N_WAYS-1:0] way_hit_n2;
  logic hit_n1;
  logic hit_n2;
  logic [31:0] l1i_word_n1;
  logic [31:0] l1i_word_n2;
  logic sram_n1_ready;
  logic sram_n2_ready;
  logic n2_same_line_as_next4;
  // Translated lookahead never crosses a page. Add in the untranslated
  // offset, then reuse the current PA page; carry suppresses the response.
  // Bare fetch shares the next-page increment across the lookahead slots.
  assign lookahead_bare_next_page = fetch_pc[XLEN-1:12] + (XLEN-12)'(1);
  assign lookahead_n1_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd4;
  assign lookahead_n1_addr = rapt_pkg::canonical_paddr(
      {
    mmu_en ? pc_ifu[XLEN-1:12]
      : (lookahead_n1_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
    lookahead_n1_page[11:0]
      }
  );
  assign lookahead_n2_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd8;
  assign lookahead_n2_addr = rapt_pkg::canonical_paddr(
      {
    mmu_en ? pc_ifu[XLEN-1:12]
      : (lookahead_n2_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
    lookahead_n2_page[11:0]
      }
  );

  assign addr_offset_n1 = addr_offset + L1I_LINE_LEN'(1);
  assign addr_offset_n2 = addr_offset + L1I_LINE_LEN'(2);
  wire n1_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n1 < addr_offset) : 1'b1;
  wire n2_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n2 < addr_offset) : 1'b1;
  wire [L1I_LEN-1:0] n1_expected_idx = n1_wraps ? addr_idx_next4 : addr_idx;
  wire [L1I_LEN-1:0] n2_expected_idx = n2_wraps ? addr_idx_next4 : addr_idx;

  generate
    for (genvar w = 0; w < L1I_N_WAYS; w++) begin : gen_way_hit_n1
      assign way_hit_n1[w] = n1_wraps
          ? (demand_match_next4[w] && valid_next4[w][addr_offset_n1])
          : (way_tag_match[w] && valid_curr[w][addr_offset_n1]);
      assign way_hit_n2[w] = n2_wraps
          ? (demand_match_next4[w] && valid_next4[w][addr_offset_n2])
          : (way_tag_match[w] && valid_curr[w][addr_offset_n2]);
    end
  endgenerate

  assign port_offset[2] = addr_offset_n1;
  assign hit_n1 = |way_hit_n1;
  assign port_offset[3] = addr_offset_n2;
  assign hit_n2 = |way_hit_n2;
  if (L1I_LINE_SIZE <= 2) begin : g_short_lookahead
    // A tiny line can give one column two line owners in the same window.
    // Retain independent queries for that geometry, including warmup cycles.
    logic [L1iWayW-1:0] way_n1, way_n2;
    always_comb begin
      way_n1 = '0;
      way_n2 = '0;
      for (int way = int'(L1I_N_WAYS) - 1; way >= 0; way--) begin
        if (way_hit_n1[way]) way_n1 = L1iWayW'(way);
        if (way_hit_n2[way]) way_n2 = L1iWayW'(way);
      end
    end
    assign l1i_word_n1 = data_bank_rdata[way_n1][addr_offset_n1];
    assign l1i_word_n2 = data_bank_rdata[way_n2][addr_offset_n2];
    assign sram_n1_ready = addr_valid_r && data_bank_rvalid_d1[way_n1][addr_offset_n1]
        && data_bank_raddr_d1[way_n1][addr_offset_n1] == n1_expected_idx;
    assign sram_n2_ready = addr_valid_r && data_bank_rvalid_d1[way_n2][addr_offset_n2]
        && data_bank_raddr_d1[way_n2][addr_offset_n2] == n2_expected_idx;
  end else begin : g_window_lookahead
    assign l1i_word_n1 = port_word[2];
    assign l1i_word_n2 = port_word[3];
    assign sram_n1_ready = addr_valid_r && port_valid[2]
        && port_index[2] == n1_expected_idx;
    assign sram_n2_ready = addr_valid_r && port_valid[3]
        && port_index[3] == n2_expected_idx;
  end
  // For 64B diagonal lines (L1I_LINE_LEN >= 3), the second tag port covers
  // the next line across the entire last quad (words 12..15).
  assign n2_same_line_as_next4 = !n2_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
                              == lookahead_n2_addr[XLEN-1:L1I_LINE_LEN+2]);

  logic bypass_n1_hit, bypass_n2_hit;
  logic [31:0] bypass_n1_word, bypass_n2_word;
  assign {bypass_n1_hit, bypass_n1_word} = refill_word(lookahead_n1_addr[PADDR_BITS-1:2]);
  assign {bypass_n2_hit, bypass_n2_word} = refill_word(lookahead_n2_addr[PADDR_BITS-1:2]);
  wire use_bypass_n1 = !(hit_n1 && sram_n1_ready) && bypass_n1_hit;
  assign ifu_l1i.inst_n1 = pc_ifu[1] ? l1i_word_next
      : (use_bypass_n1 ? bypass_n1_word : l1i_word_n1);

  // Each lookahead valid authorizes the complete aligned word, not merely
  // the halfword consumed by the former two-slot path. Suppression forces
  // primary refetch, where the precise fault machinery handles the address.
  assign ifu_l1i.inst_n1_valid = !slow_active && !slow_select && !pmp_n1_fetch_fault
    && (!mmu_en || !lookahead_n1_page[12])
    && (pc_ifu[1]
      ? ((hit_next && next_bank_ready) || bypass_next_hit)
      : ((hit_n1 && sram_n1_ready) || bypass_n1_hit));
  // SRAM needs the probed line's tag. The install buffers match a full physical word address.
  wire cached_n2 = n2_same_line_as_next4 && hit_n2 && sram_n2_ready;
  assign ifu_l1i.inst_n2 = cached_n2 ? l1i_word_n2 : bypass_n2_word;
  assign ifu_l1i.inst_n2_valid = !slow_active && !slow_select && !pmp_n2_fetch_fault
      && (!mmu_en || !lookahead_n2_page[12])
      && (cached_n2 || bypass_n2_hit);
`ifdef RAPT_FETCH_WIDE
  // The wide SRAM banks use the next4 tag for wrapped words. Refill bypass
  // compares the full physical word address in each lane.
  logic [L1I_LINE_LEN-1:0] addr_offset_n3, addr_offset_n4;
  logic [L1I_N_WAYS-1:0] way_hit_n3, way_hit_n4;
  logic hit_n3, hit_n4, sram_n3_ready, sram_n4_ready;
  logic n3_same_line_as_next4, n4_same_line_as_next4;
  logic [31:0] l1i_word_n3, l1i_word_n4;
  logic bypass_n3_hit, bypass_n4_hit;
  logic [31:0] bypass_n3_word, bypass_n4_word;
  assign lookahead_n3_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd12;
  assign lookahead_n3_addr = rapt_pkg::canonical_paddr(
      {
    mmu_en ? pc_ifu[XLEN-1:12]
      : (lookahead_n3_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
    lookahead_n3_page[11:0]
      }
  );
  assign lookahead_n4_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd16;
  assign lookahead_n4_addr = rapt_pkg::canonical_paddr(
      {
    mmu_en ? pc_ifu[XLEN-1:12]
      : (lookahead_n4_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
    lookahead_n4_page[11:0]
      }
  );
  assign addr_offset_n3 = addr_offset + L1I_LINE_LEN'(3);
  assign addr_offset_n4 = addr_offset + L1I_LINE_LEN'(4);
  wire n3_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n3 < addr_offset) : 1'b1;
  wire n4_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n4 < addr_offset) : 1'b1;
  wire [L1I_LEN-1:0] n3_expected_idx = n3_wraps ? addr_idx_next4 : addr_idx;
  wire [L1I_LEN-1:0] n4_expected_idx = n4_wraps ? addr_idx_next4 : addr_idx;
  for (genvar w = 0; w < L1I_N_WAYS; w++) begin : g_way_hit_wide
    assign way_hit_n3[w] = n3_wraps
        ? (demand_match_next4[w] && valid_next4[w][addr_offset_n3])
        : (way_tag_match[w] && valid_curr[w][addr_offset_n3]);
    assign way_hit_n4[w] = n4_wraps
        ? (demand_match_next4[w] && valid_next4[w][addr_offset_n4])
        : (way_tag_match[w] && valid_curr[w][addr_offset_n4]);
  end
  assign port_offset[4] = addr_offset_n3;
  assign hit_n3 = |way_hit_n3;
  assign port_offset[5] = addr_offset_n4;
  assign hit_n4 = |way_hit_n4;
  if (L1I_LINE_SIZE <= 4) begin : g_short_wide_lookahead
    logic [L1iWayW-1:0] way_n3, way_n4;
    always_comb begin
      way_n3 = '0;
      way_n4 = '0;
      for (int way = int'(L1I_N_WAYS) - 1; way >= 0; way--) begin
        if (way_hit_n3[way]) way_n3 = L1iWayW'(way);
        if (way_hit_n4[way]) way_n4 = L1iWayW'(way);
      end
    end
    assign l1i_word_n3 = data_bank_rdata[way_n3][addr_offset_n3];
    assign l1i_word_n4 = data_bank_rdata[way_n4][addr_offset_n4];
    assign sram_n3_ready = addr_valid_r && data_bank_rvalid_d1[way_n3][addr_offset_n3]
        && data_bank_raddr_d1[way_n3][addr_offset_n3] == n3_expected_idx;
    assign sram_n4_ready = addr_valid_r && data_bank_rvalid_d1[way_n4][addr_offset_n4]
        && data_bank_raddr_d1[way_n4][addr_offset_n4] == n4_expected_idx;
  end else begin : g_window_wide_lookahead
    assign l1i_word_n3 = port_word[4];
    assign l1i_word_n4 = port_word[5];
    assign sram_n3_ready = addr_valid_r && port_valid[4]
        && port_index[4] == n3_expected_idx;
    assign sram_n4_ready = addr_valid_r && port_valid[5]
        && port_index[5] == n4_expected_idx;
  end
  assign n3_same_line_as_next4 = !n3_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
      == lookahead_n3_addr[XLEN-1:L1I_LINE_LEN+2]);
  assign n4_same_line_as_next4 = !n4_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
      == lookahead_n4_addr[XLEN-1:L1I_LINE_LEN+2]);
  assign {bypass_n3_hit, bypass_n3_word} = refill_word(lookahead_n3_addr[PADDR_BITS-1:2]);
  wire cached_n3 = n3_same_line_as_next4 && hit_n3 && sram_n3_ready;
  assign ifu_l1i.inst_n3 = cached_n3 ? l1i_word_n3 : bypass_n3_word;
  assign ifu_l1i.inst_n3_valid = !slow_active && !slow_select && !pmp_n3_fetch_fault
      && (!mmu_en || !lookahead_n3_page[12])
      && (cached_n3 || bypass_n3_hit);
  assign {bypass_n4_hit, bypass_n4_word} = refill_word(lookahead_n4_addr[PADDR_BITS-1:2]);
  wire cached_n4 = n4_same_line_as_next4 && hit_n4 && sram_n4_ready;
  assign ifu_l1i.inst_n4 = cached_n4 ? l1i_word_n4 : bypass_n4_word;
  assign ifu_l1i.inst_n4_valid = !slow_active && !slow_select && !pmp_n4_fetch_fault
      && (!mmu_en || !lookahead_n4_page[12])
      && (cached_n4 || bypass_n4_hit);
`endif
`endif

  // Virtual address zero is valid: resolve every enabled-MMU TLB miss through
  // the page tables, then apply physical execute permissions to the result.
  assign ptw_req = !slow_active && !slow_select && !cache_orphan && (l1i_state == IDLE)
      && mmu_en && !tlb_hit && !l1_tlb_hit
      && !invalid_l1i && !wait_invalid
      && !cmu_bcast.flush_pipe && !flush_redirect_kills_fetch
      && !ptw_busy && !ptw_cancel;

  // Compare the first byte to constant interval bounds for each possible
  // last byte. For interval [lo, hi), the address of the first byte must
  // fall in [lo - displacement, hi - displacement). Clamp at zero before
  // subtracting. The first-byte check also rejects invalid RV64 aliases.
  function automatic rapt_pkg::pma_ranges_t fetch_end_ranges(input int unsigned displacement);
    rapt_pkg::pma_ranges_t ranges;
    ranges = rapt_pkg::pma_ranges(rapt_pkg::PmaCacheable, '0);
    for (int i = 0; i < ranges.count; i++) begin
      if (ranges.intervals[i].base_addr >= rapt_pkg::PmaAddrW'(displacement))
        ranges.intervals[i].base_addr -= rapt_pkg::PmaAddrW'(displacement);
      else ranges.intervals[i].base_addr = '0;
      if (ranges.intervals[i].end_addr >= (rapt_pkg::PmaAddrW + 1)'(displacement))
        ranges.intervals[i].end_addr -= (rapt_pkg::PmaAddrW + 1)'(displacement);
      else ranges.intervals[i].end_addr = '0;
    end
    return ranges;
  endfunction
  localparam rapt_pkg::pma_ranges_t HalfEndRanges = fetch_end_ranges(1);
  localparam rapt_pkg::pma_ranges_t WordEndRanges = fetch_end_ranges(3);
  wire [rapt_pkg::PmaAddrW-1:0] fetch_pma_addr = pc_ifu[rapt_pkg::PmaAddrW-1:0];
  wire half_end_mapped = rapt_pkg::pma_in_ranges(fetch_pma_addr, HalfEndRanges, 1'b1);
  wire word_end_mapped = rapt_pkg::pma_in_ranges(fetch_pma_addr, WordEndRanges, 1'b1);
  wire fetch_unmapped_fault = !rapt_pkg::addr_cacheable(pc_ifu)
      || !(first_word_ready && is_c ? half_end_mapped : word_end_mapped);
`ifdef RAPT_SVA_ACTIVE
  wire expected_fetch_fault = fetch_data_ready && is_c ? !rapt_pkg::addr_executable(
      pc_ifu, 4'd1
  ) : !rapt_pkg::addr_executable(
      pc_ifu, 4'd3
  );
  `RAPT_SVA_IMPLY(clock, reset, L1I_FETCH_PMA_EQUIVALENCE, addr_valid_r,
                  fetch_unmapped_fault == expected_fetch_fault)
`endif
  assign pmp_fetch_fault = pmp_fetch_pmp_fault || fetch_unmapped_fault;


  // Keep the return pointer's reset above its advance enable. Folding the
  // reset into that enable can leave a reset cone that still depends on the
  // old pointer value after the metadata read port is lowered.
  always_ff @(posedge clock) begin
    if (reset) ifq_tail <= '0;
    else if (cache_return && ifq_valid[ifq_tail]) ifq_tail <= ifq_tail + 1'b1;
  end

  if (!L1iPrefetchEnable || `RAPT_PMP_GRANULARITY_LOG2 >= 12) begin : g_l1i_pf_pmp_page
    assign l1i_pf_page_pmp_uniform = 1'b1;
  end else begin : g_l1i_pf_pmp_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(12)
    ) u_l1i_pf_pmp (
        .addr(pc_ifu),
        .state(pmp_state),
        .uniform_o(l1i_pf_page_pmp_uniform)
    );
  end
  logic [L1I_N_WAYS-1:0] way_pf_hit;
  wire [L1I_LINE_LEN-1:0] pf_probe_word = pf_probe_pa[L1I_LINE_LEN+1:2];
  for (genvar w = 0; w < L1I_N_WAYS; w++) begin : g_way_pf_hit
    assign way_pf_hit[w] = way_tag_match_next4[w] && valid_next4[w][pf_probe_word];
  end
  wire pf_page_allowed = !mmu_en || (tlb_hit && itlb_pbmt == 0 && (vs_bare_fetch || !pf_fetch_tlb));
  wire l1i_pf_trigger = L1iPrefetchEnable && quad_end && !(|way_pf_hit)
      && l1i_pf_same_page && l1i_pf_page_pmp_uniform
      && rapt_pkg::addr_cacheable(pc_ifu_next4) && rapt_pkg::addr_executable(pc_ifu_next4, 4'd3)
      && pf_page_allowed && !pmp_fetch_fault && !ifu_l1i.cancel && !cmu_bcast.flush_pipe;
  // The demand page's PMP result cannot authorize a different physical
  // page, even in Bare mode. Check the actual target and its refill span.
  logic target_pmp_fault, target_uniform;
  rapt_pmp_check #(
      .XLEN(XLEN)
  ) u_fdip_pmp (
      .addr(fdip_head_pa),
      .size_m1(4'd3),
      .priv(csr_bcast.priv),
      .op_r(1'b0),
      .op_w(1'b0),
      .op_x(1'b1),
      .state(pmp_state),
      .fault(target_pmp_fault),
      .fault_lo_o(),
      .fault_read_o(),
      .fault_write_o()
  );
  if (SectorOffBits <= `RAPT_PMP_GRANULARITY_LOG2) begin : g_fdip_grain
    assign target_uniform = 1'b1;
  end else begin : g_fdip_fine
    rapt_pmp_line_uniform #(
        .XLEN(XLEN),
        .LineOffset(SectorOffBits)
    ) u_uniform (
        .addr(fdip_head_pa),
        .state(pmp_state),
        .uniform_o(target_uniform)
    );
  end
  wire fdip_allowed = !target_pmp_fault && target_uniform
      && rapt_pkg::refill_ram_span(fdip_head_pa, fdip_head_pa | XLEN'(RefillBytes-1))
      && rapt_pkg::addr_cacheable(fdip_head_pa)
      && rapt_pkg::addr_executable(fdip_head_pa, 4'd3)
      && (!mmu_en || fdip_xlate_allowed);
  wire fdip_kill = cache_cancel || ifu_l1i.cancel || wait_invalid || itlb_flush
      || cmu_bcast.sfence_valid || cmu_bcast.fence_time;
  assign l1i_fdip_trigger = fdip_probe_active && !(|way_pf_hit) && fdip_allowed && !fdip_kill;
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
  wire fdip_pop = fdip_head_valid && (
      (overlap_request && cache_ar_accept) || (fdip_head_sec == curr_v_line)
      || (fdip_probe_active && (|way_pf_hit))
      || (!quad_end && (!mmu_en || tlb_hit) && (!fdip_probe_active || !fdip_allowed))
      || (l1i_state == IDLE && sram_data_ready && hit && hit_next
          && !l1i_pf_trigger && l1i_fdip_trigger)
  );
  always_ff @(posedge clock) begin
    if (reset || fdip_kill) begin
      fdip_head <= '0;
      fdip_tail <= '0;
      fdip_count <= '0;
      fdip_last_valid_q <= 1'b0;
    end else begin
      if (fdip_enq) begin
        fdip_q_line[fdip_tail] <= fdip_in_line;
        fdip_tail <= fdip_tail + FdipBits'(1);
        fdip_last_line_q <= fdip_in_line;
        fdip_last_valid_q <= 1'b1;
      end
      if (fdip_pop) begin
        fdip_head <= fdip_head + FdipBits'(1);
      end
      fdip_count <= fdip_count + (FdipBits + 1)'(fdip_enq) - (FdipBits + 1)'(fdip_pop);
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      l1i_state <= IDLE;
      l1i_prefetch_active <= 1'b0;
      ifq_head  <= 0;
      ifq_valid <= 0;
      replace_bit <= 0;
      fill_way_r <= 0;
      l1i_fill_issue_idx <= '0;
      wait_invalid <= 1'b0;
    end else begin

      unique case (l1i_state)
        IDLE: begin
          if (!slow_select && !slow_active && !cache_orphan && !invalid_l1i && !wait_invalid
              && !cmu_bcast.flush_pipe && !flush_redirect_kills_fetch) begin
            if (mmu_en) begin
              if (tlb_hit) begin
                if (!vs_bare_fetch && pf_fetch_tlb) begin
                  rec_addr <= ifu_l1i.pc;
                  rec_tval <= ifu_l1i.pc;
                  cause <= `RAPT_CAUSE_INSTR_PAGE_FAULT;
                  l1i_state <= TRAP;
                end else if (pmp_fetch_fault) begin
                  rec_addr <= ifu_l1i.pc;
                  rec_tval <= (pmp_fetch_fault_lo || fetch_unmapped_fault)
                    ? ifu_l1i.pc : (ifu_l1i.pc + PcW'(2));
                  cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
                  l1i_state <= TRAP;
                end else begin
                  rec_addr <= ifu_l1i.pc;
                  if (sram_data_ready) begin
                    if (!hit) begin
                      l1i_addr  <= pc_ifu;
                      l1i_state <= RD_A;
                    end else if (!hit_next) begin
                      l1i_addr   <= pc_ifu_next;
                      l1i_fill_issue_idx <= '0;
                      l1i_state  <= RD_0;
                      fill_way_r <= fill_way_next_calc;
                    end else if (l1i_pf_trigger || l1i_fdip_trigger) begin
                      l1i_addr   <= l1i_pf_trigger ? pc_ifu_next4 : fdip_head_pa;
                      l1i_fill_issue_idx <= '0;
                      l1i_state  <= RD_0;
                      fill_way_r <= fill_way_pf_calc;
                      l1i_prefetch_active <= 1'b1;
                    end
                  end
                end
              end else if (ptw_req) begin
                l1i_addr  <= fetch_pc;
                rec_addr  <= ifu_l1i.pc;
                l1i_state <= PTWAIT;
              end
            end else begin
              if (pmp_fetch_fault) begin
                rec_addr <= ifu_l1i.pc;
                rec_tval <= (pmp_fetch_fault_lo || fetch_unmapped_fault)
                  ? ifu_l1i.pc : (ifu_l1i.pc + PcW'(2));
                cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
                l1i_state <= TRAP;
              end else begin
                rec_addr <= ifu_l1i.pc;
                if (sram_data_ready) begin
                  if (!hit) begin
                    l1i_addr   <= pc_ifu;
                    l1i_fill_issue_idx <= '0;
                    l1i_state  <= RD_0;
                    fill_way_r <= fill_way_calc;
                  end else if (!hit_next) begin
                    l1i_addr   <= pc_ifu_next;
                    l1i_fill_issue_idx <= '0;
                    l1i_state  <= RD_0;
                    fill_way_r <= fill_way_next_calc;
                  end else if (l1i_pf_trigger || l1i_fdip_trigger) begin
                    l1i_addr   <= l1i_pf_trigger ? pc_ifu_next4 : fdip_head_pa;
                    l1i_fill_issue_idx <= '0;
                    l1i_state  <= RD_0;
                    fill_way_r <= fill_way_pf_calc;
                    l1i_prefetch_active <= 1'b1;
                  end
                end
              end
            end
          end
        end
        PTWAIT: begin
          if (ptw_cancel) begin
            l1i_state <= IDLE;
          end else if (l1i_bus.ptw_rerr || ptw_access_fault) begin
            cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            rec_tval <= rec_addr;
            l1i_state <= TRAP;
          end else if (ptw_arvalid && pmp_iptw_fault) begin
            cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            rec_tval <= ifu_l1i.pc;
            l1i_state <= TRAP;
          end else if (ptw_done) begin
            if ((!vs_bare_fetch && pf_fetch_ptw) || !rapt_pkg::tlb_ppn_fits(ptw_result_ptag)) begin
              cause <= (!vs_bare_fetch && pf_fetch_ptw)
                  ? `RAPT_CAUSE_INSTR_PAGE_FAULT : `RAPT_CAUSE_INSTR_ACC_FAULT;
              rec_tval <= ifu_l1i.pc;
              l1i_state <= TRAP;
            end else begin
              l1i_addr  <= XLEN'({ptw_result_ptag, tlb_offset});
              l1i_state <= RD_A;
            end
          end else if (ptw_fault) begin
`ifdef RAPT_H_EXTENSION
            cause <= ptw_guest_fault
                ? `RAPT_CAUSE_INSTR_GUEST_PAGE_FAULT : `RAPT_CAUSE_INSTR_PAGE_FAULT;
            rec_gpa <= ptw_fault_gpa;
            rec_gptw <= ptw_fault_ptw;
`else
            cause <= `RAPT_CAUSE_INSTR_PAGE_FAULT;
`endif
            rec_tval <= ifu_l1i.pc;
            l1i_state <= TRAP;
          end
        end
        TRAP: begin
          l1i_state <= IDLE;
        end
        RD_A: begin
          // Guard: abort if pipeline flush or TLB invalidated (sfence.vma /
          // satp switch): pc_ifu depends on itlb_ptag which is 0 on TLB miss,
          // producing a garbage physical address (e.g. 0x68a).
          if (slow_select || cmu_bcast.flush_pipe || (mmu_en && !tlb_hit)) begin
            l1i_state <= IDLE;
          end else if (pmp_fetch_fault) begin
            // Post-PTW PMP check: page was translated but target PA is outside
            // any permitted PMP region for the current privilege level.
            rec_addr <= ifu_l1i.pc;
            rec_tval <= (pmp_fetch_fault_lo || fetch_unmapped_fault)
              ? ifu_l1i.pc : (ifu_l1i.pc + PcW'(2));
            cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            l1i_state <= TRAP;
          end else if (sram_data_ready) begin
            if (!hit) begin
              l1i_addr   <= pc_ifu;
              l1i_fill_issue_idx <= '0;
              l1i_state  <= RD_0;
              fill_way_r <= fill_way_calc;
            end else if (!hit_next) begin
              l1i_addr   <= pc_ifu_next;
              l1i_fill_issue_idx <= '0;
              l1i_state  <= RD_0;
              fill_way_r <= fill_way_next_calc;
            end else begin
              l1i_state <= IDLE;
            end
          end
        end
        RD_0: begin
          if (!raddr_valid) begin
            l1i_state <= IDLE;
            l1i_prefetch_active <= 1'b0;
          end else if (cache_ar_accept) begin
            if (l1i_bus.arburst) begin
              l1i_state <= FINA;
            end else begin
              ifq_head <= ifq_head + 1;
              if (RefillWords == 2) begin
                l1i_state <= RD_1;
              end else if (l1i_fill_issue_idx == RefillIdxW'(RefillWords - 1)) begin
                l1i_state <= FINA;
              end else begin
                l1i_fill_issue_idx <= l1i_fill_issue_idx + 1'b1;
              end
            end
          end
        end
        RD_1: begin
          if (!raddr_valid) begin
            l1i_state <= IDLE;
            l1i_prefetch_active <= 1'b0;
          end else if (cache_ar_accept) begin
            l1i_state <= FINA;
            ifq_head <= ifq_head + 1;
          end
        end
        FINA: begin
          // After IFU accepts the demand packet, the remaining beats are prefetches.
          if (overlap_handoff || (burst_inflight_q && ifu_l1i.valid && ifu_l1i.consumed)) begin
            l1i_prefetch_active <= 1'b1;
          end
          if (!raddr_valid) begin
            l1i_state <= IDLE;
            l1i_prefetch_active <= 1'b0;
          end else if ((ifq_valid == 0) && burst_finishing) begin
            if (!slow_select && !slow_active && !invalid_l1i && !wait_invalid
                && !cache_detached_q && !cache_cancel && l1i_pf_trigger) begin
              l1i_addr <= pc_ifu_next4;
              l1i_fill_issue_idx <= '0;
              l1i_state <= RD_0;
              fill_way_r <= fill_way_pf_calc;
              l1i_prefetch_active <= 1'b1;
            end else begin
              l1i_state <= IDLE;
              l1i_prefetch_active <= 1'b0;
            end
          end
        end
        default begin
          l1i_state <= IDLE;
        end
      endcase
    end

    // Reset must dominate an invalidation left pending by the previous fetch.
    if (!reset && (invalid_l1i || wait_invalid)) begin
      if ((l1i_state == IDLE) && !burst_inflight_q) begin
        wait_invalid <= 0;
      end else begin
        wait_invalid <= 1;
      end
    end
    // Accepted cache reads remain counted until every old response drains.
    // Detach their fill ownership on recovery, so a late data/error beat
    // cannot update a new same-PC fetch. IDLE waits for cache_orphan to clear.
    if (!reset && (cache_cancel || cache_error_current)) begin
      l1i_state <= cache_cancel ? IDLE : TRAP;
      l1i_prefetch_active <= 1'b0;
      if (!cache_cancel && cache_error_current) begin
        rec_addr <= ifu_l1i.pc;
        rec_tval <= ifu_l1i.pc + (cache_error_second ? PcW'(2) : PcW'(0));
        cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
      end
    end
    // Cache line arrival (tag fill handled by SRAM wen).
    if (l1i_fill_en) begin
      if (install_replace_q && L1I_N_WAYS == 2) begin
        replace_bit[idx_fetch] <= ~replace_bit[idx_fetch];
      end
    end
    if (ifq_push_en) ifq_base_addr <= cache_refill_addr[XLEN-1:IfqBaseLsb];

    // One static write cone per IFQ entry. A returning response consumes an
    // aliased entry before a same-cycle request can reuse it.
    for (int i = 0; i < int'(IFQ_SIZE); i++) begin
      if (reset || (cache_return && i == int'(ifq_tail))) begin
        ifq_valid[i] <= 1'b0;
      end else if (ifq_push_en && i == int'(ifq_head)) begin
        ifq_valid[i] <= 1'b1;
      end

      if (!ifq_valid[i] && i == int'(ifq_head)) begin
        ifq_word_offset[i] <= cache_refill_addr[IfqBaseLsb-1:2];
      end
    end
  end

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

`ifdef RAPT_SVA_ACTIVE
  logic ifq_same_refill, ifq_owned_address_matches, window_primary_way_matches;
  logic [XLEN-1:2] ifq_full_addr[IFQ_SIZE];
  // Compare compressed ownership against the former full-address storage.
  for (genvar slot = 0; slot < IFQ_SIZE; slot++) begin : g_ifq_owner_check
    always_ff @(posedge clock) begin
      if (!ifq_valid[slot] && ifq_head == $clog2(IFQ_SIZE)'(slot))
        ifq_full_addr[slot] <= cache_refill_addr[XLEN-1:2];
    end
  end
  assign ifq_owned_address_matches = fetch_addr[XLEN-1:2] == ifq_full_addr[ifq_tail];
  assign ifq_same_refill = cache_refill_addr[XLEN-1:IfqBaseLsb] == ifq_base_addr;
  assign window_primary_way_matches = window_way_sel[addr_offset] == hit_way_sel
      && window_way_sel[addr_offset_next] == hit_next_way_sel;
  `RAPT_SVA_IMPLY(clock, reset, L1I_IFQ_SHARED_BASE, ifq_push_en && (|ifq_valid), ifq_same_refill)
  `RAPT_SVA_IMPLY(clock, reset, L1I_IFQ_FULL_ADDRESS, ifq_valid[ifq_tail],
                  ifq_owned_address_matches)
  `RAPT_SVA(clock, reset, L1I_WINDOW_PRIMARY_WAY, window_primary_way_matches)
`endif

  `RAPT_SVA_IMPLY(clock, reset, L1I_REDIRECT_BLOCKS_PTW_REQUEST, flush_redirect_kills_fetch,
                  !ptw_req)
  `RAPT_SVA_IMPLY(clock, reset, L1I_SHARED_PMP_SLOW_OWNER, slow_active, l1i_state == IDLE)

endmodule
/* verilator lint_on PINCONNECTEMPTY */
