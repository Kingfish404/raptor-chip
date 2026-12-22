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
#include <device/block-image.h>
#include <cpu/cpu.h>
#include <cpu/multidiff.h>
#include <cpu/diffjournal.h>
#include "virtio-mmio.h"

#include <errno.h>
#include <stdio.h>

#define VIRTIO_BLK_BASE 0x10001000u
#define VIRTIO_BLK_SIZE 0x1000u
#define VIRTIO_BLK_IRQ 1

#define VIRTIO_MMIO_CONFIG_CAPACITY_LOW 0x100u
#define VIRTIO_MMIO_CONFIG_CAPACITY_HIGH 0x104u
#define VIRTIO_MMIO_CONFIG_SIZE_MAX 0x108u
#define VIRTIO_MMIO_CONFIG_SEG_MAX 0x10cu

/* Advertised block features (low 32 bits).  VIRTIO_F_VERSION_1 lives in
 * select register 1, bit 0. */
#define VIRTIO_BLK_F_SIZE_MAX (1u << 1)
#define VIRTIO_BLK_F_SEG_MAX (1u << 2)
#define VIRTIO_BLK_F_RO (1u << 5)
#define VIRTIO_BLK_F_FLUSH (1u << 9)
#define VIRTIO_BLK_FEATURES_LOW (VIRTIO_BLK_F_SIZE_MAX | VIRTIO_BLK_F_SEG_MAX)
#define VIRTIO_BLK_MAX_SIZE 0x100000u
#define VIRTIO_BLK_SEG_MAX 128u

#define VIRTIO_BLK_T_IN 0u
#define VIRTIO_BLK_T_OUT 1u
#define VIRTIO_BLK_T_FLUSH 4u
#define VIRTIO_BLK_T_GET_ID 8u
#define VIRTIO_BLK_STATUS_OK 0u
#define VIRTIO_BLK_STATUS_IOERR 1u
#define VIRTIO_QUEUE_NUM_MAX 256u
#define VIRTIO_SECTOR_SIZE 512u

typedef struct
{
    uint32_t type;
    uint32_t reserved;
    uint64_t sector;
} __attribute__((packed)) virtio_blk_req_t;

static uint8_t *virtio_blk_base;
static NemuBlockImage disk_image = {.fd = -1};

static struct
{
    const char *path;
    NemuBlockMode mode;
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
} blk;

void plic_raise_block_irq(int irq);

const uint8_t *nemu_block_image(size_t *size)
{
    *size = disk_image.mode == NEMU_BLOCK_VOLATILE ? disk_image.size : 0;
    return disk_image.data;
}

bool nemu_block_reset_state(void)
{
    return disk_image.mode == NEMU_BLOCK_VOLATILE && !blk.device_features_sel && !blk.driver_features_sel &&
           !blk.driver_features[0] && !blk.driver_features[1] && !blk.queue_sel &&
           !blk.queue_num && !blk.queue_ready && !blk.status && !blk.interrupt_status &&
           !blk.desc_addr && !blk.driver_addr && !blk.device_addr && !blk.last_avail_idx;
}

void virtio_blk_set_disk_image(const char *path)
{
    blk.path = path;
}

void virtio_blk_set_disk_mode(NemuBlockMode mode)
{
    blk.mode = mode;
}

static bool enabled(void)
{
    return disk_image.size != 0;
}

static void reset_regs(void)
{
    blk.device_features_sel = 0;
    blk.driver_features_sel = 0;
    blk.driver_features[0] = 0;
    blk.driver_features[1] = 0;
    blk.queue_sel = 0;
    blk.queue_num = 0;
    blk.queue_ready = 0;
    blk.status = 0;
    blk.interrupt_status = 0;
    blk.desc_addr = 0;
    blk.driver_addr = 0;
    blk.device_addr = 0;
    blk.last_avail_idx = 0;
}

static bool read_desc(uint16_t idx, virtq_desc_t *desc)
{
    if (idx >= (blk.queue_num ? blk.queue_num : VIRTIO_QUEUE_NUM_MAX))
        return false;
    return guest_mem_read(blk.desc_addr + (uint64_t)idx * sizeof(*desc), desc, sizeof(*desc));
}

static uint64_t io_read_value(uint32_t offset, int len)
{
    return virtio_load(virtio_blk_base, offset, len);
}

static void io_write_value(uint32_t offset, int len, uint64_t value)
{
    virtio_store(virtio_blk_base, offset, len, value);
}

