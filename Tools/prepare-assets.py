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
revision = "959f53a545d23359ad28ee374ba9b7fcd1718692"
model_revision = "145b45ae6225c1623f0da38c93705b7cb0a6a4c6"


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
    checkout = cache / "dexter"
    if fetch and not checkout.exists():
        cache.mkdir(parents=True, exist_ok=True)
        run("git", "clone", "--no-checkout", "https://github.com/Steelman-Labs/dexter.git", checkout)
        run("git", "checkout", "--detach", revision, cwd=checkout)
    if not checkout.exists():
        raise SystemExit("Missing Dexter checkout. Run with --fetch.")
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=checkout, text=True).strip()
    if head != revision or subprocess.check_output(["git", "status", "--porcelain"], cwd=checkout):
        raise SystemExit("Use a clean Dexter checkout at " + revision)
    server = checkout / "server"
    interpreter = server / ".venv/bin/python"
    managed_python = cache / "python/cpython-3.13.18-macos-aarch64-none/bin/python3.13"
    if fetch and (not interpreter.is_file() or not managed_python.is_file()):
        os.environ["UV_PYTHON_INSTALL_DIR"] = str(cache / "python")
        run("uv", "python", "install", "3.13.18", cwd=server)
        run("uv", "sync", "--frozen", "--no-dev", "--python-preference", "only-managed", "--python", "3.13.18", cwd=server)
    if not interpreter.is_file() or not managed_python.is_file():
        raise SystemExit("Missing private CPython 3.13.18 environment")
    model = cache / "dexter-model"
    inventory = json.loads((here / "visual-assets.json").read_text())
    for name, digest in inventory.items():
        path = model / name
        if fetch and not matches(path, digest):
            path.unlink(missing_ok=True)
            run(interpreter, "-B", "-I", "-c",
                "from huggingface_hub import hf_hub_download; import sys; "
                "hf_hub_download('SteelmanLabs/Dexter-1-0.8B',sys.argv[1],revision=sys.argv[2],local_dir=sys.argv[3],force_download=True)",
                name, model_revision, model)
        if not matches(path, digest):
            raise SystemExit("Missing or damaged model input " + name)
    print("Verified Dexter revision and", len(inventory), "checkpoint files.")
    run(sys.executable, here / "setup-parakeet.py", *([] if fetch else ["--offline"]))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fetch", action="store_true", help="Allow network access to prepare missing inputs.")
    args = parser.parse_args()
    prepare(Path(os.environ["VOICE_ASSETS"]).resolve(), args.fetch)
