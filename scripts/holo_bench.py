"""Grounding accuracy/latency: text buttons + icon-only targets, model only (no OCR fast path).
Usage: uv run python scripts/holo_bench.py holo:mlx-community/Holo-3.1-4B-4bit chat:gpt-5.4"""
import asyncio, io, math, os, random, sys, time

from dotenv import load_dotenv
from PIL import Image
load_dotenv(".env")
sys.path.insert(0, os.path.dirname(__file__))
os.environ["PROBE_GRID"] = "0"
import grounding_probe, som_probe  # noqa: E402
from copilot_skydive import grounding  # noqa: E402

N = int(os.environ.get("PROBE_N", "16"))


def cases():
    for seed in range(N):
        jpeg, boxes = grounding_probe.make_image(seed)
        t = random.Random(seed + 99).choice(list(boxes))
        yield "text", Image.open(io.BytesIO(jpeg)), f"the '{t}' button", boxes[t]
    for seed in range(N):
        som_probe.make(seed)
        icons = [(l, r) for k, l, r in som_probe.make.last_els if k == "icon"]
        label, r = random.Random(seed + 3).choice(icons)
        yield "icon", som_probe.make.last_clean, f"the {label} icon", r


async def main():
    for backend in sys.argv[1:]:
        if backend.startswith("holo:"):
            t = time.time(); await asyncio.to_thread(grounding.warm_local_model, backend)
            print(f"[{backend}] load+warm {time.time()-t:.1f}s")
        stats = {"text": [0, 0, [], []], "icon": [0, 0, [], []]}
        for kind, im, desc, b in cases():
            t0 = time.time()
            try:
                x, y = await grounding.locate(im, desc, backend=backend, local=False, refine=False)
            except Exception as e:
                print("  ERR", kind, desc, type(e).__name__, e); continue
            dt = time.time() - t0; st = stats[kind]
            st[0] += b[0] <= x <= b[2] and b[1] <= y <= b[3]; st[1] += 1
            st[2].append(dt); st[3].append(math.hypot(x - (b[0] + b[2]) / 2, y - (b[1] + b[3]) / 2))
        for kind, (h, n, ts, es) in stats.items():
            ts.sort(); es.sort()
            if n: print(f"== {backend:45s} {kind}: {h}/{n} hits, median err {es[n//2]:.0f}px, latency p50 {ts[n//2]*1000:.0f}ms p90 {ts[int(n*0.9)]*1000:.0f}ms")

asyncio.run(main())