static void finish_request(uint16_t head, uint32_t used_len)
{
    static uint32_t debug_count = 0;
    if (getenv("NEMU_DISK_DEBUG") != NULL)
        fprintf(stderr, "[disk] done head=%u used_len=%u (#%u)\n", head, used_len, debug_count++);
    uint32_t qnum = blk.queue_num ? blk.queue_num : VIRTIO_QUEUE_NUM_MAX;
    if (virtq_push_used(blk.device_addr, qnum, head, used_len))
    {
        blk.interrupt_status |= 1u;
        plic_raise_block_irq(VIRTIO_BLK_IRQ);
    }
}

static bool transfer_data(uint32_t type, uint64_t address, uint32_t length,
                          size_t *offset, uint32_t *used_length)
{
    uint8_t buffer[65536];
    static const uint8_t identity[20] = "NEMU-VIRTIO-BLK";
    if (length > VIRTIO_BLK_MAX_SIZE || (type != VIRTIO_BLK_T_GET_ID &&
        (*offset > disk_image.size || length > disk_image.size - *offset))) return false;
    for (uint32_t done = 0; done < length;) {
        size_t chunk = length - done < sizeof(buffer) ? length - done : sizeof(buffer);
        if (type == VIRTIO_BLK_T_OUT) {
            if (!guest_mem_read(address + done, buffer, chunk)) return false;
            if (multidiff_block_active() && nemu_journal_block_data &&
                !nemu_journal_block_data(*offset, buffer, chunk, true)) return false;
            if (!nemu_block_write(&disk_image, *offset, buffer, chunk)) return false;
        } else {
            if (type == VIRTIO_BLK_T_IN) {
                if (!nemu_block_read(&disk_image, *offset, buffer, chunk)) return false;
                if (multidiff_block_active() && nemu_journal_block_data &&
                    !nemu_journal_block_data(*offset, buffer, chunk, false)) return false;
            } else {
                memset(buffer, 0, chunk);
                if (done < sizeof(identity)) {
                    size_t part = sizeof(identity) - done < chunk ? sizeof(identity) - done : chunk;
                    memcpy(buffer, identity + done, part);
                }
            }
            if (!guest_mem_write(address + done, buffer, chunk)) return false;
            *used_length += chunk;
        }
        if (type != VIRTIO_BLK_T_GET_ID) *offset += chunk;
        done += chunk;
    }
    return true;
}

static void process_one(uint16_t head)
{
    virtq_desc_t desc0, desc, status_desc;
    virtio_blk_req_t req;
    uint8_t status = VIRTIO_BLK_STATUS_OK;
    uint32_t used_len = 0;
    bool io_ok = true;
    bool have_status = false;
    size_t disk_off = 0;

    if (!read_desc(head, &desc0) || desc0.len < sizeof(req) ||
        !(desc0.flags & VRING_DESC_F_NEXT) || (desc0.flags & VRING_DESC_F_WRITE) ||
        !guest_mem_read(desc0.addr, &req, sizeof(req)))
    {
        finish_request(head, 0);
        return;
    }

    uint64_t byte_off = req.sector * (uint64_t)VIRTIO_SECTOR_SIZE;
    if (req.sector <= UINT64_MAX / VIRTIO_SECTOR_SIZE && byte_off < disk_image.size)
    {
        disk_off = (size_t)byte_off;
    }
    else
    {
        io_ok = req.type == VIRTIO_BLK_T_GET_ID;
    }
    if (req.type == VIRTIO_BLK_T_OUT && disk_image.mode == NEMU_BLOCK_READONLY)
        io_ok = false;
    if (req.type == VIRTIO_BLK_T_FLUSH)
        io_ok = disk_image.mode == NEMU_BLOCK_PERSISTENT && req.sector == 0;

    memset(&status_desc, 0, sizeof(status_desc));
    if (getenv("NEMU_DISK_DEBUG") != NULL)
        fprintf(stderr, "[disk] req type=%u sector=%llu head=%u\n", req.type,
                (unsigned long long)req.sector, head);
    uint16_t idx = desc0.next;
    uint32_t limit = blk.queue_num ? blk.queue_num : VIRTIO_QUEUE_NUM_MAX;
    for (uint32_t guard = 1; guard < limit; guard++)
    {
        if (!read_desc(idx, &desc))
        {
            io_ok = false;
            break;
        }
        if (!(desc.flags & VRING_DESC_F_NEXT))
        {
            status_desc = desc;
            have_status = desc.len >= 1 && (desc.flags & VRING_DESC_F_WRITE);
            break;
        }

        bool supported = req.type == VIRTIO_BLK_T_IN || req.type == VIRTIO_BLK_T_OUT || req.type == VIRTIO_BLK_T_GET_ID;
        bool writable = req.type != VIRTIO_BLK_T_OUT;
        if (!supported || !!(desc.flags & VRING_DESC_F_WRITE) != writable) io_ok = false;
        if (io_ok && !transfer_data(req.type, desc.addr, desc.len, &disk_off, &used_len)) io_ok = false;
        idx = desc.next;
    }

    if (io_ok && have_status && (req.type == VIRTIO_BLK_T_FLUSH ||
        (req.type == VIRTIO_BLK_T_OUT && disk_image.mode == NEMU_BLOCK_PERSISTENT &&
         !(blk.driver_features[0] & VIRTIO_BLK_F_FLUSH))))
        io_ok = nemu_block_flush(&disk_image);
    if (!io_ok || (req.type != VIRTIO_BLK_T_IN && req.type != VIRTIO_BLK_T_OUT &&
                   req.type != VIRTIO_BLK_T_GET_ID && req.type != VIRTIO_BLK_T_FLUSH))
        status = VIRTIO_BLK_STATUS_IOERR;
    if (have_status && guest_mem_write(status_desc.addr, &status, 1)) used_len++;
    finish_request(head, used_len);
}

