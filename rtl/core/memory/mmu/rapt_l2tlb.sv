`include "rapt.svh"

// Single-port SRAM ways cache base pages. A small associative bank holds
// resolved superpage fragments so that a fence can match their leaf range.
module rapt_l2tlb #(
    parameter int Entries = 256,
    parameter int Ways = 1,
    parameter int XLEN = `RAPT_XLEN,
    parameter int GenerationBits = 8
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    input logic reset,
    input logic flush,
    // Cancellation drops transactions without invalidating stored translations.
    input logic cancel,
    input logic sfence_valid,
    /* verilator lint_off UNUSEDSIGNAL */
    input logic [26:0] sfence_vpn,
    input logic [8:0] sfence_asid,
    /* verilator lint_on UNUSEDSIGNAL */
    input logic sfence_all_vpn,
    input logic sfence_all_asid,
    input rapt_pkg::l2tlb_req_t req_i [2],
    output logic [1:0] ready_o,
    output rapt_pkg::l2tlb_rsp_t rsp_o [2]
);
  localparam int Sets = Entries / Ways;
  localparam int IndexBits = $clog2(Sets);
  localparam int WayBits = Ways > 1 ? $clog2(Ways) : 1;
  localparam int PlruBits = Ways > 1 ? (Ways - 1) : 1;
  localparam int VAddrBits = XLEN == 64 ? 39 : 32;
  localparam int PpnBits = `RAPT_PADDR_BITS - 12;
  if (Ways != 1 && Ways != 2 && Ways != 4) begin : g_bad_ways
    $error("L2 TLB ways must be 1, 2, or 4");
  end
  if (Sets < 2 || (Sets & (Sets - 1)) != 0 || Sets * Ways != Entries) begin : g_bad_entries
    $error("L2 TLB sets (Entries / Ways) must be a power of two >= 2");
  end
  typedef struct packed {
    logic [GenerationBits-1:0] generation, asid_epoch;
    logic [VAddrBits-1:12+IndexBits] tag;
    logic [8:0] asid;
    logic [PpnBits-1:0] root;
    logic pbmte, sbe;
    logic [PpnBits-1:0] ptag;
    rapt_pkg::tlb_flags_t pte;
    logic [1:0] pbmt;
    logic [1:0] level;
  } row_t;
  localparam int RowBits = $bits(row_t);
  logic [RowBits-1:0] row_bits_q[Ways];
  row_t row_q[Ways];
  for (genvar w = 0; w < Ways; w++) begin : g_row_cast
    assign row_q[w] = row_t'(row_bits_q[w]);
  end
  // All rows carry the full-fence generation. Local rows also carry their
  // owner's epoch. Epoch zero is reserved while recycling an ASID.
  logic [GenerationBits-1:0] global_gen;
  logic [GenerationBits-1:0] request_epoch, fence_epoch, read_epoch_q;
  logic clearing, sweeping, sweep_pending;
  logic [IndexBits-1:0] clear_index, port_index;
  if (GenerationBits < 1) begin : g_bad_generation
    $error("L2 TLB requires at least one generation bit");
  end
  logic prefer_d, owner, owner_q, response_q, valid_q;
  rapt_pkg::l2tlb_req_t selected;
  logic [IndexBits-1:0] read_index_q;
  row_t key_q, incoming;
  logic fill_pending, fence_pending, fence_all_asid_q;
  logic [Ways-1:0] hint_q;
  logic [Ways-1:0] live_way, same_key, way_hit, fence_match;
  logic [IndexBits-1:0] index;
  logic canonical, root_encodable, encodable;

  function automatic logic [WayBits-1:0] plru_victim(input logic [2:0] bits);
    if (Ways == 1) return '0;
    else if (Ways == 2) return WayBits'(bits[0]);
    else return WayBits'({bits[0], bits[0] ? bits[2] : bits[1]});
  endfunction

  function automatic logic [PlruBits-1:0] plru_update(input logic [2:0] bits,
                                                      input logic [1:0] accessed_way);
    logic [2:0] next_bits;
    next_bits = bits;
    if (Ways == 2) begin
      next_bits[0] = ~accessed_way[0];
    end else if (Ways == 4) begin
      next_bits[0] = ~accessed_way[1];
      if (accessed_way[1]) next_bits[2] = ~accessed_way[0];
      else next_bits[1] = ~accessed_way[0];
    end
    return PlruBits'(next_bits);
  endfunction

  logic [PlruBits-1:0] plru[Sets];
  logic [WayBits-1:0] fill_way;

  assign owner = req_i[1].valid && (!req_i[0].valid || prefer_d);
  assign selected = req_i[owner];
  assign index = selected.vtag[12+:IndexBits];
  assign canonical = selected.vtag == (XLEN-12)'($signed(selected.vtag[VAddrBits-1:12]));
  assign root_encodable = selected.root == `RAPT_CSR_SATP_PPN_W'(PpnBits'(selected.root));
  assign encodable = canonical && root_encodable
      && selected.ptag == (XLEN-10)'(PpnBits'(selected.ptag));

  // Use the common single-port SRAM contract for both inference and macro
  // mapping. The smallest supported macro depth here is 512; larger tables
  // use 1024/2048-row banks. No payload reset or broadcast read is needed.
  localparam int BankBits = IndexBits < 9 ? 9 : (IndexBits > 11 ? 11 : IndexBits);
  localparam int Banks = Sets > 2048 ? Sets / 2048 : 1;
  localparam int BankSelectBits = Banks > 1 ? $clog2(Banks) : 1;
  localparam int RowWords = (RowBits + 31) / 32;
  localparam int WideWords = BankBits == 9 ? 4 : 2;
  localparam int WideChunks = RowWords / WideWords;
  localparam int TailWords = RowWords % WideWords;
  logic [BankSelectBits-1:0] read_bank;
  wire port_available = !reset && !clearing && !flush && !cancel && !sfence_valid
      && !fence_pending && !fill_pending && !sweeping && !sweep_pending;
  wire accept = port_available && selected.valid;
  wire fill = accept && selected.fill && encodable;
  wire base_fill = fill && selected.level == 0;
  wire direct_write = Ways == 1 && base_fill;
  wire fill_read = fill && !direct_write;
  wire fence_read = !reset && !clearing && !flush && sfence_valid && !sfence_all_vpn;
  wire sweep_read = sweeping && !reset && !clearing && !fence_read;
  wire read_port = sweep_read || fence_read || (accept && !selected.fill) || fill_read;
  wire full_fence = flush || (sfence_valid && sfence_all_vpn && sfence_all_asid);
  wire asid_fence = sfence_valid && sfence_all_vpn && !sfence_all_asid;
  wire wrap = full_fence && (&global_gen);
  wire asid_wrap = !flush && asid_fence && (&fence_epoch);
  wire commit_fill = fill_pending && !reset && !cancel && !flush && !sfence_valid;
  wire write_base = commit_fill && key_q.level == 0;
  wire [8:0] read_asid = fence_read ? sfence_asid : selected.asid;
  assign incoming = '{
          generation: global_gen,
          asid_epoch: request_epoch,
          tag: selected.vtag[VAddrBits-1:12+IndexBits],
          asid: selected.asid,
          root: PpnBits'(selected.root),
          pbmte: selected.pbmte,
          sbe: selected.sbe,
          ptag: PpnBits'(selected.ptag),
          pte: selected.pte,
          pbmt: selected.pbmt,
          level: selected.level
      };

  // Partition initialization over the existing set scrub. Each bank has
  // one indexed write port and no reset on its payload bits.
  localparam int EpochBankDepth = Sets < 512 ? Sets : 512;
  localparam int EpochIndexBits = $clog2(EpochBankDepth);
  localparam int EpochBanks = 512 / EpochBankDepth;
  logic [GenerationBits-1:0] request_bank[EpochBanks], fence_bank[EpochBanks];
  logic [GenerationBits-1:0] row_bank[Ways][EpochBanks], resident_epoch[Ways];
  wire [GenerationBits-1:0] owner_epoch = request_bank[int'(selected.asid) / EpochBankDepth];
  wire restart_epoch = fill && !selected.pte.global_mapping && owner_epoch == 0;
  wire [8:0] epoch_owner = asid_fence ? sfence_asid : selected.asid;
  assign request_epoch = owner_epoch == 0 ? GenerationBits'(1) : owner_epoch;
  assign fence_epoch = fence_bank[int'(sfence_asid) / EpochBankDepth];
  for (genvar b = 0; b < EpochBanks; b++) begin : g_epoch_bank
    logic [GenerationBits-1:0] asid_gen[EpochBankDepth];
    assign request_bank[b] = asid_gen[EpochIndexBits'(selected.asid)];
    assign fence_bank[b] = asid_gen[EpochIndexBits'(sfence_asid)];
    for (genvar w = 0; w < Ways; w++) begin : g_read_owner
      assign row_bank[w][b] = asid_gen[EpochIndexBits'(row_q[w].asid)];
    end
    wire update = int'(epoch_owner) / EpochBankDepth == b
        && (restart_epoch || (!flush && asid_fence && fence_epoch != 0));
    wire [EpochIndexBits-1:0] offset = clearing
        ? EpochIndexBits'(clear_index) : EpochIndexBits'(epoch_owner);
    always_ff @(posedge clock) begin
      if (clearing || update)
        asid_gen[offset] <= clearing || restart_epoch ? GenerationBits'(1) : fence_epoch + 1'b1;
    end
  end

  // A wrapped ASID stays at zero until its first subsequent fill. Sweep all
  // zero-epoch owners before reopening admission. Another wrap restarts the
  // sweep, and an incoming VA fence takes its usual two edges during a sweep.
  always_ff @(posedge clock) begin
    sweep_pending <= sweep_read;
    if (reset || (!clearing && wrap)) begin
      clearing <= 1'b1;
      sweeping <= 1'b0;
      clear_index <= '0;
      global_gen <= GenerationBits'(1);
    end else if (clearing) begin
      if (&clear_index) clearing <= 1'b0;
      clear_index <= clear_index + 1'b1;
    end else begin
      if (full_fence) global_gen <= global_gen + 1'b1;
      if (asid_wrap) begin
        sweeping <= 1'b1;
        clear_index <= '0;
      end else if (sweep_read) begin
        if (&clear_index) sweeping <= 1'b0;
        clear_index <= clear_index + 1'b1;
      end
    end
  end

  always_ff @(posedge clock) begin
    fill_pending <= fill_read;
    fence_pending <= fence_read;
    response_q <= accept && !selected.fill;
    if (reset) prefer_d <= 1'b0;
    else if (accept) prefer_d <= !owner;
    if (read_port) begin
      key_q <= incoming;
      key_q.tag <= fence_read ? sfence_vpn[VAddrBits-13:IndexBits] : incoming.tag;
      key_q.asid <= read_asid;
      read_epoch_q <= fence_read ? fence_epoch : request_epoch;
      read_index_q <= port_index;
      fence_all_asid_q <= sfence_all_asid;
      owner_q <= owner;
      valid_q <= canonical && root_encodable;
    end
  end

  assign port_index = clearing || sweep_read ? clear_index : fence_read ? sfence_vpn[IndexBits-1:0]
      : (fence_pending || fill_pending) ? read_index_q : index;
  if (Banks == 1) begin : g_one_bank
    assign read_bank = '0;
  end else begin : g_many_banks
    always_ff @(posedge clock) begin
      if (read_port) read_bank <= BankSelectBits'(port_index >> BankBits);
    end
  end

  always_comb begin
    fill_way = plru_victim(3'(plru[read_index_q]));
    for (int w = Ways - 1; w >= 0; w--) begin
      if (!live_way[w]) fill_way = WayBits'(w);
    end
    for (int w = 0; w < Ways; w++) begin
      if (same_key[w]) fill_way = WayBits'(w);
    end
  end

  for (genvar way = 0; way < Ways; way++) begin : g_way
    logic [RowWords*32-1:0] bank_rdata[Banks];
    assign resident_epoch[way] = row_bank[way][int'(row_q[way].asid)/EpochBankDepth];
    wire is_global = row_q[way].pte.global_mapping;
    wire class_live = row_q[way].generation == global_gen;
    wire asid_match = row_q[way].asid == key_q.asid;
    wire epoch_match = row_q[way].asid_epoch == read_epoch_q;
    wire context_match = row_q[way].tag == key_q.tag && row_q[way].root == key_q.root
        && row_q[way].pbmte == key_q.pbmte && row_q[way].sbe == key_q.sbe;
    assign live_way[way] = hint_q[way] && class_live
        && (is_global || row_q[way].asid_epoch == resident_epoch[way]);
    assign way_hit[way] = hint_q[way] && class_live && context_match
        && (is_global || (asid_match && epoch_match));
    assign same_key[way] = way_hit[way] && is_global == key_q.pte.global_mapping;
    assign fence_match[way] = row_q[way].tag == key_q.tag
        && (fence_all_asid_q || (!is_global && asid_match));
    wire install = direct_write || (write_base && fill_way == WayBits'(way));
    wire remove_row = (fence_pending && fence_match[way])
        || (commit_fill && key_q.level != 0 && same_key[way])
        || (sweep_pending && !is_global && resident_epoch[way] == 0);
    // Retire clears in the validity RAM so the single payload port can read
    // the next set on the same edge, including for back-to-back VA fences.
    wire row_wen = install;
    wire way_port_en = read_port || row_wen;
    wire [RowWords*32-1:0] write_bits = install
        ? (RowWords*32)'(direct_write ? incoming : key_q) : '0;
    logic way_valid_hint[Sets];
    wire [IndexBits-1:0] hint_index = clearing ? clear_index
        : direct_write ? index : read_index_q;
    always_ff @(posedge clock) begin
      if (clearing || install || remove_row) way_valid_hint[hint_index] <= install;
      if (read_port) hint_q[way] <= way_valid_hint[port_index];
    end
    assign row_bits_q[way] = bank_rdata[read_bank][RowBits-1:0];
    for (genvar bank = 0; bank < Banks; bank++) begin : g_payload_bank
      wire bank_en = !reset && way_port_en
          && (Banks == 1 || BankSelectBits'(port_index >> BankBits) == BankSelectBits'(bank));
      // Use available 512x128 and 1024/2048x64 shapes for complete words,
      // then 32-bit macros for the tail. This avoids padding to a wide word.
      for (genvar chunk = 0; chunk < WideChunks; chunk++) begin : g_wide
        localparam int Width = WideWords * 32;
        rapt_sram_1rw #(
            .ADDR_WIDTH(BankBits),
            .DATA_WIDTH(Width)
        ) u_rows (
            .sram_ctrl_i(sram_ctrl_i),
            .clock(clock),
            .en(bank_en),
            .wen(row_wen),
            .addr(BankBits'(port_index)),
            .rdata(bank_rdata[bank][chunk*Width+:Width]),
            .wdata(write_bits[chunk*Width+:Width]),
            .bwe({(Width / 8) {1'b1}})
        );
      end
      for (genvar word_idx = 0; word_idx < TailWords; word_idx++) begin : g_tail
        localparam int Word = WideChunks * WideWords + word_idx;
        rapt_sram_1rw #(
            .ADDR_WIDTH(BankBits),
            .DATA_WIDTH(32)
        ) u_rows (
            .sram_ctrl_i(sram_ctrl_i),
            .clock(clock),
            .en(bank_en),
            .wen(row_wen),
            .addr(BankBits'(port_index)),
            .rdata(bank_rdata[bank][Word*32+:32]),
            .wdata(write_bits[Word*32+:32]),
            .bwe(4'b1111)
        );
      end
    end
  end

  function automatic logic superpage_vpn_match(
      input logic [26:0] entry_vpn, input logic [26:0] query_vpn, input logic [1:0] entry_level);
    if (XLEN == 64) begin
      case (entry_level)
        2'd3: return entry_vpn[26:4] == query_vpn[26:4];
        2'd2: return entry_vpn[26:18] == query_vpn[26:18];
        2'd1: return entry_vpn[26:9] == query_vpn[26:9];
        default: return entry_vpn == query_vpn;
      endcase
    end else begin
      return entry_level == 2'd1
          ? (entry_vpn[19:10] == query_vpn[19:10])
          : (entry_vpn[19:0] == query_vpn[19:0]);
    end
  endfunction

  function automatic logic [PpnBits-1:0] superpage_ptag(input logic [PpnBits-1:0] base_ptag,
                                                        input logic [17:0] query_vpn_low,
                                                        input logic [1:0] entry_level);
    if (XLEN == 64) begin
      case (entry_level)
        2'd3: return {base_ptag[PpnBits-1:4], query_vpn_low[3:0]};
        2'd2: return {base_ptag[PpnBits-1:18], query_vpn_low[17:0]};
        2'd1: return {base_ptag[PpnBits-1:9], query_vpn_low[8:0]};
        default: return base_ptag;
      endcase
    end else begin
      return entry_level == 2'd1 ? {base_ptag[PpnBits-1:10], query_vpn_low[9:0]} : base_ptag;
    end
  endfunction

  logic cam_hit_q;
  row_t cam_row_q;
  if (1'b1) begin : g_superpage_cam
    localparam int Fragments = 16;
    logic [Fragments-1:0] valid, match_vec, duplicates, clear_mask;
    logic [VAddrBits-1:12] vpn[Fragments];
    row_t rows[Fragments], result;
    logic [3:0] rr, slot, slot_q;
    logic [Fragments-1:0] duplicates_q;
    wire [26:0] query_vpn = 27'(selected.vtag[VAddrBits-1:12]);
    for (genvar i = 0; i < Fragments; i++) begin : g_fragment
      wire global_mapping = rows[i].pte.global_mapping;
      wire ctx_match = valid[i]
          && rows[i].root == incoming.root && rows[i].pbmte == selected.pbmte
          && rows[i].sbe == selected.sbe && (global_mapping || rows[i].asid == selected.asid);
      wire vpn_hit = superpage_vpn_match(27'(vpn[i]), query_vpn, rows[i].level);
      wire fill_overlap = superpage_vpn_match(27'(vpn[i]), query_vpn, selected.level);
      assign match_vec[i] = ctx_match && vpn_hit;
      assign duplicates[i] = ctx_match && (vpn_hit || fill_overlap)
          && global_mapping == selected.pte.global_mapping;
      assign clear_mask[i] = rapt_pkg::tlb_sfence_match(
          27'(vpn[i]), rows[i].level, rows[i].asid, global_mapping, sfence_vpn, sfence_asid,
          sfence_all_vpn, sfence_all_asid, XLEN == 64
      );
    end
    always_comb begin
      result = '0;
      slot = rr;
      for (int i = Fragments - 1; i >= 0; i--) begin
        if (match_vec[i]) begin
          result = rows[i];
          result.ptag = superpage_ptag(rows[i].ptag, query_vpn[17:0], rows[i].level);
        end
        if (!valid[i]) slot = 4'(i);
      end
      for (int i = 0; i < Fragments; i++) begin
        if (duplicates[i]) slot = 4'(i);
      end
    end
    always_ff @(posedge clock) begin
      if (fill_read) begin
        slot_q <= slot;
        duplicates_q <= duplicates;
      end
      if (accept && !selected.fill) begin
        cam_hit_q <= |match_vec;
        cam_row_q <= result;
      end
      if (reset || clearing || flush || wrap) begin
        rr <= '0;
        valid <= '0;
      end else if (sfence_valid) valid <= valid & ~clear_mask;
      else if (direct_write) valid <= valid & ~duplicates;
      else if (commit_fill) begin
        valid <= valid & ~duplicates_q;
        if (key_q.level != 0) begin
          valid[slot_q] <= 1'b1;
          vpn[slot_q] <= {key_q.tag, read_index_q};
          rows[slot_q] <= key_q;
          if (!(|duplicates_q)) rr <= slot_q + 1'b1;
        end
      end
    end
  end

  wire cam_live = cam_hit_q && cam_row_q.generation == global_gen
      && (cam_row_q.pte.global_mapping || cam_row_q.asid_epoch == read_epoch_q);
  row_t hit_row;
  logic [WayBits-1:0] hit_way;
  always_comb begin
    hit_way = '0;
    for (int w = 0; w < Ways; w++) begin
      if (way_hit[w]) hit_way = WayBits'(w);
    end
    hit_row = cam_live ? cam_row_q : row_q[hit_way];
    ready_o = '0;
    if (port_available) ready_o[owner] = 1'b1;
    for (int p = 0; p < 2; p++) begin
      rsp_o[p] = '0;
      rsp_o[p].valid = response_q && owner_q == 1'(p) && port_available;
      rsp_o[p].hit = valid_q && (cam_live || (|way_hit));
      rsp_o[p].ptag = (XLEN-10)'(hit_row.ptag);
      rsp_o[p].pte = hit_row.pte;
      rsp_o[p].pbmt = hit_row.pbmt;
      rsp_o[p].level = hit_row.level;
    end
  end
  if (Ways > 1) begin : g_plru
    wire touch = response_q && valid_q && (|way_hit) && port_available;
    wire [IndexBits-1:0] update_index = clearing ? clear_index : read_index_q;
    wire [WayBits-1:0] update_way = write_base ? fill_way : hit_way;
    always_ff @(posedge clock) begin
      if (clearing || write_base || touch)
        plru[update_index] <= clearing ? '0 : plru_update(3'(plru[read_index_q]), 2'(update_way));
    end
  end else begin : g_no_plru
    for (genvar s = 0; s < Sets; s++) begin : g_plru_zero
      assign plru[s] = '0;
    end
  end
`ifdef RAPT_SVA_ACTIVE
  wire asid_only = asid_fence && !flush && !clearing && !wrap;
`endif
  `RAPT_SVA_NEXT(clock, reset, L2TLB_ASID_KEEPS_SHARED_EPOCHS, asid_only, $stable(global_gen))
  `RAPT_SVA_IMPLY(clock, reset, L2TLB_CLEARING_BLOCKS_REQUESTS, clearing, ready_o == 0)
endmodule
