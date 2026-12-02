#!/usr/bin/env python3
"""Setup, build, and supervise long-running RISCover differential fuzzing."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import threading
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
RISCOVER_URL = 'https://github.com/cispa/RISCover.git'
RISCOVER_REV = '97c979bb189624ac32749995e57a68f48af4b460'
ZLIB_VERSION = '1.3.1'
ZLIB_URL = (
    f'https://github.com/madler/zlib/releases/download/'
    f'v{ZLIB_VERSION}/zlib-{ZLIB_VERSION}.tar.gz'
)
LFS_ASSETS = {
    'pyutils/riscv/instructions.json':
        '5959a2016ffaea03e686c45f727195d75801292827870db7913a0ea5bef7681a',
    'client/src/lib/riscv64/instructions.h':
        'fe636f559b601bf494e962b5b5a91e95485346a354a41a852e5b854736b66def',
    'pyutils/riscv/instructions_rv_v_0.7.1.json':
        '102bfee8afcf57f549397b7ed77a811b18775e91d52af6894c229f492704c4d6',
}
VENV_PACKAGES = [
    'pyyaml', 'tabulate', 'numpy', 'capstone', 'json5', 'scipy',
    'gitpython', 'xmltodict', 'texttable', 'pwntools', 'keystone-engine',
]
CLIENT_CORE_SRCS = [
    'src/lib/riscv64/regs.c',
    'src/lib/maps.c',
    'src/lib/util.c',
    'src/lib/log.c',
    'src/lib/cpuinfo.c',
    'src/lib/connection.c',
    'src/lib/rng.c',
    'src/lib/fuzzing_value_map.c',
]
DISASM_STUB_C = """\
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lib/disasm_opcodes.h"

char *disasm_opcodes_opts(uint32_t instr, uintptr_t vma, const char *options) {
    (void)vma;
    (void)options;
    char buf[64];
    if (instr == 0x00000013U) {
        return strdup("nop");
    }
    if (instr == 0x00128293U) {
        return strdup("addi\\tt0,t0,1");
    }
    snprintf(buf, sizeof(buf), ".word 0x%08x", instr);
    return strdup(buf);
}

