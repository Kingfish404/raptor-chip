`include "rapt.svh"
`include "rapt_if.svh"

// L1I instruction TLB subsystem: backing multi-entry ITLB (`rapt_tlb`),
// optional low-latency micro-TLB (`g_utlb`) with FDIP translation lookup,
// and PTW context tracking / invalidation control.
module rapt_l1i_itlb #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS
) (
    input logic clock,
    input logic reset,

    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,

    input logic [XLEN-1:12] fetch_vpn,
    input logic [XLEN-1:12] fdip_head_vpn,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic fdip_same_page,
    input logic mmu_en,
    input logic vs_bare_fetch,
    input logic [1:0] itlb_mode,
    input logic itlb_sv48,
    input logic [8:0] itlb_asid,
    input logic hgatp_itlb_flush,
    input logic pmp_flush,
    input logic in_idle,
    input logic in_ptwait,
    input logic ifu_consumed,
    input logic ifu_cancel,
    input logic cache_cancel,
    input logic pf_fetch_tlb,
    input logic pf_fetch_ptw,
    /* verilator lint_on UNUSEDSIGNAL */

    input logic ptw_req,
    input logic ptw_done,
    input logic [XLEN-1:10] ptw_result_ptag,
    input logic [XLEN-1:12] ptw_result_vtag,
    input logic [6:0] ptw_result_pte,
    input logic [1:0] ptw_result_pbmt,
    input logic [2:0] ptw_result_level,

    output logic tlb_hit,
    output logic [XLEN-1:10] itlb_ptag,
    output logic [6:0] itlb_pte,
    output logic [1:0] itlb_pbmt,
    output logic l1_tlb_hit,
    output logic l1_pte_ok,
    output logic [XLEN-1:10] l1_itlb_ptag,
    output logic itlb_fill_valid,
    output logic itlb_flush,
    output logic ptw_cancel,
    output logic fdip_xlate_hit,
    output logic [PADDR_BITS-1:12] fdip_ppn,
    output logic fdip_xlate_allowed
);
  if (`RAPT_ITLB_POLICY < 0 || `RAPT_ITLB_POLICY > 2) begin : g_invalid_itlb_policy
    initial $fatal(1, "RAPT_ITLB_POLICY must be 0, 1 or 2");
  end

  assign itlb_flush = (`RAPT_SFENCE_SELECTIVE == 0 && cmu_bcast.fence_time)
      || hgatp_itlb_flush || pmp_flush;

  logic [8:0] ptw_asid_q;
  logic [1:0] ptw_mode_q;
  logic ptw_sv48_q;
  localparam int ItlbIdxW = `RAPT_ITLB_ENTRIES <= 1 ? 1 : $clog2(`RAPT_ITLB_ENTRIES);
  /* verilator lint_off UNUSEDSIGNAL */
  logic [ItlbIdxW-1:0] itlb_hit_idx, itlb_fill_idx;
  logic [2:0] itlb_lookup_level;
  /* verilator lint_on UNUSEDSIGNAL */

  wire ptw_context_changed = in_ptwait
      && (itlb_asid != ptw_asid_q || itlb_mode != ptw_mode_q || itlb_sv48 != ptw_sv48_q || !mmu_en);
  assign ptw_cancel = cmu_bcast.flush_pipe || cmu_bcast.fence_time || cmu_bcast.sfence_valid
      || hgatp_itlb_flush || pmp_flush || ptw_context_changed;
  assign itlb_fill_valid = in_ptwait && ptw_done && !ptw_cancel
      && (vs_bare_fetch || !pf_fetch_ptw) && rapt_pkg::tlb_ppn_fits(ptw_result_ptag);

  always_ff @(posedge clock) begin
    if (ptw_req) begin
      ptw_asid_q <= itlb_asid;
      ptw_mode_q <= itlb_mode;
      ptw_sv48_q <= itlb_sv48;
    end
  end

  logic l1_lookup_valid;
  logic [6:0] l1_itlb_pte;
  logic [1:0] l1_itlb_pbmt;

  localparam int ItlbReadPorts = `RAPT_ITLB_ENTRIES > 4 ? 2 : 1;
  logic [ItlbReadPorts-1:0][XLEN-1:12] lookup_vpn;
  logic [ItlbReadPorts-1:0] lookup_hit;
  logic [ItlbReadPorts-1:0][XLEN-1:10] lookup_ppn;
  logic [ItlbReadPorts-1:0][6:0] lookup_pte;
  logic [ItlbReadPorts-1:0][1:0] lookup_pbmt;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic fetch_allowed(input logic [6:0] pte, input logic [1:0] priv);
    /* verilator lint_on UNUSEDSIGNAL */
    return pte[2] && pte[5] && (priv != `RAPT_PRIV_U || pte[3])
        && (priv != `RAPT_PRIV_S || !pte[3]);
  endfunction

  assign l1_pte_ok = fetch_allowed(l1_itlb_pte, csr_bcast.priv);
  assign lookup_vpn[0] = fetch_vpn;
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
    logic [1:0] utlb_mode[UtlbEntries];
    logic [2:0] utlb_level[UtlbEntries];
    logic [UtlbEntries-1:0] utlb_sv48;
    logic [ItlbIdxW-1:0] utlb_backing_idx[UtlbEntries];
    logic [UtlbEntries-1:0] fence_clear, fill_clear;
    logic [UtlbIdxW-1:0] utlb_rr_q, fill_slot;
    wire utlb_refill_en = !reset && !itlb_flush && !cmu_bcast.sfence_valid
        && in_idle && mmu_en && !(|utlb_match) && l1_tlb_hit
        && rapt_pkg::tlb_ppn_fits(
        l1_itlb_ptag
    );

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
          && utlb_sv48[i] == itlb_sv48
          && (entry_global || local_match) && utlb_vtag[i] == fetch_vpn;
      assign fence_clear[i] = rapt_pkg::tlb_sfence_match(
          36'(utlb_vtag[i]), utlb_level[i], utlb_asid[i], entry_global, cmu_bcast.sfence_vpn,
          cmu_bcast.sfence_asid, cmu_bcast.sfence_all_vpn, cmu_bcast.sfence_all_asid, XLEN == 64
      );
      // A larger refill can replace several backing rows. Drop every
      // overlapping cached fragment, even if its backing index was not reused.
      wire [35:0] cached_vpn = 36'(utlb_vtag[i]);
      wire [35:0] fill_vpn = 36'(ptw_result_vtag);
      wire fill_overlaps = rapt_pkg::tlb_vpn_match(cached_vpn, fill_vpn, utlb_level[i], XLEN == 64)
          || rapt_pkg::tlb_vpn_match(cached_vpn, fill_vpn, ptw_result_level, XLEN == 64);
      assign fill_clear[i] = utlb_backing_idx[i] == itlb_fill_idx
          || (fill_overlaps && utlb_mode[i] == ptw_mode_q
              && (entry_global || ptw_result_pte[4] || utlb_asid[i] == ptw_asid_q));
    end
    assign tlb_hit = |utlb_match;
    // FDIP reads its own VPN while demand checks the micro-TLB. Only a
    // demand miss can refill the micro-TLB, update replacement or start a walk.
    assign lookup_vpn[1] = fdip_head_vpn;
    assign fdip_xlate_hit = fdip_same_page
        || (lookup_hit[1] && rapt_pkg::tlb_ppn_fits(lookup_ppn[1]));
    assign fdip_ppn = (PADDR_BITS - 12)'(fdip_same_page ? itlb_ptag : lookup_ppn[1]);
    wire target_pte_ok = fetch_allowed(lookup_pte[1], csr_bcast.priv);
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
        utlb_sv48[fill_slot] <= itlb_fill_valid ? ptw_sv48_q : itlb_sv48;
        utlb_level[fill_slot] <= itlb_fill_valid ? ptw_result_level : itlb_lookup_level;
        utlb_backing_idx[fill_slot] <= itlb_fill_valid ? itlb_fill_idx : itlb_hit_idx;
        utlb_vtag[fill_slot] <= itlb_fill_valid ? ptw_result_vtag : fetch_vpn;
        utlb_ptag[fill_slot] <=
            (PADDR_BITS - 12)'(itlb_fill_valid ? ptw_result_ptag : l1_itlb_ptag);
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
    wire [2:0] level = itlb_mode == 2'b01 ? 3'd0 : itlb_lookup_level;
    wire leaf_match = rapt_pkg::tlb_vpn_match(
        36'(fetch_vpn), 36'(fdip_head_vpn), level, XLEN == 64
    ) && (fetch_vpn >> 36) == (fdip_head_vpn >> 36);
    wire [43:0] fdip_full_ppn = rapt_pkg::tlb_resolve_ppn(
        rapt_pkg::tlb_ppn_t'(itlb_ptag), 27'(fdip_head_vpn), level, XLEN == 64
    );
    assign fdip_xlate_hit = tlb_hit && leaf_match
        && rapt_pkg::tlb_ppn_fits((XLEN - 10)'(fdip_full_ppn));
    assign fdip_ppn = (PADDR_BITS - 12)'(fdip_full_ppn);
    assign fdip_xlate_allowed = itlb_pbmt == 0 && (vs_bare_fetch || !pf_fetch_tlb);
    assign tlb_hit = l1_tlb_hit;
    assign itlb_ptag = l1_itlb_ptag;
    assign itlb_pte = l1_itlb_pte;
    assign itlb_pbmt = l1_itlb_pbmt;
    assign l1_lookup_valid = mmu_en && ifu_consumed && !ifu_cancel && !cache_cancel;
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
      .lookup_sv48(itlb_sv48),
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
      .fill_sv48(ptw_sv48_q),
`ifdef RAPT_H_EXTENSION
      .fill_mode(ptw_mode_q),
`endif
      .fill_pbmt(ptw_result_pbmt),
      .fill_level(ptw_result_level),
      .fill_pte(ptw_result_pte)
  );
endmodule
