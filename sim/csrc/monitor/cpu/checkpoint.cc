/* Checkpoint save/restore lifecycle controller: see include/checkpoint.h. */
#include "checkpoint_internal.h"
#include <cpu.h>
#include <errno.h>
#include <memory.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>

extern NPCState npc;
extern PMUState pmu;

/* ---------------------------------------------------------------------------
 * Configuration (set from CLI parsing)
 * ------------------------------------------------------------------------ */
static int save_enabled = 0;
static int load_enabled = 0;
static int save_done = 0;
static int save_exit_after = 0;
static int save_triggered = 0;
static int save_cycle_valid = 0;
static int save_instr_valid = 0;
static int save_pc_valid = 0;
static int save_pc_seen = 0;
static uint64_t save_cycle = 0;
static uint64_t save_instr = 0;
static word_t save_pc = 0;
static char save_trigger_desc[128] = {0};
static char save_dir[1024] = {0};
static char load_dir[1024] = {0};
static uint64_t resume_pmu_cycle_base = 0;
static uint64_t resume_pmu_instr_base = 0;
static int resume_ready = 1;
static uint64_t quiesce_wait_cycles = 0;
static uint64_t quiesce_last_cycle = UINT64_MAX;

static arch_snapshot_t loaded_snap = {0};

/* Deferred-restore latch: set in checkpoint_inject_after_reset(), cleared
 * the first time a committed instruction's rpc matches loaded_snap.pc.
 * Drives the post-trampoline fixup (counters/mepc). */
static int post_trampoline_pending = 0;
static bool reference_ready = true;
static word_t trampoline_mret_pc;

void cpu_checkpoint_restore_arch(word_t mstatus, word_t mstatush,
                                 word_t cycle, word_t cycleh,
                                 word_t instret, word_t instreth);

static uint64_t quiesce_wait_max_cycles(void)
{
  static uint64_t value = 0;
  if (value == 0)
  {
    const char *env = getenv("NSIM_CKPT_QUIESCE_MAX");
    value = (env != NULL) ? strtoull(env, NULL, 0) : 10000000ull;
    if (value == 0)
      value = 10000000ull;
  }
  return value;
}

static int mkdir_p(const char *path)
{
  struct stat st;
  if (stat(path, &st) == 0)
  {
    if (S_ISDIR(st.st_mode))
      return 0;
    errno = ENOTDIR;
    return -1;
  }
  if (mkdir(path, 0755) == 0)
    return 0;
  return -1;
}

/* ---------------------------------------------------------------------------
 * Save
 * ------------------------------------------------------------------------ */
static uint64_t current_pmu_cycle(void)
{
  return (pmu.active_cycle < 0) ? 0 : (uint64_t)pmu.active_cycle;
}

static uint64_t current_pmu_instr(void)
{
  return (pmu.instr_cnt < 0) ? 0 : (uint64_t)pmu.instr_cnt;
}

static uint64_t run_cycle_delta(void)
{
  uint64_t now = current_pmu_cycle();
  if (load_enabled && resume_ready && now >= resume_pmu_cycle_base)
    return now - resume_pmu_cycle_base;
  return load_enabled ? 0 : now;
}

static uint64_t run_instr_delta(void)
{
  uint64_t now = current_pmu_instr();
  if (load_enabled && resume_ready && now >= resume_pmu_instr_base)
    return now - resume_pmu_instr_base;
  return load_enabled ? 0 : now;
}

static uint64_t checkpoint_total_cycle(void)
{
  return load_enabled ? loaded_snap.cycle + run_cycle_delta() : current_pmu_cycle();
}

static uint64_t checkpoint_total_instr(void)
{
  return load_enabled ? loaded_snap.instr + run_instr_delta() : current_pmu_instr();
}

static void set_trigger_desc(const char *kind, uint64_t target, uint64_t actual)
{
  snprintf(save_trigger_desc, sizeof(save_trigger_desc),
           "%s target=%llu actual=%llu",
           kind, (unsigned long long)target, (unsigned long long)actual);
}

