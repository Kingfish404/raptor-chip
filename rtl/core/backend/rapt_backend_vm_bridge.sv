`include "rapt.svh"
`include "rapt_if.svh"

// Vector-memory and hypervisor-memory (HLV/HSV) bridge to L1D/MMU.
// One serialized vector element or hypervisor memory op owns L1D/MMU until
// its final response; preceding drain excludes scalar requests.
module rapt_backend_vm_bridge #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int MemBits = `RAPT_VLSU_MEM_BITS,
    parameter int BridgeRobBits = rapt_pkg::ROBIndexBits,
    parameter int BridgeGenerationBits = rapt_pkg::CoreConfig.rob_generation_bits,
    parameter int VectorTagBits = BridgeRobBits + BridgeGenerationBits,
    parameter int VectorIndexBits = $clog2(rapt_pkg::VectorLength) + 1
) (
    input logic clock,
    input logic reset,
    cmu_bcast_if.in cmu_bcast,
    csr_bcast_if.in csr_bcast,
    pmp_update_if.in pmp_update,
    lsu_l1d_if.master lsu_l1d,
    lsu_l1d_if.slave scalar_l1d,
    lsu_l1d_mmu_if.master exu_l1d,
    lsu_l1d_mmu_if.slave scalar_mmu,
    input logic vector_mem_valid,
    input logic vector_mem_write,
    input logic vector_mem_probe,
    input logic vector_mem_pair_more,
    input logic [XLEN-1:0] vector_mem_addr,
    input logic [$clog2(MemBits/16)-1:0] vector_mem_size,
    input logic [MemBits-1:0] vector_mem_wdata,
    input logic [VectorTagBits-1:0] vector_mem_tag,
    input logic [VectorIndexBits-1:0] vector_mem_index,
    input logic [2:0] vector_mem_field,
    input logic vector_mem_rsp_ready,
    input logic vector_response_valid,
    /* verilator lint_off UNUSEDSIGNAL */
    input rapt_pkg::issue_packet_t hmem_issue,
    input logic bridge_head_valid,
    input logic vector_irq_wait,
    input logic [BridgeRobBits+BridgeGenerationBits-1:0] head_tag,
    input logic sq_empty,
    input logic writeback_done,
    input logic hmem_completion_accepted,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic hmem_issue_ready,
    output logic hmem_drain_request,
    output logic hmem_response_valid,
    output rapt_pkg::completion_t hmem_completion,
    output logic vm_active_o,
    output logic vm_posted_o,
    output logic vm_bridge_idle_o,
    output logic [2:0] vm_state_o,
    output logic [XLEN-1:2] vm_gpaddr_o,
    output logic vm_gptw_o,
    output logic vector_mem_ready,
    output logic vector_mem_rsp_valid,
    output logic [VectorTagBits-1:0] vector_mem_rsp_tag,
    output logic [VectorIndexBits-1:0] vector_mem_rsp_index,
    output logic [2:0] vector_mem_rsp_field,
    output logic vector_mem_rsp_probe,
    output logic [MemBits-1:0] vector_mem_rdata,
    output logic vector_mem_retry,
    output logic vector_mem_fault,
    output logic vector_mem_nonidempotent,
    output logic [XLEN-1:0] vector_mem_cause,
    output logic [XLEN-1:0] vector_mem_tval
);
  typedef enum logic [2:0] {
    VM_IDLE,
    VM_CHECK,
    VM_TRANSLATE,
    VM_LOAD_CHECK,
    VM_LOAD,
    VM_LOAD_PF,
    VM_STORE,
    VM_RESPONSE
  } vector_mem_state_t;

  vector_mem_state_t vm_state;
  logic vm_bridge_idle;
  logic vm_write, vm_probe, vm_fault, vm_skip, vm_nonidempotent, vm_hmem_q;
  logic [XLEN-1:0] vm_addr, vm_paddr, vm_cause, vm_tval;
  logic [1:0] vm_size, vm_pbmt;
  logic [63:0] vm_wdata, vm_rdata;
  logic hmem_req_valid, hmem_wait_ack, hmem_write;
  /* verilator lint_off UNUSEDSIGNAL */
  logic hmem_exec;
  logic [1:0] hmem_pmm_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [1:0] hmem_size;
  logic [XLEN-1:0] hmem_op1, hmem_op2;
`ifdef RAPT_H_EXTENSION
  logic vm_guest_q, vm_exec_q, vm_gptw_q;
  logic [XLEN-1:2] vm_gpaddr_q;
  assign vm_gpaddr_o = vm_gpaddr_q;
  assign vm_gptw_o   = vm_gptw_q;
  rapt_backend_hmem #(
      .XLEN(XLEN),
      .BridgeRobBits(BridgeRobBits),
      .BridgeGenerationBits(BridgeGenerationBits)
  ) u_hmem (
      .clock(clock),
      .reset(reset),
      .flush_pipe(cmu_bcast.flush_pipe),
      .csr_bcast(csr_bcast),
      .hmem_issue(hmem_issue),
      .bridge_head_valid(bridge_head_valid && !vector_irq_wait),
      .head_tag(head_tag),
      .sq_empty(sq_empty),
      .writeback_done(writeback_done),
      .vm_idle(vm_state == VM_IDLE),
      .vm_response_hmem(vm_state == VM_RESPONSE && vm_hmem_q),
      .vm_fault(vm_fault),
      .vm_skip(vm_skip),
      .vm_cause(vm_cause[5:0]),
      .vm_tval(vm_tval),
      .vm_rdata(vm_rdata),
      .vm_gpaddr(vm_gpaddr_q),
      .vm_gptw(vm_gptw_q),
      .completion_accepted(hmem_completion_accepted),
      .hmem_issue_ready(hmem_issue_ready),
      .hmem_drain_request(hmem_drain_request),
      .hmem_req_valid(hmem_req_valid),
      .hmem_response_valid(hmem_response_valid),
      .hmem_wait_ack(hmem_wait_ack),
      .hmem_write(hmem_write),
      .hmem_size(hmem_size),
      .hmem_op1(hmem_op1),
      .hmem_op2(hmem_op2),
      .hmem_exec(hmem_exec),
      .hmem_pmm_eff(hmem_pmm_eff),
      .hmem_completion(hmem_completion)
  );
`else
  assign vm_gpaddr_o         = '0;
  assign vm_gptw_o           = 1'b0;
  assign hmem_issue_ready    = 1'b1;
  assign hmem_drain_request  = 1'b0;
  assign hmem_req_valid      = 1'b0;
  assign hmem_response_valid = 1'b0;
  assign hmem_wait_ack       = 1'b1;
  assign hmem_write          = 1'b0;
  assign hmem_size           = 2'b00;
  assign hmem_op1            = '0;
  assign hmem_op2            = '0;
  assign hmem_exec           = 1'b0;
  assign hmem_pmm_eff        = 2'b00;
  assign hmem_completion     = '0;
