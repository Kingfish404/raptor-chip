#ifndef __NPC_DIFFTEST_H__
#define __NPC_DIFFTEST_H__

#include <common.h>

void difftest_skip_ref();

void difftest_skip_dut(int nr_ref, int nr_dut);

void difftest_raise_intr(uint64_t NO);
void difftest_apply_store_error();
void difftest_check_pending_vregs(vaddr_t pc);

bool difftest_is_enabled();

void difftest_checkpoint_resync();
void difftest_set_batch_size(uint32_t batch);
void difftest_flush_batch(vaddr_t pc);

void difftest_step(vaddr_t pc, uint32_t retire_count = 1, bool commit_trap = false);

void init_difftest(char *ref_so_file, long img_size, int port, uint64_t isa_extensions);

#endif /* __NPC_DIFFTEST_H__ */
