`include "rapt.svh"
`include "rapt_soc_if.svh"

// Cluster-to-board AXI bridge. One transaction per direction can be active.
// Cluster line bursts are aligned INCR. Smaller transfers keep their original
// address and size, including upper-lane MMIO. No extra access to a device.
module rapt_axi4_width_conv #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int DataW = `RAPT_MEM_DATA_W
) (
    input logic clock,
    input logic reset,
    axi4_if.slave upstream,
    axi4_if.master downstream
);
  if (DataW == XLEN) begin : g_native
    rapt_axi_r_buffer #(
        .XLEN(XLEN),
        .Enable(1'b0)
    ) pass_through (
        .clock,
        .reset,
        .upstream,
        .downstream
    );
  end else if (XLEN == 64 && DataW == 128) begin : g_half
    // Low address bits suffice for lane selection. A wrap spanning less
    // than 16 bytes must not carry into the high lane bit.
    function automatic logic [3:0] next_lane(input logic [3:0] lane, input logic [2:0] size,
                                             input logic [1:0] burst, input logic [7:0] len);
      logic [3:0] step, mask, advanced;
      step = 4'd1 << size;
      mask = ((len[3:0] + 1'b1) << size) - 1'b1;
      advanced = (lane & ~(step - 1'b1)) + step;
      case (burst)
        2'b00: return lane;
        2'b10: return (lane & ~mask) | (advanced & mask);
        default: return advanced;
      endcase
    endfunction

    logic reading, split_r, upper_r;
    logic [3:0] r_lane;
    logic [2:0] r_size;
    logic [1:0] r_burst, first_resp;
    logic [7:0] r_len;
    logic [63:0] first_data;
    wire wide_ar = upstream.arsize == 4;
    assign downstream.arvalid = upstream.arvalid && !reading;
    assign upstream.arready = downstream.arready && !reading;
    assign downstream.arid = upstream.arid;
    assign downstream.araddr = upstream.araddr;
    assign downstream.arcache = upstream.arcache;
    assign downstream.arburst = upstream.arburst;
    assign downstream.arsize = wide_ar ? 3'd3 : upstream.arsize;
    assign downstream.arlen = wide_ar ? {upstream.arlen[6:0], 1'b1} : upstream.arlen;
    wire lower_r = split_r && !upper_r;
    assign downstream.rready = reading && (lower_r || upstream.rready);
    assign upstream.rvalid = reading && !lower_r && downstream.rvalid;
    assign upstream.rid = downstream.rid;
    assign upstream.rlast = downstream.rlast;
    assign upstream.rresp = split_r && first_resp[1] ? first_resp : downstream.rresp;
    assign upstream.rdata = split_r ? {downstream.rdata, first_data}
        : r_lane[3] ? {downstream.rdata, 64'b0} : {64'b0, downstream.rdata};
    always_ff @(posedge clock) begin
      if (reset) reading <= 1'b0;
      else if (downstream.arvalid && downstream.arready) begin
        reading <= 1'b1;
        split_r <= wide_ar;
        upper_r <= 1'b0;
        r_lane <= upstream.araddr[3:0];
        r_size <= upstream.arsize;
        r_burst <= upstream.arburst;
        r_len <= upstream.arlen;
      end else if (downstream.rvalid && downstream.rready) begin
        if (lower_r) begin
          first_data <= downstream.rdata;
          first_resp <= downstream.rresp;
        end
        upper_r <= lower_r;
        r_lane <= next_lane(r_lane, r_size, r_burst, r_len);
        if (downstream.rlast) reading <= 1'b0;
      end
    end

    // Accept AW before exposing W. Hold upstream WREADY low until both
    // halves transfer so the upstream register retains the entire beat.
    logic writing, split_w, upper_w, wait_b;
    logic [3:0] w_lane;
    logic [2:0] w_size;
    logic [1:0] w_burst;
    logic [7:0] w_len;
    wire wide_aw = upstream.awsize == 4;
    assign downstream.awvalid = upstream.awvalid && !writing;
    assign upstream.awready = downstream.awready && !writing;
    assign downstream.awid = upstream.awid;
    assign downstream.awaddr = upstream.awaddr;
    assign downstream.awcache = upstream.awcache;
    assign downstream.awburst = upstream.awburst;
    assign downstream.awsize = wide_aw ? 3'd3 : upstream.awsize;
    assign downstream.awlen = wide_aw ? {upstream.awlen[6:0], 1'b1} : upstream.awlen;
    wire high_w = split_w ? upper_w : w_lane[3];
    assign downstream.wvalid = writing && !wait_b && upstream.wvalid;
    assign downstream.wdata = high_w ? upstream.wdata[127:64] : upstream.wdata[63:0];
    assign downstream.wstrb = high_w ? upstream.wstrb[15:8] : upstream.wstrb[7:0];
    assign downstream.wlast = upstream.wlast && (!split_w || upper_w);
    assign upstream.wready = writing && !wait_b && (!split_w || upper_w) && downstream.wready;
    assign upstream.bvalid = downstream.bvalid;
    assign upstream.bid = downstream.bid;
    assign upstream.bresp = downstream.bresp;
    assign downstream.bready = upstream.bready;
    always_ff @(posedge clock) begin
      if (reset) writing <= 1'b0;
      else if (downstream.awvalid && downstream.awready) begin
        writing <= 1'b1;
        wait_b <= 1'b0;
        split_w <= wide_aw;
        upper_w <= 1'b0;
        w_lane <= upstream.awaddr[3:0];
        w_size <= upstream.awsize;
        w_burst <= upstream.awburst;
        w_len <= upstream.awlen;
      end else if (downstream.wvalid && downstream.wready) begin
        upper_w <= split_w && !upper_w;
        w_lane <= next_lane(w_lane, w_size, w_burst, w_len);
        if (downstream.wlast) wait_b <= 1'b1;
      end else if (downstream.bvalid && downstream.bready) writing <= 1'b0;
    end
    `RAPT_SVA_IMPLY(clock, reset, AXI_SPLIT_AR_SHAPE, upstream.arvalid && wide_ar,
                    upstream.arburst == 2'b01 && !upstream.arlen[7] && ~|upstream.araddr[3:0])
    `RAPT_SVA_IMPLY(clock, reset, AXI_SPLIT_AW_SHAPE, upstream.awvalid && wide_aw,
                    upstream.awburst == 2'b01 && !upstream.awlen[7] && ~|upstream.awaddr[3:0])
  end else begin : g_invalid
    $error("Unsupported AXI conversion");
  end
endmodule
