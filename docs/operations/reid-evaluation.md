# Re-identification evaluation (naive attacker)

`ml-service/eval/reid_eval.py` runs the attack behind thesis Table 6-8, and
`ml-service/eval/reid_stats.py` turns its scores into statistics that do not
depend on how many identities the gallery holds. Neither needs a camera,
Supabase or a token, and both write numbers only (no pixels, embeddings or
file names).

## What is measured

- **Gallery:** the ArcFace embedding (InsightFace `buffalo_l`, CPU, detector
  320×320) of each unmasked image.
- **Query:** the same image after its face region (largest detection plus a
  35 % pad per side, the playback view's pad) is masked by one method.
- **Attacker:** the public model, unmodified. If the detector finds no face in
  the masked image, recognition runs on the original landmarks, so the
  attacker gets perfect alignment for free. An attacker trained on masked
  faces is stronger: no number here is an upper bound on leakage.
- **Same photo:** query and gallery are the same picture, so pixels outside
  the mask are identical in both. `reid_scores.json` records, per query, how
  much of the recogniser's aligned crop samples such pixels
  (`crop_unmasked_fraction`).
- **One tessellation per face:** the cubist seed is a 32-px position hash of
  the padded region, not the hash `face_masker.py` uses, so each face gets one
  arbitrary Voronoi draw. `--tessellations K` masks every face again with K
  more seeds.

## Run

From the repository root, with `ml-service/requirements.txt` installed:

```bash
ml-service/venv/bin/python ml-service/eval/reid_eval.py --input-dir <faces> \
  --output reid.json --scores reid_scores.json --tessellations 7
ml-service/venv/bin/python ml-service/eval/reid_stats.py --scores reid_scores.json \
  --output reid_stats.json --markdown reid_stats.md
```

`reid.json` holds the Table 6-8 columns; `--scores` and `--tessellations` do
not change it. Table 6-8 used 20 StyleGAN3 portraits (`inputs_sha256`
`4364b2d7…` in `reid_scores.json`). They are not in the repository, and
`eval/fetch_face_samples.py` draws new faces on every call, so an exact
re-run needs that set. On an Apple M2 at a load average of about 3 the five
methods took 17 s; every extra tessellation masks the faces again for the
three cubist tiers. The statistics take seconds.

## Reading the numbers

- **Rank-1 out of N** is compared with chance, 1/N. With N = 20 an exact
  one-sided binomial test (α = 0.05) needs **4/20** hits; P(X ≥ 2) = 0.26 at
  chance, so 0–2 hits are ordinary chance outcomes. The test has 80 % power
  only if the true rank-1 rate is at least **0.26**. Zero hits bound the rate
  only below 0.139 (one-sided 95 %); bounding it below 10 % takes **29**
  identities with zero hits (36 with a two-sided interval). A mask that sits
  exactly at chance still scores chance hits, so it meets that bound with
  80 % probability only at 61 identities.
- **Genuine vs impostor AUC** compares each masked image's cosine to its own
  original with its cosine to the N−1 other originals. It does not depend on
  gallery size; 0.5 means no association. The 95 % interval resamples
  identities (impostor pairs limited to distinct identities); the one-sided
  p shuffles which original each query belongs to and is Holm-adjusted over
  the five methods.

## Results (2026-12-07, the Table 6-8 faces)

| Method | Rank-1 [Clopper–Pearson 95 %] | P(X ≥ k), chance 1/20 | Genuine cosine mean (max) | Impostor mean | ROC AUC [95 % CI] | perm. p (Holm) |
|---|---|---|---|---|---|---|
| cubist relaxed | 2/20 [0.012, 0.317] | 0.26 | 0.010 (0.059) | 0.003 | 0.557 [0.518, 0.609] | 0.011 (0.043) |
| cubist standard | 0/20 [0.000, 0.168] | 1 | 0.013 (0.099) | 0.014 | 0.485 [0.442, 0.532] | 0.73 (0.97) |
| cubist VIP | 2/20 [0.012, 0.317] | 0.26 | 0.012 (0.110) | 0.011 | 0.502 [0.430, 0.575] | 0.49 (0.97) |
| pixelation 8×8 | 1/20 [0.001, 0.249] | 0.64 | 0.022 (0.069) | 0.016 | 0.554 [0.447, 0.656] | 0.13 (0.38) |
| Gaussian 21×21, σ 8 | 20/20 [0.832, 1.000] | 9.5e-27 | 0.950 (0.967) | 0.114 | 1.000 | < 0.001 |

- The four masks' rank-1 counts are chance outcomes. Each of their five hits
  lands on a "hub" original, one that is the top-1 of 5 to 12 of the 20
  masked queries, so no identity cue is needed to explain it. Other
  tessellations give 0–3 (relaxed), 0–2 (standard) and 1–4 (VIP) hits out
  of 20.
- No masked query comes near a pipeline threshold: the highest genuine
  cosine is 0.110 (0.127 over all 8 cubist tessellations) against 0.35 for
  dedup, and the detector finds none of these masked faces.
- The AUC sees a weak association that rank-1 cannot: the relaxed interval
  lies above 0.5 in this run. It depends on the tessellation (AUC 0.486–0.557 relaxed,
  0.472–0.560 standard, 0.502–0.642 VIP over 8 seeds per face). An attacker
  who averages the cosine over the 8 tessellations of a face reaches AUC
  0.565 [0.516, 0.626] on VIP. Weak, but "no identity signal" is not
  supported for the cubist tiers.
- The interval depends on how it is resampled. Resampling the masked
  queries only (gallery fixed) gives relaxed [0.44, 0.68] and pixelation
  [0.44, 0.67]; the Hanley–McNeil formula gives [0.42, 0.69] for both. All
  contain 0.5. The identity bootstrap above resamples both sides of every
  impostor pair; on simulated 20-identity matrices with the relaxed tier's
  hub structure it covered the true AUC in 97 % of 300 runs, while the
  query-only bootstrap covered it in 100 % with twice the width. The
  permutation p-value does not depend on that choice and is the primary
  test.
- For 2 of the 20 faces the aligned crop reaches past the mask (8.0 % and
  0.8 % of the crop); one VIP hit is the 8 % face. Leaving both faces out
  moves no AUC above by more than 0.01.
- 20 synthetic identities, one public model, the same photo as gallery: this
  neither bounds what a trained attacker recovers nor carries over to a large
  gallery.