void checkpoint_configure_save(bool has_cycle, uint64_t cycle,
                               bool has_instr, uint64_t instr,
                               bool has_pc, word_t pc,
                               const char *dir, bool exit_after)
{
  save_enabled = 1;
  save_done = 0;
  save_triggered = 0;
  save_cycle_valid = has_cycle ? 1 : 0;
  save_instr_valid = has_instr ? 1 : 0;
  save_pc_valid = has_pc ? 1 : 0;
  save_pc_seen = 0;
  save_cycle = cycle;
  save_instr = instr;
  save_pc = pc;
  save_exit_after = exit_after ? 1 : 0;
  quiesce_wait_cycles = 0;
  save_trigger_desc[0] = '\0';
  if (!save_cycle_valid && !save_instr_valid && !save_pc_valid)
  {
    save_cycle_valid = 1;
    save_cycle = 0;
  }
  strncpy(save_dir, dir, sizeof(save_dir) - 1);
  save_dir[sizeof(save_dir) - 1] = '\0';
}

int checkpoint_save_configured(void) { return save_enabled; }

void checkpoint_note_commit(word_t committed_pc)
{
  if (!save_enabled || save_done || !save_pc_valid || save_triggered)
    return;
  if (load_enabled && !resume_ready)
    return;
  if (committed_pc == save_pc)
  {
    save_pc_seen = 1;
    snprintf(save_trigger_desc, sizeof(save_trigger_desc),
             "pc target=" FMT_WORD_NO_PREFIX " actual=" FMT_WORD_NO_PREFIX,
             save_pc, committed_pc);
  }
}

static void do_save(void)
{
  if (mkdir_p(save_dir) != 0)
  {
    Error("checkpoint: cannot create dir %s: %s", save_dir, strerror(errno));
    save_enabled = 0;
    return;
  }
  char path[2048];
  snprintf(path, sizeof(path), "%s/state.txt", save_dir);
  ckpt_state_meta_t meta = {
      checkpoint_total_cycle(),
      checkpoint_total_instr(),
      current_pmu_cycle(),
      current_pmu_instr(),
      run_cycle_delta(),
      run_instr_delta(),
      load_enabled != 0,
      loaded_snap.cycle,
      loaded_snap.instr,
      load_dir,
      save_trigger_desc,
  };
  checkpoint_write_state_txt(path, &meta);
  Log("checkpoint: wrote %s", path);
  checkpoint_write_all_regions(save_dir);
  Log(FMT_GREEN("checkpoint: SAVED at cycle %llu instr %llu, pc=" FMT_WORD_NO_PREFIX " -> %s"),
      (unsigned long long)meta.total_cycle,
      (unsigned long long)meta.total_instr, *npc.pc, save_dir);
  save_done = 1;
}

static bool save_memory_image(void)
{
  return checkpoint_with_memory_image(do_save) && save_done;
}

/* Try a dump without a user trigger. LightSSS calls this at an empty ROB/SQ
 * boundary in its throwaway snapshot child; cache transients may still need
 * more cycles before their dirty data can be captured consistently. */
bool checkpoint_emergency_save(const char *dir)
{
  strncpy(save_dir, dir, sizeof(save_dir) - 1);
  save_dir[sizeof(save_dir) - 1] = '\0';
  snprintf(save_trigger_desc, sizeof(save_trigger_desc), "lightsss snapshot");
  save_done = 0;
  return save_memory_image();
}

