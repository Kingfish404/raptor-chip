"""Unit tests for formal driver wrappers, snapshots, witnesses, replays and model identity."""

import copy
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from alu_contract import snapshot_result
from formal_contract import copy_native_artifact
from formal_scope import canonical_rtlil
from ioq_contract import activation_witnesses, load_primary_replay
from rou_contract import audit_abstraction, select_control_state
from yosys_common import ROOT, sha

from . import WRAPPER, YOSYS


class SnapshotOutputTests(unittest.TestCase):
    def test_answer_with_or_without_standard_progress(self):
        for answer in ('sat', 'unsat'):
            for prefix in ('', '##   0:01:00  waiting for solver (1 minute)\n',
                           '##   0:05:00  waiting for solver (5 minutes)\n'
                           '##   1:00:00  waiting for solver (1 hour)\n'):
                with self.subTest(answer=answer, prefix=prefix):
                    self.assertEqual(snapshot_result(prefix + answer + '\n'), answer)

    def test_unknown_conflicting_missing_and_diagnostic_answers_rejected(self):
        for text in ('', 'unknown\n', 'sat\nunsat\n', 'unsat\nsat\n',
                     'ERROR\nunsat\n', 'unsat\nextra\n',
                     '##   0:01:00  waiting for solver (1 minute)\n'):
            with self.subTest(text=text):
                with self.assertRaises(ValueError):
                    snapshot_result(text)


class NativeArtifactTests(unittest.TestCase):
    def test_copy_rejects_corruption_before_and_during_evidence_publication(self):
        with tempfile.TemporaryDirectory(prefix='raptor-native-artifact-') as name:
            root = Path(name)
            source, output = root / 'model.il', root / 'evidence'
            source.write_text('frozen model\n')
            digest = sha(source)
            self.assertEqual(copy_native_artifact(source, output, 'bound/model.il', digest), digest)
            self.assertEqual((output / 'bound/model.il').read_bytes(), source.read_bytes())
            copy_file = shutil.copy2

            def corrupt_copy(origin, target):
                origin.write_text('changed model\n')
                return copy_file(origin, target)

            for during in (False, True):
                source.write_text('frozen model\n' if during else 'changed model\n')
                with self.subTest(during_copy=during), \
                        patch('formal_contract.shutil.copy2', side_effect=corrupt_copy), \
                        self.assertRaisesRegex(ValueError, 'Native artifact changed'):
                    copy_native_artifact(source, output, 'bound/model.il', digest)
            with self.assertRaisesRegex(ValueError, 'escapes'):
                copy_native_artifact(source, output, '../escape.il', digest)



class AbcCompatibilityTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="raptor-abc-wrapper-", dir="/tmp")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.capture = self.root / "capture.json"
        self.fake = self.root / "abc"
        self.fake.write_text("""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
result = {'args': args}
if '-f' in args:
    path = Path(args[args.index('-f') + 1])
    result.update(path=str(path), script=path.read_text())
Path(os.environ['ABC_CAPTURE']).write_text(json.dumps(result))
sys.exit(int(os.environ.get('ABC_EXIT', '0')))
""")
        self.fake.chmod(0o755)
        self.script = self.root / "commands.abc"
        self.original = 'echo + read_blif input.blif;\nread_blif input.blif;\nprint_stats;\n'
        self.script.write_text(self.original)

    def run_wrapper(self, parser=None, args=None, exit_code=0):
        env = dict(os.environ, RAPTOR_ABC_REAL=str(self.fake), ABC_CAPTURE=str(self.capture),
                   ABC_EXIT=str(exit_code), TMPDIR=str(self.root))
        env.pop("RAPTOR_ABC_BLIF_PARSER", None)
        if parser is not None:
            env["RAPTOR_ABC_BLIF_PARSER"] = parser
        return subprocess.run([str(WRAPPER), *(args or ["-s", "-f", str(self.script)])],
                              env=env, capture_output=True, text=True, timeout=10)

    def test_default_preserves_native_parser_and_arguments(self):
        result = self.run_wrapper()
        self.assertEqual(result.returncode, 0, result.stderr)
        captured = json.loads(self.capture.read_text())
        self.assertEqual(captured["args"], ["-s", "-f", str(self.script)])
        self.assertEqual(captured["script"], self.original)

    def test_legacy_rewrites_only_real_command_and_cleans_temporary_file(self):
        result = self.run_wrapper("legacy")
        self.assertEqual(result.returncode, 0, result.stderr)
        captured = json.loads(self.capture.read_text())
        self.assertEqual(captured["script"], self.original.replace(
            '\nread_blif ', '\nread_blif -n '))
        self.assertFalse(Path(captured["path"]).exists())
        self.assertEqual(self.script.read_text(), self.original)

    def test_legacy_passthrough_without_script(self):
        result = self.run_wrapper("legacy", ["-c", "version"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(self.capture.read_text())["args"], ["-c", "version"])

    def test_invalid_parser_does_not_invoke_abc(self):
        result = self.run_wrapper("invalid")
        self.assertEqual(result.returncode, 2)
        self.assertIn("must be default or legacy", result.stderr)
        self.assertFalse(self.capture.exists())

    def test_failure_status_is_preserved_and_temporary_file_removed(self):
        result = self.run_wrapper("legacy", exit_code=7)
        self.assertEqual(result.returncode, 7)
        self.assertFalse(Path(json.loads(self.capture.read_text())["path"]).exists())


def fixture():
    def register(bit, source="rtl/core/backend/rob/rapt_rou.sv:1.1-1.2"):
        return {"type": "$dff", "attributes": {"src": source},
                "parameters": {"WIDTH": "1"},
                "port_directions": {"CLK": "input", "D": "input", "Q": "output"},
                "connections": {"CLK": [10], "D": [11], "Q": [bit]}}

    before = {
        "ports": {"clock": {"direction": "input", "bits": [10]},
                  "data": {"direction": "input", "bits": [11]}},
        "netnames": {
            "clock": {"bits": [10]}, "data": {"bits": [11]},
            "dut_rou.head": {"bits": [1], "attributes": {"init": "0"}},
            "dut_rou.rvfi_mem_result[0]": {"bits": [2]},
            "expected_result[0]": {"bits": [3]}, "monitor": {"bits": [4]},
        },
        "cells": {
            "head_ff": register(1), "payload_ff": register(2),
            "reference_ff": register(3),
            "monitor_ff": register(4, "verification/formal/formal_rou.sv:1.1-1.2"),
            "property": {"type": "$assert", "parameters": {}, "attributes": {},
                         "port_directions": {"A": "input", "EN": "input"},
                         "connections": {"A": [4], "EN": ["1"]}},
        },
    }
    cut, _ = select_control_state(before)
    after = copy.deepcopy(before)
    del after["cells"]["head_ff"]
    after["cells"]["free_state"] = {
        "type": "$anyseq", "parameters": {"WIDTH": "1"}, "attributes": {},
        "port_directions": {"Y": "output"}, "connections": {"Y": [1]},
    }
    # JSON bit numbering may change without changing the graph.
    for objects in (after["netnames"].values(), after["ports"].values()):
        for obj in objects:
            obj["bits"] = [b + 100 if isinstance(b, int) else b for b in obj["bits"]]
    for cell in after["cells"].values():
        for port, bits in cell["connections"].items():
            cell["connections"][port] = [b + 100 if isinstance(b, int) else b for b in bits]
    return before, after, cut


class StateAbstractionAudit(unittest.TestCase):
    def test_only_control_ff_is_cut(self):
        before, after, cut = fixture()
        self.assertEqual([r["name"] for r in cut], ["head_ff"])
        self.assertEqual(audit_abstraction(before, after, cut)["cut_registers"], 1)

    def test_payload_alias_protects_shared_ff(self):
        before, _, _ = fixture()
        before["netnames"]["expected_address[0]"] = {"bits": [1]}
        before["netnames"]["dut_rou.other_state"] = {"bits": [12]}
        before["cells"]["other_ff"] = copy.deepcopy(before["cells"]["head_ff"])
        before["cells"]["other_ff"]["connections"]["Q"] = [12]
        cut, _ = select_control_state(before)
        self.assertEqual([r["name"] for r in cut], ["other_ff"])

    def test_changed_assertion_is_rejected(self):
        before, after, cut = fixture()
        after["cells"]["property"]["connections"]["A"] = ["1"]
        with self.assertRaises(ValueError):
            audit_abstraction(before, after, cut)

    def test_new_assumption_is_rejected(self):
        before, after, cut = fixture()
        after["cells"]["hidden_assumption"] = copy.deepcopy(after["cells"]["property"])
        after["cells"]["hidden_assumption"]["type"] = "$assume"
        with self.assertRaises(ValueError):
            audit_abstraction(before, after, cut)

    def test_wrong_cutpoint_is_rejected(self):
        before, after, cut = fixture()
        after["cells"]["free_state"]["connections"]["Y"] = [102]
        with self.assertRaises(ValueError):
            audit_abstraction(before, after, cut)

    def test_removed_monitor_is_rejected(self):
        before, after, cut = fixture()
        del after["cells"]["monitor_ff"]
        with self.assertRaises(ValueError):
            audit_abstraction(before, after, cut)

    def test_changed_initial_state_is_rejected(self):
        before, after, cut = fixture()
        after["netnames"]["dut_rou.head"]["attributes"]["init"] = "1"
        with self.assertRaises(ValueError):
            audit_abstraction(before, after, cut)

    def test_merged_nets_are_rejected(self):
        before, after, cut = fixture()
        after["netnames"]["expected_result[0]"]["bits"] = [102]
        with self.assertRaises(ValueError):
            audit_abstraction(before, after, cut)



class WitnessTests(unittest.TestCase):
    def test_relative_sby_waveform_resolves_to_the_reached_properties(self):
        with tempfile.TemporaryDirectory() as name:
            root = Path(name)
            trace = root / 'contract_cover/engine_0/trace0.vcd'
            trace.parent.mkdir(parents=True)
            trace.write_text('$timescale 1ns $end\n#0\n')
            log = ('##   0:00:00  Reached cover statement in step 2 at top: first\n'
                   '##   0:00:00  Reached cover statement in step 2 at top: second\n'
                   '##   0:00:00  Writing trace to VCD file: engine_0/trace0.vcd\n')
            self.assertEqual(activation_witnesses(log, root), {
                'top: first': 'contract_cover/engine_0/trace0.vcd',
                'top: second': 'contract_cover/engine_0/trace0.vcd'})
            for broken in (log + log, log.split('Writing trace')[0],
                           log.replace('engine_0/trace0.vcd', '../../escape.vcd')):
                with self.subTest(log=broken), self.assertRaises(ValueError):
                    activation_witnesses(broken, root)
            trace.write_text('')
            with self.assertRaisesRegex(ValueError, 'empty'):
                activation_witnesses(log, root)


class PrimaryReplayTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='raptor-negative-inputs-')
        self.addCleanup(temporary.cleanup)
        self.source = Path(temporary.name) / 'inputs.smtc'
        self.group = 'a' * 64
        ports = {
            'reset': dict(direction='input', bits=[2]),
            'ready': dict(direction='input', bits=[3]),
            'data': dict(direction='input', bits=[4, 5]),
            'result': dict(direction='output', bits=[6, 7])}
        state = dict(bits=[8], attributes=dict(init='0'))
        module = dict(ports=ports, netnames={'private_state': state})
        self.model = dict(modules={'fixture': module})
        self.specification = dict(model_sha256=self.group, inputs=str(self.source))

    def test_concrete_primary_inputs_preserve_the_entire_model(self):
        text = ('# Concrete stimulus\nstate 0\nassume [reset]\n'
                'assume (= [data] #b10)\nstate 1\nassume (not [reset])\n'
                'assume (= [ready] #b1)\n')
        self.source.write_text(text)
        original = copy.deepcopy(self.model)
        normalized, metadata = load_primary_replay(self.model, self.specification, self.group, 4)
        self.assertEqual(self.model, original)
        self.assertEqual(self.source.read_text(), text)
        self.assertIn('assume [ready]\n', normalized)
        self.assertNotIn('# Concrete', normalized)
        self.assertEqual(metadata['frames'], 2)
        self.assertEqual(metadata['primary_input_assignments'], 4)
        self.assertEqual(metadata['internal_state_constraints'], 0)
        self.assertEqual(metadata['source_sha256'], sha(self.source))

    def test_internal_state_expressions_and_invalid_frames_are_rejected(self):
        cases = ('initial\nassume [reset]\n', 'state 0\nassume [private_state]\n',
                 'state 0\nassume (= [result] #b10)\n', 'state 0\nassert [ready]\n',
                 'state 0\nassume (= [data] #b1)\n', 'state 0\nassume true\n',
                 'state 0\nassume (or [ready] [private_state])\n',
                 'state 1\nassume [reset]\n', 'state 0\nstate 0\nassume [reset]\n',
                 'state 0\nstate 1\nstate 2\nassume [reset]\n', 'state 0\n')
        for text in cases:
            self.source.write_text(text)
            with self.subTest(text=text), self.assertRaises(ValueError):
                load_primary_replay(self.model, self.specification, self.group, 2)

    def test_replay_must_bind_the_complete_current_mutant(self):
        self.source.write_text('state 0\nassume [reset]\n')
        for specification in ({}, dict(self.specification, model_sha256='b' * 64),
                              dict(self.specification, initial_state=0)):
            with self.subTest(specification=specification), self.assertRaises(ValueError):
                load_primary_replay(self.model, specification, self.group, 4)



