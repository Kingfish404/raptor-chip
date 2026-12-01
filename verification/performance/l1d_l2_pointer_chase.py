"""Emit an RV32/RV64 pointer-chase assembly test for the NPC simulator.

Pipe the output to riscv64-elf-gcc with -x assembler -nostdlib -Wl,--no-relax
and -Wl,-Ttext=0x80000000, specifying the matching architecture and ABI.
The two 64-bit slots at 'result' hold ROI instructions and cycles. An ebreak
with a0 == 0 verifies that the final link returned to the start of the ring.
"""

import argparse
import random


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xlen", type=int, choices=(32, 64), required=True)
    parser.add_argument("--kib", type=int, choices=(8, 384), default=384)
    parser.add_argument("--sv39", action="store_true", help="use Sv39 for RV64 data loads")
    args = parser.parse_args()
    if args.sv39 and args.xlen != 64:
        parser.error("--sv39 requires RV64")
    load, store = ("ld", "sd") if args.xlen == 64 else ("lw", "sw")
    setup = ""
    if args.sv39:
        # MPRV keeps instruction fetch bare while all measured loads use the
        # S-mode address space. The root's entry 2 identity maps the DRAM GiB.
        setup = """
    la t0, fault
    csrw mtvec, t0
    li t0, -1
    csrw pmpaddr0, t0
    li t0, 0x1f
    csrw pmpcfg0, t0
    la t0, root_pt
    srli t0, t0, 12
    li t1, 0x8000000000000000
    or t0, t0, t1
    csrw satp, t0
    sfence.vma
    li t0, 0x1800
    csrc mstatus, t0
    li t0, 0x20800
    csrs mstatus, t0"""
    # The simulator snapshots dirty cache lines after the trap. Drain the
    # result stores and let outstanding line fills finish outside the ROI.
    drain = """
    fence rw, rw
    li t1, 256
drain:
    addi t1, t1, -1
    bnez t1, drain"""
    print(f"""
.section .text
.globl _start
.option norvc
_start:{setup}
    la s0, nodes
    li s1, 384
warm:
    .rept 16
        {load} s0, 0(s0)
    .endr
    addi s1, s1, -1
    bnez s1, warm
    li s1, 384
    rdcycle s2
    rdinstret s3
measure:
    .rept 16
        {load} s0, 0(s0)
    .endr
    addi s1, s1, -1
    bnez s1, measure
    rdinstret s4
    rdcycle s5
    sub s4, s4, s3
    sub s5, s5, s2
    la t0, result
    {store} s4, 0(t0)
    {store} s5, 8(t0){drain}
    la t0, nodes
    sub a0, s0, t0
    ebreak
.balign 16
result:
    .zero 16
.balign 4096
nodes:""")

    # Each 64-byte line has one successor. Warm and measure each execute
    # 6,144 dependent loads, whichever working set the caller selects.
    line_count = args.kib * 1024 // 64
    shuffled = list(range(1, line_count))
    random.Random(9137).shuffle(shuffled)
    order = [0, *shuffled]
    successor = [0] * line_count
    for line, following in zip(order, order[1:] + [0]):
        successor[line] = following
    for following in successor:
        print(f"    .quad nodes + {following * 64}\n    .zero 56")
    if args.sv39:
        print("""
.balign 4096
root_pt:
    .zero 16
    .quad 0x200000cf
    .zero 4072
fault:
    li a0, 1
    ebreak""")


if __name__ == "__main__":
    main()
