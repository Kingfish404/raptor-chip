`include "rapt.svh"

// Check the IFU's original read-before-write array contract independently of
// the prediction policy. Include invalidated payloads once a row is known.
module ifu_hint_table_case #(
    parameter int IndexBits = 11,
    parameter int DataBits = 42
) (
    output bit done
);
  localparam int Entries = 1 << IndexBits;
  typedef logic [IndexBits-1:0] index_t;
  typedef logic [DataBits-1:0] data_t;
  bit clock, clear, write_valid;
  index_t read_index, write_index;
  data_t read_data, write_data;
  logic read_valid;
  bit [Entries-1:0] live, known;
  data_t reference[Entries];

  rapt_ifu_hint_table #(
      .IndexBits(IndexBits),
      .DataBits(DataBits)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .clear,
      .read_index,
      .read_valid,
      .read_data,
      .write_valid,
      .write_index,
      .write_data
  );

  task automatic step(input bit invalidate, input index_t rd, input bit we, input index_t wr,
                      input data_t data);
    clear = invalidate;
    read_index = rd;
    write_valid = we;
    write_index = wr;
    write_data = data;
    #1;
    if (dut.payload.ren && dut.payload.wen && dut.payload.raddr == dut.payload.waddr)
      $fatal(1, "SRAM port collision at row %0d", rd);
    clock = 1;
    #1;
    if (read_valid !== live[rd] || (known[rd] && read_data !== reference[rd]))
      $fatal(
          1,
          "%0dx%0d row %0d got %b/%h expected %b/%h",
          Entries,
          DataBits,
          rd,
          read_valid,
          read_data,
          live[rd],
          reference[rd]
      );
    if (invalidate) live = '0;
    else if (we) begin
      reference[wr] = data;
      live[wr] = 1;
      known[wr] = 1;
    end
    clock = 0;
    #1;
  endtask

  initial begin
    clear = 1;
    #1;
    clock = 1;
    #1;
    clock = 0;
    #1;
    // Cold fill, consecutive overwrites and an invalidation on a bypass.
    step(0, 31, 1, 31, '1);
    step(0, 31, 1, 31, 2);
    step(0, 31, 1, 31, 3);
    step(1, 31, 1, 31, 4);
    step(0, 31, 1, 30, 5);
    step(0, 31, 0, 0, 0);
    for (int i = 0; i < Entries; i++) begin
      step(0, index_t'(i), 1, index_t'(i), data_t'({$urandom, $urandom}));
    end
    for (int i = Entries - 1; i >= 0; i--) step(0, index_t'(i), 0, 0, 0);
    repeat (10000) begin
      automatic index_t wr = index_t'($urandom);
      automatic index_t rd = index_t'($urandom);
      automatic int mode = $urandom_range(3);
      case (mode)
        0: rd = wr;
        1: rd = write_index;
        2: wr = write_index;
        default: ;
      endcase
      step($urandom_range(255) == 0, rd, $urandom_range(3) != 0, wr, data_t'({$urandom, $urandom}));
    end
    done = 1;
  end
endmodule

module tb_ifu_hint_table;
  localparam int NarrowBits = `RAPT_XLEN == 64 ? 41 : 40;
  bit [5:0] done;
  for (genvar i = 0; i < 6; i++) begin : g_case
    ifu_hint_table_case #(
        .IndexBits(9 + i / 2),
        .DataBits(NarrowBits + i % 2)
    ) check_table (
        .done(done[i])
    );
  end
  initial begin
    wait (&done);
    $display("PASS: IFU hint RAM RV%0d, all sizes, collisions and clears", `RAPT_XLEN);
    $finish;
  end
endmodule
