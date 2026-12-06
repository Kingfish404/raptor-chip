#!/usr/bin/env python3
"""Unit tests for the rich-OS benchmark report & normalization pipeline."""

from __future__ import annotations

import json
from pathlib import Path
import tempfile
import unittest

import report


SAMPLE_UB = """\
   BYTE UNIX Benchmarks (Version 6.0.1)

System Benchmarks Index Values               BASELINE       RESULT    INDEX
Dhrystone 2 using register variables         116700.0    1625000.0    139.3
Double-Precision Whetstone                       55.0        310.0     56.4
Execl Throughput                                 43.0        110.0     25.6
File Copy 1024 bufsize 2000 maxblocks          3960.0      24000.0     60.6
File Copy 256 bufsize 500 maxblocks            1655.0       9000.0     54.4
File Copy 4096 bufsize 8000 maxblocks          5800.0      48000.0     82.8
Pipe Throughput                               12440.0      50000.0     40.2
Pipe-based Context Switching                   4000.0      10000.0     25.0
Process Creation                                126.0        252.0     20.0
Shell Scripts (1 concurrent)                     42.4        127.2     30.0
Shell Scripts (8 concurrent)                      6.0         18.0     30.0
System Call Overhead                          15000.0      60000.0     40.0
                                                                   ========
System Benchmarks Index Score                                          42.5
"""

SAMPLE_SYSIO = "\n".join([
    (
        "RSYSIO_INFO arch=riscv64 sys=Linux release=7.3.5 clock_mhz=50.00 "
        "link_mbps=100.0 suite=all io_label=tmpfs net_label=eth0"
    ),
    (
        "RSYSIO_RESULT subsys=mem name=stream_triad tag=dram kind=bw unit=MiB/s "
        "value=150.000 per_ghz=3000.000 per_ghz_unit=MiB/s/GHz "
        "bytes_per_cycle=3.1457 cycles_per_op=0.318 norm_index=292.97 "
        "seconds=0.2000 checksum=0x1"
    ),
    (
        "RSYSIO_RESULT subsys=net name=tcp_tx_stream tag=eth0 kind=net_bw unit=Mbps "
        "value=80.000 per_ghz=1600.000 per_ghz_unit=Mbps/GHz cycles_per_op=5.000 "
        "link_util_pct=80.00 norm_index=80.00 seconds=1.6000 checksum=0x2"
    ),
    "RSYSIO_SCORE subsys=mem norm_index_per_ghz=292.97 raw_index=14.65",
    "RSYSIO_SCORE subsys=net norm_index_per_ghz=80.00 raw_index=4.00",
    "RSYSIO_SCORE subsys=composite norm_index_per_ghz=153.09 raw_index=7.65",
    "RSYSIO_END status=PASS seconds=1.8000 sink=0x3",
    "",
])


class RichOsReportTest(unittest.TestCase):
    def test_unixbench_normalization(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "ub.log"
            p.write_text(SAMPLE_UB, encoding="utf-8")
            parsed = report.parse_unixbench_log(p, clock_mhz=50.0)
            self.assertEqual(len(parsed["tests"]), 12)
            self.assertAlmostEqual(parsed["system_index"], 42.5, places=2)
            self.assertAlmostEqual(parsed["system_index_per_ghz"], 850.0, places=2)
            self.assertAlmostEqual(parsed["system_index_per_100mhz"], 85.0, places=2)

    def test_sysio_and_optional_parsers(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            sp = root / "sysio.log"
            sp.write_text(SAMPLE_SYSIO, encoding="utf-8")
            ip = root / "iperf3.json"
            ip.write_text(json.dumps({
                "end": {
                    "sum_sent": {"bits_per_second": 94_000_000.0},
                    "sum_received": {"bits_per_second": 91_000_000.0},
                }
            }), encoding="utf-8")
            fp = root / "fio.json"
            fp.write_text(json.dumps({
                "jobs": [{
                    "jobname": "rand4k",
                    "read": {"bw_bytes": 16 * 1024 * 1024, "iops": 4096.0},
                    "write": {"bw_bytes": 0.0, "iops": 0.0},
                }]
            }), encoding="utf-8")
            ubp = root / "ub.log"
            ubp.write_text(SAMPLE_UB, encoding="utf-8")

            md_path = root / "out.md"
            csv_path = root / "out.csv"
            json_path = root / "out.json"
            rc = report.main([
                "--target", "KU15P-w4-l2-50MHz",
                "--clock-mhz", "50",
                "--link-mbps", "100",
                "--unixbench", str(ubp),
                "--sysio", str(sp),
                "--iperf3", str(ip),
                "--fio", str(fp),
                "--markdown", str(md_path),
                "--csv", str(csv_path),
                "--json", str(json_path),
            ])
            self.assertEqual(rc, 0)
            data = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual(len(data["sysio_results"]), 5)
            self.assertAlmostEqual(
                data["sysio_results"][2]["link_util_pct"], 94.0, places=1
            )
            self.assertAlmostEqual(
                data["sysio_results"][4]["kiops_per_ghz"], 81.92, places=2
            )
            md_text = md_path.read_text(encoding="utf-8")
            self.assertIn("850.0", md_text)
            self.assertIn("StarFive VisionFive 2", md_text)
            self.assertIn("iperf3_tcp_tx", md_text)
            self.assertIn("fio_rand4k_read", md_text)
            self.assertTrue(csv_path.read_text(encoding="utf-8").count("\n") >= 16)


if __name__ == "__main__":
    unittest.main()
