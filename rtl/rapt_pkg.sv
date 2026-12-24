/* verilator lint_off UNUSEDPARAM */
package rapt_pkg;
  `include "rapt.svh"
  `include "rapt_types.svh"

  localparam int SramCtrlWidth = 16;
  // Legal combinations come from the macro datasheet; a wrong combination can corrupt memory.
  typedef struct packed {
    logic reserved;
    logic light_sleep;
    logic [2:0] write_pulse;
    logic [2:0] write_assist;
    logic [1:0] read_assist;
    logic [3:0] margin;
    logic margin_override;
    logic test;
  } sram_ctrl_t;
  localparam sram_ctrl_t SramCtrlReset = sram_ctrl_t'(`RAPT_SRAM_CTRL_RESET & 16'h7fff);

  // Store opcode masks are compact size codes, not arbitrary byte enables.
  // Callers retain their own fallback for CBOs and non-store encodings.
  function automatic logic [3:0] store_bytes(input logic [4:0] alu,
                                             input logic [3:0] default_bytes);
    case (alu)
      `RAPT_SB_WSTRB: return 4'd1;
      `RAPT_SH_WSTRB: return 4'd2;
      `RAPT_SW_WSTRB: return 4'd4;
      `RAPT_SD_WSTRB: return 4'd8;
      default: return default_bytes;
    endcase
  endfunction

  // Control sampled when an LSU operation acquires ownership. The version
  // distinguishes address-space epochs; SATP root and PMP tables remain
  // centralized and are changed only across the pipeline flush barrier.
  typedef struct packed {
    logic mmu_en;
    logic [1:0] eff_priv;
    logic sum;
    logic mxr;
    logic pbmte;
    logic [8:0] asid;
    logic [7:0] version;
  } mem_context_t;

  // Strip only the configured tag bits before canonicality, translation and protection checks.
  function automatic logic [63:0] mask_pointer(input logic [63:0] address, input logic [1:0] pmm,
                                               input logic translated);
    case (pmm)
      2'b10: return {{7{translated && address[56]}}, address[56:0]};
      2'b11: return {{16{translated && address[47]}}, address[47:0]};
      default: return address;
    endcase
  endfunction

  // PTW responses, TLB rows and permission checks share D..R flags. V is implicit.
  typedef struct packed {
    logic dirty, accessed, global_mapping, user_page, execute, writable, readable;
  } tlb_flags_t;

  // Hold L2 TLB requests until ready. Only lookups receive a registered response.
  typedef struct packed {
    logic valid;
    logic fill;
    logic sv48;
    logic [`RAPT_XLEN-1:12] vtag;
    logic [8:0] asid;
    logic [`RAPT_CSR_SATP_PPN_W-1:0] root;
    logic pbmte;
    logic sbe;
    logic [`RAPT_XLEN-1:10] ptag;
    tlb_flags_t pte;
    logic [1:0] pbmt;
    logic [2:0] level;
  } l2tlb_req_t;

  typedef struct packed {
    logic valid;
    logic hit;
    logic [`RAPT_XLEN-1:10] ptag;
    tlb_flags_t pte;
    logic [1:0] pbmt;
    logic [2:0] level;
  } l2tlb_rsp_t;

  // Low VPN bits supplied by the lookup address for each PTW leaf encoding.
  // RV64 level 3 is the 64 KiB Svnapot leaf; level 4 is the 512 GiB Sv48 terapage.
  function automatic logic [26:0] tlb_offset_mask(input logic [2:0] level, input logic rv64);
    if (!rv64) return level == 3'd1 ? 27'h000_03ff : '0;
    case (level)
      3'd1: return 27'h000_01ff;
      3'd2: return 27'h003_ffff;
      3'd3: return 27'h000_000f;
      3'd4: return 27'h7ff_ffff;
      default: return '0;
    endcase
  endfunction

  function automatic logic tlb_vpn_match(input logic [35:0] entry_vpn, query_vpn,
                                         input logic [2:0] level, input logic rv64);
    logic [35:0] mask;
    mask = rv64 ?
        {9'b0, tlb_offset_mask(level, 1'b1)} : {16'hffff, 10'b0, (level == 3'd1 ? 10'h3ff : 10'd0)};
    return ((entry_vpn ^ query_vpn) & ~mask) == '0;
  endfunction

  typedef logic [`RAPT_PADDR_BITS-13:0] tlb_ppn_t;
  function automatic logic [43:0] tlb_resolve_ppn(input tlb_ppn_t ppn, input logic [26:0] vpn_low,
                                                  input logic [2:0] level, input logic rv64);
    logic [43:0] mask;
    mask = 44'(tlb_offset_mask(level, rv64));
    return (44'(ppn) & ~mask) | (44'(vpn_low) & mask);
  endfunction

  // A fence naming any address in a leaf invalidates all its cached fragments.
  function automatic logic tlb_sfence_match(
      input logic [35:0] entry_vpn, input logic [2:0] entry_level, input logic [8:0] entry_asid,
      input logic entry_global, input logic [35:0] fence_vpn, input logic [8:0] fence_asid,
      input logic all_vpn, input logic all_asid, input logic rv64);
    return (all_vpn || tlb_vpn_match(entry_vpn, fence_vpn, entry_level, rv64)) &&
        (all_asid || (!entry_global && entry_asid == fence_asid));
  endfunction

  // Recognize RV64 Hypervisor virtual-machine memory instructions (HLV/HLVX/HSV).
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic is_hmem_inst(input logic [31:0] inst);
    if (inst[6:0] != `RAPT_OP_SYSTEM || inst[14:12] != 3'b100 || inst[31:28] != 4'b0110)
      return 1'b0;
    if (inst[25]) return inst[11:7] == 5'd0;
    case (inst[27:26])
      2'b00: return inst[24:20] == 5'd0 || inst[24:20] == 5'd1;
      2'b01, 2'b10:
        return inst[24:20] == 5'd0 || inst[24:20] == 5'd1 || inst[24:20] == 5'd3;
      default: return inst[24:20] == 5'd0;
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // RISC-V implicit return-stack hints, applied to expanded instructions.
  // Different link registers on JALR denote pop-then-push (coroutine switch).
  typedef struct packed {logic push, pop;} ras_action_t;
  // Preserve the full instruction API; only opcode and register hints are needed.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic ras_action_t ras_action(input logic [31:0] inst);
    ras_action_t action;
    logic rd_link, rs1_link;
    rd_link = inst[11:7] == 1 || inst[11:7] == 5;
    rs1_link = inst[19:15] == 1 || inst[19:15] == 5;
    action = '0;
    if (inst[6:0] == 7'b1101111) action.push = rd_link;
    if (inst[6:0] == 7'b1100111 && inst[14:12] == 0) begin
      action.push = rd_link;
      action.pop = rs1_link && (!rd_link || inst[11:7] != inst[19:15]);
    end
    return action;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Typed elaboration configuration. Legacy presets are adapted once here;
  // modules receive values/types, not another per-execution-domain macro.
  typedef struct packed {
    int unsigned xlen;
    int unsigned arch_regs;
    int unsigned phys_regs;
    int unsigned rob_entries;
    int unsigned rename_entries;
    int unsigned dispatch_entries;
    int unsigned operand_spill_entries;
    int unsigned iq_entries;
    int unsigned ioq_entries;
    int unsigned sq_entries;
    int unsigned decode_width;
    int unsigned rename_width;
    int unsigned dispatch_width;
    int unsigned commit_width;
    int unsigned integer_issue_ports;
    int unsigned integer_system_port;
    int unsigned steer_scan_entries;
    int unsigned rob_generation_bits;
    int unsigned branch_checkpoints;
    int unsigned completion_ports;
    int unsigned execution_domains;
    int unsigned completion_dependencies;
  } core_config_t;
  localparam core_config_t CoreConfig = '{
      xlen: `RAPT_XLEN,
      arch_regs: `RAPT_REG_SIZE,
      phys_regs: `RAPT_PHY_SIZE,
      rob_entries: `RAPT_ROB_SIZE,
      rename_entries: `RAPT_RIQ_SIZE,
      dispatch_entries: `RAPT_IIQ_SIZE,
      operand_spill_entries: `RAPT_OPERAND_SPILL_ENTRIES,
      iq_entries: `RAPT_RS_SIZE,
      ioq_entries: `RAPT_IOQ_SIZE,
      sq_entries: `RAPT_SQ_SIZE,
      decode_width: `RAPT_DECODE_WIDTH,
      rename_width: `RAPT_RENAME_WIDTH,
      dispatch_width: `RAPT_DISPATCH_WIDTH,
      commit_width: `RAPT_COMMIT_WIDTH,
      integer_issue_ports: `RAPT_INTEGER_ISSUE_PORTS,
      integer_system_port: `RAPT_INTEGER_SYSTEM_PORT,
      steer_scan_entries: `RAPT_STEER_SCAN_ENTRIES,
      rob_generation_bits: `RAPT_ROB_GENERATION_BITS,
      branch_checkpoints: `RAPT_BRANCH_CHECKPOINTS,
      completion_ports: `RAPT_INTEGER_ISSUE_PORTS + 4,  // + CompletionFixedPorts
      execution_domains: 5,
      completion_dependencies: 3
  };

  // L2 presets are interpreted here. Cores receive the l2_client_if
  // capabilities as parameters and never test L2 macros directly.
  typedef struct packed {
    bit cache;  // the L2 subsystem holds a cache; otherwise it only manages AXI
    bit inclusive;  // the L2 tracks L1D lines; probes and CBO invalidates pass through it
    bit victim_release;  // the L2 accepts voluntary L1D victim releases
    bit store_writeback;  // the L2 completes bufferable cacheable stores itself
    int unsigned line_offset;  // log2 bytes of an L2 line; meaningful when cache is set
    int unsigned posted_writes;  // client writes that may complete before their B response
  } l2_link_config_t;
`ifdef RAPT_L2_STORE_WRITEBACK
  localparam bit L2StoreWriteBack = 1'b1;
`else
  localparam bit L2StoreWriteBack = 1'b0;
`endif
`ifdef RAPT_L2_EN
  // Victim releases use the BOOM-layout 256/512 KiB, 64-byte-line directory.
  localparam bit L2VictimRelease = `RAPT_L2_N_WAYS == 8
      && (`RAPT_L2_LEN == 9 || `RAPT_L2_LEN == 10)
      && `RAPT_CACHE_LINE_BYTES == 64
      && (1 << `RAPT_L2_LINE_LEN) * `RAPT_XLEN == 512;
  // The L2 owns write ordering. Buffered victims retain data through B.
  localparam l2_link_config_t L2LinkConfig = '{
      cache: 1'b1,
      inclusive: `RAPT_L2_INCLUSIVE,
      victim_release: `RAPT_L2_INCLUSIVE && L2VictimRelease,
      store_writeback: L2StoreWriteBack,
      line_offset: `RAPT_L2_LINE_LEN + $clog2(`RAPT_XLEN / 8),
      posted_writes: 0
  };
`else
  localparam l2_link_config_t L2LinkConfig = '{
      cache: 1'b0,
      inclusive: 1'b0,
      victim_release: 1'b0,
      store_writeback: L2StoreWriteBack,
      line_offset: $clog2(`RAPT_CACHE_LINE_BYTES),
      posted_writes: `RAPT_POSTED_WRITES
  };
`endif
  /* verilator lint_off UNUSEDSIGNAL */
  // Internal writeback credits leave the outer AXI posting policy unchanged.
  function automatic int l2_write_credits(input l2_link_config_t link, input int xlen);
    return link.cache && link.store_writeback && !link.inclusive && link.line_offset == 6
        ? 512 / xlen : link.posted_writes;
  endfunction
  // Shared completion slots follow the integer ports in branch, memory, MUL and FPU order.
  localparam int unsigned CompletionFixedPorts = 4;
  function automatic int unsigned completion_branch_port(input core_config_t cfg);
    return cfg.integer_issue_ports;
  endfunction
  function automatic int unsigned completion_memory_port(input core_config_t cfg);
    return cfg.integer_issue_ports + 1;
  endfunction
  function automatic int unsigned completion_mul_port(input core_config_t cfg);
    return cfg.integer_issue_ports + 2;
  endfunction
  function automatic int unsigned completion_fpu_port(input core_config_t cfg);
    return cfg.integer_issue_ports + 3;
  endfunction
  // Every integer port can resolve JAL/JALR; the dedicated branch port
  // resolves conditional branches. Memory, MUL and FEU never update control flow.
  // Appended integration-defined endpoints may also resolve control flow.
  function automatic logic [31:0] completion_control_flow_mask(input core_config_t cfg);
    logic [31:0] result;
    result = '0;
    for (int p = 0; p < 32; p++)
    result[p] = p < cfg.integer_issue_ports || p == completion_branch_port(cfg) ||
        (p >= cfg.integer_issue_ports + CompletionFixedPorts && p < cfg.completion_ports);
    return result;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic int unsigned index_bits(input int unsigned entries);
    return entries > 1 ? $clog2(entries) : 1;
  endfunction

  localparam int unsigned XLENPkg = CoreConfig.xlen;
  // cache only implemented physical page numbers. Bare-mode aliases
  // are handled separately by canonical_paddr, never by truncating a PTE PPN.
  localparam int TlbPpnBits = `RAPT_PADDR_BITS - 12;
  function automatic logic tlb_ppn_fits(input logic [XLENPkg-1:10] ptag);
    return ptag == (XLENPkg - 10)'(TlbPpnBits'(ptag));
  endfunction
  localparam unsigned RNUMPkg = CoreConfig.arch_regs;
  localparam unsigned RLENPkg = index_bits(CoreConfig.arch_regs);
  localparam unsigned PNUMPkg = CoreConfig.phys_regs;
  localparam unsigned PLENPkg = index_bits(CoreConfig.phys_regs);

  // One elaborated core configuration. Widths and port counts are not owned
  // by individual execution domains. Consumers may override CompletionPorts.
  localparam int unsigned ROBIndexBits = index_bits(CoreConfig.rob_entries);
  localparam int unsigned ROBEntries = CoreConfig.rob_entries;
  // Simulator-only lifecycle events, sampled on the actual ROB update edge.
  localparam int unsigned CfAllocate = 1, CfResolve = 2, CfMispredict = 4;
  localparam int unsigned CfRetire = 8, CfTrap = 16;
  localparam int unsigned CompletionPorts = CoreConfig.completion_ports;
  typedef logic [ROBIndexBits-1:0] rob_index_t;
  typedef logic [CoreConfig.rob_generation_bits-1:0] rob_generation_t;
  localparam int unsigned BranchCheckpointBits = index_bits(CoreConfig.branch_checkpoints);
  localparam int unsigned BranchCheckpoints = CoreConfig.branch_checkpoints;
  typedef logic [BranchCheckpointBits-1:0] branch_checkpoint_t;
  typedef logic [PLENPkg-1:0] phys_reg_t;
  localparam int FpPhysRegs = 64;
  typedef logic [$clog2(FpPhysRegs)-1:0] fp_phys_t;
  typedef fp_phys_t [2:0] fp_sources_t;
  typedef logic [$bits(fp_phys_t):0] fp_wait_t;
  function automatic fp_wait_t fp_wait_tag(input fp_phys_t pr);
    return {1'b1, pr};
  endfunction
  typedef logic [RLENPkg-1:0] arch_reg_t;
  typedef logic [XLENPkg-1:0] xlen_t;
  // Optional cluster DMA slave. AXI byte strobes/data use physical bus lanes.
  typedef struct packed {
    xlen_t addr;
    logic [3:0] id;
    logic [7:0] len;
    logic [2:0] size;
    logic [1:0] burst;
    logic [3:0] cache;
    logic valid;
  } axi_addr_t;

  typedef struct packed {
    axi_addr_t ar, aw;
    xlen_t wdata;
    logic [XLENPkg/8-1:0] wstrb;
    logic wvalid, wlast, rready, bready;
  } io_dma_req_t;

  typedef struct packed {
    logic arready, awready, wready;
    xlen_t rdata;
    logic [3:0] rid, bid;
    logic [1:0] rresp, bresp;
    logic rvalid, rlast, bvalid;
  } io_dma_rsp_t;

  // A device may perform synchronous DMA while servicing MMIO. Its selected
  // scalar MMIO request stays here until completion, leaving the L2 port free.
  typedef struct packed {
    xlen_t read_addr, write_addr;
    xlen_t addr, data;
    logic [XLENPkg/8-1:0] strb;
    logic [2:0] size;
    logic valid, write;
  } io_mmio_req_t;

  typedef struct packed {
    logic select_read, select_write, done, error;
    xlen_t data;
  } io_mmio_rsp_t;

  // Stored PC/fetch-target width; see RAPT_PC_BITS_OF.
  localparam int unsigned PcBitsPkg = `RAPT_PC_BITS_OF(XLENPkg);
  typedef logic [PcBitsPkg-1:0] pc_t;

  // Completion describes architectural effects plus the ROB allocation
  // identity that owns them.  A completed uop need not write a GPR (e.g. a
  // branch or store), but every producer must return dest+generation.
  typedef struct packed {
    logic control_flow;
    logic memory;
    logic system_state;
    logic exception;
  } completion_updates_t;

  `RAPT_COMPLETION_TYPE_PC(completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t, rob_index_t,
                           rob_generation_t)

  `RAPT_ALU_COMPLETION_TYPE_PC(alu_completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t, rob_index_t,
                               rob_generation_t)
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic alu_completion_t pack_alu_completion(input completion_t packet);
    alu_completion_t compact;
    `RAPT_ALU_COMPLETION_COPY(compact, packet)
    return compact;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic completion_t expand_alu_completion(input alu_completion_t packet);
    completion_t expanded;
    expanded = '0;
    `RAPT_ALU_COMPLETION_COPY(expanded, packet)
    return expanded;
  endfunction

  `RAPT_BRANCH_COMPLETION_TYPE_PC(branch_completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t,
                                  rob_index_t, rob_generation_t)
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic branch_completion_t pack_branch_completion(input completion_t packet);
    branch_completion_t compact;
    `RAPT_BRANCH_COMPLETION_COPY(compact, packet)
    return compact;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic completion_t expand_branch_completion(input branch_completion_t packet);
    completion_t expanded;
    expanded = '0;
    `RAPT_BRANCH_COMPLETION_COPY(expanded, packet)
    return expanded;
  endfunction

  `RAPT_MDU_COMPLETION_TYPE_PC(mdu_completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t, rob_index_t,
                               rob_generation_t)
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic mdu_completion_t pack_mdu_completion(input completion_t packet);
    mdu_completion_t compact;
    `RAPT_MDU_COMPLETION_COPY(compact, packet)
    return compact;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic completion_t expand_mdu_completion(input mdu_completion_t packet);
    completion_t expanded;
    expanded = '0;
    `RAPT_MDU_COMPLETION_COPY(expanded, packet)
    return expanded;
  endfunction

  `RAPT_SYSTEM_COMPLETION_TYPE_PC(system_completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t,
                                  rob_index_t, rob_generation_t)
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic system_completion_t pack_system_completion(input completion_t packet);
    system_completion_t compact;
    `RAPT_SYSTEM_COMPLETION_COPY(compact, packet)
    return compact;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic completion_t expand_system_completion(input system_completion_t packet);
    completion_t expanded;
    expanded = '0;
    `RAPT_SYSTEM_COMPLETION_COPY(expanded, packet)
    return expanded;
  endfunction

  `RAPT_FPU_COMPLETION_TYPE_PC(fpu_completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t, rob_index_t,
                               rob_generation_t)
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic fpu_completion_t pack_fpu_completion(input completion_t packet);
    fpu_completion_t compact;
    `RAPT_FPU_COMPLETION_COPY(compact, packet)
    return compact;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic completion_t expand_fpu_completion(input fpu_completion_t packet);
    completion_t expanded;
    expanded = '0;
    `RAPT_FPU_COMPLETION_COPY(expanded, packet)
    return expanded;
  endfunction

  `RAPT_LSU_COMPLETION_TYPE_PC(lsu_completion_t, xlen_t, pc_t, phys_reg_t, arch_reg_t, rob_index_t,
                               rob_generation_t)
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic lsu_completion_t pack_lsu_completion(input completion_t packet);
    lsu_completion_t compact;
    `RAPT_LSU_COMPLETION_COPY(compact, packet)
    return compact;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  function automatic completion_t expand_lsu_completion(input lsu_completion_t packet);
    completion_t expanded;
    expanded = '0;
    `RAPT_LSU_COMPLETION_COPY(expanded, packet)
    return expanded;
  endfunction


  // Execution-domain registry, owned by core composition/decoder. The
  // router and completion consumers do not enumerate these domain names.
  typedef enum logic [2:0] {
    DOMAIN_INTEGER = 0,
    DOMAIN_BRANCH = 1,
    DOMAIN_MULDIV = 2,
    DOMAIN_FLOAT = 3,
    DOMAIN_MEMORY = 4
  } execution_domain_t;
  localparam int unsigned ExecutionDomains = CoreConfig.execution_domains;
  // RAPT_NO_FPU removes the FEU. FS then reads Off, so the decoder traps every
  // F/D/Zfhmin instruction and FP CSR access as illegal, and those trapping uops
  // retire through the integer system pipe instead of the FP queue.
`ifdef RAPT_NO_FPU
  localparam bit FpuEnable = 1'b0;
`else
  localparam bit FpuEnable = 1'b1;
`endif
`ifdef RAPT_ZFA
  localparam bit ZfaEnable = FpuEnable && `RAPT_XLEN == 64;
`else
  localparam bit ZfaEnable = 1'b0;
`endif
`ifdef RAPT_V_EXTENSION
  localparam bit VectorEnable = 1'b1;
`else
  localparam bit VectorEnable = 1'b0;
`endif
  localparam int unsigned VectorLength = `RAPT_VLEN;
  localparam int unsigned VectorElen   = 64;
  localparam int unsigned VectorVlBits = $clog2(VectorLength) + 1;
  typedef struct packed {
    logic vill;
    logic [7:0] vtype;
    logic [VectorVlBits-1:0] vl;
  } vector_config_t;
  typedef struct packed {
    logic known;
    vector_config_t cfg;
  } vector_snapshot_t;
  // The rename pipe reuses the instruction immediate for a scalar vset operation.
  typedef struct packed {
    logic dynamic_avl;
    vector_config_t cfg;
  } vset_operand_t;
  localparam int unsigned VectorBankBits = `RAPT_VRF_BANK_BITS;
  localparam int unsigned VectorBanks = `RAPT_VRF_BANKS;
  localparam int unsigned VectorViqEntries = `RAPT_VPU_VIQ_ENTRIES;
  localparam bit VectorChaining = (`RAPT_VPU_CHAINING != 0);
  localparam bit VectorRowGather = (`RAPT_VPU_ROW_GATHER != 0);
  localparam bit VectorSegTranspose = (`RAPT_VPU_SEG_TRANSPOSE != 0);
