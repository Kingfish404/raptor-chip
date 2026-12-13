/* Per-cycle and per-instruction PMU sampling, AXI capture, shadow predictors,
 * counter reset, and periodic status file dumping. */
#include "pmu_internal.h"
#include <fcntl.h>
#include <unistd.h>
#include <algorithm>
#include <cstdlib>
#include <string>

PMUState pmu;
word_t start_timer = 0;
word_t g_timer = 0;

static bool g_pmu_detail = []() {
  const char *v = std::getenv("RAPTOR_PMU_VERBOSE");
  return v != nullptr && std::string(v) == "1";
}();
static bool g_pmu_minimal = []() {
  const char *v = std::getenv("NSIM_PMU_MINIMAL");
  return v != nullptr && std::string(v) == "1";
}();

void pmu_set_detail(bool enable) { g_pmu_detail = enable; }
void pmu_set_minimal(bool enable) { g_pmu_minimal = enable; }

struct PMUSamplerState
{
  bool branch_recovery_active;
  bool prev_rs_full;
  bool prev_ioq_full;
  bool prev_uoq_blocked;
  bool prev_sq_full;
  uint8_t prev_l1i_state;
  uint8_t prev_l1d_state;
};

static PMUSamplerState sampler_state = {};
static AxiCycleSample axi_cycle_sample;

static RecoveryMetrics new_recovery_metrics()
{
  return RecoveryMetrics{RtlConfig::ROBEntries,
                         {RtlConfig::CfAllocate, RtlConfig::CfResolve,
                          RtlConfig::CfMispredict, RtlConfig::CfRetire,
                          RtlConfig::CfTrap}};
}

DispatchMetrics pmu_dispatch_metrics = {};
RobDispatchMetrics pmu_rob_dispatch_metrics = {};
std::array<uint64_t, 7> pmu_branch_capacity_reasons = {};
PmuCounts pmu_alq_issue_histogram(RtlConfig::IntegerIssuePorts + 1);
RobHeadStallMetrics pmu_rob_head_stalls = {};
IoqHeadStallMetrics pmu_ioq_head_stalls = {};
uint64_t pmu_ioq_b_occupied_cycles = 0;
L1dWritebackMetrics pmu_l1d_writeback = {};
AxiMetrics pmu_axi_metrics;
RecoveryMetrics pmu_recovery_metrics = new_recovery_metrics();
RecoveryHeadMetrics pmu_recovery_head;
std::unordered_map<word_t, BranchHotspot> pmu_branch_hotspots;

ShadowDirectionPredictor pmu_shadow_predictors[kShadowPredictorCount] = {
    {.name = "bimodal-256", .kind = ShadowKind::Bimodal, .table_size = 256},
    {.name = "gshare-256-h4", .kind = ShadowKind::Gshare, .table_size = 256,
     .history_bits = 4},
    {.name = "gshare-256-h8", .kind = ShadowKind::Gshare, .table_size = 256,
     .history_bits = 8},
    {.name = "gshare-512-h9", .kind = ShadowKind::Gshare, .table_size = 512,
     .history_bits = 9},
    {.name = "gshare-1024-h10", .kind = ShadowKind::Gshare, .table_size = 1024,
     .history_bits = 10},
    {.name = "local-64x64-h6", .kind = ShadowKind::Local, .table_size = 64,
     .history_bits = 6, .local_history_size = 64},
    {.name = "local-256x256-h8", .kind = ShadowKind::Local, .table_size = 256,
     .history_bits = 8, .local_history_size = 256},
    {.name = "local-xor-256x256-h8", .kind = ShadowKind::Local, .table_size = 256,
     .history_bits = 8, .local_history_size = 256, .xor_local = true},
    {.name = "tourn-bim-gshare-256-h8", .kind = ShadowKind::TournamentGshare,
     .table_size = 256, .history_bits = 8},
    {.name = "tourn-bim-local-64-h6", .kind = ShadowKind::TournamentLocal,
     .table_size = 64, .history_bits = 6, .local_history_size = 64},
    {.name = "tourn-bim-local-256-h8", .kind = ShadowKind::TournamentLocal,
     .table_size = 256, .history_bits = 8, .local_history_size = 256},
};

void reg_display(int n);
void cpu_show_itrace();

static bool sq_is_full()
{
  // The unconsumed sq_all_full alias may become undriven header storage in
  // Verilator. Derive the reduction from the live queue-valid register instead.
  const unsigned capacity = VERILOG_BACKEND(lsu__DOT__u_sq__DOT__SQ_SIZE);
  const uint64_t valid = VERILOG_BACKEND(lsu__DOT__u_sq__DOT__sq_valid);
  const uint64_t mask = capacity >= 64 ? UINT64_MAX : (uint64_t(1) << capacity) - 1;
  return capacity != 0 && (valid & mask) == mask;
}

template <typename Top>
static auto l1d_tag_ready(Top *top, int)
    -> decltype(VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__u_tags__DOT__load_hit))
{
  return VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__u_tags__DOT__load_hit);
}

// Presets without L1D tags have no cache-hit activity to report.
template <typename Top>
static bool l1d_tag_ready(Top *, ...)
{
  return false;
}

