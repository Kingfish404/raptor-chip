#!/usr/bin/env python3
"""Check checkpoint save/load persistence for mstateen0 and senvcfg.

Verifies that:
1. Saving in S-mode with mstateen0 (SE0|ENVCFG) and senvcfg (CBCFE=0x40)
   exports both CSRs to state.txt and restores cleanly so S-mode csrr/csrw
   senvcfg, csrr sstateen0, and U-mode cbo.flush succeed without SIGILL.
2. Loading a legacy snapshot missing csr_mstateen0(h) or a mismatched snapshot
   with csr_mstateen0(h)=0 and csr_senvcfg!=0 emits a clear warning advising
   --isa-extensions=rva23.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('npc', 'reference', 'mrom', 'elf', 'image', 'output'):
        parser.add_argument('--' + key, type=Path, required=True)
    parser.add_argument('--xlen', type=int, choices=(32, 64), required=True)
    parser.add_argument('--nm', default='riscv64-elf-nm')
    parser.add_argument('--delays', nargs='+', type=int, default=[0, 63])
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    inputs = {key: getattr(args, key).resolve()
              for key in ('npc', 'reference', 'mrom', 'elf', 'image')}
    for path in inputs.values():
        if not path.is_file():
            parser.error(f'missing input: {path}')
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    symbols = {}
    for line in subprocess.check_output([args.nm, str(inputs['elf'])], text=True).splitlines():
        fields = line.split()
        if len(fields) == 3:
            symbols[fields[2]] = int(fields[0], 16)
    mstateen0_key = 'csr_mstateen0' if args.xlen == 64 else 'csr_mstateen0h'
    mstateen0_expected = 0xc000000000000000 if args.xlen == 64 else 0xc0000000
    result = {'xlen': args.xlen, 'inputs': {
        key: {'path': str(path), 'sha256': sha(path)} for key, path in inputs.items()},
        'runs': [], 'passed': False}
    try:
        for delay in args.delays:
            case = output / f'delay{delay}'
            case.mkdir()
            snapshot = case / 'snapshot'
            base = [str(inputs['npc']), '-b', '-n', '--no-lightsss', '-t', '60',
                    f'--mem-random-delay={delay}', '--mem-random-seed=42',
                    '-d', str(inputs['reference']), '-r', str(inputs['mrom'])]

            def run(kind, options, expect_pass=True):
                command = base + options + [str(inputs['image'])]
                log = case / (kind + '.log')
                record = {'kind': kind, 'delay': delay, 'command': command, 'log': str(log)}
                result['runs'].append(record)
                with log.open('w') as stream:
                    rc = subprocess.run(command, cwd=root / 'sim', stdout=stream,
                                        stderr=subprocess.STDOUT, timeout=120).returncode
                text = log.read_text()
                record.update(returncode=rc, sha256=sha(log))
                if expect_pass:
                    assert rc == 0 and not any(token in text for token in (
                        '[ERROR]', 'HIT BAD TRAP', 'Assertion failed', 'mismatch',
                        'checkpoint: WARNING:')), log
                    if kind != 'save':
                        assert 'HIT GOOD TRAP' in text and 'resynchronized difftest REF' in text, log
                record['passed'] = True
                return text

            run('save', [f'--ckpt-save={snapshot}',
                         f'--ckpt-pc=0x{symbols["checkpoint_stateen"]:x}', '--ckpt-save-exit'])
            state_file = snapshot / 'state.txt'
            original = state_file.read_text()
            (case / 'original-state.txt').write_text(original)
            state = dict(line.split('=', 1) for line in original.splitlines() if '=' in line)
            assert int(state['csr_senvcfg'], 0) == 0x40, state
            assert int(state[mstateen0_key], 0) == mstateen0_expected, state

            run('load', [f'--ckpt-load={snapshot}'])

            if delay == args.delays[0]:
                # Legacy snapshot missing csr_mstateen0(h): must warn clearly.
                legacy = '\n'.join(
                    line for line in original.splitlines()
                    if not line.startswith(mstateen0_key + '=')) + '\n'
                try:
                    state_file.write_text(legacy)
                    warn_text = run('warn-legacy', [f'--ckpt-load={snapshot}'], expect_pass=False)
                    assert 'checkpoint: WARNING:' in warn_text and '--isa-extensions=rva23' in warn_text, warn_text
                finally:
                    state_file.write_text(original)

                # Mismatched snapshot with csr_mstateen0(h)=0 and csr_senvcfg!=0: must warn clearly.
                zeroed = '\n'.join(
                    f'{mstateen0_key}=0x0' if line.startswith(mstateen0_key + '=') else line
                    for line in original.splitlines()) + '\n'
                try:
                    state_file.write_text(zeroed)
                    warn_text = run('warn-zero-mstateen0', [f'--ckpt-load={snapshot}'], expect_pass=False)
                    assert 'checkpoint: WARNING:' in warn_text and '--isa-extensions=rva23' in warn_text, warn_text
                finally:
                    state_file.write_text(original)

            print(f'PASS RV{args.xlen} delay={delay}: mstateen0/senvcfg checkpoint & warnings',
                  flush=True)
        result['passed'] = True
    finally:
        (output / 'summary.json').write_text(json.dumps(result, indent=2) + '\n')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
