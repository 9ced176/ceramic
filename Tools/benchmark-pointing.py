#!/usr/bin/env python3
"""Measure how often Ceramic picks the right spot for a named control.

Runs the app's own label reading, Dexter and target choice on public
screenshots. Nothing on your screen is captured and nothing is clicked. The
default set is small and pauses between model calls to leave the GPU free.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
CASES = ROOT / "Tools/pointing-cases.json"
CACHE = ROOT / ".cache/pointing-benchmark"
APP = Path("/Applications/Ceramic.app")
KINDS = ("label", "icon", "absent")


class Remote(io.RawIOBase):
    """A seekable remote file, so a few images don't need a 1.3 GB archive."""

    def __init__(self, url):
        self.url, self.offset = url, 0
        with urllib.request.urlopen(urllib.request.Request(url, method="HEAD"), timeout=60) as response:
            self.length = int(response.headers["Content-Length"])

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.offset

    def seek(self, offset, whence=io.SEEK_SET):
        self.offset = offset + {io.SEEK_SET: 0, io.SEEK_CUR: self.offset, io.SEEK_END: self.length}[whence]
        return self.offset

    def readinto(self, buffer):
        end = min(self.offset + len(buffer), self.length)
        if end <= self.offset:
            return 0
        request = urllib.request.Request(self.url, headers={"Range": f"bytes={self.offset}-{end - 1}"})
        with urllib.request.urlopen(request, timeout=120) as response:
            if response.status != 206:
                raise OSError("The image host ignored a partial download request.")
            data = response.read()
        buffer[: len(data)] = data
        self.offset += len(data)
        return len(data)


def fetch(spec, names):
    """Download missing screenshots and accept only the recorded contents."""

    def digest(path):
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def save(name, data):
        if hashlib.sha256(data).hexdigest() != spec["images"][name]["sha256"]:
            raise RuntimeError("A screenshot didn't match its recorded checksum: " + name)
        path = CACHE / "images" / name
        path.parent.mkdir(parents=True, exist_ok=True)
        partial = path.with_name(path.name + ".part")
        partial.write_bytes(data)
        partial.replace(path)

    def base(source):
        dataset, revision = spec["sources"][source].split("@")
        return f"https://huggingface.co/datasets/{dataset}/resolve/{revision}/"

    def missing(name):
        path = CACHE / "images" / name
        return not path.is_file() or digest(path) != spec["images"][name]["sha256"]

    needed = [name for name in names if missing(name)]
    if not needed:
        return
    print(f"Downloading {len(needed)} public screenshots to {CACHE.relative_to(ROOT)}", flush=True)

    def direct(name):
        url = base("pro") + "images/" + urllib.parse.quote(name.split("/", 1)[1])
        with urllib.request.urlopen(url, timeout=120) as response:
            save(name, response.read())

    with ThreadPoolExecutor(6) as pool:
        list(pool.map(direct, [n for n in needed if n.startswith("pro/")]))
    packed = [n for n in needed if n.startswith("v2/")]
    if packed:
        remote = io.BufferedReader(Remote(base("v2") + "screenspotv2_image.zip"), 1 << 20)
        with zipfile.ZipFile(remote) as archive:
            for name in packed:
                save(name, archive.read("screenspotv2_image/" + name.split("/", 1)[1]))


def stage(app, folder):
    """Use the installed Dexter runtime and weights with this checkout's worker."""
    runtime = app / "Contents/Resources/Assets/Dexter"
    inventory = app / "Contents/Resources/Models.json"
    if not inventory.is_file():
        raise RuntimeError("Install Ceramic, choose a built copy with --app, or use --no-model.")
    digest = hashlib.sha256(inventory.read_bytes()).hexdigest()[:16]
    weights = Path.home() / "Library/Application Support/DesktopVoice/Models" / digest / "Dexter/weights"
    if not (runtime / "bin/python3.13").exists() or not (weights / "pretrained_model/model.safetensors").exists():
        raise RuntimeError("Download Dexter in Ceramic's Settings → Models, or use --no-model.")
    target = folder / "assets/Dexter"
    target.mkdir(parents=True)
    for item in runtime.iterdir():
        if item.name not in ("point.py", "weights"):
            (target / item.name).symlink_to(item)
    (target / "weights").symlink_to(weights)
    shutil.copy(ROOT / "Tools/point.py", target / "point.py")
    return target.parent


