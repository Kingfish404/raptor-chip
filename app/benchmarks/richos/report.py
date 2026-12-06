#!/usr/bin/env python3
"""Aggregate rich-OS Linux benchmarks with frequency-normalized scoring.

Supports official kdlucas/byte-unixbench logs, Raptor sysio.elf logs, and
optional iperf3 (-J) / fio (--output-format=json) JSON reports. Produces
Markdown, CSV, and JSON scorecards normalizing FPGA clocks to per-GHz and
per-cycle metrics alongside published and measured reference baselines.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import re
from datetime import datetime, timezone
from pathlib import Path
from typing import Any


# Published and directly measured single-core UnixBench reference baselines.
UNIXBENCH_REFERENCES = [
    ("Sun SPARCstation 20-61 (UnixBench 10.0 baseline)", "SPARCv8", 0.060, 10.0),
    ("StarFive VisionFive 2 (SiFive U74, in-order, published)", "RV64GC", 1.500, 310.0),
    ("T-Head TH1520 (XuanTie C910, OoO, published)", "RV64GCV", 1.850, 340.0),
    ("SpacemiT X100 (K3 big core, RVA23 OoO, measured)", "RV64GCVH", 2.400, 627.7),
    ("Raspberry Pi 4 (ARM Cortex-A72, OoO, published)", "AArch64", 1.500, 493.0),
    ("Raspberry Pi 5 (ARM Cortex-A76, OoO, published)", "AArch64", 2.400, 1654.0),
    ("ARM Cortex-X925 (big core, ARMv9.2 OoO, measured)", "AArch64", 3.900, 2449.7),
    ("AMD EPYC 9255 (Zen 5, OoO, measured)", "x86_64", 4.317, 3150.0),
]

_UB_ROW_RE = re.compile(
    r"^(?P<name>[A-Za-z0-9\-/ ()]+?)\s+"
    r"(?P<baseline>[0-9]+(?:\.[0-9]+)?)\s+"
    r"(?P<result>[0-9]+(?:\.[0-9]+)?)\s+"
    r"(?P<index>[0-9]+(?:\.[0-9]+)?)\s*$"
)
_UB_TOTAL_RE = re.compile(
    r"System Benchmarks Index Score\s+(?P<score>[0-9]+(?:\.[0-9]+)?)"
)


def safe_div(num: float, den: float) -> float:
    return (num / den) if den > 0.0 else 0.0


def parse_kv_fields(line: str) -> dict[str, str]:
    fields: dict[str, str] = {}
    for token in line.strip().split()[1:]:
        if "=" in token:
            key, val = token.split("=", 1)
            fields[key] = val.rstrip(",")
    return fields


def as_float(val: Any, default: float = 0.0) -> float:
    try:
        return float(val)
    except (TypeError, ValueError):
        return default


def geometric_mean(values: list[float]) -> float:
    pos = [v for v in values if v > 0.0]
    return math.exp(sum(math.log(v) for v in pos) / len(pos)) if pos else 0.0


def parse_unixbench_log(path: Path, clock_mhz: float) -> dict[str, Any]:
    text = path.read_text(encoding="utf-8", errors="replace")
    ghz = clock_mhz / 1000.0
    tests: list[dict[str, Any]] = []
    in_table = False
    for raw in text.splitlines():
        line = raw.rstrip()
        if "System Benchmarks Index Values" in line:
            in_table = True
        elif in_table and "========" in line:
            in_table = False
        elif in_table:
            m = _UB_ROW_RE.match(line.strip())
            if m:
                idx = float(m.group("index"))
                tests.append({
                    "name": m.group("name").strip(),
                    "baseline": float(m.group("baseline")),
                    "result": float(m.group("result")),
                    "index": idx,
                    "index_per_ghz": safe_div(idx, ghz),
                })
    m_tot = _UB_TOTAL_RE.search(text)
    total_index = (
        float(m_tot.group("score")) if m_tot else geometric_mean([t["index"] for t in tests])
    )
    return {
        "source": str(path),
        "clock_mhz": clock_mhz,
        "system_index": total_index,
        "system_index_per_ghz": safe_div(total_index, ghz),
        "system_index_per_100mhz": safe_div(total_index, clock_mhz / 100.0),
        "tests": tests,
    }


def parse_sysio_log(path: Path, fallback_clock_mhz: float) -> dict[str, Any]:
    info: dict[str, str] = {}
    results: list[dict[str, Any]] = []
    scores: dict[str, dict[str, float]] = {}
    status = "UNKNOWN"
    str_keys = ("subsys", "name", "tag", "kind", "unit", "per_ghz_unit", "checksum")
    flt_keys = (
        "value", "per_ghz", "bytes_per_cycle", "cycles_per_op",
        "link_util_pct", "norm_index", "seconds",
    )
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if line.startswith("RSYSIO_INFO"):
            info.update(parse_kv_fields(line))
        elif line.startswith("RSYSIO_RESULT"):
            f = parse_kv_fields(line)
            row: dict[str, Any] = {k: f.get(k, "") for k in str_keys}
            row.update({k: as_float(f.get(k)) for k in flt_keys})
            results.append(row)
        elif line.startswith("RSYSIO_SCORE"):
            f = parse_kv_fields(line)
            scores[f.get("subsys", "unknown")] = {
                "norm_index_per_ghz": as_float(f.get("norm_index_per_ghz")),
                "raw_index": as_float(f.get("raw_index")),
            }
        elif line.startswith("RSYSIO_END"):
            status = parse_kv_fields(line).get("status", status)
    return {
        "source": str(path),
        "info": info,
        "clock_mhz": as_float(info.get("clock_mhz"), fallback_clock_mhz),
        "status": status,
        "results": results,
        "scores": scores,
    }


def parse_iperf3_json(
    path: Path, clock_mhz: float, link_mbps: float, tag: str = "iperf3"
) -> list[dict[str, Any]]:
    end = json.loads(path.read_text(encoding="utf-8")).get("end", {})
    ghz = clock_mhz / 1000.0
    rows: list[dict[str, Any]] = []
    for key, label in (("sum_sent", "iperf3_tcp_tx"), ("sum_received", "iperf3_tcp_rx")):
        sec = end.get(key)
        if not sec:
            continue
        bps = as_float(sec.get("bits_per_second"))
        mbps = bps / 1e6
        rows.append({
            "subsys": "net",
            "name": label,
            "tag": tag,
            "kind": "net_bw",
            "unit": "Mbps",
            "value": mbps,
            "per_ghz": safe_div(mbps, ghz),
            "per_ghz_unit": "Mbps/GHz",
            "cycles_per_op": safe_div(clock_mhz * 1e6, bps / 8.0),
            "link_util_pct": safe_div(100.0 * mbps, link_mbps),
            "norm_index": 0.0,
        })
    return rows


def parse_fio_json(path: Path, clock_mhz: float, tag: str = "fio") -> list[dict[str, Any]]:
    data = json.loads(path.read_text(encoding="utf-8"))
    ghz = clock_mhz / 1000.0
    rows: list[dict[str, Any]] = []
    for job in data.get("jobs", []):
        jname = job.get("jobname", "job")
        for op in ("read", "write"):
            blk = job.get(op, {})
            bw_bytes = as_float(blk.get("bw_bytes"))
            iops = as_float(blk.get("iops"))
            if bw_bytes <= 0.0 and iops <= 0.0:
                continue
            mib_s = bw_bytes / (1024.0 * 1024.0)
            rows.append({
                "subsys": "io",
                "name": f"fio_{jname}_{op}",
                "tag": tag,
                "kind": "bw",
                "unit": "MiB/s",
                "value": mib_s,
                "per_ghz": safe_div(mib_s, ghz),
                "per_ghz_unit": "MiB/s/GHz",
                "cycles_per_op": safe_div(clock_mhz * 1e6, iops),
                "iops": iops,
                "kiops_per_ghz": safe_div(iops / 1000.0, ghz),
                "norm_index": 0.0,
            })
    return rows


def build_report(
    target_name: str,
    clock_mhz: float,
    link_mbps: float,
    unixbench_logs: list[Path],
    sysio_logs: list[Path],
    iperf3_jsons: list[Path],
    fio_jsons: list[Path],
) -> dict[str, Any]:
    ub_runs = [parse_unixbench_log(p, clock_mhz) for p in unixbench_logs]
    sysio_runs = [parse_sysio_log(p, clock_mhz) for p in sysio_logs]
    all_rows: list[dict[str, Any]] = []
    subsys_indices: dict[str, list[float]] = {}
    for run in sysio_runs:
        all_rows.extend(run["results"])
        for sub, sc in run["scores"].items():
            if sub != "composite" and sc["norm_index_per_ghz"] > 0.0:
                subsys_indices.setdefault(sub, []).append(sc["norm_index_per_ghz"])
    for p in iperf3_jsons:
        all_rows.extend(parse_iperf3_json(p, clock_mhz, link_mbps))
    for p in fio_jsons:
        all_rows.extend(parse_fio_json(p, clock_mhz))

    subsys_summary = {sub: geometric_mean(vals) for sub, vals in sorted(subsys_indices.items())}
    return {
        "generated_utc": datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC"),
        "target": target_name,
        "clock_mhz": clock_mhz,
        "clock_ghz": clock_mhz / 1000.0,
        "link_mbps": link_mbps,
        "unixbench": ub_runs[0] if ub_runs else None,
        "unixbench_runs": ub_runs,
        "sysio_subsys_index_per_ghz": subsys_summary,
        "sysio_composite_index_per_ghz": geometric_mean(list(subsys_summary.values())),
        "sysio_results": all_rows,
    }


def _append_table(
    lines: list[str], headers: list[str], aligns: list[str], rows: list[list[str]]
) -> None:
    lines.append("| " + " | ".join(headers) + " |")
    lines.append("| " + " | ".join(aligns) + " |")
    for row in rows:
        lines.append("| " + " | ".join(row) + " |")
    lines.append("")


def render_markdown(report: dict[str, Any], compare: list[dict[str, Any]]) -> str:
    lines = [
        f"# Rich-OS Benchmark Report: {report['target']}",
        "",
        (
            f"- Generated: `{report['generated_utc']}` | "
            f"Core Clock: `{report['clock_mhz']:.2f} MHz` (`{report['clock_ghz']:.4f} GHz`) | "
            f"Nominal NIC Link: `{report['link_mbps']:.0f} Mbps`"
        ),
        "",
    ]

    ub = report.get("unixbench")
    if ub:
        lines += [
            "## 1. UnixBench (`kdlucas/byte-unixbench`) — Official & Per-GHz",
            "",
            (
                f"- **Official System Index**: `{ub['system_index']:.2f}` "
                "(SPARCstation 20-61 = `10.0`)"
            ),
            (
                "- **Frequency-Normalized Index / GHz**: "
                f"**`{ub['system_index_per_ghz']:.2f} / GHz`** "
                f"(`{ub['system_index_per_100mhz']:.2f} / 100 MHz`)"
            ),
            "",
        ]
        _append_table(
            lines,
            ["Sub-Test", "Raw Result", "Index", "Index / GHz"],
            ["---", "---:", "---:", "---:"],
            [
                [t["name"], f"{t['result']:.1f}", f"{t['index']:.1f}", f"{t['index_per_ghz']:.1f}"]
                for t in ub["tests"]
            ],
        )
        lines += ["### Cross-Architecture UnixBench Comparison (Frequency-Normalized)", ""]
        cmp_rows = [[
            f"**{report['target']}**", "RV64GCV", f"{report['clock_ghz']:.3f}",
            f"**{ub['system_index']:.2f}**", f"**{ub['system_index_per_ghz']:.1f}**",
        ]]
        for peer in compare:
            pub = peer.get("unixbench")
            if pub:
                cmp_rows.append([
                    f"{peer['target']} (measured peer)", "-", f"{peer['clock_ghz']:.3f}",
                    f"{pub['system_index']:.2f}", f"{pub['system_index_per_ghz']:.1f}",
                ])
        for plat, isa, ref_ghz, ref_idx in UNIXBENCH_REFERENCES:
            cmp_rows.append([
                plat, isa, f"{ref_ghz:.3f}", f"{ref_idx:.1f}", f"{ref_idx / ref_ghz:.1f}",
            ])
        _append_table(
            lines,
            ["Platform", "ISA", "Clock (GHz)", "Raw Index", "Index / GHz"],
            ["---", "---", "---:", "---:", "---:"],
            cmp_rows,
        )

    rows = report.get("sysio_results", [])
    if rows:
        lines += ["## 2. Rich-OS Memory, Storage/VFS, Network & Kernel IPC (`sysio`)", ""]
        if report["sysio_subsys_index_per_ghz"]:
            sub_rows = [
                [f"`{sub}`", f"**{val:.2f}**"]
                for sub, val in report["sysio_subsys_index_per_ghz"].items()
            ]
            sub_rows.append([
                "**`composite` (geomean)**",
                f"**{report['sysio_composite_index_per_ghz']:.2f}**",
            ])
            _append_table(
                lines,
                ["Subsystem", "Normalized Index / GHz (Ref 1 GHz = 100)"],
                ["---", "---:"],
                sub_rows,
            )
        _append_table(
            lines,
            ["Subsys", "Workload", "Target", "Raw Value", "Per-GHz / Cycle Metric",
             "Cycles/Op", "Link %"],
            ["---", "---", "---", "---:", "---:", "---:", "---:"],
            [
                [
                    r["subsys"], f"`{r['name']}`", r["tag"],
                    f"{r['value']:.2f} {r['unit']}",
                    f"{r['per_ghz']:.2f} {r['per_ghz_unit']}",
                    f"{r['cycles_per_op']:.2f}",
                    f"{r['link_util_pct']:.1f}%" if r.get("kind") == "net_bw" else "-",
                ]
                for r in rows
            ],
        )

    if compare and rows:
        lines += ["## 3. Normalized Peer Comparison (Measured SysIO)", ""]
        hdr = ["Workload (tag)", f"{report['target']} (norm)"] + [
            f"{peer['target']} (norm)" for peer in compare
        ]
        peer_maps = [
            {(r["subsys"], r["name"], r["tag"]): r for r in p.get("sysio_results", [])}
            for p in compare
        ]
        p_rows = []
        for r in rows:
            key = (r["subsys"], r["name"], r["tag"])
            vals = [f"`{r['name']}` ({r['tag']})", f"{r['per_ghz']:.2f} {r['per_ghz_unit']}"]
            for pm in peer_maps:
                pr = pm.get(key)
                vals.append(f"{pr['per_ghz']:.2f} {pr['per_ghz_unit']}" if pr else "-")
            p_rows.append(vals)
        _append_table(lines, hdr, ["---"] * len(hdr), p_rows)

    return "\n".join(lines)


def write_csv(path: Path, report: dict[str, Any]) -> None:
    cols = [
        "target", "clock_mhz", "suite", "subsys", "name", "tag",
        "value", "unit", "per_ghz", "per_ghz_unit", "cycles_per_op",
        "link_util_pct", "norm_index",
    ]
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8", newline="") as fh:
        w = csv.DictWriter(fh, fieldnames=cols)
        w.writeheader()
        ub = report.get("unixbench")
        if ub:
            for t in ub["tests"]:
                w.writerow({
                    "target": report["target"], "clock_mhz": report["clock_mhz"],
                    "suite": "unixbench", "subsys": "unixbench", "name": t["name"],
                    "tag": "os", "value": t["result"], "unit": "raw",
                    "per_ghz": f"{t['index_per_ghz']:.3f}", "per_ghz_unit": "index/GHz",
                    "cycles_per_op": "", "link_util_pct": "", "norm_index": f"{t['index']:.2f}",
                })
        for r in report.get("sysio_results", []):
            w.writerow({
                "target": report["target"], "clock_mhz": report["clock_mhz"],
                "suite": "sysio", "subsys": r["subsys"], "name": r["name"], "tag": r["tag"],
                "value": f"{r['value']:.4f}", "unit": r["unit"],
                "per_ghz": f"{r['per_ghz']:.4f}", "per_ghz_unit": r["per_ghz_unit"],
                "cycles_per_op": f"{r['cycles_per_op']:.4f}",
                "link_util_pct": f"{r.get('link_util_pct', 0.0):.2f}",
                "norm_index": f"{r.get('norm_index', 0.0):.2f}",
            })


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--target", default="Raptor-RV64", help="Board/platform label")
    ap.add_argument("--clock-mhz", type=float, default=50.0, help="Core clock in MHz")
    ap.add_argument("--link-mbps", type=float, default=1000.0, help="NIC link Mbps")
    for flag in ("--unixbench", "--sysio", "--iperf3", "--fio", "--compare"):
        ap.add_argument(flag, type=Path, action="append", default=[])
    for flag in ("--markdown", "--csv", "--json"):
        ap.add_argument(flag, type=Path, default=None)
    args = ap.parse_args(argv)

    report = build_report(
        target_name=args.target,
        clock_mhz=args.clock_mhz,
        link_mbps=args.link_mbps,
        unixbench_logs=args.unixbench,
        sysio_logs=args.sysio,
        iperf3_jsons=args.iperf3,
        fio_jsons=args.fio,
    )
    peers = [json.loads(p.read_text(encoding="utf-8")) for p in args.compare]
    md = render_markdown(report, peers)

    if args.markdown:
        args.markdown.parent.mkdir(parents=True, exist_ok=True)
        args.markdown.write_text(md, encoding="utf-8")
    if args.csv:
        write_csv(args.csv, report)
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if not (args.markdown or args.csv or args.json):
        print(md)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
