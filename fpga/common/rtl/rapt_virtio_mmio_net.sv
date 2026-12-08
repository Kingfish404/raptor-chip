// OASIS VirtIO 1.2 Modern (VERSION=2, DEVICE_ID=1) virtio-mmio NIC with
// hardware Split-Virtqueue AXI4-DMA engine. Advertises VIRTIO_F_VERSION_1 (32),
// VIRTIO_F_ACCESS_PLATFORM (33, enabling unmodified Linux non-coherent Zicbom
// DMA sync), VIRTIO_NET_F_MTU (3), VIRTIO_NET_F_MAC (5), and VIRTIO_NET_F_STATUS (16).
// Uses an RxSlots-frame SDP BRAM RX ring and cache-line-aligned AXI4 INCR
// payload bursts (up to 64 B per transaction) for both TX and RX.
module rapt_virtio_mmio_net #(
    parameter int XLEN = `RAPT_XLEN,
    parameter logic [47:0] LocalMac = 48'h0105_5041_5202,  // 02:52:41:50:05:01 LE
    parameter bit FilterUnicast = 1'b0,
    parameter int RxSlots = 8
) (
    input logic clk,
    input logic reset,
    input logic link_up_i,
    // Synchronous MMIO slave port (0x1000_2000..0x1000_2fff, offset [11:0])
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
    // AXI4 DMA master toward system RAM / DDR
    axi4_if.master dma,
    // Ethernet frame RX/TX byte streams (no FCS, raw L2 frame)
    input logic [7:0] rx_axis_tdata_i,
    input logic rx_axis_tvalid_i,
    input logic rx_axis_tlast_i,
    output logic rx_axis_tready_o,
    output logic [7:0] tx_axis_tdata_o,
    output logic tx_axis_tvalid_o,
    output logic tx_axis_tlast_o,
    input logic tx_axis_tready_i
);
  localparam int Bytes = XLEN / 8;
  localparam int ByteBits = $clog2(Bytes);
  localparam int LineBytes = 64;
  localparam int LineBits = $clog2(LineBytes);
  localparam int LineWords = LineBytes / Bytes;
  localparam int WordIdxBits = $clog2(LineWords);
  localparam int RxSlotBits = $clog2(RxSlots);
  localparam int MaxFrame = 1536;
  localparam int VirtioHdrBytes = 12;
  localparam int QueueNumMax = 256;

  // VirtIO feature bits
  localparam logic [31:0] FeatWord0 = (32'd1 << 3) | (32'd1 << 5) | (32'd1 << 16);
  localparam logic [31:0] FeatWord1 = (32'd1 << 0) | (32'd1 << 1);

  // VirtIO status & descriptor flags
  localparam logic [15:0] NetMtu = 1500;
  localparam logic [15:0] DescFlagNext = 16'h0001;

  // Per-queue state: queue 0 = RX, queue 1 = TX
  logic [31:0] dev_feat_sel_q, drv_feat_sel_q;
  logic [31:0] drv_feat_q[2];
  logic [31:0] queue_sel_q;
  logic [15:0] q_num_q[2];
  logic q_ready_q[2];
  logic [63:0] q_desc_q[2], q_driver_q[2], q_device_q[2];
  logic [15:0] q_last_avail_q[2], q_used_idx_q[2];
  logic tx_kick_q;
  logic reset_pending_q, stop_queue_pending_q;
  logic link_up_q;
  logic [31:0] config_generation_q;
  logic [7:0] status_q;
  logic [1:0] int_status_q;
  logic resp_valid_q;
  logic [63:0] resp_rdata_q;

  assign resp_valid_o = resp_valid_q;
  assign resp_rdata_o = resp_rdata_q;
  assign resp_err_o   = 1'b0;
  assign irq_o        = |int_status_q;

  // Internal RX multi-frame ring (RxSlots x 2 KiB SDP BRAM) & 2 KiB TX frame buffer
  logic [7:0] rx_pkt_buf [0:(RxSlots*2048)-1];
  logic [7:0] tx_pkt_buf [0:2047];
  logic [7:0] rx_buf_rdata_q, tx_buf_rdata_q;
  logic [7:0] rx_dst_mac_q[0:4];

  logic [RxSlotBits:0] rx_wr_ptr_q, rx_rd_ptr_q;
  logic [11:0] rx_slot_len_q [0:RxSlots-1];
  logic [11:0] rx_cap_len_q;
  logic rx_drop_q;

  wire [RxSlotBits:0] rx_count = rx_wr_ptr_q - rx_rd_ptr_q;
  wire rx_full = rx_count == (RxSlotBits + 1)'(RxSlots);
  wire rx_empty = rx_wr_ptr_q == rx_rd_ptr_q;
  wire [RxSlotBits-1:0] rx_wr_slot = rx_wr_ptr_q[RxSlotBits-1:0];
  wire [RxSlotBits-1:0] rx_rd_slot = rx_rd_ptr_q[RxSlotBits-1:0];
  wire [11:0] rx_pkt_len_cur = rx_slot_len_q[rx_rd_slot];

  assign rx_axis_tready_o = !reset && !rx_full;

  // Extract 32-bit aligned MMIO write value from 64-bit bus lane
  wire [11:0] reg_aligned = {req_addr_i[11:2], 2'b00};
  wire [31:0] wdata32 = req_addr_i[2] ? req_wdata_i[63:32] : req_wdata_i[31:0];
  wire qsel_valid = queue_sel_q < 32'd2;
  wire qsel_bit = queue_sel_q[0];

  logic [63:0] mmio_read_val;
  always_comb begin
    mmio_read_val = 64'd0;
    // The native bus extracts the addressed byte lanes on both RV32 and RV64.
    if (req_addr_i[11:3] == 9'h020) begin
      mmio_read_val = {15'd0, link_up_q, LocalMac};
    end else if (req_addr_i[11:3] == 9'h021) begin
      mmio_read_val = {32'd0, NetMtu, 16'd0};
    end else begin
      automatic logic [31:0] r32 = 32'd0;
      case (reg_aligned)
        12'h000: r32 = 32'h74726976;  // "virt"
        12'h004: r32 = 32'd2;         // Modern VirtIO MMIO v2
        12'h008: r32 = 32'd1;         // VirtIO Net
        12'h00c: r32 = 32'h52415054;  // "RAPT"
        12'h010: r32 = (dev_feat_sel_q == 32'd0) ? FeatWord0
                     : (dev_feat_sel_q == 32'd1) ? FeatWord1 : 32'd0;
        12'h034: r32 = qsel_valid ? 32'(QueueNumMax) : 32'd0;
        12'h044: r32 = qsel_valid ? {31'b0, q_ready_q[qsel_bit]} : 32'd0;
        12'h060: r32 = {30'b0, int_status_q};
        12'h070: r32 = {24'b0, status_q};
        12'h0fc: r32 = config_generation_q;
        default: r32 = 32'd0;
      endcase
      mmio_read_val = req_addr_i[2] ? {r32, 32'd0} : {32'd0, r32};
    end
  end

  // Split-Virtqueue DMA engine FSM
  typedef enum logic [4:0] {
    DmaIdle,
    // The avail ring only requires two-byte alignment.
    DmaReadAvailIdx,
    DmaWaitAvailIdx,
    // Read avail.ring[slot] (2B)
    DmaReadAvailRing,
    DmaWaitAvailRing,
    // Read 16-byte virtq_desc in four 32-bit reads (works identically on RV32 & RV64)
    DmaReadDesc,
    DmaWaitDesc,
    // TX payload burst read from guest RAM -> line staging -> tx_pkt_buf -> tx_axis
    DmaTxReadMem,
    DmaTxWaitMem,
    DmaTxDrainBuf,
    DmaTxStreamOut,
    // RX header+payload pack from rx_pkt_buf -> line staging -> burst write to guest RAM
    DmaRxPackBuf,
    DmaRxWriteAw,
    DmaRxWriteW,
    DmaRxWriteB,
    DmaDropRx,
    // Used ring update: write used.ring[slot].{id,len}, then used.idx
    DmaUsedElem,
    DmaWriteUsedElemAw,
    DmaWriteUsedElemW,
    DmaWriteUsedElemB,
    DmaWriteUsedIdxAw,
    DmaWriteUsedIdxW,
    DmaWriteUsedIdxB,
    DmaReadAvailFlags,
    DmaWaitAvailFlags
  } dma_state_t;

  dma_state_t st_q;
  logic active_tx_q;  // 1 = TX queue (1), 0 = RX queue (0)
  logic [15:0] head_idx_q;
  logic [15:0] descs_left_q;
  logic [1:0] desc_word_idx_q;
  logic [31:0] desc_words_q[4];
  logic [63:0] cur_buf_addr_q;
  logic [31:0] cur_buf_rem_q;
  logic [15:0] cur_desc_flags_q, cur_desc_next_q;
  logic [15:0] tx_skip_hdr_q;
  logic [11:0] tx_frame_len_q, tx_stream_pos_q, tx_stream_len_q;
  logic tx_streaming_q;
  logic [12:0] rx_total_len_q, rx_copied_q;
  logic [1:0] used_step_q;
  logic [63:0] dma_addr_q;
  logic [7:0] dma_len_q;
  logic [2:0] dma_size_q;
  logic [XLEN-1:0] dma_wdata_q;
  logic [Bytes-1:0] dma_wstrb_q;

  // Shared 64-byte cache-line burst staging buffer (used by TX or RX payload DMA)
  logic [XLEN-1:0] burst_data_q [0:LineWords-1];
  logic [Bytes-1:0] burst_strb_q [0:LineWords-1];
  logic [WordIdxBits-1:0] burst_beat_q, burst_last_q;
  logic [LineBits:0] burst_bytes_q, burst_pos_q;
  logic [ByteBits-1:0] burst_lane0_q;
  logic burst_err_q;

  wire driver_ok = status_q[2] && status_q[3] && !status_q[6] && !status_q[7];
  wire features_valid = drv_feat_q[1][0] && ((drv_feat_q[0] & ~FeatWord0) == 0)
                     && ((drv_feat_q[1] & ~FeatWord1) == 0);
  wire rx_live = driver_ok && q_ready_q[0] && q_num_q[0] != 16'd0;
  wire tx_can_run = driver_ok && q_ready_q[1] && tx_kick_q && !tx_streaming_q;
  wire rx_can_run = rx_live && !rx_empty;

  wire [15:0] active_qnum = q_num_q[active_tx_q];
  wire [63:0] active_desc_base = q_desc_q[active_tx_q];
  wire [63:0] active_drv_base  = q_driver_q[active_tx_q];
  wire [63:0] active_dev_base  = q_device_q[active_tx_q];
  wire [15:0] active_last_avail = q_last_avail_q[active_tx_q];
  wire [15:0] active_used_idx   = q_used_idx_q[active_tx_q];
  // Split virtqueue sizes are powers of two, so ring slots wrap with a mask.
  wire [15:0] avail_slot = active_last_avail & (active_qnum - 16'd1);
  wire [15:0] used_slot  = active_used_idx & (active_qnum - 16'd1);

  // Helper to shift AXI rdata down by byte offset
  function automatic logic [31:0] shift_rdata32(input logic [XLEN-1:0] raw,
                                                input logic [63:0] addr);
    logic [ByteBits-1:0] off;
    off = addr[ByteBits-1:0];
    return 32'(raw >> (int'(off) * 8));
  endfunction

  // Compute bytes in the current cache-line chunk (1..LineBytes)
  function automatic logic [LineBits:0] calc_chunk_bytes(input logic [63:0] addr,
                                                         input logic [31:0] rem);
    logic [LineBits:0] to_end;
    to_end = (LineBits + 1)'(LineBytes) - {1'b0, addr[LineBits-1:0]};
    if (rem < 32'(to_end)) return (LineBits + 1)'(rem[LineBits:0]);
    return to_end;
  endfunction

  // Compute AXI burst length (beats - 1) for a cache-line-bounded chunk
  function automatic logic [WordIdxBits-1:0] calc_burst_last(input logic [63:0] addr,
                                                             input logic [LineBits:0] nbytes);
    logic [LineBits:0] end_span;
    end_span = (LineBits + 1)'(addr[ByteBits-1:0]) + nbytes - (LineBits + 1)'(1);
    return end_span[LineBits-1:ByteBits];
  endfunction

  // RX source byte: first 12 bytes are virtio_net_hdr_v1 (num_buffers = 1 at [11:10]),
  // followed by captured Ethernet frame bytes.
  function automatic logic [7:0] rx_source_byte(input logic [12:0] pos, input logic [7:0] pkt_b);
    if (pos < 13'd10) return 8'h00;
    if (pos == 13'd10) return 8'h01;  // num_buffers = 1 (LE low byte)
    if (pos == 13'd11) return 8'h00;  // num_buffers = 1 (LE high byte)
    return pkt_b;
  endfunction

  wire [12:0] rx_prefetch_pos = (st_q == DmaRxPackBuf) ? (rx_copied_q + 13'd1) : rx_copied_q;
  wire [10:0] rx_buf_raddr = (rx_prefetch_pos >= 13'(VirtioHdrBytes))
      ? 11'(rx_prefetch_pos - 13'(VirtioHdrBytes)) : 11'd0;

  // Drive AXI4 DMA master signals strictly from registered transaction state
  wire ar_state = (st_q == DmaReadAvailIdx) || (st_q == DmaReadAvailRing)
               || (st_q == DmaReadDesc) || (st_q == DmaTxReadMem) || (st_q == DmaReadAvailFlags);
  wire r_state  = (st_q == DmaWaitAvailIdx) || (st_q == DmaWaitAvailRing)
               || (st_q == DmaWaitDesc) || (st_q == DmaTxWaitMem) || (st_q == DmaWaitAvailFlags);
  wire aw_state = (st_q == DmaRxWriteAw) || (st_q == DmaWriteUsedElemAw)
               || (st_q == DmaWriteUsedIdxAw);
  wire w_state  = (st_q == DmaRxWriteW) || (st_q == DmaWriteUsedElemW)
               || (st_q == DmaWriteUsedIdxW);
  wire b_state  = (st_q == DmaRxWriteB) || (st_q == DmaWriteUsedElemB)
               || (st_q == DmaWriteUsedIdxB);

  assign dma.arvalid = !reset && ar_state;
  assign dma.araddr  = XLEN'(dma_addr_q);
  assign dma.arid    = 4'd1;
  assign dma.arlen   = dma_len_q;
  assign dma.arsize  = dma_size_q;
  assign dma.arburst = 2'b01;
  assign dma.arcache = 4'b0010;
  assign dma.rready  = !reset && r_state;

  assign dma.awvalid = !reset && aw_state;
  assign dma.awaddr  = XLEN'(dma_addr_q);
  assign dma.awid    = 4'd1;
  assign dma.awlen   = dma_len_q;
  assign dma.awsize  = dma_size_q;
  assign dma.awburst = 2'b01;
  assign dma.awcache = 4'b0010;

  assign dma.wvalid  = !reset && w_state;
  assign dma.wdata   = (st_q == DmaRxWriteW) ? burst_data_q[burst_beat_q] : dma_wdata_q;
  assign dma.wstrb   = (st_q == DmaRxWriteW) ? burst_strb_q[burst_beat_q] : dma_wstrb_q;
  assign dma.wlast   = (st_q == DmaRxWriteW) ? (burst_beat_q == burst_last_q) : 1'b1;
  assign dma.bready  = !reset && b_state;

  wire reg_write = req_valid_i && req_write_i && req_size_i == 2'd2 &&
                   (req_addr_i[1:0] == 0) &&
                   ((req_addr_i[2] ? req_wstrb_i[7:4] : req_wstrb_i[3:0]) == 4'hf);
  wire resetting = reset_pending_q || (reg_write && reg_aligned == 12'h070 && wdata32 == 0);
  wire stop_queue = stop_queue_pending_q ||
                    (reg_write && reg_aligned == 12'h044 && qsel_valid && !wdata32[0]);
  // Finish the already presented AXI transaction (including all burst beats) before
  // acknowledging a stop or reset.
  wire dma_boundary = !(ar_state || aw_state || w_state) &&
                      (!r_state || (dma.rvalid && dma.rlast)) &&
                      (!b_state || dma.bvalid);
  wire reset_done = resetting && dma_boundary;
  wire stop_active = stop_queue && qsel_bit == active_tx_q;
  wire stop_done = stop_queue && (!stop_active || dma_boundary);

  // TX drain helpers (burst_data_q -> tx_pkt_buf at 1 byte/cycle)
  wire [LineBits:0] tx_drain_off = (LineBits + 1)'(burst_lane0_q) + burst_pos_q;
  wire [WordIdxBits-1:0] tx_drain_word = tx_drain_off[LineBits-1:ByteBits];
  wire [ByteBits-1:0] tx_drain_lane = tx_drain_off[ByteBits-1:0];
  wire [7:0] tx_buf_wdata = 8'(burst_data_q[tx_drain_word] >> {tx_drain_lane, 3'b000});

  // The complete frame is local before transmission. A guest reset can return
  // while the MAC is stalled and the frame can still finish on the shared mux.
  assign tx_axis_tvalid_o = !reset && tx_streaming_q;
  assign tx_axis_tdata_o = tx_buf_rdata_q;
  assign tx_axis_tlast_o = tx_stream_pos_q + 12'd1 == tx_stream_len_q;
  wire [10:0] tx_buf_raddr = (st_q == DmaTxStreamOut) ? 11'd0
      : (tx_axis_tvalid_o && tx_axis_tready_i) ? 11'(tx_stream_pos_q + 12'd1)
      : tx_stream_pos_q[10:0];
  wire tx_buf_we = !reset && !reset_done && !(stop_active && stop_done)
      && (st_q == DmaTxDrainBuf);
  always_ff @(posedge clk) begin
    if (tx_buf_we) tx_pkt_buf[tx_frame_len_q[10:0]] <= tx_buf_wdata;
    tx_buf_rdata_q <= tx_pkt_buf[tx_buf_raddr];
  end

  wire rx_flush = resetting || !rx_live || (stop_queue && !qsel_bit);
  wire rx_buf_we = !reset && !rx_flush && !rx_full && rx_axis_tvalid_i && rx_axis_tready_o
      && !rx_drop_q && rx_cap_len_q < 12'(MaxFrame);
  always_ff @(posedge clk) begin
    if (rx_buf_we) rx_pkt_buf[{rx_wr_slot, rx_cap_len_q[10:0]}] <= rx_axis_tdata_i;
    rx_buf_rdata_q <= rx_pkt_buf[{rx_rd_slot, rx_buf_raddr}];
  end

  always_ff @(posedge clk) begin
    if (reset) begin
      tx_streaming_q <= 1'b0;
      tx_stream_len_q <= '0;
      tx_stream_pos_q <= '0;
    end else if (st_q == DmaTxStreamOut && !resetting && !stop_active) begin
      tx_streaming_q <= 1'b1;
      tx_stream_len_q <= tx_frame_len_q;
      tx_stream_pos_q <= '0;
    end else if (tx_axis_tvalid_o && tx_axis_tready_i) begin
      tx_stream_pos_q <= tx_stream_pos_q + 12'd1;
      if (tx_axis_tlast_o) tx_streaming_q <= 1'b0;
    end
  end

  // RX multi-frame ring capture and DMA release
  always_ff @(posedge clk) begin
    if (reset) begin
      rx_wr_ptr_q <= '0;
      rx_rd_ptr_q <= '0;
      rx_cap_len_q <= '0;
      rx_drop_q <= 1'b0;
      for (int s = 0; s < RxSlots; s++) rx_slot_len_q[s] <= '0;
    end else if (rx_flush) begin
      rx_wr_ptr_q <= '0;
      rx_rd_ptr_q <= '0;
      rx_cap_len_q <= '0;
      if (rx_axis_tvalid_i && rx_axis_tready_o) rx_drop_q <= !rx_axis_tlast_i;
      else if (rx_cap_len_q != 0) rx_drop_q <= 1'b1;
    end else begin
      // Push side: capture Ethernet frame into rx_wr_slot
      if (!rx_full && rx_axis_tvalid_i && rx_axis_tready_o) begin
        if (!rx_drop_q && rx_cap_len_q < 12'(MaxFrame)) begin
          if (rx_cap_len_q < 12'd5) rx_dst_mac_q[rx_cap_len_q[2:0]] <= rx_axis_tdata_i;
          rx_cap_len_q <= rx_cap_len_q + 12'd1;
          if (FilterUnicast && rx_cap_len_q == 12'd5 && !rx_dst_mac_q[0][0]
              && {rx_axis_tdata_i, rx_dst_mac_q[4], rx_dst_mac_q[3],
                  rx_dst_mac_q[2], rx_dst_mac_q[1], rx_dst_mac_q[0]} != LocalMac) begin
            rx_drop_q <= 1'b1;
          end
        end else begin
          rx_drop_q <= 1'b1;
        end
        if (rx_axis_tlast_i) begin
          if (!rx_drop_q && (rx_cap_len_q + 12'd1) >= 12'd14
              && (rx_cap_len_q + 12'd1) <= 12'(MaxFrame)) begin
            rx_slot_len_q[rx_wr_slot] <= rx_cap_len_q + 12'd1;
            rx_wr_ptr_q <= rx_wr_ptr_q + (RxSlotBits + 1)'(1);
          end
          rx_cap_len_q <= '0;
          rx_drop_q <= 1'b0;
        end
      end

      // Pop side: release rx_rd_slot when DMA finishes or drops the head frame
      if (!rx_empty) begin
        if (st_q == DmaDropRx) begin
          rx_rd_ptr_q <= rx_rd_ptr_q + (RxSlotBits + 1)'(1);
        end else if (st_q == DmaWriteUsedIdxB && dma.bvalid && dma.bready && !active_tx_q) begin
          rx_rd_ptr_q <= rx_rd_ptr_q + (RxSlotBits + 1)'(1);
        end else if (st_q == DmaWaitAvailIdx && dma.rvalid && dma.rready && !active_tx_q) begin
          automatic logic [31:0] hdr32 = shift_rdata32(dma.rdata, dma_addr_q);
          // If guest RX ring has no available buffers yet, drop packet so MAC RX does not wedge
          if (hdr32[15:0] == q_last_avail_q[0]) begin
            rx_rd_ptr_q <= rx_rd_ptr_q + (RxSlotBits + 1)'(1);
          end
        end
      end
    end
  end

  // Unified MMIO + Virtqueue DMA state machine (single procedural writer per state reg)
  always_ff @(posedge clk) begin
    if (reset || reset_done) begin
      reset_pending_q <= 1'b0;
      stop_queue_pending_q <= 1'b0;
      link_up_q <= link_up_i;
      config_generation_q <= '0;
      tx_kick_q <= 1'b0;
      dev_feat_sel_q <= '0;
      drv_feat_sel_q <= '0;
      drv_feat_q[0] <= '0;
      drv_feat_q[1] <= '0;
      queue_sel_q <= '0;
      for (int q = 0; q < 2; q++) begin
        q_num_q[q] <= '0;
        q_ready_q[q] <= 1'b0;
        q_desc_q[q] <= '0;
        q_driver_q[q] <= '0;
        q_device_q[q] <= '0;
        q_last_avail_q[q] <= '0;
        q_used_idx_q[q] <= '0;
      end
      status_q <= '0;
      int_status_q <= '0;
      resp_valid_q <= !reset;
      resp_rdata_q <= '0;
      st_q <= DmaIdle;
      active_tx_q <= 1'b0;
      head_idx_q <= '0;
      descs_left_q <= '0;
      desc_word_idx_q <= '0;
      for (int i = 0; i < 4; i++) desc_words_q[i] <= '0;
      cur_buf_addr_q <= '0;
      cur_buf_rem_q <= '0;
      cur_desc_flags_q <= '0;
      cur_desc_next_q <= '0;
      tx_skip_hdr_q <= '0;
      tx_frame_len_q <= '0;
      rx_total_len_q <= '0;
      rx_copied_q <= '0;
      used_step_q <= '0;
      dma_addr_q <= '0;
      dma_len_q <= '0;
      dma_size_q <= '0;
      dma_wdata_q <= '0;
      dma_wstrb_q <= '0;
      for (int w = 0; w < LineWords; w++) begin
        burst_data_q[w] <= '0;
        burst_strb_q[w] <= '0;
      end
      burst_beat_q <= '0;
      burst_last_q <= '0;
      burst_bytes_q <= '0;
      burst_pos_q <= '0;
      burst_lane0_q <= '0;
      burst_err_q <= 1'b0;
    end else begin
      reset_pending_q <= resetting;
      stop_queue_pending_q <= stop_queue && !stop_done;
      resp_valid_q <= (req_valid_i && !resetting && !stop_queue) || stop_done;
      link_up_q <= link_up_i;
      if (link_up_i != link_up_q) config_generation_q <= config_generation_q + 32'd1;
      if (req_valid_i && !req_write_i) begin
        resp_rdata_q <= mmio_read_val;
      end

      // MMIO register writes
      if (reg_write) begin
        case (reg_aligned)
          12'h014: dev_feat_sel_q <= wdata32;
          12'h020: if (drv_feat_sel_q < 32'd2) drv_feat_q[drv_feat_sel_q[0]] <= wdata32;
          12'h024: drv_feat_sel_q <= wdata32;
          12'h030: queue_sel_q <= wdata32;
          12'h038: if (qsel_valid && !q_ready_q[qsel_bit] && wdata32 != 0
                       && wdata32 <= 32'(QueueNumMax) && (wdata32 & (wdata32 - 32'd1)) == 32'd0)
            q_num_q[qsel_bit] <= wdata32[15:0];
          12'h044: if (qsel_valid && wdata32[0] && q_num_q[qsel_bit] != 0)
            q_ready_q[qsel_bit] <= 1'b1;
          12'h050: if (wdata32 == 1 && q_ready_q[1]) tx_kick_q <= 1'b1;
          12'h064: int_status_q <= int_status_q & ~wdata32[1:0];
          12'h070: if (wdata32 != 0) begin
            status_q <= wdata32[7:0];
            if (wdata32[3] && !features_valid) status_q[3:2] <= 2'b00;
          end
          12'h080: if (qsel_valid && !q_ready_q[qsel_bit]) q_desc_q[qsel_bit][31:0]    <= wdata32;
          12'h084: if (qsel_valid && !q_ready_q[qsel_bit]) q_desc_q[qsel_bit][63:32]   <= wdata32;
          12'h090: if (qsel_valid && !q_ready_q[qsel_bit]) q_driver_q[qsel_bit][31:0]  <= wdata32;
          12'h094: if (qsel_valid && !q_ready_q[qsel_bit]) q_driver_q[qsel_bit][63:32] <= wdata32;
          12'h0a0: if (qsel_valid && !q_ready_q[qsel_bit]) q_device_q[qsel_bit][31:0]  <= wdata32;
          12'h0a4: if (qsel_valid && !q_ready_q[qsel_bit]) q_device_q[qsel_bit][63:32] <= wdata32;
          default: ;
        endcase
      end

      if (link_up_i != link_up_q && driver_ok && drv_feat_q[0][16]) int_status_q[1] <= 1'b1;
      if (stop_done) begin
        q_ready_q[qsel_bit] <= 1'b0;
        q_last_avail_q[qsel_bit] <= '0;
        q_used_idx_q[qsel_bit] <= '0;
        if (qsel_bit) tx_kick_q <= 1'b0;
      end

      if (stop_active && stop_done) begin
        st_q <= DmaIdle;
        burst_err_q <= 1'b0;
      end else if ((r_state && dma.rvalid && dma.rlast && (dma.rresp != 0 || burst_err_q)) ||
                   (b_state && dma.bvalid && dma.bresp != 0)) begin
        status_q[6] <= 1'b1;  // DEVICE_NEEDS_RESET
        int_status_q[1] <= 1'b1;
        burst_err_q <= 1'b0;
        st_q <= DmaIdle;
      end else
        case (st_q)
          DmaIdle: begin
            dma_len_q <= 8'd0;
            burst_err_q <= 1'b0;
            if (tx_can_run && !(stop_queue && qsel_bit) && (!rx_can_run || !active_tx_q)) begin
              tx_kick_q <= 1'b0;
              active_tx_q <= 1'b1;
              dma_addr_q <= q_driver_q[1] + 64'd2;
              dma_size_q <= 3'd1;
              st_q <= DmaReadAvailIdx;
            end else if (rx_can_run && !(stop_queue && !qsel_bit)) begin
              active_tx_q <= 1'b0;
              dma_addr_q <= q_driver_q[0] + 64'd2;
              dma_size_q <= 3'd1;
              st_q <= DmaReadAvailIdx;
            end
          end

          DmaReadAvailIdx: begin
            if (dma.arready) st_q <= DmaWaitAvailIdx;
          end

          DmaWaitAvailIdx: begin
            if (dma.rvalid) begin
              automatic logic [31:0] hdr32 = shift_rdata32(dma.rdata, dma_addr_q);
              if (hdr32[15:0] == active_last_avail) begin
                st_q <= DmaIdle;
              end else begin
                dma_addr_q <= active_drv_base + 64'd4 + {47'b0, avail_slot, 1'b0};
                dma_len_q <= 8'd0;
                dma_size_q <= 3'd1;
                st_q <= DmaReadAvailRing;
              end
            end
          end

          DmaReadAvailRing: begin
            if (dma.arready) st_q <= DmaWaitAvailRing;
          end

          DmaWaitAvailRing: begin
            if (dma.rvalid) begin
              automatic logic [31:0] ring32 = shift_rdata32(dma.rdata, dma_addr_q);
              head_idx_q <= ring32[15:0];
              descs_left_q <= active_qnum;
              desc_word_idx_q <= 2'd0;
              tx_skip_hdr_q <= 16'(VirtioHdrBytes);
              tx_frame_len_q <= '0;
              rx_total_len_q <= 13'(VirtioHdrBytes) + {1'b0, rx_pkt_len_cur};
              rx_copied_q <= '0;
              dma_addr_q <= active_desc_base + {44'b0, ring32[15:0], 4'b0000};
              dma_len_q <= 8'd0;
              dma_size_q <= 3'd2;
              st_q <= ring32[15:0] < active_qnum ? DmaReadDesc : DmaUsedElem;
            end
          end

          DmaReadDesc: begin
            if (dma.arready) st_q <= DmaWaitDesc;
          end

          DmaWaitDesc: begin
            if (dma.rvalid) begin
              automatic logic [31:0] w32 = shift_rdata32(dma.rdata, dma_addr_q);
              desc_words_q[desc_word_idx_q] <= w32;
              if (desc_word_idx_q == 2'd3) begin
                automatic logic [63:0] d_addr = {desc_words_q[1], desc_words_q[0]};
                automatic logic [31:0] d_len  = desc_words_q[2];
                automatic logic [15:0] d_flg  = w32[15:0];
                automatic logic [15:0] d_nxt  = w32[31:16];
                cur_buf_addr_q <= d_addr;
                cur_buf_rem_q <= d_len;
                cur_desc_flags_q <= d_flg;
                cur_desc_next_q <= d_nxt;
                descs_left_q <= descs_left_q - 16'd1;
                if (d_flg[1] == active_tx_q || d_flg[2] ||
                  (d_flg[0] && (d_nxt >= active_qnum || descs_left_q == 1))) begin
                  st_q <= DmaUsedElem;
                end else if (active_tx_q) begin
                  if (d_len <= {16'b0, tx_skip_hdr_q}) begin
                    tx_skip_hdr_q <= tx_skip_hdr_q - d_len[15:0];
                    if ((d_flg & DescFlagNext) != 16'd0) begin
                      desc_word_idx_q <= 2'd0;
                      dma_addr_q <= active_desc_base + {44'b0, d_nxt, 4'b0000};
                      dma_len_q <= 8'd0;
                      dma_size_q <= 3'd2;
                      st_q <= DmaReadDesc;
                    end else begin
                      st_q <= tx_frame_len_q != 0 ? DmaTxStreamOut : DmaUsedElem;
                    end
                  end else if (d_len - 32'(tx_skip_hdr_q) > 32'(MaxFrame) - 32'(tx_frame_len_q)) begin
                    st_q <= DmaUsedElem;
                  end else begin
                    automatic logic [63:0] start_addr = d_addr + {48'b0, tx_skip_hdr_q};
                    automatic logic [31:0] rem_len = d_len - {16'b0, tx_skip_hdr_q};
                    automatic logic [LineBits:0] cbytes = calc_chunk_bytes(start_addr, rem_len);
                    automatic logic [WordIdxBits-1:0] blast = calc_burst_last(start_addr, cbytes);
                    cur_buf_addr_q <= start_addr;
                    cur_buf_rem_q <= rem_len;
                    tx_skip_hdr_q <= 16'd0;
                    dma_addr_q <= start_addr;
                    dma_len_q <= 8'(blast);
                    dma_size_q <= 3'(ByteBits);
                    burst_beat_q <= '0;
                    burst_last_q <= blast;
                    burst_bytes_q <= cbytes;
                    burst_lane0_q <= start_addr[ByteBits-1:0];
                    burst_err_q <= 1'b0;
                    st_q <= DmaTxReadMem;
                  end
                end else begin
                  if (d_len == 0) begin
                    desc_word_idx_q <= '0;
                    dma_addr_q <= active_desc_base + {44'b0, d_nxt, 4'b0000};
                    dma_len_q <= 8'd0;
                    dma_size_q <= 3'd2;
                    st_q <= d_flg[0] ? DmaReadDesc : DmaDropRx;
                  end else begin
                    automatic logic [31:0] pkt_rem = 32'(rx_total_len_q - rx_copied_q);
                    automatic logic [31:0] eff_rem = (d_len < pkt_rem) ? d_len : pkt_rem;
                    automatic logic [LineBits:0] cbytes = calc_chunk_bytes(d_addr, eff_rem);
                    automatic logic [WordIdxBits-1:0] blast = calc_burst_last(d_addr, cbytes);
                    dma_addr_q <= d_addr;
                    dma_len_q <= 8'(blast);
                    dma_size_q <= 3'(ByteBits);
                    burst_beat_q <= '0;
                    burst_last_q <= blast;
                    burst_bytes_q <= cbytes;
                    burst_pos_q <= '0;
                    burst_lane0_q <= d_addr[ByteBits-1:0];
                    for (int w = 0; w < LineWords; w++) begin
                      burst_data_q[w] <= '0;
                      burst_strb_q[w] <= '0;
                    end
                    st_q <= DmaRxPackBuf;
                  end
                end
              end else begin
                desc_word_idx_q <= desc_word_idx_q + 2'd1;
                dma_addr_q <= dma_addr_q + 64'd4;
                dma_len_q <= 8'd0;
                dma_size_q <= 3'd2;
                st_q <= DmaReadDesc;
              end
            end
          end

          DmaTxReadMem: begin
            if (dma.arready) st_q <= DmaTxWaitMem;
          end

          DmaTxWaitMem: begin
            if (dma.rvalid) begin
              burst_data_q[burst_beat_q] <= dma.rdata;
              if (dma.rresp != 2'd0) burst_err_q <= 1'b1;
              if (dma.rlast || burst_beat_q == burst_last_q) begin
                burst_pos_q <= '0;
                st_q <= DmaTxDrainBuf;
              end else begin
                burst_beat_q <= burst_beat_q + (WordIdxBits)'(1);
              end
            end
          end

          DmaTxDrainBuf: begin
            tx_frame_len_q <= tx_frame_len_q + 12'd1;
            if (burst_pos_q + (LineBits + 1)'(1) >= burst_bytes_q) begin
              automatic logic [63:0] next_addr = cur_buf_addr_q + 64'(burst_bytes_q);
              automatic logic [31:0] next_rem = cur_buf_rem_q - 32'(burst_bytes_q);
              cur_buf_addr_q <= next_addr;
              cur_buf_rem_q <= next_rem;
              if (next_rem == 32'd0) begin
                if ((cur_desc_flags_q & DescFlagNext) != 16'd0) begin
                  desc_word_idx_q <= 2'd0;
                  dma_addr_q <= active_desc_base + {44'b0, cur_desc_next_q, 4'b0000};
                  dma_len_q <= 8'd0;
                  dma_size_q <= 3'd2;
                  st_q <= DmaReadDesc;
                end else begin
                  st_q <= DmaTxStreamOut;
                end
              end else begin
                automatic logic [LineBits:0] cbytes = calc_chunk_bytes(next_addr, next_rem);
                automatic logic [WordIdxBits-1:0] blast = calc_burst_last(next_addr, cbytes);
                dma_addr_q <= next_addr;
                dma_len_q <= 8'(blast);
                dma_size_q <= 3'(ByteBits);
                burst_beat_q <= '0;
                burst_last_q <= blast;
                burst_bytes_q <= cbytes;
                burst_lane0_q <= next_addr[ByteBits-1:0];
                burst_err_q <= 1'b0;
                st_q <= DmaTxReadMem;
              end
            end else begin
              burst_pos_q <= burst_pos_q + (LineBits + 1)'(1);
            end
          end

          DmaTxStreamOut: st_q <= DmaUsedElem;

          DmaRxPackBuf: begin
            automatic logic [7:0] src_b = rx_source_byte(rx_copied_q, rx_buf_rdata_q);
            automatic logic [LineBits:0] off = (LineBits + 1)'(burst_lane0_q) + burst_pos_q;
            automatic logic [WordIdxBits-1:0] pw = off[LineBits-1:ByteBits];
            automatic logic [ByteBits-1:0] pl = off[ByteBits-1:0];
            burst_data_q[pw] <= burst_data_q[pw] | (XLEN'(src_b) << {pl, 3'b000});
            burst_strb_q[pw][pl] <= 1'b1;
            rx_copied_q <= rx_copied_q + 13'd1;
            if (burst_pos_q + (LineBits + 1)'(1) >= burst_bytes_q) begin
              burst_beat_q <= '0;
              st_q <= DmaRxWriteAw;
            end else begin
              burst_pos_q <= burst_pos_q + (LineBits + 1)'(1);
            end
          end

          DmaRxWriteAw: begin
            if (dma.awready) st_q <= DmaRxWriteW;
          end

          DmaRxWriteW: begin
            if (dma.wready) begin
              if (burst_beat_q == burst_last_q) begin
                st_q <= DmaRxWriteB;
              end else begin
                burst_beat_q <= burst_beat_q + (WordIdxBits)'(1);
              end
            end
          end

          DmaRxWriteB: begin
            if (dma.bvalid) begin
              automatic logic [63:0] next_addr = cur_buf_addr_q + 64'(burst_bytes_q);
              automatic logic [31:0] next_rem = cur_buf_rem_q - 32'(burst_bytes_q);
              cur_buf_addr_q <= next_addr;
              cur_buf_rem_q <= next_rem;
              if (rx_copied_q >= rx_total_len_q) begin
                st_q <= DmaUsedElem;
              end else if (next_rem == 32'd0) begin
                if ((cur_desc_flags_q & DescFlagNext) != 16'd0) begin
                  desc_word_idx_q <= 2'd0;
                  dma_addr_q <= active_desc_base + {44'b0, cur_desc_next_q, 4'b0000};
                  dma_len_q <= 8'd0;
                  dma_size_q <= 3'd2;
                  st_q <= DmaReadDesc;
                end else begin
                  // The next, smaller packet may reuse this available buffer.
                  // Publishing a short header here would underflow polling drivers.
                  st_q <= DmaDropRx;
                end
              end else begin
                automatic logic [31:0] pkt_rem = 32'(rx_total_len_q - rx_copied_q);
                automatic logic [31:0] eff_rem = (next_rem < pkt_rem) ? next_rem : pkt_rem;
                automatic logic [LineBits:0] cbytes = calc_chunk_bytes(next_addr, eff_rem);
                automatic logic [WordIdxBits-1:0] blast = calc_burst_last(next_addr, cbytes);
                dma_addr_q <= next_addr;
                dma_len_q <= 8'(blast);
                dma_size_q <= 3'(ByteBits);
                burst_beat_q <= '0;
                burst_last_q <= blast;
                burst_bytes_q <= cbytes;
                burst_pos_q <= '0;
                burst_lane0_q <= next_addr[ByteBits-1:0];
                for (int w = 0; w < LineWords; w++) begin
                  burst_data_q[w] <= '0;
                  burst_strb_q[w] <= '0;
                end
                st_q <= DmaRxPackBuf;
              end
            end
          end

          DmaDropRx: st_q <= DmaIdle;

          DmaUsedElem: begin
            automatic logic [63:0] elem_addr = active_dev_base + 64'd4 + {45'b0, used_slot, 3'b000};
            automatic logic [ByteBits-1:0] lane = elem_addr[ByteBits-1:0];
            used_step_q <= 2'd0;
            dma_addr_q <= elem_addr;
            dma_len_q <= 8'd0;
            dma_size_q <= 3'd2;
            dma_wdata_q <= XLEN'({16'b0, head_idx_q}) << (int'(lane) * 8);
            dma_wstrb_q <= Bytes'(4'hf) << lane;
            st_q <= DmaWriteUsedElemAw;
          end

          DmaWriteUsedElemAw: begin
            if (dma.awready) st_q <= DmaWriteUsedElemW;
          end

          DmaWriteUsedElemW: begin
            if (dma.wready) st_q <= DmaWriteUsedElemB;
          end

          DmaWriteUsedElemB: begin
            if (dma.bvalid) begin
              if (used_step_q == 2'd0) begin
                automatic logic [63:0] len_addr = dma_addr_q + 64'd4;
                automatic logic [31:0] ulen = (!active_tx_q && rx_copied_q == rx_total_len_q)
                                           ? 32'(rx_copied_q) : 32'd0;
                automatic logic [ByteBits-1:0] lane = len_addr[ByteBits-1:0];
                used_step_q <= 2'd1;
                dma_addr_q <= len_addr;
                dma_len_q <= 8'd0;
                dma_size_q <= 3'd2;
                dma_wdata_q <= XLEN'(ulen) << (int'(lane) * 8);
                dma_wstrb_q <= Bytes'(4'hf) << lane;
                st_q <= DmaWriteUsedElemAw;
              end else begin
                automatic logic [63:0] idx_addr = active_dev_base + 64'd2;
                automatic logic [15:0] next_used = active_used_idx + 16'd1;
                automatic logic [ByteBits-1:0] lane = idx_addr[ByteBits-1:0];
                dma_addr_q <= idx_addr;
                dma_len_q <= 8'd0;
                dma_size_q <= 3'd1;
                dma_wdata_q <= XLEN'(next_used) << (int'(lane) * 8);
                dma_wstrb_q <= Bytes'(2'b11) << lane;
                st_q <= DmaWriteUsedIdxAw;
              end
            end
          end

          DmaWriteUsedIdxAw: begin
            if (dma.awready) st_q <= DmaWriteUsedIdxW;
          end

          DmaWriteUsedIdxW: begin
            if (dma.wready) st_q <= DmaWriteUsedIdxB;
          end

          DmaWriteUsedIdxB: begin
            if (dma.bvalid) begin
              q_last_avail_q[active_tx_q] <= active_last_avail + 16'd1;
              q_used_idx_q[active_tx_q] <= active_used_idx + 16'd1;
              // Publish used.idx before checking whether Linux has enabled callbacks.
              dma_addr_q <= active_drv_base;
              dma_len_q <= 8'd0;
              dma_size_q <= 3'd1;
              st_q <= DmaReadAvailFlags;
            end
          end

          DmaReadAvailFlags: if (dma.arready) st_q <= DmaWaitAvailFlags;
          DmaWaitAvailFlags: begin
            if (dma.rvalid) begin
              automatic logic [31:0] flags = shift_rdata32(dma.rdata, dma_addr_q);
              if (!flags[0]) int_status_q[0] <= 1'b1;
              if (active_tx_q) tx_kick_q <= 1'b1;  // Drain the entire notified ring.
              st_q <= DmaIdle;
            end
          end

          default: st_q <= DmaIdle;
        endcase
    end
  end
endmodule
