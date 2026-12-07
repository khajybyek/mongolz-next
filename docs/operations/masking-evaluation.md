# Offline masking evaluation

Use this check before claiming that the live and playback mask protects faces
in real CCTV scenes. The existing crop benchmark compares visual distortion on
already found faces; this evaluation asks whether **every annotated face in a
full frame actually received a mask**. It calls the same `FaceMasker.mask()`
used by the service. It needs no camera, Supabase connection, or API token.

## Prepare consented local media

Use footage whose subjects and owner have authorized this evaluation. Keep
clips, frames, annotations and reports in a private directory outside the
repository. Do not commit them. The tool reads only local files below the
manifest directory; absolute paths, URLs, and symlinks escaping that directory
are rejected. It never uploads media, writes masked frames, or prints source
paths or face coordinates. An InsightFace run requires an **already installed**
local `buffalo_l` model pack; it refuses to download one.

Make a UTF-8 JSON manifest beside the media:

```json
{
  "schema_version": 1,
  "consent_confirmed": true,
  "assets": [
    {
      "id": "lobby_backlit",
      "type": "video",
      "path": "clips/lobby.mp4",
      "frames": [
        {"frame": 0, "faces": [[100, 45, 150, 110]]},
        {"frame": 15, "faces": [[111, 44, 160, 109], [360, 95, 402, 155]]}
      ]
    },
    {
      "id": "gate_profile",
      "type": "image",
      "path": "frames/gate.png",
      "faces": [[250, 82, 299, 146]]
    }
  ]
}
```

Media that is not your own camera footage declares its basis instead of
`consent_confirmed`: a published research benchmark used under its licence
(`"basis": {"kind": "public_research_dataset", "name": "...", "license": "..."}`)
or generated faces of nobody (`"basis": {"kind": "synthetic", "name": "..."}`).
A manifest with both, or with neither, is rejected, and the basis is copied
into the report. It is never a way around consent for footage of real people
you recorded yourself.

Boxes use integer `[x1, y1, x2, y2]` pixels in the **decoded original** frame,
with the bottom/right edge exclusive. Video frame numbers start at 0. Annotate
**all visible faces** in each selected frame, including profiles and small or
partially occluded faces; `faces: []` is valid for a selected frame with none.
Include day/night, backlight, different distances, camera angles, movement,
motion blur, crowding and entry/exit. Keep an independent review of the boxes
so an omitted face does not look like a successful result. In a video the tool
processes every frame from 0 to the last annotation in order, preserving the
masker's detector cadence and persistence cache; it scores only annotated
frames. Each image uses a fresh masker.

## Run

From the repository root, with `ml-service/requirements.txt` installed:

```bash
ml-service/venv/bin/python ml-service/eval/evaluate_masking.py \
  --manifest /private/local-eval/manifest.json \
  --detector haar \
  --report /private/local-eval/haar-report.json

ml-service/venv/bin/python ml-service/eval/evaluate_masking.py \
  --manifest /private/local-eval/manifest.json \
  --detector insight --privacy-mode standard \
  --report /private/local-eval/standard-report.json

ml-service/venv/bin/python ml-service/eval/evaluate_masking.py \
  --manifest /private/local-eval/manifest.json \
  --detector insight --privacy-mode private \
  --report /private/local-eval/private-report.json
```

