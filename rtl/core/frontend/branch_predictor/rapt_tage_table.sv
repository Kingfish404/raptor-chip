// Positional queries use consecutive halfword PCs XORed with one history hash.
// Their low index bits therefore name distinct banks, even across a row boundary.
module rapt_tage_table #(
    parameter int IndexBits = 10,
    parameter int DataBits = 11,
    parameter int ReadPorts = 3,
    parameter bit Positional = 1'b1
) (
    input logic clock,
    input logic [IndexBits-1:0] read_pc,
    read_index[ReadPorts],
    output logic [DataBits-1:0] read_data[ReadPorts],
    input logic write_valid,
    input logic [IndexBits-1:0] write_index,
    input logic [DataBits-1:0] write_data,
    output logic [DataBits-1:0] write_old_data
);
  localparam int BankBits = $clog2(ReadPorts);
  if (Positional && BankBits > 0 && BankBits < IndexBits) begin : g_positional
    localparam int Banks   = 1 << BankBits;
    localparam int RowBits = IndexBits - BankBits;
    wire [IndexBits-1:0] hash = read_index[0] ^ read_pc;
    wire [RowBits-1:0] pc_row = read_pc[IndexBits-1:BankBits];
    wire [RowBits-1:0] next_row = (pc_row + 1'b1) ^ hash[IndexBits-1:BankBits];
    logic [DataBits-1:0] bank_data[Banks];
    // Retirement reads the write address before the edge. Keep this address
    // independent of the positional hash and the prediction bank count.
    logic [DataBits-1:0] bank_old[Banks];
    assign write_old_data = bank_old[write_index[BankBits-1:0]];
    for (genvar b = 0; b < Banks; b++) begin : g_bank
      logic [DataBits-1:0] words[1<<RowBits];
      wire [BankBits-1:0] pc_low = BankBits'(b) ^ hash[BankBits-1:0];
      wire wrap = pc_low < read_pc[BankBits-1:0];
      wire [RowBits-1:0] row = wrap ? next_row : read_index[0][IndexBits-1:BankBits];
      assign bank_data[b] = words[row];
      assign bank_old[b] = words[write_index[IndexBits-1:BankBits]];
      always_ff @(posedge clock) begin
        if (write_valid && write_index[BankBits-1:0] == BankBits'(b))
          words[write_index[IndexBits-1:BankBits]] <= write_data;
      end
    end
    for (genvar r = 0; r < ReadPorts; r++) begin : g_read
      assign read_data[r] = bank_data[read_index[r][BankBits-1:0]];
    end
  end else begin : g_independent
    logic [DataBits-1:0] words[1<<IndexBits];
    for (genvar r = 0; r < ReadPorts; r++) begin : g_read
      assign read_data[r] = words[read_index[r]];
    end
    always_ff @(posedge clock) if (write_valid) words[write_index] <= write_data;
    assign write_old_data = words[write_index];
    wire unused_pc = ^read_pc;
  end
endmodule
