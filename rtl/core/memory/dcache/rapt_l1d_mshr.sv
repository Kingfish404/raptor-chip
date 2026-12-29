`include "rapt.svh"
// Physical-line miss table and refill buffers. Requests replay through L1D
// (including translation/PMP) before consuming data; no speculative ROB tags
// are retained here. Completed lines stay until replaced or invalidated.
// With StoreMerge a committed store to a missing line is acknowledged here: its
// bytes wait in the entry and win over the refill. Such an entry holds the only
// copy of those bytes, so nothing but its own installation can retire it.
module rapt_l1d_mshr #(
    parameter int Xlen = `RAPT_XLEN,
    parameter int DataW = Xlen,
    parameter int Entries = 2,
    // A consumer that already excludes line invalidation from its fill
    // acceptance can keep the invalidating address out of payload selection.
    parameter bit StallFillOnLineInvalidate = 1'b0,
    parameter bit StoreMerge = 1'b0,
    parameter int LineBytes = `RAPT_CACHE_LINE_BYTES,
    parameter int Words = LineBytes / (Xlen / 8),
    parameter int WordBits = $clog2(Words),
    parameter int OffsetBits = $clog2(LineBytes)
) (
    input logic clock,
    reset,
    invalidate,
    // Stores drain issued refills; eviction/Release may invalidate a copy
    // while unrelated refills remain live. Accepted killed owners still
    // retain their ID through RLAST below.
    input logic invalidate_line,
    input logic [Xlen-1:0] invalidate_addr,
    // External DMA writes invalidate only MSHRs overlapping [first, last].
    input logic invalidate_range,
    input logic [Xlen-1:OffsetBits] invalidate_first_line,
    input logic [Xlen-1:OffsetBits] invalidate_last_line,
    output logic fill_valid,
    input logic fill_ready,
    output logic [Xlen-1:0] fill_addr,
    output logic [Words-1:0] fill_mask,
    output logic [Words*Xlen-1:0] fill_data,
    output logic [Words-1:0] fill_dirty,
    // Acknowledged store bytes cannot be merged because their word failed.
    output logic fill_store_lost,
    output logic fill_owned,
    input logic lookup_valid,
    cache_hit,
    input logic [Xlen-1:0] lookup_addr,
    input logic [7:0] lookup_version,
    output logic lookup_ready,
    lookup_error,
    lookup_wait,
    lookup_buffered,
    // invalidate_line takes a line away that no load has read yet.
    output logic unread_line_lost,
    output logic [Xlen-1:0] lookup_data,
    output logic busy,
    wake,
    output logic req_valid,
    output logic [2:0] req_id,
    output logic [Xlen-1:0] req_addr,
    input logic req_ready,
    input logic req_wb_blocked,
    wb_retired,
    input logic rsp_valid,
    input logic [2:0] rsp_id,
    input logic [DataW-1:0] rsp_data,
    input logic rsp_error,
    rsp_last,
    // A store offered at store_addr kills installed copies of its line. On
    // store_fire it joins every live entry of the line, or takes a free entry
    // with store_alloc. The controller never fires with rsp_valid set.
    input logic store_valid,
    input logic store_fire,
    input logic store_alloc,
    input logic [Xlen-1:0] store_addr,
    input logic [Xlen-1:0] store_data,
    input logic [Xlen/8-1:0] store_strobe,
    output logic store_line_busy,
    output logic store_match,
    output logic store_free,
    // An uninstalled entry holds store bytes / holds them for lookup_addr.
    output logic store_pending,
    output logic lookup_store_match,
    // Low-priority physical-line prefetch: allocates only when >= 2 slots are
    // free/reusable and neither a demand lookup nor a store allocation fires.
    input logic prefetch_valid,
    input logic [Xlen-1:0] prefetch_addr,
    input logic [7:0] prefetch_version,
    output logic prefetch_accept
);
  if (!(Entries >= 1 && Entries <= 8 && Words >= 2 && (Words & (Words - 1)) == 0)) begin : g_invalid_geometry
    initial $fatal(1, "Invalid L1D MSHR geometry");
  end
  localparam int IdBits = Entries > 1 ? $clog2(Entries) : 1;
  logic [Entries-1:0] valid, sent, done, killed, consumed, installed;
  logic [Xlen-1:OffsetBits] tag[Entries];
  logic [7:0] version[Entries];
  logic [Xlen-1:0] data[Entries][Words];
  logic [Words-1:0] errors[Entries], received[Entries], waiting[Entries];
  logic [Entries-1:0] kill_line, kill_store, kill_ext_base, kill_ext, kill_now, store_hit;
  // A request behind a dirty victim must yield arbitration to other IDs.
  // Retiring a writeback rechecks all parked lines against the live queue.
  logic [Entries-1:0] wb_wait;
  logic [Entries-1:0] store_dirty;
  logic [Xlen/8-1:0] store_mask[Entries][Words];
  logic [Xlen/8-1:0] data_write[Entries][Words];
  localparam int BeatWords = DataW / Xlen;
  localparam int BeatBits  = $clog2(Words / BeatWords);
  logic [DataW-1:0] data_in;
  logic [WordBits-1:0] store_word;
  logic [Words-1:0] entry_dirty[Entries];
  assign store_word = store_addr[OffsetBits-1:$clog2(Xlen/8)];
  logic [IdBits-1:0] fill_id;
  logic [BeatBits-1:0] beat[Entries];
  wire [WordBits-1:0] first_word = WordBits'(beat[IdBits'(rsp_id)]) * WordBits'(BeatWords);
  logic lookup_match, free_found, send_found;
  logic [2:0] match_id, free_id;
  logic [2:0] replace_q;
  logic allocate, pf_allocate, pf_match;
  logic [3:0] free_slot_count;
  // Hold the installation owner before exposing its line to the tag and
  // victim probes. Installed/killed arbitration may change this register,
  // but cannot select a different refill address in the consumer's cycle.
  logic fill_pending;
  logic [Entries-1:0] fill_candidate;
  wire any_inflight = |(valid & ~done);
  // Purely state/address-driven lookup outputs: keep store_fire and fill_ready
  // out of this block to avoid false comb dependencies.
  always_comb begin
    store_line_busy = 1'b0;
    store_match = 1'b0;
    store_pending = 1'b0;
    lookup_store_match = 1'b0;
    unread_line_lost = 1'b0;
    for (int i = 0; i < Entries; i++) begin
      automatic logic line_busy_hit, line_lost;
      line_busy_hit = valid[i] && !killed[i] && !installed[i]
          && tag[i] == store_addr[Xlen-1:OffsetBits];
      line_lost = invalidate_line && !store_dirty[i]
          && tag[i] == invalidate_addr[Xlen-1:OffsetBits];
      store_line_busy |= line_busy_hit;
      kill_store[i] = (StoreMerge ? installed[i] : !any_inflight) && store_valid
          && tag[i] == store_addr[Xlen-1:OffsetBits];
      kill_line[i] = kill_store[i] || line_lost;
      unread_line_lost |= line_lost && valid[i] && !killed[i] && !consumed[i];
      store_hit[i] = StoreMerge && line_busy_hit;
      kill_ext_base[i] = invalidate_range
          && tag[i] >= invalidate_first_line && tag[i] <= invalidate_last_line
          && !store_dirty[i];
      store_match |= store_hit[i];
      store_pending |= store_dirty[i];
      lookup_store_match |= store_dirty[i] && tag[i] == lookup_addr[Xlen-1:OffsetBits];
    end
    fill_addr = {tag[fill_id], {OffsetBits{1'b0}}};
    // A failed beat leaves its word undefined unless stores wrote every byte.
    // Never install the mix: loads refetch and fault, and the lost store stops
    // the cache like a failed write response.
    for (int w = 0; w < Words; w++) begin
      fill_mask[w] = !errors[fill_id][w] || (&store_mask[fill_id][w]);
    end
    fill_dirty = entry_dirty[fill_id] & fill_mask;
    fill_store_lost = |(entry_dirty[fill_id] & ~fill_mask);
    for (int w = 0; w < Words; w++) fill_data[w*Xlen+:Xlen] = data[fill_id][w];
  end
  assign fill_owned = fill_pending;
  assign fill_valid = fill_pending && (!invalidate || store_dirty[fill_id])
      && !kill_ext_base[fill_id]
      && (StallFillOnLineInvalidate ? !invalidate_line : !kill_line[fill_id]);
  always_comb begin
    for (int i = 0; i < Entries; i++) begin
      kill_ext[i] = kill_ext_base[i] && !(store_fire && store_hit[i]);
      // A store joining in this cycle protects its entry like earlier bytes.
      kill_now[i] = kill_line[i] || kill_ext[i]
          || (invalidate && !store_dirty[i] && !(store_fire && store_hit[i]));
      // Look ahead through the last accepted beat. The owner becomes valid
      // on the same edge as done/data, so quiescence never sees an empty
      // cycle between the bus drain and a pending installation.
      fill_candidate[i] = valid[i] && !killed[i] && !installed[i]
          && (done[i] || (rsp_valid && rsp_last && sent[i] && rsp_id == 3'(i)))
          && !kill_now[i] && !(fill_valid && fill_ready && fill_id == IdBits'(i));
    end
  end
  always_ff @(posedge clock) begin
    if (!fill_pending || (fill_valid && fill_ready) || kill_now[fill_id]) begin
      fill_pending <= 1'b0;
      for (int i = Entries - 1; i >= 0; i--) begin
        if (fill_candidate[i]) begin
          fill_pending <= 1'b1;
          fill_id <= IdBits'(i);
        end
      end
    end
    if (reset || (!StoreMerge && invalidate)) begin
      fill_pending <= 1'b0;
      fill_id <= '0;
    end
  end
  `RAPT_SVA(clock, reset, MSHR_FILL_PENDING_COVERS_DONE,
            fill_pending == (|(valid & done & ~killed & ~installed)))
  `RAPT_SVA_IMPLY(clock, reset, MSHR_FILL_OWNER, fill_pending,
                  valid[fill_id] && done[fill_id] && !killed[fill_id] && !installed[fill_id])
  always_comb begin
    lookup_match = 0;
    free_found = 0;
    send_found = 0;
    match_id = 0;
    free_id = 0;
    req_id = 0;
    for (int i = Entries - 1; i >= 0; i--) begin
      // Translation is rechecked before this lookup. An old epoch's buffer is
      // refetched unless it holds store bytes that memory does not have yet.
      if (valid[i] && !killed[i] && !kill_store[i]
          && tag[i] == lookup_addr[Xlen-1:OffsetBits]
          && (version[i] == lookup_version || store_dirty[i])) begin
        lookup_match = 1;
        match_id = 3'(i);
      end
      if (!valid[i]) begin
        free_found = 1;
        free_id = 3'(i);
      end
      if (valid[i] && !sent[i] && !killed[i] && !wb_wait[i]) begin
        send_found = 1;
        req_id = 3'(i);
      end
    end
    // Once installed, the cache owns every successful word. Replays may
    // have completed on a cache/B hit without consuming this buffer, so
    // waiting for consumed here can permanently exhaust an idle table.
    free_slot_count = 4'd0;
    pf_match = 1'b0;
    for (int i = 0; i < Entries; i++) begin
      if (!valid[i] || (done[i] && installed[i])) free_slot_count = free_slot_count + 4'd1;
      if (valid[i] && !killed[i] && !kill_line[i] && !kill_ext[i]
          && tag[i] == prefetch_addr[Xlen-1:OffsetBits]
          && (version[i] == prefetch_version || store_dirty[i]))
        pf_match = 1'b1;
    end
    if (!free_found) begin
      for (int n = Entries - 1; n >= 0; n--) begin
        if (done[(int'(replace_q)+n)%Entries] && installed[(int'(replace_q)+n)%Entries]) begin
          free_found = 1;
          free_id = 3'((int'(replace_q)+n)%Entries);
        end
      end
    end
  end
  assign store_free = free_found;
  // Every matching entry has the lookup line address. Check line kill once,
  // after the CAM, and keep invalidation off the buffered-word read address.
  wire lookup_ext_kill = invalidate_range
      && lookup_addr[Xlen-1:OffsetBits] >= invalidate_first_line
      && lookup_addr[Xlen-1:OffsetBits] <= invalidate_last_line;
  wire pf_ext_kill = invalidate_range
      && prefetch_addr[Xlen-1:OffsetBits] >= invalidate_first_line
      && prefetch_addr[Xlen-1:OffsetBits] <= invalidate_last_line;
  wire req_ext_kill = invalidate_range
      && tag[IdBits'(req_id)] >= invalidate_first_line
      && tag[IdBits'(req_id)] <= invalidate_last_line;
  wire req_line_kill = invalidate_line
      && tag[IdBits'(req_id)] == invalidate_addr[Xlen-1:OffsetBits];
  wire lookup_line_kill = (invalidate_line
      && lookup_addr[Xlen-1:OffsetBits] == invalidate_addr[Xlen-1:OffsetBits])
      || lookup_ext_kill;
  wire match_found = lookup_match && !lookup_line_kill;
  assign lookup_buffered = lookup_match
      && received[IdBits'(match_id)][lookup_addr[OffsetBits-1:$clog2(
      Xlen/8
  )]] && !invalidate && !invalidate_line && !lookup_ext_kill;
  always_comb begin
    busy = any_inflight;
    lookup_ready = lookup_valid && !cache_hit && lookup_buffered;
    lookup_error = lookup_ready && errors[IdBits'(match_id)][lookup_addr[OffsetBits-1:$clog2(Xlen/8)]];
    lookup_data = data[IdBits'(match_id)][lookup_addr[OffsetBits-1:$clog2(Xlen/8)]];
    allocate = lookup_valid && !cache_hit && !match_found && free_found && !invalidate
        && !invalidate_line && !lookup_ext_kill;
    pf_allocate = prefetch_valid && !lookup_valid && !(store_fire && store_alloc)
        && !invalidate && !invalidate_line && !pf_ext_kill && !pf_match
        && free_found && (free_slot_count >= 4'd2);
    prefetch_accept = prefetch_valid && !lookup_valid && !(store_fire && store_alloc)
        && !invalidate && !invalidate_line && !pf_ext_kill
        && (pf_match || (free_found && free_slot_count >= 4'd2));
    // A full table also releases the requester; a completion will wake it.
    lookup_wait = lookup_valid && !cache_hit && !lookup_ready && !invalidate
        && !invalidate_line && !lookup_ext_kill;
    req_valid = send_found && !invalidate && !req_line_kill && !req_ext_kill;
    req_addr = {tag[IdBits'(req_id)], {OffsetBits{1'b0}}};
    // Wake for a demanded beat, capacity becoming available, or invalidation.
    // Undemanded intermediate beats do not cause global replay storms.
    wake = invalidate || invalidate_line || (|kill_ext) || (fill_valid && fill_ready)
        || (rsp_valid && (rsp_last || |waiting[IdBits'(rsp_id)][first_word+:BeatWords]))
        || ((lookup_ready || (lookup_valid && cache_hit && match_found))
            && !consumed[IdBits'(match_id)]);
  end
  // Refill beats and stores never coincide, so one shared input bus feeds
  // every entry and only the byte enables differ.
  assign data_in = StoreMerge && store_fire ? {BeatWords{store_data}} : rsp_data;
  always_comb begin
    for (int i = 0; i < Entries; i++) begin
      for (int w = 0; w < Words; w++) begin
        data_write[i][w] = '0;
        if (rsp_valid && int'(rsp_id) == i && valid[i] && sent[i]
            && beat[i] == BeatBits'(w / BeatWords))
          data_write[i][w] = ~store_mask[i][w];
        if (store_fire && store_word == WordBits'(w)
            && (store_hit[i] || (store_alloc && free_id == 3'(i))))
          data_write[i][w] = store_strobe;
      end
    end
  end
  always_ff @(posedge clock) begin
    if (!reset) begin
      for (int i = 0; i < Entries; i++) begin
        for (int w = 0; w < Words; w++) begin
          for (int b = 0; b < Xlen / 8; b++)
          if (data_write[i][w][b]) data[i][w][b*8+:8] <= data_in[(w%BeatWords)*Xlen+b*8+:8];
        end
      end
    end
  end
  if (StoreMerge) begin : g_store_state
    always_ff @(posedge clock) begin
      if (reset) store_dirty <= '0;
      else begin
        if (fill_valid && fill_ready) store_dirty[fill_id] <= 1'b0;
        for (int i = 0; i < Entries; i++) begin
          if (store_fire && store_hit[i]) begin
            store_dirty[i] <= 1'b1;
            store_mask[i][store_word] <= store_mask[i][store_word] | store_strobe;
          end
        end
        if (store_fire && store_alloc) begin
          store_dirty[IdBits'(free_id)] <= 1'b1;
          for (int w = 0; w < Words; w++) store_mask[IdBits'(free_id)][w] <= '0;
          store_mask[IdBits'(free_id)][store_word] <= store_strobe;
        end else if (allocate || pf_allocate) begin
          store_dirty[IdBits'(free_id)] <= 1'b0;
          for (int w = 0; w < Words; w++) store_mask[IdBits'(free_id)][w] <= '0;
        end
      end
    end
    always_comb begin
      for (int i = 0; i < Entries; i++) begin
        for (int w = 0; w < Words; w++) entry_dirty[i][w] = |store_mask[i][w];
      end
    end
  end else begin : g_no_store_state
    assign store_dirty = '0;
    always_comb begin
      for (int i = 0; i < Entries; i++) begin
        entry_dirty[i] = '0;
        for (int w = 0; w < Words; w++) store_mask[i][w] = '0;
      end
    end
  end
  always_ff @(posedge clock) begin
    if (reset) begin
      valid <= '0;
      sent <= '0;
      wb_wait <= '0;
      done <= '0;
      killed <= '0;
      consumed <= '0;
      installed <= '0;
      replace_q <= '0;
    end else begin
      if (fill_valid && fill_ready) installed[fill_id] <= 1;
      if (lookup_wait && match_found)
        waiting[IdBits'(match_id)][lookup_addr[OffsetBits-1:$clog2(Xlen/8)]] <= 1;
      if (lookup_ready || (lookup_valid && cache_hit && match_found))
        consumed[IdBits'(match_id)] <= 1;
      if (wb_retired) wb_wait <= '0;
      else if (req_valid && req_wb_blocked) wb_wait[IdBits'(req_id)] <= 1;
      if (allocate || pf_allocate || (store_fire && store_alloc)) wb_wait[IdBits'(free_id)] <= 0;
      if (req_valid && req_ready) sent[IdBits'(req_id)] <= 1;
      if (rsp_valid && int'(rsp_id) < Entries && valid[IdBits'(rsp_id)] && sent[IdBits'(rsp_id)]) begin
        received[IdBits'(rsp_id)][first_word+:BeatWords] <= '1;
        waiting[IdBits'(rsp_id)][first_word+:BeatWords] <= '0;
        errors[IdBits'(rsp_id)][first_word+:BeatWords] <= {BeatWords{rsp_error}};
        beat[IdBits'(rsp_id)] <= beat[IdBits'(rsp_id)] + 1'b1;
        if (rsp_last) begin
          done[IdBits'(rsp_id)] <= !killed[IdBits'(rsp_id)] && !kill_now[IdBits'(rsp_id)];
          if (killed[IdBits'(rsp_id)] || kill_now[IdBits'(rsp_id)]) valid[IdBits'(rsp_id)] <= 0;
        end
      end
      begin
        for (int i = 0; i < Entries; i++)
        if (kill_now[i]) begin
          killed[i] <= 1;
          done[i] <= 0;
          if (!sent[i] || done[i] || (rsp_valid && rsp_last && rsp_id == 3'(i))) valid[i] <= 0;
        end
      end
      // Last: a store may take over an installed copy that it kills above.
      if (allocate || pf_allocate || (store_fire && store_alloc)) begin
        valid[IdBits'(free_id)] <= 1;
        sent[IdBits'(free_id)] <= 0;
        done[IdBits'(free_id)] <= 0;
        consumed[IdBits'(free_id)] <= 0;
        killed[IdBits'(free_id)] <= 0;
        tag[IdBits'(free_id)] <= allocate ? lookup_addr[Xlen-1:OffsetBits]
            : pf_allocate ? prefetch_addr[Xlen-1:OffsetBits]
            : store_addr[Xlen-1:OffsetBits];
        version[IdBits'(free_id)] <= pf_allocate ? prefetch_version : lookup_version;
        beat[IdBits'(free_id)] <= '0;
        errors[IdBits'(free_id)] <= '0;
        received[IdBits'(free_id)] <= '0;
        waiting[IdBits'(free_id)] <= allocate
            ? Words'(1) << lookup_addr[OffsetBits-1:$clog2(Xlen/8)] : '0;
        installed[IdBits'(free_id)] <= 0;
        replace_q <= int'(free_id) == Entries-1 ? 3'd0 : free_id + 3'd1;
      end
    end
  end
  `RAPT_SVA_IMPLY(
      clock, reset, MSHR_RESPONSE_OWNER, rsp_valid,
      int'(rsp_id) < Entries && valid[IdBits'(rsp_id)] && sent[IdBits'(rsp_id)] && !done[IdBits'(rsp_id)])
