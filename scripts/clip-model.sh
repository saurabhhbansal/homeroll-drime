#!/bin/bash
# Puts App/Models/CLIPImage.mlpackage and CLIPText.mlpackage in place (natural-language search).
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -d App/Models/CLIPImage.mlpackage ] && [ -d App/Models/CLIPText.mlpackage ]; then echo "clip models present"; exit 0; fi
python3 -m venv .clip-venv
. .clip-venv/bin/activate
pip install -q "huggingface_hub==0.26.5"
python3 scripts/clip-model.py App/Models
deactivate
