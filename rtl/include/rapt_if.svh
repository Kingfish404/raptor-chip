/* verilator lint_off DECLFILENAME */
`ifndef RAPT_IF_SVH
`define RAPT_IF_SVH
`include "rapt.svh"
`include "rapt_ifu_if.svh"
`include "rapt_idu_if.svh"
`include "rapt_rnu_if.svh"
`include "rapt_recovery_if.svh"
`include "rapt_debug_if.svh"
`include "rapt_rou_if.svh"
`include "rapt_dpu_if.svh"
`include "rapt_eu_if.svh"
`include "rapt_lsu_if.svh"

/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off UNUSEDPARAM */
/* verilator lint_off UNDRIVEN */

// lsu to l1d interface
interface lsu_l1d_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN
);
  logic [XLEN-1:0] raddr;
  rapt_pkg::mem_context_t rcontext;
  logic [4:0] ralu;
  logic rvalid;
  // Probe checks permissions without reading the target; precise stores wait
  // for the final write response instead of an early posted acknowledgement.
  logic rprobe, rnonidempotent, wprecise, wdebug;
  // An aligned vector pair uses the ordinary low word and one adjacent word.
  // A read without rpair_hit returns only the low word. A rejected store
  // (wpair_retry) has no effect on either word and never reaches the bus.
  logic rpair, rpair_hit, wpair, wpair_retry;
  logic [63:0] rdata_hi, wdata_hi;
  logic idle;  // No L1D owner, PTW, maintenance, or incoming request.
  // Original architectural alignment, preserved across aligned split beats.
  logic rmisaligned;
  // Split read: permission/PMA footprint within the aligned data beat.
  logic rcheck_valid;
  logic [2:0] rcheck_offset;
  logic [3:0] rcheck_size_m1;
  // Original architecture width for split requests (rcheck_valid).
  logic [3:0] rorig_size_m1;
  logic atomic_lock;
  logic ordered;
  logic [11:0] rpc_hash;
`ifdef RAPT_H_EXTENSION
  logic rguest;
  logic rexec;
  logic [1:0] rpbmt;
  logic [XLEN-1:2] gpaddr;
  logic gptw;
`endif

  logic [XLEN-1:0] rdata;
  logic trap;
  logic [XLEN-1:0] cause;
  logic difftest_skip;
  logic rready;

  // Release the held read without completion or device side effects.
  // Mutually exclusive with rready; retry this instruction with ordered=1.
  logic rretry;
  logic replay_allowed;  // Only complete, non-atomic loads may release ownership.
  logic rmiss, miss_wake;  // Miss replay, distinct from ordered MMIO retry.

  // Hit-under-miss B channel (Phase A2, RAPT_LSU_HUM): a second best-effort
  // load request served ONLY from the cache while the A channel waits on a
  // miss refill (LD_D).  Held-request protocol like A; completes on a clean
  // cacheable hit, otherwise simply never fires rready_b (the load retries
  // via A later, where traps/PMP are raised).  No trap/cause on B.
  logic [XLEN-1:0] raddr_b;
  rapt_pkg::mem_context_t rcontext_b;
  logic [4:0] ralu_b;
  logic rvalid_b;
  logic [XLEN-1:0] rdata_b;
  logic rready_b;
  // Best-effort probe rejected without completing the load. The IOQ releases
  // B ownership and leaves the entry eligible for the precise A path.
  logic rretry_b;

  logic [XLEN-1:0] waddr;
  // Translation attribute of this committed store beat, held with its PA.
  logic [1:0] wpbmt;
  // Unshifted byte-enable mask.  Eight bits are required for arbitrary
  // RV64 misaligned-store spill sizes (for example, 5--7 bytes of SD).
  logic [7:0] walu;
  logic wzero;  // One aligned 64-byte ZERO descriptor; wready means final B.
  logic wvalid;
  logic [XLEN-1:0] wdata;
  logic wready;
  logic werr;  // Failed committed write beat, qualified by wready.
  // Another committed store waits behind this one. A lone store keeps the
  // synchronous drain so that younger same-address loads can still forward.
  logic wmore;

