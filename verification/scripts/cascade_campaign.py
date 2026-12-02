#!/usr/bin/env python3
"""Continuous long-running Cascade fuzzing campaign for Linux FPGA boards or NPC."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import random
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS_DIR = Path(__file__).resolve().parent
RUNNER_SRC = SCRIPTS_DIR / 'cascade_linux_runner.c'
NOP_WORD = 0x00000013


def atomic_write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + '\n')
    tmp.replace(path)


def cmd_build_linux_runner(args: argparse.Namespace) -> int:
    out = args.out.resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    cc = f'{args.cross}gcc'
    subprocess.run(
        [cc, '-O2', '-Wall', '-Wextra', '-Werror', '-static', '-mno-relax',
         '-march=rv64gc', '-mabi=lp64d', str(RUNNER_SRC), '-o', str(out)],
        check=True,
    )
    print(f'[cascade] built static Linux runner: {out}', flush=True)
    return 0


def _is_privileged_csr_word(word: int) -> bool:
    """Detect CSR instructions targeting non-U-mode CSRs (bits [29:28] != 0)."""
    opcode = word & 0x7f
    funct3 = (word >> 12) & 0x7
    if opcode != 0x73 or funct3 == 0:
        return False
    csr_addr = (word >> 20) & 0xfff
    priv_level = (csr_addr >> 8) & 0x3
    return priv_level != 0


def _generate_umode_seed(args: argparse.Namespace) -> int:
    """Child process entry point: generate one Linux-user-safe Cascade ELF + Spike golden."""
    directory = args.output.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    designs = directory / 'designs'
    cfg_dir = designs / 'raptor/meta'
    cfg_dir.mkdir(parents=True, exist_ok=True)
    (directory / 'data').mkdir(exist_ok=True)
    (designs / 'design_repos.json').write_text(json.dumps({'raptor': 'raptor'}))

    abi = 'lp64d' if args.isa_profile == 'gc' else 'lp64'
    cfg = {
        'toplevel': 'raptSoC',
        'bootaddr': '0x80000000',
        'marchflags': f'-march=rv64{args.isa_profile} -mabi={abi}',
        'stopsigaddr': '0x0f000010',
        'regdumpaddr': '0x0f000000',
        'fpregdumpaddr': '0x0f000008',
        'misaligned_data_supported': True,
        'privlvs': 'm',
        'mmu': [],
    }
    (cfg_dir / 'cfg.json').write_text(json.dumps(cfg, indent=2) + '\n')

    tools = directory / 'tools'
    tools.mkdir(exist_ok=True)
    spike_link = tools / 'spike'
    if not spike_link.exists():
        spike_link.symlink_to(args.spike.resolve())

    os.environ.update(
        CASCADE_ENV_SOURCED='1',
        CASCADE_DATADIR=str(directory / 'data'),
        CASCADE_PATH_TO_FIGURES=str(directory / 'figures'),
        CASCADE_DESIGN_PROCESSING_ROOT=str(designs),
    )
    os.environ['PATH'] = str(tools) + os.pathsep + os.environ.get('PATH', '')
    sys.path.insert(0, str(args.repo.resolve() / 'fuzzer'))

    import numpy as np
    import params.runparams as runparams
    runparams.NO_REMOVE_TMPFILES = True

    import cascade.randomize.pickisainstrclass as pickcls
    from cascade.util import ISAInstrClass
    for priv_cls in (
        ISAInstrClass.TVECFSM,
        ISAInstrClass.PPFSM,
        ISAInstrClass.EPCFSM,
        ISAInstrClass.MEDELEG,
        ISAInstrClass.EXCEPTION,
        ISAInstrClass.RANDOM_CSR,
        ISAInstrClass.DESCEND_PRV,
        ISAInstrClass.FPUFSM,
    ):
        pickcls.ISAINSTRCLASS_INITIAL_BOOSTERS[priv_cls] = 0

    # Keep FPU active in body (Linux enables FS automatically); Spike still runs
    # the original initialblock to enable M-mode FS before we NOP init M-CSRs.
    import cascade.initialblock as initblk
    orig_gen_init = initblk.gen_initial_basic_block

    def umode_gen_init(fuzzerstate, offset_addr, csr_init_rounding_mode=0):
        orig_gen_init(fuzzerstate, offset_addr, csr_init_rounding_mode)
        if fuzzerstate.design_has_fpu:
            fuzzerstate.is_fpu_activated = True

    initblk.gen_initial_basic_block = umode_gen_init

    from common.spike import calibrate_spikespeed
    from cascade.fuzzfromdescriptor import gen_fuzzerstate_elf_expectedvals

    random.seed(args.seed)
    np.random.seed(args.seed)
    calibrate_spikespeed(100)

    state, elf, expected, *timings = gen_fuzzerstate_elf_expectedvals(
        args.mem_bytes, 'raptor', args.seed, args.blocks, False, True,
        args.instructions, False,
    )

    mnemonics: dict[str, int] = {}
    total_insns = 0
    for bb in state.instr_objs_seq[1:]:
        for insn in bb:
            total_insns += 1
            mnem = getattr(insn, 'instr_str', type(insn).__name__)
            mnemonics[mnem] = mnemonics.get(mnem, 0) + 1

    final_pc = state.design_base_addr + state.final_bb_base_addr
    flat_bin = directory / 'test.bin'
    subprocess.run(
        [args.objcopy, '-O', 'binary', str(elf), str(flat_bin)],
        check=True,
    )

    # NOP rd==x0 privileged CSR writes in initialblock (0..init_end) for Linux U-mode,
    # and verify no privileged CSR instructions appear in the fuzz body.
    raw = bytearray(flat_bin.read_bytes())
    init_end = len(state.instr_objs_seq[0]) * 4
    body_limit = min(len(raw), max(0, final_pc - state.design_base_addr))
    priv_csr_count = 0
    for off in range(0, body_limit - 3, 4):
        word = struct.unpack_from('<I', raw, off)[0]
        if _is_privileged_csr_word(word):
            rd = (word >> 7) & 0x1f
            if off < init_end and rd == 0:
                struct.pack_into('<I', raw, off, NOP_WORD)
            else:
                priv_csr_count += 1
    flat_bin.write_bytes(raw)

    record = {
        'seed': args.seed,
        'elf': str(elf),
        'bin': str(flat_bin),
        'boot_addr': hex(state.design_base_addr),
        'final_pc': hex(final_pc),
        'expected': expected,
        'num_gpr': state.num_pickable_regs,
        'num_fpr': state.num_pickable_floating_regs if state.design_has_fpu else 0,
        'blocks': len(state.instr_objs_seq),
        'body_instructions': total_insns,
        'mnemonics': mnemonics,
        'priv_csr_count': priv_csr_count,
        'timings': timings,
    }
    atomic_write_json(directory / 'generated.json', record)
    return 0


def compare_actual_to_qemu(actual: dict, qemu: dict, golden: dict) -> bool:
    """Return True if DUT and QEMU produced bit-identical architectural outcomes."""
    if (actual.get('signum') != qemu.get('signum')
            or actual.get('reached_final') != qemu.get('reached_final')
            or actual.get('pc') != qemu.get('pc')):
        return False
    if not actual.get('reached_final'):
        return actual.get('fault_addr') == qemu.get('fault_addr')
    num_gpr = golden['num_gpr'] - 1
    num_fpr = golden['num_fpr']
    return (actual.get('gprs', [])[:num_gpr] == qemu.get('gprs', [])[:num_gpr]
            and actual.get('fprs', [])[:num_fpr] == qemu.get('fprs', [])[:num_fpr])


def compare_registers(actual_json: dict, golden: dict) -> list[dict]:
    if not actual_json.get('reached_final'):
        return [{
            'register': 'CONTROL',
            'actual': (
                f'signum={actual_json.get("signum")} '
                f'pc={actual_json.get("pc")} addr={actual_json.get("fault_addr")}'
            ),
            'expected': f'SIGTRAP at {golden["final_pc"]}',
        }]
    mismatches = []
    integers, floating = golden['expected']
    actual_gprs = [int(v, 16) for v in actual_json['gprs']]
    actual_fprs = [int(v, 16) for v in actual_json['fprs']]
    mask64 = (1 << 64) - 1

    for idx in range(1, golden['num_gpr']):
        got = actual_gprs[idx - 1] & mask64
        exp = integers[idx - 1] & mask64
        if got != exp:
            mismatches.append({'register': f'x{idx}', 'actual': hex(got), 'expected': hex(exp)})
    for idx in range(golden['num_fpr']):
        got = actual_fprs[idx] & mask64
        exp = floating[idx] & mask64
        if got != exp:
            mismatches.append({'register': f'f{idx}', 'actual': hex(got), 'expected': hex(exp)})
    return mismatches


def generate_seed_subprocess(args: argparse.Namespace, seed: int, workdir: Path) -> dict | None:
    cmd = [
        str(args.cascade_python), str(Path(__file__).resolve()), '_gen-umode',
        '--repo', str(args.repo), '--output', str(workdir),
        '--spike', str(args.spike), '--seed', str(seed),
        '--blocks', str(args.blocks), '--instructions', str(args.instructions),
        '--mem-bytes', str(args.mem_bytes), '--isa-profile', args.isa_profile,
        '--objcopy', args.objcopy,
    ]
    res = subprocess.run(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, timeout=args.timeout,
    )
    gen_json = workdir / 'generated.json'
    if res.returncode != 0 or not gen_json.exists():
        return None
    return json.loads(gen_json.read_text())


def execute_on_linux_local(runner: Path, golden: dict, mem_bytes: int, timeout: int) -> dict:
    cmd = [
        'qemu-riscv64', '-cpu', 'rv64', str(runner),
        golden['bin'], golden['boot_addr'], golden['final_pc'],
        str(max(mem_bytes * 4, 0x400000)), str(timeout),
    ]
    res = subprocess.run(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, timeout=timeout + 5,
    )
    for line in reversed(res.stdout.splitlines()):
        line = line.strip()
        if line.startswith('{') and line.endswith('}'):
            return json.loads(line)
    return {
        'reached_final': False, 'signum': -1, 'pc': '0x0',
        'fault_addr': f'stderr={res.stderr.strip()[:200]}',
    }


class RemoteLinuxExecutor:
    """Stages runner & binaries in /tmp on remote board over persistent SSH."""

    def __init__(self, remote_ssh: str, local_runner: Path, work_dir: Path):
        self.remote_ssh = remote_ssh
        self.ctrl = Path(f'/tmp/raptor-cascade-ssh-{os.getpid()}.sock')
        self.remote_dir = '/tmp/raptor-cascade'
        self.remote_runner = f'{self.remote_dir}/cascade-linux-runner'
        self.ssh_opts = [
            '-o', 'ControlMaster=auto',
            '-o', f'ControlPath={self.ctrl}',
            '-o', 'ControlPersist=30m',
            '-o', 'BatchMode=yes',
            '-o', 'StrictHostKeyChecking=no',
        ]
        subprocess.run(
            ['ssh', *self.ssh_opts, remote_ssh, f'mkdir -p {self.remote_dir}'],
            check=True,
        )
        subprocess.run(
            ['scp', *self.ssh_opts, str(local_runner), f'{remote_ssh}:{self.remote_runner}'],
            check=True,
        )
        subprocess.run(
            ['ssh', *self.ssh_opts, remote_ssh, f'chmod +x {self.remote_runner}'],
            check=True,
        )

    def run(self, golden: dict, mem_bytes: int, timeout: int) -> dict:
        remote_bin = f'{self.remote_dir}/seed-{golden["seed"]}.bin'
        subprocess.run(
            ['scp', '-q', *self.ssh_opts, golden['bin'], f'{self.remote_ssh}:{remote_bin}'],
            check=True,
        )
        remote_cmd = (
            f'{self.remote_runner} {remote_bin} {golden["boot_addr"]} '
            f'{golden["final_pc"]} {max(mem_bytes * 4, 0x400000)} {timeout}; '
            f'rc=$?; rm -f {remote_bin}; exit $rc'
        )
        res = subprocess.run(
            ['ssh', *self.ssh_opts, self.remote_ssh, remote_cmd],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, timeout=timeout + 20,
        )
        for line in reversed(res.stdout.splitlines()):
            line = line.strip()
            if line.startswith('{') and line.endswith('}'):
                return json.loads(line)
        return {
            'reached_final': False, 'signum': -1, 'pc': '0x0',
            'fault_addr': f'ssh_stderr={res.stderr.strip()[:200]}',
        }

    def close(self) -> None:
        subprocess.run(
            ['ssh', *self.ssh_opts, '-O', 'exit', self.remote_ssh],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )


def cmd_run(args: argparse.Namespace) -> int:
    out_dir = args.output.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    bugs_dir = out_dir / 'bugs'
    status_json = out_dir / 'status.json'
    progress_jsonl = out_dir / 'progress.jsonl'

    runner = args.linux_runner.resolve()
    if not runner.exists():
        raise FileNotFoundError(
            f'Missing {runner}; run build-linux-runner first'
        )

    remote_exec = None
    if args.backend == 'linux-ssh':
        if not args.remote_ssh:
            raise ValueError('--remote-ssh is required for --backend linux-ssh')
        remote_exec = RemoteLinuxExecutor(args.remote_ssh, runner, out_dir)

    stop_event = threading.Event()

    def handle_sig(signum, _frame):
        stop_event.set()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    started = time.monotonic()
    last_report = started
    max_seconds = args.max_hours * 3600.0 if args.max_hours > 0 else None

    seeds_done = 0
    seeds_passed = 0
    seeds_failed = 0
    harness_artifacts = 0
    gen_skipped = 0
    total_insns = 0
    total_blocks = 0
    mnemonic_counts: dict[str, int] = {}
    unique_bug_sigs: dict[str, int] = {}
    stop_reason = 'running'

    next_seed = args.start_seed
    pool = ThreadPoolExecutor(max_workers=max(1, args.workers))
    inflight: dict[int, tuple[Path, object]] = {}

    def submit_more():
        nonlocal next_seed
        while len(inflight) < max(2, args.workers * 2) and not stop_event.is_set():
            if args.max_seeds > 0 and next_seed >= args.start_seed + args.max_seeds:
                break
            seed = next_seed
            next_seed += 1
            tmp_dir = Path(tempfile.mkdtemp(prefix=f'cascade-seed-{seed}-'))
            inflight[seed] = (tmp_dir, pool.submit(generate_seed_subprocess, args, seed, tmp_dir))

    def emit_status(force: bool = False):
        nonlocal last_report
        now = time.monotonic()
        elapsed = max(0.001, now - started)
        snap = {
            'tool': 'cascade',
            'backend': args.backend,
            'isa_profile': args.isa_profile,
            'elapsed_s': round(elapsed, 1),
            'seeds_completed': seeds_done,
            'seeds_passed': seeds_passed,
            'seeds_failed': seeds_failed,
            'harness_artifacts': harness_artifacts,
            'gen_skipped': gen_skipped,
            'unique_bugs': len(unique_bug_sigs),
            'total_body_instructions': total_insns,
            'total_blocks': total_blocks,
            'unique_mnemonics_covered': len(mnemonic_counts),
            'seeds_per_min': round(seeds_done * 60.0 / elapsed, 2),
            'instr_per_sec': round(total_insns / elapsed, 1),
            'status': stop_reason,
            'top_mnemonics': sorted(
                mnemonic_counts.items(), key=lambda kv: kv[1], reverse=True
            )[:12],
        }
        atomic_write_json(status_json, snap)
        if force or (now - last_report) >= args.status_interval:
            last_report = now
            with progress_jsonl.open('a') as fp:
                fp.write(json.dumps(snap) + '\n')
            print(
                f'[cascade] t={elapsed:7.1f}s seeds={seeds_done} '
                f'(pass={seeds_passed} fail={seeds_failed} bugs={len(unique_bug_sigs)}) '
                f'rate={snap["seeds_per_min"]:.1f}/min '
                f'insns={total_insns} mnem_cov={len(mnemonic_counts)}',
                flush=True,
            )

    try:
        submit_more()
        while inflight and not stop_event.is_set():
            seed = min(inflight.keys())
            tmp_dir, fut = inflight.pop(seed)
            submit_more()
            try:
                golden = fut.result()
            except Exception:
                golden = None

            if not golden or golden.get('priv_csr_count', 0) > 0:
                gen_skipped += 1
                shutil.rmtree(tmp_dir, ignore_errors=True)
                emit_status(force=False)
                continue

            if args.backend == 'linux-local':
                actual = execute_on_linux_local(runner, golden, args.mem_bytes, args.timeout)
            else:
                assert remote_exec is not None
                actual = remote_exec.run(golden, args.mem_bytes, args.timeout)

            mismatches = compare_registers(actual, golden)
            seeds_done += 1
            total_insns += int(golden.get('body_instructions', 0))
            total_blocks += int(golden.get('blocks', 0))
            for mnem, cnt in golden.get('mnemonics', {}).items():
                mnemonic_counts[mnem] = mnemonic_counts.get(mnem, 0) + cnt

            if not mismatches:
                seeds_passed += 1
                shutil.rmtree(tmp_dir, ignore_errors=True)
            else:
                # Cross-check against local QEMU to filter U-mode initialblock NOP artifacts.
                if args.backend == 'linux-ssh' and not args.no_qemu_crosscheck:
                    qemu_actual = execute_on_linux_local(
                        runner, golden, args.mem_bytes, args.timeout
                    )
                    if compare_actual_to_qemu(actual, qemu_actual, golden):
                        harness_artifacts += 1
                        seeds_passed += 1
                        shutil.rmtree(tmp_dir, ignore_errors=True)
                        emit_status(force=False)
                        continue
                seeds_failed += 1
                sig = ','.join(m['register'] for m in mismatches[:4])
                unique_bug_sigs[sig] = unique_bug_sigs.get(sig, 0) + 1
                bug_dst = bugs_dir / f'seed-{seed}'
                bug_dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.move(str(tmp_dir), str(bug_dst))
                atomic_write_json(
                    bug_dst / 'failure.json',
                    {'seed': seed, 'actual': actual, 'mismatches': mismatches},
                )
                print(
                    f'[cascade] BUG seed={seed} mismatches={len(mismatches)} '
                    f'sig={sig} saved -> {bug_dst}',
                    flush=True,
                )

            emit_status(force=False)
            elapsed = time.monotonic() - started
            if args.max_bugs > 0 and len(unique_bug_sigs) >= args.max_bugs:
                stop_reason = f'max-bugs-reached-{args.max_bugs}'
                break
            if max_seconds is not None and elapsed >= max_seconds:
                stop_reason = f'max-hours-reached-{args.max_hours}'
                break
            if args.max_seeds > 0 and seeds_done >= args.max_seeds:
                stop_reason = f'max-seeds-reached-{args.max_seeds}'
                break
    finally:
        pool.shutdown(wait=False, cancel_futures=True)
        for tmp_dir, _ in inflight.values():
            shutil.rmtree(tmp_dir, ignore_errors=True)
        if remote_exec is not None:
            remote_exec.close()
        if stop_reason == 'running':
            stop_reason = 'interrupted' if stop_event.is_set() else 'completed'
        emit_status(force=True)
        print(f'[cascade] finished ({stop_reason}); status -> {status_json}', flush=True)
    return 0 if seeds_failed == 0 else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)

    p_build = sub.add_parser('build-linux-runner', help='Cross-compile static Linux runner')
    p_build.add_argument('--cross', default='riscv64-linux-gnu-')
    p_build.add_argument('--out', type=Path, required=True)

    p_gen = sub.add_parser('_gen-umode', help='Internal child generator for U-mode Cascade ELF')
    p_gen.add_argument('--repo', type=Path, required=True)
    p_gen.add_argument('--output', type=Path, required=True)
    p_gen.add_argument('--spike', type=Path, required=True)
    p_gen.add_argument('--seed', type=int, required=True)
    p_gen.add_argument('--blocks', type=int, default=20)
    p_gen.add_argument('--instructions', type=int, default=1000)
    p_gen.add_argument('--mem-bytes', type=int, default=65536)
    p_gen.add_argument('--isa-profile', choices=['gc', 'imac', 'im'], default='gc')
    p_gen.add_argument('--objcopy', default='riscv64-unknown-elf-objcopy')

    p_run = sub.add_parser('run', help='Run continuous Cascade campaign')
    p_run.add_argument('--repo', type=Path, required=True)
    p_run.add_argument('--cascade-python', type=Path, required=True)
    p_run.add_argument('--spike', type=Path, required=True)
    p_run.add_argument('--linux-runner', type=Path, required=True)
    p_run.add_argument('--output', type=Path, required=True)
    p_run.add_argument('--backend', choices=['linux-local', 'linux-ssh'], default='linux-local')
    p_run.add_argument('--remote-ssh', default='')
    p_run.add_argument('--isa-profile', choices=['gc', 'imac', 'im'], default='gc')
    p_run.add_argument('--objcopy', default='riscv64-unknown-elf-objcopy')
    p_run.add_argument('--start-seed', type=int, default=0)
    p_run.add_argument('--max-seeds', type=int, default=0,
                       help='Stop after N seeds (0 = unlimited)')
    p_run.add_argument('--max-hours', type=float, default=0.0,
                       help='Stop after N hours (0 = unlimited)')
    p_run.add_argument('--max-bugs', type=int, default=0,
                       help='Stop after N unique bugs (0 = unlimited)')
    p_run.add_argument('--blocks', type=int, default=20)
    p_run.add_argument('--instructions', type=int, default=1000)
    p_run.add_argument('--mem-bytes', type=int, default=65536)
    p_run.add_argument('--timeout', type=int, default=60)
    p_run.add_argument('--workers', type=int, default=4)
    p_run.add_argument('--status-interval', type=float, default=15.0)
    p_run.add_argument('--no-qemu-crosscheck', action='store_true',
                       help='Disable automatic QEMU cross-check on remote mismatches')

    args = parser.parse_args()
    if args.action == 'build-linux-runner':
        return cmd_build_linux_runner(args)
    if args.action == '_gen-umode':
        return _generate_umode_seed(args)
    return cmd_run(args)


if __name__ == '__main__':
    raise SystemExit(main())
