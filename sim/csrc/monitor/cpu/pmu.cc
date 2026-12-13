/* PMU reporting and snapshot export. All Log(...) calls remain in pmu.cc so
 * downstream CI and FPGA evaluation log parsers keep matching `pmu.cc:<line>`. */
#include "pmu_internal.h"
#include <algorithm>
#include <cstdlib>
#include <string>
#include <utility>
#include <vector>

// One histogram per line keeps the periodic perf dump readable:
// [bin0 bin1 ...].
template <typename Bins>
static std::string compact_histogram(const Bins &bins)
{
  std::string text;
  for (std::size_t i = 0; i < bins.size(); ++i)
  {
    if (i)
      text += ' ';
    text += std::to_string(bins[i]);
  }
  return text;
}

static const char *dispatch_reason_name(unsigned reason)
{
  // Package parameters are not constant expressions, so they cannot be case labels.
  const std::pair<unsigned, const char *> names[] = {
      {RtlConfig::DispatchStopWidth, "width"},
      {RtlConfig::DispatchStopEmpty, "empty"},
      {RtlConfig::DispatchStopFlush, "flush"},
      {RtlConfig::DispatchStopHalt, "halt"},
      {RtlConfig::DispatchStopSerialBusy, "serial_busy"},
      {RtlConfig::DispatchStopSerialWait, "serial_wait"},
      {RtlConfig::DispatchStopSerialBoundary, "serial_boundary"},
      {RtlConfig::DispatchStopRob, "rob"},
      {RtlConfig::DispatchStopEndpoint, "endpoint"},
      {RtlConfig::DispatchStopReset, "reset"},
      {RtlConfig::DispatchStopRecovery, "recovery"},
  };
  for (const auto &[code, name] : names)
    if (reason == code)
      return name;
  return "unknown";
}

static double percentage(long long int a, long long int b)
{
  return (b == 0) ? 0.0 : (100.0 * static_cast<double>(a) / static_cast<double>(b));
}

static void report_axi_metrics()
{
  const auto &a = pmu_axi_metrics;
  if (!a.cycles)
    return;
  const auto u = [](uint64_t value) { return static_cast<unsigned long long>(value); };
  Log("AXI handshakes: cycles=%llu AR=%llu R=%llu RLAST=%llu AW=%llu W=%llu WLAST=%llu B=%llu",
      u(a.cycles), u(a.ar), u(a.r), u(a.rlast), u(a.aw), u(a.w), u(a.wlast), u(a.b));
  Log("AXI wait cycles: AR=%llu R=%llu AW=%llu W=%llu B=%llu wlast_without_bvalid=%llu "
      "wlast_pending_sum=%llu wlast_pending_end=%llu unmatched_b=%llu",
      u(a.ar_stall), u(a.r_stall), u(a.aw_stall), u(a.w_stall), u(a.b_stall),
      u(a.b_wait), u(a.wlast_pending_sum), u(a.wlast_pending), u(a.unmatched_b));
  std::string histogram;
  for (size_t i = 0; i < a.posted_histogram.size(); ++i)
  {
    if (i)
      histogram += ",";
    histogram += std::to_string(a.posted_histogram[i]);
  }
  Log("Posted writes: capacity=%llu accepted=%llu responses=%llu busy_cycles=%llu "
      "full_cycles=%llu occupancy_sum=%llu peak=%llu histogram=[%s]",
      u(a.posted_capacity), u(a.posted_fire), u(a.posted_response), u(a.posted_busy),
      u(a.posted_full), u(a.posted_sum), u(a.posted_peak), histogram.c_str());
  Log("Write pressure: outstanding_sum=%llu outstanding_peak=%llu skid_busy_cycles=%llu "
      "sq_full=%llu sq_and_posted_full=%llu sq_and_w_stall=%llu sq_and_b_wait=%llu",
      u(a.outstanding_sum), u(a.outstanding_peak), u(a.skid_busy), u(a.sq_full),
      u(a.sq_and_posted_full), u(a.sq_and_w_stall), u(a.sq_and_b_wait));
}

static void report_recovery_metrics()
{
  const auto &m = pmu_recovery_metrics;
  const auto u = [](uint64_t n) { return static_cast<unsigned long long>(n); };
  assert(m.conserved());
  Log("Control lifecycle: allocated %llu, resolved %llu, retired %llu, traps %llu, "
      "killed unresolved %llu, killed correct %llu, killed wrong %llu, "
      "reset discarded %llu, live %llu",
      u(m.allocated), u(m.resolved), u(m.retired), u(m.trap_retired),
      u(m.killed_unresolved), u(m.killed_correct), u(m.wrong_killed.count),
      u(m.reset_discarded), u(m.live_count()));
  const auto latency = [&](const char *name, const RecoveryMetrics::Latency &v) {
    Log("Control latency %s: count %llu, cycles %llu, max %llu, histogram [%s]",
        name, u(v.count), u(v.cycles), u(v.maximum), compact_histogram(v.histogram).c_str());
  };
  latency("correct_retire", m.correct_retire);
  latency("wrong_retire", m.wrong_retire);
  latency("wrong_killed", m.wrong_killed);
  Log("Control pending wrong: union cycles %llu, instruction cycles %llu, "
      "max concurrent %llu, live %llu",
      u(m.pending_wrong_cycles), u(m.pending_wrong_integral),
      u(m.pending_wrong_max), u(m.pending_wrong()));
  Log("Control pending residual: trap cycles %llu, reset cycles %llu, live cycles %llu",
      u(m.wrong_trap_cycles), u(m.wrong_reset_cycles), u(m.live_wrong_age()));
  uint64_t head_total = pmu_recovery_head.ready + pmu_recovery_head.empty;
  for (unsigned domain = 0; domain < pmu_recovery_head.waiting.size(); ++domain)
    head_total += pmu_recovery_head.waiting[domain];
  assert(head_total == m.pending_wrong_cycles);
  Log("Control pending head: ready cycles %llu, empty cycles %llu; "
      "waiting_domains=[%s] (cycles, domain index from 0)",
      u(pmu_recovery_head.ready), u(pmu_recovery_head.empty),
      compact_histogram(pmu_recovery_head.waiting).c_str());
}

