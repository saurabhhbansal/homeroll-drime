#!/bin/bash
# Puts App/Models/FaceEmbedding.mlpackage in place (People). Cached by the workflows; built when missing.
set -euo pipefail
cd "$(dirname "$0")/.."
DEST=App/Models/FaceEmbedding.mlpackage
if [ -d "$DEST" ]; then echo "face model present"; exit 0; fi
python3 -m venv .face-venv
. .face-venv/bin/activate
pip install -q "torch==2.5.1" "coremltools==8.3.0" "onnx==1.17.0" "onnx2torch==1.5.15" "onnxruntime==1.20.1" "numpy==1.26.4" pillow
python3 scripts/face-model.py build-model
mkdir -p App/Models
rm -rf "$DEST" && cp -R build-model/FaceEmbedding.mlpackage "$DEST"
deactivate
