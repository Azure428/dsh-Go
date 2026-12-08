#!/usr/bin/env python3
"""Deterministic cross-platform cache key for runtime/out/arm64-v8a.

Normalizes CRLF -> LF so Windows and Ubuntu CI compute the exact same key.
"""

from __future__ import annotations

import hashlib
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
INPUTS = (
    "runtime/build-runtime.sh",
    "runtime/locks",
    "runtime/patches",
    "runtime/lib",
    "runtime/bridge",
)


def compute_key() -> str:
    h = hashlib.sha256()
    files: list[Path] = []
    for rel in INPUTS:
        p = ROOT / rel
        if p.is_file():
            files.append(p)
        elif p.is_dir():
            files.extend(f for f in p.rglob("*") if f.is_file() and "__pycache__" not in f.parts)
    for f in sorted(files, key=lambda x: x.relative_to(ROOT).as_posix()):
        rel_posix = f.relative_to(ROOT).as_posix()
        data = f.read_bytes().replace(b"\r\n", b"\n")
        h.update(rel_posix.encode("utf-8"))
        h.update(b"\0")
        h.update(data)
        h.update(b"\0")
    return h.hexdigest()[:16]


if __name__ == "__main__":
    print(compute_key())
    sys.exit(0)
