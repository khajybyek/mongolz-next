#!/usr/bin/env python3
"""Re-identification resistance of each masking algorithm (closed-set, n=20).

gallery : ArcFace embedding of each unmasked face crop
probe   : ArcFace embedding of the SAME crop after masking
metrics : cosine(self), rank-1 identification rate, detector-survival rate
Conservative: when the detector finds no face in the masked crop we force the
recognition branch on the aligned original landmarks, i.e. we grant the
attacker perfect alignment. That upper-bounds the leak.
"""
import sys, glob, json, argparse
import cv2, numpy as np
sys.path.insert(0, str(__import__("pathlib").Path(__file__).resolve().parent.parent))
from insightface.app import FaceAnalysis
from recording_pipeline import _cubist_anonymize

def pixelate(roi, blocks=8):
    h, w = roi.shape[:2]
    small = cv2.resize(roi, (blocks, blocks), interpolation=cv2.INTER_AREA)
    return cv2.resize(small, (w, h), interpolation=cv2.INTER_NEAREST)

def gaussian(roi):
    return cv2.GaussianBlur(roi, (21, 21), 8)

ALGOS = {
    "cubist_relaxed":  lambda r, s: _cubist_anonymize(r, seed=s, privacy_tier="relaxed"),
    "cubist_standard": lambda r, s: _cubist_anonymize(r, seed=s, privacy_tier="standard"),
    "cubist_vip":      lambda r, s: _cubist_anonymize(r, seed=s, privacy_tier="vip"),
    "pixelate":        lambda r, s: pixelate(r),
    "gaussian":        lambda r, s: gaussian(r),
}

ap = argparse.ArgumentParser(); ap.add_argument("--input-dir", required=True)
ap.add_argument("--output", required=True); a = ap.parse_args()

app = FaceAnalysis(name="buffalo_l", providers=["CPUExecutionProvider"])
app.prepare(ctx_id=0, det_size=(320, 320))
rec = app.models["recognition"]

files = sorted(glob.glob(f"{a.input_dir}/*.jpg"))
gallery, kps_of, crops = [], [], []
for f in files:
    img = cv2.imread(f)
    faces = app.get(img)
    if not faces:
        continue
    fc = max(faces, key=lambda x: (x.bbox[2]-x.bbox[0])*(x.bbox[3]-x.bbox[1]))
    gallery.append(fc.normed_embedding.astype(np.float32))
    kps_of.append(fc.kps)
    crops.append(img)
G = np.stack(gallery)            # (N,512) unit norm
N = len(G)
print(f"gallery: {N} faces")

def forced_embed(img, kps):
    """Recognition model on the original alignment — attacker-favourable."""
    from insightface.utils import face_align
    aimg = face_align.norm_crop(img, landmark=kps, image_size=rec.input_size[0])
    e = rec.get_feat(aimg).flatten().astype(np.float32)
    return e / (np.linalg.norm(e) + 1e-9)

out = {}
for name, fn in ALGOS.items():
    cos_self, rank1, detected = [], 0, 0
    for i, (img, kps) in enumerate(zip(crops, kps_of)):
        m = img.copy()
        # mask the whole face region as the pipeline does: bbox + 35 % pad
        faces = app.get(img)
        fc = max(faces, key=lambda x: (x.bbox[2]-x.bbox[0])*(x.bbox[3]-x.bbox[1]))
        bx1, by1, bx2, by2 = fc.bbox
        pw, ph = (bx2-bx1)*0.35, (by2-by1)*0.35
        X1, Y1 = max(0, int(bx1-pw)), max(0, int(by1-ph))
        X2, Y2 = min(img.shape[1], int(bx2+pw)), min(img.shape[0], int(by2+ph))
        seed = ((X1+X2)//2 // 32)*7919 + ((Y1+Y2)//2 // 32)*104729
        m[Y1:Y2, X1:X2] = fn(m[Y1:Y2, X1:X2], seed)
        mf = app.get(m)
        if mf:
            detected += 1
            fm = max(mf, key=lambda x: (x.bbox[2]-x.bbox[0])*(x.bbox[3]-x.bbox[1]))
            e = fm.normed_embedding.astype(np.float32)
        else:
            e = forced_embed(m, kps)          # attacker-favourable fallback
        sims = G @ e
        cos_self.append(float(sims[i]))
        if int(np.argmax(sims)) == i:
            rank1 += 1
    out[name] = {
        "cos_self_mean": float(np.mean(cos_self)),
        "cos_self_std": float(np.std(cos_self, ddof=1)),
        "cos_self_max": float(np.max(cos_self)),
        "rank1_rate": rank1 / N,
        "detector_survival": detected / N,
        "n": N,
    }
    print(f"{name:17s} cos {out[name]['cos_self_mean']:.3f}±{out[name]['cos_self_std']:.3f} "
          f"max {out[name]['cos_self_max']:.3f}  rank-1 {rank1}/{N}  det {detected}/{N}")

json.dump(out, open(a.output, "w"), indent=1)
print("saved", a.output)
