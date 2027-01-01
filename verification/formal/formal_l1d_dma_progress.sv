`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_soc_if.svh"

// Closed-loop L1D + bus formal progress and safety contract for DMA/MMIO:
//   L2Inclusive=0 (MergeStores=1):
//     - Store miss merges into MSHR; ordered MMIO load (response gated on
//       !dma_busy_o) arrives at an arbitrary cycle alongside optional probes.
//     - Proves uncached reads never enter LD_D while store_mshr_pending=1,
//       store_dirty MSHRs are never orphaned by invalidate_line, and both the
//       store and parked MMIO load complete within a finite bound.
//   L2Inclusive=1 (L2Release=1):
//     - Dirty line drains under adversarial 1-cycle !dma_hold_i gaps and
//       transient probe_window_i pulses, with concurrent bus store and probe.
//     - Proves ordinary_reserved_q never starves and bus_store_hit_update
//       never reads a wb_set-aliased tag index.
//   Walks=1:
//     - Stores that hit, MMIO loads and instruction-side PTE reads arrive at any
//       time under continuous DMA. As in the hub, a DMA access waits for the read in
//       flight and sends a probe, and new reads wait for the next pause.
//     - Proves that every store and every PTE read completes within a bound.
module formal_l1d_dma_progress #(
    parameter bit L2Inclusive = 1'b0,
    parameter bit Walks = 1'b0
) (
    input logic clock,
    input logic reset,
    input logic [3:0] advance,
    input logic [1:0] store_start,
    input logic [2:0] load_start,
    input logic [2:0] probe_start,
    input logic probe_en,
    input logic next_store,
    input logic next_load,
    input logic next_walk
);
  localparam int XLEN = `RAPT_XLEN;
  localparam int Bytes = XLEN / 8;
  localparam int Deadline = 36;
  localparam logic [XLEN-1:0] AddrLine0 = XLEN'('h8000_0100);
  localparam logic [XLEN-1:0] AddrLine1 = XLEN'('h8000_0100 + 2 * Bytes);
  localparam logic [XLEN-1:0] MmioAddr = XLEN'('h1000_2000);
  localparam logic [XLEN-1:0] PteAddr = XLEN'('h8000_2000);

  logic past_valid = 1'b0;
  always @(posedge clock) past_valid <= 1'b1;
  always_comb begin
    assume (reset == !past_valid);
  end
  wire [8:0] cfg_now = {store_start, load_start, probe_start, probe_en};
  logic [8:0] cfg_prev;
  always @(posedge clock) begin
    cfg_prev <= cfg_now;
    if (past_valid) assume (cfg_now == cfg_prev);
  end

  cmu_bcast_if cmu_bcast ();
  csr_bcast_if csr_bcast ();
  pmp_update_if pmp_update ();
  lsu_l1d_if lsu_l1d ();
  lsu_l1d_mmu_if exu_l1d ();
  rou_cmu_if rou_cmu ();
  l1d_bus_if l1d_bus ();
  l1i_bus_if l1i_bus ();
  mem_link_if mem ();

  logic coherent_request, coherent_write, coherent_ready;
  logic [XLEN-1:0] coherent_addr;
  logic dma_hold, dma_busy;
  logic probe_valid, probe_ready, probe_window;
  logic [XLEN-1:0] probe_addr;
  logic probe_release_valid, probe_release_ready;
  logic release_valid, release_last;
  logic release_ack_q;
  logic writeback_drain, writeback_idle;

  rapt_l1d #(
      .WriteBack(1'b1),
      .DebugPort(1'b1),
      .TargetedCoherence(1'b1),
      .LineRefill(1'b1),
      .L2Cache(1'b1),
      .L2Inclusive(L2Inclusive),
      .L2Release(L2Inclusive),
      .L1D_LEN(1),
      .L1D_N_WAYS(1),
      .L1D_LINE_LEN(1)
  ) dut (
      .sram_ctrl_i(rapt_pkg::SramCtrlReset),
      .clock,
      .reset,
      .coherent_request,
      .coherent_addr,
      .coherent_write,
      .coherent_ready,
      .cmu_bcast,
      .csr_bcast,
      .pmp_update,
      .lsu_l1d,
      .exu_l1d,
      .l1d_bus,
      .dma_hold_i(dma_hold),
      .dma_busy_o(dma_busy),
      .probe_valid_i(probe_valid),
      .probe_addr_i(probe_addr),
      .probe_ready_o(probe_ready),
      .probe_release_valid_o(probe_release_valid),
      .probe_release_addr_o(),
      .probe_release_data_o(),
      .probe_release_ready_i(probe_release_ready),
      .release_valid_o(release_valid),
      .release_addr_o(),
      .release_data_o(),
      .release_has_data_o(),
      .release_mask_o(),
      .release_last_o(release_last),
      .release_ready_i(1'b1),
      .release_ack_i(release_ack_q),
      .probe_window_i(probe_window),
      .writeback_bus_pending_o(),
      .writeback_error(),
      .writeback_idle,
      .writeback_drain,
      .writeback_cbo(1'b0),
      .writeback_cbo_invalidate(1'b0),
      .writeback_block('0),
      .writeback_cbo_done(),
      .external_write_valid_i(1'b0),
      .external_write_pending_i(1'b0),
      .external_write_first_i('0),
      .external_write_last_i('0),
      .l2tlb_req_o(),
      .l2tlb_ready_i(1'b0),
      .l2tlb_rsp_i('0)
  );

  rapt_bus #(
      .RegisterReads(1'b1),
      .TargetedCoherence(1'b1)
  ) bus_dut (
      .clock,
      .reset,
      .coherent_request,
      .coherent_addr,
      .coherent_write,
      .coherent_ready,
      .cmu_bcast,
      .csr_bcast,
      .l1i_bus,
      .l1d_bus,
      .mem,
      .rd_req_cacheable()
  );

  `define TB_L1D_EXTERNAL_BUS
  `include "tb_l1d_defaults.svh"
  `undef TB_L1D_EXTERNAL_BUS

  logic [5:0] cycle;
  logic init_load_done, init_load_settled, store_done, mmio_done, probe_done, drain_done;
  logic [5:0] store_age, mmio_age, drain_age;
  logic [1:0] pw_pulse_cnt;
  logic saw_window_drain, saw_reserved_hold;
  // Walks: the phases of a DMA access, the requests of the hart and their ages.
  typedef enum logic [1:0] {
    PAUSE,
    DRAIN,
    PROBE,
    ACCESS
  } dma_phase_t;
  dma_phase_t dma;
  wire dma_access = Walks && dma != PAUSE;
  logic dma_second, store_valid, load_valid, walk_valid, walk_sent, walk_done;
  logic [5:0] walk_age;

  // Adversarial 1-cycle !dma_hold_i gap every 4 cycles in inclusive mode,
  // plus a 2-cycle probe_window_i transient when ordinary_reserved_q rises.
  wire inc_dma_hold = L2Inclusive && !Walks && !reset && init_load_settled && store_done
      && !drain_done && (cycle[1:0] != 2'b11);
  wire inc_pw_transient = L2Inclusive && !reset && (pw_pulse_cnt != 2'd0);

  always_comb begin
    init_l1d_inputs();
    lsu_l1d.wdebug = 1'b0;
    l1i_bus.arvalid = 1'b0;
    l1i_bus.araddr = '0;
    l1i_bus.ar_ptw = 1'b0;
    l1i_bus.arburst = 1'b0;
    l1i_bus.rpbmt = 2'b00;
    l1i_bus.noallocate = 1'b0;

    dma_hold = inc_dma_hold || dma_access;
    probe_valid = 1'b0;
    probe_addr = AddrLine0;
    probe_window = inc_pw_transient;
    probe_release_ready = 1'b1;
    writeback_drain = 1'b0;

    if (Walks) begin
      lsu_l1d.raddr = init_load_done ? MmioAddr : AddrLine0;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = !reset && (!init_load_done || load_valid);
      lsu_l1d.ordered = 1'b1;
      lsu_l1d.replay_allowed = 1'b0;

      lsu_l1d.waddr = AddrLine0;
      lsu_l1d.wdata = XLEN'('h0000_beef);
      lsu_l1d.walu = (XLEN == 64) ? 8'hff : 8'h0f;
      lsu_l1d.wvalid = store_valid;

      probe_valid = dma == PROBE;
      probe_addr = AddrLine1;
      probe_window = probe_valid;

      l1i_bus.araddr = PteAddr;
      l1i_bus.ar_ptw = 1'b1;
      l1i_bus.arvalid = walk_valid;
    end else if (!L2Inclusive) begin
      lsu_l1d.waddr = AddrLine0;
      lsu_l1d.wdata = XLEN'('h0000_cafe);
      lsu_l1d.walu = 8'h03;
      lsu_l1d.wvalid = !reset && cycle >= {4'b0, store_start} && !store_done;

      lsu_l1d.raddr = MmioAddr;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = !reset && store_done && cycle >= {3'b0, load_start} && !mmio_done;
      lsu_l1d.ordered = 1'b1;
      lsu_l1d.replay_allowed = 1'b0;

      probe_valid = !reset && probe_en && cycle == ({3'b0, probe_start} + 6'd2) && !probe_done;
      probe_window = probe_valid;
    end else begin
      // Inclusive mode: load Line0, dirty Line0, then drain under 1-cycle
      // !dma_hold_i gaps and transient probe_window_i.
      lsu_l1d.raddr = AddrLine0;
      lsu_l1d.ralu = `RAPT_ALU_LW__;
      lsu_l1d.rvalid = !reset && !init_load_done;
      lsu_l1d.ordered = 1'b1;
      lsu_l1d.replay_allowed = 1'b0;

      lsu_l1d.waddr = !store_done ? AddrLine0 : AddrLine1;
      lsu_l1d.wdata = XLEN'('h0000_beef);
      lsu_l1d.walu = (XLEN == 64) ? 8'hff : 8'h0f;
      lsu_l1d.wvalid = !reset && init_load_settled && !store_done;

      writeback_drain = !reset && init_load_settled && store_done && !drain_done;
    end
  end

  // Fair downstream memory responder (at most 1-cycle stall per beat). In
  // non-inclusive mode, MMIO responses are gated on !dma_busy (parked MMIO).
  logic read_pending, write_pending, read_valid, write_valid, r_wait;
  logic [3:0] read_id, write_id;
  logic [7:0] beats;
  logic read_is_mmio;
  assign mem.rd_req_ready = !read_pending && !dma_access;
  assign mem.wr_req_ready = !write_pending;
  assign mem.rd_rsp_valid = read_valid && (!read_is_mmio || !dma_busy);
  assign mem.rd_rsp_id = read_id;
  assign mem.rd_rsp_data = read_is_mmio ? XLEN'('h1357_2468) : XLEN'('h2468_abcd);
  assign mem.rd_rsp_last = beats == 8'd1;
  assign mem.rd_rsp_error = 1'b0;
  assign mem.wr_rsp_valid = write_valid;
  assign mem.wr_rsp_id = write_id;
  assign mem.wr_rsp_error = 1'b0;

  always @(posedge clock) begin
    if (reset) begin
      cycle <= '0;
      init_load_done <= 1'b0;
      init_load_settled <= 1'b0;
      store_done <= 1'b0;
      mmio_done <= 1'b0;
      probe_done <= 1'b0;
      drain_done <= 1'b0;
      store_age <= '0;
      mmio_age <= '0;
      drain_age <= '0;
      pw_pulse_cnt <= '0;
      saw_window_drain <= 1'b0;
      saw_reserved_hold <= 1'b0;
      dma <= PAUSE;
      dma_second <= 1'b0;
      store_valid <= 1'b0;
      load_valid <= 1'b0;
      walk_valid <= 1'b0;
      walk_sent <= 1'b0;
      walk_done <= 1'b0;
      walk_age <= '0;
      release_ack_q <= 1'b0;
      read_pending <= 1'b0;
      write_pending <= 1'b0;
      read_valid <= 1'b0;
      write_valid <= 1'b0;
      r_wait <= 1'b0;
      read_id <= '0;
      write_id <= '0;
      beats <= '0;
      read_is_mmio <= 1'b0;
    end else begin
      if (cycle != 6'h3f) cycle <= cycle + 6'd1;
      release_ack_q <= release_valid && release_last;
      if (init_load_done && dut.l1d_state == 3'b000 && !dut.l1d_update && !read_pending)
        init_load_settled <= 1'b1;

      if (L2Inclusive && dut.u_wb_ctrl.ordinary_reserved_q && pw_pulse_cnt == 2'd0
          && !saw_reserved_hold) begin
        pw_pulse_cnt <= 2'd2;
        saw_reserved_hold <= 1'b1;
      end else if (pw_pulse_cnt != 2'd0) begin
        pw_pulse_cnt <= pw_pulse_cnt - 2'd1;
      end

      if (Walks) begin
        if (lsu_l1d.rvalid && lsu_l1d.rready) init_load_done <= 1'b1;
        if (init_load_settled) begin
          // Pauses and accesses last one or two cycles.
          dma_second <= !dma_second
              && (dma == PAUSE ? store_start[0] : dma == ACCESS && store_start[1]);
          case (dma)
            PAUSE: if (dma_second == store_start[0]) dma <= DRAIN;
            DRAIN: if (!read_pending) dma <= PROBE;
            PROBE: if (probe_ready) dma <= ACCESS;
            default: if (dma_second == store_start[1]) dma <= PAUSE;
          endcase
          store_valid <= (store_valid && !lsu_l1d.wready) || next_store;
          load_valid <= load_valid ? !lsu_l1d.rready : next_load;
          if (!walk_sent) walk_valid <= walk_valid ? !l1i_bus.rready : next_walk;
          if (l1i_bus.rready) walk_sent <= 1'b1;
          else if (l1i_bus.ptw_rvalid) walk_sent <= 1'b0;
        end
        store_age <= store_valid && !lsu_l1d.wready ? store_age + 6'd1 : '0;
        walk_age <= (walk_valid || walk_sent) && !l1i_bus.ptw_rvalid ? walk_age + 6'd1 : '0;
        if (lsu_l1d.wvalid && lsu_l1d.wready) store_done <= 1'b1;
        if (l1i_bus.ptw_rvalid) walk_done <= 1'b1;

        store_turn : assert (store_age < Deadline);
        walk_turn : assert (walk_age < Deadline);
        cover_store_and_walk : cover (store_done && walk_done);
      end else if (!L2Inclusive) begin
        if (lsu_l1d.wvalid && lsu_l1d.wready) store_done <= 1'b1;
        if (lsu_l1d.rvalid && lsu_l1d.rready) mmio_done <= 1'b1;
        if (probe_valid && probe_ready) probe_done <= 1'b1;
        if (lsu_l1d.wvalid) store_age <= store_age + 6'd1;
        if (lsu_l1d.rvalid) mmio_age <= mmio_age + 6'd1;
        if (dut.wb_if.store_fill_window && dut.store_mshr_pending) saw_window_drain <= 1'b1;

        mmio_not_in_ld_d_with_store_mshr :
        assert (!(dut.l1d_state == 3'b010 && !dut.cacheable_r && dut.store_mshr_pending));
        store_mshr_not_orphaned :
        assert ((dut.g_mshr.misses.store_dirty
            & ~(dut.g_mshr.misses.valid & ~dut.g_mshr.misses.killed
                & ~dut.g_mshr.misses.installed)) == '0);
        store_progress : assert (store_age < Deadline);
        mmio_progress : assert (mmio_age < Deadline);
        cover_parked_mmio_drain : cover (saw_window_drain && mmio_done);
      end else begin
        if (lsu_l1d.rvalid && lsu_l1d.rready) init_load_done <= 1'b1;
        if (lsu_l1d.wvalid && lsu_l1d.wready) store_done <= 1'b1;
        if (writeback_drain && writeback_idle) drain_done <= 1'b1;
        if (writeback_drain && !writeback_idle) drain_age <= drain_age + 6'd1;

        drain_progress : assert (drain_age < Deadline);
        cover_init_load : cover (init_load_settled);
        cover_store_dirty : cover (store_done && dut.dirty_any);
        cover_reserved_beats_dma : cover (saw_reserved_hold && drain_done);
      end

      bus_store_tag_owner :
      assert (!(dut.st_if.bus_store_hit_update && dut.u_tags.store_read_idx != dut.waddr_idx));

      if (mem.rd_req_valid && mem.rd_req_ready) begin
        read_pending <= 1'b1;
        read_valid <= advance[0];
        r_wait <= !advance[0];
        read_id <= mem.rd_req_id;
        beats <= mem.rd_req_len + 8'd1;
        read_is_mmio <= mem.rd_req_addr == MmioAddr;
      end else if (read_pending && !read_valid) begin
        if (advance[1] || r_wait) begin
          read_valid <= 1'b1;
          r_wait <= 1'b0;
        end else begin
          r_wait <= 1'b1;
        end
      end else if (mem.rd_rsp_valid && mem.rd_rsp_ready) begin
        if (beats == 8'd1) begin
          read_pending <= 1'b0;
          read_valid <= 1'b0;
          r_wait <= 1'b0;
          read_is_mmio <= 1'b0;
        end else begin
          beats <= beats - 8'd1;
          read_valid <= advance[2];
          r_wait <= !advance[2];
        end
      end

      if (mem.wr_req_valid && mem.wr_req_ready) begin
        write_pending <= 1'b1;
        write_valid <= 1'b1;
        write_id <= mem.wr_req_id;
      end else if (mem.wr_rsp_valid && mem.wr_rsp_ready) begin
        write_pending <= 1'b0;
        write_valid <= 1'b0;
      end
    end
  end
endmodule
