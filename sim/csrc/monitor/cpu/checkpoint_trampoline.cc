/* MROM restore trampoline code generation and standalone export. */
#include "checkpoint_internal.h"
#include <stdio.h>
#include <string.h>

/* ---------------------------------------------------------------------------
 * Trampoline: written into MROM. After reset, the IFU fetches from MROM_BASE
 * (the reset vector), runs this restore sequence, and `mret`s into ckpt_pc
 * with priv = ckpt_priv.
 *
 * Restoration is performed via real RISC-V instructions because the rapt
 * RTL's `rf[]` is a read-only continuous-assign debug shadow -- direct C++
 * writes don't propagate to the live PRF. Real load instructions go through
 * rename -> PRF write -> maptable update, so they correctly re-establish
 * architectural register state regardless of microarchitectural changes.
 *
 * Sequence (skip x0; t0/x5 and t1/x6 are clobbered as scratch -- restored last):
 *
 *   auipc t0, 0                       ; t0 = MROM_BASE
 *   addi  t0, t0, DATA_OFF            ; t0 -> data table
 *   for csr in [mtvec, mscratch, mcause, mtval, medeleg, mideleg, satp,
 *               sepc, scause, stval, sscratch, stvec, mie, mip, mepc]:
 *     l[wd] t1, off(t0); csrw <csr>, t1
 *   for x in [1..4, 7..31]:           ; skip x0, x5(t0), x6(t1)
 *     l[wd] xN, off(t0)
 *   l[wd] t1, off_mstatus(t0); csrw mstatus, t1   ; mstatus LAST so MPP is set just before mret
 *   l[wd] t1, off_x6(t0)              ; restore arch t1
 *   l[wd] t0, off_x5(t0)              ; restore arch t0 (loses base ptr)
 *   mret                              ; -> ckpt_pc, priv = MPP
 *
 * Notes:
 * - sstatus/sip/sie are skipped: they are aliases of mstatus/mip/mie and are
 *   covered by writing the M-level CSRs.
 * - mstatus_for_mret is built from saved mstatus with MPP=saved priv and
 *   MPIE=saved MIE so that post-mret priv = saved priv and post-mret MIE =
 *   saved MIE.
 * - All offsets fit in 12-bit signed immediates (data table < 1KB).
 * ------------------------------------------------------------------------ */

#define ENC_CSRRW_X0(csr, rs1) \
  (((uint32_t)(csr) << 20) | ((uint32_t)(rs1) << 15) | (0x1u << 12) | (0u << 7) | 0x73u)
#define ENC_AUIPC(rd, imm20) \
  (((uint32_t)((imm20) & 0xfffff) << 12) | ((uint32_t)(rd) << 7) | 0x17u)
#define ENC_ADDI(rd, rs1, imm12)                                        \
  (((uint32_t)((imm12) & 0xfff) << 20) | ((uint32_t)(rs1) << 15) |      \
   (0u << 12) | ((uint32_t)(rd) << 7) | 0x13u)
#define ENC_LW(rd, rs1, imm12)                                          \
  (((uint32_t)((imm12) & 0xfff) << 20) | ((uint32_t)(rs1) << 15) |      \
   (0x2u << 12) | ((uint32_t)(rd) << 7) | 0x03u)
#define ENC_LD(rd, rs1, imm12)                                          \
  (((uint32_t)((imm12) & 0xfff) << 20) | ((uint32_t)(rs1) << 15) |      \
   (0x3u << 12) | ((uint32_t)(rd) << 7) | 0x03u)
#define MRET_INST 0x30200073u
/* sfence.vma x0, x0 : flush all TLB entries (required after csrw satp). */
#define SFENCE_VMA_INST 0x12000073u
/* fence.i           : flush local instruction cache / prefetch buffer. */
#define FENCE_I_INST 0x0000100fu

#define X_T0 5
#define X_T1 6