bool checkpoint_save_tick(void)
{
  if (!save_enabled || save_done)
    return false;
  if (load_enabled && !resume_ready)
    return false;

  if (!save_triggered)
  {
    uint64_t cycle_delta = run_cycle_delta();
    uint64_t instr_delta = run_instr_delta();
    if (save_cycle_valid && cycle_delta >= save_cycle)
    {
      save_triggered = 1;
      set_trigger_desc("cycle", save_cycle, cycle_delta);
    }
    else if (save_instr_valid && instr_delta >= save_instr)
    {
      save_triggered = 1;
      set_trigger_desc("instr", save_instr, instr_delta);
    }
    else if (save_pc_valid && save_pc_seen)
    {
      save_triggered = 1;
      if (save_trigger_desc[0] == '\0')
        snprintf(save_trigger_desc, sizeof(save_trigger_desc),
                 "pc target=" FMT_WORD_NO_PREFIX, save_pc);
    }
    if (!save_triggered)
      return false;

    quiesce_wait_cycles = 0;
    quiesce_last_cycle = UINT64_MAX;
    Log("checkpoint: trigger hit (%s), waiting for pipeline quiesce",
        save_trigger_desc[0] ? save_trigger_desc : "manual");
  }

  /* Save at an architectural ROB boundary. Committed stores still buffered in
   * the SQ or posted AXI buffers are overlaid into the memory image below;
   * complex SQ stores must drain normally before the snapshot can proceed. */
  bool rob_q = (npc.rob_empty != NULL) ? (*npc.rob_empty != 0) : true;
  bool vec_q = (npc.vector_wr_busy != NULL) ? (*npc.vector_wr_busy == 0) : true;
  if (npc.vector_fixed_pending && *npc.vector_fixed_pending) vec_q = false;
  bool cache_q = cpu_cache_snapshot_ready();
  if (!(rob_q && vec_q && cache_q))
  {
    uint64_t cycle = current_pmu_cycle();
    if (cycle == quiesce_last_cycle)
      return false;
    quiesce_last_cycle = cycle;
    quiesce_wait_cycles++;
    uint64_t wait_max = quiesce_wait_max_cycles();
    if (quiesce_wait_cycles < wait_max)
      return false;
    Error("checkpoint: quiesce wait exceeded %llu cycles "
          "(rob_q=%d vec_q=%d cache_q=%d) -- refusing inconsistent save",
          (unsigned long long)wait_max, rob_q, vec_q, cache_q);
    npc.state = NPC_ABORT;
    save_enabled = 0;
    return false;
  }
  else if (quiesce_wait_cycles > 0)
  {
    Log("checkpoint: pipeline quiesced after %llu wait cycles",
        (unsigned long long)quiesce_wait_cycles);
  }

  return save_memory_image() && save_exit_after;
}

/* ---------------------------------------------------------------------------
 * Load
 * ------------------------------------------------------------------------ */
int checkpoint_load_configured(void) { return load_enabled; }
int checkpoint_load_pending(void) { return load_enabled && !reference_ready; }

