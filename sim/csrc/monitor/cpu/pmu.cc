#include <common.h>
#include <axi_metrics.h>
#include <difftest.h>
#include <readline/readline.h>
#include <readline/history.h>
#include <npc_verilog.h>
#include CONCAT_HEAD(CONCAT(TOP_NAME, _rapt_pkg))
#include <algorithm>
#include <array>
#include <cstdlib>
#include <recovery_metrics.h>
#include <pmu_snapshot.h>
#include <string>
#include <unordered_map>
#include <vector>

#include <unistd.h>
#include <fcntl.h>

extern NPCState npc;
extern TOP_NAME *top;

uint64_t get_time();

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
using RtlConfig = CONCAT(TOP_NAME, _rapt_pkg);
// Verilator 5.054 emits package parameters as const values defined in a .cpp,
// not constexpr, so tables shaped by RTL parameters are sized at run time.
using Counts = std::vector<uint64_t>;
struct DispatchMetrics
{
  Counts cycles = Counts(RtlConfig::DispatchStopCount);
  Counts zero_progress_cycles = Counts(RtlConfig::DispatchStopCount);
  Counts unfilled_slots = Counts(RtlConfig::DispatchStopCount);
  Counts endpoint_cycles = Counts(RtlConfig::ExecutionDomains);
  Counts histogram = Counts(RtlConfig::DispatchWidth + 1);
  uint64_t accepted = 0;
};
static DispatchMetrics dispatch_metrics = {};
struct RobDispatchMetrics
{
  Counts blocked_domains = Counts(RtlConfig::ExecutionDomains);
  Counts pending_domain_sum = Counts(RtlConfig::ExecutionDomains);
  Counts pending_domain_peak = Counts(RtlConfig::ExecutionDomains);
  Counts pending_histogram = Counts(RtlConfig::ROBEntries + 1);
  uint64_t candidates = 0, accepted = 0, bypass = 0, oldest_blocked_cycles = 0;
  uint64_t pending_sum = 0, pending_peak = 0;
};
static RobDispatchMetrics rob_dispatch_metrics = {};
// Mirrors rapt_pkg::DOMAIN_BRANCH and rapt_iq's simulation-only reason codes.
static constexpr unsigned BranchDomain = 1;
static constexpr unsigned MemoryDomain = 4;
static std::array<uint64_t, 7> branch_capacity_reasons = {};
static Counts alq_issue_histogram(RtlConfig::IntegerIssuePorts + 1);
struct RobHeadStallMetrics {
  std::array<uint64_t, 4> state{};
  Counts dispatch_domain = Counts(RtlConfig::ExecutionDomains);
  Counts execute_domain = Counts(RtlConfig::ExecutionDomains);
  uint64_t empty = 0, store_wait = 0, drain_wait = 0;
};
static RobHeadStallMetrics rob_head_stalls = {};
struct IoqHeadStallMetrics {
  uint64_t samples = 0, missing = 0, load = 0, store = 0, atomic = 0;
  uint64_t pr1_busy = 0, pr2_busy = 0, addr_unready = 0;
  uint64_t complete = 0, request_head = 0, issueable = 0, older_blocked = 0;
  uint64_t miss_wait = 0, store_check_wait = 0, completion_ready = 0;
  uint64_t b_request_head = 0, eligible_no_request = 0;
};
static IoqHeadStallMetrics ioq_head_stalls = {};
static uint64_t ioq_b_occupied_cycles;
struct L1dWritebackMetrics {
  std::array<uint64_t, 6> state{}; // IDLE, SCAN, READ, CAPTURE, WAIT, CLEAN.
  uint64_t dirty = 0, hold = 0, global_request = 0, drain_request = 0;
  uint64_t local_store_ready = 0, cache_drain = 0;
};
static L1dWritebackMetrics l1d_writeback = {};
static AxiCycleSample axi_cycle_sample;
static AxiMetrics axi_metrics;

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
  if (g_pmu_minimal) return;
  axi_cycle_sample = {};
#if !defined(RAPT_SOC) && !defined(CONFIG_wrapBus)
  if (VERILOG_RESET) return;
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

