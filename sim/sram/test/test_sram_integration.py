#!/usr/bin/env python3
"""Self-consistency tests for the OpenRAM SRAM integration.

These tests do *not* require yosys, slang, OpenRAM, or a PDK. They verify
the *contract* between the four pieces of the integration:

    1. sim/sram/configs/*.py            - macro shape definitions
    2. sim/sram/wrappers/rapt_sram_blackbox.v - Yosys blackbox declarations
    3. sim/sram/scripts/gen_stub_lib.py - placeholder Liberty/Verilog
    4. rtl/sram/rapt_sram_1rw.sv      - RTL macro instantiations

If any of these drift out of sync (port width changes, missing pin,
shape removed from one file but not another), STA would either fail to
elaborate or silently mis-map. These tests catch that.

All macros are single-port (1RW) — the shape the RTL instantiates.

Run as:
  python3 test_sram_integration.py
or via:
    make -C sim/sram test

Exit code 0 = all pass; 1 = at least one failure.
"""
from __future__ import annotations

import math
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SRAM = HERE.parent
RAPTOR = SRAM.parent.parent

# (macro_name, depth, data_width, write_size)
SHAPES = [
    ("rapt_openram_1rw_2x32", 2, 32, 8),
    ("rapt_openram_1rw_8x32", 8, 32, 8),
    ("rapt_openram_1rw_32x32", 32, 32, 8),
    ("rapt_openram_1rw_64x32", 64, 32, 8),
    ("rapt_openram_1rw_16x32", 16, 32, 8),
    ("rapt_openram_1rw_16x64", 16, 64, 8),
    ("rapt_openram_1rw_2x64", 2, 64, 8),
    ("rapt_openram_1rw_4x64", 4, 64, 8),
    ("rapt_openram_1rw_8x64", 8, 64, 8),
    ("rapt_openram_1rw_32x64", 32, 64, 8),
    ("rapt_openram_1rw_64x64", 64, 64, 8),
    ("rapt_openram_1rw_128x64", 128, 64, 8),
    ("rapt_openram_1rw_256x64", 256, 64, 8),
    ("rapt_openram_1rw_512x64", 512, 64, 8),
    ("rapt_openram_1rw_512x32", 512, 32, 8),
    ("rapt_openram_1rw_512x22", 512, 22, 22),
    ("rapt_openram_1rw_1024x22", 1024, 22, 22),
    ("rapt_openram_1rw_1024x32", 1024, 32, 8),
    ("rapt_openram_1rw_1024x64", 1024, 64, 8),
    ("rapt_openram_1rw_2x128", 2, 128, 8),
    ("rapt_openram_1rw_8x128", 8, 128, 8),
    ("rapt_openram_1rw_16x128", 16, 128, 8),
    ("rapt_openram_1rw_32x128", 32, 128, 8),
    ("rapt_openram_1rw_64x128", 64, 128, 8),
    ("rapt_openram_1rw_512x128", 512, 128, 8),
    ("rapt_openram_1rw_1024x128", 1024, 128, 8),
    ("rapt_openram_1rw_2048x32", 2048, 32, 8),
    ("rapt_openram_1rw_2048x64", 2048, 64, 8),
    ("rapt_openram_1rw_4096x64", 4096, 64, 8),
]

BLACKBOX_V = SRAM / "wrappers" / "rapt_sram_blackbox.v"
STUB_GEN   = SRAM / "scripts" / "gen_stub_lib.py"
RTL_SRAM   = RAPTOR / "rtl" / "sram" / "rapt_sram_1rw.sv"
CONFIG_DIR = Path(os.environ.get("SRAM_TEST_CONFIG_DIR", SRAM / "build/sky130/configs"))


# ---------------------------------------------------------------------------
# Tiny test harness (so we don't need pytest as a dep).
# ---------------------------------------------------------------------------
_failures: list[str] = []
_passes = 0


def check(cond: bool, msg: str) -> None:
    global _passes
    if cond:
        _passes += 1
        print(f"  PASS  {msg}")
    else:
        _failures.append(msg)
        print(f"  FAIL  {msg}")


def section(title: str) -> None:
    print(f"\n=== {title} ===")


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def addr_width(depth: int) -> int:
    return max(1, math.ceil(math.log2(depth)))


def read(path: Path) -> str:
    return path.read_text()