`endif

  logic [7:0] vm_context_version;
  logic [3:0] vm_size_m1, vm_access_size_m1, vm_bare_fault_offset;
  logic [4:0] vm_store_alu, vm_load_alu;
  logic [7:0] vm_strobe;
  logic vm_bare_fault, vm_active, vm_wide_split, vm_high_word;
  logic vm_unaligned, vm_idle_unaligned, vm_preflight, vm_last_byte;
  logic [2:0] vm_byte;
  logic [1:0] vm_idle_size;
  logic [2:0] vm_idle_size_m1;
  logic [XLEN-1:0] vm_idle_raw_addr, vm_idle_addr;
  logic [XLEN-1:0] vm_byte_addr, vm_access_addr, vm_beat_addr, vm_piece_tval;
  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] vm_load_data, vm_store_data;
  /* verilator lint_on UNUSEDSIGNAL */
  wire vm_req_valid = hmem_req_valid || vector_mem_valid;
  assign vm_idle_raw_addr = hmem_req_valid ? hmem_op1 : vector_mem_addr;
  // A pair first uses the ordinary side-effect-free 8B page probe. Only a
  // positive host PMEM page entry can authorize both halves. A 16B-aligned
  // address never straddles the uniform PMP, PMA or translation page.
  wire vm_idle_pair = MemBits == 128 && !hmem_req_valid && 3'(vector_mem_size) == 3'd4;
  logic vm_pair_q, vm_retry_q, vm_pair_more_q, vm_ahead_q;
  logic vm_issue_next;
  logic [127:0] vm_pair_data_q;
  logic [63:0] vm_rdata_hi_q;
  assign vm_idle_size = hmem_req_valid ? hmem_size : vm_idle_pair ? 2'd3 : vector_mem_size[1:0];
  assign vm_idle_size_m1 = (3'(1) << vm_idle_size) - 1'b1;
  assign vm_idle_unaligned = (hmem_req_valid || rapt_pkg::VectorMisaligned)
      && (vm_idle_addr[2:0] & vm_idle_size_m1) != 0;
  assign vm_wide_split = !vm_unaligned && XLEN == 32 && vm_size == 3;
  assign vm_last_byte = vm_byte == vm_size_m1[2:0];
  assign vm_access_size_m1 = vm_unaligned ? 4'd0 : vm_size_m1;
  assign vm_byte_addr = vm_addr + XLEN'(vm_byte);
  assign vm_beat_addr = vm_access_addr + XLEN'(vm_wide_split && vm_high_word ? 4 : 0);
  assign vm_piece_tval = !vm_hmem_q ? vm_access_addr
      : (vm_access_addr[XLEN-1:12] == vm_addr[XLEN-1:12]
          ? vm_addr : {vm_access_addr[XLEN-1:12], 12'b0});
  assign vm_load_data = 64'(lsu_l1d.rdata >> (8 * vm_beat_addr[$clog2(XLEN/8)-1:0]));
  assign vm_store_data = vm_wdata >> (vm_unaligned ? (8 * vm_byte)
      : (vm_wide_split && vm_high_word ? 32 : 0));

  rapt_pkg::mem_context_t vm_context;
  pmp_state_if #(.XLEN(XLEN)) vector_pmp ();

  rapt_pmp_state vector_pmp_state (
      .clock(clock),
      .reset(reset),
      .update(pmp_update),
      .state(vector_pmp)
  );
  rapt_ioq_store_check #(
      .XLEN(XLEN)
  ) vector_store_check (
      .store_context(vm_context),
      .pmp_state(vector_pmp),
      .store_addr(vm_access_addr),
      .store_size_m1(vm_access_size_m1),
      .store_valid(vm_state == VM_CHECK && vm_write),
      .store_mmu(1'b0),
      .cmo_mgmt(1'b0),
      .store_bare_fault_offset(vm_bare_fault_offset),
      .store_bare_pmp_trap(vm_bare_fault)
  );

  assign vm_size_m1 = (4'(1) << vm_size) - 1'b1;
  always_comb begin
    case (vm_unaligned ? 2'd0 : vm_size)
      0: begin
        vm_store_alu = `RAPT_SB_WSTRB;
        vm_load_alu  = `RAPT_ALU_LBU_;
        vm_strobe    = 8'h01;
      end
      1: begin
        vm_store_alu = `RAPT_SH_WSTRB;
        vm_load_alu  = `RAPT_ALU_LHU_;
        vm_strobe    = 8'h03;
      end
      2: begin
        vm_store_alu = `RAPT_SW_WSTRB;
        vm_load_alu  = XLEN == 64 ? `RAPT_ALU_LWU_ : `RAPT_ALU_LW__;
        vm_strobe    = 8'h0f;
      end
      default: begin
        vm_store_alu = `RAPT_SD_WSTRB;
        vm_load_alu  = `RAPT_ALU_LD__;
        vm_strobe    = 8'hff;
      end
    endcase
  end

`ifdef RAPT_SSNPM
  localparam bit VectorPointerMasking = XLEN == 64;
`elsif RAPT_SMNPM
  localparam bit VectorPointerMasking = XLEN == 64;
`else
  localparam bit VectorPointerMasking = 1'b0;
`endif
  if (VectorPointerMasking) begin : g_vm_pmm
    logic [1:0] vm_pmm_live, vm_pmm_q;
    logic vm_pmm_sext_live, vm_pmm_sext_q;
`ifdef RAPT_H_EXTENSION
    assign vm_pmm_live = hmem_req_valid ? hmem_pmm_eff : csr_bcast.data_pmm;
    assign vm_pmm_sext_live = hmem_req_valid ? csr_bcast.vsatp_en : csr_bcast.data_pmm_sext;
`else
    assign vm_pmm_live = csr_bcast.data_pmm;
    assign vm_pmm_sext_live = csr_bcast.data_pmm_sext;
