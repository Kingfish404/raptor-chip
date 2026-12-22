/* Architectural state serialization and parsing for checkpoints. */
#include "checkpoint_internal.h"
#include <difftest-hypervisor.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern NPCState npc;

static int parse_word(const char *s, word_t *out)
{
  unsigned long long v = 0;
  if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X'))
    s += 2;
  if (sscanf(s, "%llx", &v) != 1)
    return -1;
  *out = (word_t)v;
  return 0;
}

void checkpoint_write_state_txt(const char *path, const ckpt_state_meta_t *meta)
{
  FILE *fp = fopen(path, "w");
  if (!fp)
  {
    Error("checkpoint: cannot open %s for write: %s", path, strerror(errno));
    return;
  }
  fprintf(fp, "# raptor-chip sim checkpoint (architectural state)\n");
  fprintf(fp, "# format: key=hex_value (one per line). gprN: arch GPR x_N\n");
#ifdef CONFIG_ISA64
  fprintf(fp, "xlen=64\n");
#else
  fprintf(fp, "xlen=32\n");
#endif
  fprintf(fp, "cycle=%llu\n", (unsigned long long)meta->total_cycle);
  fprintf(fp, "instr=%llu\n", (unsigned long long)meta->total_instr);
  fprintf(fp, "sim_cycle=%llu\n", (unsigned long long)meta->sim_cycle);
  fprintf(fp, "sim_instr=%llu\n", (unsigned long long)meta->sim_instr);
  fprintf(fp, "run_cycle_delta=%llu\n", (unsigned long long)meta->run_cycle_delta);
  fprintf(fp, "run_instr_delta=%llu\n", (unsigned long long)meta->run_instr_delta);
  if (meta->has_parent)
  {
    fprintf(fp, "parent_cycle=%llu\n", (unsigned long long)meta->parent_cycle);
    fprintf(fp, "parent_instr=%llu\n", (unsigned long long)meta->parent_instr);
    fprintf(fp, "parent_checkpoint=%s\n", meta->parent_checkpoint);
  }
  if (meta->save_trigger_desc != NULL && meta->save_trigger_desc[0] != '\0')
    fprintf(fp, "save_trigger=%s\n", meta->save_trigger_desc);
  fprintf(fp, "pc=" FMT_WORD "\n", *npc.pc);
  fprintf(fp, "rpc=" FMT_WORD "\n", *npc.rpc);
  fprintf(fp, "priv=%d\n", (int)*npc.priv);
  for (int i = 0; i < GPR_SIZE; i++)
    fprintf(fp, "gpr%d=" FMT_WORD "\n", i, npc.gpr[i]);
  /* CSRs */
  for (int i = 0; i < 32; i++)
    fprintf(fp, "fpr%d=0x%016llx\n", i, (unsigned long long)npc.fpr[i]);
  fprintf(fp, "csr_fcsr=0x%02x\n", (unsigned int)*npc.fcsr);
  if (npc.vreg != nullptr)
  {
    fprintf(fp, "vector_vlenb=0x%x\n", npc.vector_vlenb);
    for (unsigned index = 0; index < 7; index++)
      fprintf(fp, "vector_csr%u=" FMT_WORD "\n", index, npc.vector_csrs[index]);
    for (unsigned index = 0; index < 32 * npc.vector_vlenb; index++)
      fprintf(fp, "vector_byte%u=0x%02x\n", index, npc.vreg[index]);
  }
  fprintf(fp, "csr_sstatus=" FMT_WORD "\n", *npc.sstatus);
  fprintf(fp, "csr_sie=" FMT_WORD "\n", *npc.sie____);
  fprintf(fp, "csr_stvec=" FMT_WORD "\n", *npc.stvec__);
  fprintf(fp, "csr_sscratch=" FMT_WORD "\n", *npc.sscratch);
  fprintf(fp, "csr_sepc=" FMT_WORD "\n", *npc.sepc___);
  fprintf(fp, "csr_scause=" FMT_WORD "\n", *npc.scause_);
  fprintf(fp, "csr_stval=" FMT_WORD "\n", *npc.stval__);
  fprintf(fp, "csr_sip=" FMT_WORD "\n", *npc.sip____);
  fprintf(fp, "csr_satp=" FMT_WORD "\n", *npc.satp___);
  fprintf(fp, "csr_mstatus=" FMT_WORD "\n", *npc.mstatus);
  fprintf(fp, "csr_menvcfg=" FMT_WORD "\n", *npc.menvcfg);
  if (npc.senvcfg != NULL)
    fprintf(fp, "csr_senvcfg=" FMT_WORD "\n", *npc.senvcfg);
  fprintf(fp, "csr_stimecmp=" FMT_WORD "\n", (word_t)*npc.stimecmp);
#ifdef CONFIG_ISA64
  for (unsigned i = 0; i < 4; i++)
  {
    word_t v = npc.hypervisor_csrs != NULL
                   ? (word_t)npc.hypervisor_csrs[NEMU_DIFF_HCSR_MSTATEEN0 + i]
                   : (word_t)0;
    fprintf(fp, "csr_mstateen%u=" FMT_WORD "\n", i, v);
  }
  for (unsigned i = 0; i < 4; i++)
    fprintf(fp, "csr_sstateen%u=" FMT_WORD "\n", i, (word_t)0);
  fprintf(fp, "csr_henvcfg=" FMT_WORD "\n",
          npc.hypervisor_csrs != NULL
              ? (word_t)npc.hypervisor_csrs[NEMU_DIFF_HCSR_HENVCFG]
              : (word_t)0);
  for (unsigned i = 0; i < 4; i++)
  {
    word_t v = npc.hypervisor_csrs != NULL
                   ? (word_t)npc.hypervisor_csrs[NEMU_DIFF_HCSR_HSTATEEN0 + i]
                   : (word_t)0;
    fprintf(fp, "csr_hstateen%u=" FMT_WORD "\n", i, v);
  }
#else
  fprintf(fp, "csr_menvcfgh=" FMT_WORD "\n", *npc.menvcfgh);
  fprintf(fp, "csr_stimecmph=" FMT_WORD "\n", (word_t)(*npc.stimecmp >> 32));
  {
    const uint8_t se0 = npc.mstateen_se0 != NULL ? *npc.mstateen_se0 : 0u;
    const uint8_t envcfg =
        npc.mstateen0_envcfg != NULL ? *npc.mstateen0_envcfg : 0u;
    for (unsigned i = 0; i < 4; i++)
    {
      fprintf(fp, "csr_mstateen%u=" FMT_WORD "\n", i, (word_t)0);
#ifdef RAPT_DUT_SMSTATEEN
      word_t vh = (((word_t)((se0 >> i) & 1u)) << 31) |
                  (i == 0 ? (((word_t)(envcfg & 1u)) << 30) : (word_t)0);
#else
      word_t vh = 0;
#endif
      fprintf(fp, "csr_mstateen%uh=" FMT_WORD "\n", i, vh);
    }
    for (unsigned i = 0; i < 4; i++)
      fprintf(fp, "csr_sstateen%u=" FMT_WORD "\n", i, (word_t)0);
  }
#endif
  if (npc.mcountinhibit != NULL)
    fprintf(fp, "csr_mcountinhibit=" FMT_WORD "\n",
            (word_t)(*npc.mcountinhibit & 0xfu));
  fprintf(fp, "csr_medeleg=" FMT_WORD "\n", *npc.medeleg);
  fprintf(fp, "csr_mideleg=" FMT_WORD "\n", *npc.mideleg);
  fprintf(fp, "csr_mie=" FMT_WORD "\n", *npc.mie____);
  fprintf(fp, "csr_mtvec=" FMT_WORD "\n", *npc.mtvec__);
  fprintf(fp, "csr_mscratch=" FMT_WORD "\n", *npc.mscratch);
  fprintf(fp, "csr_mepc=" FMT_WORD "\n", *npc.mepc___);
  fprintf(fp, "csr_mcause=" FMT_WORD "\n", *npc.mcause_);
  fprintf(fp, "csr_mtval=" FMT_WORD "\n", *npc.mtval__);
  fprintf(fp, "csr_mip=" FMT_WORD "\n", *npc.mip____);
  fprintf(fp, "csr_mberr_status=" FMT_WORD "\n",
          (word_t)((*npc.bus_error_pending & 1u) |
                   ((*npc.bus_error_overflow & 1u) << 1) |
                   ((word_t)*npc.bus_error_strb << 8)));
  fprintf(fp, "csr_mberr_addr=" FMT_WORD "\n", *npc.bus_error_addr);

  /* Counter-enable + RV32 upper-half + counters (see audit 2026-04-30). */
  if (npc.scounte != NULL)
    fprintf(fp, "csr_scounteren=" FMT_WORD "\n", *npc.scounte);
  if (npc.mcounte != NULL)
    fprintf(fp, "csr_mcounteren=" FMT_WORD "\n", *npc.mcounte);
  if (npc.mstatush != NULL)
    fprintf(fp, "csr_mstatush=" FMT_WORD "\n", *npc.mstatush);
  if (npc.mcycle_ != NULL)
    fprintf(fp, "csr_mcycle=" FMT_WORD "\n", *npc.mcycle_);
  if (npc.mcycleh != NULL)
    fprintf(fp, "csr_mcycleh=" FMT_WORD "\n", *npc.mcycleh);
  if (npc.minstret != NULL)
    fprintf(fp, "csr_minstret=" FMT_WORD "\n", *npc.minstret);
  if (npc.minstreth != NULL)
    fprintf(fp, "csr_minstreth=" FMT_WORD "\n", *npc.minstreth);

  /* PMP state */
  cpu_read_pmpaddr_snapshot();
  if (npc.pmpcfg != NULL && npc.pmpaddr != NULL)
  {
    for (int i = 0; i < NPC_PMP_NUM; i++)
    {
      fprintf(fp, "pmpcfg%d=0x%02x\n", i, (unsigned int)(npc.pmpcfg[i] & 0xffu));
      fprintf(fp, "pmpaddr%d=" FMT_WORD "\n", i, npc.pmpaddr[i]);
    }
  }

  /* CLINT device state (not part of RAM image, must be persisted explicitly). */
  {
    uint64_t mtime = (npc.clint_mtime != NULL) ? *npc.clint_mtime : 0;
    uint64_t mtimecmp = (npc.clint_mtimecmp != NULL) ? *npc.clint_mtimecmp : ~0ull;
    uint8_t msip = (npc.clint_msip != NULL) ? *npc.clint_msip : 0;
    /* Retain these legacy metadata keys for readers of version-1 snapshots.
     * They are views of mtime, never independent writable counter state. */
    fprintf(fp, "csr_time=" FMT_WORD "\n", (word_t)mtime);
    fprintf(fp, "csr_timeh=" FMT_WORD "\n", (word_t)(mtime >> 32));
    fprintf(fp, "clint_mtime=0x%016llx\n", (unsigned long long)mtime);
    fprintf(fp, "clint_mtimecmp=0x%016llx\n", (unsigned long long)mtimecmp);
    fprintf(fp, "clint_msip=0x%02x\n", (unsigned int)(msip & 0x1u));
  }

  /* PLIC device state. gateway_busy records requests that have passed through
   * a source gateway and are pending or waiting for completion. ext_irq is an
   * observation-only copy of the external input. */
  if (npc.plic_priority != NULL && npc.plic_pending != NULL &&
      npc.plic_gateway_busy != NULL &&
      npc.plic_enable != NULL && npc.plic_threshold != NULL &&
      npc.plic_ext_irq != NULL)
  {
    fprintf(fp, "plic_pending=0x%08x\n", (unsigned int)(*npc.plic_pending));
    fprintf(fp, "plic_gateway_busy=0x%08x\n",
            (unsigned int)(*npc.plic_gateway_busy));
    fprintf(fp, "plic_ext_irq=0x%08x\n", (unsigned int)(*npc.plic_ext_irq));
    for (int i = 0; i <= NPC_PLIC_NDEV; i++)
      fprintf(fp, "plic_priority%d=0x%02x\n", i,
              (unsigned int)(npc.plic_priority[i] & 0x7u));
    for (int c = 0; c < NPC_PLIC_NCTX; c++)
    {
      fprintf(fp, "plic_enable%d=0x%08x\n", c, (unsigned int)npc.plic_enable[c]);
      fprintf(fp, "plic_threshold%d=0x%02x\n", c,
              (unsigned int)(npc.plic_threshold[c] & 0x7u));
    }
  }
  fclose(fp);
}