static void report_axi_metrics()
{
  const auto &a = axi_metrics;
  if (!a.cycles) return;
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
    if (i) histogram += ",";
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
static RecoveryMetrics new_recovery_metrics()
{
  return RecoveryMetrics{RtlConfig::ROBEntries,
      {RtlConfig::CfAllocate, RtlConfig::CfResolve, RtlConfig::CfMispredict,
       RtlConfig::CfRetire, RtlConfig::CfTrap}};
}
static RecoveryMetrics recovery_metrics = new_recovery_metrics();
struct RecoveryHeadMetrics {
  Counts waiting = Counts(RtlConfig::ExecutionDomains);
  uint64_t ready = 0, empty = 0;
};
static RecoveryHeadMetrics recovery_head;
struct BranchHotspot {
  uint64_t total = 0, misses = 0, conditional = 0, jal = 0, jalr = 0;
  uint32_t inst = 0;
  std::unordered_map<word_t, uint64_t> targets;
};
static std::unordered_map<word_t, BranchHotspot> branch_hotspots;

enum class ShadowKind : uint8_t { Bimodal, Gshare, Local, TournamentGshare, TournamentLocal };
static constexpr unsigned ShadowMaxEntries = 1024;
struct ShadowDirectionPredictor {
  const char *name;
  ShadowKind kind;
  unsigned table_size, history_bits, local_history_size;
  bool xor_local;
  std::array<uint8_t, ShadowMaxEntries> bimodal, candidate, chooser, actual_chooser;
  std::array<uint16_t, ShadowMaxEntries> local_history;
  uint64_t global_history, total, misses, actual_hybrid_misses, rescues, hurts;
};
static ShadowDirectionPredictor shadow_predictors[] = {
    {.name = "bimodal-256", .kind = ShadowKind::Bimodal, .table_size = 256},
    {.name = "gshare-256-h4", .kind = ShadowKind::Gshare, .table_size = 256, .history_bits = 4},
    {.name = "gshare-256-h8", .kind = ShadowKind::Gshare, .table_size = 256, .history_bits = 8},
    {.name = "gshare-512-h9", .kind = ShadowKind::Gshare, .table_size = 512, .history_bits = 9},
    {.name = "gshare-1024-h10", .kind = ShadowKind::Gshare, .table_size = 1024, .history_bits = 10},
    {.name = "local-64x64-h6", .kind = ShadowKind::Local, .table_size = 64,
     .history_bits = 6, .local_history_size = 64},
    {.name = "local-256x256-h8", .kind = ShadowKind::Local, .table_size = 256,
     .history_bits = 8, .local_history_size = 256},
    {.name = "local-xor-256x256-h8", .kind = ShadowKind::Local, .table_size = 256,
     .history_bits = 8, .local_history_size = 256, .xor_local = true},
    {.name = "tourn-bim-gshare-256-h8", .kind = ShadowKind::TournamentGshare,
     .table_size = 256, .history_bits = 8},
    {.name = "tourn-bim-local-64-h6", .kind = ShadowKind::TournamentLocal, .table_size = 64,
     .history_bits = 6, .local_history_size = 64},
    {.name = "tourn-bim-local-256-h8", .kind = ShadowKind::TournamentLocal,
     .table_size = 256, .history_bits = 8, .local_history_size = 256},
};

static void reset_shadow_predictors()
{
  for (auto &predictor : shadow_predictors) {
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

static void sample_shadow_predictor(ShadowDirectionPredictor &predictor, word_t pc, bool taken,
                                    bool actual_mispredict)
{
  const unsigned table_mask = predictor.table_size - 1;
  const unsigned history_mask = (1U << predictor.history_bits) - 1;
  const unsigned pc_index = (pc >> 1) & table_mask;
  const unsigned gshare_index = (pc_index ^ (predictor.global_history & history_mask)) & table_mask;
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

// One histogram per line keeps the periodic perf dump readable:
// [bin0 bin1 ...].
template <typename Bins>
static std::string compact_histogram(const Bins &bins)
{
  std::string text;
  for (std::size_t i = 0; i < bins.size(); ++i)
  {
    if (i) text += ' ';
    text += std::to_string(bins[i]);
  }
  return text;
}

static void report_recovery_metrics()
{
  const auto &m = recovery_metrics;
  const auto u = [](uint64_t n) { return static_cast<unsigned long long>(n); };
  assert(m.conserved());
  Log("Control lifecycle: allocated %llu, resolved %llu, retired %llu, traps %llu, "
      "killed unresolved %llu, killed correct %llu, killed wrong %llu, reset discarded %llu, live %llu",
      u(m.allocated), u(m.resolved), u(m.retired), u(m.trap_retired), u(m.killed_unresolved),
      u(m.killed_correct), u(m.wrong_killed.count), u(m.reset_discarded), u(m.live_count()));
  const auto latency = [&](const char *name, const RecoveryMetrics::Latency &v) {
    Log("Control latency %s: count %llu, cycles %llu, max %llu, histogram [%s]",
        name, u(v.count), u(v.cycles), u(v.maximum), compact_histogram(v.histogram).c_str());
  };
  latency("correct_retire", m.correct_retire);
  latency("wrong_retire", m.wrong_retire);
  latency("wrong_killed", m.wrong_killed);
  Log("Control pending wrong: union cycles %llu, instruction cycles %llu, max concurrent %llu, live %llu",
      u(m.pending_wrong_cycles), u(m.pending_wrong_integral), u(m.pending_wrong_max), u(m.pending_wrong()));
  Log("Control pending residual: trap cycles %llu, reset cycles %llu, live cycles %llu",
      u(m.wrong_trap_cycles), u(m.wrong_reset_cycles), u(m.live_wrong_age()));
  uint64_t head_total = recovery_head.ready + recovery_head.empty;
  for (unsigned domain = 0; domain < recovery_head.waiting.size(); ++domain) {
    head_total += recovery_head.waiting[domain];
  }
  assert(head_total == m.pending_wrong_cycles);
  Log("Control pending head: ready cycles %llu, empty cycles %llu; waiting_domains=[%s] (cycles, domain index from 0)",
      u(recovery_head.ready), u(recovery_head.empty), compact_histogram(recovery_head.waiting).c_str());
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
    if (reason == code) return name;
  return "unknown";
}

void perf_reset_counters()
{
  memset(&pmu, 0, sizeof(pmu));
  dispatch_metrics = {};
  rob_dispatch_metrics = {};
  branch_capacity_reasons = {};
  rob_head_stalls = {};
  ioq_head_stalls = {};
  ioq_b_occupied_cycles = 0;
  l1d_writeback = {};
  axi_metrics = {};
  axi_cycle_sample = {};
  alq_issue_histogram.assign(alq_issue_histogram.size(), 0);
  recovery_metrics = new_recovery_metrics();
  recovery_head = {};
  branch_hotspots.clear();
  reset_shadow_predictors();
  sampler_state = {};
}

void perf_reset_sampler_state()
{
  sampler_state = {};
  recovery_metrics.reset_epoch();
}

void reg_display(int n);
void cpu_show_itrace();
void perf();

/**
 * @brief Save the current status to "status.log" file.
 * You can view the file in real-time using:
 * $ less -R +F status.log
 * ors
 * $ tail -f status.log
 */
static void save_status_to_file(const char *filename)
{
  if (filename == NULL)
  {
    return;
  }
  if (start_timer == 0)
  {
    start_timer = get_time();
  }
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

static double percentage(long long int a, long long int b)
{
  return (b == 0) ? 0.0 : (100.0 * static_cast<double>(a) / static_cast<double>(b));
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

void perf_sample_per_cycle()
{
  bool reset = (uint8_t)(VERILOG_RESET);
  if (reset)
  {
    perf_reset_sampler_state();
    return;
  }
  pmu.active_cycle++;
  if (g_pmu_minimal) return;
  axi_metrics.sample(axi_cycle_sample);
  const unsigned wb_state = VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_state);
  if (wb_state < l1d_writeback.state.size()) ++l1d_writeback.state[wb_state];
  l1d_writeback.dirty += VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__dirty_any);
  l1d_writeback.hold += VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_hold);
  l1d_writeback.global_request +=
      VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_global_request);
  l1d_writeback.drain_request +=
      VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__wb_drain_request);
  l1d_writeback.local_store_ready +=
      VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__local_store_ready);
  l1d_writeback.cache_drain +=
      VERILOG_CPU(memory_subsystem__DOT__cache_writeback_drain);
  if (recovery_metrics.pending_wrong()) {
    if (!VERILOG_ROU(pmu_cf_head_busy)) ++recovery_head.empty;
    else if (!VERILOG_ROU(pmu_cf_head_waiting)) ++recovery_head.ready;
    else {
      const unsigned domain = VERILOG_ROU(pmu_cf_head_domain);
      assert(domain < recovery_head.waiting.size());
      ++recovery_head.waiting[domain];
    }
  }
  const unsigned rob_head = VERILOG_ROU(rob_head);
  const unsigned rob_tail = VERILOG_ROU(rob_tail);
  const bool rob_empty = VERILOG_ROU(rob_empty) != 0;
  recovery_metrics.sample(VERILOG_ROU(pmu_cf_events), VERILOG_BACKEND(cmu__DOT__flush_pipe_r),
                          [&](std::size_t i) {
                            if (rob_empty) return false;
                            if (rob_head < rob_tail) return i >= rob_head && i < rob_tail;
                            return i >= rob_head || i < rob_tail;
                          });
  const unsigned dispatch_count = VERILOG_ROU(pmu_dispatch_count);
  const unsigned dispatch_reason = VERILOG_ROU(pmu_dispatch_reason);
  assert(dispatch_count <= RtlConfig::DispatchWidth && dispatch_reason < RtlConfig::DispatchStopCount);
  dispatch_metrics.cycles[dispatch_reason]++;
  dispatch_metrics.zero_progress_cycles[dispatch_reason] += dispatch_count == 0;
  dispatch_metrics.unfilled_slots[dispatch_reason] += RtlConfig::DispatchWidth - dispatch_count;
  dispatch_metrics.histogram[dispatch_count]++;
  dispatch_metrics.accepted += dispatch_count;
  if (dispatch_reason == RtlConfig::DispatchStopEndpoint)
  {
    const unsigned domain = VERILOG_ROU(pmu_dispatch_stop_domain);
    assert(domain < RtlConfig::ExecutionDomains);
    dispatch_metrics.endpoint_cycles[domain]++;
  }
  const unsigned steer_candidates = VERILOG_ROU(pmu_steer_candidates);
  const unsigned steer_accepted = VERILOG_ROU(pmu_steer_accepted);
  const unsigned steer_bypass = VERILOG_ROU(pmu_steer_bypass);
  const unsigned steer_pending = VERILOG_ROU(pmu_steer_pending);
  const bool steer_oldest_blocked = VERILOG_ROU(pmu_steer_oldest_blocked);
  assert(steer_accepted <= steer_candidates && steer_accepted <= RtlConfig::DispatchWidth
         && steer_candidates <= RtlConfig::SteerScanEntries);
  assert(steer_bypass <= steer_accepted && steer_pending <= RtlConfig::ROBEntries);
  rob_dispatch_metrics.candidates += steer_candidates;
  rob_dispatch_metrics.accepted += steer_accepted;
  rob_dispatch_metrics.bypass += steer_bypass;
  rob_dispatch_metrics.oldest_blocked_cycles += steer_oldest_blocked;
  rob_dispatch_metrics.pending_sum += steer_pending;
  rob_dispatch_metrics.pending_histogram[steer_pending]++;
  rob_dispatch_metrics.pending_peak = std::max(rob_dispatch_metrics.pending_peak,
                                               static_cast<uint64_t>(steer_pending));
  unsigned steer_pending_domain_total = 0;
  for (unsigned domain = 0; domain < RtlConfig::ExecutionDomains; ++domain)
  {
    const unsigned count = VERILOG_ROU(pmu_steer_pending_domain)[domain];
    steer_pending_domain_total += count;
    rob_dispatch_metrics.pending_domain_sum[domain] += count;
    rob_dispatch_metrics.pending_domain_peak[domain] = std::max(
        rob_dispatch_metrics.pending_domain_peak[domain], static_cast<uint64_t>(count));
  }
  assert(steer_pending_domain_total == steer_pending);
  if (steer_oldest_blocked)
  {
    const unsigned domain = VERILOG_ROU(pmu_steer_blocked_domain);
    assert(domain < RtlConfig::ExecutionDomains);
    rob_dispatch_metrics.blocked_domains[domain]++;
    if (domain == BranchDomain)
    {
      // Both observations capture the same pre-edge queue/candidate state.
      const unsigned reason = VERILOG_BACKEND(ieu__DOT__u_brq__DOT__pmu_capacity_reason);
      assert(reason > 0 && reason < branch_capacity_reasons.size());
      branch_capacity_reasons[reason]++;
    }
  }
  pmu.alq_ready_entry_cycles += VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_select_ready);
  const unsigned alq_issue_count = VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_select_issued);
  assert(alq_issue_count <= RtlConfig::IntegerIssuePorts);
  pmu.alq_issued += alq_issue_count;
  alq_issue_histogram[alq_issue_count]++;
  pmu.alq_rebalance_gain += VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_select_gain);
  pmu.alq_reclaim_allocations += VERILOG_BACKEND(ieu__DOT__u_alq__DOT__pmu_reclaim_allocations);
  pmu.alq_extra_port_issues += VERILOG_BACKEND(ieu__DOT__pmu_alq_extra_port_count);
  // Sample every registered retirement, independently of physical issue ports.
  bool wb_valid = *(uint8_t *)&VERILOG_BACKEND(cmu__DOT__valid);
  const uint32_t retire_count = VERILOG_BACKEND(cmu__DOT__retire_count);
  for (uint32_t slot = 0; slot < retire_count; ++slot)
  {
    const bool conditional = VERILOG_BACKEND(cmu__DOT__ben_slots)[slot];
    const bool jal = VERILOG_BACKEND(cmu__DOT__jen_slots)[slot];
    const bool jalr = VERILOG_BACKEND(cmu__DOT__jren_slots)[slot];
    const bool mispredict = VERILOG_BACKEND(cmu__DOT__mispredict_slots)[slot];
    if (g_pmu_detail)
    {
      if (conditional || jal || jalr)
      {
        const word_t pc = VERILOG_BACKEND(cmu__DOT__rpc_slots)[slot];
        auto &hotspot = branch_hotspots[pc];
        ++hotspot.total;
        hotspot.misses += mispredict;
        hotspot.conditional += conditional;
        hotspot.jal += jal && !jalr;
        hotspot.jalr += jalr;
        hotspot.inst = VERILOG_BACKEND(cmu__DOT__inst_slots)[slot];
        ++hotspot.targets[VERILOG_BACKEND(cmu__DOT__npc_slots)[slot]];
      }
      if (conditional)
      {
        const word_t pc = VERILOG_BACKEND(cmu__DOT__rpc_slots)[slot];
        const word_t npc = VERILOG_BACKEND(cmu__DOT__npc_slots)[slot];
        const uint32_t inst = VERILOG_BACKEND(cmu__DOT__inst_slots)[slot];
        const uint32_t immediate_bits = ((inst >> 31) << 12) | (((inst >> 7) & 1) << 11)
            | (((inst >> 25) & 0x3f) << 5) | (((inst >> 8) & 0xf) << 1);
        const int64_t immediate = static_cast<int16_t>(immediate_bits << 3) >> 3;
        const bool taken = npc == pc + immediate;
        for (auto &predictor : shadow_predictors)
          sample_shadow_predictor(predictor, pc, taken, mispredict);
      }
    }
    sample_branch(true, VERILOG_BACKEND(cmu__DOT__ben_slots)[slot],
                  VERILOG_BACKEND(cmu__DOT__jen_slots)[slot],
                  VERILOG_BACKEND(cmu__DOT__jren_slots)[slot],
                  VERILOG_BACKEND(cmu__DOT__mispredict_slots)[slot]);
  }
  bool ifu_hazard = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__ifu_hazard);
  bool ifu_fetch_fire = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_fire);
  uint32_t ifu_fetch_slots = VERILOG_FRONTEND(ifu__DOT__pmu_fetch_slots);
  bool ifu_fetch_response_consume = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_response_consume);
  bool ifu_fetch_multi = ifu_fetch_slots > 1;
  bool ifu_fetch_bpu_taken = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_bpu_taken);
  bool ifu_fetch_first_control = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_first_control);
  bool ifu_fetch_aux_conditional = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_aux_conditional);
  bool ifu_fetch_nonfirst_jal_pack = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_nonfirst_jal_pack);
  bool ifu_fetch_nonfirst_cond_pack = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_nonfirst_cond_pack);
  bool ifu_fetch_n1_unavailable = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_n1_unavailable);
  bool ifu_fetch_n1_unavailable_unaligned = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_n1_unavailable_unaligned);
  bool ifu_fetch_n1_unavailable_l1i = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_n1_unavailable_l1i);
  bool ifu_fetch_downstream_blocked = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_downstream_blocked);
  bool ifu_fetch_target_steer = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_fetch_target_steer);
  bool ifu_stall = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_stall);
  bool ifu_icache_stall = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_icache_stall);
  bool ifu_flush_stall = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_flush_stall);
  bool ifu_empty_stall = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_empty_stall);
  bool ifu_response_after_redirect = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_response_after_redirect);
  bool ifu_response_after_l1i_gap = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_response_after_l1i_gap);
  bool ifu_response_bypass_candidate = *(uint8_t *)&VERILOG_FRONTEND(ifu__DOT__pmu_ifu_response_bypass_candidate);
  bool l1i_refill_active = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_active);
  bool l1i_sram_warmup = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_sram_warmup);
  bool l1i_tag_miss = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_tag_miss);
  bool l1i_nextword_miss = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_nextword_miss);
  bool l1i_refill_start_line_miss = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_line_miss);
  bool l1i_refill_start_current_hole = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_current_hole);
  bool l1i_refill_start_next_line_miss = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_next_line_miss);
  bool l1i_refill_start_next_hole = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__pmu_l1i_refill_start_next_hole);
  bool fqu_full = *(uint8_t *)&VERILOG_FRONTEND(fqu__DOT__pmu_full);
  uint8_t fqu_count = *(uint8_t *)&VERILOG_FRONTEND(fqu__DOT__pmu_count);

  bool rou_ready = VERILOG_ROU(pmu_enqueue_ready);
  // OoO scheduler stall: any ALU-class IQ holds pending work but no IEU pipe
  // issued this cycle. The IOQ is owned by the LSU.
  // Read the connected driver. Verilator may keep the IEU port aliases in
  // generated headers without updating their storage after optimization.
  bool exu_ooo_valid = VERILOG_BACKEND(pmu_ooo_valid_unused);
  bool exu_ooo_valid_found = VERILOG_BACKEND(pmu_ooo_valid_found_unused);
  bool exu_ioq_valid = *(uint8_t *)&VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__pmu_ioq_any_valid);
  bool exu_ioq_full = *(uint8_t *)&VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__pmu_ioq_all_full);
  bool exu_ioq_valid_found = *(uint8_t *)&VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_valid_found);
  ioq_b_occupied_cycles += VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__b_req_valid_q) ? 1 : 0;
  uint8_t l1d_state = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__l1d_state);
  bool lsu_l1d_hit = l1d_tag_ready(top, 0);
  bool lsu_fwd_hit = *(uint8_t *)&VERILOG_BACKEND(lsu__DOT__u_sq__DOT__fwd_hit);
  bool lsu_load_in_sq = *(uint8_t *)&VERILOG_BACKEND(lsu__DOT__u_sq__DOT__load_in_sq);
  bool lsu_raddr_valid = *(uint8_t *)&VERILOG_BACKEND(lsu__DOT__u_sq__DOT__raddr_valid);
  bool wbu_valid = *(uint8_t *)&VERILOG_BACKEND(cmu__DOT__valid);
  uint8_t l1i_state = *(uint8_t *)&VERILOG_CPU(memory_subsystem__DOT__l1i_cache__DOT__l1i_state);
  if (ifu_fetch_fire)
  {
    pmu.ifu_fetch_cnt++;
  }
  pmu.ifu_fetch_inst_cnt += ifu_fetch_slots;
  pmu.ifu_fetch_response_cnt += ifu_fetch_response_consume ? 1 : 0;
  pmu.ifu_multi_fetch_cnt += ifu_fetch_multi ? 1 : 0;
  pmu.ifu_fetch_bpu_taken_cnt += ifu_fetch_bpu_taken ? 1 : 0;
  pmu.ifu_fetch_first_control_cnt += ifu_fetch_first_control ? 1 : 0;
  pmu.ifu_fetch_aux_conditional_cnt += ifu_fetch_aux_conditional ? 1 : 0;
  pmu.ifu_fetch_nonfirst_jal_pack_cnt += ifu_fetch_nonfirst_jal_pack ? 1 : 0;
  pmu.ifu_fetch_nonfirst_cond_pack_cnt += ifu_fetch_nonfirst_cond_pack ? 1 : 0;
  pmu.ifu_fetch_n1_unavailable_cnt += ifu_fetch_n1_unavailable ? 1 : 0;
  pmu.ifu_fetch_n1_unavailable_unaligned_cnt += ifu_fetch_n1_unavailable_unaligned ? 1 : 0;
  pmu.ifu_fetch_n1_unavailable_l1i_cnt += ifu_fetch_n1_unavailable_l1i ? 1 : 0;
  pmu.ifu_fetch_downstream_blocked_cycle += ifu_fetch_downstream_blocked ? 1 : 0;
  pmu.ifu_fetch_target_steer_cnt += ifu_fetch_target_steer ? 1 : 0;
  // IFU stall: IDU was ready but IFU had no instruction (registered for correct timing)
  pmu.ifu_stall_cycle += ifu_stall ? 1 : 0;
  pmu.ifu_sys_hazard_cycle += ifu_hazard ? 1 : 0;
  // ROU structural hazard: RNU has renamed work but the dispatch path cannot
  // accept it. Ordered UOQ readiness is space based, so this is not a
  // ROB-full probe.
  bool rnu_valid = VERILOG_BACKEND(rnu__DOT__pmu_pending);
  pmu.rou_hazard_cycle += (rnu_valid && !rou_ready) ? 1 : 0;
  const bool checkpoint_full = VERILOG_BACKEND(rnu__DOT__pmu_checkpoint_full);
  const bool checkpoint_stall = VERILOG_BACKEND(rnu__DOT__pmu_checkpoint_stall);
  const bool rename_recovery_fence = VERILOG_BACKEND(rnu__DOT__pmu_recovery_fence);
  const bool recovery_early_redirect = VERILOG_ROU(pmu_recovery_redirect);
  const uint32_t checkpoint_occupancy = VERILOG_BACKEND(rnu__DOT__pmu_checkpoint_occupancy);
  assert(checkpoint_occupancy <= RtlConfig::BranchCheckpoints);
  pmu.rename_checkpoint_full_cycle += checkpoint_full;
  pmu.rename_checkpoint_stall_cycle += checkpoint_stall;
  pmu.rename_checkpoint_occupancy_sum += checkpoint_occupancy;
  if (pmu.rename_checkpoint_peak < static_cast<long long>(checkpoint_occupancy))
    pmu.rename_checkpoint_peak = checkpoint_occupancy;
  pmu.rename_recovery_fence_cycle += rename_recovery_fence;
  pmu.recovery_early_redirect_events += recovery_early_redirect;
  if (exu_ooo_valid && !exu_ooo_valid_found)
  {
    pmu.exu_ooo_stall_cycle++;
  }
  if (exu_ioq_valid && !exu_ioq_valid_found)
  {
    pmu.exu_ioq_stall_cycle++;
  }
  pmu.lsu_l1d_stall_cycle += ((l1d_state == 2) && !lsu_l1d_hit) ? 1 : 0;
  // SQ stall: only count when a ready store at ROB head is blocked by full SQ
  bool rou_sq_stall = *(uint8_t *)&VERILOG_ROU(pmu_sq_stall);
  pmu.lsu_sq_stall_cycle += rou_sq_stall ? 1 : 0;
  // IDU early resteer: static decode or speculative RAS target correction.
  bool early_resteer = *(uint8_t *)&VERILOG_FRONTEND(idu__DOT__pmu_early_resteer);
  pmu.early_resteer_cnt += early_resteer ? 1 : 0;

  // Measure the end-to-end frontend recovery after an exact branch-caused
  // commit flush. This intentionally includes any downstream backpressure
  // encountered before the corrected path can supply its first packet.
  // The ROU head/flush classification is combinational and has advanced by
  // the time the C++ sampler runs after the clock edge.  Use CMU's registered
  // flush and per-slot commit snapshots, which are aligned with `wb_valid`.
  bool flush_pipe_r = *(uint8_t *)&VERILOG_BACKEND(cmu__DOT__flush_pipe_r);
  bool branch_flush = false;
  if (flush_pipe_r && wb_valid)
  {
    for (uint32_t slot = 0; slot < retire_count && slot < RtlConfig::CommitWidth; ++slot)
    {
      if (VERILOG_BACKEND(cmu__DOT__mispredict_slots)[slot]
          && (VERILOG_BACKEND(cmu__DOT__ben_slots)[slot]
              || VERILOG_BACKEND(cmu__DOT__jen_slots)[slot]
              || VERILOG_BACKEND(cmu__DOT__jren_slots)[slot]))
      {
        branch_flush = true;
      }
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
  if (!wbu_valid)
  {
    pmu.wbu_stall_cycle++;
    const bool head_busy = VERILOG_ROU(pmu_head_busy);
    const unsigned head_state = VERILOG_ROU(pmu_head_state);
    const unsigned head_domain = VERILOG_ROU(pmu_head_domain);
    if (!head_busy) {
      ++rob_head_stalls.empty;
    } else {
      assert(head_state < rob_head_stalls.state.size());
      ++rob_head_stalls.state[head_state];
      if (head_state == 3) { // rapt_pkg::ROB_DP
        assert(head_domain < rob_head_stalls.dispatch_domain.size());
        ++rob_head_stalls.dispatch_domain[head_domain];
      }
      if (head_state == 2) { // rapt_pkg::ROB_EX
        assert(head_domain < rob_head_stalls.execute_domain.size());
        ++rob_head_stalls.execute_domain[head_domain];
        if (head_domain == MemoryDomain) {
          const unsigned ioq_head = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_head);
          const unsigned head_mask = 1U << ioq_head;
          const unsigned ioq_valid = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_valid);
          const unsigned ioq_ren = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_ren);
          const unsigned ioq_wen = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_wen);
          const unsigned ioq_atom = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_atom);
          ++ioq_head_stalls.samples;
          ioq_head_stalls.missing += (ioq_valid & head_mask) == 0;
          ioq_head_stalls.load += (ioq_ren & head_mask) != 0;
          ioq_head_stalls.store += (ioq_wen & head_mask) != 0;
          ioq_head_stalls.atomic += (ioq_atom & head_mask) != 0;
          ioq_head_stalls.pr1_busy +=
              VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_pr1)[ioq_head] != 0;
          ioq_head_stalls.pr2_busy +=
              VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_pr2)[ioq_head] != 0;
          // Production backend always instantiates LateOperands. Its live
          // driver survives alias elimination; ioq_addr_ready may not.
          ioq_head_stalls.addr_unready +=
              (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__late_addr_ready) & head_mask) == 0;
          ioq_head_stalls.complete +=
              (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_complete) & head_mask) != 0;
          ioq_head_stalls.request_head +=
              VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__load_req_valid_q)
              && VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__load_req_idx_q) == ioq_head;
          const bool a_pending = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__load_req_valid_q)
              && VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__load_req_idx_q) == ioq_head;
          const bool b_pending = VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__b_req_valid_q)
              && VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__b_req_idx_q) == ioq_head;
          ioq_head_stalls.b_request_head += b_pending;
          ioq_head_stalls.eligible_no_request += !a_pending && !b_pending
              && (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_load_issue_vec) & head_mask) != 0;
          ioq_head_stalls.issueable +=
              (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_load_issue_vec) & head_mask) != 0;
          ioq_head_stalls.older_blocked +=
              (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_older_memory_blk) & head_mask) != 0;
          ioq_head_stalls.miss_wait +=
              (VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_miss_wait) & head_mask) != 0;
          ioq_head_stalls.store_check_wait += (ioq_wen & head_mask)
              && !VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__head_store_check_valid_q);
          ioq_head_stalls.completion_ready +=
              VERILOG_BACKEND(lsu__DOT__u_ioq__DOT__ioq_valid_found);
        }
      }
      rob_head_stalls.store_wait += VERILOG_ROU(pmu_head_store_wait) ? 1 : 0;
      rob_head_stalls.drain_wait += VERILOG_ROU(pmu_head_drain_wait) ? 1 : 0;
    }
  }

  // -------------------------------------------------------------------
  // Extended PMU samples. These are Raptor-local event definitions; some are
  // useful for comparison with similarly named gem5 statistics, but they are
  // not assumed to have identical sampling boundaries.
  // -------------------------------------------------------------------
  // 1. IFU stall decomposition. The IFU publishes registered, mutually
  // exclusive root causes; do not approximate flush cost with a fixed timer.
  pmu.ifu_icache_miss_cycle += ifu_icache_stall ? 1 : 0;
  pmu.ifu_flush_cycle += ifu_flush_stall ? 1 : 0;
  pmu.ifu_empty_cycle += ifu_empty_stall ? 1 : 0;
  pmu.ifu_response_after_redirect_cycle += ifu_response_after_redirect ? 1 : 0;
  pmu.ifu_response_after_l1i_gap_cycle += ifu_response_after_l1i_gap ? 1 : 0;
  pmu.ifu_response_bypass_candidate_cycle += ifu_response_bypass_candidate ? 1 : 0;
  if (ifu_icache_stall)
  {
    pmu.ifu_no_response_refill_cycle += l1i_refill_active ? 1 : 0;
    pmu.ifu_no_response_sram_warmup_cycle += l1i_sram_warmup ? 1 : 0;
    pmu.ifu_no_response_tag_miss_cycle += l1i_tag_miss ? 1 : 0;
    pmu.ifu_no_response_nextword_miss_cycle += l1i_nextword_miss ? 1 : 0;
  }
  pmu.l1i_refill_start_line_miss += l1i_refill_start_line_miss ? 1 : 0;
  pmu.l1i_refill_start_current_hole += l1i_refill_start_current_hole ? 1 : 0;
  pmu.l1i_refill_start_next_line_miss += l1i_refill_start_next_line_miss ? 1 : 0;
  pmu.l1i_refill_start_next_hole += l1i_refill_start_next_hole ? 1 : 0;
  pmu.fqu_full_cycle += fqu_full ? 1 : 0;
  pmu.fqu_buffered_cycle += fqu_count != 0 ? 1 : 0;
  pmu.fqu_occupancy_sum += fqu_count;

  // 2. Structural full cycles + rising-edge events.
  //    ALQ-full proxy: the integer ALU reservation station is full.
  //    IOQ probes are one-bit reductions and work for every configured depth.
  //    UOQ-blocked: rnu has a renamed uop but the dispatch path cannot accept it.
  //    True ROB-full is the rapt_rou all-entry-busy event pulse.
  //    SQ-full: reduction of the live LSU queue-valid register.
  bool rs_full = *(uint8_t *)&VERILOG_BACKEND(ieu__DOT__pmu_ooo_full);
  bool ioq_full = exu_ioq_full;
  bool uoq_blocked = rnu_valid && !rou_ready;
  bool rob_full_event = *(uint8_t *)&VERILOG_ROU(pmu_rob_full);
  bool sq_full = sq_is_full();
  if (rs_full)
  {
    pmu.rs_full_cycle++;
    if (!sampler_state.prev_rs_full)
      pmu.rs_full_events++;
  }
  if (ioq_full)
  {
    pmu.ioq_full_cycle++;
    if (!sampler_state.prev_ioq_full)
      pmu.ioq_full_events++;
  }
  if (uoq_blocked)
  {
    pmu.uoq_blocked_cycle++;
    if (!sampler_state.prev_uoq_blocked)
      pmu.uoq_blocked_events++;
  }
  pmu.rob_full_events += rob_full_event ? 1 : 0;
  if (sq_full)
  {
    pmu.sq_full_cycle++;
    if (!sampler_state.prev_sq_full)
      pmu.sq_full_events++;
  }
  sampler_state.prev_rs_full = rs_full;
  sampler_state.prev_ioq_full = ioq_full;
  sampler_state.prev_uoq_blocked = uoq_blocked;
  sampler_state.prev_sq_full = sq_full;

  // 3. Commit-width distribution (per cycle).
  if (retire_count > 2)
    pmu.commit_wide_cycle++;
  else if (retire_count == 2)
    pmu.commit_2_cycle++;
  else if (wbu_valid)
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
  // L1I cache sample: explicit refill starts and service states.
  // L1I FSM states: IDLE=000, RD_A=001, RD_0=010, PTWAIT=100, TRAP=101, RD_1=110, FINA=111
  bool entering_i_ptw = (sampler_state.prev_l1i_state != 0b100) && (l1i_state == 0b100);
  // Count a cache miss only when the RTL starts a refill. IDLE->PTWAIT is an
  // ITLB miss and RD_A can be only a translated-address/SRAM recheck.
  if (l1i_refill_start_line_miss || l1i_refill_start_current_hole ||
      l1i_refill_start_next_line_miss || l1i_refill_start_next_hole)
    pmu.l1i_cache_miss_cnt++;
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
  if (l1d_state == 0b001 && lsu_l1d_hit)
  {
    pmu.l1d_cache_hit_cnt++;
  }
  // This transition starts a cache refill or uncached load in the tracked FSM.
  if (sampler_state.prev_l1d_state == 0b001 && l1d_state == 0b010)
  {
    pmu.l1d_cache_miss_cnt++;
  }
  // Miss cycles: accumulate while L1D is fetching from memory
  if (l1d_state == 0b010) // LD_D
  {
    pmu.l1d_cache_miss_cycle++;
  }
  sampler_state.prev_l1d_state = l1d_state;
  // tlb & page table walk sample
  char stlb_mmu = *(char *)&VERILOG_CPU(memory_subsystem__DOT__l1d_cache__DOT__stlb_mmu);
  bool i_ptw = (l1i_state == 0b100); // PTWAIT
  pmu.itlb_ptw_count += entering_i_ptw ? 1 : 0;
  if (i_ptw)
  {
    pmu.itlb_ptw_cycle++;
  }
  bool dtlb_ptw = (l1d_state == 0b100); // PTWAIT
  if (entering_d_ptw)
  {
    if (stlb_mmu)
      pmu.stlb_ptw_count++;
    else
      pmu.ltlb_ptw_count++;
  }
  if (dtlb_ptw)
  {
    if (stlb_mmu)
    {
      pmu.stlb_ptw_cycle++;
    }
    else
    {
      pmu.ltlb_ptw_cycle++;
    }
  }
}