`ifdef RAPT_H_EXTENSION
  modport master(
      output raddr, rcontext, ralu, rvalid, rprobe, wprecise, wdebug, rmisaligned,
      output rcheck_valid, rcheck_offset, rcheck_size_m1, rorig_size_m1,
      output rpair, wpair, wdata_hi,
      input rpair_hit, rdata_hi, wpair_retry,
      output atomic_lock, ordered, rpc_hash, replay_allowed, rguest, rexec,
      input rpbmt, gpaddr, gptw,
      input idle, rdata, trap, cause, difftest_skip, rready, rretry, rmiss, miss_wake, rnonidempotent,
      output raddr_b, rcontext_b, ralu_b, rvalid_b,
      input rdata_b, rready_b, rretry_b,
      output waddr, wpbmt, walu, wzero, wvalid, wdata, wmore,
      input wready, werr
  );
  modport slave(
      input raddr, rcontext, ralu, rvalid, rprobe, wprecise, wdebug, rmisaligned,
      input rcheck_valid, rcheck_offset, rcheck_size_m1, rorig_size_m1,
      input rpair, wpair, wdata_hi,
      output rpair_hit, rdata_hi, wpair_retry,
      input atomic_lock, ordered, rpc_hash, replay_allowed, rguest, rexec,
      output rpbmt, gpaddr, gptw,
      output idle, rdata, trap, cause, difftest_skip, rready, rretry, rmiss, miss_wake, rnonidempotent,
      input raddr_b, rcontext_b, ralu_b, rvalid_b,
      output rdata_b, rready_b, rretry_b,
      input waddr, wpbmt, walu, wzero, wvalid, wdata, wmore,
      output wready, werr
  );
`else
  modport master(
      output raddr, rcontext, ralu, rvalid, rprobe, wprecise, wdebug, rmisaligned,
      output rcheck_valid, rcheck_offset, rcheck_size_m1, rorig_size_m1,
      output rpair, wpair, wdata_hi,
      input rpair_hit, rdata_hi, wpair_retry,
      output atomic_lock, ordered, rpc_hash, replay_allowed,
      input idle, rdata, trap, cause, difftest_skip, rready, rretry, rmiss, miss_wake, rnonidempotent,
      output raddr_b, rcontext_b, ralu_b, rvalid_b,
      input rdata_b, rready_b, rretry_b,
      output waddr, wpbmt, walu, wzero, wvalid, wdata, wmore,
      input wready, werr
  );
  modport slave(
      input raddr, rcontext, ralu, rvalid, rprobe, wprecise, wdebug, rmisaligned,
      input rcheck_valid, rcheck_offset, rcheck_size_m1, rorig_size_m1,
      input rpair, wpair, wdata_hi,
      output rpair_hit, rdata_hi, wpair_retry,
      input atomic_lock, ordered, rpc_hash, replay_allowed,
      output idle, rdata, trap, cause, difftest_skip, rready, rretry, rmiss, miss_wake, rnonidempotent,
      input raddr_b, rcontext_b, ralu_b, rvalid_b,
      output rdata_b, rready_b, rretry_b,
      input waddr, wpbmt, walu, wzero, wvalid, wdata, wmore,
      output wready, werr
  );
