#!/usr/bin/env python3
"""Verify mainline ACT4 Sail version and apply binutils compatibility patch."""

from __future__ import annotations

import argparse
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo", required=True, type=Path)
    parser.add_argument("--sail-version", default="0.17.1")
    args = parser.parse_args()

    config_py = args.repo / "framework/src/act/config.py"
    expected = f'REQUIRED_SAIL_VERSION = "{args.sail_version}"'
    if not config_py.is_file():
        raise SystemExit(f"[act4-sail] missing upstream ACT4 config: {config_py}")
    if expected not in config_py.read_text(encoding="utf-8"):
        raise SystemExit(
            f"[act4-sail] upstream ACT4 does not match {expected}; "
            f"update SAIL_VERSION and Sail build to match mainline."
        )

    utils_h = args.repo / "tests/env/utils.h"
    if utils_h.exists():
        text = utils_h.read_text(encoding="utf-8")
        old_fencei = "#define RVTEST_FENCEI fence.i"
        new_fencei = "#define RVTEST_FENCEI .word 0x0000100f"
        if old_fencei in text:
            utils_h.write_text(text.replace(old_fencei, new_fencei, 1), encoding="utf-8")
            print(f"[act4-sail] patched {utils_h}")


if __name__ == "__main__":
    main()
