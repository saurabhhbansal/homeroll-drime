"""Builds FaceEmbedding.mlpackage for People from OpenCV Zoo's SFace (Apache-2.0, MobileFaceNet trained with the
SFace loss; 112x112 aligned RGB face, 0-255 → 128-d embedding).

ONNX → PyTorch (onnx2torch) → Core ML (coremltools), then checked against onnxruntime on the same input.
Run on macOS (the Core ML prediction check needs it): python3 scripts/face-model.py <out dir>
"""
import hashlib, sys, os, urllib.request
import numpy as np

URL = "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx"
SHA256 = "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"

out = sys.argv[1] if len(sys.argv) > 1 else "build-model"
os.makedirs(out, exist_ok=True)
onnx_path = os.path.join(out, "sface.onnx")
if not os.path.exists(onnx_path):
    urllib.request.urlretrieve(URL, onnx_path)
digest = hashlib.sha256(open(onnx_path, "rb").read()).hexdigest()
assert digest == SHA256, f"unexpected model file {digest}"

import onnx, onnx2torch, torch, coremltools as ct, onnxruntime as ort
from PIL import Image

model = onnx.load(onnx_path)
inp = model.graph.input[0]
print("onnx input:", inp.name, [d.dim_value for d in inp.type.tensor_type.shape.dim])
print("onnx output:", model.graph.output[0].name)

torch_model = onnx2torch.convert(model).eval()
example = torch.rand(1, 3, 112, 112) * 255
traced = torch.jit.trace(torch_model, example)

ml = ct.convert(
    traced,
    inputs=[ct.ImageType(name="face", shape=(1, 3, 112, 112), scale=1.0, bias=[0, 0, 0], color_layout=ct.colorlayout.RGB)],
    outputs=[ct.TensorType(name="embedding")],
    minimum_deployment_target=ct.target.iOS17,
    compute_precision=ct.precision.FLOAT16,
)
ml.short_description = "Face embedding (SFace, OpenCV Zoo, Apache-2.0): aligned 112x112 RGB face to 128-d vector"
ml.license = "Apache-2.0"
pkg = os.path.join(out, "FaceEmbedding.mlpackage")
ml.save(pkg)

# Same answer as the original model?
rng = np.random.default_rng(7)
sess = ort.InferenceSession(onnx_path)
worst = 1.0
for i in range(4):
    pixels = rng.integers(0, 256, size=(112, 112, 3), dtype=np.uint8)
    blob = pixels.transpose(2, 0, 1)[None].astype(np.float32)
    ref = sess.run(None, {inp.name: blob})[0].reshape(-1)
    got = np.array(ml.predict({"face": Image.fromarray(pixels)})["embedding"]).reshape(-1)
    cos = float(np.dot(ref, got) / (np.linalg.norm(ref) * np.linalg.norm(got)))
    worst = min(worst, cos)
print(f"Core ML vs ONNX cosine (worst of 4): {worst:.5f}")
assert worst > 0.995, "conversion changed the model"
print("saved", pkg)
