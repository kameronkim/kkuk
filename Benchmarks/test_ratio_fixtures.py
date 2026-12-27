import ast
from pathlib import Path
import struct
import tempfile
import unittest
import zlib

from ratio_fixtures import create_ratio_fixtures


class RatioFixtureTests(unittest.TestCase):
    def testDeterministicCompleteDatasets(self):
        target = 1024 * 1024
        with tempfile.TemporaryDirectory() as temporary:
            a, b = (Path(temporary) / name for name in ("a", "b"))
            a.mkdir()
            b.mkdir()
            datasets = create_ratio_fixtures(a, target, 42)
            self.assertEqual(datasets, create_ratio_fixtures(b, target, 42))
            types = {"source-code": {".py"}, "png-images": {".png"}, "mixed": {".py", ".png"},
                     "documents": {".txt", ".png"},
                     "sensor-records": {".bin"}, "aligned-records": {".bin"}, "image-copies": {".py", ".png"},
                     "capture-copies": {".raw", ".bak", ".bin", ".png"}}
            self.assertEqual({d["name"] for d in datasets}, set(types))
            for dataset in datasets:
                files = [p for p in (a / dataset["path"]).rglob("*") if p.is_file()]
                self.assertEqual({p.suffix for p in files}, types[dataset["name"]])
                self.assertAlmostEqual(sum(p.stat().st_size for p in files), target, delta=target * 0.02)
                for path in files:
                    data = path.read_bytes()
                    self.assertEqual(data, (b / path.relative_to(a)).read_bytes())
                    if path.suffix == ".png":
                        self.check_png(data)
                    elif path.suffix == ".txt":
                        self.assertEqual(len(bytes.fromhex(data.decode("ascii"))), target // 4)
                    elif dataset["name"] == "capture-copies":
                        self.assertEqual(len(data), target // 4)
                        self.assertEqual(data, (a / "capture-copies" / "channels.raw").read_bytes())
                    elif path.suffix == ".bin":
                        cycle = 1024 if dataset["name"] == "aligned-records" else 977
                        self.assertEqual(struct.unpack_from("<IHH", data, 65536)[:2], (8192, 8192 % cycle))
                    else:
                        ast.parse(data)
            copies = a / "image-copies"
            for image in (copies / "images").iterdir():
                for folder in ("backup", "exports"):
                    self.assertEqual((copies / folder / image.name).read_bytes(), image.read_bytes())

    def check_png(self, data):
        self.assertTrue(data.startswith(b"\x89PNG\r\n\x1a\n"))
        offset = 8
        for expected in (b"IHDR", b"IDAT", b"IEND"):
            size, kind = struct.unpack_from(">I4s", data, offset)
            self.assertEqual(kind, expected)
            end = offset + 8 + size
            payload = data[offset + 8:end]
            self.assertEqual(struct.unpack_from(">I", data, end)[0], zlib.crc32(kind + payload))
            if kind == b"IHDR":
                width, height, depth, color, compression, filters, interlace = struct.unpack(">IIBBBBB", payload)
                self.assertEqual((depth, color, compression, filters, interlace), (8, 0, 0, 0, 0))
            elif kind == b"IDAT":
                pixels = zlib.decompress(payload)
                self.assertEqual(len(pixels), height * (width + 1))
                self.assertEqual(pixels[::width + 1], bytes(height))
            else:
                self.assertEqual(payload, b"")
            offset = end + 4
        self.assertEqual(offset, len(data))
