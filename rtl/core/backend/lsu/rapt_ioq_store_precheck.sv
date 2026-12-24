`include "rapt.svh"
`include "rapt_if.svh"

// IOQ store uTLB precheck, head MMU translation capture, and PMP/PMA checker.
//
// Owns:
//   * Head-store cross-page detection, PMA capability/span checks, and L1D MMU
//     translation request / response capture (including second-page translation)
//   * 4-way L0 store uTLB (g_store_utlb) for speculative prechecking of aligned
//     translated younger stores
//   * Precheck descriptor stage (g_precheck_select) feeding
//     rapt_ioq_store_permissions (u_store_check)
//   * Per-entry store_prechecked state and legacy head permission stage
//     (g_precheck_state)
module rapt_ioq_store_precheck #(
    parameter int unsigned  IOQ_SIZE         = 8,
    parameter int unsigned  ROB_SIZE         = 32,
    parameter int unsigned  XLEN             = 64,
    parameter bit           LateOperands     = 1'b0,
    parameter int           IntegerReadPorts = 1,
    parameter bit           PointerMasking   = 1'b0,
    localparam int unsigned IOQLen           = $clog2(IOQ_SIZE),
    localparam int unsigned ROBLen           = $clog2(ROB_SIZE),
    localparam int unsigned PageOffBits      = 12,
    localparam int unsigned PaddrW           = `RAPT_PADDR_BITS
) (
    input logic clock,
    input logic reset,
    input logic completion_kill,
    input logic flush_pipe,
    input logic mem_context_invalidate,
    input logic sfence_valid,
    pmp_state_if.in pmp_state,
    csr_bcast_if.in csr_bcast,
    input logic [IOQLen-1:0] ioq_head,
    input logic [IOQ_SIZE-1:0] head_segment,
    input logic [IOQ_SIZE-1:0] ioq_valid,
    input logic [IOQ_SIZE-1:0] ioq_wen,
    input logic [IOQ_SIZE-1:0] ioq_atom,
    input logic [IOQ_SIZE-1:0] ioq_trap,
    input logic [IOQ_SIZE-1:0] ioq_mmu_en,
    input logic [IOQ_SIZE-1:0] ioq_mmu_second,
    input logic [IOQ_SIZE-1:0] ioq_mmu_fault,
    input logic [IOQ_SIZE-1:0] ioq_fp_valid,
    input logic [5:0] ioq_fp_op[IOQ_SIZE],
    input logic [5:0] ioq_alu[IOQ_SIZE],
    input logic [4:0] head_store_walu,
    input logic ioq_base_ready_head,
    input logic [IOQ_SIZE-1:0] ioq_addr_ready,
    input logic [IOQ_SIZE-1:0] ioq_cacheable,
    input logic [IOQ_SIZE-1:0] ioq_guest_access,
    input rapt_pkg::mem_context_t ioq_context[IOQ_SIZE],
    input logic [ROBLen-1:0] ioq_dest[IOQ_SIZE],
    input logic [XLEN-1:0] ioq_raw_addr[IOQ_SIZE],
    input logic [XLEN-1:0] late_addr_storage[IOQ_SIZE],
    input logic [IOQ_SIZE-1:0] late_stored_prepared,
    input logic [IntegerReadPorts-1:0] late_agu_valid,
    input logic [IOQLen-1:0] late_agu_index[IntegerReadPorts],
    input logic [XLEN-1:0] late_agu_address[IntegerReadPorts],
    input logic [IOQ_SIZE-1:0] ioq_fwd1_hit,
    input logic wake_next_fold_valid,
    input logic [IOQLen-1:0] wake_next_idx,
    input logic [IOQ_SIZE-1:0] alloc_valid_mask,
    input logic [IOQ_SIZE-1:0] ioq_retiring_mask,
    input logic [IOQ_SIZE-1:0] ioq_cancel_mask,
    input logic cancel_pending,
    input logic [IOQ_SIZE-1:0] ioq_younger,
    input logic ioq_valid_found,
    input logic exu_l1d_ready,
    input logic [XLEN-1:0] exu_l1d_paddr,
    input logic [1:0] exu_l1d_pbmt,
    input logic exu_l1d_trap,
    input logic [XLEN-1:0] exu_l1d_cause,
`ifdef RAPT_H_EXTENSION
    input logic [XLEN-1:2] exu_l1d_gpaddr,
    input logic exu_l1d_gptw,
    output logic exu_l1d_guest,
    output logic [XLEN-1:2] head_store_check_gpaddr_q,
    output logic head_store_check_gptw_q,
