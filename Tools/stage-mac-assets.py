#!/usr/bin/env python3
"""Create an offline, relocatable resource tree from the pinned Mac tools."""

import argparse
import json
from pathlib import Path
import shutil
import subprocess

root = Path(__file__).resolve().parents[1]
import os
tools = Path(os.environ["VOICE_ASSETS"]).resolve()
python = tools / "python" / "cpython-3.13.18-macos-aarch64-none"
packages = tools / "pointing/lib/python3.13/site-packages"
def copy(source, destination):
    destination.parent.mkdir(parents=True, exist_ok=True)
    if source.is_dir():
        shutil.copytree(
            source,
            destination,
            ignore=shutil.ignore_patterns(
                "__pycache__",
                "*.pyc",
                "*.pth",
                ".cache",
                ".git",
                ".DS_Store",
                "direct_url.json",
                "tests",
                "*.pyi",
                "*.h",
                "*.hpp",
                "*.cpp",
                "*.a",
                "*.o",
                "protoc",
                "protoc-*",
            ),
        )
    else:
        shutil.copy2(source, destination)


def weights(source, destination):
    # APFS clone on this Mac, real copy on other filesystems. No hard links.
    destination.parent.mkdir(parents=True, exist_ok=True)
    if subprocess.run(["/bin/cp", "-c", source, destination], stderr=subprocess.DEVNULL).returncode:
        shutil.copy2(source, destination)
    # Private caches can be owner-only. Bundled speech must remain readable
    # after a different account installs or updates the app in /Applications.
    destination.chmod(0o644)


def stage(dest):
    if dest.exists():
        raise SystemExit(f"Choose a fresh asset directory. {dest} already exists.")
    subprocess.run(["python3", root / "Tools/prepare-assets.py"], check=True)
    model = tools / "deixis-model"
    pointer = dest / "Deixis"
    # Every new installation can listen offline. The much larger optional
    # visual checkpoint stays in Application Support across upgrades.
    for item in json.loads((root / "Resources/Models.json").read_text()):
        name = item["path"]
        if name.startswith(("ultra/", "vad/")):
            weights(tools / name, dest / name)
    copy(model / "README.md", dest / "Licenses/DeixisModel.md")
    copy(root / "Tools/point.py", pointer / "point.py")
    copy(python / "bin/python3.13", pointer / "bin/python3.13")
    stdlib = pointer / "lib/python3.13"
    for path in (python / "lib/python3.13").iterdir():
        if path.name in (
            "site-packages",
            "idlelib",
            "tkinter",
            "turtledemo",
            "ensurepip",
            "venv",
            "test",
            "__pycache__",
        ):
            continue
        copy(path, stdlib / path.name)
    # uv writes the absolute checkout prefix into the interpreter's sysconfig.
    # Resolve it at runtime in the staged copy, leaving the cached toolchain intact.
    for config in stdlib.glob("_sysconfigdata_*.py"):
        source = config.read_text()
        prefix = str(python)
        if prefix in source:
            source = source.replace(prefix, "@RUNTIME_PREFIX@")
            source += """
import sys
for key, value in build_time_vars.items():
    if isinstance(value, str):
        build_time_vars[key] = value.replace("@RUNTIME_PREFIX@", sys.base_prefix)
"""
            config.write_text(source)
        if str(Path.home()) in source:
            raise ValueError("The interpreter records another local path. Reinstall it with prepare-assets.py --fetch.")
    for widget in (stdlib / "lib-dynload").glob("_tkinter*"):
        widget.unlink()
    site = stdlib / "site-packages"
    # The locked environment holds only what the worker needs. See pointing-runtime.
    for item in packages.iterdir():
        if item.suffix != ".pth" and item.name not in ("__pycache__", "_virtualenv.py"):
            copy(item, site / item.name)
    copy(root / "Resources/Controls.png", dest / "Controls.png")
    for name, path in [
        ("Ceramic", root),
        ("FluidAudio", root / ".build/checkouts/FluidAudio"),
    ]:
        copy(path / "LICENSE", dest / "Licenses" / f"{name}.txt")
    copy(root / ".build/checkouts/FluidAudio/ThirdPartyLicenses", dest / "Licenses/FluidAudioDependencies")
    copy(root / "Resources/Notices", dest / "Licenses/Supplemental")
    copy(root / "Tools/speech-assets.json", dest / "Licenses/speech-assets.json")
    for name in ("Attribution.txt", "Silero-VAD.txt"):
        copy(root / "Resources" / name, dest / "Licenses" / name)
    if any(p.is_symlink() for p in dest.rglob("*")):
        raise ValueError("Unexpected symbolic link in private runtime")
    print("Staged private assets", dest)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    stage(parser.parse_args().destination)
