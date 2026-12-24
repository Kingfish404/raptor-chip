`include "rapt.svh"

// L1I combinational fetch window, per-column way selection, 1-beat refill
// bypass, compressed length classification, SRAM readiness, and lookahead
// word extraction (n1..n4).
module rapt_l1i_window #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter int L1I_LEN = `RAPT_L1I_LEN,
    parameter int L1I_LINE_LEN = `RAPT_L1I_LINE_LEN,
    parameter int unsigned L1I_LINE_SIZE = 2 ** L1I_LINE_LEN,
    parameter unsigned L1I_N_WAYS = `RAPT_L1I_N_WAYS,
    parameter unsigned L1iWayW = L1I_N_WAYS > 1 ? $clog2(L1I_N_WAYS) : 1,
    parameter int InstallW = 64
) (
    /* verilator lint_off UNUSEDSIGNAL */
    input logic clock,
    input logic reset,

    input logic [XLEN-1:0] fetch_pc,
    input logic [XLEN-1:0] pc_ifu,
    input logic [XLEN-1:0] pc_ifu_next,
    input logic [XLEN-1:0] pc_ifu_next4,
    input logic [L1I_LEN-1:0] addr_idx,
    input logic [L1I_LEN-1:0] addr_idx_next,
    input logic [L1I_LEN-1:0] addr_idx_next4,
    input logic [L1I_LINE_LEN-1:0] addr_offset,
    input logic [L1I_LINE_LEN-1:0] addr_offset_next,
    input logic quad_end,
    input logic mmu_en,
    input logic addr_valid_r,
    input logic hit,
    input logic hit_next,
    input logic [L1iWayW-1:0] hit_way_sel,
    input logic [L1iWayW-1:0] hit_next_way_sel,
    input logic [L1I_N_WAYS-1:0] way_tag_match,
    input logic [L1I_N_WAYS-1:0] demand_match_next4,
    input logic [L1I_LINE_SIZE-1:0] valid_curr[L1I_N_WAYS],
    input logic [L1I_LINE_SIZE-1:0] valid_next4[L1I_N_WAYS],

    input logic [31:0] data_bank_rdata[L1I_N_WAYS][L1I_LINE_SIZE],
    input logic [L1I_LEN-1:0] data_bank_raddr_d1[L1I_N_WAYS][L1I_LINE_SIZE],
    input logic data_bank_rvalid_d1[L1I_N_WAYS][L1I_LINE_SIZE],

    input logic bypass_allow,
    input logic l1i_fill_en,
    input logic install_pair_q,
    input logic [PADDR_BITS-1:2] install_addr_q,
    input logic [InstallW-1:0] install_data_q,
    input logic prev_install_valid_q,
    input logic prev_install_pair_q,
    input logic [PADDR_BITS-1:2] prev_install_addr_q,
    input logic [InstallW-1:0] prev_install_data_q,
    input logic slow_active,
    input logic slow_select,
`ifdef RAPT_FETCH_LOOKAHEAD
    input logic pmp_n1_fetch_fault,
    input logic pmp_n2_fetch_fault,
`ifdef RAPT_FETCH_WIDE
    input logic pmp_n3_fetch_fault,
    input logic pmp_n4_fetch_fault,
`endif
`endif
    /* verilator lint_on UNUSEDSIGNAL */

    output logic [15:0] inst_lo,
    output logic [15:0] inst_hi,
    output logic is_c,
    output logic current_bank_ready,
    output logic next_bank_ready,
    output logic first_half_ready,
    output logic first_word_ready,
    output logic sram_data_ready,
`ifdef RAPT_FETCH_LOOKAHEAD
    output logic [XLEN-1:0] lookahead_n1_addr,
    output logic [XLEN-1:0] lookahead_n2_addr,
    output logic [31:0] inst_n1,
    output logic inst_n1_valid,
    output logic [31:0] inst_n2,
    output logic inst_n2_valid,
    output logic n1_wraps,
    output logic n2_wraps,
    output logic hit_n2,
    output logic sram_n2_ready,
`ifdef RAPT_FETCH_WIDE
    output logic [XLEN-1:0] lookahead_n3_addr,
    output logic [XLEN-1:0] lookahead_n4_addr,
    output logic [31:0] inst_n3,
    output logic inst_n3_valid,
    output logic [31:0] inst_n4,
    output logic inst_n4_valid,
    output logic n3_wraps,
    output logic n4_wraps,
    output logic hit_n3,
    output logic hit_n4,
    output logic sram_n3_ready,
    output logic sram_n4_ready,
`endif
`endif
    output logic fetch_data_ready
);
`ifdef RAPT_FETCH_LOOKAHEAD
`ifdef RAPT_FETCH_WIDE
  localparam int WindowPorts = 6;
