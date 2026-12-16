#!/usr/bin/env python3
"""Build and sign a fresh, relocatable Mac app. No install, login or UI."""

import argparse
import concurrent.futures
import hashlib
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MAC = ROOT / "Resources"
MACH = {bytes.fromhex(header) for header in ("cffaedfe", "feedfacf", "cafebabe", "cafebabf")}


def run(*args, **options):
    return subprocess.run([str(arg) for arg in args], check=True, **options)


def binaries(tree):
    for file in tree.rglob("*"):
        if file.is_symlink():
            framework = tree / "Contents/Frameworks/Sparkle.framework"
            if file.is_relative_to(framework) and file.resolve(strict=True).is_relative_to(framework):
                continue
            raise ValueError(f"External links are not allowed in a release: {file}")
        if not file.is_file():
            continue
        with file.open("rb") as handle:
            if handle.read(4) in MACH:
                yield file


def dependencies(files, repair=False):
    # Delocated wheels can still have build-farm RPATHs. Remove them from the
    # private copy, and fail on any absolute third-party runtime dependency.
    adjustments = {}
    for start in range(0, len(files), 32):
        group = files[start : start + 32]
        listing = run("/usr/bin/otool", "-arch", "arm64", "-l", *group, capture_output=True, text=True).stdout
        command = None
        current = None
        for raw in listing.splitlines():
            line = raw.strip()
            if raw.endswith(":") and raw.startswith("/"):
                current = line.removesuffix(":").split(" (architecture ")[0]
            if line.startswith("cmd "):
                command = line[4:]
            if not line.startswith(("name /", "path /")):
                continue
            name = line.split(" ", 1)[1].split(" (offset ")[0]
            if name.startswith(("/usr/lib/", "/System/")):
                continue
            if command == "LC_RPATH" and repair and current:
                adjustments.setdefault(current, set()).add(name)
            elif command in ("LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_RPATH", "LC_REEXPORT_DYLIB"):
                raise ValueError(f"{current} still depends on {name}")
    for file, rpaths in adjustments.items():
        if Path(file) not in files:
            raise ValueError("Refusing to patch a file outside the staged bundle")
        for path in sorted(rpaths):
            run("/usr/bin/install_name_tool", "-delete_rpath", path, file, capture_output=True)
    if adjustments:
        dependencies(files)
    print(
        f"Checked {len(files)} arm64 binaries. Removed {sum(map(len, adjustments.values()))} build-machine search paths."
    )


def sign(path, identity, *options):
    command = ["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none", *options, path]
    attempt = subprocess.run(command, capture_output=True, text=True)
    if attempt.returncode:
        raise RuntimeError(f"Signing {path.name} failed. {attempt.stderr}")


def sign_app(bundle, identity, keychain=None):
    options = ["--options", "runtime", "--entitlements", MAC / "VoiceApp.entitlements"]
    if keychain is not None:
        options.extend(["--keychain", str(keychain)])
    sign(bundle, identity or "-", *options)


