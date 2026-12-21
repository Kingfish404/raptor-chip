// Synchronous 1R1W bank with a read-first interface. The logical array is
// the physical SRAM overlaid with the previous edge's pending write. This
// lets a lookup observe the old word on a collision without relying on a
// macro-specific read-during-write mode. Writes may arrive on every edge.
module rapt_bpu_read_first #(
    parameter int AddrBits = 7,
    parameter int DataBits = 48
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    input logic ren,
    input logic [AddrBits-1:0] raddr,
    output logic [DataBits-1:0] rdata,
    input logic wen,
    input logic [AddrBits-1:0] waddr,
    input logic [DataBits-1:0] wdata
);
  // The 128-set BTB has dedicated 32/48/64-bit banks. Smaller BTBs and
  // the ITT share 64-bit shapes. A full-width RV64 ITT also stores its tag.
  localparam int BankAddrBits = AddrBits < 3 ? 3 : AddrBits == 4 ? 5 : AddrBits;
  localparam int BankDataBits = DataBits > 64 ? 80
      : AddrBits == 7 && DataBits <= 32 ? 32 : AddrBits == 7 && DataBits <= 48 ? 48 : 64;
  logic pending_q, bypass_q;
  logic [AddrBits-1:0] addr_q;
  logic [DataBits-1:0] data_q, forwarded_q;
  logic [BankDataBits-1:0] ram_data;
  wire bypass = pending_q && raddr == addr_q;

  // The caller suppresses logical writes at reset and clears validity
  // separately. Payload state, including any write in flight, is unreset.
  always_ff @(posedge clock) begin
    pending_q <= wen;
    if (wen) begin
      addr_q <= waddr;
      data_q <= wdata;
    end
    if (ren) begin
      bypass_q <= bypass;
      if (bypass) forwarded_q <= data_q;
    end
  end

  rapt_sram_1r1w #(
      .ADDR_WIDTH(BankAddrBits),
      .DATA_WIDTH(BankDataBits)
  ) u_ram (
      .sram_ctrl_i,
      .clock,
      .ren(ren && !bypass),
      .raddr(BankAddrBits'(raddr)),
      .rdata(ram_data),
      .wen(pending_q),
      .waddr(BankAddrBits'(addr_q)),
      .wdata(BankDataBits'(data_q)),
      .bwe('1)
  );
  wire unused_padding = ^ram_data;
  assign rdata = bypass_q ? forwarded_q : DataBits'(ram_data);
endmodule
