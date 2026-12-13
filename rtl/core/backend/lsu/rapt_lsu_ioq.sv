`include "rapt.svh"
`include "rapt_if.svh"

// In-Order Queue (IOQ): dispatch ring for loads / stores / atomic ops.
//
// Responsibilities:
//   * Buffer L/S micro-ops in dispatch order (head retires, tail enqueues)
//   * Resolve load/store addresses against L1D (MMU translate via exu_l1d)
//   * Issue loads OoO with older-store hazard detection
//   * Forward operands from in-flight ALU/IOQ writebacks
//   * Drive `ioq_completion_result` writeback when head load/store completes
//
// Design notes:
//   * One held lookup; cacheable misses may park in MSHRs and replay after wake
//   * Atomics and uncached MMIO loads serialize at head only
//   * Stores always wait at head (no speculative writes)
/* verilator lint_off PINCONNECTEMPTY */
module rapt_lsu_ioq #(
    parameter rapt_pkg::core_config_t Cfg               = rapt_pkg::CoreConfig,
    parameter type                    SlotT             = rapt_pkg::dispatch_slot_t,
    parameter int unsigned            NumSlots          = Cfg.dispatch_width,
    parameter int unsigned            NumCompletions    = Cfg.completion_ports,
    parameter type                    CompletionT       = rapt_pkg::completion_t,
    parameter type                    ResultT           = CompletionT,
    parameter unsigned                IOQ_SIZE          = Cfg.ioq_entries,
    parameter unsigned                ROB_SIZE          = Cfg.rob_entries,
    parameter unsigned                PLEN              = rapt_pkg::index_bits(Cfg.phys_regs),
    parameter unsigned                RLEN              = rapt_pkg::index_bits(Cfg.arch_regs),
    parameter unsigned                XLEN              = Cfg.xlen,
    parameter bit                     RegisterAddresses = 1'b1,
    parameter bit                     LateOperands = 1'b0,
    parameter int                     IntegerReadPorts = 1,
    parameter bit                     WithCoherentDma = 0,
    parameter int unsigned            StoreSetEntries = `RAPT_LSU_MDP_ENTRIES
) (
    input CompletionT completion[NumCompletions],
    input logic [1:0][PLEN-1:0] int_source_regs[NumSlots],
    output logic [PLEN-1:0] operand_read_address[IntegerReadPorts],
    input logic [XLEN-1:0] operand_read_value[IntegerReadPorts],
    input logic operand_read_valid[IntegerReadPorts],
    // Live FEU result for resident FP store data only. It never feeds load
    // selection, forwarding or issue; the registered copy covers allocation.
    input CompletionT local_fp_wake[NumCompletions],
    input clock,
    input reset,

    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    pmp_state_if.in pmp_state,
    input logic cancel_pending,
    input logic cancel_valid,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_head,
    input logic [$clog2(ROB_SIZE)-1:0] cancel_owner,
    output logic lsu_younger_busy,

    // Dispatch source (read-only view of rou_exu, drive accepts via disp.io)
    input SlotT dispatch[NumSlots],
    dpu_ioq_if.ioq disp,

    // Forwarding sources (other writeback buses)

    // Outputs to memory subsystem & ROB writeback
    lsu_pipe_if.master exu_lsu,
    lsu_l1d_mmu_if.master exu_l1d,
    output ResultT exu_ioq_bcast,
    output CompletionT sq_store_payload,
    input logic wb_accept,
    output logic sq_handoff_valid,
    output logic sq_forward_pending,
    output logic [4:0] sq_handoff_alu,
    output logic [XLEN-1:0] sq_waddr_hi,
    output logic [XLEN-1:0] sq_waddr_third,
    output logic [2:0][1:0] sq_wpbmt,
    output rapt_pkg::mem_context_t sq_context,
    output logic sq_atomic,
    output logic sq_acquire,  // valid with accepted store completion

    // A2: PMU: one-cycle pulse when IOQ becomes full
    /* verilator lint_off UNUSEDSIGNAL */
    output logic pmu_ioq_full
    /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  localparam unsigned IOQLen = $clog2(IOQ_SIZE);
  // Head-relative age and next-entry indices rely on IOQLen-bit wrap-around.
  if (!(IOQ_SIZE > 1 && (IOQ_SIZE & (IOQ_SIZE - 1)) == 0)) begin : g_invalid_ioq_size
    $error("IOQ_SIZE must be a power of two greater than one");
  end
  if (StoreSetEntries != 0 && (StoreSetEntries & (StoreSetEntries - 1)) != 0) begin : g_invalid_mdp
    $error("StoreSetEntries must be zero or a power of two");
  end
  localparam bit SpecLoadBypass = StoreSetEntries > 0;
  localparam int MdpIdxBits = StoreSetEntries > 1 ? $clog2(StoreSetEntries) : 1;
  localparam unsigned ROBLen = $clog2(ROB_SIZE);
  localparam unsigned GenBits = $bits(dispatch[0].generation);
  localparam unsigned WordOffBits = $clog2(XLEN / 8);
  localparam unsigned PageOffBits = 12;
  localparam unsigned PaddrW = `RAPT_PADDR_BITS;
  // A completion is architectural only while its IOQ owner survives this
  // cycle. Keep the kill decision common to load, store and early load paths.
  CompletionT ioq_completion_result;
  always_comb begin
    exu_ioq_bcast = '0;
    `RAPT_LSU_COMPLETION_COPY(exu_ioq_bcast, ioq_completion_result)
  end
  wire completion_kill = reset || cmu_bcast.flush_pipe;

  localparam int unsigned NWB = NumCompletions;
  logic            wb_valid [NWB];
  logic [PLEN-1:0] wb_prd   [NWB];
  logic [XLEN-1:0] wb_result[NWB];
  for (genvar p = 0; p < NWB; p++) begin : g_completion_view
    assign wb_valid[p] = completion[p].valid;
    assign wb_prd[p] = completion[p].prd;
    assign wb_result[p] = completion[p].result;
  end


  logic [IOQLen-1:0] wake_next_idx;
  logic [XLEN-1:0] wake_next_addr, wake_next_raw_addr;
  logic wake_next_req_valid, wake_next_fold_valid;

  logic [IOQ_SIZE-1:0] forward_candidate;
  logic [IOQ_SIZE-1:0] integer_data_required;
  logic [XLEN-1:0] head_store_data;
  logic head_integer_ready;
  logic [XLEN-1:0] late_addr[IOQ_SIZE], late_addr_storage[IOQ_SIZE];
  logic [IntegerReadPorts-1:0] late_agu_valid;
  logic [IOQLen-1:0] late_agu_index[IntegerReadPorts];
  logic [XLEN-1:0] late_agu_address[IntegerReadPorts];
  logic [IOQ_SIZE-1:0] late_stored_prepared;
  logic [IOQ_SIZE-1:0] late_addr_ready, late_prepared;
  logic alloc_addr_valid[NumSlots];
  logic alloc_base_ready[NumSlots];
  logic [11:0] alloc_immediate[NumSlots];
  wire [PLEN-1:0] late_base_source[IOQ_SIZE], late_data_source[IOQ_SIZE];
  logic [XLEN-1:0] alloc_addr_value[NumSlots];
  wire [XLEN-1:0] dispatch_stable_addr[NumSlots];
  // === IOQ state ===
  logic [IOQ_SIZE-1:0] ioq_valid;
  // Width-stable occupancy probes for the C++ PMU. Reading ioq_valid through
  // a uint8_t silently truncated configurations with more than eight entries,
  // while comparing it with 8'hff never detected full 2/4-entry queues.
  logic pmu_ioq_any_valid  /*verilator public_flat_rd*/;
  logic pmu_ioq_all_full  /*verilator public_flat_rd*/;
  logic [IOQLen-1:0] ioq_tail_a;
  logic [IOQLen-1:0] ioq_head;
  logic [PcW-1:0] ioq_pc[IOQ_SIZE];
  logic [IOQLen-1:0] load_req_sel_idx;
  logic [IOQLen-1:0] bcast_idx;

  logic [IOQ_SIZE-1:0] ioq_base_ready, ioq_data_ready;
  logic [PLEN-1:0] ioq_pr1[IOQ_SIZE];
  logic [PLEN-1:0] ioq_pr2[IOQ_SIZE];
  logic ioq_c[IOQ_SIZE];
  /* verilator lint_off UNUSEDSIGNAL */
  logic ioq_word[IOQ_SIZE];  // reserved for RV64 sub-word
  /* verilator lint_on UNUSEDSIGNAL */
  // Request ownership is also consulted by replay tracking and selection.
  logic b_req_valid_q;
  logic [IOQLen-1:0] b_req_idx_q;
  logic [$clog2(IOQ_SIZE)-1:0] active_idx;

  logic [5:0] ioq_alu[IOQ_SIZE];
  logic [XLEN-1:0] ioq_vj[IOQ_SIZE];
  logic [XLEN-1:0] ioq_vk[IOQ_SIZE];
  logic [ROBLen-1:0] ioq_dest[IOQ_SIZE];
  logic [11:0] ioq_imm[IOQ_SIZE];
  logic [4:0] ioq_store_walu[IOQ_SIZE];

  logic [ROBLen-1:0] rob_head_prev_q;
  logic [IOQ_SIZE-1:0] ioq_rob_committed_q;
  logic [IOQ_SIZE-1:0] ioq_rob_committed_now;
  logic [IOQ_SIZE-1:0] ioq_rob_committed;
  logic [IOQ_SIZE-1:0] ioq_younger;
  logic [IOQ_SIZE-1:0] ioq_cancel_mask;
  logic ioq_cancel_any;
  logic [IOQLen-1:0] ioq_cancel_tail;
  logic [IOQLen:0] ioq_cancel_count;
  wire [ROBLen-1:0] rob_head_delta = cmu_bcast.rob_head - rob_head_prev_q;
  always_ff @(posedge clock) begin
    if (reset) rob_head_prev_q <= '0;
    else rob_head_prev_q <= cmu_bcast.rob_head;
  end
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_ioq_younger
    // An early-broadcasted load may commit in the ROB while still waiting to
    // pop from the 2-wide IOQ head under wider commit widths. Once rob_head
    // passes ioq_dest[e], circular ROB age comparison wraps and would falsely
    // classify that committed oldest entry as younger than cancel_owner.
    wire [ROBLen-1:0] dest_offset = ioq_dest[e] - rob_head_prev_q;
    assign ioq_rob_committed_now[e] = ioq_valid[e] && (dest_offset < rob_head_delta);
    assign ioq_rob_committed[e] = ioq_rob_committed_q[e] || ioq_rob_committed_now[e];
    assign ioq_younger[e] = ioq_valid[e] && !ioq_rob_committed[e] && `RAPT_ROB_YOUNGER(
            ioq_dest[e], cancel_owner, cancel_head);
  end
  assign ioq_cancel_mask = cancel_valid ? ioq_younger : '0;
  always_comb begin
    ioq_cancel_any = 1'b0;
    ioq_cancel_tail = ioq_tail_a;
    ioq_cancel_count = '0;
    if (cancel_valid) begin
      for (int age = 0; age < IOQ_SIZE; age++) begin
        automatic logic [IOQLen-1:0] idx;
        idx = ioq_head + IOQLen'(age);
        if (ioq_cancel_mask[idx]) begin
          ioq_cancel_count += (IOQLen + 1)'(1);
          if (!ioq_cancel_any) begin
            ioq_cancel_any = 1'b1;
            ioq_cancel_tail = idx;
          end
        end
      end
    end
  end
`ifdef RAPT_SVA_ACTIVE
  logic ioq_cancel_is_suffix;
  always_comb begin
    automatic logic seen_cancel;
    seen_cancel = 1'b0;
    ioq_cancel_is_suffix = 1'b1;
    for (int age = 0; age < IOQ_SIZE; age++) begin
      automatic logic [IOQLen-1:0] idx;
      idx = ioq_head + IOQLen'(age);
      if (ioq_cancel_mask[idx]) seen_cancel = 1'b1;
      else if (seen_cancel && ioq_valid[idx]) ioq_cancel_is_suffix = 1'b0;
    end
  end
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_CANCEL_SUFFIX, cancel_valid,
                  ioq_cancel_is_suffix)
`endif

  logic [IOQ_SIZE-1:0] ioq_wen;
  logic [IOQ_SIZE-1:0] ioq_mmu_en;
  rapt_pkg::mem_context_t ioq_context[IOQ_SIZE];
  rapt_pkg::mem_context_t dispatch_context;
  logic [7:0] mem_context_version_q;
  logic mem_context_invalidate;
  assign mem_context_invalidate = cmu_bcast.mem_context_invalidate;
  always_ff @(posedge clock) begin
    if (reset) mem_context_version_q <= '0;
    else if (mem_context_invalidate) mem_context_version_q <= mem_context_version_q + 1'b1;
  end
  logic guest_data_pbmte;
  assign guest_data_pbmte = (csr_bcast.hgatp_en && csr_bcast.menvcfg_pbmte)
      || (csr_bcast.vsatp_en && csr_bcast.henvcfg_pbmte);
  assign dispatch_context = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv:
          (
          csr_bcast.priv == `RAPT_PRIV_M && csr_bcast.mprv
          ) ?
          csr_bcast.mpp
          :
          csr_bcast.priv,
          sum: csr_bcast.eff_data_guest ? csr_bcast.vs_sum : csr_bcast.sum,
          mxr: csr_bcast.eff_data_guest ? (csr_bcast.mxr || csr_bcast.vs_mxr) : csr_bcast.mxr,
          pbmte: csr_bcast.eff_data_guest ? guest_data_pbmte : csr_bcast.menvcfg_pbmte,
          asid: csr_bcast.eff_data_guest
              ? (csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0)
              : csr_bcast.satp_asid,
          version: mem_context_version_q
      };

`ifdef RAPT_SSNPM
  localparam bit PointerMasking = XLEN == 64;
`elsif RAPT_SMNPM
  localparam bit PointerMasking = XLEN == 64;
`else
  localparam bit PointerMasking = 1'b0;
`endif
  function automatic logic [XLEN-1:0] data_address(input logic [XLEN-1:0] raw);
    if (PointerMasking) begin
      // A privilege or *envcfg change serializes the pipeline. Resident
      // addresses keep this setting until they are used or flushed.
      return XLEN'(rapt_pkg::mask_pointer(64'(raw), csr_bcast.data_pmm, csr_bcast.data_pmm_sext));
    end else begin
      return raw;
    end
  endfunction
  logic [IOQ_SIZE-1:0] ioq_trap;
  logic [IOQ_SIZE-1:0] ioq_mmu_fault;
  // Only the head translates a store. Keep its two physical page numbers
  // once; translation preserves the offset already owned by its address.
  logic [PaddrW-1:PageOffBits] head_paddr_page_q, head_paddr_hi_page_q;
  logic [XLEN-1:0] head_paddr, head_paddr_hi, head_store_mmu_tval_q;
  logic [5:0] head_store_mmu_cause_q;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] head_store_mmu_gpaddr_q;
  logic head_store_mmu_gptw_q;
`endif
  logic [1:0] head_pbmt_q, head_pbmt_hi_q;
  logic [IOQ_SIZE-1:0] ioq_mmu_second;
  logic [IOQ_SIZE-1:0] ioq_ren;
  logic [IOQ_SIZE-1:0] ioq_atom;
  logic [IOQ_SIZE-1:0] ioq_acquire;
  logic [IOQ_SIZE-1:0] ioq_release;
  logic [IOQ_SIZE-1:0] ioq_fp_valid;
  localparam int FpTagBits = $bits(rapt_pkg::fp_wait_t);
  // FP load results and FP store operands are never live in the same entry.
  wire [63:0] ioq_fp_store_data[IOQ_SIZE];
  logic [FpTagBits-1:0] ioq_fp_store_tag[IOQ_SIZE];
  logic [         5:0] ioq_fp_op            [IOQ_SIZE];

  // OoO load completion tracking
  logic [IOQ_SIZE-1:0] ioq_complete;
  logic [IOQ_SIZE-1:0] ioq_load_trap;
  logic [IOQ_SIZE-1:0] ioq_load_skip;
  logic [    XLEN-1:0] ioq_rdata            [IOQ_SIZE];
  wire  [        63:0] ioq_fp_rdata64       [IOQ_SIZE];
  logic [         5:0] ioq_load_cause       [IOQ_SIZE];
`ifdef SYNTHESIS
  localparam int PhysIoqSize = (`RAPT_FPGA_LUTRAM && IOQ_SIZE < 32) ? 32 : IOQ_SIZE;
`else
  localparam int PhysIoqSize = IOQ_SIZE;
`endif
  localparam int PhysIoqLen = $clog2(PhysIoqSize);
  // An A response writes one slot, and only the head reads its saved tval.
  logic [XLEN-1:0] ioq_load_tval[PhysIoqSize];
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] ioq_load_gpaddr[PhysIoqSize];
  logic [IOQ_SIZE-1:0] ioq_load_gptw;
`endif

  logic [  IOQLen-1:0] ioq_issue_idx;
  logic                ioq_issue_found;
  logic [IOQ_SIZE-1:0] ioq_load_issue_vec;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [IOQ_SIZE-1:0] ioq_older_memory_blk;  // Retained for IOQ testbench visibility.
  /* verilator lint_on UNUSEDSIGNAL */
  logic [IOQ_SIZE-1:0] ioq_issue_memory_blk;
  logic [IOQ_SIZE-1:0] ioq_older_unresolved_store;
  logic [IOQ_SIZE-1:0] ioq_mdp_wait;
  logic [IOQ_SIZE-1:0] ioq_spec_issued;
  logic [IOQ_SIZE-1:0] ioq_spec_poison;
  logic [IOQ_SIZE-1:0] spec_overlap_hit;
  logic [IOQ_SIZE-1:0] spec_kill_live;
  logic [IOQ_SIZE-1:0] spec_replay_done;
  logic b_capture_spec;
  logic [IOQLen-1:0] b_capture_idx;
  logic [IOQ_SIZE-1:0] ioq_fwd1_hit;
  logic [IOQ_SIZE-1:0] ioq_fwd2_hit;
  logic [    XLEN-1:0] ioq_fwd1_val         [IOQ_SIZE];
  logic [    XLEN-1:0] ioq_fwd2_val         [IOQ_SIZE];

  // Registered A-channel request stage. This is the single timing boundary
  // between a stored base operand (plus combinational AGU/overlap/select)
  // and a stable L1D request. Nonzero offsets capture the sum on the same
  // edge. Zero-offset/atomic addresses skip the adder.
  logic                load_req_valid_q;
  logic [IOQ_SIZE-1:0] ioq_needs_ordered;
  logic [IOQ_SIZE-1:0] ioq_miss_wait;
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) ioq_miss_wait <= '0;
    else begin
      if (exu_lsu.miss_wake) ioq_miss_wait <= '0;
      else if (cancel_valid) ioq_miss_wait <= ioq_miss_wait & ~ioq_cancel_mask;
      if (exu_lsu.rvalid && exu_lsu.rmiss)
        ioq_miss_wait[active_idx] <= !exu_lsu.miss_wake && !ioq_cancel_mask[active_idx];
    end
  end
  logic                   [IOQLen-1:0] load_req_idx_q;
  logic                   [  XLEN-1:0] load_req_addr_q;
  logic                   [       4:0] load_req_alu_q;
  logic                                load_req_atomic_q;
  logic                                load_req_release_q;
  logic                                load_req_ordered_q;
  logic [PcW-1:0] load_req_pc_q;
  rapt_pkg::mem_context_t              load_req_context_q;
  logic                                load_req_fp64_q;

  logic                                ioq_valid_found;
  logic [IOQ_SIZE-1:0] ioq_early_bcasted;
  wire [IOQLen-1:0] ioq_head_plus1 = ioq_head + IOQLen'(1);
  logic publish_second;
  wire ioq_pop_two = ioq_valid_found && IOQ_SIZE > 1
      && ioq_valid[ioq_head_plus1] && !(cancel_pending && ioq_younger[ioq_head_plus1])
      && (ioq_early_bcasted[ioq_head_plus1] || publish_second);
  wire [1:0] ioq_pop_count = ioq_pop_two ? 2'd2 : {1'b0, ioq_valid_found};
  wire [IOQ_SIZE-1:0] ioq_retiring_mask;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_retiring
    assign ioq_retiring_mask[e] = (ioq_valid_found && ioq_head == IOQLen'(e))
        || (ioq_pop_two && ioq_head_plus1 == IOQLen'(e));
  end
  logic                                reservation_match;
  wire [PhysIoqLen-1:0] phys_active_idx = PhysIoqLen'(active_idx);
  wire [PhysIoqLen-1:0] phys_ioq_head = PhysIoqLen'(ioq_head);

  always_ff @(posedge clock) begin
    if (exu_lsu.rvalid && exu_lsu.rready && !ioq_retiring_mask[active_idx]
        && !spec_kill_live[active_idx]) begin
      ioq_load_tval[phys_active_idx] <= exu_lsu.tval;
`ifdef RAPT_H_EXTENSION
      ioq_load_gpaddr[phys_active_idx] <= exu_lsu.gpaddr;
      ioq_load_gptw[active_idx] <= exu_lsu.gptw;
