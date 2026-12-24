"""Native Yosys/Slang/SBY/SMTBMC formal driver proof tests."""

import copy
import gzip
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from formal_contract import native_contract, qualify_native_contract
from formal_scope import apply_contract_review, audit_receipt, binding_key, inventory
from ioq_contract import (
    PREFIX,
    TOP,
    activate as activate_ioq,
    audit_extension,
    audit_frontend,
    augment,
    canonical_model,
    compile_case,
    prove as prove_ioq,
    read_command as ioq_read_command,
    reuse_proof,
)
from prf_formal import (
    FORMAL,
    audit_frontend as audit_prf_frontend,
    audit_model,
    byte_lemma,
    history_harness,
    partition_history,
    run_composed,
)
from unit_contracts import load_sram_generator, sram_case, sram_frontend
from yosys_common import ROOT, run_bounded, run_sby, sha

from . import SCRIPTS, SMTBMC, TOOLS, YOSYS


@unittest.skipUnless(YOSYS, 'Native Yosys is required')
class NativeSvaTests(unittest.TestCase):
    def test_sampled_data_and_wide_implication_preserve_assertions_and_covers(self):
        source = '''`include "rapt_sva.svh"
module sva_native(input logic clock, reset, flush, input logic [2:0] value);
  logic first = 1'b1;
  logic [2:0] saved;
  always_ff @(posedge clock) begin
    first <= 1'b0;
    if (first) assume (reset);
    if (reset || flush) saved <= 0;
    else saved <= value;
  end
  `RAPT_SVA_IMPLY(clock, reset, WIDE_TRUTH, 3'b100, 1'b1)
  `RAPT_SVA_IMPLY(clock, reset, PAST_TRUTH, $past(value), $past(value) != 0)
  `RAPT_SVA_NEXT(clock, reset || flush, NEXT_DATA, 1'b1, saved == $past(value))
  `RAPT_COVER(clock, reset, NONEMPTY, saved == 3'b100 && value == 0)
endmodule
'''
        variants = (
            ('positive', source, None),
            ('wide-false', source.replace("3'b100, 1'b1", "3'b100, 1'b0"), 'WIDE_TRUTH_a'),
            ('wrong-data', source.replace('saved <= value;', 'saved <= ~value;'), 'NEXT_DATA_a'),
            ('procedural-false', source.replace('if (reset || flush) saved <= 0;',
                'if (!reset && value == 4) begin `RAPT_SVA_FAIL(PROCEDURAL) end\n'
                '    if (reset || flush) saved <= 0;'), 'PROCEDURAL_a'),
        )
        with tempfile.TemporaryDirectory(prefix='raptor-native-sva-') as name:
            for label, text, failed_property in variants:
                with self.subTest(label=label):
                    directory = Path(name) / label
                    directory.mkdir()
                    rtl = directory / 'fixture.sv'
                    rtl.write_text(text)
                    config = ('[tasks]\nprove\n' + ('' if failed_property else 'cover\n')
                              + '[options]\nprove: mode '
                              + ('bmc\n' if failed_property else 'prove\n')
                              + 'prove: depth 6\n')
                    if not failed_property:
                        config += 'cover: mode cover\ncover: depth 6\n'
                    config += ('timeout 40\n[engines]\nsmtbmc bitwuzla\n[script]\nplugin -i slang\n'
                               'read_slang --single-unit -USYNTHESIS -DRAPT_ASSERT_EN '
                               f'-DRAPT_FORMAL_NATIVE -I{ROOT}/rtl/include '
                               f'--top sva_native {rtl}\n'
                               'prep -top sva_native -flatten\nasync2sync\nchformal -lower\n'
                               'check -assert\n')
                    (directory / 'contract.sby').write_text(config)
                    row, traces = run_sby(directory, 40, negative=bool(failed_property), yosys=YOSYS)
                    self.assertTrue(row['passed'], (directory / 'run.log').read_text())
                    self.assertTrue(traces)
                    if failed_property:
                        self.assertIn(failed_property, (directory / 'run.log').read_text())


@unittest.skipUnless(YOSYS and (ROOT / 'third_party/oss-cad-suite/bin/sby').is_file(),
                     'Native Yosys with Slang and SBY are required')
class NativeSmtbmcReceiptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(prefix='raptor-sram-signoff-')
        cls.addClassCleanup(temporary.cleanup)
        output = Path(temporary.name)
        generator = load_sram_generator()
        case = (2, 32, 8, 1, 0)
        proof = sram_case(case, output, 60, generator)
        cls.directory = output / proof['case']
        bound = cls.directory / 'bindings/fixture'
        binding = sram_frontend(case, bound, 60, generator,
                                 profile='default/rv64/dff', synthesis=True)
        assert binding['canonical_sha256'] == proof['native_binding']['canonical_sha256']
        artifacts = dict(proof['artifacts'])
        artifacts.update({str(p.relative_to(cls.directory)): sha(p)
                          for p in bound.iterdir() if p.is_file()})
        cls.scope = inventory(ROOT)
        unit_id = 'rtl/sram/rapt_sram_1rw.sv:rapt_sram_1rw'
        unit = next(row for row in cls.scope['units'] if row['id'] == unit_id)
        key = binding_key(binding['parameters'])
        unit['reviewed_bindings'] = {binding['profile']: {key: binding['parameters']}}
        harness = 'verification/formal/formal_sram_word.sv'
        inputs = dict(cls.scope['sources'])
        inputs[harness] = sha(ROOT / harness)
        cls.receipt = dict(status='PASS', unit=unit_id, obligation='read-write',
            profile=binding['profile'], method='smtbmc-induction', parameters=binding['parameters'],
            inputs=inputs, harness=harness, assumptions=['Only the observer address is stable'],
            log='run.log', artifacts=artifacts,
            property_activation=[dict(property=name, log='contract_cover/engine_0/logfile.txt',
                                      witness=witness)
                                 for name, witness in proof['activation'].items()],
            model_binding=dict(top='formal_sram_word',
                canonical_sha256=binding['canonical_sha256'], proved_model='frontend.il',
                bound_model='bindings/fixture/frontend.il', read_script='bindings/fixture/read.ys',
                proof_script='contract.sby', proof_root=str(cls.directory),
                depth=6, timeout=60, solver='yices'))

    def audit(self, receipt):
        return audit_receipt(receipt, self.scope, ROOT, self.directory)

    def test_actual_unbounded_memory_receipt_binds_rv64_and_synthesis_context(self):
        expected = (self.receipt['unit'], 'read-write', 'default/rv64/dff',
                    binding_key(self.receipt['parameters']))
        self.assertEqual(self.audit(self.receipt), expected)

    def test_incorrect_unwritten_read_is_detected_without_initializing_dut_memory(self):
        output = self.directory.parent / 'initial-read-control'
        row = sram_case((8, 32, 8, 1, 0), output, 60, load_sram_generator(), mutant='initial-read')
        self.assertEqual(row['proof'], 'FAIL')
        log = (output / 'negative-initial-read/run.log').read_text()
        self.assertIn('Assert failed', log)
        self.assertIn('tracked_read', log)

    def test_bounded_cut_incomplete_and_misattributed_evidence_cannot_qualify(self):
        scenarios = ('bounded', 'bmc-mode', 'prep-cut', 'missing-induction',
                     'missing-predicate', 'missing-activation', 'wrong-waveform', 'conflicting-status')
        for case in scenarios:
            receipt = copy.deepcopy(self.receipt)
            changed, original = None, None
            if case == 'bounded':
                receipt['method'] = 'combinational'
            elif case == 'missing-induction':
                del receipt['artifacts']['contract_prove/engine_0/logfile_induction.txt']
            elif case == 'missing-activation':
                receipt['property_activation'].pop()
            elif case == 'wrong-waveform':
                row = receipt['property_activation'][0]
                row['witness'] = next(item['witness'] for item in receipt['property_activation']
                                      if item['witness'] != row['witness'])
            else:
                name = {'bmc-mode': 'contract.sby',
                        'prep-cut': 'contract_prove/model/design_prep.ys',
                        'missing-predicate': 'contract_prove/model/design_smt2.smt2',
                        'conflicting-status': 'contract_prove/engine_0/logfile_basecase.txt'}[case]
                changed = self.directory / name
                original = changed.read_bytes()
                text = original.decode()
                if case == 'bmc-mode':
                    text = text.replace('prove: mode prove', 'prove: mode bmc')
                elif case == 'prep-cut':
                    text = text.replace(
                        'opt_clean\n',
                        'chformal ' + '-assert -remove\nopt_clean\n',
                        1,
                    )
                elif case == 'missing-predicate':
                    text = text.replace(' held_output\n', ' foreign_predicate\n', 1)
                else:
                    text += '\n## 0:00:00 Status: failed\n'
                self.assertNotEqual(text.encode(), original)
                changed.write_text(text)
                receipt['artifacts'][name] = sha(changed)
            try:
                with self.subTest(case=case), self.assertRaises(ValueError):
                    self.audit(receipt)
            finally:
                if changed:
                    changed.write_bytes(original)