`ifdef RAPT_ZVBB
  localparam bit VectorBitManip = VectorEnable;
`else
  localparam bit VectorBitManip = 1'b0;
`endif
`ifdef RAPT_ZVFHMIN
  localparam bit VectorHalfConvert = VectorEnable;
`else
  localparam bit VectorHalfConvert = 1'b0;
`endif
`ifdef RAPT_ZVKT
  localparam bit VectorDataIndependent = VectorEnable;
`else
  localparam bit VectorDataIndependent = 1'b0;
`endif
`ifdef RAPT_ZICCLSM_VECTOR
  localparam bit VectorMisaligned = VectorEnable;
`else
  localparam bit VectorMisaligned = 1'b0;
`endif
`ifdef RAPT_ZKN
  localparam bit ZknEnable = 1'b1;
`else
  localparam bit ZknEnable = 1'b0;
`endif
`ifdef RAPT_SVNAPOT
  localparam bit SvnapotEnable = `RAPT_XLEN == 64;
`else
  localparam bit SvnapotEnable = 1'b0;
`endif
`ifdef RAPT_SSCOFPMF
  localparam bit SscofpmfEnable = 1'b1;
`else
  localparam bit SscofpmfEnable = 1'b0;
`endif
`ifdef RAPT_SMSTATEEN
  localparam bit SmstateenEnable = 1'b1;
`else
  localparam bit SmstateenEnable = 1'b0;