# ---------------------------------------------------------------------------
# 1. Configs declare the right shapes
# ---------------------------------------------------------------------------
def test_configs():
    section("Generated OpenRAM configs")
    subprocess.run(["make", "-C", str(SRAM), "configs", f"BUILD_DIR={CONFIG_DIR.parent}"],
                   check=True,
                   stdout=subprocess.DEVNULL)
    for name, depth, width, ws in SHAPES:
        # rapt_openram_1rw_32x32 -> rapt_sram_32x32_1rw_sky130.py
        shape = name.replace("rapt_openram_1rw_", "")
        cfg = CONFIG_DIR / f"rapt_sram_{shape}_1rw_sky130.py"
        check(cfg.is_file(), f"config exists: {cfg.name}")
        if not cfg.is_file():
            continue
        text = read(cfg)
        check(f"word_size  = {width}" in text or f"word_size = {width}" in text,
              f"{cfg.name} declares word_size={width}")
        check(f"num_words  = {depth}" in text or f"num_words = {depth}" in text,
              f"{cfg.name} declares num_words={depth}")
        check(f"write_size = {ws}" in text or f"write_size = {ws}" in text,
              f"{cfg.name} declares write_size={ws}")
        check('ports_human  = "1rw"' in text,
              f"{cfg.name} declares ports_human=\"1rw\"")


# ---------------------------------------------------------------------------
# 2. Blackbox Verilog has one module per shape with the right ports
# ---------------------------------------------------------------------------
def test_blackbox():
    section("Blackbox Verilog (rapt_sram_blackbox.v)")
    check(BLACKBOX_V.is_file(), f"blackbox file exists: {BLACKBOX_V.name}")
    if not BLACKBOX_V.is_file():
        return
    text = read(BLACKBOX_V)
    for name, depth, width, ws in SHAPES:
        aw = addr_width(depth)
        bytes_ = width // ws
        # Find the module body
        mod_re = re.compile(
            rf"\(\*\s*blackbox\s*\*\)\s*module\s+{re.escape(name)}\s*\((.*?)\)\s*;",
            re.DOTALL,
        )
        m = mod_re.search(text)
        check(m is not None, f"{name}: (* blackbox *) module declaration present")
        if not m:
            continue
        body = m.group(1)
        # Required port widths for the single shared read/write port.
        port_specs = [
            ("ctrl", 16),
            ("clk0", None),
            ("csb0", None),
            ("web0", None),
            ("wmask0", bytes_),
            ("addr0", aw),
            ("din0", width),
            ("dout0", width),
        ]
        for port, expect_w in port_specs:
            if expect_w is None:
                check(re.search(rf"\b{port}\b", body) is not None,
                      f"{name}: scalar port `{port}` present")
            else:
                wre = re.search(rf"\[\s*(\d+)\s*:\s*0\s*\]\s+{port}\b", body)
                check(wre is not None,
                      f"{name}: bus port `{port}[{expect_w-1}:0]` present")
                if wre:
                    actual = int(wre.group(1)) + 1
                    check(actual == expect_w,
                          f"{name}: `{port}` width = {expect_w} (got {actual})")


# ---------------------------------------------------------------------------
# 3. RTL macro path instantiates each shape correctly
# ---------------------------------------------------------------------------
def test_rtl_macro_path():
    section("RTL macro path (rapt_sram_1rw.sv)")
    check(RTL_SRAM.is_file(), f"RTL file exists: {RTL_SRAM.name}")
    if not RTL_SRAM.is_file():
        return
    text = read(RTL_SRAM)
    check("`ifdef RAPT_USE_SRAM_MACRO" in text,
          "macro path guarded by RAPT_USE_SRAM_MACRO")
    for name, depth, width, _ in SHAPES:
        # Find instantiation of this macro
        inst_re = re.compile(rf"{re.escape(name)}\s+\w+\s*\((.*?)\);", re.DOTALL)
        m = inst_re.search(text)
        check(m is not None, f"{name}: instantiated in generate-if cascade")
        if not m:
            continue
        body = m.group(1)
        for pin in ("ctrl", "clk0", "csb0", "web0", "wmask0", "addr0", "din0", "dout0"):
            check(re.search(rf"\.{pin}\s*\(", body) is not None,
                  f"{name}: port `.{pin}(...)` connected")
        # Verify the generate-if guard matches the shape
        guard_re = re.compile(
            rf"DEPTH\s*==\s*{depth}\s*&&\s*DATA_WIDTH\s*==\s*{width}.*?{re.escape(name)}",
            re.DOTALL,
        )
        check(guard_re.search(text) is not None,
              f"{name}: guarded by DEPTH=={depth} && DATA_WIDTH=={width}")
        check("g_unsupported" in text and "rapt_unsupported_sram_shape" in text,
                    "unsupported (DEPTH,WIDTH) fails hierarchy checking in macro mode")


