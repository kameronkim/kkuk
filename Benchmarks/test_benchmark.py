import argparse
import csv
import io
import json
from pathlib import Path
import os
import random
import subprocess
import sys
import tempfile
import unittest
import zipfile

import benchmark as bench


class BenchmarkTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.root = Path(self.temporary.name)

    def tearDown(self):
        self.temporary.cleanup()

    def testAutoAloneDoesNotScheduleAFixedComparison(self):
        self.assertEqual(bench.method_choices(["auto"], [64, 128, 256], 64), [("auto", 64)])

    def testMethodSweepIncludesExactlyOneAutomaticBaseline(self):
        self.assertEqual(bench.method_choices(["lzma2"], [128, 32, 128], 64),
                         [("lzma2", 32), ("lzma2", 64), ("lzma2", 128)])
        self.assertEqual(bench.method_choices(["ppmd16", "lzma2-lc4", "ppmd16"], [512], 32),
                         [("lzma2", 32), ("lzma2-lc4", 32), ("ppmd16", 32)])
        self.assertEqual(bench.method_choices(bench.METHODS, [64, 128], 64),
                         [("lzma2", 64), ("lzma2", 128)] + [(m, 64) for m in bench.METHODS[1:]])

    def testSavingsPairShuffledRowsByDatasetAndRepeat(self):
        def row(dataset, repeat, method, size):
            return dict(dataset=dataset, repeat=repeat, method=method, dictionary_mib=64,
                        is_current_preset=method == "lzma2", status="ok", archive_bytes=size)
        runs = [row("code", 1, "ppmd16", 60), row("zip", 1, "lzma2", 80),
                row("code", 2, "ppmd16", 60), row("code", 2, "lzma2", 60),
                row("zip", 1, "ppmd16", 100), row("code", 1, "lzma2", 100)]
        rows = list(bench.comparison_rows(runs, 2))
        trial = [r for r in rows if r["method"] == "ppmd16"]
        self.assertEqual([r["saved_bytes"] for r in trial], [40, -20, 0])
        self.assertEqual([r["saved_percent"] for r in trial], [40, -25, 0])
        self.assertEqual([r["method"] for r in rows if r["smallest_verified"]],
                         ["ppmd16", "lzma2", "lzma2"])

    def testAutoSavingsRequireMatchingStartingDictionary(self):
        base = dict(dataset="disk", repeat=1, method="lzma2", dictionary_mib=256,
                    is_current_preset=True, status="ok", archive_bytes=100)
        auto = dict(base, method="auto", is_current_preset=False, archive_bytes=60,
                    selected_dictionary_mib=512)
        rows = list(bench.comparison_rows([auto, base], 2))
        self.assertEqual(rows[0]["saved_percent"], 40)
        self.assertTrue(rows[0]["smallest_verified"])
        rows = list(bench.comparison_rows([dict(auto, dictionary_mib=512), base], 2))
        self.assertEqual(rows[0]["comparison_exclusion"], "different_starting_dictionary")
        self.assertIsNone(rows[0].get("saved_bytes"))
        self.assertIsNone(rows[0].get("smallest_verified"))
        self.assertTrue(rows[1]["smallest_verified"])

    def testUnverifiedOrMissingCandidatesDoNotWin(self):
        base = dict(dataset="docs", repeat=1, method="lzma2", dictionary_mib=64,
                    is_current_preset=True, status="ok", archive_bytes=100)
        trial = dict(base, method="ppmd16", dictionary_mib=None, is_current_preset=False, archive_bytes=70)
        for status in ("error", "incomplete", "timeout"):
            rows = list(bench.comparison_rows([base, dict(trial, status=status)], 2))
            self.assertIsNone(rows[0]["smallest_verified"])
            self.assertIsNone(rows[1]["saved_bytes"])
        skipped = "skipped_insufficient_memory"
        rows = list(bench.comparison_rows([base, dict(trial, status=skipped)], 2))
        self.assertTrue(rows[0]["smallest_verified"])
        self.assertIsNone(rows[1]["saved_percent"])
        for group in ([trial], [dict(base, status=skipped), trial], [dict(base, status="error"), trial]):
            for row in bench.comparison_rows(group, 2):
                self.assertIsNone(row["smallest_verified"])
                self.assertIsNone(row["saved_bytes"])
        self.assertIsNone(next(bench.comparison_rows([base], 2))["smallest_verified"])

    def testMacTimeUnitsAndSeparateFootprint(self):
        path = self.root / "time"
        path.write_text(" 1.25 real 0.99 user 0.10 sys\n 123456 maximum resident set size\n 222222 peak memory footprint\n")
        self.assertEqual(bench.time_metrics(path), {"compression_seconds": 1.25, "peak_rss_bytes": 123456, "peak_footprint_bytes": 222222})

    @unittest.skipUnless(sys.platform == "darwin" and os.environ.get("KKUK_7ZZ_PATH"),
                         "Requires the macOS benchmark worker and 7zz")
    def testTinyZipKeepsLongDistanceMatchInOneCompression(self):
        worker, _, _ = bench.compile_worker(self.root)
        source = self.root / "backup"
        source.mkdir()
        block = bytes(random.Random(42).choices(b"ABCDEFGHIJKLMNOPQRSTUVWXYZ", k=65536))
        with (source / "dump.txt").open("wb") as stream:
            stream.write(block)
            stream.seek(65 * 1048576)
            stream.write(block)
        with zipfile.ZipFile(source / "data.zip", "w") as archive:
            archive.writestr("data.txt", "hello")

        engine = Path(os.environ["KKUK_7ZZ_PATH"]).resolve()
        result = bench.execute([worker, "run", source, engine, "64", "auto"], 90)
        required = 1664 * 1048576
        if result["memory_budget_bytes"] < required:
            self.skipTest("128 MiB dictionary exceeds the live memory budget")
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["compression_runs"], 1)
        self.assertEqual(result["selected_dictionary_mib"], 128)
        self.assertLess(result["archive_bytes"], len(block))
        self.assertEqual(result["estimated_memory_bytes"], required)
        self.assertGreater(result["add_seconds"], 0)
        self.assertLessEqual(sum(result[k] for k in ("add_seconds", "rescan_seconds",
                                                   "listing_seconds", "verify_seconds")), result["elapsed_seconds"])

    def testWrappedRunRequiresExactlyOneCompleteReport(self):
        path = self.root / "compress.time"
        report = "0.25 real\n120 maximum resident set size\n60 peak memory footprint\n"
        for text in ["", report * 2, "1.00 real\n90 maximum resident set size\n"]:
            with self.subTest(text=text):
                path.write_text(text)
                row = dict(status="ok", options_sha256="test", **bench.time_metrics(path))
                bench.record_measurements(row, dict.fromkeys(bench.TIMINGS, 0.01), measure_memory=True)
                self.assertEqual(row["status"], "incomplete")

    def testMixedRunSumsTimeAndTakesTheLargerPeak(self):
        path = self.root / "compress.time"
        path.write_text("0.25 real\n120 maximum resident set size\n60 peak memory footprint\n"
                        "0.50 real\n90 maximum resident set size\n80 peak memory footprint\n")
        self.assertEqual(bench.time_metrics(path, 2),
                         dict(compression_seconds=0.75, peak_rss_bytes=120, peak_footprint_bytes=80))
        result = dict(compression_runs=2, selected_method="mixed", selected_model_mib=64, selected_order=10,
                      current_dictionary_mib=64, selected_dictionary_mib=128, archive_bytes=100)
        row = dict(method="auto")
        bench.record_selection(row, result)
        self.assertEqual(row["compression_runs"], 2)
        self.assertEqual(row["selected_order"], 10)
        for change in [dict(compression_runs=1), dict(selected_order=6), dict(selected_model_mib=None),
                       dict(selected_dictionary_mib=32)]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                bench.record_selection(row, {**result, **change})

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

    def testRestorationRequiresExactContentsAndCleansTemporaryOutput(self):
        source = self.root / "source"
        source.mkdir()
        (source / "empty").mkdir()
        (source / "file.txt").write_bytes(b"original")
        (source / "link").symlink_to("file.txt")
        expected, _ = bench.full_manifest(source)
        engine = self.root / "restore"
        engine.write_text('#!/bin/sh\ncp -R "$6" "${4#-o}/"\n')
        engine.chmod(0o700)
        bench.verify_restoration(engine, source, expected, self.root, 5)
        for mutation in ("contents", "target", "directory"):
            if mutation == "contents":
                (source / "file.txt").write_bytes(b"different")
            elif mutation == "target":
                (source / "file.txt").write_bytes(b"original")
                (source / "link").unlink()
                (source / "link").symlink_to("missing")
            else:
                (source / "link").unlink()
                (source / "link").symlink_to("file.txt")
                (source / "empty").rmdir()
            with self.assertRaisesRegex(ValueError, "Restored paths"):
                bench.verify_restoration(engine, source, expected, self.root, 5)
            self.assertFalse((self.root / "restored").exists())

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
        bench.record_measurements(row, result, measure_memory=True)
        self.assertEqual(row["status"], "ok")
        for key in bench.TIMINGS + bench.WRAPPED_METRICS:
            sample = dict(row)
            sample.pop(key)
            bench.record_measurements(sample, {k: v for k, v in result.items() if k != key}, measure_memory=True)
            self.assertEqual(sample["status"], "incomplete")
            self.assertIn(key, sample["error"])

    def testOneCommandWithConsistentMethodAndMemory(self):
        result = dict(compression_runs=1, selected_method="ppmd10-256", selected_model_mib=256,
                      current_dictionary_mib=64, archive_bytes=80)
        row = dict(method="auto")
        bench.record_selection(row, result)
        self.assertEqual(row["selected_model_mib"], 256)
        self.assertIsNone(row["selected_dictionary_mib"])
        for change in [dict(compression_runs=0), dict(compression_runs=2), dict(compression_runs=True),
                       dict(selected_method="unknown"), dict(selected_method="auto"), dict(selected_model_mib=64),
                       dict(selected_dictionary_mib=64), dict(archive_bytes=0), dict(archive_bytes=True)]:
            with self.subTest(change=change), self.assertRaises(ValueError):
                bench.record_selection(row, {**result, **change})
        with self.assertRaises(ValueError):
            bench.record_selection(dict(method="lzma2", dictionary_mib=64), result)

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
