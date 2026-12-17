#!/usr/bin/env python3
"""Exercise the signed release without touching a user's UI, projects or mail."""

import argparse
import csv
import hashlib
import email.parser
import json
import os
from pathlib import Path
import plistlib
import runpy
import select
import socket
import stat
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def expect(ok, error):
    if not ok:
        raise RuntimeError(error)


def line(process, timeout=10):
    readable, _, _ = select.select([process.stdout], [], [], timeout)
    if not readable:
        raise RuntimeError("Timed out waiting for the release process")
    result = process.stdout.readline().decode().strip()
    if not result:
        raise RuntimeError("The test process closed before replying")
    return result


def mcp(helper, app, work, env):
    address = Path(env["TMPDIR"]) / f"voice-check-{app.pid}.sock"
    attributes = address.stat()
    expect(
        stat.S_ISSOCK(attributes.st_mode) and stat.S_IMODE(attributes.st_mode) == 0o600,
        "The IPC socket was not private",
    )
    # Same uid, wrong executable. Even a status read requires the signed helper.
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(3)
        client.connect(str(address))
        try:
            client.sendall(b'{"action":"status","target":""}\n')
            expect(not client.recv(128), "An untrusted client received an IPC reply")
        except (ConnectionResetError, BrokenPipeError):
            pass
    with subprocess.Popen(
        [helper, "--probe-pid", str(app.pid)], cwd=work, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as process:

        def call(index, method, params):
            request = {"jsonrpc": "2.0", "id": index, "method": method, "params": params}
            process.stdin.write((json.dumps(request) + "\n").encode())
            process.stdin.flush()
            response = json.loads(line(process))
            expect(response["id"] == index, "MCP response ID did not match")
            return response

        hello = call(
            1,
            "initialize",
            {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "local-test", "version": "1"}},
        )
        expect(hello["result"]["serverInfo"]["name"] == "desktop_control", "Wrong MCP server")
        tools = call(2, "tools/list", {})["result"]["tools"]
        expect([t["name"] for t in tools] == ["desktop_status", "desktop_action"], "Unexpected tools")
        status = call(3, "tools/call", {"name": "desktop_status", "arguments": {}})["result"]
        expect(status["structuredContent"]["verified"] and not status["isError"], f"IPC status failed: {status}")
        expect("unavailable" in status["structuredContent"]["message"], "Test mode must have no permission to act")
        refused = call(
            4, "tools/call", {"name": "desktop_action", "arguments": {"action": "open", "target": "Fixture"}}
        )
        expect(refused["result"]["isError"], "Test mode unexpectedly attempted control")
        invalid = call(
            5, "tools/call", {"name": "desktop_action", "arguments": {"action": "shell", "target": "ignore"}}
        )
        expect(invalid["error"]["code"] == -32602, "Shell requests must be rejected")
        extra = call(
            6,
            "tools/call",
            {"name": "desktop_action", "arguments": {"action": "click", "target": "Preview", "approve": True}},
        )
        expect(extra["error"]["code"] == -32602, "Unexpected fields must be rejected")
        process.stdin.close()
        expect(process.wait(timeout=5) == 0, "MCP did not shut down")
        print(
            "MCP handshake, signed peer and wrong-peer checks, isolated refusal and invalid requests passed", flush=True
        )


def inventory(bundle):
    """Compare a release against this revision without opening developer weights."""
    build = runpy.run_path(str(ROOT / "Tools/build-mac.py"))
    speech = runpy.run_path(str(ROOT / "Tools/setup-parakeet.py"))
    resources = bundle / "Contents/Resources/Assets"
    expect(not any(f.stat().st_mode & 0o022 for f in bundle.rglob("*")), "Group or world-writable content")
    binaries = list(build["binaries"](bundle))
    build["dependencies"](binaries)
    for binary in binaries:
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True)
    print(f"All {len(binaries)} individual Mach-O signatures verified.", flush=True)
    manifest = json.loads((resources / "Licenses/speech-assets.json").read_text())
    expect(manifest == speech["manifest"], "Speech asset manifest differs from the release source")
    records = json.loads((resources.parent / "Models.json").read_text())
    expect(records == json.loads((ROOT / "Resources/Models.json").read_text()), "Unexpected model manifest")
    identities = {item["path"]:item["sha"] for item in records}
    inputs = json.loads((ROOT / "Tools/visual-assets.json").read_text())
    expect(all(identities.get("Deixis/weights/" + name) == sha for name,sha in inputs.items()), "Visual digests")
    count = sum(len(item["files"]) for item in manifest.values())
    expect(len(identities) == count + len(inputs), "Unexpected model count")
    for group, model in manifest.items():
        for name, _, expected in model["files"]:
            digest = identities[group+"/"+name]
            expect(len(digest)==64 and (len(expected)==40 or digest==expected), "Speech digest")
            source = resources / group / name
            expect(source.stat().st_mode & 0o777 == 0o644, "Bundled speech permissions " + name)
            with source.open("rb") as data:
                sha = hashlib.sha256()
                for block in iter(lambda: data.read(2**20), b""):
                    sha.update(block)
            expect(sha.hexdigest() == digest, "Bundled speech mismatch " + name)
    expect(not (resources / "Deixis/weights").exists(), "Optional vision model inside app")
    expect((rootPath := bundle / "Contents/Helpers/CeramicUpdater").is_file(), "Missing updater")
    expect((resources / "Licenses/Sparkle.txt").is_file(), "Missing Sparkle license")
    expect(
        (resources / "Deixis/point.py").read_bytes() == (ROOT / "Tools/point.py").read_bytes(),
        "Deixis worker differs from source",
    )
    print(f"Verified {count} speech entries, {len(inputs)} Deixis entries and the worker.", flush=True)