#define CSR_MEPC 0x341
#define CSR_MSTATUS 0x300
#define CSR_MTVEC 0x305
#define CSR_MSCRATCH 0x340
#define CSR_MCAUSE 0x342
#define CSR_MTVAL 0x343
#define CSR_MIP 0x344
#define CSR_MIE 0x304
#define CSR_MEDELEG 0x302
#define CSR_MIDELEG 0x303
#define CSR_SATP 0x180
#define CSR_SEPC 0x141
#define CSR_SCAUSE 0x142
#define CSR_STVAL 0x143
#define CSR_SSCRATCH 0x140
#define CSR_STVEC 0x105
#define CSR_SCOUNTEREN 0x106
#define CSR_MCOUNTEREN 0x306
#define CSR_MSTATUSH 0x310

/* Pick load instruction width matching the target XLEN. */
#ifdef CONFIG_ISA64
#define ENC_LXLEN(rd, rs1, imm) ENC_LD(rd, rs1, imm)
#define XLEN_BYTES 8
#else
#define ENC_LXLEN(rd, rs1, imm) ENC_LW(rd, rs1, imm)
#define XLEN_BYTES 4
#endif

/* Data table layout (slot index, each slot is XLEN_BYTES wide):
 *   slot 0..31 : GPR x0..x31 (slot 0 unused, kept for clean indexing)
 *   slot 32    : mstatus_for_mret (written last, sets MPP)
 *   slot 33..  : other CSRs in CSR_TABLE order
 */
#define SLOT_GPR(i) (i)
#define SLOT_MSTATUS 32
#define SLOT_OTHER_CSR0 33

typedef struct
{
  uint16_t csr_addr;
  word_t arch_snapshot_t::*field;
  const char *name;
} csr_entry_t;