`ifdef RAPT_SVA_ACTIVE
  wire response_length_matches = rsp_last == (&beat[IdBits'(rsp_id)]);
`endif
  `RAPT_SVA_IMPLY(clock, reset, MSHR_RESPONSE_LENGTH, rsp_valid, response_length_matches)
  `RAPT_SVA_IMPLY(clock, reset, MSHR_WAIT_HAS_PROGRESS, lookup_wait && !allocate,
                  busy || |(valid & done & ~installed))
  `RAPT_SVA(clock, reset, MSHR_STORE_BYTES_LIVE,
            (store_dirty & ~(valid & ~killed & ~installed)) == '0)
  `RAPT_SVA_IMPLY(clock, reset, MSHR_STORE_EXCLUDES_REFILL_BEAT, store_fire,
                  !rsp_valid && !allocate)
  `RAPT_SVA_IMPLY(clock, reset, MSHR_STORE_NOT_KILLED, store_fire, (store_hit & kill_line) == '0)
  `RAPT_SVA_IMPLY(clock, reset, MSHR_STORE_HAS_ROOM, store_fire && store_alloc,
                  free_found && !store_match)
`ifndef SYNTHESIS
`ifdef RAPT_AXI_OBSERVE
  // Handshake evidence at the cache/bus boundary, distinct from off-chip AR.
  always_ff @(posedge clock)
    if (!reset) begin
      if (req_valid && req_ready) $display("MSHR_OBS REQ %0d %h", req_id, req_addr);
      if (rsp_valid && rsp_last) $display("MSHR_OBS DONE %0d", rsp_id);
    end
`endif
`endif
endmodule
