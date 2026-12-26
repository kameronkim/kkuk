"""Deterministic binary, code, PNG, ZIP, and mixed inputs for compression comparisons."""
from pathlib import Path
import random
import shutil
import struct
import zipfile
import zlib


def _source(folder, total, seed):
    folder.mkdir()
    rng = random.Random(seed)
    # End at a complete function, even when the byte target is not exact.
    for index, offset in enumerate(range(0, total, 64 * 1024)):
        module = bytearray()
        count = 0
        while len(module) < min(64 * 1024, total - offset):
            module.extend((
                f"def select_{count}(records):\n"
                f"    return [row['name'] for row in records if row['group'] == {rng.randrange(65536)}]\n\n"
            ).encode("ascii"))
            count += 1
        (folder / f"module_{index:05d}.py").write_bytes(module)


def _chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def _images(folder, total, seed):
    folder.mkdir()
    rng = random.Random(seed)
    # Pair the rows of a grayscale noise texture so PNG's own compression
    # removes redundancy. Each image uses at most 512 KiB of random pixels.
    for index, offset in enumerate(range(0, total, 512 * 1024)):
        size = min(512 * 1024, total - offset)
        width = min(1024, size)
        pairs = size // width
        header = struct.pack(">IIBBBBB", width, 2 * pairs, 8, 0, 0, 0, 0)
        rows = b"".join((b"\0" + rng.randbytes(width)) * 2 for _ in range(pairs))
        png = (b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", header)
               + _chunk(b"IDAT", zlib.compress(rows)) + _chunk(b"IEND", b""))
        (folder / f"texture-{index:05d}.png").write_bytes(png)


def _sensor_records(path, total, seed, cycle):
    # Fixed-width samples with a counter, a cyclic reading and measurement noise.
    rng = random.Random(seed)
    record = struct.Struct("<IHH")
    with path.open("wb") as stream:
        for offset in range(0, total, 64 * 1024):
            start = offset // record.size
            block = b"".join(record.pack(i & 0xffffffff, i % cycle, rng.randrange(32))
                             for i in range(start, start + 8192))
            stream.write(block[:total - offset])


def _capture(path, total, seed):
    # Eight interleaved channels drift independently. Keep each channel's
    # previous value across writes without allocating the entire recording.
    rng = random.Random(seed)
    channels = bytearray(8)
    with path.open("wb") as stream:
        for offset in range(0, total, 64 * 1024):
            block = bytearray(rng.randbytes(min(64 * 1024, total - offset)))
            for index, value in enumerate(block):
                lane = index % len(channels)
                channels[lane] = (channels[lane] + (value & 15) - 8) & 255
                block[index] = channels[lane]
            stream.write(block)


def create_ratio_fixtures(root: Path, total: int, seed: int):
    """Target total bytes per dataset. The mixed folder uses half of each input."""
    if total < 2:
        raise ValueError("Mixed fixtures require at least two bytes")
    _source(root / "source-code", total, seed)
    _images(root / "png-images", total, seed)
    mixed = root / "mixed"
    mixed.mkdir()
    _source(mixed / "src", total // 2, seed)
    _images(mixed / "images", total - total // 2, seed)
    documents = root / "documents"
    documents.mkdir()
    (documents / "notes.txt").write_bytes(random.Random(seed).randbytes(total // 4).hex().encode("ascii"))
    _images(documents / "images", total - total // 2, seed)
    # A power-of-two cycle shares low bytes with the counter. In the other
    # stream, the reading and counter drift apart on each wrap.
    for name, cycle in (("sensor-records", 977), ("aligned-records", 1024)):
        sensors = root / name
        sensors.mkdir()
        _sensor_records(sensors / "readings.bin", total, seed, cycle)
    copies = root / "image-copies"
    copies.mkdir()
    _source(copies / "src", total * 2 // 5, seed)
    _images(copies / "images", total // 5, seed)
    for name in ("backup", "exports"):
        shutil.copytree(copies / "images", copies / name)
    capture = root / "capture-copies"
    capture.mkdir()
    _capture(capture / "channels.raw", total // 4, seed)
    for name in ("original.bak", "export.bin"):
        shutil.copyfile(capture / "channels.raw", capture / name)
    _images(capture / "preview", total - 3 * (total // 4), seed)
    return [{"name": name, "category": name, "path": name}
            for name in ("source-code", "png-images", "mixed", "documents", "sensor-records", "aligned-records",
                         "image-copies", "capture-copies")]


def create_archive_fixtures(root: Path, seed: int):
    """Exercise matches beyond 64 MiB inside one ZIP and across a ZIP boundary."""
    mib = 1024 * 1024
    rng = random.Random(seed)
    block = rng.randbytes(32 * mib)
    with zipfile.ZipFile(root / "double.zip", "w") as archive:
        archive.writestr(zipfile.ZipInfo("one.bin"), block)
        with archive.open(zipfile.ZipInfo("middle.bin"), "w") as middle:
            for _ in range(85):
                middle.write(rng.randbytes(mib))
        archive.writestr(zipfile.ZipInfo("two.bin"), block)

    bundle = root / "bundle"
    bundle.mkdir()
    log = random.Random(seed).randbytes(2 * mib).hex().encode("ascii")
    (bundle / "dump.log").write_bytes(log)
    padding = bytes(mib)
    with zipfile.ZipFile(bundle / "saved.zip", "w") as archive:
        def write_padding(name):
            with archive.open(zipfile.ZipInfo(name), "w") as entry:
                for _ in range(66):
                    entry.write(padding)

        write_padding("a.img")
        archive.writestr(zipfile.ZipInfo("dump.log"), log)
        write_padding("b.img")

    return [{"name": "double.zip", "category": "stored-zip", "path": "double.zip"},
            {"name": "bundle", "category": "stored-zip-and-log", "path": "bundle"}]


def create_repeated_png(root: Path, seed: int):
    """A valid grayscale PNG with identical 32 MiB regions 117 MiB apart."""
    path = root / "repeated.png"
    # A zero filter byte and 16,383 pixels make each group of 64 rows exactly 1 MiB.
    width = 16_383
    repeated_mib, gap_mib = 32, 85
    total_mib = 2 * repeated_mib + gap_mib
    header = struct.pack(">IIBBBBB", width, total_mib * 64, 8, 0, 0, 0, 0)
    compressor = zlib.compressobj(level=0)
    with path.open("wb") as image:
        image.write(b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", header))
        rng = random.Random(seed)
        for index in range(total_mib):
            if index == repeated_mib + gap_mib:
                rng.seed(seed)
            rows = b"".join(b"\0" + rng.randbytes(width) for _ in range(64))
            data = compressor.compress(rows)
            if data:
                image.write(_chunk(b"IDAT", data))
        image.write(_chunk(b"IDAT", compressor.flush()))
        image.write(_chunk(b"IEND", b""))
    return {"name": path.name, "category": "repeated-png", "path": path.name}