`endif
    end
  end

  assign pmu_ioq_any_valid = |ioq_valid;
  assign pmu_ioq_all_full  = &ioq_valid;

  int alloc_slot[IOQ_SIZE];
  int unsigned allocation_count;
  // Completion metadata is immutable until its slot is reused. Each accepted
  // dispatch lane writes one RAM bank; a narrow slot tag selects its bank.
  // Keep PC and C in flops for the timing-critical broadcast NPC path.
  localparam int LaneBits = (NumSlots > 1) ? $clog2(NumSlots) : 1;
  typedef struct packed {
    logic [GenBits-1:0] generation;
    logic [PLEN-1:0] prd;
    logic [RLEN-1:0] rd;
  } ioq_completion_payload_t;
  logic [LaneBits-1:0] ioq_payload_lane[IOQ_SIZE];
  logic [IOQLen-1:0] payload_write_idx[NumSlots];
  logic [IOQLen-1:0] early_b_idx, early_idx_r;
  ioq_completion_payload_t ioq_completion_bcast;
  ioq_completion_payload_t completion_head_lane[NumSlots];
  ioq_completion_payload_t completion_a_lane[NumSlots];
  ioq_completion_payload_t completion_b_lane[NumSlots];
  ioq_completion_payload_t completion_early_lane[NumSlots];
`ifdef RAPT_SVA_ACTIVE
  ioq_completion_payload_t completion_bcast_lane[NumSlots];
`endif
  always_comb begin
    int unsigned preceding;
    preceding = 0;
    for (int s = 0; s < NumSlots; s++) begin
      payload_write_idx[s] = ioq_tail_a + IOQLen'(preceding);
      if (disp.accept[s]) preceding++;
    end
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_payload_bank
    ioq_completion_payload_t completion_info[PhysIoqSize];
    wire [PhysIoqLen-1:0] phys_payload_widx = PhysIoqLen'(payload_write_idx[s]);
    wire [PhysIoqLen-1:0] phys_early_b_idx = PhysIoqLen'(early_b_idx);
    wire [PhysIoqLen-1:0] phys_early_idx_r = PhysIoqLen'(early_idx_r);
    always_ff @(posedge clock) begin
      if (disp.accept[s]) begin
        completion_info[phys_payload_widx] <= '{
            generation: dispatch[s].generation,
            prd: dispatch[s].prd,
            rd: dispatch[s].uop.rd
        };
      end
    end
    // Read every candidate before the response chooses the winning slot.
    assign completion_head_lane[s] = completion_info[phys_ioq_head];
    assign completion_a_lane[s] = completion_info[phys_active_idx];
    assign completion_b_lane[s] = completion_info[phys_early_b_idx];
    assign completion_early_lane[s] = completion_info[phys_early_idx_r];
`ifdef RAPT_SVA_ACTIVE
    wire [PhysIoqLen-1:0] phys_bcast_idx = PhysIoqLen'(bcast_idx);
    assign completion_bcast_lane[s] = completion_info[phys_bcast_idx];
