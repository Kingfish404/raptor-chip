"""Consolidated unit tests for performance/test_sampling.py."""


import json
from pathlib import Path
import tempfile
import unittest
from capture import FILES, reusable_points
from simpoints import digest
from run_samples import check_checkpoint_domain
import copy
import subprocess
import sys
from coalesce_profile import coalesce
from pc_reference import PcReference
from simpoints import digest, read_profile
import threading
from execution import run_logged
from filter_profile import derive, root
from simpoints import make_plan
from pc_reference import ALGORITHM, PcReference
from simpoints import cluster_rows, make_plan, read_profile, summarize
from prepare import checkpoint_union, full_plan
from run_model import validate_full_plan
from validate import evaluate
import shutil
from run_samples import matched_window


# --- test_capture.py ---
class CaptureReuseTests(unittest.TestCase):
    def prepare(self, root):
        directory = root / "sample"
        directory.mkdir()
        for name in FILES:
            (directory / name).write_text(name)
        (directory / "sample.json").write_text(json.dumps({"guest_start": 100}))
        hashes = {name: name + "-hash" for name in ("nemu", "firmware", "dtb")}
        parent = {"schema": "raptor-sample-capture-v1", "complete": True,
                  "inputs": {name: {"sha256": value} for name, value in hashes.items()},
                  "points": [{"id": "original-label", "directory": "sample",
                              "files": {name: digest(directory / name) for name in FILES}}]}
        path = root / "capture.json"
        path.write_text(json.dumps(parent))
        return path, hashes, directory

    def test_reuse_is_by_native_retirement_offset_and_preserves_source_identity(self):
        with tempfile.TemporaryDirectory() as temporary:
            path, hashes, directory = self.prepare(Path(temporary))
            available, sources = reusable_points([path], hashes)
            self.assertEqual(available[100][0], directory)
            self.assertEqual(sources[0]["sha256"], digest(path))

    def test_changed_ram_or_different_firmware_is_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            path, hashes, directory = self.prepare(Path(temporary))
            with self.assertRaisesRegex(ValueError, "different input"):
                reusable_points([path], {**hashes, "firmware": "different"})
            (directory / "mem_pmem.bin").write_text("changed RAM")
            with self.assertRaisesRegex(ValueError, "checkpoint changed"):
                reusable_points([path], hashes)

    def test_incomplete_capture_cannot_be_reused(self):
        with tempfile.TemporaryDirectory() as temporary:
            path, hashes, _ = self.prepare(Path(temporary))
            parent = json.loads(path.read_text())
            parent["complete"] = False
            path.write_text(json.dumps(parent))
            with self.assertRaisesRegex(ValueError, "incomplete capture"):
                reusable_points([path], hashes)

    def test_user_thread_identity_is_checked_before_replay(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "state.txt").write_text(
                "xlen=64\npriv=0\ncsr_satp=0x800090000009452a\ngpr4=0x3fe0ec5880\n")
            domain = {"mode": "user", "satp_root": "0x800000000009452a",
                      "thread_pointer": "0x3fe0ec5880"}
            check_checkpoint_domain(directory, domain)
            with self.assertRaisesRegex(ValueError, "different user thread"):
                check_checkpoint_domain(directory, {**domain, "thread_pointer": "0x3ff7dadde0"})
            with self.assertRaisesRegex(ValueError, "address space"):
                check_checkpoint_domain(directory, {**domain, "satp_root": "0x8000000000012345"})


