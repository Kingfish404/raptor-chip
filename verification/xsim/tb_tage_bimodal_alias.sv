`include "rapt.svh"

module tb_tage_bimodal_alias;
  localparam int PcBits = `RAPT_PC_BITS_OF(`RAPT_XLEN);
  localparam logic [PcBits-1:0] TakenPc = PcBits'(32'h80080000);
  localparam logic [PcBits-1:0] OtherPc = TakenPc + PcBits'('h1000);
  logic clock = 0, reset, update_en, update_taken;
  logic [PcBits-1:0] raddr, update_pc;
  logic rd_taken, aux_taken, request_aux_taken;

  rapt_bpu_tage #(
      .BIM_LEN(10),
      .IDX_LEN(7),
      .AuxPositions(2)
  ) dut (
      .clock,
      .reset,
      .ren(1'b1),
      .raddr,
      .r_ghr('0),
      .r_phr('0),
      .rd_taken,
      .update_en,
      .update_pc,
      .update_ghr('0),
      .update_phr('0),
      .update_taken,
      .update_mispred(1'b0),
      .init(1'b0),
      .aux_pc(raddr),
      .aux_position(4'd1),
      .request_aux_position(4'd1),
      .aux_ghr('0),
      .aux_phr('0),
      .aux_taken,
      .request_aux_taken
  );

  task automatic step;
    #1;
    clock = 1;
    #1;
    clock = 0;
    #1;
  endtask

  task automatic check_direction(input logic [PcBits-1:0] pc, input bit expected);
    raddr = pc;
    step();
    if (rd_taken !== expected) $fatal(1, "primary prediction pc=%h expected=%b", pc, expected);
    // Position one is four bytes after the packet PC.
    raddr = pc - PcBits'(4);
    step();
    if (aux_taken !== expected || request_aux_taken !== expected)
      $fatal(1, "positional prediction pc=%h expected=%b", pc, expected);
  endtask

  initial begin
    reset = 1;
    update_en = 0;
    update_pc = TakenPc;
    update_taken = 0;
    raddr = TakenPc;
    step();
    reset = 0;
    update_en = 1;
    // Leave the tagged tables unallocated. Equal page offsets exercise the
    // base index and the common high PC bit exercises query truncation.
    for (int i = 0; i < 4; i++) begin
      update_pc = TakenPc;
      update_taken = 1;
      step();
      update_pc = OtherPc;
      update_taken = 0;
      step();
    end
    update_en = 0;
    check_direction(TakenPc, 1);
    check_direction(OtherPc, 0);
    $display("PASS: TAGE bimodal primary and positional page aliases");
    $finish;
  end
endmodule
