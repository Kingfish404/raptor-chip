`include "rapt.svh"
`include "rapt_if.svh"

// In-Order Queue (IOQ): dispatch ring for loads / stores / atomic ops.
//
// Responsibilities:
//   * Buffer L/S micro-ops in dispatch order (head retires, tail enqueues)
//   * Coordinate address preparation, operand forwarding, and A-channel pipeline
//   * Delegate disambiguation (rapt_ioq_disambig), Store-Set dependence
//     prediction (rapt_lsu_store_set), load request & forwarding arbitration
//     (rapt_ioq_forward_req), FP store data capture (rapt_ioq_fp_data), store
//     uTLB/PMP precheck (rapt_ioq_store_precheck), and completion/SQ handoff
//     arbitration (rapt_ioq_completion) to standalone submodules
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
    parameter bit                     LateOperands      = 1'b0,
    parameter int                     IntegerReadPorts  = 1,
    parameter bit                     WithCoherentDma   = 0,
    parameter int unsigned            StoreSetEntries   = `RAPT_LSU_MDP_ENTRIES
) (
    input CompletionT completion[NumCompletions],
    input logic [1:0][PLEN-1:0] int_source_regs[NumSlots],
    output logic [PLEN-1:0] operand_read_address[IntegerReadPorts],
    input logic [XLEN-1:0] operand_read_value[IntegerReadPorts],
    input logic operand_read_valid[IntegerReadPorts],
    // Live FEU result for resident FP store data only.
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
    output logic sq_acquire,

    /* verilator lint_off UNUSEDSIGNAL */
    output logic pmu_ioq_full
    /* verilator lint_on UNUSEDSIGNAL */
);
  localparam int PcW = `RAPT_PC_BITS_OF(XLEN);
  localparam unsigned IOQLen = $clog2(IOQ_SIZE);
  if (!(IOQ_SIZE > 1 && (IOQ_SIZE & (IOQ_SIZE - 1)) == 0)) begin : g_invalid_ioq_size
    $error("IOQ_SIZE must be a power of two greater than one");
  end
  if (StoreSetEntries != 0
      && !(StoreSetEntries > 1 && (StoreSetEntries & (StoreSetEntries - 1)) == 0)) begin : g_invalid_mdp
    $error("StoreSetEntries must be zero or a power of two greater than one");
  end
  localparam bit SpecLoadBypass = StoreSetEntries > 0;
  localparam unsigned ROBLen = $clog2(ROB_SIZE);
  localparam unsigned GenBits = $bits(dispatch[0].generation);
  localparam unsigned WordOffBits = $clog2(XLEN / 8);
  localparam int FpTagBits = $bits(rapt_pkg::fp_wait_t);
  localparam int unsigned NWB = NumCompletions;
  localparam int unsigned ExcludedForwardPort = rapt_pkg::completion_mul_port(Cfg);
  if (!(NumCompletions > rapt_pkg::completion_fpu_port(Cfg))) begin : g_invalid_completion_layout
    $error("rapt_lsu_ioq: NumCompletions does not cover the rapt_pkg completion layout");
  end
`ifdef RAPT_SSNPM
  localparam bit PointerMasking = XLEN == 64;
`elsif RAPT_SMNPM
  localparam bit PointerMasking = XLEN == 64;
`else
  localparam bit PointerMasking = 1'b0;
`endif
`ifdef SYNTHESIS
  localparam int PhysIoqSize = (`RAPT_FPGA_LUTRAM && IOQ_SIZE < 32) ? 32 : IOQ_SIZE;
