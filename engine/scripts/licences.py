#!/usr/bin/env python3
"""Writes LICENCES.txt: the licence texts of every library in the engine, the command line and the page. Run it after a change of Cargo.lock."""
from pathlib import Path
import json, subprocess

engine = Path(__file__).parent.parent
about = json.loads(subprocess.check_output(["cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", "x86_64-unknown-linux-musl"], cwd=engine))
used = {line.split()[0] for line in subprocess.check_output(
    ["cargo", "tree", "--locked", "--edges", "normal", "--prefix", "none", "--target", "all"], cwd=engine, text=True).splitlines()}
texts, bare = {}, []
for package in sorted(about["packages"], key=lambda p: p["name"]):
    if package["name"] not in used or not package["source"]:
        continue
    folder, name = Path(package["manifest_path"]).parent, f"{package['name']} {package['version']} ({package['license']})"
    # One text is enough where people can choose, and the MIT licence is the one with the names in it.
    files = sorted(f for f in folder.iterdir() if f.is_file() and f.name.upper().startswith(("LICENSE", "LICENCE", "COPYING")))
    files = [f for f in files if "MIT" in f.name.upper()] or files[:1]
    if not files:
        bare.append(name)
    for file in files:
        texts.setdefault(file.read_text(errors="replace").strip(), []).append(name)
texts[(engine.parent / "web/vendor/hls.LICENSE").read_text().strip()] = ["hls.js (Apache-2.0), in every page"]
parts = ["\n".join(names) + "\n\n" + text for text, names in texts.items()]
if bare:
    parts.append("Without a text of their own:\n" + "\n".join(bare))
(engine / "LICENCES.txt").write_text(("\n\n" + "-" * 80 + "\n\n").join(parts) + "\n")
print(f"LICENCES.txt: {len(used) - 1} libraries, {len(texts)} texts, {len(bare)} without a text: {', '.join(bare)}")
