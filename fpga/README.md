# FPGA support

- [Arty A7-100T](arty-a7-t100/README.md) uses LiteX with DDR3, MII Ethernet,
  sampled CPU JTAG, serial Linux and netboot. `PLATFORM=octal` selects the
  octal-link fixture and `PLATFORM=jesd` selects the native Profile 1 fixture.
- [MLK-CU08-KU15P](mlk-cu08-ku15p/README.md) supports RV32/RV64, BRAM or DDR4
  MIG, the RAPT UART loader and independent CM005 A/B forwarding.
- [RK-XCKU5P-F V1.2](rk-xcku5p-f/README.md) supports RV32/RV64, BRAM or
  32-bit DDR4, the RAPT UART loader and an onboard gigabit PHY.
- [LiteX](litex/README.md) supports Arty A7-100T, Tang Mega 138K Pro,
  MLK-CU07-KU15P, MLK-CU08-KU15P, RK-XCKU5P-F, ALINX AXAU15 and Xilinx VCU118.
- [Out-of-context analysis](ooc/README.md): module/composition synthesis flows.
- [25-signal chip emulation](chip25/README.md): the actual chip wrapper with a
  shared synthesizable xSPI Flash slave, CU08 KU15P build and pin JTAG simulation;
  [Arty bring-up](arty-a7-t100/CHIP25.md) uses the external Flash.

`common/` contains platform RTL, firmware, UART tools and the shared RTL
exporter. Board builds and the LiteX integration share CPU sources and preset
definitions. CU08 and RK addresses come from `rtl/configs/memory_map.json`.

Run `make -C fpga/<board> help` for targets and variables, for example
`make -C fpga/rk-xcku5p-f build XLEN=32 MEMORY=bram`. From the repository root,
`make fpga-<target> FPGA_BOARD=<board>` runs the same target (CU08 by default)
and uses the board's preset unless `RAPT_CONFIG` is given. CU08 and RK default
to RV64, preset `small`, DDR4 and 50 MHz. CU08 also defaults to
`CM005_BRIDGE=1`, which requires at least 50 MHz.

## Choosing a boot path and preset

For [stock Ubuntu EBBR](../docs/ebbr.md#boot-a-configured-single-hart-board),
run `ubuntu-ebbr-boot` in the native CU08 or RK directory with the archive for
the configured RV64 single-hart design. CU08 maps 4 GiB and uses UDP RQIO.
RK maps 2 GiB and uses raw Ethernet RQIO. Enable `QEMU_BRIDGE=1` at build
time on RK. Both require vectors, coherent DMA and VirtIO-Net.

For [LiteX BIOS netboot](litex/NETBOOT.md), run `fpga-netboot-rv32-build` or
`fpga-netboot-rv64-build` in `fpga/litex`. Select `FPGA_BOARD=mlk_cu08_ku15p`
(default), `rk_xcku5p_f` or `arty_a7_t100`. LiteX maps 2 GiB on both KU targets.

`RAPT_CONFIG` selects a [processor preset](../rtl/configs/). RV32 Linux uses
Sv32. RV64 Linux trees advertise Sv48, with Sv39 also supported by the core.
The boards use the preset's Store-Set Lite memory dependence predictor (MDP)
settings. Check device fit and routed timing separately for each configuration.

| Preset | Decode width | MDP entries | Typical use |
| --- | --- | --- | --- |
| `small` | 1 | 0 | Compact single-hart bring-up |
| `small-smp2` | 1 per hart | 0 | Dual-hart RK Alpine |
| `default` | 2 | 32 | Single-hart vector Linux |
| `default-w4` | 4 | 32 | Wider single-hart core |
| `default-w4-l2` | 4 | 32 | Wider core with 512 KiB, 8-way L2 |

## Build reports

Run synthesis and evaluation on a host with the required Vivado installation.
Verify the intended source revision, generated decoders, and dependencies before
each run; use separate output directories per configuration. Keep large
checkpoints on the build host and archive reports, logs, and input manifests
outside the source tree. Record the exact preset, XLEN, memory, clock constraints,
tool version, source fingerprint, and build stage. A synthesis report alone
does not establish routed timing closure or hardware operation.

CU08 and RK `synth` and `build` outputs contain `index.html` with the
Vivado reports and `README.md` with synthesis resources, implementation
resources when available, and timing status. Use `make -C fpga/<board> info` with the
same board and configuration to find the output directory. LiteX Vivado builds
place the same two files in `soc/gateware/`; the matching
`fpga-netboot-rv64-reports` target regenerates them without rebuilding the
bitstream. To summarize a Vivado report directory, run:

```sh
python3 fpga/common/scripts/vivado_reports_index.py PATH_TO_REPORT_DIRECTORY
```

The summaries label synthesis, placement, and routing separately. A validated
loadable build requires a matching board `result.json` or LiteX bitstream stamp.