# ---------------------------------------------------------------------------
# 4. Stub generator produces parseable Liberty with required arcs
# ---------------------------------------------------------------------------
def test_stub_lib():
    section("Stub Liberty (.lib) generated by gen_stub_lib.py")
    check(STUB_GEN.is_file(), f"generator exists: {STUB_GEN.name}")
    if not STUB_GEN.is_file():
        return
    out = Path(os.environ.get("SRAM_TEST_BUILD_DIR", HERE / "_tmp_libs"))
    out.mkdir(parents=True, exist_ok=True)
    for name, depth, width, ws in SHAPES:
        macro_dir = out / name
        rc = subprocess.run(
            [sys.executable, str(STUB_GEN), name,
             str(depth), str(width), str(ws), str(macro_dir)],
            capture_output=True, text=True,
        )
        check(rc.returncode == 0,
              f"{name}: gen_stub_lib.py exits 0 (stderr: {rc.stderr.strip()[:80]})")
        if rc.returncode != 0:
            continue
        lib = macro_dir / f"{name}.lib"
        check(lib.is_file(), f"{name}: .lib produced")
        v = macro_dir / f"{name}.v"
        check(v.is_file(), f"{name}: .v produced")
        if not lib.is_file():
            continue
        text = read(lib)
        # Mandatory liberty constructs (single shared port).
        markers = [
            (f"library ({name})", "library() header"),
            (f"cell ({name})", "cell() block"),
            ("is_macro_cell : true", "is_macro_cell"),
            ("dont_touch : true", "dont_touch"),
            ("delay_model              : table_lookup", "delay_model"),
            ("pin (clk0)", "pin(clk0)"),
            ("pin (csb0)", "pin(csb0)"),
            ("pin (web0)", "pin(web0)"),
            ("bus (ctrl)", "bus(ctrl)"),
            ("bus (wmask0)", "bus(wmask0)"),
            ("bus (addr0)", "bus(addr0)"),
            ("bus (din0)", "bus(din0)"),
            ("bus (dout0)", "bus(dout0)"),
        ]
        for marker, label in markers:
            check(marker in text, f"{name}: {label} present")
        # Timing arcs: clk->Q on dout0 plus setup/hold on the five inputs
        check(text.count("timing_type : setup_rising") >= 5,
              f"{name}: >=5 setup arcs (csb0/web0/wmask0/addr0/din0)")
        check(text.count("timing_type : hold_rising") >= 5,
              f"{name}: >=5 hold arcs")
        check("timing_type : rising_edge" in text and "cell_rise" in text,
              f"{name}: clk0 -> dout0 propagation arc present")
        # Bus widths match
        aw = addr_width(depth)
        bytes_ = width // ws
        # bus name -> (Liberty type name, expected bit_width)
        bus_widths = {
            "ctrl":   ("ctrl_bus_t", 16),
            "wmask0": ("wmask0_bus_t", bytes_),
            "addr0":  ("addr0_bus_t",  aw),
            "din0":   ("data0_bus_t",  width),
            "dout0":  ("data0_bus_t",  width),
        }
        for bus, (typ, expect) in bus_widths.items():
            m = re.search(
                rf"type\s*\({typ}\)\s*\{{[^}}]*bit_width\s*:\s*(\d+)",
                text, re.DOTALL,
            )
            check(m is not None and int(m.group(1)) == expect,
                  f"{name}: bus({bus}) -> type({typ}) width = {expect}")
        # Area annotation positive and within an order of magnitude of expected
        m = re.search(r"\barea\s*:\s*([\d.]+)", text)
        check(m is not None and float(m.group(1)) > 0,
              f"{name}: area annotation present and > 0")
        if m:
            expected = depth * width * 2.0
            actual = float(m.group(1))
            check(0.4 * expected <= actual <= 2.0 * expected,
                  f"{name}: area ~ depth*width*2.0*scale "
                  f"({expected:.0f}, got {actual:.0f})")