`endif
    assign vm_idle_addr = XLEN'(rapt_pkg::mask_pointer(
        64'(vm_idle_raw_addr), vm_pmm_live, vm_pmm_sext_live
    ));
    // HMEM drops req_valid after acceptance. Keep its effective PMM (zero
    // for HLVX) through both preflight and the actual byte transfers.
    always_ff @(posedge clock) begin
      if (vm_state == VM_IDLE && vm_req_valid) begin
        vm_pmm_q <= vm_pmm_live;
        vm_pmm_sext_q <= vm_pmm_sext_live;
      end
    end
    assign vm_access_addr = vm_unaligned ? XLEN'(rapt_pkg::mask_pointer(
        64'(vm_byte_addr), vm_pmm_q, vm_pmm_sext_q
    )) : vm_addr;
  end else begin : g_no_vm_pmm
    assign vm_idle_addr = vm_idle_raw_addr;
    assign vm_access_addr = vm_unaligned ? vm_byte_addr : vm_addr;
  end

  logic vm_page_hit, vm_read_physical_q;
  logic vm_posted_q, vm_store_q_valid;
  logic [63:0] vm_posted_wdata_q, vm_store_q_wdata;
  logic [XLEN-1:0] vm_store_q_paddr;
  logic vm_b_pending_q, vm_b_arm_q, vm_pf_buf_valid_q;
  logic [XLEN-1:0] vm_b_paddr_q, vm_b_arm_paddr_q, vm_pf_buf_paddr_q;
  logic [63:0] vm_pf_buf_data_q;
  logic [VectorTagBits-1:0] vm_tag_q, vm_pf_buf_tag_q;
  logic vm_posted_store_ready, vm_pf_buf_hit, vm_b_hit, vm_pf_a_hit, vm_load_pf_hit;
  logic vm_b_valid;
  logic [XLEN-1:0] vm_b_addr;
  assign vm_wdata = vm_hmem_q ? 64'(hmem_op2) : vm_pair_q ? vm_pair_data_q[63:0]
      : vm_posted_q ? vm_posted_wdata_q : vector_mem_wdata[63:0];
  // Complete successful aligned vector beats on L1D acknowledgement. The
  // ordinary response registers still absorb backpressure and every fault.
  assign vm_bridge_idle = vm_state == VM_IDLE && !vm_b_pending_q;
  wire vm_cached_probe = vm_state == VM_IDLE && !vm_b_pending_q && !hmem_req_valid
      && vector_mem_valid && vector_mem_probe && vm_page_hit;
  // Reserve the port from the registered descriptor. A context change can
  // cancel the lookahead read, but must never steer the scalar/store muxes.
  wire vm_next_slot = MemBits == 128 && vm_state == VM_RESPONSE && !vm_ahead_q
      && vm_pair_q && vm_pair_more_q && !vm_retry_q && !vm_fault && !vm_nonidempotent;
  assign vm_active = (vm_state != VM_IDLE && vm_state != VM_RESPONSE)
      || vm_b_pending_q || vm_next_slot;
  wire vm_load_return = vm_state == VM_LOAD && lsu_l1d.rready && !lsu_l1d.trap;
  wire vm_store_return = vm_state == VM_STORE && !vm_posted_q && lsu_l1d.wready && !lsu_l1d.werr;
  // Register pair read data and retries so tag/bank selects never drive
  // the VRF write port or its scoreboard directly.
  wire vm_direct_return = !(vm_pair_q && !vm_write) && !vm_hmem_q && !vm_unaligned && !vm_wide_split
      && (vm_load_return || vm_store_return);

  assign vm_active_o      = vm_active;
  assign vm_posted_o      = vm_posted_q;
  assign vm_bridge_idle_o = vm_bridge_idle;
  assign vm_state_o       = vm_state;

  assign vector_mem_ready = !hmem_req_valid
      && ((vm_state == VM_IDLE && !vm_b_pending_q) || vm_posted_store_ready
          || vm_load_pf_hit || vm_ahead_q);
  assign vector_mem_rsp_valid = (vm_state == VM_RESPONSE && !vm_hmem_q && !vm_ahead_q)
      || vm_direct_return || vm_cached_probe || vm_posted_store_ready || vm_load_pf_hit;
  assign vector_mem_rsp_tag = vector_mem_tag;
  assign vector_mem_rsp_index = vector_mem_index;
  assign vector_mem_rsp_field = vector_mem_field;
  assign vector_mem_rsp_probe = vm_cached_probe
      || (!vm_posted_store_ready && !vm_load_pf_hit && vm_probe);
  wire [63:0] vm_result_lo = vm_pf_buf_hit ? vm_pf_buf_data_q
      : vm_b_hit ? 64'(lsu_l1d.rdata_b)
      : ((vm_direct_return && vm_load_return) || vm_pf_a_hit) ? vm_load_data : vm_rdata;
  assign vector_mem_rdata = MemBits'({vm_rdata_hi_q, vm_result_lo});
  assign vector_mem_retry = vm_state == VM_RESPONSE && vm_retry_q;
  assign vector_mem_fault = !vm_cached_probe && !vm_posted_store_ready && !vm_load_pf_hit
      && vm_fault;
  assign vector_mem_nonidempotent = !vm_cached_probe && !vm_posted_store_ready && !vm_load_pf_hit
      && (vm_direct_return && vm_load_return ? lsu_l1d.rnonidempotent : vm_nonidempotent);
  assign vector_mem_cause = vm_cause;
  assign vector_mem_tval = vm_tval;

  logic vm_store_checked, vm_store_failed, vm_store_device, vm_store_split_device;
  logic vm_hmem_nc_misaligned_load, vm_hmem_nc_misaligned_store;
  logic [XLEN-1:0] vm_checked_pa, vm_store_cause;
  logic [1:0] vm_checked_pbmt;
`ifdef RAPT_H_EXTENSION
  assign vm_hmem_nc_misaligned_load = vm_hmem_q && vm_unaligned && lsu_l1d.rpbmt == 2'b01;
`else
  assign vm_hmem_nc_misaligned_load = 1'b0;
`endif
  assign vm_hmem_nc_misaligned_store = vm_hmem_q && vm_unaligned && vm_checked_pbmt == 2'b01;
  assign vm_store_checked = (vm_state == VM_CHECK && vm_write && !vm_context.mmu_en)
      || (vm_state == VM_TRANSLATE && vm_write && exu_l1d.ready);
  assign vm_checked_pa = vm_context.mmu_en ? exu_l1d.paddr
      : rapt_pkg::canonical_paddr(vm_access_addr);
  assign vm_checked_pbmt = vm_context.mmu_en ? exu_l1d.pbmt : '0;
  assign vm_store_device = rapt_pkg::addr_device(vm_checked_pa) || vm_checked_pbmt == 2'b10;
  assign vm_store_split_device = vm_store_device && (vm_unaligned || (vm_wide_split && !vm_probe));
  assign vm_store_failed = vm_context.mmu_en ? exu_l1d.trap
      || !rapt_pkg::addr_data_span_capable(vm_checked_pa, vm_access_size_m1, 1'b1)
      || !rapt_pkg::addr_device_width_capable(vm_checked_pa, vm_access_size_m1)
      : vm_bare_fault;
  assign vm_store_cause = vm_context.mmu_en && exu_l1d.trap ? XLEN'(exu_l1d.cause)
      : XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT);

  wire vm_guest_pbmte = (csr_bcast.hgatp_en && csr_bcast.menvcfg_pbmte)
      || (csr_bcast.vsatp_en && csr_bcast.henvcfg_pbmte);
  wire [1:0] vm_host_eff_priv = (csr_bcast.priv == `RAPT_PRIV_M && csr_bcast.mprv)
      ? csr_bcast.mpp : csr_bcast.priv;
  rapt_pkg::mem_context_t vm_next_context;
  always_comb begin
    if (hmem_req_valid) begin
      vm_next_context = '{
          mmu_en: csr_bcast.vsatp_en || csr_bcast.hgatp_en,
          eff_priv: csr_bcast.hstatus_spvp ? `RAPT_PRIV_S : `RAPT_PRIV_U,
          sum: csr_bcast.vs_sum,
          mxr: csr_bcast.mxr || csr_bcast.vs_mxr,
          pbmte: vm_guest_pbmte,
          asid: csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0,
          version: vm_context_version
      };
    end else if (csr_bcast.eff_data_guest) begin
      vm_next_context = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv: vm_host_eff_priv,
          sum: csr_bcast.vs_sum,
          mxr: csr_bcast.mxr || csr_bcast.vs_mxr,
          pbmte: vm_guest_pbmte,
          asid: csr_bcast.vsatp_en ? csr_bcast.vsatp_asid : 9'd0,
          version: vm_context_version
      };
    end else begin
      vm_next_context = '{
          mmu_en: csr_bcast.dmmu_en,
          eff_priv: vm_host_eff_priv,
          sum: csr_bcast.sum,
          mxr: csr_bcast.mxr,
          pbmte: csr_bcast.menvcfg_pbmte,
          asid: csr_bcast.satp_asid,
          version: vm_context_version
      };
    end
  end

  // Only host mappings to ordinary PMEM qualify. An aligned 4 KiB PMP grain
  // has uniform permissions throughout a page. Finer-grain configurations
  // always perform the original beat check, including overlapping NA4 entries.
  typedef struct packed {
    rapt_pkg::mem_context_t context_key;
    logic [`RAPT_CSR_SATP_PPN_W-1:0] root;
    logic sv48;
    logic [1:0] priv;
    logic [1:0] pmm;
    logic pmm_sext;
  } vm_page_context_t;
  vm_page_context_t vm_page_context, vm_page_context_q;
  assign vm_page_context = {
    vm_next_context,
    csr_bcast.satp_ppn,
    csr_bcast.satp_sv48,
    csr_bcast.priv,
    csr_bcast.data_pmm,
    csr_bcast.data_pmm_sext
  };
  localparam bit VmPageCache = XLEN == 64 && `RAPT_PMP_GRANULARITY_LOG2 >= 12;
  logic vm_rpage_valid_q, vm_wpage_valid_q, vm_fill_allowed_q;
  logic [XLEN-1:12] vm_rvpn_q, vm_rppn_q, vm_wvpn_q, vm_wppn_q;
  wire vm_page_clear = cmu_bcast.flush_pipe || cmu_bcast.mem_context_invalidate
      || cmu_bcast.sfence_valid || pmp_update.addr_we || (|pmp_update.cfg_we)
      || csr_bcast.eff_data_guest || hmem_req_valid;
  // A translated 64-bit aligned vector load can obtain a candidate PPN on the
  // translation port using its non-writing CMO lookup. Valid host PTEs with W
  // also have R. L1D must still check *read* PMP/PMA on that PA before it can
  // enter the cache. On denial or a special mapping the virtual load owns the verdict.
  wire vm_translate_read = VmPageCache && !vm_page_clear && vm_next_context.mmu_en
      && !hmem_req_valid && !vector_mem_write && vm_idle_size == 3 && vm_idle_addr[2:0] == 0;
  wire vm_page_load = vm_load_return && (!vm_context.mmu_en || vm_read_physical_q)
      && !lsu_l1d.rnonidempotent;
  wire vm_page_store = vm_store_checked && !vm_store_failed && !vm_store_device
      && vm_checked_pbmt == 0;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [XLEN-1:0] vm_fill_pa = vm_write ? vm_checked_pa
      : vm_read_physical_q ? vm_paddr : rapt_pkg::canonical_paddr(vm_addr);
  /* verilator lint_on UNUSEDSIGNAL */
  wire vm_page_fill = vm_fill_allowed_q && VmPageCache
      && !vm_hmem_q && vm_size == 3 && vm_addr[2:0] == 0
      && vm_page_context_q == vm_page_context && (vm_page_load || vm_page_store)
      && rapt_pkg::addr_in_pmem({vm_fill_pa[XLEN-1:12], 12'h000})
      && rapt_pkg::addr_in_pmem({vm_fill_pa[XLEN-1:12], 12'hfff});
  wire vm_rpage_hit = vm_rpage_valid_q && vm_rvpn_q == vm_idle_addr[XLEN-1:12];
  wire vm_wpage_hit = vm_wpage_valid_q && vm_wvpn_q == vm_idle_addr[XLEN-1:12];
  assign vm_page_hit = !vm_page_clear && vm_page_context_q == vm_page_context
      && (vector_mem_write ? vm_wpage_hit : vm_rpage_hit)
      && vm_idle_size == 3 && vm_idle_addr[2:0] == 0;
  wire [XLEN-1:12] vm_hit_ppn = vector_mem_write ? vm_wppn_q : vm_rppn_q;

  always_ff @(posedge clock) begin
    if (vm_state == VM_IDLE && vm_req_valid && !vm_page_hit) vm_page_context_q <= vm_page_context;
    if (reset || vm_page_clear || (vm_state != VM_IDLE && vm_page_context_q != vm_page_context))
      vm_fill_allowed_q <= 0;
    else if (vm_state == VM_IDLE && vm_req_valid) vm_fill_allowed_q <= 1;
    if (reset || vm_page_clear) begin
      vm_rpage_valid_q <= 1'b0;
      vm_wpage_valid_q <= 1'b0;
    end else if (vm_page_fill) begin
      if (vm_write) begin
        vm_wpage_valid_q <= 1'b1;
        vm_wvpn_q <= vm_addr[XLEN-1:12];
        vm_wppn_q <= vm_fill_pa[XLEN-1:12];
      end else begin
        vm_rpage_valid_q <= 1'b1;
        vm_rvpn_q <= vm_addr[XLEN-1:12];
        vm_rppn_q <= vm_fill_pa[XLEN-1:12];
      end
    end else if (vm_page_context_q != vm_page_context) begin
      vm_rpage_valid_q <= 1'b0;
      vm_wpage_valid_q <= 1'b0;
    end
  end

  localparam bit VmPostedStoreEnable = VmPageCache && rapt_pkg::L2LinkConfig.cache
      && (`RAPT_L1D_WRITEBACK != 0);
