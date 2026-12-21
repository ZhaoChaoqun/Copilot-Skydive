"""Set-of-Mark probe: numbered element boxes (as a detector like YOLO/OmniParser would give)
-> can gpt-realtime-2.1 pick the right element id? Includes icon-only (unlabelled) targets."""
import asyncio, base64, io, json, os, random, sys, time

from dotenv import load_dotenv
from PIL import Image, ImageDraw, ImageFont
from websockets.asyncio.client import connect

load_dotenv(".env")
from copilot_skydive import realtime  # noqa: E402

F = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 20)
FM = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 13)
TEXTS = ["Submit", "Cancel", "Settings", "Download", "Share", "Search", "Help", "Export"]
ICONS = ["trash can", "gear", "magnifying glass", "heart", "plus sign", "star", "bell", "house"]


def icon(d, kind, x, y, s=28):
    c = (60, 60, 70); cx, cy = x + s / 2, y + s / 2
    if kind == "trash can": d.rectangle([x+6, y+8, x+s-6, y+s], outline=c, width=3); d.line([x+3, y+6, x+s-3, y+6], fill=c, width=3)
    elif kind == "gear":
        d.ellipse([x+4, y+4, x+s-4, y+s-4], outline=c, width=4)
        for i in range(8):
            import math; a = i * math.pi / 4; d.line([cx + 9*math.cos(a), cy + 9*math.sin(a), cx + 14*math.cos(a), cy + 14*math.sin(a)], fill=c, width=4)
    elif kind == "magnifying glass": d.ellipse([x+2, y+2, x+20, y+20], outline=c, width=3); d.line([x+18, y+18, x+s, y+s], fill=c, width=4)
    elif kind == "heart": d.polygon([(cx, y+s-2), (x+2, y+10), (x+8, y+3), (cx, y+9), (x+s-8, y+3), (x+s-2, y+10)], fill=(220, 40, 60))
    elif kind == "plus sign": d.line([cx, y+3, cx, y+s-3], fill=c, width=4); d.line([x+3, cy, x+s-3, cy], fill=c, width=4)
    elif kind == "star":
        import math; pts = [(cx + (13 if i % 2 == 0 else 6) * math.cos(-math.pi/2 + i*math.pi/5), cy + (13 if i % 2 == 0 else 6) * math.sin(-math.pi/2 + i*math.pi/5)) for i in range(10)]; d.polygon(pts, fill=(240, 180, 0))
    elif kind == "bell": d.pieslice([x+4, y+2, x+s-4, y+s+6], 180, 360, fill=c); d.rectangle([x+4, y+14, x+s-4, y+20], fill=c); d.ellipse([cx-3, y+21, cx+3, y+27], fill=c)
    elif kind == "house": d.polygon([(cx, y+2), (x+2, y+14), (x+s-2, y+14)], fill=c); d.rectangle([x+6, y+14, x+s-6, y+s], fill=c)


def make(seed):
    rnd = random.Random(seed)
    im = Image.new("RGB", (1280, 720), (246, 246, 248)); d = ImageDraw.Draw(im)
    d.rectangle([0, 0, 1280, 40], fill=(225, 225, 230)); d.text((16, 9), "Demo App", fill=(40, 40, 40), font=F)
    els, boxes = [], []
    for kind, label in [("text", t) for t in rnd.sample(TEXTS, 5)] + [("icon", i) for i in rnd.sample(ICONS, 5)]:
        w, h = (140, 44) if kind == "text" else (40, 40)
        while True:
            x, y = rnd.randint(30, 1280 - w - 30), rnd.randint(70, 720 - h - 30)
            r = (x, y, x + w, y + h)
            if all(r[2] < b[0] - 30 or r[0] > b[2] + 30 or r[3] < b[1] - 30 or r[1] > b[3] + 30 for b in boxes): break
        boxes.append(r)
        if kind == "text":
            d.rounded_rectangle(r, 9, fill="white", outline=(160, 160, 170), width=2); d.text((x + 18, y + 11), label, fill=(30, 30, 30), font=F)
        else:
            icon(d, label, x + 6, y + 6)
        els.append((kind, label, r))
    order = list(range(len(els))); rnd.shuffle(order)  # ids not in reading order
    make.last_clean, make.last_els = im.copy(), els
    marked = im.copy(); m = ImageDraw.Draw(marked)
    ids = {}
    for n, i in enumerate(order, 1):
        kind, label, r = els[i]; ids[n] = (kind, label)
        m.rectangle(r, outline=(255, 0, 90), width=2)
        m.rectangle([r[0], r[1] - 16, r[0] + 22, r[1]], fill=(255, 0, 90)); m.text((r[0] + 3, r[1] - 16), str(n), fill="white", font=FM)
    listing = "; ".join(f"[{n}] " + (f'text "{l}"' if k == "text" else "icon") for n, (k, l) in ids.items())
    return marked, ids, listing


SOM_TOOL = {"type": "function", "name": "click", "description": "Click a marked element by its id.",
            "parameters": {"type": "object", "properties": {"element": {"type": "integer"}}, "required": ["element"]}}


async def trial(url, headers, seed):
    marked, ids, listing = make(seed)
    kind, target = random.Random(seed + 7).choice(list(ids.values()))
    want = [n for n, v in ids.items() if v == (kind, target)][0]
    desc = f'the "{target}" button' if kind == "text" else f"the {target} icon"
    buf = io.BytesIO(); marked.save(buf, "JPEG", quality=80)
    async with connect(url, additional_headers=headers, max_size=None, open_timeout=30) as ws:
        rt = realtime.Realtime(ws); await rt.expect("session.created")
        await rt.send({"type": "session.update", "session": {"type": "realtime", "output_modalities": ["text"], "tools": [SOM_TOOL], "tool_choice": "required",
                       "instructions": "You operate a computer. Interactive elements are outlined in magenta with a numeric id tag at their top-left corner. Click by id."}})
        await rt.expect("session.updated")
        await rt.add_item({"type": "message", "role": "user", "content": [
            {"type": "input_text", "text": f"Task: click {desc}.\nElements: {listing}"},
            {"type": "input_image", "image_url": "data:image/jpeg;base64," + base64.b64encode(buf.getvalue()).decode()}]})
        t0 = time.time(); resp = await rt.respond(); dt = time.time() - t0
    call = next((o for o in resp["output"] if o.get("type") == "function_call"), None)
    got = json.loads(call["arguments"]).get("element") if call else None
    return kind, target, want, got, dt


async def main():
    url, headers = realtime._target()
    n = int(os.environ.get("PROBE_N", "16")); res = {"text": [0, 0], "icon": [0, 0]}; ts = []
    for seed in range(n):
        for attempt in range(2):
            try: kind, target, want, got, dt = await trial(url, headers, seed); break
            except Exception as e:
                if attempt: print("ERR", e); kind = None
        if kind is None: continue
        res[kind][0] += want == got; res[kind][1] += 1; ts.append(dt)
        print(f"  seed{seed:2d} {kind:4s} {target:17s} want={want:2d} got={got} {'OK' if want == got else 'MISS'} {dt:.1f}s")
    ts.sort()
    print(f"=> text {res['text'][0]}/{res['text'][1]}, icon {res['icon'][0]}/{res['icon'][1]}, median {ts[len(ts)//2]:.1f}s")

if __name__ == "__main__":
    asyncio.run(main())
