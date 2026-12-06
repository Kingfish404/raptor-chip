#!/usr/bin/env python3
"""Build self-checking short RVV loops and measure whole-image NEMU Difftest runs."""

import argparse
from pathlib import Path
import re
import shlex
import subprocess


ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xlen", type=int, choices=(32, 64), required=True)
    parser.add_argument("--cc", required=True)
    parser.add_argument("--objcopy", required=True)
    for flag in ("npc", "ref", "boot", "output"):
        parser.add_argument(f"--{flag}", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    abi = "lp64" if args.xlen == 64 else "ilp32"
    compiler = [*shlex.split(args.cc), f"-march=rv{args.xlen}gcv", f"-mabi={abi}",
                "-fno-pic", "-fno-pie", "-no-pie", "-nostdlib", "-nostartfiles", "-static",
                "-Wl,--no-relax,--build-id=none", "-T", ROOT / "verification/scripts/fuzz_link.ld"]
    simulator = [args.npc.resolve(), "-b", "-n", "--no-lightsss", "-d", args.ref.resolve(),
                 "-r", args.boot.resolve()]
    print("kernel\tvl\tinstructions\tcycles\tipc", flush=True)
    for kernel, name in enumerate(("strlen", "memcpy", "vfmacc"), 1):
        for vl in (8, 16, 32):
            stem = output / f"{name}-{vl}"
            elf = stem.with_suffix(".elf")
            image = stem.with_suffix(".bin")
            subprocess.run([*compiler, f"-DKERNEL={kernel}", f"-DAVL={vl}",
                            Path(__file__).with_name("rvv_loop.S"), "-o", elf], check=True)
            subprocess.run([*shlex.split(args.objcopy), "-O", "binary", elf, image], check=True)
            log = stem.with_suffix(".log")
            with log.open("w") as stream:
                subprocess.run([*simulator, image], cwd=output, stdout=stream,
                               stderr=subprocess.STDOUT, check=True, timeout=300)
            data = log.read_text()
            counters = re.findall(r"#inst: (\d+), cycle: (\d+)", data)
            if not (counters and "EBREAK at pc" in data and "HIT GOOD TRAP" in data
                    and "compare all 32 vector registers and seven vector CSRs" in data):
                raise RuntimeError(f"RVV loop failed, see {log}")
            inst, cycles = map(int, counters[-1])
            print(f"{name}\t{vl}\t{inst}\t{cycles}\t{inst / cycles:.6f}", flush=True)


if __name__ == "__main__":
    main()
