# sim/sram — OpenRAM integration

Build infrastructure that compiles real SRAM macros via [OpenRAM](https://github.com/VLSIDA/OpenRAM) for the cache data arrays under [rtl/core/memory/](../../rtl/core/memory/) and [rtl/uncore/l2cache/](../../rtl/uncore/l2cache/), and wires the resulting Verilog blackboxes + Liberty timing into the Yosys / OpenSTA flow used by [sim/Makefile](../Makefile) `sta`.

## Why

The default [rtl/sram/rapt_sram_1rw.sv](../../rtl/sram/rapt_sram_1rw.sv) uses the canonical clocked-read single-port RAM template. FPGA synthesis can infer block RAM from that model. Generic ASIC synthesis may still lower it to flops unless the technology flow maps inferred memories, so the OpenRAM path replaces it with characterised SRAM macros:

- **Realistic area** (6T SRAM bitcell ≈ 50–100× denser than a flop)
- **Realistic timing** (single-cycle synchronous read with `t_CQ` from `.lib`)
- **Realistic power** (active vs leakage modelled per macro)

See [SRAM validation](test/README.md) for the current integration and check scope.

## What gets generated

For the default config (see [rtl/configs/default/rapt_config.svh](../../rtl/configs/default/rapt_config.svh)):

| Shape (depth × width) | Use site                        | Instances                                    |
| --------------------- | ------------------------------- | -------------------------------------------- |
| `64 × 128` | `rapt_l1i_data.sv` quad-word banks (RV32/RV64) | 4 ways × 4 banks = 16 |
| `256 × 64` | `rapt_l1d_data.sv` diagonal banks (RV32/RV64) | 8 banks; four-way row compaction |

L1I lines with at least eight 32-bit words use 128-bit banks; smaller-line
presets retain independently addressed 32-bit word banks. L1D always uses
64-bit chunks, independently of `RAPT_CACHE_SRAMLEN`. At 64 sets and 64-byte
lines, eight-way L1D uses eight `512 × 64` banks and sixteen-way uses sixteen.
See [L1D geometry and replacement](../../docs/uarch.md#optional-l1d-capacities).

The OpenRAM config list builds single-port (1RW) memories. The eight-way L2
forwarded-write journal uses two 256 × 64 banks. A hit blocks new transactions
until the outer response, so append and replay share one port per bank.
Reads register on the rising edge. Outputs hold during writes and idle cycles.

The 512-set and 1,024-set L2 configurations use one full-word 22-bit directory
macro per way. Each 64-bit data bank uses two or four 4,096-row macros. A
registered segment selector holds the read result across writes and idle cycles.

Pending L2 invalidation tags use one 512 × 18 or 1,024 × 18 dual-port memory.
Port A writes a new set or reads a duplicate for comparison. Port B reads a
pending set for the scan and holds that tag through completion. Both ports may
read the same row. The 2RW models are stubs. A physical implementation needs a
matching memory with at least one read/write port and one independent read port.
Run `make -C sim/sram/test macro-cbo` to check both tag depths with the generated
functional models.

The standalone `rapt_fpr` leaf uses a separate
[two-port synchronous wrapper](../../rtl/sram/rapt_sram_2rw.sv) and two 32 × 64
replicas. Its historical Vivado 2025.2 RV64/100 MHz OOC result inferred four
RAMB36E2 and no LUTRAM. The integrated core uses `rapt_fp_registers`, a
64 × 64 physical register file with speculative and committed maps. On FPGA, loads and scalar
arithmetic write separate LUTRAM banks. Serialized vector-to-FPR moves share the arithmetic
bank. A last-writer table selects the bank for each physical name.
`RAPT_USE_SRAM_MACRO` replaces 1RW arrays. ASIC mapping of the 2RW wrapper requires a matching
macro and timing model.

Each shape becomes one OpenRAM-compiled macro under `build/<PLATFORM>/macro/<openram_name>/` with the standard OpenRAM artefacts:

- `<name>.v` — behavioural + functional Verilog (also serves as blackbox for synth)
- `<name>.lib` — Liberty timing/power for OpenSTA
- `<name>.lef` — abstract LEF for PnR
- `<name>.gds` — physical layout
- `<name>.sp` — SPICE netlist

## Workflow

```shell
# 1. print setup guidance, then install the listed dependencies separately
make -C sim/sram setup

# 2. generate macros for default config (sky130 PDK)
make -C sim/sram all PLATFORM=sky130

# 3. run STA with real SRAM macros in the loop
make -C sim sta MEMORY=sram STA_PLATFORM=sky130hd SRAM_PLATFORM=sky130 CLK_FREQ_MHZ=50
```

The `sta MEMORY=sram` target defines `RAPT_USE_SRAM_MACRO`, so [rapt_sram_1rw.sv](../../rtl/sram/rapt_sram_1rw.sv) instantiates the OpenRAM blackbox declared in [wrappers/rapt_sram_blackbox.v](wrappers/rapt_sram_blackbox.v) instead of the flop array. Yosys then leaves the macros as blackboxes; OpenSTA picks up the OpenRAM-produced `.lib` files and reports real cache timing.

With `RAPT_USE_SRAM_MACRO`, unregistered shapes intentionally fail elaboration through `rapt_unsupported_sram_shape`; add the matching macro contract rather than hiding the error with another blackbox. Without this define, the wrapper uses its synchronous behavioral model. Generated placeholder Liberty files allow flow checks but do not constitute characterized SRAM timing. `sta` automatically calls `sram-ensure-libs`; if any selected macro library is missing, it generates the complete placeholder set in that platform directory. Keep characterized sets complete and separate from placeholder sets. The standalone OpenRAM compiler defaults to `PLATFORM=sky130`, while whole-core STA defaults to NanGate45 and normalizes `sky130` to `sky130hd`; explicitly pass `SRAM_PLATFORM=sky130` to use the compiled Sky130 set above.

`stubs` also writes the `.ok` stamps used by `all`. To replace placeholders with characterized macros, use a fresh platform output directory or deliberately remove the placeholder set with `make -C sim/sram clean PLATFORM=sky130` before running `all PLATFORM=sky130`. Cleaning removes that platform's macro artifacts.

## Adding a new shape

1. Add the shape to `CONFIGS` in [Makefile](Makefile). `make configs` generates
   each Python config under `build/<PLATFORM>/configs/` using
   [the template](configs/sram_config.py.in) and the platform's common settings.
2. Add a matching blackbox stub to [wrappers/rapt_sram_blackbox.v](wrappers/rapt_sram_blackbox.v).
3. Extend the generate-if cascade in [rtl/sram/rapt_sram_1rw.sv](../../rtl/sram/rapt_sram_1rw.sv) under `` `ifdef RAPT_USE_SRAM_MACRO ``.
4. Register the shape in `CONFIGS` and `STUB_SHAPES` in `Makefile`, and in `test/test_sram_integration.py`. Run `make -C sim/sram test` to check the registrations and default L1I/L1D geometry.
5. `make -C sim/sram all` to compile the new macro.
