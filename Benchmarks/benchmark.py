#!/usr/bin/env python3
"""Full-input compression benchmark using Kkuk's archive pipeline.

macOS run: compiles the unchanged Kkuk/Core sources with BenchmarkWorker.swift.
ArchiveJob performs compression, 7zz t, exact path comparison and source rescan.
After timing, extract each archive and compare paths, file hashes and link targets.
Inputs are staged once, never written to in place. Allow space for the restored copy.
Each run archives the full input. Reported sizes are never extrapolated.

Fixtures and Python unit tests can run without macOS/7-Zip. Actual measurements
require macOS, Xcode command-line tools and the engine used by the app.
Results are synthetic-fixture-specific unless you supply real full datasets.

Examples:
  python3 Benchmarks/benchmark.py fixtures --output /tmp/kkuk-fixtures --mib 8 --include-ratio-fixtures
  python3 Benchmarks/benchmark.py run --suite /tmp/kkuk-fixtures/suite.json \
    --engine /path/to/7zz --dictionaries 32 64 128 256 --repeats 3 --output /tmp/kkuk-results
  python3 Benchmarks/benchmark.py run --dataset 'source=/path/to/folder' \
    --engine /path/to/7zz --methods ppmd16 lzma2-lc4 --output /tmp/source-results

results.csv: archive_ratio = archive_bytes/input_bytes; reduction_percent = (1-ratio)*100.
comparison.csv: saved_bytes = baseline_bytes - archive_bytes for each repeat.
saved_percent uses baseline_bytes as denominator. Negative savings mean growth.
The baseline (is_current_preset) is LZMA2 at the automatic dictionary size.
By default each dataset uses the app policy once. Use --repeats for repeated measurements.
Adding a fixed method includes an LZMA2 baseline for offline comparisons.
The selected method, dictionary or model size and add command count are recorded for each run.
add_seconds sums all add calls for one archive, including process launches.
Auto runs with a different starting dictionary are excluded from savings and winner comparisons.
By default 7zz runs directly. --measure-memory adds a wrapper for compression
time, peak memory and argument hashes. Compare timings only within the same mode.
Passing --dictionaries without --methods requests a fixed LZMA2 sweep.
Other LZMA2 variants, including delta-1 through delta-32, use the baseline dictionary.
PPMd requests a model limit (64 MiB, or 256 MiB for ppmd10-256).
Missing baselines, errors and incomplete runs suppress winner selection.
Over-budget fixed methods are skipped. Ties prefer the baseline.
Missing measurements stay empty. estimated_memory_bytes is the selected method's
conservative memory budget. peak_rss_bytes measures ONLY the 7zz
compression process via macOS /usr/bin/time -l (bytes); no sampling of memory.
elapsed_seconds includes compression + verification + rescan in ArchiveJob.
total_seconds starts before the initial scan and ends after archive publication.
scan_seconds, verify_seconds, listing_seconds and rescan_seconds are wall times.
listing_seconds includes path comparison. Incomplete rows fail the run and are
excluded from the success count. compression_seconds is time's wall time for the compression process alone.
Staging, hashing and compilation are outside elapsed_seconds. The input file
cache is uncontrolled/warmed by staging and hashing. Runs are serial and their
order is seeded/shuffled; repeat and compare individual rows, not assumed wins.
"""
import argparse
from collections import defaultdict
import csv
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
ALLOWED = (16, 32, 64, 128, 256, 512, 1024)
PPMD = {"ppmd6": 64, "ppmd10": 64, "ppmd10-256": 256, "ppmd16": 64}
DELTA = tuple(f"delta-{distance}" for distance in range(1, 33))
METHODS = ("lzma2", "lzma2-lc4", "lzma2-text", "lzma2-4byte", "lzma2-font", *DELTA, *PPMD, "auto")
TIMINGS = ["scan_seconds", "verify_seconds", "listing_seconds", "rescan_seconds",
           "add_seconds", "elapsed_seconds", "total_seconds"]
WRAPPED_METRICS = ["compression_seconds", "peak_rss_bytes", "peak_footprint_bytes", "options_sha256"]
IDENTITY = ["dataset", "category", "repeat", "order", "method", "dictionary_mib", "ppmd_memory_mib",
            "is_current_preset"]
