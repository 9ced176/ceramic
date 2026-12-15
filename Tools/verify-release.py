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
    asset = item.find("enclosure").attrib
    archive = Path(tmp) / "Ceramic.zip"
    download(asset["url"], archive)
    if archive.stat().st_size != int(asset["length"]):
        raise SystemExit("Incorrect archive size")
    subprocess.run([*verify, archive, asset[su + "edSignature"]], check=True)
    digest = hashlib.sha256()
    with archive.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            digest.update(block)
    print("Verified public feed and signed ZIP", build, digest.hexdigest())