@unittest.skipUnless(YOSYS and (ROOT / 'third_party/oss-cad-suite/bin/sby').is_file(),
                     'Native Yosys with Slang and SBY are required')
class NativeCompletionGuardTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temporary = tempfile.TemporaryDirectory(prefix='raptor-completion-signoff-')
        cls.addClassCleanup(temporary.cleanup)
        cls.output = Path(temporary.name)
        contract = native_contract('completion-guard')
        contract['variants'] = contract['variants'][:2]
        args = SimpleNamespace(contract='completion-guard', source_root=ROOT, output=cls.output,
                               presets=['formal'], jobs=4, timeout=60, reuse_evidence=None)
        with patch('formal_contract.native_contract', return_value=contract), patch.dict(
                os.environ, RAPTOR_YOSYS_REAL=YOSYS):
            qualify_native_contract(args)
        cls.result = json.loads((cls.output / 'results.json').read_text())
        cls.scope = inventory(ROOT)
        review = json.loads((cls.output / 'contract-review.json').read_text())
        apply_contract_review(cls.scope, review)

    def test_unrestricted_owner_table_and_both_payload_policies_publish_bound_receipts(self):
        self.assertTrue(self.result['complete'])
        self.assertEqual(len(self.result['proofs']), 2)
        self.assertEqual({row['name'] for row in self.result['negative_controls']},
                         {'generation', 'executing', 'payload', 'live', 'valid'})
        self.assertTrue(all(row['detected'] for row in self.result['negative_controls']))
        paths = json.loads((self.output / 'receipts.json').read_text())
        self.assertEqual(len(paths), 96)
        obligations, policies = set(), set()
        for name in paths:
            path = self.output / name
            receipt = json.loads(path.read_text())
            actual = audit_receipt(receipt, self.scope, ROOT, path.parent)
            obligations.add(actual[1])
            policies.add(receipt['parameters']['EnforcePayload'])
            self.assertNotIn('XLEN', receipt['parameters'])
        self.assertEqual(len(obligations), 6)
        self.assertEqual(policies, {0, 1})

    def test_a_payload_policy_cannot_be_relabeled_as_the_other_policy(self):
        name = json.loads((self.output / 'receipts.json').read_text())[0]
        path = self.output / name
        receipt = json.loads(path.read_text())
        receipt['parameters']['EnforcePayload'] ^= 1
        with self.assertRaises(ValueError):
            audit_receipt(receipt, self.scope, ROOT, path.parent)



