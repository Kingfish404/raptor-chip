#!/usr/bin/env python3
"""Build self-checking short RVV loops and measure them with NEMU Difftest."""

import argparse
import json
from pathlib import Path
import re
import shlex
import subprocess


ROOT = Path(__file__).resolve().parents[2]


VECTOR_DIFF = "compare all 32 vector registers and seven vector CSRs"


def run(simulator, image, log, *flags):
    with log.open("w") as stream:
        subprocess.run([*simulator, *flags, image], cwd=log.parent, stdout=stream,
                       stderr=subprocess.STDOUT, check=True, timeout=300)
    data = log.read_text()
    if VECTOR_DIFF not in data:
        raise RuntimeError(f"Vector Difftest disabled, see {log}")
    return data


def check_image(simulator, image):
    log = image.with_suffix(".log")
    data = run(simulator, image, log)
    counters = re.findall(r"#inst: (\d+), cycle: (\d+)", data)
    if not (counters and "EBREAK at pc" in data and "HIT GOOD TRAP" in data):
        raise RuntimeError(f"RVV loop failed, see {log}")
    return map(int, counters[-1])


def pixman(args, compiler, simulator, output):
    elf = output / "pixman.elf"
    image = elf.with_suffix(".bin")
    subprocess.run([*compiler, Path(__file__).with_name("rvv_pixman.S"), "-o", elf], check=True)
    subprocess.run([*shlex.split(args.objcopy), "-O", "binary", elf, image], check=True)
    # First run to the assembly byte and saturation checks, then sample the same image.
    check_image(simulator, image)
    nm = subprocess.check_output([*shlex.split(args.cc), "-print-prog-name=nm"], text=True).strip()
    symbols = subprocess.check_output([nm, elf], text=True)
    labels = {name: int(addr, 16) for addr, name in
              re.findall(r"^([0-9a-f]+) . (pixman_\w+)$", symbols, re.MULTILINE)}
    # The smoke boot ROM jumps through a sign-extended LUI on RV64.
    start = labels["pixman_begin"]
    stride = (labels["pixman_end"] - start) // 4  # .option norvc
    start |= (1 << args.xlen) - (1 << 32)
    iterations = labels["pixman_iterations"]
    total = iterations * stride
    # A taken backedge can co-retire with the next vsetivli. Compare like PCs
    # from the second to the last iteration for a warm, whole-iteration average.
    first, last = stride + 1, total - stride + 1
    window = output / "window.json"
    window.unlink(missing_ok=True)
    run(simulator, image, output / "sample.log", f"--sample-output={window}",
        f"--sample-start-pc={start:#x}", f"--sample-instructions={last}")
    sample = json.loads(window.read_text())
    points = {b["instructions"]: b for b in sample["boundaries"]}
    # The simulator records 64 extra instructions after the requested boundary.
    if not (sample["complete"] and int(sample["start_pc"], 16) == start
            and all(i in points for i in (0, first, last, total))
            and all(int(points[i]["last_pc"], 16) == start for i in (first, last))
            and int(points[total]["last_pc"], 16) == start + 4 * (stride - 1)):
        raise RuntimeError(f"Incomplete Pixman loop boundaries in {window}")
    cycles = points[total]["cycle"] - points[0]["cycle"]
    warm = points[last]["cycle"] - points[first]["cycle"]
    print(f"RV{args.xlen} Pixman SRC_OVER, 16 pixels per iteration, {stride} instructions")
    print(f"{iterations} iterations: {cycles} cycles, {cycles / iterations:.4f} cycles/iteration")
    print(f"{iterations - 2} warm iterations: {warm} cycles, "
          f"{warm / (iterations - 2):.4f} cycles/iteration")
    print(f"Retirement signature: {points[total]['signature']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xlen", type=int, choices=(32, 64), required=True)
    parser.add_argument("--pixman", action="store_true", help="Measure the RGBA32 SRC_OVER loop")
    parser.add_argument("--fp128", action="store_true",
                        help="run FP CSR/operation checks and measure e32,m4 AXPY at 1 and 32 iterations")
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
    if args.pixman:
        return pixman(args, compiler, simulator, output)
    if args.fp128:
        label = "iterations"
        cases = [("directed", 1, "rvv_fp_directed.S", [])]
        cases += [("axpy", n, "rvv_fp128.S", [f"-DITERS={n}"]) for n in (1, 32)]
    else:
        label = "vl"
        cases = [(name, vl, "rvv_loop.S", [f"-DKERNEL={kernel}", f"-DAVL={vl}"])
                 for kernel, name in enumerate(("strlen", "memcpy", "vfmacc"), 1)
                 for vl in (8, 16, 32)]
    print(f"kernel\t{label}\tinstructions\tcycles\tipc", flush=True)
    for name, count, source, defines in cases:
        stem = output / f"{name}-{count}"
        elf = stem.with_suffix(".elf")
        image = stem.with_suffix(".bin")
        subprocess.run([*compiler, *defines, Path(__file__).with_name(source), "-o", elf], check=True)
        subprocess.run([*shlex.split(args.objcopy), "-O", "binary", elf, image], check=True)
        inst, cycles = check_image(simulator, image)
        print(f"{name}\t{count}\t{inst}\t{cycles}\t{inst / cycles:.6f}", flush=True)


if __name__ == "__main__":
    main()