`else
  localparam int PhysIoqSize = IOQ_SIZE;
`endif
  localparam int PhysIoqLen = $clog2(PhysIoqSize);
  localparam int LaneBits = (NumSlots > 1) ? $clog2(NumSlots) : 1;
  localparam int AllocationBanks = 1 << $clog2(NumSlots);
  localparam int unsigned PayloadBits = GenBits + PLEN + RLEN;
  localparam int PmaModes = PointerMasking ? 8 : 1;
  localparam int AddressPorts = NumSlots;

  typedef logic [XLEN/8-1:0] lane_mask_t;
  typedef logic [IOQ_SIZE-1:0] slot_mask_t;
  typedef struct packed {
    logic [GenBits-1:0] generation;
    logic [PLEN-1:0] prd;
    logic [RLEN-1:0] rd;
  } ioq_completion_payload_t;

  // === Common completion output & CDB view ===
  CompletionT ioq_completion_result;
  always_comb begin
    exu_ioq_bcast = '0;
    `RAPT_LSU_COMPLETION_COPY(exu_ioq_bcast, ioq_completion_result)
  end
  wire completion_kill = reset || cmu_bcast.flush_pipe;

  logic wb_valid[NWB];
  logic [PLEN-1:0] wb_prd[NWB];
  logic [XLEN-1:0] wb_result[NWB];
  for (genvar p = 0; p < NWB; p++) begin : g_completion_view
    assign wb_valid[p] = completion[p].valid;
    assign wb_prd[p] = completion[p].prd;
    assign wb_result[p] = completion[p].result;
  end

  // === Core IOQ storage & shared interconnect ===
  logic [IOQ_SIZE-1:0] ioq_valid, ioq_ren, ioq_wen, ioq_atom, ioq_acquire, ioq_release;
  logic [IOQ_SIZE-1:0] ioq_fp_valid, ioq_trap, ioq_mmu_en, ioq_mmu_second, ioq_mmu_fault;
  logic [IOQ_SIZE-1:0] ioq_complete, ioq_load_trap, ioq_load_skip, ioq_needs_ordered, ioq_miss_wait;
  logic [IOQ_SIZE-1:0] ioq_base_ready, ioq_data_ready, ioq_addr_ready, ioq_cacheable;
  logic [IOQ_SIZE-1:0] ioq_guest_access, ioq_addr_prepared, ioq_prepare_sel;
  logic [IOQ_SIZE-1:0] ioq_fwd1_hit, ioq_fwd2_hit, integer_data_required;
  logic [IOQ_SIZE-1:0] ioq_rob_committed_q, ioq_rob_committed_now, ioq_rob_committed;
  logic [IOQ_SIZE-1:0] ioq_younger, ioq_cancel_mask, alloc_valid_mask;
  logic [IOQ_SIZE-1:0] ioq_load_issue_vec  /* verilator public_flat_rd */;
  logic [IOQ_SIZE-1:0] ioq_open_load, ioq_issue_memory_blk, ioq_older_unresolved;
  logic [IOQ_SIZE-1:0] ioq_mdp_wait, ioq_spec_issued, ioq_spec_poison;
  logic [IOQ_SIZE-1:0] spec_overlap_hit, spec_kill_live, spec_replay_done, early_bcast_memory_blk;
  logic [IOQ_SIZE-1:0] ioq_retiring_mask, ioq_early_bcasted, store_prechecked, utlb_accept;
  logic [IOQ_SIZE-1:0] late_stored_prepared, late_prepared;
  logic [IOQ_SIZE-1:0] late_addr_ready  /* verilator public_flat_rd */;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [IOQ_SIZE-1:0] ioq_older_memory_blk  /* verilator public_flat_rd */;
  logic [IOQ_SIZE-1:0] forward_candidate;
  logic ioq_word[IOQ_SIZE];
  logic early_bcast_live_a, early_bcast_live_b, head_store_fault, a_req_holds, b_issue_found;
  logic [3:0] head_store_size;
  /* verilator lint_on UNUSEDSIGNAL */

  logic pmu_ioq_any_valid  /*verilator public_flat_rd*/;
  logic pmu_ioq_all_full  /*verilator public_flat_rd*/;
  logic [IOQLen-1:0] ioq_tail_a, ioq_head, active_idx, load_req_idx_q;
  logic [IOQLen-1:0] b_req_idx_q  /* verilator public_flat_rd */;
  logic [IOQLen-1:0] load_req_sel_idx, resident_req_idx, ioq_issue_idx, b_issue_idx;
  logic [IOQLen-1:0] wake_next_idx, b_capture_idx, store_check_idx;
  logic [IOQLen-1:0] early_bcast_idx, early_idx_r, early_b_idx, bcast_idx;
  wire [IOQLen-1:0] ioq_head_plus1 = ioq_head + IOQLen'(1);
  wire [PhysIoqLen-1:0] phys_active_idx = PhysIoqLen'(active_idx);
  wire [PhysIoqLen-1:0] phys_ioq_head = PhysIoqLen'(ioq_head);

  logic [PcW-1:0] ioq_pc[IOQ_SIZE], load_req_pc_q, dispatch_load_pc;
  logic ioq_c[IOQ_SIZE];
  logic [5:0] ioq_alu[IOQ_SIZE], ioq_fp_op[IOQ_SIZE], ioq_load_cause[IOQ_SIZE];
  logic [4:0] ioq_store_walu[IOQ_SIZE], load_req_alu_q, dispatch_load_alu;
  logic [11:0] ioq_imm[IOQ_SIZE];
  logic [ROBLen-1:0] ioq_dest[IOQ_SIZE], rob_head_prev_q;
  logic [PLEN-1:0] ioq_pr1[IOQ_SIZE], ioq_pr2[IOQ_SIZE], wake_source[IOQ_SIZE];
  wire [PLEN-1:0] late_base_source[IOQ_SIZE], late_data_source[IOQ_SIZE];
  logic [XLEN-1:0] ioq_vj[IOQ_SIZE], ioq_vk[IOQ_SIZE], ioq_rdata[IOQ_SIZE];
  logic [XLEN-1:0] ioq_eff_addr[IOQ_SIZE], ioq_raw_addr[IOQ_SIZE], ioq_prepare_addr[IOQ_SIZE];
  logic [XLEN-1:0] ioq_fwd1_val[IOQ_SIZE], ioq_fwd2_val[IOQ_SIZE];
  logic [XLEN-1:0] late_addr[IOQ_SIZE], late_addr_storage[IOQ_SIZE];
  logic [XLEN-1:0] ioq_load_tval[PhysIoqSize];
`ifdef RAPT_H_EXTENSION
  logic [XLEN-1:2] ioq_load_gpaddr[PhysIoqSize], head_store_check_gpaddr_q;
  logic [IOQ_SIZE-1:0] ioq_load_gptw;
  logic head_store_check_gptw_q;
