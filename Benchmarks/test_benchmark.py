import argparse
import csv
import io
import json
from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

import benchmark as bench


class BenchmarkTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def testMacTimeUnitsAndSeparateFootprint(self):
        path = self.root / "time"
        path.write_text(" 1.25 real 0.99 user 0.10 sys\n 123456 maximum resident set size\n 222222 peak memory footprint\n")
        self.assertEqual(bench.time_metrics(path), {"compression_seconds": 1.25, "peak_rss_bytes": 123456, "peak_footprint_bytes": 222222})

    def testUnavailableMetricsAreNotGuessed(self):
        path = self.root / "missing"
        self.assertEqual(bench.time_metrics(path), {})
        path.write_text("time: measurement unavailable\n")
        self.assertEqual(bench.time_metrics(path), {})
        stream = io.StringIO(); writer = csv.DictWriter(stream, fieldnames=bench.FIELDS)
        writer.writeheader(); writer.writerow({"status": "skipped_insufficient_memory"})
        row = next(csv.DictReader(io.StringIO(stream.getvalue())))
        self.assertEqual(row["peak_rss_bytes"], "")
        self.assertEqual(row["archive_ratio"], "")

    def testOptionsAllowOnlyDictionaryAndOwnedTemporaryNameToDiffer(self):
        def fingerprint(name, dictionary, threads, temporary):
            path = self.root / name
            args = ["a", "-mx=9", "-md=%dm" % dictionary, "-mmt=%d" % threads,
                    "/stage/.kkuk-" + temporary + "/result.7z"]
            path.write_bytes(b"\0".join(x.encode() for x in args) + b"\0")
            return bench.option_fingerprint(path)
        a = fingerprint("a", 64, 2, "00000000-0000-0000-0000-000000000000")
        self.assertEqual(a, fingerprint("b", 128, 2, "11111111-1111-1111-1111-111111111111"))
        self.assertNotEqual(a, fingerprint("c", 128, 4, "11111111-1111-1111-1111-111111111111"))

    def testManifestHashesEntireContentsIncludingLastByte(self):
        path = self.root / "large.bin"; path.write_bytes(b"a" * 2_000_000)
        metadata = path.stat(); first = bench.full_manifest(path)[1]
        with path.open("r+b") as stream: stream.seek(-1, 2); stream.write(b"b")
        os.utime(path, ns=(metadata.st_atime_ns, metadata.st_mtime_ns))
        self.assertNotEqual(first, bench.full_manifest(path)[1])

    def testManifestDoesNotFollowSymbolicLinks(self):
        target = self.root / "target"; target.write_bytes(b"first")
        selected = self.root / "link"; selected.symlink_to(target)
        before = bench.full_manifest(selected)
        target.write_bytes(b"second")
        self.assertEqual(before, bench.full_manifest(selected))
        self.assertEqual(before[0][0]["type"], "symlink")

    def testOutputCannotBeInputOrExistingDirectory(self):
        source = self.root / "input"; source.mkdir()
        with self.assertRaises(ValueError): bench.validate_output(source / "results", [{"path": source}])
        with self.assertRaises(ValueError): bench.validate_output(source, [{"path": source}])
        bench.validate_output(self.root / "new-results", [{"path": source}])

    def testCleanupPreservesArchiveNamedInputAndDoesNotFollowOtherLinks(self):
        stage = self.root / "stage"; stage.mkdir()
        selected = stage / "source.7z"; selected.write_bytes(b"input must stay")
        (stage / "source.7z.7z").write_bytes(b"generated output")
        (stage / ".kkuk-owned").mkdir()
        outside = self.root / "outside"; outside.mkdir(); (outside / "keep").write_bytes(b"safe")
        (stage / "other-link").symlink_to(outside)
        bench.clear_run_artifacts(stage, selected)
        self.assertEqual(selected.read_bytes(), b"input must stay")
        self.assertEqual(list(stage.iterdir()), [selected])
        self.assertEqual((outside / "keep").read_bytes(), b"safe")

    def testFixturesAreDeterministicCompleteDatasets(self):
        outputs = [self.root / "a", self.root / "b"]
        for output in outputs:
            bench.fixtures(argparse.Namespace(output=output, mib=1, small_files=16, seed=42))
        suite = json.loads((outputs[0] / "suite.json").read_text())
        self.assertEqual(len(suite["datasets"]), 4)
        for entry in suite["datasets"]:
            a = bench.full_manifest(outputs[0] / entry["path"])
            b = bench.full_manifest(outputs[1] / entry["path"])
            self.assertEqual(a, b)
        self.assertEqual((outputs[0] / "single-large/large.bin").stat().st_size, 1024 * 1024)
        self.assertEqual(sum(p.stat().st_size for p in (outputs[0] / "many-small").iterdir()), 1024 * 1024)
        self.assertEqual(sum(p.stat().st_size for p in (outputs[0] / "similar-files").iterdir()), 1024 * 1024)

    def testCleanupRestoresOnlyStagedDirectoryAccess(self):
        stage = self.root / "stage"
        sub = stage / "read-only"
        sub.mkdir(parents=True)
        (sub / "item").write_text("copy")
        outside = self.root / "original"
        outside.mkdir()
        (outside / "item").write_text("preserve")
        (sub / "link").symlink_to(outside)
        outside.chmod(0o555)
        sub.chmod(0o555)
        bench.remove_stage(stage)
        self.assertFalse(stage.exists())
        self.assertEqual(outside.stat().st_mode & 0o777, 0o555)
        self.assertEqual((outside / "item").read_text(), "preserve")
        outside.chmod(0o755)

    def testIncompleteMeasurementIsDistinctFromZero(self):
        result = {key: 0.01 for key in bench.TIMINGS}
        row = dict(status="ok", compression_seconds=0.0, peak_rss_bytes=1,
                   peak_footprint_bytes=2, options_sha256="abc")
        bench.record_measurements(row, result)
        self.assertEqual(row["status"], "ok")
        for key in bench.REQUIRED:
            sample = dict(row)
            sample.pop(key)
            bench.record_measurements(sample, {k: v for k, v in result.items() if k != key})
            self.assertEqual(sample["status"], "incomplete")
            self.assertIn(key, sample["error"])

    def testTimeoutStopsSeparateEngineGroup(self):
        # Mimic the separate group created by Foundation Process on macOS.
        marker = self.root / "engine.pid"
        child = ("import os,signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                 f"open({str(marker)!r}, 'w').write(str(os.getpid())); time.sleep(10)")
        worker = ("import os,subprocess,sys; "
                  f"subprocess.run([sys.executable, '-c', {child!r}], preexec_fn=os.setpgrp)")
        with self.assertRaises(subprocess.TimeoutExpired):
            bench.execute([sys.executable, "-c", worker], 1)
        pid = int(marker.read_text())
        state = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "state="],
                               capture_output=True, text=True).stdout.strip()
        self.assertTrue(not state or state.startswith("Z"), state)

    def testTimeoutStopsOwnedWorker(self):
        with self.assertRaises(subprocess.TimeoutExpired):
            bench.execute([sys.executable, "-B", "-c", "import time; time.sleep(30)"], 0.05)

    def testWorkerJsonIsReadWithoutShellInterpolation(self):
        self.assertEqual(bench.execute([sys.executable, "-B", "-c", 'print(\'{"ok": true}\')'], 2), {"ok": True})


if __name__ == "__main__":
    unittest.main()
