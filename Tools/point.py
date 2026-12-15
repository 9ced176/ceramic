"""Stateless visual proposal service using the Dexter MLX runner and no OS input APIs."""
import base64
import io
import json
import math
import os
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
for key in ("HF_HUB_OFFLINE", "HF_HUB_DISABLE_TELEMETRY", "TRANSFORMERS_OFFLINE", "DO_NOT_TRACK"):
    os.environ[key] = "1"
os.environ["TOKENIZERS_PARALLELISM"] = "false"


def restrict(name, _):
    if name.startswith("socket.") and name not in {"socket.__new__"}:
        raise PermissionError("Network disabled")


sys.addaudithook(restrict)
from PIL import Image, ImageOps
import numpy as np
from dexter_server import session, config
from dexter_server.server import load_runner
from dexter_model.episode import format_task_prompt, TaskStatus


def checkbox_center(image, x, y):
    """Refine a noisy pointer only when one outlined square is nearby."""
    radius = 32
    if min(x, y, image.width - x, image.height - y) < radius:
        return x, y
    patch = np.asarray(image.crop((x-radius, y-radius, x+radius, y+radius))
                       .convert("L"), dtype=np.float32)
    candidates = []
    for side in range(11, 26):
        # Compare four straight edges with the local interior, ignoring rounded corners.
        blocks = np.lib.stride_tricks.sliding_window_view(patch, (side, side))
        offset = np.arange(len(blocks)) + (side-1)/2 - radius
        j, i = np.nonzero(offset[:, None]**2 + offset**2 <= 17**2)
        squares = blocks[j, i]
        core = squares[:, 3:-3, 3:-3]
        edges = np.stack([squares[:, k, 3:-3] for k in (0, -1)] +
                         [squares[:, 3:-3, k] for k in (0, -1)])
        contrast = edges.mean(axis=2) - core.mean(axis=(1, 2))
        score = np.maximum(contrast.min(axis=0), -contrast.max(axis=0)) - core.std(axis=(1, 2))
        for idx in np.flatnonzero(score > 23):
            candidates.append((score[idx], round(offset[i[idx]]), round(offset[j[idx]])))
    if candidates:
        _, dx, dy = max(candidates)
        if all(abs(a-dx) <= 3 and abs(b-dy) <= 3 for _, a, b in candidates):
            return x+dx, y+dy
    return x, y


def viewport(image, checkbox=False):
    # A solid matte around a wide document need not consume the visual budget.
    x0 = y0 = 0
    if image.width > 2 * image.height:
        sample = np.asarray(image.resize((image.width // 4, image.height // 4))).astype(np.int16)
        contrast = np.max(np.abs(sample - sample[0, 0]), axis=2)
        ys, xs = np.nonzero(contrast > 16)
        if xs.size > 500:
            width = max(1280, int(xs.max() - xs.min() + 1) * 4)
            height = max(800, int(ys.max() - ys.min() + 1) * 4)
            if width < image.width and height <= image.height:
                x0 = max(0, min(image.width-width, int(xs.max()+xs.min()+1)*2 - width//2))
                y0 = max(0, min(image.height-height, int(ys.max()+ys.min()+1)*2 - height//2))
                image = image.crop((x0, y0, x0 + width, y0 + height))
    scaled = ImageOps.contain(image, (1280,800), Image.Resampling.LANCZOS)
    pad = ((1280-scaled.width)//2, (800-scaled.height)//2)
    canvas = Image.new("RGB", (1280,800), "#262626")
    canvas.paste(scaled, pad)
    buffer = io.BytesIO()
    canvas.save(buffer, "JPEG", quality=50)

    def project(u,v):
        x,y = (u*1280-pad[0])/scaled.width, (v*800-pad[1])/scaled.height
        if 0 <= x < 1 and 0 <= y < 1:
            px, py = int(x*image.width), int(y*image.height)
            if checkbox:
                px, py = checkbox_center(image, px, py)
            return dict(x=x0+px, y=y0+py)
        return {"error":"outside"}
    return session.JpegFrame.read(buffer.getvalue()), project


def predict(engine, payload):
    text = payload["instruction"]
    if not isinstance(text,str) or not 0 < len(text) <= 512:
        return {"error":"invalid"}
    with Image.open(io.BytesIO(base64.b64decode(payload["jpeg"], validate=True)), formats=["JPEG"]) as img:
        if img.width*img.height > 24_000_000:
            return {"error":"invalid"}
        frame, convert = viewport(img.convert("RGB"), "checkbox" in text.casefold())
    settings = engine.checkpoint
    query = format_task_prompt(text, config.PROMPT_DEVICE, 1280, 800)
    context = session.ConnectionState(settings, query)
    context.begin("proposal")
    current = [.5,.5,0.,0.,0.]
    count = 0
    for _ in range(4):
        context.observe(session.Observation(session_id="proposal", frame=frame, state=current,
                                           frame_id=count, t=count/settings.control_hz, request=True))
        call = context.take_call()
        if call is None:
            break
        result = engine.run(call.fire)
        if TaskStatus.crossed(result.task_status, config.COMPLETE_THRESHOLD, config.IMPOSSIBLE_THRESHOLD):
            break
        for row in result.actions.tolist():
            if len(row) != 5 or not all(map(math.isfinite,row)):
                return {"error":"invalid"}
            u,v,left,right,wheel = row
            if right >= .5 or abs(wheel) > .5:
                return {"error":"unexpected gesture"}
            if left >= .5:
                return convert(u,v)
            current = row
            count += 1
    return {"error":"no target"}


if __name__ == "__main__":
    engine = load_runner(Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "weights", "mlx")
    print(json.dumps(dict(ready=True)), flush=True)
    while True:
        packet = sys.stdin.buffer.readline(16_000_000)
        if not packet.endswith(b"\n"):
            break
        try:
            print(json.dumps(predict(engine, json.loads(packet))), flush=True)
        except Exception as exc:
            print(json.dumps(dict(error=type(exc).__name__)), flush=True)
        finally:
            del packet
