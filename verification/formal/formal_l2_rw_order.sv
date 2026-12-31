// All AXI inputs and state elements are cut to independent symbolic values.
// Check the actual combinational grants, including the bank selected by the SRAM.
`include "rapt.svh"
`include "rapt_soc_if.svh"
module formal_l2_rw_order (
    input logic clock,
    arvalid,
    awvalid,
    wvalid,
    rready,
    bready,
    wlast,
    input logic [`RAPT_XLEN-1:0] araddr,
    awaddr,
    input logic [`RAPT_MEM_DATA_W-1:0] wdata,
    input logic [7:0] arlen,
    awlen,
    input logic [3:0] arid,
    awid,
    arcache,
    awcache,
    input logic [2:0] arsize,
    awsize,
    input logic [1:0] arburst,
    awburst,
    input logic [`RAPT_MEM_DATA_W/8-1:0] wstrb,
    input logic outer_arready,
    outer_awready,
    outer_wready,
    outer_rvalid,
    outer_bvalid,
    outer_rlast,
    input logic [3:0] outer_rid,
    outer_bid,
    input logic cbo_inval,
    wb_pending,
    input logic [`RAPT_XLEN-1:6] cbo_block,
    input logic [1:0] outer_rresp,
    outer_bresp,
    input logic [`RAPT_MEM_DATA_W-1:0] outer_rdata
);
  localparam int BankBits = `RAPT_MEM_DATA_W == 128 ? 1 : 2;
  localparam int WriteSlots = `RAPT_L2_WBUF_DEPTH;
  localparam int Xlen = `RAPT_XLEN;
  axi4_if #(.XLEN(Xlen)) axi_s ();
  axi4_if #(.XLEN(Xlen)) axi_m ();
  assign axi_s.arvalid = arvalid;
  assign axi_s.awvalid = awvalid;
  assign axi_s.wvalid = wvalid;
  assign axi_s.rready = rready;
  assign axi_s.bready = bready;
  assign axi_s.wlast = wlast;
  assign axi_s.araddr = araddr;
  assign axi_s.awaddr = awaddr;
  assign axi_s.wdata = wdata;
  assign axi_s.arlen = arlen;
  assign axi_s.awlen = awlen;
  assign axi_s.arid = arid;
  assign axi_s.awid = awid;
  assign axi_s.arcache = arcache;
  assign axi_s.awcache = awcache;
  assign axi_s.arsize = arsize;
  assign axi_s.awsize = awsize;
  assign axi_s.arburst = arburst;
  assign axi_s.awburst = awburst;
  assign axi_s.wstrb = wstrb;
  assign axi_m.arready = outer_arready;
  assign axi_m.awready = outer_awready;
  assign axi_m.wready = outer_wready;
  assign axi_m.rvalid = outer_rvalid;
  assign axi_m.bvalid = outer_bvalid;
  assign axi_m.rlast = outer_rlast;
  assign axi_m.rid = outer_rid;
  assign axi_m.bid = outer_bid;
  assign axi_m.rresp = outer_rresp;
  assign axi_m.bresp = outer_bresp;
  assign axi_m.rdata = outer_rdata;
  rapt_l2 #(
      .Inclusive(0)
  ) dut (
      .clock,
      .reset(1'b0),
      .axi_s,
      .axi_m,
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .cbo_inval_i(cbo_inval),
      .cbo_block_i(cbo_block),
      .probe_ready_i(1'b0),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i('0),
      .release_last_i(1'b0),
      .l1d_writeback_pending_i(wb_pending),
      .probe_valid_o(),
      .probe_addr_o(),
      .probe_window_o(),
      .probe_release_ready_o(),
      .release_ready_o(),
      .release_ack_o()
  );
  always_comb begin
    assert (dut.WbufDepth == WriteSlots);
    for (int i = 0; i < WriteSlots; i++) begin
      if (axi_s.arready && dut.u_write_ctrl.wbuf[i].busy) begin
        assert (dut.u_write_ctrl.wbuf[i].posted && dut.u_write_ctrl.wbuf[i].lookup_ready
                && dut.u_write_ctrl.wbuf[i].lookup_hit);
        assert (dut.u_write_ctrl.wbuf[i].addr[6+:`RAPT_L2_LEN] != axi_s.araddr[6+:`RAPT_L2_LEN]);
      end
    end
  end
  always_comb begin
    if (axi_s.awvalid && axi_s.awready && (dut.hit_valid || dut.rs_rvalid)) begin
      assert (axi_s.awlen == 0 && axi_s.awcache[0]);
      assert (axi_s.awaddr[6+:`RAPT_L2_LEN] != dut.r_idx_q);
      assert (!dut.dir_demand_read_valid && !dut.ms_busy);
      if (dut.hit_valid) assert (dut.dir_lookup_hold_valid);
    end
    assert (!dut.dir_write_clients && !dut.probe_window_o);
    if (dut.ms_alloc_invalidate) begin
      assert (!dut.w_hit_update && !dut.burst_hit_update && !dut.cache_install);
      assert (!dut.release_dir_write_fire && !dut.cbo_exact_invalidate);
    end
    if (dut.stream_hit && dut.w_hit_update) begin
      assert (BankBits'(int'(dut.bank_write_word) / (64 / Xlen))
              != dut.stream_next_chunk[BankBits-1:0]);
    end
    if (dut.stream_hit && dut.bank_sinkd_valid)
      assert (dut.bank_sinkd_chunk[BankBits-1:0] != dut.stream_next_chunk[BankBits-1:0]);
    if (dut.ar_before_aw) begin
      assert (!dut.aw_bypassed_q && axi_s.awaddr[6+:`RAPT_L2_LEN] != axi_s.araddr[6+:`RAPT_L2_LEN]);
    end
    // While a CBO waits, no request is accepted, also no announced L1D writeback.
    if (dut.cbo_busy) assert (!axi_s.arready && !axi_s.awready);
    if (dut.cbo_candidate) begin
      assert (!dut.any_write_in_flight && dut.b_count == 0);
      assert (!dut.ms_busy && !dut.rs_rvalid && !dut.cache_install);
    end
    if (dut.ms_late_response_issue) begin
      assert (dut.ms_collector_slot == dut.ms_late_response_slot);
      assert (dut.hit_capture_addr_valid && dut.hit_capture_addr == dut.ms_retire_addr);
      assert (dut.hit_capture_len_valid && dut.hit_capture_len == dut.ms_retire_len);
      assert (!dut.ms_retire_valid && !dut.r_idle_ar_take);
    end
    cover (dut.cbo_candidate && wb_pending);
    cover (dut.ms_late_response_issue);
    cover (dut.ar_before_aw && axi_s.arvalid && axi_s.awvalid && axi_s.arready);
    cover (dut.aw_during_hit && axi_s.awvalid && axi_s.awready);
    cover (dut.stream_put_conflict && dut.hit_valid && dut.w_hit_update);
    cover (axi_s.arready && dut.any_write_in_flight);
    cover (dut.ms_alloc_invalidate && dut.any_write_in_flight);
    cover (dut.stream_hit && dut.w_hit_update);
  end
endmodule
