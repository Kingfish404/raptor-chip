`include "rapt.svh"

// The source page comes from the successful demand that created the offer.
// History collisions and backpressure are unconstrained.
module formal_l1d_bop (
    input logic clock,
    input logic reset,
    input logic flush,
    input logic train_valid,
    input logic [`RAPT_XLEN-1:0] addr,
    input logic [7:0] version,
    input logic superpage,
    input logic consume
);
  localparam int XLEN = `RAPT_XLEN;
  logic valid, cross_page, offer_4k, up_4k;
  logic [5:0] line_4k;
  logic [XLEN-1:0] target;
  logic [7:0] target_version;
  rapt_l1d_bop dut (
      .clock,
      .reset,
      .flush,
      .train_valid,
      .train_line(addr[XLEN-1:6]),
      .train_va_line(addr[17:6]),
      .train_version(version),
      .train_superpage(superpage),
      .pf_valid(valid),
      .pf_addr(target),
      .pf_version(target_version),
      .pf_cross_page(cross_page),
      .pf_consume(consume),
      .pf_4k_offer(offer_4k),
      .pf_4k_up(up_4k),
      .pf_4k_line(line_4k)
  );

`ifdef BOP_COVER_STREAM
  // Concrete legal training histories for the two cross-page witnesses. The
  // safety tasks still quantify over every address, version and stall pattern.
  logic descending;
  logic [6:0] step = 0;
  always_ff @(posedge clock) begin
    // Reset discards the training version, so either direction is reachable here.
    if (reset) descending <= version[0];
    step <= step + 1'b1;
  end
  wire [7:0] stream_line = descending ? 8'd116 - 8'(step) : 8'd12 + 8'(step);
  always_comb begin
    assume (reset == (step == 0));
    assume (!flush && train_valid && superpage && consume);
    assume (addr == XLEN'(32'h8000_0000) + (XLEN'(stream_line) << 6));
  end
`endif

  logic initialized = 0;
  logic [XLEN-1:12] source_page;
  logic [7:0] source_version;
  logic allow_cross, owned;
  always @(posedge clock) begin
    initialized <= 1;
    if (!initialized) assume (reset);
    if (reset || flush) owned <= 0;
    else if (dut.offer) begin
      owned <= 1;
      source_page <= addr[XLEN-1:12];
      source_version <= version;
      allow_cross <= superpage && dut.high_confidence;
    end else if (consume) owned <= 0;
    if (initialized) begin
      assert (valid == owned);
      assert (!offer_4k || (dut.high_confidence && !superpage && !dut.offer));
      if (offer_4k) begin
        assert (up_4k ? (line_4k < 6'd8) : (line_4k >= 6'd56));
      end
      if (valid) begin
        assert (target_version == source_version && target[5:0] == 0);
        assert (target[XLEN-1:21] == source_page[XLEN-1:21]);
        assert (cross_page == (target[XLEN-1:12] != source_page));
        assert (!cross_page || allow_cross);
        assert (rapt_pkg::addr_cacheable(target) && !rapt_pkg::addr_device(target));
        assert (rapt_pkg::refill_ram_span(target, target | XLEN'(63)));
        cover (cross_page && target[20:12] > source_page[20:12]);
        cover (cross_page && target[20:12] < source_page[20:12]);
      end
    end
  end
endmodule
