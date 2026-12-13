"""Shared constants for formal driver regression tests."""

import os
from pathlib import Path
import shutil

from yosys_common import ROOT

SCRIPTS = Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "verification/formal/abc-read-blif-compat.sh"
YOSYS = shutil.which(os.environ.get("RAPTOR_YOSYS_REAL", "yosys"))
TOOLS = ROOT / "third_party/oss-cad-suite/bin"
SMTBMC = TOOLS / "yosys-smtbmc"
