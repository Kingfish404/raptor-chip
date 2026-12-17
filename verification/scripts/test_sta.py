#!/usr/bin/env python3


"""Consolidated unit tests for verification/scripts/test_sta.py."""


import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import shutil
import importlib.util
import json


# --- test_sta.py ---
RUNNER = Path(__file__).resolve().parents[2] / "sim/scripts/sta.py"


FAKE_MAKE = """.PHONY: sta sta-detail show
sta sta-detail show:
	@echo 'goal=$@ platform=$(PLATFORM) frequency=$(CLK_FREQ_MHZ) design=$(DESIGN)' \\
		'libs=[$(EXTRA_LIB_FILES)] blackboxes=[$(EXTRA_BLACKBOX_V_FILES)]' \\
		'abc=[$(ABC_SCRIPT)] report_only=[$(STA_REPORT_ONLY)] generic_abc=[$(SYNTH_GENERIC_ABC)]'
	@mkdir -p result/$(PLATFORM)-rapt-$(CLK_FREQ_MHZ)MHz
	@echo "$$FAKE_STA_MESSAGE" > result/$(PLATFORM)-rapt-$(CLK_FREQ_MHZ)MHz/sta.log
	@echo fixture > result/$(PLATFORM)-rapt-$(CLK_FREQ_MHZ)MHz/sta_detail.log
"""


class DffFlowTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="raptor-chip-dff-test-", dir="/tmp")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.backend = self.root / "backend"
        for directory in ("scripts", "third_party", "platforms/nangate45", "platforms/custom22"):
            (self.backend / directory).mkdir(parents=True, exist_ok=True)
        for platform in ("nangate45", "custom22"):
            (self.backend / "platforms" / platform / "platform.mk").touch()
        (self.backend / "Makefile").write_text(FAKE_MAKE)
        self.rtl = self.root / "rapt.sv"
        self.rtl.write_text("module rapt; endmodule\n")
        self.work = self.root / "work"

    def run_flow(self, *extra, **environment):
        return subprocess.run(
            [sys.executable, str(RUNNER), "--backend", str(self.backend),
             "--work-dir", str(self.work), "--rtl", str(self.rtl),
             "--platform", "nangate45", "--frequency", "50", *extra],
            env={**os.environ, **environment}, text=True, capture_output=True)

    def test_macro_inputs_and_outer_make_flags_are_not_inherited(self):
        result = self.run_flow(EXTRA_LIB_FILES="bad.lib", EXTRA_BLACKBOX_V_FILES="bad.v",
                               MAKEFLAGS="--invalid-outer-option")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("libs=[] blackboxes=[]", result.stdout)
        self.assertFalse((self.backend / "result").exists())
        self.assertTrue((self.work / "result/nangate45-rapt-50MHz/sta.log").is_file())
        self.assertEqual(self.run_flow().returncode, 0)  # reusable workspace

    def test_custom_platform_frequency_and_detail(self):
        result = self.run_flow("--platform", "custom22", "--frequency", "80", "--detail")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("goal=sta platform=custom22 frequency=80", result.stdout)
        self.assertIn("goal=sta-detail", result.stdout)
        self.assertLess(result.stdout.index("goal=sta "), result.stdout.index("goal=sta-detail"))

    def test_sram_requires_and_passes_explicit_libraries(self):
        self.assertNotEqual(self.run_flow("--memory", "sram").returncode, 0)
        lib = self.root / "macro.lib"
        lib.write_text("library(macro) {}\n")
        result = self.run_flow("--memory", "sram", "--lib", str(lib))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"libs=[{lib}] blackboxes=[]", result.stdout)
        self.assertNotEqual(self.run_flow("--memory", "dff", "--lib", str(lib)).returncode, 0)

    def test_unknown_platform_rejected_without_creating_workspace(self):
        result = self.run_flow("--platform", "missing")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.work.exists())

    def test_existing_workspace_files_preserved(self):
        self.work.mkdir()
        target = self.work / "Makefile"
        target.write_text("user content")
        self.assertNotEqual(self.run_flow().returncode, 0)
        self.assertEqual(target.read_text(), "user content")

    def test_opensta_error_with_zero_exit_is_failure(self):
        result = self.run_flow(FAKE_STA_MESSAGE="Error: deliberately failed timing setup")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("STA failed", result.stderr)

    def test_invalid_frequency_rejected(self):
        for frequency in ("0", "-1", "nan", "inf"):
            with self.subTest(frequency=frequency):
                self.assertNotEqual(self.run_flow("--frequency", frequency).returncode, 0)

    def test_fast_abc_no_generic_abc_and_report_only_controls(self):
        default = self.run_flow(
            STA_REPORT_ONLY="1", SYNTH_GENERIC_ABC="0", ABC_SCRIPT="stale"
        )
        self.assertEqual(default.returncode, 0, default.stdout + default.stderr)
        self.assertIn("abc=[] report_only=[] generic_abc=[]", default.stdout)
        fast = self.run_flow("--report-only", "--no-generic-abc", "--abc-script", "fast")
        self.assertEqual(fast.returncode, 0, fast.stdout + fast.stderr)
        self.assertIn("report_only=[1] generic_abc=[0]", fast.stdout)
        self.assertIn("abc=[+strash;&get,-n;&fraig,-x;", fast.stdout)
        wrapper = (self.work / "synth-scripts/yosys.tcl").read_text()
        self.assertIn("lappend args -noabc", wrapper)
        self.assertIn("lappend args -nofsm", wrapper)
        self.assertIn("proc insbuf {args}", wrapper)
        self.assertIn("yosys opt_clean", wrapper)
        self.assertIn("proc write_json {args} {}", wrapper)
        self.assertNotEqual(self.run_flow("--abc-script", "unknown").returncode, 0)


