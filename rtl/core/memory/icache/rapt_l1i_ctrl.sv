`include "rapt.svh"
`include "rapt_if.svh"

// L1I refill, page-table walk, and trap control FSM, fetch PMA range check,
// and 2-way toggle replacement state.
module rapt_l1i_ctrl #(
    parameter int XLEN = `RAPT_XLEN,
    parameter unsigned IFQ_SIZE = `RAPT_L1I_REFILL_WORDS,
    parameter int L1I_LEN = `RAPT_L1I_LEN,
    parameter unsigned L1I_N_WAYS = `RAPT_L1I_N_WAYS,
    parameter unsigned L1iSize = 2 ** L1I_LEN,
    parameter unsigned L1iWayW = L1I_N_WAYS > 1 ? $clog2(L1I_N_WAYS) : 1,
    parameter int unsigned RefillWords = 2,
    parameter int unsigned RefillIdxW = 1,
    parameter int PcW = `RAPT_PC_BITS_OF(XLEN)
) (
    input logic clock,
    input logic reset,

    cmu_bcast_if.in cmu_bcast,

    /* verilator lint_off UNUSEDSIGNAL */
    input logic [PcW-1:0] ifu_pc,
    input logic [XLEN-1:0] fetch_pc,
    input logic [XLEN-1:0] pc_ifu,
    input logic [XLEN-1:0] pc_ifu_next,
    input logic [XLEN-1:0] pc_ifu_next4,
    input logic [XLEN-1:0] fdip_head_pa,
    input logic ifu_valid,
    input logic ifu_consumed,
    input logic invalid_l1i,
    input logic flush_redirect_kills_fetch,
    input logic mmu_en,
    input logic vs_bare_fetch,
    input logic tlb_hit,
    input logic l1_tlb_hit,
    input logic l1_pte_ok,
    input logic l1_ppn_overflow,
    input logic pf_fetch_tlb,
    input logic pf_fetch_ptw,
    input logic pmp_fetch_pmp_fault,
    input logic pmp_fetch_fault_lo,
    input logic pmp_iptw_fault,
    input logic hit,
    input logic hit_next,
    input logic is_c,
    input logic addr_valid_r,
    input logic first_word_ready,
    input logic sram_data_ready,
    input logic fetch_data_ready,
    input logic slow_select,
    input logic slow_active,
    input logic cache_orphan,
    input logic cache_cancel,
    input logic cache_detached_q,
    input logic cache_ar_accept,
    input logic cache_error_current,
    input logic cache_error_second,
    input logic bus_arburst,
    input logic bus_ptw_rerr,
    input logic raddr_valid,
    input logic [IFQ_SIZE-1:0] ifq_valid,
    input logic l1i_fill_en,
    input logic install_replace_q,
    input logic [L1I_LEN-1:0] idx_fetch,
    input logic [L1iWayW-1:0] fill_way_calc,
    input logic [L1iWayW-1:0] fill_way_next_calc,
    input logic [L1iWayW-1:0] fill_way_pf_calc,
    input logic l1i_pf_trigger,
    input logic l1i_fdip_trigger,
    input logic overlap_handoff,
    input logic burst_inflight_q,
    input logic burst_finishing,
    input logic ptw_busy,
    input logic ptw_cancel,
    input logic ptw_arvalid,
    input logic ptw_done,
    input logic ptw_fault,
    input logic ptw_access_fault,
    input logic [XLEN-1:10] ptw_result_ptag,
`ifdef RAPT_H_EXTENSION
    input logic ptw_guest_fault,
    input logic [XLEN-1:2] ptw_fault_gpa,
    input logic ptw_fault_ptw,
    output logic [XLEN-1:2] rec_gpa,
    output logic rec_gptw,
