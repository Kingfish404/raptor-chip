#!/usr/bin/env python3


"""Consolidated unit tests for verification/scripts/test_sim_build_flags.py."""


from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest
from config_macro_check import audit
import json
import sys
import contextlib
import io
from check_l1d_config_slices import check_rv64_guard, rv64_guard_include
import os
import importlib.util
import struct


# --- test_sim_build_flags.py ---
ROOT = Path(__file__).resolve().parents[2]


class SimulatorBuildFlagsTest(unittest.TestCase):
    def command(self, *options):
        # Even make -n executes this project's parse-time build invalidation.
        # Supply a minimal, disposable source tree, never the user's sim tree.
        with tempfile.TemporaryDirectory(prefix="rapt-build-flags-") as tmp:
            root = Path(tmp)
            for directory in ("sim/csrc", "sim/include/config", "sim/scripts",
                              "rtl/configs/default", "tools/decodegen/src", "rtl/generated",
                              "tools/decodegen/project"):
                (root / directory).mkdir(parents=True, exist_ok=True)
            for source in ("Makefile", "sim/Makefile", "sim/Kconfig",
                           "sim/scripts/config.mk", "sim/scripts/build_cache.py",
                           "sim/scripts/configure.py", "sim/scripts/paddr_config.py"):
                shutil.copy2(ROOT / source, root / source)
            for source in ("sim/.config", "rtl/configs/default/rapt_config.svh",
                           "tools/decodegen/Makefile", "tools/decodegen/build.sbt",
                           "tools/decodegen/project/build.properties"):
                (root / source).write_text("\n")
            (root / "sim/include/config/auto.conf").write_text('# CONFIG_wrapBus is not set\n')
            # configure.py owns build-local Kconfig output.  A tiny conf stub is
            # sufficient here because this test inspects the generated command,
            # rather than Kconfig semantics (covered by build-isolation tests).
            kconfig_build = root / "sim/tools/kconfig/build"
            kconfig_build.mkdir(parents=True)
            conf = kconfig_build / "conf"
            conf.write_text(
                "#!/bin/sh\n"
                "mkdir -p \"$(dirname \"$KCONFIG_CONFIG\")\" "
                "\"$(dirname \"$KCONFIG_AUTOCONFIG\")\" "
                "\"$(dirname \"$KCONFIG_AUTOHEADER\")\"\n"
                ": > \"$KCONFIG_CONFIG\"\n"
                ": > \"$KCONFIG_AUTOCONFIG\"\n"
                ": > \"$KCONFIG_AUTOHEADER\"\n")
            conf.chmod(0o755)
            for source in ("rapt_idu_decoder.sv", "rapt_idu_decoder_c.sv"):
                (root / "rtl/generated" / source).write_text("// dry-run fixture\n")
            (root / "sim/rtl").mkdir()
            verilator = root / "verilator-stub"
            verilator.write_text(
                "#!/bin/sh\n"
                "case \" $* \" in\n"
                "  *\" --dump-defines \"*)\n"
                "    xlen=32; pmp=32\n"
                "    case \" $* \" in *\" -DRAPT_RV64 \"*) xlen=64; pmp=30;; esac\n"
                "    printf '`define RAPT_XLEN %s\\n`define RAPT_PADDR_BITS 32\\n' \"$xlen\"\n"
                "    printf '`define RAPT_PMPADDR_BITS %s\\n' \"$pmp\"\n"
                "    printf '`define RAPT_VLEN 128\\n`define RAPT_VRF_BANK_BITS 64\\n'\n"
                "    printf '`define RAPT_VRF_BANKS 2\\n'\n"
                "    exit 0;;\n"
                "esac\n"
                "printf 'verilator'\n"
                "printf ' %s' \"$@\"\n"
                "printf '\\n'\n"
                "while [ $# -gt 0 ]; do\n"
                "  if [ \"$1\" = -o ]; then\n"
                "    mkdir -p \"$(dirname \"$2\")\"\n"
                "    : > \"$2\"\n"
                "    chmod +x \"$2\"\n"
                "    exit 0\n"
                "  fi\n"
                "  shift\n"
                "done\n")
            verilator.chmod(0o755)
            # The '+' compiler recipe executes even with make -n. Substitute
            # a harmless command printer, and exercise the actual recipe.
            # The fixture only exercises compiler flags, not the platform map.
            run = subprocess.run(
                ["make", "-s", "-C", str(root / "sim"), "all",
                 "-o", "memory-map-check",
                 f"VERILATOR={verilator}", "LZ4_PREFIX=", *options],
                capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            # Join recipe continuations so option tests examine whole tokens,
            # not the '--assert' substring inside a signature or macro name.
            command = next(line for line in run.stdout.replace("\\\n", " ").splitlines()
                           if line.startswith("verilator --trace-fst"))
            parsed = shlex.split(command)
            return parsed, parsed[parsed.index("--Mdir") + 1]

    def test_default_executes_properties(self):
        command, object_dir = self.command()
        self.assertIn("-DRAPT_ASSERT_EN", command)
        self.assertIn("--assert", command)
        self.assertIn("obj_dir-riscv32-", object_dir)

    def test_codegen_parallelism_is_separate_from_build_and_evaluation(self):
        for flags in ("VFLAGS=", "VFLAGS=-DRAPT_RV64"):
            with self.subTest(flags=flags):
                command, _ = self.command(flags, "VERILATOR_JOBS=4")
                self.assertEqual(command[command.index("-j") + 1], "4")
                self.assertEqual(command[command.index("--verilate-jobs") + 1], "1")
                self.assertEqual(command[command.index("--threads") + 1], "1")

        command, _ = self.command("VERILATOR_CODEGEN_JOBS=2", "VERILATOR_THREADS=4")
        self.assertEqual(command[command.index("--verilate-jobs") + 1], "2")
        self.assertEqual(command[command.index("--threads") + 1], "4")

    def test_disabled_omits_both_controls(self):
        command, object_dir = self.command("RAPT_SIM_ASSERT=0")
        self.assertNotIn("-DRAPT_ASSERT_EN", command)
        self.assertNotIn("--assert", command)
        self.assertIn("obj_dir-riscv32-", object_dir)

    def test_explicit_macro_also_executes_properties(self):
        command, _ = self.command("RAPT_SIM_ASSERT=0", "VFLAGS=-DRAPT_ASSERT_EN")
        self.assertIn("-DRAPT_ASSERT_EN", command)
        self.assertIn("--assert", command)

    def test_compiler_specific_warnings(self):
        for compiler, clang in (("g++", False), ("clang++", True)):
            if not shutil.which(compiler):
                continue
            with self.subTest(compiler=compiler):
                command, _ = self.command(f"CXX={compiler}")
                self.assertEqual(command[command.index("-MAKEFLAGS") + 1],
                                 f"CXX={compiler}")
                flags = [command[i + 1] for i, arg in enumerate(command)
                         if arg == "-CFLAGS" and command[i + 1].startswith("-W")]
                self.assertIn("-Werror", flags)
                self.assertEqual("-Wno-error=maybe-uninitialized" in flags, not clang)
                self.assertEqual("-Wno-macro-redefined" in flags, clang)
                self.assertEqual("-Wno-parentheses-equality" in flags, clang)
                run = subprocess.run(
                    [compiler, *flags, "-x", "c++", "-fsyntax-only", "-"],
                    input="int main() { return 0; }\n", capture_output=True, text=True)
                self.assertEqual(run.returncode, 0, run.stderr)


# --- test_config_macro_check.py ---
class ConfigMacroCheckTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for directory in ("rtl/configs/test", "rtl/include/npc", "sim", "verification/scripts",
                          "synth", "layout", "tools", "fpga"):
            (self.root / directory).mkdir(parents=True, exist_ok=True)
        self.write("verification/scripts/config_macro_optional.txt", "")
        self.write("rtl/configs/test/rapt_config.svh", "`define RAPT_BPU_DIRP_STATIC\n")
        self.write("rtl/bpu.sv", "`ifdef RAPT_BPU_DIRP_STATIC\n`endif\n")

    def write(self, path, text):
        (self.root / path).write_text(text)

    def preset(self, text):
        self.write("rtl/configs/test/rapt_config.svh", "`define RAPT_BPU_DIRP_STATIC\n" + text)

    def findings(self):
        return {(kind, name) for _, kind, name, _ in audit(self.root)}

    def test_conditional_and_define_body_are_uses(self):
        self.preset("`define RAPT_I_EXTENSION\n`define RAPT_SIZE 32\n"
                    "`ifdef RAPT_I_EXTENSION\n`define RAPT_REG_SIZE `RAPT_SIZE\n`endif\n")
        self.write("rtl/include/npc/values.svh", "localparam N = `RAPT_REG_SIZE;\n")
        self.assertEqual(self.findings(), set())

    def test_any_occurrence_rule_preserves_comment_references(self):
        self.preset("`define RAPT_DOCUMENTED 1\n// RAPT_DOCUMENTED is referenced here.\n")
        self.assertEqual(self.findings(), set())

    def test_self_guard_is_a_use(self):
        self.preset("`ifndef RAPT_KNOB\n`define RAPT_KNOB 1\n`endif\n")
        self.assertEqual(self.findings(), set())

    def test_audit_metadata_is_not_a_consumer(self):
        self.preset("`define RAPT_DEAD 1\n")
        self.write("verification/scripts/config_macro_optional.txt", "RAPT_DEAD # input declaration\n")
        self.write("verification/scripts/config_macro_pending.txt",
                   "default-w4 unused RAPT_DEAD # pending owner cleanup\n")
        self.assertIn(("unused", "RAPT_DEAD"), self.findings())

    def test_other_preset_declaration_is_not_a_use(self):
        self.preset("`define RAPT_DEAD 1\n")
        (self.root / "rtl/configs/other").mkdir()
        self.write("rtl/configs/other/rapt_config.svh", "`define RAPT_DEAD 2\n")
        self.assertIn(("unused", "RAPT_DEAD"), self.findings())

    def test_unknown_conditional_and_expansion_fail(self):
        self.write("rtl/typo.sv", "`ifdef RAPT_TYPO\nlocalparam N = `RAPT_MISSING;\n`endif\n")
        self.assertEqual(self.findings(), {("undefined", "RAPT_TYPO"),
                                          ("undefined", "RAPT_MISSING")})

    def test_nested_include_default_and_local_definition(self):
        self.write("rtl/include/npc/values.svh", "`define RAPT_DEFAULT 32\n")
        self.write("rtl/local.sv", "`define RAPT_LOCAL 2\nlocalparam N = `RAPT_LOCAL + `RAPT_DEFAULT;\n")
        self.assertEqual(self.findings(), set())

    def test_direction_must_be_exactly_one(self):
        self.write("rtl/configs/test/rapt_config.svh", "")
        self.assertIn(("direction", "none"), self.findings())
        self.preset("`define RAPT_BPU_DIRP_TAGE\n")
        self.assertTrue(any(kind == "direction" for kind, _ in self.findings()))

    def test_unknown_direction_is_not_silently_accepted(self):
        self.write("rtl/configs/test/rapt_config.svh", "`define RAPT_BPU_DIRP_UNKNOWN\n")
        self.write("rtl/bpu.sv", "`ifdef RAPT_BPU_DIRP_UNKNOWN\n`endif\n")
        self.assertIn(("direction", "RAPT_BPU_DIRP_UNKNOWN"), self.findings())


# --- test_paddr_config.py ---
ROOT = Path(__file__).resolve().parents[2]
PADDR_SCRIPT = ROOT / "sim/scripts/paddr_config.py"


class PaddrConfigTest(unittest.TestCase):
    @unittest.skipUnless(all(shutil.which(tool) for tool in
                             ("make", "dtc", "fdtget", "fdtput", "xxd")),
                         "device-tree tools required")
    def test_vector_mrom_isa_and_extensions_invalidate_together(self):
        with tempfile.TemporaryDirectory() as temporary:
            for xlen in (32, 64):
                baseline = None
                for enabled in (0, 1, 0):
                    with self.subTest(xlen=xlen, vector=enabled):
                        output = Path(temporary) / f"rv{xlen}"
                        command = ["make", "-s", "-C", str(ROOT / "sim/csrc/mem/mrom-data"),
                                   str(output / "dtb.c"), f"BUILD_DIR={output}",
                                   f"ISA64={int(xlen == 64)}", f"VECTOR={enabled}",
                                   f"DT_SOURCE=spike-rv{xlen}gc.dts"]
                        subprocess.run(command, capture_output=True, text=True, check=True)
                        def property_value(name):
                            return subprocess.check_output(
                                ["fdtget", "-t", "s", str(output / "raptor.dtb"),
                                 "/cpus/cpu@0", name], text=True).strip()
                        isa = property_value("riscv,isa")
                        extensions = property_value("riscv,isa-extensions").split()
                        # The 'v' in the rv32/rv64 prefix is not an extension.
                        letters = isa.split("_", 1)[0][4:]
                        self.assertEqual("v" in letters, bool(enabled))
                        self.assertEqual(extensions.count("v"), enabled)
                        other = (letters.replace("v", ""),
                                 set(extensions) - {"v"})
                        if baseline is None:
                            baseline = other
                        self.assertEqual(other, baseline)

    @unittest.skipUnless(all(shutil.which(tool) for tool in
                             ("make", "dtc", "fdtget", "fdtput", "xxd")),
                         "device-tree tools required")
    def test_vector_mrom_accepts_either_isa_binding(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            default = (ROOT / "linux/dts/spike-rv64gc.dts").read_text()
            for property_name, expected in (("riscv,isa", "rv64imafdcv_zicsr_zifencei_zicntr"),
                                            ("riscv,isa-extensions", "i m a f d c zicsr zifencei zicntr v")):
                with self.subTest(property_name=property_name):
                    removed = ("riscv,isa-extensions" if property_name == "riscv,isa"
                               else "riscv,isa")
                    dts = root / f"{property_name.replace(',', '-')}.dts"
                    dts.write_text("\n".join(line for line in default.splitlines()
                                             if not line.strip().startswith(f"{removed} =")))
                    output = root / "rom"
                    command = ["make", "-s", "-C", str(ROOT / "sim/csrc/mem/mrom-data"),
                               str(output / "dtb.c"), f"BUILD_DIR={output}",
                               "ISA64=1", "VECTOR=1", f"DT_SOURCE={dts}"]
                    subprocess.run(command, capture_output=True, text=True, check=True)
                    args = ["fdtget", "-d", "", "-t", "s", str(output / "raptor.dtb"),
                            "/cpus/cpu@0"]
                    value = subprocess.check_output(args + [property_name], text=True).strip()
                    self.assertEqual(value, expected)
                    self.assertEqual(subprocess.check_output(args + [removed], text=True).strip(), "")

    def test_vector_defaults_and_effective_overrides(self):
        presets = sorted((ROOT / "rtl/configs").glob("*/rapt_config.svh"))
        for preset in presets:
            for xlen in (32, 64):
                if xlen == 64 and preset.parent.name.startswith("chip32-"):
                    continue
                if xlen == 32 and preset.parent.name.startswith("chip64-"):
                    continue
                command = [sys.executable, str(PADDR_SCRIPT), "--features", "--config",
                           str(preset.parent), "--hdl", str(ROOT / "rtl"), "--"]
                if xlen == 64:
                    command.append("-DRAPT_RV64")
                with self.subTest(preset=preset.parent.name, xlen=xlen):
                    result = subprocess.run(command, capture_output=True, text=True, check=True)
                    fields = result.stdout.split()
                    expected = (preset.parent.name.startswith(("default", "chip64-"))
                                or preset.parent.name == "large")
                    self.assertEqual(list(map(int, fields[2:6])), [int(expected), 128, 64, 2])
                    required = {"b", "h", "zawrs", "zfa", "ssnpm", "smnpm", "svnapot",
                                "sscofpmf", "smstateen", "ssstateen", "shgatpa", "svvptc",
                                "zvbb", "zvfhmin", "zvkt", "zicclsm"}
                    advertised = set(fields[6].split(","))
                    if xlen == 64 and expected:
                        self.assertTrue(required <= advertised)
                        no_h = set(subprocess.check_output(
                            command + ["-DRAPT_NO_H_EXTENSION"], text=True).split()[6].split(","))
                        self.assertFalse(no_h & {"h", "shgatpa", "shvsatpa"})
                        self.assertTrue({"svnapot", "sscofpmf", "smstateen", "smnpm"} <= no_h)
                        user_only = set(subprocess.check_output(
                            command + ["-DRAPT_NO_RVA23S64"], text=True).split()[6].split(","))
                        self.assertFalse(user_only & {"h", "svnapot", "sscofpmf", "smstateen"})
                        self.assertTrue({"b", "zawrs", "zfa", "ssnpm", "zvbb"} <= user_only)
                        legacy = subprocess.check_output(command + ["-DRAPT_NO_RVA23U64"], text=True)
                        self.assertEqual(legacy.split()[2:], ["1", "128", "64", "2", "-"])
                    else:
                        self.assertEqual(advertised, {"-"})
                    if expected:
                        disabled = subprocess.run(command + ["-DRAPT_NO_VPU"],
                                                  capture_output=True, text=True, check=True)
                        self.assertEqual(disabled.stdout.split()[2], "0")
                        self.assertEqual(disabled.stdout.split()[6], "-")

    def widths(self, *flags, config="small-cache"):
        return subprocess.run([sys.executable, str(PADDR_SCRIPT), "--config",
                               str(ROOT / "rtl/configs" / config), "--hdl",
                               str(ROOT / "rtl"), "--", *flags],
                              capture_output=True, text=True)

    def test_default_and_wide_pa_presets(self):
        for config in ("default", "default-pa38"):
            for xlen in (32, 64):
                with self.subTest(config=config, xlen=xlen):
                    flags = ("-DRAPT_RV64",) if xlen == 64 else ()
                    result = self.widths(*flags, config=config)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    pa = 38 if config == "default-pa38" and xlen == 64 else 32
                    pmp = pa - 2 if xlen == 64 else 32
                    self.assertEqual(result.stdout.strip(), f"{pa} {pmp}")

    def test_every_supported_width(self):
        for pa in range(32, 39):
            with self.subTest(pa=pa):
                result = self.widths("-DRAPT_RV64", f"-DRAPT_PADDR_BITS={pa}")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), f"{pa} {pa - 2}")

    def test_selected_preset_value_and_command_line_override(self):
        with tempfile.TemporaryDirectory() as directory:
            config = (ROOT / "rtl/configs/small-cache/rapt_config.svh").read_text()
            config = config.replace("`define RAPT_PADDR_BITS 32", "`define RAPT_PADDR_BITS 38")
            (Path(directory) / "rapt_config.svh").write_text(config)
            result = self.widths("-DRAPT_RV64", config=directory)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "38 36")
            result = self.widths("-DRAPT_RV64", "-DRAPT_PADDR_BITS=34", config=directory)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "34 32")

    def test_invalid_widths_and_pmp_override(self):
        for flags in (("-DRAPT_RV64", "-DRAPT_PADDR_BITS=31"),
                      ("-DRAPT_RV64", "-DRAPT_PADDR_BITS=39"),
                      ("-DRAPT_PADDR_BITS=38",),
                      ("-DRAPT_RV64", "-DRAPT_PADDR_BITS=38", "-DRAPT_PMPADDR_BITS=30")):
            with self.subTest(flags=flags):
                result = self.widths(*flags)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("PA configuration error", result.stderr)

    def test_rv32_stays_32(self):
        result = self.widths()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "32 32")

    def test_sim_rejects_mismatched_reference(self):
        result = subprocess.run(["make", "-C", str(ROOT / "sim"), "-n", "nemu-reference",
                                 "VFLAGS=-DRAPT_RV64 -DRAPT_PADDR_BITS=38",
                                 "NEMU_REF_PMPADDR_BITS=30"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("NEMU PMP width mismatch", result.stderr)

    def test_rv64_entrypoints_preserve_pa_and_other_flags(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            calls = directory / "calls.jsonl"
            capture = directory / "make-capture"
            capture.write_text("#!/usr/bin/env python3\nimport json, sys\n"
                               f"with open({str(calls)!r}, 'a') as stream:\n"
                               "    stream.write(json.dumps(sys.argv[1:]) + '\\n')\n")
            capture.chmod(0o755)
            flags = "-DRAPT_RV64 -DRAPT_PADDR_BITS=38 -DRAPT_TLB_PLRU=1"
            for target in ("configure-rv64", "build-rv64", "run-rv64",
                           "build-rv64-linux", "build-nemu64-ref"):
                with self.subTest(target=target):
                    calls.write_text("")
                    result = subprocess.run(["make", "--no-print-directory", "-C", str(ROOT),
                                             "-o", "verilog", target, "MAKE=" + str(capture),
                                             "VFLAGS=" + flags, "RAPT_CONFIG=small-cache",
                                             "HDL_FORMAT_SOURCES=", "ALL_SV_FORMAT_SOURCES="],
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    invocations = [json.loads(line) for line in calls.read_text().splitlines()]
                    sim_calls = [args for args in invocations if str(ROOT / "sim") in args]
                    self.assertTrue(sim_calls)
                    for args in sim_calls:
                        actual = next(arg for arg in args if arg.startswith("VFLAGS="))
                        self.assertEqual(actual, "VFLAGS=" + flags)
                    if target == "build-nemu64-ref":
                        self.assertIn("nemu-reference", sim_calls[0])

    def test_reference_rejects_stale_generated_width(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            (directory / "include/generated").mkdir(parents=True)
            (directory / ".config").write_text("CONFIG_RV_PMPADDR_BITS=36\n")
            (directory / "include/generated/autoconf.h").write_text(
                "#define CONFIG_RV_PMPADDR_BITS 30\n")
            result = subprocess.run(["make", "-C", str(directory), "-f",
                                     str(ROOT / "nemu/scripts/reference.mk"), "reference-build",
                                     "-o", ".configured", "REF_DEFCONFIG=riscv64_ref_defconfig",
                                     "REF_PMPADDR_BITS=36", "REF_DIR=" + str(directory),
                                     "NEMU_HOME=" + str(ROOT / "nemu")],
                                    capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("NEMU PMP width mismatch", result.stdout)


# --- test_l1d_config_slices.py ---
@unittest.skipUnless(shutil.which("verilator"), "Verilator required")
class Rv32OnlyPresetTest(unittest.TestCase):
    def probe(self, source, rejected):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "rapt_config.svh"
            path.write_text(source)
            with contextlib.redirect_stderr(io.StringIO()):
                if rejected:
                    with self.assertRaises(SystemExit):
                        check_rv64_guard(path, "fixture is RV32 only")
                else:
                    check_rv64_guard(path, "fixture is RV32 only")

    def test_expected_rejection(self):
        source = '`ifdef RAPT_RV64\n`include "fixture is RV32 only"\n`endif\n'
        self.assertEqual(rv64_guard_include(source), "fixture is RV32 only")
        self.probe(source, rejected=False)

    def test_accepting_rv64_is_a_failure(self):
        self.probe('`define RAPT_XLEN 64\n', rejected=True)

    def test_other_errors_cannot_replace_the_guard(self):
        self.probe('`include "unrelated missing file"\n', rejected=True)

    def test_additional_errors_are_not_ignored(self):
        self.probe('`include "fixture is RV32 only"\n'
                   '`include "unrelated missing file"\n', rejected=True)


# --- test_fp_test_makefile.py ---
REPO = Path(__file__).resolve().parents[2]
FP = REPO / "app/tests/fp"


class FpMakefileTest(unittest.TestCase):
    def test_guest_sources_for_both_xlens(self):
        targets = ["arith", "fcsr", "d-arith", "double", "double-unaligned"]
        cases = ["arith", "fcsr", "rm-illegal", "fs", "fs-mem", "compressed-mem",
                 "d-arith", "minmax", "compare", "convert", "fma", "divsqrt"]
        targets += [name + "-spike" for name in cases]
        targets += ["npc-" + name for name in cases]
        env = {k: v for k, v in os.environ.items()
               if k not in ("MAKEFLAGS", "MFLAGS", "MAKELEVEL")}
        for xlen in (32, 64):
            for target in targets:
                with self.subTest(xlen=xlen, target=target):
                    result = subprocess.run(
                        ["make", "--no-print-directory", "-n", "-C", str(FP),
                         f"RAPTOR_HOME={REPO}", f"ISA=rv{xlen}", "MAKE=:", target],
                        env=env, text=True, capture_output=True, check=True)
                    lines = result.stdout.replace("\\\n", " ").splitlines()
                    compiles = [shlex.split(line) for line in lines
                                if line.startswith("riscv64-unknown-elf-gcc ")]
                    self.assertEqual(len(compiles), 1, result.stdout)
                    sources = [arg for arg in compiles[0] if arg.endswith(".S")]
                    self.assertEqual(len(sources), 1, result.stdout)
                    self.assertTrue((FP / sources[0]).is_file(), sources[0])
                    if target == "double":
                        self.assertEqual(sources, ["fp_d_arith.S"])
                        self.assertIn(f"-march=rv{xlen}imafdc", compiles[0])


# --- test_litex_sdcard_linux_override.py ---
LITEX_SCRIPT = Path(__file__).resolve().parents[2] / 'fpga/litex/scripts/patch_litex_sdcard_linux_override.py'
spec = importlib.util.spec_from_file_location('linux_bios_patch', LITEX_SCRIPT)
patch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patch)


class LinuxBiosOverrideTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.boot = self.root / 'litex/soc/software/bios/boot.c'
        self.boot.parent.mkdir(parents=True)
        self.original = '// keep local edits\n' + patch.INCLUDE_ANCHOR + '\n' + patch.BOOT_ANCHOR
        self.boot.write_text(self.original)
        (self.boot.parent / 'Makefile').write_text('# private package fixture\n')
        self.stage = self.root / 'stage.bin'
        self.stage.write_bytes(b'stage0-original')
        self.payload = self.root / 'payload.bin'
        self.payload.write_bytes(struct.pack('<III', patch.encode_lui_a1(0x100000),
                                            patch.RISCV_ADD_A0_A0_A1, patch.RISCV_RET))
        self.dtb = self.root / 'linux.dtb'
        self.set_dtb(b'small-cbom16')

    def set_dtb(self, body):
        # The embedder treats DTB contents as opaque bytes after its header checks.
        body = bytes(32) + body
        self.dtb.write_bytes(struct.pack('>II', patch.FDT_MAGIC, len(body) + 8) + body)

    def run_patch(self, output=None, dtb_offset='0x04000000'):
        command = [sys.executable, str(LITEX_SCRIPT), str(self.root), str(self.stage),
                   str(self.dtb), str(self.payload), '0x00100000', dtb_offset,
                   '0x83f00000', '0x80000000']
        if output is not None:
            command += ['--output-dir', str(output)]
        return subprocess.run(command, text=True, capture_output=True)

    def assert_embedded(self, source):
        self.assertIn(patch.c_array('raptor_linux_dtb', self.dtb.read_bytes()), source)
        self.assertIn(patch.c_array('raptor_linux_stage0', self.stage.read_bytes()), source)
        self.assertEqual(source.count(patch.PATCHED_BOOT), 1)
        self.assertIn('// keep local edits', source)

    def test_private_builds_keep_distinct_payloads_and_upstream_edits(self):
        small = self.root / 'small/bios-src'
        default = self.root / 'default/bios-src'
        self.assertEqual(self.run_patch(small).returncode, 0)
        small_source = (small / 'boot.c').read_text()
        self.assert_embedded(small_source)
        self.set_dtb(b'default-cbom64')
        self.stage.write_bytes(b'stage0-current')
        self.assertEqual(self.run_patch(default).returncode, 0)
        self.assert_embedded((default / 'boot.c').read_text())
        self.assertEqual((small / 'boot.c').read_text(), small_source)
        self.assertEqual(self.boot.read_text(), self.original)
        self.assertEqual((default / 'Makefile').read_text(), '# private package fixture\n')

    def test_refresh_legacy_patch_and_idempotent_regeneration(self):
        self.assertEqual(self.run_patch().returncode, 0)
        # Reproduce an older shared checkout with the previous marker format.
        self.boot.write_text(self.boot.read_text().replace(patch.END_MARKER, ''))
        self.set_dtb(b'default-cbom64')
        self.stage.write_bytes(b'new-stage0')
        self.assertEqual(self.run_patch(dtb_offset='0x02000000').returncode, 0)
        updated = self.boot.read_text()
        self.assert_embedded(updated)
        self.assertIn('MAIN_RAM_BASE_VA + 0x02000000UL', updated)
        self.assertEqual(self.run_patch(dtb_offset='0x02000000').returncode, 0)
        self.assertEqual(self.boot.read_text(), updated)

    def test_incomplete_patch_is_rejected_without_overwriting(self):
        broken = self.original + '\n/* ' + patch.MARKER + ' */\n'
        self.boot.write_text(broken)
        result = self.run_patch(self.root / 'candidate/bios-src')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.boot.read_text(), broken)
        self.assertFalse((self.root / 'candidate/bios-src').exists())

    def test_bios_changes_invalidate_bitstream_and_block_load(self):
        litex_dir = LITEX_SCRIPT.parent.parent
        makefile = self.root / 'build.mk'
        stamp = self.root / 'stamp'
        loaded = self.root / 'loaded'
        bitstream = self.root / 'image.bit'
        bitstream.write_bytes(b'old bitstream')
        makefile.write_text(f'''SHELL := /bin/bash
LITEX_DIR := {litex_dir}
LITEX_PATH := {self.root}
LITEX_CONFIG_PHASE := fpga
BOOT_MODE := bios
FPGA_BOARD := mlk_cu08_ku15p
VARIANT := linux32
RAPT_CONFIG := default
VIVADO_NO_TIMING_DRIVEN := 0
include {litex_dir}/mk/config.mk
include {litex_dir}/mk/recipes.mk
FPGA_STAMP := {stamp}
FPGA_BITSTREAM := {bitstream}
FPGA_LOAD_TOOL_CHECK := true
FPGA_LOAD_CMD := touch {loaded}
_run_litex_target = true
.PHONY: fingerprint
fingerprint:
\t@$(_FPGA_HASH_COMMAND)
''')

        def run(target):
            return subprocess.run(['make', '--no-print-directory', '-f',
                                   str(makefile), target], cwd=self.root,
                                  text=True, capture_output=True)

        def fingerprint():
            result = run('fingerprint')
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout.strip()

        original_hash = fingerprint()
        stamp.write_text(original_hash)
        result = run('fpga-load')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(loaded.exists())
        loaded.unlink()
        (self.boot.parent / 'main.c').write_text('// changed boot sequence\n')
        self.assertNotEqual(fingerprint(), original_hash)
        result = run('fpga-load')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Refusing to program', result.stdout)
        self.assertFalse(loaded.exists())

        stamp.write_text(fingerprint())
        result = run('fpga-gen')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(stamp.exists())
        self.assertTrue(bitstream.exists())
        self.assertNotEqual(run('fpga-load').returncode, 0)
        self.assertFalse(loaded.exists())

        # A failed rebuild must not leave the previous image marked current.
        stamp.write_text('stale')
        result = subprocess.run(
            ['make', '--no-print-directory', '-f', str(makefile), 'fpga-build',
             'FPGA_VENDOR=vivado', 'VIVADO=true', f'FPGA_DIR={self.root}',
             '_run_litex_target=false'], cwd=self.root,
            text=True, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(stamp.exists())
        self.assertTrue(bitstream.exists())


class SimulationCompileTests(unittest.TestCase):
    def test_compile_parallelism_is_bounded_and_independent_of_threads(self):
        directory = LITEX_SCRIPT.parent.parent
        def flags(*options):
            return subprocess.run(
                ['make', '-s', '-C', str(directory), 'show-sim-flags',
                 '--eval=show-sim-flags:;@echo $(_BASE_FLAGS)',
                 'RAPT_CONFIG=default', *options], capture_output=True, text=True)
        default = flags('NPROC=64')
        self.assertEqual(default.returncode, 0, default.stderr)
        self.assertIn('--jobs=4', default.stdout)
        limited = flags('SIM_JOBS=2', 'SIM_THREADS=1')
        self.assertEqual(limited.returncode, 0, limited.stderr)
        self.assertIn('--jobs=2', limited.stdout)
        self.assertIn('--threads=1', limited.stdout)
        for invalid in ('0', '', '-1', 'invalid'):
            self.assertNotEqual(flags(f'SIM_JOBS={invalid}').returncode, 0)

    def test_failed_build_cannot_publish_or_reuse_success_stamp(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            recipes = LITEX_SCRIPT.parent.parent / 'mk/recipes.mk'
            makefile = root / 'Makefile'
            makefile.write_text(f'''SHELL := /bin/bash
include {recipes}
.PHONY: compile
compile:
\t$(call _compile_if_needed,{root})
''')
            (root / 'sim.v').write_text('module sim; endmodule\n')
            (root / 'obj_dir').mkdir()
            binary = root / 'obj_dir/Vsim'
            binary.write_text('#!/bin/sh\nexit 0\n')
            binary.chmod(0o755)
            stamp = root / '.sim_v_hash'
            stamp.write_text('previous build')
            build = root / 'build_sim.sh'
            build.write_text('exit 143\n')

            def run():
                return subprocess.run(['make', '-s', '-f', str(makefile), 'compile'],
                                      cwd=root, capture_output=True, text=True)

            failed = run()
            self.assertNotEqual(failed.returncode, 0)
            self.assertFalse(stamp.exists())
            self.assertNotIn('compilation complete', failed.stdout)
            self.assertNotEqual(run().returncode, 0)
            build.write_text('echo built >> attempts\n')
            self.assertEqual(run().returncode, 0)
            self.assertTrue(stamp.exists())
            cached = run()
            self.assertEqual(cached.returncode, 0)
            self.assertIn('skipping compilation', cached.stdout)
            self.assertEqual((root / 'attempts').read_text(), 'built\n')
            binary.unlink()
            missing = run()
            self.assertNotEqual(missing.returncode, 0)
            self.assertFalse(stamp.exists())


if __name__ == "__main__":
    unittest.main()