static const csr_entry_t kCsrRestoreList[] = {
    /* Install the deadline before enabling STCE. CSR instructions preserve
     * WARL semantics and update the real comparator, not unused array slots. */
#ifndef CONFIG_ISA64
    {0x15d, &arch_snapshot_t::stimecmph, "stimecmph"},
#endif
    {0x14d, &arch_snapshot_t::stimecmp, "stimecmp"},
    {0x30a, &arch_snapshot_t::menvcfg, "menvcfg"},
#ifndef CONFIG_ISA64
    {0x31a, &arch_snapshot_t::menvcfgh, "menvcfgh"},
#endif
    /* Restore mstateen before hstateen, henvcfg, sstateen, and senvcfg:
     * hstateen writes are masked against mstateen in RTL, and S/U access
     * to senvcfg and sstateen is gated by mstateen0. */
#ifdef RAPT_DUT_SMSTATEEN
    {0x30c, &arch_snapshot_t::mstateen0, "mstateen0"},
    {0x30d, &arch_snapshot_t::mstateen1, "mstateen1"},
    {0x30e, &arch_snapshot_t::mstateen2, "mstateen2"},
    {0x30f, &arch_snapshot_t::mstateen3, "mstateen3"},
#ifndef CONFIG_ISA64
    {0x31c, &arch_snapshot_t::mstateen0h, "mstateen0h"},
    {0x31d, &arch_snapshot_t::mstateen1h, "mstateen1h"},
    {0x31e, &arch_snapshot_t::mstateen2h, "mstateen2h"},
    {0x31f, &arch_snapshot_t::mstateen3h, "mstateen3h"},
#endif
#if defined(CONFIG_ISA64) && defined(RAPT_DUT_H_EXTENSION)
    {0x60c, &arch_snapshot_t::hstateen0, "hstateen0"},
    {0x60d, &arch_snapshot_t::hstateen1, "hstateen1"},
    {0x60e, &arch_snapshot_t::hstateen2, "hstateen2"},
    {0x60f, &arch_snapshot_t::hstateen3, "hstateen3"},
#endif
    {0x10c, &arch_snapshot_t::sstateen0, "sstateen0"},
    {0x10d, &arch_snapshot_t::sstateen1, "sstateen1"},
    {0x10e, &arch_snapshot_t::sstateen2, "sstateen2"},
    {0x10f, &arch_snapshot_t::sstateen3, "sstateen3"},
#endif
#if defined(CONFIG_ISA64) && defined(RAPT_DUT_H_EXTENSION)
    {0x60a, &arch_snapshot_t::henvcfg, "henvcfg"},
#endif
    {0x10a, &arch_snapshot_t::senvcfg, "senvcfg"},
    {0x320, &arch_snapshot_t::mcountinhibit, "mcountinhibit"},
    {CSR_MTVEC, &arch_snapshot_t::mtvec, "mtvec"},
    {CSR_MSCRATCH, &arch_snapshot_t::mscratch, "mscratch"},
    {CSR_MCAUSE, &arch_snapshot_t::mcause, "mcause"},
    {CSR_MTVAL, &arch_snapshot_t::mtval, "mtval"},
    {CSR_MEDELEG, &arch_snapshot_t::medeleg, "medeleg"},
    {CSR_MIDELEG, &arch_snapshot_t::mideleg, "mideleg"},
    {CSR_SATP, &arch_snapshot_t::satp, "satp"},
    {CSR_SEPC, &arch_snapshot_t::sepc, "sepc"},
    {CSR_SCAUSE, &arch_snapshot_t::scause, "scause"},
    {CSR_STVAL, &arch_snapshot_t::stval, "stval"},
    {CSR_SSCRATCH, &arch_snapshot_t::sscratch, "sscratch"},
    {CSR_STVEC, &arch_snapshot_t::stvec, "stvec"},
    {CSR_MIE, &arch_snapshot_t::mie_, "mie"},
    {CSR_MIP, &arch_snapshot_t::mip, "mip"},
    {CSR_MEPC, &arch_snapshot_t::mepc, "mepc"},
    {CSR_SCOUNTEREN, &arch_snapshot_t::scounteren, "scounteren"},
    {CSR_MCOUNTEREN, &arch_snapshot_t::mcounteren, "mcounteren"},
    /* mstatush: RTL write path WARL-zeros it (SBE/MBE not implemented).
     * Restore via direct-host write below to be future-proof against RTL changes. */
    /* mstatus written LAST via dedicated slot -- see below. */
};
#define NR_CSR_RESTORE (sizeof(kCsrRestoreList) / sizeof(kCsrRestoreList[0]))

static inline void put_word(uint8_t *data, size_t slot, word_t v)
{
  uint8_t *p = data + slot * XLEN_BYTES;
  for (int b = 0; b < XLEN_BYTES; b++)
    p[b] = (uint8_t)((v >> (b * 8)) & 0xff);
}

