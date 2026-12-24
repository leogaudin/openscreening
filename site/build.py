# /// script
# requires-python = ">=3.11"
# dependencies = ["markdown==3.8"]
# ///
"""Puts the website together in site/out:

    uv run site/build.py --draft
    uv run site/build.py --site https://example.com                    before the app is out: no buttons to get it, and no terms
    uv run site/build.py --site https://example.com --app-store https://apps.apple.com/app/id… --dmg App/Build/dmg/OpenScreening-1.0.dmg

The final website has no open ends: with [[something to fill in]] left in a text, there is none.
"""
import argparse, json, re, shutil, sys
from pathlib import Path
from markdown import markdown

here = Path(__file__).parent
options = argparse.ArgumentParser()
options.add_argument("--draft", action="store_true")
for name in ("site", "app-store", "dmg"): options.add_argument("--" + name, default="")
given = options.parse_args()

out = here / "out"
shutil.rmtree(out, ignore_errors=True)
shutil.copytree(here / "pictures", out / "pictures")
shutil.copy(here / "style.css", out)

ways = [(given.dmg or given.draft) and ("OpenScreening.dmg", "Download for Mac"), (given.app_store or given.draft) and (given.app_store, "Mac App Store")]
buttons = "".join(f'<a class="button{" second" * (i > 0)}" href="{link}">{text}</a>' for i, (link, text) in enumerate(filter(None, ways)))
how = '<a class="button{}" href="#how">See how it works</a>'
words = {"FIRST": '<a class="button" href="#get">Get it for Mac</a>' + how.format(" second"), "LAST": "Show your film today", "GET": buttons,
         "TERMS": '<a href="terms">Terms</a>'} if ways[0] or ways[1] else \
        {"FIRST": how.format("") + '<a class="button second" href="#get">Coming soon</a>', "LAST": "Coming to the Mac App Store", "GET": "", "TERMS": ""}
pages = {"index": (here / "index.html").read_text()}
for word, text in {**words, "SITE": given.site.rstrip("/")}.items(): pages["index"] = pages["index"].replace(f"%{word}%", text)
texts = {"privacy": here.parent / "PRIVACY.md", "support": here / "support.md"} | ({"terms": here / "terms.md"} if words["TERMS"] else {})
for name, source in texts.items():
    text = source.read_text()
    title = re.match(r"# (.+)", text)[1]
    pages[name] = (here / "text.html").read_text().replace("%TITLE%", title).replace("%TEXT%", markdown(text))

missing = [f"{name}: {what}" for name, page in pages.items() for what in re.findall(r"\[\[(.+?)\]\]", page)]
if not given.site: missing.append("--site")
if missing and not given.draft: sys.exit("Not ready:\n  " + "\n  ".join(missing))
for name, page in pages.items(): (out / f"{name}.html").write_text(re.sub(r"\[\[(.+?)\]\]", r"<mark>\1</mark>", page))

if given.dmg:
    dmg = Path(given.dmg)
    shutil.copy(dmg, out / "OpenScreening.dmg")
    # The app asks this file whether there is something newer.
    (out / "version.json").write_text(json.dumps({"version": dmg.stem.removeprefix("OpenScreening-")}))
print(f"{out}  {sum(f.stat().st_size for f in out.rglob('*') if f.is_file()) // 1000} kB" + (f"\nStill open: {', '.join(missing)}" if missing else ""))