`endif
endinterface

// Read-only instruction cache and page-table interface.
interface l1i_bus_if #(
    parameter int XLEN = `RAPT_XLEN
);
  // load
  logic arvalid;
  logic noallocate;
  logic [1:0] rpbmt;
  logic [XLEN-1:0] araddr;
  logic arburst;  // request INCR burst
  bit arburst64;  // 64B full-line burst when paired with arburst
  logic ar_ptw;
  bit burst_capable;
  logic rready;

  logic [`RAPT_MEM_DATA_W-1:0] rdata;
  logic rvalid;
  logic ptw_rvalid;
  logic ptw_rerr;
  // Bus-error indicator: AXI rresp != OKAY for the routed response beat.
  // Asserted in the same cycle as `rvalid`; treat as fetch access-fault.
  logic rerr;

  modport master(
      output arvalid, noallocate, rpbmt, araddr, arburst, arburst64, ar_ptw,
      input burst_capable, rready, rdata, rvalid, ptw_rvalid, ptw_rerr, rerr
  );
  modport slave(
      input arvalid, noallocate, rpbmt, araddr, arburst, arburst64, ar_ptw,
      output burst_capable, rready, rdata, rvalid, ptw_rvalid, ptw_rerr, rerr
  );
endinterface

// data cache interface
interface l1d_bus_if #(
    parameter int XLEN = `RAPT_XLEN
);
  // load
  logic arvalid;
  logic ar_mshr;
  logic [2:0] ar_mshr_id;
  logic r_mshr;
  logic [2:0] r_mshr_id;
  // Resident instruction-walker word at the registered coherence address.
  logic iptw_hit;
  logic [XLEN-1:0] iptw_data;
  // A store that DMA held back goes before the next instruction-side PTE read.
  logic store_turn;
  logic idle;  // D-side reads and all writes have completed at mem_link.
  logic [XLEN-1:0] araddr;
  logic [7:0] rstrb;
  logic [7:0] arlen;
  logic noallocate;  // Do not widen this request into a downstream line fill.
  logic [1:0] rpbmt;
  logic ar_ptw;
  logic rready;

  logic [`RAPT_MEM_DATA_W-1:0] rdata;
  logic rvalid;
  logic ptw_rvalid;
  logic ptw_rerr;  // Qualified PTE read error; separate from ordinary data.
  logic rlast;
  logic difftest_skip;
  // Bus-error indicator on the read channel (AXI rresp != OKAY).
  // Asserted in the same cycle as `rvalid`; treated as load access-fault.
  logic rerr;

  // store
  logic awvalid;
  logic [XLEN-1:0] awaddr;
  logic wvalid;
  logic wzero;
  logic [`RAPT_MEM_DATA_W-1:0] wdata;
  logic [7:0] wstrb;
  logic [1:0] wpbmt;
  logic wready;
  // Bus-error indicator on the write response channel (AXI bresp != OKAY).
  // Asserted in the same cycle as the store handshake (`wready` pulse).
  // Updates CSR bus-error diagnostic state and, when enabled, requests
  // a machine interrupt. IOQ checks PMA / PMP / MMU permissions before
  // stores reach the bus; this reports a later bus response error.
  logic werr;
  // Posted writes. `wpost` permits downstream capture before older B replies.
  // Ordinary stores may complete at capture; buffered writes complete at B.
  // `posted_busy` covers accepted stores still waiting for B; a failed B
  // reports the line that may hold the intended but unwritten value. All
  // three outputs are inactive at zero for buses without posting.
  logic wpost;
  // Buffered writebacks retain payload until wready (B), but may advance
  // their issue cursor at waccept. Ordinary stores use only wready.
  logic wbuffered;
  bit wline;  // One aligned beat of a full dirty line, one B per line.
  logic waccept;
  // Another committed store waits behind this one (from lsu_l1d.wmore).
  logic wmore;
  logic posted_busy;
  logic posted_error;
  logic [XLEN-1:0] posted_error_addr;

  modport master(
      output iptw_hit, iptw_data, store_turn, arvalid, ar_mshr, ar_mshr_id, araddr, arlen, noallocate, rstrb, rpbmt, ar_ptw,
      input rready,
      input idle, rdata, rvalid, r_mshr, r_mshr_id, ptw_rvalid, ptw_rerr, rlast, difftest_skip, rerr,

      output awvalid, awaddr, wvalid, wzero, wdata, wstrb, wpbmt, wpost, wmore, wbuffered, wline,
      input wready, waccept, werr, posted_busy, posted_error, posted_error_addr
  );
  modport slave(
      input iptw_hit, iptw_data, store_turn, arvalid, ar_mshr, ar_mshr_id, araddr, arlen, noallocate, rstrb, rpbmt, ar_ptw,
      output rready,
      output idle, rdata, rvalid, r_mshr, r_mshr_id, ptw_rvalid, ptw_rerr, rlast, difftest_skip, rerr,

      input awvalid, awaddr, wvalid, wzero, wdata, wstrb, wpbmt, wpost, wmore, wbuffered, wline,
      output wready, waccept, werr, posted_busy, posted_error, posted_error_addr
  );
