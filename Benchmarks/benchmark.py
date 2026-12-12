#!/usr/bin/env python3
"""Full-input dictionary benchmark; production policy and UI are never changed.

macOS run: compiles the unchanged Kkuk/Core sources with BenchmarkWorker.swift.
ArchiveJob performs compression, 7zz t, exact path comparison and source rescan.
Only the dictionary varies. Inputs are staged once, never written to in place.
Every accepted byte is archived; there is no input sampling or extrapolation.

Fixtures and Python unit tests can run without macOS/7-Zip. Actual measurements
require macOS, Xcode command-line tools and the engine used by the app.
Results are synthetic-fixture-specific unless you supply real full datasets.

Examples:
  python3 Benchmarks/benchmark.py fixtures --output /tmp/kkuk-fixtures --mib 200
  python3 Benchmarks/benchmark.py run --suite /tmp/kkuk-fixtures/suite.json \
    --engine /path/to/7zz --dictionaries 32 64 128 256 --repeats 3 --output /tmp/kkuk-results
  python3 Benchmarks/benchmark.py run --dataset 'source=/path/to/folder' \
    --engine /path/to/7zz --dictionaries 64 128 --output /tmp/source-results

CSV: archive_ratio = archive_bytes/input_bytes; reduction_percent = (1-ratio)*100.
Missing measurements stay empty, not zero. estimated_memory_bytes is the app's
planning estimate, NOT measured usage. peak_rss_bytes measures ONLY the 7zz
compression process via macOS /usr/bin/time -l (bytes); no sampling of memory.
elapsed_seconds includes compression + verification + rescan in ArchiveJob.
total_seconds starts before the initial scan and ends after archive publication.
scan_seconds, verify_seconds, listing_seconds and rescan_seconds are wall times.
listing_seconds includes path comparison. Incomplete rows fail the run and are
excluded from the success count. compression_seconds is time's wall time for the compression process alone.
Staging, hashing and compilation are outside elapsed_seconds. The input file
cache is uncontrolled/warmed by staging and hashing. Runs are serial and their
order is seeded/shuffled; repeat and compare individual rows, not assumed wins.
The baseline is selected once per staged dataset and recorded with its budget.
Candidates over the live production memory budget are skipped, never reduced.
"""
import argparse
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
TIMINGS = ["scan_seconds", "verify_seconds", "listing_seconds", "rescan_seconds",
           "elapsed_seconds", "total_seconds"]
REQUIRED = TIMINGS + ["compression_seconds", "peak_rss_bytes", "peak_footprint_bytes", "options_sha256"]
FIELDS = ["dataset", "category", "repeat", "order", "dictionary_mib", "is_current_preset",
          "current_dictionary_mib", "input_bytes", "file_count", "manifest_sha256",
          "selection_memory_budget_bytes", "run_memory_budget_bytes", "estimated_memory_bytes",
          "status", "archive_bytes", "archive_ratio", "reduction_percent", *TIMINGS,
          "compression_seconds", "peak_rss_bytes", "peak_footprint_bytes", "memory_method",
          "verification", "options_sha256", "error"]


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


def time_metrics(path):
    if not path.exists():
        return {}
    text = path.read_text(encoding="utf-8", errors="replace")
    values = {}
    for field, expression, conversion in [
        ("compression_seconds", r"^\s*([0-9.]+)\s+real\b", float),
        ("peak_rss_bytes", r"^\s*(\d+)\s+maximum resident set size\s*$", int),
        ("peak_footprint_bytes", r"^\s*(\d+)\s+peak memory footprint\s*$", int),
    ]:
        match = re.search(expression, text, re.MULTILINE)
        if match:
            values[field] = conversion(match.group(1))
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


