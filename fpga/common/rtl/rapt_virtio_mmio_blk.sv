// Modern VirtIO MMIO block device. One direct split queue, one outstanding transaction.
// Preflight the complete chain before touching storage, then replay it one sector at a time.
module rapt_virtio_mmio_blk #(
    parameter int XLEN = `RAPT_XLEN,
    parameter bit BackingAxiMode = 1'b1,
    parameter logic [63:0] BackingBase = 64'h9000_0000,
    parameter logic [63:0] CapacitySectors = 64'd32768,
    parameter bit ReadOnly = 1'b0
) (
    input logic clk,
    input logic reset,
    input logic req_valid_i,
    input logic req_write_i,
    input logic [11:0] req_addr_i,
    input logic [1:0] req_size_i,
    input logic [63:0] req_wdata_i,
    input logic [7:0] req_wstrb_i,
    output logic resp_valid_o,
    output logic [63:0] resp_rdata_o,
    output logic resp_err_o,
    output logic irq_o,
    axi4_if.master dma,
    // One command at a time. READ/WRITE transfer 64 little-endian words per sector.
    output logic blk_cmd_valid_o,
    input logic blk_cmd_ready_i,
    output logic [1:0] blk_cmd_op_o,
    output logic [63:0] blk_cmd_sector_o,
    output logic [15:0] blk_cmd_count_o,
    output logic blk_wdata_valid_o,
    input logic blk_wdata_ready_i,
    output logic [63:0] blk_wdata_o,
    input logic blk_rdata_valid_i,
    output logic blk_rdata_ready_o,
    input logic [63:0] blk_rdata_i,
    input logic blk_resp_valid_i,
    input logic blk_resp_err_i
);
  localparam int Bytes = XLEN / 8;
  localparam int ByteBits = $clog2(Bytes);
  localparam int BurstBits = ByteBits + 3;  // 64 B on RV64, two 32 B halves on RV32
  localparam logic [31:0] Feat0 = 32'h246 | (ReadOnly ? 32'h20 : 32'd0);
  localparam logic [31:0] Feat1 = 32'h3;
  localparam logic [31:0] SizeMax = 65536;
  localparam logic [31:0] SegMax = 64;
  localparam logic [31:0] OpIn = 0, OpOut = 1, OpFlush = 4, OpId = 8;
  localparam logic [1:0] CmdRead = 0, CmdWrite = 1, CmdFlush = 2;
  localparam logic [7:0] Ok = 0, IoErr = 1, Unsupp = 2;
  localparam logic [64:0] BusEnd = 65'd1 << XLEN;
  localparam logic [64:0] DiskEnd = {1'b0, BackingBase} + (65'(CapacitySectors) << 9);

  if (XLEN != 32 && XLEN != 64) begin : gen_bad_width
    initial $error("Unsupported block DMA width");
  end
  if (BackingAxiMode && (BackingBase[5:0] != 0 || |CapacitySectors[63:56] ||
                         DiskEnd > BusEnd || DiskEnd < {1'b0, BackingBase})) begin : gen_bad_disk
    initial $error("Block aperture must be line aligned and fit the DMA address space");
  end

  // Keep guest pointers (including the rings) out of the reserved storage aperture.
  function automatic logic guest_range(input logic [63:0] addr, input logic [31:0] len);
    logic [64:0] limit;
    limit = {1'b0, addr} + 65'(len);
    return limit <= BusEnd &&
        (!BackingAxiMode || limit <= {1'b0, BackingBase} || {1'b0, addr} >= DiskEnd);
  endfunction

  typedef enum logic [4:0] {
    Idle,
    Poll,
    Avail,
    Head,
    Fetch,
    Parse,
    Header,
    Segment,
    Validate,
    Guest,
    GuestDone,
    Backing,
    BackDone,
    SectorDone,
    Complete,
    UsedId,
    UsedLen,
    UsedIdx,
    Published,
    Flags,
    ReadAddr,
    ReadData,
    Prime,
    WriteBus,
    WriteResp,
    StreamCmd,
    StreamData,
    StreamResp,
    Fault
  } state_t;
  state_t state_q, resume_q;

  // MMIO control and queue ownership. The native bus packs words into 64-bit byte lanes.
  logic [31:0] dev_sel_q, drv_sel_q, driver0_q, driver1_q, queue_sel_q;
  logic [8:0] num_q;
  logic [63:0] desc_base_q, driver_base_q, device_base_q;
  logic [7:0] status_q;
  logic [1:0] irq_q;
  logic ready_q, kick_q, reset_pending_q, stop_pending_q;
  logic [15:0] cursor_q, scalar_q;
  wire [7:0] slot = cursor_q[7:0] & (num_q[7:0] - 8'd1);
  wire [63:0] used_elem = device_base_q + 64'd4 + (64'(slot) << 3);
  wire selected = queue_sel_q == 0;
  wire running = ready_q && status_q[3:2] == 2'b11 && status_q[7:6] == 0;
  wire features_ok = driver1_q[0] && !(|(driver0_q & ~Feat0)) && !(|(driver1_q & ~Feat1));
  wire queue_ok = num_q != 0 && desc_base_q[3:0] == 0 && !driver_base_q[0] &&
      device_base_q[1:0] == 0 && guest_range(desc_base_q, 32'(num_q) << 4) &&
      guest_range(driver_base_q, 4 + (32'(num_q) << 1)) &&
      guest_range(device_base_q, 4 + (32'(num_q) << 3));

  wire [31:0] wdata = req_addr_i[2] ? req_wdata_i[63:32] : req_wdata_i[31:0];
  wire reg_write = req_valid_i && req_write_i && req_size_i == 2 &&
      req_addr_i[1:0] == 0 && (req_addr_i[2] ? &req_wstrb_i[7:4] : &req_wstrb_i[3:0]);
  wire resetting = reset_pending_q || (reg_write && req_addr_i == 12'h070 && wdata == 0);
  wire stopping = stop_pending_q || (reg_write && req_addr_i == 12'h044 && selected && !wdata[0]);
  // Never withdraw VALID or leave a partial AXI burst or sector command on a software reset.
  wire busy = state_q inside {ReadAddr, ReadData, WriteBus, WriteResp,
                              StreamCmd, StreamData, StreamResp};
  wire halted = (resetting || stopping) && !busy;
  assign irq_o = |irq_q;
  assign resp_err_o = 1'b0;

  logic [31:0] read_word;
  logic [63:0] read_value;
  always_comb begin
    case (req_addr_i)
      12'h000: read_word = 32'h7472_6976;
      12'h004: read_word = 2;
      12'h008: read_word = 2;
      12'h00c: read_word = 32'h5241_5054;
      12'h010: read_word = dev_sel_q == 0 ? Feat0 : dev_sel_q == 1 ? Feat1 : 0;
      12'h034: read_word = selected ? 256 : 0;
      12'h044: read_word = 32'(selected && ready_q);
      12'h060: read_word = 32'(irq_q);
      12'h070: read_word = 32'(status_q);
      12'h0fc: read_word = 0;  // Static configuration
      default: read_word = 0;
    endcase
    case (req_addr_i[11:3])
      9'h020: read_value = CapacitySectors;
      9'h021: read_value = {SegMax, SizeMax};
      9'h022: read_value = {32'd512, 32'd0};
      default: read_value = req_addr_i[2] ? {read_word, 32'd0} : {32'd0, read_word};
    endcase
  end

  always_ff @(posedge clk) begin
    resp_valid_o <= !reset && (halted || (req_valid_i && !resetting && !stopping));
    resp_rdata_o <= read_value;
    reset_pending_q <= !reset && resetting && busy;
    stop_pending_q <= !reset && stopping && busy;
    if (reset || (resetting && halted)) begin
      dev_sel_q <= '0;
      drv_sel_q <= '0;
      driver0_q <= '0;
      driver1_q <= '0;
      queue_sel_q <= '0;
      num_q <= '0;
      desc_base_q <= '0;
      driver_base_q <= '0;
      device_base_q <= '0;
      ready_q <= 1'b0;
      kick_q <= 1'b0;
      irq_q <= '0;
      status_q <= '0;
    end else begin
      if (state_q == Idle && running) kick_q <= 1'b0;
      if (reg_write) begin
        case (req_addr_i)
          12'h014: dev_sel_q <= wdata;
          12'h020: if (!status_q[3]) begin
            if (drv_sel_q == 0) driver0_q <= wdata;
            if (drv_sel_q == 1) driver1_q <= wdata;
          end
          12'h024: drv_sel_q <= wdata;
          12'h030: queue_sel_q <= wdata;
          12'h038: if (selected && !ready_q) begin
            num_q <= (wdata <= 256 && (wdata & (wdata - 1)) == 0) ? wdata[8:0] : 0;
          end
          12'h044: if (selected && wdata[0] && queue_ok) ready_q <= 1'b1;
          12'h050: if (wdata == 0 && ready_q) kick_q <= 1'b1;
          12'h064: irq_q <= irq_q & ~wdata[1:0];
          12'h070: if (wdata != 0) begin
            status_q <= {wdata[7], status_q[6], wdata[5:0]};
            if (wdata[3] && !features_ok) status_q[3:2] <= 2'b00;
          end
          12'h080: if (selected && !ready_q) desc_base_q[31:0] <= wdata;
          12'h084: if (selected && !ready_q) desc_base_q[63:32] <= wdata;
          12'h090: if (selected && !ready_q) driver_base_q[31:0] <= wdata;
          12'h094: if (selected && !ready_q) driver_base_q[63:32] <= wdata;
          12'h0a0: if (selected && !ready_q) device_base_q[31:0] <= wdata;
          12'h0a4: if (selected && !ready_q) device_base_q[63:32] <= wdata;
          default: ;
        endcase
      end
      if (halted) begin
        ready_q <= 1'b0;
        kick_q <= 1'b0;
      end else if (state_q == Fault) begin
        status_q[6] <= 1'b1;
        irq_q[1] <= 1'b1;
      end else if (state_q == Flags && !scalar_q[0]) irq_q[0] <= 1'b1;
    end
  end

  // Descriptor and request state. Both passes are bounded even if memory changes.
  typedef struct packed {
    logic [15:0] next_idx;
    logic [15:0] flags;
    logic [31:0] len;
    logic [63:0] addr;
  } desc_t;
  desc_t desc_q;
  logic [127:0] header_q;
  wire [31:0] op = header_q[31:0];
  logic [63:0] sector_q, status_addr_q;
  logic [15:0] head_q, index_q;
  logic [8:0] budget_q;
  logic [4:0] skip_q;
  logic [6:0] segments_q;
  logic [22:0] total_q, written_q;  // 64 x 65536 B
  logic [7:0] result_q;
  logic scan_q, invalid_q, flush_q;
  wire has_next = desc_q.flags[0];
  wire writable = desc_q.flags[1];
  wire [31:0] payload_len = desc_q.len - 32'(!has_next);
  wire wide_header = skip_q == 16 && desc_q.len >= 16 && desc_q.addr[ByteBits-1:0] == 0 &&
      desc_q.addr[5:0] <= 48;
  wire [4:0] skip_bytes = scan_q ? (wide_header ? 5'd16 : 5'd1) :
      (desc_q.len < 32'(skip_q) ? desc_q.len[4:0] : skip_q);
  wire [64:0] end_sector = {1'b0, header_q[127:64]} + 65'(total_q[22:9]);
  wire [63:0] disk_addr = BackingBase + (sector_q << 9);

  // A single AXI transaction at a time. AW and W can be accepted in either order.
  logic [XLEN-1:0] addr_q;
  logic [2:0] size_q, last_q, beat_q, lane_q;
  logic [6:0] remain_q, chunk_q;
  logic [31:0] metadata_q;
  logic aw_done_q, w_done_q, read_err_q;
  wire payload = resume_q == GuestDone || resume_q == BackDone;
  wire [ByteBits-1:0] offset = addr_q[ByteBits-1:0];
  wire [15:0] scalar = 16'(dma.rdata >> {offset, 3'b000});
  wire [3:0] room = 4'(Bytes) - 4'(lane_q);
  wire [3:0] take = remain_q < 7'(room) ? remain_q[3:0] : room;
  wire [Bytes-1:0] strobe = ((Bytes'(1) << take) - 1'b1) << lane_q;
  wire [Bytes-1:0] meta_strobe = ((Bytes'(1) << (4'd1 << size_q)) - 1'b1) << offset;
  wire read_fire = dma.rvalid && dma.rready;
  wire read_fault = dma.rresp != 0 || dma.rid != 1 || dma.rlast != (beat_q == last_q);
  wire write_fire = dma.wvalid && dma.wready;
  wire bus_step = payload && (read_fire || write_fire);

  assign dma.arvalid = !reset && state_q == ReadAddr;
  assign dma.araddr = addr_q;
  assign dma.arid = 4'd1;
  assign dma.arlen = 8'(last_q);
  assign dma.arsize = size_q;
  assign dma.arburst = 2'b01;
  assign dma.arcache = 4'b0010;
  assign dma.rready = !reset && state_q == ReadData;

  assign dma.awvalid = !reset && state_q == WriteBus && !aw_done_q;
  assign dma.awaddr = addr_q;
  assign dma.awid = 4'd1;
  assign dma.awlen = 8'(last_q);
  assign dma.awsize = size_q;
  assign dma.awburst = 2'b01;
  assign dma.awcache = 4'b0010;
  assign dma.wvalid = !reset && state_q == WriteBus && !w_done_q;
  assign dma.wlast = beat_q == last_q;
  assign dma.wstrb = payload ? strobe : meta_strobe;
  assign dma.bready = !reset && state_q == WriteResp;

  assign blk_cmd_valid_o = !BackingAxiMode && !reset && state_q == StreamCmd;
  wire [1:0] command = flush_q ? CmdFlush : op == OpOut ? CmdWrite : CmdRead;
  assign blk_cmd_op_o = BackingAxiMode ? 2'd0 : command;
  assign blk_cmd_count_o = BackingAxiMode || flush_q ? 16'd0 : 16'd1;
  assign blk_cmd_sector_o = BackingAxiMode || flush_q ? 64'd0 : sector_q;
  assign blk_wdata_valid_o = !BackingAxiMode && !reset && state_q == StreamData && op == OpOut;
  assign blk_rdata_ready_o = !BackingAxiMode && !reset && state_q == StreamData && op == OpIn;
  wire stream_in = blk_rdata_ready_o && blk_rdata_valid_i;
  wire stream_out = blk_wdata_valid_o && blk_wdata_ready_i;
  wire stream_step = stream_in || stream_out;

  // Word packer: append only useful bytes from each AXI beat. Keep a partial word
  // across burst and descriptor boundaries. Every SRAM write is a complete word.
  logic [63:0] sector_buf[64];
  logic [63:0] partial_q, first_q, second_word;
  logic [8:0] pos_q;
  wire [3:0] step = stream_step ? 4'd8 : take;
  wire word_full = {1'b0, pos_q[2:0]} + step >= 4'd8;
  wire [63:0] keep = (64'd1 << {pos_q[2:0], 3'b000}) - 1'b1;
  wire [63:0] incoming = 64'(dma.rdata >> {lane_q, 3'b000});
  wire [127:0] joined = (128'(incoming) << {pos_q[2:0], 3'b000}) | 128'(partial_q & keep);
  wire fill = payload && read_fire;
  wire store_word = stream_in || (fill && word_full);
  wire [63:0] store_data = stream_in ? blk_rdata_i : joined[63:0];

  // Synchronous two-word read window for unaligned destinations. Advance only
  // when a word is consumed, keeping WDATA stable through arbitrary stalls.
  wire advance = stream_out || (payload && write_fire && word_full);
  wire prime = state_q == Prime;
  wire [5:0] read_idx = pos_q[8:3] + (prime ? 6'd1 : advance ? 6'd2 : 6'd0);
  logic [63:0] mem_q, id_q;
  always_ff @(posedge clk) begin
    if (store_word) sector_buf[pos_q[8:3]] <= store_data;
    if (prime || advance || state_q == Guest || state_q == Backing) begin
      mem_q <= sector_buf[read_idx];
      case (read_idx)
        0: id_q <= 64'h762d_726f_7470_6172;  // "raptor-v"
        1: id_q <= 64'h0000_0000_306b_6c62;  // "blk0"
        default: id_q <= '0;
      endcase
    end
    if (prime || advance) first_q <= second_word;
    if (fill) partial_q <= word_full ? joined[127:64] : joined[63:0];
  end
  assign second_word = op == OpId ? id_q : mem_q;
  wire [XLEN-1:0] outgoing = XLEN'({second_word, first_q} >> {pos_q[2:0], 3'b000});
  assign dma.wdata = payload ? outgoing << {lane_q, 3'b000} :
                               XLEN'(metadata_q) << {offset, 3'b000};
  assign blk_wdata_o = BackingAxiMode ? 64'd0 : first_q;

  // Common launch paths. Partial lines use aligned bus words and masked edge lanes.
  task automatic start_read(input logic [63:0] addr, input logic [2:0] size, input logic [2:0] last,
                            input state_t resume);
    addr_q <= XLEN'(addr);
    size_q <= size;
    last_q <= last;
    beat_q <= 0;
    read_err_q <= 1'b0;
    resume_q <= resume;
    state_q <= ReadAddr;
    if (addr != 64'(XLEN'(addr))) state_q <= Fault;
  endtask

  task automatic write_field(input logic [63:0] addr, input logic [2:0] size,
                             input logic [31:0] data, input state_t resume);
    addr_q <= XLEN'(addr);
    size_q <= size;
    metadata_q <= data;
    last_q <= 0;
    beat_q <= 0;
    aw_done_q <= 1'b0;
    w_done_q <= 1'b0;
    resume_q <= resume;
    state_q <= WriteBus;
    if (addr != 64'(XLEN'(addr))) state_q <= Fault;
  endtask

  task automatic start_chunk(input logic [63:0] addr, input logic [31:0] len, input logic writing,
                             input state_t resume);
    logic [9:0] to_end;
    logic [6:0] count;
    logic [2:0] lane;
    to_end = 10'd512 - 10'(pos_q);
    count = 7'(8 * Bytes) - 7'(addr[BurstBits-1:0]);
    if (to_end < 10'(count)) count = to_end[6:0];
    if (len < 32'(count)) count = len[6:0];
    lane = 3'(addr[ByteBits-1:0]);
    addr_q <= XLEN'(addr) & ~XLEN'(Bytes - 1);
    size_q <= 3'(ByteBits);
    last_q <= 3'((7'(lane) + count - 1'b1) >> ByteBits);
    beat_q <= 0;
    chunk_q <= count;
    remain_q <= count;
    lane_q <= lane;
    read_err_q <= 1'b0;
    aw_done_q <= 1'b0;
    w_done_q <= 1'b0;
    resume_q <= resume;
    state_q <= writing ? Prime : ReadAddr;
    if (addr != 64'(XLEN'(addr))) state_q <= Fault;
  endtask

  // Queue walker and transaction sequencer. Unreset datapath fields are loaded
  // before use. The memory and the two alignment registers need no reset port.
  always_ff @(posedge clk) begin
    if (reset || halted) begin
      state_q <= Idle;
      cursor_q <= '0;
    end else begin
      if (bus_step || stream_step) pos_q <= pos_q + 9'(step);
      if (bus_step) begin
        remain_q <= remain_q - 7'(take);
        lane_q <= 0;
      end
      case (state_q)
        Idle: if (running && kick_q) state_q <= Poll;
        Poll: begin
          if (running) start_read(driver_base_q + 2, 1, 0, Avail);
          else state_q <= Idle;
        end
        Avail: begin
          if (scalar_q == cursor_q) state_q <= Idle;
          else if ((scalar_q - cursor_q) > 16'(num_q)) state_q <= Fault;
          else start_read(driver_base_q + 4 + (64'(slot) << 1), 1, 0, Head);
        end
        Head: begin
          head_q <= scalar_q;
          index_q <= scalar_q;
          budget_q <= num_q;
          scan_q <= 1'b1;
          skip_q <= 16;
          invalid_q <= 1'b0;
          segments_q <= 0;
          total_q <= 0;
          written_q <= 0;
          pos_q <= 0;
          result_q <= Ok;
          state_q <= Fetch;
        end
        Fetch: begin
          if (index_q >= 16'(num_q) || budget_q == 0) state_q <= Fault;
          else begin
            budget_q <= budget_q - 1'b1;
            start_read(desc_base_q + (64'(index_q) << 4), 3'(ByteBits), 3'(16 / Bytes - 1), Parse);
          end
        end
        Parse: begin
          // A normal header takes one burst. The byte path also accepts a
          // header fragmented over several arbitrarily aligned descriptors.
          if (|desc_q.flags[15:2] || !guest_range(desc_q.addr, desc_q.len)) state_q <= Fault;
          else if (skip_q != 0 && desc_q.len != 0) begin
            if (writable) state_q <= Fault;
            else begin
              desc_q.addr <= desc_q.addr + 64'(skip_bytes);
              desc_q.len <= desc_q.len - 32'(skip_bytes);
              skip_q <= skip_q - skip_bytes;
              if (!scan_q) state_q <= Segment;
              else if (wide_header)
                start_read(desc_q.addr, 3'(ByteBits), 3'(16 / Bytes - 1), Header);
              else start_read(desc_q.addr, 0, 0, Header);
            end
          end else state_q <= Segment;
        end
        Header: state_q <= Parse;
        Segment: begin
          // Reserve the final writable byte even if it shares the last IN segment.
          index_q <= desc_q.next_idx;
          if (!has_next && (!writable || desc_q.len == 0 || skip_q != 0)) state_q <= Fault;
          else if (scan_q) begin
            if (payload_len != 0) begin
              if (payload_len > SizeMax || 32'(segments_q) >= SegMax ||
                  writable != (op != OpOut)) invalid_q <= 1'b1;
              else begin
                total_q <= total_q + payload_len[22:0];
                segments_q <= segments_q + 1'b1;
              end
            end
            if (has_next) state_q <= Fetch;
            else begin
              status_addr_q <= desc_q.addr + 64'(payload_len);
              state_q <= Validate;
            end
          end else if (payload_len > 32'(total_q) || (!has_next && payload_len != 32'(total_q)) ||
                       (payload_len != 0 && writable != (op != OpOut))) begin
            // A descriptor changed between preflight and use. Never extend a transfer.
            state_q <= Fault;
          end else begin
            desc_q.len <= payload_len;
            state_q <= Guest;
          end
        end
        Validate: begin
          scan_q <= 1'b0;
          skip_q <= 16;
          budget_q <= num_q;
          index_q <= head_q;
          sector_q <= header_q[127:64];
          desc_q.len <= 0;
          flush_q <= op == OpFlush;
          state_q <= Complete;
          case (op)
            OpIn, OpOut: begin
              if (invalid_q || total_q[8:0] != 0 || end_sector > {1'b0, CapacitySectors} ||
                  (ReadOnly && op == OpOut)) result_q <= IoErr;
              else if (total_q != 0) state_q <= op == OpIn ? Backing : Fetch;
            end
            OpId: begin
              if (invalid_q || total_q != 20) result_q <= IoErr;
              else state_q <= Fetch;
            end
            OpFlush: if (!BackingAxiMode) state_q <= StreamCmd;
            default: result_q <= Unsupp;
          endcase
        end
        Guest: begin
          if (desc_q.len == 0) state_q <= Fetch;
          else start_chunk(desc_q.addr, desc_q.len, op != OpOut, GuestDone);
        end
        GuestDone: begin
          desc_q.addr <= desc_q.addr + 64'(chunk_q);
          desc_q.len <= desc_q.len - 32'(chunk_q);
          total_q <= total_q - 23'(chunk_q);
          if (op != OpOut) written_q <= written_q + 23'(chunk_q);
          if (pos_q == 0 && op == OpOut) state_q <= Backing;
          else if (total_q == 23'(chunk_q)) state_q <= Complete;
          else if (pos_q == 0) begin
            sector_q <= sector_q + 1'b1;
            state_q <= Backing;
          end else state_q <= Guest;
        end
        Backing: begin
          if (BackingAxiMode) begin
            start_chunk(disk_addr + 64'(pos_q), 512, op == OpOut, BackDone);
          end else begin
            resume_q <= BackDone;
            state_q <= op == OpOut ? Prime : StreamCmd;
          end
        end
        BackDone: state_q <= pos_q == 0 ? SectorDone : Backing;
        SectorDone: begin
          if (op == OpOut) sector_q <= sector_q + 1'b1;
          if (op == OpOut && total_q == 0) begin
            // If FLUSH was declined, persistent storage must be write-through.
            flush_q <= 1'b1;
            state_q <= !BackingAxiMode && !driver0_q[9] ? StreamCmd : Complete;
          end else state_q <= Guest;
        end

        // Publish in order, waiting for each write response. Recheck the interrupt
        // mask after used.idx so re-enabling driver callbacks cannot lose a wakeup.
        Complete: write_field(status_addr_q, 0, 32'(result_q), UsedId);
        UsedId: write_field(used_elem, 2, 32'(head_q), UsedLen);
        UsedLen: write_field(used_elem + 4, 2, 32'(written_q) + 1, UsedIdx);
        UsedIdx: write_field(device_base_q + 2, 1, 32'(cursor_q + 16'd1), Published);
        Published: begin
          cursor_q <= cursor_q + 1'b1;
          start_read(driver_base_q, 1, 0, Flags);
        end
        Flags: state_q <= Poll;
        Fault: state_q <= Idle;

        ReadAddr: if (dma.arready) state_q <= ReadData;
        ReadData: if (read_fire) begin
          beat_q <= beat_q + 1'b1;
          case (resume_q)
            Parse: desc_q <= {dma.rdata, desc_q[127:XLEN]};
            Header: begin
              if (size_q == 0) header_q <= {scalar[7:0], header_q[127:8]};
              else header_q <= {dma.rdata, header_q[127:XLEN]};
            end
            default: scalar_q <= scalar;
          endcase
          if (read_fault) read_err_q <= 1'b1;
          if (dma.rlast) begin
            if (read_err_q || read_fault) begin
              result_q <= IoErr;
              state_q <= payload ? Complete : Fault;
            end else state_q <= resume_q;
          end
        end
        Prime: state_q <= !BackingAxiMode && resume_q == BackDone ? StreamCmd : WriteBus;
        WriteBus: begin
          if (dma.awready) aw_done_q <= 1'b1;
          if (write_fire) begin
            if (dma.wlast) w_done_q <= 1'b1;
            else beat_q <= beat_q + 1'b1;
          end
          if ((aw_done_q || dma.awready) && (w_done_q || (write_fire && dma.wlast)))
            state_q <= WriteResp;
        end
        WriteResp: begin
          if (dma.bvalid) begin
            if (dma.bresp != 0 || dma.bid != 1) begin
              result_q <= IoErr;
              state_q <= payload ? Complete : Fault;
            end else state_q <= resume_q;
          end
        end

        // A response may coincide with a command (FLUSH), the last data beat,
        // or arrive later. An early error terminates the current command.
        StreamCmd, StreamData, StreamResp: begin
          if (state_q == StreamCmd && blk_cmd_ready_i) state_q <= flush_q ? StreamResp : StreamData;
          if (state_q == StreamData && stream_step && pos_q == 504) state_q <= StreamResp;
          if (blk_resp_valid_i && (state_q != StreamCmd || blk_cmd_ready_i)) begin
            if (blk_resp_err_i || (!flush_q && state_q != StreamResp &&
                                   !(stream_step && pos_q == 504))) begin
              result_q <= IoErr;
              state_q <= Complete;
            end else state_q <= flush_q ? Complete : SectorDone;
          end
        end
        default: state_q <= Fault;
      endcase
    end
  end
endmodule