def package(location, identity, main_keychain=None):
    if main_keychain is not None:
        if not main_keychain.is_file() or not identity or identity == "-":
            raise ValueError("Main-app signing requires an existing keychain and identity")
    nested_identity = "-" if main_keychain is not None else identity or "-"
    if location.suffix != ".app" or location.exists() or location.is_symlink():
        raise ValueError("Supply a new, unused .app path. This script does not replace installed applications.")
    run(ROOT / "Tools/sparkle.sh")
    info = plistlib.loads((MAC / "Info.plist").read_bytes())
    name = info["CFBundleName"]
    if location.name != name + ".app":
        raise ValueError(f"Build the app as {name}.app")
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("Build with arm64 Command Line Tools on an Apple silicon Mac.")
    location.parent.mkdir(parents=True, exist_ok=True)
    swift = [
        "swift",
        "build",
        "--package-path",
        ROOT,
        "--disable-automatic-resolution",
        "-c",
        "release",
        "-Xlinker",
        "-dead_strip",
        "-j",
        "4",
    ]
    for product in ("VoiceApp", "desktop-mcp"):
        run(*swift, "--product", product)
    bin_dir = Path(run(*swift, "--show-bin-path", text=True, capture_output=True).stdout.strip())
    with tempfile.TemporaryDirectory(prefix=".voice-package-", dir=location.parent) as work:
        bundle = Path(work) / location.name
        contents = bundle / "Contents"
        for subdirectory in ("Resources", "MacOS", "Helpers"):
            (contents / subdirectory).mkdir(exist_ok=True, parents=True)
        info["CFBundleDisplayName"] = info["CFBundleExecutable"] = name
        for key in info:
            if key.endswith("UsageDescription"):
                info[key] = f"Allow {name} to {info[key]}"
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        shutil.copyfile(ROOT / "Resources/AppIcon.icns", contents / "Resources/AppIcon.icns")
        shutil.copyfile(ROOT / "Resources/MenuOrb.png", contents / "Resources/MenuOrb.png")
        guide = (ROOT / "Guide.md").read_text().partition("## Rebuild and verify")[0]
        (contents / "Resources/Guide.md").write_text(guide.rstrip() + "\n")
        app = contents / "MacOS" / name
        mcp = contents / "Helpers/desktop-mcp"
        for product, dest in (("VoiceApp", app), ("desktop-mcp", mcp)):
            shutil.copy(bin_dir / product, dest)
            run("/usr/bin/strip", "-S", "-x", dest)
        assets = contents / "Resources/Assets"
        run(sys.executable, ROOT / "Tools/stage-mac-assets.py", assets)
        run("/bin/chmod", "-R", "u+w,go-w", bundle)
        run("/usr/bin/xattr", "-cr", bundle)
        all_files = list(binaries(bundle))
        dependencies(all_files, repair=True)
        nested = [path for path in all_files if path not in (app, mcp)]

        def private(file):
            # The isolated Python/MLX interpreter loads its own signed native
            # extensions. Harden the main app and MCP, without a library
            # validation exemption on either of those processes.
            relative = str(file.relative_to(assets))
            suffix = hashlib.sha256(relative.encode()).hexdigest()[:24]
            sign(file, nested_identity, "--identifier", "local.voice.private." + suffix)

        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            list(pool.map(private, nested))
        sign(mcp, nested_identity, "--identifier", info["CFBundleIdentifier"] + ".mcp", "--options", "runtime")
        updater = ROOT / ".cache/updater"
        frameworks = contents / "Frameworks"
        frameworks.mkdir()
        run("ditto", updater / "Sparkle.framework", frameworks / "Sparkle.framework")
        shutil.copyfile(updater / "LICENSE", assets / "Licenses/Sparkle.txt")
        shutil.copyfile(MAC / "Models.json", contents / "Resources/Models.json")
        agent = contents / "Helpers/CeramicUpdater"
        shutil.copy(updater / "CeramicUpdater", agent)
        sign(agent, nested_identity, "--identifier", info["CFBundleIdentifier"] + ".updater")
        # Private caches and restrictive umasks can leave parts of a shared
        # installation inaccessible. Only adjust the staged bundle.
        run("/bin/chmod", "-R", "u+rwX,go+rX,go-w", bundle)
        sign_app(bundle, identity, main_keychain)
        run("/usr/bin/codesign", "--verify", "--strict", "--deep", "--verbose=2", bundle)
        if location.exists() or location.is_symlink():
            raise ValueError(f"Destination appeared during the build: {location}")
        bundle.rename(location)
        print("Created", location)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--identity", help="Code signing identity. Defaults to an isolated ad-hoc build.")
    parser.add_argument("--main-keychain", type=Path,
                        help="Use --identity from this keychain only for the main app. Sign nested code ad hoc.")
    args = parser.parse_args()
    package(args.app.expanduser().absolute(), args.identity, args.main_keychain)