endinterface

// csr boardcast
interface pmp_update_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter int N = `RAPT_PMP_NUM,
    parameter int IDX_W = $clog2(N)
);
  localparam int PMPAddrBits = PADDR_BITS - 2;
  logic                   addr_we;
  logic [      IDX_W-1:0] addr_idx;
  logic [PMPAddrBits-1:0] raw_addr;
  logic [PMPAddrBits-1:0] napot_mask;
  logic [          N-1:0] cfg_we;
  logic [          N-1:0] cfg_r;
  logic [          N-1:0] cfg_w;
  logic [          N-1:0] cfg_x;
  logic [          N-1:0] cfg_l;
  logic [          N-1:0] mode_off;
  logic [          N-1:0] mode_tor;
  logic [          N-1:0] mode_na4;
  logic [          N-1:0] mode_napot;

  modport in(
      input addr_we, addr_idx, raw_addr, napot_mask,
             cfg_we, cfg_r, cfg_w, cfg_x, cfg_l,
             mode_off, mode_tor, mode_na4, mode_napot
  );
  modport out(
      output addr_we, addr_idx, raw_addr, napot_mask,
              cfg_we, cfg_r, cfg_w, cfg_x, cfg_l,
              mode_off, mode_tor, mode_na4, mode_napot
  );
endinterface

interface pmp_state_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int PADDR_BITS = `RAPT_PADDR_BITS,
    parameter int N = `RAPT_PMP_NUM
);
  localparam int PMPAddrBits = PADDR_BITS - 2;
  logic [PMPAddrBits-1:0] pmp_raw_addr[N];
  logic [PMPAddrBits-1:0] pmp_napot_mask[N];
  logic [N-1:0] pmp_cfg_r;
  logic [N-1:0] pmp_cfg_w;
  logic [N-1:0] pmp_cfg_x;
  logic [N-1:0] pmp_cfg_l;
  logic [N-1:0] pmp_mode_off;
  logic [N-1:0] pmp_mode_tor;
  logic [N-1:0] pmp_mode_na4;
  logic [N-1:0] pmp_mode_napot;

  modport in(
      input pmp_raw_addr, pmp_napot_mask,
             pmp_cfg_r, pmp_cfg_w, pmp_cfg_x, pmp_cfg_l,
             pmp_mode_off, pmp_mode_tor, pmp_mode_na4, pmp_mode_napot
  );
  modport out(
      output pmp_raw_addr, pmp_napot_mask,
              pmp_cfg_r, pmp_cfg_w, pmp_cfg_x, pmp_cfg_l,
              pmp_mode_off, pmp_mode_tor, pmp_mode_na4, pmp_mode_napot
  );
endinterface

interface csr_bcast_if #(
    parameter int XLEN = `RAPT_XLEN
);
  logic [1:0] priv;
  logic [1:0] trigger_enable;
  logic [1:0][`RAPT_PC_BITS_OF(XLEN)-1:0] trigger_pc;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] satp_ppn;
  // The low nine satp.ASID bits are implemented; RV64 ASID[15:9] are
  // WARL-zero so software discovers ASIDLEN=9.
  logic [8:0] satp_asid;
  logic immu_en;
  logic dmmu_en;

  logic [XLEN-1:0] mtvec;
  logic [XLEN-1:0] tvec;
  logic timer_int_en;
  logic sw_int_en;
  logic ext_int_en;
  logic bus_error_int;  // Eligible nondelegatable platform machine interrupt 16.
  logic wrs_irq_pending;

  // MPRV/MPP for load/store effective privilege
  logic mprv;
  logic [1:0] mpp;

  // mstatus.SUM (Supervisor User Memory access) / MXR (Make eXecutable Readable)
  logic sum;
  logic mxr;

  // mstatush.SBE: when set, implicit page-table accesses read big-endian PTEs.
  logic sbe;

  // mstatus privileged-mode guard bits (TSR/TVM/TW) for illegal-inst checks.
  logic tsr;  // trap sret in S-mode when set
  logic tvm;  // trap satp / sfence.vma in S-mode when set
  logic tw;  // timeout wait in U/S mode

  // mcounteren / scounteren low 4 bits (CY/TM/IR/HPM3) for U/S counter reads.
  logic [3:0] mcounteren;
  logic [3:0] scounteren;
  logic [2:0] frm;
  logic [1:0] fs, vs;
  logic [1:0] menvcfg_cbie;
  logic menvcfg_cbcfe;
  logic menvcfg_cbze;
  logic menvcfg_stce;
  logic menvcfg_pbmte;
  logic [1:0] senvcfg_cbie;
  logic senvcfg_cbcfe;
  logic senvcfg_cbze;
  logic [3:0] mstateen_se0;
  logic mstateen0_envcfg;
  logic [1:0] data_pmm;  // Effective pointer masking mode for explicit data accesses.
  logic data_pmm_sext;   // First-stage translation active for pointer-mask sign extension.

  // Hypervisor (H extension) broadcast state
  logic virt;
  logic mpv;
  logic hstatus_vtvm;
  logic hstatus_vtw;
  logic hstatus_vtsr;
  logic hstatus_hu;
  logic hstatus_spvp;
  logic [1:0] hstatus_hupmm;
  logic vs_sum;
  logic vs_mxr;
  logic henvcfg_stce;
  logic henvcfg_pbmte;
  logic [1:0] henvcfg_cbie;
  logic henvcfg_cbcfe;
  logic henvcfg_cbze;
  logic [1:0] henvcfg_pmm;
  logic [3:0] hcounteren;
  logic [3:0] hstateen_se0;
  logic hstateen0_envcfg;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] vsatp_ppn;
  logic [8:0] vsatp_asid;
  logic vsatp_en;
  logic vsatp_sv48;
  logic [`RAPT_CSR_SATP_PPN_W-1:0] hgatp_ppn;
  logic hgatp_en;
  logic hgatp_sv48;
  logic satp_sv48;
  logic [1:0] senvcfg_pmm;
  logic eff_data_guest;
  logic hgatp_flush;
  logic mmu_mode_flush;

  modport in(
      input trigger_enable, trigger_pc, priv, satp_ppn, satp_asid, satp_sv48,
      input immu_en, dmmu_en, mtvec, tvec, timer_int_en, sw_int_en, ext_int_en, bus_error_int,
      input wrs_irq_pending,
      input mprv, mpp,
      input tsr, tvm, tw, mcounteren, scounteren,
      input sum, mxr, sbe, frm, fs, vs,
      input menvcfg_cbie, menvcfg_cbcfe, menvcfg_cbze, menvcfg_stce, menvcfg_pbmte,
      input senvcfg_cbie, senvcfg_cbcfe, senvcfg_cbze,
      input mstateen_se0, mstateen0_envcfg, data_pmm, data_pmm_sext,
      input virt, mpv, hstatus_vtvm, hstatus_vtw, hstatus_vtsr, hstatus_hu, hstatus_spvp,
      input hstatus_hupmm, vs_sum, vs_mxr, henvcfg_stce, henvcfg_pbmte,
      input henvcfg_cbie, henvcfg_cbcfe, henvcfg_cbze, henvcfg_pmm,
      input hcounteren, hstateen_se0, hstateen0_envcfg,
      input vsatp_ppn, vsatp_asid, vsatp_en, vsatp_sv48, hgatp_ppn, hgatp_en, hgatp_sv48,
      input senvcfg_pmm, eff_data_guest, hgatp_flush, mmu_mode_flush
  );
  modport out(
      output trigger_enable, trigger_pc, priv, satp_ppn, satp_asid, satp_sv48,
      output immu_en, dmmu_en, mtvec, tvec, timer_int_en, sw_int_en, ext_int_en, bus_error_int,
      output wrs_irq_pending,
      output mprv, mpp,
      output tsr, tvm, tw, mcounteren, scounteren,
      output sum, mxr, sbe, frm, fs, vs,
      output menvcfg_cbie, menvcfg_cbcfe, menvcfg_cbze, menvcfg_stce, menvcfg_pbmte,
      output senvcfg_cbie, senvcfg_cbcfe, senvcfg_cbze,
      output mstateen_se0, mstateen0_envcfg, data_pmm, data_pmm_sext,
      output virt, mpv, hstatus_vtvm, hstatus_vtw, hstatus_vtsr, hstatus_hu, hstatus_spvp,
      output hstatus_hupmm, vs_sum, vs_mxr, henvcfg_stce, henvcfg_pbmte,
      output henvcfg_cbie, henvcfg_cbcfe, henvcfg_cbze, henvcfg_pmm,
      output hcounteren, hstateen_se0, hstateen0_envcfg,
      output vsatp_ppn, vsatp_asid, vsatp_en, vsatp_sv48, hgatp_ppn, hgatp_en, hgatp_sv48,
      output senvcfg_pmm, eff_data_guest, hgatp_flush, mmu_mode_flush
  );
