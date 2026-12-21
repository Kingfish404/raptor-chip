#!/usr/bin/env python3
"""Elaborate every direction predictor and reject a missing selection."""
import argparse
import itertools
import json
from pathlib import Path
import re
import shlex
import subprocess

ROOT = Path(__file__).resolve().parents[2]
MISSING = "rapt_bpu_requires_TAGE_GSHARE_BIMODAL_or_STATIC"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "verification/build/bpu-config-check")
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    selection = r"^`define RAPT_BPU_DIRP_(?:TAGE|GSHARE|BIMODAL|STATIC)\b[^\n]*"
    sources = [ROOT / "rtl/rapt_pkg.sv", ROOT / "rtl/sram/rapt_sram_1r1w.sv",
               *sorted((ROOT / "rtl/core/frontend/branch_predictor").glob("*.sv")),
               *sorted((ROOT / "rtl/common").glob("*.sv"))]
    results = {"complete": False, "cases": []}
    summary = output / "results.json"
    summary.write_text(json.dumps(results, indent=2) + "\n")
    for config, xlen in itertools.product(("default", "default-w4-l2"), (32, 64)):
        preset = (ROOT / "rtl/configs" / config / "rapt_config.svh").read_text()
        if len(re.findall(selection, preset, re.M)) != 1:
            raise ValueError(f"{config} preset must select exactly one predictor")
        for predictor in ("TAGE", "GSHARE", "BIMODAL", "STATIC", "missing"):
            parent = output if config == "default" else output / config
            case = parent / f"rv{xlen}-{predictor.lower()}"
            case.mkdir(parents=True, exist_ok=True)
            define = "" if predictor == "missing" else f"`define RAPT_BPU_DIRP_{predictor}"
            (case / "rapt_config.svh").write_text(re.sub(selection, define, preset, flags=re.M))
            flags = ["-DSYNTHESIS"] + (["-DRAPT_RV64"] if xlen == 64 else [])
            flags += ["-I" + str(path) for path in
                      (case, ROOT / "rtl", ROOT / "rtl/include", ROOT / "rtl/include/npc",
                       ROOT / "rtl/core/frontend/branch_predictor")]
            inputs = flags + [str(path) for path in sources]
            commands = {
                "verilator": ["verilator", "--lint-only", "--top-module", "rapt_bpu",
                              "-Wno-fatal", *inputs],
                "slang": ["yosys", "-Q", "-T", "-m", "slang", "-p",
                          "read_slang --top rapt_bpu --single-unit "
                          "--allow-toplevel-iface-ports " + shlex.join(inputs)],
            }
            for tool, command in commands.items():
                run = subprocess.run(command, cwd=ROOT, text=True, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, timeout=120)
                log = case / f"{tool}.log"
                log.write_text(run.stdout)
                if predictor == "missing":
                    rejected = (rf"(?i:error): unknown module '{MISSING}'" if tool == "slang"
                                else rf"%Error[^\n]*{MISSING}")
                    passed = run.returncode > 0 and re.search(rejected, run.stdout) is not None
                else:
                    passed = run.returncode == 0
                results["cases"].append({"config": config, "xlen": xlen,
                                         "predictor": predictor, "tool": tool,
                                         "passed": passed, "returncode": run.returncode,
                                         "command": command, "log": str(log)})
                summary.write_text(json.dumps(results, indent=2) + "\n")
                print(f"{'PASS' if passed else 'FAIL'}: {config} rv{xlen} {predictor} {tool}",
                      flush=True)
    results["complete"] = all(case["passed"] for case in results["cases"])
    summary.write_text(json.dumps(results, indent=2) + "\n")
    return int(not results["complete"])


if __name__ == "__main__":
    raise SystemExit(main())