void checkpoint_configure_load(const char *dir)
{
  reference_ready = false;
  load_enabled = 1;
  resume_ready = 0;
  resume_pmu_cycle_base = 0;
  resume_pmu_instr_base = 0;
  memset(&loaded_snap, 0, sizeof(loaded_snap));
  /* Version-1 snapshots predating Sstc persistence retain reset defaults. */
  loaded_snap.stimecmp = ~(word_t)0;
  loaded_snap.stimecmph = ~(word_t)0;
  strncpy(load_dir, dir, sizeof(load_dir) - 1);
  load_dir[sizeof(load_dir) - 1] = '\0';

  /* Read state.txt + memory regions immediately. Memory injection is safe
   * here because it only touches the host buffers in memory.cc, which are
   * already allocated as static storage at program start. */
  char path[2048];
  snprintf(path, sizeof(path), "%s/state.txt", load_dir);
  if (checkpoint_read_state_txt(path, &loaded_snap) != 0)
  {
    Error("checkpoint: failed to read state from %s", path);
    exit(1);
  }
  Assert(!loaded_snap.vector_vlenb || RAPT_VECTOR_ENABLED,
         "checkpoint: vector snapshot requires a simulator with V enabled");
#ifdef RAPT_DUT_SMSTATEEN
  {
#ifdef CONFIG_ISA64
    const bool has_mstateen0 = loaded_snap.has_mstateen0;
    const word_t mstateen0_val = loaded_snap.mstateen0;
    const char *mstateen0_key = "csr_mstateen0";
#else
    const bool has_mstateen0 = loaded_snap.has_mstateen0h;
    const word_t mstateen0_val = loaded_snap.mstateen0h;
    const char *mstateen0_key = "csr_mstateen0h";
#endif
    if (!has_mstateen0)
    {
      Log("checkpoint: WARNING: snapshot '%s' is missing %s (legacy format); "
          "Smstateen is enabled in this RTL so %s defaults to 0 and S-mode "
          "accesses to senvcfg/sstateen* will trap. Re-capture with "
          "--isa-extensions=rva23 (or a current simulator).",
          path, mstateen0_key, mstateen0_key);
    }
    else if (mstateen0_val == 0 && loaded_snap.senvcfg != 0)
    {
      Log("checkpoint: WARNING: snapshot '%s' has %s=0 with csr_senvcfg=" FMT_WORD
          " on an Smstateen-enabled RTL; S-mode accesses to senvcfg will trap as "
          "illegal instruction. If captured with NEMU, re-capture with "
          "--isa-extensions=rva23.",
          path, mstateen0_key, loaded_snap.senvcfg);
    }
  }
#endif
  Log("checkpoint: loaded arch state from %s (saved at cycle %llu, pc=" FMT_WORD_NO_PREFIX ")",
      path, (unsigned long long)loaded_snap.cycle, loaded_snap.pc);

  checkpoint_load_all_regions(load_dir);

  /* Rewrite MROM with the trampoline (overrides whatever mem_mrom.bin loaded
   * -- that copy is still useful for post-mortem inspection but we need MROM
   * to redirect PC back to ckpt_pc on first fetch). */
  uint8_t *mrom = guest_to_host(MROM_BASE);
  if (mrom == NULL)
  {
    Error("checkpoint: MROM has no host backing -- cannot install trampoline");
    exit(1);
  }
  memset(mrom, 0, 256); /* checkpoint_build_trampoline overwrites its full code/data extent */
  trampoline_mret_pc = checkpoint_build_trampoline(mrom, &loaded_snap);
}

