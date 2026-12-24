`include "rapt.svh"

// L1I cache-line install pipeline, scalar refill queue (IFQ), outstanding
// transport counter, error attribution, and 1-beat refill bypass buffer.
module rapt_l1i_install #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter unsigned IFQ_SIZE = `RAPT_L1I_REFILL_WORDS,
    parameter int L1I_LEN = `RAPT_L1I_LEN,
    parameter int L1I_LINE_LEN = `RAPT_L1I_LINE_LEN,
    parameter unsigned L1iWayW = 1,
    parameter int unsigned RefillIdxW = 1,
    parameter int PendingBits = 4,
    parameter int PcW = `RAPT_PC_BITS_OF(XLEN),
    parameter int InstallW = 64
) (
    input logic clock,
    input logic reset,

    input logic slow_active,
    input logic bus_arvalid,
    input logic bus_rready,
    input logic bus_ar_ptw,
    input logic bus_arburst,
    input logic bus_rvalid,
    input logic bus_rerr,
    input logic [`RAPT_MEM_DATA_W-1:0] bus_rdata,

    input logic in_idle,
    input logic l1i_prefetch_active,
    input logic invalid_l1i,
    input logic wait_invalid,
    input logic cache_cancel,
    input logic mmu_en,
    input logic tlb_hit,
    input logic [PcW-1:0] ifu_pc,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [XLEN-1:0] pc_ifu,
    input logic [XLEN-1:0] pc_ifu_next,
    input logic [XLEN-1:0] cache_refill_addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic [L1iWayW-1:0] fill_way_r,
    input logic first_half_ready,
    input logic is_c,

    input logic burst_inflight_q,
    input logic burst_install_en,
    input logic [PADDR_BITS-1:2] burst_install_paddr,
    input logic burst_first_q,
    input logic [L1iWayW-1:0] burst_way_q,
    input logic burst_resp_owned,
    input logic burst_req_match_curr,
    input logic burst_req_match_next,

    output logic [IFQ_SIZE-1:0] ifq_valid,
    output logic [PendingBits-1:0] cache_pending,
    output logic cache_return,
    output logic cache_orphan,
    output logic cache_ar_accept,
    output logic cache_error_current,
    output logic cache_error_second,
    output logic second_error_pending,
    output logic install_valid_q,
    output logic install_replace_q,
    output logic [PADDR_BITS-1:2] install_addr_q,
    output logic [L1I_LEN-1:0] install_valid_idx_q,
    output logic [L1I_LINE_LEN-1:0] install_valid_off_q,
    output logic [L1iWayW-1:0] install_way_q,
    output logic [InstallW-1:0] install_data_q,
    output logic install_pair_q,
    output logic prev_install_valid_q,
    output logic prev_install_pair_q,
    output logic [PADDR_BITS-1:2] prev_install_addr_q,
    output logic [InstallW-1:0] prev_install_data_q,
    output logic cache_detached_q,
    output logic install_stale_q,
    output logic l1i_fill_en,
    output logic l1i_tag_valid_set,
    output logic l1i_tag_inv
);
  localparam int IfqBaseLsb = RefillIdxW + 2;
  logic [$clog2(IFQ_SIZE)-1:0] ifq_head;
  logic [$clog2(IFQ_SIZE)-1:0] ifq_tail;
  logic [XLEN-1:IfqBaseLsb] ifq_base_addr;
  logic [RefillIdxW-1:0] ifq_word_offset[IFQ_SIZE];
  /* verilator lint_off UNUSEDSIGNAL */
  wire [XLEN-1:0] fetch_addr = {ifq_base_addr, ifq_word_offset[ifq_tail], 2'b00};
  /* verilator lint_on UNUSEDSIGNAL */

  wire cache_issue = !slow_active && bus_arvalid && bus_rready && !bus_ar_ptw;
  assign cache_return = !slow_active && bus_rvalid;
  assign cache_ar_accept = cache_issue;
  wire ifq_push_en = cache_ar_accept && !bus_arburst;
  assign cache_orphan = (cache_detached_q && (cache_pending != 0)) || (in_idle && burst_inflight_q);

  wire [PendingBits-1:0] issue_beats =
      bus_arburst ? PendingBits'((XLEN == 64) ? 512 / InstallW : 2) : PendingBits'(1);

  always_ff @(posedge clock) begin
    if (reset) cache_pending <= 0;
    else
      cache_pending <= cache_pending
        + (cache_issue ? issue_beats : PendingBits'(0))
        - (cache_return ? PendingBits'(1) : PendingBits'(0));
  end

  // Keep the return pointer's reset above its advance enable. Folding the
  // reset into that enable can leave a reset cone that still depends on the
  // old pointer value after the metadata read port is lowered.
  always_ff @(posedge clock) begin
    if (reset) ifq_tail <= '0;
    else if (cache_return && ifq_valid[ifq_tail]) ifq_tail <= ifq_tail + 1'b1;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      ifq_head  <= '0;
      ifq_valid <= '0;
    end else begin
      if (ifq_push_en) begin
        ifq_head <= ifq_head + 1'b1;
        ifq_base_addr <= cache_refill_addr[XLEN-1:IfqBaseLsb];
      end
      // One static write cone per IFQ entry. A returning response consumes an
      // aliased entry before a same-cycle request can reuse it.
      for (int i = 0; i < int'(IFQ_SIZE); i++) begin
        if (cache_return && i == int'(ifq_tail)) begin
          ifq_valid[i] <= 1'b0;
        end else if (ifq_push_en && i == int'(ifq_head)) begin
          ifq_valid[i] <= 1'b1;
        end
      end
    end
    for (int i = 0; i < int'(IFQ_SIZE); i++) begin
      if (!ifq_valid[i] && i == int'(ifq_head)) begin
        ifq_word_offset[i] <= cache_refill_addr[IfqBaseLsb-1:2];
      end
    end
  end

  // Cache refills and IPTW reads have distinct AXI IDs. A cache response may
  // therefore complete while the walker is busy and must still be consumed.
  logic cache_response_owned, second_error_seen;
  logic [PcW-1:0] second_error_pc;
  wire scalar_resp_owned = !slow_active && !burst_inflight_q && !cache_cancel
      && !cache_detached_q && bus_rvalid && ifq_valid[ifq_tail];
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
  assign second_error_seen = cache_response_owned && bus_rerr
      && (!mmu_en || tlb_hit) && pc_ifu[1]
      && req_match_next && !req_match_curr;
  assign cache_error_second = !cache_cancel && first_half_ready && !is_c
      && (second_error_seen || (second_error_pending && second_error_pc == ifu_pc));
  assign cache_error_current = !l1i_prefetch_active && ((cache_response_owned && bus_rerr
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
          && second_error_pc == ifu_pc && !first_half_ready;
      if (second_error_seen && !first_half_ready) begin
        second_error_pending <= 1'b1;
        second_error_pc <= ifu_pc;
      end
    end
  end

`ifdef RAPT_RV64
  logic [31:0] l1i_fill_data;
  assign l1i_fill_data = bus_rdata[fetch_addr[$clog2(InstallW/8)-1:2]*32+:32];
`else
  logic [31:0] l1i_fill_data;
  assign l1i_fill_data = bus_rdata[31:0];
`endif

  // Transport ownership survives recovery. Memory content can install even
  // after its IFU consumer is killed, but no pre-fence beat may become live.
  // The registered install select drives the single-port data RAM address mux;
  // a current invalidate clears tag/word validity, not the RAM address.
  wire [PADDR_BITS-1:2] next_install_addr =
      burst_install_en ? burst_install_paddr : fetch_addr[PADDR_BITS-1:2];
  wire scalar_install_en =
      !burst_inflight_q && cache_return && ifq_valid[ifq_tail] && !bus_rerr;
  always_ff @(posedge clock) begin
    install_addr_q <= next_install_addr;
    install_valid_idx_q <= next_install_addr[L1I_LEN+L1I_LINE_LEN+2-1:L1I_LINE_LEN+2];
    install_valid_off_q <= next_install_addr[L1I_LINE_LEN+2-1:2];
    install_way_q <= burst_inflight_q ? burst_way_q : fill_way_r;
    install_pair_q <= burst_install_en;
    install_data_q <= burst_install_en ? InstallW'(bus_rdata) : {(InstallW/32){l1i_fill_data}};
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
  assign l1i_tag_inv = invalid_l1i || (wait_invalid && in_idle && !burst_inflight_q);

`ifdef RAPT_SVA_ACTIVE
  logic ifq_same_refill, ifq_owned_address_matches;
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
  `RAPT_SVA_IMPLY(clock, reset, L1I_IFQ_SHARED_BASE, ifq_push_en && (|ifq_valid), ifq_same_refill)
  `RAPT_SVA_IMPLY(clock, reset, L1I_IFQ_FULL_ADDRESS, ifq_valid[ifq_tail],
                  ifq_owned_address_matches)
`endif
endmodule
