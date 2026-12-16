#!/usr/bin/env python3
"""Create an offline, relocatable resource tree from the pinned Mac tools."""

import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
import os
tools = Path(os.environ["VOICE_ASSETS"]).resolve()
python = tools / "python" / "cpython-3.13.18-macos-aarch64-none"
server = tools / "dexter" / "server"
packages = server / ".venv" / "lib/python3.13/site-packages"
# Imported by the MLX runner and its checkpoint processor, including the
# CPU Torch pointer head. No installers, training dashboards or server CLI.
runtime_modules = """
PIL _distutils_hack _multiprocess accelerate aiohappyeyeballs aiohttp aiosignal
anyio attr attrs av certifi charset_normalizer click cloudpickle datasets dateutil
deepdiff diffusers dill draccus einops filelock frozenlist fsspec google h11
httpcore httpx huggingface_hub idna imageio jinja2 lerobot markupsafe mergedeep
mlx mpmath msgpack multidict multiprocess mypy_extensions.py numpy orderly_set
packaging pandas propcache psutil pyarrow pydantic pydantic_core pygments
regex requests rich safetensors serial sympy tokenizers torch torchgen torchvision
tqdm transformers typing_extensions.py typing_inspect.py typing_inspection
urllib3 vla_protocol websockets xxhash yaml yarl setuptools six.py
""".split()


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
    subprocess.run([sys.executable, root / "Tools/prepare-assets.py"], check=True)
    model = tools / "dexter-model"
    pointer = dest / "Dexter"
    # Every new installation can listen offline. The much larger optional
    # visual checkpoint stays in Application Support across upgrades.
    for item in json.loads((root / "Resources/Models.json").read_text()):
        name = item["path"]
        if name.startswith(("ultra/", "vad/")):
            weights(tools / name, dest / name)
    copy(model / "LICENSE", dest / "Licenses/DexterModel.txt")
    copy(model / "README.md", dest / "Licenses/DexterModel.md")
    copy(root / "Tools/point.py", pointer / "point.py")
    for name in ("dexter_mlx", "dexter_model", "dexter_server"):
        copy(server / "src" / name, pointer / name)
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
    for widget in (stdlib / "lib-dynload").glob("_tkinter*"):
        widget.unlink()
    site = stdlib / "site-packages"
    for name in runtime_modules:
        if (packages / name).exists():
            copy(packages / name, site / name)
    for dist in packages.glob("*.dist-info"):
        # Some libraries (Transformers in particular) test for optional features
        # via metadata, so retain only records corresponding to shipped code.
        record = dist / "RECORD"
        if record.exists() and any(
            (site / row.split(",")[0].split("/")[0]).exists()
            for row in record.read_text().splitlines()
            if not row.startswith(".")
        ):
            copy(dist, site / dist.name)
    copy(root / "Resources/Controls.png", dest / "Controls.png")
    for name, path in [
        ("Ceramic", root),
        ("Dexter", tools / "dexter"),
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
