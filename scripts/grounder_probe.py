"""Compare second-stage grounders on the synthetic screenshots of grounding_probe.py."""
import asyncio, base64, io, json, math, os, sys, time

import httpx
from dotenv import load_dotenv
from PIL import Image
load_dotenv()
sys.path.insert(0, os.path.dirname(__file__))
os.environ["PROBE_GRID"] = "1"
from grounding_probe import make_image  # noqa: E402
from copilot_skydive import grounding  # noqa: E402

N = int(os.environ.get("PROBE_N", "8"))
import random

async def main():
    for backend in sys.argv[1:]:
        hits, errs, times = 0, [], []
        for seed in range(N):
            os.environ["PROBE_GRID"] = "0"
            jpeg, boxes = make_image(seed)
            im = Image.open(io.BytesIO(jpeg))
            target = random.Random(seed + 99).choice(list(boxes))
            t0 = time.time()
            try:
                x, y = await grounding.locate(im, f"the '{target}' button", backend=backend)
            except Exception as e:
                print(f"  {backend} seed{seed} ERROR {type(e).__name__}: {e}"); continue
            dt = time.time() - t0; times.append(dt)
            b = boxes[target]; hit = b[0] <= x <= b[2] and b[1] <= y <= b[3]
            err = math.hypot(x - (b[0] + b[2]) / 2, y - (b[1] + b[3]) / 2); errs.append(err)
            hits += hit
        print(f"== {backend}: {hits}/{N} hits, median err {(sorted(errs)[len(errs)//2] if errs else -1):.0f}px, "
              f"median {sorted(times)[len(times)//2] if times else 0:.1f}s")

asyncio.run(main())
