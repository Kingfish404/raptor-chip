# RK-XCKU5P-F V1.2

Raptor support for `xcku5p-ffvb676-2-i`, using SystemVerilog, XDC and batch
Vivado. Supports RV32/RV64 with DDR4 or BRAM main memory, a boot ROM, scratch
SRAM, an 8250-compatible UART, CLINT and PLIC. The board has a 2 GiB DDR4
interface and an RTL8211F Ethernet PHY. The SoC supports an optional
packet SRAM Ethernet controller and Ubuntu NFS root boot. Ubuntu uses
TFTP firmware loading with a UART fallback.

All commands below run from the **repository root**.

## Prerequisites

- Vivado with support for the target Kintex UltraScale+ device and the DDR4/AXI IP.
- Python 3, GNU Make, `riscv64-unknown-elf-gcc`, `riscv64-unknown-elf-objcopy`
  and the device-tree compiler `dtc` on `PATH`. The compiler must support the
  selected RV32/RV64 architecture and ABI.
- Verilator for RTL preprocessing in every build, and for `lint`, `test` and `sim`.
- For board use: a powered board, a working Vivado JTAG connection and access
  to its UART device. Install the cable drivers required by the JTAG adapter.

Generate the instruction decoders from the repository's Scala sources with
`make verilog` if they are missing. The Python tools use the standard
library and need no additional Python packages.

## Build and program

The board Makefile defaults to RV64, preset `small`, a 50 MHz CPU clock and
DDR4 main memory. `make -C fpga/rk-xcku5p-f help` lists every target and
variable. Build and program the default DDR configuration with:

```sh
make -C fpga/rk-xcku5p-f ip-check
make -C fpga/rk-xcku5p-f build
make -C fpga/rk-xcku5p-f info
make -C fpga/rk-xcku5p-f load
```

Add `XLEN=32` for RV32. Use `MEMORY=bram` on each command for an isolated
UART/loader bring-up without DDR calibration; BRAM defaults to 128 KiB:

```sh
make -C fpga/rk-xcku5p-f build MEMORY=bram
make -C fpga/rk-xcku5p-f load MEMORY=bram
```

Use the same configuration options for `build`, `info` and `load`. `load`
checks source/configuration freshness, artifact hashes and a passing routed
build, then requires exactly one matching FPGA on JTAG unless `HW_TARGET`
selects one. Programming is volatile; it does not write configuration flash or
automatically rebuild stale outputs.

## Ubuntu 26.10, Debian 13, and Alpine 3.24

The shared [Linux distribution workflow](../common/DISTRO.md) provides kernel/rootfs
preparation, TFTP or UART loading, NFS or DDR4 `squashfs`/`ramroot` boot, and static RV64
`app/` benchmark installation (`*-apps`). Board `ubuntu-*`, `debian-*`, and `alpine-*`
targets default to RV64 `default`, 50 MHz (with `CLOCK_MHZ=75` also timing-closed for
`default`), DDR4, and onboard Ethernet (`debian-*` and `alpine-*` also support non-vector
RV64 presets such as `RAPT_CONFIG=small`). Pass `UBUNTU_HTTP_PROXY="$PROXY_URL"`
at `*-boot` time to propagate HTTP/HTTPS proxy settings automatically to `apk`, `apt`,
and SSH sessions. The CPU uses the upstream VirtIO-MMIO network driver
by default. The [shared configuration](../common/linux/distro.config) enables
VirtIO. The [register ABI](ETHERNET.md) describes the older board MAC interface.