static void service_queue(void)
{
    if (!enabled() || blk.queue_sel != 0 || blk.queue_ready == 0 ||
        !(blk.status & VIRTIO_CONFIG_S_DRIVER_OK) || blk.desc_addr == 0 ||
        blk.driver_addr == 0 || blk.device_addr == 0)
        return;

    uint16_t qnum = blk.queue_num ? (uint16_t)blk.queue_num : (uint16_t)VIRTIO_QUEUE_NUM_MAX;
    if (qnum > VIRTIO_QUEUE_NUM_MAX)
        qnum = VIRTIO_QUEUE_NUM_MAX;

    uint16_t avail_idx = 0;
    if (!guest_mem_read(blk.driver_addr + 2, &avail_idx, sizeof(avail_idx)))
        return;

    if (getenv("NEMU_DISK_DEBUG") != NULL && avail_idx != blk.last_avail_idx)
        fprintf(stderr, "[disk] notify avail=%u last=%u qnum=%u\n", avail_idx, blk.last_avail_idx, qnum);

    while (blk.last_avail_idx != avail_idx)
    {
        uint16_t head = 0;
        uint64_t ring_addr = blk.driver_addr + 4 + (uint64_t)(blk.last_avail_idx % qnum) * 2;
        if (!guest_mem_read(ring_addr, &head, sizeof(head)))
            return;
        if (head < qnum)
            process_one(head);
        blk.last_avail_idx++;
    }
}

static uint32_t read_reg32(uint32_t base)
{
    switch (base)
    {
    case VIRTIO_MMIO_MAGIC_VALUE:
        return 0x74726976u;
    case VIRTIO_MMIO_VERSION:
        return 2u;
    case VIRTIO_MMIO_DEVICE_ID:
        return enabled() ? 2u : 0u;
    case VIRTIO_MMIO_VENDOR_ID:
        return 0x554d4551u;
    case VIRTIO_MMIO_DEVICE_FEATURES:
        /* Selector 1 exposes the high 32 feature bits; advertise
         * VIRTIO_F_VERSION_1 (bit 32) so modern (MMIO-v2) guests such as
         * NetBSD accept the device instead of failing feature negotiation.
         * Selector 0 advertises SIZE_MAX/SEG_MAX so the guest sizes its DMA
         * maps correctly instead of assuming a single-segment payload. */
        return (blk.device_features_sel == 1) ? 1u : VIRTIO_BLK_FEATURES_LOW |
            (disk_image.mode == NEMU_BLOCK_READONLY ? VIRTIO_BLK_F_RO : 0) |
            (disk_image.mode == NEMU_BLOCK_PERSISTENT ? VIRTIO_BLK_F_FLUSH : 0);
    case VIRTIO_MMIO_QUEUE_NUM_MAX:
        return enabled() && blk.queue_sel == 0 ? VIRTIO_QUEUE_NUM_MAX : 0u;
    case VIRTIO_MMIO_QUEUE_READY:
        return blk.queue_ready;
    case VIRTIO_MMIO_INTERRUPT_STATUS:
        return blk.interrupt_status;
    case VIRTIO_MMIO_STATUS:
        return blk.status;
    case VIRTIO_MMIO_CONFIG_CAPACITY_LOW:
        return (uint32_t)(disk_image.size / VIRTIO_SECTOR_SIZE);
    case VIRTIO_MMIO_CONFIG_CAPACITY_HIGH:
        return (uint32_t)((disk_image.size / VIRTIO_SECTOR_SIZE) >> 32);
    case VIRTIO_MMIO_CONFIG_SIZE_MAX:
        return VIRTIO_BLK_MAX_SIZE;
    case VIRTIO_MMIO_CONFIG_SEG_MAX:
        return VIRTIO_BLK_SEG_MAX;
    default:
        return 0;
    }
}