ROOT = Path(__file__).resolve().parents[2]


class StaEntrypointsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="rapt-sta-entry-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        for name in ("Makefile", "sim/Makefile", "sim/Kconfig", "sim/scripts/config.mk", "sim/scripts/build_cache.py", "sim/scripts/sta.py",
                     "synth/yosys/Makefile", "synth/yosys/fpga_eval.mk", "synth/modules.mk"):
            dest = self.root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, dest)
        for name in ("sim/.config", "sim/include/config/auto.conf",
                     "rtl/configs/default/rapt_config.svh", "tools/decodegen/Makefile"):
            self.file(name)
        (self.root / "tools/decodegen/src").mkdir()
        (self.root / "rtl/include").mkdir()
        for name in ("sim/csrc", "sim/rtl"):
            (self.root / name).mkdir()
        (self.root / "bin").mkdir()
        self.file("bin/yosys", "#!/bin/sh\nexit 0\n", executable=True)
        # Any accidental network/tool setup is a test failure, even if a caller
        # swallows that command's exit status and continues.
        for name in ("git", "cmake"):
            self.file(f"bin/{name}",
                      '#!/bin/sh\necho FORBIDDEN_TOOL_SETUP >&2\nexit 91\n', executable=True)
        self.flow = "third_party/yosys-opensta"
        self.sta = self.file(f"{self.flow}/third_party/OpenSTA/build/sta",
                             "#!/bin/sh\nexit 0\n", executable=True)
        for platform in ("nangate45", "sky130hd"):
            for name in ("config.tcl", "yosys_config.tcl"):
                self.file(f"{self.flow}/platforms/{platform}/{name}")
        for name in ("merged.lib", "NangateOpenCellLibrary_typical.lib"):
            self.file(f"{self.flow}/third_party/lib/nangate45/lib/{name}")
        self.file(f"{self.flow}/third_party/lib/sky130hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib")

    def file(self, name, contents="\n", executable=False):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        if executable:
            path.chmod(0o755)
        return path

    def run_check(self, *options, target="sta-deps"):
        env = os.environ.copy()
        for name in ("MAKEFLAGS", "MFLAGS", "MAKEOVERRIDES", "RAPTOR_HOME", "RAPT_CONFIG"):
            env.pop(name, None)
        env["PATH"] = str(self.root / "bin") + os.pathsep + env["PATH"]
        run = subprocess.run(["make", "-s", "-C", str(self.root / "sim"), target,
                              "LZ4_PREFIX=", *options], env=env, text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30)
        self.assertNotIn("FORBIDDEN_TOOL_SETUP", run.stdout)
        return run

    def test_ready_is_offline_and_strips_default_platform(self):
        run = self.run_check()
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertIn("tools and nangate45 libraries are ready", run.stdout)

    def test_sky130_name_translation(self):
        for platform in ("sky130hd", "sky130", " sky130 "):
            with self.subTest(platform=platform):
                run = self.run_check(f"STA_PLATFORM={platform}")
                self.assertEqual(run.returncode, 0, run.stdout)
                self.assertIn("tools and sky130 libraries are ready", run.stdout)

    def test_sky130_alias_reaches_sta_flow(self):
        self.file(f"{self.flow}/Makefile", FAKE_MAKE)
        self.file(f"{self.flow}/platforms/sky130hd/platform.mk")
        self.file(f"{self.flow}/scripts/.fixture")
        self.file("work/rtl/rapt_pack.sv", "module rapt; endmodule\n")
        # Skip elaboration only; exercise preflight, alias normalization and runner.
        run = self.run_check("STA_PLATFORM=sky130", "MEMORY=dff", "-o", "sta-check",
                             "STA_REPORT_ONLY=1", "SYNTH_GENERIC_ABC=0",
                             "SYNTH_ABC_SCRIPT=fast",
                             f"STA_WORK_DIR={self.root}/work", target="sta")
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertIn("goal=sta platform=sky130hd", run.stdout)
        self.assertIn("report_only=[1] generic_abc=[0]", run.stdout)
        self.assertIn("abc=[+strash;&get,-n;&fraig,-x;", run.stdout)

    def test_invalid_sta_speed_options_rejected(self):
        for bad in ("STA_REPORT_ONLY=2", "SYNTH_GENERIC_ABC=2", "SYNTH_ABC_SCRIPT=bogus"):
            with self.subTest(option=bad):
                run = self.run_check(bad)
                self.assertNotEqual(run.returncode, 0)

    def test_missing_sky130_config_is_not_masked_by_alias(self):
        (self.root / self.flow / "platforms/sky130hd/config.tcl").unlink()
        run = self.run_check("STA_PLATFORM=sky130")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("missing STA platform config for sky130hd", run.stdout)

    def test_missing_opensta_fails_with_setup_guidance(self):
        self.sta.unlink()
        run = self.run_check()
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("missing OpenSTA", run.stdout)
        self.assertIn("sta-setup", run.stdout)

    def test_missing_sta_lib_is_not_masked_by_synthesis_lib(self):
        (self.root / self.flow / "third_party/lib/nangate45/lib/NangateOpenCellLibrary_typical.lib").unlink()
        run = self.run_check()
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("missing NanGate45 STA Liberty", run.stdout)

    def test_missing_slang_fails_without_installing(self):
        self.file("bin/yosys", "#!/bin/sh\nexit 1\n", executable=True)
        run = self.run_check()
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("cannot load its slang frontend", run.stdout)


