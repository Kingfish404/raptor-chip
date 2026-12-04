// Run with the default-w4-l2 preset. A resident INCR refill should deliver
// every word in order and sustain one beat per cycle across the bank boundary.
`include "rapt.svh"
`include "rapt_soc_if.svh"
module tb_l2_hit_stream;
  localparam int XLEN = `RAPT_XLEN;
  localparam int IdW = 4;
  localparam int Words = 64 / (XLEN / 8);
  localparam logic [XLEN-1:0] Base = XLEN'('h80000100);
  logic clock = 1'b0, reset = 1'b1;
  always #5 clock = ~clock;
  axi4_if #(.XLEN(XLEN)) axi_s ();
  axi4_if #(.XLEN(XLEN)) axi_m ();

  rapt_l2 dut (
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
      .release_mask_i(1'b0),
      .release_last_i(1'b0),
      .release_ready_o(),
      .release_ack_o(),
      .l1d_writeback_pending_i(1'b0),
      .probe_window_o()
  );
  `include "tb_common.svh"
  `include "tb_l2_axi_tasks.svh"

  function automatic logic [XLEN-1:0] word_data(input int word_index);
    return XLEN'(64'hac_dc_f0_0d_17_00_00_00) ^ XLEN'(word_index);
  endfunction

  task automatic check_beat(input int word_index);
    check(axi_s.rvalid && axi_s.rid == 4'h8 && axi_s.rresp == 0, "missing resident beat");
    check(axi_s.rdata == word_data(word_index), "resident read selected the wrong bank word");
    check(axi_s.rlast == (word_index == Words - 1), "incorrect resident burst length");
    check(!axi_m.arvalid, "resident line triggered an outer refill");
  endtask

  function automatic logic [XLEN-1:0] miss_data(input int word_index);
    return XLEN'(64'h55_aa_33_cc_19_00_00_00) ^ XLEN'(word_index);
  endfunction

  initial begin
    logic [IdW-1:0] id;
    logic [XLEN-1:0] addr;
    logic [7:0] len;
    int hit_beats, hit_cycles, miss_beats;
    init_l2_axi(1'b1);
    tick(4);
    reset = 1'b0;
    for (int c = 0; c < 1200 && !axi_s.awready; c++) tick(1);
    send_l2_ar(Base, 4'h8);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Base && len == 8'(Words - 1), "incorrect cold refill");
    for (int w = 0; w < Words; w++) return_l2_downstream_r(id, word_data(w), w == Words - 1);
    tick(64);
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf, 3'($clog2(XLEN / 8)));
    for (int c = 0; c < 64 && !axi_s.rvalid; c++) tick(1);
    for (int w = 0; w < Words; w++) begin
      check_beat(w);
      if (w == Words / 2 - 1) begin
        axi_s.rready = 1'b0;
        repeat (3) begin
          tick(1);
          check_beat(w);
        end
        axi_s.rready = 1'b1;
      end
      tick(1);
    end
    check(!axi_s.rvalid, "duplicate final beat");

    // Phase 2: stream a resident INCR hit on Base while an unrelated miss on
    // another set keeps ms_busy asserted and delivers concurrent SinkD beats.
    send_l2_ar(Base + XLEN'('h10040), 4'h9);
    accept_l2_downstream_ar(id, addr, len);
    check(addr == Base + XLEN'('h10040) && len == 8'(Words - 1), "incorrect concurrent miss");
    check(dut.ms_busy, "expected ms_busy during unrelated miss");
    send_l2_ar_len(Base, 4'h8, 8'(Words - 1), 2'b01, 4'hf, 3'($clog2(XLEN / 8)));
    for (int c = 0; c < 64 && !axi_s.rvalid; c++) tick(1);
    hit_beats = 0;
    hit_cycles = 0;
    miss_beats = 0;
    while (hit_beats < Words && hit_cycles < 64) begin
      if (axi_s.rvalid && axi_s.rid == 4'h8) begin
        check_beat(hit_beats);
        hit_beats++;
      end
      // Inject a SinkD beat mid-stream to exercise stream_sinkd_conflict.
      if (hit_beats == 2 && miss_beats == 0) begin
        axi_m.rvalid = 1'b1;
        axi_m.rid = id;
        axi_m.rdata = miss_data(0);
        axi_m.rresp = 2'b00;
        axi_m.rlast = 1'b0;
      end else if (axi_m.rvalid && axi_m.rready) begin
        axi_m.rvalid = 1'b0;
        miss_beats++;
      end
      tick(1);
      if (axi_m.rvalid && axi_m.rready) begin
        axi_m.rvalid = 1'b0;
        miss_beats++;
      end
      hit_cycles++;
    end
    check(hit_beats == Words, "resident hit under ms_busy did not complete");
    check(hit_cycles <= Words + 4, "stream_hit did not stream under ms_busy");
    // Hold axi_s.rready low while completing remaining outer beats so we observe
    // the single-beat response for the unrelated miss cleanly.
    axi_s.rready = 1'b0;
    while (miss_beats < Words) begin
      return_l2_downstream_r(id, miss_data(miss_beats), miss_beats == Words - 1);
      miss_beats++;
    end
    for (int c = 0; c < 64 && !(axi_s.rvalid && axi_s.rid == 4'h9); c++) tick(1);
    check(axi_s.rvalid && axi_s.rid == 4'h9 && axi_s.rdata == miss_data(0) && axi_s.rlast,
          "unrelated miss returned corrupt data after stream_hit");
    axi_s.rready = 1'b1;
    tick(1);
    $display("PASS: RV%0d resident line (%0d beats) + stream_hit under ms_busy (%0d cycles)", XLEN,
             Words, hit_cycles);
    $finish;
  end
endmodule
