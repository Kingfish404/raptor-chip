// L2 Cache Block Operation (CBO) controller.
// Tracks pending invalidation sets (grouped XOR bitmaps for BOOM, flat bitmap
// + balanced priority tree for legacy) and drives the BOOM CBO scan/probe/
// writeback/clear FSM.
`include "rapt.svh"
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
module rapt_l2_cbo_ctrl #(
    parameter int XLEN = 64,
    parameter int DataW = XLEN,
    parameter int L2_LEN = 10,
    parameter int L2_LINE_LEN = 3,
    parameter int L2_N_WAYS = 8,
    parameter bit BoomBankedStore = 1'b1,
    parameter bit BulkSetClear = 1'b0,
    parameter int WayBits = (L2_N_WAYS <= 1) ? 1 : $clog2(L2_N_WAYS),
    parameter int RelBusW = XLEN + DataW + L2_LINE_LEN + WayBits + 19,
    parameter int CboBusW = 2 * L2_LEN + WayBits + L2_LINE_LEN + 50
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input  logic                     clock,
    input  logic                     reset,
    input  logic                     cbo_inval_i,
    input  logic [XLEN-1:6]          cbo_block_i,
    input  logic                     idle_ready_i,
    input  logic                     dir_scan_ready_i,
    input  logic                     dir_scan_result_valid_i,
    input  logic [L2_N_WAYS*22-1:0]  dir_scan_entries_i,
    input  logic                     dir_clear_ready_i,
    input  logic                     dir_write_ready_i,
    input  logic [RelBusW-1:0]       rel_bus_i,
    input  logic                     probe_ready_i,
    input  logic                     probe_release_fire_i,
    input  logic [1:0]               dir_write_state_i,
    input  logic                     l2_sram_wblock_i,
    input  logic                     m_aw_fire_i,
    input  logic                     m_w_fire_i,
    input  logic                     m_b_fire_i,
    input  logic [1:0]               m_bresp_i,
    output logic [CboBusW-1:0]       cbo_bus_o,
    output logic [(1 << L2_LEN)-1:0] cbo_pending_o,
    output logic [(1 << L2_LEN)-1:0] cbo_mask_o
);
  localparam int LineSize = 1 << L2_LINE_LEN;
  localparam int NSets = 1 << L2_LEN;
  localparam int WordBytes = DataW / 8;
  localparam int OffsetBits = L2_LINE_LEN + $clog2(WordBytes);
  localparam int IndexBits = L2_LEN;
  localparam int IndexLsb = OffsetBits;
  localparam int IndexMsb = OffsetBits + IndexBits - 1;
  localparam int TagLsb = OffsetBits + IndexBits;
  localparam logic [11:0] CboIndexMask = 12'((NSets - 1) << OffsetBits) & 12'hfc0;

  logic [1:0] rel_state_u, rel_dir_state_u;
  logic release_pending_i, rel_hvalid_u, rel_hcomp_u, release_head_has_data_i;
  logic release_dir_dirty_i, rel_nested_u, rel_ncand_u, rel_nretry_u;
  logic rel_lfire_u, rel_wreq_u, rel_wfire_u, release_dir_write_fire_i;
  logic [XLEN-1:0] release_head_addr_i;
  logic [DataW-1:0] rel_hdata_u;
  logic [L2_LINE_LEN-1:0] rel_word_u;
  logic [WayBits-1:0] rel_way_u;
  logic [2:0] rel_nslot_u;
  assign {rel_state_u, release_pending_i, rel_hvalid_u, rel_hcomp_u, release_head_addr_i,
          rel_hdata_u, release_head_has_data_i, rel_word_u, rel_way_u, rel_dir_state_u,
          release_dir_dirty_i, rel_nested_u, rel_nslot_u, rel_ncand_u, rel_nretry_u, rel_lfire_u,
          rel_wreq_u, rel_wfire_u, release_dir_write_fire_i} = rel_bus_i;
  logic cbo_scan_valid_o, cbo_exact_invalidate_o;

  typedef enum logic [3:0] {
    C_IDLE,
    C_SCAN,
    C_SCAN_RESULT,
    C_PICK,
    C_PROBE,
    C_AW,
    C_READ,
    C_W,
    C_B,
    C_CLEAR,
    C_ERROR,
    C_SELECT
  } cbo_state_t;

  // Packed order matches the inclusive directory scan port, way zero in the LSBs.
  typedef struct packed {
    logic dirty;
    logic [1:0] state;
    logic client;
    logic [17:0] tag;
  } cbo_entry_t;

  logic [NSets-1:0] cbo_pending, cbo_mask;
  logic cbo_select_broad;
  logic cbo_pending_any, cbo_request_pending;
  logic [XLEN-1:0] cbo_address;
  logic [IndexBits-1:0] cbo_request_set;
  logic [17:0] cbo_request_tag, cbo_active_tag;
  logic cbo_active_broad, cbo_active_requeue, cbo_match;
  logic cbo_probe_dirty;
  logic cbo_busy, cbo_apply, cbo_candidate;
  logic [IndexBits-1:0] cbo_clear_set;
  cbo_state_t cbo_state;
  logic [IndexBits-1:0] cbo_active_set;
  logic [WayBits-1:0] cbo_way;
  logic [L2_LINE_LEN-1:0] cbo_word;
  cbo_entry_t [L2_N_WAYS-1:0] cbo_entries_q;
  cbo_entry_t cbo_entry;

  assign cbo_address = rapt_pkg::canonical_addr({cbo_block_i, 6'b0});
  assign cbo_request_set = cbo_address[IndexMsb:IndexLsb];
  assign cbo_request_tag = 18'(cbo_address >> TagLsb);

  for (genvar s = 0; s < NSets; s++) begin : g_cbo_set
    assign cbo_mask[s] = cbo_inval_i
        && (BoomBankedStore ? cbo_request_set == IndexBits'(s)
                            : (12'(s << OffsetBits) & CboIndexMask)
                                == ({cbo_block_i[11:6], 6'b0} & CboIndexMask));
  end

  assign cbo_busy = cbo_inval_i || cbo_pending_any;

  if (BoomBankedStore) begin : g_cbo_groups
    // One input can arrive on the same edge that maintenance retires another
    // set. Keep independently writable arrival and service bitmaps. A pending
    // set has seen one more arrival than service, so its two bits differ.
    localparam int GroupBits = IndexBits / 2;
    localparam int MemberBits = IndexBits - GroupBits;
    localparam int Groups = 1 << GroupBits;
    localparam int Members = 1 << MemberBits;
    logic [Members-1:0] arrivals[Groups], services[Groups];
    logic [Groups-1:0] arrivals_valid, services_valid, nonempty;
    logic [GroupBits-1:0] pick_group, pick_group_q;
    wire [GroupBits-1:0] req_group = cbo_request_set[IndexBits-1:MemberBits];
    wire [GroupBits-1:0] active_group = cbo_active_set[IndexBits-1:MemberBits];
    wire [Members-1:0] req_bit = Members'(1) << cbo_request_set[MemberBits-1:0];
    wire [Members-1:0] active_bit = Members'(1) << cbo_active_set[MemberBits-1:0];
    wire [Members-1:0] req_arrivals = arrivals_valid[req_group] ? arrivals[req_group] : '0;
    wire [Members-1:0] req_services = services_valid[req_group] ? services[req_group] : '0;
    wire [Members-1:0] active_services = services_valid[active_group] ? services[active_group] : '0;
    wire [Members-1:0] active_pending =
        (arrivals_valid[active_group] ? arrivals[active_group] : '0) ^ active_services;
    wire [Members-1:0] pick_pending =
        (arrivals_valid[pick_group_q] ? arrivals[pick_group_q] : '0)
        ^ (services_valid[pick_group_q] ? services[pick_group_q] : '0);
    wire enqueue = cbo_inval_i && !cbo_request_pending;
    wire retire = cbo_apply && !cbo_active_requeue
        && !(cbo_inval_i && cbo_request_set == cbo_active_set);
    wire [MemberBits-1:0] req_member = cbo_request_set[MemberBits-1:0];
    assign cbo_request_pending = req_arrivals[req_member] ^ req_services[req_member];
    assign cbo_pending_any = |nonempty;

    // The first arrival owns the tag until retirement. A later arrival
    // reads that tag on A while C_SELECT can read any pending set on B.
    // A new set cannot be selected on the edge that enqueues it.
    `RAPT_SVA_IMPLY(clock, reset, L2_CBO_TAG_PORTS, cbo_state == C_SELECT && enqueue,
                    cbo_request_set != cbo_clear_set)
    logic [17:0] pending_tag, selected_tag;
    logic selected_valid;
    rapt_sram_2rw #(
        .ADDR_WIDTH(IndexBits),
        .DATA_WIDTH(18)
    ) u_pending_tags (
        .sram_ctrl_i,
        .clock,
        .a_en(cbo_inval_i),
        .a_wen(enqueue),
        .a_addr(cbo_request_set),
        .a_wdata(cbo_request_tag),
        .a_rdata(pending_tag),
        .b_en(cbo_state == C_SELECT),
        .b_wen(1'b0),
        .b_addr(cbo_clear_set),
        .b_wdata('0),
        .b_rdata(selected_tag)
    );
    assign cbo_active_tag = selected_valid ? selected_tag : '0;

    // Delay both clear and set of the broad bit by one cycle so there is
    // only one write per arrival. Forward the retiring comparison to SELECT.
    // A simultaneous arrival belongs to the next scan, never the current one.
    logic broad[NSets];
    logic valid_q, first_q, force_broad_q;
    logic [IndexBits-1:0] set_q;
    logic [17:0] tag_q;
    wire broaden = force_broad_q || pending_tag != tag_q;
    wire update = valid_q && (first_q || broaden);
    assign cbo_select_broad = update && set_q == cbo_clear_set ? !first_q : broad[cbo_clear_set];

    always_ff @(posedge clock) begin
      if (reset) begin
        valid_q <= 1'b0;
        selected_valid <= 1'b0;
      end else begin
        if (cbo_state == C_SELECT) selected_valid <= 1'b1;
        if (update) broad[set_q] <= !first_q;
        valid_q <= cbo_inval_i;
        if (cbo_inval_i) begin
          first_q <= !cbo_request_pending;
          set_q <= cbo_request_set;
          tag_q <= cbo_request_tag;
          force_broad_q <= cbo_state == C_SELECT ? cbo_request_set == cbo_clear_set
              : cbo_state != C_IDLE && cbo_request_set == cbo_active_set;
        end
      end
    end

    always_comb begin
      pick_group = '0;
      for (int g = Groups - 1; g >= 0; g--) if (nonempty[g]) pick_group = GroupBits'(g);
      cbo_clear_set = {pick_group_q, {MemberBits{1'b0}}};
      for (int i = Members - 1; i >= 0; i--)
      if (pick_pending[i]) cbo_clear_set[MemberBits-1:0] = MemberBits'(i);
    end

    always_ff @(posedge clock) begin
      if (reset) begin
        nonempty <= '0;
        arrivals_valid <= '0;
        services_valid <= '0;
      end else begin
        if (cbo_candidate) pick_group_q <= pick_group;
        if (retire) begin
          services[active_group] <= active_services ^ active_bit;
          services_valid[active_group] <= 1'b1;
          if ((active_pending & ~active_bit) == '0) nonempty[active_group] <= 1'b0;
        end
        if (enqueue) begin
          arrivals[req_group] <= req_arrivals ^ req_bit;
          arrivals_valid[req_group] <= 1'b1;
          nonempty[req_group] <= 1'b1;
        end
      end
    end

`ifndef SYNTHESIS
    // Expanded bitmap for the simulator's CBO progress monitor.
    for (genvar g = 0; g < Groups; g++) begin : g_observe
      assign cbo_pending[g*Members+:Members] =
          (arrivals_valid[g] ? arrivals[g] : '0) ^ (services_valid[g] ? services[g] : '0);
    end
`else
    assign cbo_pending = '0;
`endif
  end else begin : g_legacy_cbo
    assign cbo_pending_any = |cbo_pending;
    assign cbo_request_pending = 1'b0;
    assign cbo_select_broad = 1'b0;
    assign cbo_active_tag = '0;

    always_ff @(posedge clock) begin
      if (reset) cbo_pending <= '0;
      else if (BulkSetClear) cbo_pending <= cbo_apply ? '0 : cbo_pending | cbo_mask;
      else begin
        cbo_pending <= cbo_pending | cbo_mask;
        if (cbo_apply) cbo_pending[cbo_clear_set] <= 1'b0;
      end
    end

    // A balanced tree bounds CBO clear selection to log2(NSets) levels.
    logic [  2*NSets-1:1] cbo_tree_has;
    logic [IndexBits-1:0] cbo_tree_idx [2*NSets];
    for (genvar leaf = 0; leaf < NSets; leaf++) begin : g_cbo_leaf
      assign cbo_tree_has[NSets+leaf] = cbo_pending[leaf] || cbo_mask[leaf];
      assign cbo_tree_idx[NSets+leaf] = IndexBits'(leaf);
    end
    for (genvar node = 1; node < NSets; node++) begin : g_cbo_node
      assign cbo_tree_has[node] = cbo_tree_has[2*node] || cbo_tree_has[2*node+1];
      assign cbo_tree_idx[node] = cbo_tree_has[2*node] ? cbo_tree_idx[2*node]
                                                       : cbo_tree_idx[2*node+1];
    end
    assign cbo_clear_set = cbo_tree_idx[1];
  end

  assign cbo_entry = cbo_entries_q[cbo_way];
  assign cbo_scan_valid_o = BoomBankedStore && cbo_state == C_SCAN;
  assign cbo_exact_invalidate_o = BoomBankedStore && cbo_state == C_CLEAR
      && !cbo_active_broad && cbo_match;

  assign cbo_candidate = (BoomBankedStore ? cbo_pending_any : cbo_busy)
      && cbo_state == C_IDLE && idle_ready_i;
  assign cbo_apply = BoomBankedStore
      ? cbo_state == C_CLEAR && (cbo_active_broad ? dir_clear_ready_i
                                                  : !cbo_match || dir_write_ready_i)
      : cbo_candidate && dir_clear_ready_i;

  always_ff @(posedge clock) begin
    if (reset) begin
      cbo_state <= C_IDLE;
      cbo_active_set <= '0;
      cbo_active_broad <= 1'b0;
      cbo_active_requeue <= 1'b0;
      cbo_match <= 1'b0;
      cbo_probe_dirty <= 1'b0;
      cbo_way <= '0;
      cbo_word <= '0;
      cbo_entries_q <= '0;
    end else if (BoomBankedStore) begin
      // A request arriving during selection or the scan requires another pass.
      if (cbo_inval_i && cbo_state != C_IDLE && cbo_state != C_SELECT
          && cbo_request_set == cbo_active_set)
        cbo_active_requeue <= 1'b1;
      if (cbo_apply) cbo_active_requeue <= 1'b0;
      unique case (cbo_state)
        C_IDLE: if (cbo_candidate) cbo_state <= C_SELECT;
        C_SELECT: begin
          cbo_active_set   <= cbo_clear_set;
          cbo_active_broad <= cbo_select_broad;
          if (cbo_inval_i && cbo_request_set == cbo_clear_set) cbo_active_requeue <= 1'b1;
          cbo_match <= 1'b0;
          cbo_state <= C_SCAN;
        end
        C_SCAN: if (dir_scan_ready_i) cbo_state <= C_SCAN_RESULT;
        C_SCAN_RESULT:
        if (dir_scan_result_valid_i) begin
          cbo_entries_q <= dir_scan_entries_i;
          cbo_way <= '0;
          cbo_state <= C_PICK;
        end
        C_PICK: begin
          if (cbo_entry.state != 0
              && (cbo_active_broad || cbo_entry.tag == cbo_active_tag)) begin
            if (!cbo_active_broad) cbo_match <= 1'b1;
            if (cbo_entry.client) begin
              cbo_probe_dirty <= 1'b0;
              cbo_state <= C_PROBE;
            end else if (cbo_entry.dirty) begin
              cbo_word  <= '0;
              cbo_state <= C_AW;
            end else if (!cbo_active_broad || cbo_way == WayBits'(L2_N_WAYS - 1))
              cbo_state <= C_CLEAR;
            else cbo_way <= cbo_way + 1'b1;
          end else if (cbo_way == WayBits'(L2_N_WAYS - 1)) cbo_state <= C_CLEAR;
          else cbo_way <= cbo_way + 1'b1;
        end
        C_PROBE:
        if (!release_pending_i && (!cbo_entry.client || probe_ready_i)) begin
          if (cbo_entry.dirty || cbo_probe_dirty || probe_release_fire_i) begin
            cbo_word  <= '0;
            cbo_state <= C_AW;
          end else if (!cbo_active_broad || cbo_way == WayBits'(L2_N_WAYS - 1))
            cbo_state <= C_CLEAR;
          else begin
            cbo_way   <= cbo_way + 1'b1;
            cbo_state <= C_PICK;
          end
        end
        C_AW: if (m_aw_fire_i) cbo_state <= C_READ;
        C_READ: if (!l2_sram_wblock_i) cbo_state <= C_W;
        C_W:
        if (m_w_fire_i) begin
          if (cbo_word == L2_LINE_LEN'(LineSize - 1)) cbo_state <= C_B;
          else begin
            cbo_word  <= cbo_word + 1'b1;
            cbo_state <= C_READ;
          end
        end
        C_B:
        if (m_b_fire_i) begin
          if (m_bresp_i != 2'b00) cbo_state <= C_ERROR;
          else if (!cbo_active_broad || cbo_way == WayBits'(L2_N_WAYS - 1)) cbo_state <= C_CLEAR;
          else begin
            cbo_way   <= cbo_way + 1'b1;
            cbo_state <= C_PICK;
          end
        end
        C_CLEAR: if (cbo_apply) cbo_state <= C_IDLE;
        C_ERROR: cbo_state <= C_ERROR;
        default: cbo_state <= C_IDLE;
      endcase
      if (probe_release_fire_i && cbo_state == C_PROBE) cbo_probe_dirty <= 1'b1;
      // A C Release may update any resident way while the control request
      // waits for Probe. Refresh the saved scan, including later ways of a
      // broad CBO, so released dirty data is written back before clearing.
      if (cbo_state == C_PROBE && release_dir_write_fire_i
          && release_head_addr_i[IndexMsb:IndexLsb] == cbo_active_set) begin
        for (int way = 0; way < L2_N_WAYS; way++) begin
          if (cbo_entries_q[way].state != 2'b00
              && cbo_entries_q[way].tag
                 == 18'(rapt_pkg::canonical_addr(
                  release_head_addr_i
              ) >> TagLsb)) begin
            cbo_entries_q[way].dirty <= release_dir_dirty_i || release_head_has_data_i;
            cbo_entries_q[way].client <= 1'b0;
            cbo_entries_q[way].state <= dir_write_state_i;
          end
        end
      end
    end
  end

  assign cbo_bus_o = {
    cbo_state, cbo_busy, cbo_candidate, cbo_apply, cbo_scan_valid_o, cbo_exact_invalidate_o,
    cbo_active_set, cbo_active_tag, cbo_active_broad, cbo_clear_set, cbo_way, cbo_word, cbo_entry
  };
  assign cbo_pending_o = cbo_pending;
  assign cbo_mask_o = cbo_mask;
endmodule
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