For dual-hart Alpine, the board selects `SMP_RAPT_CONFIG=small-smp2`. The
[stock Ubuntu EBBR launcher](../../docs/ebbr.md#boot-a-configured-single-hart-board)
uses a single RV64 hart with vectors, Sv48 and 2 GiB DDR. Use a matching
`rapt_rk.bit` archive built with `RAPT_CONFIG=default WITH_ETHERNET=1 QEMU_BRIDGE=1`.
The default RK build omits RQIO. Select the dedicated raw Ethernet interface
and the matching FTDI/Xilinx channel B UART as described in the guide.

```sh
make -C fpga/rk-xcku5p-f ubuntu-ebbr-boot UBUNTU_ARCHIVE="$ARCHIVE" \
  UART_PORT="$UART" HW_TARGET="$TARGET" RQIO_IFACE="$IFACE" UBUNTU_SSH_KEY="$PUBLIC_KEY"
```

For physical Ethernet checks, use `scripts/ethernet_synth.tcl` and
`scripts/ethernet_route.tcl`; the latter routes only the MAC at the board pins.
`scripts/test_ethernet.py --vivado-bin /path/to/Vivado/bin` also runs the AMD
receive primitive test at -1, 0 and +1 ns input skew. Full board builds additionally
check Gray-bus skew, routed setup/hold, missing timing constraints and DRC before
creating a loadable result.

## LiteX BIOS and netboot

The `fpga/litex` board profile uses the onboard RGMII PHY and 2 GiB DDR4 MIG at
50 MHz. Its fixed netboot build selects `RAPT_CONFIG=small` by default, builds a
BIOS with Ethernet, and packages matching RV32 or RV64 Linux boot files. Run
from the repository root:

```sh
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-check
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-build
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-info
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-host-setup
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-serve
# In another terminal if serve is running in the foreground:
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-load
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-console
# At the litex> prompt, enter the exact netboot .../boot.json command printed by serve.
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-rv64-test
make -C fpga/litex FPGA_BOARD=rk_xcku5p_f fpga-netboot-host-restore
```

Use `rv32` in place of `rv64` for RV32. The network host needs a dedicated
Ethernet interface and an accessible board UART/JTAG connection. Set
`NETBOOT_INTERFACE` and `NETBOOT_UART` if discovery is ambiguous. `serve` and
`console` occupy their terminals; exit the console before `test`. See the
[netboot workflow](../litex/NETBOOT.md) for host setup and result gates.

Board validation covers the RV64 `small` and `middle` LiteX profiles at 50 MHz
with DDR4 and Ethernet. Both pass a 16 MiB BIOS DDR4 memory test and boot
OpenSBI/Linux 6.18.51 through UART `serialboot` to the initramfs `tinysh#`
prompt, with working `uname -a`, `free` and `uptime` commands.

For `small`, Vivado 2025.2 routed timing is WNS +0.118 ns and WHS +0.005 ns,
with zero failing setup/hold endpoints. The `middle` implementation uses
171,927/216,960 LUTs and 26,160/27,120 CLB sites (96.46%); routed timing is
WNS +0.024 ns and WHS +0.005 ns. Check resource use and routed timing for each
preset before loading it.

Physical netboot and Linux network operation remain unverified. The PHY link
and BIOS ARP exchange must succeed before TFTP can start.

## Configuration and outputs

| Option | Default | Meaning |
|---|---|---|
| `XLEN` | `64` | `32` or `64` |
| `RAPT_CONFIG` | `small` | CPU preset from `rtl/configs/` |
| `MEMORY` | `ddr` | `ddr` or `bram` main RAM |
| `WITH_ETHERNET` | `1` | Onboard gigabit Ethernet with VirtIO-Net |
| `WITH_JTAG_DEBUG` | `0` | USER4 debug tunnel |
| `QEMU_BRIDGE` | `0` | Enable raw Ethernet RQIO storage at build time |
| `CLOCK_MHZ` | `50` | CPU clock target: `25`, `50`, `75` or `100` MHz |
| `RAM_BYTES` | `131072` | BRAM main RAM size; power of two, 16 KiB-1 MiB |
| `USE_RESET_BUTTON` | `0` | Set to `1` to enable the active-low reset button |
| `DDR_PART` | `MT40A512M16LY-075` | MIG memory-part selection; see board details below |
| `JOBS` | `4` | Tool parallelism, 1-32 |
| `CROSS` | `riscv64-unknown-elf-` | Cross-toolchain prefix |
| `VIVADO` | `vivado` | Vivado executable |
| `PYTHON` | `python3` | Python executable used by Make |
| `BUILD_ROOT` | This board directory's `build/` | Output root; use a separate root for each board |

`RAM_BYTES` controls BRAM mode only. DDR maps 1 GiB for RV32 and 2 GiB for
RV64. Larger CPU presets, RAM sizes and higher clocks require their own
capacity and timing checks. `CLOCK_MHZ` specifies a constraint, not measured Fmax.

`make info` prints JSON containing the selected configuration and output path.
Each configuration uses its own directory, protected by a build lock. Outputs
include ROM files `boot.elf/bin/hex`, a sample `payload.elf/bin`, the board's
`board.dts/dtb`, source snapshots, `manifest.json`, logs and reports. A successful
full build also produces `rapt_rk.bit` and a validated `result.json`.

For software-only updates, `make -C fpga/rk-xcku5p-f refresh-software`
with the original build options can retain a passing bitstream only when all
regenerated hardware inputs are byte-identical. Hardware changes require a
new `build`; an accepted refresh retains the original implementation manifest.

## Board interfaces and DDR

| Interface | Connection / behavior |
|---|---|
| Reference clock | 200 MHz differential, T24/U24, DIFF_SSTL12 |
| UART RX/TX | AD13/AC14, FT2232, LVCMOS33, 115200 8N1 |
| Optional reset | KEY1, K9, active low; disabled by default |
| LEDs 0-3 | H9/J9/G11/H11: reset released, DDR ready, heartbeat, writeback error |
| Fan | G9, active high, continuously enabled |
| DDR4 data interface | Two x16 devices, 32-bit bus, 2 GiB physical memory; 256-bit MIG AXI interface |
| Onboard Ethernet (LiteX) | RTL8211F-CG RGMII, 1.8 V I/O, 1000 Mb/s; MDIO on L19/M19 |

The board pulls `TXDLY/RXD1` high and `RXDLY/RXCTL` low. LiteX therefore uses the PHY's
TX clock delay and a compensated FPGA RX capture clock. RGMII and DDR pin assignments
are in [ethernet.xdc](constraints/ethernet.xdc) and [ddr4.xdc](constraints/ddr4.xdc),
respectively.

Power-on reset is always enabled. DDR-ready is asserted continuously in BRAM
mode. In DDR mode, the CPU remains in reset until MIG calibration completes.
Calibration status is registered in the UI clock domain before crossing a
two-stage CPU-domain synchronizer.

One differential input buffer feeds the CPU MMCM and MIG
(`System_Clock=No_Buffer`); MIG supplies its own internal clock buffering.
The MMCM VCO runs at 1500 MHz with Ethernet or 1200 MHz without it.
The DDR profile uses 2666 MT/s, CL=19/CWL=14
and a 333.333 MHz UI clock. A vendor AXI converter handles data-width conversion
and the CPU/UI clock crossing. `DCIRESET` initializes I/O impedance calibration;
its lock status crosses a two-stage synchronizer before MIG reset is released.
Review this reset-conditioning path when changing the clock or reset design.

The default MIG part is `MT40A512M16LY-075`. Confirm the fitted part and validate
calibration and RAM access on the board. Changing `DDR_PART` changes only the MIG part selection;
it does not adjust latencies, geometry or pins automatically.

The board top is [rapt_rk_top.sv](rtl/rapt_rk_top.sv). Pin assignments are in
[board.xdc](constraints/board.xdc) and [ddr4.xdc](constraints/ddr4.xdc); the DDR
profile is in [create_ip.tcl](ip/create_ip.tcl). Configuration-bank voltage is
1.8 V, and unused pins have pull-ups.

The 50 MHz single-ended oscillator is unused.

## Memory map and software interface

Addresses are generated from `rtl/configs/memory_map.json`:

| Region | Base address | Size / behavior |
|---|---|---|
| Goldfish RTC | `0x10009000` | 4 KiB wall-clock RTC; PLIC source 6 |
| CLINT | `0x02000000` | Cluster timer; 1 MHz `mtime` |
| PLIC | `0x0c000000` | Interrupt controller; UART source 1, Ethernet source 2 |
| Scratch SRAM | `0x0f000000` | 8 KiB; includes the ROM monitor's stack |
| UART | `0x10000000` | Byte-spaced 8250 registers, 115200 baud, 8N1 |
| RQIO block devices | `0x10001000`, `0x10004000` | OS disk and seed when enabled, IRQs 3 and 7 |
| VirtIO-Net | `0x10002000` | Default CPU NIC with PLIC source 2 |
| Legacy Ethernet | `0x18000000` | 64 KiB MMIO + packet SRAM when enabled (`ETHERNET.md`) |
| Boot ROM / reset vector | `0x20000000` | 64 KiB, initialized from `boot.hex` |
| Main RAM | `0x80000000` | `RAM_BYTES` in BRAM mode; 1 GiB RV32 / 2 GiB RV64 in DDR mode |

The platform router allows one outstanding read and one outstanding write,
with FIXED/INCR bursts, byte strobes, IDs and response backpressure. Unsupported
bursts, out-of-range accesses and transactions crossing a 4 KiB or region
boundary return DECERR; ROM writes return SLVERR.

The UART has a 16-byte receive queue, a one-byte transmit holding register,
receive/transmit interrupts and overrun/framing status. Line format is fixed
at 8N1; modem loopback and flow control are not implemented. The generated DTB
sets `fifo-size = <1>`, `tx-threshold = <0>` and `no-loopback-test` for the Linux
8250 driver. CPU, UART and timer clock properties are generated together.

## Serial loading

After JTAG programming, the ROM prints `RAPT ready` when it can receive an
upload. Close other programs using the serial
port. Set `out` to the `output` path printed by `make info` for the configuration
you loaded, and replace `/dev/ttyUSB1` with the board's actual UART device:

```sh
out=/absolute/path/reported/by/info
python3 fpga/common/scripts/upload.py --port /dev/ttyUSB1 \
  --memtest 0x80000000:0x10000 \
  --image "0x80000000:$out/payload.bin" --entry 0x80000000 --console
```

This destructively tests 64 KiB of main RAM, uploads the sample payload and
expects `NATIVE PAYLOAD PASS`. Reduce the test range if using less than 64 KiB
of BRAM. Add `--wait-ready` when starting the uploader before a reset; omit it
when the ROM monitor is already waiting.

Uploads use CRC32-checked chunks of at most 4096 bytes. The monitor rejects
writes outside main RAM. Repeat a failed upload before requesting execution.
On a software or watchdog warm reset, a valid saved image can boot automatically
after the UART interrupt window. The EBBR launcher interrupts this countdown
when it sees `RAPT ready` and checks the replacement image before starting it.

## OpenSBI and Linux

Use DDR mode and a matching RV32/RV64 OpenSBI generic-platform `fw_payload.bin`,
linked at `0x80000000` and containing a kernel with an embedded initramfs.
Use this build's `board.dtb` for the board description. Build and load the DDR
configuration, then set `out` to its output directory before uploading:

```sh
python3 fpga/common/scripts/upload.py --port /dev/ttyUSB1 \
  --image "0x80000000:/path/to/fw_payload.bin" \
  --image "0x83f00000:$out/board.dtb" \
  --entry 0x80000000 --dtb 0x83f00000 --console
```

Keep the firmware/kernel image and DTB within main RAM and non-overlapping;
choose another DTB address if the image extends into `0x83f00000`. The uploader
rejects overlapping supplied files. The ROM executes `fence rw,rw` and `fence.i`,
then enters M-mode with `a0=0`, `a1=DTB`, `satp=0` and interrupts disabled.

Default boot arguments are `console=ttyS0,115200 earlycon=sbi`. For different
arguments, copy `board.dts`, edit the copy and compile it with `dtc -I dts -O dtb`;
upload that DTB instead. UART transfer of large images is slow at 115200 baud.

## Verification and troubleshooting

These targets describe what to check for the selected configuration; they do
not certify any preset, clock target or physical board in advance.

| Target | Scope |
|---|---|
| `prepare` | Generate firmware, DTB and an immutable RTL/configuration snapshot |
| `lint` | Verilator checks of the SoC |
| `test` | Host tools, pin/map consistency, UART and AXI regressions |
| `sim` | CPU/ROM serial upload, CRC/range rejection, RAM test and payload execution |
| `ip-check` | Elaborate the board top with generated MIG and AXI IP |
| `peripheral-synth` | Synthesize router, local memories and UART; check BRAM inference |
| `synth` | Whole-board synthesis and estimated resource/timing reports |
| `build` | Full implementation, routed setup/hold and clock/I/O constraint checks, DRC and bitstream |

For example, run the functional matrix with a selected preset:

```sh
for xlen in 32 64; do
  for memory in bram ddr; do
    make -C fpga/rk-xcku5p-f test sim \
      XLEN="$xlen" MEMORY="$memory" RAPT_CONFIG=small
  done
done
```

DDR simulation uses a delayed AXI RAM model, not a physical DDR model. For a
focused boot waveform, run `make -C fpga/rk-xcku5p-f sim XLEN=64 MEMORY=ddr TRACE=1`.
Review `timing_summary.rpt`, `check_timing.rpt`, `cdc.rpt`, `drc.rpt` and
`utilization.rpt` for the exact source/configuration in `manifest.json`.
The output directory also contains `index.html` for browsing all Vivado
reports and `README.md` with synthesis and implementation resource tables.
The `synth` and `build` actions regenerate both summaries, including
partial reports after a failed Vivado run.
Peripheral synthesis excludes the CPU and board clock/DDR infrastructure.
A passing build gate does not establish CDC sign-off, DDR calibration or
successful software execution on the physical board.

- **No serial banner:** check power, UART device and 115200 8N1 settings. In DDR
  mode, check DDR-ready first: the CPU is held in reset until calibration.
- **DDR-ready stays low:** check reference clocks, reset, fitted memory part,
  pinout and MIG configuration; use BRAM mode to isolate UART/CPU bring-up.
- **Upload errors:** close competing serial clients, check addresses and RAM
  size, then retry the upload before executing it.
- **`load` rejects the build:** use matching options and rebuild after source
  changes. Use `refresh-software` only when its byte-identical hardware check passes.