@unittest.skipUnless(YOSYS, 'Native Yosys with Slang is required')
class NativeModelTests(unittest.TestCase):
    def test_operand_binding_checks_the_actual_native_branch_and_port_count(self):
        rtl = [ROOT / 'rtl/rapt_pkg.sv']
        rtl += sorted(p for p in (ROOT / 'rtl').rglob('*.sv') if p not in rtl)
        with tempfile.TemporaryDirectory(prefix='raptor-ioq-binding-') as name:
            for xlen in (32, 64):
                case = dict(id='late', preset='formal', xlen=xlen, memory='dff',
                            response_stage=0, lutram=0, synthesis=True, metadata='functional',
                            late_operands=True, operand_read_ports=2)
                directory = Path(name) / str(xlen)
                result = compile_case(directory / 'correct', case, rtl, 60, YOSYS)
                self.assertTrue(result['frontend']['geometry']['late_operands'])
                self.assertEqual(result['frontend']['geometry']['operand_read_ports'], 2)
                command = ioq_read_command(case, rtl).replace('-DRAPT_FORMAL_IOQ_LATE ',
                                                             '-URAPT_FORMAL_IOQ_LATE ')
                with patch('ioq_contract.read_command', return_value=command):
                    with self.assertRaisesRegex(ValueError, 'differs from selected parameters'):
                        compile_case(directory / 'wrong-branch', case, rtl, 60, YOSYS)

    def test_only_locations_can_change_without_changing_full_model_identity(self):
        variants = [('base', '', '', 'q == a', True, True),
                    ('relocated', '', '', 'q == a', True, True),
                    ('initialized', ' = 0', '', 'q == a', True, True),
                    ('assumed', '', 'always_comb assume (a != 0);', 'q == a', True, True),
                    ('assertion', '', '', 'q == 0', True, True),
                    ('cover', '', '', 'q == a', False, True),
                    ('trigger', '', '', 'q == a', True, False)]
        models = {}
        with tempfile.TemporaryDirectory(prefix='raptor-ioq-json-') as name:
            root = Path(name)
            for identifier, initializer, assumption, assertion, covered, clocked in variants:
                event = 'always_ff @(posedge clock)' if clocked else 'always_comb'
                cover = 'always_comb witness: cover (q != 0);' if covered else ''
                source = root / (identifier + '.sv')
                source.write_text(f'''module fixture(input logic clock, input logic [3:0] a,
    output logic [3:0] q{initializer});
  always_ff @(posedge clock) q <= a;
  {event} contract_check: assert ({assertion});
  {assumption}
  {cover}
endmodule
''')
                output = root / (identifier + '.json')
                read = (f'read_slang --threads 1 --single-unit --top fixture {source}; '
                        f'write_json {output}')
                child = subprocess.run([YOSYS, '-Q', '-T', '-m', 'slang', '-p', read],
                                       capture_output=True, text=True, timeout=30)
                self.assertEqual(child.returncode, 0, child.stdout + child.stderr)
                models[identifier] = canonical_model(json.loads(output.read_text()))
            self.assertEqual(models['base'], models['relocated'])
            self.assertEqual(len(set(models.values())), 6)

    def test_instruction_context_changes_the_actual_native_dispatch_port(self):
        rtl = [ROOT / 'rtl/rapt_pkg.sv']
        rtl += sorted(p for p in (ROOT / 'rtl').rglob('*.sv') if p not in rtl)
        widths = {}
        with tempfile.TemporaryDirectory(prefix='raptor-ioq-metadata-') as name:
            root = Path(name)
            for metadata in ('functional', 'instruction', 'rvfi'):
                case = dict(id=metadata, preset='formal', xlen=32, memory='dff',
                            response_stage=0, lutram=0, synthesis=True, metadata=metadata)
                directory = root / metadata
                result = compile_case(directory, case, rtl, 60, YOSYS)
                self.assertTrue(result['complete'])
                module = json.loads(gzip.decompress(
                    (directory / 'frontend.json.gz').read_bytes()))['modules']['formal_ioq_owner']
                widths[metadata] = len(module['ports']['dispatch']['bits'])
                lanes = result['frontend']['geometry']['dispatch_width']
            self.assertEqual(widths['instruction'] - widths['functional'], 32 * lanes)
            self.assertEqual(widths['rvfi'] - widths['functional'], 64 * lanes)


