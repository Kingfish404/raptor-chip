# Raptor 2D blitter and pixel DMA

`rapt_2d_blitter` consumes a ring of 64-byte descriptors. It can fill, scroll, convert and composite rectangles, or produce a tile change map for a remote display. The CPU submits addresses and dimensions. Pixel traffic travels through the AXI master without CPU loads or stores to the image.

The native SoC maps the blitter at `0x1000_b000..0x1000_bfff` with level interrupt 15 on the PLIC. Enable it with `WITH_2D_BLITTER=1` or `fpga_build.py --blitter 1`. The default is off. When enabled, the device tree advertises `raptor,2d-blitter-v1` and DMA runs through the cluster coherence hub by default. The IP shares the local VirtIO NIC's synchronous request protocol, clock and active-high synchronous reset.

## Registers

Issue aligned 32-bit accesses, one request pulse at a time. Offset bit 2 selects the upper or lower half of the 64-bit data bus even for RV32. Supply all four strobes of that half on writes. Wait for `resp_valid_o` before the next request. Reads of unused offsets return zero. Writes to read-only registers and malformed writes have no effect. `resp_err_o` stays low. The status register reports DMA and command failures.

| Offset | Register | Access | Contents |
| --- | --- | --- | --- |
| 0x000 | ID | RO | 0x52424c54 (RBLT) |
| 0x004 | VERSION | RO | 0x00010000 (1.0) |
| 0x008 | CAPS | RO | Bits 7..0 opcode mask 0x1e, 15..8 descriptor bytes 64 |
| | | | Bits 16 and 17 support 32 and 64 tiles, 31..24 XLEN (32 or 64) |
| 0x00c | CTRL | RW | Bit 0 ENABLE, 1 IRQ_EN, 2 SOFT_RESET (write one to start) |
| 0x010 | STATUS | RO | Bit 0 BUSY, 1 ERR, bits 15..8 ERR_CODE, 23..16 ACTIVE_OP |
| 0x014 | IRQ_STATUS | RW1C | Bit 0 CMD_DONE, 1 RING_EMPTY, 2 ERR |
| 0x018, 0x01c | RING_BASE_LO, HI | RW | Physical address, multiple of 64 |
| 0x020 | RING_SIZE | RW | Power of two from 1 to 256 descriptors |
| 0x024 | RING_HEAD | RO | Number of successfully retired descriptors modulo 2^32 |
| 0x028 | RING_TAIL | RW | Producer sequence modulo 2^32, writing publishes work |
| 0x02c | COMPLETED_SEQ | RO | Cookie from the last successful descriptor |
| 0x030 | LAST_DIRTY_TILES | RO | Changed tile count from the last successful TILE_DIFF |
| 0x038, 0x03c | PERF_CYCLES_LO, HI | RO | Cycles with BUSY set, including stalls |
| 0x040, 0x044 | PERF_BYTES_LO, HI | RO | All accepted read bytes and strobed write bytes |

Both counters are cumulative 64-bit values. Bytes include descriptor fetches, metadata and alignment overread. Read high, low, high and retry if the high halves differ.

### Queue and interrupt protocol

1. Write SOFT_RESET and wait for its MMIO response. A presented AXI transfer, including a stalled address or data beat, drains through RLAST or B. The reset discards remaining work and clears control, queue configuration, status, interrupts and counters. Writes already accepted by memory remain visible.
2. Configure base and size while idle, then set ENABLE and optionally IRQ_EN. Clearing ENABLE allows the active command to finish and pauses subsequent fetches.
3. Keep a single producer. Compute occupancy as unsigned 32-bit `tail - head`. Wait if it equals the size. Write slot `tail & (size - 1)`, make its contents visible to DMA, then write `tail + 1` to the doorbell. Only the slot index is masked. A one-entry ring can use its only slot. Publishing several initialized slots at once is valid.
4. The engine executes in order and advances HEAD only after the final memory response. CMD_DONE latches for an IRQ_ON_DONE command. RING_EMPTY latches when retirement consumes the last published entry. Both events can occur together. A new event wins over a simultaneous clear. `irq_o = IRQ_EN && (IRQ_STATUS != 0)`. Acknowledge observed bits by writing ones, then recheck HEAD and status before sleeping. Events coalesce.
5. An error stops fetching and leaves HEAD on the faulting entry. Clearing IRQ_STATUS acknowledges the interrupt only. Reset and rebuild the queue to recover. Treat the output as partially written and reconstruct it from known data before reuse.

