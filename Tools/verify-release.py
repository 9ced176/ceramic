#!/usr/bin/env python3
"""Verify the public update path without GitHub credentials or a running app."""
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import time
import xml.etree.ElementTree as ET

os.chdir(Path(__file__).resolve().parents[1])
info = plistlib.loads(Path("Resources/Info.plist").read_bytes())
build = info["CFBundleVersion"]
folder = Path("Builds.noindex") / build
expected = (folder / "appcast.xml").read_bytes()
su = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
verify = [".cache/updater/bin/sign_update", "--account", info["CFBundleIdentifier"], "--verify"]


def download(url, path):
    subprocess.run(["curl", "-q", "--proto", "=https", "--retry", "2", "-fsSL",
                    "--max-time", "300", "-o", path, url], check=True)


with tempfile.TemporaryDirectory() as tmp:
    feed = Path(tmp) / "appcast.xml"
    deadline = time.monotonic() + 330
    while True:
        download(info["SUFeedURL"], feed)
        subprocess.run([*verify, feed], check=True)
        if feed.read_bytes() == expected:
            break
        if time.monotonic() >= deadline:
            raise SystemExit("Public feed still differs from the signed release")
        print("Waiting for GitHub feed cache", flush=True)
        time.sleep(15)
    item = ET.parse(feed).find("channel/item")
    if item.findtext(su + "version") != build:
        raise SystemExit("Unexpected build")
    for enclosure in [item.find("enclosure"), *item.findall(su + "deltas/enclosure")]:
        asset = enclosure.attrib
        name = asset["url"].rsplit("/", 1)[-1]
        local = folder / name
        archive = Path(tmp) / name
        download(asset["url"], archive)
        if archive.stat().st_size != int(asset["length"]):
            raise SystemExit("Incorrect archive size")
        subprocess.run([*verify, archive, asset[su + "edSignature"]], check=True)
        digest = hashlib.sha256()
        with archive.open("rb") as stream, local.open("rb") as source:
            for block in iter(lambda: stream.read(1048576), b""):
                if source.read(len(block)) != block:
                    raise SystemExit("Published file differs from tested release")
                digest.update(block)
            if source.read(1):
                raise SystemExit("Published file is incomplete")
        print("Verified public feed and signed asset", name, build, digest.hexdigest(), flush=True)
