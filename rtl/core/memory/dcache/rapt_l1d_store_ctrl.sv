`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"

// L1D store commit, miss-merge / write-combining, MSHR conflict tracking,
// and cache-array update queue controller.
module rapt_l1d_store_ctrl #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int L1D_SIZE = 2 ** L1D_LEN,
    parameter int L1D_LINE_SIZE = 2 ** L1D_LINE_LEN,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int L1dTagW = 20,
    parameter int L1dWayW = 1,
    parameter int L1dOffsetBits = 2,
    parameter int L1dLineOffset = 6,
    parameter int GuardOffset = 6,
    parameter int Mshrs = 0,
    parameter int MshrCount = Mshrs > 0 ? Mshrs : 1,
    parameter bit WriteBack = 1'b0,
    parameter bit TargetedCoherence = 1'b0,
    parameter bit MergeStores = 1'b0,
    parameter bit L2Inclusive = 1'b0,
    parameter bit L2Release = 1'b0,
    parameter bit LocalZeroEn = 1'b0
) (
    input logic clock,
    input logic reset,
    cmu_bcast_if.in cmu_bcast,
    l1d_req_if.in req_i,
    l1d_load_if.in ld_i,
    l1d_wb_if.in wb_i,
    l1d_store_if.src st_o,
    input logic [L1D_LEN-1:0] addr_idx,
    input logic [L1dTagW-1:0] addr_tag,
    input logic [L1D_LINE_LEN-1:0] addr_offset,
    input logic wb_valid,
    input logic wb_busy,
    input logic wb_blocked,
    input logic [XLEN-1:0] wb_addr,
    input logic [`RAPT_MEM_DATA_W-1:0] wb_data,
    input logic wb_dirty_any,
    input logic [L1dTagW-1:0] wb_tag,
    input logic wb_read_match,
    input logic writeback_drain,
    input logic dma_hold_i,
    input logic external_write_valid_i,
    input logic [XLEN-1:0] external_write_first_i,
    input logic [XLEN-1:0] external_write_last_i,
    input logic probe_valid_i,
    input logic ptw_inspect,
    input logic ptw_busy,
    input logic coherent_request,
    input logic hit_w,
    store_pair_hit,
    output logic pair_retry,
    input logic [L1dWayW-1:0] store_hit_way,
    input logic [L1dWayW-1:0] store_fill_way,
    input logic write_precise,
    input logic tag_probe_fill,
    input logic mshr_busy,
    input logic mshr_invalidate,
    input logic mshr_req_valid,
    input logic mshr_req_ready,
    input logic [2:0] mshr_req_id,
    input logic [XLEN-1:0] mshr_req_addr,
    input logic mshr_fill_valid,
    input logic mshr_fill_ready,
    input logic mshr_fill_owned,
    input logic [XLEN-1:0] mshr_fill_addr,
    input logic [L1D_LINE_SIZE-1:0] mshr_fill_mask,
    input logic [L1D_LINE_SIZE-1:0] mshr_fill_dirty,
    input logic [L1D_LINE_SIZE*XLEN-1:0] mshr_fill_data,
    input logic store_mshr_line_busy,
    input logic store_mshr_match,
    input logic store_mshr_free,
    input logic store_mshr_pending,
    output logic s_wready,
    output logic s_werr,
    output logic bus_awvalid,
    output logic [XLEN-1:0] bus_awaddr,
    output logic [1:0] bus_wpbmt,
    output logic [7:0] bus_wstrb,
    output logic bus_wvalid,
    output logic [`RAPT_MEM_DATA_W-1:0] bus_wdata,
    output logic bus_wzero,
    output logic bus_wmore,
    output logic bus_wbuffered,
    output logic bus_wpost
);
  localparam logic [2:0] IDLE = 3'b000, LD_D = 3'b010;
  localparam logic [3:0] WB_IDLE = 4'd0;
  localparam logic [7:0] FullStoreWstrb = 8'({XLEN / 8{1'b1}});

  wire l1d_is_idle = ld_i.state == IDLE;
  wire l1d_is_ld_d = ld_i.state == LD_D;
  wire wb_is_idle = wb_i.wb_state == WB_IDLE;
  wire cacheable_r = rapt_pkg::addr_cacheable(ld_i.addr) && ld_i.pbmt == 2'b00;
  wire cacheable_w = rapt_pkg::addr_cacheable(req_i.waddr) && req_i.wpbmt == 2'b00;
  wire [L1D_LEN-1:0] waddr_idx = req_i.waddr[L1dLineOffset+:L1D_LEN];
  wire [L1dTagW-1:0] waddr_tag = req_i.waddr[L1dLineOffset+L1D_LEN+:L1dTagW];
  wire [L1D_LINE_LEN-1:0] waddr_offset = req_i.waddr[L1dOffsetBits+:L1D_LINE_LEN];
  wire [L1D_LEN-1:0] mshr_fill_idx = mshr_fill_addr[L1dLineOffset+:L1D_LEN];
  wire [L1dTagW-1:0] mshr_fill_tag = mshr_fill_addr[L1dLineOffset+L1D_LEN+:L1dTagW];
  wire legacy_rvalid = req_i.bus_rvalid && !req_i.bus_r_mshr;
  wire mshr_rsp_valid = req_i.bus_rvalid && req_i.bus_r_mshr;

  logic local_zero, zero_complete, store_allocate, store_to_mshr, local_store, local_store_ready;
  logic resident_update_q, resident_store_ack, store_mshr_fire, store_inv_pending_q;
  logic store_inv_defer, mshr_invalidate_line, lsu_bus_write_pending_q, lsu_bus_write_allowed;
  logic bus_store_hit_update, store_bus_waits_mshr, bus_store_offer, store_accept, store_error;
  logic store_rsp_valid_q, store_rsp_error_q, data_write_blocked;
  logic [XLEN-1:0] mshr_inv_addr, store_inv_addr_q;
  logic [MshrCount-1:0] mshr_track_valid_o;
  logic [L1D_SIZE-1:0] fence_clear_set, d_replace_bit;
  logic l1d_update, l1d_valid_u, line_update, update_dirty, l1d_inv_all_ways;
  logic [L1dTagW-1:0] l1d_tag_u;
  logic [L1D_LEN-1:0] l1d_idx, l1d_data_idx;
  logic [L1D_LINE_LEN-1:0] l1d_off, l1d_data_off;
  logic [L1dWayW-1:0] l1d_way;
  // Both wide refills and aligned VLSU stores merge two adjacent sectors.
  // Keep their mask and payload in the same update slot through stalls.
  // A narrow external bus can still service paired resident stores.
  localparam int BeatWords   = `RAPT_MEM_DATA_W / XLEN;
  localparam int UpdateWords = `RAPT_VLSU_MEM_BITS == 128 ? 2 : BeatWords;
  localparam int UpdateBits  = UpdateWords * XLEN;
  logic beat_update;
  logic [UpdateBits-1:0] l1d_data_u, refill_data;
  // A word-only response occupies its addressed lane. Steer that lane to
  // the scalar port and leave the high half on the direct refill path.
  always_comb begin
    refill_data = UpdateBits'(req_i.bus_rdata);
    if (BeatWords > 1 && !ld_i.refill_line)
      refill_data[XLEN-1:0] = req_i.bus_rdata[(int'(addr_offset)%BeatWords)*XLEN+:XLEN];
  end
  logic [XLEN/8-1:0] l1d_strobe_u;
  logic [L1D_LINE_SIZE-1:0] line_update_mask, line_update_dirty;
  logic [L1D_LINE_SIZE*XLEN-1:0] line_update_data;

  assign data_write_blocked = wb_blocked || (|fence_clear_set && !wb_i.wb_hold)
      || wb_i.line_clearing;

  logic store_mshr_conflict;
  assign store_inv_defer = !MergeStores && store_inv_pending_q && !store_rsp_valid_q;
  assign mshr_invalidate_line = (!MergeStores
      && ((req_i.wvalid && !store_rsp_valid_q && !mshr_busy) || store_inv_pending_q))
      || wb_i.mshr_evict_valid;
  assign mshr_inv_addr = wb_i.mshr_evict_valid ? wb_i.mshr_evict_addr
      : store_inv_pending_q ? store_inv_addr_q : req_i.waddr;

  if (Mshrs > 0) begin : g_mshr_track
    localparam int MshrIdW = Mshrs > 1 ? $clog2(Mshrs) : 1;
    logic [MshrCount-1:0] mshr_track_valid, mshr_track_clear, store_line_match;
    logic [XLEN-1:L1dLineOffset] mshr_track_line[MshrCount];
    assign mshr_track_valid_o = mshr_track_valid;
    for (genvar i = 0; i < Mshrs; i++) begin : g_clear
      wire track_fill_hit = mshr_fill_valid && mshr_fill_ready
          && mshr_track_line[i] == mshr_fill_addr[XLEN-1:L1dLineOffset];
      wire track_inv_hit = mshr_invalidate_line
          && mshr_track_line[i] == mshr_inv_addr[XLEN-1:L1dLineOffset];
      wire track_ext_hit = external_write_valid_i
          && mshr_track_line[i] >= external_write_first_i[XLEN-1:L1dLineOffset]
          && mshr_track_line[i] <= external_write_last_i[XLEN-1:L1dLineOffset];
      assign store_line_match[i] = mshr_track_line[i] == req_i.waddr[XLEN-1:L1dLineOffset];
      wire track_store_hit = !MergeStores && !mshr_busy && req_i.wvalid && store_line_match[i];
      assign mshr_track_clear[i] = track_fill_hit || track_inv_hit || track_ext_hit
          || track_store_hit;
    end
    always_ff @(posedge clock) begin
      if (reset || mshr_invalidate || (!mshr_busy && !mshr_fill_owned)) begin
        mshr_track_valid <= '0;
      end else begin
        for (int i = 0; i < Mshrs; i++) begin
          if (mshr_track_valid[i] && mshr_track_clear[i]) mshr_track_valid[i] <= 1'b0;
        end
        if (mshr_req_valid && mshr_req_ready) begin
          mshr_track_valid[MshrIdW'(mshr_req_id)] <= 1'b1;
          mshr_track_line[MshrIdW'(mshr_req_id)] <= mshr_req_addr[XLEN-1:L1dLineOffset];
        end
      end
    end
    always_ff @(posedge clock) begin
      if (reset || MergeStores || mshr_invalidate) begin
        store_inv_pending_q <= 1'b0;
      end else if (req_i.wvalid && store_accept && mshr_busy) begin
        store_inv_pending_q <= 1'b1;
        store_inv_addr_q <= req_i.waddr;
      end else if (store_inv_pending_q && !wb_i.mshr_evict_valid) begin
        store_inv_pending_q <= 1'b0;
      end
    end
    wire fill_matches_store = mshr_fill_owned
        && mshr_fill_addr[XLEN-1:L1dLineOffset] == req_i.waddr[XLEN-1:L1dLineOffset];
    assign store_mshr_conflict = |(mshr_track_valid & store_line_match) || fill_matches_store
        || (mshr_busy && (mshr_req_valid || mshr_invalidate || mshr_invalidate_line));
  end else begin : g_no_mshr_track
    assign store_mshr_conflict = 1'b0;
    assign store_inv_pending_q = 1'b0;
    assign store_inv_addr_q = '0;
    assign mshr_track_valid_o = '0;
  end

  wire local_zero_victim_dirty = l1d_is_idle && wb_is_idle
      && !tag_probe_fill && !hit_w && wb_dirty_any && (wb_tag != waddr_tag);
  assign local_zero = LocalZeroEn && !write_precise && !lsu_bus_write_pending_q
      && cacheable_w && req_i.wzero && !local_zero_victim_dirty;
  assign store_allocate = !req_i.wpair && !L2Inclusive && cacheable_w
      && ((!req_i.wzero && req_i.walu == FullStoreWstrb
              && req_i.waddr[L1dOffsetBits-1:0] == '0)
          || local_zero);
  wire store_mergeable = !req_i.wpair && MergeStores && !write_precise && cacheable_w
      && !req_i.wzero && rapt_pkg::refill_ram_span(
      {req_i.waddr[XLEN-1:GuardOffset], {GuardOffset{1'b0}}},
      req_i.waddr | XLEN'((1 << GuardOffset) - 1)
  );
  assign store_to_mshr = store_mergeable && !hit_w && (store_mshr_match || !store_allocate);
  assign zero_complete = req_i.wvalid && store_accept && req_i.wzero && !local_zero;

  wire wb_bus_valid = wb_valid && !wb_i.wb_probe_mode;
  wire wb_bus_idle = (wb_is_idle || wb_i.wb_probe_mode) && !(wb_busy && !wb_i.wb_probe_mode);
  always_ff @(posedge clock) begin
    if (reset) lsu_bus_write_pending_q <= 1'b0;
    else if (req_i.wvalid && store_accept) lsu_bus_write_pending_q <= 1'b0;
    else if (bus_awvalid && !wb_bus_valid) lsu_bus_write_pending_q <= 1'b1;
  end

  wire target_store_hold = TargetedCoherence && wb_i.target_store
      && (wb_i.target_cbo || ptw_inspect || wb_i.target_load || probe_valid_i
          || wb_i.local_cbo_line_clear || l1d_update || store_mshr_pending);
  assign lsu_bus_write_allowed = !WriteBack || lsu_bus_write_pending_q
      || (!coherent_request && !ptw_busy && !target_store_hold);
  // The bus delivers a response once. A device store leaves nothing to update
  // here, so it completes even while a probe or maintenance holds the tags.
  wire lsu_bus_write_response = (WriteBack || !cacheable_w) && lsu_bus_write_pending_q
      && req_i.bus_wready && wb_bus_idle;
  assign bus_store_hit_update = WriteBack && req_i.wvalid && lsu_bus_write_response
      && !store_error && cacheable_w && !req_i.wzero && hit_w;
  // Pair requests are hit-only. Never expose the low half to a bus store
  // or an MSHR. A retry returns the original descriptor to the narrow path.
  assign local_store = req_i.wpair || (WriteBack && !write_precise && !lsu_bus_write_pending_q
      && cacheable_w
      && (local_zero
          || (!req_i.wzero
              && (store_mergeable || hit_w
                  || (!L2Inclusive && store_allocate && !wb_i.wb_store_victim)))));
  wire store_mshr_blocked = (!WriteBack || !cacheable_w
      || (req_i.wzero && !local_zero) || write_precise)
      ? mshr_busy : store_mshr_conflict;
  wire store_lookup_ready = !MergeStores
      ? (!store_mshr_blocked && !(local_zero && (wb_i.wb_store_victim || tag_probe_fill)))
      : !tag_probe_fill && !wb_i.wb_store_victim && !wb_i.store_resident_dirty
          && !(local_zero && store_mshr_line_busy)
          && (!(store_to_mshr || store_mshr_match) || !mshr_rsp_valid)
          && (!store_to_mshr || store_mshr_match || store_mshr_free);
  wire resident_target = !local_zero && hit_w && !tag_probe_fill && !store_mshr_match;
  wire pipeline_hit = resident_update_q && resident_target && !wb_i.wb_store_hold
      && !writeback_drain && !external_write_valid_i;
  wire pair_resident = WriteBack && resident_target && store_pair_hit && cacheable_w
      && rapt_pkg::addr_in_pmem(req_i.waddr) && req_i.waddr[3:0] == 0
      && req_i.walu == FullStoreWstrb && !req_i.wzero;
  assign pair_retry = req_i.wvalid && req_i.wpair && !pair_resident;
  assign resident_store_ack = local_store_ready && resident_target;
  always_ff @(posedge clock) resident_update_q <= !reset && resident_store_ack;
  assign local_store_ready = !pair_retry && !dma_hold_i && req_i.wvalid && !store_rsp_valid_q
      && local_store && l1d_is_idle && wb_is_idle && !wb_i.wb_store_hold
      && !wb_i.writeback_error && (!l1d_update || pipeline_hit) && !ptw_busy
      && !coherent_request && !wb_i.target_clear && !wb_i.fence_clear_busy && store_lookup_ready;
  assign store_mshr_fire = MergeStores && local_store_ready && !local_zero
      && (store_to_mshr || store_mshr_match);
  wire local_zero_fire = local_zero && local_store_ready;

  assign store_bus_waits_mshr = MergeStores && !lsu_bus_write_pending_q
      && (store_mshr_pending || mshr_fill_owned || tag_probe_fill);
  assign bus_wzero = !wb_bus_valid && req_i.wzero;

  wire store_line_installing = l1d_update && l1d_valid_u && !lsu_bus_write_pending_q
      && l1d_idx == waddr_idx && l1d_tag_u == waddr_tag;
  wire bus_store_mshr_blocked = MergeStores ? mshr_busy
      : (!lsu_bus_write_pending_q && store_mshr_blocked);
  wire bus_store_new = !wb_i.wb_hold && !store_inv_defer && lsu_bus_write_allowed
      && !local_store && !bus_store_mshr_blocked && !store_line_installing
      && !store_bus_waits_mshr && !(l1d_is_ld_d && ld_i.refill_line);
  assign bus_store_offer = req_i.wvalid && !store_rsp_valid_q && wb_bus_idle
      && (lsu_bus_write_pending_q || bus_store_new);
  assign bus_awvalid = wb_bus_valid || bus_store_offer;
  assign bus_awaddr = wb_bus_valid ? wb_addr : req_i.waddr;
  assign bus_wpbmt = wb_bus_valid ? 2'b00 : req_i.wpbmt;
  assign bus_wstrb = wb_bus_valid ? FullStoreWstrb : req_i.walu;
  assign bus_wvalid = wb_bus_valid || bus_store_offer;
  assign bus_wdata = wb_bus_valid ? wb_data : `RAPT_MEM_DATA_W'(req_i.wdata);

  wire bus_store_ready = (!wb_i.wb_hold
      || (!wb_valid && wb_is_idle && !req_i.bus_idle && req_i.bus_wready))
      && !local_store
      && !wb_busy && req_i.bus_wready && !bus_store_mshr_blocked && !wb_i.fence_clear_busy
      && !(l1d_is_ld_d && ld_i.refill_line);
  assign store_accept = !store_rsp_valid_q
      && (local_store_ready || lsu_bus_write_response || bus_store_ready);
  assign store_error = store_accept && !local_store_ready && req_i.bus_werr;
  always_ff @(posedge clock) begin
    if (reset) store_rsp_valid_q <= 1'b0;
    else store_rsp_valid_q <= req_i.wvalid && store_accept && !resident_store_ack;
    store_rsp_error_q <= store_error;
  end
  assign s_wready = resident_store_ack || store_rsp_valid_q;
  assign s_werr = store_rsp_error_q && store_rsp_valid_q;

  assign bus_wmore = req_i.wmore;
  assign bus_wbuffered = WriteBack && wb_valid && !wb_i.wb_probe_mode;
  assign bus_wpost = bus_wbuffered || (!write_precise
      && !WriteBack && cacheable_w && !req_i.wzero && !wb_i.wb_hold
      && !local_store && !mshr_busy
      && !l1d_update && !line_update
      && !wb_i.fence_clear_busy && !(l1d_is_ld_d && ld_i.refill_line));

  always_ff @(posedge clock) begin
    if (!l1d_update) begin
      line_update_mask <= local_zero_fire ? '1 : mshr_fill_mask;
      line_update_dirty <= local_zero_fire ? '1 : mshr_fill_dirty;
      line_update_data <= local_zero_fire ? '0 : mshr_fill_data;
    end
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      fence_clear_set <= '0;
      l1d_update <= 1'b0;
      update_dirty <= 1'b0;
      line_update <= 1'b0;
      beat_update <= 1'b0;
      l1d_inv_all_ways <= 1'b0;
      d_replace_bit <= '0;
      l1d_way <= '0;
    end else begin
      fence_clear_set <= WriteBack && wb_i.wb_hold
          ? fence_clear_set | wb_i.maintenance_set : wb_i.maintenance_set;

      if ((|fence_clear_set && !wb_i.wb_hold) || wb_i.line_clearing) begin
        if (fence_clear_set[l1d_idx]
            || (wb_i.line_clearing && l1d_idx == wb_i.line_clear_set
                && l1d_tag_u == wb_i.line_clear_tag)) begin
          l1d_update <= 1'b0;
          update_dirty <= 1'b0;
          line_update <= 1'b0;
          beat_update <= 1'b0;
          l1d_inv_all_ways <= 1'b0;
        end
      end else if (l1d_update && !wb_blocked) begin
        l1d_update <= 1'b0;
        update_dirty <= 1'b0;
        line_update <= 1'b0;
        beat_update <= 1'b0;
        l1d_inv_all_ways <= 1'b0;
      end

      if (|fence_clear_set || wb_i.line_clearing
          || ((probe_valid_i || wb_i.wb_hold) && !local_store_ready
              && !bus_store_hit_update)) begin
      end else
      if (zero_complete) begin
      end else if (req_i.wvalid && store_accept && store_error && !write_precise) begin
        l1d_update <= 1'b1;
        l1d_valid_u <= 1'b0;
        l1d_inv_all_ways <= 1'b1;
        l1d_tag_u <= waddr_tag;
        l1d_idx <= waddr_idx;
        l1d_off <= waddr_offset;
        l1d_data_idx <= waddr_idx;
        l1d_data_off <= waddr_offset;
        l1d_way <= store_hit_way;
      end else if (local_zero_fire) begin
        l1d_update <= 1'b1;
        line_update <= 1'b1;
        update_dirty <= 1'b1;
        l1d_valid_u <= 1'b1;
        l1d_tag_u <= waddr_tag;
        l1d_idx <= waddr_idx;
        l1d_off <= '0;
        l1d_data_idx <= waddr_idx;
        l1d_data_off <= '0;
        l1d_way <= store_fill_way;
        if (!hit_w && L1D_N_WAYS == 2) d_replace_bit[waddr_idx] <= ~d_replace_bit[waddr_idx];
      end else if (req_i.wvalid && store_accept && !store_error
          && cacheable_w && !req_i.wzero) begin
        update_dirty <= (local_store_ready && !store_to_mshr)
            || (write_precise && WriteBack && hit_w);
        if (hit_w || (store_allocate && !store_to_mshr)) begin
          l1d_update <= 1'b1;
          beat_update <= req_i.wpair;
          l1d_data_u <= UpdateBits'({req_i.wdata_hi,
              req_i.wdata << (req_i.waddr[L1dOffsetBits-1:0] * 8)});
          l1d_strobe_u <= req_i.walu[XLEN/8-1:0] << req_i.waddr[L1dOffsetBits-1:0];
          l1d_valid_u <= 1'b1;
          l1d_tag_u <= waddr_tag;
          l1d_idx <= waddr_idx;
          l1d_off <= waddr_offset;
          l1d_data_idx <= waddr_idx;
          l1d_data_off <= waddr_offset;
          l1d_way <= hit_w ? store_hit_way : store_fill_way;
          if (!hit_w && L1D_N_WAYS == 2) d_replace_bit[waddr_idx] <= ~d_replace_bit[waddr_idx];
        end
      end else if (mshr_fill_ready) begin
        l1d_update <= 1'b1;
        line_update <= 1'b1;
        update_dirty <= |mshr_fill_dirty;
        l1d_valid_u <= 1'b1;
        l1d_tag_u <= mshr_fill_tag;
        l1d_idx <= mshr_fill_idx;
        l1d_off <= '0;
        l1d_data_idx <= mshr_fill_idx;
        l1d_data_off <= '0;
        l1d_way <= store_fill_way;
        if (L1D_N_WAYS == 2) d_replace_bit[mshr_fill_idx] <= ~d_replace_bit[mshr_fill_idx];
      end else if (l1d_is_ld_d) begin
        if ((ld_i.refill_line || req_i.rvalid) && legacy_rvalid && !req_i.bus_rerr
            && !ld_i.load_killed && !cmu_bcast.flush_pipe && !ld_i.ld_refill_poison_q
            && !external_write_valid_i) begin
          if (cacheable_r && (!(L2Inclusive || L2Release) || ld_i.refill_line)) begin
            l1d_update <= 1'b1;
            beat_update <= BeatWords > 1 && ld_i.refill_line;
            l1d_data_u <= refill_data;
            l1d_strobe_u <= '1;
            l1d_valid_u <= 1'b1;
            l1d_tag_u <= addr_tag;
            l1d_idx <= addr_idx;
            l1d_off <= ld_i.refill_line ? ld_i.refill_word : addr_offset;
            l1d_data_idx <= addr_idx;
            l1d_data_off <= ld_i.refill_line ? ld_i.refill_word : addr_offset;
            l1d_way <= ld_i.ld_fill_way_r;
            if (L1D_N_WAYS == 2) d_replace_bit[addr_idx] <= ~d_replace_bit[addr_idx];
          end
        end
      end
    end
  end

  // Drive output interface.
  assign st_o.local_zero = local_zero;
  assign st_o.zero_complete = zero_complete;
  assign st_o.store_allocate = store_allocate;
  assign st_o.store_to_mshr = store_to_mshr;
  assign st_o.local_store = local_store;
  assign st_o.local_store_ready = local_store_ready;
  assign st_o.resident_update_q = resident_update_q;
  assign st_o.resident_store_ack = resident_store_ack;
  assign st_o.store_mshr_fire = store_mshr_fire;
  assign st_o.store_inv_pending_q = store_inv_pending_q;
  assign st_o.store_inv_defer = store_inv_defer;
  assign st_o.mshr_invalidate_line = mshr_invalidate_line;
  assign st_o.mshr_inv_addr = mshr_inv_addr;
  assign st_o.mshr_track_valid = mshr_track_valid_o;
  assign st_o.lsu_bus_write_pending_q = lsu_bus_write_pending_q;
  assign st_o.lsu_bus_write_allowed = lsu_bus_write_allowed;
  assign st_o.bus_store_hit_update = bus_store_hit_update;
  assign st_o.store_bus_waits_mshr = store_bus_waits_mshr;
  assign st_o.bus_store_offer = bus_store_offer;
  assign st_o.store_accept = store_accept;
  assign st_o.store_error = store_error;
  assign st_o.store_rsp_valid_q = store_rsp_valid_q;
  assign st_o.fence_clear_set = fence_clear_set;
  assign st_o.l1d_update = l1d_update;
  assign st_o.l1d_valid_u = l1d_valid_u;
  assign st_o.line_update = line_update;
  assign st_o.update_dirty = update_dirty;
  assign st_o.l1d_inv_all_ways = l1d_inv_all_ways;
  assign st_o.l1d_tag_u = l1d_tag_u;
  assign st_o.l1d_idx = l1d_idx;
  assign st_o.l1d_off = l1d_off;
  assign st_o.l1d_data_idx = l1d_data_idx;
  assign st_o.l1d_data_off = l1d_data_off;
  assign st_o.l1d_way = l1d_way;
  assign st_o.l1d_data_u = l1d_data_u[XLEN-1:0];
  assign st_o.l1d_strobe_u = l1d_strobe_u;
  assign st_o.line_update_mask = beat_update
      ? L1D_LINE_SIZE'({UpdateWords{1'b1}}) << l1d_off : line_update_mask;
  assign st_o.line_update_dirty = line_update_dirty;
  assign st_o.line_update_data = beat_update
      ? {(L1D_LINE_SIZE/UpdateWords){l1d_data_u}} : line_update_data;
  assign st_o.beat_update = beat_update;
  assign st_o.d_replace_bit = d_replace_bit;
  assign st_o.data_write_blocked = data_write_blocked;

  `RAPT_SVA_IMPLY(clock, reset, L1D_PAIR_NO_PARTIAL_STORE, req_i.wvalid && req_i.wpair,
                  !bus_store_offer && !store_mshr_fire && (!store_accept || resident_store_ack))
  `RAPT_SVA_IMPLY(clock, reset, L1D_PAIR_DECLINED, pair_retry, !store_accept && !s_wready)
  `RAPT_SVA_NEXT(clock, reset, L1D_STORE_RESPONSE_REGISTERED,
                 req_i.wvalid && store_accept && !resident_store_ack, s_wready)
  `RAPT_SVA_IMPLY(clock, reset, L1D_STORE_RESPONSE_NO_REACCEPT, store_rsp_valid_q,
                  !store_accept && !local_store_ready && (!bus_awvalid || wb_bus_valid))
  `RAPT_SVA_IMPLY(
      clock, reset, L1D_PIPELINED_HIT_WRITES_PREDECESSOR, resident_store_ack && l1d_update,
      resident_update_q && l1d_valid_u && update_dirty && !line_update && !data_write_blocked)
  `RAPT_SVA_IMPLY(clock, reset, L1D_REFILL_STORE_EXCLUSION, l1d_is_ld_d && ld_i.refill_line,
                  !store_accept && (!bus_awvalid || (wb_valid && !wb_read_match)))
`ifdef RAPT_SVA_ACTIVE
  logic sva_bus_store_hit;
  assign sva_bus_store_hit = WriteBack && req_i.wvalid && store_accept && !local_store_ready
      && !store_error && cacheable_w && !req_i.wzero && hit_w;
  `RAPT_SVA_NEXT(clock, reset, L1D_BUS_STORE_HIT_UPDATES,
                 sva_bus_store_hit && !(|fence_clear_set || wb_i.line_clearing),
                 l1d_update && l1d_valid_u)
  logic sva_data_we, sva_tag_we;
  assign sva_data_we = l1d_update && l1d_valid_u && !data_write_blocked;
  assign sva_tag_we = l1d_update && l1d_valid_u && !wb_blocked
      && !(|fence_clear_set && !wb_i.wb_hold) && !wb_i.line_clearing;
  `RAPT_SVA(clock, reset, L1D_DATA_TAG_WRITE_SYNC, sva_data_we == sva_tag_we)
`endif
endmodule