`endif
    output logic exu_l1d_mmu_en,
    output rapt_pkg::mem_context_t exu_l1d_mem_context,
    output logic [XLEN-1:0] exu_l1d_vaddr,
    output logic [4:0] exu_l1d_walu,
    output logic exu_l1d_misaligned,
    output logic exu_l1d_cmo_mgmt,
    output logic exu_l1d_valid,
    output logic head_store_addr_valid_q,
    output logic [XLEN-1:0] head_store_vaddr,
    output logic [3:0] head_store_size,
    output logic head_store_cross_page,
    output logic [XLEN-1:0] head_store_hi_vaddr,
    output logic [XLEN-1:12] head_store_hi_page_q,
    output logic head_is_cbo_mgmt,
    output logic [XLEN-1:0] head_paddr,
    output logic [XLEN-1:0] head_paddr_hi,
    output logic [1:0] head_pbmt_q,
    output logic [1:0] head_pbmt_hi_q,
    output logic head_utlb_checked,
    output logic head_store_check_valid_q,
    output logic head_store_check_fault_q,
    output logic [5:0] head_store_check_cause_q,
    output logic [XLEN-1:0] head_store_check_tval_q,
    output logic [IOQLen-1:0] store_check_idx,
    output logic store_check_selected,
    output logic [XLEN-1:0] store_check_vaddr,
    output logic pending_mmu_utlb_q,
    output logic [IOQ_SIZE-1:0] store_prechecked,
    output logic store_utlb_pmp_ok,
    output logic [IOQ_SIZE-1:0] utlb_accept
);
  typedef logic [IOQ_SIZE-1:0] slot_mask_t;
  typedef logic [PaddrW-1:PageOffBits] store_ppn_t;

  function automatic logic [XLEN-1:0] data_address(input logic [XLEN-1:0] raw);
    if (PointerMasking) begin
      return XLEN'(rapt_pkg::mask_pointer(64'(raw), csr_bcast.data_pmm, csr_bcast.data_pmm_sext));
    end else begin
      return raw;
    end
  endfunction

  function automatic logic [XLEN-1:0] address_at(input logic [IOQLen-1:0] idx);
    logic [IntegerReadPorts-1:0] match;
    logic [XLEN-1:0] bypass;
    if (!LateOperands) return data_address(ioq_raw_addr[idx]);
    bypass = '0;
    for (int p = 0; p < IntegerReadPorts; p++) begin
      match[p] = late_agu_valid[p] && late_agu_index[p] == idx && ioq_valid[idx];
      bypass |= late_agu_address[p] & {XLEN{match[p]}};
    end
    return data_address(bypass | (late_addr_storage[idx] & {XLEN{!(|match)}}));
  endfunction

  function automatic slot_mask_t oldest_slot(input slot_mask_t candidates,
                                             input slot_mask_t segment);
    slot_mask_t first, winners;
    first = candidates & segment;
    winners = |first ? first : candidates;
    return winners & (~winners + IOQ_SIZE'(1));
  endfunction

  function automatic logic [IOQLen-1:0] slot_index(input slot_mask_t onehot);
    logic [IOQLen-1:0] index;
    index = '0;
    for (int e = 0; e < IOQ_SIZE; e++) index |= IOQLen'(e) & {IOQLen{onehot[e]}};
    return index;
  endfunction

  assign head_is_cbo_mgmt = head_store_walu == `RAPT_CBO_MGMT_WALU;

  // Only the head translates a store. Keep its two physical page numbers
  // once; translation preserves the offset already owned by its address.
  logic [PaddrW-1:PageOffBits] head_paddr_page_q, head_paddr_hi_page_q;
  logic [XLEN-1:0] head_store_mmu_tval_q;
  logic [5:0] head_store_mmu_cause_q;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] head_store_mmu_gpaddr_q;
  logic head_store_mmu_gptw_q;
