#!/usr/bin/env python3
"""Prove checkpoint state equivalence and report isolated generic cost.

The synthesis figures use generic gates without a technology library. They are
structural comparison points, not area, frequency, or power estimates.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

from yosys_common import run_yosys

ROOT = Path(__file__).resolve().parents[2]
DUT = ROOT / "rtl/core/backend/rename/rapt_rename_checkpoint.sv"
REFERENCE = ROOT / "verification/formal/formal_rename_checkpoint.sv"
PACKAGE = ROOT / "rtl/rapt_pkg.sv"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=["prove", "synth", "all"], default="all")
    parser.add_argument("--output", type=Path,
                        default=ROOT / "verification/build/rename-checkpoint")
    parser.add_argument("--timeout", type=int, default=300)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    sources = (PACKAGE, DUT, REFERENCE)
    includes = (f"-I{ROOT}/rtl/configs/default -I{ROOT}/rtl/include "
                f"-I{ROOT}/rtl/include/npc")
    results = {
        "yosys_version": subprocess.check_output(["yosys", "-V"], text=True).strip(),
        "source_sha256": {
            str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
            for path in sources
        },
        "complete": False, "proofs": [], "generic_synthesis": [],
        "mapping": "synth -noabc; abc -g simple; clean; stat; ltp -noff",
        "interpretation": "No technology library; cell count/depth are structural proxies."
    }
    (args.output / "results.json").write_text(json.dumps(results, indent=2) + "\n")
    if args.mode in ("prove", "all"):
        cases = ((1, 1, 1, 0), (3, 2, 2, 0), (4, 3, 2, 0), (3, 2, 2, 1), (4, 3, 2, 1))
        for entries, width, ports, lutram in cases:
            name = f"prove-{entries}-{width}-{ports}" + ("-lutram" if lutram else "")
            command = (
                f"read_slang {includes} --single-unit -DFORMAL -DRAPT_FPGA_LUTRAM={lutram} "
                "--top formal_rename_checkpoint "
                f"-GEntries={entries} -GRenameWidth={width} -GResolvePorts={ports} "
                f"{' '.join(map(str, sources))}; "
                "select -assert-none t:$assert; chformal -assume -lower; "
                "prep -top formal_rename_checkpoint; flatten; memory_map; opt; "
                "sat -verify -tempinduct -seq 2 -maxsteps 8 -set-at 1 reset 1 "
                "-set-assumes -prove correct 1"
            )
            output = run_yosys(command, args.output / f"{name}.log", args.timeout)
            if "Induction step proven: SUCCESS!" not in output:
                raise RuntimeError(f"{name}: missing induction success marker")
            results["proofs"].append({"entries": entries, "rename_width": width,
                                      "resolve_ports": ports, "lutram": lutram, "inductive": True})
            print(f"PASS: {name}", flush=True)
    if args.mode in ("synth", "all"):
        map_bits = 31 * 7  # RV64 wide preset, x1..x31
        for entries in (4, 8, 16):
            name = f"synth-{entries}"
            command = (
                f"read_slang {includes} --single-unit -DSYNTHESIS --top rapt_rename_checkpoint "
                f"-GEntries={entries} -GRenameWidth=4 -GResolvePorts=5 -GMapBits={map_bits} "
                f"{PACKAGE} {DUT}; "
                "select -assert-none t:$check t:$assert t:$assume t:$cover; "
                "synth -top rapt_rename_checkpoint -noabc; abc -g simple; clean; stat; ltp -noff"
            )
            output = run_yosys(command, args.output / f"{name}.log", args.timeout)
            row = {
                "checkpoint_entries": entries, "rename_width": 4, "resolve_ports": 5,
                "map_bits": map_bits,
                "state_bits": entries * (74 + map_bits) + entries * (entries - 1) // 2,
                "generic_cells": int(re.findall(r"^\s*(\d+) cells\s*$", output, re.M)[-1]),
                "topological_depth": int(re.findall(
                    r"Longest topological path .*\(length=(\d+)\)", output)[-1]),
            }
            results["generic_synthesis"].append(row)
            print(json.dumps(row), flush=True)
    for path in sources:
        if hashlib.sha256(path.read_bytes()).hexdigest() != results["source_sha256"][str(path.relative_to(ROOT))]:
            raise RuntimeError(f"source changed during checkpoint evaluation: {path}")
    results["complete"] = True
    (args.output / "results.json").write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
