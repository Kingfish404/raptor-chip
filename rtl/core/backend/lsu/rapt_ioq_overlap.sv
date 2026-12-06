// Each range touches at most four consecutive words. Within an eight-word
// period it touches each parity of four-word chunk at most once. Decode the
// word lanes and both period tags once per entry for the entire matrix.
module rapt_ioq_overlap #(
    parameter int Xlen = 32,
    parameter int Entries = 8,
    parameter int WordOffBits = 2,
    parameter int PageOffBits = 12,
    // In square mode ColEntries must equal Entries; addr/span serve both axes.
    parameter bit Rectangular = 1'b0,
    parameter int ColEntries = Entries,
    // Specialize fixed page-only users even when synthesis retains hierarchy.
    parameter bit PageOnly = 1'b0
) (
    input logic [Xlen-1:0] addr[Entries],
    input logic [1:0] span[Entries],
    input logic page_only,
    output logic [ColEntries-1:0] overlap[Entries],
    input logic [Xlen-1:0] col_addr[ColEntries],
    input logic [1:0] col_span[ColEntries]
);
  localparam int TagLsb = WordOffBits + 3;
  typedef logic [Xlen-TagLsb-1:0] tag_t;
  typedef struct packed {
    tag_t even_tag;
    tag_t odd_tag;
    logic [7:0] lanes;
  } range_t;

  function automatic range_t decode(input logic [Xlen-1:0] address, input logic [1:0] length_m1);
    range_t r;
    logic [2:0] first;
    first = address[WordOffBits+:3];
    r.odd_tag = address[Xlen-1:TagLsb];
    // Starting in the odd half places any touched even lanes in the next
    // period. Truncation also handles wrapping the last word in a page.
    r.even_tag = r.odd_tag + tag_t'(first[2]);
    for (int i = 0; i < 8; i++) r.lanes[i] = (3'(i) - first) <= 3'(length_m1);
    return r;
  endfunction

  function automatic logic tag_match(input tag_t a, input tag_t b);
    localparam int PageBits = PageOffBits - TagLsb;
    return a[PageBits-1:0] == b[PageBits-1:0]
        && (PageOnly || page_only || (a >> PageBits) == (b >> PageBits));
  endfunction

  range_t rows[Entries], columns[ColEntries];
  for (genvar e = 0; e < Entries; e++) begin : g_address
    assign rows[e] = decode(addr[e], span[e]);
  end
  for (genvar e = 0; e < ColEntries; e++) begin : g_column_address
    if (Rectangular) assign columns[e] = decode(col_addr[e], col_span[e]);
    else begin : g_shared
      wire unused_column = &{1'b0, col_addr[e], col_span[e]};
      assign columns[e] = rows[e];
    end
  end
  for (genvar a = 0; a < Entries; a++) begin : g_row
    for (genvar b = 0; b < ColEntries; b++) begin : g_column
      if (!Rectangular && a == b) begin : g_self
        assign overlap[a][b] = 1'b1;
      end else if (!Rectangular && a > b) begin : g_mirror
        assign overlap[a][b] = overlap[b][a];
      end else begin : g_pair
        wire [7:0] common = rows[a].lanes & columns[b].lanes;
        assign overlap[a][b] = ((|common[3:0]) && tag_match(
            rows[a].even_tag, columns[b].even_tag
        )) || ((|common[7:4]) && tag_match(
            rows[a].odd_tag, columns[b].odd_tag
        ));
      end
    end
  end
endmodule