`ifdef RAPT_LSU_HUM
  localparam bit VmLoadPrefetchB = VmPageCache;
`else
  localparam bit VmLoadPrefetchB = 1'b0;
`endif
  wire [XLEN-1:0] vm_idle_paddr = {vm_hit_ppn, vm_idle_addr[11:0]};
  wire vm_posted_store_eligible = !vm_idle_pair && VmPostedStoreEnable && !hmem_req_valid
      && vector_mem_valid && vector_mem_write && !vector_mem_probe && vm_page_hit;
  assign vm_posted_store_ready = vm_posted_store_eligible && !vm_b_pending_q
      && (vm_state == VM_IDLE || (vm_state == VM_STORE && vm_posted_q && !vm_store_q_valid));
  wire vm_load_fast_req = !vm_idle_pair && VmPageCache && !hmem_req_valid
      && (vm_state == VM_IDLE || vm_state == VM_LOAD_PF)
      && vector_mem_valid && !vector_mem_write && !vector_mem_probe && vm_page_hit;
  assign vm_pf_buf_hit = vm_load_fast_req && vm_pf_buf_valid_q
      && !vector_response_valid && vm_pf_buf_paddr_q == vm_idle_paddr
      && vm_pf_buf_tag_q == vector_mem_tag;
  assign vm_b_hit = VmLoadPrefetchB && vm_load_fast_req && !vm_pf_buf_hit
      && !vector_response_valid && vm_b_pending_q && lsu_l1d.rready_b
      && vm_b_paddr_q == vm_idle_paddr && vm_tag_q == vector_mem_tag;
  assign vm_pf_a_hit = vm_load_fast_req && !vm_pf_buf_hit && !vm_b_hit
      && !vector_response_valid && vm_state == VM_LOAD_PF && lsu_l1d.rready
      && !lsu_l1d.trap && !lsu_l1d.rnonidempotent
      && vm_paddr == vm_idle_paddr && vm_tag_q == vector_mem_tag;
  assign vm_load_pf_hit = vm_pf_buf_hit || vm_b_hit || vm_pf_a_hit;
  wire vm_load_page_valid = VmPageCache && vm_rpage_valid_q
      && !vm_page_clear && vm_page_context_q == vm_page_context;
  // The VLSU promises an adjacent row in the same instruction. Launch its
  // synchronous SRAM read while returning the previous registered row.
  // vm_ahead_q holds ownership until the promised descriptor handshakes,
  // even if the VRF stalls long enough for its response to arrive first.
  assign vm_issue_next = vm_next_slot && vm_load_page_valid && vector_mem_rsp_ready;
  wire [11:0] vm_next_offset = {vm_paddr[11:4] + 8'd1, 4'd0};
  wire [XLEN-1:0] vm_pair_next_pa = {vm_paddr[XLEN-1:12], vm_next_offset};
  wire vm_load_stream_ok = !vm_pair_q && vm_load_page_valid && !vm_hmem_q && !vm_write && !vm_probe
      && !vm_unaligned && !vm_wide_split && vm_size == 2'd3 && vm_read_physical_q;
  assign vm_b_valid = vm_b_pending_q || vm_b_arm_q;
  assign vm_b_addr = vm_b_pending_q ? vm_b_paddr_q : vm_b_arm_paddr_q;
  // Keep prefetched read data scoped to a single vector load instruction.
  // Clear on instruction completion, scalar writes/MMU ops, or context changes.
  wire vm_pf_buf_invalidate = vm_page_clear || !vm_load_page_valid
      || (vector_mem_valid && vector_mem_write) || hmem_req_valid
      || vector_response_valid
      || (!vm_active && (scalar_l1d.wvalid || scalar_mmu.valid));

  always_ff @(posedge clock) begin
    if (reset) vm_context_version <= '0;
    else if (cmu_bcast.mem_context_invalidate) vm_context_version <= vm_context_version + 1'b1;
  end

  always_ff @(posedge clock) begin
    if (reset) begin
      vm_state <= VM_IDLE;
      vm_context <= '0;
      vm_hmem_q <= 1'b0;
      vm_write <= 1'b0;
      vm_probe <= 1'b0;
      vm_size <= '0;
      vm_addr <= '0;
      vm_unaligned <= 1'b0;
      vm_fault <= 1'b0;
      vm_skip <= 1'b0;
      vm_nonidempotent <= 1'b0;
      vm_cause <= '0;
      vm_tval <= '0;
      vm_rdata <= '0;
      vm_paddr <= '0;
      vm_pbmt <= '0;
      vm_high_word <= 1'b0;
      vm_byte <= '0;
      vm_preflight <= 1'b0;
      vm_read_physical_q <= 0;
      vm_pair_q <= 1'b0;
      vm_pair_more_q <= 1'b0;
      vm_ahead_q <= 1'b0;
      vm_retry_q <= 1'b0;
      vm_posted_q <= 1'b0;
      vm_posted_wdata_q <= '0;
      vm_store_q_valid <= 1'b0;
      vm_store_q_paddr <= '0;
      vm_store_q_wdata <= '0;
      vm_b_pending_q <= 1'b0;
      vm_b_arm_q <= 1'b0;
      vm_b_paddr_q <= '0;
      vm_b_arm_paddr_q <= '0;
      vm_pf_buf_valid_q <= 1'b0;
      vm_pf_buf_paddr_q <= '0;
      vm_pf_buf_data_q <= '0;
      vm_tag_q <= '0;
      vm_pf_buf_tag_q <= '0;
`ifdef RAPT_H_EXTENSION
      vm_guest_q <= 1'b0;
      vm_exec_q <= 1'b0;
      vm_gpaddr_q <= '0;
      vm_gptw_q <= 1'b0;
