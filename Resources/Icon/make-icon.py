#!/usr/bin/env python3
"""Builds Resources/ClaudeX.icns and docs/icon.png.

ClaudeX.svg is the artwork; ClaudeX-small.svg is the simplified drawing used
for 16 and 32 pixel bitmaps. Needs Google Chrome (renderer) and ImageMagick.
"""
import pathlib, subprocess, tempfile

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent.parent
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

with tempfile.TemporaryDirectory() as tmp:
    tmp = pathlib.Path(tmp)
    master = {}
    for name in ("ClaudeX", "ClaudeX-small"):
        page, png = tmp / f"{name}.html", tmp / f"{name}.png"
        page.write_text("<style>*{margin:0}svg{display:block}</style>" + (HERE / f"{name}.svg").read_text())
        subprocess.run([CHROME, "--headless", "--disable-gpu", "--hide-scrollbars",
                        "--force-device-scale-factor=1", "--default-background-color=00000000",
                        "--window-size=1024,1024", f"--screenshot={png}", page.as_uri()],
                       check=True, capture_output=True)
        master[name] = png
    iconset = tmp / "ClaudeX.iconset"
    iconset.mkdir()

    def resize(px, out):
        src = master["ClaudeX-small" if px <= 32 else "ClaudeX"]
        subprocess.run(["magick", src, "-filter", "Box", "-resize", f"{px}x{px}",
                        "-strip", f"PNG32:{out}"], check=True)

    for pt in (16, 32, 128, 256, 512):
        resize(pt, iconset / f"icon_{pt}x{pt}.png")
        resize(pt * 2, iconset / f"icon_{pt}x{pt}@2x.png")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", ROOT / "Resources/ClaudeX.icns"], check=True)
    resize(256, ROOT / "docs/icon.png")
