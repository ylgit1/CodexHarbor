#!/usr/bin/env python3
"""Fingerprint local build inputs and artifacts by path, content, and permissions."""

import hashlib
import os
from pathlib import Path
import stat
import sys


def fingerprint(paths):
    digest = hashlib.sha256()

    def add(path, relative):
        mode = path.lstat().st_mode
        digest.update(os.fsencode(relative) + b"\0")
        digest.update(f"{mode:o}".encode() + b"\0")
        if stat.S_ISDIR(mode):
            for child in sorted(path.iterdir()):
                if child.name != ".DS_Store":
                    add(child, relative / child.name)
        elif stat.S_ISLNK(mode):
            digest.update(os.fsencode(os.readlink(path)) + b"\0")
        elif stat.S_ISREG(mode):
            contents = hashlib.sha256()
            with path.open("rb") as handle:
                for block in iter(lambda: handle.read(1024 * 1024), b""):
                    contents.update(block)
            digest.update(contents.digest())
        else:
            raise ValueError(f"Unsupported build input: {path}")

    for path in paths:
        add(path, Path("."))
        digest.update(b"\0")
    return digest.hexdigest()


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit("Usage: package-digest.py <path> ...")
    try:
        print(fingerprint(Path(path) for path in sys.argv[1:]))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
