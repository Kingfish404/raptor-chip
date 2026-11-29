`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

`ifndef RAPT_L1I_REFILL_WORDS
`define RAPT_L1I_REFILL_WORDS 8
`endif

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

  logic [L1iTagW-1:0] addr_tag_next4;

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
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN-1:0] sram_base_addr;
  /* verilator lint_on UNUSEDSIGNAL */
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
  logic [31:0] install_data_q;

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

  wire fdip_burst_align = Burst64Capable && l1i_bus.burst_capable && (SectorOffBits < LineOffBits);
  wire [PcW-1:SectorOffBits] fdip_unit_mask = ~FdipTagW'(fdip_burst_align);
  wire [PcW-1:SectorOffBits] fdip_in_line =
      ifu_l1i.prefetch_pc[PcW-1:SectorOffBits] & fdip_unit_mask;
  wire [PcW-1:SectorOffBits] curr_v_line = ifu_l1i.pc[PcW-1:SectorOffBits] & fdip_unit_mask;
  wire fdip_enq = L1iPrefetchEnable && ifu_l1i.prefetch_valid
      && (fdip_in_line != curr_v_line)
      && (!fdip_last_valid_q || (fdip_in_line != (fdip_last_line_q & fdip_unit_mask)))
      && (fdip_count < (FdipBits + 1)'(FdipDepth));
  wire fdip_head_valid = (fdip_count != '0);
  wire [PcW-1:SectorOffBits] fdip_head_sec = fdip_q_line[fdip_head] & fdip_unit_mask;
  wire [XLEN-1:0] fdip_head_va =
      `RAPT_PC_SEXT(XLEN, {fdip_head_sec, {SectorOffBits{1'b0}}});
  wire fdip_same_page = (fdip_head_va[XLEN-1:12] == fetch_pc[XLEN-1:12]);
  wire [XLEN-1:0] fdip_head_pa = mmu_en
      ? {pc_ifu[XLEN-1:12], fdip_head_va[11:0]}
      : fdip_head_va;
  wire fdip_probe_active = L1iPrefetchEnable && !quad_end && fdip_head_valid
      && (!mmu_en || (tlb_hit && fdip_same_page));
  wire [XLEN-1:0] pf_probe_pa = fdip_probe_active ? fdip_head_pa : pc_ifu_next4;

  wire next_crosses_line = pc_ifu[1] && (&addr_offset);
  assign pc_ifu_next4 = (L1I_LINE_LEN >= 3 && quad_end)
      ? {pc_ifu[XLEN-1:L1I_LINE_LEN+2] + (XLEN - L1I_LINE_LEN - 2)'(1), {(L1I_LINE_LEN+2){1'b0}}}
      : (pc_ifu + 4);
  assign pc_ifu_next6 = pc_ifu + 6;
  assign addr_idx_next4 = pf_probe_pa[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];

  assign tlb_offset = fetch_pc[11:0];

  assign addr_tag = pc_ifu[PADDR_BITS-1:L1I_LEN+L1I_LINE_LEN+2];
  assign addr_idx = pc_ifu[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];
  assign addr_offset = pc_ifu[L1I_LINE_LEN+2-1:2];

  assign addr_idx_next = pc_ifu_next[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];
  assign addr_offset_next = pc_ifu_next[L1I_LINE_LEN+2-1:2];
  assign addr_tag_next4 = pf_probe_pa[PADDR_BITS-1:L1I_LEN+L1I_LINE_LEN+2];

  assign fetch_addr = {ifq_base_addr, ifq_word_offset[ifq_tail], 2'b00};
  assign tag_fetch = install_addr_q[PADDR_BITS-1:L1I_LEN+L1I_LINE_LEN+2];
  assign offset_fetch = install_addr_q[L1I_LINE_LEN+2-1:2];
  assign idx_fetch = install_addr_q[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];

  assign fetch_addr_valid = csr_bcast.immu_en || rapt_pkg::addr_cacheable(pc_ifu);
  assign raddr_valid = rapt_pkg::addr_executable(l1i_addr, 4'd3);
  // A speculative SRAM read cannot publish a packet. Redirects steer SRAM
  // immediately; predicted-successor read-ahead steers only after the current
  // PC's SRAM banks are already warmed in IDLE (registered state only).
  wire [L1I_LEN-1:0] sram_base_idx = sram_base_addr[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];
  wire [L1I_LINE_LEN-1:0] sram_base_offset = sram_base_addr[L1I_LINE_LEN+1:2];
  wire [L1I_LINE_LEN-1:0] sram_base_offset_next =
      sram_base_offset + L1I_LINE_LEN'(sram_base_addr[1]);
  wire [L1I_LEN-1:0] sram_base_idx_next = sram_base_idx
      + L1I_LEN'(sram_base_addr[1] && (&sram_base_offset));
  logic addr_valid_r;
  logic [L1I_LEN-1:0] window_read_index[L1I_LINE_SIZE];
  logic window_read_valid[L1I_LINE_SIZE];
  logic l1i_prefetch_active;
  logic l1i_pf_page_pmp_uniform;
  logic [L1iWayW-1:0] fill_way_pf_calc;
  wire sram_base_warmed = addr_valid_r && (l1i_state == IDLE || l1i_prefetch_active)
      && window_read_valid[sram_base_offset]
      && (window_read_index[sram_base_offset] == sram_base_idx)
      && (!sram_base_addr[1] || (window_read_valid[sram_base_offset_next]
          && window_read_index[sram_base_offset_next] == sram_base_idx_next));
  assign target_read_ahead = ifu_l1i.prefetch_valid && (!mmu_en || L1iViptSafe)
      && (ifu_l1i.cancel || sram_base_warmed);
  assign sram_base_addr = (mmu_en && L1iViptSafe) ? fetch_pc : pc_ifu;
  assign sram_read_idx = target_read_ahead
                       ? ifu_l1i.prefetch_pc[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2]
                       : sram_base_addr[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];
  assign sram_read_offset = target_read_ahead
                          ? ifu_l1i.prefetch_pc[L1I_LINE_LEN+1:2]
                          : sram_base_addr[L1I_LINE_LEN+1:2];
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
      wire selected_word = install_valid_off_q == L1I_LINE_LEN'(word_idx);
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
      assign way_tag_match_next[w] = next_crosses_line ? way_tag_match_next4[w] : way_tag_match[w];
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
  logic burst_inflight_q;
  logic burst_finishing;
  logic burst_install_en;
  logic [PADDR_BITS-1:2] burst_install_paddr;
  logic [31:0] burst_install_data;
  logic burst_first_q;
  logic [L1iWayW-1:0] burst_way_q;
  logic burst_resp_owned;
  logic burst_req_match_curr;
  logic burst_req_match_next;
  // Same-context flush_redirect repeats the flush_pipe prefetch PC. Keep that
  // read. Privilege, SATP, PMP, fence.i, and sfence still cancel here.
  wire flush_redirect_kills_fetch = cmu_bcast.flush_redirect && !cmu_bcast.fetch_context_stable;
  assign cache_cancel = invalid_l1i || cmu_bcast.flush_pipe || flush_redirect_kills_fetch;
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
  assign l1i_bus.araddr = slow_active ? (slow_ptw ? slow_ptw_addr : slow_read_addr) : ptw_arvalid
    ? ptw_araddr
    : cache_refill_addr;
  assign l1i_bus.arvalid = slow_active ? (slow_ptw || slow_read) : ptw_arvalid
    ? !pmp_iptw_fault
    : !cache_cancel && raddr_valid && ((RefillWords == 2)
      ? (l1i_state == RD_0 || l1i_state == RD_1)
      : (l1i_state == RD_0));
  assign l1i_bus.ar_ptw = slow_active ? slow_ptw : ptw_arvalid;

  assign l1i_bus.rpbmt = slow_active && !slow_ptw ? slow_read_pbmt : 2'b00;
  assign l1i_bus.arburst = !slow_active && !ptw_arvalid && burst64_mode;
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
    logic [15:0] b64_word_rdy_q;
    logic [31:0] b64_buf_q[16];

    logic b64_buf_has_word;
    logic [3:0] b64_buf_sel;
    always_comb begin
      b64_buf_has_word = 1'b0;
      b64_buf_sel = 4'd0;
      for (int k = 15; k >= 0; k--) begin
        if (b64_word_rdy_q[k]) begin
          b64_buf_has_word = 1'b1;
          b64_buf_sel = 4'(k);
        end
      end
    end

    wire b64_start = cache_ar_accept && l1i_bus.arburst;
    wire b64_beat_fire = cache_return && b64_inflight_q && (b64_rx_cnt_q < 4'd8);
    wire [2:0] b64_beat_idx = b64_rx_cnt_q[2:0];
    wire [3:0] b64_even_idx = {b64_beat_idx, 1'b0};
    wire [3:0] b64_odd_idx  = {b64_beat_idx, 1'b1};
    wire b64_kill_install = invalid_l1i || install_stale_q;
    wire b64_beat_ok = b64_beat_fire && !l1i_bus.rerr && !b64_kill_install;
    wire b64_use_buf = b64_inflight_q && !b64_kill_install && b64_buf_has_word;
    wire b64_use_bypass = b64_inflight_q && !b64_kill_install && !b64_buf_has_word && b64_beat_ok;
    wire [3:0] b64_inst_word = b64_use_buf ? b64_buf_sel : b64_even_idx;

    assign burst_inflight_q = b64_inflight_q;
    assign burst_finishing = !b64_inflight_q
        || ((b64_rx_cnt_q == 4'd8) && ((b64_word_rdy_q == 16'd0) || b64_kill_install));
    assign burst_install_en = b64_use_buf || b64_use_bypass;
    assign burst_install_paddr = {b64_base_q[PADDR_BITS-1:6], b64_inst_word};
    assign burst_install_data = b64_use_buf ? b64_buf_q[b64_buf_sel] : l1i_bus.rdata[31:0];
    assign burst_first_q = b64_first_q;
    assign burst_way_q = b64_way_q;
    assign burst_resp_owned = !slow_active && b64_inflight_q && !cache_cancel
        && !cache_detached_q && l1i_bus.rvalid && (b64_rx_cnt_q < 4'd8);
    assign burst_req_match_curr = ({b64_base_q, b64_beat_idx} == pc_ifu[XLEN-1:3]);
    assign burst_req_match_next = ({b64_base_q, b64_beat_idx} == pc_ifu_next[XLEN-1:3]);

    always_ff @(posedge clock) begin
      if (reset) begin
        b64_inflight_q <= 1'b0;
        b64_first_q    <= 1'b0;
        b64_base_q     <= '0;
        b64_way_q      <= '0;
        b64_rx_cnt_q   <= 4'd0;
        b64_word_rdy_q <= 16'd0;
      end else if (b64_start) begin
        b64_inflight_q <= 1'b1;
        b64_first_q    <= 1'b1;
        b64_base_q     <= l1i_addr[XLEN-1:6];
        b64_way_q      <= fill_way_r;
        b64_rx_cnt_q   <= 4'd0;
        b64_word_rdy_q <= 16'd0;
      end else if (b64_inflight_q) begin
        if (b64_beat_fire) b64_rx_cnt_q <= b64_rx_cnt_q + 4'd1;
        if (burst_install_en) b64_first_q <= 1'b0;
        if (b64_kill_install) begin
          b64_word_rdy_q <= 16'd0;
          if ((b64_rx_cnt_q == 4'd8) || (b64_beat_fire && (b64_rx_cnt_q == 4'd7)))
            b64_inflight_q <= 1'b0;
        end else begin
          for (int w = 0; w < 16; w++) begin
            automatic logic set_even = b64_beat_ok && b64_buf_has_word && (b64_even_idx == 4'(w));
            automatic logic set_odd  = b64_beat_ok && (b64_odd_idx == 4'(w));
            if (set_even) b64_buf_q[w] <= l1i_bus.rdata[31:0];
            if (set_odd) b64_buf_q[w] <= l1i_bus.rdata[63:32];
            if (set_even || set_odd) b64_word_rdy_q[w] <= 1'b1;
            else if (b64_use_buf && (b64_buf_sel == 4'(w))) b64_word_rdy_q[w] <= 1'b0;
          end
          if ((b64_rx_cnt_q == 4'd8) && (b64_word_rdy_q == 16'd0)) begin
            b64_inflight_q <= 1'b0;
          end
        end
      end
    end
  end else begin : g_no_burst64
    assign burst64_mode         = 1'b0;
    assign burst_inflight_q     = 1'b0;
    assign burst_finishing      = 1'b1;
    assign burst_install_en     = 1'b0;
    assign burst_install_paddr  = '0;
    assign burst_install_data   = '0;
    assign burst_first_q        = 1'b0;
    assign burst_way_q          = '0;
    assign burst_resp_owned     = 1'b0;
    assign burst_req_match_curr = 1'b0;
    assign burst_req_match_next = 1'b0;
  end

  // Cache refills and IPTW reads have distinct AXI IDs. A cache response may
  // therefore complete while the walker is busy and must still be consumed.
  logic sram_data_ready;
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
    install_data_q <= burst_install_en ? burst_install_data : l1i_fill_data;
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
  assign l1i_fill_en = install_valid_q && !invalid_l1i;
  assign l1i_tag_valid_set = l1i_fill_en && install_replace_q;
  assign l1i_tag_inv = invalid_l1i || (wait_invalid && (l1i_state == IDLE) && !burst_inflight_q);
  assign fill_word_mask = {{L1I_LINE_SIZE - 1{1'b0}}, 1'b1} << offset_fetch;
  assign cache_ar_accept = cache_issue;
  assign ifq_push_en = cache_ar_accept && !l1i_bus.arburst;

  logic [1:0] ptw_result_pbmt;
  logic [1:0] ptw_result_level;
  // --- ITLB ---
  if (`RAPT_ITLB_POLICY < 0 || `RAPT_ITLB_POLICY > 2) begin : g_invalid_itlb_policy
    initial $fatal(1, "RAPT_ITLB_POLICY must be 0, 1 or 2");
  end
  rapt_tlb #(
      .XLEN(XLEN),
      .ENTRIES(`RAPT_ITLB_ENTRIES),
      .TlbLru(`RAPT_ITLB_POLICY == 1),
      .TlbPlru(`RAPT_ITLB_POLICY == 2)
  ) u_itlb (
      .clock(clock),
      .reset(reset),
      .flush((`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time) || hgatp_itlb_flush),
      .sfence_valid(cmu_bcast.sfence_valid),
      .sfence_vpn(cmu_bcast.sfence_vpn),
      .sfence_asid(cmu_bcast.sfence_asid),
      .sfence_all_vpn(cmu_bcast.sfence_all_vpn),
      .sfence_all_asid(cmu_bcast.sfence_all_asid),
      .lookup_vtag(fetch_pc[XLEN-1:12]),
      .lookup_valid(mmu_en && ifu_l1i.consumed && !ifu_l1i.cancel && !cache_cancel),
      .lookup_asid(itlb_asid),
`ifdef RAPT_H_EXTENSION
      .lookup_mode(itlb_mode),
`endif
      .hit(tlb_hit),
      .ptag(itlb_ptag),
      .pte_flags(itlb_pte),
      .pbmt(itlb_pbmt),
      .fill_valid((l1i_state == PTWAIT) && ptw_done),
      .fill_ptag(ptw_result_ptag),
      .fill_vtag(ptw_result_vtag),
      .fill_asid(itlb_asid),
`ifdef RAPT_H_EXTENSION
      .fill_mode(itlb_mode),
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
      .flush_pwc(cmu_bcast.fence_time || cmu_bcast.sfence_valid || hgatp_itlb_flush),
      .req_valid(ptw_req),
      .kill(cmu_bcast.fence_time || cmu_bcast.flush_pipe || (!slow_active && l1i_bus.ptw_rerr)),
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

  logic pf_fetch_tlb, pf_fetch_ptw;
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
      .sram_data_ready(sram_data_ready),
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
    assign hit_accepted = hit && (l1i_state == IDLE || l1i_state == RD_A) && rec_addr == ifu_l1i.pc;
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
      .read_data(data_bank_rdata),
      .read_index(data_bank_raddr_d1),
      .read_valid(data_bank_rvalid_d1)
  );

  // A circular window shares each fixed word column's 32-bit way mux among
  // every output. Selecting [way][word] separately per output duplicates a
  // whole line-wide way mux. Word holes still select way zero, preserving
  // instruction-length discovery and SRAM warmup on a miss.
  logic [31:0] fetch_window[L1I_LINE_SIZE];
  logic [L1iWayW-1:0] window_way_sel[L1I_LINE_SIZE];
  for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_window
    wire next_line = (L1I_LINE_LEN >= 3)
        ? (quad_end && word_idx < 4)
        : ((&addr_offset) && word_idx != L1I_LINE_SIZE - 1);
    wire [L1I_N_WAYS-1:0] column_hit;
    for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_hit
      assign column_hit[way] = next_line
          ? way_tag_match_next4[way] && valid_next4[way][word_idx]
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

  // Word selection from SRAM banks for instruction output
  /* verilator lint_off UNUSEDSIGNAL */
  logic [31:0] l1i_word_current, l1i_word_next;
  /* verilator lint_on UNUSEDSIGNAL */
  assign l1i_word_current = fetch_window[addr_offset];
  assign l1i_word_next = fetch_window[addr_offset_next];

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
  assign is_c = way_is_c[hit_way_sel];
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
  assign first_half_ready = hit && addr_valid_r
    && window_read_valid[addr_offset]
    && window_read_index[addr_offset] == addr_idx;
  assign sram_data_ready = addr_valid_r
    && window_read_valid[addr_offset]
    && (window_read_index[addr_offset] == addr_idx)
    && (is_c || (window_read_valid[addr_offset_next]
                 && window_read_index[addr_offset_next] == addr_idx_next));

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
          && hit && sram_data_ready && (hit_next || is_c) && !wait_invalid);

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
          ? (way_tag_match_next4[w] && valid_next4[w][addr_offset_n1])
          : (way_tag_match[w] && valid_curr[w][addr_offset_n1]);
      assign way_hit_n2[w] = n2_wraps
          ? (way_tag_match_next4[w] && valid_next4[w][addr_offset_n2])
          : (way_tag_match[w] && valid_curr[w][addr_offset_n2]);
    end
  endgenerate

  assign hit_n1 = |way_hit_n1;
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
    assign l1i_word_n1 = fetch_window[addr_offset_n1];
    assign l1i_word_n2 = fetch_window[addr_offset_n2];
    assign sram_n1_ready = addr_valid_r && window_read_valid[addr_offset_n1]
        && window_read_index[addr_offset_n1] == n1_expected_idx;
    assign sram_n2_ready = addr_valid_r && window_read_valid[addr_offset_n2]
        && window_read_index[addr_offset_n2] == n2_expected_idx;
  end
  // For 64B diagonal lines (L1I_LINE_LEN >= 3), the second tag port covers
  // the next line across the entire last quad (words 12..15).
  assign n2_same_line_as_next4 = !n2_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
                              == lookahead_n2_addr[XLEN-1:L1I_LINE_LEN+2]);

  assign ifu_l1i.inst_n1 = pc_ifu[1] ? l1i_word_next : l1i_word_n1;

  // Each lookahead valid authorizes the complete aligned word, not merely
  // the halfword consumed by the former two-slot path. Suppression forces
  // primary refetch, where the precise fault machinery handles the address.
  assign ifu_l1i.inst_n1_valid = !slow_active && !slow_select && !pmp_n1_fetch_fault
    && (!mmu_en || !lookahead_n1_page[12])
    && (pc_ifu[1]
      ? (hit_next && window_read_valid[addr_offset_next]
         && (window_read_index[addr_offset_next] == addr_idx_next))
      : (hit_n1 && sram_n1_ready));
  assign ifu_l1i.inst_n2 = l1i_word_n2;
  assign ifu_l1i.inst_n2_valid = !slow_active && !slow_select && !pmp_n2_fetch_fault
      && n2_same_line_as_next4
      && (!mmu_en || !lookahead_n2_page[12])
      && hit_n2 && sram_n2_ready;
