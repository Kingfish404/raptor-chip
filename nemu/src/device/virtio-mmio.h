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

#ifndef NEMU_VIRTIO_MMIO_H
#define NEMU_VIRTIO_MMIO_H

#include <memory/paddr.h>

#define VIRTIO_MMIO_MAGIC_VALUE 0x000u
#define VIRTIO_MMIO_VERSION 0x004u
#define VIRTIO_MMIO_DEVICE_ID 0x008u
#define VIRTIO_MMIO_VENDOR_ID 0x00cu
#define VIRTIO_MMIO_DEVICE_FEATURES 0x010u
#define VIRTIO_MMIO_DEVICE_FEATURES_SEL 0x014u
#define VIRTIO_MMIO_DRIVER_FEATURES 0x020u
#define VIRTIO_MMIO_DRIVER_FEATURES_SEL 0x024u
#define VIRTIO_MMIO_QUEUE_SEL 0x030u
#define VIRTIO_MMIO_QUEUE_NUM_MAX 0x034u
#define VIRTIO_MMIO_QUEUE_NUM 0x038u
#define VIRTIO_MMIO_QUEUE_READY 0x044u
#define VIRTIO_MMIO_QUEUE_NOTIFY 0x050u
#define VIRTIO_MMIO_INTERRUPT_STATUS 0x060u
#define VIRTIO_MMIO_INTERRUPT_ACK 0x064u
#define VIRTIO_MMIO_STATUS 0x070u
#define VIRTIO_MMIO_QUEUE_DESC_LOW 0x080u
#define VIRTIO_MMIO_QUEUE_DESC_HIGH 0x084u
#define VIRTIO_MMIO_DRIVER_DESC_LOW 0x090u
#define VIRTIO_MMIO_DRIVER_DESC_HIGH 0x094u
#define VIRTIO_MMIO_DEVICE_DESC_LOW 0x0a0u
#define VIRTIO_MMIO_DEVICE_DESC_HIGH 0x0a4u

#define VIRTIO_CONFIG_S_DRIVER_OK 4u
#define VIRTIO_F_VERSION_1 32u
#define VRING_DESC_F_NEXT 1u
#define VRING_DESC_F_WRITE 2u

typedef struct
{
  uint64_t addr;
  uint32_t len;
  uint16_t flags;
  uint16_t next;
} __attribute__((packed)) virtq_desc_t;

static inline uint64_t virtio_load(const uint8_t *mmio, uint32_t offset, int len)
{
  uint64_t value = 0;
  for (int i = 0; i < len; i++)
    value |= (uint64_t)mmio[offset + i] << (i * 8);
  return value;
}

static inline void virtio_store(uint8_t *mmio, uint32_t offset, int len, uint64_t value)
{
  for (int i = 0; i < len; i++)
    mmio[offset + i] = (uint8_t)(value >> (i * 8));
}

// Subword writes update only the addressed bytes of the selected register.
static inline void write_reg32(const uint8_t *mmio, uint32_t *reg, uint32_t offset, int len)
{
  uint32_t shift = (offset & 3u) * 8u;
  uint32_t mask = (len >= 4 ? UINT32_MAX : (1u << (len * 8)) - 1u) << shift;
  uint32_t value = (uint32_t)virtio_load(mmio, offset, len) << shift;
  *reg = (*reg & ~mask) | (value & mask);
}

static inline void write_reg64(const uint8_t *mmio, uint64_t *reg, uint32_t offset, int len,
                               bool high)
{
  uint32_t part = high ? (uint32_t)(*reg >> 32) : (uint32_t)*reg;
  write_reg32(mmio, &part, offset, len);
  *reg = high ? ((uint64_t)part << 32) | (uint32_t)*reg : (*reg & ~0xffffffffull) | part;
}

static inline bool guest_mem_read(uint64_t addr, void *buf, size_t len)
{
  return paddr_dma_read((paddr_t)addr, buf, len);
}

static inline bool guest_mem_write(uint64_t addr, const void *buf, size_t len)
{
  return paddr_dma_write((paddr_t)addr, buf, len);
}

// Split queues use a 16-bit index, even when guest addresses are 64 bits.
static inline bool virtq_pop_available(uint64_t driver_addr, uint32_t num,
                                       uint16_t *last_avail, uint16_t *head)
{
  uint16_t avail_idx;
  if (!guest_mem_read(driver_addr + 2, &avail_idx, sizeof(avail_idx)) || *last_avail == avail_idx)
    return false;

  uint64_t ring_addr = driver_addr + 4 + (uint64_t)(*last_avail % num) * 2;
  if (!guest_mem_read(ring_addr, head, sizeof(*head)))
    return false;
  (*last_avail)++;
  return *head < num;
}

// Publish the new index only after both fields of the used element reach guest memory.
static inline bool virtq_push_used(uint64_t device_addr, uint32_t num, uint16_t head, uint32_t len)
{
  uint16_t used_idx;
  if (!guest_mem_read(device_addr + 2, &used_idx, sizeof(used_idx)))
    return false;

  uint64_t elem_addr = device_addr + 4 + (uint64_t)(used_idx % num) * 8;
  uint32_t elem_id = head;
  if (!guest_mem_write(elem_addr, &elem_id, sizeof(elem_id)) ||
      !guest_mem_write(elem_addr + 4, &len, sizeof(len)))
    return false;
  used_idx++;
  return guest_mem_write(device_addr + 2, &used_idx, sizeof(used_idx));
}

#endif
