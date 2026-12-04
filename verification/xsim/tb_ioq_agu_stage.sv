`include "rapt.svh"
module tb_ioq_agu_stage;
  localparam int Xlen = `RAPT_XLEN;
  localparam int Entries = 4;
  logic clock = 0, reset = 1, flush = 0, retire = 0;
  always #5 clock = ~clock;
  logic [Entries-1:0] valid, base_ready, is_store;
  logic [1:0] head;
  logic alloc_valid[2], zero_flag[2], alloc_addr_valid[2], granted[2];
  logic [1:0] alloc_index[2];
  logic [1:0][5:0] sources[2];
  logic [11:0] imm[Entries], zero_imm[2];
  logic [Xlen-1:0] alloc_addr[2], value[2], stored[Entries], addr[Entries];
  logic [5:0] read_tag[2];
  logic [Entries-1:0] prepared, ready;
  localparam int PmaModes = Xlen == 64 ? 8 : 1;
  wire [PmaModes-1:0][Entries-1:0] cacheable;

  for (genvar p = 0; p < 2; p++) begin : g_port
    assign value[p] = Xlen'(32'h80000000) + Xlen'(read_tag[p]);
    assign zero_flag[p] = 1'b0;
    assign zero_imm[p] = '0;
  end
  rapt_ioq_operands #(
      .Entries(Entries),
      .Slots(2),
      .ReadPorts(2),
      .Xlen(Xlen),
      .StoreValues(3),
      .PointerMasking(Xlen == 64)
  ) dut (
      .clock,
      .reset,
      .flush,
      .cancel_mask('0),
      .entry_valid(valid),
      .is_store,
      .head,
      .retire,
      .retire_second(1'b0),
      .alloc_valid,
      .alloc_is_store(zero_flag),
      .alloc_index,
      .alloc_sources(sources),
      .alloc_addr_valid,
      .alloc_addr,
      .alloc_base_ready(zero_flag),
      .alloc_immediate(zero_imm),
      .immediate(imm),
      .base_ready,
      .data_ready('0),
      .base_wake('0),
      .data_wake('0),
      .needs_data('0),
      .relay_valid(1'b0),
      .relay_index('0),
      .relay_addr('0),
      .base_source(),
      .data_source(),
      .read_address(read_tag),
      .read_value(value),
      .read_valid(granted),
      .addr_storage(stored),
      .addr,
      .addr_ready(ready),
      .addr_cacheable(cacheable),
      .prepared,
      .stored_prepared_o(),
      .head_data_ready(),
      .head_data()
  );
  `include "tb_common.svh"

  task automatic check_pma(input int slot, input logic [Xlen-1:0] raw);
    logic [63:0] effective;
    for (int m = 0; m < PmaModes; m++) begin
      effective = rapt_pkg::mask_pointer(64'(raw), 2'(m >> 1), 1'(m));
      check(cacheable[m][slot] == rapt_pkg::addr_cacheable(Xlen'(effective)),
            "PMA classification disagrees with the selected pointer mask");
    end
  endtask

  initial begin
    valid = '0;
    head = 0;
    base_ready = '1;
    is_store = 4'b0010;
    imm[0] = 12'hfff;
    imm[1] = 12'h7ff;
    for (int s = 0; s < 2; s++) begin
      alloc_valid[s] = 0;
      alloc_index[s] = 2'(s);
      sources[s] = {6'd0, 6'(4 + s)};
      alloc_addr_valid[s] = 0;
      alloc_addr[s] = '0;
      granted[s] = 1;
    end
    tick(1);
    reset = 0;
    alloc_valid[0] = 1;
    alloc_valid[1] = 1;
    tick(1);
    valid = 4'b0011;
    alloc_valid[0] = 0;
    alloc_valid[1] = 0;
    #1;
    check(read_tag[0] == 4 && read_tag[1] == 5, "load/store PRF arbitration");
    check(prepared == 0, "AGU consumed an unregistered read");
    tick(1);
    check(ready == 4'b0011, "registered operands missed the first resident issue cycle");
    check(addr[0] == Xlen'(32'h80000003) && addr[1] == Xlen'(32'h80000804),
          "result ownership or immediate sign extension changed");
    check_pma(0, addr[0]);
    check_pma(1, addr[1]);
    retire = 1;
    tick(1);
    valid[0] = 0;
    retire = 0;
    #1;
    check(!prepared[0] && ready[1] && stored[1] == addr[1], "retire corrupted a surviving owner");

    // Reuse slot zero with an unresolved base, then flush on its PRF grant.
    alloc_valid[0] = 1;
    sources[0][0] = 17;
    tick(1);
    alloc_valid[0] = 0;
    valid[0] = 1;
    flush = 1;
    tick(1);
    flush = 0;
    valid = 0;
    #1;
    check(prepared == 0, "flush retained an AGU result");
    alloc_valid[0] = 1;
    alloc_addr_valid[0] = 1;
    alloc_addr[0] = Xlen'(32'h80004000);
    tick(1);
    valid[0] = 1;
    alloc_valid[0] = 0;
    tick(1);
    check(ready[0] && addr[0] == alloc_addr[0], "stale AGU result overwrote a new allocation");
    if (Xlen == 64) begin
      alloc_valid[0] = 1;
      for (int t = 0; t < 4; t++) begin
        case (t)
          0: alloc_addr[0] = Xlen'(64'habcd_0000_8000_0040);
          1: alloc_addr[0] = Xlen'(64'hac00_0000_8000_0040);
          2: alloc_addr[0] = Xlen'(64'h01ff_ffff_8000_0040);
          3: alloc_addr[0] = Xlen'(64'habcd_0000_1000_0000);
        endcase
        tick(1);
        check_pma(0, addr[0]);
      end
    end
    $display("PASS: RV%0d dual AGU result bypass, signed immediate, retire, flush and reuse", Xlen);
    $finish;
  end
endmodule