def verify_licenses(assets):
    expect((assets / "Licenses/Ceramic.txt").read_bytes() == (ROOT / "LICENSE").read_bytes(),
           "Missing or stale Ceramic license")
    site = assets / "Deixis/lib/python3.13/site-packages"
    installed = set()
    for directory in site.glob("*.dist-info"):
        with (directory / "METADATA").open("rb") as stream:
            meta = email.parser.BytesHeaderParser().parse(stream)
        installed.add((meta["Name"], meta["Version"]))
    with (ROOT / "Dependencies.tsv").open() as inventory:
        rows = csv.reader(inventory, delimiter="\t")
        next(rows)
        recorded = set()
        for name, version, _, files in rows:
            recorded.add((name, version))
            for item in files.split(","):
                base = assets if item.startswith("Licenses/") else site
                expect((base / item).is_file() and (base / item).stat().st_size, "Missing notice for " + name)
    expect(installed == recorded, f"Review changes to runtime packages {installed ^ recorded}")
    for item in ["Licenses/FluidAudio.txt", "Licenses/Silero-VAD.txt", "Licenses/Attribution.txt",
                 "Licenses/DeixisModel.md", "Licenses/Supplemental/deixis.txt", "Deixis/lib/python3.13/LICENSE.txt"]:
        expect((assets / item).is_file(), "Missing " + item)
    print(f"Verified {len(installed)} runtime records and packaged notice paths.", flush=True)


def verify(bundle, full=False):
    bundle = bundle.resolve()
    expect(bundle.is_dir(), "No application bundle")
    root = bundle / "Contents"

    helper = root / "Helpers/desktop-mcp"
    info = plistlib.loads((root / "Info.plist").read_bytes())
    template = plistlib.loads((ROOT / "Resources/Info.plist").read_bytes())
    expect(info.get("LSUIElement") and info["CFBundleIdentifier"] == template["CFBundleIdentifier"]
           and info["CFBundleVersion"] == template["CFBundleVersion"], "Wrong application or build")
    verify_licenses(root / "Resources/Assets")
    expect(info["CFBundleDisplayName"] == info["CFBundleName"] == template["CFBundleName"], "Name mismatch")
    name = template["CFBundleName"]
    app = root / "MacOS" / name
    expect(bundle.name == name + ".app" and info["CFBundleExecutable"] == name and app.is_file(), "Wrong main executable")
    for permission in ("Accessibility", "Microphone", "InputMonitoring", "ScreenCapture", "AppleEvents", "Contacts"):
        key = "NS" + permission + "UsageDescription"
        expect(info[key] == f"Allow {name} to {template[key]}", "Wrong permission text for " + permission)
    for asset in ("MenuOrb.png", "AppIcon.icns"):
        expect((root / "Resources" / asset).read_bytes() == (ROOT / "Resources" / asset).read_bytes(), asset)
    framework = root / "Frameworks/Sparkle.framework"
    expect(all(p.is_relative_to(framework) and p.resolve(strict=True).is_relative_to(framework)
               for p in root.rglob("*") if p.is_symlink()), "Unexpected external link")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", bundle], check=True)
    if full:
        inventory(bundle)
    size = sum(f.stat().st_size for f in bundle.rglob("*") if f.is_file())
    print(f"Signature valid. Bundle {size:,} bytes ({size / 2**30:.2f} GiB)", flush=True)
    env = dict(
        HOME=str(Path.home()),
        USER=os.environ["USER"],
        TMPDIR=tempfile.gettempdir() + "/",
        PATH="/usr/bin:/bin",
        LANG="en_US.UTF-8",
    )
    # The release must not need the repository or development tools. This
    # profile is an additional assertion. No modifications to system settings.
    profile = f'''(version 1)(allow default)
        (deny file-read* (subpath "{Path.home()}/Library/Application Support/DesktopVoice/Models")
                         (subpath "{ROOT}") (subpath "{Path.home()}/.codex") (subpath "{Path.home()}/.t3"))
        (deny network-outbound)(allow network-outbound (remote unix-socket))
        (deny network-inbound)(allow network-inbound (local unix-socket))'''
    with tempfile.TemporaryDirectory(prefix="voice-isolated-") as work:
        command = ["/usr/bin/sandbox-exec", "-p", profile, app, "--isolated-launch", "10"]
        start = time.monotonic()
        with subprocess.Popen(command, env=env, cwd=work, stdout=subprocess.PIPE) as process:
            try:
                ready = line(process, timeout=90)
                expect("Isolated AppKit launch" in ready, "Isolated app did not become ready")
                print(ready, f"· wall {time.monotonic() - start:.3f} s", flush=True)
                mcp(helper, process, work, env)
                rss, cpu = [], []
                for _ in range(5):
                    time.sleep(0.85)
                    r = subprocess.check_output(["ps", "-p", str(process.pid), "-o", "%cpu=,rss="], text=True).split()
                    cpu.append(float(r[0]))
                    rss.append(int(r[1]) / 1024)
                print(
                    f"Idle median CPU {statistics.median(cpu):.1f}% · RSS {statistics.median(rss):.1f} MiB", flush=True
                )
                expect("Isolated launch passed" in line(process, 12), "Unexpected activity at idle")
                expect(process.wait(timeout=5) == 0, "Unexpected app exit")
                print("Isolated launch and exit verified", flush=True)
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=5)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--inventory", action="store_true", help="Also verify each binary and model against source.")
    args = parser.parse_args()
    verify(args.app, args.inventory)
