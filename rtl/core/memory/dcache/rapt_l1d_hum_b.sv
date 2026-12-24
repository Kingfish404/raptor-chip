`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"

// Hit-under-miss B channel (Phase A2, RAPT_LSU_HUM).
// When channel A returns a cache hit, waits on a miss refill (LD_D), or is
// idle, pre-reads a best-effort B request through the shared SRAM read port
// and tag-compares it on the following cycle.
module rapt_l1d_hum_b #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int L1dTagW = 20,
    parameter int L1dOffsetBits = 2,
    parameter int L1dLineOffset = 6,
    parameter int DataChunks = 8,
    parameter int DataBanks = 8,
    parameter int WayStride = 1,
    parameter int WaysPerGroup = DataChunks / WayStride,
    parameter bit WriteBack = 1'b0,
    parameter bit L2Inclusive = 1'b0
) (
    input logic clock,
    input logic reset,
    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    l1d_req_if.in req_i,
    l1d_load_if.in ld_i,
    l1d_perm_if.in pm_i,
    l1d_wb_if.in wb_i,
    l1d_store_if.in st_i,
    input logic [L1D_N_WAYS-1:0] load_way_hit,
    input logic ptw_busy,
    input logic raw_tlb_hit,
    input logic [XLEN-1:10] dtlb_ptag,
    input rapt_pkg::tlb_flags_t dtlb_pte,
    input logic [1:0] dtlb_pbmt,
    input logic [9:0] dtlb_verdict,
    input logic [L1D_N_WAYS-1:0] b_way_hit,
    input logic [63:0] data_bank_rdata[DataBanks],
    input logic [DataBanks-1:0] sram_bank_valid,
    input logic [L1D_LEN-1:0] sram_read_idx_r,
    input logic [L1D_LINE_LEN-1:0] sram_read_word_r,
    input logic sram_read_authorized_r,
    input logic wb_busy,
    input logic pmp_flush,
    input logic hgatp_dtlb_flush,
    input logic store_mshr_pending,
    input logic store_mshr_line_busy,
    input logic mshr_fill_owned,
    input logic external_write_valid_i,
    input logic external_write_pending_i,
    input logic coherent_write,
    input logic probe_valid_i,
    output logic b_lookup,
    output logic b_read_early,
    output logic b_arm_ok,
    output logic b_armed,
    output logic [L1D_LEN-1:0] b_idx_in,
    output logic [L1dTagW-1:0] b_tag,
    output logic [L1D_LEN-1:0] b_idx,
    output logic [L1D_LINE_LEN-1:0] b_off,
    output logic [XLEN-1:0] b_paddr,
    output logic b_sram_ready,
    output logic b_wb_conflict,
    output logic rready_b,
    output logic rretry_b,
    output logic [XLEN-1:0] rdata_b
);
  localparam logic [2:0] IDLE = 3'b000, LD_A = 3'b001, LD_D = 3'b010;
  localparam logic [3:0] WB_IDLE = 4'd0;
  localparam int VUniform = 0, VRead = 1, VMapped = 3, VCacheable = 5, VDevice = 6,
      VWidth32 = 8, VRefill = 9;

  // Each way in a group must have a distinct starting lane in the SRAM.
  if (WayStride <= 0 || WaysPerGroup <= 0
      || WaysPerGroup * WayStride != DataChunks) begin : g_invalid_group
    $error("L1D B-port way groups must cover one complete set of data lanes");
  end

  wire l1d_is_idle = ld_i.state == IDLE;
  wire l1d_is_ld_a = ld_i.state == LD_A;
  wire l1d_is_ld_d = ld_i.state == LD_D;
  wire wb_is_idle = wb_i.wb_state == WB_IDLE;
  wire load_read_early = l1d_is_idle && req_i.rvalid && !pm_i.pte_probe;
  wire cacheable_r = rapt_pkg::addr_cacheable(ld_i.addr) && ld_i.pbmt == 2'b00;

`ifdef RAPT_LSU_HUM
  assign b_lookup = req_i.rvalid_b && req_i.rcontext_b.mmu_en && !b_armed && !ptw_busy
      && (l1d_is_ld_d || l1d_is_ld_a || (l1d_is_idle && !req_i.rvalid));
  assign b_read_early = !pm_i.pte_probe && req_i.rvalid_b
      && (!req_i.rcontext_b.mmu_en || b_lookup)
      && (l1d_is_ld_d || (l1d_is_ld_a
          && cacheable_r && !ld_i.load_perm_denied_q
          && |load_way_hit && !(|(load_way_hit & ~ld_i.load_way_data_ready)))
          || (l1d_is_idle && !load_read_early && !b_armed));

  `RAPT_SVA_IMPLY(clock, reset, L1D_SHARED_TAG_PHASES, b_armed, !l1d_is_ld_a)

  logic [XLEN-1:0] b_addr_r;
  assign b_idx_in = req_i.raddr_b[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  wire b_priv_ok = req_i.rcontext_b.eff_priv == `RAPT_PRIV_U ? dtlb_pte.user_page
      : (req_i.rcontext_b.eff_priv == `RAPT_PRIV_S
          && (!dtlb_pte.user_page || req_i.rcontext_b.sum));
  wire b_page_ok = L1dLineOffset + L1D_LEN <= 12 && raw_tlb_hit && dtlb_pte.accessed
      && (dtlb_pte.readable || (req_i.rcontext_b.mxr && dtlb_pte.execute))
      && b_priv_ok && dtlb_pbmt == 0 && dtlb_verdict[VUniform] && dtlb_verdict[VRead]
      && dtlb_verdict[VMapped] && dtlb_verdict[VCacheable] && !dtlb_verdict[VDevice]
      && !dtlb_verdict[VWidth32] && dtlb_verdict[VRefill];
  wire b_epoch_change = cmu_bcast.mem_context_invalidate || cmu_bcast.sfence_valid
      || cmu_bcast.fence_time || pmp_flush || hgatp_dtlb_flush;
  wire b_vm_busy = b_epoch_change || csr_bcast.eff_data_guest || (L2Inclusive && wb_busy)
      || !wb_is_idle
      || req_i.wvalid || store_mshr_pending || st_i.lsu_bus_write_pending_q
      || st_i.store_inv_pending_q || req_i.bus_posted_busy || external_write_valid_i
      || external_write_pending_i || coherent_write || mshr_fill_owned || wb_i.writeback_error;
  wire b_arm_vm_hazard = b_vm_busy || wb_i.line_clearing;
  wire b_resp_vm_hazard = b_vm_busy || wb_i.release_clearing || probe_valid_i
      || wb_i.local_cbo_line_clear || wb_i.target_request;
  wire b_bare_arm = !req_i.rcontext_b.mmu_en && rapt_pkg::addr_cacheable(req_i.raddr_b)
      && (l1d_is_ld_d || (l1d_is_ld_a && ld_i.data_hit) || (l1d_is_idle && !req_i.rvalid));
  wire b_vm_arm = b_lookup && (!l1d_is_ld_a || ld_i.data_hit);
  assign b_arm_ok = !pm_i.pte_probe && req_i.rvalid_b && !b_armed && (b_bare_arm || b_vm_arm)
      && !st_i.l1d_update && !wb_i.fence_clear_busy && !wb_i.wb_hold && !cmu_bcast.flush_pipe;

  logic b_translation_ok_q;
  wire [PADDR_BITS-1:0] b_bare_pa = PADDR_BITS'(rapt_pkg::canonical_paddr(req_i.raddr_b));
  wire [PADDR_BITS-1:0] b_translated_pa = PADDR_BITS'({dtlb_ptag, req_i.raddr_b[11:0]});
  wire [PADDR_BITS-1:0] b_lookup_pa = b_lookup ? b_translated_pa : b_bare_pa;
  always_ff @(posedge clock) begin
    b_armed <= !reset && b_arm_ok;
    if (b_arm_ok) begin
      b_addr_r <= req_i.raddr_b;
      b_tag <= b_lookup_pa[PADDR_BITS-1:L1dLineOffset+L1D_LEN];
      b_translation_ok_q <= !b_lookup || (b_page_ok && !b_arm_vm_hazard);
    end
  end

  assign b_paddr = XLEN'({b_tag, b_idx, b_off, b_addr_r[L1dOffsetBits-1:0]});
  assign b_idx = b_addr_r[L1D_LEN+L1D_LINE_LEN+L1dOffsetBits-1:L1D_LINE_LEN+L1dOffsetBits];
  assign b_off = b_addr_r[L1D_LINE_LEN+L1dOffsetBits-1:L1dOffsetBits];
  logic [L1D_N_WAYS-1:0] b_way_data_ready;
  for (genvar way = 0; way < L1D_N_WAYS; way++) begin : g_b_bank_ready
    wire bank_ready = sram_bank_valid[(way / WaysPerGroup) * DataChunks
        + ((way * WayStride + int'(b_off) / (64 / XLEN)) % DataChunks)];
    assign b_way_data_ready[way] = bank_ready && sram_read_idx_r == b_idx
        && int'(sram_read_word_r) / (64 / XLEN) == int'(b_off) / (64 / XLEN)
        && sram_read_authorized_r;
  end
  assign b_sram_ready = |(b_way_hit & b_way_data_ready);

  logic [XLEN-1:0] b_bank_data_masked[DataBanks];
  logic [XLEN-1:0] b_data;
  for (genvar bank = 0; bank < DataBanks; bank++) begin : g_b_bank_select
    logic selected;
    always_comb begin
      selected = 1'b0;
      for (
          int way = (bank / DataChunks) * WaysPerGroup;
          way < L1D_N_WAYS && way < (bank / DataChunks + 1) * WaysPerGroup;
          way++
      ) begin
        selected |= b_way_hit[way] && b_way_data_ready[way]
            && (way * WayStride + int'(b_off) / (64 / XLEN)) % DataChunks == bank % DataChunks;
      end
    end
    assign b_bank_data_masked[bank] = selected
        ? XLEN'(data_bank_rdata[bank] >> ((int'(b_off) % (64 / XLEN)) * XLEN)) : '0;
  end
  always_comb begin
    b_data = '0;
    for (int bank = 0; bank < DataBanks; bank++) b_data |= b_bank_data_masked[bank];
  end

  wire b_response = b_armed && req_i.rvalid_b && req_i.raddr_b == b_addr_r
      && !cmu_bcast.flush_pipe;
  wire b_mshr_conflict = store_mshr_line_busy || mshr_fill_owned;
  wire b_legacy_conflict = l1d_is_ld_d
      && ld_i.addr[XLEN-1:L1dLineOffset] == b_paddr[XLEN-1:L1dLineOffset];
  assign b_wb_conflict = WriteBack && wb_busy && (req_i.wvalid || wb_i.wb_store_hold);
  wire b_hit_ok = !b_wb_conflict && b_translation_ok_q && b_sram_ready
      && !st_i.l1d_update && !wb_i.fence_clear_busy
      && (!req_i.rcontext_b.mmu_en || (!b_resp_vm_hazard && !b_mshr_conflict && !b_legacy_conflict
          && rapt_pkg::addr_cacheable(
      b_paddr
  )));
  assign rready_b = b_response && b_hit_ok;
  assign rretry_b = b_response && !b_hit_ok;
  assign rdata_b = b_data;
`else
  assign b_lookup = 1'b0;
  assign b_read_early = 1'b0;
  assign b_arm_ok = 1'b0;
  assign b_armed = 1'b0;
  assign b_idx_in = '0;
  assign b_tag = '0;
  assign b_idx = '0;
  assign b_off = '0;
  assign b_paddr = '0;
  assign b_sram_ready = 1'b0;
  assign b_wb_conflict = 1'b0;
  assign rready_b = 1'b0;
  assign rretry_b = 1'b0;
  assign rdata_b = '0;
  /* verilator lint_off UNUSEDSIGNAL */
  logic _unused_hum_b;
  assign _unused_hum_b = req_i.rvalid_b ^ (^req_i.raddr_b) ^ (^req_i.ralu_b);
  /* verilator lint_on UNUSEDSIGNAL */
`endif
endmodule