| ERR_CODE | Cause |
| --- | --- |
| 1 | Bad ring size, base alignment, base width or occupancy at fetch |
| 2 | Unsupported opcode |
| 3 | Zero width or height, or invalid multi-row pitch |
| 4 | Unsupported pixel format |
| 5 | Misaligned or out-of-range DMA address, including address arithmetic overflow |
| 6 | Read response, ID or burst length error |
| 7 | Write response or ID error |

## Descriptor ABI

Each descriptor occupies eight little-endian 64-bit words in physically contiguous memory. Zero all reserved fields. The named scalar fields in [`rapt_blitter.h`](../app/lib/rapt_blitter.h) have the same offsets.

| Byte offset | Fields from low to high |
| --- | --- |
| 0x00 | Bits 3..0 opcode, 7..4 flags, 11..8 src_fmt, 15..12 dst_fmt |
| | Bits 31..16 width, 47..32 height, 55..48 const_alpha, 63..56 reserved |
| 0x08 | dst_addr, the framebuffer for TILE_DIFF |
| 0x10 | src_addr, the CRC table for TILE_DIFF |
| 0x18 | aux_addr, the dirty bitmap for TILE_DIFF |
| 0x20 | Low 32 dst_stride, high 32 src_stride, in bytes |
| 0x28 | Low 32 fill_color, high 32 reserved |
| 0x30 | Low 32 cookie, high 32 reserved |
| 0x38 | Reserved |

The flag masks are 0x10 IRQ_ON_DONE, 0x20 TILE_64, 0x40 DIFF_UPDATE_HASH and 0x80 SRC_PREMUL. The tile flags affect only TILE_DIFF. SRC_PREMUL affects BLEND_OVER. Widths and heights count pixels and rows in 1..65535. All addresses are physical byte addresses aligned to four bytes. A multi-row surface needs a positive, four-byte-aligned stride covering at least the active row. A one-row command may use stride zero. Keep the ring, CRC table and bitmap separate from one another and from pixel storage.

Formats 0 through 3 are ARGB8888, ABGR8888, BGRA8888 and RGBA8888 respectively. Names list bytes from bit 31 down to bit 0. For example, ARGB8888 stores B, G, R, A in increasing memory addresses. Source format 4 is YUYV422 with Y0, U, Y1, V in increasing byte addresses. Start at Y0 and supply a complete last pair for odd widths. The minimum row length is `4 * ceil(width / 2)` for YUYV and `4 * width` otherwise.

### Operations

- **0 NOP** retires a cookie and optionally signals completion. It ignores geometry.
- **1 FILL_RECT** writes the packed destination color verbatim. No payload read occurs. Partial first and last beats use WSTRB, preserving adjacent pixels.
- **2 BLIT_COPY** copies or swizzles channels and can expand YUYV. Identical RGB formats at matching offsets within a 64-byte line bypass the pixel stage.
- **3 BLEND_OVER** composites a straight or premultiplied source over a premultiplied destination. Fully opaque YUYV skips the destination read.
- **4 TILE_DIFF** scans packed framebuffer bytes in tile order and writes a fresh bitmap.

