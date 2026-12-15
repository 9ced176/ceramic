#!/usr/bin/env python3
"""Measure word errors on preset synthetic English voices without playback or a microphone.

This is a secondary, intentionally harder set. It does not gate release and
is not a comparison against human speakers or third-party dictation tools.
"""

import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import unicodedata

# A reference differs from the spoken prompt only for deliberate formatting.
SAMPLES = [
    ("Please keep this as a draft until I have reviewed the attachment.", None),
    ("Don't send the invoice. The amount is wrong.", None),
    ("I didn't ask anyone to delete the original spreadsheet.", None),
    ("The meeting will take place on Friday at eleven in the morning.", None),
    ("Move the appointment from Tuesday to Thursday.", None),
    ("The deposit is two hundred and fifty dollars.", "The deposit is $250."),
    ("It should be fifteen percent, not fifty percent.", "It should be 15%, not 50%."),
    ("Please, please check the details before you send it.", "Please check the details before you send it."),
    ("We can meet Monday, sorry, I mean Thursday.", "We can meet Thursday."),
    ("I can explain what I mean when we speak.", None),
    ("I, um, need a little more time to finish the research.", "I need a little more time to finish the research."),
    ("Make a copy of the project notes and keep the formatting.", None),
    (
        "Hello comma Sam new paragraph can we meet in the morning question mark",
        "Hello, Sam\n\nCan we meet in the morning?",
    ),
    ("Open T three and switch to Superhuman.", "Open T3 and switch to Superhuman."),
    ("Can you check the GitHub repository for me?", None),
    ("The keyboard shortcut should also work in the text editor.", None),
    ("Once the design is ready, the engineer can test it on a second monitor.", None),
    ("Before we continue, could you remind me where we left off?", None),
    ("I want the second thread to have that context.", None),
    ("Find the latest email from Morgan about the launch.", None),
    ("Send, delete, stop.", None),
    ("Do not confirm the send.", None),
    ("Cancel that.", None),
    ("Stop listening.", None),
]
NAMES = ["Samantha", "Ava (Premium)", "Daniel", "Karen", "Moira", "Rishi", "Tessa"]


def words(s):
    text = unicodedata.normalize("NFKC", s).casefold().replace("’", "'")
    return re.findall(r"[a-z0-9']+", text)


def distance(a, b):
    scores = list(range(len(b) + 1))
    for i, word in enumerate(a, 1):
        row = [i]
        for j, other in enumerate(b, 1):
            row.append(min(row[-1] + 1, scores[j] + 1, scores[j - 1] + (word != other)))
        scores = row
    return scores[-1]


def evaluate(bundle, report):
    app = bundle.resolve() / "Contents/MacOS" / bundle.stem
    if not app.is_file():
        raise ValueError("Use a built app bundle")
    if report and report.exists():
        raise ValueError("Use a fresh report path")
    catalog = subprocess.check_output(["/usr/bin/say", "-v", "?"], text=True)
    names = [n for n in NAMES if any(line.startswith(n + " ") for line in catalog.splitlines())]
    if len(names) < 2:
        raise RuntimeError("At least two of the test voices are needed")
    outputs = []
    with tempfile.TemporaryDirectory(prefix="local-voices-") as temp:
        folder = Path(temp)
        profile = "(version 1)(allow default)(deny network-outbound)(allow network-outbound (remote unix-socket))"
        isolate = ["/usr/bin/sandbox-exec", "-p", profile]
        inputs = {}
        for i, voice in enumerate(names):
            for j, (script, expected) in enumerate(SAMPLES):
                wav = folder / f"{i}-{j}.wav"
                speed = (152, 183, 214)[(i + j) % 3]
                subprocess.run(
                    [
                        *isolate,
                        "/usr/bin/say",
                        "-v",
                        voice,
                        "-r",
                        str(speed),
                        "-o",
                        wav,
                        "--file-format=WAVE",
                        "--data-format=LEI16@16000",
                        script,
                    ],
                    timeout=25,
                    check=True,
                )
                inputs[wav.name] = (voice, speed, script, expected or script)
            print("Generated in memory or temporary storage:", voice, flush=True)
        env = dict(PATH="/usr/bin:/bin", LANG="en_US.UTF-8", HOME=temp, TMPDIR=temp + "/", USER=os.environ["USER"])
        result = subprocess.run(
            [*isolate, app, "--transcribe", *inputs.keys()],
            cwd=temp,
            env=env,
            capture_output=True,
            text=True,
            check=True,
            timeout=250,
        )
        for line in result.stdout.splitlines():
            if not line.startswith("{"):
                continue
            row = json.loads(line)
            voice, speed, script, expected = inputs[row["file"]]
            left, right = words(expected), words(row["formatted"])
            entry = {
                "voice": voice,
                "rate": speed,
                "spoken": script,
                "reference": expected,
                "raw": row["text"],
                "result": row["formatted"],
                "changes": distance(left, right),
                "words": len(left),
                "seconds": row["seconds"],
                "audio": row["duration"],
            }
            outputs.append(entry)
        if len(outputs) != len(inputs):
            raise RuntimeError("Missing recognition result")
    changes = sum(e["changes"] for e in outputs)
    total = sum(e["words"] for e in outputs)
    seconds = sum(e["audio"] for e in outputs)
    exact = sum(e["changes"] == 0 for e in outputs)
    clean = [
        e
        for e in outputs
        if "not" in words(e["reference"]) or "don't" in words(e["reference"]) or "didn't" in words(e["reference"])
    ]
    retained = sum(any(t in words(e["result"]) for t in ["not", "don't", "didn't"]) for e in clean)
    print(
        f"{len(names)} voices, {len(outputs)} clips, {seconds:.1f} seconds of speech. "
        f"{exact} word-for-word matches, {changes} edits on {total} words ({100 * changes / total:.2f}% WER)."
    )
    print(
        f"Negation retained in {retained}/{len(clean)}. Median decode {statistics.median(e['seconds'] for e in outputs) * 1000:.1f} ms."
    )
    if report:
        with report.open("x") as f:
            json.dump(outputs, f, indent=2)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("app", type=Path)
    cli.add_argument("--report", type=Path)
    args = cli.parse_args()
    evaluate(args.app, args.report)
