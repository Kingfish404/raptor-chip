// L2 data array: four single-port SRAM banks (depth = 2^(SetBits+4) x 64b).
// A 128-bit chunk selects an adjacent pair of physical banks with a
// common row and grant. The two rows and physical line layout are fixed.
// Bank priority is SinkC > SourceC > live SinkD > buffered line write
// > SourceD-write > SourceD-read. A displaced buffered beat retries.
module rapt_l2_data_array #(
    parameter int SetBits = 10,
    parameter int ChunkW = 64
) (
    input rapt_pkg::sram_ctrl_t sram_ctrl_i,
    input logic clock,
    input logic reset,
    input logic read_valid,
    input logic read_all_chunks,
    output logic read_ready,
    input logic [SetBits-1:0] read_set,
    input logic [2:0] read_way,
    input logic [2:0] read_chunk,
    output logic read_result_valid,
    output logic [511:0] read_line_data,
    input logic source_c_read_valid,
    output logic source_c_read_ready,
    input logic [SetBits-1:0] source_c_read_set,
    input logic [2:0] source_c_read_way,
    input logic [2:0] source_c_read_chunk,
    output logic source_c_result_valid,
    output logic [ChunkW-1:0] source_c_read_data,
    input logic sink_d_write_valid,
    output logic sink_d_write_ready,
    input logic [SetBits-1:0] sink_d_write_set,
    input logic [2:0] sink_d_write_way,
    input logic [2:0] sink_d_write_chunk,
    input logic [ChunkW-1:0] sink_d_write_data,
    input logic [ChunkW/8-1:0] sink_d_write_mask,
    input logic write_line_valid,
    output logic write_line_busy,
    input logic [SetBits-1:0] write_line_set,
    input logic [2:0] write_line_way,
    input logic [511:0] write_line_data,
    input logic priority_write_valid,
    input logic [SetBits-1:0] priority_write_set,
    input logic [2:0] priority_write_way,
    input logic [2:0] priority_write_chunk,
    input logic [ChunkW-1:0] priority_write_data,
    input logic [ChunkW/8-1:0] priority_write_mask,
    input logic write_word_valid,
    output logic write_word_ready,
    input logic [SetBits-1:0] write_word_set,
    input logic [2:0] write_word_way,
    input logic [2:0] write_word_chunk,
    input logic [ChunkW-1:0] write_word_data,
    input logic [ChunkW/8-1:0] write_word_mask
);
  localparam int Banks = 256 / ChunkW;
  localparam int BankBits = $clog2(Banks);
  localparam int Slices = ChunkW / 64;
  logic line_active, read_pending, read_first_pending, read_full_q;
  logic [SetBits-1:0] line_set_q;
  logic [2:0] line_way_q;
  logic [BankBits:0] line_chunk_q;
  logic [BankBits-1:0] line_chunk;
  logic [Banks-1:0] line_request, line_fire, sink_d_request;
  logic [511:0] line_data_q;
  logic [255:0] read_first_q;
  logic [ChunkW-1:0] bank_rdata[Banks];
  logic line_issue;
  logic read_no_conflict, scalar_fire, full_start, full_finish;
  logic [SetBits+3:0] line_row, priority_row, word_row, read_row, source_c_row, sink_d_row;
  logic source_c_fire;
  logic [BankBits-1:0] source_c_chunk_q;
  logic [ChunkW-1:0] source_c_hold_q;

  assign line_issue = write_line_valid || line_active;
  assign line_chunk = line_active ? line_chunk_q[BankBits-1:0] : '0;
  assign line_request = line_issue ? (Banks'(1) << line_chunk[BankBits-1:0]) : '0;
  assign sink_d_request = sink_d_write_valid ? (Banks'(1) << sink_d_write_chunk[BankBits-1:0]) : '0;
  assign write_line_busy = line_active;
  assign line_row = line_active ? {line_way_q, line_set_q, line_chunk_q[BankBits]}
                                : {write_line_way, write_line_set, 1'b0};
  for (genvar bank = 0; bank < Banks; bank++) begin : g_line_grant
    assign line_fire[bank] = line_request[bank]
        && !(priority_write_valid && priority_write_chunk[BankBits-1:0] == BankBits'(bank))
        && !(source_c_read_valid && source_c_read_chunk[BankBits-1:0] == BankBits'(bank))
        && !sink_d_request[bank];
  end
  assign word_row = {write_word_way, write_word_set, write_word_chunk[BankBits]};
  assign priority_row = {priority_write_way, priority_write_set, priority_write_chunk[BankBits]};
  assign read_row = {read_way, read_set, read_all_chunks ? read_pending : read_chunk[BankBits]};
  assign source_c_row = {source_c_read_way, source_c_read_set, source_c_read_chunk[BankBits]};
  assign sink_d_row = {sink_d_write_way, sink_d_write_set, sink_d_write_chunk[BankBits]};
  assign source_c_read_ready = !(priority_write_valid
      && priority_write_chunk[BankBits-1:0] == source_c_read_chunk[BankBits-1:0]);
  assign source_c_fire = source_c_read_valid && source_c_read_ready;
  assign source_c_read_data = source_c_result_valid ? bank_rdata[source_c_chunk_q]
                                                    : source_c_hold_q;
  assign sink_d_write_ready = !(priority_write_valid
      && priority_write_chunk[BankBits-1:0] == sink_d_write_chunk[BankBits-1:0])
      && !(source_c_read_valid
           && source_c_read_chunk[BankBits-1:0] == sink_d_write_chunk[BankBits-1:0]);
  assign write_word_ready = !line_request[write_word_chunk[BankBits-1:0]]
      && !sink_d_request[write_word_chunk[BankBits-1:0]]
      && !(source_c_read_valid
           && source_c_read_chunk[BankBits-1:0] == write_word_chunk[BankBits-1:0])
      && !(priority_write_valid
           && priority_write_chunk[BankBits-1:0] == write_word_chunk[BankBits-1:0]);
  assign read_no_conflict = !(read_all_chunks && line_issue)
      && !line_request[read_chunk[BankBits-1:0]]
      && !(sink_d_write_valid && (read_all_chunks
                                  || sink_d_write_chunk[BankBits-1:0] == read_chunk[BankBits-1:0]))
      && !(source_c_read_valid && (read_all_chunks
          || source_c_read_chunk[BankBits-1:0] == read_chunk[BankBits-1:0]))
      && !(priority_write_valid && (read_all_chunks
          || priority_write_chunk[BankBits-1:0] == read_chunk[BankBits-1:0]))
      && !(write_word_valid && (read_all_chunks
                                || write_word_chunk[BankBits-1:0] == read_chunk[BankBits-1:0]));
  // For a line read, ready marks the second row access. The first row is
  // fetched while ready is low and held until the second row can be fetched.
  assign read_ready = read_pending
      ? read_valid && read_all_chunks && read_no_conflict
      : !read_all_chunks && read_no_conflict;
  assign scalar_fire = read_valid && !read_all_chunks && !read_pending && read_ready;
  assign full_start = read_valid && read_all_chunks && !read_pending && read_no_conflict;
  assign full_finish = read_valid && read_all_chunks && read_pending && read_ready;

`ifdef RAPT_ASSERT_EN
  always_ff @(posedge clock) begin
    if (!reset) begin
      assert (!(line_active && write_line_valid))
      else $fatal(1, "BOOM L2 line install overlapped another line install");
    end
  end
`endif

  always_ff @(posedge clock) begin
    if (reset) begin
      line_active <= 1'b0;
      read_pending <= 1'b0;
      read_first_pending <= 1'b0;
      read_result_valid <= 1'b0;
      source_c_result_valid <= 1'b0;
      read_full_q <= 1'b0;
    end else begin
      source_c_result_valid <= source_c_fire;
      if (source_c_fire) source_c_chunk_q <= source_c_read_chunk[BankBits-1:0];
      if (source_c_result_valid) source_c_hold_q <= bank_rdata[source_c_chunk_q];
      if (write_line_valid) begin
        line_set_q   <= write_line_set;
        line_way_q   <= write_line_way;
        line_data_q  <= write_line_data;
        line_active  <= 1'b1;
        line_chunk_q <= line_fire[0] ? (BankBits+1)'(1) : '0;
      end else if (line_active) begin
        if (line_fire[line_chunk_q[BankBits-1:0]]) begin
          if (&line_chunk_q) line_active <= 1'b0;
          else line_chunk_q <= line_chunk_q + 1'b1;
        end
      end
      if (!read_valid) read_pending <= 1'b0;
      else if (full_start) read_pending <= 1'b1;
      else if (full_finish) read_pending <= 1'b0;
      if (read_first_pending) begin
        for (int bank = 0; bank < Banks; bank++)
        read_first_q[bank*ChunkW+:ChunkW] <= bank_rdata[bank];
        read_first_pending <= 1'b0;
      end
      if (full_start) read_first_pending <= 1'b1;
      read_result_valid <= scalar_fire || full_finish;
      if (scalar_fire) begin
        read_full_q <= 1'b0;
      end else if (full_finish) begin
        read_full_q <= 1'b1;
      end
    end
  end

  // Each grant controls one logical bank. The physical RAMs below share
  // the row address and enable, with independent per-byte write enables.
  logic [Banks-1:0] bank_en, bank_wen;
  logic [SetBits+3:0] bank_addr[Banks];
  logic [ChunkW-1:0] payload[Banks];
  logic [ChunkW/8-1:0] mask[Banks];
  for (genvar bank = 0; bank < Banks; bank++) begin : g_write_chunk
    logic priority_wen, sink_d_wen, line_wen, word_wen;
    logic [ChunkW-1:0] line_bank_data;
    assign priority_wen = priority_write_valid
        && priority_write_chunk[BankBits-1:0] == BankBits'(bank);
    assign sink_d_wen = sink_d_request[bank] && sink_d_write_ready;
    assign line_wen = line_fire[bank];
    assign word_wen = write_word_valid && write_word_ready
        && write_word_chunk[BankBits-1:0] == BankBits'(bank);
    assign bank_wen[bank] = priority_wen || sink_d_wen || line_wen || word_wen;
    assign line_bank_data = line_active
        ? (line_chunk_q[BankBits]
            ? line_data_q[256+bank*ChunkW+:ChunkW] : line_data_q[bank*ChunkW+:ChunkW])
        : write_line_data[bank*ChunkW+:ChunkW];
    assign payload[bank] = priority_wen ? priority_write_data
        : sink_d_wen ? sink_d_write_data : line_wen ? line_bank_data : write_word_data;
    assign mask[bank] = priority_wen ? priority_write_mask
        : sink_d_wen ? sink_d_write_mask : line_wen ? '1 : write_word_mask;
    wire read_this_bank = scalar_fire && read_chunk[BankBits-1:0] == BankBits'(bank);
    wire evict_this_bank = source_c_fire && source_c_read_chunk[BankBits-1:0] == BankBits'(bank);
    assign bank_en[bank] = full_start || full_finish || read_this_bank
        || evict_this_bank || bank_wen[bank];
    assign bank_addr[bank] = bank_wen[bank] ? (priority_wen ? priority_row
        : sink_d_wen ? sink_d_row : line_wen ? line_row : word_row)
        : evict_this_bank ? source_c_row : read_row;
  end

  for (genvar physical = 0; physical < 4; physical++) begin : g_bank
    localparam int Bank  = physical / Slices;
    localparam int Slice = physical % Slices;
    rapt_sram_1rw #(
        .ADDR_WIDTH(SetBits + 4),
        .DATA_WIDTH(64),
        .INST_ID(200 + physical),
        .USE_BWE(1),
        .PREFER_URAM(1)
    ) u_data_sram (
        .sram_ctrl_i(sram_ctrl_i),
        .clock,
        .en(bank_en[Bank]),
        .wen(bank_wen[Bank]),
        .addr(bank_addr[Bank]),
        .rdata(bank_rdata[Bank][Slice*64+:64]),
        .wdata(payload[Bank][Slice*64+:64]),
        .bwe(mask[Bank][Slice*8+:8])
    );
  end

  for (genvar bank = 0; bank < Banks; bank++) begin : g_read_chunk
    assign read_line_data[bank*ChunkW+:ChunkW] = read_full_q
        ? read_first_q[bank*ChunkW+:ChunkW] : bank_rdata[bank];
    assign read_line_data[256+bank*ChunkW+:ChunkW] = bank_rdata[bank];
  end
endmodule