@unittest.skipUnless(YOSYS, 'Native Yosys with Slang is required')
class ActivationExtensionTests(unittest.TestCase):
    @unittest.skipUnless((ROOT / 'third_party/oss-cad-suite/bin/sby').is_file(), 'SBY is required')
    def test_native_proof_reuse_rejects_changed_initial_state_or_cached_artifacts(self):
        with tempfile.TemporaryDirectory(prefix='raptor-ioq-reuse-') as name:
            root = Path(name)
            rtl = [ROOT / 'rtl/rapt_pkg.sv']
            rtl += sorted(path for path in (ROOT / 'rtl').rglob('*.sv') if path not in rtl)
            case = dict(id='native', preset='formal', xlen=32, memory='dff',
                        response_stage=0, lutram=0, synthesis=True, metadata='functional')
            model_dir, proof = root / 'model', root / 'proof'
            row = compile_case(model_dir, case, rtl, 60, YOSYS)
            self.assertTrue(row['complete'])
            report = prove_ioq(proof, row, model_dir, 180, 4, 96, YOSYS)
            self.assertTrue(report['certified'], report['statuses'])
            report_hash = sha(proof / 'results.json')
            copied = reuse_proof(root / 'reuse', row, model_dir, proof, report_hash)
            self.assertTrue(copied['certified'])
            self.assertEqual(copied['reused_evidence']['canonical_sha256'], row['canonical_sha256'])
            activation = activate_ioq(root / 'activation', proof / 'frontend.json',
                                      row['canonical_sha256'], 180, 96, YOSYS)
            self.assertTrue(activation['complete_guard_activation'], activation['status'])
            report_path = proof / 'results.json'
            saved_report = report_path.read_bytes()
            incomplete = json.loads(saved_report)
            del incomplete['artifacts']['contract_prove/status']
            report_path.write_text(json.dumps(incomplete))
            with self.assertRaisesRegex(ValueError, 'artifact inventory is incomplete'):
                reuse_proof(root / 'missing-status', row, model_dir, proof, sha(report_path))
            report_path.write_bytes(saved_report)
            archive = model_dir / 'frontend.json.gz'
            saved = archive.read_bytes()
            changed = json.loads(gzip.decompress(saved))
            changed['modules'][TOP]['netnames']['past_valid']['attributes']['init'] = '1'
            encoded = json.dumps(changed).encode()
            archive.write_bytes(gzip.compress(encoded))
            altered = dict(row, original_sha256=hashlib.sha256(encoded).hexdigest())
            with self.assertRaisesRegex(ValueError, 'state, init or predicates differ'):
                reuse_proof(root / 'wrong-init', altered, model_dir, proof, report_hash)
            archive.write_bytes(saved)
            artifact = proof / 'contract.sby'
            artifact.write_text(artifact.read_text() + '\n# changed\n')
            with self.assertRaisesRegex(ValueError, 'proof artifact changed'):
                reuse_proof(root / 'wrong-proof', row, model_dir, proof, report_hash)

    def test_speculative_handoff_keeps_combinational_sampling(self):
        rtl = [ROOT / 'rtl/rapt_pkg.sv']
        rtl += sorted(p for p in (ROOT / 'rtl').rglob('*.sv') if p not in rtl)
        with tempfile.TemporaryDirectory(prefix='raptor-ioq-handoff-') as name:
            case = dict(id='handoff', preset='default', xlen=32, memory='dff',
                        response_stage=0, lutram=0, synthesis=True, metadata='functional',
                        late_operands=True, operand_read_ports=1)
            directory = Path(name) / 'model'
            row = compile_case(directory, case, rtl, 60, YOSYS)
            self.assertTrue(row['complete'])
            model = json.loads(gzip.decompress((directory / 'frontend.json.gz').read_bytes()))
            augment(model, row['canonical_sha256'])
            cells = model['modules'][TOP]['cells']
            for signal in ('no_sq_intercept', 'no_store_pop'):
                observer = cells[PREFIX + 'g_spec_handoff.' + signal]
                self.assertEqual(observer['connections']['TRG'], [])
                self.assertEqual(int(observer['parameters']['TRG_ENABLE'], 2), 0)
            observer['parameters']['TRG_ENABLE'] = format(1, '032b')
            with self.assertRaisesRegex(ValueError, 'sampling'):
                audit_extension(model, row['canonical_sha256'])

    def test_native_extension_preserves_state_and_rejects_changed_guards_or_assumptions(self):
        with tempfile.TemporaryDirectory(prefix='raptor-ioq-activation-') as name:
            root = Path(name)
            rtl = [ROOT / 'rtl/rapt_pkg.sv']
            rtl += sorted(p for p in (ROOT / 'rtl').rglob('*.sv') if p not in rtl)
            case = dict(id='native', preset='formal', xlen=32, memory='dff',
                        response_stage=0, lutram=0, synthesis=True, metadata='functional')
            directory = root / 'model'
            row = compile_case(directory, case, rtl, 60, YOSYS)
            self.assertTrue(row['complete'])
            model = json.loads(gzip.decompress((directory / 'frontend.json.gz').read_bytes()))
            expected_hash = hashlib.sha256(canonical_model(model).encode()).hexdigest()
            before = audit_frontend(model)
            selected = augment(model, expected_hash)
            after = audit_frontend(model)
            self.assertEqual(after['assertions'], before['assertions'])
            self.assertEqual(after['assumptions'], before['assumptions'])
            self.assertEqual(len(selected), before['assertions'])
            self.assertEqual(after['covers'], before['covers'] + before['assertions'])
            self.assertIn(TOP + ': ' + PREFIX + 'disabled_b_request', selected)
            self.assertNotIn(TOP + ': ' + PREFIX + 'request_b_live', selected)
            audit_extension(model, expected_hash)
            observer_name = next(n for n in model['modules'][TOP]['cells'] if n.startswith(PREFIX))
            mutations = ('assumption', 'constant_guard', 'changed_clock', 'changed_state',
                         'missing_observer')
            for mutation in mutations:
                changed = copy.deepcopy(model)
                module = changed['modules'][TOP]
                observer = module['cells'][observer_name]
                if mutation == 'assumption':
                    observer['parameters']['FLAVOR'] = 'assume'
                elif mutation == 'constant_guard':
                    observer['connections']['A'] = ['1']
                elif mutation == 'changed_clock':
                    observer['parameters']['TRG_ENABLE'] = format(0, '032b')
                elif mutation == 'changed_state':
                    module['netnames']['past_valid']['attributes']['init'] = '1'
                else:
                    del module['cells'][observer_name]
                with self.subTest(mutation=mutation), self.assertRaises(ValueError):
                    audit_extension(changed, expected_hash)



