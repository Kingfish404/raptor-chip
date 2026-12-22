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

#include <device/map.h>
#include <cpu/cpu.h>
#include <cpu/multidiff.h>
#include <cpu/diffjournal.h>
#include "virtio-mmio.h"

#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>

#define VIRTIO_RNG_BASE CONFIG_RNG_MMIO
#define VIRTIO_RNG_SIZE 0x1000u
#define VIRTIO_RNG_IRQ CONFIG_RNG_PLIC_IRQ

#define VIRTIO_RNG_DEVICE_ID 4u
#define VIRTIO_RNG_QUEUE_NUM_MAX 8u
#define HOST_RANDOM_CHUNK_SIZE 256u

static uint8_t *virtio_rng_base;
static int host_random_fd = -1;

static struct
{
  uint32_t device_features_sel;
  uint32_t driver_features_sel;
  uint32_t driver_features[2];
  uint32_t queue_sel;
  uint32_t queue_num;
  uint32_t queue_ready;
  uint32_t status;
  uint32_t interrupt_status;
  uint64_t desc_addr;
  uint64_t driver_addr;
  uint64_t device_addr;
  uint16_t last_avail_idx;
} rng;

void plic_raise_rng_irq(int irq);

static bool host_random_read(void *buf, size_t len)
{
  uint8_t *dst = buf;
  while (len > 0)
  {
    ssize_t n = read(host_random_fd, dst, len);
    if (n > 0)
    {
      dst += n;
      len -= (size_t)n;
      continue;
    }
    if (n < 0 && errno == EINTR)
      continue;
    return false;
  }
  return true;
}

static bool host_random_fill(void *buf, size_t len)
{
  bool success = host_random_read(buf, len);
  if (multidiff_rng_active() && nemu_journal_rng_input &&
      !nemu_journal_rng_input(buf, len, success)) return false;
  return success;
}

static void reset_regs(void)
{
  memset(&rng, 0, sizeof(rng));
}

bool nemu_rng_reset_state(void)
{
  const uint8_t zero[sizeof(rng)] = {0};
  return !memcmp(&rng, zero, sizeof(rng));
}

static bool queue_is_ready(void)
{
  return rng.queue_sel == 0 && rng.queue_ready && rng.queue_num &&
         rng.desc_addr && rng.driver_addr && rng.device_addr &&
         (rng.status & VIRTIO_CONFIG_S_DRIVER_OK);
}

static bool read_desc(uint16_t idx, virtq_desc_t *desc)
{
  if (idx >= rng.queue_num || idx >= VIRTIO_RNG_QUEUE_NUM_MAX)
    return false;
  return guest_mem_read(rng.desc_addr + (uint64_t)idx * sizeof(*desc),
                        desc, sizeof(*desc));
}

static bool queue_pop(uint16_t *head)
{
  if (!queue_is_ready())
    return false;

  return virtq_pop_available(rng.driver_addr, rng.queue_num, &rng.last_avail_idx, head);
}

static bool queue_push(uint16_t head, uint32_t len)
{
  if (!virtq_push_used(rng.device_addr, rng.queue_num, head, len))
    return false;

  rng.interrupt_status |= 1u;
  plic_raise_rng_irq(VIRTIO_RNG_IRQ);
  return true;
}

static uint32_t fill_desc_chain(uint16_t head)
{
  uint8_t random_bytes[HOST_RANDOM_CHUNK_SIZE];
  uint32_t written = 0;
  uint16_t idx = head;

  for (uint32_t count = 0; count < rng.queue_num; count++)
  {
    virtq_desc_t desc;
    if (!read_desc(idx, &desc) || !(desc.flags & VRING_DESC_F_WRITE))
      break;

    uint32_t remaining = desc.len;
    uint64_t addr = desc.addr;
    while (remaining > 0)
    {
      size_t chunk = remaining < sizeof(random_bytes)
                         ? remaining
                         : sizeof(random_bytes);
      if (!host_random_fill(random_bytes, chunk) ||
          !guest_mem_write(addr, random_bytes, chunk))
        return written;
      addr += chunk;
      remaining -= (uint32_t)chunk;
      written += (uint32_t)chunk;
    }

    if (!(desc.flags & VRING_DESC_F_NEXT))
      break;
    idx = desc.next;
  }
  return written;
}

static void service_queue(void)
{
  uint16_t head;
  while (queue_pop(&head))
    if (!queue_push(head, fill_desc_chain(head)))
      break;
}

