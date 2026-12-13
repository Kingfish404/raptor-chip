"""Qualification evidence, epoch checks, review audits and receipt tests."""

import copy
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from formal_contract import run_contract
from formal_scope import (
    apply_contract_review,
    audit_file,
    audit_receipt,
    binding_key,
    canonical_rtlil,
    inventory,
    native_sat_command,
    preset_xlens,
    required_contracts,
    scope_main,
)
from yosys_common import ROOT, sha

from . import SCRIPTS


class QualificationFixture:
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        files = {
            "rtl/configs/default/rapt_config.svh": "`define WIDTH 8\n",
            "rtl/unit.sv": "module unit(input clock, reset); always @(posedge clock); endmodule\n",
            "rtl/generated/rapt_idu_decoder.sv": "module decoder; endmodule\n",
            "rtl/generated/rapt_idu_decoder_c.sv": "module compressed; endmodule\n",
            "verification/formal/harness.sv": "module harness; endmodule\n",
            "activation.log": "SAT solving finished - model found:\n",
            "activation.vcd": "$timescale 1ns $end\n#0\n",
            "frontend.il": "module \\harness\n  attribute \\init 8'00000000\n"
                           "  wire width 8 \\state\nend\n",
            "binding.il": "module \\harness\n  attribute \\init 8'00000000\n"
                          "  wire width 8 \\state\nend\n",
            "read.ys": f"read_slang --single-unit --top harness -GWIDTH=8 "
                       f"-I{self.root}/rtl/configs/default "
                       f"{self.root}/rtl/unit.sv {self.root}/verification/formal/harness.sv\n",
        }
        for name, text in files.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        command = native_sat_command('harness', self.root / 'frontend.il', proof=True)
        (self.root / 'proof.ys').write_text(command + '\n')
        (self.root / 'proof.log').write_text(
            f"-- Running command `{command}' --\nInput filename: {self.root}/frontend.il\n"
            "Induction step proven: SUCCESS!\n")
        self.scope = inventory(self.root)
        self.receipt = {
            "status": "PASS", "unit": "rtl/unit.sv:unit", "obligation": "functional",
            "profile": "default/rv32/dff", "method": "induction",
            "harness": "verification/formal/harness.sv", "parameters": {"WIDTH": 8},
            "assumptions": ["First sampled edge resets"], "inputs": dict(self.scope["sources"]),
            "log": "proof.log", "artifacts": {
                name: sha(self.root / name)
                for name in ("proof.log", "proof.ys", "activation.log", "activation.vcd",
                             "frontend.il", "binding.il", "read.ys")
            },
            "property_activation": [{
                "property": "accepted-item", "log": "activation.log",
                "witness": "activation.vcd",
            }],
        }
        canonical = canonical_rtlil((self.root / "frontend.il").read_text())
        self.receipt["model_binding"] = dict(
            top="harness", canonical_sha256=hashlib.sha256(canonical.encode()).hexdigest(),
            proved_model="frontend.il", bound_model="binding.il", read_script="read.ys",
            proof_script="proof.ys", proof_root=str(self.root))
        self.receipt["inputs"][self.receipt["harness"]] = sha(self.root / self.receipt["harness"])

    def audit(self, receipt=None):
        scope = copy.deepcopy(self.scope)
        self.assertEqual(apply_contract_review(scope, self.complete_review()), [])
        return audit_receipt(receipt or self.receipt, scope, self.root, self.root)

    def setUp_activation(self):
        self.receipt["property_activation"] = [{
            "property": "accepted-item", "log": "activation.log", "witness": "activation.vcd",
        }]

    def complete_review(self):
        return {
            "sources": dict(self.scope["sources"]),
            "units": {unit["id"]: {
                "rationale": "Review preserves all candidate contracts and configurations",
                "parameter_bindings": {profile: [{"WIDTH": 8}]
                                       for profile in self.scope["profiles"]},
                "obligations": list(unit["obligations"]),
                "profiles": list(self.scope["profiles"]),
            } for unit in self.scope["units"]},
        }


