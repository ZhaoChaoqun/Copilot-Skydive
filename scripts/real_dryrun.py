"""Real-screen dry run: locate Calculator buttons (no clicks). Saves only the Calculator window crop."""
import asyncio, subprocess, sys, time
from dotenv import load_dotenv
load_dotenv(".env")
from PIL import ImageDraw
from copilot_skydive import desktop, grounding, local_ground

TARGETS = ["the \"7\" button", "the multiply (×) button", "the \"=\" button", "the \"AC\" clear button",
           "the \"%\" button", "the \"0\" button", "the minus (−) button", "the \"1\" button"]


async def main():
    local_ground.prewarm(); grounding.warm_local_model()
    subprocess.run(["open", "-a", "Calculator"]); time.sleep(1.2)
    app = desktop.frontmost_app()
    print("front:", app["name"], app["bounds"])
    jpeg, geo, im = desktop.capture_frame()
    print("display:", geo)
    marks = []
    for t in TARGETS:
        row = [t]
        for mode in ("ocr", "holo"):
            t0 = time.time()
            try:
                if mode == "ocr":
                    hit = local_ground.locate(im, t, geo, 0)
                    xy = hit[0] if hit else None
                else:
                    xy = await grounding.locate(im, t, backend="holo:mlx-community/Holo-3.1-4B-4bit", local=False)
            except Exception as e:
                xy = f"ERR {e}"
            row.append((mode, xy, f"{(time.time()-t0)*1000:.0f}ms"))
            if isinstance(xy, tuple): marks.append((mode, t, xy))
        print(row)
    # crop to the calculator window only (privacy), draw marks
    b = app["bounds"]; x0, y0 = geo.to_image(b[0], b[1]); x1, y1 = geo.to_image(b[0] + b[2], b[1] + b[3])
    d = ImageDraw.Draw(im)
    for mode, t, (x, y) in marks:
        c = (0, 160, 255) if mode == "ocr" else (255, 0, 90)
        d.ellipse([x - 4, y - 4, x + 4, y + 4], outline=c, width=2)
    crop = im.crop((x0 - 5, y0 - 5, x1 + 5, y1 + 5)).resize(((x1 - x0 + 10) * 2, (y1 - y0 + 10) * 2))
    crop.save("scratch/calc_dryrun.png"); print("saved scratch/calc_dryrun.png", crop.size)

asyncio.run(main())