`endif
  end
  // Admission credit is updated at the same edge as queue ownership.  In
  // particular, a load response can only change the next cycle's credit;
  // it cannot feed back through DPU/ROU dispatch in its completion cycle.
  // This count includes every accepted entry, so no speculative skid slot is
  // needed and dual-slot dispatch still sustains one accepted prefix/cycle.
  logic [IOQLen:0] ioq_free_q;
  for (genvar r = 0; r < NumSlots; r++) begin : g_disp_ready
    assign disp.ready[r] = ioq_free_q > (IOQLen + 1)'(r);
  end
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) ioq_free_q <= (IOQLen + 1)'(IOQ_SIZE);
    else
      ioq_free_q <= ioq_free_q + (IOQLen + 1)'(ioq_pop_count) + ioq_cancel_count
          - (IOQLen + 1)'(allocation_count);
  end
  always_comb begin
    allocation_count = 0;
    for (int e = 0; e < IOQ_SIZE; e++) alloc_slot[e] = -1;
    for (int s = 0; s < NumSlots; s++)
    if (disp.accept[s]) begin
      alloc_slot[(int'(ioq_tail_a)+allocation_count)%IOQ_SIZE] = s;
      allocation_count++;
    end
  end


  // === IOQ effective address & older-store blocker ===
  // Virtual addresses are owned by queue entries. Unresolved older stores
  // block loads; both issue channels require a registered, ready base.
  localparam int PmaModes = PointerMasking ? 8 : 1;
  wire [PmaModes-1:0][IOQ_SIZE-1:0] late_cacheable;
  wire [2:0] pma_mode = PointerMasking ? {csr_bcast.data_pmm, csr_bcast.data_pmm_sext} : '0;
  logic [XLEN-1:0] ioq_eff_addr[IOQ_SIZE], ioq_raw_addr[IOQ_SIZE];
  // Only the short dependency keys need an all-entry bypass. For full VA
  // reads, select the stored word once, then bypass the matching AGU(s).
  function automatic logic [XLEN-1:0] address_at(input logic [IOQLen-1:0] idx);
    logic [IntegerReadPorts-1:0] match;
    logic [XLEN-1:0] bypass;
    if (!LateOperands) return data_address(ioq_raw_addr[idx]);
    bypass = '0;
    for (int p = 0; p < IntegerReadPorts; p++) begin
      match[p] = late_agu_valid[p] && late_agu_index[p] == idx && ioq_valid[idx];
      bypass |= late_agu_address[p] & {XLEN{match[p]}};
    end
    return data_address(bypass | (late_addr_storage[idx] & {XLEN{!(|match)}}));
  endfunction
  logic [IOQ_SIZE-1:0] ioq_addr_ready;
  logic [IOQ_SIZE-1:0] ioq_cacheable;
  localparam int AddressPorts = NumSlots;
  logic [IOQ_SIZE-1:0] ioq_addr_prepared, ioq_prepare_sel;
  logic [XLEN-1:0] ioq_prepare_addr[IOQ_SIZE];
  logic [IOQLen-1:0] prepare_idx[AddressPorts];
  logic [AddressPorts-1:0] prepare_valid;
  wire [XLEN-1:0] prepare_sum[AddressPorts];
  // Preparation consumes registered bases only. Zero-offset addresses need
  // no AGU; every other entry uses a shared port once, in age order.
  always_comb begin
    logic [IOQ_SIZE-1:0] taken;
    taken = '0;
    prepare_valid = '0;
    for (int p = 0; p < AddressPorts; p++) begin
      prepare_idx[p] = ioq_head;
      for (int age = 0; age < IOQ_SIZE; age++) begin
        automatic logic [IOQLen-1:0] idx;
        idx = ioq_head + IOQLen'(age);
        if (!prepare_valid[p] && !taken[idx] && ioq_valid[idx]
            && ioq_base_ready[idx] && !ioq_addr_prepared[idx] && ioq_imm[idx] != '0) begin
          prepare_idx[p] = idx;
          prepare_valid[p] = 1'b1;
          taken[idx] = 1'b1;
        end
      end
    end
    ioq_prepare_sel = taken;
  end
  for (genvar p = 0; p < AddressPorts; p++) begin : g_prepare_port
    assign prepare_sum[p] = ioq_vj[prepare_idx[p]] + XLEN'($signed(
        ioq_imm[prepare_idx[p]]  // Sign extend before the native-width addition.
    ));
  end
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_address
    logic [XLEN-1:0] raw_address;
    assign ioq_raw_addr[e] = raw_address;
    assign ioq_eff_addr[e] = data_address(raw_address);
    always_comb begin
      ioq_prepare_addr[e] = '0;
      for (int p = 0; p < AddressPorts; p++)
      ioq_prepare_addr[e] |= prepare_sum[p]
            & {XLEN{prepare_valid[p] && prepare_idx[p] == IOQLen'(e)}};
    end
    if (1'b1) begin : g_registered
      wire prepared = ioq_addr_prepared[e];
      wire [XLEN-1:0] prepared_addr = ioq_vj[e];
      // Preserve the address-preparation probes used by standalone contracts.
      wire unused_prepared_probe = ^{prepared, prepared_addr};
      if (LateOperands) begin : g_late
        // The prepared-value probe includes the AGU's first issue cycle.
        assign ioq_vj[e] = late_addr[e];
        assign ioq_addr_prepared[e] = late_prepared[e];
        assign raw_address = late_addr[e];
        assign ioq_addr_ready[e] = late_addr_ready[e];
      end else if (RegisterAddresses) begin : g_legacy
        // The preparation bypass still feeds A/B requests, overlap and the
        // store descriptor on the same edge that folds the sum into its base.
        assign raw_address = prepared || ioq_imm[e] == '0 ? ioq_vj[e] : ioq_prepare_addr[e];
        assign ioq_addr_ready[e] = ioq_valid[e] && ioq_base_ready[e]
          && (prepared || ioq_imm[e] == '0 || ioq_prepare_sel[e]);
        always_ff @(posedge clock) begin
          if (ioq_addr_ready[e] || (wake_next_fold_valid && wake_next_idx == IOQLen'(e)))
            ioq_addr_prepared[e] <= 1'b1;
          if (alloc_slot[e] >= 0 || reset || cmu_bcast.flush_pipe || ioq_retiring_mask[e]
              || ioq_cancel_mask[e])
            ioq_addr_prepared[e] <= 1'b0;
        end
      end else begin : g_combinational
        assign raw_address = ioq_vj[e] + XLEN'($signed(ioq_imm[e]));
        assign ioq_addr_ready[e] = ioq_valid[e] && ioq_base_ready[e];
        assign ioq_addr_prepared[e] = 1'b0;
      end
    end
    if (LateOperands) begin : g_late_cacheable
      assign ioq_cacheable[e] = late_cacheable[pma_mode][e];
    end else begin : g_legacy_cacheable
      assign ioq_cacheable[e] = rapt_pkg::addr_cacheable(ioq_eff_addr[e]);
    end
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_immediate_contract
    `RAPT_SVA_IMPLY(clock, reset, IMMEDIATE_SIGN_EXTENDED, disp.accept[s],
                    dispatch[s].uop.imm[31:12] == (dispatch[s].uop.imm[11] ? '1 : '0))
  end
  // A physical alias must share both a word and a byte lane. Fold the
  // distance modulo the word size so the second beat keeps its low lanes.
  typedef logic [XLEN/8-1:0] lane_mask_t;
  function automatic lane_mask_t access_lanes(input logic [WordOffBits-1:0] offset,
                                              input logic [3:0] size_m1);
    lane_mask_t lanes;
    for (int b = 0; b < XLEN / 8; b++) begin
      logic [WordOffBits-1:0] distance;
      distance = WordOffBits'(b) - offset;
      lanes[b] = 4'(distance) <= size_m1;
    end
    return lanes;
  endfunction
  lane_mask_t byte_lanes[IOQ_SIZE];
  logic [IOQ_SIZE-1:0] word_overlap[IOQ_SIZE];
  logic [1:0] ioq_span_words[IOQ_SIZE];
  logic [IOQ_SIZE-1:0] ioq_overlap[IOQ_SIZE];
  // A truncated key can only add conservative store dependencies. The
  // full address remains owned by the entry for translation and traps.
  localparam int CompareBits = 16;
  logic [CompareBits-1:0] ioq_compare_addr[IOQ_SIZE];
  wire [CompareBits-1:0] unused_col_addr[IOQ_SIZE];
  wire [1:0] unused_col_span[IOQ_SIZE];
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_compare_addr
    for (genvar o = 0; o < IOQ_SIZE; o++) begin : g_byte_overlap
      // CBO.ZERO covers an aligned 64-byte block even on smaller cache lines.
      // Translation preserves bits 11:6. Keep split loads conservative so a
      // second fragment across a block or page boundary cannot escape.
      wire zero_alias = ioq_alu[o][4:0] ==
      `RAPT_CBO_ZERO_WALU
      && (ioq_eff_addr[e][11:6] == ioq_eff_addr[o][11:6] || |ioq_span_words[e]);
      assign ioq_overlap[e][o] = zero_alias
          || (word_overlap[e][o] && |(byte_lanes[e] & byte_lanes[o]));
    end
    assign unused_col_addr[e] = '0;
    assign unused_col_span[e] = '0;
    // Projecting the comparison key cannot remove a real overlap. Full
    // virtual addresses remain available for translation and precise traps.
    assign ioq_compare_addr[e] = ioq_eff_addr[e][CompareBits-1:0];
  end
  rapt_ioq_overlap #(
      .Xlen(CompareBits),
      .Entries(IOQ_SIZE),
      .WordOffBits(WordOffBits),
      .PageOffBits(PageOffBits)
  ) overlap_check (
      .addr(ioq_compare_addr),
      .span(ioq_span_words),
      .page_only(ioq_context[ioq_head].mmu_en),
      .overlap(word_overlap),
      .col_addr(unused_col_addr),
      .col_span(unused_col_span)
  );
  always_comb begin
    for (int i = 0; i < IOQ_SIZE; i++) begin
      automatic logic [3:0] size_m1;
      size_m1 = (4'd1 << ioq_alu[i][1:0]) - 4'd1;
      if (ioq_wen[i]) size_m1 = rapt_pkg::store_bytes(ioq_alu[i][4:0], 4'd4) - 4'd1;
      if (ioq_atom[i]) size_m1 = (XLEN == 32 || ioq_word[i]) ? 4'd3 : 4'd7;
      if (ioq_fp_valid[i] && (ioq_fp_op[i] == (`RAPT_FP_OP_FSD) || ioq_fp_op[i] == `RAPT_FP_OP_FLD))
        size_m1 = 7;
      byte_lanes[i] = ioq_wen[i] && ioq_alu[i][4:0] == `RAPT_CBO_ZERO_WALU ? '1
          : access_lanes(ioq_eff_addr[i][WordOffBits-1:0], size_m1);
      ioq_span_words[i] = 2'((4'(ioq_eff_addr[i][WordOffBits-1:0]) + size_m1) >> WordOffBits);
    end
  end

  // Split ring order at head. Every search shares the same physical
  // segments, so neither the payload nor the ready vector needs rotation.
  typedef logic [IOQ_SIZE-1:0] slot_mask_t;
  wire slot_mask_t head_segment = {IOQ_SIZE{1'b1}} << ioq_head;
  function automatic slot_mask_t oldest_slot(input slot_mask_t candidates, segment);
    slot_mask_t first, winners;
    first = candidates & segment;
    winners = |first ? first : candidates;
    return winners & (~winners + IOQ_SIZE'(1));
  endfunction

  function automatic logic [IOQLen-1:0] slot_index(input slot_mask_t onehot);
    logic [IOQLen-1:0] index;
    index = '0;
    for (int e = 0; e < IOQ_SIZE; e++) index |= IOQLen'(e) & {IOQLen{onehot[e]}};
    return index;
  endfunction

  slot_mask_t older_slots[IOQ_SIZE];
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_older_slots
    localparam slot_mask_t Below = (IOQ_SIZE'(1) << e) - IOQ_SIZE'(1);
    assign older_slots[e] = head_segment[e] ? (head_segment & Below) : (head_segment | Below);
  end

  // Sample disambiguation after a load has a stable prepared address.
  logic [IOQ_SIZE-1:0] ioq_older_memory_blk_comb;
  slot_mask_t barriers, hard_barriers, unresolved_plain_stores, stores, resolved_stores;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_memory_block
    assign stores[e] = ioq_valid[e] && ioq_wen[e];
    assign resolved_stores[e] = stores[e] && ioq_addr_ready[e];
    // An acquire or an unknown store footprint blocks every younger load.
    // Once a store has an address, compare its footprint: word range and
    // byte lanes for ordinary stores, or the aligned 64-byte block for CBO.ZERO.
    wire cbo_zero_store = ioq_alu[e][4:0] == `RAPT_CBO_ZERO_WALU;
    wire cbo_mgmt_store = ioq_alu[e][4:0] == `RAPT_CBO_MGMT_WALU;
    wire cbo_store = cbo_zero_store || cbo_mgmt_store;
    wire unresolved = !ioq_addr_ready[e];
    assign barriers[e] = (ioq_valid[e] && ioq_atom[e] && ioq_acquire[e])
        || (stores[e] && unresolved);
    assign hard_barriers[e] = (ioq_valid[e] && ioq_atom[e]
            && (ioq_acquire[e] || !ioq_addr_ready[e]))
        || (stores[e] && cbo_store);
    assign unresolved_plain_stores[e] = stores[e] && !ioq_atom[e] && !cbo_store
        && !ioq_addr_ready[e];
    assign ioq_older_unresolved_store[e] = |(older_slots[e] & unresolved_plain_stores);
    wire older_resolved_overlap = ioq_valid[e]
        && |(older_slots[e] & resolved_stores & ioq_overlap[e]);
    assign ioq_older_memory_blk_comb[e] = (|(older_slots[e] & barriers))
        || (ioq_valid[e] && |(older_slots[e] & stores & ioq_overlap[e]));
    if (SpecLoadBypass) begin : g_spec_blk
      assign ioq_issue_memory_blk[e] = (|(older_slots[e] & hard_barriers))
          || older_resolved_overlap
          || (ioq_older_unresolved_store[e] && ioq_mdp_wait[e]);
      assign spec_overlap_hit[e] = ioq_valid[e] && ioq_spec_issued[e] && older_resolved_overlap;
      assign spec_kill_live[e] = ioq_spec_poison[e] || spec_overlap_hit[e];
      assign spec_replay_done[e] = ioq_valid[e] && ioq_complete[e] && spec_kill_live[e];
    end else begin : g_nospec_blk
      assign ioq_issue_memory_blk[e] = ioq_older_memory_blk_comb[e];
      assign spec_overlap_hit[e] = 1'b0;
      assign spec_kill_live[e] = 1'b0;
      assign spec_replay_done[e] = 1'b0;
    end
  end

  // A completed younger load waits for a sampled older-store blocker before
  // early completion. Ordinary load request issue keeps the live check to
  // preserve throughput.
  logic [IOQ_SIZE-1:0] early_bcast_memory_blk;
  if (1'b1) begin : g_overlap_stage
    logic [IOQ_SIZE-1:0] blocked_q, ready_q;
    logic page_only_q;
    always_ff @(posedge clock) begin
      if (reset || cmu_bcast.flush_pipe) begin
        ready_q <= '0;
        page_only_q <= 1'b0;
      end else begin
        page_only_q <= ioq_context[ioq_head].mmu_en;
        for (int e = 0; e < IOQ_SIZE; e++) begin
          blocked_q[e] <= ioq_older_memory_blk_comb[e];
          // Reused slots and newly prepared addresses need a fresh sample.
          ready_q[e]   <= ioq_valid[e] && !ioq_cancel_mask[e]
              && ioq_addr_ready[e] && alloc_slot[e] < 0;
        end
      end
    end
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_entry
      assign early_bcast_memory_blk[e] = !ready_q[e]
          || page_only_q != ioq_context[ioq_head].mmu_en || blocked_q[e];
    end
  end
  assign ioq_older_memory_blk = ioq_older_memory_blk_comb;

  // === Atomic op staging ===
  // AMO write data is computed only at the head (see `head_amo_wdata`),
  // using the live or captured load result. Per-entry pre-computation was
  // removed to eliminate IOQ_SIZE atomic ALU instances and fix a stale
  // `exu_lsu.rdata` capture for non-live writeback cycles.

  // === Issue eligibility & priority encoder ===
  logic ioq_at_rob_head;
  logic [IOQ_SIZE-1:0] at_rob_head_q;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_ordered_release
    // Sample the ROB-head condition before request arbitration. A newly
    // exposed device load waits one cycle; ordinary cacheable loads do not
    // depend on this decision. Registered credits leave each reused slot
    // invalid for an edge, clearing the previous owner's verdict.
    always_ff @(posedge clock) begin
      if (reset || cmu_bcast.flush_pipe) at_rob_head_q[e] <= 1'b0;
      else
        at_rob_head_q[e] <= ioq_valid[e] && !ioq_cancel_mask[e] && !ioq_rob_committed[e]
            && ioq_dest[e] == cmu_bcast.rob_head;
    end
    `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_ALLOCATE_INVALID_SLOT,
                    alloc_slot[e] >= 0, !ioq_valid[e])
  end
  assign ioq_at_rob_head = at_rob_head_q[ioq_head];
`ifdef RAPT_SVA_ACTIVE
  wire head_matches_rob = ioq_dest[ioq_head] == cmu_bcast.rob_head;
`endif
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_ORDERED_RELEASE_CURRENT,
                  ioq_at_rob_head && ioq_valid[ioq_head] && !ioq_complete[ioq_head],
                  head_matches_rob)
  always_comb begin
    for (int i = 0; i < IOQ_SIZE; i++) begin
      ioq_load_issue_vec[i] = ioq_addr_ready[i] && !ioq_miss_wait[i] && ioq_ren[i] && !ioq_wen[i]
          && !(cancel_pending && ioq_younger[i])
          && (ioq_base_ready[i])
          && !ioq_complete[i]
          && (ioq_data_ready[i])
          && !ioq_atom[i]
          && !ioq_issue_memory_blk[i]
          && (!ioq_needs_ordered[i] || (i == int'(ioq_head) && ioq_at_rob_head))
          && (ioq_context[i].mmu_en
              || (ioq_valid[i] && ioq_cacheable[i]) ||
          (i[$clog2(IOQ_SIZE)-1:0] == ioq_head && ioq_at_rob_head));
    end
  end

  // Search the two physical segments of the ring in parallel. This avoids
  // indexing a different rotated request vector at each priority level.
  slot_mask_t pending_issue;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_issue_candidate
    wire held_a = load_req_valid_q && load_req_idx_q == IOQLen'(e);
`ifdef RAPT_LSU_HUM
    wire held_b = b_req_valid_q && b_req_idx_q == IOQLen'(e);
`else
    wire held_b = 1'b0;
`endif
    assign pending_issue[e] = ioq_load_issue_vec[e] && !held_a && !held_b;
  end
  assign ioq_issue_found = |pending_issue;
  assign ioq_issue_idx = ioq_issue_found ? slot_index(oldest_slot(pending_issue, head_segment))
      : ioq_head;

  // Atomics preempt ordinary loads at the request-stage input.  Completed
  // atomics must not be restaged during the cycle before head writeback.
  logic head_is_atomic_ready;
  logic head_store_addr_valid_q, head_store_check_valid_q;
  logic head_store_check_fault_q;
  logic [XLEN-1:0] head_store_check_tval_q;
  logic [5:0] head_store_check_cause_q;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] head_store_check_gpaddr_q;
  logic head_store_check_gptw_q;
`endif
  logic store_bare_pmp_trap;
  logic head_atomic_pma_fault;
  logic head_zero_pma_fault;
  logic head_data_pma_fault, head_data_pma_fault_hi;
  logic [3:0] store_bare_fault_offset;
  logic atomic_sq_drain_q;
  wire head_is_atomic_non_lr = ioq_valid[ioq_head] && ioq_atom[ioq_head]
      && (ioq_alu[ioq_head] != `RAPT_ATO_LR__);
  // Only request the cluster atomic lock once the AMO/SC is non-speculative at
  // ROB head; otherwise a speculative AMO behind a spin-wait load/branch can
  // hold the cluster lock and block the remote hart's unlock write (deadlock).
  wire head_needs_atomic_lock = head_is_atomic_non_lr && ioq_at_rob_head;
  wire head_is_amo_rw_early = head_is_atomic_non_lr
      && (ioq_alu[ioq_head] != `RAPT_ATO_SC__);
  // A posted device store can call back into DMA. Take the lock only after
  // older stores drain. The first subsequent SQ drain then completes this
  // aligned atomic store, even when younger device stores keep the SQ busy.
  wire atomic_admit = !WithCoherentDma || !exu_lsu.sq_busy;
  assign exu_l1d.atomic_lock_req = (head_needs_atomic_lock && atomic_admit)
      || (atomic_sq_drain_q && exu_lsu.sq_busy);
  always_ff @(posedge clock) begin
    if (reset) begin
      atomic_sq_drain_q <= 1'b0;
    end else if (wb_accept && sq_store_payload.valid && sq_store_payload.wen
                 && head_is_atomic_non_lr) begin
      atomic_sq_drain_q <= 1'b1;
    end else if (atomic_sq_drain_q && (!exu_lsu.sq_busy
        || (WithCoherentDma && exu_lsu.sq_drain))) begin
      atomic_sq_drain_q <= 1'b0;
    end
  end

  assign head_is_atomic_ready = ioq_valid[ioq_head] && ioq_atom[ioq_head]
      && head_integer_ready
      && ioq_addr_ready[ioq_head]
      && !ioq_complete[ioq_head]
      && head_store_addr_valid_q
      // AMO reads follow a successful write-side translation/PMP check and
      // acquire the cluster atomic lock with an empty local SQ.
      && (!ioq_wen[ioq_head] || (head_store_check_valid_q && !head_store_check_fault_q))
      && (!head_is_amo_rw_early || (!exu_l1d.atomic_lock_stall && !exu_lsu.sq_busy))
      && ioq_base_ready[ioq_head] && ioq_data_ready[ioq_head];

  logic [XLEN-1:0] load_req_sel_addr;
  logic load_req_sel_valid;
  logic dispatch_memory_found;
  logic dispatch_load_found;
  logic [XLEN-1:0] dispatch_load_addr;
  logic [PcW-1:0] dispatch_load_pc;
  logic [4:0] dispatch_load_alu;
  logic dispatch_load_fp64;
  always_comb begin
    dispatch_memory_found = 1'b0;
    dispatch_load_found = 1'b0;
    dispatch_load_addr = '0;
    dispatch_load_pc = '0;
    dispatch_load_alu = '0;
    dispatch_load_fp64 = 1'b0;
    for (int s = 0; s < NumSlots; s++) begin
      automatic logic [XLEN-1:0] candidate_addr;
      // Only a base captured before the current completion broadcast may
      // use this allocation-edge AGU. Freshly woken operands use the resident
      // address stage, keeping completion -> dispatch -> add out of this path.
      candidate_addr = dispatch_stable_addr[s];
      if (!dispatch_memory_found
          && !(|ioq_valid) && disp.accept[s]
          && dispatch[s].uop.execute.memory.load
          && !dispatch[s].uop.execute.memory.store
          && !dispatch[s].uop.execute.memory.atomic
          && dispatch[s].stable_op1_valid
          && dispatch[s].pr1 == '0 && dispatch[s].pr2 == '0
          && !dispatch[s].uop.trap) begin
        dispatch_load_found = dispatch_context.mmu_en || rapt_pkg::addr_cacheable(candidate_addr);
        dispatch_load_addr = candidate_addr;
        dispatch_load_pc = dispatch[s].uop.pc;
        dispatch_load_alu = (dispatch[s].uop.execute.fp.valid
            && dispatch[s].uop.execute.fp.op == `RAPT_FP_OP_FLD)
            ?
        `RAPT_ALU_LD__
        : (dispatch[s].uop.execute.fp.valid && dispatch[s].uop.execute.fp.op == `RAPT_FP_OP_FLW) ?
            `RAPT_ALU_LW__ : dispatch[s].uop.execute.int_op.alu[4:0];
        dispatch_load_fp64 = dispatch[s].uop.execute.fp.valid
            && dispatch[s].uop.execute.fp.op == `RAPT_FP_OP_FLD;
      end
      if (disp.accept[s]) dispatch_memory_found = 1'b1;
    end
  end
  // A returning completion may wake another IOQ load on this edge. Its
  // forwarded base and immediate can enter the existing request register
  // directly, while per-entry preparation waits for the registered base.
  // Selection and ordering
  // checks below decide which forwarded request may enter the stage.
  if (1'b1) begin : g_forward_request
    wire [IOQ_SIZE-1:0] selected, tag_eligible;
    wire [NWB-1:0] source_match[IOQ_SIZE];
    wire [PLEN-1:0] wake_source[IOQ_SIZE];
    wire [NWB-1:0] selected_source, source_cacheable, excluded_source;
    logic [XLEN-1:0] request_base;
    logic [11:0] request_imm;
    logic [IOQLen-1:0] request_idx;
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_candidate
      assign wake_source[e] = LateOperands ? late_base_source[e] : ioq_pr1[e];
      for (genvar p = 0; p < NWB; p++) begin : g_source
        assign source_match[e][p] = fwd_req_port(
            p
        ) && !ioq_base_ready[e] && wake_source[e] != '0 && wb_valid[p] &&
            wb_prd[p] == wake_source[e];
      end
      assign tag_eligible[e] = ioq_valid[e] && ioq_ren[e] && !ioq_wen[e] && !ioq_atom[e]
          && !(cancel_pending && ioq_younger[e])
          && !ioq_complete[e] && !ioq_trap[e] && !ioq_miss_wait[e]
          && !ioq_needs_ordered[e]
          && (|source_match[e]) && ioq_data_ready[e]
          && !(load_req_valid_q && load_req_idx_q == IOQLen'(e))
          && !(b_req_valid_q && b_req_idx_q == IOQLen'(e));
    end
    // Form the forwarding payload while the independent resident request is
    // arbitrated. Resident priority qualifies the transfer at its valid bit.
    assign forward_candidate = oldest_slot(tag_eligible, head_segment);
    assign selected = (!ioq_issue_found && !head_is_atomic_ready) ? forward_candidate : '0;
    for (genvar p = 0; p < NWB; p++) begin : g_source_select
      wire [IOQ_SIZE-1:0] chosen, excluded;
      for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_entry
        assign chosen[e] = forward_candidate[e] && source_match[e][p];
        assign excluded[e] = forward_candidate[e] && !fwd_req_port(p) && wb_valid[p]
            && wb_prd[p] == wake_source[e];
      end
      assign selected_source[p] = |chosen;
      assign excluded_source[p] = |excluded;
      assign source_cacheable[p] = rapt_pkg::addr_pmem_offset_safe(
          data_address(wb_result[p]));
    end
    // The fast request intentionally snoops only timing-qualified ports.
    // With arbitrary duplicate tags, normal wake may see additional values.
    // Keep those consumers on the normal preparation path after the relay.
    // Address preparation can proceed while an older request owns A or an
    // overlapping store blocks issue. The ordering checks still qualify A.
    assign wake_next_fold_valid = (|forward_candidate) && !(|excluded_source);
    // Select tags and offsets before the shared AGU. Each completion value
    // enters the wide mux once, regardless of the number of dependent entries.
    always_comb begin
      request_base = '0;
      request_imm = '0;
      request_idx = '0;
      for (int p = 0; p < NWB; p++) request_base |= wb_result[p] & {XLEN{selected_source[p]}};
      for (int e = 0; e < IOQ_SIZE; e++) begin
        request_imm |= ioq_imm[e] & {12{forward_candidate[e]}};
        request_idx |= IOQLen'(e) & {IOQLen{forward_candidate[e]}};
      end
    end
    assign wake_next_idx = (|forward_candidate) ? request_idx : ioq_head;
    assign wake_next_raw_addr = request_base + XLEN'($signed(request_imm));
    assign wake_next_addr = data_address(wake_next_raw_addr);
    wire [XLEN-1:0] forward_addr[1];
    wire [1:0] forward_span[1];
    wire [IOQ_SIZE-1:0] forward_overlap[1];
    wire [IOQ_SIZE-1:0] older_blocked;
    assign forward_addr[0] = wake_next_addr;
    wire [3:0] forward_size_m1 = (ioq_fp_valid[request_idx]
        && ioq_fp_op[request_idx] == `RAPT_FP_OP_FLD) ? 4'd7
        : (ioq_fp_valid[request_idx] && ioq_fp_op[request_idx] == `RAPT_FP_OP_FLW) ? 4'd3
        : (4'd1 << ioq_alu[request_idx][1:0]) - 4'd1;
    wire lane_mask_t forward_lanes = access_lanes(
        wake_next_addr[WordOffBits-1:0], forward_size_m1
    );
    assign forward_span[0] = 2'((4'(wake_next_addr[WordOffBits-1:0]) + forward_size_m1)
        >> WordOffBits);
    rapt_ioq_overlap #(
        .Xlen(XLEN),
        .Entries(1),
        .ColEntries(IOQ_SIZE),
        .Rectangular(1'b1),
        .PageOnly(1'b1),
        .WordOffBits(WordOffBits),
        .PageOffBits(PageOffBits)
    ) forward_overlap_check (
        .addr(forward_addr),
        .span(forward_span),
        .col_addr(ioq_eff_addr),
        .col_span(ioq_span_words),
        .page_only(1'b1),
        .overlap(forward_overlap)
    );
    for (genvar o = 0; o < IOQ_SIZE; o++) begin : g_blocker
      wire byte_alias = forward_overlap[0][o] && |(forward_lanes & byte_lanes[o]);
      wire store_cbo = ioq_alu[o][4:0] == `RAPT_CBO_MGMT_WALU
          || ioq_alu[o][4:0] == `RAPT_CBO_ZERO_WALU;
      wire store_unres_blk = !ioq_addr_ready[o]
          && (!SpecLoadBypass || !wake_next_fold_valid || ioq_mdp_wait[request_idx]);
      wire store_res_alias = ioq_addr_ready[o] && byte_alias;
      wire store_blocks = store_cbo || store_unres_blk || store_res_alias;
      assign older_blocked[o] = ioq_valid[o] && older_slots[request_idx][o]
          && (ioq_atom[o] || (ioq_wen[o] && store_blocks));
    end
    assign wake_next_req_valid = (|selected) && !(|older_blocked)
        && (ioq_context[request_idx].mmu_en || (|(selected_source & source_cacheable)));
`ifdef RAPT_SVA_ACTIVE
    wire selected_onehot = $onehot0(selected);
    `RAPT_SVA_IMPLY(clock, reset, FORWARDED_REQUEST_ONEHOT, !cmu_bcast.flush_pipe, selected_onehot)
`endif
  end
  logic [IOQLen-1:0] resident_req_idx;
  assign resident_req_idx = head_is_atomic_ready ? ioq_head : ioq_issue_idx;
  assign load_req_sel_idx = (head_is_atomic_ready || ioq_issue_found)
      ? resident_req_idx : wake_next_idx;
  // Resident and forwarding candidates are mutually exclusive. Select the
  // payload with the same early owner decision as load_req_sel_idx; late
  // overlap/cacheability checks qualify only the request's valid bit.
  assign load_req_sel_addr = (head_is_atomic_ready || ioq_issue_found)
      ? address_at(resident_req_idx) : wake_next_addr;
  // Ordinary issue candidates already meet every resident check. Atomics
  // preempt that search and use the head entry's separate readiness.
  wire atomic_offer = !(load_req_valid_q && ioq_head == load_req_idx_q)
      && (!ioq_needs_ordered[ioq_head] || ioq_at_rob_head)
      && !ioq_miss_wait[ioq_head] && ioq_addr_ready[ioq_head] && ioq_ren[ioq_head]
      && !ioq_complete[ioq_head] && ioq_base_ready[ioq_head] && ioq_data_ready[ioq_head]
      && (ioq_context[ioq_head].mmu_en || ioq_cacheable[ioq_head] || ioq_at_rob_head);
  assign load_req_sel_valid = wake_next_req_valid
      || (head_is_atomic_ready ? atomic_offer : ioq_issue_found);

  assign active_idx = load_req_idx_q;

  // === LSU output ===
  // All fields come from the same register bank and remain stable until the
  // response handshake.  This is a deliberate one-cycle issue pipeline.
  assign exu_lsu.rvalid = load_req_valid_q;
  assign exu_lsu.raddr = load_req_addr_q;
  assign exu_lsu.rcontext = load_req_context_q;
  assign exu_lsu.ralu = load_req_alu_q;
  assign exu_lsu.fp_rdata64_req = load_req_fp64_q;
  assign exu_lsu.atomic_lock = load_req_atomic_q;
  assign exu_lsu.atomic_release = load_req_release_q;
  assign exu_lsu.ordered = load_req_ordered_q;
  assign exu_lsu.pc = load_req_pc_q;

  // Store data belongs to the renamed producer captured at dispatch, even
  // after a younger instruction overwrites the same architectural f register.
  wire head_fpr_ready = !(ioq_fp_valid[ioq_head] && ioq_wen[ioq_head])
      || ioq_fp_store_tag[ioq_head] == '0;
  logic [PLEN-1:0] alloc_pr1[NumSlots], alloc_pr2[NumSlots];
  logic [XLEN-1:0] alloc_vj[NumSlots], alloc_vk[NumSlots];
  logic [FpTagBits-1:0] alloc_fp_tag[NumSlots];
  logic [63:0] alloc_fp_value[NumSlots];
  wire [63:0] fp_wake_data[2*NumCompletions];
  for (genvar p = 0; p < NumCompletions; p++) begin : g_fp_wake_data
    assign fp_wake_data[2*p] = completion[p].fp_result;
    assign fp_wake_data[2*p+1] = local_fp_wake[p].fp_result;
  end
  // Allocation snoops each lane once. Resolve narrow priority before the
  // 64-bit mux so duplicate tags retain the original last-port precedence.
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_fp_wake
    wire [NumCompletions-1:0] hit, selected;
    for (genvar p = 0; p < NumCompletions; p++) begin : g_port
      assign hit[p] = completion[p].valid && completion[p].fp_wen && !completion[p].trap
          && dispatch[s].fp_tag[1] == rapt_pkg::fp_wait_tag(
          completion[p].fp_prd
      );
      if (p == NumCompletions - 1) begin : g_last
        assign selected[p] = hit[p];
      end else begin : g_older
        assign selected[p] = hit[p] && !(|hit[NumCompletions-1:p+1]);
      end
    end
    always_comb begin
      alloc_fp_tag[s] = (|hit) ? '0 : dispatch[s].fp_tag[1];
      alloc_fp_value[s] = dispatch[s].fp_value[1] & {64{!(|hit)}};
      for (int p = 0; p < NumCompletions; p++)
      alloc_fp_value[s] |= completion[p].fp_result & {64{selected[p]}};
    end
  end
  // An accepted prefix touches each allocation bank at most once. Select
  // its dispatch lane once per bank rather than once per physical entry.
  localparam int AllocationBanks = 1 << $clog2(NumSlots);
  logic [LaneBits-1:0] allocation_lane[AllocationBanks];
  SlotT bank_dispatch[AllocationBanks];
  logic [PLEN-1:0] bank_pr1[AllocationBanks], bank_pr2[AllocationBanks];
  logic [XLEN-1:0] bank_vj[AllocationBanks], bank_vk[AllocationBanks];
  logic [FpTagBits-1:0] bank_fp_tag[AllocationBanks];
  for (genvar b = 0; b < AllocationBanks; b++) begin : g_allocation_bank
    always_comb begin
      allocation_lane[b] = '0;
      for (int s = 0; s < NumSlots; s++) begin
        if (disp.accept[s] && int'(payload_write_idx[s]) % AllocationBanks == b)
          allocation_lane[b] = LaneBits'(s);
      end
    end
    assign bank_dispatch[b] = dispatch[allocation_lane[b]];
    assign bank_pr1[b] = alloc_pr1[allocation_lane[b]];
    assign bank_pr2[b] = alloc_pr2[allocation_lane[b]];
    assign bank_vj[b] = alloc_vj[allocation_lane[b]];
    assign bank_vk[b] = alloc_vk[allocation_lane[b]];
    // These allocation values feed only the legacy operand implementation.
    wire unused_legacy_values = ^{bank_vj[b], bank_vk[b]};
    assign bank_fp_tag[b] = alloc_fp_tag[allocation_lane[b]];
  end

  localparam int WakeBase = NumSlots;
  localparam int LoadA = WakeBase + 2 * NumCompletions;
  localparam int LoadB = LoadA + 1;
  localparam int FpSources = LoadB + 1;
  typedef logic [$clog2(FpSources)-1:0] fp_source_t;
  wire [63:0] fp_values[FpSources];
  wire [FpSources-1:0] fp_writes;
  fp_source_t capture_source[IOQ_SIZE];
  logic [IOQ_SIZE-1:0] fp_capture;
  wire [63:0] head_fp_word, replay_fp_word;
  for (genvar p = 0; p < FpSources; p++) begin : g_fp_input
    if (p < WakeBase) begin : g_alloc
      assign fp_writes[p] = disp.accept[p];
      assign fp_values[p] = alloc_fp_value[p];
    end else if (p < LoadA) begin : g_wake
      localparam int Port = (p - WakeBase) / 2;
      if ((p - WakeBase) % 2 == 0)
        assign fp_writes[p] = completion[Port].valid && completion[Port].fp_wen && !completion[Port].trap;
      else
        assign fp_writes[p] = local_fp_wake[Port].valid && local_fp_wake[Port].fp_wen
            && !local_fp_wake[Port].trap;
      assign fp_values[p] = fp_wake_data[p-WakeBase];
    end else if (p == LoadA) begin : g_load_a
      assign fp_writes[p] = exu_lsu.rvalid && exu_lsu.rready;
      assign fp_values[p] = exu_lsu.fp_rdata64;
    end else begin : g_load_b
      assign fp_writes[p] = XLEN == 64 && exu_lsu.rvalid_b && exu_lsu.rready_b;
      assign fp_values[p] = 64'(exu_lsu.rdata_b);
    end
  end

  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_fp_store_operand
    wire [2*NumCompletions-1:0] hit;
    for (genvar p = 0; p < NumCompletions; p++) begin : g_match
      assign hit[2*p] = completion[p].valid && completion[p].fp_wen && !completion[p].trap
          && ioq_fp_store_tag[e] == rapt_pkg::fp_wait_tag(completion[p].fp_prd);
      assign hit[2*p+1] = local_fp_wake[p].valid && local_fp_wake[p].fp_wen
          && !local_fp_wake[p].trap
          && ioq_fp_store_tag[e] == rapt_pkg::fp_wait_tag(local_fp_wake[p].fp_prd);
    end
    wire allocating = alloc_slot[e] >= 0;
    wire waking = ioq_valid[e] && ioq_fp_store_tag[e] != '0 && (|hit);
    wire fld = ioq_fp_valid[e] && ioq_fp_op[e] == `RAPT_FP_OP_FLD && !ioq_retiring_mask[e];
    wire load_a = fld && fp_writes[LoadA] && active_idx == IOQLen'(e) && !spec_kill_live[e];
`ifdef RAPT_LSU_HUM
    wire load_b = fld && fp_writes[LoadB] && b_req_idx_q == IOQLen'(e)
        && (!load_req_valid_q || b_req_idx_q != active_idx) && !spec_kill_live[e];
`else
    wire load_b = 1'b0;
`endif
    always_ff @(posedge clock) begin
      if (allocating) ioq_fp_store_tag[e] <= bank_fp_tag[e%AllocationBanks];
      else if (waking) ioq_fp_store_tag[e] <= '0;
    end
    assign fp_capture[e] = load_b || load_a || allocating
        || (waking && ioq_fp_op[e] != `RAPT_FP_OP_FLD);
    always_comb begin
      capture_source[e] = '0;
      for (int p = 0; p < 2 * NumCompletions; p++)
      if (hit[p]) capture_source[e] = fp_source_t'(WakeBase + p);
      if (allocating) capture_source[e] = fp_source_t'(allocation_lane[e%AllocationBanks]);
      if (load_a) capture_source[e] = fp_source_t'(LoadA);
      if (load_b) capture_source[e] = fp_source_t'(LoadB);
    end
    assign ioq_fp_rdata64[e] = ioq_fp_store_data[e];
  end

  if (`RAPT_FPGA_LUTRAM) begin : g_fp_ram
    // Each producer writes once, even if several resident stores wake on
    // its tag. Consumers capture a narrow pointer to the same immutable row.
    localparam int Rows = IOQ_SIZE + 2;
    typedef logic [$clog2(Rows)-1:0] row_t;
    (* max_fanout = 96 *) row_t write_row_q;
    row_t row[IOQ_SIZE];
    fp_source_t source[IOQ_SIZE];
    logic [Rows-1:0] available;
    for (genvar r = 0; r < Rows; r++) begin : g_free
      logic [IOQ_SIZE-1:0] referenced;
      for (genvar e = 0; e < IOQ_SIZE; e++)
        assign referenced[e] = ioq_valid[e] && row[e] == row_t'(r);
      assign available[r] = !(|referenced) && write_row_q != row_t'(r);
    end
    // At most IOQ_SIZE old rows are live. Today's write row can acquire
    // owners on this edge. One more row is therefore always free for tomorrow.
    wire [Rows-1:0] next_row = available & (~available + 1'b1);
    row_t next_index;
    always_comb begin
      next_index = '0;
      for (int r = 0; r < Rows; r++) next_index |= row_t'(r) & {$bits(row_t) {next_row[r]}};
    end
    always_ff @(posedge clock) write_row_q <= reset ? '0 : next_index;
    wire [63:0] head_words[FpSources], replay_words[2], entry_words[IOQ_SIZE][FpSources];
    for (genvar p = 0; p < FpSources; p++) begin : g_bank
      // Cover every binary read address, including the unused LUTRAM rows.
      logic [63:0] words[1 << $bits(row_t)];
      always_ff @(posedge clock) begin
        if (fp_writes[p]) words[write_row_q] <= fp_values[p];
      end
      assign head_words[p] = words[row[ioq_head]];
      // An early FLD replay only consumes an A/B response. Wake and
      // dispatch banks therefore each need a single wide read port.
      if (p >= LoadA) assign replay_words[p-LoadA] = words[row[early_idx_r]];
      // The per-entry view is used only by external ownership contracts.
      for (genvar e = 0; e < IOQ_SIZE; e++) assign entry_words[e][p] = words[row[e]];
    end
    assign head_fp_word = head_words[source[ioq_head]];
    assign replay_fp_word = replay_words[XLEN == 64 && source[early_idx_r] == fp_source_t'(LoadB)];
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_pointer
      always_ff @(posedge clock) begin
        if (fp_capture[e]) begin
          source[e] <= capture_source[e];
          row[e] <= write_row_q;
        end
      end
      assign ioq_fp_store_data[e] = entry_words[e][source[e]];
    end
  end else begin : g_fp_registers
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_data
      logic [63:0] value;
      always_ff @(posedge clock) begin
        if (fp_capture[e]) value <= fp_values[capture_source[e]];
      end
      assign ioq_fp_store_data[e] = value;
    end
    assign head_fp_word = ioq_fp_store_data[ioq_head];
    assign replay_fp_word = ioq_fp_store_data[early_idx_r];
  end

  // Resident FP store data captures from the registered completion and the
  // live FEU view. They never name the same FP destination in one cycle.
  for (genvar p = 0; p < NumCompletions; p++) begin : g_fp_wake_unique
    for (genvar q = 0; q < NumCompletions; q++) begin : g_local
      `RAPT_SVA(clock, reset || cmu_bcast.flush_pipe, IOQ_FP_WAKE_UNIQUE,
                !(completion[p].valid && completion[p].fp_wen && !completion[p].trap
                  && local_fp_wake[q].valid && local_fp_wake[q].fp_wen && !local_fp_wake[q].trap
                  && completion[p].dest == local_fp_wake[q].dest))
    end
  end

  // === Best-effort B lookahead issue (RAPT_LSU_HUM) ===
  // While A owns a request, offer the next eligible load (in age order,
  // skipping both pending owners) on B. Besides hit-under-miss, L1D can use
  // this request to pre-read the data SRAM on A's hit-response cycle. B is
  // best-effort: it completes only on a clean L1D hit or SQ forward; anything
  // else remains in the IOQ and retries through A later.
  // Register the candidate before the SQ/PMP/cache probe, as on A: otherwise
  // address generation, disambiguation, selection and cache admission form
  // one combinational path. Hold its identity and payload until B completes
  // or the A miss ends. ioq_load_issue_vec enforces operand readiness,
  // non-atomic issue and older-store disambiguation before capture.
  logic early_bcast_select, early_bcast_issue;
  logic [IOQLen-1:0] early_bcast_idx;
  logic [IOQ_SIZE-1:0] ioq_guest_access;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_guest_access
    always_ff @(posedge clock) begin
      if (alloc_slot[e] >= 0) ioq_guest_access[e] <= csr_bcast.eff_data_guest;
    end
  end
`ifdef RAPT_LSU_HUM
  logic [$clog2(IOQ_SIZE)-1:0] b_issue_idx;
  logic b_issue_found;
  logic [XLEN-1:0] b_req_addr_q;
  rapt_pkg::mem_context_t b_req_context_q;
  logic [4:0] b_req_alu_q;
  logic a_req_holds;
  assign a_req_holds = load_req_valid_q && !(exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss);
  slot_mask_t b_candidates;
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_b_candidate
    // RV32 FLD needs A's two-beat response. An RV64 FLD fits either lane.
    assign b_candidates[e] = pending_issue[e] && ioq_valid[e]
        && !ioq_guest_access[e] && !ioq_needs_ordered[e]
        && (!ioq_context[e].mmu_en || ioq_context[ioq_head].mmu_en)
        && !(XLEN == 32 && ioq_fp_valid[e] && ioq_fp_op[e] == `RAPT_FP_OP_FLD);
  end
  assign b_issue_found = |b_candidates;
  assign b_issue_idx = b_issue_found ? slot_index(oldest_slot(b_candidates, head_segment))
      : ioq_head;
  assign b_capture_spec = (!b_req_valid_q || exu_lsu.rready_b || exu_lsu.rretry_b)
      && a_req_holds && b_issue_found && ioq_older_unresolved_store[b_issue_idx];
  assign b_capture_idx = b_issue_idx;
  always_ff @(posedge clock) begin
    if (!b_req_valid_q || exu_lsu.rready_b || exu_lsu.rretry_b) begin
      b_req_valid_q <= a_req_holds && b_issue_found;
      b_req_idx_q <= b_issue_idx;
      b_req_addr_q <= address_at(b_issue_idx);
      b_req_context_q <= ioq_context[b_issue_idx];
      b_req_alu_q <= ioq_alu[b_issue_idx][4:0];
    end
    if (reset || cmu_bcast.flush_pipe) b_req_valid_q <= 1'b0;
  end
  assign exu_lsu.rvalid_b = b_req_valid_q;
  assign exu_lsu.raddr_b = b_req_addr_q;
  assign exu_lsu.rcontext_b = b_req_context_q;
  assign exu_lsu.ralu_b = b_req_alu_q;
  // Antecedent extracted so the SVA macro argument stays short and the
  // formatter cannot rejoin it past the column limit.
  logic ioq_b_request_stable;
  assign ioq_b_request_stable = exu_lsu.rvalid_b && !exu_lsu.rready_b && !exu_lsu.rretry_b
      && !(exu_lsu.rvalid && (exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss));
  `RAPT_SVA_NEXT(clock, reset || cmu_bcast.flush_pipe, IOQ_B_REQUEST_STABLE, ioq_b_request_stable,
                 exu_lsu.rvalid_b && $stable({b_req_idx_q, b_req_addr_q, b_req_alu_q}))
  `RAPT_SVA_IMPLY(clock, reset, IOQ_AB_OWNERS_DISTINCT, load_req_valid_q && b_req_valid_q,
                  load_req_idx_q != b_req_idx_q)
`else
  assign b_capture_spec = 1'b0;
  assign b_capture_idx = '0;
  assign b_req_valid_q = 1'b0;
  assign b_req_idx_q = '0;
  assign exu_lsu.rvalid_b = 1'b0;
  assign exu_lsu.raddr_b = '0;
  assign exu_lsu.rcontext_b = '0;
  assign exu_lsu.ralu_b = '0;
`endif

  // LSU/SQ store width expects SB/SH/SW/SD masks, while atomics carry
  // RAPT_ATO_* opcodes in ioq_alu. Convert AMO/SC width from uop.execute.int_op.word.
  logic [4:0] head_store_walu;
  logic [4:0] head_store_walu_sel;
  // Normalize atomic width at entry capture, before head selection can
  // reach L1D translation/permission logic or the SQ payload.
  assign head_store_walu_sel = ioq_store_walu[ioq_head];
  logic head_is_cbo_mgmt;
  assign head_is_cbo_mgmt = head_store_walu == `RAPT_CBO_MGMT_WALU;

  // A misaligned store may touch two virtual pages whose physical pages are
  // not contiguous.  Translate the second page before the store is allowed
  // to leave the IOQ, so a fault remains precise and the SQ has both PAs.
  logic [XLEN-1:0] head_store_vaddr;
  logic [XLEN-1:0] head_store_last_vaddr;
  logic [XLEN-1:0] head_store_hi_vaddr;
  logic [XLEN-1:12] head_store_hi_page_q;
  logic [3:0] head_store_size;
  logic [3:0] head_store_size_sel;
  logic head_store_cross_page;
  logic [12:0] head_store_page_end;
  always_comb begin
    head_store_size_sel = rapt_pkg::store_bytes(
      head_store_walu_sel,
      (head_store_walu_sel == `RAPT_CBO_ZERO_WALU || head_store_walu_sel == `RAPT_CBO_MGMT_WALU)
            ? 4'd1 : 4'd4
    );
    if ((XLEN == 32) && ioq_fp_valid[ioq_head] && ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD)
      head_store_size_sel = 4'd8;
  end
  // Addresses are already prepared per IOQ entry. Reuse that stable value
  // at the head rather than recomputing and registering it a second time.
  // Permission/translation checking and its result register remain intact.
  assign head_store_addr_valid_q = !reset && !cmu_bcast.flush_pipe
      && ioq_valid[ioq_head]
      && ioq_addr_ready[ioq_head]
      && (ioq_wen[ioq_head] || ioq_atom[ioq_head])
      && ioq_base_ready[ioq_head];
  assign head_store_vaddr = address_at(ioq_head);
  assign head_store_walu = head_store_walu_sel;
  assign head_store_size = head_store_size_sel;
  assign head_store_last_vaddr = head_store_vaddr + XLEN'(head_store_size - 1'b1);
  // Stores are at most eight bytes: only the page-offset carry decides
  // whether a second translation is needed, including virtual-address wrap.
  assign head_store_page_end = {1'b0, head_store_vaddr[11:0]} + 13'(head_store_size) - 13'd1;
  assign head_store_cross_page = head_store_page_end[12];
  assign head_store_hi_vaddr = {head_store_last_vaddr[XLEN-1:12], 12'b0};
  // Validate each resolved physical fragment, not a fictitious contiguous PA
  // range spanning independently translated virtual pages. Translation and
  // PMP faults retain priority; no speculative SQ entry is allocated here.
  logic [3:0] head_store_lo_bytes, head_store_hi_bytes;
  logic head_data_pma_check, head_data_pma_lo_ok, head_data_pma_hi_ok;
  logic [3:0] head_data_pma_lo_offset, head_data_pma_hi_offset;
  assign head_store_lo_bytes = head_store_cross_page
      ? 4'(13'd4096 - {1'b0, head_store_vaddr[11:0]}) : head_store_size;
  assign head_store_hi_bytes = head_store_size - head_store_lo_bytes;
  assign head_data_pma_check = ioq_wen[ioq_head] && ioq_context[ioq_head].mmu_en
      && !ioq_mmu_en[ioq_head] && !head_is_cbo_mgmt;
  assign head_data_pma_lo_offset = !rapt_pkg::addr_device_width_capable(
      head_paddr, head_store_size - 4'd1
  ) ? 4'd0 : rapt_pkg::addr_data_span_fault_offset(
      head_paddr, head_store_lo_bytes - 4'd1, 1'b1
  );
  assign head_data_pma_hi_offset = !rapt_pkg::addr_device_width_capable(
      head_paddr_hi, head_store_size - 4'd1
  ) ? 4'd0 : rapt_pkg::addr_data_span_fault_offset(
      head_paddr_hi, head_store_hi_bytes - 4'd1, 1'b1
  );
  assign head_data_pma_lo_ok = head_data_pma_lo_offset == 8;
  assign head_data_pma_hi_ok = !head_store_cross_page || head_data_pma_hi_offset == 8;
  assign head_data_pma_fault = head_data_pma_check
      && (!head_data_pma_lo_ok || !head_data_pma_hi_ok);
  assign head_data_pma_fault_hi = head_data_pma_check
      && head_data_pma_lo_ok && !head_data_pma_hi_ok;
  // AMO/SC write translation must finish before checking physical capability.
  // Even an SC with no matching reservation follows this access-fault policy.
  assign head_atomic_pma_fault = ioq_atom[ioq_head] && ioq_wen[ioq_head]
      && !ioq_mmu_en[ioq_head]
      && !rapt_pkg::addr_atomic_capable(
      ioq_context[ioq_head].mmu_en ? head_paddr : head_store_vaddr, head_store_size - 4'd1
  );
  // Permission to store one byte does not imply permission to clear a block.
  // Check only the resolved physical address, before allocating the SQ owner
  // that would expand this operation into multiple committed writes.
  assign head_zero_pma_fault = ioq_wen[ioq_head] && !ioq_mmu_en[ioq_head] && head_store_walu ==
      `RAPT_CBO_ZERO_WALU
      && !rapt_pkg::addr_zero_capable(
          ioq_context[ioq_head].mmu_en ? head_paddr : head_store_vaddr
      );

  typedef logic [PaddrW-1:PageOffBits] store_ppn_t;
  logic [IOQ_SIZE-1:0] store_prechecked, store_prefault;
  store_ppn_t store_pre_ppn[IOQ_SIZE];
  wire head_utlb_checked = ioq_context[ioq_head].mmu_en && store_prechecked[ioq_head];
  wire store_ppn_t head_ppn = head_utlb_checked ? store_pre_ppn[ioq_head] : head_paddr_page_q;
  logic store_utlb_pending_head;
  // === MMU for Store at head ===
  assign head_paddr = XLEN'({head_ppn, head_store_vaddr[PageOffBits-1:0]});
  assign head_paddr_hi = XLEN'({
    head_paddr_hi_page_q,
    {PageOffBits{1'b0}}  // The second fragment starts at the page boundary.
  });
  // Preload the pending page independently of ready. Its control publishes
  // the accepting response, and the first page survives the second lookup.
  always_ff @(posedge clock) begin
    if (ioq_mmu_en[ioq_head]) begin
      if (ioq_mmu_second[ioq_head]) head_paddr_hi_page_q <= exu_l1d.paddr[PaddrW-1:PageOffBits];
      else head_paddr_page_q <= exu_l1d.paddr[PaddrW-1:PageOffBits];
      head_store_mmu_cause_q <= exu_l1d.cause[5:0];
      head_store_mmu_tval_q <= exu_l1d.vaddr;
`ifdef RAPT_H_EXTENSION
      head_store_mmu_gpaddr_q <= exu_l1d.gpaddr;
      head_store_mmu_gptw_q <= exu_l1d.gptw;
`endif
      if (exu_l1d.ready) begin
        if (ioq_mmu_second[ioq_head]) head_pbmt_hi_q <= exu_l1d.pbmt;
        else head_pbmt_q <= exu_l1d.pbmt;
      end
    end
  end
  assign exu_l1d.mmu_en = (ioq_wen[ioq_head] && !store_utlb_pending_head
      && head_store_addr_valid_q
      && ioq_mmu_en[ioq_head]
      && ioq_base_ready[ioq_head]);
  assign exu_l1d.mem_context = ioq_context[ioq_head];
  // The first-page response already separates the two translation requests.
  // Save its second-page address on that edge; the valid bit owns this payload.
  always_ff @(posedge clock) begin
    if (exu_l1d.ready && ioq_mmu_en[ioq_head] &&
        !ioq_mmu_second[ioq_head] && head_store_cross_page && !exu_l1d.trap) begin
      head_store_hi_page_q <= head_store_hi_vaddr[XLEN-1:12];
    end
  end

  assign exu_l1d.vaddr = ioq_mmu_second[ioq_head] ? {head_store_hi_page_q, 12'b0}
                                                               : head_store_vaddr;
  assign exu_l1d.walu = head_store_walu;
  assign exu_l1d.misaligned = |(head_store_vaddr & XLEN'(head_store_size - 1'b1));
  assign exu_l1d.cmo_mgmt = head_is_cbo_mgmt;
  assign exu_l1d.valid = head_store_addr_valid_q && ioq_wen[ioq_head]
      && !head_utlb_checked && !store_utlb_pending_head;
`ifdef RAPT_H_EXTENSION
  assign exu_l1d.guest = csr_bcast.eff_data_guest;
`endif

  // Store arbitration ends at a descriptor register before PMP/PMA. The
  // bare head retains priority for operations that need a local permission check.
  logic [IOQLen-1:0] store_check_idx;
  logic [XLEN-1:0] store_check_vaddr;
  logic [3:0] store_check_size;
  logic store_check_addr_valid, store_check_cmo_mgmt, store_check_mmu;
  rapt_pkg::mem_context_t store_check_context;
  logic [3:0] store_preoffset[IOQ_SIZE];
  logic store_check_selected;
  logic pending_mmu_utlb_q, store_utlb_pmp_ok, utlb_invalidate;
  store_ppn_t pending_ppn_q;
  logic [IOQLen-1:0] precheck_lookup_idx;
  logic [3:0] precheck_lookup_way;
  logic precheck_lookup_valid;
  logic [IOQ_SIZE-1:0] utlb_candidate;
  store_ppn_t utlb_ppn_q[4];
  wire [XLEN-1:0] utlb_raw[IOQ_SIZE];
  logic [IOQ_SIZE-1:0] utlb_accept;
  if (1'b1) begin : g_store_utlb
    logic [3:0] utlb_valid_q, refill_match;
    logic [XLEN-1:PageOffBits] utlb_vpn_q[4];
    rapt_pkg::mem_context_t utlb_ctx_q[4];
    logic [1:0] utlb_rr_q;
    logic [`RAPT_CSR_SATP_PPN_W-1:0] utlb_satp_ppn_q;
`ifdef RAPT_H_EXTENSION
    wire guest_flush = csr_bcast.hgatp_flush;
`else
    wire guest_flush = 1'b0;
`endif
    assign utlb_invalidate = reset || mem_context_invalidate || cmu_bcast.sfence_valid
        || csr_bcast.satp_ppn != utlb_satp_ppn_q || guest_flush;
    wire store_ppn_t refill_ppn = exu_l1d.paddr[PaddrW-1:PageOffBits];
    wire [XLEN-1:0] page_base = XLEN'({refill_ppn, 12'b0});
    wire refill = exu_l1d.ready && exu_l1d.mmu_en && ioq_valid[ioq_head]
        && ioq_wen[ioq_head] && ioq_context[ioq_head].mmu_en && !ioq_mmu_second[ioq_head]
        && !exu_l1d.trap && exu_l1d.pbmt == 2'b00 && !head_is_cbo_mgmt
        && !csr_bcast.eff_data_guest && !ioq_guest_access[ioq_head]
        && rapt_pkg::addr_cacheable(page_base) && !rapt_pkg::addr_device(page_base)
        && rapt_pkg::addr_zero_capable(page_base);

    for (genvar t = 0; t < 4; t++) begin : g_way
      assign refill_match[t] = utlb_valid_q[t] && utlb_ctx_q[t] == ioq_context[ioq_head]
          && utlb_vpn_q[t] == head_store_vaddr[XLEN-1:PageOffBits];
      wire replace_way = (|refill_match) ? refill_match[t] : utlb_rr_q == 2'(t);
      always_ff @(posedge clock) begin
        if (utlb_invalidate) utlb_valid_q[t] <= 1'b0;
        else if (refill && replace_way) begin
          utlb_valid_q[t] <= 1'b1;
          utlb_vpn_q[t] <= head_store_vaddr[XLEN-1:PageOffBits];
          utlb_ctx_q[t] <= ioq_context[ioq_head];
          utlb_ppn_q[t] <= refill_ppn;
        end
      end
    end
    always_ff @(posedge clock) begin
      utlb_satp_ppn_q <= csr_bcast.satp_ppn;
      if (utlb_invalidate) utlb_rr_q <= '0;
      else if (refill && !(|refill_match)) utlb_rr_q <= utlb_rr_q + 1'b1;
    end
    // Nominate translated stores by the low VPN. Only the selected entry
    // crosses all four full-width VPN and translation-context comparators.
    function automatic logic [3:0] lookup_ways(input logic [XLEN-1:0] raw,
                                               input rapt_pkg::mem_context_t ctx);
      logic [XLEN-1:0] address;
      logic [3:0] ways;
      address = data_address(raw);
      for (int t = 0; t < 4; t++)
      ways[t] = utlb_valid_q[t] && utlb_ctx_q[t] == ctx
            && utlb_vpn_q[t] == address[XLEN-1:PageOffBits];
      return ways;
    endfunction
    assign precheck_lookup_way = lookup_ways(
        utlb_raw[precheck_lookup_idx], ioq_context[precheck_lookup_idx]
    );
    `RAPT_SVA_IMPLY(clock, reset, L0_STORE_UTLB_ONEHOT0, ioq_valid[precheck_lookup_idx], $onehot0(
                    precheck_lookup_way))
    logic [2:0] last_mask_q;
    wire [2:0] current_mask = PointerMasking ? {csr_bcast.data_pmm, csr_bcast.data_pmm_sext} : '0;
    always_ff @(posedge clock) last_mask_q <= current_mask;
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_lookup
      assign utlb_raw[e] = LateOperands ? late_addr_storage[e] : ioq_raw_addr[e];
      if (`RAPT_FPGA_LUTRAM) begin : g_filter
        logic rejected;
        wire [3:0] low_match;
        for (genvar t = 0; t < 4; t++)
          assign low_match[t] = utlb_valid_q[t]
              && utlb_vpn_q[t][23:PageOffBits] == utlb_raw[e][23:PageOffBits];
        assign utlb_candidate[e] = |low_match && !rejected;
        wire [IntegerReadPorts-1:0] updating;
        for (genvar p = 0; p < IntegerReadPorts; p++)
          assign updating[p] = late_agu_valid[p] && late_agu_index[p] == IOQLen'(e);
        // A false low-tag match consumes one speculative lookup. Reconsider
        // it if either operand of the full comparison can change.
        always_ff @(posedge clock) begin
          if (utlb_invalidate || refill || last_mask_q != current_mask || alloc_slot[e] >= 0
              || ioq_fwd1_hit[e] || (|updating) || (wake_next_fold_valid && wake_next_idx == IOQLen'(e)))
            rejected <= 1'b0;
          else if (precheck_lookup_valid && precheck_lookup_idx == IOQLen'(e) && !(|precheck_lookup_way))
            rejected <= 1'b1;
        end
      end else begin : g_exact
        assign utlb_candidate[e] = |lookup_ways(utlb_raw[e], ioq_context[e]);
      end
    end
  end
  if (1'b1) begin : g_precheck_select
    slot_mask_t eligible;
    logic [IOQLen-1:0] next_idx, request_idx, pending_idx_q;
`ifdef RAPT_SVA_ACTIVE
    logic [ROBLen-1:0] pending_dest_q;
`endif
    logic pending_valid_q, pending_cmo_q;
    logic [XLEN-1:0] pending_addr_q;
    logic [3:0] pending_size_q, next_size;
    rapt_pkg::mem_context_t pending_context_q;
    wire head_owns = head_store_addr_valid_q && ioq_wen[ioq_head]
        && !(cancel_pending && ioq_younger[ioq_head])
        && !head_store_check_valid_q && !ioq_mmu_en[ioq_head] && !ioq_context[ioq_head].mmu_en
        && !(pending_valid_q && pending_idx_q == ioq_head);
    assign request_idx = head_owns ? ioq_head : next_idx;
    // Validate the selected translated store before its descriptor can own a PPN.
    assign precheck_lookup_idx = request_idx;
    assign precheck_lookup_valid = !head_owns && (|eligible) && ioq_context[request_idx].mmu_en;
    wire [3:0] request_way = precheck_lookup_way;
    store_ppn_t request_ppn;
    always_comb begin
      request_ppn = '0;
      for (int t = 0; t < 4; t++)
      request_ppn |= utlb_ppn_q[t] & {$bits(store_ppn_t) {request_way[t]}};
    end
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_eligible
      wire fp_double = XLEN == 32 && ioq_fp_valid[e] && ioq_fp_op[e] == `RAPT_FP_OP_FSD;
      wire [3:0] entry_store_size = fp_double ? 4'd8
          : rapt_pkg::store_bytes(ioq_alu[e][4:0], 4'd4);
      wire aligned_store = (utlb_raw[e][2:0] & 3'(entry_store_size - 1'b1)) == '0;
      wire translated = ioq_context[e].mmu_en && ioq_mmu_en[e] && utlb_candidate[e]
          && !utlb_invalidate && !ioq_guest_access[e] && aligned_store && ioq_head != IOQLen'(e)
          && (!LateOperands || late_stored_prepared[e]);
      wire bare = !ioq_context[e].mmu_en && !ioq_mmu_en[e] && ioq_cacheable[e];
      assign eligible[e] = ioq_valid[e] && ioq_wen[e] && !ioq_atom[e] && !ioq_trap[e]
          && !(cancel_pending && ioq_younger[e])
          && ioq_addr_ready[e] && !store_prechecked[e] && (translated || bare)
          && ioq_alu[e][4:0] != `RAPT_CBO_ZERO_WALU && ioq_alu[e][4:0] !=
          `RAPT_CBO_MGMT_WALU
          && !(pending_valid_q && pending_idx_q == IOQLen'(e));
    end
    assign next_idx = slot_index(oldest_slot(eligible, head_segment));
    assign next_size = (XLEN == 32 && ioq_fp_valid[next_idx]
        && ioq_fp_op[next_idx] == `RAPT_FP_OP_FSD) ? 4'd8
        : rapt_pkg::store_bytes(ioq_alu[next_idx][4:0], 4'd4);
    // Every descriptor lives for one cycle. Excluding allocation/retirement
    // on its capture edge prevents a reused slot inheriting the old check.
    // Payload capture is independent of the later result-valid decision.
    always_ff @(posedge clock) begin
      pending_idx_q <= request_idx;
`ifdef RAPT_SVA_ACTIVE
      pending_dest_q <= ioq_dest[request_idx];
`endif
      pending_mmu_utlb_q <= ioq_context[request_idx].mmu_en;
      pending_ppn_q <= request_ppn;
      pending_addr_q <= address_at(request_idx);
      pending_size_q <= head_owns ? head_store_size : next_size;
      pending_cmo_q <= head_owns && head_is_cbo_mgmt;
      pending_context_q <= ioq_context[request_idx];
      pending_valid_q <= (head_owns || |eligible) && (!ioq_context[request_idx].mmu_en || (|request_way))
          && alloc_slot[request_idx] < 0
          && !ioq_retiring_mask[request_idx] && !ioq_cancel_mask[request_idx];
      if (reset || cmu_bcast.flush_pipe) pending_valid_q <= 1'b0;
    end
    assign store_check_idx = pending_idx_q;
    assign store_check_selected = pending_valid_q;
    assign store_check_vaddr = pending_addr_q;
    assign store_check_size = pending_size_q;
    assign store_check_context = pending_context_q;
    assign store_check_cmo_mgmt = pending_cmo_q;
    assign store_check_mmu = 1'b0;
`ifdef RAPT_SVA_ACTIVE
    wire precheck_owner_matches = ioq_valid[pending_idx_q]
        && pending_dest_q == ioq_dest[pending_idx_q]
        && pending_addr_q == ioq_eff_addr[pending_idx_q]
        && pending_context_q == ioq_context[pending_idx_q];
`endif
    `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_PRECHECK_DESCRIPTOR_OWNER, pending_valid_q,
                    precheck_owner_matches)
`ifdef RAPT_SVA_ACTIVE
    logic reference_selected;
    logic [IOQLen-1:0] reference_idx;
    always_comb begin
      reference_selected = 1'b0;
      reference_idx = '0;
      for (int age = 0; age < IOQ_SIZE; age++) begin
        if (!reference_selected && eligible[ioq_head+IOQLen'(age)]) begin
          reference_selected = 1'b1;
          reference_idx = ioq_head + IOQLen'(age);
        end
      end
    end
    `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_PRECHECK_PRIORITY_EQUIVALENT, reference_selected,
                    |eligible && next_idx == reference_idx)
`endif
  end
  // A selected younger store can reach the head while its permission check is
  // in flight. Hold translation for this one cycle to avoid an unowned response.
  assign store_utlb_pending_head = store_check_selected && pending_mmu_utlb_q
      && store_check_idx == ioq_head;
  // A parked miss has released its request slot. The physical refill only
  // broadcasts permission to retry. Data and faults require a new owned lookup.
  assign lsu_younger_busy =
      (load_req_valid_q && ioq_younger[load_req_idx_q])
      || (b_req_valid_q && ioq_younger[b_req_idx_q])
      || (|(ioq_atom & ioq_younger))
      || (ioq_wen[ioq_head] && ioq_younger[ioq_head])
      || (store_check_selected && ioq_younger[store_check_idx]);
  wire [XLEN-1:0] translated_addr = XLEN'({pending_ppn_q, store_check_vaddr[11:0]});
  wire [XLEN-1:0] store_paddr_check = pending_mmu_utlb_q ? translated_addr
      : rapt_pkg::canonical_paddr(store_check_vaddr);
  assign store_check_addr_valid = store_check_selected;
  rapt_ioq_store_permissions #(
      .XLEN(XLEN)
  ) u_store_check (
      .store_context(store_check_context),
      .pmp_state(pmp_state),
      .store_paddr_check,
      .store_pma_addr(pending_mmu_utlb_q ? translated_addr : store_check_vaddr),
      .store_utlb_pmp_ok,
      .store_size_m1(store_check_size - 4'd1),
      .store_valid(store_check_addr_valid),
      .store_mmu(store_check_mmu),
      .cmo_mgmt(store_check_cmo_mgmt),
      .store_bare_fault_offset(store_bare_fault_offset),
      .store_bare_pmp_trap(store_bare_pmp_trap)
  );

  // Exact LR byte set. A smaller SC may target any naturally aligned
  // subrange, but no SC byte may extend beyond the most recent LR.
  logic [XLEN-1:0] sc_paddr;
  logic [3:0] sc_size_m1;
  logic reservation_match_live, sc_decision_ready;
  wire head_is_sc = ioq_valid[ioq_head] && ioq_atom[ioq_head]
      && ioq_alu[ioq_head] == `RAPT_ATO_SC__;
  assign sc_paddr = ioq_context[ioq_head].mmu_en ? head_paddr
      : rapt_pkg::canonical_paddr(head_store_vaddr);
  assign sc_size_m1 = (ioq_word[ioq_head] || XLEN == 32) ? 4'd3 : 4'd7;
  assign reservation_match_live = exu_l1d.reservation_valid
      && sc_paddr >= exu_l1d.reservation
      && ({1'b0, sc_paddr} + (XLEN+1)'(sc_size_m1))
          <= ({1'b0, exu_l1d.reservation} + (XLEN+1)'(exu_l1d.reservation_size_m1));
  wire sc_reservation_blocked = exu_l1d.reservation_blocked || exu_l1d.atomic_lock_stall;
  if (1'b1) begin : g_sc_decision_stage
    logic valid_q, match_q;
    logic [IOQLen-1:0] head_q;
    wire address_ready = head_is_sc && ioq_base_ready[ioq_head]
        && ioq_data_ready[ioq_head] && !ioq_mmu_en[ioq_head]
        && head_store_check_valid_q;
    // Atomics only execute at the head, so a younger LR cannot replace this
    // reservation. External write notifications and cluster atomic-lock stalls
    // block completion immediately and discard the sampled decision. Resample
    // after invalidations drain and the cluster atomic lock is granted.
    always_ff @(posedge clock) begin
      if (completion_kill || ioq_valid_found || sc_reservation_blocked
          || ioq_cancel_mask[ioq_head]) begin
        valid_q <= 1'b0;
      end else begin
        valid_q <= address_ready;
        if (address_ready) begin
          head_q <= ioq_head;
          match_q <= reservation_match_live;
        end
      end
    end
    assign sc_decision_ready = valid_q && head_q == ioq_head;
    assign reservation_match = match_q;
    `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_SC_DECISION_CURRENT, head_is_sc && ioq_valid_found,
                    sc_decision_ready && reservation_match == reservation_match_live)
    `RAPT_SVA_NEXT(clock, completion_kill, IOQ_SC_NOTIFICATION_RECHECK, sc_reservation_blocked,
                   !valid_q)
  end

  // === Head completion resolution ===
  logic head_load_done, head_load_live, head_load_live_b;
  logic [XLEN-1:0] head_rdata;
  logic [63:0] head_fp_rdata64;
  logic head_trap_lsu;
  logic [5:0] head_cause_lsu;
  logic [XLEN-1:0] head_tval_lsu;
  logic head_skip_lsu;
  // Without a response stage, an ordered plain head load can complete
  // directly. With the stage enabled, completion uses captured IOQ state.
  // Store/AMO handoff to the SQ uses an independent,
  // store-only path below, so this response cannot feed back through the SQ
  // forwarding CAM into LSU rready. Atomics retain captured completion.
  assign head_load_live = !`RAPT_IOQ_LOAD_RESPONSE_STAGE && load_req_valid_q
      && active_idx == ioq_head && ioq_ren[ioq_head] && !ioq_wen[ioq_head] && !ioq_atom[ioq_head]
      && exu_lsu.rvalid && exu_lsu.rready && !spec_kill_live[ioq_head];
`ifdef RAPT_LSU_HUM
  assign head_load_live_b = !`RAPT_IOQ_LOAD_RESPONSE_STAGE && b_req_valid_q
      && b_req_idx_q == ioq_head && ioq_ren[ioq_head] && !ioq_wen[ioq_head] && !ioq_atom[ioq_head]
      && exu_lsu.rvalid_b && exu_lsu.rready_b && !spec_kill_live[ioq_head];
`else
  assign head_load_live_b = 1'b0;
`endif
  assign head_load_done = head_load_live || head_load_live_b || ioq_complete[ioq_head];
  assign head_rdata = head_load_live ? exu_lsu.rdata
      : head_load_live_b ? exu_lsu.rdata_b : ioq_rdata[ioq_head];
  assign head_fp_rdata64 = head_load_live ? exu_lsu.fp_rdata64
      : head_load_live_b ? 64'(exu_lsu.rdata_b) : head_fp_word;
  assign head_trap_lsu = head_load_live ? exu_lsu.trap
      : head_load_live_b ? 1'b0 : ioq_load_trap[ioq_head];
  assign head_cause_lsu = head_load_live ? 6'(exu_lsu.cause)
      : head_load_live_b ? '0 : 6'(ioq_load_cause[ioq_head]);
  assign head_tval_lsu = head_load_live ? exu_lsu.tval
      : head_load_live_b ? '0 : ioq_load_tval[phys_ioq_head];
  assign head_skip_lsu = head_load_live ? exu_lsu.difftest_skip
      : head_load_live_b ? 1'b0 : ioq_load_skip[ioq_head];
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] head_gpaddr_lsu;
  logic head_gptw_lsu;
  assign head_gpaddr_lsu = head_load_live ? exu_lsu.gpaddr
      : head_load_live_b ? '0 : ioq_load_gpaddr[phys_ioq_head];
  assign head_gptw_lsu = head_load_live ? exu_lsu.gptw
      : head_load_live_b ? 1'b0 : ioq_load_gptw[ioq_head];
`endif

  // Atomics already wait for ioq_complete; consume that captured old value
  // directly so the live SQ/load-response mux cannot feed the AMO ALU.
  logic [XLEN-1:0] head_amo_wdata;
  logic head_amo_less_signed, head_amo_less_unsigned;
  // AMO.W comparisons use only the low 32 bits of both operands. In RV64,
  // load data is sign-extended but rs2 may contain arbitrary upper bits.
  assign head_amo_less_signed = ioq_word[ioq_head] ? $signed(
      ioq_rdata[ioq_head][31:0]
  ) < $signed(
      head_store_data[31:0]
  ) : $signed(
      ioq_rdata[ioq_head]
  ) < $signed(
      head_store_data
  );
  assign head_amo_less_unsigned = ioq_word[ioq_head]
      ? ioq_rdata[ioq_head][31:0] < head_store_data[31:0]
      : ioq_rdata[ioq_head] < head_store_data;
  always_comb begin
    case (ioq_alu[ioq_head])
      `RAPT_ATO_LR__: head_amo_wdata = 'b0;
      `RAPT_ATO_SC__: head_amo_wdata = head_store_data;
      `RAPT_ATO_SWAP: head_amo_wdata = head_store_data;
      `RAPT_ATO_ADD_: head_amo_wdata = head_store_data + ioq_rdata[ioq_head];
      `RAPT_ATO_XOR_: head_amo_wdata = head_store_data ^ ioq_rdata[ioq_head];
      `RAPT_ATO_AND_: head_amo_wdata = head_store_data & ioq_rdata[ioq_head];
      `RAPT_ATO_OR__: head_amo_wdata = head_store_data | ioq_rdata[ioq_head];
      `RAPT_ATO_MIN_:
        head_amo_wdata = head_amo_less_signed ? ioq_rdata[ioq_head] : head_store_data;
      `RAPT_ATO_MAX_:
        head_amo_wdata = head_amo_less_signed ? head_store_data : ioq_rdata[ioq_head];
      `RAPT_ATO_MINU:
        head_amo_wdata = head_amo_less_unsigned ? ioq_rdata[ioq_head] : head_store_data;
      `RAPT_ATO_MAXU:
        head_amo_wdata = head_amo_less_unsigned ? head_store_data : ioq_rdata[ioq_head];
      default: head_amo_wdata = 'b0;
    endcase
  end

  // === Writeback (IOQ -> ROB) ===
  logic early_bcast_found;
  logic head_bcast_valid;
  logic head_nonatomic_ready;
  logic head_atomic_ready;
  // Sample older ordered effects before selecting a younger completed load.
  // A new entry cannot complete on its allocation edge; after an older entry
  // retires, a stale blocked bit only delays the younger broadcast one cycle.
  logic [IOQ_SIZE-1:0] early_order_block_comb, early_order_block_q;
  slot_mask_t transient_effects, ordered_effects, early_static;
  assign transient_effects = ioq_valid & (ioq_trap | ioq_load_trap | ioq_load_skip);
  assign ordered_effects = transient_effects | (ioq_valid & ioq_atom);
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_early_order
    assign early_order_block_comb[e] = |(older_slots[e] & ordered_effects);
    // A fault or skip may arrive after the registered barrier was sampled.
    wire older_fault = |(older_slots[e] & transient_effects);
    // A published head is a completed plain load, so its immediate
    // successor has no remaining older memory or exception barrier.
    wire follows_published_head = ioq_early_bcasted[ioq_head] && ioq_head_plus1 == IOQLen'(e);
    assign early_static[e] = ioq_head != IOQLen'(e) && (follows_published_head
        || (!early_order_block_q[e] && !older_fault && !early_bcast_memory_blk[e]))
        && !ioq_spec_poison[e]
        && !(cancel_pending && ioq_younger[e])
        && ioq_valid[e] && !ioq_early_bcasted[e] && ioq_ren[e]
        && !ioq_wen[e] && !ioq_atom[e] && !ioq_trap[e] && !ioq_load_trap[e] && !ioq_load_skip[e];
  end
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) early_order_block_q <= '1;
    else early_order_block_q <= early_order_block_comb;
  end
  wire slot_mask_t completed = early_static & ioq_complete;
  wire early_found_r = |completed;
  assign early_idx_r = early_found_r ? slot_index(oldest_slot(completed, head_segment)) : ioq_head;
  localparam bit LiveEarly = !`RAPT_IOQ_LOAD_RESPONSE_STAGE;
  logic early_a_static, early_b_static, early_a_live, early_b_live;
  logic [IOQLen-1:0] early_age_r, early_age_a, early_age_b;
  logic early_pick_a, early_pick_b;
  assign early_a_static = LiveEarly && load_req_valid_q && early_static[active_idx];
  assign early_a_live = early_a_static && exu_lsu.rready && !exu_lsu.trap
      && !exu_lsu.difftest_skip;
  assign early_age_r = early_idx_r - ioq_head;
  assign early_age_a = active_idx - ioq_head;
`ifdef RAPT_LSU_HUM
  assign early_b_static = LiveEarly && b_req_valid_q && early_static[b_req_idx_q];
  assign early_b_live = early_b_static && exu_lsu.rready_b;
  assign early_age_b = b_req_idx_q - ioq_head;
`else
  assign early_b_static = 1'b0;
  assign early_b_live = 1'b0;
  assign early_age_b = '0;
`endif
  // Age comparisons use registered indices only; the live bits arrive last.
  wire early_a_before_r = !early_found_r || early_age_a <= early_age_r;
  wire early_b_before_r = !early_found_r || early_age_b <= early_age_r;
  wire early_a_before_b = early_age_a < early_age_b;
  assign early_pick_a = early_a_live && early_a_before_r && (!early_b_live || early_a_before_b);
  assign early_pick_b = early_b_live && early_b_before_r && (!early_a_live || !early_a_before_b);
  assign early_bcast_found = early_found_r || early_a_live || early_b_live;
`ifdef RAPT_LSU_HUM
  assign early_b_idx = b_req_idx_q;
`else
  assign early_b_idx = early_idx_r;
`endif
  assign early_bcast_idx = early_pick_a ? active_idx : early_pick_b ? early_b_idx : early_idx_r;
  assign head_bcast_valid = ioq_valid_found && !ioq_early_bcasted[ioq_head];
  // An atomic head blocks every younger early broadcast. The non-atomic
  // readiness predicate is equivalent to head_bcast_valid in this case,
  // without an SC reservation comparison on the completion payload mux.
  // The registered prefix already blocks younger work behind an atomic head.
  // New entries cannot complete before the prefix has sampled their order.
  assign early_bcast_select =
      !(head_nonatomic_ready && !ioq_early_bcasted[ioq_head]) && early_bcast_found;
  // Cancellation suppresses the transfer, while the unqualified choice keeps
  // retirement/flush control out of the completion payload mux and ALU wake.
  assign early_bcast_issue = early_bcast_select && !completion_kill;
  assign publish_second = ioq_early_bcasted[ioq_head] && ioq_complete[ioq_head_plus1]
      && early_bcast_issue && wb_accept && early_bcast_idx == ioq_head_plus1;
  assign bcast_idx = early_bcast_select ? early_bcast_idx : ioq_head;
  // Resolve ownership once in narrow control. Each payload bit then uses
  // one entry mux rather than four candidate reads followed by a late mux.
  typedef struct packed {
    logic [PcW-1:0] pc;
    logic compressed;
    logic [5:0] alu;
    logic [ROBLen-1:0] destination;
    logic fp_valid;
    logic [5:0] fp_operation;
    logic load;
  } completion_control_t;
  localparam int ControlBits = $bits(completion_control_t);
  wire [IOQ_SIZE-1:0] completion_pick;
  completion_control_t completion_control_entry[IOQ_SIZE], completion_control;
  wire [XLEN-1:0] completion_address = address_at(bcast_idx);
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_completion_pick
    assign completion_pick[e] = !early_bcast_select ? ioq_head == IOQLen'(e)
        : early_pick_a ? active_idx == IOQLen'(e)
        : early_pick_b ? early_b_idx == IOQLen'(e) : early_idx_r == IOQLen'(e);
    assign completion_control_entry[e] = '{
      pc: ioq_pc[e], compressed: ioq_c[e],
      alu: ioq_alu[e], destination: ioq_dest[e],
      fp_valid: ioq_fp_valid[e], fp_operation: ioq_fp_op[e], load: ioq_ren[e]
    };
  end
  always_comb begin
    completion_control = '0;
    for (int e = 0; e < IOQ_SIZE; e++) begin
      completion_control |= completion_control_entry[e] & {ControlBits{completion_pick[e]}};
    end
  end
`ifdef RAPT_SVA_ACTIVE
  wire completion_pick_onehot = $onehot(completion_pick);
  `RAPT_SVA(clock, reset, IOQ_COMPLETION_PICK_ONEHOT, completion_pick_onehot)
`endif
  wire early_bcast_live_a = early_bcast_select && early_pick_a;
  wire early_bcast_live_b = early_bcast_select && early_pick_b;
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) ioq_early_bcasted <= '0;
    else begin
      if (early_bcast_issue && wb_accept) ioq_early_bcasted[early_bcast_idx] <= 1'b1;
      for (int i = 0; i < IOQ_SIZE; i++) begin
        if (alloc_slot[i] >= 0 || ioq_retiring_mask[i] || ioq_cancel_mask[i])
          ioq_early_bcasted[i] <= 1'b0;
      end
    end
  end
  assign sq_atomic = ioq_atom[ioq_head];
  assign sq_acquire = ioq_acquire[ioq_head];
  assign sq_context = ioq_context[ioq_head];
  assign ioq_completion_bcast = !early_bcast_select
      ? completion_head_lane[ioq_payload_lane[ioq_head]]
      : early_pick_a ? completion_a_lane[ioq_payload_lane[active_idx]]
      : early_pick_b ? completion_b_lane[ioq_payload_lane[early_b_idx]]
      : completion_early_lane[ioq_payload_lane[early_idx_r]];
`ifdef RAPT_SVA_ACTIVE
  wire completion_payload_matches =
      ioq_completion_bcast == completion_bcast_lane[ioq_payload_lane[bcast_idx]];
`endif
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_COMPLETION_PAYLOAD_EQUIVALENT,
                  head_bcast_valid || early_bcast_issue, completion_payload_matches)
  logic [XLEN-1:0] head_normal_result;
  logic [XLEN-1:0] head_final_result;
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:0] head_trap_result;
`endif
  assign head_normal_result = (ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__)
      ? (reservation_match ? 0 : 1)
      : (ioq_ren[ioq_head] ? head_rdata : head_store_data);
  assign ioq_completion_result.pc = completion_control.pc;
  assign ioq_completion_result.npc = ioq_completion_result.trap
      ? `RAPT_PC_LEGALIZE(XLEN, PcW, csr_bcast.tvec)
      : completion_control.pc + PcW'(completion_control.compressed ? 2 : 4);
  assign ioq_completion_result.result = early_bcast_select
      ? (early_bcast_live_a ? exu_lsu.rdata
        : early_bcast_live_b ? exu_lsu.rdata_b : ioq_rdata[early_idx_r])
      : head_final_result;
  assign ioq_completion_result.dest = completion_control.destination;
  assign ioq_completion_result.generation = ioq_completion_bcast.generation;
  assign ioq_completion_result.prd = ioq_completion_bcast.prd;
  assign ioq_completion_result.rd = ioq_completion_bcast.rd;
  assign ioq_completion_result.wen = early_bcast_select ? 1'b0
      : (head_is_cbo_mgmt || ioq_completion_result.trap
      || (ioq_wen[ioq_head] && !head_store_check_valid_q)) ? 1'b0
      : (ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__)
      ? (reservation_match ? 1 : 0)
      : (ioq_wen[ioq_head]);
  assign ioq_completion_result.alu = early_bcast_select ? completion_control.alu
      : ioq_atom[ioq_head] ? {1'b0, head_store_walu} : ioq_alu[ioq_head];
  logic [PaddrW-1:0] head_store_paddr;
  assign head_store_paddr = PaddrW'(ioq_context[ioq_head].mmu_en ? head_paddr
      : rapt_pkg::canonical_paddr(
      head_store_vaddr
  ));
  wire [PaddrW-1:0] completion_paddr = PaddrW'(rapt_pkg::canonical_paddr(completion_address));
  assign ioq_completion_result.sq_waddr = early_bcast_select
      ? XLEN'(completion_paddr) : XLEN'(head_store_paddr);
  // The next aligned beat need not be on the second page: an unaligned
  // RV32 FSD can span three words with only its third word crossing pages.
  logic [XLEN-1:0] store_beat_vaddr[3];
  logic [PaddrW-1:0] store_beat_paddr[3];
  for (genvar beat = 0; beat < 3; beat++) begin : gen_store_beat_translation
    localparam int unsigned BeatOffset = beat * (XLEN / 8);
    localparam int PageWords = 1 << (PageOffBits - WordOffBits);
    wire [PageOffBits-WordOffBits-1:0] page_word = head_store_vaddr[PageOffBits-1:WordOffBits];
    wire second_page;
    if (beat == 0) assign second_page = 1'b0;
    else assign second_page = page_word >= (PageOffBits - WordOffBits)'(PageWords - beat);
    assign store_beat_vaddr[beat] = {head_store_vaddr[XLEN-1:WordOffBits], {WordOffBits{1'b0}}}
        + XLEN'(BeatOffset);
    assign store_beat_paddr[beat] = PaddrW'(ioq_context[ioq_head].mmu_en
        ? {second_page ? head_paddr_hi[XLEN-1:12] : head_paddr[XLEN-1:12],
           store_beat_vaddr[beat][11:0]} : rapt_pkg::canonical_paddr(store_beat_vaddr[beat]));
    assign sq_wpbmt[beat] = ioq_context[ioq_head].mmu_en && !head_utlb_checked
        ? (second_page ? head_pbmt_hi_q : head_pbmt_q) : 2'b00;
  end
  assign sq_waddr_hi = XLEN'(store_beat_paddr[1]);
  assign sq_waddr_third = XLEN'(store_beat_paddr[2]);
  assign ioq_completion_result.sq_wdata = early_bcast_select ? XLEN'(0)
      : ioq_atom[ioq_head] ? head_amo_wdata
      : ioq_fp_valid[ioq_head] && (ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSW
          || ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD
          || (ioq_fp_op[ioq_head] == `RAPT_FP_OP_ZFHMIN && ioq_wen[ioq_head]))
          ? head_fp_word[XLEN-1:0] : head_store_data;
  assign ioq_completion_result.sq_wdata64 = early_bcast_select ? '0 : head_fp_word;
  assign ioq_completion_result.sq_fp64 = !early_bcast_select && ioq_fp_valid[ioq_head]
      && ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD;
  // The SQ preloads its vacant tail before completion is accepted. Supply
  // only the registered head store's payload here: a live load response may
  // select the ROB completion but must not select the SQ's wide data inputs.
  wire sq_store_valid = sq_handoff_valid && !(ioq_ren[ioq_head] && ioq_load_trap[ioq_head]);
  always_comb begin
    sq_store_payload = '0;
    sq_store_payload.valid = sq_store_valid;
    sq_store_payload.wen = sq_store_valid;
    sq_store_payload.dest = ioq_dest[ioq_head];
    sq_store_payload.alu = {1'b0, sq_handoff_alu};
    sq_store_payload.tval = head_store_vaddr;
    sq_store_payload.sq_waddr = XLEN'(head_store_paddr);
    sq_store_payload.sq_wdata = ioq_atom[ioq_head] ? head_amo_wdata
        : ioq_fp_valid[ioq_head] && (ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSW
            || ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD
            || (ioq_fp_op[ioq_head] == `RAPT_FP_OP_ZFHMIN && ioq_wen[ioq_head]))
            ? head_fp_word[XLEN-1:0] : head_store_data;
    sq_store_payload.sq_wdata64 = head_fp_word;
    sq_store_payload.sq_fp64 = ioq_fp_valid[ioq_head]
        && ioq_fp_op[ioq_head] == `RAPT_FP_OP_FSD;
  end
`ifdef RAPT_SVA_ACTIVE
  wire store_payload_matches =
      {sq_store_payload.alu[4:0], sq_store_payload.tval, sq_store_payload.sq_waddr,
       sq_store_payload.sq_wdata, sq_store_payload.sq_wdata64, sq_store_payload.sq_fp64}
      == {ioq_completion_result.alu[4:0], ioq_completion_result.tval,
          ioq_completion_result.sq_waddr, ioq_completion_result.sq_wdata,
          ioq_completion_result.sq_wdata64, ioq_completion_result.sq_fp64};
`endif
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_STORE_PAYLOAD_EQUIVALENT,
                  ioq_completion_result.valid && ioq_completion_result.wen, store_payload_matches)

  wire [5:0] completion_fp_op = completion_control.fp_operation;
  wire [63:0] completion_fp64 = !early_bcast_select ? head_fp_rdata64
      : early_bcast_live_a ? exu_lsu.fp_rdata64
      : early_bcast_live_b ? 64'(exu_lsu.rdata_b) : replay_fp_word;
  // Renamed FP loads can wake dependents before reaching the IOQ head. The
  // same selected owner supplies identity, boxing and data on A/B or replay.
  assign ioq_completion_result.fp_wen = ioq_completion_result.valid && !ioq_completion_result.trap
      && completion_control.fp_valid && completion_control.load;
  assign ioq_completion_result.fp_result = completion_fp_op == `RAPT_FP_OP_FLD
      ? completion_fp64
      : completion_fp_op == `RAPT_FP_OP_ZFHMIN
        ? {48'hffff_ffff_ffff, ioq_completion_result.result[15:0]}
        : {32'hffff_ffff, ioq_completion_result.result[31:0]};
  // AMOs report store/AMO exceptions while retaining page/access/alignment
  // classification. A rejected write translation completes without a read.
  logic head_is_amo_rw;
  logic head_store_fault;
  logic head_store_fault_d;
  logic [5:0] head_amo_load_cause;
  typedef struct packed {
    logic valid;
    logic [5:0] cause;
    logic [XLEN-1:0] tval;
  } ioq_exception_t;
  ioq_exception_t head_exception;
  assign head_is_amo_rw = ioq_atom[ioq_head]
                          && (ioq_alu[ioq_head] != `RAPT_ATO_LR__)
                          && (ioq_alu[ioq_head] != `RAPT_ATO_SC__);
  wire head_bare_fault = !ioq_context[ioq_head].mmu_en && store_check_idx == ioq_head
      && store_bare_pmp_trap;
  assign head_store_fault_d = ioq_wen[ioq_head]
      && (ioq_trap[ioq_head] || head_bare_fault
          || head_atomic_pma_fault || head_zero_pma_fault || head_data_pma_fault);
  assign head_store_fault = head_store_check_valid_q && head_store_check_fault_q;
  // Do not feed PMP/PMA decoding into atomic issue, completion arbitration,
  // other execution units and operand wakeup in the same cycle.
  if (1'b1) begin : g_precheck_state
    logic legacy_check_valid, legacy_check_fault;
    logic [5:0] legacy_check_cause;
    logic [XLEN-1:0] legacy_check_tval;
    logic [XLEN-1:0] legacy_addr_q, legacy_hi_addr_q, legacy_mmu_tval_q;
    logic legacy_mmu_fault_q, legacy_hi_fault_q;
    logic [3:0] legacy_offset_q;
`ifdef RAPT_H_EXTENSION
    logic [XLEN-1:2] legacy_mmu_gpaddr_q;
    logic legacy_mmu_gptw_q;
    assign head_store_check_gpaddr_q = store_prechecked[ioq_head] ? '0 : legacy_mmu_gpaddr_q;
    assign head_store_check_gptw_q = !store_prechecked[ioq_head] && legacy_mmu_gptw_q;
`endif
    // Register permission selection separately from its wide payload.
    // The completed check selects/adds from these flops; a PMA/PMP verdict
    // cannot traverse an XLEN adder before the payload capture edge.
    assign legacy_check_tval = legacy_mmu_fault_q ? legacy_mmu_tval_q
        : (legacy_hi_fault_q ? legacy_hi_addr_q : legacy_addr_q) + XLEN'(legacy_offset_q);
`ifdef RAPT_SVA_ACTIVE
    wire [XLEN-1:0] legacy_tval_live = ioq_mmu_fault[ioq_head] ? head_store_mmu_tval_q
        : head_data_pma_fault_hi ? head_store_hi_vaddr + XLEN'(head_data_pma_hi_offset)
        : head_data_pma_fault ? head_store_vaddr + XLEN'(head_data_pma_lo_offset)
        : head_bare_fault ? head_store_vaddr + XLEN'(store_bare_fault_offset)
        : head_store_vaddr;
    `RAPT_SVA_NEXT(clock, reset, IOQ_STORE_TVAL_EQUIVALENT, !legacy_check_valid,
                   legacy_check_tval == $past(legacy_tval_live))
`endif
    assign head_store_check_valid_q = legacy_check_valid || store_prechecked[ioq_head];
    assign head_store_check_fault_q = store_prechecked[ioq_head]
      ? store_prefault[ioq_head] : legacy_check_fault;
    assign head_store_check_cause_q = store_prechecked[ioq_head]
      ? 6'(`RAPT_CAUSE_STORE_ACC_FAULT) : legacy_check_cause;
    assign head_store_check_tval_q = store_prechecked[ioq_head]
      ? head_store_vaddr + XLEN'(store_preoffset[ioq_head]) : legacy_check_tval;
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_store_precheck
      assign utlb_accept[e] = store_check_selected && store_check_idx == IOQLen'(e)
          && pending_mmu_utlb_q && store_utlb_pmp_ok && !utlb_invalidate && !completion_kill
          && alloc_slot[e] < 0 && !ioq_retiring_mask[e];
      always_ff @(posedge clock) begin
        if (reset || cmu_bcast.flush_pipe || alloc_slot[e] >= 0 || ioq_retiring_mask[e]
            || ioq_cancel_mask[e]) begin
          store_prechecked[e] <= 1'b0;
        end else if (utlb_accept[e]) begin
          store_prechecked[e] <= 1'b1;
          store_prefault[e] <= 1'b0;
          store_preoffset[e] <= '0;
          store_pre_ppn[e] <= pending_ppn_q;
        end else if (store_check_selected && store_check_idx == IOQLen'(e)
          && !ioq_atom[e] && !ioq_context[e].mmu_en && !ioq_mmu_en[e]
          && !ioq_trap[e] && ioq_alu[e][4:0] !=
            `RAPT_CBO_ZERO_WALU
            && ioq_alu[e][4:0] !=
            `RAPT_CBO_MGMT_WALU
            && ioq_cacheable[e]) begin
          store_prechecked[e] <= 1'b1;
          store_prefault[e]   <= store_bare_pmp_trap;
          store_preoffset[e]  <= store_bare_fault_offset;
        end
      end
    end
    always_ff @(posedge clock) begin
      if (!legacy_check_valid && head_store_addr_valid_q
        && (ioq_context[ioq_head].mmu_en || (store_check_selected && store_check_idx == ioq_head))
        && ioq_valid[ioq_head] && ioq_wen[ioq_head] && !ioq_mmu_en[ioq_head]) begin
        legacy_check_valid <= 1'b1;
      end
      // Sample while vacant, independently of completion/flush arbitration.
      // The valid bit publishes exactly the same edge as the permission check.
      if (!legacy_check_valid) begin
        legacy_check_fault <= head_store_fault_d;
        legacy_check_cause <= ioq_trap[ioq_head]
          ? head_store_mmu_cause_q : 6'(`RAPT_CAUSE_STORE_ACC_FAULT);
        legacy_addr_q <= head_store_vaddr;
        legacy_hi_addr_q <= head_store_hi_vaddr;
        legacy_mmu_tval_q <= head_store_mmu_tval_q;
`ifdef RAPT_H_EXTENSION
        legacy_mmu_gpaddr_q <= head_store_mmu_gpaddr_q;
        legacy_mmu_gptw_q <= head_store_mmu_gptw_q;
`endif
        legacy_mmu_fault_q <= ioq_mmu_fault[ioq_head];
        legacy_hi_fault_q <= head_data_pma_fault_hi;
        legacy_offset_q <= head_data_pma_fault_hi ? head_data_pma_hi_offset
            : head_data_pma_fault ? head_data_pma_lo_offset
            : head_bare_fault ? store_bare_fault_offset : 4'd0;
      end
      if (ioq_valid_found || ioq_cancel_mask[ioq_head] || reset || cmu_bcast.flush_pipe)
        legacy_check_valid <= 1'b0;
    end
  end
  always_comb begin
    case (head_cause_lsu)
      `RAPT_CAUSE_LOAD_PAGE_FAULT: head_amo_load_cause = `RAPT_CAUSE_STORE_PAGE_FAULT;
      `RAPT_CAUSE_LOAD_GUEST_PAGE_FAULT: head_amo_load_cause = `RAPT_CAUSE_STORE_GUEST_PAGE_FAULT;
      `RAPT_CAUSE_LOAD_MISALIGNED: head_amo_load_cause = `RAPT_CAUSE_STORE_MISALIGNED;
      default: head_amo_load_cause = `RAPT_CAUSE_STORE_ACC_FAULT;
    endcase
  end
`ifdef RAPT_H_EXTENSION
  assign head_trap_result = head_store_fault
      ? {1'b0, head_store_check_gptw_q, head_store_check_gpaddr_q}
      : {1'b0, head_gptw_lsu, head_gpaddr_lsu};
  assign head_final_result = head_exception.valid ? head_trap_result : head_normal_result;
`else
  assign head_final_result = head_normal_result;
`endif
  // Both kinds of memory operation publish the same exception contract.
  // A failed store-side permission check wins over an AMO read fault; a
  // younger early-broadcast load has already passed the clean-hit filter.
  always_comb begin
    head_exception = '0;
    if (head_store_fault) begin
      head_exception.valid = 1'b1;
      head_exception.cause = 6'(head_store_check_cause_q);
      head_exception.tval  = head_store_check_tval_q;
    end else if (ioq_ren[ioq_head] && head_trap_lsu) begin
      head_exception.valid = 1'b1;
      head_exception.cause = head_is_amo_rw ? head_amo_load_cause : head_cause_lsu;
      head_exception.tval  = head_tval_lsu;
    end
  end
  assign ioq_completion_result.trap = !early_bcast_select && head_exception.valid;
  assign ioq_completion_result.cause = early_bcast_select ? '0 : head_exception.cause;
  assign ioq_completion_result.tval = early_bcast_select ? completion_address
      : head_exception.valid ? head_exception.tval : head_store_vaddr;
  // Rejected accesses have no device side effect to synchronize. Preserve
  // reference execution for their precise exception and destination checks.
  // Physical addresses are unsigned; retain the implicit zero extension explicitly.
  wire head_store_mmio = rapt_pkg::addr_mmio(XLEN'(head_store_paddr));
  assign ioq_completion_result.difftest_skip = !early_bcast_select && !ioq_completion_result.trap
      && ((ioq_ren[ioq_head] && head_skip_lsu)
          || (ioq_wen[ioq_head] && !head_is_cbo_mgmt && head_store_mmio));

  // An alias entering the SQ would mask A's request while L1D holds its
  // buffered MSHR response. A partial store in turn needs L1D idle to drain.
  // The registered store check gives poison time to latch before handoff.
  // Hold both the store and its forwarding hint until A consumes or retries
  // the request. B has no buffered response and can retry independently.
  wire store_admit = exu_lsu.stq_ready && !(load_req_valid_q && ioq_spec_poison[active_idx]);

  // Keep ordinary and atomic head admission separate. The shared completion
  // outlet still arbitrates one packet, while only the atomic branch sees
  // reservation state and the special AMO write-fault rule.
  wire head_common_ready = ioq_valid[ioq_head] && head_integer_ready
      && !(cancel_pending && ioq_younger[ioq_head])
      && ioq_base_ready[ioq_head]
      && ioq_data_ready[ioq_head] && (!ioq_wen[ioq_head] || head_store_check_valid_q)
      && (!ioq_wen[ioq_head] || (ioq_mmu_en[ioq_head] == 0 && store_admit))
      && head_fpr_ready;
  assign head_nonatomic_ready = head_common_ready
      && (ioq_ren[ioq_head] ? head_load_done : ioq_mmu_en[ioq_head] == 0);
  assign head_atomic_ready = head_common_ready
      && !(ioq_alu[ioq_head] == `RAPT_ATO_SC__
          && (sc_reservation_blocked || !sc_decision_ready))
      && (ioq_ren[ioq_head] ? (head_load_done || (head_is_amo_rw && head_store_fault))
          : ioq_mmu_en[ioq_head] == 0);
  assign ioq_valid_found = ioq_atom[ioq_head] ? head_atomic_ready : head_nonatomic_ready;
  assign ioq_completion_result.valid = !completion_kill && (head_bcast_valid || early_bcast_select);
  // SQ forwarding must see a store that is handed off on this edge so a
  // younger load cannot observe an older resident value. Keep this predicate
  // independent of live load response signals to avoid a combinational
  // bcast->SQ-forward->rready->bcast cycle.
  // The forwarding CAM only needs an impending store's conflict hint. Keep
  // it independent of cancellation and live reservation notifications. A
  // stale hint can only stall a load; it cannot allocate an SQ entry or write
  // memory. Notifications invalidate the sampled SC decision on the next
  // edge, while actual handoff and completion are blocked immediately.
  assign sq_handoff_valid = !completion_kill && sq_forward_pending
      && !(head_is_sc && sc_reservation_blocked);
  assign sq_forward_pending = ioq_valid[ioq_head]
      && !(cancel_pending && ioq_younger[ioq_head])
      && ioq_wen[ioq_head]
      && head_fpr_ready && head_integer_ready
      && ioq_base_ready[ioq_head] && ioq_data_ready[ioq_head]
      && head_store_check_valid_q
      && !head_store_fault
      && (ioq_ren[ioq_head] ? ioq_complete[ioq_head] : ioq_mmu_en[ioq_head] == 0)
      && ioq_mmu_en[ioq_head] == 0
      && store_admit
      && !head_is_cbo_mgmt
      && !(ioq_atom[ioq_head] && ioq_alu[ioq_head] ==
      `RAPT_ATO_SC__
      && (!sc_decision_ready || !reservation_match));
  assign sq_handoff_alu = head_store_walu;
  assign exu_l1d.reservation_clear = !completion_kill && wb_accept && ioq_valid_found
      && ioq_atom[ioq_head] && ioq_alu[ioq_head] == `RAPT_ATO_SC__;
  // MEM pipe never resolves branches nor writes CSRs (uniform completion
  // tie-offs; ROB keeps mispredict at its dispatch-init value of 0).
  assign ioq_completion_result.btaken = 1'b0;
  assign ioq_completion_result.mispredict = 1'b0;
  assign ioq_completion_result.csr_wen = 1'b0;
  assign ioq_completion_result.csr_wdata = '0;
  assign ioq_completion_result.fp_flags_valid = 1'b0;
  assign ioq_completion_result.fp_flags = '0;
  assign ioq_completion_result.fp_prd = '0;  // Bound by the accepted-completion fabric.

  // === Sequential: enqueue / dequeue / forwarding / OoO LSU FSM ===
  logic ioq_full_r;  // Previous cycle full state (for pmu_ioq_full rising-edge detection)

  // --------------------------------------------------------------------------
  // Unified CDB view for operand forwarding.
  //
  // Value-producing writeback ports in forwarding-priority order:
  // All sources use one typed completion array.
  // Any-port tag match (zero tag never matches).
  function automatic logic wb_hit(input logic [PLEN-1:0] pr);
    wb_hit = 1'b0;
    for (int p = 0; p < NWB; p++) begin
      wb_hit |= (pr != '0) && wb_valid[p] && (wb_prd[p] == pr);
    end
  endfunction

  // At most one port carries a tag (asserted below): select with AND-OR.
  function automatic logic [XLEN-1:0] wb_val(input logic [PLEN-1:0] pr,
                                             input logic [XLEN-1:0] dflt);
    logic hit;
    hit = 1'b0;
    wb_val = '0;
    for (int p = 0; p < NWB; p++)
    if ((pr != '0) && wb_valid[p] && (wb_prd[p] == pr)) begin
      hit = 1'b1;
      wb_val |= wb_result[p];
    end
    if (!hit) wb_val = dflt;
  endfunction

  // Rename keeps one live producer per tag, so at most one completion source
  // carries a given nonzero tag; the value selects below rely on it.
  for (genvar a = 0; a < NWB; a++) begin : g_tag_unique
    for (genvar b = a + 1; b < NWB; b++) begin : g_pair
      `RAPT_SVA(clock, reset, IOQ_WAKE_TAG_UNIQUE,
                !(wb_valid[a] && wb_valid[b] && wb_prd[a] != '0 && wb_prd[a] == wb_prd[b]))
    end
  end

  // Sources allowed to feed the request stage on their wake edge. Completion
  // broadcasts arrive from the backend's registered completion stage, so a
  // load result forwards into a dependent load's request like an integer
  // result (pointer chasing). MUL results rarely form addresses; excluding
  // that port keeps the forwarding mux narrow with no measured CoreMark cost.
  localparam int unsigned ExcludedForwardPort = rapt_pkg::completion_mul_port(Cfg);
  function automatic logic fwd_req_port(input int p);
    return p != int'(ExcludedForwardPort);
  endfunction
  if (!(NumCompletions > rapt_pkg::completion_fpu_port(Cfg))) begin : g_invalid_completion_layout
    $error("rapt_lsu_ioq: NumCompletions does not cover the rapt_pkg completion layout");
  end
  function automatic logic fwd_req_hit(input logic [PLEN-1:0] pr);
    fwd_req_hit = 1'b0;
    for (int p = 0; p < NWB; p++)
    if (fwd_req_port(p)) fwd_req_hit |= (pr != '0) && wb_valid[p] && (wb_prd[p] == pr);
  endfunction
  function automatic logic [XLEN-1:0] fwd_req_val(input logic [PLEN-1:0] pr,
                                                  input logic [XLEN-1:0] dflt);
    logic hit;
    hit = 1'b0;
    fwd_req_val = '0;
    for (int p = 0; p < NWB; p++)
    if (fwd_req_port(p) && (pr != '0) && wb_valid[p] && (wb_prd[p] == pr)) begin
      hit = 1'b1;
      fwd_req_val |= wb_result[p];
    end
    if (!hit) fwd_req_val = dflt;
  endfunction

  // --------------------------------------------------------------------------
  // Same-cycle enqueue/wakeup snoop.
  //
  // A just-enqueued entry is not visible to the forwarding loop until the next
  // cycle, so wake it from same-cycle broadcasts before storing the tag/value.
  // --------------------------------------------------------------------------
  function automatic logic [PLEN-1:0] wake_pr(input logic [PLEN-1:0] pr);
    return wb_hit(pr) ? '0 : pr;
  endfunction

  function automatic logic [XLEN-1:0] wake_val(input logic [PLEN-1:0] pr,
                                               input logic [XLEN-1:0] dflt);
    return wb_val(pr, dflt);
  endfunction

  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_int_wake
    assign alloc_pr1[s] = wake_pr(dispatch[s].pr1);
    assign alloc_pr2[s] = wake_pr(dispatch[s].pr2);
    assign alloc_vj[s] = wake_val(dispatch[s].pr1, dispatch[s].op1);
    assign alloc_vk[s] = wake_val(dispatch[s].pr2, dispatch[s].op2);
  end

  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_address
    wire atomic_op = dispatch[s].uop.execute.memory.atomic;
    wire [11:0] offset = atomic_op ? 12'b0 : dispatch[s].uop.imm[11:0];
    wire [XLEN-1:0] sum_base = !LateOperands || dispatch[s].stable_op1_valid
        ? dispatch[s].stable_op1 : alloc_vj[s];
    wire [XLEN-1:0] address_sum = sum_base + XLEN'($signed(offset));
    // The empty-dispatch path still requires a previously stable operand.
    // Every ready allocation can retain its sum on the same edge, so its
    // first resident request no longer needs a wide per-entry bypass.
    assign dispatch_stable_addr[s] = data_address(
        offset == '0 ? dispatch[s].stable_op1 : address_sum);
    assign alloc_addr_valid[s] = !LateOperands ? (alloc_pr1[s] == '0)
        : (alloc_pr1[s] == '0
           && (int_source_regs[s][0] == '0 || dispatch[s].stable_op1_valid
               || wb_hit(dispatch[s].pr1)));
    // An idle PRF port may pre-read an incoming base. Acceptance qualifies
    // its capture only, and the registered operand feeds next-cycle AGU work.
    assign alloc_base_ready[s] = LateOperands && dispatch[s].pr1 == '0 && !alloc_addr_valid[s]
        && (dispatch[s].uop.execute.memory.load || dispatch[s].uop.execute.memory.store);
    assign alloc_immediate[s] = offset;
    assign alloc_addr_value[s] = int_source_regs[s][0] == '0
        ? XLEN'($signed(offset)) : (offset == '0 ? alloc_vj[s] : address_sum);
  end
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_integer_data
    assign integer_data_required[e] = ioq_wen[e] && (ioq_atom[e] || !(ioq_fp_valid[e]
        && (ioq_fp_op[e] == `RAPT_FP_OP_FSW || ioq_fp_op[e] ==
        `RAPT_FP_OP_FSD
        || ioq_fp_op[e] == `RAPT_FP_OP_ZFHMIN)));
  end
  // Immutable physical identities also name pending producers. Keep only
  // readiness bits beside them instead of storing a second copy of each tag.
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_integer_readiness
    if (LateOperands) begin : g_late
      logic base_pending, data_pending;
      assign ioq_base_ready[e] = !base_pending;
      assign ioq_data_ready[e] = !data_pending;
      assign ioq_pr1[e] = base_pending ? late_base_source[e] : '0;
      assign ioq_pr2[e] = data_pending ? late_data_source[e] : '0;
      // Retain the legacy pending-source view for simulator and formal probes.
      wire unused_legacy_tag = ^ioq_pr2[e];
      always_ff @(posedge clock) begin
        if (alloc_slot[e] >= 0) begin
          base_pending <= bank_pr1[e % AllocationBanks] != '0;
          data_pending <= bank_pr2[e % AllocationBanks] != '0;
        end
        if (ioq_valid[e]) begin
          if (ioq_fwd1_hit[e]) base_pending <= 1'b0;
          if (ioq_fwd2_hit[e]) data_pending <= 1'b0;
        end
      end
    end else begin : g_legacy
      assign ioq_base_ready[e] = ioq_pr1[e] == '0;
      assign ioq_data_ready[e] = ioq_pr2[e] == '0;
      always_ff @(posedge clock) begin
        if (alloc_slot[e] >= 0) begin
          ioq_pr1[e] <= bank_pr1[e % AllocationBanks];
          ioq_pr2[e] <= bank_pr2[e % AllocationBanks];
        end
        if (ioq_valid[e]) begin
          if (ioq_fwd1_hit[e]) ioq_pr1[e] <= '0;
          if (ioq_fwd2_hit[e]) ioq_pr2[e] <= '0;
        end
      end
    end
  end

  if (LateOperands) begin : g_late_operands
    wire [IOQ_SIZE-1:0] base_ready, data_ready;
    wire cached_head_ready;
    wire [XLEN-1:0] cached_head_data;
    wire [XLEN-1:0] late_read_data[IntegerReadPorts];
    wire [1:0][PLEN-1:0] late_alloc_sources[NumSlots];
    for (genvar s = 0; s < NumSlots; s++) begin : g_source_identity
      assign late_alloc_sources[s][0] = int_source_regs[s][0];
      assign late_alloc_sources[s][1] = int_source_regs[s][1];
`ifdef RAPT_SVA_ACTIVE
      wire base_identity_matches = dispatch[s].pr1 == '0
          || int_source_regs[s][0] == dispatch[s].pr1;
      wire data_identity_matches = dispatch[s].pr2 == '0
          || int_source_regs[s][1] == dispatch[s].pr2;
      `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_BASE_SOURCE_IDENTITY, disp.accept[s],
                      base_identity_matches)
      `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_DATA_SOURCE_IDENTITY, disp.accept[s],
                      data_identity_matches)
`endif
    end
    for (genvar p = 0; p < IntegerReadPorts; p++) begin : g_read_value
      assign late_read_data[p] = operand_read_value[p];
    end
    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_ready
      assign base_ready[e] = ioq_base_ready[e];
      assign data_ready[e] = ioq_data_ready[e];
      assign ioq_vk[e] = '0;
      // Legacy values and preparation selection have no late-operand consumer.
      wire unused_legacy_state = ^{ioq_vk[e], ioq_fwd1_val[e], ioq_fwd2_val[e], ioq_prepare_sel[e]};
    end
    assign head_integer_ready = !integer_data_required[ioq_head] || cached_head_ready;
    assign head_store_data = cached_head_data;
    logic alloc_is_store[NumSlots];
    for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_store_flag
      assign alloc_is_store[s] = dispatch[s].uop.execute.memory.store;
    end
    rapt_ioq_operands #(
        .Entries(IOQ_SIZE),
        .Slots(NumSlots),
        .ReadPorts(IntegerReadPorts),
        .Xlen(XLEN),
        .PhysBits(PLEN),
        .PointerMasking(PointerMasking)
    ) operands (
        .clock,
        .reset,
        .flush(cmu_bcast.flush_pipe),
        .cancel_mask(ioq_cancel_mask),
        .entry_valid(ioq_valid),
        .is_store(ioq_wen),
        .head(ioq_head),
        .retire(ioq_valid_found),
        .retire_second(ioq_pop_two),
        .alloc_valid(disp.accept),
        .alloc_is_store,
        .alloc_index(payload_write_idx),
        .alloc_sources(late_alloc_sources),
        .alloc_addr_valid,
        .alloc_addr(alloc_addr_value),
        .alloc_base_ready,
        .alloc_immediate,
        .immediate(ioq_imm),
        .base_ready,
        .data_ready,
        .base_wake(ioq_fwd1_hit),
        .data_wake(ioq_fwd2_hit),
        .needs_data(integer_data_required),
        .relay_valid(wake_next_fold_valid),
        .relay_index(wake_next_idx),
        .relay_addr(wake_next_raw_addr),
        .base_source(late_base_source),
        .data_source(late_data_source),
        .read_address(operand_read_address),
        .read_value(late_read_data),
        .read_valid(operand_read_valid),
        .agu_valid(late_agu_valid),
        .agu_index(late_agu_index),
        .agu_address(late_agu_address),
        .addr_storage(late_addr_storage),
        .stored_prepared_o(late_stored_prepared),
        .addr(late_addr),
        .addr_ready(late_addr_ready),
        .addr_cacheable(late_cacheable),
        .prepared(late_prepared),
        .head_data_ready(cached_head_ready),
        .head_data(cached_head_data)
    );
  end else begin : g_legacy_operands
    assign late_agu_valid = '0;
    assign late_agu_index = '{default: '0};
    assign late_agu_address = '{default: '0};
    assign head_integer_ready = 1'b1;
    assign head_store_data = ioq_vk[ioq_head];
    for (genvar p = 0; p < IntegerReadPorts; p++) begin : g_read_address
      assign operand_read_address[p] = '0;
    end
    always_ff @(posedge clock) begin
      for (int i = 0; i < IOQ_SIZE; i++) begin
        if (alloc_slot[i] >= 0) begin
          ioq_vj[i] <= bank_vj[i % AllocationBanks];
          ioq_vk[i] <= bank_vk[i % AllocationBanks];
        end
        if (ioq_valid[i]) begin
          if ((|ioq_pr1[i]) && ioq_fwd1_hit[i]) ioq_vj[i] <= ioq_fwd1_val[i];
          if ((|ioq_pr2[i]) && ioq_fwd2_hit[i]) ioq_vk[i] <= ioq_fwd2_val[i];
        end
        if (RegisterAddresses) begin
          if (ioq_prepare_sel[i]) ioq_vj[i] <= ioq_prepare_addr[i];
          if (wake_next_fold_valid && wake_next_idx == IOQLen'(i)) ioq_vj[i] <= wake_next_raw_addr;
        end
      end
    end
  end

  // Match immutable source IDs, then qualify the narrow hit by readiness.
  // Late operands never select a full completion word for each entry.
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_resident_wake
    if (LateOperands) begin : g_late
      assign ioq_fwd1_hit[e] = !ioq_base_ready[e] && wb_hit(late_base_source[e]);
      assign ioq_fwd2_hit[e] = !ioq_data_ready[e] && wb_hit(late_data_source[e]);
      assign ioq_fwd1_val[e] = '0;
      assign ioq_fwd2_val[e] = '0;
    end else begin : g_legacy
      assign ioq_fwd1_hit[e] = wb_hit(ioq_pr1[e]);
      assign ioq_fwd2_hit[e] = wb_hit(ioq_pr2[e]);
      assign ioq_fwd1_val[e] = wb_val(ioq_pr1[e], '0);
      assign ioq_fwd2_val[e] = wb_val(ioq_pr2[e], '0);
    end
  end

  // === Store-Set Lite Memory Dependence Predictor (MDP) ===
  // When StoreSetEntries > 0, younger cacheable loads predicted independent
  // may issue to L1D past older unresolved plain stores. Early broadcast
  // remains gated by `early_bcast_memory_blk` until older stores resolve.
  // Any resolved overlap invalidates the speculative load cleanly inside the
  // IOQ (zero pipeline flush) and trains the PC-indexed saturating counter.
  if (SpecLoadBypass) begin : g_mdp
    localparam int MdpDecayShift = 7;
    localparam bit MdpFoldPc = PcW > (1 + 2 * MdpIdxBits);
    localparam int MdpPcHi = MdpFoldPc ? (1 + 2 * MdpIdxBits) : (1 + MdpIdxBits);
    logic [1:0] mdp_cnt_q[StoreSetEntries];
    logic [MdpDecayShift-1:0] mdp_decay_cnt_q;
    logic [MdpIdxBits-1:0] mdp_decay_idx_q;
    logic [AllocationBanks-1:0] bank_mdp_wait;

    function automatic logic [MdpIdxBits-1:0] mdp_pc_index(input logic [MdpPcHi-1:1] pc);
      logic [MdpIdxBits-1:0] lo, hi;
      lo = pc[1+:MdpIdxBits];
      hi = MdpFoldPc ? pc[1+MdpIdxBits+:MdpIdxBits] : '0;
      return lo ^ hi;
    endfunction

    for (genvar b = 0; b < AllocationBanks; b++) begin : g_mdp_lookup
      wire [MdpIdxBits-1:0] bank_idx = mdp_pc_index(bank_dispatch[b].uop.pc[MdpPcHi-1:1]);
      assign bank_mdp_wait[b] = mdp_cnt_q[bank_idx][1];
    end

    wire slot_mask_t mdp_viol_vec = spec_overlap_hit & ~ioq_spec_poison;
    wire slot_mask_t mdp_viol_oh = oldest_slot(mdp_viol_vec, head_segment);
    wire mdp_viol_valid = |mdp_viol_vec;
    wire [IOQLen-1:0] mdp_viol_slot = slot_index(mdp_viol_oh);
    wire [MdpIdxBits-1:0] mdp_viol_idx = mdp_pc_index(ioq_pc[mdp_viol_slot][MdpPcHi-1:1]);
    wire mdp_decay_tick = &mdp_decay_cnt_q;

    always_ff @(posedge clock) begin
      if (reset) begin
        mdp_decay_cnt_q <= '0;
        mdp_decay_idx_q <= '0;
        for (int m = 0; m < int'(StoreSetEntries); m++) mdp_cnt_q[m] <= 2'b00;
      end else begin
        mdp_decay_cnt_q <= mdp_decay_cnt_q + 1'b1;
        if (mdp_decay_tick) mdp_decay_idx_q <= mdp_decay_idx_q + 1'b1;
        if (mdp_viol_valid) begin
          mdp_cnt_q[mdp_viol_idx] <= 2'b11;
        end else if (mdp_decay_tick && mdp_cnt_q[mdp_decay_idx_q] != 2'b00) begin
          mdp_cnt_q[mdp_decay_idx_q] <= mdp_cnt_q[mdp_decay_idx_q] - 2'b01;
        end
      end
    end

    wire a_stage_free = !load_req_valid_q || exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss;
    wire a_capture_res = a_stage_free && (|ioq_valid) && load_req_sel_valid
        && !head_is_atomic_ready;
    wire a_capture_spec = a_capture_res && ioq_older_unresolved_store[load_req_sel_idx];

    for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_spec_state
      wire a_resp = exu_lsu.rvalid && exu_lsu.rready && active_idx == IOQLen'(e);
      wire a_abort = exu_lsu.rvalid && !exu_lsu.rready
          && (exu_lsu.rretry || exu_lsu.rmiss) && active_idx == IOQLen'(e);
`ifdef RAPT_LSU_HUM
      wire b_resp = exu_lsu.rvalid_b && exu_lsu.rready_b
          && (!load_req_valid_q || b_req_idx_q != active_idx)
          && b_req_idx_q == IOQLen'(e);
      wire b_abort = exu_lsu.rvalid_b && !exu_lsu.rready_b
          && exu_lsu.rretry_b && b_req_idx_q == IOQLen'(e);
`else
      wire b_resp = 1'b0;
      wire b_abort = 1'b0;
`endif
      always_ff @(posedge clock) begin
        if (reset || cmu_bcast.flush_pipe) begin
          ioq_mdp_wait[e] <= 1'b0;
          ioq_spec_issued[e] <= 1'b0;
          ioq_spec_poison[e] <= 1'b0;
        end else begin
          if (alloc_slot[e] >= 0) begin
            ioq_mdp_wait[e] <= bank_mdp_wait[e%AllocationBanks];
            ioq_spec_issued[e] <= 1'b0;
            ioq_spec_poison[e] <= 1'b0;
          end else if (ioq_retiring_mask[e] || ioq_cancel_mask[e]) begin
            ioq_mdp_wait[e] <= 1'b0;
            ioq_spec_issued[e] <= 1'b0;
            ioq_spec_poison[e] <= 1'b0;
          end else if ((a_capture_spec && load_req_sel_idx == IOQLen'(e))
              || (b_capture_spec && b_capture_idx == IOQLen'(e))) begin
            ioq_spec_issued[e] <= 1'b1;
            ioq_spec_poison[e] <= 1'b0;
          end else if (ioq_spec_issued[e]) begin
            if (a_abort || b_abort || spec_replay_done[e]
                || ((a_resp || b_resp) && spec_kill_live[e])) begin
              ioq_spec_issued[e] <= 1'b0;
              ioq_spec_poison[e] <= 1'b0;
            end else if (a_resp || b_resp) begin
              if (!ioq_older_unresolved_store[e]) ioq_spec_issued[e] <= 1'b0;
            end else if (spec_overlap_hit[e]) begin
              ioq_spec_poison[e] <= 1'b1;
            end else if (!ioq_spec_poison[e] && !ioq_older_unresolved_store[e]) begin
              ioq_spec_issued[e] <= 1'b0;
            end
          end
        end
      end
    end
  end else begin : g_no_mdp
    assign ioq_mdp_wait = '0;
    assign ioq_spec_issued = '0;
    assign ioq_spec_poison = '0;
    wire unused_mdp = ^{
      b_capture_spec, b_capture_idx, ioq_older_unresolved_store, spec_overlap_hit
    };
  end

  always_ff @(posedge clock) begin
    // A2: Latch current full status (rising-edge detection for pmu_ioq_full)
    ioq_full_r <= (&ioq_valid);  // Full when all entries valid

    // ---- Registered load-request pipeline ----
    // An occupied stage is held verbatim until the LSU response handshake.
    // The selector excludes both in-flight owners, so a response can
    // replace the stage on the same edge without reissuing the old entry.
    if (!load_req_valid_q || exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss) begin
      // The payload is captured whenever the stage is free; only the valid
      // bit waits for the late forwarded-address qualification.
      load_req_valid_q <= dispatch_load_found || load_req_sel_valid;
      if (!(|ioq_valid)) begin
        // The registered-empty choice precedes address qualification. Only
        // request valid depends on cacheability; inactive payload is free.
        // The first allocation into a registered-empty IOQ owns ioq_tail_a.
        // Capture its stable-base request on the allocation edge. An owner
        // retiring on this edge cannot reopen this bypass combinationally.
        load_req_idx_q <= ioq_tail_a;
        load_req_addr_q <= dispatch_load_addr;
        load_req_context_q <= dispatch_context;
        load_req_alu_q <= dispatch_load_alu;
        load_req_atomic_q <= 1'b0;
        load_req_release_q <= 1'b0;
        load_req_ordered_q <= 1'b0;
        load_req_pc_q <= dispatch_load_pc;
        load_req_fp64_q <= dispatch_load_fp64;
      end else begin
        load_req_idx_q <= load_req_sel_idx;
        load_req_addr_q <= load_req_sel_addr;
        load_req_context_q <= ioq_context[load_req_sel_idx];
        load_req_alu_q   <= ioq_atom[load_req_sel_idx]
            ? (ioq_word[load_req_sel_idx] ? `RAPT_ALU_LW__ : `RAPT_ALU_LD__)
            : ((ioq_fp_valid[load_req_sel_idx]
                  && ioq_fp_op[load_req_sel_idx] == `RAPT_FP_OP_FLD)
                ?
        `RAPT_ALU_LD__
        : ((ioq_fp_valid[load_req_sel_idx] && ioq_fp_op[load_req_sel_idx] == `RAPT_FP_OP_FLW) ?
           `RAPT_ALU_LW__ : ioq_alu[load_req_sel_idx][4:0]));
        load_req_atomic_q <= ioq_atom[load_req_sel_idx]
            && ioq_alu[load_req_sel_idx] == `RAPT_ATO_LR__;
        load_req_release_q <= ioq_release[load_req_sel_idx];
        load_req_ordered_q <= (load_req_sel_idx == ioq_head) && ioq_at_rob_head;
        load_req_pc_q <= ioq_pc[load_req_sel_idx];
        load_req_fp64_q <= ioq_fp_valid[load_req_sel_idx]
            && ioq_fp_op[load_req_sel_idx] == `RAPT_FP_OP_FLD;
      end
    end
    // Promote a held translation as soon as both heads catch up. If L1D
    // discovers a device before then, rretry releases this request and
    // ioq_needs_ordered prevents it from blocking older ready loads again.
    if (load_req_valid_q && !(exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss)
        && (load_req_idx_q == ioq_head) && ioq_at_rob_head)
      load_req_ordered_q <= 1'b1;
    // ---- Static per-entry enqueue mux (B > A on any selector alias) ----
    for (int i = 0; i < IOQ_SIZE; i++) begin
      if (alloc_slot[i] >= 0) begin
        ioq_valid[i] <= 1'b1;
        ioq_pc[i] <= bank_dispatch[i % AllocationBanks].uop.pc;
        ioq_payload_lane[i] <= allocation_lane[i % AllocationBanks];
        ioq_c[i] <= bank_dispatch[i % AllocationBanks].uop.c;
        ioq_word[i] <= bank_dispatch[i % AllocationBanks].uop.execute.int_op.word;
        ioq_alu[i] <= bank_dispatch[i % AllocationBanks].uop.execute.int_op.alu;
        ioq_dest[i] <= bank_dispatch[i % AllocationBanks].dest;
        // Atomic addresses have no immediate. Capture that choice here so
        // the resident adder and its first-cycle bypass see only owned data.
        ioq_imm[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.atomic
            ? 12'b0 : bank_dispatch[i % AllocationBanks].uop.imm[11:0];
`ifdef RAPT_RV64
        ioq_store_walu[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.atomic
            ? (bank_dispatch[i % AllocationBanks].uop.execute.int_op.word
                ? `RAPT_SW_WSTRB : `RAPT_SD_WSTRB)
            : bank_dispatch[i % AllocationBanks].uop.execute.int_op.alu[4:0];
`else
        ioq_store_walu[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.atomic
            ? `RAPT_SW_WSTRB : bank_dispatch[i % AllocationBanks].uop.execute.int_op.alu[4:0];
`endif
        ioq_wen[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.store;
        ioq_mmu_en[i] <= dispatch_context.mmu_en;
        ioq_context[i] <= dispatch_context;
        ioq_mmu_second[i] <= 1'b0;
        ioq_ren[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.load;
        ioq_atom[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.atomic;
        ioq_release[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.atomic
            && bank_dispatch[i % AllocationBanks].uop.execute.memory.rl;
        ioq_acquire[i] <= bank_dispatch[i % AllocationBanks].uop.execute.memory.atomic
            && bank_dispatch[i % AllocationBanks].uop.execute.memory.aq;
        ioq_fp_valid[i] <= bank_dispatch[i % AllocationBanks].uop.execute.fp.valid;
        ioq_fp_op[i] <= bank_dispatch[i % AllocationBanks].uop.execute.fp.op;
        ioq_trap[i] <= bank_dispatch[i % AllocationBanks].uop.trap;
        ioq_mmu_fault[i] <= 1'b0;
        ioq_complete[i] <= 1'b0;
        ioq_needs_ordered[i] <= 1'b0;
        ioq_load_trap[i] <= 1'b0;
        ioq_load_skip[i] <= 1'b0;
        ioq_rob_committed_q[i] <= 1'b0;
      end else if (ioq_rob_committed_now[i]) begin
        ioq_rob_committed_q[i] <= 1'b1;
      end

      if (utlb_accept[i]) ioq_mmu_en[i] <= 1'b0;
      // Preserve the original NBA priority for translation completion.
      if (exu_l1d.ready && ioq_mmu_en[ioq_head] && i == int'(ioq_head)) begin
        if (ioq_mmu_second[i]) begin
          ioq_mmu_second[i] <= 1'b0;
          ioq_mmu_en[i]     <= 1'b0;
        end else begin
          if (head_store_cross_page && !exu_l1d.trap) begin
            ioq_mmu_second[i] <= 1'b1;
          end else begin
            ioq_mmu_en[i] <= 1'b0;
          end
        end
        ioq_trap[i] <= exu_l1d.trap;
        ioq_mmu_fault[i] <= exu_l1d.trap;
      end

      if (ioq_retiring_mask[i] || ioq_cancel_mask[i]) begin
        ioq_wen[i]    <= 1'b0;
        ioq_mmu_en[i] <= 1'b0;
        ioq_mmu_second[i] <= 1'b0;
        ioq_trap[i]   <= 1'b0;
        ioq_ren[i]    <= 1'b0;
        ioq_valid[i]  <= 1'b0;
        ioq_rob_committed_q[i] <= 1'b0;
      end

      if (exu_lsu.rvalid && exu_lsu.rretry && i == int'(active_idx) && !ioq_retiring_mask[i]) begin
        ioq_needs_ordered[i] <= 1'b1;
      end

      if (exu_lsu.rvalid && exu_lsu.rready && i == int'(active_idx)
          && !ioq_retiring_mask[i] && !spec_kill_live[i]) begin
        ioq_rdata[i] <= exu_lsu.rdata;
        ioq_complete[i]   <= 1'b1;
        ioq_load_trap[i]  <= exu_lsu.trap;
        ioq_load_cause[i] <= exu_lsu.cause[5:0];
        ioq_load_skip[i]  <= exu_lsu.difftest_skip;
      end
`ifdef RAPT_LSU_HUM
      if (exu_lsu.rvalid_b && exu_lsu.rready_b
          // An idle A stage still samples an index; it owns no response.
          && (!load_req_valid_q || b_req_idx_q != active_idx)
          && !ioq_retiring_mask[b_req_idx_q]
          && !spec_kill_live[b_req_idx_q]
          && i == int'(b_req_idx_q)) begin
        ioq_rdata[i] <= exu_lsu.rdata_b;
        ioq_complete[i]   <= 1'b1;
        ioq_load_trap[i]  <= 1'b0;
        ioq_load_cause[i] <= '0;
        ioq_load_skip[i]  <= 1'b0;
      end
`endif
      if (spec_replay_done[i]) begin
        ioq_complete[i]  <= 1'b0;
        ioq_load_trap[i] <= 1'b0;
        ioq_load_skip[i] <= 1'b0;
      end
      if (ioq_retiring_mask[i] || ioq_cancel_mask[i]) begin
        ioq_complete[i]      <= 1'b0;
        ioq_load_trap[i]     <= 1'b0;
        ioq_load_skip[i]     <= 1'b0;
        ioq_needs_ordered[i] <= 1'b0;
        ioq_mmu_fault[i]     <= 1'b0;
      end

    end
    if (ioq_cancel_any) ioq_tail_a <= ioq_cancel_tail;
    else ioq_tail_a <= IOQLen'((int'(ioq_tail_a) + allocation_count) % IOQ_SIZE);

    // ---- Head retire ----
    if (ioq_valid_found) begin
      ioq_head <= ioq_head + IOQLen'(ioq_pop_count);
    end
    if (reset || cmu_bcast.flush_pipe) begin
      ioq_ren                <= '0;
      ioq_wen                <= '0;
      ioq_mmu_en             <= '0;
      ioq_mmu_second         <= '0;
      ioq_valid              <= '0;
      ioq_rob_committed_q    <= '0;
      ioq_head               <= '0;
      ioq_tail_a             <= '0;
      ioq_complete           <= '0;
      ioq_needs_ordered      <= '0;
      ioq_load_trap          <= '0;
      ioq_mmu_fault          <= '0;
      ioq_load_skip          <= '0;
      load_req_valid_q       <= 1'b0;
      ioq_full_r             <= 1'b0;  // A2: Initialize full state tracker
      // Payload memories and registers are intentionally NOT reset: every
      // read is gated by ioq_valid[] / ioq_complete[] / the busy bits, so
      // their old contents are don't-care (same principle as rapt_prf).
      // pr1/pr2 likewise stay unreset: the older-store blocker reads them
      // inside ioq_valid[j] && ioq_wen[j], issue/head/valid_found checks are
      // valid-gated, and the resident forwarding flags are only consumed in
      // the `if (ioq_valid[i])` wakeup branch.  Every allocation rewrites
      // the pair before ioq_valid[i] is set.
    end
  end

  // A2: PMU: one-cycle pulse on IOQ full rising edge
  assign pmu_ioq_full = (&ioq_valid) && !ioq_full_r;

  assign ioq_completion_result.updates = '{memory: 1'b1, exception: 1'b1, default: '0};
  `RAPT_SVA_IMPLY(clock, reset, IOQ_RETRY_NOT_COMPLETION, exu_lsu.rvalid && exu_lsu.rretry,
                  !exu_lsu.rready)
  `RAPT_SVA_IMPLY(clock, reset, IOQ_REPLAY_REQUIRES_HEAD,
                  !load_req_valid_q && load_req_sel_valid && ioq_needs_ordered[load_req_sel_idx],
                  load_req_sel_idx == ioq_head && ioq_at_rob_head)
  `RAPT_SVA_IMPLY(clock, reset, IOQ_STORE_COMPLETION_CHECKED,
                  ioq_completion_result.valid && !early_bcast_issue && ioq_wen[ioq_head],
                  head_store_check_valid_q)
  `RAPT_SVA_IMPLY(clock, reset, IOQ_ATOMIC_BLOCKS_EARLY, ioq_valid[ioq_head] && ioq_atom[ioq_head],
                  !early_bcast_found)
  `RAPT_SVA_IMPLY(clock, reset, IOQ_FLUSH_KILLS_COMPLETION, cmu_bcast.flush_pipe,
                  !ioq_completion_result.valid && !sq_handoff_valid)
`ifdef RAPT_SVA_ACTIVE
  wire second_plain_load = ioq_ren[ioq_head_plus1] && !ioq_wen[ioq_head_plus1]
      && !ioq_atom[ioq_head_plus1] && !ioq_trap[ioq_head_plus1]
      && !ioq_load_trap[ioq_head_plus1] && !ioq_load_skip[ioq_head_plus1];
  wire second_pub_owner_ok = !sq_handoff_valid && ioq_completion_result.valid
      && !ioq_completion_result.wen && bcast_idx == ioq_head_plus1
      && ioq_early_bcasted[ioq_head] && wb_accept;
  `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_SECOND_PUBLICATION_OWNER,
                  ioq_pop_two && !ioq_early_bcasted[ioq_head_plus1], second_pub_owner_ok)
  `RAPT_SVA_IMPLY(clock, completion_kill, IOQ_POP_TWO_SAFE, ioq_pop_two, second_plain_load)
`endif
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_FREE_COUNT_EXACT, 1'b1,
                  int'(ioq_free_q) == IOQ_SIZE - $countones(ioq_valid))
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_CREDIT_COVERS_DISPATCH, 1'b1,
                  allocation_count <= int'(ioq_free_q))
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_CANCEL_NO_ALLOC, cancel_valid,
                  allocation_count == 0)
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_SECOND_PAGE_SNAPSHOT,
                  ioq_valid[ioq_head] && ioq_wen[ioq_head] && ioq_mmu_second[ioq_head],
                  {head_store_hi_page_q, 12'b0} == head_store_hi_vaddr)
  `RAPT_SVA_IMPLY(clock, reset, IOQ_STORE_MMU_ADDRESS_CAPTURED, exu_l1d.mmu_en,
                  head_store_addr_valid_q)
  `RAPT_SVA_NEXT(clock, reset, IOQ_STORE_STAGES_FLUSH_CLEAR, cmu_bcast.flush_pipe,
                 !head_store_addr_valid_q && !head_store_check_valid_q)
  `RAPT_SVA(clock, reset || cmu_bcast.flush_pipe, IOQ_SPEC_POISON_NOT_COMPLETE,
            !(|(ioq_complete & ioq_spec_poison)))
  `RAPT_SVA(clock, reset || cmu_bcast.flush_pipe, IOQ_SPEC_KILL_NO_EARLY,
            !(|(spec_kill_live & early_static)))



endmodule
/* verilator lint_on PINCONNECTEMPTY */