`endif
    /* verilator lint_on UNUSEDSIGNAL */

    output logic [2:0] l1i_state,
    output logic l1i_prefetch_active,
    output logic [XLEN-1:0] l1i_addr,
    output logic [PcW-1:0] rec_addr,
    output logic [PcW-1:0] rec_tval,
    output logic [XLEN-1:0] cause,
    output logic [L1iWayW-1:0] fill_way_r,
    output logic [RefillIdxW-1:0] l1i_fill_issue_idx,
    output logic wait_invalid,
    output logic [L1iSize-1:0] replace_bit,
    output logic pmp_fetch_fault,
    output logic ptw_req
);
  localparam logic [2:0] IDLE   = 3'b000;
  localparam logic [2:0] PTWAIT = 3'b100;
  localparam logic [2:0] TRAP   = 3'b101;
  localparam logic [2:0] RD_A   = 3'b001;
  localparam logic [2:0] RD_0   = 3'b010;
  localparam logic [2:0] RD_1   = 3'b110;
  localparam logic [2:0] FINA   = 3'b111;

  wire [11:0] tlb_offset = fetch_pc[11:0];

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

  always_ff @(posedge clock) begin
    if (reset) begin
      l1i_state <= IDLE;
      l1i_prefetch_active <= 1'b0;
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
                  rec_addr <= ifu_pc;
                  rec_tval <= ifu_pc;
                  cause <= `RAPT_CAUSE_INSTR_PAGE_FAULT;
                  l1i_state <= TRAP;
                end else if (pmp_fetch_fault) begin
                  rec_addr <= ifu_pc;
                  rec_tval <= (pmp_fetch_fault_lo || fetch_unmapped_fault)
                    ? ifu_pc : (ifu_pc + PcW'(2));
                  cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
                  l1i_state <= TRAP;
                end else begin
                  rec_addr <= ifu_pc;
                  if (sram_data_ready) begin
                    if (!hit) begin
                      l1i_addr  <= pc_ifu;
                      l1i_state <= RD_A;
                    end else if (!hit_next) begin
                      l1i_addr <= pc_ifu_next;
                      l1i_fill_issue_idx <= '0;
                      l1i_state <= RD_0;
                      fill_way_r <= fill_way_next_calc;
                    end else if (l1i_pf_trigger || l1i_fdip_trigger) begin
                      l1i_addr <= l1i_pf_trigger ? pc_ifu_next4 : fdip_head_pa;
                      l1i_fill_issue_idx <= '0;
                      l1i_state <= RD_0;
                      fill_way_r <= fill_way_pf_calc;
                      l1i_prefetch_active <= 1'b1;
                    end
                  end
                end
              end else if (l1_tlb_hit && l1_ppn_overflow) begin
                // A terapage sibling can exceed PA width even when the original
                // fill fit. It cannot enter the micro-TLB or request a new walk.
                rec_addr <= ifu_pc;
                rec_tval <= ifu_pc;
                cause <= (!vs_bare_fetch && !l1_pte_ok)
                    ? `RAPT_CAUSE_INSTR_PAGE_FAULT : `RAPT_CAUSE_INSTR_ACC_FAULT;
                l1i_state <= TRAP;
              end else if (ptw_req) begin
                l1i_addr  <= fetch_pc;
                rec_addr  <= ifu_pc;
                l1i_state <= PTWAIT;
              end
            end else begin
              if (pmp_fetch_fault) begin
                rec_addr <= ifu_pc;
                rec_tval <= (pmp_fetch_fault_lo || fetch_unmapped_fault)
                  ? ifu_pc : (ifu_pc + PcW'(2));
                cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
                l1i_state <= TRAP;
              end else begin
                rec_addr <= ifu_pc;
                if (sram_data_ready) begin
                  if (!hit) begin
                    l1i_addr <= pc_ifu;
                    l1i_fill_issue_idx <= '0;
                    l1i_state <= RD_0;
                    fill_way_r <= fill_way_calc;
                  end else if (!hit_next) begin
                    l1i_addr <= pc_ifu_next;
                    l1i_fill_issue_idx <= '0;
                    l1i_state <= RD_0;
                    fill_way_r <= fill_way_next_calc;
                  end else if (l1i_pf_trigger || l1i_fdip_trigger) begin
                    l1i_addr <= l1i_pf_trigger ? pc_ifu_next4 : fdip_head_pa;
                    l1i_fill_issue_idx <= '0;
                    l1i_state <= RD_0;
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
          end else if (bus_ptw_rerr || ptw_access_fault) begin
            cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            rec_tval <= rec_addr;
            l1i_state <= TRAP;
          end else if (ptw_arvalid && pmp_iptw_fault) begin
            cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            rec_tval <= ifu_pc;
            l1i_state <= TRAP;
          end else if (ptw_done) begin
            if ((!vs_bare_fetch && pf_fetch_ptw) || !rapt_pkg::tlb_ppn_fits(ptw_result_ptag)) begin
              cause <= (!vs_bare_fetch && pf_fetch_ptw)
                  ? `RAPT_CAUSE_INSTR_PAGE_FAULT : `RAPT_CAUSE_INSTR_ACC_FAULT;
              rec_tval <= ifu_pc;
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
            rec_tval <= ifu_pc;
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
            rec_addr <= ifu_pc;
            rec_tval <= (pmp_fetch_fault_lo || fetch_unmapped_fault)
              ? ifu_pc : (ifu_pc + PcW'(2));
            cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
            l1i_state <= TRAP;
          end else if (sram_data_ready) begin
            if (!hit) begin
              l1i_addr <= pc_ifu;
              l1i_fill_issue_idx <= '0;
              l1i_state <= RD_0;
              fill_way_r <= fill_way_calc;
            end else if (!hit_next) begin
              l1i_addr <= pc_ifu_next;
              l1i_fill_issue_idx <= '0;
              l1i_state <= RD_0;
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
            if (bus_arburst) begin
              l1i_state <= FINA;
            end else if (RefillWords == 2) begin
              l1i_state <= RD_1;
            end else if (l1i_fill_issue_idx == RefillIdxW'(RefillWords - 1)) begin
              l1i_state <= FINA;
            end else begin
              l1i_fill_issue_idx <= l1i_fill_issue_idx + 1'b1;
            end
          end
        end
        RD_1: begin
          if (!raddr_valid) begin
            l1i_state <= IDLE;
            l1i_prefetch_active <= 1'b0;
          end else if (cache_ar_accept) begin
            l1i_state <= FINA;
          end
        end
        FINA: begin
          // After IFU accepts the demand packet, the remaining beats are prefetches.
          if (overlap_handoff || (burst_inflight_q && ifu_valid && ifu_consumed)) begin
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
        rec_addr <= ifu_pc;
        rec_tval <= ifu_pc + (cache_error_second ? PcW'(2) : PcW'(0));
        cause <= `RAPT_CAUSE_INSTR_ACC_FAULT;
      end
    end
    // Cache line arrival (tag fill handled by SRAM wen).
    if (l1i_fill_en) begin
      if (install_replace_q && L1I_N_WAYS == 2) begin
        replace_bit[idx_fetch] <= ~replace_bit[idx_fetch];
      end
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, L1I_REDIRECT_BLOCKS_PTW_REQUEST, flush_redirect_kills_fetch,
                  !ptw_req)
  `RAPT_SVA_IMPLY(clock, reset, L1I_SHARED_PMP_SLOW_OWNER, slow_active, l1i_state == IDLE)
endmodule