@unittest.skipUnless(YOSYS, 'Native Yosys with Slang is required')
class StoreCompositionTests(unittest.TestCase):
    def test_full_native_composition_preserves_properties_and_audit_is_read_only(self):
        script = '''
import copy, gzip, hashlib, json, os
from pathlib import Path
import ioq_contract as runner
rtl = [runner.ROOT / 'rtl/rapt_pkg.sv']
rtl += sorted(p for p in (runner.ROOT / 'rtl').rglob('*.sv') if p not in rtl)
case = dict(id='native', preset='formal', xlen=64, memory='dff', response_stage=0,
            lutram=0, synthesis=True, metadata='functional',
            contract='store' if os.environ['STORE_MODEL'] == '1' else 'owner')
directory = Path(os.environ['MODEL_OUT'])
row = runner.compile_case(directory, case, rtl, 60, os.environ['NATIVE_YOSYS'])
assert row['complete'], row
model = json.loads(gzip.decompress((directory/'frontend.json.gz').read_bytes()))
before = runner.canonical_model(model)
runner.audit_frontend(model)
assert before == runner.canonical_model(model)
extended = copy.deepcopy(model)
selected = runner.augment(extended, hashlib.sha256(before.encode()).hexdigest())
assert len(selected) == row['frontend']['assertions']
assert before == runner.canonical_model(model)
if os.environ['STORE_MODEL'] == '1':
    altered = copy.deepcopy(model)
    altered['modules']['formal_ioq_store']['netnames']['clock']['attributes']['init'] = '1'
    try:
        runner.audit_frontend(altered)
    except ValueError:
        pass
    else:
        raise AssertionError('Unexpected initial-state restriction was accepted')
print(json.dumps(row['frontend']))
'''
        results = []
        with tempfile.TemporaryDirectory(prefix='raptor-store-native-') as temp:
            for store in ('0', '1'):
                env = dict(os.environ, PYTHONPATH=str(SCRIPTS), STORE_MODEL=store,
                           MODEL_OUT=str(Path(temp) / store), NATIVE_YOSYS=YOSYS)
                child = subprocess.run([sys.executable, '-c', script], env=env,
                                       capture_output=True, text=True, timeout=90)
                self.assertEqual(child.returncode, 0, child.stdout + child.stderr)
                results.append(json.loads(child.stdout))
        base, store = results
        self.assertEqual(base['geometry'], store['geometry'])
        self.assertEqual(store['assumptions'], 1)
        self.assertGreater(store['assertions'], base['assertions'])
        self.assertGreater(store['covers'], base['covers'])