int checkpoint_read_state_txt(const char *path, arch_snapshot_t *s)
{
  FILE *fp = fopen(path, "r");
  if (!fp)
  {
    Error("checkpoint: cannot open %s: %s", path, strerror(errno));
    return -1;
  }
  uint32_t fp_seen = 0;
  bool fcsr_seen = false;
  bool vector_size_seen = false;
  unsigned vector_csr_seen = 0;
  unsigned vector_bytes_seen = 0;
  uint8_t vector_byte_seen[sizeof(s->vreg)] = {};
  char line[256];
  while (fgets(line, sizeof(line), fp))
  {
    if (line[0] == '#' || line[0] == '\n' || line[0] == '\0')
      continue;
    char key[64], val[128];
    if (sscanf(line, "%63[^=]=%127s", key, val) != 2)
      continue;
    word_t w = 0;
    if (strncmp(key, "vector_", 7) == 0)
    {
      unsigned index;
      char trailing;
      bool valid = parse_word(val, &w) == 0;
      if (strcmp(key, "vector_vlenb") == 0)
      {
        valid = valid && !vector_size_seen && w == RAPT_VECTOR_VLEN / 8;
        s->vector_vlenb = unsigned(w);
        vector_size_seen = true;
      }
      else if (sscanf(key, "vector_csr%u%c", &index, &trailing) == 1)
      {
        valid = valid && index < 7 && !(vector_csr_seen & (1u << index));
        if (valid)
        {
          s->vector_csrs[index] = w;
          vector_csr_seen |= 1u << index;
        }
      }
      else if (sscanf(key, "vector_byte%u%c", &index, &trailing) == 1)
      {
        valid = valid && index < sizeof(s->vreg) && w <= 255;
        if (valid)
        {
          valid = !vector_byte_seen[index];
          vector_byte_seen[index] = 1;
          s->vreg[index] = uint8_t(w);
          vector_bytes_seen++;
        }
      }
      else
        valid = false;
      if (!valid)
      {
        fclose(fp);
        Error("checkpoint: invalid, duplicate or incompatible vector field %s", key);
        return -1;
      }
      continue;
    }
    if (strncmp(key, "uart_", 5) == 0)
    {
      static const char *names[] = {"uart_ier", "uart_lcr", "uart_mcr", "uart_scr",
                                    "uart_dll", "uart_dlm", "uart_fcr", "uart_tx_pending"};
      bool found = false;
      for (unsigned i = 0; i < 8; i++)
      {
        if (strcmp(key, names[i]) != 0)
          continue;
        unsigned long long value;
        char trailing;
        if (sscanf(val, "%llx%c", &value, &trailing) != 1 || value > 255 ||
            (s->uart_seen & (1u << i)))
        {
          fclose(fp);
          Error("checkpoint: invalid or duplicate quiet UART field %s", key);
          return -1;
        }
        s->uart.values[i] = uint32_t(value);
        s->uart_seen |= 1u << i;
        found = true;
      }
      if (!found)
      {
        fclose(fp);
        Error("checkpoint: unknown UART field %s", key);
        return -1;
      }
      continue;
    }
    if (strncmp(key, "fpr", 3) == 0 || strcmp(key, "csr_fcsr") == 0)
    {
      unsigned long long v;
      char trailing;
      int idx = -1;
      bool is_fcsr = strcmp(key, "csr_fcsr") == 0;
      if (sscanf(val, "%llx%c", &v, &trailing) != 1 ||
          (is_fcsr ? (v > 0xff || fcsr_seen)
                   : (sscanf(key, "fpr%d%c", &idx, &trailing) != 1 || idx < 0 || idx >= 32 ||
                      (fp_seen & (uint32_t(1) << idx)))))
      {
        fclose(fp);
        Error("checkpoint: invalid or duplicate floating-point field %s", key);
        return -1;
      }
      if (is_fcsr)
      {
        s->fcsr = (uint32_t)v;
        fcsr_seen = true;
      }
      else
      {
        s->fpr[idx] = (uint64_t)v;
        fp_seen |= uint32_t(1) << idx;
      }
      continue;
    }
    if (strncmp(key, "gpr", 3) == 0)
    {
      int idx = atoi(key + 3);
      if (idx >= 0 && idx < GPR_SIZE && parse_word(val, &w) == 0)
        s->gpr[idx] = w;
      continue;
    }
    if (strncmp(key, "pmpcfg", 6) == 0)
    {
      int idx = atoi(key + 6);
      unsigned int v = 0;
      if (idx >= 0 && idx < NPC_PMP_NUM && sscanf(val, "%x", &v) == 1)
        s->pmpcfg[idx] = (uint8_t)(v & 0xffu);
      continue;
    }
    if (strncmp(key, "pmpaddr", 7) == 0)
    {
      int idx = atoi(key + 7);
      if (idx >= 0 && idx < NPC_PMP_NUM && parse_word(val, &w) == 0)
        s->pmpaddr[idx] = w;
      continue;
    }
    if (strncmp(key, "plic_priority", 13) == 0)
    {
      int idx = atoi(key + 13);
      unsigned int v = 0;
      if (idx >= 0 && idx <= NPC_PLIC_NDEV && sscanf(val, "%x", &v) == 1)
        s->plic_priority[idx] = (uint8_t)(v & 0x7u);
      continue;
    }
    if (strncmp(key, "plic_enable", 11) == 0)
    {
      int idx = atoi(key + 11);
      unsigned int v = 0;
      if (idx >= 0 && idx < NPC_PLIC_NCTX && sscanf(val, "%x", &v) == 1)
        s->plic_enable[idx] = (uint32_t)v;
      continue;
    }
    if (strncmp(key, "plic_threshold", 14) == 0)
    {
      int idx = atoi(key + 14);
      unsigned int v = 0;
      if (idx >= 0 && idx < NPC_PLIC_NCTX && sscanf(val, "%x", &v) == 1)
        s->plic_threshold[idx] = (uint8_t)(v & 0x7u);
      continue;
    }
    if (strcmp(key, "pc") == 0)
      parse_word(val, &s->pc);
    else if (strcmp(key, "rpc") == 0)
      parse_word(val, &s->rpc);
    else if (strcmp(key, "priv") == 0)
      s->priv = atoi(val);
    else if (strcmp(key, "cycle") == 0)
      s->cycle = strtoull(val, NULL, 10);
    else if (strcmp(key, "instr") == 0)
      s->instr = strtoull(val, NULL, 10);
    else if (strcmp(key, "csr_sstatus") == 0)
      parse_word(val, &s->sstatus);
    else if (strcmp(key, "csr_sie") == 0)
      parse_word(val, &s->sie_);
    else if (strcmp(key, "csr_stvec") == 0)
      parse_word(val, &s->stvec);
    else if (strcmp(key, "csr_sscratch") == 0)
      parse_word(val, &s->sscratch);
    else if (strcmp(key, "csr_sepc") == 0)
      parse_word(val, &s->sepc);
    else if (strcmp(key, "csr_scause") == 0)
      parse_word(val, &s->scause);
    else if (strcmp(key, "csr_stval") == 0)
      parse_word(val, &s->stval);
    else if (strcmp(key, "csr_sip") == 0)
      parse_word(val, &s->sip);
    else if (strcmp(key, "csr_satp") == 0)
      parse_word(val, &s->satp);
    else if (strcmp(key, "csr_mstatus") == 0)
      parse_word(val, &s->mstatus);
    else if (strcmp(key, "csr_medeleg") == 0)
      parse_word(val, &s->medeleg);
    else if (strcmp(key, "csr_mideleg") == 0)
      parse_word(val, &s->mideleg);
    else if (strcmp(key, "csr_mie") == 0)
      parse_word(val, &s->mie_);
    else if (strcmp(key, "csr_mtvec") == 0)
      parse_word(val, &s->mtvec);
    else if (strcmp(key, "csr_mscratch") == 0)
      parse_word(val, &s->mscratch);
    else if (strcmp(key, "csr_mepc") == 0)
      parse_word(val, &s->mepc);
    else if (strcmp(key, "csr_mcause") == 0)
      parse_word(val, &s->mcause);
    else if (strcmp(key, "csr_mtval") == 0)
      parse_word(val, &s->mtval);
    else if (strcmp(key, "csr_mberr_status") == 0)
      parse_word(val, &s->mberr_status);
    else if (strcmp(key, "csr_mberr_addr") == 0)
      parse_word(val, &s->mberr_addr);
    else if (strcmp(key, "csr_mip") == 0)
      parse_word(val, &s->mip);
    else if (strcmp(key, "csr_scounteren") == 0)
      parse_word(val, &s->scounteren);
    else if (strcmp(key, "csr_mcounteren") == 0)
      parse_word(val, &s->mcounteren);
    else if (strcmp(key, "csr_mstatush") == 0)
      parse_word(val, &s->mstatush);
    else if (strcmp(key, "csr_mcycle") == 0)
      parse_word(val, &s->mcycle);
    else if (strcmp(key, "csr_mcycleh") == 0)
      parse_word(val, &s->mcycleh);
    else if (strcmp(key, "csr_minstret") == 0)
      parse_word(val, &s->minstret);
    else if (strcmp(key, "csr_minstreth") == 0)
      parse_word(val, &s->minstreth);
    else if (strcmp(key, "csr_time") == 0 || strcmp(key, "csr_timeh") == 0)
    {
      /* Legacy redundant fields may disagree in older snapshots. CLINT mtime
       * is authoritative; never restore a second architectural time source. */
    }
    else if (strcmp(key, "csr_menvcfg") == 0)
      parse_word(val, &s->menvcfg);
    else if (strcmp(key, "csr_menvcfgh") == 0)
      parse_word(val, &s->menvcfgh);
    else if (strcmp(key, "csr_senvcfg") == 0)
    {
      if (parse_word(val, &s->senvcfg) == 0)
        s->has_senvcfg = true;
    }
    else if (strcmp(key, "csr_mstateen0") == 0)
    {
      if (parse_word(val, &s->mstateen0) == 0)
        s->has_mstateen0 = true;
    }
    else if (strcmp(key, "csr_mstateen1") == 0)
      parse_word(val, &s->mstateen1);
    else if (strcmp(key, "csr_mstateen2") == 0)
      parse_word(val, &s->mstateen2);
    else if (strcmp(key, "csr_mstateen3") == 0)
      parse_word(val, &s->mstateen3);
    else if (strcmp(key, "csr_mstateen0h") == 0)
    {
      if (parse_word(val, &s->mstateen0h) == 0)
        s->has_mstateen0h = true;
    }
    else if (strcmp(key, "csr_mstateen1h") == 0)
      parse_word(val, &s->mstateen1h);
    else if (strcmp(key, "csr_mstateen2h") == 0)
      parse_word(val, &s->mstateen2h);
    else if (strcmp(key, "csr_mstateen3h") == 0)
      parse_word(val, &s->mstateen3h);
    else if (strcmp(key, "csr_sstateen0") == 0)
      parse_word(val, &s->sstateen0);
    else if (strcmp(key, "csr_sstateen1") == 0)
      parse_word(val, &s->sstateen1);
    else if (strcmp(key, "csr_sstateen2") == 0)
      parse_word(val, &s->sstateen2);
    else if (strcmp(key, "csr_sstateen3") == 0)
      parse_word(val, &s->sstateen3);
    else if (strcmp(key, "csr_henvcfg") == 0)
      parse_word(val, &s->henvcfg);
    else if (strcmp(key, "csr_hstateen0") == 0)
      parse_word(val, &s->hstateen0);
    else if (strcmp(key, "csr_hstateen1") == 0)
      parse_word(val, &s->hstateen1);
    else if (strcmp(key, "csr_hstateen2") == 0)
      parse_word(val, &s->hstateen2);
    else if (strcmp(key, "csr_hstateen3") == 0)
      parse_word(val, &s->hstateen3);
    else if (strcmp(key, "csr_mcountinhibit") == 0)
      parse_word(val, &s->mcountinhibit);
    else if (strcmp(key, "csr_stimecmp") == 0)
      parse_word(val, &s->stimecmp);
    else if (strcmp(key, "csr_stimecmph") == 0)
      parse_word(val, &s->stimecmph);
    else if (strcmp(key, "clint_mtime") == 0)
    {
      unsigned long long v = 0;
      if (sscanf(val, "%llx", &v) == 1)
        s->clint_mtime = (uint64_t)v;
    }
    else if (strcmp(key, "clint_mtimecmp") == 0)
    {
      unsigned long long v = 0;
      if (sscanf(val, "%llx", &v) == 1)
        s->clint_mtimecmp = (uint64_t)v;
    }
    else if (strcmp(key, "clint_msip") == 0)
    {
      unsigned int v = 0;
      if (sscanf(val, "%x", &v) == 1)
        s->clint_msip = (uint8_t)(v & 0x1u);
    }
    else if (strcmp(key, "plic_pending") == 0)
    {
      unsigned int v = 0;
      if (sscanf(val, "%x", &v) == 1)
        s->plic_pending = (uint32_t)v;
    }
    else if (strcmp(key, "plic_gateway_busy") == 0)
    {
      unsigned int v = 0;
      if (sscanf(val, "%x", &v) == 1)
        s->plic_gateway_busy = (uint32_t)v;
    }
    else if (strcmp(key, "plic_ext_irq") == 0)
    {
      unsigned int v = 0;
      if (sscanf(val, "%x", &v) == 1)
        s->plic_ext_irq = (uint32_t)v;
    }
  }
  fclose(fp);
  if (s->uart_seen && (s->uart_seen != 0xff || (s->uart.values[1] & 0x80) ||
                       s->uart.values[7] > 1))
  {
    Error("checkpoint: incomplete or non-quiescent UART state");
    return -1;
  }
  if (fp_seen != UINT32_MAX || !fcsr_seen)
  {
    Error("checkpoint: missing FPR/FCSR state; regenerate this legacy or incomplete snapshot");
    return -1;
  }
  if (vector_size_seen)
  {
    bool valid = vector_csr_seen == 0x7f && s->vector_csrs[6] == s->vector_vlenb
        && s->vector_csrs[0] < s->vector_vlenb * 8 && s->vector_csrs[1] < 2
        && s->vector_csrs[2] < 4
        && s->vector_csrs[3] == (s->vector_csrs[1] | (s->vector_csrs[2] << 1));
    for (unsigned index = 0; index < sizeof(s->vreg); index++)
      valid &= vector_byte_seen[index] != 0;
    if (!valid)
    {
      Error("checkpoint: incomplete or inconsistent vector state");
      return -1;
    }
  }
  else if (vector_csr_seen || vector_bytes_seen || ((s->mstatus >> 9) & 3))
  {
    Error("checkpoint: active vector context has no register/CSR snapshot");
    return -1;
  }
  return 0;
}
