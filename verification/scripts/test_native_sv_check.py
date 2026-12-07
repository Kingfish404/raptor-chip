#!/usr/bin/env python3


"""Consolidated unit tests for verification/scripts/test_native_sv_check.py."""


from pathlib import Path
import shutil
import tempfile
import unittest
from native_sv_check import check_file
import json
import subprocess
import sys
from native_sv_equivalence import audit


# --- test_native_sv_check.py ---
@unittest.skipUnless(shutil.which("verible-verilog-syntax"), "Verible syntax tool required")
class NativeSourceGuardTest(unittest.TestCase):
    def check(self, source):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "fixture.sv"
            path.write_text(source)
            return check_file(path, "verible-verilog-syntax")

    def test_defaults_include_multiline_and_arrays(self):
        findings = self.check("""
module fixture(input logic a = 1'b0,
               continued = 1'b0,
               input logic b[2] = '{default: '0});
  function automatic logic f(input logic x,
                             input logic y = 1'b1);
    return x | y;
  endfunction
  task automatic t(input logic x = 1'b0); endtask
endmodule
""")
        self.assertEqual(len(findings), 5)

    def test_parameter_and_local_initializers_are_permitted(self):
        self.assertEqual(self.check("""
module fixture #(parameter int N = 2)(input logic a, output logic b);
  logic x = 1'b0;
  always_comb b = a | x;
endmodule
"""), [])

    def test_disjoint_fields_still_have_shared_variable(self):
        findings = self.check("""
module fixture(input logic a, b);
  struct packed { logic lo, hi; } value;
  always_comb value.lo = a;
  always_comb value.hi = b;
endmodule
""")
        self.assertEqual(len(findings), 1)
        self.assertIn("multiple always blocks", findings[0][1])

    def test_output_port_has_one_owner(self):
        findings = self.check("""
module fixture(input logic a, b, output logic result);
  always_comb result = a;
  always_comb result = b;
endmodule
""")
        self.assertEqual(len(findings), 1)

    def test_concatenations_and_subscripts(self):
        findings = self.check("""
module fixture(input logic clock, a, index);
  logic lo, hi;
  logic [1:0] data;
  always_ff @(posedge clock) {lo, hi} <= {a, a};
  always_ff @(posedge clock) hi <= !a;
  always_ff @(posedge clock) data[index] <= a;
endmodule
""")
        self.assertEqual(len(findings), 1)
        self.assertIn("hi is written", findings[0][1])

    def test_generate_and_preprocessor_alternatives(self):
        self.assertEqual(self.check("""
module fixture #(parameter bit Mode = 0)(input logic a, output logic result);
`ifdef MODE
  always_comb result = a;
`else
  if (Mode) begin : g_a
    always_comb result = a;
  end else begin : g_b
    always_comb result = !a;
  end
`endif
endmodule
"""), [])

    def test_independent_generate_conditions_are_not_alternatives(self):
        findings = self.check("""
module fixture #(parameter bit A = 0, B = 1)(input logic x, output logic result);
  if (A) begin : g_a
    always_comb result = x;
  end
  if (B) begin : g_b
    always_comb result = !x;
  end
endmodule
""")
        self.assertEqual(len(findings), 1)

    def test_standalone_generate_blocks(self):
        findings = self.check("""
module fixture(input logic x, output wire result);
  begin : g_outer
    for (genvar i = 0; i < 1; i++) begin : g_loop
      begin : g_inner
        assign result = x;
      end
    end
  end
endmodule
""")
        self.assertEqual(len(findings), 2)
        self.assertTrue(all("standalone generate" in message for _, message in findings))

    def test_constant_generate_and_procedural_scopes(self):
        self.assertEqual(self.check("""
module fixture(input logic x, output logic result);
  if (1'b1) begin : g_outer
    always_comb begin : p_value
      result = x;
    end
  end
endmodule
"""), [])

    def test_port_assignment_patterns(self):
        findings = self.check("""
module fixture(input logic value);
  child named(.data('{value}));
  child ordered('{default: 1'b0});
endmodule
""")
        self.assertEqual(len(findings), 2)
        self.assertTrue(all("assignment pattern in port" in message for _, message in findings))

    def test_typed_array_connections(self):
        self.assertEqual(self.check("""
module fixture(input logic value);
  wire data[1];
  assign data[0] = value;
  child named(.data(data));
endmodule
"""), [])

    def test_defaults_in_both_conditional_port_lists(self):
        findings = self.check("""
module fixture(
`ifdef FEATURE
  input logic a = 1'b0
`else
  input logic b = 1'b0
`endif
);
endmodule
""")
        self.assertEqual(len(findings), 2)

    def test_conditional_shared_writers_are_checked(self):
        findings = self.check("""
module fixture(input logic a, b, output logic result);
`ifdef FEATURE
  always_comb result = a;
  always_comb result = b;
`endif
endmodule
""")
        self.assertEqual(len(findings), 1)
        self.assertIn("multiple always blocks", findings[0][1])

    def test_inline_conditional_port_punctuation(self):
        findings = self.check("""
module fixture(input logic a);
  child dut(.first(a)
`ifdef FEATURE,
    .second('{a})
`endif
  );
endmodule
""")
        self.assertEqual(len(findings), 1)
        self.assertIn("assignment pattern", findings[0][1])

    def test_onehot_logic_requires_assertion_guard(self):
        findings = self.check("""
module fixture(input logic [1:0] value);
  wire first = $onehot(value);
`ifdef FEATURE
  wire second = $onehot0(value);
`endif
endmodule
""")
        self.assertEqual(len(findings), 2)
        self.assertTrue(all("assertion guard" in message for _, message in findings))

    def test_guarded_onehot_and_assertion_macros(self):
        self.assertEqual(self.check("""
module fixture(input logic [1:0] value, input logic clock, reset);
`ifdef RAPT_SVA_ACTIVE
  wire first = $onehot(value);
`endif
`ifndef SYNTHESIS
  wire second = $onehot0(value);
`endif
  `RAPT_SVA(clock, reset, ONEHOT, $onehot(value))
endmodule
"""), [])

    def test_utf8_comments_preserve_line_numbers(self):
        findings = self.check("""// π
module fixture(input logic a = 1'b0);
endmodule
""")
        self.assertEqual(findings[0][0], 2)

    def test_interface_introspection_requires_simulation_guard(self):
        findings = self.check("""
module fixture(bus_if.slave bus);
  localparam int DataBits = $bits(bus.data);
  if (int'(bus.Width) != 2) $error("wrong width");
endmodule
""")
        self.assertEqual(len(findings), 2)
        self.assertTrue(all("interface introspection" in message for _, message in findings))

    def test_interface_data_and_simulation_shape_check(self):
        self.assertEqual(self.check("""
module fixture(bus_if.slave bus, output logic value);
`ifndef SYNTHESIS
  if (bus.Width != 2) $error("wrong width");
`endif
  assign value = bus.data[0];
endmodule
"""), [])

    def test_local_temporaries_and_interface_fields(self):
        self.assertEqual(self.check("""
interface bus_if;
  logic a, b;
  modport master(output a, b);
endinterface
module fixture(input logic x, bus_if.master bus);
  always_comb begin
    logic tmp;
    tmp = x;
    bus.a = tmp;
  end
  always_comb begin
    logic tmp;
    tmp = !x;
    bus.b = tmp;
  end
endmodule
"""), [])