word_t checkpoint_build_trampoline(uint8_t *mrom, const arch_snapshot_t *s)
{
  /* Compute total code size first so we can place data table right after it. */
  /*   2 setup
   *   2 * NR_CSR_RESTORE      (lw + csrw per CSR)
   *   1                       (sfence.vma after satp/CSR loop, before GPRs)
   *   29                      (load 29 GPRs: skip x0/x5/x6)
   *   2                       (lw + csrw mstatus)
   *   2                       (lw t1; lw t0)
   *   1                       (fence.i -- flush stale prefetch of trampoline)
   *   1                       (mret)
   */
  const int pmp_banks = 16 / XLEN_BYTES;
  const int n_pmp = 2 * (16 + pmp_banks);
  const int n_fp = 36; /* enable FS, 32 FLD, restore FCSR */
  const int n_vector = s->vector_vlenb ? 20 : 0;
  const int n_setup = 2;
  const int n_csr = 2 * (int)NR_CSR_RESTORE;
  const int n_sfence = 1;
  const int n_gpr = 29; /* x1..x31 minus x5(t0) and x6(t1) */
  const int n_mstatus = 2;
  const int n_final = 2;
  const int n_fencei = 1;
  const int n_mret = 1;
  const int n_total = n_setup + n_fp + n_vector + n_pmp + n_csr + n_sfence + n_gpr +
                      n_mstatus + n_final + n_fencei + n_mret;
  const int code_bytes = n_total * 4;
  const word_t mret_pc = MROM_BASE + (n_total - 1) * 4;
  const int data_off = (code_bytes + 7) & ~7;
  const int fcsr_off = (SLOT_OTHER_CSR0 + NR_CSR_RESTORE) * XLEN_BYTES;
  const int fpr_off = (fcsr_off + XLEN_BYTES + 7) & ~7;
  const int pmp_off = fpr_off + 32 * 8;
  const int vector_csr_off = pmp_off + (16 + pmp_banks) * XLEN_BYTES;
  const int vreg_off = vector_csr_off + (s->vector_vlenb ? 7 * XLEN_BYTES : 0);
  Assert(data_off < 2048 && vreg_off < 2048 && s->vector_vlenb * 8 < 2048 &&
             data_off + vreg_off + 32 * s->vector_vlenb <= 4096,
         "checkpoint: vector state exceeds the 4 KiB restore trampoline capacity");

  uint32_t *code = (uint32_t *)mrom;
  int i = 0;

  /* Setup: t0 = MROM_BASE + DATA_OFF (= base of data table). */
  code[i++] = ENC_AUIPC(X_T0, 0);
  code[i++] = ENC_ADDI(X_T0, X_T0, data_off);

  /* Restore through real instructions before enabling translation/interrupts.
   * Temporary FS=Dirty permits FLD even for a saved FS=Off context. The
   * final mstatus write below restores the saved FS state without data loss. */
  code[i++] = (6u << 12) | (X_T1 << 7) | 0x37u; /* lui t1,6: FS=Dirty */
  code[i++] = ENC_CSRRW_X0(CSR_MSTATUS, X_T1);
  for (int r = 0; r < 32; r++)
    code[i++] = ((uint32_t)(fpr_off + r * 8) << 20) | (X_T0 << 15) |
                (3u << 12) | ((uint32_t)r << 7) | 0x07u; /* fld */
  code[i++] = ENC_LXLEN(X_T1, X_T0, fcsr_off);
  code[i++] = ENC_CSRRW_X0(0x003, X_T1);

  if (s->vector_vlenb)
  {
    // Whole-register loads ignore vtype, so restore all data with vstart=0
    // before installing the saved configuration and restart position.
    code[i++] = ENC_ADDI(X_T1, 0, 0x600);
    code[i++] = (CSR_MSTATUS << 20) | (X_T1 << 15) | (2u << 12) | 0x73u;
    code[i++] = ENC_CSRRW_X0(0x008, 0);
    code[i++] = ENC_ADDI(X_T1, X_T0, vreg_off);
    for (unsigned group = 0; group < 4; group++)
    {
      if (group)
        code[i++] = ENC_ADDI(X_T1, X_T1, 8 * s->vector_vlenb);
      code[i++] = (7u << 29) | (1u << 25) | (8u << 20) | (X_T1 << 15) |
                  ((group * 8) << 7) | 0x07u; // vl8re8.v
    }
    code[i++] = ENC_LXLEN(X_T1, X_T0, vector_csr_off + 4 * XLEN_BYTES);
    code[i++] = ENC_LXLEN(7, X_T0, vector_csr_off + 5 * XLEN_BYTES);
    code[i++] = 0x80007057u | (7u << 20) | (X_T1 << 15); // vsetvl zero,t1,t2
    const unsigned restore_order[] = {2, 1, 0};
    for (unsigned index : restore_order)
    {
      code[i++] = ENC_LXLEN(X_T1, X_T0, vector_csr_off + index * XLEN_BYTES);
      code[i++] = ENC_CSRRW_X0(0x008 + index, X_T1);
    }
  }

  /* PMP CSR writes also update the distributed permission replicas.
   * Restore addresses before configurations, so lock bits cannot suppress
   * address writes. Host writes to CSR storage alone leave replicas reset. */
  for (int r = 0; r < 16; r++)
  {
    code[i++] = ENC_LXLEN(X_T1, X_T0, pmp_off + r * XLEN_BYTES);
    code[i++] = ENC_CSRRW_X0(0x3b0 + r, X_T1);
  }
  for (int bank = 0; bank < pmp_banks; bank++)
  {
    code[i++] = ENC_LXLEN(X_T1, X_T0, pmp_off + (16 + bank) * XLEN_BYTES);
    code[i++] = ENC_CSRRW_X0(0x3a0 + bank * (XLEN_BYTES / 4), X_T1);
  }

  /* CSR restore: lw t1, slot*XB(t0); csrw <csr>, t1. */
  for (size_t k = 0; k < NR_CSR_RESTORE; k++)
  {
    int slot = SLOT_OTHER_CSR0 + (int)k;
    code[i++] = ENC_LXLEN(X_T1, X_T0, slot * XLEN_BYTES);
    code[i++] = ENC_CSRRW_X0(kCsrRestoreList[k].csr_addr, X_T1);
  }

  /* sfence.vma after writing satp: flush TLB so post-mret S-mode fetches
   * use the restored page-table walk. (Per RISC-V Privileged spec, an
   * SFENCE.VMA is required after a satp write; rapt's ITLB/STLB/LTLB are
   * empty at reset but we still issue this for spec-compliance and to be
   * robust to any reset-time TLB initialization changes.) */
  code[i++] = SFENCE_VMA_INST;

  /* GPR restore: skip x0, x5(t0), x6(t1). Restore in reverse-arch-order
   * doesn't matter; pick natural ascending order. */
  for (int r = 1; r < 32; r++)
  {
    if (r == X_T0 || r == X_T1)
      continue;
    code[i++] = ENC_LXLEN(r, X_T0, SLOT_GPR(r) * XLEN_BYTES);
  }

  /* mstatus LAST (sets MPP for the upcoming mret). */
  code[i++] = ENC_LXLEN(X_T1, X_T0, SLOT_MSTATUS * XLEN_BYTES);
  code[i++] = ENC_CSRRW_X0(CSR_MSTATUS, X_T1);

  /* Final scratch restores. */
  code[i++] = ENC_LXLEN(X_T1, X_T0, SLOT_GPR(X_T1) * XLEN_BYTES);
  code[i++] = ENC_LXLEN(X_T0, X_T0, SLOT_GPR(X_T0) * XLEN_BYTES); /* base lost after this */

  /* fence.i: ensure any cached / prefetched fetch of the trampoline itself
   * (since we wrote MROM via host backdoor after reset deassertion) is
   * invalidated before the mret transfers control to S-mode kernel code. */
  code[i++] = FENCE_I_INST;

  /* mret -> ckpt_pc, priv = MPP. */
  code[i++] = MRET_INST;

  if (i != n_total)
  {
    Error("checkpoint: trampoline size mismatch (built %d, expected %d)", i, n_total);
  }

  /* Compose mstatus_for_mret:
   *   - MPP[12:11]  = saved priv
   *   - MPIE[7]     = saved MIE[3]   (so post-mret MIE = saved MIE)
   *   - MIE[3]      = 0              (mask M-mode interrupts during the
   *                                   1-2 cycle window between csrw mstatus
   *                                   and mret; otherwise a pending MIP bit
   *                                   would divert PC to mtvec instead of
   *                                   ckpt_pc. mret restores MIE<-MPIE so
   *                                   architectural MIE post-resume is
   *                                   still saved value.)
   *   - other bits  = saved mstatus
   * We deliberately preserve fields like SUM/MXR/MPRV/SPP/SPIE so post-mret
   * S-mode behavior matches the saved point.
   */
  word_t mstatus_for_mret = s->mstatus;
  mstatus_for_mret &= ~((word_t)0x3 << 11);
  mstatus_for_mret |= ((word_t)(s->priv & 0x3) << 11);
  word_t saved_mie_bit = (s->mstatus >> 3) & 0x1;
  mstatus_for_mret &= ~((word_t)1 << 7);
  mstatus_for_mret |= (saved_mie_bit << 7);
  mstatus_for_mret &= ~((word_t)1 << 3); /* clear MIE; restored via MPIE */

  /* Special-case: for the mepc CSR write inside the loop, we want mepc to end
   * up holding ckpt_pc (so that mret jumps there). We put ckpt_pc into the
   * mepc slot regardless of whatever was saved at snapshot time. */

  /* Write data table. */
  uint8_t *data = mrom + data_off;
  if (s->vector_vlenb)
  {
    for (unsigned index = 0; index < 7; index++)
      put_word(data, vector_csr_off / XLEN_BYTES + index, s->vector_csrs[index]);
    memcpy(data + vreg_off, s->vreg, 32 * s->vector_vlenb);
  }
  put_word(data, fcsr_off / XLEN_BYTES, s->fcsr);
  for (int r = 0; r < 32; r++)
    for (int b = 0; b < 8; b++)
      data[fpr_off + r * 8 + b] = (uint8_t)(s->fpr[r] >> (b * 8));
  for (int r = 0; r < 16; r++)
    put_word(data, pmp_off / XLEN_BYTES + r, s->pmpaddr[r]);
  for (int bank = 0; bank < pmp_banks; bank++)
  {
    word_t packed = 0;
    for (int b = 0; b < XLEN_BYTES; b++)
      packed |= word_t(s->pmpcfg[bank * XLEN_BYTES + b]) << (b * 8);
    put_word(data, pmp_off / XLEN_BYTES + 16 + bank, packed);
  }
  /* GPRs */
  for (int r = 0; r < 32; r++)
    put_word(data, SLOT_GPR(r), s->gpr[r]);
  /* mstatus */
  put_word(data, SLOT_MSTATUS, mstatus_for_mret);
  /* Other CSRs -- for mepc slot, override with ckpt_pc so mret targets it. */
  for (size_t k = 0; k < NR_CSR_RESTORE; k++)
  {
    word_t v = s->*(kCsrRestoreList[k].field);
    if (kCsrRestoreList[k].csr_addr == CSR_MEPC)
      v = s->pc; /* mret jumps here */
    put_word(data, SLOT_OTHER_CSR0 + (int)k, v);
  }

  Log("checkpoint: trampoline built (%d insns, data @+%d) -- mret -> pc=" FMT_WORD_NO_PREFIX
      ", priv=%d, mstatus_for_mret=" FMT_WORD_NO_PREFIX,
      n_total, data_off, s->pc, s->priv, mstatus_for_mret);
  return mret_pc;
}

void checkpoint_export_trampoline(const char *state_file, const char *output_file)
{
  arch_snapshot_t snapshot = {};
  snapshot.stimecmp = ~(word_t)0;
  snapshot.stimecmph = ~(word_t)0;
  Assert(checkpoint_read_state_txt(state_file, &snapshot) == 0,
         "checkpoint: cannot read export state %s", state_file);
  uint8_t image[4096] = {};
  checkpoint_build_trampoline(image, &snapshot);
  FILE *output = fopen(output_file, "wbx");
  if (!output)
    Error("checkpoint: cannot create export %s", output_file);
  if (fwrite(image, 1, sizeof(image), output) != sizeof(image) || fclose(output) != 0)
    Error("checkpoint: cannot write export %s", output_file);
}