# ---------------------------------------------------------------------------
# 5. Cross-consistency: blackbox port widths match config + RTL guard
# ---------------------------------------------------------------------------
def test_cross_consistency():
    section("Cross-file consistency")
    # Every shape in SHAPES must be referenced by all four artefacts.
    if BLACKBOX_V.is_file():
        bb = read(BLACKBOX_V)
    else:
        bb = ""
    if RTL_SRAM.is_file():
        rtl = read(RTL_SRAM)
    else:
        rtl = ""
    for name, _, _, _ in SHAPES:
        in_bb = name in bb
        in_rtl = name in rtl
        shape = name.replace("rapt_openram_1rw_", "")
        in_cfg = (CONFIG_DIR / f"rapt_sram_{shape}_1rw_sky130.py").is_file()
        check(in_bb and in_rtl and in_cfg,
              f"{name}: appears in blackbox V, RTL, and configs")

    # No orphan macro names in blackbox V (declared but never instantiated)
    declared = set(re.findall(r"module\s+(rapt_openram_1rw_\w+)\s*\(", bb))
    expected = {n for n, *_ in SHAPES}
    check(declared == expected,
          f"blackbox V module set == expected set "
          f"(extra={declared - expected}, missing={expected - declared})")

    # Keep the build/library lists and the current default cache geometry in
    # this contract: matching obsolete lists alone would miss a new bank size.
    makefile = read(SRAM / "Makefile")
    for name, depth, width, ws in SHAPES:
        check(f"{name},{depth},{width},{ws}" in makefile,
              f"{name}: registered for stub generation")
        config = name.replace("rapt_openram_1rw_", "rapt_sram_") + "_1rw"
        check(config in makefile, f"{name}: registered for macro/library generation")
    preset = read(RAPTOR / "rtl/configs/default/rapt_config.svh")
    sets = re.search(r"`define\s+RAPT_L1I_LEN\s+(\d+)", preset)
    line_bytes = re.search(r"`define\s+RAPT_CACHE_LINE_BYTES\s+(\d+)", preset)
    check(sets is not None, "default L1I set geometry found")
    check(line_bytes is not None, "default L1I byte line geometry found")
    if sets and line_bytes:
        depth = 1 << int(sets.group(1))
        # rapt_l1i_data groups four 32-bit words per bank for lines >= 32 B.
        # Smaller lines retain independently addressed word banks.
        width = 128 if int(line_bytes.group(1)) >= 32 else 32
        check(f"rapt_openram_1rw_{depth}x{width}" in expected,
              f"default L1I {depth}x{width} data banks have a macro")
    # Diagonal banks contain 64-bit chunks. Partial way groups compact
    # chunk rows modulo min(ways, chunks), with no unreachable macro rows.
    for config in (RAPTOR / "rtl/configs").glob("*/rapt_config.svh"):
        text = read(config)
        geometry = {}
        for macro in ("RAPT_L1D_LEN", "RAPT_CACHE_LINE_BYTES", "RAPT_L1D_N_WAYS"):
            match = re.search(rf"`define\s+{macro}\s+(\d+)", text)
            check(bool(match), f"{config.parent.name} {macro} geometry found")
            if match:
                geometry[macro] = int(match.group(1))
        if len(geometry) != 3:
            continue
        chunks = geometry["RAPT_CACHE_LINE_BYTES"] // 8
        for ways in (1, 2, 4, 8, 16, 32):
            depth = (1 << geometry["RAPT_L1D_LEN"]) * min(ways, chunks)
            check(f"rapt_openram_1rw_{depth}x64" in expected,
                  f"{config.parent.name} ways={ways} L1D {depth}x64 has a macro")


def test_predictor_banks():
    section("BPU simple dual-port banks")
    rtl = read(RTL_SRAM.with_name("rapt_sram_1r1w.sv"))
    bb = read(BLACKBOX_V)
    makefile = read(SRAM / "Makefile")
    libs = subprocess.check_output(
        ["make", "--no-print-directory", "-s", "-C", str(SRAM), "print-libs"], text=True
    ).split()
    # Narrow BTBs, the two ITT widths, production ways and the standalone
    # two-way BTB all use byte-aligned macros with full-word writes.
    shapes = [(8, 64), (32, 64), (32, 80), (128, 32), (128, 48), (128, 64), (256, 64)]
    for depth, width in shapes:
        name = f"rapt_openram_1r1w_{depth}x{width}"
        check(f"{name},{depth},{width},8" in makefile, f"{name}: stub geometry")
        check(any(Path(lib).stem == name for lib in libs), f"{name}: Liberty list")
        guard = rf"DEPTH == {depth} && DATA_WIDTH == {width}\) begin : \w+\s+{name}\s+"
        check(bool(re.search(guard, rtl)), f"{name}: wrapper selection")
        decl = re.search(rf"module\s+{name}\s*\((.*?)\);", bb, re.S)
        check(bool(decl), f"{name}: blackbox declaration")
        if decl:
            buses = {"ctrl": 16, "wmask0": width // 8, "addr0": addr_width(depth),
                     "addr1": addr_width(depth), "din0": width, "dout1": width}
            for pin, bits in buses.items():
                check(bool(re.search(rf"\[{bits - 1}:0\]\s+{pin}\b", decl[1])),
                      f"{name}: {pin} width {bits}")


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
def main() -> int:
    print(f"raptor-chip SRAM integration tests (root: {RAPTOR})")
    test_configs()
    test_blackbox()
    test_rtl_macro_path()
    test_stub_lib()
    test_cross_consistency()
    test_predictor_banks()
    print()
    print(f"Results: {_passes} passed, {len(_failures)} failed")
    for f in _failures:
        print(f"  FAILED: {f}")
    return 0 if not _failures else 1


if __name__ == "__main__":
    sys.exit(main())