`endif
`ifdef RAPT_SMNPM
  localparam bit SmnpmEnable = `RAPT_XLEN == 64;
`else
  localparam bit SmnpmEnable = 1'b0;
`endif
`ifdef RAPT_H_EXTENSION
  localparam bit HypervisorEnable = `RAPT_XLEN == 64;
`else
  localparam bit HypervisorEnable = 1'b0;
`endif
  localparam logic [`RAPT_XLEN-1:0] Misa =
  `RAPT_MISA
  | (HypervisorEnable ? (`RAPT_XLEN'(1) << 7) : '0) | (VectorEnable ? (`RAPT_XLEN'(1) << 21) : '0);
  localparam int unsigned DispatchWidth = CoreConfig.dispatch_width;
  localparam int unsigned SteerScanEntries = CoreConfig.steer_scan_entries;
  localparam int unsigned DecodeWidth = CoreConfig.decode_width;
`ifdef RAPT_FETCH_LOOKAHEAD
`ifdef RAPT_BPU_DIRP_TAGE
  localparam bit DualConditionalFetch = DecodeWidth >= 4 && `RAPT_FETCH_DUAL_BRANCH != 0
      && `RAPT_FETCH_DUAL_COND != 0;
`else
  localparam bit DualConditionalFetch = 0;
`endif
`else
  localparam bit DualConditionalFetch = 0;
`endif
  localparam int unsigned RenameWidth = CoreConfig.rename_width;
  localparam int unsigned CommitWidth = CoreConfig.commit_width;
  localparam int unsigned IntegerIssuePorts = CoreConfig.integer_issue_ports;
  localparam int unsigned IntegerSystemPort = CoreConfig.integer_system_port;
  // Admission stop reasons are shared with the generated simulator package;
  // C++ must use these constants, never a second hand-numbered enum.
  localparam int unsigned DispatchStopWidth = 0;
  localparam int unsigned DispatchStopEmpty = 1;
  localparam int unsigned DispatchStopFlush = 2;
  localparam int unsigned DispatchStopHalt = 3;
  localparam int unsigned DispatchStopSerialBusy = 4;
  localparam int unsigned DispatchStopSerialWait = 5;
  localparam int unsigned DispatchStopSerialBoundary = 6;
  localparam int unsigned DispatchStopRob = 7;
  localparam int unsigned DispatchStopEndpoint = 8;
  localparam int unsigned DispatchStopReset = 9;
  localparam int unsigned DispatchStopRecovery = 10;
  localparam int unsigned DispatchStopCount = 11;
  typedef logic [index_bits(DispatchStopCount)-1:0] dispatch_stop_t;
  // The branch queue participates in the same dispatch index fabric.
  // Small ALQ/IOQ presets must still encode all BRQ slots.
`ifndef RAPT_BRQ_SIZE
  localparam int unsigned BranchQueueEntries = 8;
`else
  localparam int unsigned BranchQueueEntries = `RAPT_BRQ_SIZE;
`endif
`ifndef RAPT_MDQ_SIZE
  localparam int unsigned MulDivQueueEntries = 4;
`else
  localparam int unsigned MulDivQueueEntries = `RAPT_MDQ_SIZE;
`endif
  localparam int unsigned MaxScalarQueueEntries =
      CoreConfig.iq_entries > CoreConfig.ioq_entries
      ? CoreConfig.iq_entries : CoreConfig.ioq_entries;
  localparam int unsigned MaxAuxQueueEntries =
      BranchQueueEntries > MulDivQueueEntries ? BranchQueueEntries : MulDivQueueEntries;
  localparam int unsigned QueueIndexBits = index_bits(
      MaxScalarQueueEntries > MaxAuxQueueEntries ? MaxScalarQueueEntries : MaxAuxQueueEntries
  );
  typedef logic [IntegerIssuePorts-1:0] integer_port_mask_t;
  function automatic integer_port_mask_t integer_system_port_mask();
    integer_port_mask_t result;
    result = '0;
    result[IntegerSystemPort] = 1'b1;
    return result;
  endfunction
  localparam integer_port_mask_t IntegerAluPortMask = '1;
  localparam integer_port_mask_t IntegerSystemPortMask = integer_system_port_mask();
  typedef logic [QueueIndexBits-1:0] queue_index_t;
  typedef struct packed {
    execution_domain_t domain;
    integer_port_mask_t issue_ports;
  } scheduling_t;
  typedef struct packed {
    logic [DispatchWidth-1:0] ready;
    queue_index_t [DispatchWidth-1:0] free_index;
  } dispatch_capacity_t;
  typedef struct packed {
    logic [DispatchWidth-1:0] accept;
    queue_index_t [DispatchWidth-1:0] index;
  } dispatch_grant_t;

  typedef struct packed {
    logic word;
    logic zero_idiom;
    logic [5:0] alu;
  } int_op_uop_t;

  typedef struct packed {
    logic conditional;
    logic jump;
    logic indirect;
    logic predicted_taken;
    ras_action_t ras;
  } branch_uop_t;

  typedef struct packed {
    logic store;
    logic load;
    logic atomic;
    logic aq, rl;
  } memory_uop_t;

  typedef struct packed {
    logic valid;
    logic [5:0] op;
    logic [2:0] rm;
    logic [4:0] rs1;
    logic [4:0] rs2;
    logic [4:0] rs3;
    logic [4:0] rd;
  } fp_uop_t;

  typedef enum logic [2:0] {
    SYS_NORMAL,
    SYS_FENCE,
    SYS_FENCE_I,
    SYS_TRANSLATION,
    SYS_CBO_CLEAN,
    SYS_CBO_INVAL,
    SYS_CBO_ZERO,
    SYS_WRS
  } system_kind_t;

  function automatic logic local_trap_csr(input logic [11:0] addr);
    case (addr)
      `RAPT_CSR_SSCRATC, `RAPT_CSR_SEPC___, `RAPT_CSR_STVEC__, `RAPT_CSR_SCAUSE_, `RAPT_CSR_STVAL__,
      `RAPT_CSR_MSCRATCH, `RAPT_CSR_MEPC___, `RAPT_CSR_MTVEC__, `RAPT_CSR_MCAUSE_, `RAPT_CSR_MTVAL__: return 1'b1;
      default: return 1'b0;
    endcase
  endfunction

  function automatic logic fast_read_csr(input logic [11:0] addr);
    case (addr)
      `RAPT_CSR_SCOUNTE, `RAPT_CSR_SENVCFG, `RAPT_CSR_SATP___, `RAPT_CSR_MCOUNTE,
      `RAPT_CSR_MCOUNTINHIBIT, `RAPT_CSR_MENVCFG, `RAPT_CSR_MHARTID__, `RAPT_CSR_MVENDORID,
      `RAPT_CSR_MARCHID__, `RAPT_CSR_IMPID____, `RAPT_CSR_MCONFIGPTR, `RAPT_CSR_MEDELEG,
      `RAPT_CSR_MIDELEG, `RAPT_CSR_MIE____, `RAPT_CSR_SIE____, `RAPT_CSR_CYCLE__,
      `RAPT_CSR_TIME___, `RAPT_CSR_MCYCLE_: return 1'b1;
      default: return local_trap_csr(addr);
    endcase
  endfunction

  typedef struct packed {
    logic valid;
    logic ecall;
    logic ebreak;
    logic fence_i;
    logic fence;
    logic mret;
    logic sret;
    logic [2:0] csr_csw;
    system_kind_t kind;
  } sys_uop_t;

  // Domain-owned payload. Queueing/rename/transport preserve this whole
  // record, and execution units interpret only their own sub-record.
  typedef struct packed {
    int_op_uop_t int_op;
    branch_uop_t branch;
    memory_uop_t memory;
    fp_uop_t fp;
    sys_uop_t sys;
`ifdef RAPT_V_EXTENSION
    logic vector, vset;
`endif
  } execution_payload_t;

  `RAPT_UOP_TYPE_PC(uop_t, xlen_t, pc_t, arch_reg_t, scheduling_t, execution_payload_t)

  // Decode faults carry either the raw instruction in imm or the fetch PC.
  // The second half of a straddling instruction can fault at pc + 2.
  // This projection deliberately reads only its payload fields.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic xlen_t uop_tval(input uop_t u);
    return `RAPT_UOP_TVAL(XLENPkg, u);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // The hit mask encodes both provider ranks. Keeping each counter also lets
  // a cold update train shorter matches. Retirement computes the write addresses.
  typedef struct packed {
    logic epoch;
    logic [2:0] hit;
    logic [2:0][2:0] ctr;
    logic [2:0] useful;
    logic [1:0] base;
  } tage_meta_t;

  typedef struct packed {
    logic [31:0] inst;
    pc_t pc, pnpc;
    tage_meta_t tage_meta;
    logic trap, predicted_taken, pair_head;
    logic auxiliary;
    logic [$clog2(`RAPT_PHT_SIZE)-1:0] auxiliary_index;
    logic [5:0] cause;
    logic fetch_tval_plus2;
  } fetch_slot_t;
  typedef struct packed {
    uop_t uop;
    pc_t pnpc;
    tage_meta_t tage_meta;
    xlen_t op1, op2;
    arch_reg_t rs1, rs2;
  } decoded_slot_t;

