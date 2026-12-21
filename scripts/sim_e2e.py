"""End-to-end test of the realtime agent loop against a simulated desktop (no real input).
Usage: uv run python scripts/sim_e2e.py"""
import asyncio, io, sys, time

from dotenv import load_dotenv
from PIL import Image, ImageDraw, ImageFont

load_dotenv()
from copilot_skydive import desktop, realtime  # noqa: E402

FONT = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 22)
FIELD, BUTTON, OTHER = (300, 200, 800, 250), (850, 200, 1000, 250), (1030, 200, 1180, 250)


class FakeDesktop:
    def __init__(self):
        self.focused = False; self.text = ""; self.submitted = None; self.cursor = (640.0, 360.0)
        self.log = []

    def render(self):
        im = Image.new("RGB", (1280, 720), (246, 246, 248)); d = ImageDraw.Draw(im)
        d.rectangle([0, 0, 1280, 40], fill=(225, 225, 230)); d.text((16, 9), "Demo Search", fill=(40, 40, 40), font=FONT)
        d.rounded_rectangle(FIELD, 8, fill="white", outline=(10, 100, 230) if self.focused else (160, 160, 170), width=2)
        d.text((FIELD[0] + 14, FIELD[1] + 12), self.text or "Search", fill=(20, 20, 20) if self.text else (150, 150, 150), font=FONT)
        for box, label, fill in ((BUTTON, "Submit", (10, 100, 230)), (OTHER, "Reset", (255, 255, 255))):
            d.rounded_rectangle(box, 10, fill=fill, outline=(160, 160, 170), width=2)
            d.text((box[0] + 30, box[1] + 12), label, fill="white" if label == "Submit" else (30, 30, 30), font=FONT)
        if self.submitted is not None:
            d.text((300, 320), f"Results for: {self.submitted}", fill=(0, 120, 0), font=FONT)
        return im

    @staticmethod
    def inside(b, x, y): return b[0] <= x <= b[2] and b[1] <= y <= b[3]

    def capture_frame(self):
        im = self.render(); buf = io.BytesIO(); im.save(buf, "JPEG", quality=75)
        return buf.getvalue(), desktop.Geometry(1280, 720, 1280, 720), im

    def click(self, x, y, *a, **k):
        self.cursor = (x, y); self.log.append(f"click({x:.0f},{y:.0f})")
        if self.inside(FIELD, x, y): self.focused = True
        elif self.inside(BUTTON, x, y): self.submitted = self.text
        elif self.inside(OTHER, x, y): self.text = ""; self.submitted = None
        else: self.focused = False

    def type_text(self, t):
        self.log.append(f"type({t!r})")
        if self.focused: self.text += t

    def press(self, k):
        self.log.append(f"press({k})")
        if k == "return" and self.focused: self.submitted = self.text
        if k == "cmd+a" and self.focused: pass
        if k in ("delete", "backspace") and self.focused: self.text = self.text[:-1]


async def main():
    fake = FakeDesktop()
    for name in ("capture_frame", "click", "type_text", "press"):
        setattr(desktop, name, getattr(fake, name))
    desktop.capture = lambda: fake.capture_frame()[:2]
    desktop.cursor = lambda: fake.cursor
    desktop.move = lambda x, y: setattr(fake, "cursor", (x, y))
    desktop.frontmost_app = lambda: {"name": "Demo Search", "bundle_id": "com.example.demo", "pid": 0, "window_title": "Demo Search"}
    desktop.secure_input_enabled = lambda: False
    from copilot_skydive import grounding
    await asyncio.to_thread(grounding.warm_local_model)
    t0 = time.time()
    res = await realtime.run_task("In the Demo Search app, search for 'skydive clone' by typing it in the search field and pressing the Submit button.",
                                  max_steps=12, log=lambda s: print("  ", s))
    print(f"\nresult: success={res.success} steps={res.steps} {time.time()-t0:.1f}s usage={res.usage}")
    print("summary:", res.summary)
    print("desktop log:", fake.log)
    ok = fake.submitted == "skydive clone"
    print("STATE CHECK:", "PASS" if ok else f"FAIL (submitted={fake.submitted!r}, text={fake.text!r})")
    sys.exit(0 if ok else 1)

asyncio.run(main())