`endif
  logic [IntegerReadPorts-1:0] late_agu_valid;
  logic [IOQLen-1:0] late_agu_index[IntegerReadPorts];
  logic [XLEN-1:0] late_agu_address[IntegerReadPorts];
  wire [PmaModes-1:0][IOQ_SIZE-1:0] late_cacheable;

  rapt_pkg::mem_context_t ioq_context[IOQ_SIZE], dispatch_context, load_req_context_q;
  logic [FpTagBits-1:0] ioq_fp_store_tag[IOQ_SIZE];
  wire [63:0] ioq_fp_store_data[IOQ_SIZE], ioq_fp_rdata64[IOQ_SIZE], head_fp_word, replay_fp_word;

  slot_mask_t head_segment, older_slots[IOQ_SIZE];
  lane_mask_t byte_lanes[IOQ_SIZE];
  logic [1:0] ioq_span_words[IOQ_SIZE], head_pbmt_q, head_pbmt_hi_q, ioq_pop_count;
  logic [IOQ_SIZE-1:0] ioq_overlap[IOQ_SIZE];

  logic [XLEN-1:0] head_store_data, load_req_addr_q, load_req_sel_addr, dispatch_load_addr;
  logic [2:0] load_req_pmm_q;
  logic [XLEN-1:0] wake_next_addr, wake_next_raw_addr, head_store_vaddr, head_store_hi_vaddr;
  logic [XLEN-1:0] head_paddr, head_paddr_hi, head_store_check_tval_q, store_check_vaddr;
  logic [XLEN-1:12] head_store_hi_page_q;
  logic [5:0] head_store_check_cause_q;
  logic head_integer_ready, head_is_atomic_ready;
  logic ioq_at_rob_head  /* verilator public_flat_rd */;
  logic ioq_issue_found  /* verilator public_flat_rd */;
  logic load_req_valid_q, load_req_atomic_q, load_req_release_q, load_req_ordered_q;
  logic load_req_fp64_q, load_req_sel_valid, dispatch_load_found, dispatch_load_fp64;
  logic wake_next_fold_valid, wake_next_req_valid, b_capture_spec;
  logic b_req_valid_q  /* verilator public_flat_rd */;
  logic head_store_addr_valid_q, head_store_cross_page, head_is_cbo_mgmt, head_utlb_checked;
  logic head_store_check_fault_q, store_check_selected;
  logic head_store_check_valid_q  /* verilator public_flat_rd */;
  logic pending_mmu_utlb_q, store_utlb_pmp_ok, sc_decision_ready, reservation_match;
  logic ioq_valid_found  /* verilator public_flat_rd */;
  logic ioq_pop_two, early_bcast_select, early_bcast_issue, early_bcast_found;
  logic head_bcast_valid, ioq_full_r;

  // === Rewind / younger-entry cancellation ===
  logic ioq_cancel_any;
  logic [IOQLen-1:0] ioq_cancel_tail;
  logic [IOQLen:0] ioq_cancel_count;
  wire [ROBLen-1:0] rob_head_delta = cmu_bcast.rob_head - rob_head_prev_q;
  always_ff @(posedge clock) begin
    if (reset) rob_head_prev_q <= '0;
    else rob_head_prev_q <= cmu_bcast.rob_head;
  end
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_ioq_younger
    wire [ROBLen-1:0] dest_offset = ioq_dest[e] - rob_head_prev_q;
    assign ioq_rob_committed_now[e] = ioq_valid[e] && (dest_offset < rob_head_delta);
    assign ioq_rob_committed[e] = ioq_rob_committed_q[e] || ioq_rob_committed_now[e];
    assign ioq_younger[e] = ioq_valid[e] && !ioq_rob_committed[e]
        && `RAPT_ROB_YOUNGER(ioq_dest[e], cancel_owner, cancel_head);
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

  // === Memory context & address helpers ===
  logic [7:0] mem_context_version_q;
  wire mem_context_invalidate = cmu_bcast.mem_context_invalidate;
  always_ff @(posedge clock) begin
    if (reset) mem_context_version_q <= '0;
    else if (mem_context_invalidate) mem_context_version_q <= mem_context_version_q + 1'b1;
  end
  wire guest_data_pbmte = (csr_bcast.hgatp_en && csr_bcast.menvcfg_pbmte)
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
          asid:
          csr_bcast.eff_data_guest
          ?
          (csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0)
          :
          csr_bcast.satp_asid,
          version: mem_context_version_q
      };

  function automatic logic [XLEN-1:0] data_address(input logic [XLEN-1:0] raw);
    if (PointerMasking) begin
      return XLEN'(rapt_pkg::mask_pointer(64'(raw), csr_bcast.data_pmm, csr_bcast.data_pmm_sext));
    end else begin
      return raw;
    end
  endfunction

  // Retained for IOQ testbench unit checks (`tb_ioq_all_contract.sv`).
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

  // === Miss parking, tval capture & PMU ===
  always_ff @(posedge clock) begin
    if (reset || cmu_bcast.flush_pipe) ioq_miss_wait <= '0;
    else begin
      if (exu_lsu.miss_wake) ioq_miss_wait <= '0;
      else if (cancel_valid) ioq_miss_wait <= ioq_miss_wait & ~ioq_cancel_mask;
      if (exu_lsu.rvalid && exu_lsu.rmiss)
        ioq_miss_wait[active_idx] <= !exu_lsu.miss_wake && !ioq_cancel_mask[active_idx];
    end
  end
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
  assign pmu_ioq_all_full = &ioq_valid;
  assign active_idx = load_req_idx_q;
  assign exu_lsu.rvalid = load_req_valid_q;
  assign exu_lsu.raddr = load_req_addr_q;
  assign {exu_lsu.rpmm, exu_lsu.rpmm_sext} = load_req_pmm_q;
  assign exu_lsu.rcontext = load_req_context_q;
  assign exu_lsu.ralu = load_req_alu_q;
  assign exu_lsu.fp_rdata64_req = load_req_fp64_q;
  assign exu_lsu.atomic_lock = load_req_atomic_q;
  assign exu_lsu.atomic_release = load_req_release_q;
  assign exu_lsu.ordered = load_req_ordered_q;
  assign exu_lsu.pc = load_req_pc_q;

  // === Allocation credits & completion metadata banks ===
  int alloc_slot[IOQ_SIZE];
  int unsigned allocation_count;
  logic [IOQLen:0] ioq_free_q;
  logic [LaneBits-1:0] ioq_payload_lane[IOQ_SIZE];
  logic [IOQLen-1:0] payload_write_idx[NumSlots];
  logic [PayloadBits-1:0] completion_head_lane[NumSlots], completion_a_lane[NumSlots];
  logic [PayloadBits-1:0] completion_b_lane[NumSlots], completion_early_lane[NumSlots];
