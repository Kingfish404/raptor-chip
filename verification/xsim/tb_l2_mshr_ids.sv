`include "rapt.svh"
`include "rapt_soc_if.svh"

// Exercise the last normal slot, its secondary list, and the shared AXI ID
// namespace at the full L2 boundary. The debug master owns outer ID 7.
module tb_l2_mshr_ids;
  localparam int XLEN  = `RAPT_XLEN;
  localparam int IdW   = 4;
  localparam int Slots = `RAPT_L2_NORMAL_MSHRS;
  localparam int DataW = `RAPT_MEM_DATA_W;
  localparam int Bytes = DataW / 8;
  localparam int Words = 64 / Bytes;
  typedef logic [XLEN-1:0] addr_t;
  localparam addr_t Base = addr_t'(32'h8000_0000);
  localparam addr_t Last = Base + addr_t'((Slots - 1) * 64);
  logic clock = 0, reset = 1;
  always #5 clock = ~clock;
  axi4_if #(.XLEN(XLEN)) axi_s ();
  axi4_if #(.XLEN(XLEN)) axi_m ();

  rapt_l2 #(
      .Inclusive(1'b0)
  ) dut (
      .clock,
      .reset,
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .axi_s,
      .axi_m,
      .cbo_inval_i(1'b0),
      .cbo_block_i('0),
      .probe_valid_o(),
      .probe_addr_o(),
      .probe_ready_i(1'b0),
      .probe_release_valid_i(1'b0),
      .probe_release_addr_i('0),
      .probe_release_data_i('0),
      .probe_release_ready_o(),
      .release_valid_i(1'b0),
      .release_addr_i('0),
      .release_data_i('0),
      .release_has_data_i(1'b0),
      .release_mask_i('0),
      .release_last_i(1'b0),
      .release_ready_o(),
      .release_ack_o(),
      .l1d_writeback_pending_i(1'b0),
      .probe_window_o()
  );

  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  logic [IdW-1:0] refill_ids[Slots];
  logic [15:0] seen;
  logic bypass, bypass_seen;
  localparam addr_t Device = addr_t'(32'h1000_0000);

  typedef logic [DataW-1:0] beat_t;
  function automatic beat_t payload(input addr_t addr);
    return ~beat_t'(addr);
  endfunction

  always @(posedge clock) begin
    if (reset) {seen, bypass_seen} <= '0;
    else begin
      if (axi_m.arvalid) check(axi_m.arid != 7, "issued a read with the debug SBA ID");
      if (axi_s.rvalid && axi_s.rready) begin
        check(axi_s.rlast && axi_s.rresp == 0, "incorrect scalar response");
        if (bypass) begin
          check(!bypass_seen && axi_s.rid == 8 && axi_s.rdata == payload(Device),
                "remapped direct response");
          bypass_seen <= 1;
        end else begin
          check(!seen[axi_s.rid], "duplicate response");
          if (axi_s.rid == 3) begin
            check(axi_s.rdata == payload(Last + addr_t'(Bytes)), "wrong secondary word");
          end else begin
            check(axi_s.rid >= 8 && int'(axi_s.rid) < 8 + Slots, "unexpected upstream ID");
            check(axi_s.rdata == payload(Base + addr_t'(axi_s.rid[2:0]) * 64),
                  "wrong primary word");
          end
        end
        seen[axi_s.rid] <= 1'b1;
      end
    end
  end

  initial begin
    logic [IdW-1:0] id;
    addr_t addr;
    logic [7:0] len;
    init_l2_axi(1);
    bypass = 0;
    tick(4);
    reset = 0;
    for (int c = 0; c < 1200 && !axi_s.awready; c++) tick(1);

    // Hold all R beats while filling the normal slots. The upstream IDs
    // are deliberately different from the indices used for refills.
    for (int s = 0; s < Slots; s++) begin
      send_l2_ar(Base + addr_t'(s * 64), IdW'(s + 8));
      accept_l2_downstream_ar(id, addr, len);
      check(addr == Base + addr_t'(s * 64) && len == 8'(Words - 1), "incorrect refill");
      for (int p = 0; p < s; p++) check(id != refill_ids[p], "refill ID reused");
      if (s == 7) check(id == 8, "slot seven must issue on outer ID 8");
      refill_ids[s] = id;
    end
    check(&dut.ms_slot_valid[Slots-1:0], "normal table did not fill");
    send_l2_ar(Last + addr_t'(Bytes), 4'd3);
    check(dut.ms_secondary_queue_valid[Slots-1], "lost high-slot secondary");

    // Drain in reverse order so the remapped ID is live with all other reads.
    for (int s = Slots - 1; s >= 0; s--) begin
      for (int w = 0; w < Words; w++) begin
        return_l2_downstream_r(refill_ids[s], payload(Base + addr_t'(s * 64 + w * Bytes)),
                               w == Words - 1);
      end
    end
    tick(64);
    check(!dut.ms_busy && !axi_m.arvalid && seen[3] && &seen[8+:Slots], "missing response");

    // The next uncached request is entitled to ID 8 in its own right.
    bypass = 1;
    send_l2_ar(Device, 4'd8, 4'b0);
    accept_l2_downstream_ar(id, addr, len);
    check(id == 8 && addr == Device && len == 0, "remapped direct read");
    return_l2_downstream_r(id, payload(Device), 1);
    tick(8);
    check(bypass_seen && !axi_s.rvalid && !dut.ms_busy, "uncached response stalled");
    $display("PASS: RV%0d L2 %0d refill IDs, high-slot secondary and direct ID 8", XLEN, Slots);
    $finish;
  end
endmodule