`ifdef RAPT_M_EXTENSION
`ifdef RAPT_M_FAST
  localparam bit MdqHandlesClmul = 1'b1;
`else
  localparam bit MdqHandlesClmul = 1'b0;
`endif
`else
  localparam bit MdqHandlesClmul = 1'b0;
`endif

  function automatic logic alu_is_clmul(input logic [5:0] op);
    return (op == `RAPT_ALU_CLMUL) || (op == `RAPT_ALU_CLMULH) || (op == `RAPT_ALU_CLMULR);
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic uop_is_mdq(input rapt_pkg::uop_t u);
    logic is_mdq_op;
    is_mdq_op = (u.execute.int_op.alu[5:3] == 3'b011) ||
        (MdqHandlesClmul && alu_is_clmul(u.execute.int_op.alu));
    return is_mdq_op
        && !u.execute.memory.store && !u.execute.memory.load && !u.execute.memory.atomic
        && !u.execute.sys.valid && !u.trap && !u.execute.sys.ecall && !u.execute.sys.ebreak
        && !u.execute.sys.mret && !u.execute.sys.sret && !u.execute.sys.fence_i
        && !u.execute.sys.fence
        && !u.execute.branch.conditional && !u.execute.branch.jump && !u.execute.branch.indirect
        && (u.execute.sys.csr_csw == '0);
  endfunction

  // FP loads/stores advertise ren/wen and remain in the IOQ. All other
  // scalar-FP operations execute through the independent FP issue queue.
  function automatic logic uop_is_fp_exec(input rapt_pkg::uop_t u);
    return FpuEnable && u.execute.fp.valid && !u.execute.memory.store && !u.execute.memory.load;
  endfunction

  // FP arithmetic has no immediate operand: reuse that storage for instruction
  // subencoding and precise illegal-rounding-mode tval. FP memory retains its
  // displacement; dependency decoding only needs its load/store opcode.
  function automatic logic [31:0] fp_instruction(input logic load, input logic store,
                                                 input logic [31:0] imm);
    return store ? 32'h27 : load ? 32'h07 : imm;
  endfunction

  // Architectural floating-point dependencies. f0 is an ordinary writable
  // register. Integer/FP transfers use the integer rename path for their GPR
  // operand/destination and this description for the floating-point side.
  function automatic logic fp_from_integer(input logic [5:0] op, input logic [31:0] inst);
    return op == `RAPT_FP_OP_FMV_W_X || op ==
    `RAPT_FP_OP_FMV_D_X
    || (op >= `RAPT_FP_OP_FCVT_S_W && op <= `RAPT_FP_OP_FCVT_S_LU) ||
        (op >= `RAPT_FP_OP_FCVT_D_W && op <= `RAPT_FP_OP_FCVT_D_LU) ||
        (op == `RAPT_FP_OP_ZFHMIN && inst[31:25] == 7'b1111010);
  endfunction

  function automatic logic fp_writes_register(input logic valid, input logic [5:0] op,
                                              input logic [31:0] inst);
    return valid && op != `RAPT_FP_OP_FSW && op !=
    `RAPT_FP_OP_FSD
    && op != `RAPT_FP_OP_FMV_X_W && op !=
    `RAPT_FP_OP_FMV_X_D
    && !(op >= `RAPT_FP_OP_FLE_S && op <= `RAPT_FP_OP_FCVT_LU_S) &&
        !(op >= `RAPT_FP_OP_FCVT_W_D && op <= `RAPT_FP_OP_FCVT_LU_D) && !(op ==
    `RAPT_FP_OP_ZFHMIN
    && (inst[6:0] == 7'b0100111 || inst[31:25] == 7'b1110010));
  endfunction

  // The vector-to-FPR move allocates the normal FP owner.
  function automatic logic vector_writes_fpr(input uop_t u);
`ifdef RAPT_V_EXTENSION
    return u.execute.vector && u.imm[6:0] == 7'h57 && u.imm[14:12] == 1
        && u.imm[31:26] == 6'h10 && u.imm[25] && u.imm[19:15] == 0;
`else
    return 1'b0;
`endif
  endfunction

  function automatic logic [2:0] fp_sources(input logic valid, input logic [5:0] op,
                                            input logic [31:0] inst);
    logic [2:0] sources;
    sources = '0;
    if (valid) begin
      if (op == `RAPT_FP_OP_FSW || op ==
          `RAPT_FP_OP_FSD
          || (op == `RAPT_FP_OP_ZFHMIN && inst[6:0] == 7'b0100111))
        sources[1] = 1'b1;
      else if (!(op == `RAPT_FP_OP_FLW || op ==
          `RAPT_FP_OP_FLD
          || (ZfaEnable && op == `RAPT_FP_OP_ZFA_SIMPLE && inst[31]) ||
              (op == `RAPT_FP_OP_ZFHMIN && inst[6:0] == 7'b0000111) || fp_from_integer(
              op, inst
          ))) begin
        sources[0] = 1'b1;
        sources[1] = (op >= `RAPT_FP_OP_FSGNJ_S && op <= `RAPT_FP_OP_FSGNJX_S)
            || (op >= `RAPT_FP_OP_FSGNJ_D && op <= `RAPT_FP_OP_FSGNJX_D)
            || (op >= `RAPT_FP_OP_FADD_S && op <= `RAPT_FP_OP_FEQ_S)
            || (op >= `RAPT_FP_OP_FLE_D && op <= `RAPT_FP_OP_FEQ_D)
            || (op >= `RAPT_FP_OP_FMADD_S && op <= `RAPT_FP_OP_FDIV_D);
        sources[2] = op >= `RAPT_FP_OP_FMADD_S && op <= `RAPT_FP_OP_FNMADD_D;
      end
    end
    return sources;
  endfunction

  // ALU-CSR-only: CSR / system / trap semantics live exclusively in that pipe.
  // (Conditional branches are checked separately and win: a trap-marked
  // branch resolves on the Branch pipe as before, with trap info already in the
  // ROB from dispatch.)
  function automatic logic uop_requires_alu_csr(input rapt_pkg::uop_t u);
`ifdef RAPT_V_EXTENSION
    if (u.execute.vector || u.execute.vset) return 1'b1;
`endif
    return u.execute.sys.valid || u.trap || u.execute.sys.ecall || u.execute.sys.ebreak
        || u.execute.sys.mret || u.execute.sys.sret || (u.execute.sys.csr_csw != '0);
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  // Count (including W forms), carry-less multiply, and Zkn crypto ops exist
  // only on the system port, separate from serializing CSR semantics.
  function automatic logic alu_requires_system_port(input logic [5:0] op);
    return (op == `RAPT_ALU_CLZ_) || (op == `RAPT_ALU_CTZ_) || (op == `RAPT_ALU_CPOP)
        || (ZknEnable && op == `RAPT_ALU_ZKN)
        || (!MdqHandlesClmul && alu_is_clmul(op));
  endfunction

  // Decode policy is centralized here, not replicated by queues or router.
  function automatic scheduling_t schedule_uop(input uop_t u);
    scheduling_t result;
    if ((u.execute.memory.store || u.execute.memory.load) && !u.trap) result.domain = DOMAIN_MEMORY;
    else if (uop_is_mdq(u)) result.domain = DOMAIN_MULDIV;
    else if (uop_is_fp_exec(u)) result.domain = DOMAIN_FLOAT;
    else if (u.execute.branch.conditional) result.domain = DOMAIN_BRANCH;
    else result.domain = DOMAIN_INTEGER;
    result.issue_ports = IntegerAluPortMask;
    if (uop_requires_alu_csr(u) || alu_requires_system_port(u.execute.int_op.alu))
      result.issue_ports = IntegerSystemPortMask;
    return result;
  endfunction

  `RAPT_DISPATCH_SLOT_TYPE(dispatch_slot_t, uop_t, xlen_t, phys_reg_t, rob_index_t,
                           rob_generation_t, CoreConfig.completion_dependencies)

  // The scheduler transports the uop intact; only operand readiness and
  // operand values belong to the scheduler. New execution payload fields do
  // not require another set of IQ registers or field-by-field assignments.
  `RAPT_ISSUE_PACKET_TYPE(issue_packet_t, uop_t, xlen_t, phys_reg_t, rob_index_t, rob_generation_t)

  typedef struct packed {
    logic [XLENPkg-1:0] op1;
    logic [XLENPkg-1:0] op2;

    logic [PLENPkg-1:0] pr1;
    logic [PLENPkg-1:0] pr2;
    logic [PLENPkg-1:0] prd;
    logic [PLENPkg-1:0] prs;
  } prd_t;

  // ROB entry state
  typedef enum logic [1:0] {
    ROB_CM = 2'b00,  // Committed / empty
    ROB_WB = 2'b01,  // Written back, waiting to commit
    ROB_EX = 2'b10,  // Accepted by an execution-domain queue
    ROB_DP = 2'b11   // Allocated, pending execution-domain dispatch
  } rob_state_t;

  // ROB entry: mutable retirement state. Immutable uops remain in the
  // ROB-owned uop_pl array and are not read by execution units.
  typedef struct packed {
    // Physical register mapping
    logic [PLENPkg-1:0] prd;
    logic [PLENPkg-1:0] prs;

    // Architectural register
    logic [RLENPkg-1:0] rd;
    rob_state_t         state;
    rob_generation_t    generation;

    // Branch / jump resolution (WB-written)
    logic               btaken;
`ifdef RAPT_ROB_NPC_SHADOW
    // Verification witness only; functional retirement reconstructs this value.
    logic [PcBitsPkg-1:1] npc;
`endif
    // 1-bit BPU mispredict flag (dispatch-init 0; WB sets when computed
    // npc != predicted pnpc). Replaces an XLEN-wide `pnpc` field that was
    // only ever consumed for the `npc != pnpc` comparison at commit.
    logic               mispredict;

    // Memory
    logic               wen;
    // Store payload belongs to the unified SQ, not the retirement record.

    // CSR (WB-written)
    logic               csr_wen;
    logic               fp_flags_valid;
    logic [4:0]         fp_flags;

    // Trap (WB-mutable by EXU port-A and IOQ)
    logic               trap;

    // Difftest
    logic difftest_skip;
  } rob_entry_t;

  // Shared address classification functions for L1I/L1D
  // NPC AXI decode/backing memory and the supported LiteX board defaults
  // implement an 8 KiB SRAM. Do not grant PMAs to the old 64 KiB decode tail.
  localparam logic [31:0] SramBase  = 32'h0f000000;
  localparam logic [31:0] SramBytes = 32'h00002000;
  // Platform override; NPC and other boards retain their 256 MiB PMEM map.
`ifdef RAPT_PMEM_MB
  localparam logic [63:0] PmemBytes = 64'(unsigned'(`RAPT_PMEM_MB)) << 20;
`elsif RAPT_PMEM_BYTES
  localparam logic [63:0] PmemBytes = 64'(unsigned'(`RAPT_PMEM_BYTES));
`else
  localparam logic [63:0] PmemBytes = 64'h10000000;
`endif
  localparam logic [63:0] PmemEnd = 64'h80000000 + 64'(PmemBytes);
  // One physical-region table. Endpoints are exclusive and wide enough for
  // the 2 GiB PMEM window ending at 0x1_0000_0000.
  typedef struct packed {
    logic mapped, cacheable, writable, mmio_skip, plic_width32, pmem;
  } pma_attr_t;
  typedef struct packed {
    logic [63:0] base_addr, end_addr;
    pma_attr_t attrs;
    logic enabled;
  } pma_region_t;
  localparam pma_attr_t PmaMapped = 6'b100000, PmaCacheable = 6'b010000,
      PmaWritable = 6'b001000, PmaMmioSkip = 6'b000100, PmaPlicWidth32 = 6'b000010,
      PmaPmem = 6'b000001;
  localparam int PmaRegionCount = 14;
  // Preserve the established mapped/cacheable reduction order. The constant
  // interval union below accepts unsorted rows; MMIO uses ascending bounds.
  localparam bit LegacySdramEnabled = PmemBytes < 64'h80000000;
  // verilog_format: off
  localparam pma_region_t PmaRegions[PmaRegionCount] = '{
      // finisher
      '{64'h00100000, 64'h00101000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},
      '{64'h02000000, 64'h020c0000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},  // CLINT
      // PLIC
      '{64'h0c000000, 64'h0d000000, PmaMapped | PmaWritable | PmaMmioSkip | PmaPlicWidth32, 1'b1},
      // SRAM
      '{64'(SramBase), 64'(SramBase + SramBytes), PmaMapped | PmaCacheable | PmaWritable, 1'b1},
      // simulator peripherals
      '{64'h10000000, 64'h10011000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},
      // No backing target in sim/csrc/mem, NEMU device maps or LiteX. Preserve
      // the historical mapped tail without difftest skip pending a map change.
      '{64'h10011000, 64'h10012000, PmaMapped | PmaWritable, 1'b1},
      '{64'h20000000, 64'h20010000, PmaMapped | PmaCacheable, 1'b1},  // MROM
      '{64'h21000000, 64'h21200000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},  // VGA
      '{64'h30000000, 64'h40000000, PmaMapped | PmaCacheable, 1'b1},  // flash
      // PCIe ECAM, SDHCI and PCIe MMIO BAR aperture (NVMe / VirtIO-PCI)
      '{64'h41000000, 64'h60000000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},
      // LiteX CSR banks
      '{64'h11000000, 64'h12000000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},
      // LiteEth packet SRAM
      '{64'h18000000, 64'h19000000, PmaMapped | PmaWritable | PmaMmioSkip, 1'b1},
      '{64'h80000000, PmemEnd, PmaMapped | PmaCacheable | PmaWritable | PmaPmem, 1'b1},  // PMEM
      // legacy simulator SDRAM (at 2 GiB and above PMEM already covers it)
      '{64'ha0000000, 64'ha2000000, PmaMapped | PmaCacheable | PmaWritable, LegacySdramEnabled}
  };
  // verilog_format: on

  localparam int PmaAddrW = `RAPT_PADDR_BITS;

  function automatic logic pma_regions_valid();
    for (int r = 0; r < PmaRegionCount; r++) begin
      if (PmaRegions[r].base_addr >= PmaRegions[r].end_addr
          || PmaRegions[r].end_addr > (64'd1 << PmaAddrW))
        return 1'b0;
      // Writable is mapped minus readonly, so overlapping rows must agree.
      for (int q = 0; q < r; q++) begin
        if (PmaRegions[r].enabled && PmaRegions[q].enabled
            && PmaRegions[r].base_addr < PmaRegions[q].end_addr
            && PmaRegions[q].base_addr < PmaRegions[r].end_addr
            && PmaRegions[r].attrs.writable != PmaRegions[q].attrs.writable)
          return 1'b0;
      end
      if (PmaRegions[r].base_addr[2:0] != 0 || PmaRegions[r].end_addr[2:0] != 0) return 1'b0;
      if ((PmaRegions[r].attrs.mmio_skip || PmaRegions[r].attrs.cacheable
          || PmaRegions[r].attrs.writable)
          && !PmaRegions[r].attrs.mapped)
        return 1'b0;
    end
    return 1'b1;
  endfunction
  localparam bit PmaRegionsValid = pma_regions_valid();

  typedef struct packed {
    logic [PmaAddrW-1:0] base_addr;
    logic [PmaAddrW:0] end_addr;
    logic pmem;
  } pma_interval_t;
  typedef struct packed {
    int count;
    pma_interval_t [PmaRegionCount-1:0] intervals;
  } pma_ranges_t;

  // Constant-only interval union. Expand each selected row to its connected
  // component, including adjacent rows, then emit only its first table member.
  // Repeated expansion handles arbitrary order and transitive overlaps.
  function automatic pma_ranges_t pma_ranges(input pma_attr_t attr, input pma_attr_t exclude);
    pma_ranges_t ranges;
    logic [63:0] lo, hi;
    logic prior, pmem;
    pma_interval_t swap_interval;
    ranges = '0;
    for (int r = 0; r < PmaRegionCount; r++) begin
      if (PmaRegions[r].enabled && |(PmaRegions[r].attrs & attr)
          && !(|(PmaRegions[r].attrs & exclude))) begin
        lo = PmaRegions[r].base_addr;
        hi = PmaRegions[r].end_addr;
        pmem = PmaRegions[r].attrs.pmem;
        for (int pass = 0; pass < PmaRegionCount; pass++) begin
          for (int q = 0; q < PmaRegionCount; q++) begin
            if (PmaRegions[q].enabled && |(PmaRegions[q].attrs & attr)
                && !(|(PmaRegions[q].attrs & exclude))
                && PmaRegions[q].base_addr <= hi && PmaRegions[q].end_addr >= lo) begin
              if (PmaRegions[q].base_addr < lo) lo = PmaRegions[q].base_addr;
              if (PmaRegions[q].end_addr > hi) hi = PmaRegions[q].end_addr;
              pmem |= PmaRegions[q].attrs.pmem;
            end
          end
        end
        prior = 1'b0;
        for (int q = 0; q < r; q++) begin
          if (PmaRegions[q].enabled && |(PmaRegions[q].attrs & attr)
              && !(|(PmaRegions[q].attrs & exclude))
              && PmaRegions[q].base_addr >= lo && PmaRegions[q].base_addr < hi)
            prior = 1'b1;
        end
        if (!prior) begin
          ranges.intervals[ranges.count] = '{PmaAddrW'(lo), (PmaAddrW + 1)'(hi), pmem};
          ranges.count++;
        end
      end
    end
    if (attr.mmio_skip) begin
      for (int r = 0; r < ranges.count; r++) begin
        for (int q = r + 1; q < ranges.count; q++) begin
          if (ranges.intervals[q].base_addr < ranges.intervals[r].base_addr) begin
            swap_interval = ranges.intervals[r];
            ranges.intervals[r] = ranges.intervals[q];
            ranges.intervals[q] = swap_interval;
          end
        end
      end
    end
    return ranges;
  endfunction
  localparam pma_ranges_t PmaAttrRanges[6] = '{
      pma_ranges(PmaMapped, '0),
      pma_ranges(PmaCacheable, '0),
      pma_ranges(PmaWritable, '0),
      pma_ranges(PmaMmioSkip, '0),
      pma_ranges(PmaPlicWidth32, '0),
      pma_ranges(PmaPmem, '0)
  };
  localparam pma_ranges_t PmaReadonlyRanges = pma_ranges(PmaMapped, PmaWritable);

  function automatic logic pma_in_ranges(input logic [PmaAddrW-1:0] addr, input pma_ranges_t ranges,
                                         input logic upper_valid);
    logic hit;
    pma_in_ranges = 1'b0;
    for (int r = 0; r < PmaRegionCount; r++) begin
      if (r < ranges.count) begin
        hit = addr >= ranges.intervals[r].base_addr
            && (ranges.intervals[r].end_addr[PmaAddrW]
                || addr < ranges.intervals[r].end_addr[PmaAddrW-1:0]);
        // Preserve the nested addr_in_pmem upper-half guard used by the
        // legacy mapped/cacheable decode, including its sharing with PMEM checks.
        if (ranges.intervals[r].pmem) hit = upper_valid && hit;
        pma_in_ranges = pma_in_ranges || hit;
      end
    end
  endfunction

  // Upper-half policy belongs to the caller: device-width capability has
  // always inspected the canonical low address even for invalid upper bits.
  function automatic logic pma_has_attr(input logic [PmaAddrW-1:0] addr, input pma_attr_t attr,
                                        input logic upper_valid);
    case (attr)
      PmaMapped: return pma_in_ranges(addr, PmaAttrRanges[0], upper_valid);
      PmaCacheable: return pma_in_ranges(addr, PmaAttrRanges[1], upper_valid);
      PmaWritable: return pma_in_ranges(addr, PmaAttrRanges[2], upper_valid);
      PmaMmioSkip: return pma_in_ranges(addr, PmaAttrRanges[3], upper_valid);
      PmaPlicWidth32: return pma_in_ranges(addr, PmaAttrRanges[4], upper_valid);
      PmaPmem: return pma_in_ranges(addr, PmaAttrRanges[5], upper_valid);
      default: begin
        pma_has_attr = 1'b0;
        for (int a = 0; a < 6; a++) begin
          if (attr[5-a])
            pma_has_attr = pma_has_attr || pma_in_ranges(addr, PmaAttrRanges[a], upper_valid);
        end
      end
    endcase
  endfunction

  function automatic logic [XLENPkg-1:0] canonical_addr(input logic [XLENPkg-1:0] addr);
    if (XLENPkg == 64) begin
      if (PmaAddrW == 32) return XLENPkg'({32'b0, addr[31:0]});
      return XLENPkg'(addr[PmaAddrW-1:0]);
    end
    return addr;
  endfunction

  // The implemented physical map spans PmaAddrW bits. RV64 code may present
  // addresses either zero-extended (within PmaAddrW) or with an all-ones
  // upper 32-bit half (from sign-extending LUI). Do not truncate arbitrary
  // upper bits into valid PMEM requests.
  function automatic logic addr_upper_valid(input logic [XLENPkg-1:0] addr);
    logic [XLENPkg-1:0] zero_extended;
    logic [XLENPkg-1:0] ones_extended;
    zero_extended = XLENPkg'(addr[PmaAddrW-1:0]);
    ones_extended = XLENPkg'({32'hffff_ffff, addr[31:0]});
    return (addr == zero_extended) || (addr == ones_extended);
  endfunction

  // Identity translation has two accepted encodings of the 32-bit map.
  // Merge those aliases before tags/PMP/forwarding, but preserve invalid
  // upper bits so the PMA check cannot turn an invalid address into memory.
  function automatic logic [XLENPkg-1:0] canonical_paddr(input logic [XLENPkg-1:0] addr);
    if (XLENPkg == 64 && PmaAddrW > 32 && addr == XLENPkg'({32'hffff_ffff, addr[31:0]}))
      return XLENPkg'({32'h0000_0000, addr[31:0]});
    return addr_upper_valid(addr) ? canonical_addr(addr) : addr;
  endfunction

  function automatic logic addr_in_pmem(input logic [XLENPkg-1:0] addr);
    return addr_upper_valid(addr) && pma_has_attr(addr[PmaAddrW-1:0], PmaPmem, 1'b1);
  endfunction

  // Both ends of an inclusive burst must belong to the same backing RAM.
  function automatic logic refill_ram_span(input logic [XLENPkg-1:0] first,
                                           input logic [XLENPkg-1:0] last);
    logic [XLENPkg-1:0] first_pa, last_pa;
    logic pmem, sdram;
    first_pa = canonical_addr(first);
    last_pa = canonical_addr(last);
    pmem = addr_in_pmem(first) && addr_in_pmem(last);
    sdram = LegacySdramEnabled && addr_upper_valid(first) && addr_upper_valid(last)
        && first_pa >= XLENPkg'('ha0000000) && last_pa < XLENPkg'('ha2000000);
    return first_pa <= last_pa && (pmem || sdram);
  endfunction

  function automatic logic addr_cacheable(input logic [XLENPkg-1:0] addr);
    return addr_upper_valid(addr) &&
        pma_has_attr(addr[PmaAddrW-1:0], PmaCacheable, addr_upper_valid(addr));
  endfunction

  // True when base + any signed 12-bit immediate stays inside cacheable PMEM.
  function automatic logic addr_pmem_offset_safe(input logic [XLENPkg-1:0] base);
    addr_pmem_offset_safe = 1'b0;
    for (int r = 0; r < PmaRegionCount; r++) begin
      addr_pmem_offset_safe |= PmaRegions[r].enabled && PmaRegions[r].attrs.pmem
          && addr_upper_valid(base) && 64'(canonical_addr(base)) >= PmaRegions[r].base_addr +
          64'h800 && 64'(canonical_addr(base)) < PmaRegions[r].end_addr - 64'h800;
    end
  endfunction

  // Physical execute PMA for this platform: RAM/ROM/flash support fetch;
  // device regions do not. PBMT changes access type, not this capability.
  // The executable regions currently coincide with the cacheable map.
  function automatic logic addr_executable(input logic [XLENPkg-1:0] addr,
                                           input logic [3:0] size_m1);
    logic [XLENPkg:0] last_addr;
    last_addr = {1'b0, canonical_addr(addr)} + (XLENPkg + 1)'(size_m1);
    return (size_m1 == 1 || size_m1 == 3) && addr_cacheable(
        addr
    ) && !last_addr[XLENPkg] && addr_cacheable(
        last_addr[XLENPkg-1:0]
    );
  endfunction

  // Platform PMA for implicit page-table reads. The RAM/ROM/flash regions
  // listed by addr_cacheable support PTE reads; device regions do not.
  // This is a physical capability, independent of a leaf's PBMT and PMP.
  // Check the whole naturally aligned Sv32/Sv39 PTE before issuing a read.
  function automatic logic addr_ptw_readable(input logic [XLENPkg-1:0] addr,
                                             input logic [3:0] size_m1);
    logic [XLENPkg:0] last_addr;
    last_addr = {1'b0, canonical_addr(addr)} + (XLENPkg + 1)'(size_m1);
    return (size_m1 == 3 || size_m1 == 7) && ((addr & XLENPkg'(size_m1)) == 0) && addr_cacheable(
        addr
    ) && !last_addr[XLENPkg] && addr_cacheable(
        last_addr[XLENPkg-1:0]
    );
  endfunction

  // AXI4 memory type: Normal WB R/W allocate for cacheable PMA,
  // Normal non-cacheable/non-bufferable for NC, Device non-bufferable for IO.
  // This encodes transaction attributes, not PMP or supported-access PMAs.
  function automatic logic [3:0] axi_cache_attr(input logic [XLENPkg-1:0] addr,
                                                input logic [1:0] pbmt);
    case (pbmt)
      2'b00: return addr_cacheable(addr) ? 4'b1111 : 4'b0000;
      2'b01: return 4'b0010;
      default: return 4'b0000;
    endcase
  endfunction

  // Any physical address that corresponds to a real bus target
  // (cacheable memory or MMIO).  Accesses outside of this predicate
  // are unmapped and must raise an access-fault trap to mimic sail /
  // real-hardware bus-error behaviour.
  function automatic logic addr_mapped(input logic [XLENPkg-1:0] addr);
    return addr_upper_valid(addr) &&
        pma_has_attr(addr[PmaAddrW-1:0], PmaMapped, addr_upper_valid(addr));
  endfunction

  // Device PMA is independent of page-based cache/order overrides. Physical
  // register accesses must be naturally aligned; ordinary RAM/ROM accesses
  // keep their existing misaligned support and span permission checks.
  function automatic logic addr_device(input logic [XLENPkg-1:0] addr);
    return addr_mapped(addr) && !addr_cacheable(addr);
  endfunction

  // Supported architectural transfer width, independent of fragment size,
  // mapping permission and PBMT. PLIC registers accept aligned 32-bit accesses.
  // Other device widths retain their existing policy pending region audit.
  function automatic logic addr_device_width_capable(input logic [XLENPkg-1:0] addr,
                                                     input logic [3:0] original_size_m1);
    logic [PmaAddrW-1:0] a;
    a = PmaAddrW'(canonical_addr(addr));
    return !pma_has_attr(a, PmaPlicWidth32, 1'b1) || (original_size_m1 == 4'd3 && a[1:0] == 2'b00);
  endfunction

  // ROM and the memory-mapped flash image are physically read-only.
  // Device register write/size capabilities are a separate PMA contract;
  // this predicate does not imply atomic or reservation support.
  function automatic logic addr_writable(input logic [XLENPkg-1:0] addr);
    logic writable;
    writable = addr_mapped(addr);
    for (int r = 0; r < PmaRegionCount; r++) begin
      if (r < PmaReadonlyRanges.count)
        writable = writable && !(addr[PmaAddrW-1:0] >= PmaReadonlyRanges.intervals[r].base_addr
            && (PmaReadonlyRanges.intervals[r].end_addr[PmaAddrW]
                || addr[PmaAddrW-1:0] < PmaReadonlyRanges.intervals[r].end_addr[PmaAddrW-1:0]));
    end
    return writable;
  endfunction

  // Ordinary data span mapping/permission check. This does not grant device
  // transfer-size, atomic, or block-zero capabilities. Check every byte so
  // a mapped starting address cannot authorize access through a hole.
  // Eight is the no-fault sentinel; otherwise return the first denied byte.
  function automatic logic [3:0] addr_data_span_fault_offset(
      input logic [XLENPkg-1:0] addr, input logic [3:0] size_m1, input logic store_access);
    logic [XLENPkg:0] next_block;
    logic [3:0] boundary_offset;
    logic first_ok, next_ok;
    // Every region boundary in addr_mapped/addr_writable is aligned to at
    // least eight bytes. A scalar span of at most eight bytes therefore
    // visits at most two permission-homogeneous blocks. Decode each block
    // once instead of replicating the full map and an XLEN adder per byte.
    // Keep the bytewise equivalence proof when changing the physical map.
    boundary_offset = 4'd8 - {1'b0, addr[2:0]};
    next_block = {1'b0, canonical_addr(addr) & ~XLENPkg'(7)} + (XLENPkg+1)'(8);
    first_ok = store_access ? addr_writable(canonical_addr(addr)) :
        addr_mapped(canonical_addr(addr));
    next_ok = !next_block[XLENPkg] && (store_access ? addr_writable(next_block[XLENPkg-1:0]) :
                                       addr_mapped(next_block[XLENPkg-1:0]));
    if (!addr_upper_valid(addr) || size_m1 > 7 || !first_ok) return 4'd0;
    if (boundary_offset <= size_m1 && !next_ok) return boundary_offset;
    return 4'd8;
  endfunction

  function automatic logic addr_data_span_capable(
      input logic [XLENPkg-1:0] addr, input logic [3:0] size_m1, input logic store_access);
    return addr_data_span_fault_offset(addr, size_m1, store_access) == 8;
  endfunction

  // Block zero is a distinct supported-access PMA. Ordinary device writes
  // do not authorize expansion into an entire cache block of register writes.
  // PBMT may change a RAM access type without removing this capability.
  function automatic logic addr_zero_capable(input logic [XLENPkg-1:0] addr);
    logic [XLENPkg-1:0] base_addr, last_addr;
    base_addr = canonical_addr(addr) & ~XLENPkg'(63);
    last_addr = base_addr + XLENPkg'(63);
    return addr_upper_valid(
        addr
    ) && addr_cacheable(
        base_addr
    ) && addr_writable(
        base_addr
    ) && addr_cacheable(
        last_addr
    ) && addr_writable(
        last_addr
    );
  endfunction

  // This platform supports AMOArithmetic and LR/SC only in writable RAM.
  // Capability is independent of a leaf's PBMT and does not itself prove
  // RsrvEventual progress or coherence with external bus masters.
  function automatic logic addr_atomic_capable(input logic [XLENPkg-1:0] addr,
                                               input logic [3:0] size_m1);
    logic [XLENPkg:0] last_addr;
    last_addr = {1'b0, canonical_addr(addr)} + (XLENPkg + 1)'(size_m1);
    return (size_m1 == 3 || (XLENPkg == 64 && size_m1 == 7))
        && ((addr & XLENPkg'(size_m1)) == 0) && !last_addr[XLENPkg]
        && addr_cacheable(
        addr
    ) && addr_writable(
        addr
    ) && addr_cacheable(
        last_addr[XLENPkg-1:0]
    ) && addr_writable(
        last_addr[XLENPkg-1:0]
    );
  endfunction

  // MMIO regions for difftest skip (not modelled in reference ISS)
  function automatic logic addr_mmio(input logic [XLENPkg-1:0] addr);
    return addr_upper_valid(addr) && pma_has_attr(addr[PmaAddrW-1:0], PmaMmioSkip, 1'b1);
  endfunction

  // Zero-tag operand encoding used when decode emits selectors instead of
  // values (rapt_decode_slot DerivedConstants). The decode table only uses
  // op1 in {0, pc, imm, CSR uimm} and op2 in {0, imm}.
  localparam logic [1:0] OpConstZero = 2'd0, OpConstPc = 2'd1, OpConstImm = 2'd2,
      OpConstUimm = 2'd3;
  // Selectors retain the operand-width API; only the encoded low bits matter.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [XLENPkg-1:0] derive_op1(input logic [XLENPkg-1:0] selector,
                                                    input pc_t pc, input logic [31:0] imm,
                                                    input logic [4:0] uimm);
    case (selector[1:0])
      OpConstPc: return `RAPT_PC_SEXT(XLENPkg, pc);
      OpConstImm: return XLENPkg'($signed(imm));
      OpConstUimm: return XLENPkg'(uimm);
      default: return '0;
    endcase
  endfunction
  function automatic logic [XLENPkg-1:0] derive_op2(input logic [XLENPkg-1:0] selector,
                                                    input logic [31:0] imm);
    return selector[0] ? XLENPkg'($signed(imm)) : '0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  // CSR address validity check - returns 1 if the CSR address is legal.
  // Extend this function when adding new CSR registers.
  function automatic logic csr_addr_valid(input logic [11:0] addr, input int xlen);
    if (addr >= 12'h7a0 && addr <= 12'h7a5) return 1'b1;
    // RV64 packs eight PMP entries per even pmpcfg CSR; odd encodings do
    // not exist. All sixteen implemented pmpaddr CSRs exist at either XLEN.
    if (addr >= `RAPT_CSR_PMPCFG0 && addr <= `RAPT_CSR_PMPCFG3) return xlen == 32 || !addr[0];
    if (addr >= `RAPT_CSR_PMPADDR0 && addr <= `RAPT_CSR_PMPADDR15) return 1'b1;
    if (addr == `RAPT_CSR_MSTATUSH || addr == (`RAPT_CSR_MENVCFGH) || addr == `RAPT_CSR_STIMECMPH)
      return xlen == 32;
    if (SscofpmfEnable) begin
      if (addr == `RAPT_CSR_SCOUNTOVF) return 1'b1;
      if (xlen == 32 && addr >= `RAPT_CSR_MHPMEVENT3H && addr <= `RAPT_CSR_MHPMEVENT31H)
        return 1'b1;
    end
    if (SmstateenEnable) begin
      if (addr >= `RAPT_CSR_SSTATEEN0 && addr <= `RAPT_CSR_SSTATEEN3) return 1'b1;
      if (addr >= `RAPT_CSR_MSTATEEN0 && addr <= `RAPT_CSR_MSTATEEN3) return 1'b1;
      if (xlen == 32 && addr >= `RAPT_CSR_MSTATEEN0H && addr <= `RAPT_CSR_MSTATEEN3H) return 1'b1;
      if (HypervisorEnable && xlen == 64
          && addr >= `RAPT_CSR_HSTATEEN0 && addr <= `RAPT_CSR_HSTATEEN3)
        return 1'b1;
    end
    if (HypervisorEnable && xlen == 64) begin
      case (addr)
        `RAPT_CSR_VSSTATUS, `RAPT_CSR_VSIE_____, `RAPT_CSR_VSTVEC___, `RAPT_CSR_VSSCRATCH,
        `RAPT_CSR_VSEPC____, `RAPT_CSR_VSCAUSE__, `RAPT_CSR_VSTVAL___, `RAPT_CSR_VSIP_____,
        `RAPT_CSR_VSTIMECMP, `RAPT_CSR_VSATP____, `RAPT_CSR_HSTATUS, `RAPT_CSR_HEDELEG,
        `RAPT_CSR_HIDELEG, `RAPT_CSR_HIE____, `RAPT_CSR_HTIMEDELTA, `RAPT_CSR_HCOUNTEREN,
        `RAPT_CSR_HGEIE, `RAPT_CSR_HENVCFG, `RAPT_CSR_HTVAL, `RAPT_CSR_HIP____,
        `RAPT_CSR_HVIP___, `RAPT_CSR_HTINST, `RAPT_CSR_HGATP, `RAPT_CSR_HGEIP,
        `RAPT_CSR_MTINST, `RAPT_CSR_MTVAL2:
          return 1'b1;
        default: begin
        end
      endcase
    end
    // Zihpm zero-counter implementation: all standard machine/user counter
    // and event-selector CSRs exist and read zero.  RV32 additionally exposes
    // the high-half aliases; those encodings remain illegal in RV64.
    if (addr >= `RAPT_CSR_MHPMCOUNTER3 && addr <= `RAPT_CSR_MHPMCOUNTER31) return 1'b1;
    if (addr >= `RAPT_CSR_MHPMEVENT3 && addr <= `RAPT_CSR_MHPMEVENT31) return 1'b1;
    if (addr >= `RAPT_CSR_HPMCOUNTER3 && addr <= `RAPT_CSR_HPMCOUNTER31) return 1'b1;
    if (xlen == 32 && addr >= (`RAPT_CSR_MHPMCOUNTER3H) && addr <= `RAPT_CSR_MHPMCOUNTER31H)
      return 1'b1;
    if (xlen == 32 && addr >= (`RAPT_CSR_HPMCOUNTER3H) && addr <= `RAPT_CSR_HPMCOUNTER31H)
      return 1'b1;
    if (xlen == 32 && (addr == `RAPT_CSR_MCYCLEH || addr == (`RAPT_CSR_CYCLEH_)
        || addr == `RAPT_CSR_TIMEH__ || addr == (`RAPT_CSR_MINSTRETH)
        || addr == `RAPT_CSR_INSTRETH))
      return 1'b1;
    case (addr)
      `RAPT_CSR_FFLAGS, `RAPT_CSR_FRM, `RAPT_CSR_FCSR: return FpuEnable;
      // Supervisor-level CSRs
      `RAPT_CSR_SSTATUS,  `RAPT_CSR_SIE____,  `RAPT_CSR_STVEC__,  `RAPT_CSR_SCOUNTE,
      `RAPT_CSR_SENVCFG,
      `RAPT_CSR_SSCRATC,  `RAPT_CSR_SEPC___,  `RAPT_CSR_SCAUSE_,  `RAPT_CSR_STVAL__,
      `RAPT_CSR_SIP____,  `RAPT_CSR_STIMECMP, `RAPT_CSR_SATP___,
      // Machine Trap Setup
      `RAPT_CSR_MSTATUS,  `RAPT_CSR_MISA___,  `RAPT_CSR_MEDELEG,  `RAPT_CSR_MIDELEG,
      `RAPT_CSR_MIE____,  `RAPT_CSR_MTVEC__,  `RAPT_CSR_MCOUNTE,  `RAPT_CSR_MCOUNTINHIBIT,
      `RAPT_CSR_MENVCFG,
      `RAPT_CSR_MBERR_STATUS, `RAPT_CSR_MBERR_ADDR,
      // Machine Trap Handling
      `RAPT_CSR_MSCRATCH, `RAPT_CSR_MEPC___,  `RAPT_CSR_MCAUSE_,  `RAPT_CSR_MTVAL__,
      `RAPT_CSR_MIP____,
      // Machine Counters
      `RAPT_CSR_MCYCLE_, `RAPT_CSR_CYCLE__, `RAPT_CSR_TIME___,
      `RAPT_CSR_MINSTRET, `RAPT_CSR_INSTRET_,
      // Machine Information
      `RAPT_CSR_MVENDORID, `RAPT_CSR_MARCHID__, `RAPT_CSR_IMPID____,
      `RAPT_CSR_MHARTID__, `RAPT_CSR_MCONFIGPTR:
      return 1'b1;
      default: return 1'b0;
    endcase
  endfunction

endpackage