static uint32_t read_reg32(uint32_t base)
{
  switch (base)
  {
  case VIRTIO_MMIO_MAGIC_VALUE: return 0x74726976u;
  case VIRTIO_MMIO_VERSION: return 2u;
  case VIRTIO_MMIO_DEVICE_ID: return VIRTIO_RNG_DEVICE_ID;
  case VIRTIO_MMIO_VENDOR_ID: return 0x554d4551u;
  case VIRTIO_MMIO_DEVICE_FEATURES:
    return rng.device_features_sel == 1
               ? 1u << (VIRTIO_F_VERSION_1 - 32u)
               : 0u;
  case VIRTIO_MMIO_QUEUE_NUM_MAX:
    return rng.queue_sel == 0 ? VIRTIO_RNG_QUEUE_NUM_MAX : 0u;
  case VIRTIO_MMIO_QUEUE_READY: return rng.queue_ready;
  case VIRTIO_MMIO_INTERRUPT_STATUS: return rng.interrupt_status;
  case VIRTIO_MMIO_STATUS: return rng.status;
  default: return 0;
  }
}

static void virtio_rng_io_handler(uint32_t offset, int len, bool is_write)
{
  uint32_t base = offset & ~0x3u;
  if (is_write)
  {
    switch (base)
    {
    case VIRTIO_MMIO_DEVICE_FEATURES_SEL:
      write_reg32(virtio_rng_base, &rng.device_features_sel, offset, len);
      break;
    case VIRTIO_MMIO_DRIVER_FEATURES:
      write_reg32(virtio_rng_base, &rng.driver_features[rng.driver_features_sel & 1u], offset, len);
      break;
    case VIRTIO_MMIO_DRIVER_FEATURES_SEL:
      write_reg32(virtio_rng_base, &rng.driver_features_sel, offset, len);
      break;
    case VIRTIO_MMIO_QUEUE_SEL:
      write_reg32(virtio_rng_base, &rng.queue_sel, offset, len);
      break;
    case VIRTIO_MMIO_QUEUE_NUM:
      write_reg32(virtio_rng_base, &rng.queue_num, offset, len);
      if (rng.queue_num > VIRTIO_RNG_QUEUE_NUM_MAX)
        rng.queue_num = VIRTIO_RNG_QUEUE_NUM_MAX;
      break;
    case VIRTIO_MMIO_QUEUE_READY:
      write_reg32(virtio_rng_base, &rng.queue_ready, offset, len);
      rng.queue_ready &= 1u;
      break;
    case VIRTIO_MMIO_QUEUE_NOTIFY:
      if ((uint32_t)virtio_load(virtio_rng_base, offset, len) == 0)
        service_queue();
      break;
    case VIRTIO_MMIO_INTERRUPT_ACK:
      rng.interrupt_status &= ~(uint32_t)virtio_load(virtio_rng_base, offset, len);
      break;
    case VIRTIO_MMIO_STATUS:
      write_reg32(virtio_rng_base, &rng.status, offset, len);
      if (rng.status == 0)
        reset_regs();
      break;
    case VIRTIO_MMIO_QUEUE_DESC_LOW:
      write_reg64(virtio_rng_base, &rng.desc_addr, offset, len, false);
      break;
    case VIRTIO_MMIO_QUEUE_DESC_HIGH:
      write_reg64(virtio_rng_base, &rng.desc_addr, offset, len, true);
      break;
    case VIRTIO_MMIO_DRIVER_DESC_LOW:
      write_reg64(virtio_rng_base, &rng.driver_addr, offset, len, false);
      break;
    case VIRTIO_MMIO_DRIVER_DESC_HIGH:
      write_reg64(virtio_rng_base, &rng.driver_addr, offset, len, true);
      break;
    case VIRTIO_MMIO_DEVICE_DESC_LOW:
      write_reg64(virtio_rng_base, &rng.device_addr, offset, len, false);
      break;
    case VIRTIO_MMIO_DEVICE_DESC_HIGH:
      write_reg64(virtio_rng_base, &rng.device_addr, offset, len, true);
      break;
    default:
      break;
    }
    return;
  }

  virtio_store(virtio_rng_base, base, 4, read_reg32(base));
}

void init_rng(void)
{
  reset_regs();

  if (host_random_fd < 0)
  {
    const char *source = "/dev/urandom";
#ifdef NEMU_HAS_SMP
    if (nemu_rng_input_path) source = nemu_rng_input_path;
#endif
    host_random_fd = open(source, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    struct stat info;
    if (host_random_fd < 0 || fstat(host_random_fd, &info) ||
        (strcmp(source, "/dev/urandom") && !S_ISREG(info.st_mode))) {
      fprintf(stderr, "virtio-rng: entropy input must be readable regular file or /dev/urandom\n");
      exit(EXIT_FAILURE);
    }
  }

  virtio_rng_base = new_space(VIRTIO_RNG_SIZE);
  memset(virtio_rng_base, 0, VIRTIO_RNG_SIZE);
  add_mmio_map("virtio-rng", VIRTIO_RNG_BASE, virtio_rng_base,
               VIRTIO_RNG_SIZE, virtio_rng_io_handler);
  Log("virtio-rng: host entropy source enabled");
}