# --- test_native_sv_equivalence.py ---
SCRIPT = Path(__file__).with_name("native_sv_equivalence.py")


class ProofAuditTest(unittest.TestCase):
    def test_reject_missing_empty_and_partial_status(self):
        for text in ("", "Equivalence successfully proven!",
                     "Executing EQUIV_STATUS pass.\nFound 0 $equiv cells in equiv:\n"
                     "Of those cells 0 are proven and 0 are unproven.\n"
                     "Equivalence successfully proven!",
                     "Executing EQUIV_STATUS pass.\nFound 4 $equiv cells in equiv:\n"
                     "Of those cells 3 are proven and 1 are unproven.\n"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                audit(text)


@unittest.skipUnless(shutil.which("yosys"), "Yosys with Slang required")
class ProofCircuitTest(unittest.TestCase):
    def run_case(self, changed, asynchronous=False):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            gold, gate = root / "gold", root / "gate"
            for path in (gold, gate):
                (path / "configs/chip32-small").mkdir(parents=True)
                for name in ("include/npc", "include/dpic_mock"):
                    (path / name).mkdir(parents=True)
                (path / "rapt_pkg.sv").write_text("package rapt_pkg; endpackage\n")
            gold_source = """
module child(input logic clock, a, input logic enable = 1'b1, output logic q);
  always_ff @(posedge clock) if (enable) q <= a;
endmodule
module rapt_chip(input logic clock, a, output logic q);
  child dut(.clock, .a, .q);
endmodule
"""
            gate_source = gold_source.replace("enable = 1'b1", "enable")
            gate_source = gate_source.replace(".clock, .a, .q", ".clock, .a, .enable(1'b1), .q")
            if asynchronous:
                for name in ("gold_source", "gate_source"):
                    source = gold_source if name == "gold_source" else gate_source
                    source = source.replace("clock, a", "clock, reset, a")
                    source = source.replace(".clock, .a", ".clock, .reset, .a")
                    source = source.replace("@(posedge clock) if (enable)",
                                            "@(posedge clock or posedge reset) "
                                            "if (reset) q <= 1'b0; else if (enable)")
                    if name == "gold_source":
                        gold_source = source
                    else:
                        gate_source = source
            if changed:
                gate_source = (gate_source.replace("if (reset) q <= 1'b0;",
                                                   "if (reset) q <= 1'b1;")
                               if asynchronous else gate_source.replace("q <= a;", "q <= !a;"))
            (gold / "design.sv").write_text(gold_source)
            (gate / "design.sv").write_text(gate_source)
            run = subprocess.run([sys.executable, str(SCRIPT), "--baseline-rtl", str(gold),
                                  "--candidate-rtl", str(gate), "--output", str(root / "proof"),
                                  "--presets", "chip32-small", "--timeout", "60"],
                                 capture_output=True, text=True, timeout=90)
            result = json.loads((root / "proof/results.json").read_text())
            return run, result

    def test_explicit_default_is_proven(self):
        run, result = self.run_case(False)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertTrue(result["complete"])
        self.assertTrue(result["cases"][0]["proven"])
        self.assertGreater(result["cases"][0]["audit"]["points"], 0)

    def test_changed_data_is_rejected(self):
        run, result = self.run_case(True)
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(result["complete"])
        self.assertFalse(result["cases"][0]["proven"])
        self.assertIn("failed", result["cases"][0]["error"])

    def test_asynchronous_reset_is_proven(self):
        run, result = self.run_case(False, asynchronous=True)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertTrue(result["complete"])

    def test_changed_asynchronous_reset_is_rejected(self):
        run, result = self.run_case(True, asynchronous=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertFalse(result["complete"])


if __name__ == "__main__":
    unittest.main()