typedef enum
{
  OP_JAL_ = 0b1101111,
  OP_JALR = 0b1100111,
} rv_opcode_t;

void perf_sample_per_inst(uint32_t inst)
{
  if ((uint8_t)(VERILOG_RESET))
  {
    return;
  }
  pmu.instr_cnt++;
  if (g_pmu_minimal) return;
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
  case 0b1110011: // N type: ecall, ebreak, csrrw, csrrs, csrrc, csrrwi, csrrsi, csrrci, mert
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
    {
      printf("Failed to save uarch state to data/uarch_state.json\n");
    }

    if (0)
    {
      int isa_load_uarch_state(const char *filename);
      ret = isa_load_uarch_state("data/uarch_state.json");
      if (ret != 0)
      {
        printf("Failed to load uarch state from data/uarch_state.json\n");
      }
    }
  }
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
  Log("BPU Success: %lld, Fail: %lld, Rate: %2.1f%% (b: %lld, j: %lld, jr: %lld), call: %lld, ret: %lld",
      pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_fail_cnt,
      percentage(pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_cnt),
      pmu.bpu_b_fail, pmu.bpu_j_fail, pmu.bpu_jr_fail,
      pmu.call_inst_cnt, pmu.ret_inst_cnt);
  std::vector<std::pair<word_t, BranchHotspot>> hotspots(branch_hotspots.begin(), branch_hotspots.end());
  std::sort(hotspots.begin(), hotspots.end(), [](const auto &lhs, const auto &rhs) {
    if (lhs.second.misses != rhs.second.misses) return lhs.second.misses > rhs.second.misses;
    return lhs.first < rhs.first;
  });
  for (std::size_t index = 0; index < std::min<std::size_t>(4, hotspots.size()); ++index)
  {
    const auto &[pc, hotspot] = hotspots[index];
    const auto top_target = std::max_element(hotspot.targets.begin(), hotspot.targets.end(),
        [](const auto &lhs, const auto &rhs) {
          if (lhs.second != rhs.second) return lhs.second < rhs.second;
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
  Log("Rename checkpoints: pool full %lld cycles, allocation stalls %lld cycles, occupancy avg %.3f, peak %lld; recovery fence %lld cycles",
      pmu.rename_checkpoint_full_cycle, pmu.rename_checkpoint_stall_cycle,
      pmu.active_cycle ? (double)pmu.rename_checkpoint_occupancy_sum / pmu.active_cycle : 0.0,
      pmu.rename_checkpoint_peak, pmu.rename_recovery_fence_cycle);
  Log("Commit flush: branch %lld, non-branch %lld; branch recovery: %lld completed, "
      "%lld wait cycles (%4.2f cycles/completed), %lld overlaps",
      pmu.branch_flush_events, pmu.nonbranch_flush_events,
      pmu.branch_recovery_completed, pmu.branch_recovery_wait_cycles,
      pmu.branch_recovery_completed
          ? (double)pmu.branch_recovery_wait_cycles / pmu.branch_recovery_completed : 0.0,
      pmu.branch_recovery_overlap_events);
  report_recovery_metrics();
  Log("IFU stalls: total=%lld no-response=%lld redirect=%lld serializing=%lld; "
      "FQU full=%lld buffered=%lld avg=%.2f",
      pmu.ifu_stall_cycle, pmu.ifu_icache_miss_cycle, pmu.ifu_flush_cycle,
      pmu.ifu_empty_cycle, pmu.fqu_full_cycle, pmu.fqu_buffered_cycle,
      pmu.active_cycle ? (double)pmu.fqu_occupancy_sum / pmu.active_cycle : 0.0);
  Log("deliveries: %lld, instructions: %lld, avg/delivery: %4.2f, multi-slot deliveries: %lld (%2.1f%%)",
      pmu.ifu_fetch_cnt, pmu.ifu_fetch_inst_cnt,
      pmu.ifu_fetch_cnt ? (double)pmu.ifu_fetch_inst_cnt / pmu.ifu_fetch_cnt : 0.0,
      pmu.ifu_multi_fetch_cnt, percentage(pmu.ifu_multi_fetch_cnt, pmu.ifu_fetch_cnt));
  Log("Fetch probes (overlapping): BPU-taken %lld (%2.1f%%), first-control %lld (%2.1f%%), "
      "aux-conditional %lld (%2.1f%%), next-word unavailable %lld (%2.1f%%), downstream blocked %lld (%2.1f%%)",
      pmu.ifu_fetch_bpu_taken_cnt, percentage(pmu.ifu_fetch_bpu_taken_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_first_control_cnt, percentage(pmu.ifu_fetch_first_control_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_aux_conditional_cnt, percentage(pmu.ifu_fetch_aux_conditional_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_n1_unavailable_cnt, percentage(pmu.ifu_fetch_n1_unavailable_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_downstream_blocked_cycle,
      percentage(pmu.ifu_fetch_downstream_blocked_cycle, pmu.active_cycle));
  Log("ALQ selection: ready-entry cycles %lld, issued %lld, rebalance extra issues %lld; "
      "reclaim_allocations=%lld; issue_histogram=[%s]; extra_port_issues_ge2=%lld",
      pmu.alq_ready_entry_cycles, pmu.alq_issued, pmu.alq_rebalance_gain,
      pmu.alq_reclaim_allocations, compact_histogram(alq_issue_histogram).c_str(),
      pmu.alq_extra_port_issues);
  uint64_t dispatch_cycles = 0, unfilled_slots = 0, zero_progress_cycles = 0;
  uint64_t histogram_cycles = 0, histogram_instructions = 0, endpoint_cycles = 0;
  std::string dispatch_stops;
  for (unsigned reason = 0; reason < RtlConfig::DispatchStopCount; ++reason)
  {
    dispatch_cycles += dispatch_metrics.cycles[reason];
    unfilled_slots += dispatch_metrics.unfilled_slots[reason];
    zero_progress_cycles += dispatch_metrics.zero_progress_cycles[reason];
    if (reason) dispatch_stops += ' ';
    dispatch_stops += std::string(dispatch_reason_name(reason)) + "="
        + std::to_string(dispatch_metrics.cycles[reason]) + "/"
        + std::to_string(dispatch_metrics.unfilled_slots[reason]) + "/"
        + std::to_string(dispatch_metrics.zero_progress_cycles[reason]);
  }
  for (unsigned width = 0; width <= RtlConfig::DispatchWidth; ++width)
  {
    histogram_cycles += dispatch_metrics.histogram[width];
    histogram_instructions += width * dispatch_metrics.histogram[width];
  }
  for (unsigned domain = 0; domain < RtlConfig::ExecutionDomains; ++domain)
    endpoint_cycles += dispatch_metrics.endpoint_cycles[domain];
  assert(dispatch_cycles == (uint64_t)pmu.active_cycle && histogram_cycles == dispatch_cycles);
  assert(histogram_instructions == dispatch_metrics.accepted);
  assert(zero_progress_cycles == dispatch_metrics.histogram[0]);
  assert(endpoint_cycles == dispatch_metrics.cycles[RtlConfig::DispatchStopEndpoint]);
  assert(unfilled_slots + dispatch_metrics.accepted == RtlConfig::DispatchWidth * dispatch_cycles);
  uint64_t blocked_cycles = 0, pending_cycles = 0, pending_sum = 0;
  uint64_t pending_peak = 0, pending_domain_sum = 0, branch_classified = 0;
  for (const auto count : rob_dispatch_metrics.blocked_domains) blocked_cycles += count;
  for (unsigned index = 0; index <= RtlConfig::ROBEntries; ++index)
  {
    const uint64_t count = rob_dispatch_metrics.pending_histogram[index];
    pending_cycles += count;
    pending_sum += index * count;
    if (count) pending_peak = index;
  }
  for (const auto count : rob_dispatch_metrics.pending_domain_sum) pending_domain_sum += count;
  for (const auto count : branch_capacity_reasons) branch_classified += count;
  assert(blocked_cycles == rob_dispatch_metrics.oldest_blocked_cycles);
  assert(pending_cycles == static_cast<uint64_t>(pmu.active_cycle));
  assert(pending_sum == rob_dispatch_metrics.pending_sum);
  assert(pending_peak == rob_dispatch_metrics.pending_peak);
  assert(pending_domain_sum == rob_dispatch_metrics.pending_sum);
  assert(branch_classified == rob_dispatch_metrics.blocked_domains[BranchDomain]);
  assert(pmu.instr_cnt == pmu.ld_inst_cnt + pmu.st_inst_cnt + pmu.alu_inst_cnt +
      pmu.b_inst_cnt + pmu.csr_inst_cnt + pmu.other_inst_cnt +
      pmu.jal_inst_cnt + pmu.jalr_inst_cnt);
  Log("Dispatch stops (cycles/unfilled_slots/zero_progress_cycles): %s", dispatch_stops.c_str());
  Log("Dispatch histogram: [%s]", compact_histogram(dispatch_metrics.histogram).c_str());
  Log("Dispatch endpoint domains: cycles [%s] (index from 0)",
      compact_histogram(dispatch_metrics.endpoint_cycles).c_str());
  Log("Dispatch accounting: cycles %" PRIu64 ", width %u, accepted %" PRIu64 ", unfilled %" PRIu64,
      dispatch_cycles, RtlConfig::DispatchWidth, dispatch_metrics.accepted, unfilled_slots);
  Log("ROB dispatch steering: candidates %" PRIu64 ", accepted %" PRIu64
      ", bypass %" PRIu64 ", oldest blocked %" PRIu64
      ", pending avg %.3f, peak %" PRIu64,
      rob_dispatch_metrics.candidates, rob_dispatch_metrics.accepted,
      rob_dispatch_metrics.bypass, rob_dispatch_metrics.oldest_blocked_cycles,
      pmu.active_cycle ? (double)rob_dispatch_metrics.pending_sum / pmu.active_cycle : 0.0,
      rob_dispatch_metrics.pending_peak);
  Log("ROB dispatch blocked domains: cycles [%s] (index from 0)",
      compact_histogram(rob_dispatch_metrics.blocked_domains).c_str());
  Log("ROB dispatch pending histogram 0..%u: [%s]", RtlConfig::ROBEntries,
      compact_histogram(rob_dispatch_metrics.pending_histogram).c_str());
  Log("ROB dispatch pending domains 0..%u: instruction-cycles [%s], peak [%s]",
      RtlConfig::ExecutionDomains - 1,
      compact_histogram(rob_dispatch_metrics.pending_domain_sum).c_str(),
      compact_histogram(rob_dispatch_metrics.pending_domain_peak).c_str());
  Log("L1I: %lld refill starts, %lld refill-FSM service cycles, %4.2f cycles/start; "
      "%lld response consumes, %lld delivered packets",
      pmu.l1i_cache_miss_cnt, pmu.l1i_cache_miss_cycle,
      pmu.l1i_cache_miss_cnt
          ? (double)pmu.l1i_cache_miss_cycle / pmu.l1i_cache_miss_cnt : 0.0,
      pmu.ifu_fetch_response_cnt, pmu.ifu_fetch_cnt);
  // LD_A tag-ready cycles may repeat under holds. LD_A->LD_D starts include
  // cache refills and uncached loads, so neither count defines a cache miss rate.
  Log("L1D activity: tag_ready_cycles=%lld bus_load_starts=%lld bus_load_cycles=%lld "
      "bus_cycles_per_start=%.2f (LD_A->LD_D starts, LD_D service cycles)",
      pmu.l1d_cache_hit_cnt, pmu.l1d_cache_miss_cnt, pmu.l1d_cache_miss_cycle,
      pmu.l1d_cache_miss_cnt
          ? (double)pmu.l1d_cache_miss_cycle / pmu.l1d_cache_miss_cnt : 0.0);
}

void perf()
{
  report_axi_metrics();
  if (const char *verbose = std::getenv("RAPTOR_PMU_VERBOSE"); !verbose || std::string(verbose) != "1")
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
      pmu.instr_cnt, pmu.active_cycle, IPC,
      (time_clint_us), MIPS);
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
  Log("BPU Success: %lld, Fail: %lld, Rate: %2.1f%% (b: %lld, j: %lld, jr: %lld), call: %lld, ret: %lld",
      pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_fail_cnt,
      percentage(pmu.bpu_cnt - pmu.bpu_fail_cnt, pmu.bpu_cnt),
      pmu.bpu_b_fail, pmu.bpu_j_fail, pmu.bpu_jr_fail,
      pmu.call_inst_cnt, pmu.ret_inst_cnt);
  Log("Shadow direction predictors (commit-stream misses/branches/rate):");
  for (const auto &predictor : shadow_predictors)
    Log("  %-28s %llu/%llu (%4.1f%%); actual-hybrid=%llu rescue/hurt=%llu/%llu",
        predictor.name,
        static_cast<unsigned long long>(predictor.misses),
        static_cast<unsigned long long>(predictor.total),
        percentage(predictor.misses, predictor.total),
        static_cast<unsigned long long>(predictor.actual_hybrid_misses),
        static_cast<unsigned long long>(predictor.rescues),
        static_cast<unsigned long long>(predictor.hurts));
  std::vector<std::pair<word_t, BranchHotspot>> sorted_branch_hotspots(
      branch_hotspots.begin(), branch_hotspots.end());
  std::sort(sorted_branch_hotspots.begin(), sorted_branch_hotspots.end(),
            [](const auto &lhs, const auto &rhs) {
              if (lhs.second.misses != rhs.second.misses)
                return lhs.second.misses > rhs.second.misses;
              return lhs.first < rhs.first;
            });
  Log("BPU miss hotspots (pc/inst/miss/total/rate/type-counts b,j,jr):");
  for (std::size_t index = 0; index < std::min<std::size_t>(4, sorted_branch_hotspots.size()); ++index)
  {
    const auto &[pc, hotspot] = sorted_branch_hotspots[index];
    std::vector<std::pair<word_t, uint64_t>> sorted_targets(hotspot.targets.begin(),
                                                            hotspot.targets.end());
    std::sort(sorted_targets.begin(), sorted_targets.end(), [](const auto &lhs, const auto &rhs) {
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
  Log("Rename checkpoints: pool full %lld cycles, allocation stalls %lld cycles, occupancy avg %.3f, peak %lld; recovery fence %lld cycles",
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
  Log("Early resteer: %lld events (decode-stage IFU corrections)",
      pmu.early_resteer_cnt);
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
      (double)pmu.ifu_icache_miss_cycle, percentage(pmu.ifu_icache_miss_cycle, pmu.ifu_stall_cycle),
      (double)pmu.ifu_flush_cycle, percentage(pmu.ifu_flush_cycle, pmu.ifu_stall_cycle),
      (double)pmu.ifu_empty_cycle, percentage(pmu.ifu_empty_cycle, pmu.ifu_stall_cycle));
  Log("IFU probes (overlapping): total %lld, no-response %lld, redirect %lld, serializing %lld",
      pmu.ifu_stall_cycle, pmu.ifu_icache_miss_cycle,
      pmu.ifu_flush_cycle, pmu.ifu_empty_cycle);
  Log("response activity probes: redirect %lld, empty-buffer arrival %lld",
      pmu.ifu_response_after_redirect_cycle, pmu.ifu_response_after_l1i_gap_cycle);
  Log("response-stage direct-bypass candidates: %lld", pmu.ifu_response_bypass_candidate_cycle);
  Log("no-response roots: refill/PTW %lld, SRAM warmup %lld, tag miss %lld, next-word miss %lld, other %lld",
      pmu.ifu_no_response_refill_cycle, pmu.ifu_no_response_sram_warmup_cycle,
      pmu.ifu_no_response_tag_miss_cycle, pmu.ifu_no_response_nextword_miss_cycle,
      pmu.ifu_icache_miss_cycle - pmu.ifu_no_response_refill_cycle - pmu.ifu_no_response_sram_warmup_cycle - pmu.ifu_no_response_tag_miss_cycle - pmu.ifu_no_response_nextword_miss_cycle);
  Log("L1I refill starts: line miss %lld, current-word hole %lld, next-line miss %lld, next-word hole %lld",
      pmu.l1i_refill_start_line_miss, pmu.l1i_refill_start_current_hole,
      pmu.l1i_refill_start_next_line_miss, pmu.l1i_refill_start_next_hole);
  Log("FQU: full %lld cycles, buffered %lld cycles, avg occupancy %4.2f instructions",
      pmu.fqu_full_cycle, pmu.fqu_buffered_cycle,
      pmu.active_cycle ? (double)pmu.fqu_occupancy_sum / pmu.active_cycle : 0.0);

  Log("======== Fetch Delivery ========");
  Log("deliveries: %lld, instructions: %lld, avg/delivery: %4.2f, multi-slot deliveries: %lld (%2.1f%%)",
      pmu.ifu_fetch_cnt, pmu.ifu_fetch_inst_cnt,
      pmu.ifu_fetch_cnt ? (double)pmu.ifu_fetch_inst_cnt / pmu.ifu_fetch_cnt : 0.0,
      pmu.ifu_multi_fetch_cnt, percentage(pmu.ifu_multi_fetch_cnt, pmu.ifu_fetch_cnt));
  Log("L1I response consumes: %lld; auxiliary conditional queries: %lld (%2.1f%% consumes, %4.1f / 1K active cycles)",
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
  Log("next-word unavailable roots: unaligned R32+R32 %lld (%2.1f%%), L1I/PMP %lld (%2.1f%%)",
      pmu.ifu_fetch_n1_unavailable_unaligned_cnt,
      percentage(pmu.ifu_fetch_n1_unavailable_unaligned_cnt, pmu.ifu_fetch_response_cnt),
      pmu.ifu_fetch_n1_unavailable_l1i_cnt,
      percentage(pmu.ifu_fetch_n1_unavailable_l1i_cnt, pmu.ifu_fetch_response_cnt));
  Log("Fetch probes (overlapping): BPU-taken %lld (%2.1f%%), first-control %lld (%2.1f%%), "
      "aux-conditional %lld (%2.1f%%), next-word unavailable %lld (%2.1f%%), downstream blocked %lld (%2.1f%%)",
      pmu.ifu_fetch_bpu_taken_cnt, percentage(pmu.ifu_fetch_bpu_taken_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_first_control_cnt, percentage(pmu.ifu_fetch_first_control_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_aux_conditional_cnt, percentage(pmu.ifu_fetch_aux_conditional_cnt, pmu.ifu_fetch_cnt),
      pmu.ifu_fetch_n1_unavailable_cnt, percentage(pmu.ifu_fetch_n1_unavailable_cnt, pmu.ifu_fetch_cnt),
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
      pmu.rs_full_events, (double)pmu.rs_full_cycle, percentage(pmu.rs_full_cycle, pmu.active_cycle),
      pmu.ioq_full_events, (double)pmu.ioq_full_cycle, percentage(pmu.ioq_full_cycle, pmu.active_cycle),
      pmu.uoq_blocked_events, (double)pmu.uoq_blocked_cycle, percentage(pmu.uoq_blocked_cycle, pmu.active_cycle),
      pmu.rob_full_events, pmu.sq_full_events, percentage(pmu.sq_full_cycle, pmu.active_cycle));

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
      static_cast<unsigned long long>(rob_head_stalls.empty),
      compact_histogram(rob_head_stalls.state).c_str());
  Log("ROB head waiting domains: dispatch=[%s] execute=[%s]; WB store=%llu drain=%llu",
      compact_histogram(rob_head_stalls.dispatch_domain).c_str(),
      compact_histogram(rob_head_stalls.execute_domain).c_str(),
      static_cast<unsigned long long>(rob_head_stalls.store_wait),
      static_cast<unsigned long long>(rob_head_stalls.drain_wait));
  Log("IOQ head during memory EX stalls: samples=%llu missing=%llu load/store/atomic=%llu/%llu/%llu",
      static_cast<unsigned long long>(ioq_head_stalls.samples),
      static_cast<unsigned long long>(ioq_head_stalls.missing),
      static_cast<unsigned long long>(ioq_head_stalls.load),
      static_cast<unsigned long long>(ioq_head_stalls.store),
      static_cast<unsigned long long>(ioq_head_stalls.atomic));
  Log("IOQ head roots (overlap): pr1/pr2=%llu/%llu addr_unready=%llu complete=%llu "
      "req_head=%llu issueable=%llu older_block=%llu miss_wait=%llu check_wait=%llu ready=%llu",
      static_cast<unsigned long long>(ioq_head_stalls.pr1_busy),
      static_cast<unsigned long long>(ioq_head_stalls.pr2_busy),
      static_cast<unsigned long long>(ioq_head_stalls.addr_unready),
      static_cast<unsigned long long>(ioq_head_stalls.complete),
      static_cast<unsigned long long>(ioq_head_stalls.request_head),
      static_cast<unsigned long long>(ioq_head_stalls.issueable),
      static_cast<unsigned long long>(ioq_head_stalls.older_blocked),
      static_cast<unsigned long long>(ioq_head_stalls.miss_wait),
      static_cast<unsigned long long>(ioq_head_stalls.store_check_wait),
      static_cast<unsigned long long>(ioq_head_stalls.completion_ready));
  Log("L1D WB states [idle scan read capture wait clean]=[%s]; dirty=%llu hold=%llu "
      "global_req=%llu drain_req=%llu local_store_ready=%llu cache_drain=%llu",
      compact_histogram(l1d_writeback.state).c_str(),
      static_cast<unsigned long long>(l1d_writeback.dirty),
      static_cast<unsigned long long>(l1d_writeback.hold),
      static_cast<unsigned long long>(l1d_writeback.global_request),
      static_cast<unsigned long long>(l1d_writeback.drain_request),
      static_cast<unsigned long long>(l1d_writeback.local_store_ready),
      static_cast<unsigned long long>(l1d_writeback.cache_drain));

  // -------------------------------------------------------------------
  // Rename / dispatch status mix.
  // -------------------------------------------------------------------
  Log("======== Rename/Dispatch Status ========");
  Log("ALQ selection: ready-entry cycles %lld, issued %lld, rebalance extra issues %lld; "
      "reclaim_allocations=%lld; issue_histogram=[%s]; extra_port_issues_ge2=%lld",
      pmu.alq_ready_entry_cycles, pmu.alq_issued, pmu.alq_rebalance_gain,
      pmu.alq_reclaim_allocations, compact_histogram(alq_issue_histogram).c_str(),
      pmu.alq_extra_port_issues);
  uint64_t dispatch_cycles = 0, unfilled_slots = 0, zero_progress_cycles = 0;
  uint64_t histogram_cycles = 0, histogram_instructions = 0, endpoint_cycles = 0;
  std::string dispatch_stops;
  for (unsigned r = 0; r < RtlConfig::DispatchStopCount; r++)
  {
    dispatch_cycles += dispatch_metrics.cycles[r];
    unfilled_slots += dispatch_metrics.unfilled_slots[r];
    zero_progress_cycles += dispatch_metrics.zero_progress_cycles[r];
    if (r) dispatch_stops += ' ';
    dispatch_stops += std::string(dispatch_reason_name(r)) + "="
        + std::to_string(dispatch_metrics.cycles[r]) + "/"
        + std::to_string(dispatch_metrics.unfilled_slots[r]) + "/"
        + std::to_string(dispatch_metrics.zero_progress_cycles[r]);
  }
  Log("Dispatch stops (cycles/unfilled_slots/zero_progress_cycles): %s", dispatch_stops.c_str());
  for (unsigned n = 0; n <= RtlConfig::DispatchWidth; n++)
  {
    histogram_cycles += dispatch_metrics.histogram[n];
    histogram_instructions += n * dispatch_metrics.histogram[n];
  }
  Log("Dispatch histogram: [%s]", compact_histogram(dispatch_metrics.histogram).c_str());
  Log("Dispatch endpoint domains: cycles [%s] (index from 0)", compact_histogram(dispatch_metrics.endpoint_cycles).c_str());
  for (unsigned d = 0; d < RtlConfig::ExecutionDomains; d++)
  {
    endpoint_cycles += dispatch_metrics.endpoint_cycles[d];
  }
  assert(dispatch_cycles == (uint64_t)pmu.active_cycle && histogram_cycles == dispatch_cycles);
  assert(histogram_instructions == dispatch_metrics.accepted);
  assert(zero_progress_cycles == dispatch_metrics.histogram[0]);
  assert(endpoint_cycles == dispatch_metrics.cycles[RtlConfig::DispatchStopEndpoint]);
  assert(unfilled_slots + dispatch_metrics.accepted == RtlConfig::DispatchWidth * dispatch_cycles);
  Log("Dispatch accounting: cycles %" PRIu64 ", width %u, accepted %" PRIu64 ", unfilled %" PRIu64,
      dispatch_cycles, RtlConfig::DispatchWidth, dispatch_metrics.accepted, unfilled_slots);
  Log("ROB dispatch steering: candidates %" PRIu64 ", accepted %" PRIu64
      ", bypass %" PRIu64 ", oldest blocked %" PRIu64
      ", pending avg %.3f, peak %" PRIu64,
      rob_dispatch_metrics.candidates, rob_dispatch_metrics.accepted,
      rob_dispatch_metrics.bypass, rob_dispatch_metrics.oldest_blocked_cycles,
      pmu.active_cycle
          ? static_cast<double>(rob_dispatch_metrics.pending_sum) / pmu.active_cycle : 0.0,
      rob_dispatch_metrics.pending_peak);
  uint64_t steer_blocked_cycles = 0;
  Log("ROB dispatch blocked domains: cycles [%s] (index from 0)", compact_histogram(rob_dispatch_metrics.blocked_domains).c_str());
  for (unsigned d = 0; d < RtlConfig::ExecutionDomains; d++)
  {
    steer_blocked_cycles += rob_dispatch_metrics.blocked_domains[d];
  }
  assert(steer_blocked_cycles == rob_dispatch_metrics.oldest_blocked_cycles);
  uint64_t branch_classified = 0;
  Log("ROB branch capacity reasons: cycles [%s] (index from 0)", compact_histogram(branch_capacity_reasons).c_str());
  for (unsigned reason = 0; reason < branch_capacity_reasons.size(); ++reason)
  {
    branch_classified += branch_capacity_reasons[reason];
  }
  assert(branch_classified == rob_dispatch_metrics.blocked_domains[BranchDomain]);
  uint64_t steer_histogram_cycles = 0, steer_histogram_pending = 0;
  uint64_t steer_histogram_peak = 0;
  for (unsigned n = 0; n <= RtlConfig::ROBEntries; n++)
  {
    const uint64_t cycles = rob_dispatch_metrics.pending_histogram[n];
    steer_histogram_cycles += cycles;
    steer_histogram_pending += n * cycles;
    if (cycles) steer_histogram_peak = n;
  }
  Log("ROB dispatch pending histogram 0..%u: [%s]", RtlConfig::ROBEntries,
      compact_histogram(rob_dispatch_metrics.pending_histogram).c_str());
  assert(steer_histogram_cycles == static_cast<uint64_t>(pmu.active_cycle));
  assert(steer_histogram_pending == rob_dispatch_metrics.pending_sum);
  assert(steer_histogram_peak == rob_dispatch_metrics.pending_peak);
  uint64_t steer_pending_domain_sum = 0;
  for (unsigned d = 0; d < RtlConfig::ExecutionDomains; d++)
  {
    steer_pending_domain_sum += rob_dispatch_metrics.pending_domain_sum[d];
  }
  Log("ROB dispatch pending domains 0..%u: instruction-cycles [%s], peak [%s]",
      RtlConfig::ExecutionDomains - 1,
      compact_histogram(rob_dispatch_metrics.pending_domain_sum).c_str(),
      compact_histogram(rob_dispatch_metrics.pending_domain_peak).c_str());
  assert(steer_pending_domain_sum == rob_dispatch_metrics.pending_sum);
  Log("Dispatch status (cycles, pct_active): running=%lld,%.1f%% blocked=%lld,%.1f%% idle=%lld,%.1f%% squashing=%lld,%.1f%%",
      pmu.dispatch_running_cycle, percentage(pmu.dispatch_running_cycle, pmu.active_cycle),
      pmu.dispatch_blocked_cycle, percentage(pmu.dispatch_blocked_cycle, pmu.active_cycle),
      pmu.dispatch_idle_cycle, percentage(pmu.dispatch_idle_cycle, pmu.active_cycle),
      pmu.dispatch_squash_cycle, percentage(pmu.dispatch_squash_cycle, pmu.active_cycle));
  assert(
      pmu.instr_cnt ==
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
          ? (double)pmu.l1d_cache_miss_cycle / pmu.l1d_cache_miss_cnt : 0.0);
  Log("TLB (misses/ptw_cycles/pct_active): ITLB=%lld/%lld/%.1f%% STLB=%lld/%lld/%.1f%% LTLB=%lld/%lld/%.1f%%",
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
  add("ioq_head_samples", ioq_head_stalls.samples);
  add("ioq_head_missing", ioq_head_stalls.missing);
  add("ioq_head_load", ioq_head_stalls.load);
  add("ioq_head_store", ioq_head_stalls.store);
  add("ioq_head_addr_unready", ioq_head_stalls.addr_unready);
  add("ioq_head_complete", ioq_head_stalls.complete);
  add("ioq_head_request_head", ioq_head_stalls.request_head);
  add("ioq_head_b_request_head", ioq_head_stalls.b_request_head);
  add("ioq_head_eligible_no_request", ioq_head_stalls.eligible_no_request);
  add("ioq_head_issueable", ioq_head_stalls.issueable);
  add("ioq_head_older_blocked", ioq_head_stalls.older_blocked);
  add("ioq_head_miss_wait", ioq_head_stalls.miss_wait);
  add("ioq_head_store_check_wait", ioq_head_stalls.store_check_wait);
  add("ioq_head_completion_ready", ioq_head_stalls.completion_ready);
  add("ioq_b_occupied_cycles", ioq_b_occupied_cycles);
  add("l1d_wb_hold", l1d_writeback.hold);
  add("l1d_wb_dirty", l1d_writeback.dirty);
  add("l1d_wb_global_request", l1d_writeback.global_request);
  add("l1d_wb_cache_drain", l1d_writeback.cache_drain);
  add("axi_ar", axi_metrics.ar);
  add("axi_r", axi_metrics.r);
  add("axi_aw", axi_metrics.aw);
  add("axi_w", axi_metrics.w);
  add("axi_b", axi_metrics.b);
  add("axi_ar_stall", axi_metrics.ar_stall);
  add("axi_r_stall", axi_metrics.r_stall);
  add("axi_aw_stall", axi_metrics.aw_stall);
  add("axi_w_stall", axi_metrics.w_stall);
  add("axi_b_wait", axi_metrics.b_wait);
  add("dispatch_accepted", dispatch_metrics.accepted);
  add("dispatch_capacity", uint64_t(RtlConfig::DispatchWidth) * pmu.active_cycle);
  for (unsigned i = 0; i < RtlConfig::DispatchStopCount; ++i) {
    const std::string reason = dispatch_reason_name(i);
    add("dispatch_cycles_" + reason, dispatch_metrics.cycles[i]);
    add("dispatch_unfilled_" + reason, dispatch_metrics.unfilled_slots[i]);
  }
  for (unsigned i = 0; i < RtlConfig::ExecutionDomains; ++i) {
    add("dispatch_endpoint_domain_" + std::to_string(i), dispatch_metrics.endpoint_cycles[i]);
    add("rob_head_execute_domain_" + std::to_string(i), rob_head_stalls.execute_domain[i]);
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
      " " FMT_WORD_NO_PREFIX " us, " FMT_WORD_NO_PREFIX " ms, Freq: %5.3f MHz, Inst: %6.0f I/s, %5.3f MIPS",
      (word_t)g_timer, (word_t)(g_timer / 1000),
      (double)(frequency * 1.0 / 1e6),
      ips, ips / 1e6);
  Log("%s at pc: " FMT_WORD_NO_PREFIX ", inst: " FMT_WORD_NO_PREFIX,
      ((npc.state == NPC_QUIT) ? FMT_BLUE("NPC QUIT")
                               : ((npc.host_exit_ok || *npc.ret == 0) && npc.state != NPC_ABORT
                                      ? FMT_GREEN("HIT GOOD TRAP")
                                      : FMT_RED("HIT BAD TRAP"))),
      (word_t)(*(npc.pc)), (word_t)(*(npc.inst)));
}