@unittest.skipUnless(YOSYS and SMTBMC.exists(), 'Formal tools are required')
class AllStateCertificateTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='raptor-view-audit-')
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)

    def compile(self, *, initialized=False, assumed=False, clocked=False):
        initial = ' = 0' if initialized else ''
        declaration = f'output logic [3:0] q{initial}'
        assertion = 'q == 0' if initialized or assumed else 'q == q'
        sampling = 'always_ff @(posedge clock)' if clocked else 'always_comb'
        assumption = 'always_comb assume (q == 0);' if assumed else ''
        source = self.directory / 'fixture.sv'
        source.write_text(f'''module fixture(input logic clock, input logic [3:0] a,
    {declaration});
  always_ff @(posedge clock) q <= a;
  {sampling} assert ({assertion});
  {assumption}
  always_comb cover (1'b1);
endmodule
''')
        raw = self.directory / 'frontend.il'
        model = self.directory / 'model.smt2'
        command = (f'read_slang --threads 1 --top fixture {source}; write_rtlil {raw}; '
                   'async2sync; chformal -lower; prep -top fixture; dffunmap; '
                   f'write_smt2 -wires {model}')
        process = subprocess.run([YOSYS, '-Q', '-T', '-m', 'slang', '-p', command],
                                 capture_output=True, text=True, timeout=30)
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)
        return raw.read_text(), model

    def bmc(self, model, depth):
        return subprocess.run([str(SMTBMC), '-s', 'bitwuzla', '-t', str(depth), str(model)],
                              capture_output=True, text=True, timeout=30)

    def test_uninitialized_state_identity_is_unrestricted(self):
        raw, model = self.compile()
        self.assertEqual(audit_prf_frontend(raw, 1)['assertions_before_optimization'], 1)
        self.assertEqual(audit_model(model.read_text(), 'fixture'),
                         {'i': 'true', 'h': 'true', 'u': 'true'})
        self.assertEqual(self.bmc(model, 1).returncode, 0)

    def test_direct_query_does_not_apply_initialization(self):
        for initialized, expected in ((False, 'unsat'), (True, 'sat')):
            with self.subTest(initialized=initialized):
                _, model = self.compile(initialized=initialized)
                query = self.directory / 'direct.smt2'
                query.write_text(model.read_text() + '\n'
                                 '(declare-fun arbitrary_snapshot () |fixture_s|)\n'
                                 '(assert (not (|fixture_a| arbitrary_snapshot)))\n'
                                 '(check-sat)\n')
                helper = (SCRIPTS / 'prf_formal.py')
                env = dict(os.environ, PATH=str(SMTBMC.parent) + ':' + os.environ['PATH'])
                result = run_bounded([sys.executable, str(helper), 'views', '--snapshot-query',
                                      str(query), str(self.directory / 'expanded.smt2')],
                                     capture_output=True, text=True, env=env, timeout=30)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stdout.strip(), expected)

    def test_initialization_can_hide_a_later_failure(self):
        raw, model = self.compile(initialized=True)
        self.assertEqual(self.bmc(model, 1).returncode, 0)
        later = self.bmc(model, 2)
        self.assertNotEqual(later.returncode, 0)
        self.assertIn('assert failed', later.stdout.lower())
        with self.assertRaisesRegex(ValueError, 'initialization'):
            audit_prf_frontend(raw, 1)
        with self.assertRaisesRegex(ValueError, 'state or inputs: i'):
            audit_model(model.read_text(), 'fixture')

    def test_assumptions_can_hide_bad_current_states(self):
        raw, model = self.compile(assumed=True)
        self.assertEqual(self.bmc(model, 1).returncode, 0)
        with self.assertRaisesRegex(ValueError, 'Environmental'):
            audit_prf_frontend(raw, 1)
        with self.assertRaisesRegex(ValueError, 'state or inputs: u'):
            audit_model(model.read_text(), 'fixture')

    def test_clocked_sampling_is_not_a_combinational_certificate(self):
        raw, _ = self.compile(clocked=True)
        with self.assertRaisesRegex(ValueError, 'Clocked'):
            audit_prf_frontend(raw, 1)

    def test_partition_preserves_other_obligations_and_all_guards(self):
        source = (ROOT / 'verification/formal/formal_prf.sv').read_text()
        partition = history_harness(source)
        self.assertIn('observed_valid : assert', partition)
        self.assertIn('stored_byte : assert', partition)
        self.assertIn('if (rat[r] == watched_address) cover', partition)
        self.assertIn('else if (known && commits.slot[c].prd == watched_address)', partition)
        with self.assertRaisesRegex(ValueError, 'obligations changed'):
            history_harness(source.replace('assert (rvfi_value[c] == 0);', 'assert (1);'))