`ifdef RAPT_FETCH_WIDE
  // The extra banks are read in parallel with n1/n2. Only words in the line
  // covered by the next4 tag read may enter the wide window.
  logic [L1I_LINE_LEN-1:0] addr_offset_n3, addr_offset_n4;
  logic [L1I_N_WAYS-1:0] way_hit_n3, way_hit_n4;
  logic hit_n3, hit_n4, sram_n3_ready, sram_n4_ready;
  logic n3_same_line_as_next4, n4_same_line_as_next4;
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
        ? (way_tag_match_next4[w] && valid_next4[w][addr_offset_n3])
        : (way_tag_match[w] && valid_curr[w][addr_offset_n3]);
    assign way_hit_n4[w] = n4_wraps
        ? (way_tag_match_next4[w] && valid_next4[w][addr_offset_n4])
        : (way_tag_match[w] && valid_curr[w][addr_offset_n4]);
  end
  assign hit_n3 = |way_hit_n3;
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
    assign ifu_l1i.inst_n3 = data_bank_rdata[way_n3][addr_offset_n3];
    assign ifu_l1i.inst_n4 = data_bank_rdata[way_n4][addr_offset_n4];
    assign sram_n3_ready = addr_valid_r && data_bank_rvalid_d1[way_n3][addr_offset_n3]
        && data_bank_raddr_d1[way_n3][addr_offset_n3] == n3_expected_idx;
    assign sram_n4_ready = addr_valid_r && data_bank_rvalid_d1[way_n4][addr_offset_n4]
        && data_bank_raddr_d1[way_n4][addr_offset_n4] == n4_expected_idx;
  end else begin : g_window_wide_lookahead
    assign ifu_l1i.inst_n3 = fetch_window[addr_offset_n3];
    assign ifu_l1i.inst_n4 = fetch_window[addr_offset_n4];
    assign sram_n3_ready = addr_valid_r && window_read_valid[addr_offset_n3]
        && window_read_index[addr_offset_n3] == n3_expected_idx;
    assign sram_n4_ready = addr_valid_r && window_read_valid[addr_offset_n4]
        && window_read_index[addr_offset_n4] == n4_expected_idx;
  end
  assign n3_same_line_as_next4 = !n3_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
      == lookahead_n3_addr[XLEN-1:L1I_LINE_LEN+2]);
  assign n4_same_line_as_next4 = !n4_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
      == lookahead_n4_addr[XLEN-1:L1I_LINE_LEN+2]);
  assign ifu_l1i.inst_n3_valid = !slow_active && !slow_select && !pmp_n3_fetch_fault
      && n3_same_line_as_next4
      && (!mmu_en || !lookahead_n3_page[12])
      && hit_n3 && sram_n3_ready;
  assign ifu_l1i.inst_n4_valid = !slow_active && !slow_select && !pmp_n4_fetch_fault
      && n4_same_line_as_next4
      && (!mmu_en || !lookahead_n4_page[12])
      && hit_n4 && sram_n4_ready;
`endif
`endif

  // Virtual address zero is valid: resolve every enabled-MMU TLB miss through
  // the page tables, then apply physical execute permissions to the result.
  assign ptw_req = !slow_active && !slow_select && !cache_orphan && (l1i_state == IDLE)
      && mmu_en && !tlb_hit
      && !invalid_l1i && !wait_invalid
      && !cmu_bcast.flush_pipe && !flush_redirect_kills_fetch
      && !ptw_busy;

  // Before SRAM data is ready, conservatively check four bytes; once decoded,
  // compressed instructions narrow the checked range to two bytes. Like PMP
  // in u_access, compute the fixed-size PMA checks before the late size select.
  // Physical execute permission is independent of PMP and PTE.X. Device
  // regions must fault even in Bare mode instead of endlessly retrying.
  logic fetch_unmapped_fault;
  assign fetch_unmapped_fault = sram_data_ready && is_c ? !rapt_pkg::addr_executable(
      pc_ifu, 4'd1
  ) : !rapt_pkg::addr_executable(
      pc_ifu, 4'd3
  );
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
  wire l1i_pf_same_page = (pc_ifu_next4[XLEN-1:12] == pc_ifu[XLEN-1:12]);
  wire l1i_pf_trigger = L1iPrefetchEnable && quad_end && !(|way_pf_hit)
      && l1i_pf_same_page && l1i_pf_page_pmp_uniform
      && rapt_pkg::addr_cacheable(pc_ifu_next4)
      && rapt_pkg::addr_executable(pc_ifu_next4, 4'd3)
      && (!mmu_en || (tlb_hit && itlb_pbmt == 2'b00 && !(!vs_bare_fetch && pf_fetch_tlb)))
      && !pmp_fetch_fault && !ifu_l1i.cancel && !cmu_bcast.flush_pipe;
  wire l1i_fdip_trigger = fdip_probe_active && !(|way_pf_hit)
      && l1i_pf_page_pmp_uniform
      && rapt_pkg::addr_cacheable(fdip_head_pa)
      && rapt_pkg::addr_executable(fdip_head_pa, 4'd3)
      && (!mmu_en || (tlb_hit && itlb_pbmt == 2'b00 && !(!vs_bare_fetch && pf_fetch_tlb)))
      && !pmp_fetch_fault && !ifu_l1i.cancel && !cmu_bcast.flush_pipe;
  wire fdip_pop = fdip_head_valid && (
      (fdip_head_sec == curr_v_line)
      || (fdip_probe_active && (|way_pf_hit))
      || (mmu_en && tlb_hit && !fdip_same_page)
      || (l1i_state == IDLE && sram_data_ready && hit && hit_next
          && !l1i_pf_trigger && l1i_fdip_trigger)
  );
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe || invalid_l1i || wait_invalid) begin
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
              end else begin
                if (!ptw_busy) begin
                  // PTW request issued via ptw_req
                  l1i_addr  <= fetch_pc;
                  rec_addr  <= ifu_l1i.pc;
                  l1i_state <= PTWAIT;
                end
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
          if (cmu_bcast.flush_pipe) begin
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
              // PTW completed: TLB filled by u_itlb, compute physical address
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
          if (!raddr_valid) begin
            l1i_state <= IDLE;
            l1i_prefetch_active <= 1'b0;
          end else if ((ifq_valid == 0) && burst_finishing) begin
            l1i_state <= IDLE;
            l1i_prefetch_active <= 1'b0;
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