// Capture settled channel values before the active edge. Sampling live values
// after eval can miss a one-cycle handshake when valid drops on that edge.
void perf_capture_axi_before_edge()
{
  if (g_pmu_minimal)
    return;
  axi_cycle_sample = {};
#if !defined(RAPT_SOC) && !defined(CONFIG_wrapBus)
  if (VERILOG_RESET)
    return;
  auto &s = axi_cycle_sample;
  s.valid = true;
  // Module port aliases can survive in headers as undriven storage. The
  // interface cell is the live endpoint used by the generated memory model.
  const auto *axi = VERILOG_CLUSTER(__PVT__offchip_axi);
  s.arvalid = axi->arvalid;
  s.arready = axi->arready;
  s.rvalid = axi->rvalid;
  s.rready = axi->rready;
  // The router passes WLAST through; Verilator keeps its live driver on
  // core_axi. RLAST is driven by the native memory model's registered flag.
  // The offchip_axi copies of these fields may be undriven aliases as well.
  s.rlast = top->rootp->raptSoC->perip__DOT__r_last_q;
  s.awvalid = axi->awvalid;
  s.awready = axi->awready;
  s.wvalid = axi->wvalid;
  s.wready = axi->wready;
  s.wlast = VERILOG_CLUSTER(__PVT__core_axi)->wlast;
  s.bvalid = axi->bvalid;
  s.bready = axi->bready;
  s.posted_count = VERILOG_CPU(memory_subsystem__DOT__bus__DOT__posted_count);
  s.posted_capacity = VERILOG_CPU(memory_subsystem__DOT__bus__DOT__PostedWrites);
  s.posted_fire = VERILOG_CPU(memory_subsystem__DOT__bus__DOT__posted_fire);
  s.posted_response = VERILOG_CPU(memory_subsystem__DOT__bus__DOT__posted_response);
  s.write_outstanding = VERILOG_AXI_MASTER(write_outstanding);
  s.write_skid = VERILOG_AXI_MASTER(write_skid_valid);
  s.sq_full = sq_is_full();
#endif
}

static void reset_shadow_predictors()
{
  for (auto &predictor : pmu_shadow_predictors) {
    predictor.bimodal.fill(1);
    predictor.candidate.fill(1);
    predictor.chooser.fill(0);
    predictor.actual_chooser.fill(0);
    predictor.local_history.fill(0);
    predictor.global_history = predictor.total = predictor.misses = 0;
    predictor.actual_hybrid_misses = predictor.rescues = predictor.hurts = 0;
  }
}

static void update_shadow_counter(uint8_t &counter, bool taken)
{
  if (taken && counter != 3) ++counter;
  if (!taken && counter != 0) --counter;
}

static void sample_shadow_predictor(ShadowDirectionPredictor &predictor, word_t pc,
                                    bool taken, bool actual_mispredict)
{
  const unsigned table_mask = predictor.table_size - 1;
  const unsigned history_mask = (1U << predictor.history_bits) - 1;
  const unsigned pc_index = (pc >> 1) & table_mask;
  const unsigned gshare_index =
      (pc_index ^ (predictor.global_history & history_mask)) & table_mask;
  unsigned local_index = 0;
  if (predictor.local_history_size) {
    const unsigned local_pc_index = (pc >> 1) & (predictor.local_history_size - 1);
    local_index = predictor.local_history[local_pc_index] & history_mask;
    if (predictor.xor_local) local_index ^= pc_index;
    local_index &= table_mask;
  }
  const bool bimodal_prediction = predictor.bimodal[pc_index] >= 2;
  const bool gshare_prediction = predictor.candidate[gshare_index] >= 2;
  const bool local_prediction = predictor.candidate[local_index] >= 2;
  bool prediction = bimodal_prediction;
  if (predictor.kind == ShadowKind::Gshare) prediction = gshare_prediction;
  if (predictor.kind == ShadowKind::Local) prediction = local_prediction;
  if (predictor.kind == ShadowKind::TournamentGshare)
    prediction = predictor.chooser[pc_index] >= 2 ? gshare_prediction : bimodal_prediction;
  if (predictor.kind == ShadowKind::TournamentLocal)
    prediction = predictor.chooser[pc_index] >= 2 ? local_prediction : bimodal_prediction;
  const bool shadow_mispredict = prediction != taken;
  const bool use_shadow = predictor.actual_chooser[pc_index] >= 2;
  ++predictor.total;
  predictor.misses += shadow_mispredict;
  predictor.actual_hybrid_misses += use_shadow ? shadow_mispredict : actual_mispredict;
  predictor.rescues += actual_mispredict && !shadow_mispredict;
  predictor.hurts += !actual_mispredict && shadow_mispredict;
  if (actual_mispredict != shadow_mispredict)
    update_shadow_counter(predictor.actual_chooser[pc_index], !shadow_mispredict);

  update_shadow_counter(predictor.bimodal[pc_index], taken);
  if (predictor.kind == ShadowKind::Gshare || predictor.kind == ShadowKind::TournamentGshare)
    update_shadow_counter(predictor.candidate[gshare_index], taken);
  if (predictor.kind == ShadowKind::Local || predictor.kind == ShadowKind::TournamentLocal)
    update_shadow_counter(predictor.candidate[local_index], taken);
  if (predictor.kind == ShadowKind::TournamentGshare && bimodal_prediction != gshare_prediction)
    update_shadow_counter(predictor.chooser[pc_index], gshare_prediction == taken);
  if (predictor.kind == ShadowKind::TournamentLocal && bimodal_prediction != local_prediction)
    update_shadow_counter(predictor.chooser[pc_index], local_prediction == taken);
  if (predictor.local_history_size) {
    const unsigned local_pc_index = (pc >> 1) & (predictor.local_history_size - 1);
    predictor.local_history[local_pc_index] =
        ((predictor.local_history[local_pc_index] << 1) | taken) & history_mask;
  }
  predictor.global_history = ((predictor.global_history << 1) | taken) & history_mask;
}

