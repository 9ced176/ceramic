#!/usr/bin/env python3
"""Fetch only the speech assets recorded in the release manifest. No hub cache or tokens."""

import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
manifest = json.loads(Path(__file__).with_name("speech-assets.json").read_text())


def valid(candidate, size, expected):
    """The hub uses SHA-256 for large files and Git blob IDs for repository files."""
    if not candidate.is_file() or candidate.stat().st_size != size:
        return False
    h = hashlib.sha256()
    if len(expected) == 40:
        h = hashlib.sha1(f"blob {size}\0".encode("ascii"))
    with candidate.open("rb") as f:
        for chunk in iter(lambda: f.read(2**20), b""):
            h.update(chunk)
    return h.hexdigest() == expected


def fetch(item):
    group, model, entry = item
    name, size, expected = entry
    path = Path(os.environ["VOICE_ASSETS"]) / group / name
    if valid(path, size, expected):
        return
    if args.offline:
        raise ValueError(f"Missing or damaged {path}")
    path.parent.mkdir(parents=True, exist_ok=True)
    url = "https://huggingface.co/{repo}/resolve/{revision}/".format(**model) + name
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        tmp = Path(f.name)
    try:
        subprocess.run(
            [
                "/usr/bin/curl",
                "-q",
                "-fsSL",
                "--proto",
                "=https",
                "--retry",
                "3",
                "--connect-timeout",
                "15",
                "--max-time",
                "600",
                "-o",
                tmp,
                url,
            ],
            check=True,
        )
        if not valid(tmp, size, expected):
            raise ValueError(f"Checksum mismatch for {name}")
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    files = [(g, m, f) for g, m in manifest.items() for f in m["files"]]
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        list(pool.map(fetch, files))
    print(f"Verified {len(files)} speech assets.")
