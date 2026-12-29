"""Benchmark measurements survive the runner as per-test Bazel artifacts."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from build import benchmark_runner


class BenchmarkRunnerTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.output = Path(directory.name)

    def run_bench(self, kind, stdout, status=0):
        result = subprocess.CompletedProcess([], status, stdout, "")
        with (
            patch.dict(os.environ, TEST_UNDECLARED_OUTPUTS_DIR=str(self.output)),
            patch.object(sys, "argv", ["bench", "--binary", __file__, "--kind", kind]),
            patch.object(subprocess, "run", return_value=result),
        ):
            return benchmark_runner.main()

    def test_go_preserves_benchstat_input_and_reports_all_measurements(self):
        raw = (
            "goos: linux\n"
            "BenchmarkSort/small-2\t17\t13.75 ns/op\t5 MB/s\t8 B/op\t2 allocs/op\n"
            "BenchmarkSort/large-2\t3\t2.5e3 ns/op\t7 items/op\tNaN ratio\nPASS\n"
        )
        self.assertEqual(self.run_bench("go", raw), 0)
        self.assertEqual((self.output / "benchmark.txt").read_text(), raw)
        self.assertEqual(
            json.loads((self.output / "benchmark.json").read_text()),
            [
                {
                    "name": "BenchmarkSort/small-2",
                    "iterations": 17,
                    "metrics": {"ns/op": 13.75, "MB/s": 5, "B/op": 8, "allocs/op": 2},
                },
                {
                    "name": "BenchmarkSort/large-2",
                    "iterations": 3,
                    "metrics": {"ns/op": 2500, "items/op": 7},
                },
            ],
        )

    def test_plain_preserves_the_report_without_assuming_go_units(self):
        raw = "vectors processed in 3 ms\n"
        self.assertEqual(self.run_bench("plain", raw), 0)
        self.assertEqual((self.output / "benchmark.txt").read_text(), raw)
        self.assertFalse((self.output / "benchmark.json").exists())

    def test_empty_or_failed_runs_do_not_publish_measurements(self):
        self.assertEqual(self.run_bench("go", "PASS\n"), 1)
        self.assertEqual(self.run_bench("plain", "\n"), 1)
        self.assertEqual(self.run_bench("go", "BenchmarkSort 2 3 ns/op\n", 7), 7)
        self.assertEqual(list(self.output.iterdir()), [])

    def test_missing_artifact_directory_does_not_fail_a_valid_run(self):
        self.output.rmdir()
        self.assertEqual(self.run_bench("go", "BenchmarkSort 2 3 ns/op\n"), 0)


if __name__ == "__main__":
    unittest.main()