def record_measurements(row, result):
    row.update({key: result.get(key) for key in TIMINGS})
    missing = [key for key in REQUIRED if row.get(key) is None]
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
    lines += ['*) exit 64;;', "esac", 'printf \'%s\\0\' "$@" > "$arguments"',
              'exec /usr/bin/time -l -o "$report" ' + shlex.quote(str(engine)) + ' "$@"']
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
        "dictionaries_mib": args.dictionaries, "repeats": args.repeats, "order_seed": args.seed,
        "timeout_seconds_per_run": args.timeout, "archives_retained": args.keep_archives,
        "baseline_policy": "CompressionPreset.select once at staging; live memory budget guards every execution",
        "source_files_sha256": {str(p.relative_to(ROOT)): digest_file(p) for p in
                                 sorted((ROOT / "Kkuk/Core").glob("*.swift")) + [ROOT / "Benchmarks/BenchmarkWorker.swift"]},
        "memory_method": "macOS time -l maximum resident set size, bytes, 7zz compression process only",
        "cache_policy": "Uncontrolled warm file cache; complete staging/hashing precede serial seeded/shuffled runs",
        "total_scope": "Initial scan through publication including memory checks, excluding staging/hash/build",
        "elapsed_scope": "ArchiveJob compression + test + path comparison + source rescan; no staging/hash/build",
        "limitations": "Synthetic fixture results are not representative of all inputs; missing metrics are not estimates"})
    all_rows = []
    with (output / "results.csv").open("w", newline="", encoding="utf-8") as stream:
        writer = csv.DictWriter(stream, fieldnames=FIELDS); writer.writeheader(); stream.flush()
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
                choices = sorted(set(args.dictionaries + [info["current_dictionary_mib"]]))
                jobs = [(repeat, dictionary) for repeat in range(1, args.repeats + 1) for dictionary in choices]
                random.Random(args.seed + number).shuffle(jobs)
                expected_options = None
                for order, (repeat, dictionary) in enumerate(jobs, 1):
                    run = folder / ("run-%03d" % order); run.mkdir(mode=0o700)
                    row = dict(dataset=dataset["name"], category=dataset["category"], repeat=repeat, order=order,
                        dictionary_mib=dictionary, is_current_preset=dictionary == info["current_dictionary_mib"],
                        current_dictionary_mib=info["current_dictionary_mib"], input_bytes=info["input_bytes"],
                        file_count=info["file_count"], manifest_sha256=manifest_hash,
                        selection_memory_budget_bytes=info["memory_budget_bytes"])
                    print("%s: %d MiB, repeat %d" % (dataset["name"], dictionary, repeat), flush=True)
                    try:
                        if full_manifest(selected)[1] != manifest_hash:
                            raise ValueError("Input changed before run")
                        result = execute([str(worker), "run", str(selected), str(wrapper(engine, run)), str(dictionary)], args.timeout)
                        write_json(run / "result.json", result)
                        row.update(status=result["status"], run_memory_budget_bytes=result.get("memory_budget_bytes"),
                                   estimated_memory_bytes=result.get("estimated_memory_bytes"), error=result.get("error", ""))
                        row.update(time_metrics(run / "compress.time"))
                        if "peak_rss_bytes" in row:
                            row["memory_method"] = "macOS time -l: 7zz compression peak RSS, bytes"
                        options = option_fingerprint(run / "compress.argv")
                        row["options_sha256"] = options
                        if options is not None:
                            if expected_options is None: expected_options = options
                            if options != expected_options: raise ValueError("Non-dictionary compression arguments changed")
                        if full_manifest(selected)[1] != manifest_hash:
                            raise ValueError("Input changed after run")
                        if row["status"] == "ok":
                            record_measurements(row, result)
                            row.update(archive_bytes=result["archive_bytes"],
                                       verification=result["verification"])
                            if info["input_bytes"]:
                                row["archive_ratio"] = result["archive_bytes"] / info["input_bytes"]
                                row["reduction_percent"] = (1 - row["archive_ratio"]) * 100
                            archive = Path(result["archive_path"])
                            if args.keep_archives: shutil.move(str(archive), run / "archive.7z")
                            else: archive.unlink()
                    except subprocess.TimeoutExpired:
                        row.update(status="timeout", error="Worker and engine session stopped")
                    except (ValueError, RuntimeError) as error:
                        row.update(status="error", error=str(error))
                        for field in ["archive_bytes", "archive_ratio", "reduction_percent", *TIMINGS, "verification"]:
                            row.pop(field, None)
                    writer.writerow(row); stream.flush(); write_json(run / "row.json", row); all_rows.append(row)
                    # A partial/failed engine run never becomes input to another run.
                    clear_run_artifacts(stage, selected)
                    if row["status"] == "error": break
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
    for path in sorted(root.rglob("*"), reverse=True): os.utime(path, (946684800, 946684800))
    datasets = [{"name": "single-large", "category": "single-large-file", "path": "single-large/large.bin"},
                {"name": "many-small", "category": "many-small-files", "path": "many-small"},
                {"name": "similar-files", "category": "similar-repeated-files", "path": "similar-files"},
                {"name": "already-compressed", "category": "already-compressed-gzip", "path": "already-compressed"}]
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
    create.add_argument("--small-files", type=int, default=2048); create.add_argument("--seed", type=int, default=42)
    run = sub.add_parser("run", help="Compare full inputs using actual production Core")
    run.add_argument("--suite", type=Path); run.add_argument("--dataset", action="append", default=[], metavar="CATEGORY=PATH")
    run.add_argument("--engine", type=Path, required=True); run.add_argument("--output", type=Path, required=True)
    run.add_argument("--dictionaries", type=int, nargs="+", default=[64, 128, 256, 512, 1024])
    run.add_argument("--repeats", type=int, default=3); run.add_argument("--seed", type=int, default=42)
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
