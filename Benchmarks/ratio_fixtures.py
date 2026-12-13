"""Deterministic code, PNG, and mixed inputs for compression comparisons."""
from pathlib import Path
import random
import struct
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
    return [{"name": name, "category": name, "path": name}
            for name in ("source-code", "png-images", "mixed")]