class QualificationEvidenceTests(QualificationFixture, unittest.TestCase):
    def test_fixed_xlen_presets_do_not_generate_unsupported_signoff_profiles(self):
        config = self.root / 'rtl/configs/default/rapt_config.svh'
        config.write_text('`define RAPT_XLEN 32\n')
        self.assertEqual(preset_xlens(config), (32,))
        self.assertEqual(inventory(self.root)['profiles'],
                         ['default/rv32/dff', 'default/rv32/sram'])
        config.write_text('`ifdef RAPT_RV64\n`define RAPT_XLEN 64\n'
                          '`else\n`define RAPT_XLEN 32\n`endif\n')
        self.assertEqual(preset_xlens(config), (32, 64))
        self.assertEqual(len(inventory(self.root)['profiles']), 4)
        config.write_text('// `define RAPT_XLEN 32\n`define RAPT_XLEN `EXTERNAL_XLEN\n')
        self.assertEqual(preset_xlens(config), (32, 64))

    def test_scope_rechecks_source_and_metadata_epochs_after_receipt_audits(self):
        scenarios = ('stable', 'add-rtl', 'edit-rtl', 'remove-rtl', 'add-profile',
                     'edit-review', 'edit-index', 'edit-receipt', 'edit-verifier',
                     'edit-harness', 'edit-artifact')
        for strict in (False, True):
            for scenario in scenarios:
                with self.subTest(strict=strict, scenario=scenario), \
                        tempfile.TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    for name in self.scope['sources']:
                        target = root / name
                        target.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(self.root / name, target)
                    harness_name = 'verification/formal/harness.sv'
                    harness = root / harness_name
                    harness.parent.mkdir(parents=True)
                    shutil.copy2(self.root / harness_name, harness)
                    artifact = root / 'compiled-model.il'
                    artifact.write_text('module \\harness\nend\n')
                    artifact_digest = sha(artifact)
                    verifier = root / 'verification/scripts'
                    verifier.mkdir(parents=True)
                    for name in ('formal_scope.py', 'prf_formal.py', 'yosys_common.py'):
                        shutil.copy2(SCRIPTS / name, verifier / name)
                    review = root / 'review.json'
                    review.write_text(json.dumps(self.complete_review()))
                    scope = inventory(root)
                    self.assertEqual(apply_contract_review(scope, self.complete_review()), [])
                    expected = sorted(required_contracts(scope))
                    receipts = []
                    for number, binding in enumerate(expected):
                        path = root / f'receipt-{number}.json'
                        path.write_text(json.dumps(dict(binding=binding,
                            inputs={harness_name: sha(harness)})))
                        receipts.append(path)
                    index = root / 'receipts.json'
                    index.write_text(json.dumps([path.name for path in receipts]))
                    calls = []
                    def audited(receipt, *unused, observed_inputs=None):
                        # Emulate already-audited proofs to isolate the gate's epoch checks.
                        for name, digest in receipt['inputs'].items():
                            audit_file(root / name, digest, 'proof input', observed_inputs)
                        audit_file(artifact, artifact_digest, 'proof artifact', observed_inputs)
                        calls.append(receipt['binding'])
                        if len(calls) == len(expected):
                            if scenario == 'add-rtl':
                                (root / 'rtl/new.sv').write_text('module new_unit; endmodule\n')
                            elif scenario == 'edit-rtl':
                                path = root / 'rtl/unit.sv'
                                path.write_text(path.read_text() + '// edit during audit\n')
                            elif scenario == 'remove-rtl':
                                (root / 'rtl/unit.sv').unlink()
                            elif scenario == 'add-profile':
                                path = root / 'rtl/configs/new/rapt_config.svh'
                                path.parent.mkdir()
                                path.write_text('`define WIDTH 8\n')
                            elif scenario == 'edit-review':
                                review.write_text('{}\n')
                            elif scenario == 'edit-index':
                                index.write_text('[]\n')
                            elif scenario == 'edit-receipt':
                                receipts[0].write_text('{}\n')
                            elif scenario == 'edit-verifier':
                                path = verifier / 'formal_scope.py'
                                path.write_text(path.read_text() + '# concurrent checker edit\n')
                            elif scenario == 'edit-harness':
                                harness.write_text(harness.read_text() + '// concurrent harness edit\n')
                            elif scenario == 'edit-artifact':
                                artifact.write_text(artifact.read_text() + '# concurrent model edit\n')
                        return tuple(receipt['binding'])
                    output = root / 'scope'
                    command = ['scope', '--source-root', str(root), '--output', str(output),
                               '--contract-review', str(review), '--receipt-index', str(index)]
                    if strict:
                        command.append('--signoff')
                    with patch.object(sys, 'argv', command), patch('builtins.print'), \
                            patch('formal_scope.audit_receipt', side_effect=audited), \
                            patch('formal_scope.__file__', str(verifier / 'formal_scope.py')):
                        result = scope_main()
                    report = json.loads((output / 'signoff.json').read_text())
                    stable = scenario == 'stable'
                    self.assertEqual(result, 0 if stable else 1)
                    self.assertEqual(report['whole_rtl_signoff'], stable)
                    self.assertEqual(report['accepted'], [list(row) for row in expected] if stable else [])
                    self.assertEqual(bool(report['epoch_errors']), not stable)
                    self.assertTrue(report['evaluation_complete'])
                    self.assertEqual(set(report['verifier_inputs']),
                                     {'formal_scope.py', 'prf_formal.py', 'yosys_common.py'})

    def test_receipt_observations_reject_mixed_versions_of_one_file(self):
        path = self.root / 'frontend.il'
        observed = {}
        audit_file(path, sha(path), 'proof artifact', observed)
        path.write_text(path.read_text() + '# changed after the first receipt\n')
        with self.assertRaisesRegex(ValueError, 'changed between receipts'):
            audit_file(path, sha(path), 'proof artifact', observed)

    def test_scope_invalidates_a_previous_signoff_before_input_failure(self):
        output = self.root / 'prior-scope'
        output.mkdir()
        path = output / 'signoff.json'
        path.write_text(json.dumps(dict(whole_rtl_signoff=True)))
        review = self.root / 'broken-review.json'
        review.write_text('not-json')
        command = ['scope', '--source-root', str(self.root), '--output', str(output),
                   '--contract-review', str(review), '--signoff']
        with patch.object(sys, 'argv', command), self.assertRaises(json.JSONDecodeError):
            scope_main()
        report = json.loads(path.read_text())
        self.assertFalse(report['whole_rtl_signoff'])
        self.assertFalse(report['evaluation_complete'])

    def test_native_receipt_checks_actual_script_model_and_executed_command(self):
        self.audit()
        script = self.root / 'proof.ys'
        log = self.root / 'proof.log'
        saved_script, saved_log = script.read_text(), log.read_text()
        cases = ('missing-script', 'missing-origin', 'unrelated-model', 'unrelated-directory',
                 'changed-top', 'remove-state', 'different-parsed-model',
                 'remove-assertions', 'extra-assumption', 'bounded-query',
                 'different-executed-command', 'missing-executed-command')
        for case in cases:
            receipt = copy.deepcopy(self.receipt)
            text, output = saved_script, saved_log
            if case == 'missing-script':
                del receipt['model_binding']['proof_script']
            elif case == 'missing-origin':
                del receipt['model_binding']['proof_root']
            elif case == 'different-parsed-model':
                output = output.replace('Input filename: ', 'Input filename: unrelated/', 1)
            elif case == 'different-executed-command':
                output = output.replace('read_rtlil ', 'read_verilog ', 1)
            elif case == 'missing-executed-command':
                output = 'Induction step proven: SUCCESS!\n'
            else:
                old, new = {
                    'unrelated-model': ('frontend.il;', 'unrelated.il;'),
                    'unrelated-directory': (str(self.root) + '/', str(self.root / 'other') + '/'),
                    'changed-top': ('-top harness', '-top unrelated'),
                    'remove-state': ('memory_map;', 'memory_map; delete t:$dff;'),
                    # Split so the native synthesis policy scan does not see a real command.
                    'remove-assertions': ('chformal -lower;', 'chformal ' + '-remove -assert;'),
                    'extra-assumption': ('-prove correct 1', '-set state 0 -prove correct 1'),
                    'bounded-query': ('-tempinduct ', ''),
                }[case]
                text = text.replace(old, new)
                output = output.replace(saved_script.strip(), text.strip())
            script.write_text(text)
            log.write_text(output)
            receipt['artifacts']['proof.ys'] = sha(script)
            receipt['artifacts']['proof.log'] = sha(log)
            try:
                with self.subTest(case=case), self.assertRaises(ValueError):
                    self.audit(receipt)
            finally:
                script.write_text(saved_script)
                log.write_text(saved_log)

    def test_native_receipt_can_move_with_its_complete_artifact_directory(self):
        destination = self.root / 'relocated'
        destination.mkdir()
        for name in self.receipt['artifacts']:
            shutil.copy2(self.root / name, destination / name)
        scope = copy.deepcopy(self.scope)
        self.assertEqual(apply_contract_review(scope, self.complete_review()), [])
        expected = self.audit()
        for name in self.receipt['artifacts']:
            (self.root / name).unlink()
        actual = audit_receipt(self.receipt, scope, self.root, destination)
        self.assertEqual(actual, expected)

    def test_receipt_indexes_share_the_direct_audit_and_reject_invalid_members(self):
        receipt = self.root / 'receipt.json'
        receipt.write_text(json.dumps(self.receipt))
        review = self.root / 'review.json'
        review.write_text(json.dumps(self.complete_review()))
        index = self.root / 'receipts.json'
        scenarios = [('direct', None), ('indexed', ['receipt.json'] * 1000),
                     ('escape', ['receipt.json', '../escape.json']), ('object', {}),
                     ('invalid-member', [1]), ('invalid-json', 'not-json')]
        accepted = {}
        for name, entries in scenarios:
            output = self.root / ('scope-' + name)
            command = ['scope', '--source-root', str(self.root), '--output', str(output),
                       '--contract-review', str(review), '--signoff']
            if name == 'direct':
                command += ['--receipts', str(receipt)]
            else:
                index.write_text(entries if name == 'invalid-json' else json.dumps(entries))
                command += ['--receipt-index', str(index)]
            with self.subTest(name=name), patch.object(sys, 'argv', command), \
                    patch('builtins.print'):
                self.assertEqual(scope_main(), 1)  # Other required contracts remain open.
            result = json.loads((output / 'signoff.json').read_text())
            accepted[name] = result['accepted']
            self.assertEqual(len(result['rejected']), 0 if name in ('direct', 'indexed') else 1)
            self.assertEqual(len(result['accepted']), 1 if name in ('direct', 'indexed') else 0)
        self.assertEqual(accepted['direct'], accepted['indexed'])

    def test_native_receipt_requires_exact_full_model_and_elaboration_binding(self):
        self.audit()
        cases = ("missing-binding", "wrong-fingerprint", "missing-artifact", "changed-init",
                 "wrong-parameter", "wrong-top", "wrong-preset")
        for case in cases:
            receipt = copy.deepcopy(self.receipt)
            saved = {name: (self.root / name).read_bytes() for name in ("binding.il", "read.ys")}
            if case == "missing-binding":
                del receipt["model_binding"]
            elif case == "wrong-fingerprint":
                receipt["model_binding"]["canonical_sha256"] = "0" * 64
            elif case == "missing-artifact":
                del receipt["artifacts"]["binding.il"]
            elif case == "changed-init":
                path = self.root / "binding.il"
                path.write_text(path.read_text().replace("8'00000000", "8'00000001"))
                receipt["artifacts"]["binding.il"] = sha(path)
            else:
                path = self.root / "read.ys"
                old, new = {"wrong-parameter": ("WIDTH=8", "WIDTH=9"),
                            "wrong-top": ("--top harness", "--top different"),
                            "wrong-preset": ("/configs/default", "/configs/different")}[case]
                path.write_text(path.read_text().replace(old, new))
                receipt["artifacts"]["read.ys"] = sha(path)
            try:
                with self.subTest(case=case), self.assertRaises(ValueError):
                    self.audit(receipt)
            finally:
                for name, value in saved.items():
                    (self.root / name).write_bytes(value)

    def test_current_complete_receipt(self):
        self.assertEqual(self.audit(), ("rtl/unit.sv:unit", "functional", "default/rv32/dff",
                                       binding_key({"WIDTH": 8})))

    def test_small_contract_rejects_timeout_and_tool_error_despite_success_marker(self):
        marker = 'SAT proof finished - no model found: SUCCESS!'
        config = dict(description='Fixture contract', top='harness', source='rtl/unit.sv',
                      option='rtl', option_help='Fixture RTL', scope='Fixture only', label='fixture')
        for code, diagnostic in ((124, ''), (1, ''), (0, 'ERROR: failed\n'), (0, '')):
            with self.subTest(code=code, diagnostic=diagnostic):
                def fake_tool(command, *, stdout, **kwargs):
                    stdout.write(marker + '\n' + diagnostic)
                    self.assertEqual(command[0], '/configured/yosys')
                    return subprocess.CompletedProcess(command, code)
                output = self.root / f'evidence-{code}-{bool(diagnostic)}'
                args = SimpleNamespace(source_root=self.root, output=output, rtl=None)
                with patch('formal_contract.run_bounded', side_effect=fake_tool), \
                        patch.dict(os.environ, RAPTOR_YOSYS_REAL='/configured/yosys'), \
                        patch('builtins.print'):
                    exit_code = run_contract(args, **config)
                report = json.loads((output / 'results.json').read_text())
                passed = code == 0 and not diagnostic
                self.assertEqual(exit_code, 0 if passed else 1)
                self.assertEqual(report['complete'], passed)
                self.assertEqual(len(report['cases']), 2 if passed else 1)

    def test_ioq_producer_proofs_cannot_replace_store_and_atomic_contracts(self):
        path = self.root / 'rtl/core/backend/lsu/rapt_lsu_ioq.sv'
        path.parent.mkdir(parents=True)
        path.write_text('module rapt_lsu_ioq(input clock, reset);\n'
                        'always @(posedge clock);\nendmodule\n')
        scope = inventory(self.root)
        unit = next(u for u in scope['units'] if u['name'] == 'rapt_lsu_ioq')
        expected = {'dispatch-admission', 'completion-identity', 'request-response-provenance',
                    'single-completion', 'store-data-owner', 'atomic-semantics'}
        self.assertTrue(expected <= set(unit['obligations']))
        review = dict(sources=scope['sources'], units={unit['id']: dict(
            rationale='Completion producer layer only',
            obligations=['dispatch-admission', 'completion-identity',
                         'request-response-provenance', 'single-completion'],
            profiles=scope['profiles'], parameter_bindings={p: [{'XLEN': 32}]
                for p in scope['profiles']})})
        self.assertTrue(any('removes required obligations' in error
                            for error in apply_contract_review(scope, review)))

    def test_axi_passthrough_proof_cannot_close_buffered_transport(self):
        path = self.root / 'rtl/uncore/rapt_axi_r_buffer.sv'
        path.parent.mkdir(parents=True)
        path.write_text('module rapt_axi_r_buffer(input clock, reset);\n'
                        'always @(posedge clock);\nendmodule\n')
        self.scope = inventory(self.root)
        unit = next(u for u in self.scope['units'] if u['name'] == 'rapt_axi_r_buffer')
        expected = {'channel-passthrough', 'elastic-order', 'capacity', 'registered-latency',
                    'stall-preservation', 'bypass', 'conditional-drain', 'reset'}
        self.assertTrue(expected <= set(unit['obligations']))
        review = self.complete_review()
        review['units'][unit['id']]['obligations'] = ['functional', 'channel-passthrough']
        errors = apply_contract_review(self.scope, review)
        self.assertTrue(any('removes required obligations' in error for error in errors))

    def test_tlb_lookup_review_cannot_remove_refill_fence_or_replacement_obligations(self):
        path = self.root / 'rtl/core/memory/mmu/rapt_tlb.sv'
        path.parent.mkdir(parents=True)
        path.write_text(''.join(f'module {name}(input clock, reset, flush);\n'
                                'always @(posedge clock);\nendmodule\n'
                                for name in ('rapt_tlb', 'rapt_data_tlb')))
        self.scope = inventory(self.root)
        review = self.complete_review()
        lookup = ['lookup-owner', 'lookup-miss', 'asid-global-lookup', 'canonical-lookup']
        for unit in self.scope['units']:
            if unit['path'] != str(path.relative_to(self.root)):
                continue
            self.assertTrue(set(lookup + ['fill-history', 'replacement-selection'])
                            <= set(unit['obligations']))
            review['units'][unit['id']]['obligations'] = lookup
        errors = apply_contract_review(self.scope, review)
        self.assertEqual(sum('removes required obligations' in error for error in errors), 2)

    def test_rtl_and_configuration_edits_invalidate_evidence(self):
        for name in ("rtl/unit.sv", "rtl/configs/default/rapt_config.svh"):
            path = self.root / name
            original = path.read_text()
            path.write_text(original + "// changed\n")
            with self.assertRaisesRegex(ValueError, "Stale or missing proof input"):
                self.audit()
            path.write_text(original)

    def test_partial_source_manifest_rejected(self):
        del self.receipt["inputs"]["rtl/configs/default/rapt_config.svh"]
        with self.assertRaisesRegex(ValueError, "complete RTL/configuration"):
            self.audit()

    def test_bmc_does_not_close_sequential_obligation(self):
        self.receipt["method"] = "bmc"
        with self.assertRaisesRegex(ValueError, "Bounded/unsupported"):
            self.audit()

    def test_empty_or_unfingerprinted_activation_rejected(self):
        self.receipt["property_activation"] = []
        with self.assertRaisesRegex(ValueError, "activation"):
            self.audit()
        self.setUp_activation()
        (self.root / "activation.vcd").write_text("")
        self.receipt["artifacts"]["activation.vcd"] = sha(self.root / "activation.vcd")
        with self.assertRaisesRegex(ValueError, "witness is empty"):
            self.audit()

    def test_tool_error_cannot_be_overridden_by_pass_receipt(self):
        text = "Induction step proven: SUCCESS!\nERROR: incomplete proof\n"
        (self.root / "proof.log").write_text(text)
        self.receipt["artifacts"]["proof.log"] = sha(self.root / "proof.log")
        with self.assertRaisesRegex(ValueError, "does not establish"):
            self.audit()

    def test_wrong_profile_and_wrong_obligation_rejected(self):
        for field, value in (("profile", "unknown"), ("obligation", "other-contract")):
            candidate = copy.deepcopy(self.receipt)
            candidate[field] = value
            with self.assertRaises(ValueError):
                self.audit(candidate)

    def test_absolute_and_escaping_artifact_paths_rejected(self):
        for name in (str(self.root / "proof.log"), "../proof.log"):
            candidate = copy.deepcopy(self.receipt)
            candidate["artifacts"][name] = sha(self.root / "proof.log")
            with self.assertRaisesRegex(ValueError, "paths|escapes"):
                self.audit(candidate)

    def test_activation_error_rejected_even_with_a_model(self):
        path = self.root / "activation.log"
        path.write_text("SAT solving finished - model found:\nERROR: witness conversion failed\n")
        self.receipt["artifacts"]["activation.log"] = sha(path)
        with self.assertRaisesRegex(ValueError, "Activation log contains"):
            self.audit()

    def test_inventory_includes_interfaces_packages_and_generated_decoders(self):
        (self.root / "rtl/interfaces.svh").write_text("interface channel; endinterface\n")
        (self.root / "rtl/types.sv").write_text("package types; endpackage\n")
        scope = inventory(self.root)
        ids = {unit["id"] for unit in scope["units"]}
        self.assertIn("rtl/interfaces.svh:channel", ids)
        self.assertIn("rtl/types.sv:types", ids)
        self.assertIn("rtl/generated/rapt_idu_decoder.sv:decoder", ids)
        self.assertFalse(scope["missing_generated"])
        self.assertEqual(len(scope["profiles"]), 4)

    def test_verilog_and_conditional_units_cannot_disappear(self):
        (self.root / "rtl/legacy.v").write_text("module legacy; endmodule\n")
        (self.root / "rtl/conditional.v").write_text('`include "external.vh"\n')
        scope = inventory(self.root)
        ids = {unit["id"] for unit in scope["units"]}
        self.assertIn("rtl/legacy.v:legacy", ids)
        self.assertIn("rtl/conditional.v:file", ids)

    def test_review_cannot_omit_configurations(self):
        review = self.complete_review()
        review["units"]["rtl/unit.sv:unit"]["profiles"] = [self.scope["profiles"][0]]
        errors = apply_contract_review(self.scope, review)
        self.assertTrue(any("omits or changes supported profiles" in e for e in errors))
        unit = next(u for u in self.scope["units"] if u["name"] == "unit")
        self.assertNotIn("reviewed_profiles", unit)

    def test_review_cannot_replace_required_contracts_with_generic_pass(self):
        review = self.complete_review()
        review["units"]["rtl/unit.sv:unit"]["obligations"] = ["functional"]
        errors = apply_contract_review(self.scope, review)
        self.assertTrue(any("removes required obligations" in e for e in errors))
        unit = next(u for u in self.scope["units"] if u["name"] == "unit")
        self.assertIn("reset", unit["obligations"])

    def test_review_can_add_contracts_without_removing_scope(self):
        review = self.complete_review()
        review["units"]["rtl/unit.sv:unit"]["obligations"].append("transport")
        self.assertEqual(apply_contract_review(self.scope, review), [])
        unit = next(u for u in self.scope["units"] if u["name"] == "unit")
        self.assertIn("transport", unit["obligations"])
        self.assertEqual(set(unit["reviewed_profiles"]), set(self.scope["profiles"]))

    def test_one_geometry_cannot_close_another_in_the_same_profile(self):
        scope = copy.deepcopy(self.scope)
        review = self.complete_review()
        profile = self.receipt['profile']
        review['units']['rtl/unit.sv:unit']['parameter_bindings'][profile].append({'WIDTH': 16})
        self.assertEqual(apply_contract_review(scope, review), [])
        accepted = audit_receipt(self.receipt, scope, self.root, self.root)
        pending = required_contracts(scope) - {accepted}
        self.assertIn(('rtl/unit.sv:unit', 'functional', profile, binding_key({'WIDTH': 16})),
                      pending)
        self.assertNotIn(accepted, pending)

    def test_wrong_geometry_and_unreviewed_receipts_are_rejected(self):
        wrong = copy.deepcopy(self.receipt)
        wrong['parameters'] = {'WIDTH': 16}
        with self.assertRaisesRegex(ValueError, 'reviewed parameter binding'):
            self.audit(wrong)
        with self.assertRaisesRegex(ValueError, 'reviewed parameter binding'):
            audit_receipt(self.receipt, self.scope, self.root, self.root)

    def test_legacy_missing_empty_and_duplicate_binding_reviews_are_rejected(self):
        for replacement in ({'WIDTH': 8}, {}, {p: [] for p in self.scope['profiles']},
                            {p: [{'WIDTH': 8}, {'WIDTH': 8}] for p in self.scope['profiles']}):
            with self.subTest(bindings=replacement):
                review = self.complete_review()
                review['units']['rtl/unit.sv:unit']['parameter_bindings'] = replacement
                self.assertTrue(apply_contract_review(copy.deepcopy(self.scope), review))

    def test_combinational_snapshot_cannot_close_a_sequential_contract(self):
        self.receipt['method'] = 'combinational-smt'
        with self.assertRaisesRegex(ValueError, 'Bounded/unsupported'):
            self.audit()