endinterface

// final commit boardcast
interface cmu_bcast_if #(
    parameter unsigned RLEN = `RAPT_REG_LEN,
    parameter int XLEN = `RAPT_XLEN
);
  localparam int PcBits = `RAPT_PC_BITS_OF(XLEN);
  logic [PcBits-1:0] rpc;
  logic [PcBits-1:0] cpc;

  logic ben;
  logic jen;
  logic jren;
  logic btaken;
  logic bmispredict;
  rapt_pkg::tage_meta_t tage_meta;
  logic atomic_retired;
  logic call;
  logic ret;
  logic rvc;

  // Older co-retiring control-flow instruction when two retire in one cycle.
  logic [PcBits-1:0] prior_rpc;
  logic [PcBits-1:0] prior_cpc;
  logic prior_ben;
  logic prior_btaken;
  logic prior_call;
  logic prior_ret;
  logic prior_rvc;
  rapt_pkg::tage_meta_t prior_tage_meta;

  logic fence_time;
  logic sfence_valid, sfence_all_vpn, sfence_all_asid;
  logic [35:0] sfence_vpn;
  logic [8:0] sfence_asid;
  logic fence_i;
  // Physical cache-block address after translation and permission checks.
  logic cbo_inval;
  logic [XLEN-1:6] cbo_block;

  logic flush_pipe;
  logic flush_redirect;
  // Set with flush_redirect when the retiring instruction did not change
  // fetch translation or privilege. Fetch may keep the prefetch started on
  // flush_pipe. Leave this clear for traps, privilege returns, fence.i,
  // sfence.vma, and satp/PMP writes; those redirects still cancel fetch.
  logic fetch_context_stable;
  logic time_trap;

  // Successful retirement changes data address identity only for specific system events.
  logic mem_context_invalidate;

  // Registered commit-redirect target (Phase 1): frontend fetch redirect PC.
  logic [PcBits-1:0] redirect_pc;

  logic [$clog2(`RAPT_ROB_SIZE)-1:0] rob_head;

  // Per-slot commit info (dual commit)


  modport in(
      input rpc, cpc, ben, jen, jren, btaken, bmispredict, tage_meta,
      input atomic_retired, call, ret, rvc,
      input prior_rpc, prior_cpc, prior_ben, prior_btaken, prior_call, prior_ret,
      input prior_rvc, prior_tage_meta,
      input fence_time, fence_i, sfence_valid, sfence_all_vpn, sfence_all_asid,
      input sfence_vpn, sfence_asid, cbo_inval, cbo_block, flush_pipe, flush_redirect,
      input fetch_context_stable, time_trap, mem_context_invalidate,
      input redirect_pc,
      input rob_head
  );
  modport out(
      output rpc, cpc, ben, jen, jren, btaken, bmispredict, tage_meta,
      output atomic_retired, call, ret, rvc,
      output prior_rpc, prior_cpc, prior_ben, prior_btaken, prior_call, prior_ret,
      output prior_rvc, prior_tage_meta,
      output fence_time, fence_i, sfence_valid, sfence_all_vpn, sfence_all_asid,
      output sfence_vpn, sfence_asid, cbo_inval, cbo_block, flush_pipe, flush_redirect,
      output fetch_context_stable, time_trap, mem_context_invalidate,
      output redirect_pc,
      output rob_head
  );
endinterface

/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNDRIVEN */

`endif
