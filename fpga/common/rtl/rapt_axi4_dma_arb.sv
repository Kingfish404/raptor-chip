// Two-master burst-granularity round-robin AXI4 arbiter for DMA.
// Read and write channels arbitrate independently so TX/RX Virtqueue DMA and
// remote QEMU bridge DMA never deadlock each other.
module rapt_axi4_dma_arb #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int IdBit = 3
) (
    input logic clk,
    input logic reset,
    axi4_if.slave m0,
    axi4_if.slave m1,
    axi4_if.master out
);
  // The mapping is a bijection for each master. Every burst of a given
  // upstream ID uses the same downstream ordering domain until retirement.
  localparam logic [3:0] IdMask = 4'd1 << IdBit;
  if (IdBit < 0 || IdBit > 3) begin : g_bad_id_bit
    initial $error("IdBit must select one of the four AXI ID bits");
  end
`ifndef SYNTHESIS
  initial begin
    if ($bits(m0.wdata) != XLEN || $bits(m1.wdata) != XLEN || $bits(out.wdata) != XLEN)
      $error("AXI DMA widths must match XLEN");
  end
`endif
  wire [3:0] rd1_id = m1.arid ^ IdMask;
  wire [3:0] wr1_id = m1.awid ^ IdMask;
  logic [3:0] rd_count[16], wr_count[16];
  logic [15:0] rd_owner_q, wr_owner_q;
  logic [4:0] rd_total_q, wr_total_q;
  logic rd_rr_q, wr_rr_q, rd_stalled_q, rd_sel_q;

  // When both masters want a live ID, let it drain before changing owners.
  // A grant already presented on AR remains locked even if a contender arrives.
  wire rd_conflict = m0.arvalid && m1.arvalid && m0.arid == rd1_id;
  wire wr_conflict = m0.awvalid && m1.awvalid && m0.awid == wr1_id;
  wire rd0_req = m0.arvalid && (rd_count[m0.arid] == 0 ||
      (!rd_conflict && !rd_owner_q[m0.arid] && rd_count[m0.arid] < 8));
  wire rd1_req = m1.arvalid && (rd_count[rd1_id] == 0 ||
      (!rd_conflict && rd_owner_q[rd1_id] && rd_count[rd1_id] < 8));
  wire wr0_req = m0.awvalid && (wr_count[m0.awid] == 0 ||
      (!wr_conflict && !wr_owner_q[m0.awid] && wr_count[m0.awid] < 8));
  wire wr1_req = m1.awvalid && (wr_count[wr1_id] == 0 ||
      (!wr_conflict && wr_owner_q[wr1_id] && wr_count[wr1_id] < 8));

  wire rd_pick = rd1_req && (!rd0_req || rd_rr_q);
  wire rd_owner = rd_stalled_q ? rd_sel_q : rd_pick;
  assign out.arvalid = !reset && !rd_total_q[4] && (rd_stalled_q || rd0_req || rd1_req);
  assign out.araddr = rd_owner ? m1.araddr : m0.araddr;
  assign out.arid = rd_owner ? rd1_id : m0.arid;
  assign out.arlen = rd_owner ? m1.arlen : m0.arlen;
  assign out.arsize = rd_owner ? m1.arsize : m0.arsize;
  assign out.arburst = rd_owner ? m1.arburst : m0.arburst;
  assign out.arcache = rd_owner ? m1.arcache : m0.arcache;
  wire rd_push = out.arvalid && out.arready;
  assign m0.arready = rd_push && !rd_owner;
  assign m1.arready = rd_push && rd_owner;

  // Accept upstream AW into an elastic register, independently of downstream
  // AWREADY and WREADY. Even a master which starts W only after its AW grant
  // can talk to a slave which waits for WVALID before asserting AWREADY.
  logic aw_valid_q;
  logic [3:0] w_head_q, w_tail_q;
  logic [7:0] w_owners_q;
  wire w_full = w_head_q == (w_tail_q ^ 4'h8);
  wire w_empty = w_head_q == w_tail_q;
  wire wr_owner = wr1_req && (!wr0_req || wr_rr_q);
  wire wr_push = !reset && !wr_total_q[4] && !w_full && (!aw_valid_q || out.awready)
      && (wr0_req || wr1_req);
  wire [3:0] wr_id = wr_owner ? wr1_id : m0.awid;
  assign m0.awready = wr_push && !wr_owner;
  assign m1.awready = wr_push && wr_owner;
  assign out.awvalid = !reset && aw_valid_q;

  // Allocate the W owner and B routing entry at upstream AW acceptance.
  // The address register preserves exactly this ordering at downstream AW.
  wire w_owner = w_owners_q[w_head_q[2:0]];
  assign out.wvalid = !reset && !w_empty && (w_owner ? m1.wvalid : m0.wvalid);
  assign out.wdata = w_owner ? m1.wdata : m0.wdata;
  assign out.wstrb = w_owner ? m1.wstrb : m0.wstrb;
  assign out.wlast = w_owner ? m1.wlast : m0.wlast;
  assign m0.wready = !reset && !w_empty && !w_owner && out.wready;
  assign m1.wready = !reset && !w_empty && w_owner && out.wready;

  wire r_owner = rd_owner_q[out.rid];
  wire r_live = !reset && rd_count[out.rid] != 0;
  assign m0.rvalid = r_live && !r_owner && out.rvalid;
  assign m0.rresp = out.rresp;
  assign m0.rdata = out.rdata;
  assign m0.rlast = out.rlast;
  assign m0.rid = out.rid;
  assign m1.rvalid = r_live && r_owner && out.rvalid;
  assign m1.rresp = out.rresp;
  assign m1.rdata = out.rdata;
  assign m1.rlast = out.rlast;
  assign m1.rid = out.rid ^ IdMask;
  assign out.rready = r_live && (r_owner ? m1.rready : m0.rready);

  wire b_owner = wr_owner_q[out.bid];
  wire b_live = !reset && wr_count[out.bid] != 0;
  assign m0.bvalid = b_live && !b_owner && out.bvalid;
  assign m0.bresp = out.bresp;
  assign m0.bid = out.bid;
  assign m1.bvalid = b_live && b_owner && out.bvalid;
  assign m1.bresp = out.bresp;
  assign m1.bid = out.bid ^ IdMask;
  assign out.bready = b_live && (b_owner ? m1.bready : m0.bready);

  wire rd_pop = out.rvalid && out.rready && out.rlast;
  wire wr_pop = out.bvalid && out.bready;
  for (genvar id = 0; id < 16; id++) begin : g_id
    wire rd_inc = rd_push && out.arid == 4'(id);
    wire rd_dec = rd_pop && out.rid == 4'(id);
    always_ff @(posedge clk) begin
      if (reset) rd_count[id] <= '0;
      else if (rd_inc != rd_dec) rd_count[id] <= rd_inc ? rd_count[id] + 1'b1 : rd_count[id] - 1'b1;
      if (rd_inc) rd_owner_q[id] <= rd_owner;
    end
    wire wr_inc = wr_push && wr_id == 4'(id);
    wire wr_dec = wr_pop && out.bid == 4'(id);
    always_ff @(posedge clk) begin
      if (reset) wr_count[id] <= '0;
      else if (wr_inc != wr_dec) wr_count[id] <= wr_inc ? wr_count[id] + 1'b1 : wr_count[id] - 1'b1;
      if (wr_inc) wr_owner_q[id] <= wr_owner;
    end
  end

  always_ff @(posedge clk) begin
    if (wr_push) begin
      out.awid <= wr_id;
      out.awaddr <= wr_owner ? m1.awaddr : m0.awaddr;
      out.awlen <= wr_owner ? m1.awlen : m0.awlen;
      out.awsize <= wr_owner ? m1.awsize : m0.awsize;
      out.awburst <= wr_owner ? m1.awburst : m0.awburst;
      out.awcache <= wr_owner ? m1.awcache : m0.awcache;
      w_owners_q[w_tail_q[2:0]] <= wr_owner;
    end
    if (reset) begin
      rd_total_q <= '0;
      wr_total_q <= '0;
      rd_rr_q <= 1'b0;
      wr_rr_q <= 1'b0;
      rd_stalled_q <= 1'b0;
      aw_valid_q <= 1'b0;
      w_head_q <= '0;
      w_tail_q <= '0;
    end else begin
      if (rd_push != rd_pop) rd_total_q <= rd_push ? rd_total_q + 1'b1 : rd_total_q - 1'b1;
      if (wr_push != wr_pop) wr_total_q <= wr_push ? wr_total_q + 1'b1 : wr_total_q - 1'b1;
      rd_stalled_q <= out.arvalid && !out.arready;
      if (out.arvalid) rd_sel_q <= rd_owner;
      if (rd_push) rd_rr_q <= !rd_owner;
      if (wr_push || out.awready) aw_valid_q <= wr_push;
      if (wr_push) begin
        wr_rr_q <= !wr_owner;
        w_tail_q <= w_tail_q + 1'b1;
      end
      if (out.wvalid && out.wready && out.wlast) w_head_q <= w_head_q + 1'b1;
    end
  end
endmodule