`endif
    end else if (cmu_bcast.flush_pipe && (vm_hmem_q || vm_state == VM_LOAD_PF)) begin
      vm_state <= VM_IDLE;
      vm_hmem_q <= 1'b0;
      vm_b_pending_q <= 1'b0;
      vm_b_arm_q <= 1'b0;
      vm_pf_buf_valid_q <= 1'b0;
    end else begin
      if (vm_state == VM_IDLE) begin
        vm_pair_q <= 1'b0;
        vm_retry_q <= 1'b0;
      end
      if (vector_mem_valid && vector_mem_ready) begin
        vm_tag_q <= vector_mem_tag;
        vm_pair_more_q <= vm_idle_pair && vector_mem_pair_more && !vector_mem_probe
            && !vector_mem_write && !(&vm_idle_addr[11:4]);
        vm_ahead_q <= 1'b0;
      end
      if (vm_pf_buf_invalidate) vm_pf_buf_valid_q <= 1'b0;
      if (vm_page_clear || !vm_load_page_valid || vector_response_valid) vm_b_arm_q <= 1'b0;
      if (vm_b_pending_q) begin
        vm_b_pending_q <= 1'b0;
        if (lsu_l1d.rready_b && !vm_b_hit && !vm_pf_buf_invalidate) begin
          vm_pf_buf_valid_q <= 1'b1;
          vm_pf_buf_paddr_q <= vm_b_paddr_q;
          vm_pf_buf_data_q <= 64'(lsu_l1d.rdata_b);
          vm_pf_buf_tag_q <= vm_tag_q;
        end
      end
      case (vm_state)
        VM_IDLE:
        if (vm_posted_store_ready && vector_mem_rsp_ready) begin
          vm_posted_q <= 1'b1;
          vm_posted_wdata_q <= vector_mem_wdata[63:0];
          vm_read_physical_q <= 1'b0;
          vm_context <= vm_next_context;
          vm_hmem_q <= 1'b0;
          vm_write <= 1'b1;
          vm_probe <= 1'b0;
          vm_size <= 2'd3;
          vm_addr <= vm_idle_addr;
          vm_unaligned <= 1'b0;
          vm_fault <= 1'b0;
          vm_skip <= 1'b0;
          vm_high_word <= 1'b0;
          vm_byte <= '0;
          vm_preflight <= 1'b0;
          vm_nonidempotent <= 1'b0;
          vm_paddr <= vm_idle_paddr;
          vm_pbmt <= '0;
          vm_b_arm_q <= 1'b0;
          vm_pf_buf_valid_q <= 1'b0;
          vm_state <= VM_STORE;
        end else if (vm_load_pf_hit && vector_mem_rsp_ready) begin
          if (vm_pf_buf_hit) begin
            if (!(vm_b_pending_q && lsu_l1d.rready_b && !vm_pf_buf_invalidate
                  && !vector_response_valid))
              vm_pf_buf_valid_q <= 1'b0;
            if (!vm_b_pending_q && vm_idle_paddr[5:3] != 3'b111 && !vector_response_valid) begin
              vm_paddr <= {vm_idle_paddr[XLEN-1:6], vm_idle_paddr[5:3] + 3'd1, 3'b000};
              vm_b_arm_q <= VmLoadPrefetchB && (vm_idle_paddr[5:3] < 3'd6);
              vm_b_arm_paddr_q <= {vm_idle_paddr[XLEN-1:6], vm_idle_paddr[5:3] + 3'd2, 3'b000};
              vm_read_physical_q <= 1'b1;
              vm_write <= 1'b0;
              vm_probe <= 1'b0;
              vm_size <= 2'd3;
              vm_unaligned <= 1'b0;
              vm_hmem_q <= 1'b0;
              vm_state <= VM_LOAD_PF;
            end
          end else if (vm_b_hit && vm_b_paddr_q[5:3] != 3'b111 && !vector_response_valid) begin
            vm_paddr <= {vm_b_paddr_q[XLEN-1:6], vm_b_paddr_q[5:3] + 3'd1, 3'b000};
            vm_b_arm_q <= VmLoadPrefetchB && (vm_b_paddr_q[5:3] < 3'd6);
            vm_b_arm_paddr_q <= {vm_b_paddr_q[XLEN-1:6], vm_b_paddr_q[5:3] + 3'd2, 3'b000};
            vm_read_physical_q <= 1'b1;
            vm_write <= 1'b0;
            vm_probe <= 1'b0;
            vm_size <= 2'd3;
            vm_unaligned <= 1'b0;
            vm_hmem_q <= 1'b0;
            vm_state <= VM_LOAD_PF;
          end
        end else if (vm_req_valid && !vm_b_pending_q
                     && !(vm_cached_probe && vector_mem_rsp_ready)) begin
          vm_posted_q <= 1'b0;
          vm_b_arm_q <= 1'b0;
          vm_pf_buf_valid_q <= 1'b0;
          vm_read_physical_q <= vm_page_hit && !vector_mem_write;
          vm_context <= vm_next_context;
          vm_hmem_q <= hmem_req_valid;
          vm_write <= hmem_req_valid ? hmem_write : vector_mem_write;
          vm_probe <= !hmem_req_valid && vector_mem_probe;
          vm_size <= vm_idle_size;
          vm_addr <= vm_idle_addr;
          vm_unaligned <= vm_idle_unaligned;
`ifdef RAPT_H_EXTENSION
          vm_guest_q <= hmem_req_valid || csr_bcast.eff_data_guest;
          vm_exec_q <= hmem_req_valid && hmem_exec;
          vm_gpaddr_q <= '0;
          vm_gptw_q <= 1'b0;
