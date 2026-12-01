// Inclusive L2 directory geometry and one-port access contract.
// Data is stored as one synchronous SRAM per way; a reset wipe clears one
// set in all ways per cycle before requests become ready.
module rapt_l2_directory #(
    parameter int SetBits = 10,
    parameter int Ways = 8,
    parameter int TagBits = 18,
    parameter int ClientBits = 1,
    parameter int WayBits = (Ways <= 1) ? 1 : $clog2(Ways),
    parameter int EntryBits = TagBits + ClientBits + 3
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    input logic reset,
    output logic ready,
    input logic read_valid,
    output logic read_ready,
    input logic [SetBits-1:0] read_set,
    input logic [TagBits-1:0] read_tag,
    output logic result_valid,
    output logic result_hit,
    output logic [WayBits-1:0] result_way,
    output logic [TagBits-1:0] result_tag,
    output logic [ClientBits-1:0] result_clients,
    output logic [1:0] result_state,
    output logic result_dirty,
    input logic scan_valid,
    output logic scan_ready,
    input logic [SetBits-1:0] scan_set,
    output logic scan_result_valid,
    output logic [Ways*EntryBits-1:0] scan_entries,
    input logic clear_valid,
    output logic clear_ready,
    input logic [SetBits-1:0] clear_set,
    input logic write_valid,
    output logic write_ready,
    input logic [SetBits-1:0] write_set,
    input logic [WayBits-1:0] write_way,
    input logic [TagBits-1:0] write_tag,
    input logic [ClientBits-1:0] write_clients,
    input logic [1:0] write_state,
    input logic write_dirty
);
  localparam logic [1:0] Invalid = 2'b00;
  localparam int NSets = 1 << SetBits;
  localparam bit UsePlru = (Ways == 2) || (Ways == 4) || (Ways == 8);
  localparam int PlruBits = UsePlru ? (Ways - 1) : 1;

  if (SetBits < 1 || Ways < 1 || Ways > 1024 || (Ways & (Ways - 1)) != 0
      || TagBits < 1 || ClientBits < 1) begin : g_invalid_geometry
    $error("invalid L2 directory geometry");
  end

  logic [SetBits:0] wipe_count;
  logic [SetBits-1:0] wipe_set;
  logic read_fire, scan_fire, clear_fire, write_fire, write_drain;
  logic write_queued;
  logic [SetBits-1:0] queued_set;
  logic [WayBits-1:0] queued_way;
  logic [EntryBits-1:0] queued_entry;
  logic bypass_valid_q;
  logic [WayBits-1:0] bypass_way_q;
  logic [EntryBits-1:0] bypass_entry_q;
  logic scan_bypass_valid_q;
  logic [WayBits-1:0] scan_bypass_way_q;
  logic [EntryBits-1:0] scan_bypass_entry_q;
  logic [SetBits-1:0] read_set_q;
  logic [TagBits-1:0] read_tag_q;
  logic [WayBits-1:0] victim_way_q;
  logic [WayBits-1:0] plru_victim_way;
  logic [WayBits-1:0] first_invalid_way;
  logic [EntryBits-1:0] way_data[Ways];
  logic [EntryBits-1:0] eff_way_data[Ways];
  logic [Ways-1:0] way_valid;
  logic [Ways-1:0] way_hit;
  logic [EntryBits-1:0] selected_entry;

  assign ready = wipe_count[SetBits];
  assign wipe_set = wipe_count[SetBits-1:0];
  // Maintenance clears all ways in one SRAM cycle, as the reset wipe does.
  // Give them priority over new lookups, but first drain any queued write so
  // an older install cannot reappear after its set has been invalidated.
  assign read_ready = ready && !clear_valid && !scan_valid;
  assign scan_ready = ready && !clear_valid;
  assign clear_ready = ready && !write_queued;
  // BOOM's directory places one write in a non-flowing queue. A read may
  // proceed while the queued write waits for the one-port SRAM.
  assign write_ready = ready && !write_queued && !clear_valid;
  assign read_fire = read_valid && read_ready;
  assign scan_fire = scan_valid && scan_ready;
  assign clear_fire = clear_valid && clear_ready;
  assign write_fire = write_valid && write_ready;
  assign write_drain = ready && write_queued && !read_fire && !scan_fire;

  if (UsePlru) begin : g_plru
    // One synchronous read and one write each cycle. Forward a simultaneous
    // same-set update explicitly so replacement is independent of RAM collision mode.
    logic [PlruBits-1:0] plru_mem[NSets];
    logic [PlruBits-1:0] plru_raw_q;
    logic plru_fwd_valid_q;
    logic [PlruBits-1:0] plru_fwd_bits_q;
    logic plru_cache_valid_q;
    logic [PlruBits-1:0] plru_cache_bits_q;
    logic [PlruBits-1:0] plru_cur_bits;
    logic [PlruBits-1:0] plru_base_bits;
    logic [PlruBits-1:0] plru_next_bits;
    logic [WayBits-1:0] plru_touch_way;
    logic plru_upd_write;
    logic plru_wen;
    logic [SetBits-1:0] plru_waddr;
    logic [PlruBits-1:0] plru_wdata;