`haar` is the dependency-light baseline, **not** the normal production
detector combination. `insight` uses the same local model pack, CPU provider,
320×320 detection size and strict full-frame blackout on detector failure as
live capture. `--preset` picks the masker settings of one production path
(default `live`; see [Recall](#recall-on-a-public-benchmark-and-a-size-sweep)
for `view` and `reveal`). Standard mode
uses full detection/recognition; private mode uses detector-only boxes and the
strongest tier, without embeddings. `--model-root` changes the local model
root if needed. Use identical media for all modes. Model initialization and
video decoding are excluded from per-frame masking latency; the timing includes
face detection, cache updates and masking. It is a local-machine measurement,
not production throughput or a real-camera stability test.

## Read the report

The JSON report contains aggregate and per-asset counts, full-black and
detector-unavailable frame counts, and frame latency
(mean/p95/max milliseconds), plus an `asset_id`, frame and face index for each
suspected exposure. It contains no pixels, embeddings, source paths or face
coordinates. A face is flagged if less than 90% of its annotated rectangle
falls inside the padded mask footprint, **or** fewer than 10% of its pixels
change (difference greater than two levels in any color channel). Adjust via
`--min-coverage` and `--min-altered-fraction` and record the thresholds with
results. Fully blacked-out frames are counted separately and never flagged
as exposures, because no original pixels leave that frame. A naturally black
input may also count as full-black; use `detector_unavailable_frames` to see
detector outages. A nonzero
suspected-exposure count exits with code 2; invalid input
or decoding exits with code 1.

Coverage tests placement; changed fraction and mean absolute pixel difference
are proxies for application/strength. Neither proves that identity is
unrecoverable, and uniform areas can have very little pixel change despite a
placed mask. **Review every flagged frame locally**, fix annotation mistakes,
then investigate detector misses, drift and mask strength. An unflagged run is
not a privacy guarantee: unannotated faces, temporal artifacts, and identity
recovery require separate review. For operational acceptance, follow this
offline evaluation with a consented real-camera capture and 24-hour soak per
[`capture-recovery.md`](capture-recovery.md).

## Recall on a public benchmark and a size sweep

Recall is the privacy metric of masking: a face the detectors miss is shown
in clear. Two inputs measure it without anyone's own footage: the WIDER FACE
validation set (Yang et al., CVPR 2016: 3,226 web photos, 39,708 boxes with
blur, occlusion, pose, illumination, expression and invalid flags) and a
controlled sweep of generated faces. Both are scored with this tool, once per
production masker configuration (`--preset`):

| preset | production call site | Haar scale / neighbours / min size | pad | otherwise |
|---|---|---|---|---|
| `live` | `recording_pipeline.RecordingSession` (live HLS, legacy baked MP4) | 1.1 / 8 / 60 px | 0.30 | InsightFace every 5th frame, confidence 0.55, 15-frame persistence |
| `view` | `view_renderer` (playback view, evidence stills) | 1.05 / 3 / 24 px | 0.35 | `FaceMasker` defaults |
| `reveal` | `reveal_job.RevealJob._selective_blur` (every non-target face) | 1.05 / 3 / 24 px (the view's settings) | 0.35 | tracking cache merge IoU 0.7 + paint cache merged at the playback IoU 0.4 |

The recall numbers below for `reveal` were measured with the earlier reveal preset (Haar min size 20 px, no paint cache). Since the reveal paints exactly what playback paints (PR #76), its per-frame exposure of non-target faces equals the `view` row.

All three run fail-closed with the `buffalo_l` SCRFD detector at 320×320 on a
copy of the frame scaled to at most 640 px. `tests/test_recall_eval.py` pins
the presets to the call sites.

**Get WIDER FACE** (CC BY-NC-ND 4.0, non-commercial research; keep it outside
the repository and never commit it): `WIDER_val.zip` (362,752,168 bytes,
SHA-256 `f9efbd09f28c5d2d884be8c0eaef3967158c866a593fc36ab0413e4b2a58a17a`)
and `wider_face_split.zip` (3,591,642 bytes, SHA-256
`c7561e4f5e7a118c249e0a5c5c902b0de90bbf120d7da9fa28d99041f68a8a5c`) from
the mirror the [WIDER FACE homepage](http://shuoyang1213.me/WIDERFACE/) links,
`https://huggingface.co/datasets/CUHK-CSE/wider_face/resolve/main/data/<file>`
(no account needed). Download only the two archives, check the hashes,
extract them into a new empty directory and run nothing from them.

**Run everything with one command** (each step is skipped unless named, or
all run when none is):

```bash
PY=ml-service/venv/bin/python \
WIDER_ROOT=/private/eval/widerface \
WIDER_GT=/private/eval/widerface/wider_face_split/wider_face_val_bbx_gt.txt \
FACES_DIR=/private/eval/generated-faces \
OUT_DIR=/private/eval/recall \
ml-service/eval/run_recall_eval.sh [wider] [haar] [sweep] [timing] [summary]
```

* `widerface_manifest.py` turns the ground truth into a manifest beside
  `WIDER_val/images` (basis `public_research_dataset`; boxes `x y w h` →
  `[x, y, x+w, y+h]`, the 11 zero-area boxes left out) and a side-car with
  each face's height and flags. `--subset N --seed S` draws a stratified
  sample per event folder.
* `wider` scores the three presets with InsightFace + Haar in **private**
  (detector-only) mode, so no face template of a WIDER subject is computed.
  The boxes are the ones standard mode places (`detect_boxes` and
  `detect_all` share the detector call and filters); only the mosaic tier
  differs. `haar` repeats it with Haar alone, to show what each detector adds.
* `sweep` renders `synthetic_recall_sweep.py` frames: 1280×720, one generated
  face (for example StyleGAN3 samples of nobody) per frame, face heights 16 to
  160 px in 15 steps, 7 conditions (clean; Gaussian blur σ 2 px; 9 px motion
  blur; JPEG quality 30; gamma 2.2 darkening + noise σ 6; in-plane rotation
  ±30°; a ±45° perspective "yaw" warp), 20 faces each, so 2,100 frames, then
  scores every preset in both privacy modes. Frames are seeded per variant,
  height and face; `--jobs` only changes the speed.
* `timing` times a fixed 300-image WIDER subset per preset, one run at a
  time; every run's wall clock and `uptime` load averages go to
  `timing.log`, so a busy machine is visible and the step can be repeated.
* `summary` (`recall_breakdown.py`) joins the reports with the side-cars:
  exposure and protection rate with 95 % Wilson intervals (and, for WIDER, an
  image-level cluster bootstrap, because faces of one photo are not
  independent) overall, by face height (<16, 16–32, 32–64, 64–128, ≥128 px),
  by WIDER flag, and per sweep condition and height; plus
  `fig_recall.png`.

**Reading the numbers.** Every image is scored with a fresh masker, so both
detectors run on it: this is per-frame recall, as on the first frame of a
stream or seek and on every evidence still. In video InsightFace runs on
every 5th frame and its boxes persist for 15 frames; motion, tracking lag and
flicker are not measured here. InsightFace never returns a box smaller than
20 px on the ≤640 px copy, i.e. a face narrower or shorter than 32 px in a
1,024 px WIDER photo, 40 px at 1280×720 or 60 px at 1920×1080; smaller faces
are masked only by Haar (frontal faces, ≥60 px live) or by a neighbour's
mask. WIDER is not CCTV: photographers' viewpoints of events, crowds of tiny
and blurred faces (median height 20 px), many faces per photo and a single
still per scene, where a fixed camera sees people from above, at a fixed
resolution, over many frames as they approach. Use WIDER for the size and
condition breakdowns and to compare presets; claim nothing about a site
without a consented capture from its own cameras.

### Results of the first run (2026-12-07, commit `0042a08`)

Exposure = share of annotated faces whose box is less than 90 % covered by
the mask footprint or has fewer than 10 % of its pixels changed (the tool's
default thresholds); 95 % Wilson intervals. Private (detector-only) mode; in
the sweep, standard and private mode exposed exactly the same faces.

| | live | view | reveal |
|---|---:|---:|---:|
| WIDER val, all 39,697 faces | 79.2 % [78.8, 79.6] | 65.4 % [64.9, 65.8] | 65.3 % [64.8, 65.7] |
| WIDER, height <16 px (15,851) | 99.5 % | 93.1 % | 93.0 % |
| WIDER, 16–32 px (11,184) | 98.8 % | 74.6 % | 74.5 % |
| WIDER, 32–64 px (7,553) | 54.7 % | 32.2 % | 32.2 % |
| WIDER, 64–128 px (3,191) | 12.1 % | 10.5 % | 10.1 % |
| WIDER, ≥128 px (1,918) | 5.1 % | 4.5 % | 4.2 % |
| WIDER photos with ≥1 exposed face (3,222) | 47.4 % | 43.5 % | 43.2 % |
| Sweep 1280×720, all 2,100 faces | 51.0 % [48.9, 53.2] | 20.3 % [18.7, 22.1] | 20.3 % |
| Sweep, clean, 16–48 px (140) | 100 % | 22 % (16 px: 100 %, 20 px: 55 %) | same as view |
| Sweep, clean, ≥64 px (140) | 0 % | 0 % | 0 % |

The live preset leaves every clean frontal face of 16–48 px in a 1280×720
frame unmasked on a detection frame: its Haar pass starts at 60 px and the
InsightFace pass sees the frame at a quarter of its size (640 px copy, then
the 320 px detector input), so a 48 px face is 12 px to SCRFD. The view and
reveal presets catch frontal faces from 24 px with Haar, but a ±30° roll
defeats Haar (exposure 95 % at 32–40 px, 45 % at 64 px). Full tables:
`recall_tables.md` of the run; all timings were taken on a shared machine
with load averages 15–190 and are logged next to each run in `timing.log`.