// Keep the periodic and final PMU reports bounded. Set RAPTOR_PMU_VERBOSE=1
// when the full probe breakdown is needed for a focused investigation.
static void perf_compact()
{
  const auto u = [](uint64_t value) { return static_cast<unsigned long long>(value); };
  const uint64_t time_clint = *(uint64_t *)&VERILOG_CLINT(mtime);
  const long long time_clint_us = time_clint / RAPT_MTIME_FREQ_MHZ;
  Log("#inst: %lld, cycle: %lld, IPC: %2.3f, CLINT: %lld (us), %2.3f MIPS",
      pmu.instr_cnt, pmu.active_cycle,
      pmu.active_cycle ? (double)pmu.instr_cnt / pmu.active_cycle : 0.0,
      time_clint_us, time_clint_us ? (double)pmu.instr_cnt / time_clint_us : 0.0);
  Log("Stalls (cycles/pct_active, overlapping): IFU=%lld/%.1f%% EX|RS=%lld/%.1f%% "
      "EX|IoQ=%lld/%.1f%% L1D=%lld/%.1f%% SQ=%lld/%.1f%% no-commit=%lld/%.1f%%",
      pmu.ifu_stall_cycle, percentage(pmu.ifu_stall_cycle, pmu.active_cycle),
      pmu.exu_ooo_stall_cycle, percentage(pmu.exu_ooo_stall_cycle, pmu.active_cycle),
      pmu.exu_ioq_stall_cycle, percentage(pmu.exu_ioq_stall_cycle, pmu.active_cycle),
      pmu.lsu_l1d_stall_cycle, percentage(pmu.lsu_l1d_stall_cycle, pmu.active_cycle),
      pmu.lsu_sq_stall_cycle, percentage(pmu.lsu_sq_stall_cycle, pmu.active_cycle),
      pmu.wbu_stall_cycle, percentage(pmu.wbu_stall_cycle, pmu.active_cycle));
  Log("BPU Success: %lld, Fail: %lld, Rate: %2.1f%% "
      "(b: %lld, j: %lld, jr: %lld), call: %lld, ret: %lld",
      pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_fail_cnt,
      percentage(pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_cnt),
      pmu.bpu_b_fail, pmu.bpu_j_fail, pmu.bpu_jr_fail,
      pmu.call_inst_cnt, pmu.ret_inst_cnt);
  std::vector<std::pair<word_t, BranchHotspot>> hotspots(
      pmu_branch_hotspots.begin(), pmu_branch_hotspots.end());
  std::sort(hotspots.begin(), hotspots.end(), [](const auto &lhs, const auto &rhs) {
    if (lhs.second.misses != rhs.second.misses)
      return lhs.second.misses > rhs.second.misses;
    return lhs.first < rhs.first;
  });
  for (std::size_t index = 0; index < std::min<std::size_t>(4, hotspots.size()); ++index)
  {
    const auto &[pc, hotspot] = hotspots[index];
    const auto top_target = std::max_element(
        hotspot.targets.begin(), hotspot.targets.end(),
        [](const auto &lhs, const auto &rhs) {
          if (lhs.second != rhs.second)
            return lhs.second < rhs.second;
          return lhs.first > rhs.first;
        });
    Log("BPU hotspot %zu: pc=%016llx inst=%08x misses=%llu/%llu (%.1f%%) "
        "b/j/jr=%llu/%llu/%llu targets=%zu top=%016llx/%llu",
        index + 1, u(pc), hotspot.inst, u(hotspot.misses), u(hotspot.total),
        percentage(hotspot.misses, hotspot.total), u(hotspot.conditional),
        u(hotspot.jal), u(hotspot.jalr), hotspot.targets.size(),
        top_target == hotspot.targets.end() ? 0ull : u(top_target->first),
        top_target == hotspot.targets.end() ? 0ull : u(top_target->second));
  }
  Log("Rename checkpoints: pool full %lld cycles, allocation stalls %lld cycles, "
      "occupancy avg %.3f, peak %lld; recovery fence %lld cycles",
      pmu.rename_checkpoint_full_cycle, pmu.rename_checkpoint_stall_cycle,
      pmu.active_cycle ? (double)pmu.rename_checkpoint_occupancy_sum / pmu.active_cycle : 0.0,
      pmu.rename_checkpoint_peak, pmu.rename_recovery_fence_cycle);
  Log("Commit flush: branch %lld, non-branch %lld; branch recovery: %lld completed, "
      "%lld wait cycles (%4.2f cycles/completed), %lld overlaps",
      pmu.branch_flush_events, pmu.nonbranch_flush_events,
      pmu.branch_recovery_completed, pmu.branch_recovery_wait_cycles,
      pmu.branch_recovery_completed
          ? (double)pmu.branch_recovery_wait_cycles / pmu.branch_recovery_completed
          : 0.0,
      pmu.branch_recovery_overlap_events);
  report_recovery_metrics();
  Log("IFU stalls: total=%lld no-response=%lld redirect=%lld serializing=%lld; "
      "FQU full=%lld buffered=%lld avg=%.2f",
      pmu.ifu_stall_cycle, pmu.ifu_icache_miss_cycle, pmu.ifu_flush_cycle,
      pmu.ifu_empty_cycle, pmu.fqu_full_cycle, pmu.fqu_buffered_cycle,
      pmu.active_cycle ? (double)pmu.fqu_occupancy_sum / pmu.active_cycle : 0.0);
  Log("deliveries: %lld, instructions: %lld, avg/delivery: %4.2f, "
      "multi-slot deliveries: %lld (%2.1f%%)",
      pmu.ifu_fetch_cnt, pmu.ifu_fetch_inst_cnt,
      pmu.ifu_fetch_cnt ? (double)pmu.ifu_fetch_inst_cnt / pmu.ifu_fetch_cnt : 0.0,
      pmu.ifu_multi_fetch_cnt, percentage(pmu.ifu_multi_fetch_cnt, pmu.ifu_fetch_cnt));
  Log("Fetch probes (overlapping): BPU-taken %lld (%2.1f%%), first-control %lld (%2.1f%%), "
      "aux-conditional %lld (%2.1f%%), next-word unavailable %lld (%2.1f%%), "
      "downstream blocked %lld (%2.1f%%)",
      pmu.ifu_fetch_bpu_taken_cnt, percentage(pmu.ifu_fetch_bpu_taken_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_first_control_cnt,
      percentage(pmu.ifu_fetch_first_control_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_aux_conditional_cnt,
      percentage(pmu.ifu_fetch_aux_conditional_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_n1_unavailable_cnt,
      percentage(pmu.ifu_fetch_n1_unavailable_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_downstream_blocked_cycle,
      percentage(pmu.ifu_fetch_downstream_blocked_cycle, pmu.active_cycle));
  Log("ALQ selection: ready-entry cycles %lld, issued %lld, rebalance extra issues %lld; "
      "reclaim_allocations=%lld; issue_histogram=[%s]; extra_port_issues_ge2=%lld",
      pmu.alq_ready_entry_cycles, pmu.alq_issued, pmu.alq_rebalance_gain,
      pmu.alq_reclaim_allocations, compact_histogram(pmu_alq_issue_histogram).c_str(),
      pmu.alq_extra_port_issues);
  uint64_t dispatch_cycles = 0, unfilled_slots = 0, zero_progress_cycles = 0;
  uint64_t histogram_cycles = 0, histogram_instructions = 0, endpoint_cycles = 0;
  std::string dispatch_stops;
  for (unsigned reason = 0; reason < RtlConfig::DispatchStopCount; ++reason)
  {
    dispatch_cycles += pmu_dispatch_metrics.cycles[reason];
    unfilled_slots += pmu_dispatch_metrics.unfilled_slots[reason];
    zero_progress_cycles += pmu_dispatch_metrics.zero_progress_cycles[reason];
    if (reason)
      dispatch_stops += ' ';
    dispatch_stops += std::string(dispatch_reason_name(reason)) + "=" +
                      std::to_string(pmu_dispatch_metrics.cycles[reason]) + "/" +
                      std::to_string(pmu_dispatch_metrics.unfilled_slots[reason]) + "/" +
                      std::to_string(pmu_dispatch_metrics.zero_progress_cycles[reason]);
  }
  for (unsigned width = 0; width <= RtlConfig::DispatchWidth; ++width)
  {
    histogram_cycles += pmu_dispatch_metrics.histogram[width];
    histogram_instructions += width * pmu_dispatch_metrics.histogram[width];
  }
  for (unsigned domain = 0; domain < RtlConfig::ExecutionDomains; ++domain)
    endpoint_cycles += pmu_dispatch_metrics.endpoint_cycles[domain];
  assert(dispatch_cycles == (uint64_t)pmu.active_cycle && histogram_cycles == dispatch_cycles);
  assert(histogram_instructions == pmu_dispatch_metrics.accepted);
  assert(zero_progress_cycles == pmu_dispatch_metrics.histogram[0]);
  assert(endpoint_cycles == pmu_dispatch_metrics.cycles[RtlConfig::DispatchStopEndpoint]);
  assert(unfilled_slots + pmu_dispatch_metrics.accepted ==
         RtlConfig::DispatchWidth * dispatch_cycles);
  uint64_t blocked_cycles = 0, pending_cycles = 0, pending_sum = 0;
  uint64_t pending_peak = 0, pending_domain_sum = 0, branch_classified = 0;
  for (const auto count : pmu_rob_dispatch_metrics.blocked_domains)
    blocked_cycles += count;
  for (unsigned index = 0; index <= RtlConfig::ROBEntries; ++index)
  {
    const uint64_t count = pmu_rob_dispatch_metrics.pending_histogram[index];
    pending_cycles += count;
    pending_sum += index * count;
    if (count)
      pending_peak = index;
  }
  for (const auto count : pmu_rob_dispatch_metrics.pending_domain_sum)
    pending_domain_sum += count;
  for (const auto count : pmu_branch_capacity_reasons)
    branch_classified += count;
  assert(blocked_cycles == pmu_rob_dispatch_metrics.oldest_blocked_cycles);
  assert(pending_cycles == static_cast<uint64_t>(pmu.active_cycle));
  assert(pending_sum == pmu_rob_dispatch_metrics.pending_sum);
  assert(pending_peak == pmu_rob_dispatch_metrics.pending_peak);
  assert(pending_domain_sum == pmu_rob_dispatch_metrics.pending_sum);
  assert(branch_classified == pmu_rob_dispatch_metrics.blocked_domains[kPmuBranchDomain]);
  assert(pmu.instr_cnt == pmu.ld_inst_cnt + pmu.st_inst_cnt + pmu.alu_inst_cnt +
                              pmu.b_inst_cnt + pmu.csr_inst_cnt + pmu.other_inst_cnt +
                              pmu.jal_inst_cnt + pmu.jalr_inst_cnt);
  Log("Dispatch stops (cycles/unfilled_slots/zero_progress_cycles): %s",
      dispatch_stops.c_str());
  Log("Dispatch histogram: [%s]", compact_histogram(pmu_dispatch_metrics.histogram).c_str());
  Log("Dispatch endpoint domains: cycles [%s] (index from 0)",
      compact_histogram(pmu_dispatch_metrics.endpoint_cycles).c_str());
  Log("Dispatch accounting: cycles %" PRIu64 ", width %u, accepted %" PRIu64
      ", unfilled %" PRIu64,
      dispatch_cycles, RtlConfig::DispatchWidth, pmu_dispatch_metrics.accepted,
      unfilled_slots);
  Log("ROB dispatch steering: candidates %" PRIu64 ", accepted %" PRIu64
      ", bypass %" PRIu64 ", oldest blocked %" PRIu64
      ", pending avg %.3f, peak %" PRIu64,
      pmu_rob_dispatch_metrics.candidates, pmu_rob_dispatch_metrics.accepted,
      pmu_rob_dispatch_metrics.bypass, pmu_rob_dispatch_metrics.oldest_blocked_cycles,
      pmu.active_cycle ? (double)pmu_rob_dispatch_metrics.pending_sum / pmu.active_cycle : 0.0,
      pmu_rob_dispatch_metrics.pending_peak);
  Log("ROB dispatch blocked domains: cycles [%s] (index from 0)",
      compact_histogram(pmu_rob_dispatch_metrics.blocked_domains).c_str());
  Log("ROB dispatch pending histogram 0..%u: [%s]", RtlConfig::ROBEntries,
      compact_histogram(pmu_rob_dispatch_metrics.pending_histogram).c_str());
  Log("ROB dispatch pending domains 0..%u: instruction-cycles [%s], peak [%s]",
      RtlConfig::ExecutionDomains - 1,
      compact_histogram(pmu_rob_dispatch_metrics.pending_domain_sum).c_str(),
      compact_histogram(pmu_rob_dispatch_metrics.pending_domain_peak).c_str());
  Log("L1I: %lld refill starts, %lld refill-FSM service cycles, %4.2f cycles/start; "
      "%lld response consumes, %lld delivered packets",
      pmu.l1i_cache_miss_cnt, pmu.l1i_cache_miss_cycle,
      pmu.l1i_cache_miss_cnt
          ? (double)pmu.l1i_cache_miss_cycle / pmu.l1i_cache_miss_cnt
          : 0.0,
      pmu.ifu_fetch_response_cnt, pmu.ifu_fetch_cnt);
  // LD_A tag-ready cycles may repeat under holds. LD_A->LD_D starts include
  // cache refills and uncached loads, so neither count defines a cache miss rate.
  Log("L1D activity: tag_ready_cycles=%lld bus_load_starts=%lld bus_load_cycles=%lld "
      "bus_cycles_per_start=%.2f (LD_A->LD_D starts, LD_D service cycles)",
      pmu.l1d_cache_hit_cnt, pmu.l1d_cache_miss_cnt, pmu.l1d_cache_miss_cycle,
      pmu.l1d_cache_miss_cnt
          ? (double)pmu.l1d_cache_miss_cycle / pmu.l1d_cache_miss_cnt
          : 0.0);
}

void perf()
{
  report_axi_metrics();
  if (const char *verbose = std::getenv("RAPTOR_PMU_VERBOSE");
      !verbose || std::string(verbose) != "1")
  {
    perf_compact();
    return;
  }
  Log("======== Instruction Analysis ========");
  uint64_t time_clint = *(uint64_t *)&VERILOG_CLINT(mtime);
  // Convert mtime (ticking at RAPT_MTIME_FREQ_MHZ) to microseconds.
  long long int time_clint_us = (long long int)(time_clint / RAPT_MTIME_FREQ_MHZ);
  double IPC = pmu.active_cycle
                   ? static_cast<double>(pmu.instr_cnt) / pmu.active_cycle
                   : 0.0;
  double MIPS = time_clint_us
                    ? static_cast<double>(pmu.instr_cnt) / time_clint_us
                    : 0.0;
  Log("#inst: %lld, cycle: %lld, "
      "IPC: %2.3f, CLINT: %lld (us), %2.3f MIPS",
      pmu.instr_cnt, pmu.active_cycle, IPC, (time_clint_us), MIPS);
  Log("|%6s, %%|%6s, %%|%6s, %%|%6s, %%|%6s, %%|%6s, %%|%6s,  %%|%6s,  %%|",
      "LD", "ST", "ALU", "BR", "CSR", "OTH", "JAL", "JALR");
  Log("|%6.0e,%2.0f|%6.0e,%2.0f|%6.0e,%2.0f"
      "|%6.0e,%2.0f|%6.0e,%2.0f|%6.0e,%2.0f"
      "|%6.0e,%3.0f|%6.0e,%3.0f|",
      (double)pmu.ld_inst_cnt, percentage(pmu.ld_inst_cnt, pmu.instr_cnt),
      (double)pmu.st_inst_cnt, percentage(pmu.st_inst_cnt, pmu.instr_cnt),
      (double)pmu.alu_inst_cnt, percentage(pmu.alu_inst_cnt, pmu.instr_cnt),
      (double)pmu.b_inst_cnt, percentage(pmu.b_inst_cnt, pmu.instr_cnt),
      (double)pmu.csr_inst_cnt, percentage(pmu.csr_inst_cnt, pmu.instr_cnt),
      (double)pmu.other_inst_cnt, percentage(pmu.other_inst_cnt, pmu.instr_cnt),
      (double)pmu.jal_inst_cnt, percentage(pmu.jal_inst_cnt, pmu.instr_cnt),
      (double)pmu.jalr_inst_cnt, percentage(pmu.jalr_inst_cnt, pmu.instr_cnt));
  Log("======== Stall Probes (categories may overlap) ========");
  Log("|%6s, %%|%6s, %%|%6s, %%|%6s, %%|%6s, %%|%6s, %%|",
      "IFU", "EX|RS", "EX|IoQ", "L1D", "SQ", "NO COMMIT");
  Log("|%6.0e,%2.0f|%6.0e,%2.0f|%6.0e,%2.0f|%6.0e,%2.0f|%6.0e,%2.0f|%6.0e,%2.0f|",
      (double)pmu.ifu_stall_cycle, percentage(pmu.ifu_stall_cycle, pmu.active_cycle),
      (double)pmu.exu_ooo_stall_cycle, percentage(pmu.exu_ooo_stall_cycle, pmu.active_cycle),
      (double)pmu.exu_ioq_stall_cycle, percentage(pmu.exu_ioq_stall_cycle, pmu.active_cycle),
      (double)pmu.lsu_l1d_stall_cycle, percentage(pmu.lsu_l1d_stall_cycle, pmu.active_cycle),
      (double)pmu.lsu_sq_stall_cycle, percentage(pmu.lsu_sq_stall_cycle, pmu.active_cycle),
      (double)pmu.wbu_stall_cycle, percentage(pmu.wbu_stall_cycle, pmu.active_cycle));
  Log("BPU Success: %lld, Fail: %lld, Rate: %2.1f%% "
      "(b: %lld, j: %lld, jr: %lld), call: %lld, ret: %lld",
      pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_fail_cnt,
      percentage(pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_cnt),
      pmu.bpu_b_fail, pmu.bpu_j_fail, pmu.bpu_jr_fail,
      pmu.call_inst_cnt, pmu.ret_inst_cnt);
  Log("Shadow direction predictors (commit-stream misses/branches/rate):");
  for (const auto &predictor : pmu_shadow_predictors)
    Log("  %-28s %llu/%llu (%4.1f%%); actual-hybrid=%llu rescue/hurt=%llu/%llu",
        predictor.name,
        static_cast<unsigned long long>(predictor.misses),
        static_cast<unsigned long long>(predictor.total),
        percentage(predictor.misses, predictor.total),
        static_cast<unsigned long long>(predictor.actual_hybrid_misses),
        static_cast<unsigned long long>(predictor.rescues),
        static_cast<unsigned long long>(predictor.hurts));
  std::vector<std::pair<word_t, BranchHotspot>> sorted_branch_hotspots(
      pmu_branch_hotspots.begin(), pmu_branch_hotspots.end());
  std::sort(sorted_branch_hotspots.begin(), sorted_branch_hotspots.end(),
            [](const auto &lhs, const auto &rhs) {
              if (lhs.second.misses != rhs.second.misses)
                return lhs.second.misses > rhs.second.misses;
              return lhs.first < rhs.first;
            });
  Log("BPU miss hotspots (pc/inst/miss/total/rate/type-counts b,j,jr):");
  for (std::size_t index = 0;
       index < std::min<std::size_t>(4, sorted_branch_hotspots.size()); ++index)
  {
    const auto &[pc, hotspot] = sorted_branch_hotspots[index];
    std::vector<std::pair<word_t, uint64_t>> sorted_targets(hotspot.targets.begin(),
                                                            hotspot.targets.end());
    std::sort(sorted_targets.begin(), sorted_targets.end(),
              [](const auto &lhs, const auto &rhs) {
                return lhs.second > rhs.second;
              });
    const word_t top_target = sorted_targets.empty() ? 0 : sorted_targets[0].first;
    const uint64_t top_target_count = sorted_targets.empty() ? 0 : sorted_targets[0].second;
    Log("  %016llx/%08x: %llu/%llu (%4.1f%%), %llu,%llu,%llu; targets=%zu "
        "top=%016llx/%llu",
        static_cast<unsigned long long>(pc), hotspot.inst,
        static_cast<unsigned long long>(hotspot.misses),
        static_cast<unsigned long long>(hotspot.total),
        percentage(hotspot.misses, hotspot.total),
        static_cast<unsigned long long>(hotspot.conditional),
        static_cast<unsigned long long>(hotspot.jal),
        static_cast<unsigned long long>(hotspot.jalr), hotspot.targets.size(),
        static_cast<unsigned long long>(top_target),
        static_cast<unsigned long long>(top_target_count));
  }
  Log("hazard cycle of ifu_sys: %6lld,%2.0f%%, rou_cycle: %6lld,%2.0f%% (structural)",
      pmu.ifu_sys_hazard_cycle, percentage(pmu.ifu_sys_hazard_cycle, pmu.active_cycle),
      pmu.rou_hazard_cycle, percentage(pmu.rou_hazard_cycle, pmu.active_cycle));
  Log("Rename checkpoints: pool full %lld cycles, allocation stalls %lld cycles, "
      "occupancy avg %.3f, peak %lld; recovery fence %lld cycles",
      pmu.rename_checkpoint_full_cycle, pmu.rename_checkpoint_stall_cycle,
      pmu.active_cycle ? (double)pmu.rename_checkpoint_occupancy_sum / pmu.active_cycle : 0.0,
      pmu.rename_checkpoint_peak, pmu.rename_recovery_fence_cycle);
  Log("Early recovery: redirects %lld, pending-fence window %lld cycles",
      pmu.recovery_early_redirect_events, pmu.rename_recovery_fence_cycle);
  Log("LSU fwd: %lld, sq_conflict: %lld", pmu.lsu_fwd_cnt, pmu.lsu_sq_conflict_cnt);
  // Multi-commit shares use exact retired-instruction counts, not 2*cycles.
  long long int multi_cycles = pmu.commit_2_cycle + pmu.commit_wide_cycle;
  long long int commit_cycles = pmu.commit_1_cycle + multi_cycles;
  Log("Multi commit: %lld cycles, %2.1f%% of commit cycles, %2.1f%% of insts",
      multi_cycles, percentage(multi_cycles, commit_cycles),
      percentage(pmu.commit_multi_inst, pmu.instr_cnt));
  Log("Early resteer: %lld events (decode-stage IFU corrections)", pmu.early_resteer_cnt);
  Log("Commit flush: branch %lld, non-branch %lld; branch recovery: %lld completed, "
      "%lld wait cycles (%4.2f cycles/completed), %lld overlaps",
      pmu.branch_flush_events, pmu.nonbranch_flush_events,
      pmu.branch_recovery_completed, pmu.branch_recovery_wait_cycles,
      pmu.branch_recovery_completed
          ? (double)pmu.branch_recovery_wait_cycles / pmu.branch_recovery_completed
          : 0.0,
      pmu.branch_recovery_overlap_events);
  report_recovery_metrics();

  // -------------------------------------------------------------------
  // IFU stall decomposition (Raptor-local, mutually exclusive roots).
  // -------------------------------------------------------------------
  Log("======== IFU Stall Decomposition ========");
  Log("|%10s, %%|%10s, %%|%10s, %%|%10s, %%|",
      "IFU TOTAL", "L1I/PTW", "RESP STAGE", "SERIAL");
  Log("|%10.0e,%3.0f|%10.0e,%3.0f|%10.0e,%3.0f|%10.0e,%3.0f|",
      (double)pmu.ifu_stall_cycle, percentage(pmu.ifu_stall_cycle, pmu.active_cycle),
      (double)pmu.ifu_icache_miss_cycle,
      percentage(pmu.ifu_icache_miss_cycle, pmu.ifu_stall_cycle),
      (double)pmu.ifu_flush_cycle, percentage(pmu.ifu_flush_cycle, pmu.ifu_stall_cycle),
      (double)pmu.ifu_empty_cycle, percentage(pmu.ifu_empty_cycle, pmu.ifu_stall_cycle));
  Log("IFU probes (overlapping): total %lld, no-response %lld, redirect %lld, "
      "serializing %lld",
      pmu.ifu_stall_cycle, pmu.ifu_icache_miss_cycle,
      pmu.ifu_flush_cycle, pmu.ifu_empty_cycle);
  Log("response activity probes: redirect %lld, empty-buffer arrival %lld",
      pmu.ifu_response_after_redirect_cycle, pmu.ifu_response_after_l1i_gap_cycle);
  Log("response-stage direct-bypass candidates: %lld",
      pmu.ifu_response_bypass_candidate_cycle);
  Log("no-response roots: refill/PTW %lld, SRAM warmup %lld, tag miss %lld, "
      "next-word miss %lld, other %lld",
      pmu.ifu_no_response_refill_cycle, pmu.ifu_no_response_sram_warmup_cycle,
      pmu.ifu_no_response_tag_miss_cycle, pmu.ifu_no_response_nextword_miss_cycle,
      pmu.ifu_icache_miss_cycle - pmu.ifu_no_response_refill_cycle -
          pmu.ifu_no_response_sram_warmup_cycle - pmu.ifu_no_response_tag_miss_cycle -
          pmu.ifu_no_response_nextword_miss_cycle);
  Log("L1I refill starts: line miss %lld, current-word hole %lld, "
      "next-line miss %lld, next-word hole %lld",
      pmu.l1i_refill_start_line_miss, pmu.l1i_refill_start_current_hole,
      pmu.l1i_refill_start_next_line_miss, pmu.l1i_refill_start_next_hole);
  Log("FQU: full %lld cycles, buffered %lld cycles, avg occupancy %4.2f instructions",
      pmu.fqu_full_cycle, pmu.fqu_buffered_cycle,
      pmu.active_cycle ? (double)pmu.fqu_occupancy_sum / pmu.active_cycle : 0.0);

  Log("======== Fetch Delivery ========");
  Log("deliveries: %lld, instructions: %lld, avg/delivery: %4.2f, "
      "multi-slot deliveries: %lld (%2.1f%%)",
      pmu.ifu_fetch_cnt, pmu.ifu_fetch_inst_cnt,
      pmu.ifu_fetch_cnt ? (double)pmu.ifu_fetch_inst_cnt / pmu.ifu_fetch_cnt : 0.0,
      pmu.ifu_multi_fetch_cnt, percentage(pmu.ifu_multi_fetch_cnt, pmu.ifu_fetch_cnt));
  Log("L1I response consumes: %lld; auxiliary conditional queries: %lld "
      "(%2.1f%% consumes, %4.1f / 1K active cycles)",
      pmu.ifu_fetch_response_cnt, pmu.ifu_fetch_aux_conditional_cnt,
      percentage(pmu.ifu_fetch_aux_conditional_cnt, pmu.ifu_fetch_response_cnt),
      pmu.active_cycle
          ? 1000.0 * (double)pmu.ifu_fetch_aux_conditional_cnt / pmu.active_cycle
          : 0.0);
  Log("Non-first direct-JAL packs: %lld (%2.1f%% response consumes)",
      pmu.ifu_fetch_nonfirst_jal_pack_cnt,
      percentage(pmu.ifu_fetch_nonfirst_jal_pack_cnt, pmu.ifu_fetch_response_cnt));
  Log("Non-first conditional packs: %lld (%2.1f%% response consumes)",
      pmu.ifu_fetch_nonfirst_cond_pack_cnt,
      percentage(pmu.ifu_fetch_nonfirst_cond_pack_cnt, pmu.ifu_fetch_response_cnt));
  Log("predicted target-steered packets: %lld (%2.1f%% response consumes)",
      pmu.ifu_fetch_target_steer_cnt,
      percentage(pmu.ifu_fetch_target_steer_cnt, pmu.ifu_fetch_response_cnt));
  Log("next-word unavailable roots: unaligned R32+R32 %lld (%2.1f%%), "
      "L1I/PMP %lld (%2.1f%%)",
      pmu.ifu_fetch_n1_unavailable_unaligned_cnt,
      percentage(pmu.ifu_fetch_n1_unavailable_unaligned_cnt, pmu.ifu_fetch_response_cnt),
      pmu.ifu_fetch_n1_unavailable_l1i_cnt,
      percentage(pmu.ifu_fetch_n1_unavailable_l1i_cnt, pmu.ifu_fetch_response_cnt));
  Log("Fetch probes (overlapping): BPU-taken %lld (%2.1f%%), first-control %lld (%2.1f%%), "
      "aux-conditional %lld (%2.1f%%), next-word unavailable %lld (%2.1f%%), "
      "downstream blocked %lld (%2.1f%%)",
      pmu.ifu_fetch_bpu_taken_cnt, percentage(pmu.ifu_fetch_bpu_taken_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_first_control_cnt,
      percentage(pmu.ifu_fetch_first_control_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_aux_conditional_cnt,
      percentage(pmu.ifu_fetch_aux_conditional_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_n1_unavailable_cnt,
      percentage(pmu.ifu_fetch_n1_unavailable_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_downstream_blocked_cycle,
      percentage(pmu.ifu_fetch_downstream_blocked_cycle, pmu.active_cycle));

  // -------------------------------------------------------------------
  // Structural-full events. ALQ is the integer ALU reservation station;
  // it must not be presented as an aggregate of every reservation station.
  // -------------------------------------------------------------------
  Log("======== Structural Full (events / cycles, %% of total) ========");
  Log("|%10s|%14s|%10s|%13s|%10s|%13s|%10s|%10s|",
      "ALQ EVT", "ALQ CYC, %", "IOQ EVT", "IOQ CYC, %",
      "UOQ EVT", "UOQ CYC, %", "ROB EVT", "SQ EVT/CYC");
  Log("|%10lld|%9.0e,%4.1f|%10lld|%8.0e,%4.1f|%10lld|%8.0e,%4.1f|%10lld|%5lld/%4.1f|",
      pmu.rs_full_events, (double)pmu.rs_full_cycle,
      percentage(pmu.rs_full_cycle, pmu.active_cycle),
      pmu.ioq_full_events, (double)pmu.ioq_full_cycle,
      percentage(pmu.ioq_full_cycle, pmu.active_cycle),
      pmu.uoq_blocked_events, (double)pmu.uoq_blocked_cycle,
      percentage(pmu.uoq_blocked_cycle, pmu.active_cycle),
      pmu.rob_full_events, pmu.sq_full_events,
      percentage(pmu.sq_full_cycle, pmu.active_cycle));

  // -------------------------------------------------------------------
  // Commit-width distribution.
  // -------------------------------------------------------------------
  Log("======== Commit Width Distribution ========");
  Log("|%13s, %%|%13s, %%|%13s, %%|  avg/cycle: %5.3f",
      "0 (stall)", "1 (single)", "2 (dual)",
      pmu.active_cycle ? (double)pmu.instr_cnt / pmu.active_cycle : 0.0);
  Log("|%12.0e,%3.0f|%12.0e,%3.0f|%12.0e,%3.0f|",
      (double)pmu.wbu_stall_cycle, percentage(pmu.wbu_stall_cycle, pmu.active_cycle),
      (double)pmu.commit_1_cycle, percentage(pmu.commit_1_cycle, pmu.active_cycle),
      (double)pmu.commit_2_cycle, percentage(pmu.commit_2_cycle, pmu.active_cycle));
  Log("3+ commits: %lld cycles (%2.1f%%)", pmu.commit_wide_cycle,
      percentage(pmu.commit_wide_cycle, pmu.active_cycle));
  Log("ROB head zero-retire roots: empty=%llu states[CM,WB,EX,DP]=[%s]",
      static_cast<unsigned long long>(pmu_rob_head_stalls.empty),
      compact_histogram(pmu_rob_head_stalls.state).c_str());
  Log("ROB head waiting domains: dispatch=[%s] execute=[%s]; WB store=%llu drain=%llu",
      compact_histogram(pmu_rob_head_stalls.dispatch_domain).c_str(),
      compact_histogram(pmu_rob_head_stalls.execute_domain).c_str(),
      static_cast<unsigned long long>(pmu_rob_head_stalls.store_wait),
      static_cast<unsigned long long>(pmu_rob_head_stalls.drain_wait));
  Log("IOQ head during memory EX stalls: samples=%llu missing=%llu "
      "load/store/atomic=%llu/%llu/%llu",
      static_cast<unsigned long long>(pmu_ioq_head_stalls.samples),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.missing),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.load),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.store),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.atomic));
  Log("IOQ head roots (overlap): pr1/pr2=%llu/%llu addr_unready=%llu complete=%llu "
      "req_head=%llu issueable=%llu older_block=%llu miss_wait=%llu check_wait=%llu ready=%llu",
      static_cast<unsigned long long>(pmu_ioq_head_stalls.pr1_busy),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.pr2_busy),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.addr_unready),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.complete),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.request_head),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.issueable),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.older_blocked),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.miss_wait),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.store_check_wait),
      static_cast<unsigned long long>(pmu_ioq_head_stalls.completion_ready));
  Log("L1D WB states [idle scan read capture wait clean]=[%s]; dirty=%llu hold=%llu "
      "global_req=%llu drain_req=%llu local_store_ready=%llu cache_drain=%llu",
      compact_histogram(pmu_l1d_writeback.state).c_str(),
      static_cast<unsigned long long>(pmu_l1d_writeback.dirty),
      static_cast<unsigned long long>(pmu_l1d_writeback.hold),
      static_cast<unsigned long long>(pmu_l1d_writeback.global_request),
      static_cast<unsigned long long>(pmu_l1d_writeback.drain_request),
      static_cast<unsigned long long>(pmu_l1d_writeback.local_store_ready),
      static_cast<unsigned long long>(pmu_l1d_writeback.cache_drain));

  // -------------------------------------------------------------------
  // Rename / dispatch status mix.
  // -------------------------------------------------------------------
  Log("======== Rename/Dispatch Status ========");
  Log("ALQ selection: ready-entry cycles %lld, issued %lld, rebalance extra issues %lld; "
      "reclaim_allocations=%lld; issue_histogram=[%s]; extra_port_issues_ge2=%lld",
      pmu.alq_ready_entry_cycles, pmu.alq_issued, pmu.alq_rebalance_gain,
      pmu.alq_reclaim_allocations, compact_histogram(pmu_alq_issue_histogram).c_str(),
      pmu.alq_extra_port_issues);
  uint64_t dispatch_cycles = 0, unfilled_slots = 0, zero_progress_cycles = 0;
  uint64_t histogram_cycles = 0, histogram_instructions = 0, endpoint_cycles = 0;
  std::string dispatch_stops;
  for (unsigned r = 0; r < RtlConfig::DispatchStopCount; r++)
  {
    dispatch_cycles += pmu_dispatch_metrics.cycles[r];
    unfilled_slots += pmu_dispatch_metrics.unfilled_slots[r];
    zero_progress_cycles += pmu_dispatch_metrics.zero_progress_cycles[r];
    if (r)
      dispatch_stops += ' ';
    dispatch_stops += std::string(dispatch_reason_name(r)) + "=" +
                      std::to_string(pmu_dispatch_metrics.cycles[r]) + "/" +
                      std::to_string(pmu_dispatch_metrics.unfilled_slots[r]) + "/" +
                      std::to_string(pmu_dispatch_metrics.zero_progress_cycles[r]);
  }
  Log("Dispatch stops (cycles/unfilled_slots/zero_progress_cycles): %s",
      dispatch_stops.c_str());
  for (unsigned n = 0; n <= RtlConfig::DispatchWidth; n++)
  {
    histogram_cycles += pmu_dispatch_metrics.histogram[n];
    histogram_instructions += n * pmu_dispatch_metrics.histogram[n];
  }
  Log("Dispatch histogram: [%s]", compact_histogram(pmu_dispatch_metrics.histogram).c_str());
  Log("Dispatch endpoint domains: cycles [%s] (index from 0)",
      compact_histogram(pmu_dispatch_metrics.endpoint_cycles).c_str());
  for (unsigned d = 0; d < RtlConfig::ExecutionDomains; d++)
    endpoint_cycles += pmu_dispatch_metrics.endpoint_cycles[d];
  assert(dispatch_cycles == (uint64_t)pmu.active_cycle && histogram_cycles == dispatch_cycles);
  assert(histogram_instructions == pmu_dispatch_metrics.accepted);
  assert(zero_progress_cycles == pmu_dispatch_metrics.histogram[0]);
  assert(endpoint_cycles == pmu_dispatch_metrics.cycles[RtlConfig::DispatchStopEndpoint]);
  assert(unfilled_slots + pmu_dispatch_metrics.accepted ==
         RtlConfig::DispatchWidth * dispatch_cycles);
  Log("Dispatch accounting: cycles %" PRIu64 ", width %u, accepted %" PRIu64
      ", unfilled %" PRIu64,
      dispatch_cycles, RtlConfig::DispatchWidth, pmu_dispatch_metrics.accepted,
      unfilled_slots);
  Log("ROB dispatch steering: candidates %" PRIu64 ", accepted %" PRIu64
      ", bypass %" PRIu64 ", oldest blocked %" PRIu64
      ", pending avg %.3f, peak %" PRIu64,
      pmu_rob_dispatch_metrics.candidates, pmu_rob_dispatch_metrics.accepted,
      pmu_rob_dispatch_metrics.bypass, pmu_rob_dispatch_metrics.oldest_blocked_cycles,
      pmu.active_cycle
          ? static_cast<double>(pmu_rob_dispatch_metrics.pending_sum) / pmu.active_cycle
          : 0.0,
      pmu_rob_dispatch_metrics.pending_peak);
  uint64_t steer_blocked_cycles = 0;
  Log("ROB dispatch blocked domains: cycles [%s] (index from 0)",
      compact_histogram(pmu_rob_dispatch_metrics.blocked_domains).c_str());
  for (unsigned d = 0; d < RtlConfig::ExecutionDomains; d++)
    steer_blocked_cycles += pmu_rob_dispatch_metrics.blocked_domains[d];
  assert(steer_blocked_cycles == pmu_rob_dispatch_metrics.oldest_blocked_cycles);
  uint64_t branch_classified = 0;
  Log("ROB branch capacity reasons: cycles [%s] (index from 0)",
      compact_histogram(pmu_branch_capacity_reasons).c_str());
  for (unsigned reason = 0; reason < pmu_branch_capacity_reasons.size(); ++reason)
    branch_classified += pmu_branch_capacity_reasons[reason];
  assert(branch_classified == pmu_rob_dispatch_metrics.blocked_domains[kPmuBranchDomain]);
  uint64_t steer_histogram_cycles = 0, steer_histogram_pending = 0;
  uint64_t steer_histogram_peak = 0;
  for (unsigned n = 0; n <= RtlConfig::ROBEntries; n++)
  {
    const uint64_t cycles = pmu_rob_dispatch_metrics.pending_histogram[n];
    steer_histogram_cycles += cycles;
    steer_histogram_pending += n * cycles;
    if (cycles)
      steer_histogram_peak = n;
  }
  Log("ROB dispatch pending histogram 0..%u: [%s]", RtlConfig::ROBEntries,
      compact_histogram(pmu_rob_dispatch_metrics.pending_histogram).c_str());
  assert(steer_histogram_cycles == static_cast<uint64_t>(pmu.active_cycle));
  assert(steer_histogram_pending == pmu_rob_dispatch_metrics.pending_sum);
  assert(steer_histogram_peak == pmu_rob_dispatch_metrics.pending_peak);
  uint64_t steer_pending_domain_sum = 0;
  for (unsigned d = 0; d < RtlConfig::ExecutionDomains; d++)
    steer_pending_domain_sum += pmu_rob_dispatch_metrics.pending_domain_sum[d];
  Log("ROB dispatch pending domains 0..%u: instruction-cycles [%s], peak [%s]",
      RtlConfig::ExecutionDomains - 1,
      compact_histogram(pmu_rob_dispatch_metrics.pending_domain_sum).c_str(),
      compact_histogram(pmu_rob_dispatch_metrics.pending_domain_peak).c_str());
  assert(steer_pending_domain_sum == pmu_rob_dispatch_metrics.pending_sum);
  Log("Dispatch status (cycles, pct_active): running=%lld,%.1f%% blocked=%lld,%.1f%% "
      "idle=%lld,%.1f%% squashing=%lld,%.1f%%",
      pmu.dispatch_running_cycle, percentage(pmu.dispatch_running_cycle, pmu.active_cycle),
      pmu.dispatch_blocked_cycle, percentage(pmu.dispatch_blocked_cycle, pmu.active_cycle),
      pmu.dispatch_idle_cycle, percentage(pmu.dispatch_idle_cycle, pmu.active_cycle),
      pmu.dispatch_squash_cycle, percentage(pmu.dispatch_squash_cycle, pmu.active_cycle));
  assert(pmu.instr_cnt ==
         (pmu.ld_inst_cnt + pmu.st_inst_cnt + pmu.alu_inst_cnt +
          pmu.b_inst_cnt + pmu.csr_inst_cnt + pmu.other_inst_cnt +
          pmu.jal_inst_cnt + pmu.jalr_inst_cnt));
  Log("======== Cache/Translation Analysis ========");
  // A fetch packet can cause more than one sector/line refill and can be
  // redirected before it completes.  Therefore `fetch packets - refills` is
  // not a cache-hit count and must not be used to manufacture a hit rate or
  // AMAT.  Report only directly observed L1I refill events/service cycles.
  Log("L1I: %lld refill starts, %lld refill-FSM service cycles, %4.2f cycles/start; "
      "%lld response consumes, %lld delivered packets",
      pmu.l1i_cache_miss_cnt, pmu.l1i_cache_miss_cycle,
      pmu.l1i_cache_miss_cnt
          ? (double)pmu.l1i_cache_miss_cycle / pmu.l1i_cache_miss_cnt
          : 0.0,
      pmu.ifu_fetch_response_cnt, pmu.ifu_fetch_cnt);
  // LD_A tag-ready cycles may repeat under holds. LD_A->LD_D starts include
  // cache refills and uncached loads, so neither count defines a cache miss rate.
  Log("L1D activity: tag_ready_cycles=%lld bus_load_starts=%lld bus_load_cycles=%lld "
      "bus_cycles_per_start=%.2f (LD_A->LD_D starts, LD_D service cycles)",
      pmu.l1d_cache_hit_cnt, pmu.l1d_cache_miss_cnt, pmu.l1d_cache_miss_cycle,
      pmu.l1d_cache_miss_cnt
          ? (double)pmu.l1d_cache_miss_cycle / pmu.l1d_cache_miss_cnt
          : 0.0);
  Log("TLB (misses/ptw_cycles/pct_active): ITLB=%lld/%lld/%.1f%% "
      "STLB=%lld/%lld/%.1f%% LTLB=%lld/%lld/%.1f%%",
      pmu.itlb_ptw_count, pmu.itlb_ptw_cycle, percentage(pmu.itlb_ptw_cycle, pmu.active_cycle),
      pmu.stlb_ptw_count, pmu.stlb_ptw_cycle, percentage(pmu.stlb_ptw_cycle, pmu.active_cycle),
      pmu.ltlb_ptw_count, pmu.ltlb_ptw_cycle, percentage(pmu.ltlb_ptw_cycle, pmu.active_cycle));
}