spec = importlib.util.spec_from_file_location('ppa_summary', ROOT / 'synth/yosys/scripts/summarize_ppa.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SummaryStatusTest(unittest.TestCase):
    def test_current_and_legacy_cell_count_formats(self):
        with tempfile.TemporaryDirectory() as tmp:
            stat=Path(tmp)/'top.stat.rpt'
            for line in ('123 cells\n','123 total cells\n'):
                stat.write_text(line)
                self.assertEqual(module.parse_stat(stat)[0],123)

    def test_no_fmax_inference_from_global_slack_or_legacy_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            (root/'top.stat.rpt').write_text('10 cells\n')
            (root/'sta.log').write_text('')
            summary=root/'top.sta_summary.rpt'
            summary.write_text('period_ns 10\nwns_ns 9\nperiod_min_ns 1\nfmax_mhz 1000\n')
            result=module.collect_module(root)
            self.assertIsNone(result['reg_setup_budget'])
            self.assertNotIn('fmax',result)
            summary.write_text('status ok\ntiming_schema 2\nreg_setup_budget_ns 1.25\n')
            self.assertEqual(module.collect_module(root)['reg_setup_budget'],'1.25')

    def test_incomplete_summary_rejects_existing_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp)
            (root/'top.stat.rpt').write_text('10 cells\n')
            (root/'sta.log').write_text('old successful log\n')
            summary=root/'top.sta_summary.rpt'
            summary.write_text('status incomplete\nwns_ns 9.0\n')
            self.assertEqual(module.collect_module(root),{'status':'invalid'})
            summary.write_text('status ok\nwns_ns 1.0\nperiod_ns 10\n')
            self.assertEqual(module.collect_module(root)['status'],'ok')