`ifdef FORMAL_L2_FAST_WIPE
    initial begin
      for (int idx = 0; idx < NSets; idx++) plru_mem[idx] = '0;
    end
`endif

    assign victim_way_q = '0;
    assign plru_cur_bits = plru_fwd_valid_q ? plru_fwd_bits_q : plru_raw_q;
    assign plru_upd_write = !result_valid && write_fire && (write_state != Invalid)
        && plru_cache_valid_q && (write_set == read_set_q);
    assign plru_base_bits = result_valid ? plru_cur_bits : plru_cache_bits_q;
    assign plru_touch_way = result_valid ? result_way : write_way;
    assign plru_wen = !ready || clear_fire || result_valid || plru_upd_write;
    assign plru_waddr = !ready ? wipe_set : clear_fire ? clear_set : read_set_q;
    assign plru_wdata = (!ready || clear_fire) ? '0 : plru_next_bits;

    if (Ways == 8) begin : g_plru_8
      always_comb begin
        logic v2, v1, v0;
        v2 = plru_cur_bits[0];
        v1 = v2 ? plru_cur_bits[2] : plru_cur_bits[1];
        case ({
          v2, v1
        })
          2'b00:   v0 = plru_cur_bits[3];
          2'b01:   v0 = plru_cur_bits[4];
          2'b10:   v0 = plru_cur_bits[5];
          default: v0 = plru_cur_bits[6];
        endcase
        plru_victim_way = {v2, v1, v0};

        plru_next_bits = plru_base_bits;
        plru_next_bits[0] = ~plru_touch_way[2];
        if (!plru_touch_way[2]) plru_next_bits[1] = ~plru_touch_way[1];
        else plru_next_bits[2] = ~plru_touch_way[1];
        case (plru_touch_way[2:1])
          2'b00:   plru_next_bits[3] = ~plru_touch_way[0];
          2'b01:   plru_next_bits[4] = ~plru_touch_way[0];
          2'b10:   plru_next_bits[5] = ~plru_touch_way[0];
          default: plru_next_bits[6] = ~plru_touch_way[0];
        endcase
      end
    end else if (Ways == 4) begin : g_plru_4
      always_comb begin
        logic v1, v0;
        v1 = plru_cur_bits[0];
        v0 = v1 ? plru_cur_bits[2] : plru_cur_bits[1];
        plru_victim_way = {v1, v0};

        plru_next_bits = plru_base_bits;
        plru_next_bits[0] = ~plru_touch_way[1];
        if (!plru_touch_way[1]) plru_next_bits[1] = ~plru_touch_way[0];
        else plru_next_bits[2] = ~plru_touch_way[0];
      end
    end else begin : g_plru_2
      always_comb begin
        plru_victim_way = plru_cur_bits[0];
        plru_next_bits[0] = ~plru_touch_way[0];
      end
    end

    always_ff @(posedge clock) begin
      if (plru_wen) plru_mem[plru_waddr] <= plru_wdata;
      if (read_fire) plru_raw_q <= plru_mem[read_set];
    end

    always_ff @(posedge clock) begin
      if (reset) begin
        plru_fwd_valid_q <= 1'b0;
        plru_fwd_bits_q <= '0;
        plru_cache_valid_q <= 1'b0;
        plru_cache_bits_q <= '0;
      end else begin
        if (read_fire) begin
          plru_fwd_valid_q <= plru_wen && (plru_waddr == read_set);
          plru_fwd_bits_q  <= plru_wdata;
        end else begin
          plru_fwd_valid_q <= 1'b0;
        end
        if (!ready || (clear_fire && clear_set == read_set_q)) begin
          plru_cache_valid_q <= 1'b0;
        end else if (read_fire) begin
          plru_cache_valid_q <= 1'b0;
        end else if (result_valid) begin
          plru_cache_valid_q <= 1'b1;
          plru_cache_bits_q  <= plru_next_bits;
        end else if (plru_upd_write) begin
          plru_cache_bits_q <= plru_next_bits;
        end
      end
    end
  end else begin : g_lfsr
    logic [15:0] victim_lfsr;
    logic [15:0] next_victim_lfsr;
    assign plru_victim_way = '0;
    assign next_victim_lfsr = {
      victim_lfsr[14:0], victim_lfsr[15] ^ victim_lfsr[13] ^ victim_lfsr[12] ^ victim_lfsr[10]
    };
    always_ff @(posedge clock) begin
      if (reset) begin
        victim_lfsr  <= 16'h0001;
        victim_way_q <= '0;
      end else if (read_fire) begin
        victim_lfsr  <= next_victim_lfsr;
        victim_way_q <= Ways == 1 ? '0 : WayBits'(next_victim_lfsr[9:0] >> (10 - WayBits));
      end
    end
  end

  for (genvar way = 0; way < Ways; way++) begin : g_way
    logic write_this_way;
    assign write_this_way = write_drain && queued_way == WayBits'(way);
    rapt_sram_1rw #(
        .ADDR_WIDTH(SetBits),
        .DATA_WIDTH(EntryBits),
        .INST_ID(400 + way),
        .USE_BWE(0)
    ) u_directory (
        .sram_ctrl_i(sram_ctrl_i),
        .clock,
        .en(!ready || clear_fire || read_fire || scan_fire || write_this_way),
        .wen(!ready || clear_fire || write_this_way),
        .addr(!ready ? wipe_set
              : clear_fire ? clear_set
              : read_fire ? read_set : scan_fire ? scan_set : queued_set),
        .rdata(way_data[way]),
        .wdata((!ready || clear_fire) ? '0 : queued_entry),
        .bwe('1)
    );
    assign eff_way_data[way] = (bypass_valid_q && bypass_way_q == WayBits'(way))
        ? bypass_entry_q : way_data[way];
    assign way_valid[way] = eff_way_data[way][TagBits+ClientBits+1:TagBits+ClientBits] != Invalid;
    assign way_hit[way] = way_valid[way] && (eff_way_data[way][TagBits-1:0] == read_tag_q);
    assign scan_entries[way*EntryBits+:EntryBits] =
        scan_bypass_valid_q && scan_bypass_way_q == WayBits'(way)
          ? scan_bypass_entry_q : way_data[way];
  end

  always_ff @(posedge clock) begin
    if (reset) begin
`ifdef FORMAL_L2_FAST_WIPE
      wipe_count <= {1'b1, {SetBits{1'b0}}};
`else
      wipe_count <= '0;
`endif
      result_valid <= 1'b0;
      scan_result_valid <= 1'b0;
      read_set_q <= '0;
      read_tag_q <= '0;
      write_queued <= 1'b0;
      queued_set <= '0;
      queued_way <= '0;
      queued_entry <= '0;
      bypass_valid_q <= 1'b0;
      bypass_way_q <= '0;
      bypass_entry_q <= '0;
      scan_bypass_valid_q <= 1'b0;
      scan_bypass_way_q <= '0;
      scan_bypass_entry_q <= '0;
    end else begin
      if (!ready) wipe_count <= wipe_count + 1'b1;
      result_valid <= read_fire;
      scan_result_valid <= scan_fire;
      if (write_drain) write_queued <= 1'b0;
      if (write_fire) begin
        write_queued <= 1'b1;
        queued_set <= write_set;
        queued_way <= write_way;
        queued_entry <= {write_dirty, write_state, write_clients, write_tag};
      end
      if (read_fire) begin
        read_set_q <= read_set;
        read_tag_q <= read_tag;
        // A read sees a write accepted on the same edge as well as a write
        // already waiting in the one-entry queue. Only one can exist.
        bypass_valid_q <= (write_queued && queued_set == read_set)
                          || (write_fire && write_set == read_set);
        bypass_way_q <= write_queued ? queued_way : write_way;
        bypass_entry_q <= write_queued ? queued_entry
                                      : {write_dirty, write_state, write_clients, write_tag};
      end else begin
        bypass_valid_q <= 1'b0;
      end
      if (scan_fire) begin
        scan_bypass_valid_q <= (write_queued && queued_set == scan_set)
                               || (write_fire && write_set == scan_set);
        scan_bypass_way_q <= write_queued ? queued_way : write_way;
        scan_bypass_entry_q <= write_queued ? queued_entry
                                           : {write_dirty, write_state, write_clients, write_tag};
      end else scan_bypass_valid_q <= 1'b0;
    end
  end

  always_comb begin
    automatic logic [WayBits-1:0] base_victim_way;
    // Visit invalid ways in descending order so the lowest invalid way wins.
    // When full, prefer clean ways without L1 clients so misses can allocate
    // into non-blocking MSHRs without back-invalidating hot L1 lines.
    first_invalid_way = '0;
    for (int way = Ways - 1; way >= 0; way--) begin
      if (!way_valid[way]) first_invalid_way = WayBits'(way);
    end
    result_hit = |way_hit;
    base_victim_way = UsePlru ? plru_victim_way : victim_way_q;
    result_way = base_victim_way;
    for (int offset = Ways - 1; offset >= 0; offset--) begin
      automatic logic [WayBits-1:0] cand = Ways == 1 ? '0 : base_victim_way + WayBits'(offset);
      if (eff_way_data[cand][TagBits+:ClientBits] == '0) result_way = cand;
    end
    for (int offset = Ways - 1; offset >= 0; offset--) begin
      automatic logic [WayBits-1:0] cand = Ways == 1 ? '0 : base_victim_way + WayBits'(offset);
      if (eff_way_data[cand][TagBits+:ClientBits] == '0 && !eff_way_data[cand][EntryBits-1])
        result_way = cand;
    end
    if (!(&way_valid)) result_way = first_invalid_way;
    if (bypass_valid_q && bypass_entry_q[TagBits-1:0] == read_tag_q) begin
      // Even an INVALID write keeps its way as the replacement target.
      // BOOM's scheduler then reuses the way it just invalidated.
      result_way = bypass_way_q;
    end
    for (int way = 0; way < Ways; way++) begin
      if (way_hit[way]) begin
        result_way = WayBits'(way);
      end
    end
    selected_entry = eff_way_data[result_way];
    {result_dirty, result_state, result_clients, result_tag} = selected_entry;
  end
endmodule
