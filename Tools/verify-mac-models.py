#!/usr/bin/env python3
"""Offline packaged inference and timing. All inputs come from the synthetic suite."""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]


def require(condition, explanation):
    if not condition:
        raise RuntimeError(explanation)


def benchmark(app, folder):
    executable = app.resolve() / "Contents/MacOS" / app.stem
    require(executable.is_file() and ROOT not in executable.parents, "Use a packaged copy outside the checkout.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "--deep", app], check=True)
    home = Path.home()
    denied = [
        ROOT,
        home / ".codex",
        home / ".t3",
        home / ".cache/huggingface",
        home / ".cache/torch",
        home / ".local/share/uv",
        home / "Developer",
        home / "Documents",
        home / "Desktop",
    ]

    def rule(path):
        return '(subpath "' + str(path).replace("\\", "\\\\").replace('"', '\\"') + '")'

    forbidden = " ".join(map(rule, denied))
    profile = f"""(version 1)(allow default)
        (deny file-read* file-write* {forbidden})
        (deny network-outbound)(allow network-outbound (remote unix-socket))
        (deny network-inbound)(allow network-inbound (local unix-socket))"""
    with tempfile.TemporaryDirectory(prefix="voice-offline-") as temporary:
        work = Path(temporary)
        env = dict(
            HOME=str(work), USER=os.environ["USER"], TMPDIR=str(work) + "/", PATH="/usr/bin:/bin", LANG="en_US.UTF-8"
        )
        manifest = json.loads((folder / "manifest.json").read_text())
        names = sorted(manifest) + ["noisy", "long", "background", "silence", "cough"]
        for name in names:
            require(re.fullmatch("[A-Za-z]+", name), "Use only the generated fixture manifest.")
            base = folder
            if name in ("silence", "cough"):
                import wave, random, struct
                rng = random.Random(991)
                with wave.open(str(work / f"{name}.wav"), "wb") as output:
                    output.setparams((1, 2, 16000, 0, "NONE", ""))
                    output.writeframes(b"".join(struct.pack("<h", rng.randrange(-4100, 4100) if name == "cough" and 4000 < i < 6500 else 0) for i in range(24000)))
            else:
                shutil.copyfile(base / f"{name}.wav", work / f"{name}.wav")

        def run(command, *args):
            start = time.monotonic()
            with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
                proc = subprocess.Popen(
                    ["/usr/bin/sandbox-exec", "-p", profile, executable, command, *args],
                    env=env,
                    cwd=work,
                    stdout=output,
                    stderr=errors,
                )
                peak_kb = 0
                try:
                    while proc.poll() is None:
                        require(time.monotonic() - start < 150, "Release diagnostic timed out")
                        children = subprocess.run(
                            ["/usr/bin/pgrep", "-P", str(proc.pid)], capture_output=True, text=True
                        ).stdout.split()
                        pids = [str(proc.pid), *children]
                        sizes = subprocess.run(
                            ["/bin/ps", "-p", ",".join(pids), "-o", "rss="], capture_output=True, text=True
                        ).stdout.split()
                        peak_kb = max(peak_kb, sum(int(s) for s in sizes))
                        time.sleep(0.18)
                finally:
                    if proc.poll() is None:
                        proc.terminate()
                        proc.wait(timeout=8)
                output.seek(0)
                errors.seek(0)
                lines = output.read().decode().splitlines()
                for line in lines:
                    if not line.startswith("{"):
                        print(line, flush=True)
                if proc.returncode != 0:
                    raise RuntimeError(errors.read().decode()[-1800:])
                print(
                    f"{command} · sampled peak aggregate RSS {peak_kb / 1024:.1f} MiB · wall {time.monotonic() - start:.2f} s",
                    flush=True,
                )
                return [json.loads(line) for line in lines if line.startswith("{")]

        # A fresh installation has no previously downloaded speech or VAD models.
        normal_profile = profile
        profile += f'\n(deny file-read* {rule(home / "Library/Application Support/DesktopVoice/Models")})'
        responses = run("--transcribe", *(str(work / f"{n}.wav") for n in names))
        records = {Path(item["file"]).stem: item for item in responses}
        require(set(records) == set(names), "Missing speech result")
        references = {k: row["text"] for k, row in manifest.items()}
        references.update(
            {
                "approve": "Confirm send 46.",
                "approveLaunch": "Confirm launch 46.",
                "approveShare": "Confirm share 46.",
                "money": "The total was $345.10.",
                "date": "We can meet on Thursday at 3:30 in the afternoon.",
                "correction": "We can meet Wednesday.",
                "punctuation": "Hello, Morgan\n\nI can meet on Friday.",
                "noisy": references["clean"],
            }
        )

        def tokens(text):
            return re.findall(r"[a-z0-9']+", text.casefold().replace("’", "'"))

        mismatches = []
        for key, expected in references.items():
            row = records[key]
            if tokens(row["formatted"]) != tokens(expected):
                mismatches.append(key)
                print(f"Mismatch for {key}: {row['formatted']}")
            require(row["utterances"] >= 1, "Missed speech endpoint for " + key)
        for name in ("background", "cough", "silence"):
            item = records[name]
            require(not item["text"] and item["utterances"] == 0, "Spurious speech or turn in " + name)
        for name in ("date", "money", "correction", "punctuation", "literal", "deny", "stop"):
            require(records[name]["formatted"] == references[name], "Formatting mismatch in " + name)
        long = records["long"]
        for phrase in ("updated schedule", "3:30", "final design", "not approve", "project notes", "$345.10"):
            require(long["formatted"].casefold().count(phrase) == 3, "Long speech missed or repeated " + phrase)
        durations = sorted(records[k]["seconds"] * 1000 for k in references)
        print(
            f"Short speech · {len(references) - len(mismatches)}/{len(references)} normalized word sequences matched."
            f" Median decode {statistics.median(durations):.1f} ms · p95 {durations[int(0.95 * len(durations))]:.1f} ms."
        )
        print(
            f"Long speech · {long['duration']:.1f} s of audio in {long['seconds']:.3f} s. Three non-speech inputs rejected."
        )
        require(not mismatches, f"Check speech changes in {mismatches}")
        run("--check-feedback")
        profile = normal_profile
        run("--check-deixis")
        print(
            "Offline release checks passed with the checkout, development assets, T3, Codex and IP network unavailable."
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("synthetic", type=Path, help="Output directory of voice-fixtures-mac.py")
    options = parser.parse_args()
    benchmark(options.app, options.synthetic)