`endif
          vm_fault <= 1'b0;
          vm_skip <= 1'b0;
          vm_high_word <= 1'b0;
          vm_byte <= '0;
          vm_preflight <= vm_idle_unaligned;
          vm_cause <= (hmem_req_valid ? hmem_write : vector_mem_write)
              ? XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT) : XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT);
          vm_tval <= vm_idle_addr;
          vm_nonidempotent <= 1'b0;
          vm_rdata <= '0;
          vm_pair_q <= vm_idle_pair && !vector_mem_probe;
          if (vm_idle_pair && vector_mem_write) vm_pair_data_q <= 128'(vector_mem_wdata);
          if (vm_idle_pair && !vector_mem_probe && (!vm_page_hit || vm_idle_addr[3:0] != 0)) begin
            vm_retry_q <= 1'b1;
            vm_state <= VM_RESPONSE;
          end else if (vm_page_hit) begin
            vm_paddr <= vm_idle_paddr;
            vm_pbmt <= '0;
            vm_b_arm_q <= !vm_idle_pair && VmLoadPrefetchB && !hmem_req_valid && !vector_mem_write
                && !vector_mem_probe && !vm_idle_unaligned && vm_idle_size == 2'd3
                && vm_idle_paddr[5:3] != 3'b111 && !vector_response_valid;
            vm_b_arm_paddr_q <= {vm_idle_paddr[XLEN-1:6], vm_idle_paddr[5:3] + 3'd1, 3'b000};
            vm_state <= vector_mem_probe ? VM_RESPONSE : vector_mem_write ? VM_STORE : VM_LOAD;
          end else if (!hmem_req_valid && !vm_idle_unaligned) begin
            if (!vector_mem_write && vm_translate_read) vm_state <= VM_TRANSLATE;
            else if (!vector_mem_write)
              vm_state <= XLEN == 32 && vm_idle_size == 3 ? VM_LOAD_CHECK : VM_LOAD;
            else vm_state <= vm_next_context.mmu_en ? VM_TRANSLATE : VM_CHECK;
          end else vm_state <= VM_CHECK;
        end
        VM_CHECK: begin
          if (!vm_write) vm_state <= vm_wide_split || vm_unaligned ? VM_LOAD_CHECK : VM_LOAD;
          else if (vm_context.mmu_en) vm_state <= VM_TRANSLATE;
        end
        VM_TRANSLATE:
        if (!vm_write && exu_l1d.ready) begin
          vm_read_physical_q <= !exu_l1d.trap && exu_l1d.pbmt == 0
              && rapt_pkg::addr_in_pmem(exu_l1d.paddr);
          vm_paddr <= exu_l1d.paddr;
          vm_state <= VM_LOAD;
        end
        VM_LOAD_CHECK:
        if (lsu_l1d.rready) begin
          vm_nonidempotent <= lsu_l1d.rnonidempotent;
          if (lsu_l1d.trap || (lsu_l1d.rnonidempotent && (vm_unaligned || !vm_probe))
              || vm_hmem_nc_misaligned_load) begin
            vm_fault <= 1'b1;
            vm_cause <= lsu_l1d.trap ? lsu_l1d.cause
                : (lsu_l1d.rnonidempotent ? XLEN'(`RAPT_CAUSE_LOAD_ACC_FAULT)
                                          : XLEN'(`RAPT_CAUSE_LOAD_MISALIGNED));
            // Faults report the faulting page, misaligned exceptions the
            // address of the access.
            vm_tval <= lsu_l1d.trap || lsu_l1d.rnonidempotent ? vm_piece_tval : vm_addr;
`ifdef RAPT_H_EXTENSION
            vm_gpaddr_q <= lsu_l1d.trap ? lsu_l1d.gpaddr : '0;
            vm_gptw_q <= lsu_l1d.trap ? lsu_l1d.gptw : 1'b0;
`endif
            vm_state <= VM_RESPONSE;
          end else if (vm_unaligned && !vm_last_byte) vm_byte <= vm_byte + 1'b1;
          else begin
            vm_byte <= '0;
            vm_state <= vm_probe ? VM_RESPONSE : VM_LOAD;
          end
        end
        VM_LOAD:
        if (lsu_l1d.rready) begin
          vm_fault <= lsu_l1d.trap;
          vm_cause <= lsu_l1d.cause;
          vm_nonidempotent <= lsu_l1d.rnonidempotent;
          if (lsu_l1d.trap) begin
            vm_tval <= vm_hmem_q ? vm_piece_tval : vm_beat_addr;
