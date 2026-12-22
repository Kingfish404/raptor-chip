#ifndef __NPC_CHECKPOINT_INTERNAL_H__
#define __NPC_CHECKPOINT_INTERNAL_H__

#include <checkpoint.h>
#include <common.h>
#include <serial_checkpoint.h>
#include <stddef.h>
#include <stdint.h>
#include <functional>

/* Snapshot of arch state captured from disk; injected after reset. */
typedef struct
{
  word_t pc;
  word_t rpc;
  int priv;
  word_t gpr[GPR_SIZE];
  uint64_t fpr[32]; /* FLEN=64 even when XLEN=32 */
  uint32_t fcsr;
  unsigned vector_vlenb;
  word_t vector_csrs[7];
  uint8_t vreg[32 * RAPT_VECTOR_VLEN / 8];
  /* CSRs -- keep in same logical groups as the live npc struct. */
  word_t sstatus, sie_, stvec, sscratch, sepc, scause, stval, sip, satp;
  word_t mstatus, medeleg, mideleg, mie_, mtvec;
  word_t menvcfg, menvcfgh, senvcfg, stimecmp, stimecmph;
  word_t mstateen0, mstateen1, mstateen2, mstateen3;
  word_t mstateen0h, mstateen1h, mstateen2h, mstateen3h;
  word_t sstateen0, sstateen1, sstateen2, sstateen3;
  word_t henvcfg, hstateen0, hstateen1, hstateen2, hstateen3;
  word_t mcountinhibit;
  bool has_mstateen0, has_mstateen0h, has_senvcfg;
  word_t mscratch, mepc, mcause, mtval, mip;
  word_t mberr_status, mberr_addr;
  /* Additional CSRs (see follow-up audit 2026-04-30):
   *   counteren: gates rdtime/rdcycle/rdinstret access from lower priv;
   *              if not restored, S-mode rdtime traps -> ECALL loops.
   *   mstatush:  RV32-only upper half of mstatus (SBE/MBE).
   *   m-counters: free-running but software-writable; preserves time bookkeeping.
   * Architectural time/timeh are projections of the saved CLINT mtime. */
  word_t scounteren, mcounteren;
  word_t mstatush;
  word_t mcycle, mcycleh, minstret, minstreth;
  uint8_t pmpcfg[NPC_PMP_NUM];
  word_t pmpaddr[NPC_PMP_NUM];
  uint64_t clint_mtime;
  uint64_t clint_mtimecmp;
  uint8_t clint_msip;
  uint8_t plic_priority[NPC_PLIC_NDEV + 1];
  uint32_t plic_pending;
  uint32_t plic_gateway_busy;
  uint32_t plic_enable[NPC_PLIC_NCTX];
  uint8_t plic_threshold[NPC_PLIC_NCTX];
  uint32_t plic_ext_irq;
  SerialCheckpoint uart;
  unsigned uart_seen;
  uint64_t cycle, instr;
} arch_snapshot_t;

/* Metadata attached to a saved state.txt file by the lifecycle controller. */
typedef struct
{
  uint64_t total_cycle;
  uint64_t total_instr;
  uint64_t sim_cycle;
  uint64_t sim_instr;
  uint64_t run_cycle_delta;
  uint64_t run_instr_delta;
  bool has_parent;
  uint64_t parent_cycle;
  uint64_t parent_instr;
  const char *parent_checkpoint;
  const char *save_trigger_desc;
} ckpt_state_meta_t;

/* State file serialization and parsing (checkpoint_state.cc). */
void checkpoint_write_state_txt(const char *path, const ckpt_state_meta_t *meta);
int checkpoint_read_state_txt(const char *path, arch_snapshot_t *snap);

/* Sparse memory region I/O and cache/SQ overlay (checkpoint_memory.cc). */
void checkpoint_write_all_regions(const char *dir);
void checkpoint_load_all_regions(const char *dir);
bool checkpoint_with_memory_image(const std::function<void()> &consume,
                                  bool skip_mmio = false);

/* MROM restore trampoline generator (checkpoint_trampoline.cc).
 * Returns the physical PC of the trampoline's final `mret` instruction. */
word_t checkpoint_build_trampoline(uint8_t *mrom, const arch_snapshot_t *snap);

#endif /* __NPC_CHECKPOINT_INTERNAL_H__ */