FIELDS = [*IDENTITY,
          "current_dictionary_mib", "input_bytes", "file_count", "manifest_sha256",
          "selection_memory_budget_bytes", "run_memory_budget_bytes", "estimated_memory_bytes",
          "status", "archive_bytes", "archive_sha256", "archive_ratio", "reduction_percent", *TIMINGS,
          "compression_seconds", "peak_rss_bytes", "peak_footprint_bytes", "memory_method",
          "compression_runs", "selected_method", "selected_dictionary_mib", "selected_model_mib", "selected_order",
          "verification", "options_sha256", "error"]
COMPARISON_FIELDS = [*IDENTITY, "status", "comparison_exclusion", "archive_bytes", "archive_sha256", "baseline_bytes",
                     "saved_bytes", "saved_percent", "smallest_verified"]


def method_choices(methods, dictionaries, current):
    if set(methods) == {"auto"}:
        return [("auto", current)]
    sizes = {current}
    if "lzma2" in methods:
        sizes.update(dictionaries)
    return ([("lzma2", size) for size in sorted(sizes)] +
            [(method, current) for method in METHODS if method != "lzma2" and method in methods])


def comparison_rows(rows, expected_count):
    # Seeded runs may see the baseline last. Never borrow one from another repeat.
    groups = defaultdict(list)
    for row in rows:
        groups[row["dataset"], row["repeat"]].append(row)
    for group in groups.values():
        valid = [row for row in group if row["status"] == "ok"]
        baseline = next((row for row in valid if row["is_current_preset"]), None)

        def changed_preset(row):
            return (baseline is not None and row["method"] == "auto" and row["status"] == "ok"
                    and row["dictionary_mib"] != baseline["dictionary_mib"])

        complete = len(group) == expected_count and all(
            row["status"] in ("ok", "skipped_insufficient_memory") for row in group)
        winner = None
        if baseline and complete:
            winner = min((row for row in valid if not changed_preset(row)),
                         key=lambda row: (row["archive_bytes"], not row["is_current_preset"],
                                          row["method"], row["dictionary_mib"] or 0))
        for row in group:
            result = {field: row.get(field) for field in COMPARISON_FIELDS}
            if changed_preset(row):
                result["comparison_exclusion"] = "different_starting_dictionary"
            elif baseline and row["status"] == "ok":
                size = baseline["archive_bytes"]
                saved = size - row["archive_bytes"]
                result.update(baseline_bytes=size, saved_bytes=saved,
                              saved_percent=100 * saved / size if size else None,
                              smallest_verified=row is winner if winner else None)
            yield result


