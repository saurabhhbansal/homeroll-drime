"""Fetches Apple's MobileCLIP-S0 Core ML encoders (apple/coreml-mobileclip on Hugging Face) for natural-language
search: the image encoder runs during the night analysis, the text encoder on each search.
Usage: python3 scripts/clip-model.py <dest dir>"""
import os, shutil, sys
from huggingface_hub import list_repo_files, snapshot_download

REPO = "apple/coreml-mobileclip"
dest = sys.argv[1] if len(sys.argv) > 1 else "App/Models"
files = list_repo_files(REPO)
print("\n".join(f for f in files if "s0" in f.lower() and f.count("/") <= 2))
packages = sorted({f.split("/")[0] for f in files if f.split("/")[0].lower().endswith(".mlpackage") and "s0" in f.lower()})
print("packages:", packages)
image = next(p for p in packages if "image" in p.lower())
text = next(p for p in packages if "text" in p.lower())
local = snapshot_download(REPO, allow_patterns=[f"{image}/*", f"{text}/*", f"{image}/**", f"{text}/**", "LICENSE*", "README*"])
os.makedirs(dest, exist_ok=True)
for src, name in [(image, "CLIPImage.mlpackage"), (text, "CLIPText.mlpackage")]:
    out = os.path.join(dest, name)
    shutil.rmtree(out, ignore_errors=True)
    shutil.copytree(os.path.join(local, src), out)
    size = sum(os.path.getsize(os.path.join(r, f)) for r, _, fs in os.walk(out) for f in fs)
    print(f"{name}: {size / 1e6:.1f} MB from {src}")
for f in os.listdir(local):
    if f.upper().startswith("LICENSE"):
        print(open(os.path.join(local, f)).read()[:400])