For equal-pitch RGB scrolling, a destination above the source in address order (`src < dst < src + height * src_stride`) runs bottom to top and right to left. Each source burst is buffered before a store. The engine also uses this safe order for disjoint higher addresses. For unequal pitches it checks the displacement per row, processing nonpositive displacements forward and deferring positive ones to the reverse pass. For YUYV expansion the split is at the first pair whose destination starts at or above its source address. This preserves unread pairs even when the two layouts overlap. The same ordering protects source pixels during blending. Synchronize scanout separately if the display must switch frames atomically.

### Pixel arithmetic

Define `q(v) = (v + 1 + (v >> 8)) >> 8`. This is floor division by 255 over 0..65025. For source alpha As, destination alpha Ad and constant k, use the following integer operations. Use k = 255 for normal per-pixel alpha. Clip each output channel to 0..255.

```text
a     = q(As * k)
m     = SRC_PREMUL ? k : a
out.A = q(255 * a + Ad * (255 - a))
out.C = q(src.C * m + dst.C * (255 - a))   for C in R, G, B
```

YUYV produces opaque RGB before blending. The limited-range BT.601 conversion shares chroma between both pixels. Shift signed results arithmetically and clip to 0..255.

```text
L = 298 * (Y - 16) + 128
D = U - 128
E = V - 128
R = (L + 409*E) >> 8
G = (L - 100*D - 208*E) >> 8
B = (L + 516*D) >> 8
```

### Tile change tracking

Set T to 32 or 64 with TILE_64. Allocate `n = ceil(width / T) * ceil(height / T)` 32-bit hashes and `ceil(n / 32)` 32-bit bitmap words. Number tiles left to right, then top to bottom. For each tile, scan active bytes left to right on each row, skipping pitch padding and clipping right and bottom edges. Start the reflected IEEE CRC32 at 0xffffffff, use polynomial 0xedb88320 and complement the final state. The check value for ASCII `123456789` is 0xcbf43926.

Compare tile i with `hash[i]`. A mismatch sets bit `i % 32` of `bitmap[i / 32]` and increments the count. DIFF_UPDATE_HASH enables writeback of changed CRCs. Every scan overwrites the bitmap, including zero words and unused high bits. A clean frame yields zero bits and count zero. LAST_DIRTY_TILES holds one result, so consume it before a later scan retires or count the bits in a separate output buffer per queued frame.

## Integration

The master uses AXI4 INCR bursts within one 64-byte line, ID 1 and AxCACHE 0010 (no allocation requested). XLEN 64 transfers up to eight 8-byte beats. XLEN 32 transfers up to sixteen 4-byte beats and rejects nonzero high address words. AW and W can handshake in either order. One transaction is outstanding at a time. A full-beat read can include the neighboring 32-bit word. Use ordinary DMA-accessible RAM.

Choose a coherent path or implement explicit ownership transfers. Use a coherent or uncached ring with the supplied helpers. On a noncoherent path, publish CPU writes to the device before submission, including destination lines that must be preserved. Keep the CPU off those lines during DMA and synchronize device-written buffers for the CPU after completion. Account for shared edge lines when converting a subrectangle. Use the platform DMA mapping and synchronization primitives. The library's fences order accesses but cannot clean or invalidate cache lines.

### Submitting a scroll

Use [the C library](../app/lib/rapt_blitter.c) with a mapped MMIO base and a separate DMA address for its ring. Call `rapt_blt_init` once per device owner. The input surfaces below point at the first active pixel and have the original image pitch. This example moves the top 479 rows down one row in a 640 by 480 ARGB8888 image. It returns a ticket to the caller so that the event loop can wait without blocking submission.

```c
#include "rapt_blitter.h"

int scroll_down(struct rapt_blt_ring *ring, uint64_t base, uint32_t *ticket)
{
    struct rapt_blt_surface src = {base, 640 * 4, RAPT_BLT_ARGB8888};
    struct rapt_blt_surface dst = src;
    dst.addr += src.stride;
    int result = rapt_blt_copy(ring, dst, src, 640, 479, RAPT_BLT_IRQ_ON_DONE, 17);
    if (result == RAPT_BLT_OK)
        *ticket = ring->tail;
    return result;
}
```

