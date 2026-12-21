"""Synthetic grounding test: can the realtime model click a known target in a screenshot?
Usage: uv run python scripts/grounding_probe.py [deployment ...]"""
import asyncio, base64, io, json, math, os, random, sys, time

from dotenv import load_dotenv
from PIL import Image, ImageDraw, ImageFont
from websockets.asyncio.client import connect

load_dotenv()
from copilot_skydive import actions, realtime  # noqa: E402

LABELS = ["Submit", "Cancel", "Settings", "Download", "Share", "Delete", "Search", "Help"]


def make_image(seed):
    rnd = random.Random(seed)
    im = Image.new("RGB", (1280, 720), (246, 246, 248))
    d = ImageDraw.Draw(im)
    try:
        font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 22)
    except OSError:
        font = ImageFont.load_default()
    d.rectangle([0, 0, 1280, 40], fill=(225, 225, 230))
    d.text((16, 9), "Demo App — Window", fill=(40, 40, 40), font=font)
    boxes = {}
    for label in rnd.sample(LABELS, 6):
        while True:
            x, y = rnd.randint(40, 1100), rnd.randint(80, 640)
            r = (x, y, x + 150, y + 48)
            if all(r[2] < b[0] - 20 or r[0] > b[2] + 20 or r[3] < b[1] - 20 or r[1] > b[3] + 20
                   for b in boxes.values()):
                break
        boxes[label] = r
        d.rounded_rectangle(r, 10, fill=(10, 100, 230) if label == "Submit" else (255, 255, 255),
                            outline=(160, 160, 170), width=2)
        d.text((x + 20, y + 12), label, fill=(255, 255, 255) if label == "Submit" else (30, 30, 30), font=font)
    if os.environ.get("PROBE_GRID") == "1":
        from copilot_skydive.desktop import draw_grid
        im = draw_grid(im)
    buf = io.BytesIO(); im.save(buf, "JPEG", quality=75)
    return buf.getvalue(), boxes


async def trial(url, headers, seed):
    jpeg, boxes = make_image(seed)
    target = random.Random(seed + 99).choice(list(boxes))
    async with connect(url, additional_headers=headers, max_size=None, open_timeout=30) as ws:
        rt = realtime.Realtime(ws)
        await rt.expect("session.created")
        cfg = realtime._session_config()
        await rt.send({"type": "session.update", "session": cfg}); await rt.expect("session.updated")
        await rt.add_item({"type": "message", "role": "user", "content": [
            {"type": "input_text", "text": f"Task: click the '{target}' button."},
            {"type": "input_text", "text": "Screenshot 1280x720px. Pointer at (640,360). Frontmost app: Demo."},
            {"type": "input_image", "image_url": "data:image/jpeg;base64," + base64.b64encode(jpeg).decode()}]})
        t0 = time.time(); resp = await rt.respond(); dt = time.time() - t0
    calls = [o for o in resp["output"] if o.get("type") == "function_call"]
    c = next((c for c in calls if c["name"] == "click"), None)
    b = boxes[target]
    if not c:
        return target, None, False, dt, [x["name"] for x in calls], rt.usage
    a = json.loads(c["arguments"]); x, y = a["x"], a["y"]
    hit = b[0] <= x <= b[2] and b[1] <= y <= b[3]
    err = math.hypot(x - (b[0] + b[2]) / 2, y - (b[1] + b[3]) / 2)
    return target, (round(x), round(y), round(err)), hit, dt, [x["name"] for x in calls], rt.usage


async def main():
    deployments = sys.argv[1:] or [os.environ["AZURE_OPENAI_REALTIME_DEPLOYMENT"]]
    for dep in deployments:
        os.environ["AZURE_OPENAI_REALTIME_DEPLOYMENT"] = dep
        url, headers = realtime._target()
        hits, n = 0, int(os.environ.get("PROBE_N", "6"))
        print(f"== {dep}")
        for seed in range(n):
            try:
                for attempt in range(2):
                    try:
                        res = await trial(url, headers, seed); break
                    except Exception as e:
                        if attempt: raise
                t, xy, hit, dt, names, usage = res
                hits += hit
                print(f"  seed{seed} target={t:9s} click={xy} hit={hit} {dt:.1f}s calls={names} usage={usage}")
            except Exception as e:
                print(f"  seed{seed} ERROR {type(e).__name__}: {e}")
        print(f"  => {hits}/{n} hits")

if __name__ == "__main__":
    asyncio.run(main())