@unittest.skipUnless(shutil.which('yosys'), 'Yosys is required')
class GraphIdentityTest(unittest.TestCase):
    def model(self, expression='a', initial=0, assumption='a', unused='a'):
        with tempfile.TemporaryDirectory(prefix='raptor-graph-test-') as directory:
            root = Path(directory)
            source = root / 'design.sv'
            source.write_text(f'''
module unused(input a, output y); assign y = {unused}; endmodule
module top(input clock, a, output reg q = {initial});
  always @(posedge clock) begin
    q <= {expression};
    assume ({assumption});
    assert (q || !a);
  end
endmodule
''')
            out = root / 'model.il'
            run = subprocess.run(['yosys', '-Q', '-T', '-m', 'slang', '-p',
                                  f'read_slang --threads 1 --top top {source}; write_rtlil {out}'],
                                 capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            return canonical_rtlil(out.read_text())

    def test_unused_module_change_does_not_change_graph(self):
        self.assertEqual(self.model(), self.model(unused='~a'))

    def test_functional_change_is_detected(self):
        self.assertNotEqual(self.model(), self.model(expression='~a'))

    def test_initial_value_change_is_detected(self):
        self.assertNotEqual(self.model(), self.model(initial=1))

    def test_assumption_change_is_detected(self):
        self.assertNotEqual(self.model(), self.model(assumption='!a'))


@unittest.skipUnless(YOSYS, 'Native Yosys with Slang is required')
class ModelClassTest(unittest.TestCase):
    def test_initialization_assumptions_assertions_and_covers_remain_distinct(self):
        with tempfile.TemporaryDirectory(prefix='raptor-model-classes-') as name:
            root = Path(name)
            cases = []
            variations = [('base', '', '', 'q == a', True),
                          ('different_location', '', '', 'q == a', True),
                          ('initialized', ' = 0', '', 'q == a', True),
                          ('assumed', '', 'always_comb assume (q == 0);', 'q == a', True),
                          ('assertion_changed', '', '', 'q == 0', True),
                          ('cover_removed', '', '', 'q == a', False)]
            for identifier, initializer, assumption, assertion, covered in variations:
                cover = "always_comb cover (q == 1);" if covered else ''
                (root / f'{identifier}.sv').write_text(f'''module fixture(
    input logic clock, input logic [3:0] a, output logic [3:0] q{initializer});
  always_ff @(posedge clock) q <= a;
  always_comb assert ({assertion});
  {assumption}
  {cover}
endmodule
''')
                cases.append(dict(id=identifier, top='fixture',
                                  read='read_slang --threads 1 --single-unit --top fixture '
                                       f'@ROOT@/{identifier}.sv'))
            manifest = root / 'commands.json'
            manifest.write_text(json.dumps(dict(cases=cases)))
            process = subprocess.run([sys.executable, str(ROOT / 'verification/scripts'
                                      / 'formal_scope.py'), 'model-classes', '--source-root', str(root),
                                      '--commands', str(manifest), '--output', str(root / 'results'),
                                      '--jobs', '2'], capture_output=True, text=True, timeout=60)
            self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
            result = json.loads((root / 'results/results.json').read_text())
            self.assertTrue(result['complete_model_inventory'])
            self.assertFalse(result['whole_rtl_signoff'])
            self.assertEqual(len(result['groups']), 5)
            rows = {r['id']: r['canonical_sha256'] for r in result['cases']}
            self.assertEqual(rows['base'], rows['different_location'])
            self.assertEqual(len(set(rows.values())), 5)