Submission returns RAPT_BLT_AGAIN if the ring is full. Retry after progress. `rapt_blt_poll(ring, ticket)` returns RAPT_BLT_AGAIN until HEAD reaches that ticket. Expire tickets at reset and consume them within 2^31 submissions. Handle RAPT_BLT_FAULT by inspecting STATUS and resetting the queue. The cookie is independent of the ticket. For CPU fallback, pass the same descriptor and CPU mappings of its addresses to `rapt_blt_reference`. Preserve the same aliasing and byte offsets as the DMA surfaces.

### Pixman and Xorg EXA

- In the driver, translate clipped solid fills and full-plane GXcopy operations to FILL_RECT and BLIT_COPY. Offset each address by `y * stride + x * 4`. Use one command for an overlapping scroll. Order split clip rectangles safely if copying in place.
- Map premultiplied Pixman OVER to BLEND_OVER with SRC_PREMUL and k = 255, or use k for a uniform opacity mask. Supply alpha 255 for opaque inputs. Check integer rounding against the rendering contract before selecting this path. Keep software for transforms, unsupported masks, other operators and incompatible rounding.
- Keep a ticket per submitted batch. Wait for the last writer before EXA CPU access, buffer recycling or presentation. Serialize producers in the driver, validate offsets against the mapped buffer sizes and own the physical ring there. The C helpers check encodings and address width, but cannot infer allocation bounds.

### Xtigervnc

1. Take a stable framebuffer snapshot or hold the renderer's completion fence. Maintain a CRC table per image geometry and tile size. On first use, resize or format change, send a complete frame and establish the table with DIFF_UPDATE_HASH.
2. After rendering, queue TILE_DIFF and wait for completion. Synchronize the bitmap for CPU access. A set bit i selects rectangle origin `((i % tiles_x) * T, (i / tiles_x) * T)`. Clip edge rectangles and merge adjacent tiles into spans before handing them to the encoder.
3. Preserve pending damage until each client has consumed it. A shared table tracks framebuffer changes across the session. Keep full refresh available for reconnects, dropped updates and CRC collisions. To compare without advancing the baseline, clear DIFF_UPDATE_HASH and rescan the same stable image with it set once the damage has been recorded.

## Standalone checks

Run from the repository root. Set OUT to a fresh directory outside the checkout. The testbench generates its own AXI stalls and checks all four operations without an SoC wrapper. Supply a nonzero hexadecimal `+seed=` argument to vary stalls.

```sh
set -eu
OUT=$(mktemp -d)
files="fpga/common/rtl/rapt_2d_blitter_crc.sv fpga/common/rtl/rapt_2d_blitter_pixel.sv"
files="$files fpga/common/rtl/rapt_2d_blitter.sv"
tb=fpga/common/tests/tb_2d_blitter.sv
for f in $files "$tb"; do
    verible-verilog-format --flagfile=.verible-format.flags "$f" | cmp "$f" -
done
python3 verification/scripts/native_sv_check.py $files "$tb"
for x in 32 64; do
    verilator --binary -j 4 -Wall --timing --assert --timescale 1ns/1ps \
        --top-module tb_2d_blitter --Mdir "$OUT/obj$x" -DRAPT_RV"$x" \
        -Irtl/configs/default -Irtl/include -Irtl/include/npc \
        rtl/include/rapt_soc_if.svh $files "$tb"
    "$OUT/obj$x/Vtb_2d_blitter"
done
gcc -std=c11 -O2 -Wall -Wextra -Werror app/lib/rapt_blitter.c \
    app/tests/host/test_rapt_blitter.c -o "$OUT/test_rapt_blitter"
"$OUT/test_rapt_blitter"
```