def supplied(path):
    """Read another model's answers: one {"id", "x", "y"} or {"id", "none": true} per line."""
    points = {}
    for line in path.read_text().splitlines():
        if line.strip():
            row = json.loads(line)
            points[row["id"]] = None if row.get("none") else [float(row["x"]), float(row["y"])]
    return points


def run(items, arguments, points):
    with tempfile.TemporaryDirectory(prefix="pointing-") as temporary:
        work = Path(temporary)
        (work / "cases.json").write_text(json.dumps(items))
        env = dict(os.environ, CERAMIC_POINTING_CASES=str(work / "cases.json"))
        env.update(CERAMIC_POINTING_OUTPUT=str(work / "output.json"), CERAMIC_POINTING_PAUSE=str(arguments.pause))
        env.pop("CERAMIC_POINTING_ASSETS", None)
        if points is None and not arguments.no_model:
            env["CERAMIC_POINTING_ASSETS"] = str(stage(arguments.app, work))
        print("Building and starting. The first run can take a minute.", flush=True)
        command = [ROOT / "Tools/test", "--filter", "PointingBenchmark"]
        log = []
        with subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as process:
            for line in process.stdout:
                log.append(line)
                if line.startswith("benchmark "):
                    print("  " + line[len("benchmark ") :].strip(), flush=True)
        if process.returncode or not (work / "output.json").is_file():
            raise RuntimeError("The benchmark didn't finish.\n" + "".join(log[-30:]))
        return {row["id"]: row for row in json.loads((work / "output.json").read_text())}


def verdict(case, point):
    """right, wrong or refused. Text allows the same margin as Ceramic's label check."""
    if case["kind"] == "absent":
        return "wrong" if point else "right"
    if not point:
        return "refused"
    x, y = (28, 18) if case["kind"] == "label" else (0, 0)
    scale = max(1, max(case["size"]) / 1920)
    left, top, right, bottom = case["box"]
    inside = left - x * scale <= point[0] <= right + x * scale and top - y * scale <= point[1] <= bottom + y * scale
    return "right" if inside else "wrong"


def interval(count, total):
    p, z = count / total, 1.96
    middle, spread = p + z * z / 2 / total, z * math.sqrt(p * (1 - p) / total + z * z / 4 / total / total)
    return tuple(100 * (middle + sign * spread) / (1 + z * z / total) for sign in (-1, 1))


def summarize(cases, rows, has_pointer):
    titles = {"label": "Named labels", "icon": "Described icons", "absent": "Not on screen"}
    print(f"\n{'':32}{'right':>7}{'wrong':>7}{'refused':>9}   right, 95% range")
    results = {}
    for kind in KINDS:
        group = [c for c in cases if c["kind"] == kind]
        if not group:
            continue
        for name, field in (("", "target"), (" · model alone", "pointer"))[: 2 if has_pointer else 1]:
            marks = {c["id"]: verdict(c, rows[c["id"]].get(field)) for c in group}
            if not name:
                results.update(marks)
            values = list(marks.values())
            right = values.count("right")
            low, high = interval(right, len(values))
            # Refusing is the right answer for something that isn't there.
            refused = "" if kind == "absent" else values.count("refused")
            print(
                f"{titles[kind] + name:32}{right:>7}{values.count('wrong'):>7}{refused:>9}"
                f"   {100 * right / len(values):.0f}% ({low:.0f}–{high:.0f}) of {len(values)}"
            )
    found = [rows[c["id"]]["labels"] for c in cases if c["kind"] == "label"]
    if found:
        print(f"\nLabel reader found {sum(n > 0 for n in found)} of {len(found)} named labels.")
    for field, title in (("read", "Reading"), ("point", "Dexter")):
        times = sorted(r[field] for r in rows.values() if field in r)
        if times:
            print(f"{title}: median {statistics.median(times):.2f} s, slowest 5% over {times[int(0.95 * (len(times) - 1))]:.2f} s")
    return results


