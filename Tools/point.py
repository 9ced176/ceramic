"""Stateless visual proposal service using Deixis on MLX and no OS input APIs."""
import base64
import io
import json
import os
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
for key in ("HF_HUB_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "TRANSFORMERS_OFFLINE", "DO_NOT_TRACK"):
    os.environ[key] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"


def restrict(name, _):
    if name.startswith("socket.") and name not in {"socket.__new__"}:
        raise PermissionError("Network disabled")


sys.addaudithook(restrict)
# Libraries may print while loading. Keep stdout for replies alone.
replies = os.fdopen(os.dup(1), "w")
os.dup2(2, 1)
import mlx.core as mx
from mlx_vlm import generate, load
from mlx_vlm.prompt_utils import apply_chat_template
from PIL import Image

# A window capture is at most 1920 pixels wide. Larger inputs are reduced.
PIXELS = 4_000_000
GRID = 1000


def axis(name):
    return {"description": f"{name} coordinate as integer in [0, {GRID}]", "maximum": GRID, "minimum": 0,
            "title": name, "type": "integer"}


# Deixis was trained on this exact text, including Python's dict formatting.
SCHEMA = {"anyOf": [
    {"properties": {"x": axis("X"), "y": axis("Y")}, "required": ["x", "y"],
     "title": "VisualLocalizerOutput", "type": "object"},
    {"properties": {"not_found": {"const": True, "title": "Not Found", "type": "boolean"}},
     "required": ["not_found"], "title": "NotFound", "type": "object"},
]}
PROMPT = (
    "Localize an element on the GUI image according to the provided target and output a click position.\n"
    f" * You must output a valid JSON following the format: {SCHEMA}\n"
    ' * If the target is not visible on the screen, output {"not_found": true} instead.\n'
    " Your target is:\n"
)


def parse(text, width, height):
    """Accept only one whole-number point on the grid, projected into the source image."""
    start = text.find("{")
    if start < 0:
        return {"error": "invalid"}
    try:
        answer, _ = json.JSONDecoder().raw_decode(text[start:])
    except ValueError:
        return {"error": "invalid"}
    if answer == {"not_found": True}:
        return {"error": "no target"}
    if set(answer) != {"x", "y"} or any(type(v) is not int for v in answer.values()):
        return {"error": "invalid"}
    if not all(0 <= v <= GRID for v in answer.values()):
        return {"error": "outside"}
    return dict(x=min(width - 1, round(answer["x"] * width / GRID)),
                y=min(height - 1, round(answer["y"] * height / GRID)))


def predict(model, processor, payload):
    target = payload["target"]
    if not isinstance(target, str) or not 0 < len(target) <= 512:
        return {"error": "invalid"}
    with Image.open(io.BytesIO(base64.b64decode(payload["jpeg"], validate=True)), formats=["JPEG"]) as source:
        if source.width * source.height > 24_000_000:
            return {"error": "invalid"}
        image = source.convert("RGB")
    width, height = image.size
    scale = (PIXELS / (width * height)) ** 0.5
    if scale < 1:
        image = image.resize((round(width * scale), round(height * scale)), Image.Resampling.LANCZOS)
    prompt = apply_chat_template(processor, model.config, PROMPT + target, num_images=1, enable_thinking=False)
    result = generate(model, processor, prompt, image=[image], max_tokens=64, temperature=0.0, verbose=False)
    return parse(result.text, width, height)


def reply(value):
    print(json.dumps(value), file=replies, flush=True)


if __name__ == "__main__":
    engine = load(sys.argv[1] if len(sys.argv) > 1 else str(HERE / "weights"))
    reply(dict(ready=True))
    while True:
        packet = sys.stdin.buffer.readline(16_000_000)
        if not packet.endswith(b"\n"):
            break
        try:
            reply(predict(*engine, json.loads(packet)))
        except Exception as exc:
            reply(dict(error=type(exc).__name__))
        finally:
            del packet
            mx.clear_cache()
