/***************************************************************************************
* Copyright (c) 2014-2022 Zihao Yu, Nanjing University
*
* NEMU is licensed under Mulan PSL v2.
* You can use this software according to the terms and conditions of the Mulan PSL v2.
* You may obtain a copy of Mulan PSL v2 at:
*          http://license.coscl.org.cn/MulanPSL2
*
* THIS SOFTWARE IS PROVIDED ON AN "AS IS" BASIS, WITHOUT WARRANTIES OF ANY KIND,
* EITHER EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO NON-INFRINGEMENT,
* MERCHANTABILITY OR FIT FOR A PARTICULAR PURPOSE.
*
* See the Mulan PSL v2 for more details.
***************************************************************************************/

#include <common.h>
#include <device/map.h>

void init_audio() {
  // AM exposes six 32-bit control registers and a separate sample buffer.
  const uint32_t size = 6 * sizeof(uint32_t);
  add_mmio_map("audio", CONFIG_AUDIO_CTL_MMIO, new_space(size), size, NULL);
  add_mmio_map("audio-sbuf", CONFIG_SB_ADDR, new_space(CONFIG_SB_SIZE), CONFIG_SB_SIZE, NULL);
}
