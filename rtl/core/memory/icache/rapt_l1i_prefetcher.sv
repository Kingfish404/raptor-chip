`include "rapt.svh"
`include "rapt_if.svh"

// L1I next-line / FDIP target prefetcher, next4 VIPT/PIPT probe address
// generation, PMP authorization, and 64-byte overlapping burst engine.
/* verilator lint_off PINCONNECTEMPTY */
module rapt_l1i_prefetcher #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter int L1I_LEN = `RAPT_L1I_LEN,
    parameter int L1I_LINE_LEN = `RAPT_L1I_LINE_LEN,
    parameter int unsigned L1I_LINE_SIZE = 2 ** L1I_LINE_LEN,
    parameter unsigned L1I_N_WAYS = `RAPT_L1I_N_WAYS,
    parameter unsigned L1iWayW = L1I_N_WAYS > 1 ? $clog2(L1I_N_WAYS) : 1,
    parameter int unsigned RefillBytes = 4 * L1I_LINE_SIZE,
    parameter bit L2Cache = rapt_pkg::L2LinkConfig.cache,
    parameter int L2LineOffset = rapt_pkg::L2LinkConfig.line_offset,
    parameter int PcW = `RAPT_PC_BITS_OF(XLEN)
) (
    input logic clock,
    input logic reset,

    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    pmp_state_if.in pmp_state,

    /* verilator lint_off UNUSEDSIGNAL */
    input logic [PcW-1:0] ifu_pc,
    input logic ifu_cancel,
    input logic [PcW-1:0] ifu_prefetch_pc,
    input logic ifu_prefetch_valid,
    input logic [PcW-1:0] ifu_fdip_pc,
    input logic ifu_fdip_valid,
    input logic [XLEN-1:0] fetch_pc,
    input logic [XLEN-1:0] pc_ifu,
    input logic [XLEN-1:0] pc_ifu_next,
    input logic [XLEN-1:0] l1i_addr,
    input logic [L1iWayW-1:0] fill_way_r,
    input logic [L1iWayW-1:0] fill_way_pf_calc,
    input logic quad_end,
    input logic mmu_en,
    input logic tlb_hit,
    input logic [1:0] itlb_pbmt,
    input logic vs_bare_fetch,
    input logic pf_fetch_tlb,
    input logic pmp_fetch_fault,
    input logic fdip_xlate_hit,
    input logic fdip_xlate_allowed,
    input logic [PADDR_BITS-1:12] fdip_ppn,
    input logic [L1I_N_WAYS-1:0] way_tag_match_next4,
    input logic [L1I_LINE_SIZE-1:0] valid_next4[L1I_N_WAYS],
    input logic hit,
    input logic hit_next,
    input logic sram_data_ready,
    input logic in_idle,
    input logic in_fina,
    input logic in_refill_busy,
    input logic l1i_prefetch_active,
    input logic slow_select,
    input logic slow_active,
    input logic ptw_arvalid,
    input logic cache_ar_accept,
    input logic cache_return,
    input logic cache_cancel,
    input logic cache_detached_q,
    input logic install_stale_q,
    input logic invalid_l1i,
    input logic wait_invalid,
    input logic itlb_flush,
    input logic bus_burst_capable,
    input logic bus_arburst,
    input logic bus_rvalid,
    input logic bus_rerr,
    /* verilator lint_on UNUSEDSIGNAL */

    output logic fdip_ready,
    output logic [XLEN-1:0] fdip_head_va,
    output logic fdip_same_page,
    output logic [XLEN-1:0] fdip_head_pa,
    output logic [XLEN-1:0] pf_probe_pa,
    output logic [XLEN-1:0] pc_ifu_next4,
    output logic [L1I_LEN-1:0] addr_idx_next4,
    output logic [PADDR_BITS-L1I_LEN-L1I_LINE_LEN-3:0] addr_tag_next4,
    output logic [PADDR_BITS-L1I_LEN-L1I_LINE_LEN-3:0] demand_tag_next4,
    output logic l1i_pf_trigger,
    output logic l1i_fdip_trigger,
    output logic burst64_mode,
    output logic overlap_request,
    output logic overlap_handoff,
    output logic burst_inflight_q,
    output logic burst_finishing,
    output logic burst_install_en,
    output logic [PADDR_BITS-1:2] burst_install_paddr,
    output logic burst_first_q,
    output logic [L1iWayW-1:0] burst_way_q,
    output logic burst_resp_owned,
    output logic burst_req_match_curr,
    output logic burst_req_match_next
);
  localparam bit Burst64Capable = (XLEN == 64) && (L1I_LINE_LEN >= 4);
  localparam bit L1iPrefetchEnable = (`RAPT_L1I_PREFETCH != 0) && (L1I_LINE_LEN >= 3);
  localparam bit L1iViptSafe = (L1I_LEN + L1I_LINE_LEN + 2) <= 12;

  // --- Eight-entry FDIP target prefetch queue ---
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
  localparam int TagLsb = L1I_LEN + LineOffBits;

  logic [PcW-1:SectorOffBits] fdip_q_line[FdipDepth];
  logic [FdipBits-1:0] fdip_head, fdip_tail;
  logic [FdipBits:0] fdip_stored_q;
  logic [PcW-1:SectorOffBits] fdip_last_line_q;
  logic fdip_last_valid_q;
  logic fdip_offer_q;
  logic [PcW-1:SectorOffBits] fdip_origin_q, fdip_mask_q;

  wire fdip_burst_align = Burst64Capable && bus_burst_capable && (SectorOffBits < 6);
  wire [PcW-1:SectorOffBits] fdip_unit_mask = fdip_burst_align
      ? ~FdipTagW'(63 >> SectorOffBits) : '1;
  // Write each offer into a free tail slot before comparing addresses. At
  // the next edge an accepted offer advances the tail, while a duplicate
  // can be overwritten in place. Include the decision in live occupancy so
  // an empty queue can still probe the new target on the very next cycle.
  wire [PcW-1:SectorOffBits] pending_line = fdip_q_line[fdip_tail];
  wire fdip_enq = fdip_offer_q && pending_line != fdip_origin_q
      && (!fdip_last_valid_q || pending_line != (fdip_last_line_q & fdip_mask_q));
  wire [FdipBits-1:0] write_slot = fdip_tail + FdipBits'(fdip_enq);
  wire [FdipBits:0] fdip_count = fdip_stored_q + (FdipBits + 1)'(fdip_enq);
  wire room = fdip_count < (FdipBits + 1)'(FdipDepth);
  assign fdip_ready = L1iPrefetchEnable && room && in_refill_busy;

  wire walk_valid = `RAPT_FDIP_RUNAHEAD != 0 && ifu_fdip_valid;
  wire [PcW-1:SectorOffBits] fdip_hint = walk_valid ? ifu_fdip_pc[PcW-1:SectorOffBits]
      : ifu_prefetch_pc[PcW-1:SectorOffBits];
  wire [PcW-1:SectorOffBits] fdip_in_line = fdip_hint & fdip_unit_mask;
  wire [PcW-1:SectorOffBits] curr_v_line = ifu_pc[PcW-1:SectorOffBits] & fdip_unit_mask;
  wire fdip_capture = L1iPrefetchEnable && (walk_valid || ifu_prefetch_valid) && room;
  wire fdip_head_valid = (fdip_count != '0);
  wire [PcW-1:SectorOffBits] fdip_head_sec = fdip_q_line[fdip_head] & fdip_unit_mask;
  wire [PcW-1:0] fdip_head_pc = {fdip_head_sec, {SectorOffBits{1'b0}}};
  assign fdip_head_va = `RAPT_PC_SEXT(XLEN, fdip_head_pc);
  assign fdip_same_page = (fdip_head_va[XLEN-1:12] == fetch_pc[XLEN-1:12]);
  assign fdip_head_pa = mmu_en
      ? XLEN'({fdip_ppn, fdip_head_va[11:0]}) : rapt_pkg::canonical_paddr(fdip_head_va);
  wire fdip_probe_active = L1iPrefetchEnable && !quad_end && fdip_head_valid
      && (!mmu_en || (tlb_hit && fdip_xlate_hit));

  function automatic logic [XLEN-1:0] next4_address(input logic [XLEN-1:0] addr,
                                                    input logic last_quad);
    if (L1I_LINE_LEN >= 3 && last_quad)
      return {addr[XLEN-1:LineOffBits] + 1'b1, {LineOffBits{1'b0}}};
    return addr + XLEN'(4);
  endfunction

  assign pf_probe_pa = fdip_probe_active ? fdip_head_pa : next4_address(pc_ifu, quad_end);

  logic l1i_pf_same_page;
  if (L1iViptSafe && L1I_LINE_LEN >= 3) begin : g_vipt_next4
    wire [12:0] fetch_next4_va_low = quad_end
        ? {({1'b0, fetch_pc[11:LineOffBits]} + 1'b1), {LineOffBits{1'b0}}}
        : {1'b0, fetch_pc[11:0]} + 13'd4;
    // The idle port may probe any queued index. FDIP consumes it only after
    // translation succeeds. Wrapping demand words own it in the last quad.
    wire fdip_idx_steer = L1iPrefetchEnable && !quad_end && fdip_head_valid;
    wire [11:0] probe_offset = fdip_idx_steer ? fdip_head_va[11:0] : fetch_next4_va_low[11:0];
    /* verilator lint_off UNUSEDSIGNAL */
    wire [PADDR_BITS-1:0] mmu_probe_pa = {pc_ifu[PADDR_BITS-1:12], probe_offset};
    wire [XLEN-1:0] bare_next4_pa = next4_address(rapt_pkg::canonical_paddr(fetch_pc), quad_end);
    wire [XLEN-1:0] bare_probe_pa = fdip_idx_steer ? fdip_head_va : bare_next4_pa;
    /* verilator lint_on UNUSEDSIGNAL */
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

  // --- 64-byte full-line burst & overlapping FDIP burst ---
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
    assign burst64_mode = bus_burst_capable && b64_in_ram && b64_pmp_uniform;

    logic b64_inflight_q, b64_first_q;
    logic [XLEN-1:6] b64_base_q;
    logic [L1iWayW-1:0] b64_way_q;
    localparam int ByteBits = $clog2(`RAPT_MEM_DATA_W / 8);
    localparam int IndexBits = 6 - ByteBits;
    localparam int Beats = 1 << IndexBits;
    logic [IndexBits:0] b64_rx_cnt_q;
    logic next_valid_q, background_q;
    // The immediate SRAM steering hint may be a cold packet fallthrough.
    // Only predictions admitted by the lookahead walker can overlap demand.
    logic [FdipDepth-1:0] fdip_walk_entry;
    always_ff @(posedge clock) if (fdip_capture) fdip_walk_entry[write_slot] <= walk_valid;
    logic [PADDR_BITS-1:6] next_base_q;
    logic [L1iWayW-1:0] next_way_q;
    wire b64_start = cache_ar_accept && bus_arburst && !overlap_request;
    // L1I responses share one ordered bus ID. Reserve a second destination
    // before issuing its AR. Never reserve a victim in the active fill's set.
    wire [XLEN-1:0] pf_end = fdip_head_pa | XLEN'(63);
    wire other_set = fdip_head_pa[TagLsb-1:LineOffBits] != b64_base_q[TagLsb-1:LineOffBits];
    wire demand_served = !background_q || (hit && hit_next)
        || b64_base_q == pc_ifu[XLEN-1:6];
    assign overlap_request = `RAPT_FDIP_RUNAHEAD != 0 && `RAPT_FDIP_OVERLAP != 0
        && BurstLineGuard <= `RAPT_PMP_GRANULARITY_LOG2 && bus_burst_capable
        && in_fina && b64_inflight_q && int'(b64_rx_cnt_q) < Beats - 1 && !next_valid_q
        && !cache_detached_q && !slow_select && !slow_active && !ptw_arvalid && other_set
        && fdip_walk_entry[fdip_head] && demand_served && l1i_fdip_trigger
        && rapt_pkg::refill_ram_span(fdip_head_pa, pf_end);
    assign overlap_handoff = next_valid_q && cache_return && int'(b64_rx_cnt_q) == Beats - 1;
    wire reserve = overlap_request && cache_ar_accept;
    always_ff @(posedge clock) begin
      if (reset || overlap_handoff) next_valid_q <= 1'b0;
      else if (reserve) next_valid_q <= 1'b1;
      if (reserve) begin
        next_base_q <= fdip_head_pa[PADDR_BITS-1:6];
        next_way_q <= fill_way_pf_calc;
      end
    end
    wire b64_beat_fire = cache_return && b64_inflight_q && (int'(b64_rx_cnt_q) < Beats);
    wire [IndexBits-1:0] b64_beat_idx = b64_rx_cnt_q[IndexBits-1:0];
    // Publish all word valid bits on the same edge as the beat's SRAM write.
    assign burst_inflight_q = b64_inflight_q;
    assign burst_finishing = !b64_inflight_q || int'(b64_rx_cnt_q) == Beats;
    assign burst_install_en = b64_beat_fire && !bus_rerr && !invalid_l1i && !install_stale_q;
    assign burst_install_paddr = {b64_base_q[PADDR_BITS-1:6], b64_beat_idx, {(ByteBits-2){1'b0}}};
    assign burst_first_q = b64_first_q;
    assign burst_way_q = b64_way_q;
    assign burst_resp_owned = !slow_active && !background_q && b64_inflight_q && !cache_cancel
        && !cache_detached_q && bus_rvalid && (int'(b64_rx_cnt_q) < Beats);
    assign burst_req_match_curr = ({b64_base_q, b64_beat_idx} == pc_ifu[XLEN-1:ByteBits]);
    assign burst_req_match_next = ({b64_base_q, b64_beat_idx} == pc_ifu_next[XLEN-1:ByteBits]);

    always_ff @(posedge clock) begin
      if (reset) begin
        b64_inflight_q <= 1'b0;
        background_q   <= 1'b0;
        b64_first_q    <= 1'b0;
        b64_base_q     <= '0;
        b64_way_q      <= '0;
        b64_rx_cnt_q   <= '0;
      end else if (b64_start) begin
        b64_inflight_q <= 1'b1;
        background_q   <= l1i_prefetch_active;
        b64_first_q    <= 1'b1;
        b64_base_q     <= l1i_addr[XLEN-1:6];
        b64_way_q      <= fill_way_r;
        b64_rx_cnt_q   <= '0;
      end else if (overlap_handoff) begin
        background_q <= 1'b1;
        b64_base_q <= (XLEN - 6)'(next_base_q);
        b64_way_q <= next_way_q;
        b64_first_q <= 1'b1;
        b64_rx_cnt_q <= '0;
      end else if (b64_inflight_q) begin
        if (b64_beat_fire) b64_rx_cnt_q <= b64_rx_cnt_q + 1'b1;
        if (burst_install_en) b64_first_q <= 1'b0;
        if (int'(b64_rx_cnt_q) == Beats) b64_inflight_q <= 1'b0;
      end
    end
  end else begin : g_no_burst64
    assign overlap_request      = 1'b0;
    assign overlap_handoff      = 1'b0;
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

  // --- Next-line & FDIP permission checks and queue management ---
  logic l1i_pf_page_pmp_uniform;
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

  // Failed words stay missing: FINA would restart their prefetch forever.
  // Return to IDLE first, where an instruction that needs the word requests
  // it on demand and reports the error.
  logic refill_error_q;
  always_ff @(posedge clock) begin
    if (reset || in_idle) refill_error_q <= 1'b0;
    else if (cache_return && bus_rerr) refill_error_q <= 1'b1;
  end

  wire pf_page_allowed = !mmu_en || (tlb_hit && itlb_pbmt == 0 && (vs_bare_fetch || !pf_fetch_tlb));
  assign l1i_pf_trigger = L1iPrefetchEnable && quad_end && !(|way_pf_hit) && !refill_error_q
      && l1i_pf_same_page && l1i_pf_page_pmp_uniform
      && rapt_pkg::addr_cacheable(
      pc_ifu_next4
  ) && rapt_pkg::addr_executable(
      pc_ifu_next4, 4'd3
  ) && pf_page_allowed && !pmp_fetch_fault && !ifu_cancel && !cmu_bcast.flush_pipe;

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
      && rapt_pkg::refill_ram_span(fdip_head_pa, fdip_head_pa | XLEN'(RefillBytes - 1))
      && rapt_pkg::addr_cacheable(fdip_head_pa)
      && rapt_pkg::addr_executable(fdip_head_pa, 4'd3)
      && (!mmu_en || fdip_xlate_allowed);
  wire fdip_kill = cache_cancel || ifu_cancel || wait_invalid || itlb_flush
      || cmu_bcast.sfence_valid || cmu_bcast.fence_time;
  assign l1i_fdip_trigger = fdip_probe_active && !(|way_pf_hit) && fdip_allowed && !fdip_kill;

  wire fdip_pop = fdip_head_valid && (
      (overlap_request && cache_ar_accept) || (fdip_head_sec == curr_v_line)
      || (fdip_probe_active && (|way_pf_hit))
      || (!quad_end && (!mmu_en || tlb_hit) && (!fdip_probe_active || !fdip_allowed))
      || (in_idle && sram_data_ready && hit && hit_next
          && !l1i_pf_trigger && l1i_fdip_trigger)
  );

  always_ff @(posedge clock) begin
    if (reset || fdip_kill) begin
      fdip_head <= '0;
      fdip_tail <= '0;
      fdip_stored_q <= '0;
      fdip_offer_q <= 1'b0;
      fdip_last_valid_q <= 1'b0;
    end else begin
      fdip_offer_q <= fdip_capture;
      if (fdip_capture) begin
        fdip_q_line[write_slot] <= fdip_in_line;
        fdip_origin_q <= curr_v_line;
        fdip_mask_q <= fdip_unit_mask;
      end
      if (fdip_enq) begin
        fdip_tail <= write_slot;
        fdip_last_line_q <= pending_line;
        fdip_last_valid_q <= 1'b1;
      end
      if (fdip_pop) begin
        fdip_head <= fdip_head + FdipBits'(1);
      end
      fdip_stored_q <= fdip_count - (FdipBits + 1)'(fdip_pop);
    end
  end
`ifdef RAPT_SVA_ACTIVE
  wire [PcW-1:SectorOffBits] latest = fdip_enq ? pending_line : fdip_last_line_q;
  wire accept_now = fdip_capture && fdip_in_line != curr_v_line
      && (!(fdip_last_valid_q || fdip_enq) || fdip_in_line != (latest & fdip_unit_mask));
  `RAPT_SVA_NEXT(clock, reset || fdip_kill, L1I_FDIP_ADMISSION, 1'b1, fdip_enq == $past(accept_now))
  `RAPT_SVA(clock, reset, L1I_FDIP_CAPACITY, int'(fdip_count) <= FdipDepth)
`endif
endmodule
/* verilator lint_on PINCONNECTEMPTY */
