"""Consolidated unit tests for performance/test_fpga_perf.py."""


import base64
import copy
import json
from pathlib import Path
import random
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, call, patch

from fpga_cost import evaluate as evaluate_cost
from fpga_image import (PAGE, RAM, SRAM, SparseRam, dirty_pages, restore_image,
                        segment_digest, write_segments)
import fpga_replay
from fpga_validate import checked_case, evaluate
from pc_reference import ALGORITHM, PcReference
from run_samples import matched_window
from simpoints import digest
from test_sampling import window, write_profile


# --- test_fpga_cost.py ---
class FpgaCostTests(unittest.TestCase):
    def source(self):
        source = FpgaValidationTests().source("candidate", 1000)
        source["setup"] = [{"wall_seconds": 1000}]
        full, sample = source["cases"][:2]
        for case, costs in ((full, [10, 100, 100]), (sample, [20, 30, 30])):
            for run, cost in zip(case["runs"], costs):
                run.update(wall_seconds=cost, execution_wall_seconds=cost / 2)
        return source

    def test_first_repeat_and_setup_cannot_hide_total_cost(self):
        result = evaluate_cost(self.source(), "trace", 0)
        self.assertAlmostEqual(result["median_replay_wall_speedup"], 100 / 30)
        self.assertAlmostEqual(result["repeat_total_wall_speedup"], 210 / 80)
        self.assertEqual(result["first_observed_repetition_wall_speedup"], .5)
        self.assertAlmostEqual(result["setup_plus_repeats_component_ratio"], 1210 / 1080)
        self.assertEqual(result["full"]["repetitions"][0]["wall_seconds"], 10)

    def test_incomplete_mismatched_or_ambiguous_studies_are_rejected(self):
        source = self.source()
        source["complete"] = False
        with self.assertRaisesRegex(ValueError, "complete"):
            evaluate_cost(source, "trace", 0)
        source = self.source()
        source["cases"][1]["retirement_domain"] = {"mode": "user"}
        with self.assertRaisesRegex(ValueError, "retirement_domain"):
            evaluate_cost(source, "trace", 0)
        source = self.source()
        source["cases"].append(copy.deepcopy(source["cases"][0]))
        with self.assertRaisesRegex(ValueError, "one full"):
            evaluate_cost(source, "trace", 0)

    def test_unverified_windows_and_invalid_costs_are_rejected(self):
        source = self.source()
        source["cases"][1]["runs"][0]["delta_transfer"]["readback_verified"] = False
        with self.assertRaisesRegex(ValueError, "not verified"):
            evaluate_cost(source, "trace", 0)
        source = self.source()
        source["setup"][0]["wall_seconds"] = float("nan")
        with self.assertRaisesRegex(ValueError, "setup cost"):
            evaluate_cost(source, "trace", 0)
        source = self.source()
        source["cases"][0]["runs"][0]["execution_wall_seconds"] = 11
        with self.assertRaisesRegex(ValueError, "execution cost"):
            evaluate_cost(source, "trace", 0)


