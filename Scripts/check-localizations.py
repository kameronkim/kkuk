"""Validate macOS strings files and compare English and Korean keys."""
import json
from pathlib import Path
import subprocess
import sys


def tables(language):
    folder = Path(__file__).resolve().parents[1] / "Kkuk" / "Resources" / f"{language}.lproj"
    files = sorted(folder.glob("*.strings"))
    if not files:
        sys.exit(f"No strings files in {folder}")
    result = {}
    for path in files:
        raw = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", str(path)])
        result[path.name] = set(json.loads(raw))
    return result


english, korean = tables("en"), tables("ko")
errors = []
for name in sorted(english.keys() | korean.keys()):
    for language, current, other in [("en", english, korean), ("ko", korean, english)]:
        if name not in current:
            errors.append(f"Missing {language}.lproj/{name}")
        elif name in other:
            for key in sorted(other[name] - current[name]):
                errors.append(f"{language}.lproj/{name} missing key {key!r}")
if errors:
    sys.exit("\n".join(errors))
print(f"English and Korean match across {len(english)} tables and {sum(map(len, english.values()))} keys.")