@unittest.skipUnless(YOSYS and (TOOLS / 'yosys-smtbmc').exists(), 'Formal tools are required')
class BytePartitionTest(unittest.TestCase):
    def test_recovery_entrypoint_preserves_native_frontend_selection(self):
        with tempfile.TemporaryDirectory(prefix='raptor-byte-recovery-') as name:
            directory = Path(name)
            reference = directory / 'reference'
            original = run_composed(reference, preset='formal', xlen=32, lutram=0,
                                     shape=(4, 8, 2, 2, 3, 3), synthesis=True, rvfi=False,
                                     timeout=60, history_proof=False)
            self.assertFalse(original['certified'])
            self.assertEqual(original['history']['statuses'], {'prove': 'NOT_RUN', 'cover': 'PASS'})
            env = dict(os.environ)
            env.pop('RAPTOR_YOSYS_REAL', None)
            result = run_bounded([sys.executable, str(SCRIPTS / 'prf_formal.py'),
                                  'byte-partition', '--reference', str(reference),
                                  '--output', str(directory / 'recovery'), '--jobs', '2',
                                  '--timeout', '60', '--engine', 'abc-pdr'],
                                 capture_output=True, text=True,
                                 env=env, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            report = json.loads((directory / 'recovery/results.json').read_text())
            self.assertTrue(report['certified'])
            self.assertEqual({r['lane'] for r in report['partitions']}, set(range(4)))
            self.assertTrue(all(r['engine'] == 'abc pdr' for r in report['partitions']))
            config = reference / 'history.sby'
            config.write_text(config.read_text().replace('prove: mode prove', 'prove: mode bmc'))
            original['artifacts']['history.sby'] = hashlib.sha256(
                config.read_bytes()).hexdigest()
            (reference / 'results.json').write_text(json.dumps(original))
            rejected = run_bounded([sys.executable, str(SCRIPTS / 'prf_formal.py'),
                                    'byte-partition', '--reference', str(reference),
                                    '--output', str(directory / 'bounded'), '--timeout', '60'],
                                   capture_output=True, text=True, env=env, timeout=30)
            self.assertNotEqual(rejected.returncode, 0)
            self.assertIn('unbounded history proof mode', rejected.stderr)

    def test_reconstruction_rejects_every_missing_byte(self):
        with tempfile.TemporaryDirectory(prefix='raptor-byte-theorem-') as name:
            for xlen in (32, 64):
                result = byte_lemma(Path(name) / str(xlen), xlen)
                self.assertTrue(result['complete'])
                self.assertEqual(len(result['cases']), 2 * (1 + xlen // 8))

    def test_high_byte_storage_defect_is_not_hidden_by_low_byte_success(self):
        with tempfile.TemporaryDirectory(prefix='raptor-byte-mutant-') as name:
            directory = Path(name)
            dut = directory / 'mutant.sv'
            original = (ROOT / 'rtl/core/backend/regfile/rapt_prf.sv').read_text()
            anchor = 'prf_arr[i] <= wr_mux_data[i];'
            self.assertEqual(original.count(anchor), 1)
            dut.write_text(original.replace(anchor,
                           "prf_arr[i] <= wr_mux_data[i] ^ (XLEN'(1) << (XLEN-1));"))
            history = history_harness((FORMAL / 'formal_prf.sv').read_text())
            env = dict(os.environ, PATH=str(TOOLS) + ':' + os.environ['PATH'])
            for lane, expected in ((0, 'PASS'), (3, 'FAIL')):
                with self.subTest(lane=lane):
                    harness = directory / f'byte-{lane}.sv'
                    harness.write_text(partition_history(history, lane, 32))
                    model = directory / f'byte-{lane}.smt2'
                    # A small real PRF distinguishes a valid low-byte theorem from
                    # the reached high-byte storage fault without a large port matrix.
                    read = ('read_slang --threads 1 --single-unit --top formal_prf_contract -DRAPT_FORMAL_PRF_CONTRACT '
                            '-GArchRegs=2 -GEntries=4 -GReadPorts=1 -GRetirePorts=1 '
                            '-GPorts=1 -GExtraPorts=0 '
                            '-DRAPT_FPGA_LUTRAM=0 -DSYNTHESIS '
                            f'-I{ROOT}/rtl/configs/formal -I{ROOT}/rtl/include '
                            f'-I{ROOT}/rtl/include/npc -I{ROOT}/rtl/include/dpic_mock '
                            f'{ROOT}/rtl/rapt_pkg.sv {dut} {harness}; '
                            'async2sync; chformal -lower; '
                            'prep -top formal_prf_contract -flatten; '
                            f'dffunmap; write_smt2 -wires {model}')
                    prepared = run_bounded([YOSYS, '-Q', '-T', '-m', 'slang', '-p', read],
                                           capture_output=True, text=True, env=env, timeout=30)
                    self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
                    log = directory / f'byte-{lane}.log'
                    with log.open('w') as stream:
                        checked = run_bounded([str(TOOLS / 'yosys-smtbmc'), '-s', 'bitwuzla',
                                               '--noprogress', '-t', '6', '--dump-vcd',
                                               str(directory / f'byte-{lane}.vcd'), str(model)],
                                              env=env, stdout=stream, stderr=subprocess.STDOUT,
                                              timeout=30)
                    output = log.read_text()
                    self.assertNotEqual(checked.returncode, 124, output)
                    self.assertIn('Status: ' + ('PASSED' if expected == 'PASS' else 'FAILED'), output)
                    if expected == 'FAIL':
                        self.assertIn('Assert failed', output)
                        self.assertGreater((directory / f'byte-{lane}.vcd').stat().st_size, 0)