void perf_reset_counters()
{
  memset(&pmu, 0, sizeof(pmu));
  pmu_dispatch_metrics = {};
  pmu_rob_dispatch_metrics = {};
  pmu_branch_capacity_reasons = {};
  pmu_rob_head_stalls = {};
  pmu_ioq_head_stalls = {};
  pmu_ioq_b_occupied_cycles = 0;
  pmu_l1d_writeback = {};
  pmu_axi_metrics = {};
  axi_cycle_sample = {};
  pmu_alq_issue_histogram.assign(pmu_alq_issue_histogram.size(), 0);
  pmu_recovery_metrics = new_recovery_metrics();
  pmu_recovery_head = {};
  pmu_branch_hotspots.clear();
  reset_shadow_predictors();
  sampler_state = {};
}

void perf_reset_sampler_state()
{
  sampler_state = {};
  pmu_recovery_metrics.reset_epoch();
}

/**
 * @brief Save the current status to "status.log" file.
 * You can view the file in real-time using:
 * $ less -R +F status.log
 * or
 * $ tail -f status.log
 */
static void save_status_to_file(const char *filename)
{
  if (filename == NULL)
    return;
  if (start_timer == 0)
    start_timer = get_time();
  fflush(stdout);

  int saved_stdout = dup(fileno(stdout)); // save stdout's file descriptor
  int fd = open(filename, O_WRONLY | O_CREAT | O_TRUNC, 0644);
  if (fd < 0)
  {
    perror("Failed to open perf.log");
    return;
  }
  dup2(fd, fileno(stdout)); // redirect stdout to the file
  close(fd);

  uint64_t current_time = get_time();
  const double elapsed_s = (current_time - start_timer) / 1000000.0;
  printf(" Simulated Time: %.3f s\n", (current_time - start_timer) / 1000000.0);
  printf("Simulated Speed: %.3f MIPS\n",
         elapsed_s > 0.0 ? (pmu.instr_cnt / 1000000.0) / elapsed_s : 0.0);
  printf("\n");

  reg_display(GPR_SIZE);
  printf("\n");

  cpu_show_itrace();
  printf("\n");

  perf();

  fflush(stdout);
  dup2(saved_stdout, fileno(stdout)); // restore stdout
  close(saved_stdout);
}

static void sample_branch(bool valid, bool b, bool j, bool jr, bool mispredict)
{
  if (!valid)
    return;
  const bool is_control_flow = b || j || jr;
  pmu.bpu_cnt += is_control_flow ? 1 : 0;
  pmu.bpu_fail_cnt += is_control_flow && mispredict ? 1 : 0;
  pmu.bpu_b_fail += b && mispredict ? 1 : 0;
  // `jen` is set for both JAL and JALR; keep the failure subtypes exclusive.
  pmu.bpu_j_fail += j && !jr && mispredict ? 1 : 0;
  pmu.bpu_jr_fail += jr && mispredict ? 1 : 0;
}

static void sample_l1d_writeback()
{
  const unsigned wb_state = VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_state);
  if (wb_state < pmu_l1d_writeback.state.size())
    ++pmu_l1d_writeback.state[wb_state];
  pmu_l1d_writeback.dirty += VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__dirty_any);
  pmu_l1d_writeback.hold += VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_hold);
  pmu_l1d_writeback.global_request +=
      VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_global_request);
  pmu_l1d_writeback.drain_request +=
      VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_drain_request);
  pmu_l1d_writeback.local_store_ready +=
      VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__local_store_ready);
  pmu_l1d_writeback.cache_drain +=
      VERILOG_CPU(memory_subsystem__DOT__cache_writeback_drain);
}

static void sample_recovery_and_dispatch()
{
  if (pmu_recovery_metrics.pending_wrong()) {
    if (!VERILOG_ROU(pmu_cf_head_busy)) ++pmu_recovery_head.empty;
    else if (!VERILOG_ROU(pmu_cf_head_waiting)) ++pmu_recovery_head.ready;
    else {
      const unsigned domain = VERILOG_ROU(pmu_cf_head_domain);
      assert(domain < pmu_recovery_head.waiting.size());
      ++pmu_recovery_head.waiting[domain];
    }
  }
  const unsigned rob_head = VERILOG_ROU(rob_head);
  const unsigned rob_tail = VERILOG_ROU(rob_tail);
  const bool rob_empty = VERILOG_ROU(rob_empty) != 0;
  pmu_recovery_metrics.sample(
      VERILOG_ROU(pmu_cf_events), VERILOG_BACKEND(cmu__DOT__flush_pipe_r),
      [&](std::size_t i) {
        if (rob_empty) return false;
        if (rob_head < rob_tail) return i >= rob_head && i < rob_tail;
        return i >= rob_head || i < rob_tail;
      });
  const unsigned dispatch_count = VERILOG_ROU(pmu_dispatch_count);
  const unsigned dispatch_reason = VERILOG_ROU(pmu_dispatch_reason);
  assert(dispatch_count <= RtlConfig::DispatchWidth &&
         dispatch_reason < RtlConfig::DispatchStopCount);
  pmu_dispatch_metrics.cycles[dispatch_reason]++;
  pmu_dispatch_metrics.zero_progress_cycles[dispatch_reason] += dispatch_count == 0;
  pmu_dispatch_metrics.unfilled_slots[dispatch_reason] +=
      RtlConfig::DispatchWidth - dispatch_count;
  pmu_dispatch_metrics.histogram[dispatch_count]++;
  pmu_dispatch_metrics.accepted += dispatch_count;
  if (dispatch_reason == RtlConfig::DispatchStopEndpoint) {
    const unsigned domain = VERILOG_ROU(pmu_dispatch_stop_domain);
    assert(domain < RtlConfig::ExecutionDomains);
    pmu_dispatch_metrics.endpoint_cycles[domain]++;
  }
  const unsigned steer_candidates = VERILOG_ROU(pmu_steer_candidates);
  const unsigned steer_accepted = VERILOG_ROU(pmu_steer_accepted);
  const unsigned steer_bypass = VERILOG_ROU(pmu_steer_bypass);
  const unsigned steer_pending = VERILOG_ROU(pmu_steer_pending);
  const bool steer_oldest_blocked = VERILOG_ROU(pmu_steer_oldest_blocked);
  assert(steer_accepted <= steer_candidates && steer_accepted <= RtlConfig::DispatchWidth &&
         steer_candidates <= RtlConfig::SteerScanEntries);
  assert(steer_bypass <= steer_accepted && steer_pending <= RtlConfig::ROBEntries);
  pmu_rob_dispatch_metrics.candidates += steer_candidates;
  pmu_rob_dispatch_metrics.accepted += steer_accepted;
  pmu_rob_dispatch_metrics.bypass += steer_bypass;
  pmu_rob_dispatch_metrics.oldest_blocked_cycles += steer_oldest_blocked;
  pmu_rob_dispatch_metrics.pending_sum += steer_pending;
  pmu_rob_dispatch_metrics.pending_histogram[steer_pending]++;
  pmu_rob_dispatch_metrics.pending_peak = std::max(
      pmu_rob_dispatch_metrics.pending_peak, static_cast<uint64_t>(steer_pending));
  unsigned steer_pending_domain_total = 0;
  for (unsigned domain = 0; domain < RtlConfig::ExecutionDomains; ++domain) {
    const unsigned count = VERILOG_ROU(pmu_steer_pending_domain)[domain];
    steer_pending_domain_total += count;
    pmu_rob_dispatch_metrics.pending_domain_sum[domain] += count;
    pmu_rob_dispatch_metrics.pending_domain_peak[domain] = std::max(
        pmu_rob_dispatch_metrics.pending_domain_peak[domain], static_cast<uint64_t>(count));
  }
  assert(steer_pending_domain_total == steer_pending);
  if (steer_oldest_blocked) {
    const unsigned domain = VERILOG_ROU(pmu_steer_blocked_domain);
    assert(domain < RtlConfig::ExecutionDomains);
    pmu_rob_dispatch_metrics.blocked_domains[domain]++;
    if (domain == kPmuBranchDomain) {
      // Both observations capture the same pre-edge queue/candidate state.
      const unsigned reason = VERILOG_BACKEND(ieu__DOT__u_brq__DOT__pmu_capacity_reason);
      assert(reason > 0 && reason < pmu_branch_capacity_reasons.size());
      pmu_branch_capacity_reasons[reason]++;
    }
  }
}