PmuSnapshot perf_snapshot()
{
  PmuSnapshot result;
  auto add = [&](const std::string &name, uint64_t value) {
    result.emplace_back(name, value);
  };
  add("active_cycle", pmu.active_cycle);
  add("instr_cnt", pmu.instr_cnt);
  add("ld_inst_cnt", pmu.ld_inst_cnt);
  add("st_inst_cnt", pmu.st_inst_cnt);
  add("alu_inst_cnt", pmu.alu_inst_cnt);
  add("bpu_cnt", pmu.bpu_cnt);
  add("bpu_fail_cnt", pmu.bpu_fail_cnt);
  add("ifu_stall_cycle", pmu.ifu_stall_cycle);
  add("exu_ooo_stall_cycle", pmu.exu_ooo_stall_cycle);
  add("exu_ioq_stall_cycle", pmu.exu_ioq_stall_cycle);
  add("lsu_l1d_stall_cycle", pmu.lsu_l1d_stall_cycle);
  add("lsu_sq_stall_cycle", pmu.lsu_sq_stall_cycle);
  add("wbu_stall_cycle", pmu.wbu_stall_cycle);
  add("ifu_fetch_downstream_blocked_cycle", pmu.ifu_fetch_downstream_blocked_cycle);
  add("rename_checkpoint_full_cycle", pmu.rename_checkpoint_full_cycle);
  add("rename_recovery_fence_cycle", pmu.rename_recovery_fence_cycle);
  add("l1i_cache_miss_cnt", pmu.l1i_cache_miss_cnt);
  add("l1i_cache_miss_cycle", pmu.l1i_cache_miss_cycle);
  add("ltlb_ptw_cycle", pmu.ltlb_ptw_cycle);
  add("stlb_ptw_cycle", pmu.stlb_ptw_cycle);
  add("itlb_ptw_cycle", pmu.itlb_ptw_cycle);
  add("ioq_head_samples", pmu_ioq_head_stalls.samples);
  add("ioq_head_missing", pmu_ioq_head_stalls.missing);
  add("ioq_head_load", pmu_ioq_head_stalls.load);
  add("ioq_head_store", pmu_ioq_head_stalls.store);
  add("ioq_head_addr_unready", pmu_ioq_head_stalls.addr_unready);
  add("ioq_head_complete", pmu_ioq_head_stalls.complete);
  add("ioq_head_request_head", pmu_ioq_head_stalls.request_head);
  add("ioq_head_b_request_head", pmu_ioq_head_stalls.b_request_head);
  add("ioq_head_eligible_no_request", pmu_ioq_head_stalls.eligible_no_request);
  add("ioq_head_issueable", pmu_ioq_head_stalls.issueable);
  add("ioq_head_older_blocked", pmu_ioq_head_stalls.older_blocked);
  add("ioq_head_miss_wait", pmu_ioq_head_stalls.miss_wait);
  add("ioq_head_store_check_wait", pmu_ioq_head_stalls.store_check_wait);
  add("ioq_head_completion_ready", pmu_ioq_head_stalls.completion_ready);
  add("ioq_b_occupied_cycles", pmu_ioq_b_occupied_cycles);
  add("l1d_wb_hold", pmu_l1d_writeback.hold);
  add("l1d_wb_dirty", pmu_l1d_writeback.dirty);
  add("l1d_wb_global_request", pmu_l1d_writeback.global_request);
  add("l1d_wb_cache_drain", pmu_l1d_writeback.cache_drain);
  add("axi_ar", pmu_axi_metrics.ar);
  add("axi_r", pmu_axi_metrics.r);
  add("axi_aw", pmu_axi_metrics.aw);
  add("axi_w", pmu_axi_metrics.w);
  add("axi_b", pmu_axi_metrics.b);
  add("axi_ar_stall", pmu_axi_metrics.ar_stall);
  add("axi_r_stall", pmu_axi_metrics.r_stall);
  add("axi_aw_stall", pmu_axi_metrics.aw_stall);
  add("axi_w_stall", pmu_axi_metrics.w_stall);
  add("axi_b_wait", pmu_axi_metrics.b_wait);
  add("dispatch_accepted", pmu_dispatch_metrics.accepted);
  add("dispatch_capacity", uint64_t(RtlConfig::DispatchWidth) * pmu.active_cycle);
  for (unsigned i = 0; i < RtlConfig::DispatchStopCount; ++i)
  {
    const std::string reason = dispatch_reason_name(i);
    add("dispatch_cycles_" + reason, pmu_dispatch_metrics.cycles[i]);
    add("dispatch_unfilled_" + reason, pmu_dispatch_metrics.unfilled_slots[i]);
  }
  for (unsigned i = 0; i < RtlConfig::ExecutionDomains; ++i)
  {
    add("dispatch_endpoint_domain_" + std::to_string(i),
        pmu_dispatch_metrics.endpoint_cycles[i]);
    add("rob_head_execute_domain_" + std::to_string(i),
        pmu_rob_head_stalls.execute_domain[i]);
  }
  return result;
}

void statistic()
{
  perf();
  double time_s = g_timer / 1e6;
  double frequency = time_s > 0.0 ? pmu.active_cycle / time_s : 0.0;
  double ips = time_s > 0.0 ? pmu.instr_cnt / time_s : 0.0;
  Log("Simulate time:"
      " " FMT_WORD_NO_PREFIX " us, " FMT_WORD_NO_PREFIX " ms, Freq: %5.3f MHz, "
      "Inst: %6.0f I/s, %5.3f MIPS",
      (word_t)g_timer, (word_t)(g_timer / 1000),
      (double)(frequency * 1.0 / 1e6), ips, ips / 1e6);
  Log("%s at pc: " FMT_WORD_NO_PREFIX ", inst: " FMT_WORD_NO_PREFIX,
      ((npc.state == NPC_QUIT)
           ? FMT_BLUE("NPC QUIT")
           : ((npc.host_exit_ok || *npc.ret == 0) && npc.state != NPC_ABORT
                  ? FMT_GREEN("HIT GOOD TRAP")
                  : FMT_RED("HIT BAD TRAP"))),
      (word_t)(*(npc.pc)), (word_t)(*(npc.inst)));
}