`endif

  // A misaligned store may touch two virtual pages whose physical pages are
  // not contiguous. Translate the second page before the store is allowed
  // to leave the IOQ, so a fault remains precise and the SQ has both PAs.
  logic [XLEN-1:0] head_store_last_vaddr;
  logic [3:0] head_store_size_sel;
  logic [12:0] head_store_page_end;
  always_comb begin
    head_store_size_sel = rapt_pkg::store_bytes(
      head_store_walu,
      (head_store_walu == `RAPT_CBO_ZERO_WALU || head_store_walu == `RAPT_CBO_MGMT_WALU)
            ? 4'd1 : 4'd4
    );
    if ((XLEN == 32) && ioq_fp_valid[ioq_head] && ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD)
      head_store_size_sel = 4'd8;
  end

  // Addresses are already prepared per IOQ entry. Reuse that stable value
  // at the head rather than recomputing and registering it a second time.
  // Permission/translation checking and its result register remain intact.
  assign head_store_addr_valid_q = !reset && !flush_pipe
      && ioq_valid[ioq_head]
      && ioq_addr_ready[ioq_head]
      && (ioq_wen[ioq_head] || ioq_atom[ioq_head])
      && ioq_base_ready_head;
  assign head_store_vaddr = address_at(ioq_head);
  assign head_store_size = head_store_size_sel;
  assign head_store_last_vaddr = data_address(head_store_vaddr + XLEN'(head_store_size - 1'b1));
  // Stores are at most eight bytes: only the page-offset carry decides
  // whether a second translation is needed, including virtual-address wrap.
  assign head_store_page_end = {1'b0, head_store_vaddr[11:0]} + 13'(head_store_size) - 13'd1;
  assign head_store_cross_page = head_store_page_end[12];
  assign head_store_hi_vaddr = {head_store_last_vaddr[XLEN-1:12], 12'b0};

  // Validate each resolved physical fragment, not a fictitious contiguous PA
  // range spanning independently translated virtual pages. Translation and
  // PMP faults retain priority; no speculative SQ entry is allocated here.
  logic [3:0] head_store_lo_bytes, head_store_hi_bytes;
  logic head_data_pma_check, head_data_pma_lo_ok, head_data_pma_hi_ok;
  logic [3:0] head_data_pma_lo_offset, head_data_pma_hi_offset;
  logic head_data_pma_fault, head_data_pma_fault_hi;
  logic head_atomic_pma_fault, head_zero_pma_fault;
  assign head_store_lo_bytes = head_store_cross_page
      ? 4'(13'd4096 - {1'b0, head_store_vaddr[11:0]}) : head_store_size;
  assign head_store_hi_bytes = head_store_size - head_store_lo_bytes;
  assign head_data_pma_check = ioq_wen[ioq_head] && ioq_context[ioq_head].mmu_en
      && !ioq_mmu_en[ioq_head] && !head_is_cbo_mgmt;
  assign head_data_pma_lo_offset = !rapt_pkg::addr_device_width_capable(
      head_paddr, head_store_size - 4'd1
  ) ? 4'd0 : rapt_pkg::addr_data_span_fault_offset(
      head_paddr, head_store_lo_bytes - 4'd1, 1'b1
  );
  assign head_data_pma_hi_offset = !rapt_pkg::addr_device_width_capable(
      head_paddr_hi, head_store_size - 4'd1
  ) ? 4'd0 : rapt_pkg::addr_data_span_fault_offset(
      head_paddr_hi, head_store_hi_bytes - 4'd1, 1'b1
  );
  assign head_data_pma_lo_ok = head_data_pma_lo_offset == 8;
  assign head_data_pma_hi_ok = !head_store_cross_page || head_data_pma_hi_offset == 8;
  assign head_data_pma_fault = head_data_pma_check
      && (!head_data_pma_lo_ok || !head_data_pma_hi_ok);
  assign head_data_pma_fault_hi = head_data_pma_check
      && head_data_pma_lo_ok && !head_data_pma_hi_ok;

  // AMO/SC write translation must finish before checking physical capability.
  // Even an SC with no matching reservation follows this access-fault policy.
  assign head_atomic_pma_fault = ioq_atom[ioq_head] && ioq_wen[ioq_head]
      && !ioq_mmu_en[ioq_head]
      && !rapt_pkg::addr_atomic_capable(
          ioq_context[ioq_head].mmu_en ? head_paddr : head_store_vaddr,
          head_store_size - 4'd1
      );
  // Permission to store one byte does not imply permission to clear a block.
  // Check only the resolved physical address, before allocating the SQ owner
  // that would expand this operation into multiple committed writes.
  assign head_zero_pma_fault = ioq_wen[ioq_head] && !ioq_mmu_en[ioq_head]
      && head_store_walu == `RAPT_CBO_ZERO_WALU
      && !rapt_pkg::addr_zero_capable(
          ioq_context[ioq_head].mmu_en ? head_paddr : head_store_vaddr
      );

  logic [IOQ_SIZE-1:0] store_prefault;
  store_ppn_t store_pre_ppn[IOQ_SIZE];
  assign head_utlb_checked = ioq_context[ioq_head].mmu_en && store_prechecked[ioq_head];
  wire store_ppn_t head_ppn = head_utlb_checked ? store_pre_ppn[ioq_head] : head_paddr_page_q;
  logic store_utlb_pending_head;

  // === MMU for Store at head ===
  assign head_paddr = XLEN'({head_ppn, head_store_vaddr[PageOffBits-1:0]});
  assign head_paddr_hi = XLEN'({
    head_paddr_hi_page_q,
    {PageOffBits{1'b0}}  // The second fragment starts at the page boundary.
  });

  // Preload the pending page independently of ready. Its control publishes
  // the accepting response, and the first page survives the second lookup.
  always_ff @(posedge clock) begin
    if (ioq_mmu_en[ioq_head]) begin
      if (ioq_mmu_second[ioq_head]) head_paddr_hi_page_q <= exu_l1d_paddr[PaddrW-1:PageOffBits];
      else head_paddr_page_q <= exu_l1d_paddr[PaddrW-1:PageOffBits];
      head_store_mmu_cause_q <= exu_l1d_cause[5:0];
      head_store_mmu_tval_q <= exu_l1d_vaddr;