void checkpoint_inject_after_reset(void)
{
  if (!load_enabled)
    return;
  if (loaded_snap.uart_seen)
    serial_restore_checkpoint(loaded_snap.uart);

  /* WARL sanity check on host-write fields (cross-version replay safety).
   * Trampoline csrw paths are self-WARL-correcting; these direct host
   * writes are NOT, so a corrupt or mismatched-RTL state.txt could inject
   * illegal bits. We log a warning and coerce instead of asserting so
   * forward-progress is preserved during ad-hoc debugging.
   *   - mepc[0]    : must be 0 (priv spec)
   *   - mstatush   : WARL-zero (no SBE/MBE; little-endian only)
   *   - pmpcfg[6:5]: WARL-zero (reserved)
   *   - clint_msip : bit[0] only (already masked above) */
  if (loaded_snap.mepc & 0x1)
  {
    Error("checkpoint: mepc bit[0] must be 0 (got " FMT_WORD "), coercing.",
          loaded_snap.mepc);
    loaded_snap.mepc &= ~(word_t)1;
  }
  if (loaded_snap.mstatush != 0)
  {
    Error("checkpoint: mstatush is WARL-zero in this RTL (got " FMT_WORD
          "), coercing to 0.",
          loaded_snap.mstatush);
    loaded_snap.mstatush = 0;
  }
  for (int i = 0; i < NPC_PMP_NUM; i++)
  {
    if (loaded_snap.pmpcfg[i] & 0x60)
    {
      Error("checkpoint: pmpcfg[%d]=0x%02x has reserved bits[6:5] set, coercing.",
            i, (unsigned)loaded_snap.pmpcfg[i]);
      loaded_snap.pmpcfg[i] &= 0x9F;
    }
  }

  /* All architectural state is restored by the MROM trampoline via real
   * RISC-V instructions (load+csrw / load), because the RTL's exposed
   * `rf[]` and CSR backing arrays cannot be reliably written from the host
   * post-reset (rf is a read-only continuous-assign shadow of PRF, and CSR
   * writes don't update derived fields). The trampoline runs first thing
   * after reset and ends with `mret -> ckpt_pc, priv = ckpt_priv`. */

  /* These are flops, not the read-only MIP/status combinational shadows.
   * Install pending before the trampoline enables interrupts/returns, so a
   * pending machine error can be delivered immediately on lower-mode entry.
   * Missing keys in old snapshots retain the reset-zero defaults. */
  *npc.bus_error_pending = loaded_snap.mberr_status & 1u;
  *npc.bus_error_overflow = (loaded_snap.mberr_status >> 1) & 1u;
  *npc.bus_error_strb = (loaded_snap.mberr_status >> 8) & 0xffu;
  *npc.bus_error_addr = loaded_snap.mberr_addr;

  /* Restore CLINT timer/software-interrupt registers that are not part of any
   * RAM region dump. Without this, Linux/OpenSBI timer state diverges and may
   * spin in M-mode wait loops after checkpoint load. */
  if (npc.clint_mtime != NULL)
    *npc.clint_mtime = loaded_snap.clint_mtime;
  if (npc.clint_mtimecmp != NULL)
    *npc.clint_mtimecmp = loaded_snap.clint_mtimecmp;
  if (npc.clint_msip != NULL)
    *npc.clint_msip = (uint8_t)(loaded_snap.clint_msip & 0x1u);

  if (npc.plic_priority != NULL && npc.plic_pending != NULL &&
      npc.plic_gateway_busy != NULL && npc.plic_enable != NULL &&
      npc.plic_threshold != NULL)
  {
    for (int i = 0; i <= NPC_PLIC_NDEV; i++)
      npc.plic_priority[i] = (uint8_t)(loaded_snap.plic_priority[i] & 0x7u);
    npc.plic_priority[0] = 0;
    for (int c = 0; c < NPC_PLIC_NCTX; c++)
    {
      npc.plic_enable[c] = loaded_snap.plic_enable[c] & ~1u;
      npc.plic_threshold[c] = (uint8_t)(loaded_snap.plic_threshold[c] & 0x7u);
    }
    *npc.plic_pending = loaded_snap.plic_pending & ~1u;
    *npc.plic_gateway_busy = loaded_snap.plic_gateway_busy & ~1u;
  }

  /* Machine cycle/retirement counters are restored after the trampoline.
   * CLINT mtime runs during restore, as it did before unified CSR time.
   * Do not rewind it at first resumed commit: time may already have been
   * sampled or a timer interrupt taken during the return from MROM. */
  if (npc.mstatush != NULL)
    *npc.mstatush = loaded_snap.mstatush;

  /* S-mode shadow CSRs (sstatus/sie/sip): RTL stores them as separate slots
   * from mstatus/mie/mip. csrw mstatus auto-mirrors into csr[SSTATUS], but
   * csrw mie / csrw mip do NOT mirror to csr[SIE] / csr[SIP] -- only csrw
   * sie / csrw sip update them. Since the trampoline restores via csrw mie /
   * csrw mip, csr[SIE]/csr[SIP] would otherwise stay at reset (0). Restore
   * them directly so S-mode reads see correct values. csr[SSTATUS] is
   * redundantly restored for symmetry / future-proofing. */
  if (npc.sstatus != NULL)
    *npc.sstatus = loaded_snap.sstatus;
  if (npc.sie____ != NULL)
    *npc.sie____ = loaded_snap.sie_;
  if (npc.sip____ != NULL)
    *npc.sip____ = loaded_snap.sip;

  Log(FMT_GREEN("checkpoint: trampoline @MROM_BASE will restore arch state then "
                "mret to pc=" FMT_WORD_NO_PREFIX ", priv=%d (saved at cycle %llu)"),
      loaded_snap.pc, loaded_snap.priv,
      (unsigned long long)loaded_snap.cycle);

  Log("checkpoint: restored CLINT state mtime=0x%016llx mtimecmp=0x%016llx msip=%u",
      (unsigned long long)loaded_snap.clint_mtime,
      (unsigned long long)loaded_snap.clint_mtimecmp,
      (unsigned int)(loaded_snap.clint_msip & 0x1u));

  if (npc.pmpcfg != NULL && npc.pmpaddr != NULL)
  {
    Log("checkpoint: queued PMP CSR restore pmpcfg0=0x%02x pmpaddr0=" FMT_WORD,
        (unsigned int)loaded_snap.pmpcfg[0], loaded_snap.pmpaddr[0]);
  }

  if (npc.plic_enable != NULL)
  {
    Log("checkpoint: restored PLIC cfg enable0=0x%08x enable1=0x%08x "
        "(pending/ext_irq latches reset)",
        (unsigned int)npc.plic_enable[0],
        (NPC_PLIC_NCTX > 1) ? (unsigned int)npc.plic_enable[1] : 0u);
  }

  /* Arm the deferred fixup; consumed at first commit @ ckpt_pc. */
  post_trampoline_pending = 1;
}

