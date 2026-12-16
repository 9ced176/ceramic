#!/usr/bin/env python3
"""Prepare a signed Ceramic release. Publishing requires --publish."""
import argparse
import email.utils
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess as sp
import tempfile
import xml.etree.ElementTree as ET

os.chdir(Path(__file__).resolve().parents[1])
repo = "jdavies69/ceramic-releases"
remote = "https://github.com/" + repo
public = Path(".cache/public")
tools = Path(".cache/updater/bin")
namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", namespace)
su = "{" + namespace + "}"
account = "local.desktop.voice"
sign = [tools / "sign_update", "--account", account]


def run(*args):
    return sp.check_output(args, text=True).strip()


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def identity(app):
    run("codesign", "--verify", "--deep", "--strict", app)
    return sp.check_output(["codesign", "-dvvv", app], stderr=sp.STDOUT,
                           text=True).split("\nCDHash=")[1].splitlines()[0]


def verify_speech_access(bundle):
    assets = bundle / "Contents/Resources/Assets"
    for record in json.loads(Path("Resources/Models.json").read_text()):
        if record["path"].startswith(("ultra/", "vad/")):
            path = assets / record["path"]
            require(path.is_file() and (path.stat().st_mode & 0o777) == 0o644,
                    "Check packaged speech access for " + record["path"])


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            digest.update(block)
    return "sha256:" + digest.hexdigest()


def delta_bases(items, beta):
    prior = [int(node.findtext(su + "version")) for node in items]
    stable = [int(node.findtext(su + "version")) for node in items if node.find(su + "channel") is None]
    beta_builds = [int(node.findtext(su + "version")) for node in items if node.findtext(su + "channel") == "beta"]
    bases = []
    if beta:
        if prior:
            bases.append(max(prior))
        if stable and max(stable) not in bases:
            bases.append(max(stable))
    else:
        if stable:
            bases.append(max(stable))
        if beta_builds and max(beta_builds) > max(stable, default=0):
            bases.append(max(beta_builds))
    return sorted(set(bases), reverse=True)


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--notes", type=Path, required=True)
parser.add_argument("--beta", action="store_true")
parser.add_argument("--publish", action="store_true")
options = parser.parse_args()
info = plistlib.loads(Path("Resources/Info.plist").read_bytes())
version = info["CFBundleShortVersionString"]
build = info["CFBundleVersion"]
require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){2}", version) and build.isdigit(), "Invalid version")
tag = "v" + version + ("-beta." + build if options.beta else "")
folder = Path("Builds.noindex") / build
app = folder / "Ceramic.app"
metadata = plistlib.loads((app / "Contents/Info.plist").read_bytes())
for key in ("CFBundleVersion", "CFBundleShortVersionString", "SUFeedURL", "SUPublicEDKey"):
    require(metadata[key] == info[key], "Stale package " + key)
require(metadata["CFBundleIdentifier"] == account and metadata["SURequireSignedFeed"]
        and metadata["SUVerifyUpdateBeforeExtraction"], "Wrong package or missing signature checks")
require(run(tools / "generate_keys", "--account", account, "-p") == metadata["SUPublicEDKey"],
        "Wrong Keychain account")
for name, marker in [("launch", "Isolated launch and exit verified"), ("tests", "✔ Test run with"),
                     ("models", "Offline release checks passed")]:
    require(marker in (folder / "Verification" / (name + ".log")).read_text(), "Check " + name)
if not public.exists():
    run("git", "clone", remote + ".git", public)
git = ["git", "-C", public]
require(run(*git, "remote", "get-url", "origin") == remote + ".git"
        and run(*git, "branch", "--show-current") == "main"
        and not run(*git, "status", "--porcelain"), "Check distribution checkout")
run(*git, "pull", "--ff-only")
feed = public / "appcast.xml"
run(*sign, "--verify", feed)
tree = ET.parse(feed)
channel = tree.find("channel")
prior_items = channel.findall("item")
prior = [int(node.findtext(su + "version")) for node in prior_items]
require(int(build) > max(prior, default=0), "Increase CFBundleVersion")
item = ET.Element("item")
channel.insert(len(channel) - len(prior), item)
ET.SubElement(item, "title").text = "Ceramic " + tag[1:]
ET.SubElement(item, "pubDate").text = email.utils.formatdate(usegmt=True)
ET.SubElement(item, su + "version").text = build
ET.SubElement(item, su + "shortVersionString").text = version
ET.SubElement(item, su + "minimumSystemVersion").text = metadata["LSMinimumSystemVersion"]
if options.beta:
    ET.SubElement(item, su + "channel").text = "beta"