class NativeQualificationEvidenceTests(QualificationFixture, unittest.TestCase):
    @unittest.skipUnless(shutil.which('yosys'), 'Native Yosys with Slang is required')
    def test_unrestricted_smt_receipt_and_extra_query_constraint(self):
        from yosys_common import ROOT

        unit = self.root / 'rtl/unit.sv'
        unit.write_text('''module unit #(parameter WIDTH=8)(input [WIDTH-1:0] a,
    output [WIDTH-1:0] y);
  assign y = a + WIDTH'(1);
endmodule
''')
        harness = self.root / 'verification/formal/harness.sv'
        harness.write_text('''module harness #(parameter WIDTH=8)(
    input [WIDTH-1:0] a, output wire [WIDTH-1:0] y);
  unit #(.WIDTH(WIDTH)) dut(.*);
  always_comb assert (y == a + 8'd1);
  always_comb cover (a != 0);
endmodule
''')
        frontend, model = self.root / 'frontend.il', self.root / 'model.smt2'
        command = (f'read_slang --threads 1 --single-unit --top harness -GWIDTH=8 '
                   f'{unit} {harness}; '
                   f'write_rtlil {frontend}; chformal -lower; prep -top harness -flatten; '
                   f'write_smt2 -wires {model}')
        native = os.environ.get('RAPTOR_YOSYS_REAL', 'yosys')
        prepared = subprocess.run([native, '-Q', '-T', '-m', 'slang', '-p', command],
                                  capture_output=True, text=True, timeout=30)
        self.assertEqual(prepared.returncode, 0, prepared.stdout + prepared.stderr)
        (self.root / 'binding.il.gz').write_bytes(gzip.compress(frontend.read_bytes()))
        (self.root / 'read.ys').write_text(command.replace('; ', '\n'))
        query, expanded = self.root / 'query.smt2', self.root / 'expanded.smt2'
        query.write_text(model.read_text() + '\n'
                         '(declare-fun arbitrary_snapshot () |harness_s|)\n'
                         '(assert (not (|harness_a| arbitrary_snapshot)))\n(check-sat)\n')
        env = dict(os.environ, PATH=str(ROOT / 'third_party/oss-cad-suite/bin')
                   + ':' + os.environ['PATH'])
        checked = subprocess.run([sys.executable, str(ROOT / 'verification/scripts/prf_formal.py'), 'views',
                                  '--snapshot-query', str(query), str(expanded)], env=env,
                                 capture_output=True, text=True, timeout=30)
        self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)
        self.assertEqual(checked.stdout.strip(), 'unsat')
        (self.root / 'query.log').write_text(checked.stdout)
        (self.root / 'proof.log').write_text('UNRESTRICTED COMBINATIONAL PROOF COMPLETE\n')
        self.scope = inventory(self.root)
        self.receipt.update(method='combinational-smt', inputs=dict(self.scope['sources']))
        self.receipt['inputs']['verification/formal/harness.sv'] = sha(harness)
        self.receipt['artifacts'].update({n: sha(self.root / n) for n in
                                         ['frontend.il', 'model.smt2', 'query.smt2',
                                          'expanded.smt2', 'query.log', 'proof.log',
                                          'binding.il.gz', 'read.ys']})
        self.receipt['elaboration'] = dict(model='binding.il.gz', script='read.ys')
        self.receipt['snapshot'] = dict(frontend='frontend.il', model='model.smt2',
                                        query='query.smt2', result='query.log',
                                        expanded='expanded.smt2', top='harness', assertions=1,
                                        covers=1)
        import re

        cover = re.search(r'^; yosys-smt2-cover 0 (.+)$', model.read_text(), re.M)[1]
        property_name = 'harness: ' + cover
        activation_log = ('##   0:00:00  Reached cover statement in step 0 at '
                          + property_name + '\n##   0:00:00  Writing trace to VCD file: '
                          + str(self.root / 'activation.vcd') + '\n')
        (self.root / 'activation.log').write_text(activation_log)
        self.receipt['artifacts']['activation.log'] = sha(self.root / 'activation.log')
        self.receipt['property_activation'][0]['property'] = property_name
        self.audit()
        original_activation = copy.deepcopy(self.receipt['property_activation'])
        self.receipt['property_activation'] = []
        with self.assertRaisesRegex(ValueError, 'complete model inventory'):
            self.audit()
        self.receipt['property_activation'] = copy.deepcopy(original_activation)
        self.receipt['property_activation'][0]['witness'] = 'query.log'
        with self.assertRaisesRegex(ValueError, 'differs from the reached property'):
            self.audit()
        self.receipt['property_activation'] = copy.deepcopy(original_activation)
        original_read = (self.root / 'read.ys').read_text()
        (self.root / 'read.ys').write_text(original_read.replace('-GWIDTH=8', '-GWIDTH=16'))
        self.receipt['artifacts']['read.ys'] = sha(self.root / 'read.ys')
        with self.assertRaisesRegex(ValueError, 'Actual elaboration parameters'):
            self.audit()
        (self.root / 'read.ys').write_text(original_read)
        self.receipt['artifacts']['read.ys'] = sha(self.root / 'read.ys')
        query.write_text(query.read_text().replace('(check-sat)', '(assert false)\n(check-sat)'))
        self.receipt['artifacts']['query.smt2'] = sha(query)
        with self.assertRaisesRegex(ValueError, 'unrestricted assertion predicate'):
            self.audit()
        query.write_text(query.read_text().replace('(assert false)\n', ''))
        self.receipt['artifacts']['query.smt2'] = sha(query)
        unit.write_text(unit.read_text().replace("WIDTH'(1)", "WIDTH'(2)"))
        changed_frontend = self.root / 'changed.il'
        changed_model = self.root / 'changed.smt2'
        changed = command.replace(str(frontend), str(changed_frontend)).replace(
            str(model), str(changed_model))
        rebuilt = subprocess.run([native, '-Q', '-T', '-m', 'slang', '-p', changed],
                                 capture_output=True, text=True, timeout=30)
        self.assertEqual(rebuilt.returncode, 0, rebuilt.stdout + rebuilt.stderr)
        (self.root / 'binding.il.gz').write_bytes(gzip.compress(changed_frontend.read_bytes()))
        self.receipt['artifacts']['binding.il.gz'] = sha(self.root / 'binding.il.gz')
        self.scope = inventory(self.root)
        self.receipt['inputs'] = dict(self.scope['sources'])
        self.receipt['inputs']['verification/formal/harness.sv'] = sha(harness)
        with self.assertRaisesRegex(ValueError, 'Parameter-binding model differs'):
            self.audit()