`ifdef RAPT_H_EXTENSION
      head_store_mmu_gpaddr_q <= exu_l1d_gpaddr;
      head_store_mmu_gptw_q <= exu_l1d_gptw;
`endif
      if (exu_l1d_ready) begin
        if (ioq_mmu_second[ioq_head]) head_pbmt_hi_q <= exu_l1d_pbmt;
        else head_pbmt_q <= exu_l1d_pbmt;
      end
    end
  end

  assign exu_l1d_mmu_en = ioq_wen[ioq_head] && !store_utlb_pending_head
      && head_store_addr_valid_q
      && ioq_mmu_en[ioq_head]
      && ioq_base_ready_head;
  assign exu_l1d_mem_context = ioq_context[ioq_head];

  // The first-page response already separates the two translation requests.
  // Save its second-page address on that edge; the valid bit owns this payload.
  always_ff @(posedge clock) begin
    if (exu_l1d_ready && ioq_mmu_en[ioq_head]
        && !ioq_mmu_second[ioq_head] && head_store_cross_page && !exu_l1d_trap) begin
      head_store_hi_page_q <= head_store_hi_vaddr[XLEN-1:12];
    end
  end

  assign exu_l1d_vaddr = ioq_mmu_second[ioq_head]
      ? {head_store_hi_page_q, 12'b0} : head_store_vaddr;
  // The L1D takes the size of its PMP check from this strobe. PMP grains hold at
  // least four bytes, so a word is exact for up to four bytes in the second page
  // and the doubleword for more.
  assign exu_l1d_walu = ioq_mmu_second[ioq_head] && head_store_hi_bytes <= 4
      ? `RAPT_SW_WSTRB : head_store_walu;
  assign exu_l1d_misaligned = |(head_store_vaddr & XLEN'(head_store_size - 1'b1));
  assign exu_l1d_cmo_mgmt = head_is_cbo_mgmt;
  assign exu_l1d_valid = head_store_addr_valid_q && ioq_wen[ioq_head]
      && !head_utlb_checked && !store_utlb_pending_head;
`ifdef RAPT_H_EXTENSION
  assign exu_l1d_guest = csr_bcast.eff_data_guest;
`endif

  // Store arbitration ends at a descriptor register before PMP/PMA. The
  // bare head retains priority for operations that need a local permission check.
  logic [3:0] store_check_size;
  logic store_check_addr_valid, store_check_cmo_mgmt, store_check_mmu;
  rapt_pkg::mem_context_t store_check_context;
  logic [3:0] store_preoffset[IOQ_SIZE];
  logic utlb_invalidate;
  store_ppn_t pending_ppn_q;
  logic [IOQLen-1:0] precheck_lookup_idx;
  logic [3:0] precheck_lookup_way;
  logic precheck_lookup_valid;
  logic [IOQ_SIZE-1:0] utlb_candidate;
  store_ppn_t utlb_ppn_q[4];
  wire [XLEN-1:0] utlb_raw[IOQ_SIZE];
  logic store_bare_pmp_trap;
  logic [3:0] store_bare_fault_offset;

  if (1'b1) begin : g_store_utlb
    logic [3:0] utlb_valid_q, refill_match;
    logic [XLEN-1:PageOffBits] utlb_vpn_q[4];
    rapt_pkg::mem_context_t utlb_ctx_q[4];
    logic [1:0] utlb_rr_q;
    logic [`RAPT_CSR_SATP_PPN_W-1:0] utlb_satp_ppn_q;
`ifdef RAPT_H_EXTENSION
    wire guest_flush = csr_bcast.hgatp_flush;
`else
    wire guest_flush = 1'b0;