bool checkpoint_load_reference_tick(word_t committed_pc)
{
  if (!load_enabled || reference_ready || committed_pc != trampoline_mret_pc)
    return false;
  if (loaded_snap.vector_vlenb)
  {
    Assert(npc.vreg != nullptr && npc.vector_vlenb == loaded_snap.vector_vlenb,
           "checkpoint: restored vector geometry mismatch");
    Assert(memcmp(npc.vreg, loaded_snap.vreg, sizeof(loaded_snap.vreg)) == 0,
           "checkpoint: vector register restoration mismatch before reference resync");
    for (unsigned index = 0; index < 7; index++)
      Assert(npc.vector_csrs[index] == loaded_snap.vector_csrs[index],
             "checkpoint: vector CSR %u restoration mismatch", index);
    Log("checkpoint: verified all 32 vector registers and seven CSRs before reference resync");
  }
  // Seed REF before the first guest instruction. Synchronizing after it would
  // skip a first store still in the SQ/cache, losing its memory effect in REF.
  cpu_checkpoint_restore_arch(loaded_snap.mstatus, loaded_snap.mstatush,
                              loaded_snap.mcycle, loaded_snap.mcycleh,
                              loaded_snap.minstret, loaded_snap.minstreth);
  if (npc.mepc_half_q != NULL)
    *npc.mepc_half_q = loaded_snap.mepc >> 1;
  if (npc.mepc___ != NULL)
    *npc.mepc___ = loaded_snap.mepc & ~(word_t)1;
  if (npc.clint_mtime != NULL)
    *npc.clint_mtime = loaded_snap.clint_mtime;
  reference_ready = true;
  return true;
}

bool checkpoint_load_post_trampoline_tick(word_t committed_pc)
{
  if (!post_trampoline_pending)
    return false;
  if (committed_pc != loaded_snap.pc)
    return false;

  post_trampoline_pending = 0;

  // Architectural restoration happened at mret. Do not overwrite effects of
  // the first guest instruction, which may itself update a CSR or memory.
  resume_pmu_cycle_base = current_pmu_cycle();
  resume_pmu_instr_base = current_pmu_instr();
  if (resume_pmu_instr_base > 0)
    resume_pmu_instr_base--;
  resume_ready = 1;

  Log("checkpoint: post-trampoline fixup applied at pc=" FMT_WORD_NO_PREFIX
      " (relative triggers armed)",
      committed_pc);
  return true;
}