`else
  localparam int WindowPorts = 4;
`endif
`else
  localparam int WindowPorts = 2;
`endif

  // Select the way once per column and share the selected words across the fetch window.
  logic [31:0] fetch_window[L1I_LINE_SIZE];
  logic [L1iWayW-1:0] window_way_sel[L1I_LINE_SIZE];
  /* verilator lint_off UNUSEDSIGNAL */
  logic [L1I_LEN-1:0] window_read_index[L1I_LINE_SIZE];
  logic window_read_valid[L1I_LINE_SIZE];
  logic [L1I_LINE_LEN-1:0] port_offset[WindowPorts];
  logic [31:0] port_word[WindowPorts];
  logic [L1I_LEN-1:0] port_index[WindowPorts];
  logic port_valid[WindowPorts];
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_window
    wire next_line = (L1I_LINE_LEN >= 3)
        ? (quad_end && word_idx < 4)
        : ((&addr_offset) && word_idx != L1I_LINE_SIZE - 1);
    wire [L1I_N_WAYS-1:0] column_hit;
    for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_hit
      assign column_hit[way] = next_line
          ? demand_match_next4[way] && valid_next4[way][word_idx]
          : way_tag_match[way] && valid_curr[way][word_idx];
    end
    always_comb begin
      window_way_sel[word_idx] = '0;
      for (int way = int'(L1I_N_WAYS) - 1; way >= 0; way--)
      if (column_hit[way]) window_way_sel[word_idx] = L1iWayW'(way);
    end
    assign fetch_window[word_idx] = data_bank_rdata[window_way_sel[word_idx]][word_idx];
    assign window_read_index[word_idx] = data_bank_raddr_d1[window_way_sel[word_idx]][word_idx];
    assign window_read_valid[word_idx] = data_bank_rvalid_d1[window_way_sel[word_idx]][word_idx];
  end

  assign port_offset[0] = addr_offset;
  assign port_offset[1] = addr_offset_next;
  for (genvar port = 0; port < WindowPorts; port++) begin : g_window_port
    wire [L1I_LINE_LEN-1:0] offset = port_offset[port];
    assign port_word[port] = fetch_window[offset];
    assign port_index[port] = window_read_index[offset];
    assign port_valid[port] = window_read_valid[offset];
  end

  // Check the SRAM row before the physical tag picks a way. Only the two
  // one-bit readiness signals follow that late select.
  logic [L1I_N_WAYS-1:0] current_ready_way, next_ready_way;
  for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_demand_ready
    assign current_ready_way[way] = data_bank_rvalid_d1[way][addr_offset]
        && data_bank_raddr_d1[way][addr_offset] == addr_idx;
    assign next_ready_way[way] = data_bank_rvalid_d1[way][addr_offset_next]
        && data_bank_raddr_d1[way][addr_offset_next] == addr_idx_next;
  end
  assign current_bank_ready = current_ready_way[hit_way_sel];
  assign next_bank_ready = next_ready_way[hit_next_way_sel];

  // Critical-word refill bypass from registered install buffers (current and
  // just-installed beat). Eliminates the 1RW SRAM write-then-re-read bubble
  // without exposing a combinational path from the bus into IFU.
  function automatic logic install_word_match(input logic valid, input logic pair,
                                              input logic [PADDR_BITS-1:2] inst_addr,
                                              input logic [PADDR_BITS-1:2] query_addr);
    return valid && (pair ? (inst_addr[PADDR_BITS-1:$clog2(InstallW/8)] == query_addr[
                             PADDR_BITS-1:$clog2(InstallW/8)]) : (inst_addr == query_addr));
  endfunction
  function automatic logic [31:0] install_word_data(
      input logic pair, input logic [InstallW-1:0] data, input logic [$clog2(InstallW/8)-1:2] slot);
    return pair ? data[slot*32+:32] : data[31:0];
  endfunction

  function automatic logic [32:0] refill_word(input logic [PADDR_BITS-1:2] pword);
    logic current_hit, previous_hit;
    logic [31:0] word_data;
    current_hit = install_word_match(l1i_fill_en, install_pair_q, install_addr_q, pword);
    previous_hit = install_word_match(prev_install_valid_q, prev_install_pair_q,
                                      prev_install_addr_q, pword);
    word_data = current_hit
        ? install_word_data(install_pair_q, install_data_q, pword[$clog2(InstallW/8)-1:2])
        : install_word_data(prev_install_pair_q, prev_install_data_q,
                            pword[$clog2(InstallW/8)-1:2]);
    return {bypass_allow && (current_hit || previous_hit), word_data};
  endfunction

  logic bypass_curr_hit, bypass_next_hit;
  logic [31:0] bypass_curr_word, bypass_next_word;
  assign {bypass_curr_hit, bypass_curr_word} = refill_word(pc_ifu[PADDR_BITS-1:2]);
  assign {bypass_next_hit, bypass_next_word} = refill_word(pc_ifu_next[PADDR_BITS-1:2]);
  wire sram_curr_ready = hit && addr_valid_r && current_bank_ready;
  wire sram_next_ready = hit_next && addr_valid_r && next_bank_ready;
  // Select payloads before permission and cancellation. When SRAM misses,
  // only a qualified bypass can make the corresponding word consumable.
  wire [31:0] l1i_word_current = sram_curr_ready ? port_word[0] : bypass_curr_word;
  wire [31:0] l1i_word_next = sram_next_ready ? port_word[1] : bypass_next_word;

  assign inst_lo = pc_ifu[1] ? l1i_word_current[31:16] : l1i_word_current[15:0];
  assign inst_hi = pc_ifu[1] ? l1i_word_next[15:0] : l1i_word_current[31:16];

  // Decode length before the late physical hit selects a way. Only one
  // classification bit crosses that select, rather than a full data word
  // followed by the word/halfword muxes and then the two-bit length decode.
  logic [L1I_N_WAYS-1:0] way_is_c;
  for (genvar way = 0; way < L1I_N_WAYS; way++) begin : g_length_way
    logic [L1I_LINE_SIZE-1:0] word_is_c;
    for (genvar word_idx = 0; word_idx < L1I_LINE_SIZE; word_idx++) begin : g_word
      assign word_is_c[word_idx] = pc_ifu[1]
          ? data_bank_rdata[way][word_idx][17:16] != 2'b11
          : data_bank_rdata[way][word_idx][1:0] != 2'b11;
    end
    assign way_is_c[way] = word_is_c[addr_offset];
  end
  wire bypass_is_c = pc_ifu[1]
      ? (bypass_curr_word[17:16] != 2'b11)
      : (bypass_curr_word[1:0] != 2'b11);
  assign is_c = !sram_curr_ready && bypass_curr_hit ? bypass_is_c : way_is_c[hit_way_sel];
`ifdef RAPT_SVA_ACTIVE
  logic length_class_matches;
  assign length_class_matches = is_c == !(inst_lo[1:0] == 2'b11);
  `RAPT_SVA_IMPLY(clock, reset, L1I_LENGTH_CLASS_EQUIVALENCE, first_half_ready,
                  length_class_matches)
  logic window_primary_way_matches;
  assign window_primary_way_matches = window_way_sel[addr_offset] == hit_way_sel
      && window_way_sel[addr_offset_next] == hit_next_way_sel;
  `RAPT_SVA(clock, reset, L1I_WINDOW_PRIMARY_WAY, window_primary_way_matches)
`endif

  assign first_half_ready = sram_curr_ready;
  assign sram_data_ready = addr_valid_r && current_bank_ready && (is_c || next_bank_ready);
  assign first_word_ready = sram_curr_ready || bypass_curr_hit;
  assign fetch_data_ready = first_word_ready && (is_c || sram_next_ready || bypass_next_hit);

`ifdef RAPT_FETCH_LOOKAHEAD
  // --- Word lookahead, independent of frontend instruction-slot count ---
  // When pc[1]=0: bank[addr_offset+1] holds the word at pc+4.
  // When pc[1]=1: bank[addr_offset_next] already has pc+2..pc+5; reuse l1i_word_next.
  logic [12:0] lookahead_n1_page, lookahead_n2_page;
  logic [XLEN-13:0] lookahead_bare_next_page;
  logic [L1I_LINE_LEN-1:0] addr_offset_n1;
  logic [L1I_LINE_LEN-1:0] addr_offset_n2;
  logic [L1I_N_WAYS-1:0] way_hit_n1;
  logic [L1I_N_WAYS-1:0] way_hit_n2;
  logic hit_n1;
  logic [31:0] l1i_word_n1;
  logic [31:0] l1i_word_n2;
  logic sram_n1_ready;
  logic n2_same_line_as_next4;

  // Translated lookahead never crosses a page. Add in the untranslated
  // offset, then reuse the current PA page; carry suppresses the response.
  // Bare fetch shares the next-page increment across the lookahead slots.
  assign lookahead_bare_next_page = fetch_pc[XLEN-1:12] + (XLEN - 12)'(1);
  assign lookahead_n1_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd4;
  assign lookahead_n1_addr = rapt_pkg::canonical_paddr(
      {
        mmu_en ? pc_ifu[XLEN-1:12]
          : (lookahead_n1_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
        lookahead_n1_page[11:0]
      }
  );
  assign lookahead_n2_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd8;
  assign lookahead_n2_addr = rapt_pkg::canonical_paddr(
      {
        mmu_en ? pc_ifu[XLEN-1:12]
          : (lookahead_n2_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
        lookahead_n2_page[11:0]
      }
  );

  assign addr_offset_n1 = addr_offset + L1I_LINE_LEN'(1);
  assign addr_offset_n2 = addr_offset + L1I_LINE_LEN'(2);
  assign n1_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n1 < addr_offset) : 1'b1;
  assign n2_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n2 < addr_offset) : 1'b1;
  wire [L1I_LEN-1:0] n1_expected_idx = n1_wraps ? addr_idx_next4 : addr_idx;
  wire [L1I_LEN-1:0] n2_expected_idx = n2_wraps ? addr_idx_next4 : addr_idx;

  generate
    for (genvar w = 0; w < L1I_N_WAYS; w++) begin : gen_way_hit_n1
      assign way_hit_n1[w] = n1_wraps
          ? (demand_match_next4[w] && valid_next4[w][addr_offset_n1])
          : (way_tag_match[w] && valid_curr[w][addr_offset_n1]);
      assign way_hit_n2[w] = n2_wraps
          ? (demand_match_next4[w] && valid_next4[w][addr_offset_n2])
          : (way_tag_match[w] && valid_curr[w][addr_offset_n2]);
    end
  endgenerate

  assign port_offset[2] = addr_offset_n1;
  assign hit_n1 = |way_hit_n1;
  assign port_offset[3] = addr_offset_n2;
  assign hit_n2 = |way_hit_n2;
  if (L1I_LINE_SIZE <= 2) begin : g_short_lookahead
    // A tiny line can give one column two line owners in the same window.
    // Retain independent queries for that geometry, including warmup cycles.
    logic [L1iWayW-1:0] way_n1, way_n2;
    always_comb begin
      way_n1 = '0;
      way_n2 = '0;
      for (int way = int'(L1I_N_WAYS) - 1; way >= 0; way--) begin
        if (way_hit_n1[way]) way_n1 = L1iWayW'(way);
        if (way_hit_n2[way]) way_n2 = L1iWayW'(way);
      end
    end
    assign l1i_word_n1 = data_bank_rdata[way_n1][addr_offset_n1];
    assign l1i_word_n2 = data_bank_rdata[way_n2][addr_offset_n2];
    assign sram_n1_ready = addr_valid_r && data_bank_rvalid_d1[way_n1][addr_offset_n1]
        && data_bank_raddr_d1[way_n1][addr_offset_n1] == n1_expected_idx;
    assign sram_n2_ready = addr_valid_r && data_bank_rvalid_d1[way_n2][addr_offset_n2]
        && data_bank_raddr_d1[way_n2][addr_offset_n2] == n2_expected_idx;
  end else begin : g_window_lookahead
    assign l1i_word_n1 = port_word[2];
    assign l1i_word_n2 = port_word[3];
    assign sram_n1_ready = addr_valid_r && port_valid[2]
        && port_index[2] == n1_expected_idx;
    assign sram_n2_ready = addr_valid_r && port_valid[3]
        && port_index[3] == n2_expected_idx;
  end

  // For 64B diagonal lines (L1I_LINE_LEN >= 3), the second tag port covers
  // the next line across the entire last quad (words 12..15).
  assign n2_same_line_as_next4 = !n2_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
                              == lookahead_n2_addr[XLEN-1:L1I_LINE_LEN+2]);

  logic bypass_n1_hit, bypass_n2_hit;
  logic [31:0] bypass_n1_word, bypass_n2_word;
  assign {bypass_n1_hit, bypass_n1_word} = refill_word(lookahead_n1_addr[PADDR_BITS-1:2]);
  assign {bypass_n2_hit, bypass_n2_word} = refill_word(lookahead_n2_addr[PADDR_BITS-1:2]);
  wire cached_n1 = hit_n1 && sram_n1_ready;
  assign inst_n1 = pc_ifu[1] ? l1i_word_next : (cached_n1 ? l1i_word_n1 : bypass_n1_word);

  // Each lookahead valid authorizes the complete aligned word, not merely
  // the halfword consumed by the former two-slot path. Suppression forces
  // primary refetch, where the precise fault machinery handles the address.
  assign inst_n1_valid = !slow_active && !slow_select && !pmp_n1_fetch_fault
    && (!mmu_en || !lookahead_n1_page[12])
    && (pc_ifu[1] ? (sram_next_ready || bypass_next_hit) : (cached_n1 || bypass_n1_hit));
  // SRAM needs the probed line's tag. The install buffers match a full physical word address.
  wire cached_n2 = n2_same_line_as_next4 && hit_n2 && sram_n2_ready;
  assign inst_n2 = cached_n2 ? l1i_word_n2 : bypass_n2_word;
  assign inst_n2_valid = !slow_active && !slow_select && !pmp_n2_fetch_fault
      && (!mmu_en || !lookahead_n2_page[12])
      && (cached_n2 || bypass_n2_hit);

`ifdef RAPT_FETCH_WIDE
  // The wide SRAM banks use the next4 tag for wrapped words. Refill bypass
  // compares the full physical word address in each lane.
  logic [12:0] lookahead_n3_page, lookahead_n4_page;
  logic [L1I_LINE_LEN-1:0] addr_offset_n3, addr_offset_n4;
  logic [L1I_N_WAYS-1:0] way_hit_n3, way_hit_n4;
  logic n3_same_line_as_next4, n4_same_line_as_next4;
  logic [31:0] l1i_word_n3, l1i_word_n4;
  logic bypass_n3_hit, bypass_n4_hit;
  logic [31:0] bypass_n3_word, bypass_n4_word;

  assign lookahead_n3_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd12;
  assign lookahead_n3_addr = rapt_pkg::canonical_paddr(
      {
        mmu_en ? pc_ifu[XLEN-1:12]
          : (lookahead_n3_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
        lookahead_n3_page[11:0]
      }
  );
  assign lookahead_n4_page = {1'b0, fetch_pc[11:2], 2'b00} + 13'd16;
  assign lookahead_n4_addr = rapt_pkg::canonical_paddr(
      {
        mmu_en ? pc_ifu[XLEN-1:12]
          : (lookahead_n4_page[12] ? lookahead_bare_next_page : fetch_pc[XLEN-1:12]),
        lookahead_n4_page[11:0]
      }
  );
  assign addr_offset_n3 = addr_offset + L1I_LINE_LEN'(3);
  assign addr_offset_n4 = addr_offset + L1I_LINE_LEN'(4);
  assign n3_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n3 < addr_offset) : 1'b1;
  assign n4_wraps = (L1I_LINE_LEN >= 3) ? (addr_offset_n4 < addr_offset) : 1'b1;
  wire [L1I_LEN-1:0] n3_expected_idx = n3_wraps ? addr_idx_next4 : addr_idx;
  wire [L1I_LEN-1:0] n4_expected_idx = n4_wraps ? addr_idx_next4 : addr_idx;
  for (genvar w = 0; w < L1I_N_WAYS; w++) begin : g_way_hit_wide
    assign way_hit_n3[w] = n3_wraps
        ? (demand_match_next4[w] && valid_next4[w][addr_offset_n3])
        : (way_tag_match[w] && valid_curr[w][addr_offset_n3]);
    assign way_hit_n4[w] = n4_wraps
        ? (demand_match_next4[w] && valid_next4[w][addr_offset_n4])
        : (way_tag_match[w] && valid_curr[w][addr_offset_n4]);
  end
  assign port_offset[4] = addr_offset_n3;
  assign hit_n3 = |way_hit_n3;
  assign port_offset[5] = addr_offset_n4;
  assign hit_n4 = |way_hit_n4;
  if (L1I_LINE_SIZE <= 4) begin : g_short_wide_lookahead
    logic [L1iWayW-1:0] way_n3, way_n4;
    always_comb begin
      way_n3 = '0;
      way_n4 = '0;
      for (int way = int'(L1I_N_WAYS) - 1; way >= 0; way--) begin
        if (way_hit_n3[way]) way_n3 = L1iWayW'(way);
        if (way_hit_n4[way]) way_n4 = L1iWayW'(way);
      end
    end
    assign l1i_word_n3 = data_bank_rdata[way_n3][addr_offset_n3];
    assign l1i_word_n4 = data_bank_rdata[way_n4][addr_offset_n4];
    assign sram_n3_ready = addr_valid_r && data_bank_rvalid_d1[way_n3][addr_offset_n3]
        && data_bank_raddr_d1[way_n3][addr_offset_n3] == n3_expected_idx;
    assign sram_n4_ready = addr_valid_r && data_bank_rvalid_d1[way_n4][addr_offset_n4]
        && data_bank_raddr_d1[way_n4][addr_offset_n4] == n4_expected_idx;
  end else begin : g_window_wide_lookahead
    assign l1i_word_n3 = port_word[4];
    assign l1i_word_n4 = port_word[5];
    assign sram_n3_ready = addr_valid_r && port_valid[4]
        && port_index[4] == n3_expected_idx;
    assign sram_n4_ready = addr_valid_r && port_valid[5]
        && port_index[5] == n4_expected_idx;
  end
  assign n3_same_line_as_next4 = !n3_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
      == lookahead_n3_addr[XLEN-1:L1I_LINE_LEN+2]);
  assign n4_same_line_as_next4 = !n4_wraps || (pc_ifu_next4[XLEN-1:L1I_LINE_LEN+2]
      == lookahead_n4_addr[XLEN-1:L1I_LINE_LEN+2]);
  assign {bypass_n3_hit, bypass_n3_word} = refill_word(lookahead_n3_addr[PADDR_BITS-1:2]);
  wire cached_n3 = n3_same_line_as_next4 && hit_n3 && sram_n3_ready;
  assign inst_n3 = cached_n3 ? l1i_word_n3 : bypass_n3_word;
  assign inst_n3_valid = !slow_active && !slow_select && !pmp_n3_fetch_fault
      && (!mmu_en || !lookahead_n3_page[12])
      && (cached_n3 || bypass_n3_hit);
  assign {bypass_n4_hit, bypass_n4_word} = refill_word(lookahead_n4_addr[PADDR_BITS-1:2]);
  wire cached_n4 = n4_same_line_as_next4 && hit_n4 && sram_n4_ready;
  assign inst_n4 = cached_n4 ? l1i_word_n4 : bypass_n4_word;
  assign inst_n4_valid = !slow_active && !slow_select && !pmp_n4_fetch_fault
      && (!mmu_en || !lookahead_n4_page[12])
      && (cached_n4 || bypass_n4_hit);
`endif
`endif
endmodule