ET.SubElement(item, "description", {su + "format": "plain-text"}).text = options.notes.read_text()
assets = []


def enclose(parent, path, extra):
    require(path.stat().st_size < 2**31, "GitHub asset too large")
    signature = run(*sign, "-p", path)
    run(*sign, "--verify", path, signature)
    ET.SubElement(parent, "enclosure", {"url": remote + "/releases/download/" + tag + "/" + path.name,
                  "length": str(path.stat().st_size), "type": "application/octet-stream",
                  su + "edSignature": signature, **extra})
    assets.append(path)


archive = folder / ("Ceramic-" + tag[1:] + ".zip")
requirement = sp.check_output(["codesign", "-dr", "-", app], stderr=sp.STDOUT, text=True)
require('identifier "local.desktop.voice" and certificate leaf = H"25d9965739f199dccaf40ec432dee159fe97c60d"'
        in requirement, "Unexpected Ceramic signing identity. Review CUTOVER.md before changing signers.")
expected = identity(app)
verify_speech_access(app)
with tempfile.TemporaryDirectory() as temp:
    if not archive.exists():
        run("ditto", "-c", "-k", "--keepParent", "--norsrc", app, archive)
    run("ditto", "-xk", archive, temp)
    require(list(Path(temp).iterdir()) == [Path(temp) / app.name]
            and identity(Path(temp) / app.name) == expected, "Rebuild stale ZIP")
    verify_speech_access(Path(temp) / app.name)
enclose(item, archive, {})
deltas = None
for base in delta_bases(prior_items, options.beta):
    old = folder.parent / str(base) / app.name
    if old.exists():
        identity(old)
        patch = folder / f"Ceramic-{base}-{build}.delta"
        delta = tools / "BinaryDelta"
        patch.unlink(missing_ok=True)
        run(delta, "create", "--compression", "lzfse", old, app, patch)
        if patch.stat().st_size < archive.stat().st_size:
            with tempfile.TemporaryDirectory() as temp:
                result = Path(temp) / app.name
                run(delta, "apply", old, result, patch)
                require(identity(result) == expected, "Invalid delta")
                verify_speech_access(result)
            if deltas is None:
                deltas = ET.SubElement(item, su + "deltas")
            enclose(deltas, patch, {su + "deltaFrom": str(base)})
candidate = folder / "appcast.xml"
ET.indent(tree)
tree.write(candidate, encoding="utf-8", xml_declaration=True)
run(*sign, candidate)
run(*sign, "--verify", candidate)
print("Verified", tag, assets, flush=True)
if not options.publish:
    raise SystemExit(0)
gh = ["gh", "release"]
target = [tag, "--repo", repo]
view = gh + ["view", *target, "--json", "isDraft,isPrerelease,assets,body"]
if sp.run(view, stdout=sp.DEVNULL).returncode:
    run(*gh, "create", *target, "--draft", "--title", "Ceramic " + tag[1:],
        "--notes-file", options.notes, *(["--prerelease"] if options.beta else []), *assets)
release = json.loads(run(*view))
require(release["isPrerelease"] == options.beta and release["body"].strip() == options.notes.read_text().strip(),
        "Check release notes and channel")
expected_assets = {a.name: sha(a) for a in assets}
if release["isDraft"]:
    # A failed upload may leave an empty or partial draft. Resume only missing
    # files and never overwrite a different asset or an existing public release.
    uploaded = {a["name"]: a["digest"] for a in release["assets"]}
    require(uploaded.items() <= expected_assets.items(), "Check conflicting draft assets")
    for asset in assets:
        if asset.name not in uploaded:
            run(*gh, "upload", *target, asset)
    release = json.loads(run(*view))
require({a["name"]: a["digest"] for a in release["assets"]} == expected_assets,
        "Check uploaded assets and SHA-256 digests")
if release["isDraft"]:
    run(*gh, "edit", *target, "--draft=false", "--latest=" + ("false" if options.beta else "true"))
require(not json.loads(run(*view))["isDraft"], "Still draft")
feed.write_bytes(candidate.read_bytes())
run(*git, "add", "appcast.xml")
run(*git, "commit", "-m", "Publish Ceramic " + tag)
run(*git, "push", "origin", "main")
print(remote + "/releases/tag/" + tag)