char *disasm_opcodes(uint32_t instr, uintptr_t vma) {
    return disasm_opcodes_opts(instr, vma, NULL);
}
"""


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def download_file(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + '.tmp')
    urllib.request.urlretrieve(url, tmp)
    tmp.replace(dest)


def atomic_write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(payload, indent=2, sort_keys=True) + '\n')
    tmp.replace(path)


def riscover_env(source: Path) -> dict:
    env = os.environ.copy()
    env['FRAMEWORK_ROOT'] = str(source)
    env['ARCH'] = 'riscv64'
    env['PYTHONPATH'] = f'{source}:{source / "pyutils"}'
    return env


def ensure_lfs_assets(source: Path) -> None:
    for rel, expected in LFS_ASSETS.items():
        target = source / rel
        if target.exists() and sha256_file(target) == expected:
            continue
        url = (
            f'https://media.githubusercontent.com/media/'
            f'cispa/RISCover/{RISCOVER_REV}/{rel}'
        )
        print(f'[riscover] fetching LFS asset {rel}', flush=True)
        download_file(url, target)
        actual = sha256_file(target)
        if actual != expected:
            raise RuntimeError(
                f'SHA256 mismatch for {rel}: got {actual}, expected {expected}'
            )


def ensure_zlib(root: Path, cross: str) -> Path:
    install_dir = root / 'deps/zlib-install'
    if (install_dir / 'lib/libz.a').exists() and (install_dir / 'include/zlib.h').exists():
        return install_dir
    tarball = root / f'deps/zlib-{ZLIB_VERSION}.tar.gz'
    if not tarball.exists():
        print(f'[riscover] downloading zlib {ZLIB_VERSION}', flush=True)
        download_file(ZLIB_URL, tarball)
    build_dir = root / 'deps/zlib-build'
    if build_dir.exists():
        shutil.rmtree(build_dir)
    build_dir.mkdir(parents=True)
    with tarfile.open(tarball, 'r:gz') as archive:
        archive.extractall(build_dir)
    src_dir = build_dir / f'zlib-{ZLIB_VERSION}'
    env = os.environ.copy()
    env.update(
        CHOST='riscv64-linux-gnu',
        CC=f'{cross}gcc',
        AR=f'{cross}ar',
        RANLIB=f'{cross}ranlib',
        CFLAGS='-O2 -mno-relax',
    )
    subprocess.run(
        ['./configure', '--static', f'--prefix={install_dir}'],
        cwd=src_dir, env=env, check=True,
    )
    subprocess.run(['make', f'-j{os.cpu_count() or 4}', 'install'],
                   cwd=src_dir, env=env, check=True)
    return install_dir


def cmd_setup(args: argparse.Namespace) -> int:
    root = args.root.resolve()
    source = root / 'source'
    root.mkdir(parents=True, exist_ok=True)
    if not source.exists():
        subprocess.run(
            ['git', 'clone', '--depth', '1', RISCOVER_URL, str(source)],
            check=True,
        )
    head = subprocess.check_output(
        ['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True
    ).strip()
    if head != RISCOVER_REV:
        subprocess.run(
            ['git', '-C', str(source), 'fetch', '--depth', '1', 'origin', RISCOVER_REV],
            check=True,
        )
        subprocess.run(
            ['git', '-C', str(source), 'checkout', '--detach', RISCOVER_REV],
            check=True,
        )
    ensure_lfs_assets(source)
    ensure_zlib(root, args.cross)

    venv = root / 'venv'
    py_bin = venv / 'bin/python'
    if not py_bin.exists():
        base_py = '/usr/bin/python3' if Path('/usr/bin/python3').exists() else sys.executable
        subprocess.run([base_py, '-m', 'venv', str(venv)], check=True)
    subprocess.run(
        [str(venv / 'bin/pip'), 'install', *VENV_PACKAGES],
        check=True,
    )
    print(f'[riscover] setup ready at {root}', flush=True)
    return 0


def query_server_flags(root: Path, profile: str, seq_len: int) -> list[str]:
    source = root / 'source'
    py = root / 'venv/bin/python'
    cmd = [
        str(py), str(source / 'server/diffuzz-server.py'),
        '--floats', '--seq-len', str(seq_len),
        '--generator', 'RandomDiffFuzzGenerator', '--print-flags',
    ]
    if profile == 'rv64gcv':
        cmd.append('--vector')
    out = subprocess.check_output(cmd, env=riscover_env(source), text=True)
    flag_line = [ln.strip() for ln in out.splitlines() if ln.strip().startswith('-D')]
    if not flag_line:
        raise RuntimeError(f'Could not parse build flags from server output:\n{out}')
    return flag_line[-1].split()


def make_rwx_runner_copy(source: Path, dest: Path) -> Path:
    text = (source / 'client/src/lib/runner.c').read_text()
    old_prot = '    runner_mapping.prot = PROT_EXEC|PROT_READ;'
    new_prot = '    runner_mapping.prot = PROT_EXEC|PROT_READ|PROT_WRITE;'
    old_rw = (
        '    runner_code_start_rw = (uint32_t*)'
        '(runner_mapping.rw_mapping+((void*)runner_code_start-runner_code_start_page_aligned));'
    )
    new_rw = '    runner_code_start_rw = (uint32_t*)runner_code_start;'
    old_alarm = '    .it_value.tv_nsec = 20*1000000'
    new_alarm = '    .it_value.tv_nsec = 500*1000000'
    if old_prot not in text or old_rw not in text:
        raise RuntimeError('Unexpected runner.c layout while creating RWX overlay')
    text = text.replace(old_prot, new_prot, 1).replace(old_rw, new_rw, 1)
    if old_alarm in text:
        text = text.replace(old_alarm, new_alarm, 1)
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(text)
    return dest


def cmd_build_client(args: argparse.Namespace) -> int:
    root = args.root.resolve()
    source = root / 'source'
    client_dir = source / 'client'
    zlib_dir = ensure_zlib(root, args.cross)
    build_flags = query_server_flags(root, args.profile, args.seq_len)

    deps_dir = root / 'deps'
    deps_dir.mkdir(parents=True, exist_ok=True)
    stub_c = deps_dir / 'disasm_opcodes_stub.c'
    stub_c.write_text(DISASM_STUB_C)
    runner_c = make_rwx_runner_copy(source, deps_dir / 'runner_rwx.c')

    march = 'rv64gc_zve64x' if args.profile == 'rv64gcv' else 'rv64gc'
    out_dir = root / 'bin'
    obj_dir = out_dir / f'obj-{args.profile}-len{args.seq_len}'
    obj_dir.mkdir(parents=True, exist_ok=True)

    vars_ld = (
        'GENERAL_BASE    = 0xed0000;\n'
        'RUNNER_ADDR     = 0x04de6e0000;\n'
        'RUNNER_END_ADDR = 0x003f3c5e0000;\n'
    )
    (client_dir / 'out').mkdir(exist_ok=True)
    (client_dir / 'out/vars.ld').write_text(vars_ld)

    cc = f'{args.cross}gcc'
    objcopy = f'{args.cross}objcopy'
    cflags = [
        '-D_GNU_SOURCE', '-I./src', '-I./src/lib', f'-I{zlib_dir / "include"}',
        '-no-pie', '-mno-relax', f'-march={march}', '-O3', '-static',
        '-DRUNNER_END_ADDR_32=0x003f', '-DRUNNER_END_ADDR_16=0x3c5e',
        '-DRUNNER_END_ADDR=0x003f3c5e0000',
        '-DSTACK_ADDR=0x081af00000', '-DALT_STACK_ADDR=0x091af00000',
        '-DHEAP_BASE=0x02de6e0000',
        *build_flags,
    ]
    subprocess.run(
        [cc, '-E', 'src/lib/riscv64/runner.S', '-o', 'out/runner_arch_preprocessed.S', *cflags],
        cwd=client_dir, check=True,
    )
    objs = []
    for rel in CLIENT_CORE_SRCS:
        obj = obj_dir / (Path(rel).stem + '.o')
        subprocess.run([cc, '-c', rel, '-o', str(obj), *cflags], cwd=client_dir, check=True)
        objs.append(str(obj))
    for name, src in [
        ('runner.o', str(runner_c)),
        ('runner-sandbox.o', 'src/lib/runner.S'),
        ('disasm_opcodes.o', str(stub_c)),
    ]:
        obj = obj_dir / name
        subprocess.run([cc, '-c', src, '-o', str(obj), *cflags], cwd=client_dir, check=True)
        objs.append(str(obj))

    out_bin = out_dir / f'diffuzz-client-{args.profile}'
    subprocess.run(
        [cc, '-T', 'src/riscv64/default.ld', 'src/diffuzz-client.c', *objs,
         '-o', str(out_bin), *cflags, f'-L{zlib_dir / "lib"}', '-lz',
         '-Wl,--require-defined=runner_end', '-Wl,-u,git_commit'],
        cwd=client_dir, check=True,
    )
    embed_env = os.environ.copy()
    embed_env['OBJCOPY'] = objcopy
    subprocess.run(['./embed_git_commit.sh', str(out_bin)],
                   cwd=client_dir, env=embed_env, check=True)
    subprocess.run(['./embed_hash.sh', str(out_bin)],
                   cwd=client_dir, env=embed_env, check=True)
    print(f'[riscover] built static client: {out_bin}', flush=True)
    return 0


def detect_host_ip(remote_host: str) -> str:
    host = remote_host.split('@')[-1]
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.connect((host, 22))
            return sock.getsockname()[0]
    except OSError:
        return '127.0.0.1'


KNOWN_BENIGN_SPEC_MNEMS = {'cbo.clean', 'cbo.flush', 'sc.w', 'sc.d'}


def parse_reproducer_signature(path: Path) -> tuple[str, list[str], bool]:
    text = path.read_text(errors='replace')
    mra_block = re.search(r'dis_mra:\s*\n((?:\s*-\s*[^\n]+\n)+)', text)
    mnemonics = (
        [ln.strip().lstrip('-').strip() for ln in mra_block.group(1).splitlines() if ln.strip()]
        if mra_block else re.findall(r'#\s*([a-z0-9_.]+)', text)
    )
    signals = sorted(set(re.findall(r'signum:\s*(\d+|OK|SIG[A-Z]+)', text)))
    diffs = sorted(set(re.findall(r'^\s*([a-z0-9_]+):\s*\[0x', text, re.MULTILINE)))
    sig = f'mnem={"+".join(mnemonics[:5])}|sig={",".join(signals)}|diff={",".join(diffs[:6])}'
    is_known = (
        bool(mnemonics)
        and all(m in KNOWN_BENIGN_SPEC_MNEMS for m in mnemonics)
        and bool(signals)
        and set(signals).issubset({'0', 'OK', 'SIGSEGV', '11'})
    )
    return sig, mnemonics, is_known


def qemu_client_cmd(binary: Path, profile: str, host: str, port: int, name: str) -> list[str]:
    if profile == 'rv64gcv':
        cpu = (
            'rv64,v=true,vlen=128,elen=64,zba=true,zbb=true,zbc=true,zbs=true,'
            'zicond=true,zfa=true,zfhmin=true,zcb=true,zvbb=true,zvkb=true,'
            'zbkb=true,zbkc=true,zbkx=true,zknd=true,zkne=true,zknh=true,'
            'zkt=true,zvkt=true,zawrs=true,zicbom=true,zicboz=true'
        )
    else:
        cpu = 'rv64,zba=true,zbb=true,zbc=true,zbs=true,zicond=true,zfa=true,zfhmin=true,zcb=true'
    return [
        'setarch', '-R', 'taskset', '-c', '0-7',
        'qemu-riscv64', '-cpu', cpu,
        str(binary), host, str(port), name,
    ]


def _terminate_procs(procs: list[subprocess.Popen]) -> None:
    for proc in reversed(procs):
        if proc.poll() is None:
            proc.terminate()
    time.sleep(1.0)
    for proc in reversed(procs):
        if proc.poll() is None:
            proc.kill()


def _stage_remote_binary(remote_ssh: str, client_bin: Path) -> str:
    remote_dir = '/tmp/raptor-riscover'
    remote_bin = f'{remote_dir}/{client_bin.name}'
    ssh_opts = ['-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=no']
    print(f'[riscover] staging {client_bin.name} to {remote_ssh}:{remote_bin}', flush=True)
    subprocess.run(
        ['ssh', *ssh_opts, remote_ssh,
         f'pkill -x {client_bin.name} 2>/dev/null || true; mkdir -p {remote_dir}'],
        check=True,
    )
    with client_bin.open('rb') as src_fp:
        gz_proc = subprocess.Popen(['gzip', '-1', '-c'], stdin=src_fp, stdout=subprocess.PIPE)
        ssh_copy = subprocess.Popen(
            ['ssh', *ssh_opts, remote_ssh,
             f'gunzip -c > {remote_bin}.tmp && chmod +x {remote_bin}.tmp '
             f'&& mv -f {remote_bin}.tmp {remote_bin}'],
            stdin=gz_proc.stdout,
        )
        assert gz_proc.stdout is not None
        gz_proc.stdout.close()
        if ssh_copy.wait() != 0 or gz_proc.wait() != 0:
            raise RuntimeError('Failed to stage diffuzz-client over SSH')
    return remote_bin


def cmd_run(args: argparse.Namespace) -> int:
    root = args.root.resolve()
    source = root / 'source'
    py = root / 'venv/bin/python'
    client_bin = root / 'bin' / f'diffuzz-client-{args.profile}'
    if not client_bin.exists():
        raise FileNotFoundError(
            f'Missing {client_bin}; run build-client --profile {args.profile} first'
        )

    out_dir = args.output.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    status_json = out_dir / 'status.json'
    progress_jsonl = out_dir / 'progress.jsonl'

    stop_event = threading.Event()

    def handle_sig(signum, _frame):
        stop_event.set()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    remote_bin = ''
    server_ip = args.server_ip
    if args.remote_ssh:
        server_ip = server_ip or detect_host_ip(args.remote_ssh)
        remote_bin = _stage_remote_binary(args.remote_ssh, client_bin)

    started = time.monotonic()
    last_print = started
    max_seconds = args.max_hours * 3600.0 if args.max_hours > 0 else None

    total_executed_prior = 0
    restarts = 0
    seen_repros: set[str] = set()
    unique_sigs: dict[str, int] = {}
    known_spec_diffs: dict[str, int] = {}
    mnemonic_hist: dict[str, int] = {}
    stop_reason = 'running'

    while not stop_event.is_set():
        session_dir = out_dir if restarts == 0 else (out_dir / f'session-{restarts}')
        session_dir.mkdir(parents=True, exist_ok=True)
        session_port = args.port + (restarts % 50)
        session_seed = args.seed + restarts * 1009

        server_cmd = [
            str(py), str(source / 'server/diffuzz-server.py'),
            '--port', str(session_port), '--expect', str(args.expect),
            '--floats', '--seq-len', str(args.seq_len),
            '--seed', str(session_seed), '--generator', args.generator,
        ]
        if args.profile == 'rv64gcv':
            server_cmd.append('--vector')
        if args.weighted:
            server_cmd.append('--weighted')

        procs: list[subprocess.Popen] = []
        stats = {
            'executed_inputs': 0,
            'inputs_per_sec': 0.0,
            'clients_connected': False,
            'last_line': '',
            'last_progress_ts': time.monotonic(),
        }
        server_log = session_dir / 'server.log'
        server_proc = subprocess.Popen(
            server_cmd, cwd=session_dir, env=riscover_env(source),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
        )
        procs.append(server_proc)

        def reader(proc=server_proc, log_path=server_log, st=stats):
            ansi = re.compile(r'\x1b\[[0-9;]*[A-Za-z]')
            status_re = re.compile(
                r'Counter:\s*(\d+)\s*\|\s*Elapsed:[^|]*\|\s*Inp/s:\s*([0-9.]+)'
                r'(?:\s*\|\s*Reproducers:\s*(\d+))?',
                re.IGNORECASE,
            )
            with log_path.open('w') as log_fp:
                assert proc.stdout is not None
                for raw in proc.stdout:
                    log_fp.write(raw)
                    log_fp.flush()
                    clean = ansi.sub('', raw).strip()
                    if not clean:
                        continue
                    st['last_line'] = clean
                    if 'All clients connected' in clean:
                        st['clients_connected'] = True
                        st['last_progress_ts'] = time.monotonic()
                    m_status = status_re.search(clean)
                    if m_status:
                        cnt = int(m_status.group(1))
                        if cnt > st['executed_inputs']:
                            st['last_progress_ts'] = time.monotonic()
                        st['executed_inputs'] = cnt
                        st['inputs_per_sec'] = float(m_status.group(2))

        threading.Thread(target=reader, daemon=True).start()
        time.sleep(2.0)

        qemu_log = (session_dir / 'qemu-ref.log').open('w')
        qemu_proc = subprocess.Popen(
            qemu_client_cmd(client_bin, args.profile, '127.0.0.1', session_port, 'qemu-ref'),
            stdout=qemu_log, stderr=subprocess.STDOUT,
        )
        procs.append(qemu_proc)

        dut_proc = None
        if args.smoke_dual_qemu:
            qemu2_log = (session_dir / 'qemu-dut.log').open('w')
            dut_proc = subprocess.Popen(
                qemu_client_cmd(client_bin, args.profile, '127.0.0.1', session_port, 'qemu-dut'),
                stdout=qemu2_log, stderr=subprocess.STDOUT,
            )
            procs.append(dut_proc)
        elif args.remote_ssh:
            ssh_opts = ['-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=no']
            remote_log = (session_dir / 'remote-dut.log').open('w')
            dut_proc = subprocess.Popen(
                ['ssh', *ssh_opts, args.remote_ssh,
                 f'pkill -x {client_bin.name} 2>/dev/null || true; '
                 f'{remote_bin} {server_ip} {session_port} {args.dut_name}'],
                stdout=remote_log, stderr=subprocess.STDOUT,
            )
            procs.append(dut_proc)
        elif restarts == 0:
            disp_ip = server_ip or '<HOST_IP>'
            print(
                '[riscover] waiting for remote DUT client. Run on target Linux board:\n'
                f'  scp <host>:{client_bin} /tmp/{client_bin.name}\n'
                f'  chmod +x /tmp/{client_bin.name}\n'
                f'  /tmp/{client_bin.name} {disp_ip} {session_port} {args.dut_name}',
                flush=True,
            )

        need_restart = False
        try:
            while not stop_event.is_set():
                time.sleep(min(args.status_interval, 2.0))
                now = time.monotonic()
                elapsed = now - started

                repro_dir = session_dir / 'results/reproducers'
                if repro_dir.exists():
                    for path in sorted(repro_dir.glob('reproducer-*.yaml')):
                        key = f'{restarts}:{path.name}'
                        if key in seen_repros:
                            continue
                        seen_repros.add(key)
                        sig, mnems, is_known = parse_reproducer_signature(path)
                        if is_known:
                            known_spec_diffs[sig] = known_spec_diffs.get(sig, 0) + 1
                        else:
                            unique_sigs[sig] = unique_sigs.get(sig, 0) + 1
                            print(f'[riscover] NEW BUG: {sig} ({path})', flush=True)
                        for mnem in mnems:
                            mnemonic_hist[mnem] = mnemonic_hist.get(mnem, 0) + 1

                total_inputs = total_executed_prior + stats['executed_inputs']
                rate = stats['inputs_per_sec']
                if rate <= 0 and elapsed > 0 and total_inputs > 0:
                    rate = total_inputs / elapsed

                snapshot = {
                    'tool': 'riscover',
                    'profile': args.profile,
                    'seq_len': args.seq_len,
                    'seed': session_seed,
                    'restarts': restarts,
                    'elapsed_s': round(elapsed, 1),
                    'clients_connected': stats['clients_connected'],
                    'executed_inputs': total_inputs,
                    'inputs_per_sec': round(rate, 2),
                    'total_reproducers': len(seen_repros),
                    'known_spec_diffs': sum(known_spec_diffs.values()),
                    'unique_bugs': len(unique_sigs),
                    'top_bug_signatures': sorted(
                        unique_sigs.items(), key=lambda kv: kv[1], reverse=True
                    )[:10],
                    'top_known_spec_diffs': sorted(
                        known_spec_diffs.items(), key=lambda kv: kv[1], reverse=True
                    )[:5],
                    'reproducer_mnemonics_covered': len(mnemonic_hist),
                    'status': stop_reason,
                    'last_server_line': stats['last_line'],
                }
                atomic_write_json(status_json, snapshot)

                if (now - last_print) >= args.status_interval:
                    last_print = now
                    with progress_jsonl.open('a') as fp:
                        fp.write(json.dumps(snapshot) + '\n')
                    print(
                        f'[riscover] t={elapsed:7.1f}s sess={restarts} '
                        f'conn={stats["clients_connected"]} inputs={total_inputs} '
                        f'rate={rate:.1f}/s bugs={len(unique_sigs)} '
                        f'known_diffs={sum(known_spec_diffs.values())}',
                        flush=True,
                    )

                if args.max_bugs > 0 and len(unique_sigs) >= args.max_bugs:
                    stop_reason = f'max-bugs-reached-{args.max_bugs}'
                    break
                if max_seconds is not None and elapsed >= max_seconds:
                    stop_reason = f'max-hours-reached-{args.max_hours}'
                    break

                # Detect crashed server/client or stalled execution and auto-recover
                stalled = (now - stats['last_progress_ts']) > args.stall_timeout
                client_dead = (
                    qemu_proc.poll() is not None
                    or (dut_proc is not None and dut_proc.poll() is not None)
                )
                if server_proc.poll() is not None or client_dead or stalled:
                    if args.remote_ssh or args.smoke_dual_qemu:
                        reason = (
                            'stalled' if stalled
                            else 'client-exited' if client_dead else 'server-exited'
                        )
                        print(
                            f'[riscover] session {restarts} {reason} at inputs={total_inputs}; '
                            f'auto-restarting with fresh seed...',
                            flush=True,
                        )
                        need_restart = True
                        break
                    stop_reason = f'server-exited-{server_proc.returncode}'
                    break
        finally:
            _terminate_procs(procs)
            total_executed_prior += stats['executed_inputs']

        if not need_restart or stop_reason != 'running':
            break
        restarts += 1
        time.sleep(2.0)

    if stop_reason == 'running':
        stop_reason = 'interrupted'
    final_snapshot = json.loads(status_json.read_text()) if status_json.exists() else {}
    final_snapshot['status'] = stop_reason
    atomic_write_json(status_json, final_snapshot)
    print(f'[riscover] finished ({stop_reason}); status -> {status_json}', flush=True)
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)

    p_setup = sub.add_parser('setup', help='Clone RISCover, fetch LFS assets, build zlib & venv')
    p_setup.add_argument('--root', type=Path, required=True)
    p_setup.add_argument('--cross', default='riscv64-linux-gnu-')

    p_build = sub.add_parser('build-client', help='Cross-compile static RISC-V diffuzz-client')
    p_build.add_argument('--root', type=Path, required=True)
    p_build.add_argument('--cross', default='riscv64-linux-gnu-')
    p_build.add_argument('--profile', choices=['rv64gc', 'rv64gcv'], default='rv64gcv')
    p_build.add_argument('--seq-len', type=int, default=5)

    p_run = sub.add_parser('run', help='Run continuous RISCover server + reference + optional DUT')
    p_run.add_argument('--root', type=Path, required=True)
    p_run.add_argument('--output', type=Path, required=True)
    p_run.add_argument('--profile', choices=['rv64gc', 'rv64gcv'], default='rv64gcv')
    p_run.add_argument('--seq-len', type=int, default=5)
    p_run.add_argument('--port', type=int, default=13370)
    p_run.add_argument('--expect', type=int, default=2)
    p_run.add_argument('--seed', type=int, default=1)
    p_run.add_argument('--generator', default='RandomDiffFuzzGenerator')
    p_run.add_argument('--weighted', action='store_true')
    p_run.add_argument('--remote-ssh', default='')
    p_run.add_argument('--server-ip', default='')
    p_run.add_argument('--dut-name', default='raptor-ku15p')
    p_run.add_argument('--smoke-dual-qemu', action='store_true')
    p_run.add_argument('--max-hours', type=float, default=0.0,
                       help='Stop after N hours (0 = run indefinitely)')
    p_run.add_argument('--max-bugs', type=int, default=0,
                       help='Stop after N unique bugs (0 = unlimited)')
    p_run.add_argument('--status-interval', type=float, default=15.0)
    p_run.add_argument('--stall-timeout', type=float, default=120.0,
                       help='Auto-restart session if no input progress for N seconds')

    args = parser.parse_args()
    if args.action == 'setup':
        return cmd_setup(args)
    if args.action == 'build-client':
        return cmd_build_client(args)
    return cmd_run(args)


if __name__ == '__main__':
    raise SystemExit(main())
