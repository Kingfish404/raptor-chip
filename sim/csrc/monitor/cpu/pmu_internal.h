#ifndef __NPC_PMU_INTERNAL_H__
#define __NPC_PMU_INTERNAL_H__

#include <axi_metrics.h>
#include <common.h>
#include <npc_verilog.h>
#include CONCAT_HEAD(CONCAT(TOP_NAME, _rapt_pkg))
#include <pmu_snapshot.h>
#include <recovery_metrics.h>
#include <array>
#include <cstdint>
#include <unordered_map>
#include <vector>

extern NPCState npc;
extern TOP_NAME *top;
extern PMUState pmu;
extern word_t start_timer;
extern word_t g_timer;

using RtlConfig = CONCAT(TOP_NAME, _rapt_pkg);
// Verilator 5.054 emits package parameters as const values defined in a .cpp,
// not constexpr, so tables shaped by RTL parameters are sized at run time.
using PmuCounts = std::vector<uint64_t>;

struct DispatchMetrics
{
  PmuCounts cycles = PmuCounts(RtlConfig::DispatchStopCount);
  PmuCounts zero_progress_cycles = PmuCounts(RtlConfig::DispatchStopCount);
  PmuCounts unfilled_slots = PmuCounts(RtlConfig::DispatchStopCount);
  PmuCounts endpoint_cycles = PmuCounts(RtlConfig::ExecutionDomains);
  PmuCounts histogram = PmuCounts(RtlConfig::DispatchWidth + 1);
  uint64_t accepted = 0;
};

struct RobDispatchMetrics
{
  PmuCounts blocked_domains = PmuCounts(RtlConfig::ExecutionDomains);
  PmuCounts pending_domain_sum = PmuCounts(RtlConfig::ExecutionDomains);
  PmuCounts pending_domain_peak = PmuCounts(RtlConfig::ExecutionDomains);
  PmuCounts pending_histogram = PmuCounts(RtlConfig::ROBEntries + 1);
  uint64_t candidates = 0, accepted = 0, bypass = 0, oldest_blocked_cycles = 0;
  uint64_t pending_sum = 0, pending_peak = 0;
};

// Mirrors rapt_pkg::DOMAIN_BRANCH / DOMAIN_MEMORY and rapt_iq's reason codes.
inline constexpr unsigned kPmuBranchDomain = 1;
inline constexpr unsigned kPmuMemoryDomain = 4;

struct RobHeadStallMetrics
{
  std::array<uint64_t, 4> state{};
  PmuCounts dispatch_domain = PmuCounts(RtlConfig::ExecutionDomains);
  PmuCounts execute_domain = PmuCounts(RtlConfig::ExecutionDomains);
  uint64_t empty = 0, store_wait = 0, drain_wait = 0;
};

struct IoqHeadStallMetrics
{
  uint64_t samples = 0, missing = 0, load = 0, store = 0, atomic = 0;
  uint64_t pr1_busy = 0, pr2_busy = 0, addr_unready = 0;
  uint64_t complete = 0, request_head = 0, issueable = 0, older_blocked = 0;
  uint64_t miss_wait = 0, store_check_wait = 0, completion_ready = 0;
  uint64_t b_request_head = 0, eligible_no_request = 0;
};

struct L1dWritebackMetrics
{
  std::array<uint64_t, 6> state{}; // IDLE, SCAN, READ, CAPTURE, WAIT, CLEAN.
  uint64_t dirty = 0, hold = 0, global_request = 0, drain_request = 0;
  uint64_t local_store_ready = 0, cache_drain = 0;
};

struct RecoveryHeadMetrics
{
  PmuCounts waiting = PmuCounts(RtlConfig::ExecutionDomains);
  uint64_t ready = 0, empty = 0;
};

struct BranchHotspot
{
  uint64_t total = 0, misses = 0, conditional = 0, jal = 0, jalr = 0;
  uint32_t inst = 0;
  std::unordered_map<word_t, uint64_t> targets;
};

enum class ShadowKind : uint8_t
{
  Bimodal,
  Gshare,
  Local,
  TournamentGshare,
  TournamentLocal
};

inline constexpr unsigned kShadowMaxEntries = 1024;
inline constexpr unsigned kShadowPredictorCount = 11;

struct ShadowDirectionPredictor
{
  const char *name;
  ShadowKind kind;
  unsigned table_size, history_bits, local_history_size;
  bool xor_local;
  std::array<uint8_t, kShadowMaxEntries> bimodal, candidate, chooser, actual_chooser;
  std::array<uint16_t, kShadowMaxEntries> local_history;
  uint64_t global_history, total, misses, actual_hybrid_misses, rescues, hurts;
};

extern DispatchMetrics pmu_dispatch_metrics;
extern RobDispatchMetrics pmu_rob_dispatch_metrics;
extern std::array<uint64_t, 7> pmu_branch_capacity_reasons;
extern PmuCounts pmu_alq_issue_histogram;
extern RobHeadStallMetrics pmu_rob_head_stalls;
extern IoqHeadStallMetrics pmu_ioq_head_stalls;
extern uint64_t pmu_ioq_b_occupied_cycles;
extern L1dWritebackMetrics pmu_l1d_writeback;
extern AxiMetrics pmu_axi_metrics;
extern RecoveryMetrics pmu_recovery_metrics;
extern RecoveryHeadMetrics pmu_recovery_head;
extern std::unordered_map<word_t, BranchHotspot> pmu_branch_hotspots;
extern ShadowDirectionPredictor pmu_shadow_predictors[kShadowPredictorCount];

void perf();

#endif /* __NPC_PMU_INTERNAL_H__ */