static void sample_retire_branches(uint32_t retire_count)
{
  for (uint32_t slot = 0; slot < retire_count; ++slot) {
    const bool conditional = VERILOG_BACKEND(cmu__DOT__ben_slots)[slot];
    const bool jal = VERILOG_BACKEND(cmu__DOT__jen_slots)[slot];
    const bool jalr = VERILOG_BACKEND(cmu__DOT__jren_slots)[slot];
    const bool mispredict = VERILOG_BACKEND(cmu__DOT__mispredict_slots)[slot];
    if (g_pmu_detail) {
      if (conditional || jal || jalr) {
        const word_t pc = VERILOG_BACKEND(cmu__DOT__rpc_slots)[slot];
        auto &hotspot = pmu_branch_hotspots[pc];
        ++hotspot.total;
        hotspot.misses += mispredict;
        hotspot.conditional += conditional;
        hotspot.jal += jal && !jalr;
        hotspot.jalr += jalr;
        hotspot.inst = VERILOG_BACKEND(cmu__DOT__inst_slots)[slot];
        ++hotspot.targets[VERILOG_BACKEND(cmu__DOT__npc_slots)[slot]];
      }
      if (conditional) {
        const word_t pc = VERILOG_BACKEND(cmu__DOT__rpc_slots)[slot];
        const word_t next_pc = VERILOG_BACKEND(cmu__DOT__npc_slots)[slot];
        const uint32_t inst = VERILOG_BACKEND(cmu__DOT__inst_slots)[slot];
        const uint32_t immediate_bits = ((inst >> 31) << 12) | (((inst >> 7) & 1) << 11) |
                                        (((inst >> 25) & 0x3f) << 5) |
                                        (((inst >> 8) & 0xf) << 1);
        const int64_t immediate = static_cast<int16_t>(immediate_bits << 3) >> 3;
        const bool taken = next_pc == pc + immediate;
        for (auto &predictor : pmu_shadow_predictors)
          sample_shadow_predictor(predictor, pc, taken, mispredict);
      }
    }
    sample_branch(true, conditional, jal, jalr, mispredict);
  }
}