# --- test_fpga_image.py ---
class FpgaImageTests(unittest.TestCase):
    def image(self, root, name, pages):
        path = root / name
        path.mkdir()
        present = sorted(page for page, data in pages.items() if any(data))
        (path / "mem_pmem.bin").write_bytes(b"".join(pages[n] for n in present))
        (path / "mem_pmem.bin.meta").write_text(
            "size=0x10000\nchunk_size=0x1000\n" + f"chunks={len(present)}\n" +
            "".join(f"chunk={n * PAGE:#x}\n" for n in present))
        return SparseRam(path)

    def test_delta_restores_previous_target_and_every_cpu_dirty_page(self):
        rng = random.Random(421)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            base_data = {n: bytes([n]) * PAGE for n in range(16)}
            base = self.image(root, "base", base_data)
            previous = set()
            ram = dict(base_data)
            dirty = set()
            for iteration in range(8):
                target_data = dict(base_data)
                for n in rng.sample(range(16), 5):
                    target_data[n] = bytes([rng.randrange(256)]) * PAGE
                target = self.image(root, str(iteration), target_data)
                delta = base.difference(target)
                for page in previous | dirty | delta:
                    ram[page] = target.page(page)
                self.assertEqual(ram, target_data)
                dirty = set(rng.sample(range(16), 5))
                for page in dirty:
                    ram[page] = b"X" * PAGE
                previous = delta
                target.close()
            base.close()

    def test_sparse_zero_pages_and_transfer_hash(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            image = self.image(root, "one", {2: b"A" * PAGE})
            zero = root / "zero"
            zero.write_bytes(bytes(PAGE))
            segments = image.segments({1, 2}, zero_file=zero)
            descriptor = root / "segments"
            write_segments(descriptor, segments)
            self.assertEqual([row[0] for row in segments], [RAM + PAGE, RAM + 2 * PAGE])
            import hashlib
            self.assertEqual(segment_digest(segments),
                             hashlib.sha256(bytes(PAGE) + b"A" * PAGE).hexdigest())
            self.assertEqual(dirty_pages(b"\x06\x00", 16 * PAGE), {1, 2})
            image.close()

    def test_rejects_sparse_aliases_and_short_binary(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            image = self.image(root, "bad", {2: b"A" * PAGE})
            image.close()
            (root / "bad/mem_pmem.bin").write_bytes(b"x")
            with self.assertRaisesRegex(ValueError, "sparse RAM"):
                SparseRam(root / "bad")

    def test_device_prefix_fits_sram_and_preserves_trampoline_bytes(self):
        state = {f"plic_priority{n}": 1 for n in range(1, 32)}
        for context in range(2):
            state.update({f"plic_enable{context}": 0, f"plic_threshold{context}": 7})
        state.update(uart_lcr=3, uart_dll=5, uart_dlm=0, uart_mcr=0,
                     uart_scr=0, uart_fcr=1, uart_ier=0)
        stub = bytearray(4096)
        struct.pack_into("<I", stub, 588, 0x30200073)
        image, pc = restore_image(state, stub)
        self.assertEqual(len(image), 6144)
        self.assertEqual(pc, SRAM + 2048 + 588)
        self.assertEqual(image[2048:], stub)

    def test_tcl_transport_roundtrip_word_order_and_binary_segments(self):
        # Independent Tcl oracle for Vivado DATA's high-word-first encoding.
        script = Path(__file__).with_name("fpga_jtag.tcl").read_text()
        begin = script.index("proc transact")
        end = script.index('puts "RPT_READY"')
        mock = r'''
set master test
array set memory {}
proc create_hw_axi_txn {args} {
    global txn
    set txn $args
    return transfer
}
proc run_hw_axi {name} {
    global txn memory
    set address [expr 0x[lindex $txn [expr {[lsearch $txn -address] + 1}]]]
    set type [lindex $txn [expr {[lsearch $txn -type] + 1}]]
    if {$type eq "WRITE"} {
        set data [lindex $txn [expr {[lsearch $txn -data] + 1}]]
        foreach word [lreverse [split $data _]] {
            set memory($address) $word
            incr address 8
        }
    }
}
proc get_property {property txn_name} {
    global txn memory
    set address [expr 0x[lindex $txn [expr {[lsearch $txn -address] + 1}]]]
    set size [lindex $txn [expr {[lsearch $txn -len] + 1}]]
    set result [list]
    for {set i 0} {$i < $size} {incr i} {
        lappend result $memory($address)
        incr address 8
    }
    return [join [lreverse $result] _]
}
'''
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            payload = root / "with spaces.bin"
            raw = bytes(range(256)) * 32
            payload.write_bytes(raw)
            descriptor, output = root / "segments", root / "output"
            write_segments(descriptor, [(RAM + 2048, 0, len(raw), payload)])
            def encoded(path):
                return base64.b64encode(str(path).encode()).decode()
            tail = f'''
set descriptor [binary decode base64 {encoded(descriptor)}]
set output [binary decode base64 {encoded(output)}]
transfer_segments $descriptor
transfer_segments $descriptor $output
'''
            result = subprocess.run(["tclsh"], input=mock + script[begin:end] + tail,
                                    text=True, capture_output=True, check=True)
            self.assertEqual(result.stderr, "")
            self.assertEqual(output.read_bytes(), raw)


# --- test_fpga_replay.py ---
class FakeJtag:
    """Host-protocol oracle; this does not model RTL or establish board correctness."""
    def __init__(self, _args):
        self.memory = {}
        self.dumps = 0

    def read(self, address, words=1):
        if address == fpga_replay.CONTROL:
            return [0x5250545300010001]
        if address == fpga_replay.CONTROL + 0xB0:
            return [0x1111111111111111] * 2
        if address == fpga_replay.CONTROL + 0x70:
            return [196]
        return [self.memory.get(address + i * 8, 0) for i in range(words)]

    def write(self, address, value):
        self.memory[address] = value

    def wait(self, _offset, predicate, _timeout=60):
        status = 4 | 32
        assert predicate(status)
        return status

    def transfer(self, descriptor, dump=None, timeout=1800):
        del timeout
        size = sum(int(line.split()[2]) for line in descriptor.read_text().splitlines())
        if dump is not None:
            self.dumps += 1
            dump.write_bytes(bytes([int(self.dumps == 1)]) + bytes(size - 1))
        return size

    def hold(self):
        pass

    def close(self):
        pass


class FpgaReplayTests(unittest.TestCase):
    def test_cycle_budget_rejects_values_that_cannot_fit_hardware(self):
        for value in (0, -1, 1 << 64, True, 1.5):
            with self.assertRaises(ValueError):
                fpga_replay.cycle_budget({"cycle_limit": value}, 100)
        self.assertEqual(fpga_replay.cycle_budget({}, 100), 100)

    def test_transition_pages_preserve_dirty_data_and_sparse_zeroes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            images = {}
            for name, values in {"a": [1, 0, 0], "b": [1, 2, 3],
                                 "c": [1, 2, 0], "d": [4, 2, 0]}.items():
                directory = root / name
                directory.mkdir()
                stored = [i for i, value in enumerate(values) if value]
                (directory / "mem_pmem.bin").write_bytes(b"".join(
                    bytes([values[i]]) * PAGE for i in stored))
                (directory / "mem_pmem.bin.meta").write_text(
                    f"size={3 * PAGE}\nchunk_size={PAGE}\nchunks={len(stored)}\n" +
                    "".join(f"chunk={i * PAGE}\n" for i in stored))
                images[name] = directory
            sequence = ["b", "b", "c", "d", "a"]
            points = [{"id": str(i)} for i in range(len(sequence))]
            cases = [({}, {}, points, {str(i): images[name] for i, name in enumerate(sequence)})]
            transitions = fpga_replay.prepare_transitions(cases, 1, images["a"])
            self.assertEqual(transitions[tuple(sorted((images["b"], images["c"])))], {2})
            memory = [bytes([1]) * PAGE, bytes(PAGE), bytes(PAGE)]
            previous = images["a"]
            for ordinal, name in enumerate(sequence):
                current = images[name]
                dirty = {0} if ordinal == 1 else set()
                if dirty:
                    memory[0] = bytes([99]) * PAGE
                changed = set() if current == previous else transitions[
                    tuple(sorted((previous, current)))]
                restore = dirty | changed
                target = SparseRam(current)
                try:
                    for page in restore:
                        memory[page] = target.page(page)
                    self.assertEqual(memory, [target.page(i) for i in range(3)])
                finally:
                    target.close()
                if ordinal == 1:
                    self.assertEqual(restore, {0})
                previous = current

    def test_failure_snapshot_preserves_unsafe_drain_state(self):
        jtag = Mock()
        jtag.read.side_effect = [[0x110], [123456], [5500080], [33], [0], [999], [14]]
        snapshot = fpga_replay.failure_snapshot(jtag)
        self.assertEqual(snapshot, {"status": 0x110, "elapsed_cycles": 123456,
                                   "retired": 5500080, "boundary_rows": 33, "error_code": 0,
                                   "drain_cycles": 999, "drain_ready": 14})
        jtag.write.assert_not_called()
        jtag.hold.assert_not_called()
        jtag.read.assert_has_calls([call(fpga_replay.CONTROL + offset)
                                   for offset in (8, 0x68, 0x70, 0x78, 0x90, 0xE8, 0xF0)])

    def test_failure_snapshot_stops_after_transport_failure(self):
        jtag = Mock()
        jtag.read.side_effect = [[0x110], TimeoutError("lost transport")]
        snapshot = fpga_replay.failure_snapshot(jtag)
        self.assertEqual(snapshot, {"status": 0x110, "read_error": "lost transport"})
        self.assertEqual(jtag.read.call_count, 2)

    def test_multiple_profiles_points_repetitions_and_weighted_estimates(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            checkpoint = root / "checkpoint"
            checkpoint.mkdir()
            (checkpoint / "mem_pmem.bin").write_bytes(bytes([1]) * PAGE)
            (checkpoint / "mem_pmem.bin.meta").write_text(
                "size=0x200000\nchunk_size=0x1000\nchunks=1\nchunk=0x0\n")
            other_checkpoint = root / "other-checkpoint"
            other_checkpoint.mkdir()
            (other_checkpoint / "mem_pmem.bin").write_bytes(bytes([2]) * PAGE)
            (other_checkpoint / "mem_pmem.bin.meta").write_bytes(
                (checkpoint / "mem_pmem.bin.meta").read_bytes())
            points = [{"id": f"point-{i}", "start": i * 128, "warmup": 0,
                       "checkpoint_start": i * 128, "instructions": 128,
                       "weight": .5, "start_pc": "0x80000000"}
                      for i in range(2)]
            pcs = [0x80000000] * 256
            native = root / "native.bbv.jsonl"
            write_profile(native, pcs, 128)
            profile_sha256 = digest(native)
            plan = {"schema": "raptor-sample-plan-v1", "profile_sha256": profile_sha256,
                    "settings": {"warmup": 0}, "regions": [{"name": "roi", "start": 0,
                    "end": 256, "instructions": 256, "points": points}]}
            other_plan = dict(plan, profile_sha256="other-profile")
            for name in ("plan", "capture", "other-plan", "other-capture", "exporter"):
                (root / name).write_text(name)
            spec = root / "spec.json"
            spec.write_text(json.dumps({"schema": "raptor-fpga-evaluation-spec-v1",
                "cases": [{"id": "samples", "kind": "sample", "plan": "plan",
                           "capture": "capture", "pc_reference": native.name},
                          {"id": "other", "kind": "sample", "plan": "other-plan",
                           "capture": "other-capture", "cycle_limit": 50000000000}]}))
            build = {"sha256": "1" * 64, "configuration": {
                "sampling": True, "xlen": 64, "clock_mhz": 50}}
            state = {key: 0 for key in ("csr_mepc", "csr_mcycle", "csr_minstret",
                "clint_mtime", "clint_mtimecmp", "clint_msip", "csr_mstatus")}
            state["pc"] = 0x80000000

            def export(command, **_kwargs):
                Path(command[1].split(",")[1]).write_bytes(bytes(4096))

            timeouts = []

            def observe(_jtag, point, _domain, timeout):
                timeouts.append(timeout)
                observed = window(pcs, point["checkpoint_start"], [0, point["instructions"]])
                observed.update(schema="raptor-window-v1", warmup=0,
                                instructions=point["instructions"])
                for row in observed["boundaries"]:
                    row["cycle"] = 100 + row["instructions"] * 2
                return observed

            arguments = ["fpga_replay.py", "--spec", str(spec), "--native-build", str(root),
                         "--exporter", str(root / "exporter"), "--output", str(root / "output"),
                         "--hw-target", "test"]
            with (patch.object(sys, "argv", arguments),
                  patch.object(fpga_replay, "Jtag", FakeJtag),
                  patch.object(fpga_replay, "check_build", return_value=(build, {})),
                  patch.object(fpga_replay, "load_capture", side_effect=[
                      (plan, points, {point["id"]: checkpoint for point in points}),
                      (other_plan, points, {point["id"]: other_checkpoint for point in points})]),
                  patch.object(fpga_replay, "read_state", return_value=state),
                  patch.object(fpga_replay.subprocess, "run", side_effect=export),
                  patch.object(fpga_replay, "restore_image", return_value=(bytes(6144), SRAM)),
                  patch.object(fpga_replay, "upload_verified", return_value={
                      "bytes": PAGE, "readback_verified": True}),
                  patch.object(fpga_replay, "observations", side_effect=observe)):
                self.assertEqual(fpga_replay.main(), 0)
            result = json.loads((root / "output/results.json").read_text())
            self.assertTrue(result["complete"])
            self.assertEqual(timeouts, [300] * 6 + [1060] * 6)
            self.assertEqual(len(result["setup"]), 1)
            self.assertEqual(result["setup"][0]["shared_profiles"],
                             sorted(["other-profile", profile_sha256]))
            self.assertEqual(len(result["cases"]), 2)
            for case in result["cases"]:
                self.assertEqual(len(case["runs"]), 6)
                self.assertEqual(len(case["estimates"]), 3)
                for estimate in case["estimates"]:
                    self.assertTrue(estimate["complete"])
                    self.assertEqual(estimate["regions"][0]["profiles"][case["id"]]["cycles"], 512)
            self.assertEqual([run["restored_pages"] for run in result["cases"][0]["runs"]],
                             [0, 1, 0, 0, 0, 0])
            self.assertEqual([run["restored_pages"] for run in result["cases"][1]["runs"]],
                             [1, 0, 0, 0, 0, 0])
            self.assertTrue(all(run["native_pc_audit"]["complete"]
                                for run in result["cases"][0]["runs"]))
            self.assertEqual(digest(Path(result["cases"][0]["pc_reference"]["path"])),
                             profile_sha256)
            self.assertTrue((root / "output/progress.json").is_file())


# --- test_fpga_validation.py ---
GATES = {"cycle_error_percent": 5, "speedup_error_percent": 5,
         "warmup_change_percent": 1, "repeat_variation_percent": 1,
         "minimum_wall_speedup": 2, "ranking_tie_percent": 1}


class FpgaValidationTests(unittest.TestCase):
    def source(self, name, cycles):
        result = {"schema": "raptor-fpga-evaluation-v1", "complete": True,
                  "routed": {"timing_pass": True}, "repetitions": 3, "setup": [],
                  "build": {"sha256": name, "configuration": {
                      "memory": "ddr", "clock_mhz": 50, "xlen": 64, "ddr_part": "part"}},
                  "cases": []}
        for warmup in (None, 0, 100, 300):
            full = warmup is None
            identifier = "full" if full else f"sample-{warmup}"
            length = 1000 if full else 128
            estimate = cycles if full else cycles * 1.002
            point = {"id": identifier, "start": 0, "warmup": warmup or 0,
                     "instructions": length, "start_pc": "0x80000000"}
            case = {"id": identifier, "kind": "full" if full else "sample",
                    "profile_sha256": "trace", "profile_inputs": {"firmware": "firmware"},
                    "retirement_domain": {"mode": "all"},
                    "regions": [{"name": "roi", "start": 0, "end": 1000,
                                 "instructions": 1000}],
                    "settings": {"warmup": warmup or 0}, "runs": [], "estimates": []}
            for repeat in range(3):
                window = {"schema": "raptor-window-v1", "complete": True,
                          "warmup": point["warmup"], "instructions": length,
                          "start_pc": point["start_pc"], "boundaries": [
                              {"instructions": point["warmup"], "cycle": 100,
                               "last_pc": "0x80000004", "signature": "1"},
                              {"instructions": point["warmup"] + length,
                               "cycle": 100 + estimate * length / 1000,
                               "last_pc": "0x80000008", "signature": "2"}]}
                case["runs"].append({"id": identifier, "point": point,
                    "repetition": repeat, "window": window,
                    "measurement": matched_window(window, window, point),
                    "delta_transfer": {"readback_verified": True},
                    "sram_transfer": {"readback_verified": True},
                    "wall_seconds": 100 if full else 10,
                    "execution_wall_seconds": 90 if full else 9})
                case["estimates"].append({"complete": True, "regions": [
                    {"name": "roi", "profiles": {identifier: {"cycles": estimate}}}]})
            result["cases"].append(case)
        return result

    def study(self):
        return {"baseline": self.source("baseline", 2000), "candidate": self.source("candidate", 1000)}

    def test_accuracy_cost_convergence_and_cross_bitstream_signatures(self):
        result = evaluate(self.study(), 100, GATES)
        self.assertTrue(result["complete"])
        self.assertTrue(result["rankings"][0]["ranking_preserved"])

    def test_transfer_cost_cannot_be_hidden_by_fast_execution(self):
        sources = self.study()
        for case in sources["candidate"]["cases"][1:]:
            for run in case["runs"]:
                run["wall_seconds"] = 110
        result = evaluate(sources, 100, GATES)
        self.assertFalse(result["complete"])
        self.assertTrue(any("transfers" in error for error in result["errors"]))

    def test_convergence_requires_a_stable_longest_warmup_reference(self):
        sources = self.study()
        case = sources["candidate"]["cases"][-1]
        for run, estimate, scale in zip(case["runs"], case["estimates"], (.97, 1, 1.03)):
            window = run["window"]
            start, end = window["boundaries"]
            end["cycle"] = start["cycle"] + (end["cycle"] - start["cycle"]) * scale
            run["measurement"] = matched_window(window, window, run["point"])
            estimate["regions"][0]["profiles"][case["id"]]["cycles"] *= scale
        result = evaluate(sources, 100, GATES)
        self.assertFalse(result["complete"])
        self.assertTrue(any("unstable" in error for error in result["errors"]))
        witness = next(row for row in result["warmup_convergence"]
                       if row["model"] == "candidate")
        self.assertAlmostEqual(witness["change_percent"], 0)
        self.assertGreater(witness["repeat_variation_percent"]["largest"], 1)

    def test_failed_readback_rejects_hardware_result(self):
        sources = self.study()
        sources["candidate"]["cases"][1]["runs"][0]["delta_transfer"]["readback_verified"] = False
        with self.assertRaisesRegex(ValueError, "not verified"):
            evaluate(sources, 100, GATES)

    def test_missing_point_in_one_repeat_rejects_result(self):
        sources = self.study()
        sources["candidate"]["cases"][1]["runs"].pop()
        with self.assertRaisesRegex(ValueError, "missing points"):
            evaluate(sources, 100, GATES)

    def test_repeated_instruction_stream_divergence_is_rejected(self):
        sources = self.study()
        run = sources["candidate"]["cases"][1]["runs"][1]
        run["window"] = copy.deepcopy(run["window"])
        run["window"]["boundaries"][-1]["signature"] = "3"
        with self.assertRaisesRegex(ValueError, "diverged"):
            evaluate(sources, 100, GATES)

    def test_same_code_with_different_workload_inputs_cannot_establish_a_ranking(self):
        sources = self.study()
        for case in sources["candidate"]["cases"]:
            case["profile_inputs"] = {"firmware": "different"}
        with self.assertRaisesRegex(ValueError, "profile_inputs"):
            evaluate(sources, 100, GATES)

    def test_explicit_profile_selection_keeps_other_studies_visible(self):
        sources = self.study()
        for result in sources.values():
            other = copy.deepcopy(result["cases"])
            for case in other:
                case["profile_sha256"] = "long-trace"
                case["id"] = "long-" + case["id"]
            result["cases"].extend(other)
        with self.assertRaisesRegex(ValueError, "one full reference"):
            evaluate(sources, 100, GATES)
        selected = evaluate(sources, 100, GATES, "trace")
        self.assertTrue(selected["complete"])
        self.assertEqual(len(selected["excluded_cases"]["baseline"]), 4)
        self.assertEqual(selected["profile_sha256"], "trace")
        sources["candidate"]["complete"] = False
        with self.assertRaisesRegex(ValueError, "incomplete"):
            evaluate(sources, 100, GATES, "trace")

    def test_native_reference_rejects_identically_wrong_repeated_streams(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "profile.bbv.jsonl"
            pcs = [0x80000000 + 4 * (i % 17) for i in range(1000)]
            write_profile(path, pcs, 1000)
            sha = digest(path)
            reference = PcReference(path, sha, {"mode": "all"})
            case = self.source("baseline", 2000)["cases"][0]
            case["profile_sha256"] = sha
            case["pc_reference"] = {"path": str(path), "sha256": sha, "algorithm": ALGORITHM}
            for run in case["runs"]:
                run["point"]["checkpoint_start"] = 0
                current = window(pcs, 0, [0, 1000])
                for row, old in zip(current["boundaries"], run["window"]["boundaries"]):
                    row["cycle"] = old["cycle"]
                run["window"].update(current)
                run["native_pc_audit"] = reference.verify(run["window"], run["point"])
            checked_case(case, 3)
            for run in case["runs"]:
                run["window"]["boundaries"][-1]["signature"] = "deadbeef"
            with self.assertRaisesRegex(ValueError, "differs from native"):
                checked_case(case, 3)


if __name__ == "__main__":
    unittest.main()