`ifdef RAPT_H_EXTENSION
            vm_gpaddr_q <= lsu_l1d.gpaddr;
            vm_gptw_q <= lsu_l1d.gptw;
`endif
            vm_b_arm_q <= 1'b0;
            vm_state <= VM_RESPONSE;
          end else if (vm_unaligned) begin
            vm_skip <= vm_skip || lsu_l1d.difftest_skip;
            vm_rdata[8*vm_byte+:8] <= vm_load_data[7:0];
            if (vm_last_byte) begin
              vm_b_arm_q <= 1'b0;
              vm_state <= VM_RESPONSE;
            end else vm_byte <= vm_byte + 1'b1;
          end else if (vm_wide_split && !vm_high_word) begin
            vm_skip <= vm_skip || lsu_l1d.difftest_skip;
            vm_rdata[31:0] <= 32'(lsu_l1d.rdata);
            vm_high_word <= 1'b1;
          end else begin
            vm_skip <= vm_skip || lsu_l1d.difftest_skip;
            if (vm_pair_q) begin
              vm_rdata_hi_q <= lsu_l1d.rdata_hi;
              vm_retry_q <= !lsu_l1d.rpair_hit;
            end
            if (vm_wide_split) vm_rdata[63:32] <= 32'(lsu_l1d.rdata);
            else vm_rdata <= vm_load_data;
            vm_b_arm_q <= 1'b0;
            if (vm_direct_return && vector_mem_rsp_ready) begin
              if (vm_load_stream_ok && !lsu_l1d.rnonidempotent && !vector_response_valid) begin
                if (vm_b_arm_q && !vm_b_pending_q) begin
                  vm_b_pending_q <= 1'b1;
                  vm_b_paddr_q <= vm_b_arm_paddr_q;
                  vm_state <= VM_IDLE;
                end else if (!VmLoadPrefetchB && vm_paddr[5:3] != 3'b111) begin
                  vm_paddr <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd1, 3'b000};
                  vm_state <= VM_LOAD_PF;
                end else vm_state <= VM_IDLE;
              end else vm_state <= VM_IDLE;
            end else vm_state <= VM_RESPONSE;
          end
        end
        VM_LOAD_PF:
        if (lsu_l1d.rready) begin
          if (lsu_l1d.trap || lsu_l1d.rnonidempotent || vm_pf_buf_invalidate) begin
            vm_b_arm_q <= 1'b0;
            vm_state <= VM_IDLE;
          end else if (vm_pf_a_hit && vector_mem_rsp_ready) begin
            if (vm_b_arm_q && !vm_b_pending_q && !vector_response_valid) begin
              vm_b_pending_q <= 1'b1;
              vm_b_paddr_q <= vm_b_arm_paddr_q;
            end
            if (VmLoadPrefetchB) begin
              if (vm_paddr[5:3] < 3'd6 && !vector_response_valid) begin
                vm_paddr <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd2, 3'b000};
                vm_b_arm_q <= vm_paddr[5:3] < 3'd5;
                vm_b_arm_paddr_q <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd3, 3'b000};
              end else begin
                vm_b_arm_q <= 1'b0;
                vm_state <= VM_IDLE;
              end
            end else if (vm_paddr[5:3] != 3'b111 && !vector_response_valid) begin
              vm_paddr <= {vm_paddr[XLEN-1:6], vm_paddr[5:3] + 3'd1, 3'b000};
              vm_b_arm_q <= 1'b0;
            end else begin
              vm_b_arm_q <= 1'b0;
              vm_state <= VM_IDLE;
            end
          end else begin
            if (!vm_pf_buf_invalidate) begin
              vm_pf_buf_valid_q <= 1'b1;
              vm_pf_buf_paddr_q <= vm_paddr;
              vm_pf_buf_data_q <= vm_load_data;
              vm_pf_buf_tag_q <= vm_tag_q;
            end
            vm_b_arm_q <= 1'b0;
            vm_state <= VM_IDLE;
          end
        end
        VM_STORE:
        if (vm_pair_q && lsu_l1d.wpair_retry) begin
          vm_retry_q <= 1'b1;
          vm_state <= VM_RESPONSE;
        end else if (vm_posted_q) begin
          if (lsu_l1d.wready) begin
            if (vm_store_q_valid) begin
              vm_paddr <= vm_store_q_paddr;
              vm_posted_wdata_q <= vm_store_q_wdata;
              vm_store_q_valid <= 1'b0;
            end else if (vm_posted_store_ready && vector_mem_rsp_ready) begin
              vm_paddr <= vm_idle_paddr;
              vm_posted_wdata_q <= vector_mem_wdata[63:0];
            end else begin
              vm_posted_q <= 1'b0;
              vm_state <= VM_IDLE;
            end
          end else if (vm_posted_store_ready && vector_mem_rsp_ready) begin
            vm_store_q_valid <= 1'b1;
            vm_store_q_paddr <= vm_idle_paddr;
            vm_store_q_wdata <= vector_mem_wdata[63:0];
          end
        end else if (lsu_l1d.wready) begin
          vm_fault <= lsu_l1d.werr;
          vm_cause <= XLEN'(`RAPT_CAUSE_STORE_ACC_FAULT);
          vm_skip <= vm_skip || rapt_pkg::addr_mmio(vm_paddr);
          if (!lsu_l1d.werr && vm_wide_split && !vm_high_word) vm_high_word <= 1'b1;
          else if (!lsu_l1d.werr && vm_unaligned && !vm_last_byte) begin
            vm_byte <= vm_byte + 1'b1;
            vm_state <= VM_CHECK;
          end else if (vm_direct_return && vector_mem_rsp_ready) begin
            vm_state <= VM_IDLE;
          end else begin
            if (lsu_l1d.werr) vm_tval <= vm_hmem_q ? vm_piece_tval : vm_beat_addr;
            vm_state <= VM_RESPONSE;
          end
        end
        VM_RESPONSE: begin
          if (vm_issue_next) begin
            vm_paddr <= vm_pair_next_pa;
            vm_addr <= {vm_addr[XLEN-1:12], vm_next_offset};
            vm_ahead_q <= 1'b1;
            vm_state <= VM_LOAD;
          end else if (!vm_ahead_q && (vm_hmem_q ? hmem_wait_ack : vector_mem_rsp_ready))
            vm_state <= VM_IDLE;
        end
        default: vm_state <= VM_IDLE;
      endcase
      if (vm_store_checked) begin
        vm_paddr <= vm_checked_pa;
        vm_pbmt <= vm_checked_pbmt;
        vm_nonidempotent <= vm_store_device;
        if (vm_store_failed || vm_store_split_device || vm_hmem_nc_misaligned_store) begin
          vm_fault <= 1'b1;
          vm_cause <= (vm_store_failed || vm_store_split_device)
              ? vm_store_cause : XLEN'(`RAPT_CAUSE_STORE_MISALIGNED);
          vm_tval <= !(vm_store_failed || vm_store_split_device) ? vm_addr
              : vm_hmem_q ? vm_piece_tval
              : (vm_access_addr + XLEN'(vm_context.mmu_en || !vm_bare_fault
                  ? 4'd0 : vm_bare_fault_offset));
`ifdef RAPT_H_EXTENSION
          vm_gpaddr_q <= (vm_context.mmu_en && exu_l1d.trap) ? exu_l1d.gpaddr : '0;
          vm_gptw_q <= (vm_context.mmu_en && exu_l1d.trap) ? exu_l1d.gptw : 1'b0;
`endif
          vm_state <= VM_RESPONSE;
        end else if (vm_preflight) begin
          // Check each byte's translation and protection before the first
          // write. Resolve pieces again through the normal TLB when writing.
          vm_byte <= vm_last_byte ? '0 : vm_byte + 1'b1;
          vm_preflight <= !vm_last_byte;
          vm_state <= vm_last_byte && vm_probe ? VM_RESPONSE : VM_CHECK;
        end else vm_state <= vm_probe ? VM_RESPONSE : VM_STORE;
      end
    end
  end

  assign lsu_l1d.raddr = vm_next_slot ? vm_pair_next_pa : vm_active
      ? ((vm_read_physical_q || vm_state == VM_LOAD_PF) ? vm_paddr : vm_beat_addr)
      : scalar_l1d.raddr;
  always_comb begin
    lsu_l1d.rcontext = vm_active ? vm_context : scalar_l1d.rcontext;
    if (vm_active && (vm_read_physical_q || vm_state == VM_LOAD_PF)) lsu_l1d.rcontext.mmu_en = 0;
  end
  assign lsu_l1d.ralu = vm_active
      ? (vm_state == VM_LOAD_PF ? `RAPT_ALU_LD__ : vm_wide_split ? `RAPT_ALU_LW__ : vm_load_alu)
      : scalar_l1d.ralu;
  assign lsu_l1d.rvalid = vm_active
      ? (vm_issue_next || vm_state == VM_LOAD_CHECK || vm_state == VM_LOAD
          || vm_state == VM_LOAD_PF)
      : scalar_l1d.rvalid;
  assign lsu_l1d.rprobe = vm_active
      ? (vm_state != VM_LOAD_PF && (vm_probe || vm_state == VM_LOAD_CHECK))
      : scalar_l1d.rprobe;
  assign lsu_l1d.rmisaligned = vm_active ? vm_unaligned : scalar_l1d.rmisaligned;
  assign lsu_l1d.rpair = (vm_state == VM_LOAD && vm_pair_q) || vm_issue_next;
  assign lsu_l1d.rcheck_valid = vm_active ? (vm_pair_q || vm_wide_split) : scalar_l1d.rcheck_valid;
  assign lsu_l1d.rcheck_offset = vm_active ? '0 : scalar_l1d.rcheck_offset;
  assign lsu_l1d.rcheck_size_m1 = vm_active
      ? (vm_pair_q ? 4'd15 : vm_state == VM_LOAD_CHECK ? 4'd7 : 4'd3) : scalar_l1d.rcheck_size_m1;
  assign lsu_l1d.rorig_size_m1 = vm_active ? (vm_pair_q ? 4'd15 : vm_size_m1)
      : scalar_l1d.rorig_size_m1;
  assign lsu_l1d.atomic_lock = vm_active ? 1'b0 : scalar_l1d.atomic_lock;
  // An interrupt that waits for older vector results will flush the ROB head.
  // Device loads and HLV/HSV of the head must not start in this gap.
  assign lsu_l1d.ordered = vm_active ? 1'b1 : scalar_l1d.ordered && !vector_irq_wait;
  assign lsu_l1d.rpc_hash = vm_active ? 12'd0 : scalar_l1d.rpc_hash;
  assign lsu_l1d.replay_allowed = vm_active ? 1'b0 : scalar_l1d.replay_allowed;
`ifdef RAPT_H_EXTENSION
  assign lsu_l1d.rguest = vm_active ? vm_guest_q : scalar_l1d.rguest;
  assign lsu_l1d.rexec = vm_active ? vm_exec_q : scalar_l1d.rexec;
  assign scalar_l1d.rpbmt = lsu_l1d.rpbmt;
  assign scalar_l1d.gpaddr = lsu_l1d.gpaddr;
  assign scalar_l1d.gptw = lsu_l1d.gptw;
`endif
  assign lsu_l1d.raddr_b = vm_active ? vm_b_addr : scalar_l1d.raddr_b;
  assign lsu_l1d.rcontext_b = vm_active ? '0 : scalar_l1d.rcontext_b;
  assign lsu_l1d.ralu_b = vm_active ? `RAPT_ALU_LD__ : scalar_l1d.ralu_b;
  assign lsu_l1d.rvalid_b = vm_active ? vm_b_valid : scalar_l1d.rvalid_b;
  assign lsu_l1d.waddr = vm_active
      ? vm_paddr + XLEN'(vm_wide_split && vm_high_word ? 4 : 0) : scalar_l1d.waddr;
  assign lsu_l1d.wpbmt = vm_active ? vm_pbmt : scalar_l1d.wpbmt;
  assign lsu_l1d.walu = vm_active ? (vm_wide_split ? 8'h0f : vm_strobe) : scalar_l1d.walu;
  assign lsu_l1d.wzero = vm_active ? 1'b0 : scalar_l1d.wzero;
  assign lsu_l1d.wvalid = vm_active ? vm_state == VM_STORE : scalar_l1d.wvalid;
  assign lsu_l1d.wdata = vm_active ? XLEN'(vm_store_data) : scalar_l1d.wdata;
  assign lsu_l1d.wpair = vm_state == VM_STORE && vm_pair_q;
  assign lsu_l1d.wdata_hi = vm_pair_data_q[127:64];
  assign lsu_l1d.wmore = vm_active ? 1'b0 : scalar_l1d.wmore;
  assign lsu_l1d.wprecise = vm_active ? 1'b1 : scalar_l1d.wprecise;

  assign scalar_l1d.idle = !vm_active && lsu_l1d.idle;
  assign scalar_l1d.rpair_hit = 1'b0;
  assign scalar_l1d.rdata_hi = '0;
  assign scalar_l1d.wpair_retry = 1'b0;
  assign scalar_l1d.rdata = lsu_l1d.rdata;
  assign scalar_l1d.trap = !vm_active && lsu_l1d.trap;
  assign scalar_l1d.cause = lsu_l1d.cause;
  assign scalar_l1d.difftest_skip = lsu_l1d.difftest_skip;
  assign scalar_l1d.rready = !vm_active && lsu_l1d.rready;
  assign scalar_l1d.rretry = !vm_active && lsu_l1d.rretry;
  assign scalar_l1d.rmiss = !vm_active && lsu_l1d.rmiss;
  assign scalar_l1d.miss_wake = lsu_l1d.miss_wake;
  assign scalar_l1d.rdata_b = lsu_l1d.rdata_b;
  assign scalar_l1d.rready_b = !vm_active && lsu_l1d.rready_b;
  assign scalar_l1d.rretry_b = !vm_active && lsu_l1d.rretry_b;
  assign scalar_l1d.wready = !vm_active && lsu_l1d.wready;
  assign scalar_l1d.werr = !vm_active && lsu_l1d.werr;
  assign scalar_l1d.rnonidempotent = lsu_l1d.rnonidempotent;

  assign exu_l1d.mmu_en = vm_active ? vm_state == VM_TRANSLATE : scalar_mmu.mmu_en;
  assign exu_l1d.mem_context = vm_active ? vm_context : scalar_mmu.mem_context;
  assign exu_l1d.vaddr = vm_active ? vm_access_addr : scalar_mmu.vaddr;
  assign exu_l1d.walu = vm_active ? vm_store_alu : scalar_mmu.walu;
  assign exu_l1d.cmo_mgmt = vm_active ? !vm_write : scalar_mmu.cmo_mgmt;
  assign exu_l1d.valid = vm_active ? vm_state == VM_TRANSLATE : scalar_mmu.valid;
  assign exu_l1d.misaligned = vm_active ? vm_unaligned : scalar_mmu.misaligned;
  assign exu_l1d.reservation_clear = !vm_active && scalar_mmu.reservation_clear;
  assign exu_l1d.atomic_lock_req = scalar_mmu.atomic_lock_req;
`ifdef RAPT_H_EXTENSION
  assign exu_l1d.guest = vm_active ? vm_guest_q : scalar_mmu.guest;
  assign scalar_mmu.gpaddr = exu_l1d.gpaddr;
  assign scalar_mmu.gptw = exu_l1d.gptw;
`endif
  assign scalar_mmu.paddr = exu_l1d.paddr;
  assign scalar_mmu.pbmt = exu_l1d.pbmt;
  assign scalar_mmu.trap = !vm_active && exu_l1d.trap;
  assign scalar_mmu.cause = exu_l1d.cause;
  assign scalar_mmu.reservation = exu_l1d.reservation;
  assign scalar_mmu.reservation_valid = exu_l1d.reservation_valid;
  assign scalar_mmu.reservation_size_m1 = exu_l1d.reservation_size_m1;
  assign scalar_mmu.reservation_blocked = exu_l1d.reservation_blocked;
  assign scalar_mmu.atomic_lock_stall = vm_active || exu_l1d.atomic_lock_stall;
  assign scalar_mmu.ready = !vm_active && exu_l1d.ready;

  `RAPT_SVA_IMPLY(
      clock, reset, VECTOR_MEMORY_EXCLUSIVE, vm_active,
      !scalar_l1d.rvalid && !scalar_l1d.rvalid_b && !scalar_l1d.wvalid && !scalar_mmu.valid)
`ifdef RAPT_SVA_ACTIVE
  logic sva_vm_desc_live, sva_vm_desc_matches;
  assign sva_vm_desc_live = vm_state != VM_IDLE && vm_state != VM_LOAD_PF
      && !vm_posted_q && !(cmu_bcast.flush_pipe && vm_hmem_q);
  assign sva_vm_desc_matches = vm_probe == (!vm_hmem_q && vector_mem_probe)
      && vm_write == (vm_hmem_q ? hmem_write : vector_mem_write)
      && vm_size == (vm_hmem_q ? hmem_size : vm_idle_size);
  wire sva_vm_pair_owned = !vm_hmem_q && !vm_posted_q && !vm_probe && !vm_unaligned
      && vm_paddr[3:0] == 0 && rapt_pkg::addr_in_pmem(
      vm_paddr
  );
  `RAPT_SVA_IMPLY(clock, reset, VM_PAIR_OWNED, lsu_l1d.rpair || lsu_l1d.wpair, sva_vm_pair_owned)
  `RAPT_SVA_IMPLY(clock, reset, VM_CONTIGUOUS_DESCRIPTOR, vm_ahead_q && vector_mem_valid,
                  vm_idle_pair && !vector_mem_probe && !vector_mem_write && vm_idle_addr == vm_addr)
  `RAPT_SVA_IMPLY(clock, reset, VM_BRIDGE_DESC_HELD, sva_vm_desc_live, sva_vm_desc_matches)
  wire sva_vm_pf_scalar_store = !vm_active && (scalar_l1d.wvalid || scalar_mmu.valid);
  `RAPT_SVA_NEXT(clock, reset, VM_PF_BUF_CLEAR_ON_RESP, vector_response_valid, !vm_pf_buf_valid_q)
  `RAPT_SVA_NEXT(clock, reset, VM_PF_BUF_CLEAR_ON_SCALAR, sva_vm_pf_scalar_store,
                 !vm_pf_buf_valid_q)
  `RAPT_SVA_IMPLY(clock, reset, VM_PF_BUF_SAME_TAG, vm_pf_buf_hit,
                  vm_pf_buf_tag_q == vector_mem_tag)
`endif
endmodule
