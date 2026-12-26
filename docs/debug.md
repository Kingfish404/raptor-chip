# RISC-V external debug

The cluster exposes a five-bit JTAG TAP and a seven-bit DMI address. The TAP
resets to IDCODE `0x10001913`. DTMCS reports version 1, and DMSTATUS reports
version 3. Unrecognized instructions select the one-bit BYPASS register.
A failed DMI request or an early scan while a request is pending is sticky.
Write DTMCS bit 16 to clear the status or bit 17 to reset the transport.
The sampled TAP uses one system-clock `tck_en` pulse per rising TCK edge.
The DTM asserts `tdo_oe` during Shift-IR and Shift-DR.

## Simulator and GDB

Build and start the cluster remote-bitbang server from the repository root.

```sh
make -C verification/jtag openocd-server
```

In separate terminals, start OpenOCD and connect a RISC-V GDB.

```sh
openocd -f verification/jtag/openocd_rbb.cfg
riscv64-unknown-elf-gdb program.elf -ex 'target extended-remote localhost:3333'
```

OpenOCD defaults to loopback port 9824 for bitbang and 3333 for GDB.
Pass `XLEN=64` to `openocd-server` for an RV64 simulator. The default is RV32.
Set `JTAG_PORT` on the simulator and pass `-c 'set RAPT_JTAG_PORT 9825'`
before the configuration file to use port 9825. In GDB, use `monitor reset halt`,
`load`, `set $pc = _start`, `hbreak function`, `continue` and `stepi`.
For additional harts, declare an OpenOCD RISC-V target per hart with its
`-coreid` on the same `-chain-position` before `init`.

The chip fixture exercises the sampled pins and the octal board link.
These targets build it and run OpenOCD automatically.

```sh
make -C verification/jtag debug-v1-rv32 debug-v1-rv64 debug-v1-l2 debug-v1-nofp bscan-unit
make -C verification/jtag debug-v1-smp-rv32 debug-v1-smp-rv64
make -C verification/jtag openocd-trigger-rv32 openocd-sba-rv32 RAPT_CONFIG=middle
make -C verification/jtag openocd-trigger-rv64 openocd-sba-rv64 RAPT_CONFIG=middle
make -C verification/jtag gdb-step SBA_XLEN=64 RAPT_CONFIG=middle RISCV_GDB=riscv64-elf-gdb
```

The formal suites check DMI, abstract memory, bus ownership, reset and precise
trigger entry. From the repository root, generate the decoders and run the suites.

```sh
make verilog
python3 verification/scripts/debug_contract.py --output /tmp/raptor-debug-contract --timeout 1200
(cd verification/formal && ./sby -f dtm.sby && ./sby -f dm_debug.sby)
(cd verification/formal && ./sby -f debug_trigger_decode.sby)
```

## KU5P and KU15P USER4

Set `WITH_JTAG_DEBUG=1` when building the native board. The default is 0.
The board TAP transports the inner RISC-V TAP through a USER4 BSCANE2 instance.
Reserve USER4 for debug. The adapter uses the OpenOCD data-register tunnel
with a five-bit inner IR. Keep adapter TCK at or below the core clock divided
by 128. The configuration starts at 100 kHz.

```sh
make -C fpga/rk-xcku5p-f build WITH_JTAG_DEBUG=1
make -C fpga/mlk-cu08-ku15p build WITH_JTAG_DEBUG=1
openocd -f interface/ftdi/digilent-hs2.cfg -c 'set CHIP XCKU5P' \
    -f verification/jtag/openocd_bscan.cfg
```

Use the interface file for the connected cable. Set `CHIP XCKU15P` on the KU15P
board. Connect GDB to the resulting RISC-V target as above.

## Register and memory access

Select one of the cluster's 1 to 16 harts with `dmcontrol.hartsel`.
Each hart retains its own DPC, DCSR,
scratch registers and reset-halt request. A resume applies the selected hart's
DPC, privilege and virtualization mode. DCSR supports step, stepie, stopcount,
stoptime and the M/S/U ebreak enables. The shared timer freezes when every hart
requests a time stop.
Halt causes 1 through 5 identify ebreak, trigger, halt request, single step and
reset-halt, respectively. A trigger or enabled ebreak leaves DPC at the
instruction. A normal single step leaves DPC at its successor.

Access Register transfers use the committed integer or floating-point registers
and the implemented live CSR bank, including machine, supervisor and PMU CSRs.
The floating-point file supports 64-bit transfers on RV32 and RV64 when enabled.
A 32-bit FPR write NaN-boxes the result. CSR writes use the core's WARL rules.
Vector-enabled presets expose the read-only `vlenb` CSR during OpenOCD discovery.
An unsupported CSR or disabled FPR returns `cmderr=2`, including nonexistent
registers for which the specification calls for exception error 3. Set `aarpostincrement`
to advance the register number. `abstractauto.autoexecdata` repeats the saved
command on access to selected data words.

| Physical Access Memory argument | RV32 | RV64 |
| --- | --- | --- |
| Value, least-significant word first | data0 | data0, data1 |
| Address, least-significant word first | data1 | data2, data3 |
| Transfer sizes in bytes | 1, 2, 4 | 1, 2, 4, 8 |

Access Memory requires a halted hart and a naturally aligned physical address.
Unsupported sizes and virtual addressing return `cmderr=2`, a running hart
returns 4, and a misaligned or failed bus access returns 5. Poll `abstractcs.busy`
before reading data or clearing a sticky error. A successful command with
`aampostincrement` advances the address by the transfer size.

SBA supports the same sizes and can access a running or reset hart's system bus.
Poll `sbcs.sbbusy` before accessing the data/address registers. The DM
serializes SBA and abstract memory. Cacheable abstract reads and writes use
the selected hart's L1D, including its shared-L2 and peer-coherence path.
Debugger stores are write-through. Resume invalidates L1I for instruction patches.
Device accesses use the same AXI master as SBA. Physical commands report
`abstractcs.relaxedpriv=1`. Accepted requests drain across reset and
deactivation. SBA bypasses the caches. Use Access Memory to inspect dirty
cache lines or to change values that resumed software will read. The supplied
OpenOCD configurations prefer Access Memory. In GDB, use
`monitor riscv set_mem_access sysbus` for a bus-only session.

Each hart implements two `mcontrol6` execute triggers. Program `tselect` with
0 or 1, write an exact virtual PC to `tdata2`, and set type 6, execute and the
desired M/S/U bits in `tdata1`. Both triggers use debug action 1 and before
timing. They halt before the matching instruction can retire or issue an MMIO
access. Load/store address matching, trigger chaining, a program buffer and
virtual abstract memory are optional features outside this implementation.