static void virtio_blk_io_handler(uint32_t offset, int len, bool is_write)
{
    uint32_t base = offset & ~0x3u;
    if (is_write)
    {
        switch (base)
        {
        case VIRTIO_MMIO_DEVICE_FEATURES_SEL:
            write_reg32(virtio_blk_base, &blk.device_features_sel, offset, len);
            break;
        case VIRTIO_MMIO_DRIVER_FEATURES:
            write_reg32(virtio_blk_base, &blk.driver_features[blk.driver_features_sel & 1u],
                        offset, len);
            break;
        case VIRTIO_MMIO_DRIVER_FEATURES_SEL:
            write_reg32(virtio_blk_base, &blk.driver_features_sel, offset, len);
            break;
        case VIRTIO_MMIO_QUEUE_SEL:
            write_reg32(virtio_blk_base, &blk.queue_sel, offset, len);
            break;
        case VIRTIO_MMIO_QUEUE_NUM:
            write_reg32(virtio_blk_base, &blk.queue_num, offset, len);
            if (blk.queue_num > VIRTIO_QUEUE_NUM_MAX)
                blk.queue_num = VIRTIO_QUEUE_NUM_MAX;
            break;
        case VIRTIO_MMIO_QUEUE_READY:
            write_reg32(virtio_blk_base, &blk.queue_ready, offset, len);
            blk.queue_ready &= 1u;
            break;
        case VIRTIO_MMIO_QUEUE_NOTIFY:
            service_queue();
            break;
        case VIRTIO_MMIO_INTERRUPT_ACK:
            blk.interrupt_status &= ~(uint32_t)io_read_value(offset, len);
            break;
        case VIRTIO_MMIO_STATUS:
            write_reg32(virtio_blk_base, &blk.status, offset, len);
            if (blk.status == 0)
                reset_regs();
            break;
        case VIRTIO_MMIO_QUEUE_DESC_LOW:
            write_reg64(virtio_blk_base, &blk.desc_addr, offset, len, false);
            break;
        case VIRTIO_MMIO_QUEUE_DESC_HIGH:
            write_reg64(virtio_blk_base, &blk.desc_addr, offset, len, true);
            break;
        case VIRTIO_MMIO_DRIVER_DESC_LOW:
            write_reg64(virtio_blk_base, &blk.driver_addr, offset, len, false);
            break;
        case VIRTIO_MMIO_DRIVER_DESC_HIGH:
            write_reg64(virtio_blk_base, &blk.driver_addr, offset, len, true);
            break;
        case VIRTIO_MMIO_DEVICE_DESC_LOW:
            write_reg64(virtio_blk_base, &blk.device_addr, offset, len, false);
            break;
        case VIRTIO_MMIO_DEVICE_DESC_HIGH:
            write_reg64(virtio_blk_base, &blk.device_addr, offset, len, true);
            break;
        default:
            break;
        }
        return;
    }

    io_write_value(base, 4, read_reg32(base));
}

static void close_disk(void)
{
    nemu_block_close(&disk_image);
}

void init_disk(void)
{
    reset_regs();
    close_disk();

    if (blk.path != NULL && blk.path[0] != '\0')
    {
        if (!nemu_block_open(&disk_image, blk.path, blk.mode))
        {
            fprintf(stderr, "[virtio-blk] cannot attach %s: %s "
                    "(requires a nonempty regular file and compatible lock)\n",
                    blk.path, strerror(errno));
            exit(1);
        }
        Log("virtio-blk: attached %s (%zu bytes, mode=%s)", blk.path, disk_image.size,
            blk.mode == NEMU_BLOCK_VOLATILE ? "volatile" :
            blk.mode == NEMU_BLOCK_READONLY ? "readonly" : "persistent");
    }
    static bool cleanup_registered;
    if (!cleanup_registered) {
        atexit(close_disk);
        cleanup_registered = true;
    }

    virtio_blk_base = new_space(VIRTIO_BLK_SIZE);
    memset(virtio_blk_base, 0, VIRTIO_BLK_SIZE);
    add_mmio_map("virtio-blk", VIRTIO_BLK_BASE, virtio_blk_base, VIRTIO_BLK_SIZE, virtio_blk_io_handler);
}
