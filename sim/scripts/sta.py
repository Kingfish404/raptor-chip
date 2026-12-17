#!/usr/bin/env python3
"""Run the existing Yosys/OpenSTA flow in an isolated workspace with an explicit memory model."""
import argparse
import os
from pathlib import Path
import re
import subprocess


ABC_SCRIPTS = {
    "default": "",
    # Bounded FRAIG + AIG rewriting + modern &nf Liberty mapping and delay-
    # targeted sizing: avoids SAT/legacy-map stalls on large SoC netlists.
    "fast": (
        "+strash;&get,-n;&fraig,-x;&put;dc2;"
        "&get,-n;&nf,{D};&put;buffer;upsize,{D};dnsize,{D};stime,-p;"
    ),
}

SYNTH_WRAPPER = """proc synth {args} {
    yosys memory_collect
    if {[info exists ::env(SYNTH_GENERIC_ABC)] && $::env(SYNTH_GENERIC_ABC) eq "0"} {
        lappend args -noabc
    }
    # Skip Yosys fsm_extract/fsm_recode: works around Yosys 0.72 ConstEval crash
    # (YosysHQ/yosys#6676) on coupled FSMs (e.g. VLSU u_element -> u_memory) and
    # lets explicit RTL state encodings map directly through opt/techmap/ABC.
    if {[lsearch -exact $args -nofsm] < 0} {
        lappend args -nofsm
    }
    yosys synth {*}$args
}
proc insbuf {args} {
    # Collapse post-ABC wire aliases before inserting pass-through buffers so
    # internal $abc$ connections do not become hundreds of thousands of BUF cells.
    yosys opt_clean
    yosys insbuf {*}$args
}
if {[info exists ::env(STA_REPORT_ONLY)] && $::env(STA_REPORT_ONLY) eq "1"} {
    proc write_json {args} {}
    proc write_verilog {args} {
        if {[llength $args] > 0 && [string match "*.netlist.src.v" [lindex $args end]]} {
            return
        }
        yosys write_verilog {*}$args
    }
}
source $::env(RAPT_STA_BACKEND_YOSYS)
"""


def link_dependency(source: Path, target: Path) -> None:
    if not source.exists():
        raise SystemExit(f"Missing backend dependency: {source}; prepare STA dependencies first")
    if target.is_symlink() and target.resolve() == source.resolve():
        return
    if target.exists() or target.is_symlink():
        raise SystemExit(f"Refusing to replace existing workspace path: {target}")
    target.symlink_to(source, target_is_directory=source.is_dir())


def prepare(backend: Path, work: Path, platform: str) -> None:
    if not (backend / "platforms" / platform / "platform.mk").is_file():
        raise SystemExit(f"Unknown STA platform: {platform} (backend: {backend})")
    work.mkdir(parents=True, exist_ok=True)
    for name in ("Makefile", "scripts", "platforms", "third_party"):
        link_dependency(backend / name, work / name)
    synthesis = work / "synth-scripts"
    if synthesis.is_symlink():
        raise SystemExit(f"Refusing to replace existing workspace path: {synthesis}")
    synthesis.mkdir(exist_ok=True)
    for source in (backend / "scripts").iterdir():
        if source.name != "yosys.tcl":
            link_dependency(source, synthesis / source.name)
    wrapper = synthesis / "yosys.tcl"
    if wrapper.is_symlink():
        raise SystemExit(f"Refusing to replace existing workspace path: {wrapper}")
    if not wrapper.exists() or wrapper.read_text() != SYNTH_WRAPPER:
        wrapper.write_text(SYNTH_WRAPPER)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", type=Path, required=True)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--rtl", type=Path, required=True)
    parser.add_argument("--platform", required=True)
    parser.add_argument("--frequency", type=float, required=True)
    parser.add_argument("--memory", choices=("dff", "sram"), default="dff")
    parser.add_argument("--report-only", action="store_true",
                        help="skip large SDC/SDF/timing-model/JSON/src-netlist exports")
    parser.add_argument("--no-generic-abc", action="store_true",
                        help="pass -noabc to yosys synth before Liberty ABC mapping")
    parser.add_argument("--abc-script", choices=tuple(ABC_SCRIPTS), default="default",
                        help="Liberty ABC optimization script preset (default|fast)")
    parser.add_argument("--lib", action="append", type=Path, default=[])
    parser.add_argument("--detail", action="store_true")
    args = parser.parse_args()
    if not 0 < args.frequency < float("inf"):
        parser.error("frequency must be finite and positive")
    backend, work, rtl = args.backend.resolve(), args.work_dir.resolve(), args.rtl.resolve()
    if not rtl.is_file():
        parser.error(f"missing packed RTL: {rtl}")
    if args.memory == "dff" and args.lib:
        parser.error("DFF STA must not load SRAM macro libraries")
    if args.memory == "sram" and not args.lib:
        parser.error("SRAM STA requires explicit macro libraries")
    for lib in args.lib:
        if not lib.is_file():
            parser.error(f"missing SRAM library: {lib}")
    prepare(backend, work, args.platform)
    # Do not inherit outer Make command-line settings (especially BUILD_DIR,
    # RESULT_DIR, DESIGN, or EXTRA_LIB_FILES) into this independent backend.
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("MAKE") and k != "MFLAGS"}
    env["RAPT_STA_BACKEND_YOSYS"] = str(backend / "scripts/yosys.tcl")
    if args.report_only:
        env["STA_REPORT_ONLY"] = "1"
    else:
        env.pop("STA_REPORT_ONLY", None)
    if args.no_generic_abc:
        env["SYNTH_GENERIC_ABC"] = "0"
    else:
        env.pop("SYNTH_GENERIC_ABC", None)
    abc_script = ABC_SCRIPTS[args.abc_script]
    frequency = format(args.frequency, "g")
    print(f"{args.memory.upper()} STA workspace: {work}", flush=True)
    command = ["make", "-j1", "-C", str(work), "sta",
               *(["sta-detail"] if args.detail else []), "show",
               "DESIGN=rapt", f"PLATFORM={args.platform}",
               f"SCRIPT_DIR={work / 'synth-scripts'}",
               f"CLK_FREQ_MHZ={frequency}", f"RTL_FILES={rtl}",
               f"ABC_SCRIPT={abc_script}",
               f"EXTRA_LIB_FILES={' '.join(str(p.resolve()) for p in args.lib)}",
               "EXTRA_BLACKBOX_V_FILES=",
               f"SYNTH_HIERARCHICAL={int(args.memory == 'sram')}",
               "SYNTH_SHARE=0", "SYNTH_MEMORY_DFF=0"]
    result = subprocess.run(command, env=env, check=False)
    if result.returncode == 0:
        # OpenSTA can print an error yet exit zero; never report that as PASS.
        result_dir = work / "result" / f"{args.platform}-rapt-{frequency}MHz"
        logs = ["sta.log"] + (["sta_detail.log"] if args.detail else [])
        for name in logs:
            log = result_dir / name
            if not log.is_file() or re.search(r"^\s*Error(?:\s+\d+)?[: ]", log.read_text(), re.MULTILINE):
                raise SystemExit(f"STA failed or missing report: {log}")
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
