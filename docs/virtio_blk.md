# VirtIO MMIO block DMA controller

`fpga/common/rtl/rapt_virtio_mmio_blk.sv` implements a modern, little-endian block device with one direct split virtqueue. The transport, framing and command definitions follow [OASIS VirtIO 1.2](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) sections 4.2, 2.7 and 5.2.

## Integration

- Enable the native SoC disk with `WITH_LOCAL_VBLK=1` or `fpga_build.py --virtio-blk 1`. The default is off. Its `virtio,mmio` window is `0x1000_c000..0x1000_cfff` with PLIC source 16. It can coexist with the remote QEMU disks.
- The board build uses DDR and reserves 16 MiB at `0x9000_0000` in the device tree. This disk is volatile. The native distro tools move the initrd to `0x9100_0000` when the disk is enabled. Keep other boot images outside that range. For a custom SoC, set `VblkBackingBase`, `VblkCapacitySectors` and `VblkReadOnly` on `rapt_fpga_soc` and match the reserved region to the chosen aperture.
- Use a common clock and active-high synchronous reset. Pulse `req_valid_i` once per request and wait for `resp_valid_o`. Aligned 32-bit control writes require all four addressed byte strobes. Address bit 2 selects the upper or lower 32 bits of the 64-bit MMIO bus on both XLENs.
- Connect `dma` to an `axi4_if` with matching address/data width (`XLEN` 32 or 64) and 4-bit IDs. The controller uses ID 1, one transaction at a time. Route guest DMA addresses through the platform's normal DMA mapping and coherency or cache maintenance path. Restrict DMA to permitted memory and reserve the backing aperture outside guest RAM.

## Programming model

| Offset | Register or field | Value or use |
| --- | --- | --- |
| 0x000..0x00c | Magic, version, device, vendor | 0x74726976, 2, 2, 0x52415054 |
| 0x010 / 0x014 | DeviceFeatures / selector | Word 0 is 0x246 plus RO bit 5, word 1 is 3 |
| 0x020 / 0x024 | DriverFeatures / selector | Negotiate VERSION_1, optionally ACCESS_PLATFORM |
| 0x030 / 0x034 / 0x038 | QueueSel / QueueNumMax / QueueNum | Queue 0, power of two up to 256 |
| 0x044 / 0x050 | QueueReady / QueueNotify | Enable with 1, notify with queue index 0 |
| 0x060 / 0x064 | InterruptStatus / InterruptACK | Bit 0 used ring, bit 1 device fault, W1C |
| 0x070 | Status | Check FEATURES_OK before DRIVER_OK. Write 0 to reset |
| 0x080 / 0x090 / 0x0a0 | Descriptor / driver / device areas | Low word then high word at +4 |
| 0x0fc | ConfigGeneration | Static, zero |
| 0x100 / 0x104 | Capacity | 64-bit `CapacitySectors` in 512-byte sectors, default 32768 |
| 0x108 / 0x10c / 0x114 | SIZE_MAX / SEG_MAX / BLK_SIZE | 65536 bytes / 64 segments / 512 bytes |

Use 16-, 2- and 4-byte alignment for the descriptor, available and used areas respectively. Keep each chain stable until completion. The engine checks the chain and sector range before accessing storage, then rereads descriptors to move data through one synchronous 64 x 64-bit sector buffer. The first 16 bytes are the request header and the final writable byte is status. Individual segments may split words and sectors. AXI INCR payload bursts stay within a 64-byte line and use at most eight beats, with masked edge writes. RV32 splits full lines in half.

IN (0) and OUT (1) require a multiple of 512 payload bytes. FLUSH (4) waits for storage. GET_ID (8) writes `raptor-vblk0` padded with zeros to 20 bytes. Status is 0 for success, 1 for I/O errors including OUT with `ReadOnly=1`, or 2 for unknown commands. The used entry records the head and the number of successfully written guest payload bytes plus one status byte. The device publishes `used.idx` before sampling `avail.flags` bit 0 for IRQ suppression.

A queue metadata fault, unsafe pointer or unwalkable chain sets DEVICE_NEEDS_RESET and IRQ bit 1. Writing QueueReady=0 stops the queue and clears its cursor. Status=0 also clears features and IRQs. Both responses wait for any presented AXI transaction or sector command to drain. Supply fresh, zeroed rings before restarting. Completed storage writes remain in effect.

## Storage contract

`BackingAxiMode=1` (default) uses the same DMA port for the aperture. Sector N starts at `BackingBase + 512*N`. The default base is `0x9000_0000`. Use a 64-byte aligned base and fit the entire region in XLEN address bits. Tie unused stream inputs low. FLUSH completes after prior AXI write responses. A persistent target must make writes durable by its response. Use the stream interface for storage that needs an explicit cache flush.

With `BackingAxiMode=0`, accept `blk_cmd_op_o`, `blk_cmd_sector_o` and `blk_cmd_count_o` on a rising edge with `blk_cmd_valid_o && blk_cmd_ready_i`. Commands are serialized.

| Op | Count | Data phase after acceptance |
| --- | --- | --- |
| READ (0) | 1 | Backend supplies 64 words on `blk_rdata_i` |
| WRITE (1) | 1 | Backend consumes 64 words from `blk_wdata_o` |
| FLUSH (2) | 0 | No data, sector field zero. Commit prior writes |

Transfer a 64-bit word only when its valid and ready signals are both high. Hold stalled data stable. The lowest-addressed byte is in bits 7..0. Pulse `blk_resp_valid_i` once per command on the final transfer or later (at acceptance or later for FLUSH). There is no response ready signal. An error response with `blk_resp_err_i=1` ends the command immediately. When the driver declines FLUSH, the controller issues an implicit flush after each successful OUT.

## Standalone regression

Run from the repository root. Each binary tests both backends and a read-only AXI instance. Pass `+stall_seed=12345678` to a binary to change its stall pattern.

```sh
build=$(mktemp -d)
for x in 32 64
do
  verilator --binary --timing --assert -Wall -j 4 --Mdir "$build/rv$x" \
    --top-module tb_virtio_mmio_blk -DRAPT_RV"$x" \
    -Irtl/configs/default -Irtl/include -Irtl/include/npc -Irtl \
    rtl/include/rapt_soc_if.svh fpga/common/rtl/rapt_virtio_mmio_blk.sv \
    fpga/common/tests/tb_virtio_mmio_blk.sv &&
    "$build/rv$x/Vtb_virtio_mmio_blk" || exit 1
done
```