`endif
    assign utlb_invalidate = reset || mem_context_invalidate || sfence_valid
        || csr_bcast.satp_ppn != utlb_satp_ppn_q || csr_bcast.mmu_mode_flush || guest_flush;
    wire store_ppn_t refill_ppn = exu_l1d_paddr[PaddrW-1:PageOffBits];
    wire [XLEN-1:0] page_base = XLEN'({refill_ppn, 12'b0});
    wire refill = exu_l1d_ready && exu_l1d_mmu_en && ioq_valid[ioq_head]
        && ioq_wen[ioq_head] && ioq_context[ioq_head].mmu_en && !ioq_mmu_second[ioq_head]
        && !exu_l1d_trap && exu_l1d_pbmt == 2'b00 && !head_is_cbo_mgmt
        && !csr_bcast.eff_data_guest && !ioq_guest_access[ioq_head]
        && rapt_pkg::addr_cacheable(page_base) && !rapt_pkg::addr_device(page_base)
        && rapt_pkg::addr_zero_capable(page_base);

    for (genvar t = 0; t < 4; t++) begin : g_way
      assign refill_match[t] = utlb_valid_q[t] && utlb_ctx_q[t] == ioq_context[ioq_head]
          && utlb_vpn_q[t] == head_store_vaddr[XLEN-1:PageOffBits];
      wire replace_way = (|refill_match) ? refill_match[t] : utlb_rr_q == 2'(t);
      always_ff @(posedge clock) begin
        if (utlb_invalidate) utlb_valid_q[t] <= 1'b0;
        else if (refill && replace_way) begin
          utlb_valid_q[t] <= 1'b1;
          utlb_vpn_q[t] <= head_store_vaddr[XLEN-1:PageOffBits];
          utlb_ctx_q[t] <= ioq_context[ioq_head];
          utlb_ppn_q[t] <= refill_ppn;
        end
      end
    end

    always_ff @(posedge clock) begin
      utlb_satp_ppn_q <= csr_bcast.satp_ppn;
      if (utlb_invalidate) utlb_rr_q <= '0;
      else if (refill && !(|refill_match)) utlb_rr_q <= utlb_rr_q + 1'b1;
    end

    // Nominate translated stores by the low VPN. Only the selected entry
    // crosses all four full-width VPN and translation-context comparators.
    function automatic logic [3:0] lookup_ways(input logic [XLEN-1:0] raw,
                                               input rapt_pkg::mem_context_t ctx);
      logic [XLEN-1:0] address;
      logic [3:0] ways;
      address = data_address(raw);
      for (int t = 0; t < 4; t++)
      ways[t] = utlb_valid_q[t] && utlb_ctx_q[t] == ctx
            && utlb_vpn_q[t] == address[XLEN-1:PageOffBits];
      return ways;
    endfunction

    assign precheck_lookup_way = lookup_ways(
        utlb_raw[precheck_lookup_idx], ioq_context[precheck_lookup_idx]
    );
`ifdef RAPT_SVA_ACTIVE
    wire precheck_way_onehot0 = $onehot0(precheck_lookup_way);
    `RAPT_SVA_IMPLY(clock, reset, L0_STORE_UTLB_ONEHOT0, ioq_valid[precheck_lookup_idx],
                    precheck_way_onehot0)
`endif
    logic [2:0] last_mask_q;
    wire [2:0] current_mask = PointerMasking
        ? {csr_bcast.data_pmm, csr_bcast.data_pmm_sext} : '0;
    always_ff @(posedge clock) last_mask_q <= current_mask;
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_lookup
      assign utlb_raw[e] = LateOperands ? late_addr_storage[e] : ioq_raw_addr[e];
      if (`RAPT_FPGA_LUTRAM) begin : g_filter
        logic rejected;
        wire [3:0] low_match;
        for (genvar t = 0; t < 4; t++) begin : g_low_match
          assign low_match[t] = utlb_valid_q[t]
              && utlb_vpn_q[t][23:PageOffBits] == utlb_raw[e][23:PageOffBits];
        end
        assign utlb_candidate[e] = |low_match && !rejected;
        wire [IntegerReadPorts-1:0] updating;
        for (genvar p = 0; p < IntegerReadPorts; p++) begin : g_updating
          assign updating[p] = late_agu_valid[p] && late_agu_index[p] == IOQLen'(e);
        end
        // A false low-tag match consumes one speculative lookup. Reconsider
        // it if either operand of the full comparison can change.
        always_ff @(posedge clock) begin
          if (utlb_invalidate || refill || last_mask_q != current_mask || alloc_valid_mask[e]
              || ioq_fwd1_hit[e] || (|updating)
              || (wake_next_fold_valid && wake_next_idx == IOQLen'(e)))
            rejected <= 1'b0;
          else if (precheck_lookup_valid && precheck_lookup_idx == IOQLen'(e)
              && !(|precheck_lookup_way))
            rejected <= 1'b1;
        end
      end else begin : g_exact
        assign utlb_candidate[e] = |lookup_ways(utlb_raw[e], ioq_context[e]);
      end
    end
    if (!`RAPT_FPGA_LUTRAM) begin : g_unused_filter
      wire unused_filter = &{
        1'b0, last_mask_q, ioq_fwd1_hit, wake_next_fold_valid, wake_next_idx,
        precheck_lookup_valid
      };
    end
  end

  if (1'b1) begin : g_precheck_select
    slot_mask_t eligible;
    logic [IOQLen-1:0] next_idx, request_idx, pending_idx_q;
`ifdef RAPT_SVA_ACTIVE
    logic [ROBLen-1:0] pending_dest_q;
`endif
    logic pending_valid_q, pending_cmo_q;
    logic [XLEN-1:0] pending_addr_q;
    logic [3:0] pending_size_q, next_size;
    rapt_pkg::mem_context_t pending_context_q;
    wire head_owns = head_store_addr_valid_q && ioq_wen[ioq_head]
        && !(cancel_pending && ioq_younger[ioq_head])
        && !head_store_check_valid_q && !ioq_mmu_en[ioq_head] && !ioq_context[ioq_head].mmu_en
        && !(pending_valid_q && pending_idx_q == ioq_head);
    assign request_idx = head_owns ? ioq_head : next_idx;
    // Validate the selected translated store before its descriptor can own a PPN.
    assign precheck_lookup_idx = request_idx;
    assign precheck_lookup_valid = !head_owns && (|eligible) && ioq_context[request_idx].mmu_en;
    wire [3:0] request_way = precheck_lookup_way;
    store_ppn_t request_ppn;
    always_comb begin
      request_ppn = '0;
      for (int t = 0; t < 4; t++)
      request_ppn |= utlb_ppn_q[t] & {$bits(store_ppn_t) {request_way[t]}};
    end
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_eligible
      wire unused_alu_hi = ioq_alu[e][5];
      wire fp_double = XLEN == 32 && ioq_fp_valid[e] && ioq_fp_op[e] == `RAPT_FP_OP_FSD;
      wire [3:0] entry_store_size = fp_double ? 4'd8
          : rapt_pkg::store_bytes(ioq_alu[e][4:0], 4'd4);
      wire aligned_store = (utlb_raw[e][2:0] & 3'(entry_store_size - 1'b1)) == '0;
      wire translated = ioq_context[e].mmu_en && ioq_mmu_en[e] && utlb_candidate[e]
          && !utlb_invalidate && !ioq_guest_access[e] && aligned_store && ioq_head != IOQLen'(e)
          && (!LateOperands || late_stored_prepared[e]);
      wire bare = !ioq_context[e].mmu_en && !ioq_mmu_en[e] && ioq_cacheable[e];
      assign eligible[e] = ioq_valid[e] && ioq_wen[e] && !ioq_atom[e] && !ioq_trap[e]
          && !(cancel_pending && ioq_younger[e])
          && ioq_addr_ready[e] && !store_prechecked[e] && (translated || bare)
          && ioq_alu[e][4:0] !=
          `RAPT_CBO_ZERO_WALU
          && ioq_alu[e][4:0] !=
          `RAPT_CBO_MGMT_WALU
          && !(pending_valid_q && pending_idx_q == IOQLen'(e));
    end
    assign next_idx = slot_index(oldest_slot(eligible, head_segment));
    assign next_size = (XLEN == 32 && ioq_fp_valid[next_idx]
        && ioq_fp_op[next_idx] == `RAPT_FP_OP_FSD) ? 4'd8
        : rapt_pkg::store_bytes(ioq_alu[next_idx][4:0], 4'd4);
    // Every descriptor lives for one cycle. Excluding allocation/retirement
    // on its capture edge prevents a reused slot inheriting the old check.
    // Payload capture is independent of the later result-valid decision.
    always_ff @(posedge clock) begin
      pending_idx_q <= request_idx;
`ifdef RAPT_SVA_ACTIVE
      pending_dest_q <= ioq_dest[request_idx];
`endif
      pending_mmu_utlb_q <= ioq_context[request_idx].mmu_en;
      pending_ppn_q <= request_ppn;
      pending_addr_q <= address_at(request_idx);
      pending_size_q <= head_owns ? head_store_size : next_size;
      pending_cmo_q <= head_owns && head_is_cbo_mgmt;
      pending_context_q <= ioq_context[request_idx];
      pending_valid_q <= (head_owns || |eligible)
          && (!ioq_context[request_idx].mmu_en || (|request_way))
          && !alloc_valid_mask[request_idx]
          && !ioq_retiring_mask[request_idx] && !ioq_cancel_mask[request_idx];
      if (reset || flush_pipe) pending_valid_q <= 1'b0;
    end
    assign store_check_idx = pending_idx_q;
    assign store_check_selected = pending_valid_q;
    assign store_check_vaddr = pending_addr_q;
    assign store_check_size = pending_size_q;
    assign store_check_context = pending_context_q;
    assign store_check_cmo_mgmt = pending_cmo_q;
    assign store_check_mmu = 1'b0;
`ifdef RAPT_SVA_ACTIVE
    wire precheck_owner_matches = ioq_valid[pending_idx_q]
        && pending_dest_q == ioq_dest[pending_idx_q]
        && pending_addr_q == address_at(
        pending_idx_q
    ) && pending_context_q == ioq_context[pending_idx_q];
    `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_PRECHECK_DESCRIPTOR_OWNER, pending_valid_q,
                    precheck_owner_matches)
    logic reference_selected;
    logic [IOQLen-1:0] reference_idx;
    always_comb begin
      reference_selected = 1'b0;
      reference_idx = '0;
      for (int age = 0; age < IOQ_SIZE; age++) begin
        if (!reference_selected && eligible[ioq_head+IOQLen'(age)]) begin
          reference_selected = 1'b1;
          reference_idx = ioq_head + IOQLen'(age);
        end
      end
    end
    `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_PRECHECK_PRIORITY_EQUIVALENT, reference_selected,
                    |eligible && next_idx == reference_idx)
`endif
  end

  // A selected younger store can reach the head while its permission check is
  // in flight. Hold translation for this one cycle to avoid an unowned response.
  assign store_utlb_pending_head = store_check_selected && pending_mmu_utlb_q
      && store_check_idx == ioq_head;

  wire [XLEN-1:0] translated_addr = XLEN'({pending_ppn_q, store_check_vaddr[11:0]});
  wire [XLEN-1:0] store_paddr_check = pending_mmu_utlb_q ? translated_addr
      : rapt_pkg::canonical_paddr(store_check_vaddr);
  assign store_check_addr_valid = store_check_selected;

  rapt_ioq_store_permissions #(
      .XLEN(XLEN)
  ) u_store_check (
      .store_context(store_check_context),
      .pmp_state(pmp_state),
      .store_paddr_check(store_paddr_check),
      .store_pma_addr(pending_mmu_utlb_q ? translated_addr : store_check_vaddr),
      .store_utlb_pmp_ok(store_utlb_pmp_ok),
      .store_size_m1(store_check_size - 4'd1),
      .store_valid(store_check_addr_valid),
      .store_mmu(store_check_mmu),
      .cmo_mgmt(store_check_cmo_mgmt),
      .store_bare_fault_offset(store_bare_fault_offset),
      .store_bare_pmp_trap(store_bare_pmp_trap)
  );

  wire head_bare_fault = !ioq_context[ioq_head].mmu_en && store_check_idx == ioq_head
      && store_bare_pmp_trap;
  wire head_store_fault_d = ioq_wen[ioq_head]
      && (ioq_trap[ioq_head] || head_bare_fault
          || head_atomic_pma_fault || head_zero_pma_fault || head_data_pma_fault);

  // Do not feed PMP/PMA decoding into atomic issue, completion arbitration,
  // other execution units and operand wakeup in the same cycle.
  if (1'b1) begin : g_precheck_state
    logic legacy_check_valid, legacy_check_fault;
    logic [5:0] legacy_check_cause;
    logic [XLEN-1:0] legacy_check_tval;
    logic [XLEN-1:0] legacy_addr_q, legacy_hi_addr_q, legacy_mmu_tval_q;
    logic legacy_mmu_fault_q, legacy_hi_fault_q;
    logic [3:0] legacy_offset_q;
`ifdef RAPT_H_EXTENSION
    logic [XLEN-1:2] legacy_mmu_gpaddr_q;
    logic legacy_mmu_gptw_q;
    assign head_store_check_gpaddr_q = store_prechecked[ioq_head] ? '0 : legacy_mmu_gpaddr_q;
    assign head_store_check_gptw_q = !store_prechecked[ioq_head] && legacy_mmu_gptw_q;
`endif
    // Register permission selection separately from its wide payload.
    // The completed check selects/adds from these flops; a PMA/PMP verdict
    // cannot traverse an XLEN adder before the payload capture edge.
    assign legacy_check_tval = legacy_mmu_fault_q ? legacy_mmu_tval_q
        : (legacy_hi_fault_q ? legacy_hi_addr_q : legacy_addr_q) + XLEN'(legacy_offset_q);
`ifdef RAPT_SVA_ACTIVE
    wire [XLEN-1:0] legacy_tval_live = ioq_mmu_fault[ioq_head] ? head_store_mmu_tval_q
        : head_data_pma_fault_hi ? head_store_hi_vaddr + XLEN'(head_data_pma_hi_offset)
        : head_data_pma_fault ? head_store_vaddr + XLEN'(head_data_pma_lo_offset)
        : head_bare_fault ? head_store_vaddr + XLEN'(store_bare_fault_offset)
        : head_store_vaddr;
    `RAPT_SVA_NEXT(clock, reset, IOQ_STORE_TVAL_EQUIVALENT, !legacy_check_valid,
                   legacy_check_tval == $past(legacy_tval_live))
`endif
    assign head_store_check_valid_q = legacy_check_valid || store_prechecked[ioq_head];
    assign head_store_check_fault_q = store_prechecked[ioq_head]
        ? store_prefault[ioq_head] : legacy_check_fault;
    assign head_store_check_cause_q = store_prechecked[ioq_head]
        ? 6'(`RAPT_CAUSE_STORE_ACC_FAULT) : legacy_check_cause;
    assign head_store_check_tval_q = store_prechecked[ioq_head]
        ? head_store_vaddr + XLEN'(store_preoffset[ioq_head]) : legacy_check_tval;
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_store_precheck
      assign utlb_accept[e] = store_check_selected && store_check_idx == IOQLen'(e)
          && pending_mmu_utlb_q && store_utlb_pmp_ok && !utlb_invalidate && !completion_kill
          && !alloc_valid_mask[e] && !ioq_retiring_mask[e];
      always_ff @(posedge clock) begin
        if (reset || flush_pipe || alloc_valid_mask[e] || ioq_retiring_mask[e]
            || ioq_cancel_mask[e]) begin
          store_prechecked[e] <= 1'b0;
        end else if (utlb_accept[e]) begin
          store_prechecked[e] <= 1'b1;
          store_prefault[e] <= 1'b0;
          store_preoffset[e] <= '0;
          store_pre_ppn[e] <= pending_ppn_q;
        end else if (store_check_selected && store_check_idx == IOQLen'(e)
            && !ioq_atom[e] && !ioq_context[e].mmu_en && !ioq_mmu_en[e]
            && !ioq_trap[e] && ioq_alu[e][4:0] !=
            `RAPT_CBO_ZERO_WALU
            && ioq_alu[e][4:0] !=
            `RAPT_CBO_MGMT_WALU
            && ioq_cacheable[e]) begin
          store_prechecked[e] <= 1'b1;
          store_prefault[e] <= store_bare_pmp_trap;
          store_preoffset[e] <= store_bare_fault_offset;
        end
      end
    end
    always_ff @(posedge clock) begin
      if (!legacy_check_valid && head_store_addr_valid_q
          && (ioq_context[ioq_head].mmu_en || (store_check_selected && store_check_idx == ioq_head))
          && ioq_valid[ioq_head] && ioq_wen[ioq_head] && !ioq_mmu_en[ioq_head]) begin
        legacy_check_valid <= 1'b1;
      end
      // Sample while vacant, independently of completion/flush arbitration.
      // The valid bit publishes exactly the same edge as the permission check.
      if (!legacy_check_valid) begin
        legacy_check_fault <= head_store_fault_d;
        legacy_check_cause <= ioq_trap[ioq_head]
            ? head_store_mmu_cause_q : 6'(`RAPT_CAUSE_STORE_ACC_FAULT);
        legacy_addr_q <= head_store_vaddr;
        legacy_hi_addr_q <= head_store_hi_vaddr;
        legacy_mmu_tval_q <= head_store_mmu_tval_q;
`ifdef RAPT_H_EXTENSION
        legacy_mmu_gpaddr_q <= head_store_mmu_gpaddr_q;
        legacy_mmu_gptw_q <= head_store_mmu_gptw_q;
`endif
        legacy_mmu_fault_q <= ioq_mmu_fault[ioq_head];
        legacy_hi_fault_q <= head_data_pma_fault_hi;
        legacy_offset_q <= head_data_pma_fault_hi ? head_data_pma_hi_offset
            : head_data_pma_fault ? head_data_pma_lo_offset
            : head_bare_fault ? store_bare_fault_offset : 4'd0;
      end
      if (ioq_valid_found || ioq_cancel_mask[ioq_head] || reset || flush_pipe)
        legacy_check_valid <= 1'b0;
    end
  end

  if (LateOperands) begin : g_unused_raw
    logic unused_raw;
    always_comb begin
      unused_raw = 1'b0;
      for (int e = 0; e < IOQ_SIZE; e++) unused_raw ^= ^ioq_raw_addr[e];
    end
  end else begin : g_unused_late
    logic unused_late;
    always_comb begin
      unused_late = ^late_stored_prepared ^ ^late_agu_valid;
      for (int e = 0; e < IOQ_SIZE; e++) unused_late ^= ^late_addr_storage[e];
      for (int p = 0; p < IntegerReadPorts; p++)
      unused_late ^= ^late_agu_index[p] ^ ^late_agu_address[p];
    end
  end

`ifndef RAPT_SVA_ACTIVE
  logic unused_dest;
  always_comb begin
    unused_dest = 1'b0;
    for (int e = 0; e < IOQ_SIZE; e++) unused_dest ^= ^ioq_dest[e];
  end
`endif
  wire unused_exu_l1d = &{1'b0, exu_l1d_paddr[PageOffBits-1:0], exu_l1d_cause[XLEN-1:6]};
endmodule
