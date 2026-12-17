#!/usr/bin/env python3
"""Check an existing cache or provision missing pinned inputs with --fetch."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

here = Path(__file__).resolve().parent
model_revision = "a700e9e219f3073061b338a54bedbbcb7894bba1"


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True)


def matches(path, expected):
    if not path.is_file():
        return False
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == expected


def prepare(cache, fetch):
    runtime = cache / "pointing"
    base = cache / "python/cpython-3.13.18-macos-aarch64-none/bin/python3.13"
    interpreter = runtime / "bin/python"
    if fetch:
        cache.mkdir(parents=True, exist_ok=True)
        os.environ["UV_PYTHON_INSTALL_DIR"] = str(cache / "python")
        if not base.is_file():
            run("uv", "python", "install", "3.13.18")
        # Installs the exact hashed packages in uv.lock and removes any others.
        os.environ["UV_PROJECT_ENVIRONMENT"] = str(runtime)
        run("uv", "sync", "--frozen", "--project", here / "pointing-runtime", "--python", base)
    if not interpreter.is_file() or not base.is_file():
        raise SystemExit("Missing private CPython 3.13.18 environment. Run again with --fetch.")
    model = cache / "deixis-model"
    inventory = json.loads((here / "visual-assets.json").read_text())
    for name, digest in inventory.items():
        path = model / name
        if fetch and not path.exists():
            run(interpreter, "-B", "-I", "-c",
                "from huggingface_hub import hf_hub_download; import sys; "
                "hf_hub_download('eschatialabs/Deixis-0.8B',sys.argv[1],revision=sys.argv[2],local_dir=sys.argv[3])",
                name, model_revision, model)
        if not matches(path, digest):
            raise SystemExit("Missing or damaged model input " + name)
    print("Verified", len(inventory), "Deixis checkpoint files.")
    run(sys.executable, here / "setup-parakeet.py", *([] if fetch else ["--offline"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true", help="Allow network access to prepare missing inputs.")
    args = parser.parse_args()
    prepare(Path(os.environ["VOICE_ASSETS"]).resolve(), args.fetch)
