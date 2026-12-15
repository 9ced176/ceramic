#!/usr/bin/env python3
"""Build an explicitly synthetic offline evaluation set. Never records or plays audio."""

import array
import json
from pathlib import Path
import random
import subprocess
import sys
import wave

DATA = [
    ("open", "Open T3."),
    ("project", "Start a new thread in Studio to review the menu."),
    (
        "batch",
        "Start three threads in Studio. Ask the first to check the menu, the second to check the layout, and the third to write a guide.",
    ),
    ("switch", "Switch to Superhuman."),
    ("find", "Find the latest email from Morgan about the design review."),
    ("share", "Give that context to the second thread."),
    ("reply", "Draft a reply saying Tuesday works for me."),
    ("send", "Send it."),
    ("approve", "Confirm send forty six."),
    ("approveLaunch", "Confirm launch forty six."),
    ("approveShare", "Confirm share forty six."),
    ("cancel", "Cancel."),
    ("stop", "Stop."),
    ("literal", "Send, delete, stop."),
    ("deny", "Don't send it."),
    ("insert", "I will not approve the order. Please call me before you send it."),
    ("money", "The total was three hundred and forty five dollars and ten cents."),
    ("date", "We can meet on Thursday at three thirty in the afternoon."),
    ("punctuation", "Hello comma Morgan new paragraph I can meet on Friday."),
    ("correction", "We can meet Tuesday, sorry, I mean Wednesday."),
    ("guide", "Show me the preview button."),
    ("negative", "Do not click send."),
    ("answer", "The second one."),
    ("rapid", "The final design includes the revised layout and a separate section for the new controls."),
    ("clean", "Please look at the updated schedule and let me know what you think."),
    ("vocabulary", "Open the shared folder in Finder and look for the project notes."),
]


def write(path, values):
    with wave.open(str(path), "wb") as f:
        f.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        f.writeframes(array.array("h", values).tobytes())


def pcm(file):
    with wave.open(str(file), "rb") as f:
        return array.array("h", f.readframes(f.getnframes()))


def produce(folder):
    folder.mkdir(parents=True, exist_ok=True)
    voices = subprocess.check_output(["/usr/bin/say", "-v", "?"], text=True)
    other = "Ava (Premium)" if "Ava (Premium)" in voices else "Samantha"
    manifest = {}
    for i, (name, text) in enumerate(DATA):
        voice = "Samantha" if i < 13 or i % 2 == 0 else other
        speed = 224 if name == "rapid" else 168
        file = folder / f"{name}.wav"
        subprocess.run(
            [
                "/usr/bin/say",
                "-v",
                voice,
                "-r",
                str(speed),
                "-o",
                file,
                "--file-format=WAVE",
                "--data-format=LEI16@16000",
                text,
            ],
            check=True,
        )
        manifest[name] = dict(text=text, voice=voice, speed=speed)
    rng = random.Random(811)

    def noise():
        return int(rng.gauss(0, 135))

    write(folder / "background.wav", [noise() for _ in range(6 * 16000)])
    write(folder / "noisy.wav", [min(32767, max(-32768, s + noise())) for s in pcm(folder / "clean.wav")])
    names = ["clean", "date", "rapid", "insert", "vocabulary", "money"]
    combined = array.array("h")
    for name in names * 3:
        combined.extend(pcm(folder / (name + ".wav")))
        combined.extend([0] * 9600)
    write(folder / "long.wav", combined)
    (folder / "manifest.json").write_text(json.dumps(manifest, indent=2))
    print(
        f"Generated {len(DATA)} utterances, noise, one noisy utterance and a {len(combined) / 16000:.1f} s recording."
    )


if __name__ == "__main__":
    produce(Path(sys.argv[1]))
