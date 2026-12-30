`include "rapt.svh"
`include "rapt_axi_ids_pkg.svh"
`include "rapt_if.svh"
`include "rapt_soc.svh"

`ifndef RAPT_L1I_REFILL_WORDS
`define RAPT_L1I_REFILL_WORDS 8
`endif
// Edges a lone posted store stays acknowledged-pending at the SQ head. Zero
// acknowledges at AXI acceptance; small values retain same-address SQ
// forwarding for configurations without narrow store-to-load forwarding.
`ifndef RAPT_POSTED_ACK_DELAY
`define RAPT_POSTED_ACK_DELAY 0
`endif
`include "rapt_soc_if.svh"
`include "rapt_dpi_c.svh"

module rapt_bus #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit TargetedCoherence = `RAPT_L1D_TARGETED_COHERENCE,
    // Cacheable L1D writes that may issue another request when
    // the AXI master accepts them, before their B response. Zero keeps every
    // write synchronous to its B response.
    parameter int PostedWrites = 0,
    // Edges a lone posted store stays at the SQ head after AXI acceptance.
    // Younger same-address loads keep forwarding from the SQ during this
    // window, as with a fast B response; a queued follower acks at once.
    parameter int PostedAckDelay = `RAPT_POSTED_ACK_DELAY,
    parameter bit RegisterReads = 1'b0
) (
    input clock,
    input logic coherent_ready,
    output logic coherent_request,
    output logic coherent_write,
    output logic [XLEN-1:0] coherent_addr,

    // Internal memory transaction port
    mem_link_if.master mem,
    output logic rd_req_cacheable,

    l1i_bus_if.slave l1i_bus,
    l1d_bus_if.slave l1d_bus,

    csr_bcast_if.in csr_bcast,
    cmu_bcast_if.in cmu_bcast,

    input reset
);
  import rapt_axi_ids_pkg::*;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam logic [2:0] BeatSize = 3'($clog2(DataW / 8));
  localparam logic [7:0] FetchLen = 8'(512 / DataW - 1);
  if (!(DataW == XLEN
        || (XLEN == 64 && DataW == 128 && `RAPT_CACHE_LINE_BYTES >= 32))) begin : g_invalid_width
    $error("Unsupported cache bus geometry");
  end

  // =========================================================================
  // Multi-outstanding read AR pipeline.
  //
  // The bus exposes independent I, legacy D/PTW and MSHR slots for reads in
  // flight simultaneously. The downstream router/SoC handle multi-outstanding
  // responses via request IDs; per-master response de-mux is by ID below.
  //
  //   - L1I slot: refill-depth FIFO. The L1I miss FSM can issue sequential
  //     ARs gated only on `l1i_bus.rready` pulses, so the bus must accept a
  //     complete refill without waiting for its first response.
  //   - Legacy L1D/PTW slot: 1-deep, held until `rlast` so the captured
  //     `l1d_load_is_mmio` flag stays valid across the round trip.
  //
  //   - `*_bus.rready` pulses for one cycle on FIFO push: this preserves the
  //     master-side "AR accepted, advance" semantic that the L1I FSM relies on.
  //
  //   - MSHRs: dedicated IDs 8..11, with ownership retained through RLAST.
  //   - Arbiter: legacy D/PTW, then MSHRs, then L1I.
  //     Downstream requests are registered/stable until `rd_req_ready`.
  // =========================================================================
  localparam int L1iARDepth = `RAPT_L1I_REFILL_WORDS;
  localparam int L1iARPtrW  = (L1iARDepth <= 1) ? 1 : $clog2(L1iARDepth);
  localparam int L1iARCntW  = $clog2(L1iARDepth + 1);

  // L1I AR FIFO (one entry per refill word)
  logic [XLEN-1:0] l1i_q_addr                                     [L1iARDepth];
  logic            l1i_q_burst                                    [L1iARDepth];
  logic            l1i_q_burst64                                  [L1iARDepth];
  logic [1:0]      l1i_q_pbmt [L1iARDepth];
  logic l1i_q_noallocate[L1iARDepth];
  logic            l1i_q_ptw                                      [L1iARDepth];
  logic [L1iARPtrW-1:0] l1i_q_rdptr;
  logic [L1iARPtrW-1:0] l1i_q_wrptr;
  logic [L1iARCntW-1:0] l1i_q_cnt;
  logic l1i_q_full, l1i_q_empty;
  assign l1i_q_full  = (l1i_q_cnt == L1iARCntW'(L1iARDepth));
  assign l1i_q_empty = (l1i_q_cnt == '0);

  // L1D AR slot. Lifetime: capture .. R-rlast (so difftest_skip stays valid).
  logic            l1d_slot_busy;  // pending: buffered, in flight, or awaiting R
  logic            l1d_slot_held;  // ownership transferred to downstream/skid
  logic            l1d_slot_issued;  // AR handshake completed with downstream
  logic [XLEN-1:0] l1d_slot_addr;
  logic [     2:0] l1d_slot_size;
  logic [7:0] l1d_slot_len;
  logic l1d_slot_noallocate, source_noallocate;
  logic            l1d_slot_mmio;
  logic            l1d_slot_ptw;
  logic [1:0]      l1d_slot_pbmt;

  logic rd_output_fire;
  logic [2:0] l1d_arsize_enc;

  // Dedicated MSHR IDs 8..15, independent of legacy D/PTW IDs 2/4.
  // Ownership lasts through RLAST even across pipeline cancellation.
  localparam int MshrSlots = (`RAPT_L1D_MSHRS > 0) ? `RAPT_L1D_MSHRS : 1;
  logic [7:0] miss_busy, miss_held, miss_issued;
  logic [XLEN-1:0] miss_addr[8];
  logic [7:0] miss_len[8];
  logic [2:0] miss_size[8];
  logic [7:0] miss_noallocate;
  logic miss_push, miss_available, source_miss, take_miss, miss_response;
  logic [2:0] miss_select;
  logic direct_miss, direct_fetch;
  always_comb begin
    miss_available = 0;
    miss_select = 0;
    for (int i = MshrSlots - 1; i >= 0; i--)
    if (miss_busy[i] && !miss_held[i]) begin
      miss_available = 1;
      miss_select = 3'(i);
    end
  end
  assign miss_push = (`RAPT_L1D_MSHRS > 0) && l1d_bus.arvalid && l1d_bus.ar_mshr
      && !miss_busy[l1d_bus.ar_mshr_id];
  assign miss_response = mem.rd_rsp_valid && (mem.rd_rsp_id & MshrMask) == MshrBase
      && miss_issued[mem.rd_rsp_id[2:0]];
  assign l1d_bus.r_mshr = miss_response;
  assign l1d_bus.r_mshr_id = mem.rd_rsp_id[2:0];
  always_ff @(posedge clock) begin
    if (reset) begin
      miss_busy <= '0;
      miss_held <= '0;
      miss_issued <= '0;
    end else begin
      if (miss_push) begin
        miss_busy[l1d_bus.ar_mshr_id] <= 1;
        miss_held[l1d_bus.ar_mshr_id] <= direct_miss;
        miss_issued[l1d_bus.ar_mshr_id] <= 0;
        miss_addr[l1d_bus.ar_mshr_id] <= l1d_bus.araddr;
        miss_len[l1d_bus.ar_mshr_id] <= l1d_bus.arlen;
        miss_size[l1d_bus.ar_mshr_id] <= l1d_arsize_enc;
        miss_noallocate[l1d_bus.ar_mshr_id] <= l1d_bus.noallocate;
      end
      if (take_miss) miss_held[miss_select] <= 1;
      if (rd_output_fire && (mem.rd_req_id & MshrMask) == MshrBase)
        miss_issued[mem.rd_req_id[2:0]] <= 1;
      if (miss_response && mem.rd_rsp_last) begin
        miss_busy[mem.rd_rsp_id[2:0]] <= 0;
        miss_held[mem.rd_rsp_id[2:0]] <= 0;
        miss_issued[mem.rd_rsp_id[2:0]] <= 0;
      end
    end
  end

  // Master-side capture handshakes (each pulses *_bus.rready for one cycle).
  //
  // The L1I bus does not expose an arready back to the masters (L1I refill FSM
  // and PTW share `l1i_bus.arvalid`). Both masters hold arvalid high until they
  // observe a response, so a naive `arvalid && !full` push will FIFO the same
  // address multiple times. Gate the push to one capture per (arvalid window,
  // araddr) pair using a captured flag plus last-pushed-address register.
  logic l1i_push, l1d_push;
  // Only instruction-side PTW reads require D-cache writeback coherence.
  // Ordinary instruction refills may see old code until FENCE.I retires;
  // that instruction drains the D-cache and invalidates L1I before refetch.
  logic [15:0] coherent_reads;
  logic coherent_read_done;
  logic l1i_arvalid_q;
  assign coherent_read_done = mem.rd_rsp_valid && mem.rd_rsp_last && mem.rd_rsp_id == 4'(TLBI);
  always_ff @(posedge clock) begin
    if (reset) begin
      coherent_reads <= '0;
      l1i_arvalid_q  <= 1'b0;
      coherent_addr <= '0;
    end else begin
      // Register the PTW drain request: a direct valid -> drain -> memory-idle
      // -> IO-authorize -> valid path would form a combinational loop.
      // A store that has its turn holds back new requests, registered ones stay.
      l1i_arvalid_q <= l1i_bus.arvalid && l1i_bus.ar_ptw && (l1i_arvalid_q || !l1d_bus.store_turn);
      if (l1i_bus.arvalid && l1i_bus.ar_ptw) coherent_addr <= l1i_bus.araddr;
      case ({
        l1i_push && l1i_bus.ar_ptw, coherent_read_done
      })
        2'b10: coherent_reads <= coherent_reads + 1'b1;
        2'b01: if (coherent_reads != 0) coherent_reads <= coherent_reads - 1'b1;
        default: coherent_reads <= coherent_reads;
      endcase
    end
  end
  logic l1i_captured;
  logic [XLEN-1:0] l1i_last_push_addr;
  logic l1i_last_push_ptw;
  logic l1i_new_request;
  assign l1i_new_request = !l1i_captured
                         || (l1i_bus.araddr != l1i_last_push_addr)
                         || (l1i_bus.ar_ptw != l1i_last_push_ptw);
  wire ptw_coherent = coherent_ready && (!TargetedCoherence || l1i_arvalid_q)
      && coherent_addr == l1i_bus.araddr;
  // A local word observes the same PMP-qualified AR handshake as a miss.
  // Keep it until the shared I response port has a free beat, including
  // across a cancelled walk. Ordinary refills may still be returning.
  logic iptw_pending;
  logic [XLEN-1:0] iptw_word;
  wire iptw_accept = l1i_bus.arvalid && l1i_bus.ar_ptw && l1i_new_request
      && ptw_coherent && l1d_bus.iptw_hit && !iptw_pending;
  wire iptw_return = iptw_pending && !(mem.rd_rsp_valid && mem.rd_rsp_id inside {L1I, TLBI});
  always_ff @(posedge clock) begin
    if (reset) iptw_pending <= 1'b0;
    else if (iptw_accept) iptw_pending <= 1'b1;
    else if (iptw_return) iptw_pending <= 1'b0;
    if (iptw_accept) iptw_word <= l1d_bus.iptw_data;
  end
  assign l1i_push       = l1i_bus.arvalid && !l1i_q_full && l1i_new_request
      && (!l1i_bus.ar_ptw || (ptw_coherent && !l1d_bus.iptw_hit));
  assign l1d_push       = l1d_bus.arvalid && !l1d_bus.ar_mshr && !l1d_slot_busy;
  assign l1i_bus.burst_capable = (XLEN == 64);
  assign l1i_bus.rready = l1i_push || iptw_accept;
  assign l1d_bus.rready = l1d_push || miss_push;

  typedef struct packed {
    logic [3:0] id;
    logic [XLEN-1:0] addr;
    logic [2:0] size;
    logic [7:0] len;
    logic [1:0] burst;
    logic [1:0] pbmt;
    logic cacheable;
    logic noallocate;
  } read_request_t;
  read_request_t source_request, rd_skid, rd_output;
  logic rd_skid_valid;
  localparam int PostedSlots = PostedWrites > 0 ? PostedWrites : 1;
  localparam int PostedIndexW = PostedSlots > 1 ? $clog2(PostedSlots) : 1;
  localparam int PostedCountW = $clog2(PostedSlots + 1);
  localparam int LineLsb = $clog2(`RAPT_CACHE_LINE_BYTES);
  logic [XLEN-1:LineLsb] posted_line[PostedSlots];
  logic [PostedIndexW-1:0] posted_head, posted_tail;
  logic [PostedCountW-1:0] posted_count;
  logic [PostedSlots-1:0] posted_valid, posted_buffered;
  logic posted_idle, posted_eligible, posted_fire, posted_response;
  logic source_read_blocked, presented_read_conflict;
  function automatic logic posted_line_hit(input logic [XLEN-1:LineLsb] line);
    posted_line_hit = 1'b0;
    for (int i = 0; i < PostedSlots; i++)
    posted_line_hit |= posted_valid[i] && posted_line[i] == line;
  endfunction
  logic source_l1d, source_l1i, source_valid;
  logic [3:0] source_id;
  logic [XLEN-1:0] source_addr;
  logic [2:0] source_size;
  logic [7:0] source_len;
  logic [1:0] source_burst;
  logic [1:0] source_pbmt;
  logic source_cacheable;
  logic rd_skid_available, rd_capture_source;
  logic take_l1d, take_l1i, l1i_pop;

  assign source_l1d = l1d_slot_busy && !l1d_slot_held;
  assign source_miss = !source_l1d && miss_available;
  assign source_l1i = !source_l1d && !source_miss && !l1i_q_empty
      && (!l1i_q_ptw[l1i_q_rdptr] || coherent_ready);
  // A read may not overtake a posted write to its line: AXI does not order
  // AR against AW. Uncached reads wait for every posted write so a device
  // access cannot overtake earlier memory stores. A request already in the
  // skid register was selected before any newer posted write and keeps AR
  // VALID stable.
  assign source_valid = (source_l1d || source_miss || source_l1i) && !source_read_blocked;
  assign take_miss = rd_skid_available && source_miss && !source_read_blocked;
  assign take_l1d = rd_skid_available && source_l1d && !source_read_blocked;
  assign take_l1i = rd_skid_available && source_l1i && !source_read_blocked;
  assign l1i_pop = take_l1i || direct_fetch;

  logic [XLEN-1:0] l1i_q_head_addr;
  logic            l1i_q_head_burst;
  assign l1i_q_head_addr = l1i_q_addr[l1i_q_rdptr];
  assign l1i_q_head_burst = l1i_q_burst[l1i_q_rdptr];

  // ifu read demux
  assign l1i_bus.rdata = iptw_return ? {(DataW/XLEN){iptw_word}} : mem.rd_rsp_data;
  assign l1i_bus.rvalid = (mem.rd_rsp_id == L1I) && mem.rd_rsp_valid;
  assign l1i_bus.ptw_rvalid = iptw_return || ((mem.rd_rsp_id == TLBI) && mem.rd_rsp_valid);
  assign l1i_bus.ptw_rerr = (mem.rd_rsp_id == TLBI) && mem.rd_rsp_valid && mem.rd_rsp_error;
  assign l1i_bus.rerr = (mem.rd_rsp_id == L1I) && mem.rd_rsp_valid && mem.rd_rsp_error;

  // lsu read demux
  // Gate L1D response by slot_issued: do not forward a response to L1D until
  // our AR has been handed to the slave. This prevents accepting stale
  // responses that arrive
  // before our request has been issued.
  // Scalar accesses consume one native word. Select its AXI lane using
  // the accepted address, even if the requester has moved on or cancelled.
  wire [XLEN-1:0] scalar_word = mem.rd_rsp_data[(int'(l1d_slot_addr[$clog2(
      XLEN/8
  )])%(DataW/XLEN))*XLEN+:XLEN];
  assign l1d_bus.rdata = miss_response || l1d_slot_len != 0
      ? mem.rd_rsp_data : {(DataW/XLEN){scalar_word}};
  assign l1d_bus.rvalid = miss_response || (l1d_slot_issued && !l1d_slot_ptw
                       && (mem.rd_rsp_id == L1D) && mem.rd_rsp_valid);
  assign l1d_bus.ptw_rvalid = l1d_slot_issued && l1d_slot_ptw
                           && (mem.rd_rsp_id == TLBD) && mem.rd_rsp_valid;
  assign l1d_bus.rlast = mem.rd_rsp_last && (miss_response || (l1d_slot_issued && !l1d_slot_ptw
                      && (mem.rd_rsp_id == L1D)));
  assign l1d_bus.difftest_skip = !miss_response && l1d_slot_busy && l1d_slot_mmio;
  assign l1d_bus.rerr = l1d_bus.rvalid && mem.rd_rsp_error;
  assign l1d_bus.ptw_rerr = l1d_bus.ptw_rvalid && mem.rd_rsp_error;

  assign source_id = source_l1d ? (l1d_slot_ptw ? TLBD : L1D)
                                : source_miss ? (MshrBase | {1'b0, miss_select})
                                : (l1i_q_ptw[l1i_q_rdptr] ? TLBI : L1I);
  assign source_pbmt = source_l1d ? l1d_slot_pbmt : source_miss ? 2'b00 : l1i_q_pbmt[l1i_q_rdptr];
  assign source_addr = source_l1d ? l1d_slot_addr
      : source_miss ? miss_addr[miss_select] : l1i_q_head_addr;
  assign source_cacheable = rapt_pkg::addr_cacheable(source_addr);
  // RV64 page-table entries are 64 bits.  L1I/PTW requests share the L1I
  // queue, but only ordinary instruction refills are 32-bit reads. Sending
  // a 4-byte PTW read through LiteX's AXI64->AXI32 converter returns only one
  // half of the PTE and loses the physical page number on FPGA.
`ifdef RAPT_RV64
  localparam logic [2:0] PtwReadSize = 3'b011;
`else
  localparam logic [2:0] PtwReadSize = 3'b010;
`endif
  wire l1i_head_burst = !l1i_q_ptw[l1i_q_rdptr] && l1i_q_head_burst;
  wire l1i_wide_burst = (XLEN == 64) && l1i_head_burst && l1i_q_burst64[l1i_q_rdptr];
  assign source_size = source_l1d ? l1d_slot_size
      : source_miss ? miss_size[miss_select]
      : l1i_wide_burst ? BeatSize : l1i_q_ptw[l1i_q_rdptr] ? PtwReadSize : 3'b010;
  assign source_burst = (source_miss || (source_l1d && l1d_slot_len != 0)
      || (source_l1i && l1i_head_burst)) ? 2'b01 : 2'b00;
  assign source_len = source_l1d ? l1d_slot_len
      : source_miss ? miss_len[miss_select]
      : (source_l1i && l1i_head_burst) ? (l1i_wide_burst ? FetchLen : 8'h01) : 8'h00;

  assign source_noallocate = source_l1d ? l1d_slot_noallocate
      : source_miss ? miss_noallocate[miss_select] : l1i_q_noallocate[l1i_q_rdptr];
  assign source_request = {source_id, source_addr, source_size, source_len, source_burst,
                           source_pbmt, source_cacheable, source_noallocate};
  assign {mem.rd_req_id, mem.rd_req_addr, mem.rd_req_size, mem.rd_req_len, mem.rd_req_burst,
          mem.rd_req_pbmt, rd_req_cacheable, mem.rd_req_noallocate} = rd_output;
  assign rd_output_fire = mem.rd_req_valid && mem.rd_req_ready;
  if (RegisterReads) begin : g_read_slice
    read_request_t stage;
    logic stage_valid;
    wire stage_available = !stage_valid || mem.rd_req_ready;
    // In an empty arbiter a newly admitted line read can enter the slice
    // on its capture edge. A denied direct transfer stays in its input slot.
    // PTWs retain their coherence recheck at the head of the regular queue.
    wire direct_room = !rd_skid_valid && !source_l1d && !miss_available && l1i_q_empty
        && !l1d_push && posted_idle && !l1d_bus.awvalid;
    assign direct_miss = direct_room && miss_push;
    assign direct_fetch = direct_room && !miss_push && l1i_push && !l1i_bus.ar_ptw;
    wire direct_valid = direct_miss || direct_fetch;
    wire accept_valid = source_valid || direct_valid;
    wire fetch_burst = l1i_bus.arburst;
    wire fetch_wide = (XLEN == 64) && fetch_burst && l1i_bus.arburst64;
    read_request_t direct_request, accepted_request;
    always_comb begin
      direct_request.id = direct_miss ? MshrBase | {1'b0, l1d_bus.ar_mshr_id} : L1I;
      direct_request.addr = direct_miss ? l1d_bus.araddr : l1i_bus.araddr;
      direct_request.size = direct_miss ? l1d_arsize_enc : fetch_wide ? BeatSize : 3'b010;
      direct_request.len = direct_miss ? l1d_bus.arlen : fetch_wide ? FetchLen : 8'(fetch_burst);
      direct_request.burst = 2'(direct_miss || fetch_burst);
      direct_request.pbmt = direct_miss ? 2'b00 : l1i_bus.rpbmt;
      direct_request.noallocate = direct_miss ? l1d_bus.noallocate : l1i_bus.noallocate;
      direct_request.cacheable = rapt_pkg::addr_cacheable(direct_request.addr);
    end
    assign accepted_request = direct_valid ? direct_request : source_request;
    assign rd_skid_available = !rd_skid_valid;
    assign rd_capture_source = accept_valid && rd_skid_available && !stage_available;
    assign mem.rd_req_valid = stage_valid;
    assign rd_output = stage;
    always_ff @(posedge clock) begin
      if (reset) begin
        stage_valid <= 1'b0;
        rd_skid_valid <= 1'b0;
      end else begin
        if (stage_available) begin
          stage_valid <= rd_skid_valid || accept_valid;
          stage <= rd_skid_valid ? rd_skid : accepted_request;
          rd_skid_valid <= 1'b0;
        end else if (rd_capture_source) begin
          rd_skid_valid <= 1'b1;
          rd_skid <= accepted_request;
        end
      end
    end
  end else begin : g_read_fallthrough
    assign direct_miss = 1'b0;
    assign direct_fetch = 1'b0;
    assign rd_skid_available = !rd_skid_valid || mem.rd_req_ready;
    assign rd_capture_source = rd_skid_available && source_valid
        && (rd_skid_valid || !mem.rd_req_ready);
    assign mem.rd_req_valid = rd_skid_valid || source_valid;
    assign rd_output = rd_skid_valid ? rd_skid : source_request;
    always_ff @(posedge clock) begin
      if (reset) rd_skid_valid <= 1'b0;
      else if (rd_skid_available) begin
        rd_skid_valid <= rd_capture_source;
        if (rd_capture_source) rd_skid <= source_request;
      end
    end
  end
  assign mem.rd_rsp_ready = 1'b1;
  assign source_read_blocked = PostedWrites > 0 && !posted_idle
      && (source_pbmt != 2'b00 || !source_cacheable
          || posted_line_hit(source_addr[XLEN-1:LineLsb]));

  // L1D arsize from rstrb (matches original encoding).
  assign l1d_arsize_enc = !l1d_bus.ar_ptw && l1d_bus.arlen != 0 ? BeatSize :
      ({3{l1d_bus.rstrb == 8'h01}} & 3'b000) |
      ({3{l1d_bus.rstrb == 8'h03}} & 3'b001) |
      ({3{l1d_bus.rstrb == 8'h0f}} & 3'b010) |
      ({3{l1d_bus.rstrb == 8'hff}} & 3'b011);

  function automatic logic ptw_line_allocatable(input logic [XLEN-1:0] addr);
    logic [XLEN-1:0] first_addr, last_addr;
    first_addr = addr & ~XLEN'(`RAPT_CACHE_LINE_BYTES - 1);
    last_addr = addr | XLEN'(`RAPT_CACHE_LINE_BYTES - 1);
    return rapt_pkg::refill_ram_span(first_addr, last_addr);
  endfunction

  always_ff @(posedge clock) begin
    if (reset) begin
      l1i_q_rdptr <= '0;
      l1i_q_wrptr <= '0;
      l1i_q_cnt   <= '0;
      // l1i_q_* payload and l1d_slot_addr/size stay unreset: every read is
      // gated by l1i_q_cnt != 0 (source_l1i) or l1d_slot_busy/held, both
      // of which reset here; push/pop always rewrite the payload together
      // with the pointer/count update.  l1d_slot_mmio/ptw are cleared on
      // slot free.
      l1i_captured       <= 1'b0;
      // !l1i_captured accepts the first request regardless of old identity.
      // A capture rewrites address/PTW together before comparisons matter.
      l1d_slot_busy      <= 1'b0;
      l1d_slot_held      <= 1'b0;
      l1d_slot_issued    <= 1'b0;
    end else begin
      // L1I FIFO: push on capture, pop when ownership transfers to the
      // downstream channel or its skid entry.
      if (l1i_push) begin
        l1i_q_addr[l1i_q_wrptr]    <= l1i_bus.araddr;
        l1i_q_burst[l1i_q_wrptr]   <= l1i_bus.arburst;
        l1i_q_burst64[l1i_q_wrptr] <= l1i_bus.arburst64;
        l1i_q_ptw[l1i_q_wrptr]     <= l1i_bus.ar_ptw;
        l1i_q_noallocate[l1i_q_wrptr] <= l1i_bus.noallocate
            || (l1i_bus.ar_ptw && !ptw_line_allocatable(l1i_bus.araddr));
        l1i_q_pbmt[l1i_q_wrptr] <= l1i_bus.ar_ptw ? 2'b00 : l1i_bus.rpbmt;
        l1i_q_wrptr              <= l1i_q_wrptr + 1'b1;
      end
      if (l1i_push || iptw_accept) begin
        l1i_captured             <= 1'b1;
        l1i_last_push_addr       <= l1i_bus.araddr;
        l1i_last_push_ptw        <= l1i_bus.ar_ptw;
      end else if (!l1i_bus.arvalid) begin
        // arvalid dropped -> window closed; reopen capture window.
        l1i_captured <= 1'b0;
      end
      if (l1i_pop) begin
        l1i_q_rdptr <= l1i_q_rdptr + 1'b1;
      end
      // Combined count update: handles same-cycle push+pop.
      unique case ({
        l1i_push, l1i_pop
      })
        2'b10:   l1i_q_cnt <= l1i_q_cnt + 1'b1;
        2'b01:   l1i_q_cnt <= l1i_q_cnt - 1'b1;
        default: l1i_q_cnt <= l1i_q_cnt;
      endcase

      // L1D slot: capture, transfer ownership to the downstream AR channel or
      // its skid entry, then free on the matching final response beat.
      if (l1d_push) begin
        l1d_slot_busy   <= 1'b1;
        l1d_slot_held   <= 1'b0;
        l1d_slot_issued <= 1'b0;
        l1d_slot_addr   <= l1d_bus.araddr;
        l1d_slot_size   <= l1d_arsize_enc;
        l1d_slot_len <= l1d_bus.ar_ptw ? 8'd0 : l1d_bus.arlen;
        l1d_slot_noallocate <= l1d_bus.noallocate
            || (l1d_bus.ar_ptw && !ptw_line_allocatable(l1d_bus.araddr));
        l1d_slot_mmio   <= rapt_pkg::addr_mmio(l1d_bus.araddr);
        l1d_slot_ptw    <= l1d_bus.ar_ptw;
        l1d_slot_pbmt <= l1d_bus.ar_ptw ? 2'b00 : l1d_bus.rpbmt;
      end
      if (take_l1d) begin
        l1d_slot_held <= 1'b1;
      end
      if (rd_output_fire && (mem.rd_req_id inside {4'(L1D), 4'(TLBD)})) begin
        l1d_slot_issued <= 1'b1;
      end
      if (l1d_slot_busy && l1d_slot_issued && mem.rd_rsp_valid && mem.rd_rsp_last
          && mem.rd_rsp_id == (l1d_slot_ptw ? 4'(TLBD) : 4'(L1D))) begin
        l1d_slot_busy   <= 1'b0;
        l1d_slot_held   <= 1'b0;
        l1d_slot_issued <= 1'b0;
        l1d_slot_mmio   <= 1'b0;
        l1d_slot_ptw    <= 1'b0;
      end
    end
  end

  typedef enum logic [1:0] {
    WR_IDLE,
    WR_WAIT,
    WR_POSTED  // posted L1D store issued; its SQ acknowledgement is deferred
  } write_state_t;
  localparam int PostTimerW = PostedAckDelay > 1 ? $clog2(PostedAckDelay) : 1;
  logic [PostTimerW-1:0] post_timer;
  logic posted_ack_now, posted_ack_late;

  write_state_t write_state;
  // Svade walkers only read; L1D owns every store transaction.
  assign coherent_request = l1i_arvalid_q || coherent_reads != 0;
  assign coherent_write = 1'b0;

  assign l1d_bus.idle = !(|miss_busy) && !l1d_slot_busy && !l1d_bus.arvalid
      && write_state == WR_IDLE && !l1d_bus.awvalid && !l1d_bus.wvalid && posted_idle;

  // Posted writes: cacheable stores that can retire on capture, or buffered
  // writebacks that retain their data until B. Every other write waits until
  // all posted B responses have returned, preserving response ownership.
  // A presented same-line read prevents early WT acknowledgement. Buffered
  // writebacks wait for its AR handshake before capturing another write.
  assign posted_idle = posted_count == '0;
  assign presented_read_conflict = (mem.rd_req_valid
      && mem.rd_req_addr[XLEN-1:LineLsb] == l1d_bus.awaddr[XLEN-1:LineLsb])
      || (RegisterReads && rd_skid_valid && rd_skid.addr[XLEN-1:LineLsb]
          == l1d_bus.awaddr[XLEN-1:LineLsb])
      || (RegisterReads && source_valid && rd_skid_available
          && source_addr[XLEN-1:LineLsb] == l1d_bus.awaddr[XLEN-1:LineLsb]);
  // Reserve exactly one response slot on the first beat. Younger same-line
  // reads are blocked by that slot. They must never block the remaining W
  // beats, even when all posted credits have been consumed.
  wire line_cont = l1d_bus.wline && (|l1d_bus.awaddr[5:$clog2(DataW/8)]);
  wire line_more = l1d_bus.wline && !(&l1d_bus.awaddr[5:$clog2(DataW/8)]);
  assign posted_eligible = PostedWrites > 0
      && !l1d_bus.wzero && l1d_bus.wpost && l1d_bus.wpbmt == 2'b00
      && rapt_pkg::addr_cacheable(l1d_bus.awaddr)
      && !presented_read_conflict;
  assign mem.wr_req_valid = (write_state == WR_IDLE) && l1d_bus.awvalid && l1d_bus.wvalid
      && (line_cont || ((PostedWrites == 0 || !l1d_bus.wbuffered || !presented_read_conflict)
          && (posted_eligible ? posted_count < PostedCountW'(PostedWrites) : posted_idle)));
  assign posted_fire = mem.wr_req_valid && mem.wr_req_ready && posted_eligible && !line_cont;
  assign posted_ack_now = posted_fire && !l1d_bus.wbuffered
      && (PostedAckDelay == 0 || l1d_bus.wmore);
  // The L1D still presents the same store while WR_POSTED; acknowledge it
  // once the window ends or a follower queues, when the L1D can complete it.
  assign posted_ack_late = write_state == WR_POSTED && l1d_bus.wpost
      && (post_timer == '0 || l1d_bus.wmore);
  assign posted_response = !posted_idle && write_state != WR_WAIT && mem.wr_rsp_valid;
  assign l1d_bus.posted_busy = !posted_idle;
  assign l1d_bus.posted_error = posted_response && !posted_buffered[posted_head]
      && mem.wr_rsp_error;
  assign l1d_bus.posted_error_addr = {posted_line[posted_head], LineLsb'(0)};
  assign mem.wr_req_line = l1d_bus.wline;
  assign mem.wr_req_zero = l1d_bus.wzero;
  assign mem.wr_req_id = 4'(L1D);
  assign mem.wr_req_addr = l1d_bus.awaddr;
  assign mem.wr_req_pbmt = l1d_bus.wpbmt;
  // Right-aligned one- and two-byte requests can use narrow AXI transfers.
  // Wider or lane-shifted partial masks come from aligned misaligned-store
  // beats; cover the highest asserted lane with a 4- or 8-byte transfer and
  // let WSTRB select the architectural bytes. The AXI master also accounts
  // for AWADDR's byte offset when sizing the final bus-lane transfer span.
  assign mem.wr_req_size = l1d_bus.wline ? BeatSize : (l1d_bus.wstrb == 8'h01) ? 3'b000
                         : (l1d_bus.wstrb == 8'h03) ? 3'b001
                         : (l1d_bus.wstrb[7:4] == 4'h0) ? 3'b010
                         : 3'b011;
  assign mem.wr_req_data = l1d_bus.wdata;
  assign mem.wr_req_strb = l1d_bus.wline ? '1 : (DataW/8)'(l1d_bus.wstrb[XLEN/8-1:0]);
  assign mem.wr_rsp_ready = write_state == WR_WAIT || !posted_idle;

  logic sync_response;
  assign sync_response = write_state == WR_WAIT && mem.wr_rsp_valid;
  // Ordinary posted stores complete at capture; late errors use posted_error.
  // Buffered writebacks advance issue at waccept but retain dirty payload and
  // line hazards until their B response completes through wready/werr.
  assign l1d_bus.waccept = mem.wr_req_valid && mem.wr_req_ready;
  assign l1d_bus.wready = posted_ack_now || posted_ack_late || sync_response
      || (posted_response && posted_buffered[posted_head]);
  assign l1d_bus.werr = (sync_response
      || (posted_response && posted_buffered[posted_head])) && mem.wr_rsp_error;

  always_ff @(posedge clock) begin
    if (reset) begin
      write_state <= WR_IDLE;
      post_timer <= '0;
    end else begin
      unique case (write_state)
        WR_IDLE: begin
          if (mem.wr_req_valid && mem.wr_req_ready && !line_more
              && (line_cont ? posted_idle : !posted_eligible)) begin
            write_state <= WR_WAIT;
          end else if (posted_fire && !l1d_bus.wbuffered && !posted_ack_now) begin
            write_state <= WR_POSTED;
            post_timer <= PostTimerW'(PostedAckDelay > 0 ? PostedAckDelay - 1 : 0);
          end
        end
        WR_POSTED: begin
          if (posted_ack_late) write_state <= WR_IDLE;
          else if (post_timer != '0) post_timer <= post_timer - 1'b1;
        end
        WR_WAIT: begin
          if (mem.wr_rsp_valid && mem.wr_rsp_ready) begin
            write_state <= WR_IDLE;
          end
        end
        default: write_state <= WR_IDLE;
      endcase
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      posted_head <= '0;
      posted_tail <= '0;
      posted_count <= '0;
      posted_valid <= '0;
      posted_buffered <= '0;
    end else if (PostedWrites > 0) begin
      if (posted_response) posted_valid[posted_head] <= 1'b0;
      if (posted_fire) begin
        posted_valid[posted_tail] <= 1'b1;
        posted_buffered[posted_tail] <= l1d_bus.wbuffered;
        posted_line[posted_tail] <= l1d_bus.awaddr[XLEN-1:LineLsb];
        posted_tail <= PostedSlots > 1 && int'(posted_tail) == PostedSlots - 1 ? '0
            : posted_tail + PostedIndexW'(PostedSlots > 1);
      end
      if (posted_response) begin
        posted_head <= PostedSlots > 1 && int'(posted_head) == PostedSlots - 1 ? '0
            : posted_head + PostedIndexW'(PostedSlots > 1);
      end
      unique case ({
        posted_fire, posted_response
      })
        2'b10: posted_count <= posted_count + 1'b1;
        2'b01: posted_count <= posted_count - 1'b1;
        default: posted_count <= posted_count;
      endcase
    end
  end

  `RAPT_SVA_IMPLY(clock, reset, BUS_STORE_RESPONSE_OWNED, mem.wr_rsp_valid,
                  (write_state == WR_WAIT || !posted_idle) && mem.wr_rsp_id == 4'(L1D))
  `RAPT_SVA_IMPLY(clock, reset, BUS_BUFFERED_NO_AR_OVERTAKE,
                  PostedWrites > 0 && l1d_bus.waccept && l1d_bus.wbuffered && !line_cont,
                  !presented_read_conflict)
  `RAPT_SVA_IMPLY(clock, reset, BUS_POSTED_SYNC_EXCLUSIVE, write_state == WR_WAIT, posted_idle)
  `RAPT_SVA_IMPLY(clock, reset, BUS_POSTED_STORE_HELD, write_state == WR_POSTED,
                  l1d_bus.awvalid && l1d_bus.wvalid)
`ifdef RAPT_SVA_ACTIVE
  wire posted_read_ordered = posted_idle || !posted_line_hit(mem.rd_req_addr[XLEN-1:LineLsb]);
`endif
  `RAPT_SVA_IMPLY(clock, reset, BUS_POSTED_NO_READ_OVERTAKE, mem.rd_req_valid && !rd_skid_valid,
                  posted_read_ordered)

endmodule
