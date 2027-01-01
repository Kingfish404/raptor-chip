`include "rapt.svh"
`include "rapt_if.svh"
`include "rapt_l1d_if.svh"

// L1D demand load FSM, diagonal bank read mux, LR/SC reservation tracker,
// refill-poison monitor, and LSU channel-A read response mux.
module rapt_l1d_load_fsm #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int L1D_LINE_SIZE = 2 ** L1D_LINE_LEN,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int L1dTagW = 20,
    parameter int L1dWayW = 1,
    parameter int L1dLineOffset = 6,
    parameter int DataChunks = 8,
    parameter int DataBanks = 8,
    parameter int WayStride = 1,
    parameter int WaysPerGroup = DataChunks / WayStride,
    parameter bit LineRefill = 1'b1
) (
    input logic clock,
    input logic reset,
    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    l1d_req_if.in req_i,
    l1d_perm_if.in pm_i,
    l1d_wb_if.in wb_i,
    l1d_store_if.in st_i,
    l1d_load_if.src ld_o,
    input logic probe_valid_i,
    input logic [XLEN-1:0] probe_addr_i,
    input logic external_write_valid_i,
    input logic external_write_pending_i,
    input logic [XLEN-1:0] external_write_first_i,
    input logic [XLEN-1:0] external_write_last_i,
    input logic ptw_req_sv48,
`ifdef RAPT_H_EXTENSION
    input logic load_guest,
    input logic ptw_req_exec,
    input logic ptw_req_guest,
    input logic [1:0] ptw_req_mode,
    input logic ptw_guest_fault,
    input logic [XLEN-1:2] ptw_fault_gpa,
    input logic ptw_fault_ptw,
`endif
    input logic idle_can_admit,
    input logic load_admit,
    input logic [XLEN-1:10] dtlb_ptag,
    input logic [1:0] dtlb_pbmt,
    input logic [9:0] dtlb_verdict,
    input logic ptw_done,
    input logic ptw_fault,
    input logic [XLEN-1:10] ptw_result_ptag,
    input logic [1:0] ptw_result_pbmt,
    input logic [L1D_LEN-1:0] addr_idx,
    input logic [L1dTagW-1:0] addr_tag,
    input logic [L1D_LINE_LEN-1:0] addr_offset,
    input logic [L1D_N_WAYS-1:0] load_way_hit,
    load_pair_hit,
    output logic pair_hit,
    output logic [63:0] pair_data_hi,
    input logic [DataBanks-1:0] sram_bank_valid,
    input logic [L1D_LEN-1:0] sram_read_idx_r,
    input logic [L1D_LINE_LEN-1:0] sram_read_word_r,
    input logic sram_read_authorized_r,
    input logic [63:0] data_bank_rdata[DataBanks],
    input logic [L1dWayW-1:0] ld_fill_way,
    input logic mshr_complete,
    input logic mshr_error,
    input logic mshr_release,
    input logic mshr_store_yield,
    input logic [XLEN-1:0] mshr_data,
    input logic legacy_arvalid,
    input logic legacy_rready,
    input logic bus_ar_ptw,
    output logic [XLEN-1:0] s_rdata,
    output logic s_difftest_skip,
    output logic s_trap,
    output logic [XLEN-1:0] s_cause,
    output logic s_rretry,
    output logic s_rnonidempotent,
    output logic s_rready,
    output logic [XLEN-1:0] exu_reservation,
    output logic [3:0] exu_reservation_size_m1,
    output logic exu_reservation_valid,
    output logic exu_reservation_blocked
);
  typedef enum logic [2:0] {
    IDLE = 3'b000,
    PTWAIT = 3'b100,
    TRAP = 3'b101,
    LD_CHECK = 3'b011,
    LD_A = 3'b001,
    LD_D = 3'b010,
    LD_MSHR_RSP = 3'b110
  } l1d_state_t;

  localparam int VCacheable = 5, VRefill = 9;
  localparam int ProbeLineOffW = $clog2(`RAPT_CACHE_LINE_BYTES);

  l1d_state_t l1d_state;
  logic [XLEN-1:0] l1d_addr, rec_addr, cause, refill_base, mshr_rsp_data_q, l1d_data;
  logic [1:0] l1d_pbmt;
  wire mmu_en = (req_i.exu_mmu_en && req_i.exu_valid)
      || (req_i.rvalid && req_i.rcontext.mmu_en);
  wire cacheable_r = rapt_pkg::addr_cacheable(l1d_addr) && l1d_pbmt == 2'b00;
  wire legacy_rvalid = req_i.bus_rvalid && !req_i.bus_r_mshr;
  logic [4:0] l1d_ralu;
  logic l1d_orig_misaligned, l1d_check_valid, l1d_atomic_lock, rec_store, stlb_mmu;
  logic [2:0] l1d_check_offset;
  logic [3:0] l1d_check_size_m1, l1d_orig_size_m1;
  rapt_pkg::mem_context_t load_context_q, ptw_context_q;
  logic load_perm_denied_q, load_page_fault_q, load_killed, load_lost_q;
  logic refill_safe, refill_line, demand_done, line_read_request, ld_refill_poison_q;
  logic [L1D_LINE_LEN-1:0] refill_word;
  logic [7:0] rstrb;
  logic [L1dWayW-1:0] ld_fill_way_r;
  logic vector_probe, tag_hit, data_hit, reservation_valid;
  logic [L1D_N_WAYS-1:0] load_way_data_ready;
  logic ptw_sv48_q;