static void sample_rob_and_ioq_head_stalls()
{
  const bool head_busy = VERILOG_ROU(pmu_head_busy);
  const unsigned head_state = VERILOG_ROU(pmu_head_state);
  const unsigned head_domain = VERILOG_ROU(pmu_head_domain);
  if (!head_busy) {
    ++pmu_rob_head_stalls.empty;
    return;
  }
  assert(head_state < pmu_rob_head_stalls.state.size());
  ++pmu_rob_head_stalls.state[head_state];
  if (head_state == 3) { // rapt_pkg::ROB_DP
    assert(head_domain < pmu_rob_head_stalls.dispatch_domain.size());
    ++pmu_rob_head_stalls.dispatch_domain[head_domain];
  }
  if (head_state == 2) { // rapt_pkg::ROB_EX
    assert(head_domain < pmu_rob_head_stalls.execute_domain.size());
    ++pmu_rob_head_stalls.execute_domain[head_domain];
    if (head_domain == kPmuMemoryDomain) {
      const unsigned ioq_head = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_head);
      const unsigned head_mask = 1U << ioq_head;
      const unsigned ioq_valid = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_valid);
      const unsigned ioq_ren = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_ren);
      const unsigned ioq_wen = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_wen);
      const unsigned ioq_atom = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_atom);
      auto &ioq = pmu_ioq_head_stalls;
      ++ioq.samples;
      ioq.missing += (ioq_valid & head_mask) == 0;
      ioq.load += (ioq_ren & head_mask) != 0;
      ioq.store += (ioq_wen & head_mask) != 0;
      ioq.atomic += (ioq_atom & head_mask) != 0;
      ioq.pr1_busy += VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_pr1)[ioq_head] != 0;
      ioq.pr2_busy += VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_pr2)[ioq_head] != 0;
      // Production backend always instantiates LateOperands. Its live
      // driver survives alias elimination; ioq_addr_ready may not.
      ioq.addr_unready +=
          (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__late_addr_ready) & head_mask) == 0;
      ioq.complete += (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_complete) & head_mask) != 0;
      const bool a_pending = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__load_req_valid_q) &&
                             VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__load_req_idx_q) == ioq_head;
      const bool b_pending = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__b_req_valid_q) &&
                             VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__b_req_idx_q) == ioq_head;
      const bool load_issueable =
          (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_load_issue_vec) & head_mask) != 0;
      ioq.request_head += a_pending;
      ioq.b_request_head += b_pending;
      ioq.eligible_no_request += !a_pending && !b_pending && load_issueable;
      ioq.issueable += load_issueable;
      ioq.older_blocked +=
          (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_older_memory_blk) & head_mask) != 0;
      ioq.miss_wait +=
          (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_miss_wait) & head_mask) != 0;
      ioq.store_check_wait += (ioq_wen & head_mask) &&
                              !VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__head_store_check_valid_q);
      ioq.completion_ready += VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_valid_found);
    }
  }
  pmu_rob_head_stalls.store_wait += VERILOG_ROU(pmu_head_store_wait) ? 1 : 0;
  pmu_rob_head_stalls.drain_wait += VERILOG_ROU(pmu_head_drain_wait) ? 1 : 0;
}

static void sample_caches_and_tlb(uint8_t l1i_state, uint8_t l1d_state, bool lsu_l1d_hit,
                                  bool l1i_refill_start)
{
  // L1I cache sample: explicit refill starts and service states.
  // L1I FSM states: IDLE=000, RD_A=001, RD_0=010, PTWAIT=100, TRAP=101, RD_1=110, FINA=111
  bool entering_i_ptw = (sampler_state.prev_l1i_state != 0b100) && (l1i_state == 0b100);
  // Count a cache miss only when the RTL starts a refill. IDLE->PTWAIT is an
  // ITLB miss and RD_A can be only a translated-address/SRAM recheck.
  if (l1i_refill_start) pmu.l1i_cache_miss_cnt++;
  // Only the cache-refill FSM contributes cache miss service cycles; page-table
  // walk time remains in the dedicated ITLB counters below.
  if (l1i_state == 0b010 || l1i_state == 0b110 || l1i_state == 0b111)
    pmu.l1i_cache_miss_cycle++;
  sampler_state.prev_l1i_state = l1i_state;

  // L1D cache sample: state-transition-based tracking (load path only)
  // L1D FSM states: IDLE=000, LD_A=001, LD_D=010, PTWAIT=100, TRAP=101
  bool entering_d_ptw = (sampler_state.prev_l1d_state != 0b100) && (l1d_state == 0b100);
  // Tag-ready cycles can include a held WB lookup; this is not a count of
  // completed load handshakes and must not be used as a miss-rate denominator.
  if (l1d_state == 0b001 && lsu_l1d_hit) pmu.l1d_cache_hit_cnt++;
  // This transition starts a cache refill or uncached load in the tracked FSM.
  if (sampler_state.prev_l1d_state == 0b001 && l1d_state == 0b010) pmu.l1d_cache_miss_cnt++;
  // Miss cycles: accumulate while L1D is fetching from memory
  if (l1d_state == 0b010) pmu.l1d_cache_miss_cycle++; // LD_D
  sampler_state.prev_l1d_state = l1d_state;

  // TLB & page table walk sample
  char stlb_mmu = *(char *)&VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__stlb_mmu);
  bool i_ptw = (l1i_state == 0b100); // PTWAIT
  pmu.itlb_ptw_count += entering_i_ptw ? 1 : 0;
  if (i_ptw) pmu.itlb_ptw_cycle++;
  bool dtlb_ptw = (l1d_state == 0b100); // PTWAIT
  if (entering_d_ptw) {
    if (stlb_mmu) pmu.stlb_ptw_count++;
    else pmu.ltlb_ptw_count++;
  }
  if (dtlb_ptw) {
    if (stlb_mmu) pmu.stlb_ptw_cycle++;
    else pmu.ltlb_ptw_cycle++;
  }
}

static inline void count_full(bool full, bool &prev, long long int &cycles, long long int &events)
{
  if (full)
  {
    cycles++;
    if (!prev)
      events++;
  }
  prev = full;
}

