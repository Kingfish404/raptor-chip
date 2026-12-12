module tb_vpu_vrf #(
    parameter int VLEN = 128,
    parameter int BankBits = 64,
    parameter int Banks = 2,
    parameter int RowBits = $clog2(32 * VLEN / BankBits / Banks)
);
  localparam int Rows = 1 << RowBits;
  logic clock = 0;
  logic reset = 1;
  logic [Banks-1:0] rd_valid, rd_ready, rsp_valid, rsp_ready;
  logic [Banks-1:0][RowBits-1:0] rd_row;
  logic [Banks-1:0][BankBits-1:0] rsp_rdata;
  logic [Banks-1:0] wr_valid, wr_ready;
  logic [Banks-1:0][RowBits-1:0] wr_row;
  logic [Banks-1:0][BankBits-1:0] wr_wdata;
  logic [Banks-1:0][BankBits/8-1:0] wr_be;
  logic [BankBits-1:0] model[Banks][Rows];
  logic [Banks-1:0] pending;
  logic [Banks-1:0][BankBits-1:0] expected;
  int reads = 0, writes = 0, stalls = 0, overlaps = 0, raw_stalls = 0;
  int unsigned rng = 32'h6a09e667;
  rapt_vpu_vrf #(
      .VLEN(VLEN),
      .BankBits(BankBits),
      .Banks(Banks),
      .RowBits(RowBits)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .*
  );

  function automatic int unsigned random_word;
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
  endfunction

  task automatic cycle;
    #1;
    for (int b = 0; b < Banks; b++) begin
      logic exp_wr_ready, exp_raw_hazard, exp_rd_ready;
      logic wr_fire, rd_fire;
      if (rsp_valid[b] !== pending[b]) $fatal(1, "bank %0d response ownership", b);
      if (pending[b] && rsp_rdata[b] !== expected[b])
        $fatal(1, "bank %0d data got=%h expected=%h", b, rsp_rdata[b], expected[b]);
      exp_wr_ready = !reset;
      exp_raw_hazard = exp_wr_ready && wr_valid[b] && (rd_row[b] == wr_row[b]);
      exp_rd_ready = !reset && (!pending[b] || rsp_ready[b]) && !exp_raw_hazard;
      if (wr_ready[b] !== exp_wr_ready) $fatal(1, "bank %0d wr_ready mismatch", b);
      if (rd_ready[b] !== exp_rd_ready) $fatal(1, "bank %0d rd_ready mismatch", b);
      if (pending[b] && !rsp_ready[b]) stalls++;
      wr_fire = wr_valid[b] && wr_ready[b];
      rd_fire = rd_valid[b] && rd_ready[b];
      if (rd_valid[b] && exp_raw_hazard && !reset && (!pending[b] || rsp_ready[b])) raw_stalls++;
      if (wr_fire && rd_fire) overlaps++;
      if (reset) begin
        pending[b] = 0;
      end else begin
        if (rd_fire) begin
          expected[b] = model[b][rd_row[b]];
          reads++;
        end
        if (!pending[b] || rsp_ready[b]) pending[b] = rd_fire;
        if (wr_fire) begin
          for (int byte_i = 0; byte_i < BankBits / 8; byte_i++) begin
            if (wr_be[b][byte_i]) model[b][wr_row[b]][byte_i*8+:8] = wr_wdata[b][byte_i*8+:8];
          end
          writes++;
        end
      end
    end
    clock = 1;
    #1;
    clock = 0;
  endtask

  initial begin
    rd_valid = 0;
    rd_row = 0;
    wr_valid = 0;
    wr_row = 0;
    wr_wdata = 0;
    wr_be = 0;
    rsp_ready = 0;
    pending = 0;
    expected = 0;
    // Establish reset before checking registered outputs.
    #1;
    clock = 1;
    #1;
    clock = 0;
    cycle();
    reset = 0;
    // Initialize all bytes via the write port before comparing any read.
    wr_valid = '1;
    wr_be = '1;
    for (int row = 0; row < Rows; row++) begin
      for (int b = 0; b < Banks; b++) begin
        wr_row[b] = RowBits'(row);
        for (int byte_i = 0; byte_i < BankBits / 8; byte_i++)
        wr_wdata[b][byte_i*8+:8] = 8'(random_word());
      end
      cycle();
    end
    wr_valid = 0;
    for (int i = 0; i < 12000; i++) begin
      for (int b = 0; b < Banks; b++) begin
        if (!rd_valid[b] || rd_ready[b]) begin
          rd_valid[b] = (random_word() % 4) != 0;
          rd_row[b] = RowBits'(random_word());
        end
        if (!wr_valid[b] || wr_ready[b]) begin
          wr_valid[b] = (random_word() % 3) != 0;
          wr_row[b] = RowBits'(random_word());
          for (int byte_i = 0; byte_i < BankBits / 8; byte_i++) begin
            wr_wdata[b][byte_i*8+:8] = 8'(random_word());
            wr_be[b][byte_i] = 1'(random_word());
          end
        end
        rsp_ready[b] = (random_word() % 8) == 0;
      end
      cycle();
    end
    // Drain pending requests, then sweep every row.
    rsp_ready = '1;
    wr_valid = 0;
    cycle();
    rd_valid = 0;
    cycle();
    rd_valid = '1;
    for (int row = 0; row < Rows; row++) begin
      for (int b = 0; b < Banks; b++) rd_row[b] = RowBits'(row);
      cycle();
    end
    rd_valid = 0;
    cycle();
    // Reset while responses are stalled drops validity, not SRAM contents.
    rd_valid = '1;
    cycle();
    rsp_ready = 0;
    reset = 1;
    cycle();
    reset = 0;
    rsp_ready = '1;
    cycle();
    rd_valid = 0;
    cycle();
    if (reads < 500 || writes < 500 || stalls < 1000 || overlaps < 500 || raw_stalls < 10)
      $fatal(1, "Insufficient traffic coverage");
    $display(
        "PASS vrf VLEN=%0d BankBits=%0d Banks=%0d reads=%0d writes=%0d overlaps=%0d raw_stalls=%0d",
        VLEN, BankBits, Banks, reads, writes, overlaps, raw_stalls);
    $finish;
  end
endmodule