# --- test_coalesce_profile.py ---
class CoalesceTests(unittest.TestCase):
    def fixture(self, path):
        pcs = [0x80001000 + 2 * (i % 19) for i in range(160)]
        write_profile(path, pcs, 16)
        records = [json.loads(line) for line in path.read_text().splitlines()]
        for row in records[:-1]:
            start, count = row['start'], row['instructions']
            row.update(guest_start=1000 + 2 * start, start_pc=hex(pcs[start]),
                next_pc=hex(pcs[(start + count) % len(pcs)]),
                start_signature=f'{start:016x}', end_signature=f'{start + count:016x}',
                privileges=[count, 0, 0, 0], trapped_attempts=1)
        path.write_text(''.join(json.dumps(row) + '\n' for row in records))
        return pcs, records

    def test_merging_preserves_native_offsets_prefixes_counts_and_pc_stream(self):
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / 'source.jsonl'
            pcs, records = self.fixture(source)
            before = copy.deepcopy(records)
            rows = list(coalesce(iter(records[:-1]), 64))
            self.assertEqual(records, before)
            self.assertEqual([r['instructions'] for r in rows], [64, 64, 32])
            self.assertEqual([r['guest_start'] for r in rows], [1000, 1128, 1256])
            self.assertEqual(rows[0]['start_signature'], records[0]['start_signature'])
            self.assertEqual(rows[0]['end_signature'], records[3]['end_signature'])
            self.assertEqual(rows[0]['next_pc'], records[3]['next_pc'])
            self.assertEqual(rows[0]['blocks'], {'0:0:1000': 64})
            self.assertEqual(rows[0]['privileges'], [64, 0, 0, 0])
            self.assertEqual(sum(r['trapped_attempts'] for r in rows), 10)
            target = Path(temporary) / 'merged.jsonl'
            target.write_text(''.join(json.dumps(r) + '\n' for r in [*rows, records[-1]]))
            read_profile(target)
            reference = PcReference(target, digest(target), {'mode': 'all'})
            actual = window(pcs, 64, [0, 1, 5, 64, 95])
            self.assertTrue(reference.verify(actual, {
                'checkpoint_start': 64, 'start_pc': actual['start_pc']})['complete'])

    def test_splitting_gaps_and_partial_pc_metadata_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            _, records = self.fixture(Path(temporary) / 'source.jsonl')
            with self.assertRaisesRegex(ValueError, 'split'):
                list(coalesce(records[:-1], 24))
            wrong = copy.deepcopy(records[:-1])
            wrong[1]['start'] += 1
            with self.assertRaisesRegex(ValueError, 'contiguous'):
                list(coalesce(wrong, 64))
            del records[1]['pc_band']
            with self.assertRaisesRegex(ValueError, 'incomplete native PC'):
                list(coalesce(records[:-1], 64))

    def test_cli_retains_markers_domain_and_source_provenance(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'source.jsonl'
            _, records = self.fixture(source)
            marker = {'schema': 'raptor-bbv-marker-v1', 'roi_instruction': 80,
                      'guest_instruction': 1160, 'text': 'kernel phase'}
            source.write_text(''.join(json.dumps(r) + '\n' for r in [marker, *records]))
            manifest = root / 'source.json'
            manifest.write_text(json.dumps({'schema': 'raptor-bbv-profile-v1', 'complete': True,
                'bbv_sha256': digest(source), 'retired': 160, 'entropy_policy': 'fixed-dtb-v1',
                'inputs': {'nemu': {'sha256': 'producer'}}}))
            command = [sys.executable, str(Path(__file__).with_name('coalesce_profile.py')),
                '--bbv', str(source), '--profile-manifest', str(manifest), '--interval', '64',
                '--output', str(root / 'output')]
            subprocess.run(command, check=True, capture_output=True)
            output = root / 'output'
            _, footer = read_profile(output / 'profile.bbv.jsonl')
            self.assertEqual(footer['markers'], [marker])
            result = json.loads((output / 'profile.json').read_text())
            self.assertEqual(result['inputs'], {'nemu': {'sha256': 'producer'}})
            self.assertFalse(result['derivation']['retirement_stream_changed'])
            self.assertEqual(result['derivation']['bbv_sha256'], digest(source))
            source.write_text(source.read_text() + '\n')
            command[-1] = str(root / 'changed')
            failure = subprocess.run(command, capture_output=True)
            self.assertNotEqual(failure.returncode, 0)
            self.assertFalse((root / 'changed').exists())


# --- test_execution.py ---
class ExecutionTests(unittest.TestCase):
    def test_fatal_guest_output_cannot_be_a_successful_run(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run_logged([sys.executable, "-c", "print('Kernel panic - test')"],
                                Path(directory) / "run.log", 5)
        self.assertTrue(result["fatal"])
        self.assertFalse(result["timed_out"])

    def test_host_timeout_terminates_owned_process(self):
        with tempfile.TemporaryDirectory() as directory:
            result = run_logged([sys.executable, "-c", "import time; time.sleep(30)"],
                                Path(directory) / "run.log", 0.1)
        self.assertTrue(result["timed_out"])
        self.assertNotEqual(result["returncode"], 0)
        self.assertLess(result["wall_seconds"], 10)

    def test_fatal_diagnostic_before_large_log_tail_is_not_lost(self):
        with tempfile.TemporaryDirectory() as directory:
            command = "import sys; sys.stdout.write('Kernel panic\\n' + 'x' * 1048576)"
            result = run_logged([sys.executable, "-c", command],
                                Path(directory) / "run.log", 5)
        self.assertTrue(result["fatal"])

    def test_cancellation_terminates_the_owned_session(self):
        stop = threading.Event()
        timer = threading.Timer(.1, stop.set)
        with tempfile.TemporaryDirectory() as directory:
            timer.start()
            try:
                result = run_logged([sys.executable, "-c", "import time; time.sleep(30)"],
                                    Path(directory) / "run.log", 10, stop=stop)
            finally:
                timer.cancel()
        self.assertTrue(result["cancelled"])
        self.assertNotEqual(result["returncode"], 0)
        self.assertLess(result["wall_seconds"], 5)


# --- test_filter_profile.py ---
class UserDomainTests(unittest.TestCase):
    def test_coalesces_uncertain_boundaries_and_preserves_absolute_capture_offsets(self):
        satp = 0x800090000009452A
        selected = root(satp)
        rows = []
        for index, (user, kernel) in enumerate([(100, 0), (70, 30), (100, 0), (20, 80)]):
            blocks = {f"0:{satp:x}:{0x1000 + index * 4:x}": user}
            if kernel:
                blocks[f"1:{satp:x}:ffffffff80000000"] = kernel
            rows.append({"schema": "raptor-bbv-v1", "start": index * 100,
                         "instructions": 100, "guest_start": 10000 + index * 100,
                         "start_pc": hex(0x1000 + index * 4), "blocks": blocks,
                         "start_signature": f"{index:016x}", "end_signature": f"{index+1:016x}"})
            rows[-1].update(pc_digest_algorithm="rotate-xor-pc-v1", pc_digest_start="0",
                            pc_digest_end="1", pc_band=[["0x1000", "1"]], last_pc="0x1000")
        filtered = list(derive(rows, selected))
        self.assertEqual([row["instructions"] for row in filtered], [170, 120])
        self.assertEqual([row["start"] for row in filtered], [0, 170])
        self.assertEqual([row["guest_start"] for row in filtered], [10000, 10200])
        self.assertEqual(filtered[0]["end_signature"], filtered[1]["start_signature"])
        self.assertEqual(sum(filtered[1]["blocks"].values()), 120)
        for row in filtered:
            self.assertTrue(all(field not in row for field in (
                "pc_digest_algorithm", "pc_digest_start", "pc_digest_end", "pc_band", "last_pc")))

    def test_asid_rollover_preserves_process_root_and_requires_pure_user_start(self):
        satp = 0x800090000009452A
        self.assertEqual(root(satp), root(0x800010000009452A))
        self.assertNotEqual(root(satp), root(satp + 1))
        mixed = {"instructions": 100, "blocks": {f"0:{satp:x}:1000": 90,
                 f"1:{satp:x}:ffffffff80000000": 10}}
        self.assertEqual(list(derive([mixed], root(satp))), [])

    def test_verified_capture_can_anchor_a_mixed_interval_without_guessing_its_first_pc(self):
        satp = 0x800090000009452A
        rows = [{"start": i * 100, "instructions": 100, "guest_start": 1000 + i * 100,
                 "start_pc": hex(0x1000 + i * 4), "start_signature": str(i),
                 "end_signature": str(i + 1), "blocks": {
                     f"0:{satp:x}:1000": 90, f"1:{satp:x}:ffffffff80000000": 10}}
                for i in range(4)]
        boundary = {1100: {"pc": "0x1004", "signature": "1"},
                    1300: {"pc": "0x100c", "signature": "3"}}
        filtered = list(derive(rows, root(satp), boundary))
        self.assertEqual([row["guest_start"] for row in filtered], [1100, 1300])
        self.assertEqual([row["instructions"] for row in filtered], [180, 90])
        boundary[1100]["signature"] = "wrong"
        with self.assertRaisesRegex(ValueError, "fingerprint"):
            list(derive(rows, root(satp), boundary))


# --- test_pc_reference.py ---
def signature(pcs):
    value = 0
    for pc in pcs:
        value = (((value << 7) & ((1 << 64) - 1)) | (value >> 57)) ^ pc ^ 0x9E3779B97F4A7C15
    return value


def write_profile(path, pcs, interval):
    rows = []
    for start in range(0, len(pcs), interval):
        count = min(interval, len(pcs) - start)
        rows.append({"schema": "raptor-bbv-v1", "start": start, "instructions": count,
            "blocks": {"0:0:1000": count}, "pc_digest_algorithm": ALGORITHM,
            "pc_digest_start": f"{signature(pcs[:start]):016x}",
            "pc_digest_end": f"{signature(pcs[:start + count]):016x}",
            "last_pc": hex(pcs[start + count - 1]),
            "pc_band": [[hex(pcs[start + i - 1]), f"{signature(pcs[:start + i]):016x}"]
                        for i in range(1, min(count, 64) + 1)]})
    rows.append({"schema": "raptor-bbv-end-v1", "retired": len(pcs), "complete": True})
    path.write_text("".join(json.dumps(row) + "\n" for row in rows))


def window(pcs, checkpoint, counts):
    return {"complete": True, "signature_algorithm": ALGORITHM, "start_pc": hex(pcs[checkpoint]),
        "retirement_domain": {"mode": "all"}, "boundaries": [
            {"instructions": count, "last_pc": hex(pcs[checkpoint + count - 1]) if count else "0x0",
             "signature": f"{signature(pcs[checkpoint:checkpoint + count]):016x}"}
            for count in counts]}


class PcReferenceTests(unittest.TestCase):
    def test_checkpoint_digest_is_rebased_and_detects_divergence(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "profile.jsonl"
            pcs = [0xFFFFFFFF80001000 + 4 * (i % 17) for i in range(160)]
            write_profile(path, pcs, 8)
            reference = PcReference(path, digest(path), {"mode": "all"})
            actual = window(pcs, 8, [0, 1, 4, 64, 128])
            point = {"checkpoint_start": 8, "start_pc": actual["start_pc"]}
            self.assertTrue(reference.verify(actual, point)["complete"])
            actual["boundaries"][-1]["signature"] = "0000000000000000"
            with self.assertRaisesRegex(ValueError, "differs from native"):
                reference.verify(actual, point)

    def test_unrecorded_progress_and_missing_native_bands_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "profile.jsonl"
            pcs = [0x80001000 + 2 * i for i in range(256)]
            write_profile(path, pcs, 128)
            reference = PcReference(path, digest(path), {"mode": "all"})
            actual = window(pcs, 0, [0, 65])
            with self.assertRaisesRegex(ValueError, "no boundary"):
                reference.verify(actual, {"checkpoint_start": 0, "start_pc": actual["start_pc"]})
            rows = [json.loads(line) for line in path.read_text().splitlines()]
            del rows[0]["pc_band"]
            path.write_text("".join(json.dumps(row) + "\n" for row in rows))
            with self.assertRaises((KeyError, ValueError)):
                PcReference(path, digest(path), {"mode": "all"})

    def test_corrupt_band_and_changed_profile_hash_are_rejected(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "profile.jsonl"
            write_profile(path, list(range(128)), 128)
            before = digest(path)
            rows = [json.loads(line) for line in path.read_text().splitlines()]
            rows[0]["pc_band"][2][1] = "1"
            path.write_text("".join(json.dumps(row) + "\n" for row in rows))
            with self.assertRaisesRegex(ValueError, "differs from the selected"):
                PcReference(path, before, {"mode": "all"})
            with self.assertRaisesRegex(ValueError, "band digest"):
                PcReference(path, digest(path), {"mode": "all"})


# --- test_simpoints.py ---
class SamplingTests(unittest.TestCase):
    def test_distinct_phases_and_partial_tail_keep_instruction_weights(self):
        rows = [dict(start=i * 100, instructions=100, blocks={"loop": 100}) for i in range(20)]
        rows.append(dict(start=2000, instructions=10, blocks={"cleanup": 10}))
        representatives = cluster_rows(rows)
        self.assertEqual(len(representatives), 2)
        self.assertEqual(sorted(n for _, n in representatives), [10, 2000])
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "profile"
            source.write_text("input identity")
            plan = make_plan(source, rows, {"complete": True},
                             [{"name": "test", "start": 0, "end": 2010}], 50)
        self.assertAlmostEqual(sum(p["weight"] for p in plan["regions"][0]["points"]), 1)
        self.assertEqual(sum(p["represented_instructions"]
                             for p in plan["regions"][0]["points"]), 2010)

    def test_profile_refuses_truncation_bad_totals_and_noncontiguous_intervals(self):
        row = {"schema": "raptor-bbv-v1", "start": 0,
               "instructions": 100, "blocks": {"1": 100}}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile"
            path.write_text(json.dumps(row) + "\n")
            with self.assertRaisesRegex(ValueError, "not complete"):
                read_profile(path)
            self.assertEqual(len(read_profile(path, allow_prefix=True)[0]), 1)
            for update in ({"instructions": 99}, {"start": 1}):
                path.write_text(json.dumps({**row, **update}) + "\n")
                with self.assertRaises(ValueError):
                    read_profile(path, allow_prefix=True)

    def test_qemu_vectors_require_explicit_prefix_scope(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile"
            path.write_text("T:1:80 :2:20\nT:2:10\n")
            rows, footer = read_profile(path, allow_prefix=True)
        self.assertIsNone(footer)
        self.assertEqual([r["instructions"] for r in rows], [100, 10])
        self.assertEqual(rows[1]["start"], 100)

    def test_subtest_boundary_cannot_silently_drop_crossing_interval(self):
        rows = [dict(start=0, instructions=100, blocks={"loop": 100})]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile"
            path.write_text("input")
            with self.assertRaisesRegex(ValueError, "boundaries"):
                make_plan(path, rows, None, [{"name": "test", "start": 1, "end": 100}], 0)

    def test_warmup_starts_on_a_fingerprinted_profile_boundary(self):
        rows = [dict(start=i * 100, instructions=100, blocks={str(i): 100},
                     start_signature=f"{i:016x}", guest_start=1000 + i * 100)
                for i in range(3)]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "profile"
            path.write_text("input")
            plan = make_plan(path, rows, {"complete": True},
                             [{"name": "test", "start": 0, "end": 300}], 50, kmax=3)
        for point in plan["regions"][0]["points"]:
            self.assertEqual(point["checkpoint_start"] % 100, 0)
            self.assertEqual(point["checkpoint_guest_start"], 1000 + point["checkpoint_start"])
            self.assertEqual(point["checkpoint_signature"], f"{point['checkpoint_start'] // 100:016x}")

    def test_cpi_aggregation_does_not_average_ipc(self):
        points = [dict(id="a", start=0, instructions=100, weight=0.25),
                  dict(id="b", start=100, instructions=100, weight=0.75)]
        plan = {"schema": "raptor-sample-plan-v1", "regions": [
            {"name": "test", "instructions": 1000, "points": points}]}
        runs = [dict(profile="base", id=p["id"], start=p["start"], instructions=100,
                     cycles=cycles, passed=True) for p, cycles in zip(points, (100, 400))]
        result = summarize(plan, runs)
        self.assertTrue(result["complete"])
        self.assertEqual(result["regions"][0]["profiles"]["base"]["cycles"], 3250)
        result = summarize(plan, runs[:1])
        self.assertFalse(result["complete"])
        self.assertEqual(result["regions"][0]["profiles"], {})

    def test_duplicate_measurements_and_wrong_instruction_start_are_rejected(self):
        plan = {"schema": "raptor-sample-plan-v1", "regions": [
            {"name": "test", "instructions": 100, "points": [
                dict(id="a", start=0, instructions=100, weight=1)]}]}
        row = dict(profile="base", id="a", start=1, instructions=100, cycles=100, passed=True)
        with self.assertRaisesRegex(ValueError, "start"):
            summarize(plan, [row])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            summarize(plan, [row, row])


# --- test_validation.py ---
GATES = {"cycle_error_percent": 5, "speedup_error_percent": 5,
         "warmup_change_percent": 1, "minimum_wall_speedup": 2,
         "minimum_models": 2, "ranking_tie_percent": 1}


class ValidationTests(unittest.TestCase):
    def result(self, name, kind, warmup, cycles):
        identifier = "kernel:full" if kind == "full" else "kernel:0"
        length = 1000 if kind == "full" else 100
        window = {"schema": "raptor-window-v1", "complete": True,
                  "warmup": warmup, "instructions": length, "start_pc": "0x80000000",
                  "boundaries": [{"instructions": warmup, "cycle": 100,
                                  "signature": "1", "last_pc": "0x80000004"},
                                 {"instructions": warmup + length,
                                  "cycle": 100 + cycles * length / 1000,
                                  "signature": "2", "last_pc": "0x80000008"}]}
        return {"schema": "raptor-model-evaluation-v1", "complete": True,
                "kind": kind, "name": name, "profile_sha256": "trace", "profile_inputs": {},
                "inputs": {"model": name, "reference": "ref", "mrom": "rom"},
                "settings": {"warmup": warmup}, "read_latency": 20, "write_latency": 30,
                "difftest": True, "jobs": 1, "wall_seconds": 100 if kind == "full" else 10,
                "execution_wall_seconds": 99 if kind == "full" else 9,
                "runs": [{"id": identifier, "passed": True, "returncode": 0, "window": window}],
                "measurements": [{"id": identifier, "instructions": length,
                                  "start": 100, "boundary_shift": 0}],
                "regions": [{"name": "kernel", "start": 100, "end": 1100, "instructions": 1000}],
                "estimates": {"complete": True, "regions": [
                    {"name": "kernel", "profiles": {name: {"cycles": cycles}}}]}}

    def run_study(self, mutate=None, selected=100):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cases = []
            for name, cycles in (("baseline", 2000), ("candidate", 1000)):
                full = self.result(name, "full", 300, cycles)
                full_path = root / (name + "-full.json")
                full_path.write_text(json.dumps(full))
                for warmup in (0, 100, 300):
                    sample = self.result(name, "sample", warmup,
                                         cycles * (1.1 if warmup == 0 else 1.002))
                    if mutate:
                        mutate(sample)
                    sample_path = root / f"{name}-{warmup}.json"
                    sample_path.write_text(json.dumps(sample))
                    cases.append((full_path, sample_path))
            return evaluate(cases, GATES, selected)

    def test_full_cycle_error_cost_and_architecture_ranking(self):
        result = self.run_study()
        self.assertTrue(result["complete"])
        self.assertEqual(len(result["comparisons"]), 6)
        self.assertTrue(result["rankings"][0]["ranking_preserved"])
        self.assertEqual(result["rankings"][0]["full_speedup"], 2)
        self.assertAlmostEqual(result["comparisons"][1]["cycle_error_percent"], .2)

    def test_memory_or_roi_mismatch_is_not_an_accuracy_result(self):
        with self.assertRaisesRegex(ValueError, "read_latency"):
            self.run_study(lambda sample: sample.update(read_latency=0))
        def change(sample):
            sample["regions"][0]["end"] += 1
        with self.assertRaisesRegex(ValueError, "regions"):
            self.run_study(change)

    def test_failed_difftest_cannot_be_a_complete_study(self):
        def change(sample):
            sample["runs"][0]["passed"] = False
        with self.assertRaisesRegex(ValueError, "failed"):
            self.run_study(change)

    def test_different_user_instruction_stream_cannot_establish_model_ranking(self):
        def change(sample):
            if sample["name"] == "candidate":
                sample["runs"][0]["window"]["boundaries"][-1]["signature"] = "different"
        with self.assertRaisesRegex(ValueError, "diverged"):
            self.run_study(change)

    def test_selecting_largest_warmup_does_not_fake_convergence(self):
        def change(sample):
            if sample["settings"]["warmup"] == 100:
                sample["estimates"]["regions"][0]["profiles"][sample["name"]]["cycles"] *= 1.02
        result = self.run_study(change, selected=300)
        self.assertFalse(result["complete"])
        self.assertTrue(any("warmup change" in error for error in result["errors"]))

    def test_short_samples_cannot_be_labeled_as_full_references(self):
        plan = {"regions": [{"start": 100, "instructions": 1000, "points": [
            {"start": 100, "instructions": 100, "weight": 1}]}]}
        with self.assertRaisesRegex(ValueError, "entire ROI"):
            validate_full_plan(plan)

    def test_prelude_warmup_and_capture_union_keep_exact_native_offsets(self):
        rows = [{"start": i * 100, "instructions": 100, "blocks": {str(i): 100},
                 "guest_start": 10000 + i * 100, "start_pc": hex(0x80000000 + i * 4),
                 "start_signature": f"{i:016x}"} for i in range(5)]
        regions = [{"name": "test", "start": 200, "end": 500, "warmup_start": 0}]
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "trace"
            source.write_text("identity")
            plan = make_plan(source, rows, {"complete": True}, regions, 200, kmax=3)
        reference = full_plan(plan, rows, regions, 200)
        validate_full_plan(reference)
        point = reference["regions"][0]["points"][0]
        self.assertEqual((point["checkpoint_guest_start"], point["warmup"]), (10000, 200))
        union = checkpoint_union([plan, copy.deepcopy(plan), reference])
        offsets = [point["checkpoint_guest_start"] for region in union["regions"]
                   for point in region["points"]]
        self.assertEqual(len(offsets), len(set(offsets)))


# --- test_windows.py ---
ROOT = Path(__file__).resolve().parents[2]


class WindowTests(unittest.TestCase):
    xlen = 64

    @classmethod
    def setUpClass(cls):
        if not shutil.which("c++"):
            raise unittest.SkipTest("C++ compiler required")
        cls.temporary = tempfile.TemporaryDirectory()
        cls.work = Path(cls.temporary.name)
        generated = cls.work / "generated"
        generated.mkdir()
        (generated / "autoconf.h").write_text(f"#define CONFIG_ISA{cls.xlen} 1\n")
        driver = cls.work / "driver.cc"
        driver.write_text('''#include <generated/autoconf.h>
#include <sample_window.h>
#include <cstdlib>
#include <cstring>
static uint64_t observed_cycle, observed_retired;
PmuSnapshot counters() {
  const uint64_t cycles = 1000000 + observed_cycle;
  return {{"active_cycle", cycles}, {"instr_cnt", observed_retired},
          {"dispatch_cycles_work", cycles}, {"dispatch_capacity", 4 * cycles},
          {"dispatch_accepted", 2 * cycles}, {"dispatch_unfilled_work", 2 * cycles}};
}
int main(int argc, char **argv) {
  unsigned width = std::strtoul(argv[2], nullptr, 10);
  bool early = argc > 3 && !std::strcmp(argv[3], "early");
  bool traps = argc > 3 && !std::strcmp(argv[3], "traps");
  bool threads = argc > 3 && !std::strcmp(argv[3], "threads");
  bool delayed_start = argc > 3 && !std::strcmp(argv[3], "pmu-start");
  bool zero_warmup = delayed_start || (argc > 3 && !std::strcmp(argv[3], "pmu-zero"));
  bool pmu = zero_warmup || (argc > 3 && !std::strcmp(argv[3], "pmu"));
  if (pmu) sample_window_set_pmu_provider(counters);
#ifdef CONFIG_ISA64
  constexpr uint64_t Root = 0x800000000009452a, Alias = 0x800090000009452a;
  constexpr uint64_t OtherRoot = 0x8000900000012345;
  constexpr uint64_t Worker = 0x3fe0ec5880, Controller = 0x3ff7dadde0;
#else
  constexpr uint64_t Root = 0x8009452a, Alias = 0x8049452a, OtherRoot = 0x80412345;
  constexpr uint64_t Worker = 0xec5880, Controller = 0xf7dadde0;
#endif
  if (threads) {
    sample_window_set_user_satp(Root);
    sample_window_set_user_thread(Worker);
  }
  sample_window_configure(argv[1], zero_warmup ? 0 : 4, 16,
                          delayed_start, 0x80000010, true);
  sample_window_commit(0x20000000, 0x13, 1, 0, false);
  if (!sample_window_finish(true)) return 2; // Reset is not a measured run.
  sample_window_activate();
  unsigned count = 0;
  for (unsigned cycle = 1; cycle <= (early ? 5u : 100u); cycle++) {
    sample_window_before_cycle(0x80000000 + count * 4);
    observed_cycle = cycle;
    bool fault = traps && cycle == 5;
    uint32_t inst = traps && cycle == 2 ? 0x73 :
                    traps && cycle == 8 ? 0x100073 : 0x13;
    for (unsigned slot = 0; slot < width; slot++) {
      if (!sample_is_retired(inst, fault)) continue;
      unsigned privilege = threads && cycle == 14 ? 1 : 0;
      uint64_t satp = threads && cycle == 12 ? OtherRoot : Alias;
      uint64_t tp = threads && cycle >= 5 && cycle <= 8 ? Controller : Worker;
      if (!sample_window_accept(privilege, satp, tp)) continue;
      sample_window_commit(0x80000000 + count * 4, inst, cycle, count, !count);
      count++;
      observed_retired++;
    }
    if (sample_window_cycle(cycle, count)) break;
  }
  return sample_window_finish(true) ? 0 : 1;
}
''')
        cls.executable = cls.work / "window-driver"
        subprocess.run(["c++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-I", str(cls.work), "-I", str(ROOT / "sim/include"), str(driver),
                        str(ROOT / "sim/csrc/monitor/cpu/sample_window.cc"),
                        "-o", str(cls.executable)], check=True, capture_output=True)

    @classmethod
    def tearDownClass(cls):
        cls.temporary.cleanup()

    def run_window(self, width, early=False, traps=False, threads=False, pmu=False,
                   zero_warmup=False, delayed_start=False):
        output = Path(tempfile.mkdtemp(dir=self.work)) / "window.json"
        process = subprocess.run([str(self.executable), str(output), str(width)] +
                                 (["early"] if early else ["traps"] if traps else
                                  ["threads"] if threads else ["pmu-start"] if delayed_start else
                                  ["pmu-zero"] if zero_warmup else
                                  ["pmu"] if pmu else []), check=False)
        return process.returncode, json.loads(output.read_text())

    def test_single_and_dual_commit_measure_the_same_instruction_stream(self):
        old_rc, before = self.run_window(1)
        new_rc, after = self.run_window(2)
        self.assertEqual((old_rc, new_rc), (0, 0))
        point = dict(start=1000, warmup=4, instructions=16, start_pc="0x80000010")
        measurement = matched_window(before, after, point)
        self.assertEqual(measurement["baseline_cycles"], 16)
        self.assertEqual(measurement["candidate_cycles"], 8)
        self.assertLess(len(before["boundaries"]), 100)
        end = next(row for row in after["boundaries"] if row["instructions"] == 20)
        end["signature"] = "bad"
        with self.assertRaisesRegex(ValueError, "streams diverged"):
            matched_window(before, after, point)
        after["start_pc"] = "0xdeadbeef"
        with self.assertRaisesRegex(ValueError, "measurement PC"):
            matched_window(before, after, point)

    def test_early_stop_is_explicitly_incomplete(self):
        returncode, window = self.run_window(1, early=True)
        self.assertEqual(returncode, 1)
        self.assertFalse(window["complete"])
        with self.assertRaisesRegex(ValueError, "incomplete"):
            matched_window(window, window, dict(warmup=4, instructions=16))

    def test_pmu_uses_matched_boundaries_and_excludes_the_counter_prefix(self):
        for width in (1, 2, 4):
            with self.subTest(width=width):
                rc, window = self.run_window(width, pmu=True)
                self.assertEqual(rc, 0)
                result = matched_window(window, window, dict(start=0, warmup=4, instructions=16))
                counters = result["baseline_pmu"]
                self.assertEqual(counters["active_cycle"], 16 // width)
                self.assertEqual(counters["instr_cnt"], 16)
                self.assertEqual(counters["dispatch_capacity"], 4 * result["baseline_cycles"])
                self.assertEqual(counters, result["candidate_pmu"])

    def test_invalid_pmu_snapshots_are_rejected(self):
        for corruption, message in (("decrease", "decreased"), ("cycles", "active cycles"),
                                    ("slots", "slot accounting"), ("missing", "counter set")):
            with self.subTest(corruption=corruption):
                rc, window = self.run_window(2, pmu=True)
                self.assertEqual(rc, 0)
                end = next(b for b in window["boundaries"] if b["instructions"] == 20)
                if corruption == "decrease":
                    end["pmu"]["active_cycle"] = 0
                elif corruption == "cycles":
                    end["pmu"]["active_cycle"] += 1
                elif corruption == "slots":
                    end["pmu"]["dispatch_accepted"] += 1
                else:
                    del end["pmu"]["instr_cnt"]
                with self.assertRaisesRegex(ValueError, message):
                    matched_window(window, window, dict(start=0, warmup=4, instructions=16))

    def test_zero_warmup_pmu_excludes_the_first_cycle_from_the_start_snapshot(self):
        for width in (1, 2, 4):
            for delayed in (False, True):
                with self.subTest(width=width, delayed=delayed):
                    rc, window = self.run_window(width, zero_warmup=True, delayed_start=delayed)
                    self.assertEqual(rc, 0)
                    point = dict(start=0, warmup=0, instructions=16)
                    result = matched_window(window, window, point)
                    self.assertEqual(result["baseline_cycles"], 16 // width)
                    self.assertEqual(result["baseline_pmu"]["active_cycle"], 16 // width)
                    self.assertEqual(result["baseline_pmu"]["instr_cnt"], 16)

    def test_fault_and_system_exception_cycles_cost_time_but_do_not_retire(self):
        before_rc, before = self.run_window(1)
        after_rc, after = self.run_window(1, traps=True)
        self.assertEqual((before_rc, after_rc), (0, 0))
        result = matched_window(before, after,
                                dict(start=0, warmup=4, instructions=16, start_pc="0x80000010"))
        self.assertEqual(result["baseline_cycles"], 16)
        self.assertEqual(result["candidate_cycles"], 17)

    def test_same_address_space_other_thread_and_kernel_cycles_remain_charged(self):
        old_rc, before = self.run_window(1)
        new_rc, after = self.run_window(1, threads=True)
        self.assertEqual((old_rc, new_rc), (0, 0))
        measured = matched_window(before, after, dict(start=0, warmup=4, instructions=16))
        self.assertEqual(measured["baseline_cycles"], 16)
        self.assertEqual(measured["candidate_cycles"], 22)
        worker = 0x3FE0EC5880 if self.xlen == 64 else 0xEC5880
        self.assertEqual(after["retirement_domain"]["thread_pointer"], hex(worker))


class Window32Tests(WindowTests):
    xlen = 32


if __name__ == "__main__":
    unittest.main()