`ifdef RAPT_H_EXTENSION
  logic l1d_exec, load_guest_q, ptw_exec_q, ptw_vs_bare_q, rec_gptw;
  logic [1:0] ptw_mode_q;
  logic [XLEN-1:2] rec_gpa;
`endif

  // Diagonal bank read-ready check & hit-data mux.
  for (genvar way = 0; way < L1D_N_WAYS; way++) begin : g_load_bank_ready
    wire bank_ready = sram_bank_valid[(way / WaysPerGroup) * DataChunks
        + ((way * WayStride + int'(addr_offset) / (64 / XLEN)) % DataChunks)];
    assign load_way_data_ready[way] = bank_ready && sram_read_idx_r == addr_idx
        && int'(sram_read_word_r) / (64 / XLEN) == int'(addr_offset) / (64 / XLEN)
        && sram_read_authorized_r;
  end
  wire l1d_sram_busy = st_i.l1d_update || |(load_way_hit & ~load_way_data_ready);
  assign tag_hit = (l1d_state == LD_A) && !load_perm_denied_q
      && cacheable_r && !l1d_sram_busy && |load_way_hit;
  assign data_hit = (l1d_state == LD_A) && tag_hit && !wb_i.load_hit_wb_hold;

  // The same low-bank select addresses its odd neighbour. Never combine
  // different tags, a refill beat, or the output of a bank reserved for write.
  logic [DataBanks-1:0] upper_valid;
  logic [63:0] upper_data[DataBanks];
  logic [XLEN-1:0] bank_data_masked[DataBanks];
  for (genvar bank = 0; bank < DataBanks; bank++) begin : g_load_bank_select
    logic selected;
    always_comb begin
      selected = 1'b0;
      for (
          int way = (bank / DataChunks) * WaysPerGroup;
          way < L1D_N_WAYS && way < (bank / DataChunks + 1) * WaysPerGroup;
          way++
      ) begin
        selected |= load_way_hit[way]
            && (way * WayStride + int'(addr_offset) / (64 / XLEN)) % DataChunks
                == bank % DataChunks;
      end
    end
    if (WayStride == 2 && bank % 2 == 0) begin : g_adjacent
      assign upper_valid[bank] = selected && sram_bank_valid[bank+1];
      assign upper_data[bank] = selected ? data_bank_rdata[bank+1] : '0;
    end else begin : g_single
      assign upper_valid[bank] = 1'b0;
      assign upper_data[bank] = '0;
    end
    assign bank_data_masked[bank] = selected
        ? XLEN'(data_bank_rdata[bank] >> ((int'(addr_offset) % (64 / XLEN)) * XLEN)) : '0;
  end
  assign pair_hit = data_hit && !vector_probe && l1d_addr[3:0] == 0
      && (|load_pair_hit) && (|upper_valid);
  always_comb begin
    pair_data_hi = '0;
    for (int bank = 0; bank < DataBanks; bank++) pair_data_hi |= upper_data[bank];
    l1d_data = '0;
    for (int bank = 0; bank < DataBanks; bank++) l1d_data |= bank_data_masked[bank];
  end

`ifdef RAPT_V_EXTENSION
  logic l1d_rprobe_q;
  assign vector_probe = l1d_rprobe_q;
`else
  assign vector_probe = 1'b0;
`endif

  wire [XLEN-1:0] refill_last = refill_base | XLEN'((1 << L1dLineOffset) - 1);
  assign refill_base = {l1d_addr[XLEN-1:L1dLineOffset], {L1dLineOffset{1'b0}}};
  wire refill_in_ram = rapt_pkg::refill_ram_span(refill_base, refill_last);
  assign line_read_request = LineRefill && refill_safe;
  localparam int BeatWords = `RAPT_MEM_DATA_W / XLEN;
  wire demand_beat = !refill_line || refill_word == (addr_offset & ~L1D_LINE_LEN'(BeatWords - 1));
  wire [XLEN-1:0] demand_word = req_i.bus_rdata[
      (int'(addr_offset) % BeatWords)*XLEN+:XLEN];

  logic [7:0] rstrb_rv64;
`ifdef RAPT_RV64
  assign rstrb_rv64 = ({8{l1d_ralu == `RAPT_ALU_LWU_}} & 8'hf)
      | ({8{l1d_ralu == `RAPT_ALU_LD__}} & 8'hff);
`else
  assign rstrb_rv64 = '0;
`endif
  assign rstrb = (
      ({8{l1d_ralu == `RAPT_ALU_LB__}} & 8'h1)
    | ({8{l1d_ralu == `RAPT_ALU_LBU_}} & 8'h1)
    | ({8{l1d_ralu == `RAPT_ALU_LH__}} & 8'h3)
    | ({8{l1d_ralu == `RAPT_ALU_LHU_}} & 8'h3)
    | ({8{l1d_ralu == `RAPT_ALU_LW__}} & 8'hf)
    | rstrb_rv64
  );

  logic [XLEN-1:0] reservation;
  logic [3:0] reservation_size_m1;
  logic lr_interfered;
  // The LR that set the reservation has not retired yet.
  logic lr_uncommitted_q;
  assign exu_reservation = reservation;
  assign exu_reservation_size_m1 = reservation_size_m1;
  function automatic logic external_overlap(input logic [XLEN-1:0] first,
                                            input logic [3:0] size_m1);
    return external_write_valid_i
        && {1'b0, external_write_first_i} <= ({1'b0, first} + (XLEN + 1)'(size_m1))
        && external_write_last_i >= first;
  endfunction
  function automatic logic probe_overlap(input logic [XLEN-1:0] first);
    return probe_valid_i && (probe_addr_i[XLEN-1:ProbeLineOffW] == first[XLEN-1:ProbeLineOffW]);
  endfunction
  wire external_hits_reservation = reservation_valid
      && (external_overlap(reservation, reservation_size_m1) || probe_overlap(reservation));
  wire lr_physical_overlap = external_overlap(
      l1d_addr, l1d_ralu[1:0] == 2'b11 ? 4'd7 : 4'd3
  ) || probe_overlap(l1d_addr);
  wire external_hits_lr = l1d_atomic_lock
      && ((l1d_state == PTWAIT && (external_write_valid_i || probe_valid_i))
          || ((l1d_state == LD_CHECK || l1d_state == LD_A || l1d_state == LD_D)
              && lr_physical_overlap));

  assign exu_reservation_valid = reservation_valid && !external_hits_reservation;
  assign exu_reservation_blocked = external_write_pending_i || external_write_valid_i
      || probe_valid_i;

  always_ff @(posedge clock) begin
    if (reset || l1d_state == IDLE) lr_interfered <= 1'b0;
    else if (external_hits_lr) lr_interfered <= 1'b1;
  end

  always_ff @(posedge clock) begin
    if (reset || l1d_state == IDLE) begin
      ld_refill_poison_q <= 1'b0;
    end else if ((l1d_state == LD_A || l1d_state == LD_D) && (probe_overlap(
            l1d_addr
        ) || external_write_valid_i || cmu_bcast.cbo_inval || |st_i.fence_clear_set)) begin
      ld_refill_poison_q <= 1'b1;
    end
  end

  always_ff @(posedge clock) begin
    if (l1d_state == LD_A) mshr_rsp_data_q <= mshr_data;
  end

  assign s_rdata = l1d_state == LD_MSHR_RSP ? mshr_rsp_data_q
      : data_hit ? l1d_data : l1d_state == LD_D ? demand_word : '0;
  assign s_difftest_skip = (l1d_state == LD_MSHR_RSP || data_hit || s_trap)
      ? 1'b0 : req_i.bus_difftest_skip;
  assign s_trap = (l1d_state == TRAP) && !rec_store && (rec_addr == req_i.raddr)
      && !load_killed && !cmu_bcast.flush_pipe;
  assign s_cause = cause;
  // A load that lost its line to a probe returns to the queue, which issues it
  // again once it is the oldest. If it read again at once, it could keep older
  // loads from the L1D for as long as the probes continue.
  wire lost_load_retry = (l1d_state == LD_D) && load_lost_q && legacy_rvalid
      && (!refill_line || req_i.bus_rlast);
  assign s_rretry = req_i.rvalid && (rec_addr == req_i.raddr) && !cmu_bcast.flush_pipe
      && (lost_load_retry || ((l1d_state == LD_A) && !load_perm_denied_q
              && !cacheable_r && !req_i.ordered && !load_killed));
  assign s_rnonidempotent = rapt_pkg::addr_device(l1d_addr) || l1d_pbmt == 2'b10;
  assign s_rready = !load_killed && !cmu_bcast.flush_pipe
      && (((l1d_state == LD_A) && vector_probe && !load_perm_denied_q
              && req_i.rvalid && rec_addr == req_i.raddr)
          || ((l1d_state == LD_MSHR_RSP) && req_i.rvalid && rec_addr == req_i.raddr)
          || (req_i.rvalid && s_trap)
          || (data_hit && req_i.rvalid && rec_addr == req_i.raddr)
          || ((l1d_state == LD_D) && req_i.rvalid && legacy_rvalid && demand_beat && !demand_done
              && !req_i.bus_rerr && (rec_addr == req_i.raddr)));

  always_ff @(posedge clock) begin
    if (reset) begin
      l1d_state <= IDLE;
      load_context_q <= '0;
      ptw_context_q <= '0;
      load_perm_denied_q <= 1'b0;
      load_page_fault_q <= 1'b0;
      rec_store <= 1'b0;
      ld_fill_way_r <= '0;
      reservation <= 'h0;
      reservation_valid <= 1'b0;
      reservation_size_m1 <= 4'd3;
      lr_uncommitted_q <= 1'b0;
      l1d_atomic_lock <= 1'b0;
      load_killed <= 1'b0;
      load_lost_q <= 1'b0;
      refill_safe <= 1'b0;
      refill_line <= 1'b0;
      refill_word <= '0;
      demand_done <= 1'b0;
      ptw_sv48_q <= 1'b0;
`ifdef RAPT_V_EXTENSION
      l1d_rprobe_q <= 1'b0;
`endif
`ifdef RAPT_H_EXTENSION
      l1d_exec <= 1'b0;
      load_guest_q <= 1'b0;
      ptw_exec_q <= 1'b0;
      ptw_vs_bare_q <= 1'b0;
      ptw_mode_q <= 2'b00;
      rec_gpa <= '0;
      rec_gptw <= 1'b0;
`endif
    end else begin
      if (pm_i.ptw_req) begin
        ptw_context_q <= pm_i.ptw_request_context;
        ptw_sv48_q <= ptw_req_sv48;
`ifdef RAPT_H_EXTENSION
        ptw_exec_q <= ptw_req_exec;
        ptw_vs_bare_q <= ptw_req_guest && !csr_bcast.vsatp_en;
        ptw_mode_q <= ptw_req_mode;
`endif
      end
      // A probe kills a load in flight, so that it cannot return older data
      // than a load before it. The oldest load has no load before it. It keeps
      // its data, as repeated probes could starve it otherwise.
      if (probe_valid_i && l1d_state == LD_D && !req_i.ordered
          && addr_idx == wb_i.probe_set && addr_tag == wb_i.probe_tag) begin
        load_killed <= 1'b1;
        if (!load_killed) load_lost_q <= !demand_done && !s_rready;
      end
      if (external_hits_reservation) reservation_valid <= 1'b0;
      unique case (l1d_state)
        IDLE: begin
          load_killed <= 1'b0;
          load_lost_q <= 1'b0;
          load_perm_denied_q <= 1'b0;
          load_page_fault_q <= 1'b0;
          l1d_atomic_lock <= 1'b0;
`ifdef RAPT_V_EXTENSION
          l1d_rprobe_q <= 1'b0;
`endif
          if (idle_can_admit) begin
            if (mmu_en) begin
              if (req_i.exu_mmu_en && req_i.exu_valid) begin
                rec_store <= 1'b1;
                if (!pm_i.stlb_hit && pm_i.ptw_req) begin
                  l1d_addr <= req_i.exu_vaddr;
                  rec_addr <= req_i.exu_vaddr;
                  stlb_mmu <= 1'b1;
                  l1d_state <= PTWAIT;
                end
              end else if (load_admit) begin
                rec_store <= 1'b0;
                load_context_q <= req_i.rcontext;
                if (pm_i.tlb_hit) begin
                  l1d_addr <= XLEN'({dtlb_ptag, req_i.raddr[11:0]});
                  l1d_pbmt <= dtlb_pbmt;
                  load_page_fault_q <= pm_i.pf_load_tlb;
                  rec_addr <= req_i.raddr;
                  l1d_ralu <= req_i.ralu;
                  l1d_orig_misaligned <= req_i.rmisaligned;
                  l1d_check_valid <= req_i.rcheck_valid;
                  l1d_check_offset <= req_i.rcheck_offset;
                  l1d_check_size_m1 <= req_i.rcheck_size_m1;
                  l1d_orig_size_m1 <= req_i.rorig_size_m1;
                  l1d_atomic_lock <= req_i.atomic_lock;
`ifdef RAPT_V_EXTENSION
                  l1d_rprobe_q <= req_i.rprobe;
`endif
`ifdef RAPT_H_EXTENSION
                  l1d_exec <= req_i.rexec;
                  load_guest_q <= load_guest;
`endif
                  if (pm_i.cached_load_check) begin
                    load_perm_denied_q <= pm_i.cached_load_denied;
                    refill_safe <= dtlb_verdict[VCacheable] && dtlb_pbmt == 2'b00
                        && dtlb_verdict[VRefill];
                    if (pm_i.pf_load_tlb || pm_i.cached_load_denied) begin
                      cause <= pm_i.pf_load_tlb ? XLEN'(`RAPT_CAUSE_LOAD_PAGE_FAULT)
                          : XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT);
                      l1d_state <= TRAP;
                    end else l1d_state <= LD_A;
                  end else l1d_state <= LD_CHECK;
                end else if (pm_i.ptw_req) begin
                  l1d_addr <= req_i.raddr;
                  rec_addr <= req_i.raddr;
                  l1d_ralu <= req_i.ralu;
                  l1d_orig_misaligned <= req_i.rmisaligned;
                  l1d_check_valid <= req_i.rcheck_valid;
                  l1d_check_offset <= req_i.rcheck_offset;
                  l1d_check_size_m1 <= req_i.rcheck_size_m1;
                  l1d_orig_size_m1 <= req_i.rorig_size_m1;
                  l1d_atomic_lock <= req_i.atomic_lock;
`ifdef RAPT_V_EXTENSION
                  l1d_rprobe_q <= req_i.rprobe;
`endif
`ifdef RAPT_H_EXTENSION
                  l1d_exec <= req_i.rexec;
                  load_guest_q <= load_guest;
`endif
                  stlb_mmu <= 1'b0;
                  l1d_state <= PTWAIT;
                end
              end
            end else if (load_admit) begin
              rec_store <= 1'b0;
              load_context_q <= req_i.rcontext;
              l1d_addr <= rapt_pkg::canonical_paddr(req_i.raddr);
              l1d_pbmt <= 2'b00;
              rec_addr <= req_i.raddr;
              l1d_ralu <= req_i.ralu;
              l1d_orig_misaligned <= req_i.rmisaligned;
              l1d_check_valid <= req_i.rcheck_valid;
              l1d_check_offset <= req_i.rcheck_offset;
              l1d_check_size_m1 <= req_i.rcheck_size_m1;
              l1d_orig_size_m1 <= req_i.rorig_size_m1;
              l1d_atomic_lock <= req_i.atomic_lock;
`ifdef RAPT_V_EXTENSION
              l1d_rprobe_q <= req_i.rprobe;
`endif
`ifdef RAPT_H_EXTENSION
              l1d_exec <= req_i.rexec;
              load_guest_q <= load_guest;
`endif
              if (req_i.ptw_arvalid) l1d_state <= LD_CHECK;
              else begin
                load_perm_denied_q <= pm_i.capture_load_denied;
                refill_safe <= pm_i.capture_refill_safe;
                l1d_state <= LD_A;
              end
            end
          end
        end
        PTWAIT: begin
          if (pm_i.cancel_walk) begin
            stlb_mmu <= 1'b0;
            l1d_state <= IDLE;
          end else if (pm_i.ptw_read_error) begin
            cause <= stlb_mmu ? `RAPT_CAUSE_STORE_ACC_FAULT : `RAPT_CAUSE_LOAD_ACC_FAULT;
            stlb_mmu <= 1'b0;
            l1d_state <= TRAP;
          end else if (pm_i.ptw_pmp_abort) begin
            if (stlb_mmu) begin
              cause <= `RAPT_CAUSE_STORE_ACC_FAULT;
              stlb_mmu <= 1'b0;
            end else begin
              cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
            end
            l1d_state <= TRAP;
          end else if (ptw_done) begin
            if (stlb_mmu) begin
              stlb_mmu <= 1'b0;
              l1d_state <= IDLE;
            end else begin
              l1d_addr <= XLEN'({ptw_result_ptag, l1d_addr[11:0]});
              l1d_pbmt <= ptw_result_pbmt;
              load_page_fault_q <= pm_i.pf_load_ptw;
              l1d_state <= LD_CHECK;
            end
          end else if (ptw_fault) begin
`ifdef RAPT_H_EXTENSION
            if (stlb_mmu) begin
              cause <= ptw_guest_fault
                  ? `RAPT_CAUSE_STORE_GUEST_PAGE_FAULT : `RAPT_CAUSE_STORE_PAGE_FAULT;
              stlb_mmu <= 1'b0;
            end else begin
              cause <= ptw_guest_fault
                  ? `RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT : `RAPT_CAUSE_LOAD_PAGE_FAULT;
            end
            rec_gpa <= ptw_fault_gpa;
            rec_gptw <= ptw_fault_ptw;
`else
            if (stlb_mmu) begin
              cause <= 'hf;
              stlb_mmu <= 1'b0;
            end else begin
              cause <= 'hd;
            end
`endif
            l1d_state <= TRAP;
          end
        end
        TRAP: begin
          l1d_state <= IDLE;
        end
        LD_CHECK: begin
          refill_safe <= cacheable_r && pm_i.refill_pmp_uniform
              && L1dLineOffset <= 12 && refill_in_ram;
          if (cmu_bcast.flush_pipe) begin
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (load_page_fault_q) begin
            cause <= `RAPT_CAUSE_LOAD_PAGE_FAULT;
            l1d_state <= TRAP;
          end else if (req_i.ptw_arvalid) begin
            l1d_state <= LD_CHECK;
          end else if (pm_i.capture_load_denied) begin
            load_perm_denied_q <= 1'b1;
            cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
            l1d_state <= TRAP;
          end else begin
            load_perm_denied_q <= 1'b0;
            l1d_state <= LD_A;
          end
        end
        LD_A: begin
          if (load_perm_denied_q) begin
            cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
            l1d_state <= TRAP;
          end else if (cmu_bcast.flush_pipe) begin
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (vector_probe && req_i.rvalid && rec_addr == req_i.raddr) begin
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (!cacheable_r && !req_i.ordered) begin
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (wb_i.load_miss_wb_hold) begin
            l1d_state <= LD_A;
          end else if (mshr_complete) begin
            if (mshr_error) begin
              cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
              l1d_state <= TRAP;
            end else begin
              l1d_state <= LD_MSHR_RSP;
            end
          end else if (mshr_release || mshr_store_yield) begin
            l1d_state <= IDLE;
          end else if (l1d_atomic_lock) begin
            if (tag_hit) begin
              reservation <= l1d_addr;
              reservation_valid <= !lr_interfered && !external_hits_lr;
              reservation_size_m1 <= l1d_ralu[1:0] == 2'b11 ? 4'd7 : 4'd3;
              lr_uncommitted_q <= 1'b1;
              l1d_addr <= '0;
              l1d_state <= IDLE;
            end else if (legacy_rready && !req_i.ptw_arvalid) begin
              l1d_state <= LD_D;
              ld_fill_way_r <= ld_fill_way;
              refill_line <= line_read_request;
              refill_word <= '0;
              demand_done <= 1'b0;
            end
          end else if (tag_hit) begin
            l1d_addr <= '0;
            l1d_state <= IDLE;
          end else if (l1d_sram_busy) begin
            l1d_state <= LD_A;
          end else if (legacy_rready && !req_i.ptw_arvalid) begin
            l1d_state <= LD_D;
            ld_fill_way_r <= ld_fill_way;
            refill_line <= line_read_request;
            refill_word <= '0;
            demand_done <= 1'b0;
          end
        end
        LD_D: begin
          if (cmu_bcast.flush_pipe) begin
            load_killed <= 1'b1;
            load_lost_q <= 1'b0;
          end
          if (legacy_rvalid) begin
            if (demand_beat && !demand_done) begin
              demand_done <= !req_i.bus_rerr;
              if (!req_i.bus_rerr && l1d_atomic_lock && !load_killed && !cmu_bcast.flush_pipe) begin
                reservation <= l1d_addr;
                reservation_valid <= !lr_interfered && !external_hits_lr;
                reservation_size_m1 <= l1d_ralu[1:0] == 2'b11 ? 4'd7 : 4'd3;
                lr_uncommitted_q <= 1'b1;
              end
            end
            refill_word <= refill_word + L1D_LINE_LEN'(BeatWords);
            if (!refill_line || req_i.bus_rlast) begin
              if (load_killed || cmu_bcast.flush_pipe || demand_done
                  || (demand_beat && !req_i.bus_rerr))
                l1d_state <= IDLE;
              else begin
                cause <= `RAPT_CAUSE_LOAD_ACC_FAULT;
                l1d_state <= TRAP;
              end
            end
          end
        end
        LD_MSHR_RSP: begin
          if (cmu_bcast.flush_pipe || req_i.rvalid || req_i.wvalid) l1d_state <= IDLE;
        end
        default: begin
          l1d_addr <= '0;
          l1d_state <= IDLE;
        end
      endcase

      if (req_i.exu_reservation_clear || external_hits_lr) reservation_valid <= 1'b0;

      // A flush that squashes the LR also takes its reservation back. Atomics
      // flush the pipe when they retire: this flush keeps the reservation.
      if (cmu_bcast.atomic_retired) lr_uncommitted_q <= 1'b0;
      else if (cmu_bcast.flush_pipe) begin
        if (lr_uncommitted_q) reservation_valid <= 1'b0;
        lr_uncommitted_q <= 1'b0;
      end
    end
  end

  // Drive output interface.
  assign ld_o.state = l1d_state;
  assign ld_o.addr = l1d_addr;
  assign ld_o.pbmt = l1d_pbmt;
  assign ld_o.ralu = l1d_ralu;
  assign ld_o.orig_misaligned = l1d_orig_misaligned;
  assign ld_o.check_valid = l1d_check_valid;
  assign ld_o.check_offset = l1d_check_offset;
  assign ld_o.check_size_m1 = l1d_check_size_m1;
  assign ld_o.orig_size_m1 = l1d_orig_size_m1;
  assign ld_o.atomic_lock = l1d_atomic_lock;
  assign ld_o.rec_addr = rec_addr;
  assign ld_o.rec_store = rec_store;
  assign ld_o.cause = cause;
  assign ld_o.stlb_mmu = stlb_mmu;
  assign ld_o.load_context_q = load_context_q;
  assign ld_o.ptw_context_q = ptw_context_q;
  assign ld_o.load_perm_denied_q = load_perm_denied_q;
  assign ld_o.load_killed = load_killed;
  assign ld_o.refill_safe = refill_safe;
  assign ld_o.refill_line = refill_line;
  assign ld_o.refill_word = refill_word;
  assign ld_o.refill_base = refill_base;
  assign ld_o.line_read_request = line_read_request;
  assign ld_o.rstrb = rstrb;
  assign ld_o.ld_fill_way_r = ld_fill_way_r;
  assign ld_o.ld_refill_poison_q = ld_refill_poison_q;
  assign ld_o.mshr_rsp_data_q = mshr_rsp_data_q;
  assign ld_o.vector_probe = vector_probe;
  assign ld_o.load_way_data_ready = load_way_data_ready;
  assign ld_o.tag_hit = tag_hit;
  assign ld_o.data_hit = data_hit;
  assign ld_o.l1d_data = l1d_data;
  assign ld_o.reservation_valid = reservation_valid;
  assign ld_o.ptw_sv48_q = ptw_sv48_q;
`ifdef RAPT_H_EXTENSION
  assign ld_o.l1d_exec = l1d_exec;
  assign ld_o.load_guest_q = load_guest_q;
  assign ld_o.ptw_exec_q = ptw_exec_q;
  assign ld_o.ptw_vs_bare_q = ptw_vs_bare_q;
  assign ld_o.ptw_mode_q = ptw_mode_q;
  assign ld_o.rec_gpa = rec_gpa;
  assign ld_o.rec_gptw = rec_gptw;
`endif

  `RAPT_SVA_IMPLY(clock, reset, L1D_REFILL_LAST, l1d_state == LD_D && refill_line && legacy_rvalid,
                  req_i.bus_rlast == (refill_word == L1D_LINE_LEN'(L1D_LINE_SIZE - BeatWords)))
  `RAPT_SVA_IMPLY(clock, reset, L1D_MMIO_READ_REQUIRES_ORDER,
                  legacy_arvalid && !bus_ar_ptw && !cacheable_r, req_i.ordered)
  `RAPT_SVA_IMPLY(clock, reset, L1D_RETRY_NO_COMPLETION_OR_READ, s_rretry,
                  !s_rready && !s_trap && !(legacy_arvalid && !bus_ar_ptw))
  `RAPT_SVA_NEXT(clock, reset, L1D_RETRY_RELEASES_OWNER, s_rretry, l1d_state == IDLE)
  `RAPT_SVA_IMPLY(clock, reset, L1D_PERMISSION_STAGE_BLOCKS_ACCESS,
                  (l1d_state == LD_CHECK) || (l1d_state == LD_A && load_perm_denied_q),
                  !s_rready && !(legacy_arvalid && !bus_ar_ptw))
`ifdef RAPT_SVA_ACTIVE
  logic l1d_permission_stage_denied;
  assign l1d_permission_stage_denied = !cmu_bcast.flush_pipe && (
      (l1d_state == LD_CHECK && !req_i.ptw_arvalid && pm_i.capture_load_denied)
      || (l1d_state == LD_A && load_perm_denied_q));
  logic l1d_lr_hit_establishes_reservation;
  assign l1d_lr_hit_establishes_reservation = data_hit
      && l1d_atomic_lock && !cmu_bcast.flush_pipe
      && !req_i.exu_reservation_clear && !external_hits_lr && !lr_interfered;
  logic l1d_lr_response_establishes_reservation;
  assign l1d_lr_response_establishes_reservation = (l1d_state == LD_D)
      && legacy_rvalid && demand_beat && !demand_done && !req_i.bus_rerr
      && l1d_atomic_lock && !load_killed && !cmu_bcast.flush_pipe
      && !req_i.exu_reservation_clear && !external_hits_lr && !lr_interfered;
  logic l1d_killed_lr_response_no_new_reservation;
  assign l1d_killed_lr_response_no_new_reservation = (l1d_state == LD_D)
      && legacy_rvalid && l1d_atomic_lock && !reservation_valid
      && (load_killed || cmu_bcast.flush_pipe);
`endif
  `RAPT_SVA_NEXT(clock, reset, L1D_PERMISSION_STAGE_DENIED, l1d_permission_stage_denied,
                 l1d_state == TRAP)
  `RAPT_SVA_NEXT(
      clock, reset, L1D_PERMISSION_STAGE_WAITS_FOR_PTW,
      l1d_state == LD_CHECK && req_i.ptw_arvalid && !load_page_fault_q && !cmu_bcast.flush_pipe,
      l1d_state == LD_CHECK)
  `RAPT_SVA_NEXT(clock, reset, L1D_LR_HIT_ESTABLISHES_RESERVATION,
                 l1d_lr_hit_establishes_reservation, reservation_valid && reservation == $past
                 (l1d_addr))
  `RAPT_SVA_NEXT(clock, reset, L1D_LR_RESPONSE_ESTABLISHES_RESERVATION,
                 l1d_lr_response_establishes_reservation, reservation_valid && reservation == $past
                 (l1d_addr))
  `RAPT_SVA_NEXT(clock, reset, L1D_KILLED_LR_RESPONSE_NO_NEW_RESERVATION,
                 l1d_killed_lr_response_no_new_reservation, !reservation_valid)
`ifdef RAPT_SVA_ACTIVE
`ifdef RAPT_V_EXTENSION
  logic sva_rprobe_active;
  assign sva_rprobe_active = l1d_state == LD_A && !load_perm_denied_q
      && !cmu_bcast.flush_pipe && req_i.rvalid && rec_addr == req_i.raddr;
  `RAPT_SVA_IMPLY(clock, reset, L1D_RPROBE_CAPTURED_MATCHES, sva_rprobe_active,
                  vector_probe == req_i.rprobe)
`endif
`endif
endmodule