void perf_sample_per_cycle()
{
  bool reset = (uint8_t)(VERILOG_RESET);
  if (reset)
  {
    perf_reset_sampler_state();
    return;
  }
  pmu.active_cycle++;
  if (g_pmu_minimal)
    return;

  pmu_axi_metrics.sample(axi_cycle_sample);
  sample_l1d_writeback();
  sample_recovery_and_dispatch();

  pmu.alq_ready_entry_cycles += VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_select_ready);
  const unsigned alq_issue_count = VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_select_issued);
  assert(alq_issue_count <= RtlConfig::IntegerIssuePorts);
  pmu.alq_issued += alq_issue_count;
  pmu_alq_issue_histogram[alq_issue_count]++;
  pmu.alq_rebalance_gain += VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_select_gain);
  pmu.alq_reclaim_allocations += VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_reclaim_allocations);
  pmu.alq_extra_port_issues += VERILOG_BACKEND(ieu__DOT__pmu_alq_extra_port_count);

  // Sample every registered retirement, independently of physical issue ports.
  bool wb_valid = VERILOG_BACKEND(cmu__DOT__valid) != 0;
  const uint32_t retire_count = VERILOG_BACKEND(cmu__DOT__retire_count);
  sample_retire_branches(retire_count);

  bool ifu_fetch_fire = VERILOG_FRONTEND(ifu__DOT__pmu_fetch_fire) != 0;
  uint32_t ifu_fetch_slots = VERILOG_FRONTEND(ifu__DOT__pmu_fetch_slots);
  bool ifu_icache_stall = VERILOG_FRONTEND(ifu__DOT__pmu_ifu_icache_stall) != 0;
  bool l1i_start_line_miss =
      VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_line_miss) != 0;
  bool l1i_start_cur_hole =
      VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_current_hole) != 0;
  bool l1i_start_next_miss =
      VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_next_line_miss) != 0;
  bool l1i_start_next_hole =
      VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_next_hole) != 0;
  uint8_t fqu_count = VERILOG_FRONTEND(fqu__DOT__pmu_count);

  bool rou_ready = VERILOG_ROU(pmu_enqueue_ready);
  // OoO scheduler stall: any ALU-class IQ holds pending work but no IEU pipe
  // issued this cycle. The IOQ is owned by the LSU.
  // Read the connected driver. Verilator may keep the IEU port aliases in
  // generated headers without updating their storage after optimization.
  bool exu_ooo_valid = VERILOG_BACKEND(pmu_ooo_valid_unused);
  bool exu_ooo_valid_found = VERILOG_BACKEND(pmu_ooo_valid_found_unused);
  bool exu_ioq_valid = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__pmu_ioq_any_valid) != 0;
  bool exu_ioq_full = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__pmu_ioq_all_full) != 0;
  bool exu_ioq_valid_found = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_valid_found) != 0;
  pmu_ioq_b_occupied_cycles += VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__b_req_valid_q) ? 1 : 0;
  uint8_t l1d_state = VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__l1d_state);
  bool lsu_l1d_hit = l1d_tag_ready(top, 0);
  bool lsu_fwd_hit = VERILOG_BACKEND(lsu__DOT__u_sq__DOT__fwd_hit) != 0;
  bool lsu_load_in_sq = VERILOG_BACKEND(lsu__DOT__u_sq__DOT__load_in_sq) != 0;
  bool lsu_raddr_valid = VERILOG_BACKEND(lsu__DOT__u_sq__DOT__raddr_valid) != 0;
  uint8_t l1i_state = VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__l1i_state);

  pmu.ifu_fetch_cnt += ifu_fetch_fire ? 1 : 0;
  pmu.ifu_fetch_inst_cnt += ifu_fetch_slots;
  pmu.ifu_fetch_response_cnt += VERILOG_FRONTEND(ifu__DOT__pmu_fetch_response_consume) != 0;
  pmu.ifu_multi_fetch_cnt += (ifu_fetch_slots > 1) ? 1 : 0;
  pmu.ifu_fetch_bpu_taken_cnt += VERILOG_FRONTEND(ifu__DOT__pmu_fetch_bpu_taken) != 0;
  pmu.ifu_fetch_first_control_cnt += VERILOG_FRONTEND(ifu__DOT__pmu_fetch_first_control) != 0;
  pmu.ifu_fetch_aux_conditional_cnt += VERILOG_FRONTEND(ifu__DOT__pmu_fetch_aux_conditional) != 0;
  pmu.ifu_fetch_nonfirst_jal_pack_cnt +=
      VERILOG_FRONTEND(ifu__DOT__pmu_fetch_nonfirst_jal_pack) != 0;
  pmu.ifu_fetch_nonfirst_cond_pack_cnt +=
      VERILOG_FRONTEND(ifu__DOT__pmu_fetch_nonfirst_cond_pack) != 0;
  pmu.ifu_fetch_n1_unavailable_cnt += VERILOG_FRONTEND(ifu__DOT__pmu_fetch_n1_unavailable) != 0;
  pmu.ifu_fetch_n1_unavailable_unaligned_cnt +=
      VERILOG_FRONTEND(ifu__DOT__pmu_fetch_n1_unavailable_unaligned) != 0;
  pmu.ifu_fetch_n1_unavailable_l1i_cnt +=
      VERILOG_FRONTEND(ifu__DOT__pmu_fetch_n1_unavailable_l1i) != 0;
  pmu.ifu_fetch_downstream_blocked_cycle +=
      VERILOG_FRONTEND(ifu__DOT__pmu_fetch_downstream_blocked) != 0;
  pmu.ifu_fetch_target_steer_cnt += VERILOG_FRONTEND(ifu__DOT__pmu_fetch_target_steer) != 0;
  // IFU stall: IDU was ready but IFU had no instruction (registered for correct timing)
  pmu.ifu_stall_cycle += VERILOG_FRONTEND(ifu__DOT__pmu_ifu_stall) != 0;
  pmu.ifu_sys_hazard_cycle += VERILOG_FRONTEND(ifu__DOT__ifu_hazard) != 0;
  // ROU structural hazard: RNU has renamed work but the dispatch path cannot
  // accept it. Ordered UOQ readiness is space based, so this is not a
  // ROB-full probe.
  bool rnu_valid = VERILOG_BACKEND(rnu__DOT__pmu_pending);
  pmu.rou_hazard_cycle += (rnu_valid && !rou_ready) ? 1 : 0;
  const uint32_t checkpoint_occupancy = VERILOG_BACKEND(rnu__DOT__pmu_checkpoint_occupancy);
  assert(checkpoint_occupancy <= RtlConfig::BranchCheckpoints);
  pmu.rename_checkpoint_full_cycle += VERILOG_BACKEND(rnu__DOT__pmu_checkpoint_full);
  pmu.rename_checkpoint_stall_cycle += VERILOG_BACKEND(rnu__DOT__pmu_checkpoint_stall);
  pmu.rename_checkpoint_occupancy_sum += checkpoint_occupancy;
  if (pmu.rename_checkpoint_peak < static_cast<long long>(checkpoint_occupancy))
    pmu.rename_checkpoint_peak = checkpoint_occupancy;
  pmu.rename_recovery_fence_cycle += VERILOG_BACKEND(rnu__DOT__pmu_recovery_fence);
  pmu.recovery_early_redirect_events += VERILOG_ROU(pmu_recovery_redirect);
  if (exu_ooo_valid && !exu_ooo_valid_found)
    pmu.exu_ooo_stall_cycle++;
  if (exu_ioq_valid && !exu_ioq_valid_found)
    pmu.exu_ioq_stall_cycle++;
  pmu.lsu_l1d_stall_cycle += ((l1d_state == 2) && !lsu_l1d_hit) ? 1 : 0;
  // SQ stall: only count when a ready store at ROB head is blocked by full SQ
  pmu.lsu_sq_stall_cycle += VERILOG_ROU(pmu_sq_stall) != 0;
  // IDU early resteer: static decode or speculative RAS target correction.
  pmu.early_resteer_cnt += VERILOG_FRONTEND(idu__DOT__pmu_early_resteer) != 0;

  // Measure the end-to-end frontend recovery after an exact branch-caused
  // commit flush. This intentionally includes any downstream backpressure
  // encountered before the corrected path can supply its first packet.
  // The ROU head/flush classification is combinational and has advanced by
  // the time the C++ sampler runs after the clock edge.  Use CMU's registered
  // flush and per-slot commit snapshots, which are aligned with `wb_valid`.
  bool flush_pipe_r = VERILOG_BACKEND(cmu__DOT__flush_pipe_r) != 0;
  bool branch_flush = false;
  if (flush_pipe_r && wb_valid)
  {
    for (uint32_t slot = 0; slot < retire_count && slot < RtlConfig::CommitWidth; ++slot)
    {
      if (VERILOG_BACKEND(cmu__DOT__mispredict_slots)[slot] &&
          (VERILOG_BACKEND(cmu__DOT__ben_slots)[slot] ||
           VERILOG_BACKEND(cmu__DOT__jen_slots)[slot] ||
           VERILOG_BACKEND(cmu__DOT__jren_slots)[slot]))
        branch_flush = true;
    }
  }
  bool nonbranch_flush = flush_pipe_r && !branch_flush;
  if (branch_flush)
  {
    pmu.branch_flush_events++;
    pmu.branch_recovery_overlap_events += sampler_state.branch_recovery_active ? 1 : 0;
    sampler_state.branch_recovery_active = true;
  }
  else if (sampler_state.branch_recovery_active)
  {
    pmu.branch_recovery_wait_cycles++;
    if (ifu_fetch_fire)
    {
      pmu.branch_recovery_completed++;
      sampler_state.branch_recovery_active = false;
    }
  }
  pmu.nonbranch_flush_events += nonbranch_flush ? 1 : 0;
  pmu.lsu_fwd_cnt += (lsu_raddr_valid && lsu_fwd_hit) ? 1 : 0;
  pmu.lsu_sq_conflict_cnt += (lsu_raddr_valid && lsu_load_in_sq) ? 1 : 0;
  pmu.dual_commit_cnt += retire_count == 2 ? 1 : 0;
  pmu.commit_multi_inst += retire_count > 1 ? retire_count : 0;
  if (!wb_valid)
  {
    pmu.wbu_stall_cycle++;
    sample_rob_and_ioq_head_stalls();
  }

  // -------------------------------------------------------------------
  // Extended PMU samples. These are Raptor-local event definitions; some are
  // useful for comparison with similarly named gem5 statistics, but they are
  // not assumed to have identical sampling boundaries.
  // -------------------------------------------------------------------
  // 1. IFU stall decomposition. The IFU publishes registered, mutually
  // exclusive root causes; do not approximate flush cost with a fixed timer.
  pmu.ifu_icache_miss_cycle += ifu_icache_stall ? 1 : 0;
  pmu.ifu_flush_cycle += VERILOG_FRONTEND(ifu__DOT__pmu_ifu_flush_stall) != 0;
  pmu.ifu_empty_cycle += VERILOG_FRONTEND(ifu__DOT__pmu_ifu_empty_stall) != 0;
  pmu.ifu_response_after_redirect_cycle +=
      VERILOG_FRONTEND(ifu__DOT__pmu_ifu_response_after_redirect) != 0;
  pmu.ifu_response_after_l1i_gap_cycle +=
      VERILOG_FRONTEND(ifu__DOT__pmu_ifu_response_after_l1i_gap) != 0;
  pmu.ifu_response_bypass_candidate_cycle +=
      VERILOG_FRONTEND(ifu__DOT__pmu_ifu_response_bypass_candidate) != 0;
  if (ifu_icache_stall)
  {
    pmu.ifu_no_response_refill_cycle +=
        VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_active) != 0;
    pmu.ifu_no_response_sram_warmup_cycle +=
        VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_sram_warmup) != 0;
    pmu.ifu_no_response_tag_miss_cycle +=
        VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_tag_miss) != 0;
    pmu.ifu_no_response_nextword_miss_cycle +=
        VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_nextword_miss) != 0;
  }
  pmu.l1i_refill_start_line_miss += l1i_start_line_miss ? 1 : 0;
  pmu.l1i_refill_start_current_hole += l1i_start_cur_hole ? 1 : 0;
  pmu.l1i_refill_start_next_line_miss += l1i_start_next_miss ? 1 : 0;
  pmu.l1i_refill_start_next_hole += l1i_start_next_hole ? 1 : 0;
  pmu.fqu_full_cycle += VERILOG_FRONTEND(fqu__DOT__pmu_full) != 0;
  pmu.fqu_buffered_cycle += fqu_count != 0 ? 1 : 0;
  pmu.fqu_occupancy_sum += fqu_count;

  // 2. Structural full cycles + rising-edge events.
  //    ALQ-full proxy: the integer ALU reservation station is full.
  //    IOQ probes are one-bit reductions and work for every configured depth.
  //    UOQ-blocked: rnu has a renamed uop but the dispatch path cannot accept it.
  //    True ROB-full is the rapt_rou all-entry-busy event pulse.
  //    SQ-full: reduction of the live LSU queue-valid register.
  count_full(VERILOG_BACKEND(ieu__DOT__pmu_ooo_full) != 0, sampler_state.prev_rs_full,
             pmu.rs_full_cycle, pmu.rs_full_events);
  count_full(exu_ioq_full, sampler_state.prev_ioq_full,
             pmu.ioq_full_cycle, pmu.ioq_full_events);
  count_full(rnu_valid && !rou_ready, sampler_state.prev_uoq_blocked,
             pmu.uoq_blocked_cycle, pmu.uoq_blocked_events);
  pmu.rob_full_events += VERILOG_ROU(pmu_rob_full) != 0;
  count_full(sq_is_full(), sampler_state.prev_sq_full,
             pmu.sq_full_cycle, pmu.sq_full_events);

  // 3. Commit-width distribution (per cycle).
  if (retire_count > 2)
    pmu.commit_wide_cycle++;
  else if (retire_count == 2)
    pmu.commit_2_cycle++;
  else if (wb_valid)
    pmu.commit_1_cycle++;
  // commit_0_cycle implicitly == wbu_stall_cycle (already accumulated above).

  // 4. Rename/dispatch status mix.
  // Raptor clears rename/dispatch queues in one edge; this registered pulse is
  // the exact squash interval. A fixed five-cycle estimate overstated it.
  if (flush_pipe_r)
    pmu.dispatch_squash_cycle++;
  else if (rnu_valid && rou_ready)
    pmu.dispatch_running_cycle++;
  else if (rnu_valid && !rou_ready)
    pmu.dispatch_blocked_cycle++;
  else
    pmu.dispatch_idle_cycle++;

  sample_caches_and_tlb(
      l1i_state, l1d_state, lsu_l1d_hit,
      l1i_start_line_miss || l1i_start_cur_hole || l1i_start_next_miss || l1i_start_next_hole);
}