def write_json(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def digest_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def full_manifest(path):
    """Hash every regular byte without following links; include archive metadata."""
    entries = []
    def visit(item, relative):
        metadata = item.lstat()
        entry = {"path": relative, "mode": stat.S_IMODE(metadata.st_mode), "mtime_ns": metadata.st_mtime_ns}
        if stat.S_ISLNK(metadata.st_mode):
            entry.update(type="symlink", target=os.readlink(item))
        elif stat.S_ISDIR(metadata.st_mode):
            entry["type"] = "directory"
        elif stat.S_ISREG(metadata.st_mode):
            entry.update(type="file", size=metadata.st_size, sha256=digest_file(item))
        else:
            raise ValueError("Staged input contains an unsupported entry")
        entries.append(entry)
        if entry["type"] == "directory":
            for child in sorted(item.iterdir(), key=lambda p: p.name):
                visit(child, relative + "/" + child.name)
    visit(path, path.name)
    encoded = json.dumps(entries, ensure_ascii=False, sort_keys=True).encode("utf-8")
    return entries, hashlib.sha256(encoded).hexdigest()


def payload(entries):
    # 7z timestamp precision differs from the source. Check exact names, types,
    # empty directories, symbolic-link targets and every regular-file byte.
    return [(e["path"], e["type"], e.get("target"), e.get("sha256")) for e in entries]


def verify_restoration(engine, archive, expected, run, timeout):
    restored = run / "restored"
    restored.mkdir(mode=0o700)
    try:
        result = subprocess.run([engine, "x", "-y", "-spd", "-o" + str(restored), "--", archive],
                                timeout=timeout, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.PIPE)
        if result.returncode:
            raise ValueError("7zz extraction failed: " + result.stderr[-1000:].decode(errors="replace"))
        roots = list(restored.iterdir())
        if len(roots) != 1 or payload(full_manifest(roots[0])[0]) != payload(expected):
            raise ValueError("Restored paths, file contents or link targets differ from staged input")
    except OSError as error:
        raise ValueError(f"Cannot verify restored archive: {error}") from error
    finally:
        remove_stage(restored)


def time_metrics(path, runs=1):
    if not path.exists():
        return {}
    text = path.read_text(encoding="utf-8", errors="replace")
    # time -la appends one report per 7zz add. A partial report cannot establish a peak.
    reports = re.split(r"(?m)(?=^[ \t]*[0-9.]+[ \t]+real\b)", text)[1:]
    if not reports or len(reports) != runs:
        return {}
    values = {}
    for field, expression, conversion in [
        ("compression_seconds", r"^\s*([0-9.]+)\s+real\b", float),
        ("peak_rss_bytes", r"^\s*(\d+)\s+maximum resident set size\s*$", int),
        ("peak_footprint_bytes", r"^\s*(\d+)\s+peak memory footprint\s*$", int),
    ]:
        matches = [re.findall(expression, report, re.MULTILINE) for report in reports]
        if all(len(match) == 1 for match in matches):
            aggregate = sum if field == "compression_seconds" else max
            values[field] = aggregate(conversion(match[0]) for match in matches)
    return values


def option_fingerprint(path):
    if not path.exists():
        return None
    args = [part.decode("utf-8") for part in path.read_bytes().split(b"\0") if part]
    normalized = ["-md=<dictionary>" if arg.startswith("-md=") else
                  re.sub(r"\.kkuk-[0-9A-Fa-f-]{36}", ".kkuk-<temporary>", arg) for arg in args]
    return hashlib.sha256(json.dumps(normalized, ensure_ascii=False).encode()).hexdigest()


def session_members(session):
    # Foundation Process may put time and 7zz in a different process group.
    # Only target live members of the session created by this invocation.
    listing = subprocess.check_output(["/bin/ps", "-axo", "pid=,state="], text=True)
    for line in listing.splitlines():
        pid, state = line.split()[:2]
        if state.startswith("Z"):
            continue
        try:
            if os.getsid(int(pid)) == session:
                yield int(pid)
        except (ProcessLookupError, PermissionError):
            continue


def stop_worker(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    deadline = time.monotonic() + 5
    while True:
        process.poll()
        members = list(session_members(process.pid))
        if not members:
            break
        if time.monotonic() >= deadline:
            raise OSError("Could not confirm benchmark session termination")
        for pid in members:
            try:
                if os.getsid(pid) == process.pid:
                    os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        time.sleep(0.05)
    process.communicate(timeout=5)


def execute(command, timeout):
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, start_new_session=True)
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except (subprocess.TimeoutExpired, KeyboardInterrupt):
        stop_worker(process)
        raise
    if process.returncode:
        raise RuntimeError((stderr or stdout)[-2000:])
    return json.loads(stdout)


def remove_stage(stage):
    # Staging preserves directory permissions. Only relax owned directory
    # copies for removal. Never chmod regular files or follow a staged link.
    for directory, _, _ in os.walk(stage, topdown=True, followlinks=False):
        os.chmod(directory, 0o700, follow_symlinks=False)
    shutil.rmtree(stage)


def record_selection(row, result):
    selected = result.get("selected_method")
    size = result.get("archive_bytes")
    if type(size) is not int or size <= 0:
        raise ValueError("Invalid archive size")
    runs = result.get("compression_runs")
    mixed = selected == "mixed"
    if type(runs) is not int or runs != (2 if mixed else 1):
        raise ValueError("Unexpected number of compression commands")
    if selected not in (*METHODS, "mixed") or selected == "auto" or row["method"] not in ("auto", selected):
        raise ValueError("Unexpected compression method")
    dictionary = result.get("selected_dictionary_mib")
    model = result.get("selected_model_mib")
    if mixed:
        order = result.get("selected_order")
        if (row["method"] != "auto" or type(order) is not int or order not in (10, 16)
                or model != PPMD[f"ppmd{order}"]
                or dictionary not in ALLOWED or dictionary < 64):
            raise ValueError("Unexpected mixed settings")
    elif selected in PPMD:
        if model != PPMD[selected] or dictionary is not None:
            raise ValueError("Unexpected PPMd settings")
    elif model is not None or dictionary not in ALLOWED or (row["method"] != "auto" and dictionary != row["dictionary_mib"]):
        raise ValueError("Unexpected LZMA2 settings")
    if row["method"] == "auto":
        row["dictionary_mib"] = result["current_dictionary_mib"]
    row.update(compression_runs=runs, selected_method=selected, selected_dictionary_mib=dictionary,
               selected_model_mib=model, selected_order=result.get("selected_order"))


def record_measurements(row, result, measure_memory=False):
    row.update({key: result.get(key) for key in TIMINGS})
    required = TIMINGS + WRAPPED_METRICS if measure_memory else TIMINGS
    missing = [key for key in required if row.get(key) is None]
    if missing:
        row.update(status="incomplete", error="Missing measurements: " + ", ".join(missing))


def clear_run_artifacts(stage, selected):
    # This directory is exclusively owned by this benchmark. Preserve its selected
    # input even when that input itself is named *.7z or .kkuk-*.
    for leftover in stage.iterdir():
        if leftover == selected: continue
        if leftover.is_dir() and not leftover.is_symlink(): shutil.rmtree(leftover)
        else: leftover.unlink()


def compile_worker(output):
    sources = sorted((ROOT / "Kkuk/Core").glob("*.swift")) + [ROOT / "Benchmarks/BenchmarkWorker.swift"]
    version = subprocess.check_output(["xcrun", "swiftc", "--version"], text=True, stderr=subprocess.STDOUT)
    flags = ["-O", "-parse-as-library"]
    digest = hashlib.sha256((version + json.dumps(flags)).encode())
    for source in sources:
        digest.update(source.name.encode()); digest.update(source.read_bytes())
    build = ROOT / ".build/preset-benchmark"; build.mkdir(parents=True, exist_ok=True)
    worker = build / ("worker-" + digest.hexdigest()[:16])
    if not worker.exists():
        with (output / "build.log").open("w") as log:
            subprocess.run(["xcrun", "swiftc", *flags, "-module-cache-path", str(build / "module-cache"),
                            *map(str, sources), "-o", str(worker)], stdout=log, stderr=log, check=True)
    return worker, digest.hexdigest(), version


def wrapper(engine, folder):
    script = folder / "engine"
    # Only fixed owned paths are interpolated; user engine arguments stay "$@".
    lines = ["#!/bin/sh", 'case "$1" in']
    for phase, name in [("a", "compress"), ("t", "verify"), ("l", "list")]:
        lines.append(phase + ") report=" + shlex.quote(str(folder / (name + ".time"))) +
                     "; arguments=" + shlex.quote(str(folder / (name + ".argv"))) + ";;")
    lines += ['*) exit 64;;', "esac", 'printf \'%s\\0\' "$@" >> "$arguments"',
              'exec /usr/bin/time -la -o "$report" ' + shlex.quote(str(engine)) + ' "$@"']
    script.write_text("\n".join(lines) + "\n"); script.chmod(0o700)
    return script


def relative_input(value, base):
    path = Path(value).expanduser()
    return Path(os.path.abspath(base / path)) if not path.is_absolute() else path


def datasets_for(args):
    datasets = []
    if args.suite:
        suite = args.suite.resolve()
        for entry in json.loads(suite.read_text())["datasets"]:
            datasets.append({**entry, "path": relative_input(entry["path"], suite.parent)})
    for raw in args.dataset:
        label, separator, path = raw.partition("=")
        if not separator or not label or not path:
            raise ValueError("--dataset must be CATEGORY=PATH")
        datasets.append({"name": label, "category": label, "path": relative_input(path, Path.cwd())})
    if not datasets or len({entry["name"] for entry in datasets}) != len(datasets):
        raise ValueError("Supply nonempty datasets with unique names")
    return datasets


def validate_output(output, datasets):
    output = output.resolve()
    if output.exists():
        raise ValueError("Output must be a new directory; existing results are never overwritten")
    for entry in datasets:
        source = entry["path"].resolve()
        if output == source or source in output.parents or output in source.parents:
            raise ValueError("Output must be outside every input")


def benchmark(args):
    if sys.platform != "darwin":
        raise ValueError("Real runs require macOS; fixtures and Python tests do not")
    if args.repeats < 1 or args.timeout <= 0:
        raise ValueError("Repeats and timeout must be positive")
    if args.methods is None:
        args.methods = ["lzma2"] if args.dictionaries else ["auto"]
    if not set(args.dictionaries).issubset(ALLOWED):
        raise ValueError("Dictionaries must be powers of two from 16 to 1024 MiB")
    datasets = datasets_for(args)
    output = args.output.resolve()
    validate_output(output, datasets)
    engine = args.engine.expanduser().resolve(strict=True)
    if not os.access(engine, os.X_OK):
        raise ValueError("Engine is not executable")
    output.mkdir(parents=True, mode=0o700)
    worker, source_hash, swift = compile_worker(output)
    engine_env = {"LC_ALL": "en_US.UTF-8", "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                  "HOME": str(Path.home()), "TMPDIR": tempfile.gettempdir()}
    banner = subprocess.check_output([str(engine), "i"], text=True, env=engine_env)
    shutil.copyfile(Path(__file__), output / "driver_snapshot.py")
    shutil.copyfile(ROOT / "Benchmarks/BenchmarkWorker.swift", output / "worker_snapshot.swift")
    (output / "engine-info.txt").write_text(banner)
    try:
        commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, stderr=subprocess.DEVNULL).strip()
    except subprocess.CalledProcessError:
        commit = None
    write_json(output / "environment.json", {"os": platform.platform(), "machine": platform.machine(),
        "python": sys.version, "swift": swift, "swift_optimization": "-O", "source_commit": commit, "driver_sha256": digest_file(Path(__file__)), "build_fingerprint_sha256": source_hash,
        "engine": str(engine), "engine_sha256": digest_file(engine), "engine_banner": banner.splitlines()[:4],
        "methods": args.methods, "dictionaries_mib": args.dictionaries if "lzma2" in args.methods else [],
        "repeats": args.repeats, "order_seed": args.seed,
        "timeout_seconds_per_run": args.timeout, "archives_retained": args.keep_archives,
        "baseline_policy": "Fixed LZMA2 uses the staging preset; auto selects again at execution",
        "source_files_sha256": {str(p.relative_to(ROOT)): digest_file(p) for p in
                                 sorted((ROOT / "Kkuk/Core").glob("*.swift")) + [ROOT / "Benchmarks/BenchmarkWorker.swift"]},
        "memory_method": "macOS time -l maximum resident set size, bytes, 7zz compression process only" if args.measure_memory else None,
        "cache_policy": "Uncontrolled warm file cache; complete staging/hashing precede serial seeded/shuffled runs",
        "total_scope": "Initial scan through publication including memory checks, excluding staging/hash/build",
        "elapsed_scope": "ArchiveJob compression + test + path comparison + source rescan; no staging/hash/build",
        "limitations": "Synthetic fixture results are not representative of all inputs; missing metrics are not estimates"})
    all_rows = []
    with (output / "results.csv").open("w", newline="", encoding="utf-8") as stream, \
            (output / "comparison.csv").open("w", newline="", encoding="utf-8") as comparison:
        writer = csv.DictWriter(stream, fieldnames=FIELDS); writer.writeheader(); stream.flush()
        comparisons = csv.DictWriter(comparison, fieldnames=COMPARISON_FIELDS)
        comparisons.writeheader()
        for number, dataset in enumerate(datasets):
            folder = output / ("dataset-%03d" % number); folder.mkdir(mode=0o700)
            stage = folder / "stage"; stage.mkdir(mode=0o700)
            try:
                info = execute([str(worker), "stage", str(dataset["path"]), str(stage)], args.timeout)
                if info.get("status") == "error":
                    raise ValueError(info["error"])
                selected = Path(info["staged_input"])
                manifest, manifest_hash = full_manifest(selected)
                write_json(folder / "input.json", {"name": dataset["name"], "category": dataset["category"],
                    "source": str(dataset["path"]), **info, "manifest_sha256": manifest_hash, "manifest": manifest})
                current = info["current_dictionary_mib"]
                choices = method_choices(args.methods, args.dictionaries, current)
                jobs = [(repeat, *choice) for repeat in range(1, args.repeats + 1) for choice in choices]
                random.Random(args.seed + number).shuffle(jobs)
                expected_options = {}
                dataset_rows = []
                for order, (repeat, method, dictionary) in enumerate(jobs, 1):
                    run = folder / ("run-%03d" % order); run.mkdir(mode=0o700)
                    row = dict(dataset=dataset["name"], category=dataset["category"], repeat=repeat, order=order,
                        method=method, dictionary_mib=None if method in PPMD else dictionary,
                        ppmd_memory_mib=PPMD.get(method),
                        is_current_preset=method == "lzma2" and dictionary == current,
                        current_dictionary_mib=current, input_bytes=info["input_bytes"],
                        file_count=info["file_count"], manifest_sha256=manifest_hash,
                        selection_memory_budget_bytes=info["memory_budget_bytes"])
                    size = row["dictionary_mib"] or row["ppmd_memory_mib"]
                    print(f'{dataset["name"]}: {method} {size} MiB, repeat {repeat}', flush=True)
                    try:
                        if full_manifest(selected)[1] != manifest_hash:
                            raise ValueError("Input changed before run")
                        result = execute([str(worker), "run", str(selected), str(wrapper(engine, run) if args.measure_memory else engine),
                                          str(dictionary), method], args.timeout)
                        write_json(run / "result.json", result)
                        row.update(status=result["status"], run_memory_budget_bytes=result.get("memory_budget_bytes"),
                                   estimated_memory_bytes=result.get("estimated_memory_bytes"), error=result.get("error", ""))
                        if args.measure_memory:
                            row.update(time_metrics(run / "compress.time", result.get("compression_runs")))
                            if "peak_rss_bytes" in row:
                                row["memory_method"] = "macOS time -l: 7zz compression peak RSS, bytes"
                            options = option_fingerprint(run / "compress.argv")
                            row["options_sha256"] = options
                            # Automatic choices can change with the live memory budget.
                            if method != "auto" and options is not None and options != expected_options.setdefault(method, options):
                                raise ValueError(f"Non-dictionary compression arguments changed for {method}")
                        if full_manifest(selected)[1] != manifest_hash:
                            raise ValueError("Input changed after run")
                        if row["status"] == "ok":
                            if result.get("method") != method:
                                raise ValueError("Worker method differs from requested method")
                            record_selection(row, result)
                            record_measurements(row, result, args.measure_memory)
                            archive = Path(result["archive_path"])
                            if archive.stat().st_size != result["archive_bytes"]:
                                raise ValueError("Archive size changed after publication")
                            verify_restoration(engine, archive, manifest, run, args.timeout)
                            row.update(archive_bytes=result["archive_bytes"],
                                       archive_sha256=digest_file(archive),
                                       verification=result["verification"] + " + extracted SHA-256, paths and links")
                            if info["input_bytes"]:
                                row["archive_ratio"] = result["archive_bytes"] / info["input_bytes"]
                                row["reduction_percent"] = (1 - row["archive_ratio"]) * 100
                            if args.keep_archives: shutil.move(str(archive), run / "archive.7z")
                            else: archive.unlink()
                    except subprocess.TimeoutExpired:
                        row.update(status="timeout", error="Worker and engine session stopped")
                    except (ValueError, RuntimeError) as error:
                        row.update(status="error", error=str(error))
                        for field in ["archive_bytes", "archive_sha256", "archive_ratio", "reduction_percent",
                                      *TIMINGS, "verification"]:
                            row.pop(field, None)
                    writer.writerow(row); stream.flush(); write_json(run / "row.json", row); dataset_rows.append(row)
                    # A partial/failed engine run never becomes input to another run.
                    clear_run_artifacts(stage, selected)
                    if row["status"] == "error": break
                all_rows.extend(dataset_rows)
                comparisons.writerows(comparison_rows(dataset_rows, len(choices)))
                comparison.flush()
            finally:
                remove_stage(stage)
    write_json(output / "summary.json", {"runs": len(all_rows), "successful": sum(r["status"] == "ok" for r in all_rows),
        "skipped": sum(r["status"].startswith("skipped") for r in all_rows),
        "incomplete": sum(r["status"] == "incomplete" for r in all_rows),
        "failed": sum(r["status"] in ["error", "timeout"] for r in all_rows),
        "conclusion": "No default-preset change or general compression claim is inferred by this tool."})
    return 1 if any(r["status"] in ["error", "timeout", "incomplete"] for r in all_rows) else 0


def fixtures(args):
    if args.mib < 1 or args.small_files < 1:
        raise ValueError("Fixture size and file count must be positive")
    root = args.output.resolve()
    if root.exists(): raise ValueError("Fixture output must be a new directory")
    root.mkdir(parents=True, mode=0o700)
    total = args.mib * 1024 * 1024
    rng = random.Random(args.seed)
    def random_bytes(path, size):
        with path.open("wb") as stream:
            while size:
                count = min(size, 1024 * 1024); stream.write(rng.randbytes(count)); size -= count
    large = root / "single-large"; large.mkdir(); random_bytes(large / "large.bin", total)
    small = root / "many-small"; small.mkdir()
    remaining = total
    for index in range(args.small_files):
        count = remaining // (args.small_files - index)
        unit = ("Module %06d configuration source text.\n" % index).encode()
        (small / ("module-%06d.txt" % index)).write_bytes((unit * (count // len(unit) + 1))[:count])
        remaining -= count
    similar = root / "similar-files"; similar.mkdir()
    random_bytes(similar / "version-A.bin", total // 2)
    shutil.copyfile(similar / "version-A.bin", similar / "version-B.bin")
    with (similar / "version-B.bin").open("r+b") as stream: stream.write(b"Version B")
    compressed = root / "already-compressed"; compressed.mkdir()
    with (compressed / "random.gz").open("wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as stream:
            remaining = total
            while remaining:
                count = min(remaining, 1024 * 1024); stream.write(rng.randbytes(count)); remaining -= count
    datasets = [{"name": "single-large", "category": "single-large-file", "path": "single-large/large.bin"},
                {"name": "many-small", "category": "many-small-files", "path": "many-small"},
                {"name": "similar-files", "category": "similar-repeated-files", "path": "similar-files"},
                {"name": "already-compressed", "category": "already-compressed-gzip", "path": "already-compressed"}]
    if getattr(args, "include_ratio_fixtures", False):
        from ratio_fixtures import create_ratio_fixtures
        datasets.extend(create_ratio_fixtures(root, total, args.seed))
    if getattr(args, "include_archive_fixtures", False):
        from ratio_fixtures import create_archive_fixtures
        datasets.extend(create_archive_fixtures(root, args.seed))
    if getattr(args, "include_repeated_png", False):
        from ratio_fixtures import create_repeated_png
        datasets.append(create_repeated_png(root, args.seed))
    for path in sorted(root.rglob("*"), reverse=True): os.utime(path, (946684800, 946684800))
    write_json(root / "suite.json", {"generator": "deterministic synthetic full datasets; not input samples",
        "seed": args.seed, "mib_per_category": args.mib, "small_files": args.small_files,
        "python": sys.version, "datasets": datasets})
    print(root / "suite.json")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    create = sub.add_parser("fixtures", help="Generate four complete deterministic synthetic datasets")
    create.add_argument("--output", type=Path, required=True); create.add_argument("--mib", type=int, default=200)
    create.add_argument("--include-ratio-fixtures", action="store_true", help="Include source, PNG, mixed, sensor, and duplicate image and capture datasets")
    create.add_argument("--include-archive-fixtures", action="store_true",
                        help="Add two fixed-size stored ZIP regressions (about 289 MiB total)")
    create.add_argument("--include-repeated-png", action="store_true",
                        help="Add a 149 MiB PNG with long-distance repeated pixels")
    create.add_argument("--small-files", type=int, default=2048); create.add_argument("--seed", type=int, default=42)
    run = sub.add_parser("run", help="Compare full inputs using actual production Core")
    run.add_argument("--suite", type=Path); run.add_argument("--dataset", action="append", default=[], metavar="CATEGORY=PATH")
    run.add_argument("--engine", type=Path, required=True); run.add_argument("--output", type=Path, required=True)
    run.add_argument("--methods", choices=METHODS, nargs="+",
                     help="Defaults to one automatic pass. Fixed methods include a baseline. lzma2 also sweeps dictionary sizes.")
    run.add_argument("--dictionaries", type=int, nargs="+", default=[],
                     help="Compare these LZMA2 dictionaries with the baseline.")
    run.add_argument("--repeats", type=int, default=1); run.add_argument("--seed", type=int, default=42)
    run.add_argument("--measure-memory", action="store_true", help="Wrap 7zz with time -l (affects timing)")
    run.add_argument("--timeout", type=float, default=1800); run.add_argument("--keep-archives", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        return fixtures(args) if args.command == "fixtures" else benchmark(args)
    except (ValueError, RuntimeError, OSError, subprocess.SubprocessError) as error:
        print("Benchmark failed: " + str(error), file=sys.stderr); return 1
    except KeyboardInterrupt:
        print("Benchmark interrupted; owned engine processes stopped.", file=sys.stderr); return 130


if __name__ == "__main__":
    sys.exit(main())
