#!/usr/bin/env python3
"""Puts the player into one HTML file, which the engine and the relay fill in for every film."""
from pathlib import Path
import re

web = Path(__file__).parent
page = (web / "player.html").read_text()
hls = re.sub(r"\n?//# sourceMappingURL=.*", "", (web / "vendor/hls.min.js").read_text())
for mark, text in {"/*CSS*/": (web / "player.css").read_text(), "/*HLS*/": hls, "/*JS*/": (web / "player.js").read_text()}.items():
    assert page.count(mark) == 1 and "</script" not in text.lower(), mark
    page = page.replace(mark, text)
credit = "<!-- OpenScreening player: AGPL-3.0-only, https://github.com/leogaudin/openscreening. hls.js 1.7.5, changed (no AES of its own): Apache-2.0, https://github.com/video-dev/hls.js -->"
page = page.replace("<html lang=\"en\">", "<html lang=\"en\">\n" + credit, 1)
assert credit in page
for place in ["engine/src", "relay/src"]:
    (web.parent / place / "player.html").write_text(page)
print(f"player.html: {len(page) // 1024} KB")