typedef enum
{
  OP_JAL_ = 0b1101111,
  OP_JALR = 0b1100111,
} rv_opcode_t;

void perf_sample_per_inst(uint32_t inst)
{
  if ((uint8_t)(VERILOG_RESET))
    return;
  pmu.instr_cnt++;
  if (g_pmu_minimal)
    return;
  uint32_t opcode = inst & 0x7f;
  switch (opcode)
  {
  case 0b0000011: // I type: lb, lh, lw, lbu, lhu
    pmu.ld_inst_cnt++;
    break;
  case 0b0100011: // S type: sb, sh, sw
    pmu.st_inst_cnt++;
    break;
  case 0b0110011: // R type: add, sub, sll, slt, sltu, xor, srl, sra, or, and
  case 0b0010011: // I type: addi, slti, sltiu, xori, ori, andi, slli, srli, srai
  case 0b0111011: // RV64 OP-32: addw/subw/shifts and M-extension word ops
  case 0b0011011: // RV64 OP-IMM-32
  case 0b0110111: // LUI
  case 0b0010111: // AUIPC
    pmu.alu_inst_cnt++;
    break;
  case 0b1100011: // B type: beq, bne, blt, bge, bltu, bgeu
    pmu.b_inst_cnt++;
    break;
  case OP_JAL_: // J type: jal
    pmu.jal_inst_cnt++;
    pmu.call_inst_cnt += ((((inst >> 7) & 0x1f) == 1 || ((inst >> 7) & 0x1f) == 5) ? 1 : 0);
    break;
  case OP_JALR: // I type: jalr
    pmu.jalr_inst_cnt++;
    pmu.call_inst_cnt += ((((inst >> 7) & 0x1f) == 1 || ((inst >> 7) & 0x1f) == 5) ? 1 : 0);
    break;
  case 0b1110011: // N type: ecall, ebreak, csrrw, csrrs, csrrc, csrrwi, csrrsi, csrrci, mret
    pmu.csr_inst_cnt++;
    break;
  default:
    pmu.other_inst_cnt++;
    break;
  }
  const uint32_t rd = (inst >> 7) & 0x1f;
  const uint32_t rs1 = (inst >> 15) & 0x1f;
  const int32_t jalr_imm = static_cast<int32_t>(inst) >> 20;
  const bool is_return = opcode == OP_JALR && rd == 0 && jalr_imm == 0 && (rs1 == 1 || rs1 == 5);
  pmu.ret_inst_cnt += is_return ? 1 : 0;

  if ((pmu.instr_cnt % 1000000) == 0) // every million instructions
  {
    save_status_to_file("data/status.log");

    int ret = 0;
    int isa_save_uarch_state(const char *);
    ret = isa_save_uarch_state("data/uarch_state.json");
    if (ret != 0)
      printf("Failed to save uarch state to data/uarch_state.json\n");

    if (0)
    {
      int isa_load_uarch_state(const char *filename);
      ret = isa_load_uarch_state("data/uarch_state.json");
      if (ret != 0)
        printf("Failed to load uarch state from data/uarch_state.json\n");
    }
  }
}
