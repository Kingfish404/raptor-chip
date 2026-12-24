/* verilator lint_off DECLFILENAME */
`ifndef RAPT_L1D_IF_SVH
`define RAPT_L1D_IF_SVH
`include "rapt.svh"

/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off UNUSEDPARAM */

// Internal control/status interfaces shared among rapt_l1d submodules.
// Each interface has one producer (src) and read-only consumers (in).

interface l1d_req_if #(
    parameter int XLEN = `RAPT_XLEN
);
  // lsu_l1d request inputs
  logic [XLEN-1:0] raddr;
  rapt_pkg::mem_context_t rcontext;
  logic [4:0] ralu;
  logic rvalid, rprobe, rmisaligned, rcheck_valid;
  logic [2:0] rcheck_offset;
  logic [3:0] rcheck_size_m1, rorig_size_m1;
  logic atomic_lock, ordered;
  logic [11:0] rpc_hash;
`ifdef RAPT_H_EXTENSION
  logic rguest, rexec;
`endif
  logic [XLEN-1:0] raddr_b;
  rapt_pkg::mem_context_t rcontext_b;
  logic [4:0] ralu_b;
  logic rvalid_b;
  logic [XLEN-1:0] waddr, wdata;
  logic [1:0] wpbmt;
  logic [7:0] walu;
  logic wzero, wvalid, wmore, wpair;
  logic [63:0] wdata_hi;
  // exu_l1d request inputs
  logic exu_mmu_en, exu_valid, exu_cmo_mgmt, exu_misaligned, exu_reservation_clear;
  rapt_pkg::mem_context_t exu_mem_context;
  logic [XLEN-1:0] exu_vaddr;
  logic [4:0] exu_walu;
  // l1d_bus response inputs
  logic bus_idle, bus_rvalid, bus_r_mshr, bus_ptw_rvalid, bus_ptw_rerr;
  logic bus_rlast, bus_difftest_skip, bus_rerr;
  logic [`RAPT_MEM_DATA_W-1:0] bus_rdata;
  logic bus_wready, bus_werr, bus_posted_busy, bus_posted_error;
  logic [XLEN-1:0] bus_posted_error_addr;
  logic ptw_arvalid;

`ifdef RAPT_H_EXTENSION
  modport in(
      input raddr, rcontext, ralu, rvalid, rprobe, rmisaligned, rcheck_valid,
      input rcheck_offset, rcheck_size_m1, rorig_size_m1, atomic_lock, ordered,
      input rpc_hash, rguest, rexec, raddr_b, rcontext_b, ralu_b, rvalid_b,
      input waddr, wdata, wpbmt, walu, wzero, wvalid, wmore, wpair, wdata_hi,
      input exu_mmu_en, exu_valid, exu_cmo_mgmt, exu_misaligned, exu_reservation_clear,
      input exu_mem_context, exu_vaddr, exu_walu,
      input bus_idle, bus_rvalid, bus_r_mshr, bus_ptw_rvalid, bus_ptw_rerr,
      input bus_rlast, bus_difftest_skip, bus_rerr, bus_rdata,
      input bus_wready, bus_werr, bus_posted_busy, bus_posted_error, bus_posted_error_addr,
      input ptw_arvalid
  );
`else
  modport in(
      input raddr, rcontext, ralu, rvalid, rprobe, rmisaligned, rcheck_valid,
      input rcheck_offset, rcheck_size_m1, rorig_size_m1, atomic_lock, ordered,
      input rpc_hash, raddr_b, rcontext_b, ralu_b, rvalid_b,
      input waddr, wdata, wpbmt, walu, wzero, wvalid, wmore, wpair, wdata_hi,
      input exu_mmu_en, exu_valid, exu_cmo_mgmt, exu_misaligned, exu_reservation_clear,
      input exu_mem_context, exu_vaddr, exu_walu,
      input bus_idle, bus_rvalid, bus_r_mshr, bus_ptw_rvalid, bus_ptw_rerr,
      input bus_rlast, bus_difftest_skip, bus_rerr, bus_rdata,
      input bus_wready, bus_werr, bus_posted_busy, bus_posted_error, bus_posted_error_addr,
      input ptw_arvalid
  );
`endif
endinterface

interface l1d_load_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int L1D_N_WAYS = `RAPT_L1D_WAYS,
    parameter int L1dWayW = 1
);
  logic [2:0] state;
  logic [XLEN-1:0] addr;
  logic [1:0] pbmt;
  logic [4:0] ralu;
  logic orig_misaligned;
  logic check_valid;
  logic [2:0] check_offset;
  logic [3:0] check_size_m1;
  logic [3:0] orig_size_m1;
  logic atomic_lock;
  logic [XLEN-1:0] rec_addr;
  logic rec_store;
  logic [XLEN-1:0] cause;
  logic stlb_mmu;
  rapt_pkg::mem_context_t load_context_q;
  rapt_pkg::mem_context_t ptw_context_q;
  logic load_perm_denied_q;
  logic load_killed;
  logic refill_safe;
  logic refill_line;
  logic [L1D_LINE_LEN-1:0] refill_word;
  logic [XLEN-1:0] refill_base;
  logic line_read_request;
  logic [7:0] rstrb;
  logic [L1dWayW-1:0] ld_fill_way_r;
  logic ld_refill_poison_q;
  logic [XLEN-1:0] mshr_rsp_data_q;
  logic vector_probe;
  logic [L1D_N_WAYS-1:0] load_way_data_ready;
  logic tag_hit;
  logic data_hit;
  logic [XLEN-1:0] l1d_data;
  logic reservation_valid;
  logic ptw_sv48_q;
`ifdef RAPT_H_EXTENSION
  logic l1d_exec;
  logic load_guest_q;
  logic ptw_exec_q;
  logic ptw_vs_bare_q;
  logic [1:0] ptw_mode_q;
  logic [XLEN-1:2] rec_gpa;
  logic rec_gptw;
`endif

`ifdef RAPT_H_EXTENSION
  modport src(
      output state, addr, pbmt, ralu, orig_misaligned, check_valid, check_offset,
      output check_size_m1, orig_size_m1, atomic_lock, rec_addr, rec_store, cause,
      output stlb_mmu, load_context_q, ptw_context_q, load_perm_denied_q, load_killed,
      output refill_safe, refill_line, refill_word, refill_base, line_read_request,
      output rstrb, ld_fill_way_r, ld_refill_poison_q, mshr_rsp_data_q, vector_probe,
      output load_way_data_ready, tag_hit, data_hit, l1d_data, reservation_valid, ptw_sv48_q,
      output l1d_exec, load_guest_q, ptw_exec_q, ptw_vs_bare_q, ptw_mode_q, rec_gpa, rec_gptw
  );
  modport in(
      input state, addr, pbmt, ralu, orig_misaligned, check_valid, check_offset,
      input check_size_m1, orig_size_m1, atomic_lock, rec_addr, rec_store, cause,
      input stlb_mmu, load_context_q, ptw_context_q, load_perm_denied_q, load_killed,
      input refill_safe, refill_line, refill_word, refill_base, line_read_request,
      input rstrb, ld_fill_way_r, ld_refill_poison_q, mshr_rsp_data_q, vector_probe,
      input load_way_data_ready, tag_hit, data_hit, l1d_data, reservation_valid, ptw_sv48_q,
      input l1d_exec, load_guest_q, ptw_exec_q, ptw_vs_bare_q, ptw_mode_q, rec_gpa, rec_gptw
  );
`else
  modport src(
      output state, addr, pbmt, ralu, orig_misaligned, check_valid, check_offset,
      output check_size_m1, orig_size_m1, atomic_lock, rec_addr, rec_store, cause,
      output stlb_mmu, load_context_q, ptw_context_q, load_perm_denied_q, load_killed,
      output refill_safe, refill_line, refill_word, refill_base, line_read_request,
      output rstrb, ld_fill_way_r, ld_refill_poison_q, mshr_rsp_data_q, vector_probe,
      output load_way_data_ready, tag_hit, data_hit, l1d_data, reservation_valid, ptw_sv48_q
  );
  modport in(
      input state, addr, pbmt, ralu, orig_misaligned, check_valid, check_offset,
      input check_size_m1, orig_size_m1, atomic_lock, rec_addr, rec_store, cause,
      input stlb_mmu, load_context_q, ptw_context_q, load_perm_denied_q, load_killed,
      input refill_safe, refill_line, refill_word, refill_base, line_read_request,
      input rstrb, ld_fill_way_r, ld_refill_poison_q, mshr_rsp_data_q, vector_probe,
      input load_way_data_ready, tag_hit, data_hit, l1d_data, reservation_valid, ptw_sv48_q
  );
`endif
endinterface

interface l1d_perm_if #(
    parameter int XLEN = `RAPT_XLEN
);
  logic [9:0] fill_verdict;
  logic cached_load_check;
  logic cached_load_denied;
  logic tlb_hit;
  logic stlb_hit;
  logic store_tlb_miss;
  logic load_tlb_miss;
  rapt_pkg::mem_context_t ptw_request_context;
  logic [XLEN-1:0] ptw_vaddr;
  logic cancel_walk;
  logic ptw_req;
  logic ptw_kill;
  logic ptw_read_error;
  logic ptw_pmp_abort;
  logic ptw_read_accepted;
  logic ptw_permission_valid_q;
  logic ptw_permission_fault_q;
  logic ptw_alloc_safe;
  logic pte_probe;
  logic pte_resident;
  logic pte_ready;
  logic dptw_accept;
  logic dptw_return;
  logic [XLEN-1:0] dptw_word;
  logic pf_load_tlb;
  logic pf_load_ptw;
  logic capture_load_denied;
  logic capture_refill_safe;
  logic refill_pmp_uniform;
  logic store_check_capture;
  logic store_check_valid;
  logic [XLEN-1:0] perm_base_addr;
  logic [XLEN-1:0] perm_load_addr;
  logic [3:0] perm_load_size_m1;

  modport src(
      output fill_verdict, cached_load_check, cached_load_denied, tlb_hit, stlb_hit,
      output store_tlb_miss, load_tlb_miss, ptw_request_context, ptw_vaddr, cancel_walk,
      output ptw_req, ptw_kill, ptw_read_error, ptw_pmp_abort, ptw_read_accepted,
      output ptw_permission_valid_q, ptw_permission_fault_q, ptw_alloc_safe,
      output pte_probe, pte_resident, pte_ready, dptw_accept, dptw_return, dptw_word,
      output pf_load_tlb, pf_load_ptw, capture_load_denied, capture_refill_safe,
      output refill_pmp_uniform, store_check_capture, store_check_valid,
      output perm_base_addr, perm_load_addr, perm_load_size_m1
  );
  modport in(
      input fill_verdict, cached_load_check, cached_load_denied, tlb_hit, stlb_hit,
      input store_tlb_miss, load_tlb_miss, ptw_request_context, ptw_vaddr, cancel_walk,
      input ptw_req, ptw_kill, ptw_read_error, ptw_pmp_abort, ptw_read_accepted,
      input ptw_permission_valid_q, ptw_permission_fault_q, ptw_alloc_safe,
      input pte_probe, pte_resident, pte_ready, dptw_accept, dptw_return, dptw_word,
      input pf_load_tlb, pf_load_ptw, capture_load_denied, capture_refill_safe,
      input refill_pmp_uniform, store_check_capture, store_check_valid,
      input perm_base_addr, perm_load_addr, perm_load_size_m1
  );
endinterface

interface l1d_wb_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int L1D_SIZE = 2 ** L1D_LEN,
    parameter int L1dTagW = 20,
    parameter int L1dWayW = 1
);
  logic [3:0] wb_state;
  logic [L1D_LEN-1:0] wb_set;
  logic [L1dWayW-1:0] wb_way;
  logic wb_targeted;
  logic wb_probe_mode;
  logic wb_release_mode;
  logic release_clearing;
  logic line_clearing;
  logic [L1D_LEN-1:0] line_clear_set;
  logic [L1dTagW-1:0] line_clear_tag;
  logic mshr_evict_valid;
  logic [XLEN-1:0] mshr_evict_addr;
  logic [L1D_SIZE-1:0] maintenance_set;
  logic fence_clear_busy;
  logic mshr_clear_all;
  logic [L1D_LEN-1:0] probe_set;
  logic [L1dTagW-1:0] probe_tag;
  logic probe_dirty_request;
  logic local_cbo_line_clear;
  logic target_cbo;
  logic target_store;
  logic target_load;
  logic target_request;
  logic [XLEN-1:0] target_addr;
  logic target_clear;
  logic wb_global_request;
  logic wb_drain_request;
  logic wb_victim_request;
  logic load_victim_request;
  logic wb_store_victim;
  logic store_resident_dirty;
  logic wb_fill_victim;
  logic store_fill_window;
  logic wb_store_hold;
  logic wb_target_hold;
  logic wb_hold;
  logic ownership_hold;
  logic load_miss_wb_hold;
  logic load_hit_wb_hold;
  logic dirty_update_pending;
  logic writeback_error;

  modport src(
      output wb_state, wb_set, wb_way, wb_targeted, wb_probe_mode, wb_release_mode,
      output release_clearing, line_clearing, line_clear_set, line_clear_tag,
      output mshr_evict_valid, mshr_evict_addr, maintenance_set, fence_clear_busy, mshr_clear_all,
      output probe_set, probe_tag, probe_dirty_request, local_cbo_line_clear,
      output target_cbo, target_store, target_load, target_request, target_addr, target_clear,
      output wb_global_request, wb_drain_request, wb_victim_request, load_victim_request,
      output wb_store_victim, store_resident_dirty, wb_fill_victim, store_fill_window,
      output wb_store_hold, wb_target_hold, wb_hold, ownership_hold,
      output load_miss_wb_hold, load_hit_wb_hold, dirty_update_pending, writeback_error
  );
  modport in(
      input wb_state, wb_set, wb_way, wb_targeted, wb_probe_mode, wb_release_mode,
      input release_clearing, line_clearing, line_clear_set, line_clear_tag,
      input mshr_evict_valid, mshr_evict_addr, maintenance_set, fence_clear_busy, mshr_clear_all,
      input probe_set, probe_tag, probe_dirty_request, local_cbo_line_clear,
      input target_cbo, target_store, target_load, target_request, target_addr, target_clear,
      input wb_global_request, wb_drain_request, wb_victim_request, load_victim_request,
      input wb_store_victim, store_resident_dirty, wb_fill_victim, store_fill_window,
      input wb_store_hold, wb_target_hold, wb_hold, ownership_hold,
      input load_miss_wb_hold, load_hit_wb_hold, dirty_update_pending, writeback_error
  );
endinterface

interface l1d_store_if #(
    parameter int XLEN = `RAPT_XLEN,
    parameter int L1D_LEN = `RAPT_L1D_LEN,
    parameter int L1D_LINE_LEN = `RAPT_L1D_LINE_LEN,
    parameter int L1D_SIZE = 2 ** L1D_LEN,
    parameter int L1D_LINE_SIZE = 2 ** L1D_LINE_LEN,
    parameter int L1dTagW = 20,
    parameter int L1dWayW = 1,
    parameter int MshrCount = 1
);
  logic local_zero;
  logic zero_complete;
  logic store_allocate;
  logic store_to_mshr;
  logic local_store;
  logic local_store_ready;
  logic resident_update_q;
  logic resident_store_ack;
  logic store_mshr_fire;
  logic store_inv_pending_q;
  logic store_inv_defer;
  logic mshr_invalidate_line;
  logic [XLEN-1:0] mshr_inv_addr;
  logic [MshrCount-1:0] mshr_track_valid;
  logic lsu_bus_write_pending_q;
  logic lsu_bus_write_allowed;
  logic bus_store_hit_update;
  logic store_bus_waits_mshr;
  logic bus_store_offer;
  logic store_accept;
  logic store_error;
  logic store_rsp_valid_q;
  logic [L1D_SIZE-1:0] fence_clear_set;
  logic l1d_update;
  logic l1d_valid_u;
  logic line_update, beat_update;
  logic update_dirty;
  logic l1d_inv_all_ways;
  logic [L1dTagW-1:0] l1d_tag_u;
  logic [L1D_LEN-1:0] l1d_idx;
  logic [L1D_LINE_LEN-1:0] l1d_off;
  logic [L1D_LEN-1:0] l1d_data_idx;
  logic [L1D_LINE_LEN-1:0] l1d_data_off;
  logic [L1dWayW-1:0] l1d_way;
  logic [XLEN-1:0] l1d_data_u;
  logic [XLEN/8-1:0] l1d_strobe_u;
  logic [L1D_LINE_SIZE-1:0] line_update_mask;
  logic [L1D_LINE_SIZE-1:0] line_update_dirty;
  logic [L1D_LINE_SIZE*XLEN-1:0] line_update_data;
  logic [L1D_SIZE-1:0] d_replace_bit;
  logic data_write_blocked;

  modport src(
      output local_zero, zero_complete, store_allocate, store_to_mshr, local_store,
      output local_store_ready, resident_update_q, resident_store_ack, store_mshr_fire,
      output store_inv_pending_q, store_inv_defer, mshr_invalidate_line, mshr_inv_addr,
      output mshr_track_valid, lsu_bus_write_pending_q, lsu_bus_write_allowed,
      output bus_store_hit_update, store_bus_waits_mshr, bus_store_offer, store_accept,
      output store_error, store_rsp_valid_q, fence_clear_set, l1d_update, l1d_valid_u,
      output line_update, beat_update, update_dirty, l1d_inv_all_ways, l1d_tag_u, l1d_idx, l1d_off,
      output l1d_data_idx, l1d_data_off, l1d_way, l1d_data_u, l1d_strobe_u,
      output line_update_mask, line_update_dirty, line_update_data, d_replace_bit,
      output data_write_blocked
  );
  modport in(
      input local_zero, zero_complete, store_allocate, store_to_mshr, local_store,
      input local_store_ready, resident_update_q, resident_store_ack, store_mshr_fire,
      input store_inv_pending_q, store_inv_defer, mshr_invalidate_line, mshr_inv_addr,
      input mshr_track_valid, lsu_bus_write_pending_q, lsu_bus_write_allowed,
      input bus_store_hit_update, store_bus_waits_mshr, bus_store_offer, store_accept,
      input store_error, store_rsp_valid_q, fence_clear_set, l1d_update, l1d_valid_u,
      input line_update, beat_update, update_dirty, l1d_inv_all_ways, l1d_tag_u, l1d_idx, l1d_off,
      input l1d_data_idx, l1d_data_off, l1d_way, l1d_data_u, l1d_strobe_u,
      input line_update_mask, line_update_dirty, line_update_data, d_replace_bit,
      input data_write_blocked
  );
endinterface

/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on UNUSEDPARAM */

`endif  // RAPT_L1D_IF_SVH