# --- test_sta_memory_collect.py ---
RUNNER = Path(__file__).resolve().parents[2] / "sim/scripts/sta.py"
SPEC = importlib.util.spec_from_file_location("sta_runner", RUNNER)
sta = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(sta)


class MemoryCollectTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.backend = self.root / "backend"
        self.work = self.root / "work"
        for name in ("scripts", "platforms/nangate45", "third_party"):
            (self.backend / name).mkdir(parents=True)
        (self.backend / "platforms/nangate45/platform.mk").touch()
        (self.backend / "Makefile").touch()
        self.script = self.backend / "scripts/yosys.tcl"
        self.script.write_text("yosys -import\nsynth -top memory_top -run begin\n")
        (self.backend / "scripts/ppa_summary.py").write_text("print('summary')\n")

    def test_isolated_adapter_preserves_backend_and_reuses_workspace(self):
        original = self.script.read_bytes()
        sta.prepare(self.backend, self.work, "nangate45")
        wrapper = self.work / "synth-scripts/yosys.tcl"
        self.assertEqual(wrapper.read_text(), sta.SYNTH_WRAPPER)
        timestamp = wrapper.stat().st_mtime_ns
        sta.prepare(self.backend, self.work, "nangate45")
        self.assertEqual(wrapper.stat().st_mtime_ns, timestamp)
        self.assertEqual(self.script.read_bytes(), original)
        self.assertEqual((self.work / "synth-scripts/ppa_summary.py").resolve(),
                         self.backend / "scripts/ppa_summary.py")

    def test_wrapper_symlink_is_not_overwritten(self):
        directory = self.work / "synth-scripts"
        directory.mkdir(parents=True)
        (directory / "yosys.tcl").symlink_to(self.script)
        original = self.script.read_bytes()
        with self.assertRaises(SystemExit):
            sta.prepare(self.backend, self.work, "nangate45")
        self.assertEqual(self.script.read_bytes(), original)

    @unittest.skipUnless(shutil.which("yosys"), "Yosys is not installed")
    def test_backend_reimport_still_collects_memory_before_synth(self):
        rtl = self.root / "memory.v"
        rtl.write_text("""module memory_top(input clock, enable,
    input [1:0] address, input [7:0] data, output [7:0] result);
  reg [7:0] memory [0:3];
  always @(posedge clock) if (enable) memory[address] <= data;
  assign result = memory[address];
endmodule
""")
        self.script.write_text(
            f"yosys -import\nyosys read_verilog {rtl}\nyosys proc\n"
            "synth -top memory_top -run begin\n"
            "yosys select -assert-none {t:$memrd*} {t:$memwr*} {t:$meminit*}\n"
            "yosys select -assert-count 1 {t:$mem_v2}\n"
            "yosys check -assert\n")
        (self.backend / "Makefile").write_text(
            ".PHONY: sta show\nsta:\n"
            '\tyosys -Q -T -p "tcl $(SCRIPT_DIR)/yosys.tcl"\n'
            "\tmkdir -p result/nangate45-rapt-50MHz\n"
            "\techo passed > result/nangate45-rapt-50MHz/sta.log\nshow:\n\t@:\n")
        result = subprocess.run(
            [sys.executable, str(RUNNER), "--backend", str(self.backend),
             "--work-dir", str(self.work), "--rtl", str(rtl),
             "--platform", "nangate45", "--frequency", "50"],
            capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertLess(result.stdout.index("Executing MEMORY_COLLECT"),
                        result.stdout.index("Executing SYNTH"))

    @unittest.skipUnless(shutil.which("yosys"), "Yosys is not installed")
    def test_coupled_fsms_skip_fsm_extract(self):
        rtl = self.root / "coupled_fsm.v"
        rtl.write_text("""module coupled_fsm(input clock, input go, output busy);
  reg [1:0] a = 2'd0;
  reg [1:0] b = 2'd0;
  always @(posedge clock) begin
    case (a)
      2'd0: if (go) a <= 2'd1;
      2'd1: a <= 2'd2;
      2'd2: if (b == 2'd2) a <= 2'd0;
      default: a <= 2'd0;
    endcase
  end
  always @(posedge clock) begin
    case (b)
      2'd0: if (a == 2'd2) b <= 2'd1;
      2'd1: b <= 2'd2;
      default: b <= 2'd0;
    endcase
  end
  assign busy = (a != 2'd0) || (b != 2'd0);
endmodule
""")
        self.script.write_text(
            f"yosys -import\nyosys read_verilog {rtl}\n"
            "synth -top coupled_fsm -noabc\n"
            "yosys select -assert-none {t:$fsm}\n"
            "yosys check -assert\n")
        (self.backend / "Makefile").write_text(
            ".PHONY: sta show\nsta:\n"
            '\tyosys -Q -T -p "tcl $(SCRIPT_DIR)/yosys.tcl"\n'
            "\tmkdir -p result/nangate45-rapt-50MHz\n"
            "\techo passed > result/nangate45-rapt-50MHz/sta.log\nshow:\n\t@:\n")
        result = subprocess.run(
            [sys.executable, str(RUNNER), "--backend", str(self.backend),
             "--work-dir", str(self.work), "--rtl", str(rtl),
             "--platform", "nangate45", "--frequency", "50"],
            capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("Executing FSM_EXTRACT", result.stdout)


# --- test_fpga_synth_options.py ---
ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "synth/yosys/scripts/fpga_synth.tcl"


class FpgaSynthOptionsTests(unittest.TestCase):
    def run_tcl(self, value):
        if not shutil.which("tclsh"):
            self.skipTest("tclsh required")
        with tempfile.TemporaryDirectory() as directory:
            env = dict(os.environ, FPGA_OUT=directory, FPGA_PERIOD="20", FPGA_IO_FRAC="0.2",
                       FPGA_THREADS="4", FPGA_PART="xcku15p-ffva1156-2-e", FPGA_CLOCK="clock",
                       FPGA_TOP="test_top", FPGA_SYNTH_DIRECTIVE="default", SYNTH_SCRIPT=str(SCRIPT))
            env.pop("FPGA_NO_TIMING_DRIVEN", None)
            if value is not None:
                env["FPGA_NO_TIMING_DRIVEN"] = value
            bootstrap = '''
proc unknown {args} { return {} }
proc synth_design {args} {
    puts [join $args "\\n"]
    exit 0
}
if {[catch {source $::env(SYNTH_SCRIPT)} message]} {
    puts stderr $message
    exit 1
}
'''
            result = subprocess.run(["tclsh"], input=bootstrap, text=True, env=env,
                                    capture_output=True, check=False)
            constraints = (Path(directory) / "module.xdc").read_text()
            return result, constraints

    def test_board_option_preserves_constraints_and_area_options(self):
        original_constraints = None
        for value in (None, "0", "1"):
            with self.subTest(value=value):
                result, constraints = self.run_tcl(value)
                self.assertEqual(result.returncode, 0, result.stderr)
                args = result.stdout.splitlines()
                self.assertEqual(args.count("-no_timing_driven"), int(value == "1"))
                self.assertEqual(args[args.index("-directive") + 1], "default")
                self.assertEqual(args[args.index("-resource_sharing") + 1], "off")
                self.assertIn("-no_lc", args)
                self.assertIn("-mode", args)
                self.assertIn("create_clock -name module_clock -period 20", constraints)
                self.assertIn("set_input_delay 4.0 -clock module_clock", constraints)
                self.assertIn("set_output_delay 4.0 -clock module_clock", constraints)
                if original_constraints is None:
                    original_constraints = constraints
                self.assertEqual(constraints, original_constraints)

    def test_tcl_rejects_invalid_option(self):
        result, _ = self.run_tcl("2")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("FPGA_NO_TIMING_DRIVEN must be 0 or 1", result.stderr)
        self.assertNotIn("out_of_context", result.stdout)

    def test_make_records_and_forwards_option(self):
        if not shutil.which("make"):
            self.skipTest("make required")
        for value in ("0", "1", "2"):
            with self.subTest(value=value):
                result = subprocess.run([
                    "make", "--no-print-directory", "-n", "-C", str(ROOT / "synth/yosys"),
                    "fpga-syn-locked", "SRAM_MODE=flops", "MODULE=lsu",
                    "RAPT_CONFIG=default-w4", "FPGA_NO_TIMING_DRIVEN=" + value,
                ], text=True, capture_output=True, check=False)
                if value == "2":
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("FPGA_NO_TIMING_DRIVEN must be 0 or 1", result.stderr)
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("'no_timing_driven=" + value + "'", result.stdout)
                    self.assertIn("FPGA_NO_TIMING_DRIVEN='" + value + "'", result.stdout)


# --- test_subsystem_build_cache.py ---
ROOT = Path(__file__).resolve().parents[2]


class SubsystemBuildCacheTest(unittest.TestCase):
    def test_all_scopes_track_xlen_config_defines_and_headers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            hdl = root / "rtl"
            (hdl / "include").mkdir(parents=True)
            for config in ("default", "default-l2"):
                directory = hdl / "configs" / config
                directory.mkdir(parents=True)
                (directory / "rapt_config.svh").write_text("// configuration\n")
            header = hdl / "include" / "rapt.svh"
            header.write_text("// common header\n")
            (hdl / "rapt_pkg.sv").write_text("package rapt_pkg; endpackage\n")
            calls = root / "calls.jsonl"
            compiler = root / "fake-verilator"
            compiler.write_text(
                "#!/usr/bin/env python3\n"
                "import json,sys\nfrom pathlib import Path\n"
                f"with Path({str(calls)!r}).open('a') as f: f.write(json.dumps(sys.argv[1:])+'\\n')\n"
                "args=sys.argv[1:]\n"
                "out=Path(args[args.index('--Mdir')+1])\n"
                "top=args[args.index('--top-module')+1]\n"
                "(out/('V'+top)).write_text('compiled')\n"
            )
            compiler.chmod(0o755)
            build = root / "build"
            targets = [str(build / scope / ("Vtb_" + top + "_trace"))
                       for scope, top in (("fe", "frontend"), ("mem", "memory"),
                                          ("be", "backend"))]

            def compile_scopes(config="default", xlen=32, defines=""):
                command = ["make", "--no-print-directory", "-C", str(ROOT / "verification/subsystem"),
                           *targets, f"BUILD_DIR={build}", f"HDL_HOME={hdl}",
                           f"VERILATOR={compiler}", f"CONFIG={config}", f"XLEN={xlen}",
                           f"EXTRA_DEFINES={defines}"]
                result = subprocess.run(command, text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                return [json.loads(line) for line in calls.read_text().splitlines()]

            self.assertEqual(len(compile_scopes()), 3)
            self.assertEqual(len(compile_scopes()), 3)
            records = compile_scopes(xlen=64)
            self.assertEqual(len(records), 6)
            self.assertTrue(all("-DRAPT_RV64" in args for args in records[-3:]))
            records = compile_scopes(xlen=64, defines="-DRAPT_FETCH_RESPONSE_STAGE=1")
            self.assertEqual(len(records), 9)
            self.assertTrue(all("-DRAPT_FETCH_RESPONSE_STAGE=1" in args for args in records[-3:]))
            records = compile_scopes(config="default-l2", xlen=64,
                                     defines="-DRAPT_FETCH_RESPONSE_STAGE=1")
            self.assertEqual(len(records), 12)
            self.assertTrue(all(f"-I{hdl}/configs/default-l2" in args for args in records[-3:]))
            # Set a newer timestamp deterministically, including on file systems
            # that round two quick writes to the same timestamp.
            newer = max(Path(target).stat().st_mtime_ns for target in targets) + 1
            header.write_text("// changed common header\n")
            os.utime(header, ns=(newer, newer))
            self.assertEqual(len(compile_scopes(config="default-l2", xlen=64,
                                               defines="-DRAPT_FETCH_RESPONSE_STAGE=1")), 15)


if __name__ == "__main__":
    unittest.main()
