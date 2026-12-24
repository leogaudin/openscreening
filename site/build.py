# /// script
# requires-python = ">=3.11"
# dependencies = ["markdown==3.8"]
# ///
"""Puts the website together in site/out:

    uv run site/build.py --draft
    uv run site/build.py --site https://example.com --app-store https://apps.apple.com/app/id… --dmg App/Build/dmg/OpenScreening-1.0.dmg

The final website has no open ends: with [[something to fill in]] left in a text, or without a way to get the app, there is none.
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
pages = {"index": (here / "index.html").read_text().replace("%SITE%", given.site.rstrip("/")).replace("%GET%", buttons)}
for name, source in {"privacy": here.parent / "PRIVACY.md", "terms": here / "terms.md", "support": here / "support.md"}.items():
    text = source.read_text()
    title = re.match(r"# (.+)", text)[1]
    pages[name] = (here / "text.html").read_text().replace("%TITLE%", title).replace("%TEXT%", markdown(text))
pages["privacy"] = pages["privacy"].replace("</main>", '<p>Who we are and how to reach us: <a href="terms">Terms</a>.</p>\n</main>')

missing = [f"{name}: {what}" for name, page in pages.items() for what in re.findall(r"\[\[(.+?)\]\]", page)]
if not given.site: missing.append("--site")
if not (given.app_store or given.dmg): missing.append("--app-store or --dmg")
if missing and not given.draft: sys.exit("Not ready:\n  " + "\n  ".join(missing))
for name, page in pages.items(): (out / f"{name}.html").write_text(re.sub(r"\[\[(.+?)\]\]", r"<mark>\1</mark>", page))

if given.dmg:
    dmg = Path(given.dmg)
    shutil.copy(dmg, out / "OpenScreening.dmg")
    # The app asks this file whether there is something newer.
    (out / "version.json").write_text(json.dumps({"version": dmg.stem.removeprefix("OpenScreening-")}))
print(f"{out}  {sum(f.stat().st_size for f in out.rglob('*') if f.is_file()) // 1000} kB" + (f"\nStill open: {', '.join(missing)}" if missing else ""))