def compare(name, results):
    previous = json.loads(saved(name).read_text())
    shared = [i for i in results if i in previous["results"]]
    before = {i: previous["results"][i] == "right" for i in shared}
    after = {i: results[i] == "right" for i in shared}
    gained, lost = (sum(a[i] and not b[i] for i in shared) for a, b in ((after, before), (before, after)))
    total = gained + lost
    # Exact two-sided sign test on the cases that changed.
    tail = sum(math.comb(total, k) for k in range(min(gained, lost) + 1)) / 2**total if total else 1
    chance = min(1, 2 * tail)
    print(f"\nAgainst “{name}” ({previous['commit']}) on {len(shared)} shared cases: {gained} fixed, {lost} broken.")
    if total:
        print("That's unlikely to be chance." if chance < 0.05 else "That could be chance. Try --full before deciding.")


def saved(name):
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,60}", name) or name.startswith("."):
        raise ValueError("Use letters, numbers, dots and dashes in a result name.")
    return CACHE / "results" / (name + ".json")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--full", action="store_true", help="use every case instead of the quick set")
    parser.add_argument("--kind", choices=KINDS, help="use only one kind of case")
    parser.add_argument("--no-model", action="store_true", help="measure label reading alone, without Dexter")
    parser.add_argument("--points", type=Path, help="score another model's answers instead of running Dexter")
    parser.add_argument("--export", type=Path, help="write the cases and image paths for another model, then stop")
    parser.add_argument("--save", metavar="NAME", help="keep this result for later comparison")
    parser.add_argument("--compare", metavar="NAME", help="compare with a saved result")
    parser.add_argument("--pause", type=float, default=6, help="rest after each model call, as a multiple of its time")
    parser.add_argument("--app", type=Path, default=APP, help="app that supplies the Dexter runtime")
    arguments = parser.parse_args()
    if arguments.points and arguments.no_model:
        parser.error("Choose --points or --no-model.")
    if not 0 <= arguments.pause <= 20:
        parser.error("Choose a pause between 0 and 20.")
    for name in filter(None, (arguments.save, arguments.compare)):
        saved(name)
    if arguments.compare and not saved(arguments.compare).is_file():
        parser.error("No saved result has that name.")

    spec = json.loads(CASES.read_text())
    points = supplied(arguments.points) if arguments.points else None
    cases = [
        dict(case, size=spec["images"][case["image"]]["size"])
        for case in spec["cases"]
        if (arguments.full or spec["images"][case["image"]].get("quick"))
        and arguments.kind in (None, case["kind"])
        and (points is None or case["id"] in points)
    ]
    if not cases:
        parser.error("No cases match. Check --kind, --points and --full.")
    cases.sort(key=lambda c: c["image"])
    fetch(spec, sorted({c["image"] for c in cases}))
    items = []
    for case in cases:
        item = dict(id=case["id"], text=case["text"], path=str(CACHE / "images" / case["image"]), width=case["size"][0])
        if points and points[case["id"]]:
            item["pointer"] = points[case["id"]]
        items.append(item)
    if arguments.export:
        arguments.export.write_text("".join(json.dumps(i, ensure_ascii=False) + "\n" for i in items))
        print(f"Wrote {len(items)} cases. Answer in original image pixels, then pass the file to --points.")
        return

    print(f"{len(cases)} cases on {len({c['image'] for c in cases})} screenshots")
    rows = run(items, arguments, points)
    results = summarize(cases, rows, not arguments.no_model)
    if arguments.compare:
        compare(arguments.compare, results)
    if arguments.save:
        path = saved(arguments.save)
        path.parent.mkdir(parents=True, exist_ok=True)
        commit = subprocess.check_output(["git", "describe", "--always", "--dirty"], cwd=ROOT, text=True).strip()
        path.write_text(json.dumps(dict(commit=commit, results=results, rows=rows)))
        print("\nSaved as " + arguments.save)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, OSError) as error:
        sys.exit(f"Benchmark stopped: {error}")
    except KeyboardInterrupt:
        sys.exit("\nStopped.")