`ifdef RAPT_SVA_ACTIVE
  ioq_completion_payload_t completion_bcast_lane[NumSlots];
`endif
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_entry_views
    assign alloc_valid_mask[e] = alloc_slot[e] >= 0;
    assign wake_source[e] = LateOperands ? late_base_source[e] : ioq_pr1[e];
    assign ioq_fp_rdata64[e] = ioq_fp_store_data[e];
  end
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
    int unsigned preceding;
    preceding = 0;
    allocation_count = 0;
    for (int e = 0; e < IOQ_SIZE; e++) alloc_slot[e] = -1;
    for (int s = 0; s < NumSlots; s++) begin
      payload_write_idx[s] = ioq_tail_a + IOQLen'(preceding);
      if (disp.accept[s]) begin
        alloc_slot[(int'(ioq_tail_a)+allocation_count)%IOQ_SIZE] = s;
        allocation_count++;
        preceding++;
      end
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
    assign completion_head_lane[s] = completion_info[phys_ioq_head];
    assign completion_a_lane[s] = completion_info[phys_active_idx];
    assign completion_b_lane[s] = completion_info[phys_early_b_idx];
    assign completion_early_lane[s] = completion_info[phys_early_idx_r];
`ifdef RAPT_SVA_ACTIVE
    wire [PhysIoqLen-1:0] phys_bcast_idx = PhysIoqLen'(bcast_idx);
    assign completion_bcast_lane[s] = completion_info[phys_bcast_idx];
`endif
  end
`ifdef RAPT_SVA_ACTIVE
  wire ioq_completion_payload_t bcast_payload_actual = '{
      generation: ioq_completion_result.generation,
      prd: ioq_completion_result.prd,
      rd: ioq_completion_result.rd
  };
  wire completion_payload_matches =
      bcast_payload_actual == completion_bcast_lane[ioq_payload_lane[bcast_idx]];
  `RAPT_SVA_IMPLY(clock, reset || cmu_bcast.flush_pipe, IOQ_COMPLETION_PAYLOAD_EQUIVALENT,
                  head_bcast_valid || early_bcast_issue, completion_payload_matches)
`else
  wire unused_head_bcast = head_bcast_valid;
`endif

  // === Effective address preparation ===
  wire [2:0] pma_mode = PointerMasking ? {csr_bcast.data_pmm, csr_bcast.data_pmm_sext} : '0;
  logic [IOQLen-1:0] prepare_idx[AddressPorts];
  logic [AddressPorts-1:0] prepare_valid;
  wire [XLEN-1:0] prepare_sum[AddressPorts];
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
    assign prepare_sum[p] = ioq_vj[prepare_idx[p]] + XLEN'($signed(ioq_imm[prepare_idx[p]]));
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
      wire unused_prepared_probe = ^{prepared, prepared_addr};
      if (LateOperands) begin : g_late
        assign ioq_vj[e] = late_addr[e];
        assign ioq_addr_prepared[e] = late_prepared[e];
        assign raw_address = late_addr[e];
        assign ioq_addr_ready[e] = late_addr_ready[e];
      end else if (RegisterAddresses) begin : g_legacy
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

  // === Allocation banks & integer operand forwarding ===
  logic alloc_addr_valid[NumSlots], alloc_base_ready[NumSlots];
  logic [11:0] alloc_immediate[NumSlots];
  logic [XLEN-1:0] alloc_addr_value[NumSlots];
  wire [XLEN-1:0] dispatch_stable_addr[NumSlots];
  logic [PLEN-1:0] alloc_pr1[NumSlots], alloc_pr2[NumSlots];
  logic [XLEN-1:0] alloc_vj[NumSlots], alloc_vk[NumSlots];
  logic [LaneBits-1:0] allocation_lane[AllocationBanks];
  SlotT bank_dispatch[AllocationBanks];
  logic [PcW-1:0] bank_pc[AllocationBanks];
  logic [PLEN-1:0] bank_pr1[AllocationBanks], bank_pr2[AllocationBanks];
  logic [XLEN-1:0] bank_vj[AllocationBanks], bank_vk[AllocationBanks];

  function automatic logic wb_hit(input logic [PLEN-1:0] pr);
    wb_hit = 1'b0;
    for (int p = 0; p < NWB; p++) wb_hit |= (pr != '0) && wb_valid[p] && (wb_prd[p] == pr);
  endfunction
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
  function automatic logic [PLEN-1:0] wake_pr(input logic [PLEN-1:0] pr);
    return wb_hit(pr) ? '0 : pr;
  endfunction
  function automatic logic [XLEN-1:0] wake_val(input logic [PLEN-1:0] pr,
                                               input logic [XLEN-1:0] dflt);
    return wb_val(pr, dflt);
  endfunction

  for (genvar a = 0; a < NWB; a++) begin : g_tag_unique
    for (genvar b = a + 1; b < NWB; b++) begin : g_pair
      `RAPT_SVA(clock, reset, IOQ_WAKE_TAG_UNIQUE,
                !(wb_valid[a] && wb_valid[b] && wb_prd[a] != '0 && wb_prd[a] == wb_prd[b]))
    end
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_int_wake
    assign alloc_pr1[s] = wake_pr(dispatch[s].pr1);
    assign alloc_pr2[s] = wake_pr(dispatch[s].pr2);
    assign alloc_vj[s] = wake_val(dispatch[s].pr1, dispatch[s].op1);
    assign alloc_vk[s] = wake_val(dispatch[s].pr2, dispatch[s].op2);
  end
  for (genvar b = 0; b < AllocationBanks; b++) begin : g_allocation_bank
    always_comb begin
      allocation_lane[b] = '0;
      for (int s = 0; s < NumSlots; s++) begin
        if (disp.accept[s] && int'(payload_write_idx[s]) % AllocationBanks == b)
          allocation_lane[b] = LaneBits'(s);
      end
    end
    assign bank_dispatch[b] = dispatch[allocation_lane[b]];
    assign bank_pc[b] = bank_dispatch[b].uop.pc;
    assign bank_pr1[b] = alloc_pr1[allocation_lane[b]];
    assign bank_pr2[b] = alloc_pr2[allocation_lane[b]];
    assign bank_vj[b] = alloc_vj[allocation_lane[b]];
    assign bank_vk[b] = alloc_vk[allocation_lane[b]];
    wire unused_legacy_values = ^{bank_vj[b], bank_vk[b]};
  end
  for (genvar s = 0; s < NumSlots; s++) begin : g_alloc_address
    wire atomic_op = dispatch[s].uop.execute.memory.atomic;
    wire [11:0] offset = atomic_op ? 12'b0 : dispatch[s].uop.imm[11:0];
    wire [XLEN-1:0] sum_base = !LateOperands || dispatch[s].stable_op1_valid
        ? dispatch[s].stable_op1 : alloc_vj[s];
    wire [XLEN-1:0] address_sum = sum_base + XLEN'($signed(offset));
    assign dispatch_stable_addr[s] = data_address(
        offset == '0 ? dispatch[s].stable_op1 : address_sum);
    assign alloc_addr_valid[s] = !LateOperands ? (alloc_pr1[s] == '0)
        : (alloc_pr1[s] == '0
           && (int_source_regs[s][0] == '0 || dispatch[s].stable_op1_valid
               || wb_hit(dispatch[s].pr1)));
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
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_integer_readiness
    if (LateOperands) begin : g_late
      logic base_pending, data_pending;
      assign ioq_base_ready[e] = !base_pending;
      assign ioq_data_ready[e] = !data_pending;
      assign ioq_pr1[e] = base_pending ? late_base_source[e] : '0;
      assign ioq_pr2[e] = data_pending ? late_data_source[e] : '0;
      wire unused_legacy_tag = ^ioq_pr2[e];
      always_ff @(posedge clock) begin
        if (alloc_slot[e] >= 0) begin
          base_pending <= bank_pr1[e%AllocationBanks] != '0;
          data_pending <= bank_pr2[e%AllocationBanks] != '0;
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
          ioq_pr1[e] <= bank_pr1[e%AllocationBanks];
          ioq_pr2[e] <= bank_pr2[e%AllocationBanks];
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
    wire [XLEN-1:0] cached_head_data, late_read_data[IntegerReadPorts];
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
    assign late_addr_storage = '{default: '0};
    assign late_stored_prepared = '0;
    assign late_base_source = '{default: '0};
    assign late_data_source = '{default: '0};
    assign late_addr = '{default: '0};
    assign late_addr_ready = '0;
    assign late_prepared = '0;
    assign late_cacheable = '0;
    assign head_integer_ready = 1'b1;
    assign head_store_data = ioq_vk[ioq_head];
    for (genvar p = 0; p < IntegerReadPorts; p++) begin : g_read_address
      assign operand_read_address[p] = '0;
    end
    always_ff @(posedge clock) begin
      for (int i = 0; i < IOQ_SIZE; i++) begin
        if (alloc_slot[i] >= 0) begin
          ioq_vj[i] <= bank_vj[i%AllocationBanks];
          ioq_vk[i] <= bank_vk[i%AllocationBanks];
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
  for (genvar e = 0; e < IOQ_SIZE; e++) begin : g_guest_access
    always_ff @(posedge clock) begin
      if (alloc_slot[e] >= 0) ioq_guest_access[e] <= csr_bcast.eff_data_guest;
    end
  end

  // === Standalone submodules ===
  wire [4:0] head_store_walu = ioq_store_walu[ioq_head];
  wire head_fpr_ready = !(ioq_fp_valid[ioq_head] && ioq_wen[ioq_head])
      || ioq_fp_store_tag[ioq_head] == '0;
  wire [XLEN-1:0] resident_req_addr = address_at(resident_req_idx);
  wire [XLEN-1:0] b_issue_addr = address_at(b_issue_idx);
  wire [XLEN-1:0] completion_address = address_at(bcast_idx);

  rapt_ioq_disambig #(
      .IOQ_SIZE(IOQ_SIZE),
      .XLEN(XLEN),
      .SpecLoadBypass(SpecLoadBypass)
  ) u_disambig (
      .flush_pipe(cmu_bcast.flush_pipe),
      .head_mmu_en(ioq_context[ioq_head].mmu_en),
      .*
  );

  rapt_lsu_store_set #(
      .IOQ_SIZE(IOQ_SIZE),
      .StoreSetEntries(StoreSetEntries),
      .AllocationBanks(AllocationBanks),
      .PcW(PcW)
  ) u_store_set (
      .flush_pipe(cmu_bcast.flush_pipe),
      .lsu_rvalid(exu_lsu.rvalid),
      .lsu_rready(exu_lsu.rready),
      .lsu_rretry(exu_lsu.rretry),
      .lsu_rmiss(exu_lsu.rmiss),
      .lsu_rvalid_b(exu_lsu.rvalid_b),
      .lsu_rready_b(exu_lsu.rready_b),
      .lsu_rretry_b(exu_lsu.rretry_b),
      .*
  );

  rapt_ioq_forward_req #(
      .SlotT(SlotT),
      .NumSlots(NumSlots),
      .NumCompletions(NumCompletions),
      .IOQ_SIZE(IOQ_SIZE),
      .ROB_SIZE(ROB_SIZE),
      .PLEN(PLEN),
      .XLEN(XLEN),
      .PcW(PcW),
      .ExcludedForwardPort(ExcludedForwardPort),
      .SpecLoadBypass(SpecLoadBypass),
      .PointerMasking(PointerMasking),
      .WithCoherentDma(WithCoherentDma)
  ) u_forward_req (
      .flush_pipe(cmu_bcast.flush_pipe),
      .rob_head(cmu_bcast.rob_head),
      .data_pmm(csr_bcast.data_pmm),
      .data_pmm_sext(csr_bcast.data_pmm_sext),
      .lsu_rvalid(exu_lsu.rvalid),
      .lsu_rready(exu_lsu.rready),
      .lsu_rretry(exu_lsu.rretry),
      .lsu_rmiss(exu_lsu.rmiss),
      .lsu_rready_b(exu_lsu.rready_b),
      .lsu_rretry_b(exu_lsu.rretry_b),
      .lsu_sq_busy(exu_lsu.sq_busy),
      .lsu_sq_drain(exu_lsu.sq_drain),
      .l1d_atomic_lock_stall(exu_l1d.atomic_lock_stall),
      .sq_store_valid(sq_store_payload.valid),
      .sq_store_wen(sq_store_payload.wen),
      .disp_accept(disp.accept),
      .dispatch_context_mmu_en(dispatch_context.mmu_en),
      .exu_l1d_atomic_lock_req(exu_l1d.atomic_lock_req),
      .exu_lsu_rvalid_b(exu_lsu.rvalid_b),
      .exu_lsu_raddr_b(exu_lsu.raddr_b),
      .exu_lsu_rcontext_b(exu_lsu.rcontext_b),
      .exu_lsu_ralu_b(exu_lsu.ralu_b),
      .*
  );

  rapt_ioq_fp_data #(
      .SlotT(SlotT),
      .CompletionT(CompletionT),
      .NumSlots(NumSlots),
      .NumCompletions(NumCompletions),
      .IOQ_SIZE(IOQ_SIZE),
      .XLEN(XLEN)
  ) u_fp_data (
      .flush_pipe(cmu_bcast.flush_pipe),
      .disp_accept(disp.accept),
      .lsu_rvalid(exu_lsu.rvalid),
      .lsu_rready(exu_lsu.rready),
      .lsu_fp_rdata64(exu_lsu.fp_rdata64),
      .lsu_rvalid_b(exu_lsu.rvalid_b),
      .lsu_rready_b(exu_lsu.rready_b),
      .lsu_rdata_b(exu_lsu.rdata_b),
      .*
  );

  rapt_ioq_store_precheck #(
      .IOQ_SIZE(IOQ_SIZE),
      .ROB_SIZE(ROB_SIZE),
      .XLEN(XLEN),
      .LateOperands(LateOperands),
      .IntegerReadPorts(IntegerReadPorts),
      .PointerMasking(PointerMasking)
  ) u_store_precheck (
      .flush_pipe(cmu_bcast.flush_pipe),
      .sfence_valid(cmu_bcast.sfence_valid),
      .ioq_base_ready_head(ioq_base_ready[ioq_head]),
      .exu_l1d_ready(exu_l1d.ready),
      .exu_l1d_paddr(exu_l1d.paddr),
      .exu_l1d_pbmt(exu_l1d.pbmt),
      .exu_l1d_trap(exu_l1d.trap),
      .exu_l1d_cause(exu_l1d.cause),
`ifdef RAPT_H_EXTENSION
      .exu_l1d_gpaddr(exu_l1d.gpaddr),
      .exu_l1d_gptw(exu_l1d.gptw),
      .exu_l1d_guest(exu_l1d.guest),
`endif
      .exu_l1d_mmu_en(exu_l1d.mmu_en),
      .exu_l1d_mem_context(exu_l1d.mem_context),
      .exu_l1d_vaddr(exu_l1d.vaddr),
      .exu_l1d_walu(exu_l1d.walu),
      .exu_l1d_misaligned(exu_l1d.misaligned),
      .exu_l1d_cmo_mgmt(exu_l1d.cmo_mgmt),
      .exu_l1d_valid(exu_l1d.valid),
      .*
  );

  rapt_ioq_completion #(
      .CompletionT(CompletionT),
      .NumSlots(NumSlots),
      .IOQ_SIZE(IOQ_SIZE),
      .ROB_SIZE(ROB_SIZE),
      .PLEN(PLEN),
      .RLEN(RLEN),
      .XLEN(XLEN),
      .PcW(PcW),
      .GenBits(GenBits)
  ) u_completion (
      .flush_pipe(cmu_bcast.flush_pipe),
      .csr_tvec(csr_bcast.tvec),
      .ioq_rdata_head(ioq_rdata[ioq_head]),
      .ioq_rdata_early(ioq_rdata[early_idx_r]),
      .ioq_load_cause_head(ioq_load_cause[ioq_head]),
      .ioq_load_tval_head(ioq_load_tval[phys_ioq_head]),
`ifdef RAPT_H_EXTENSION
      .ioq_load_gpaddr_head(ioq_load_gpaddr[phys_ioq_head]),
      .ioq_load_gptw_head(ioq_load_gptw[ioq_head]),
      .lsu_gpaddr(exu_lsu.gpaddr),
      .lsu_gptw(exu_lsu.gptw),
`endif
      .ioq_context_head(ioq_context[ioq_head]),
      .ioq_base_ready_head(ioq_base_ready[ioq_head]),
      .ioq_data_ready_head(ioq_data_ready[ioq_head]),
      .lsu_rvalid(exu_lsu.rvalid),
      .lsu_rready(exu_lsu.rready),
      .lsu_rdata(exu_lsu.rdata),
      .lsu_fp_rdata64(exu_lsu.fp_rdata64),
      .lsu_trap(exu_lsu.trap),
      .lsu_cause(exu_lsu.cause),
      .lsu_tval(exu_lsu.tval),
      .lsu_difftest_skip(exu_lsu.difftest_skip),
      .lsu_rvalid_b(exu_lsu.rvalid_b),
      .lsu_rready_b(exu_lsu.rready_b),
      .lsu_rdata_b(exu_lsu.rdata_b),
      .lsu_stq_ready(exu_lsu.stq_ready),
      .l1d_reservation(exu_l1d.reservation),
      .l1d_reservation_valid(exu_l1d.reservation_valid),
      .l1d_reservation_size_m1(exu_l1d.reservation_size_m1),
      .l1d_reservation_blocked(exu_l1d.reservation_blocked),
      // An SC waits while the lock still belongs to the previous atomic.
      .l1d_atomic_lock_stall(exu_l1d.atomic_lock_stall
          || (exu_l1d.atomic_lock_req && exu_lsu.sq_busy)),
      .reservation_clear(exu_l1d.reservation_clear),
      .*
  );

  // Rewind busy indicator (bound by formal_ioq_rewind.sv).
  assign lsu_younger_busy =
      (load_req_valid_q && ioq_younger[load_req_idx_q])
      || (b_req_valid_q && ioq_younger[b_req_idx_q])
      || (|(ioq_atom & ioq_younger))
      || (ioq_wen[ioq_head] && ioq_younger[ioq_head])
      || (store_check_selected && ioq_younger[store_check_idx]);

  // === Sequential queue state & A-channel request pipeline ===
  always_ff @(posedge clock) begin
    ioq_full_r <= (&ioq_valid);

    // A retry blocks younger loads from the next cycle on, so it takes no request.
    if (exu_lsu.rretry) load_req_valid_q <= 1'b0;
    else if (!load_req_valid_q || exu_lsu.rready || exu_lsu.rmiss) begin
      load_req_valid_q <= dispatch_load_found || load_req_sel_valid;
      // The SQ generates later beats while this request is held.
      load_req_pmm_q <= pma_mode;
      if (!(|ioq_valid)) begin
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
        load_req_alu_q <= ioq_atom[load_req_sel_idx]
            ? (ioq_word[load_req_sel_idx] ? `RAPT_ALU_LW__ : `RAPT_ALU_LD__)
            : ((ioq_fp_valid[load_req_sel_idx]
                  && ioq_fp_op[load_req_sel_idx] == `RAPT_FP_OP_FLD)
                ? `RAPT_ALU_LD__
                : ((ioq_fp_valid[load_req_sel_idx]
                      && ioq_fp_op[load_req_sel_idx] == `RAPT_FP_OP_FLW)
                    ? `RAPT_ALU_LW__ : ioq_alu[load_req_sel_idx][4:0]));
        load_req_atomic_q <= ioq_atom[load_req_sel_idx]
            && ioq_alu[load_req_sel_idx] == `RAPT_ATO_LR__;
        load_req_release_q <= ioq_release[load_req_sel_idx];
        load_req_ordered_q <= (load_req_sel_idx == ioq_head) && ioq_at_rob_head;
        load_req_pc_q <= ioq_pc[load_req_sel_idx];
        load_req_fp64_q <= ioq_fp_valid[load_req_sel_idx]
            && ioq_fp_op[load_req_sel_idx] == `RAPT_FP_OP_FLD;
      end
    end

    if (load_req_valid_q && !(exu_lsu.rready || exu_lsu.rretry || exu_lsu.rmiss)
        && (load_req_idx_q == ioq_head) && ioq_at_rob_head)
      load_req_ordered_q <= 1'b1;

    for (int i = 0; i < IOQ_SIZE; i++) begin
      if (alloc_slot[i] >= 0) begin
        ioq_valid[i] <= 1'b1;
        ioq_pc[i] <= bank_dispatch[i%AllocationBanks].uop.pc;
        ioq_payload_lane[i] <= allocation_lane[i%AllocationBanks];
        ioq_c[i] <= bank_dispatch[i%AllocationBanks].uop.c;
        ioq_word[i] <= bank_dispatch[i%AllocationBanks].uop.execute.int_op.word;
        ioq_alu[i] <= bank_dispatch[i%AllocationBanks].uop.execute.int_op.alu;
        ioq_dest[i] <= bank_dispatch[i%AllocationBanks].dest;
        ioq_imm[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.atomic
            ? 12'b0 : bank_dispatch[i%AllocationBanks].uop.imm[11:0];
`ifdef RAPT_RV64
        ioq_store_walu[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.atomic
            ? (bank_dispatch[i%AllocationBanks].uop.execute.int_op.word
                ? `RAPT_SW_WSTRB : `RAPT_SD_WSTRB)
            : bank_dispatch[i%AllocationBanks].uop.execute.int_op.alu[4:0];
`else
        ioq_store_walu[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.atomic
            ? `RAPT_SW_WSTRB : bank_dispatch[i%AllocationBanks].uop.execute.int_op.alu[4:0];
`endif
        ioq_wen[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.store;
        ioq_mmu_en[i] <= dispatch_context.mmu_en;
        ioq_context[i] <= dispatch_context;
        ioq_mmu_second[i] <= 1'b0;
        ioq_ren[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.load;
        ioq_atom[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.atomic;
        ioq_release[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.atomic
            && bank_dispatch[i%AllocationBanks].uop.execute.memory.rl;
        ioq_acquire[i] <= bank_dispatch[i%AllocationBanks].uop.execute.memory.atomic
            && bank_dispatch[i%AllocationBanks].uop.execute.memory.aq;
        ioq_fp_valid[i] <= bank_dispatch[i%AllocationBanks].uop.execute.fp.valid;
        ioq_fp_op[i] <= bank_dispatch[i%AllocationBanks].uop.execute.fp.op;
        ioq_trap[i] <= bank_dispatch[i%AllocationBanks].uop.trap;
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
      if (exu_l1d.ready && ioq_mmu_en[ioq_head] && i == int'(ioq_head)) begin
        if (ioq_mmu_second[i]) begin
          ioq_mmu_second[i] <= 1'b0;
          ioq_mmu_en[i] <= 1'b0;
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
        ioq_wen[i] <= 1'b0;
        ioq_mmu_en[i] <= 1'b0;
        ioq_mmu_second[i] <= 1'b0;
        ioq_trap[i] <= 1'b0;
        ioq_ren[i] <= 1'b0;
        ioq_valid[i] <= 1'b0;
        ioq_rob_committed_q[i] <= 1'b0;
      end

      if (exu_lsu.rvalid && exu_lsu.rretry && i == int'(active_idx) && !ioq_retiring_mask[i]) begin
        ioq_needs_ordered[i] <= 1'b1;
      end

      if (exu_lsu.rvalid && exu_lsu.rready && i == int'(active_idx)
          && !ioq_retiring_mask[i] && !spec_kill_live[i]) begin
        ioq_rdata[i] <= exu_lsu.rdata;
        ioq_complete[i] <= 1'b1;
        ioq_load_trap[i] <= exu_lsu.trap;
        ioq_load_cause[i] <= exu_lsu.cause[5:0];
        ioq_load_skip[i] <= exu_lsu.difftest_skip;
      end
`ifdef RAPT_LSU_HUM
      if (exu_lsu.rvalid_b && exu_lsu.rready_b
          && (!load_req_valid_q || b_req_idx_q != active_idx)
          && !ioq_retiring_mask[b_req_idx_q]
          && !spec_kill_live[b_req_idx_q]
          && i == int'(b_req_idx_q)) begin
        ioq_rdata[i] <= exu_lsu.rdata_b;
        ioq_complete[i] <= 1'b1;
        ioq_load_trap[i] <= 1'b0;
        ioq_load_cause[i] <= '0;
        ioq_load_skip[i] <= 1'b0;
      end
`endif
      if (spec_replay_done[i]) begin
        ioq_complete[i] <= 1'b0;
        ioq_load_trap[i] <= 1'b0;
        ioq_load_skip[i] <= 1'b0;
      end
      if (ioq_retiring_mask[i] || ioq_cancel_mask[i]) begin
        ioq_complete[i] <= 1'b0;
        ioq_load_trap[i] <= 1'b0;
        ioq_load_skip[i] <= 1'b0;
        ioq_needs_ordered[i] <= 1'b0;
        ioq_mmu_fault[i] <= 1'b0;
      end
    end

    if (ioq_cancel_any) ioq_tail_a <= ioq_cancel_tail;
    else ioq_tail_a <= IOQLen'((int'(ioq_tail_a) + allocation_count) % IOQ_SIZE);

    if (ioq_valid_found) ioq_head <= ioq_head + IOQLen'(ioq_pop_count);
    if (reset || cmu_bcast.flush_pipe) begin
      ioq_ren <= '0;
      ioq_wen <= '0;
      ioq_mmu_en <= '0;
      ioq_mmu_second <= '0;
      ioq_valid <= '0;
      ioq_rob_committed_q <= '0;
      ioq_head <= '0;
      ioq_tail_a <= '0;
      ioq_complete <= '0;
      ioq_needs_ordered <= '0;
      ioq_load_trap <= '0;
      ioq_mmu_fault <= '0;
      ioq_load_skip <= '0;
      load_req_valid_q <= 1'b0;
      ioq_full_r <= 1'b0;
    end
  end

  assign pmu_ioq_full = (&ioq_valid) && !ioq_full_r;

  // === Top-level IOQ assertions ===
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
endmodule
/* verilator lint_on PINCONNECTEMPTY */
