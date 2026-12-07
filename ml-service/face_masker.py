"""
face_masker
===========

One face-masking implementation for every path that produces pixels a
non-authorised viewer can see:

  * the live HLS stream written by ``recording_pipeline``,
  * the baked blurred MP4 written by ``recording_pipeline`` (legacy mode),
  * the on-demand blurred view (``view_renderer``),
  * the non-target faces of a reveal output (``reveal_job``).

Before this module the view and reveal paths used a bare frontal Haar
cascade per frame with no persistence, so a profile / tilted / briefly
occluded face was rendered un-blurred while the recording pipeline used a
much stronger Haar + InsightFace + TTL-cache scheme. Privacy guarantees must
not depend on which code path rendered the frame.

Algorithm (per frame):
  1. Haar cascade (cheap) — every frame.
  2. InsightFace RetinaFace (robust to pose) — every ``insight_every_n``
     frames when an engine is supplied; low-confidence detections dropped.
  3. Persistence cache: every detection is kept alive for
     ``persist_frames`` frames so a missed detection does not expose the
     face; overlapping boxes are merged (IoU) keeping the most protective
     privacy tier.
  4. Padding + cubist polygon mosaic (``_cubist_anonymize``) on every cached
     box, except boxes overlapping ``keep_boxes`` (non-exclusive keep).

Reveal (``mask_reveal``) starts from the playback render. The reveal masker
keeps a second persistence cache merged at the view renderer's IoU — the
cache the playback masker builds from the same detections — and paints all
of it, the target's own box and padding included. It also masks every other
face its tracking cache holds (what the previous reveal render masked) where
that left pixels raw. Only then is the target's TIGHT detection box copied
back from the source frame, minus the padded box of every other tracked face.
Given identical detections, a pixel the reveal leaves untouched outside the
target's tight box is untouched in playback too, and every untouched pixel is
untouched in the previous reveal render as well. A bystander standing behind
the target (and not detected there) is covered by the target's padded mask
exactly as in playback (thesis RQ2, review 2). Not covered: a non-target
face IN FRONT of the target that overlaps the target's tight box and that no
detector finds (a profile or rotated face) is shown inside that box, as in
every earlier reveal render.

With ``fail_closed=True`` (live capture), both detectors must be operational.
A successful detection pass with no faces is different from an unavailable
detector. On an outage the entire frame is blacked out, including any reveal
target, until the detector recovers. The last InsightFace failure remains in
effect between its scheduled passes.
"""

from __future__ import annotations

import logging
from typing import Callable, Iterable

import cv2
import numpy as np

log = logging.getLogger("mongolz-ml.masker")

Box = tuple[int, int, int, int]
CachedBox = tuple[Box, int, str]  # (bbox, ttl, tier)

_HAAR_PATH = cv2.data.haarcascades + "haarcascade_frontalface_default.xml"
_TIER_RANK = {"vip": 2, "standard": 1, "relaxed": 0}
# Cache merge IoU of every masker that does not set its own — the playback
# (view renderer), live and evidence maskers.
DEFAULT_MERGE_IOU = 0.4


def iou(a: Box, b: Box) -> float:
    ax1, ay1, ax2, ay2 = a
    bx1, by1, bx2, by2 = b
    ix1, iy1 = max(ax1, bx1), max(ay1, by1)
    ix2, iy2 = min(ax2, bx2), min(ay2, by2)
    iw, ih = max(0, ix2 - ix1), max(0, iy2 - iy1)
    inter = iw * ih
    union = (ax2 - ax1) * (ay2 - ay1) + (bx2 - bx1) * (by2 - by1) - inter
    return inter / union if union > 0 else 0.0


def merge_overlapping(cache: list[CachedBox], iou_threshold: float = 0.4) -> list[CachedBox]:
    """Merge boxes with IoU > threshold. The fresher (higher TTL) box wins on
    geometry; the more protective tier wins on tier."""
    kept: list[CachedBox] = []
    for box, ttl, tier in sorted(cache, key=lambda x: -x[1]):
        dup = next((i for i, (kb, _t, _r) in enumerate(kept) if iou(box, kb) > iou_threshold), None)
        if dup is None:
            kept.append((box, ttl, tier))
        else:
            kbox, kttl, ktier = kept[dup]
            if _TIER_RANK.get(tier, 1) > _TIER_RANK.get(ktier, 1):
                kept[dup] = (kbox, kttl, tier)
    return kept


class FaceMasker:
    """Stateful per-stream masker (keeps the persistence cache between frames).

    ``engine`` is a ``FaceEngine`` (or anything with ``detect_all(jpeg_bytes)``
    returning objects with ``bbox``, ``confidence`` and ``embedding``); None
    means Haar-only. ``tier_for`` maps an embedding to a privacy tier
    ("vip" / "standard" / "relaxed"); default "standard".

    ``embeddings_allowed = False`` (a frame captured in `private` privacy
    mode, ADR 0012 — live capture, the on-demand view, evidence exports and
    reveal) switches identification off without weakening the mask: the
    InsightFace pass uses the engine's detector-only ``detect_boxes`` and
    NEVER ``detect_all``, so no ArcFace embedding is computed for that frame;
    ``tier_for`` — which compares faces with the suspect watchlist — is never
    called; and every box (Haar and InsightFace) gets ``blind_tier`` (default
    "vip", the most protective mask) so nobody is masked more weakly than
    identification would have allowed. An engine without a working
    ``detect_boxes`` leaves such frames to Haar + the persistence cache and
    logs an error once — computing an embedding is not the fallback. In
    ``fail_closed`` mode, an unavailable detector blacks out the whole frame.
    """

    def __init__(
        self,
        engine=None,
        *,
        tier_for: Callable[[np.ndarray], str] | None = None,
        haar_scale: float = 1.08,
        haar_neighbors: int = 5,
        haar_min_size: tuple[int, int] = (40, 40),
        insight_every_n: int = 5,
        insight_min_confidence: float = 0.55,
        persist_frames: int = 15,
        pad_ratio: float = 0.35,
        max_side: int = 640,
        blind_tier: str = "vip",
        fail_closed: bool = False,
        merge_iou: float = DEFAULT_MERGE_IOU,
        paint_merge_iou: float | None = None,
    ):
        self.engine = engine
        self.tier_for = tier_for
        self.embeddings_allowed = True
        self.blind_tier = blind_tier if blind_tier in _TIER_RANK else "vip"
        self._blind_fallback_logged = False
        self.fail_closed = fail_closed
        self._insight_healthy = False
        self._masking_unavailable = False
        self.haar_scale = haar_scale
        self.haar_neighbors = haar_neighbors
        self.haar_min_size = haar_min_size
        self.insight_every_n = max(1, insight_every_n)
        self.insight_min_confidence = insight_min_confidence
        self.persist_frames = max(1, persist_frames)
        self.pad_ratio = pad_ratio
        self.max_side = max_side
        # CascadeClassifier is not thread-safe → one per masker instance.
        self.haar = cv2.CascadeClassifier(_HAAR_PATH)
        if self.haar.empty():
            log.warning("Haar cascade failed to load (%s)", _HAAR_PATH)
        # Boxes overlapping more than this are one face in the cache. A reveal
        # masker uses a higher value so a bystander's persisted box is not
        # swallowed by the (exempt) target box when the two overlap.
        self.merge_iou = merge_iou
        self.cache: list[CachedBox] = []
        # Reveal only: a second persistence cache fed with the same
        # detections, merged at the PLAYBACK masker's IoU. ``mask_reveal``
        # paints this cache, so with the view renderer's detection settings
        # the reveal output equals the playback render outside the target.
        # None (playback, live, evidence) = no second cache; a reveal render
        # then paints the tracking cache instead.
        self.paint_merge_iou = paint_merge_iou
        self.paint_cache: list[CachedBox] = []
        self.last_fresh: list[Box] = []
        self.frame_idx = 0
        # Reveal-target tracking state (mask_reveal): the exempted boxes on the
        # previous frame and the frames since the last identity match.
        self._reveal_keep: list[Box] = []
        self._reveal_owned: list[Box] = []
        self._reveal_carry = 0

    # ── detection ──────────────────────────────────────────────
    def _detect_haar(self, frame: np.ndarray) -> list[tuple[Box, str]]:
        if self.haar.empty():
            return []
        gray = cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)
        faces = self.haar.detectMultiScale(
            gray,
            scaleFactor=self.haar_scale,
            minNeighbors=self.haar_neighbors,
            minSize=self.haar_min_size,
        )
        tier = "standard" if self.embeddings_allowed else self.blind_tier
        return [((int(x), int(y), int(x + w), int(y + h)), tier) for (x, y, w, h) in faces]

    def _detect_insight(self, frame: np.ndarray) -> list[tuple[Box, str]] | None:
        """Return detections (possibly empty), or None when detection failed."""
        if self.engine is None:
            return None
        h, w = frame.shape[:2]
        scale = 1.0
        small = frame
        if max(h, w) > self.max_side:
            scale = self.max_side / max(h, w)
            small = cv2.resize(frame, (int(w * scale), int(h * scale)), interpolation=cv2.INTER_AREA)
        ok, encoded = cv2.imencode(".jpg", small)
        if not ok:
            log.debug("InsightFace mask detection unavailable: frame encoding failed")
            return None
        jpeg = encoded.tobytes()
        identify = self.embeddings_allowed
        if identify:
            try:
                detected = self.engine.detect_all(jpeg)
            except Exception as e:  # noqa: BLE001 — detection failure must not be mistaken for an empty scene
                log.debug("InsightFace mask detection unavailable (%s)", type(e).__name__)
                return None
        else:
            # Privacy mode: the detector alone. Looked up on the class so a
            # Mock engine cannot fabricate one. Never detect_all — it would
            # compute an ArcFace embedding for a frame captured in private mode.
            if getattr(type(self.engine), "detect_boxes", None) is None:
                self._note_blind_unavailable("engine has no detect_boxes")
                return None
            try:
                detected = self.engine.detect_boxes(jpeg)
            except Exception as e:  # noqa: BLE001 — no embedding fallback is permitted
                self._note_blind_unavailable(f"detect_boxes failed ({type(e).__name__})")
                return None
        if detected is None:
            log.debug("InsightFace mask detection unavailable: detector returned no result")
            return None
        out: list[tuple[Box, str]] = []
        inv = 1.0 / scale
        for d in detected:
            if d.confidence < self.insight_min_confidence:
                continue
            x1, y1, x2, y2 = (int(v * inv) for v in d.bbox)
            if not identify:
                tier = self.blind_tier  # no watchlist comparison; the strongest mask
            elif self.tier_for is not None:
                try:
                    tier = self.tier_for(d.embedding)
                except Exception:  # noqa: BLE001
                    tier = "standard"
            else:
                tier = "standard"
            out.append(((x1, y1, x2, y2), tier))
        return out

    def _note_blind_unavailable(self, reason: str) -> None:
        if not self._blind_fallback_logged:
            self._blind_fallback_logged = True
            log.error(
                "privacy-mode masking: %s — detector-only pass unavailable "
                "(no embedding is ever computed for these frames)",
                reason,
            )

    # ── public API ─────────────────────────────────────────────
    def step(self, frame: np.ndarray) -> list[CachedBox]:
        """Advance one frame: detect, refresh the persistence cache, return it."""
        self.frame_idx += 1
        haar_healthy = False
        try:
            haar_healthy = not self.haar.empty()
            new: list[tuple[Box, str]] = self._detect_haar(frame) if haar_healthy else []
        except Exception as e:  # noqa: BLE001 — a broken Haar pass is not an empty scene
            if not self.fail_closed:
                raise
            log.debug("Haar mask detection unavailable (%s)", type(e).__name__)
            new = []
            haar_healthy = False
        # Frame 1 too: a masker often renders a single frame (evidence
        # stills) or starts a clip / stream / seek, and its first frames must
        # not be Haar-only — profile and tilted faces are what Haar misses.
        if self.frame_idx == 1 or self.frame_idx % self.insight_every_n == 0:
            try:
                insight = self._detect_insight(frame)
            except Exception as e:  # noqa: BLE001 — malformed detector output also fails closed
                if not self.fail_closed:
                    raise
                log.debug("InsightFace mask detection unavailable (%s)", type(e).__name__)
                insight = None
            self._insight_healthy = insight is not None
            if insight:
                new.extend(insight)
        unavailable = not haar_healthy or not self._insight_healthy
        if self.fail_closed and unavailable != self._masking_unavailable:
            if unavailable:
                log.error("face detection unavailable; masking the full frame")
            else:
                log.info("face detection recovered; resuming face masking")
        self._masking_unavailable = unavailable
        self.cache = [(b, ttl - 1, tier) for (b, ttl, tier) in self.cache if ttl > 1]
        # Detections made on THIS frame (merged), kept for reveal-target
        # tracking: only a face seen now may inherit a reveal exemption.
        # Deduplicated at IoU 0.7 (Haar and InsightFace boxes of one face),
        # not the cache's 0.4, so two people crossing stay two detections.
        self.last_fresh = [
            box for box, _t, _r in merge_overlapping([(bx, 1, t) for bx, t in new], iou_threshold=0.7)
        ]
        for box, tier in new:
            self.cache.append((box, self.persist_frames, tier))
        self.cache = merge_overlapping(self.cache, self.merge_iou)
        if self.paint_merge_iou is not None:
            self.paint_cache = [(b, ttl - 1, t) for (b, ttl, t) in self.paint_cache if ttl > 1]
            self.paint_cache.extend((box, self.persist_frames, tier) for box, tier in new)
            self.paint_cache = merge_overlapping(self.paint_cache, self.paint_merge_iou)
        return self.cache

    def mask(self, frame: np.ndarray, keep_boxes: Iterable[Box] = (), keep_iou: float = 0.3) -> np.ndarray:
        """Return a copy of ``frame`` with every cached face masked, except
        faces overlapping a ``keep_boxes`` entry (reveal targets). In
        ``fail_closed`` mode an unavailable detector blacks out the full frame."""
        try:
            boxes = self.step(frame)
        except Exception:  # noqa: BLE001 — no raw frame may leave a strict masking path
            if not self.fail_closed:
                raise
            log.exception("face masking failed; masking the full frame")
            return np.zeros_like(frame)
        return self._render(frame, boxes, list(keep_boxes), keep_iou)

    def resolve_reveal_keep(self, candidates: Iterable[Box], keep_iou: float = 0.3) -> list[Box]:
        """Map reveal-target boxes onto THIS frame's faces, failing closed.

        Call after ``step``. A candidate survives only when exactly one face
        detected on this frame overlaps it; the surviving box is that fresh
        detection, so the exemption moves with the target and never stays
        behind at a place the target left. Two faces near the target (people
        crossing) or none (the detector lost it) drop the exemption for the
        frame: the target is masked too, but no bystander is shown.
        """
        out: list[Box] = []
        for kb in candidates:
            fresh = [b for b in self.last_fresh if iou(b, kb) > keep_iou]
            if len(fresh) == 1:
                out.append(fresh[0])
        return out

    def mask_reveal(
        self,
        frame: np.ndarray,
        matched: Iterable[Box] | None,
        *,
        keep_iou: float = 0.3,
        max_carry: int | None = None,
    ) -> np.ndarray:
        """Masking for a reveal render.

        ``matched`` is the list of target boxes from an identity (ArcFace)
        match made on this frame, ``[]`` when nothing may be revealed (out of
        scope, privacy mode), or ``None`` on a frame without a match. On a
        ``None`` frame the previous frame's exemptions are carried only through
        ``resolve_reveal_keep`` and for at most ``max_carry`` frames (default:
        the InsightFace cadence) since the last match. A bystander is
        therefore never unmasked by a box matched on an earlier frame, which
        the previous "reuse the last match for 10 frames" loop allowed.
        """
        try:
            boxes = self.step(frame)
        except Exception:  # noqa: BLE001 — no raw frame may leave a strict masking path
            if not self.fail_closed:
                raise
            log.exception("face masking failed; masking the full frame")
            self._reveal_keep, self._reveal_carry = [], 0
            return np.zeros_like(frame)
        limit = self.insight_every_n if max_carry is None else max(0, max_carry)
        if matched is not None:
            candidates = list(matched)
            self._reveal_carry = 0
        else:
            self._reveal_carry += 1
            candidates = self._reveal_keep if self._reveal_carry <= limit else []
        keep = self.resolve_reveal_keep(candidates, keep_iou)
        self._reveal_keep = keep
        return self._render(frame, boxes, keep, keep_iou, exclusive=True)

    def _pad_rect(self, box: Box, w: int, h: int) -> Box:
        """The painted (padded) rectangle of a face box, clipped to the frame."""
        x1, y1, x2, y2 = box
        pad_x = int((x2 - x1) * self.pad_ratio)
        pad_y = int((y2 - y1) * self.pad_ratio)
        return max(0, x1 - pad_x), max(0, y1 - pad_y), min(w, x2 + pad_x), min(h, y2 + pad_y)

    def _mosaic(self, roi: np.ndarray, box: Box, tier: str, anonymize) -> np.ndarray | None:
        """The cubist mosaic of ``roi`` (the padded rect of ``box``), seeded
        by the box centre. None when the anonymiser failed in ``fail_closed``
        mode (the caller must black out the frame); re-raises otherwise."""
        x1, y1, x2, y2 = box
        cx, cy = (x1 + x2) // 2, (y1 + y2) // 2
        seed = (cx >> 5) * 7919 + (cy >> 5) * 31
        try:
            return anonymize(roi, seed=seed, privacy_tier=tier)
        except Exception:  # noqa: BLE001 — partial output must not escape strict masking
            if not self.fail_closed:
                raise
            log.exception("face anonymization failed; masking the full frame")
            return None

    def _paint(self, out: np.ndarray, cached: CachedBox, anonymize) -> bool:
        """Paint one cached box (padded cubist mosaic) into ``out`` in place.

        Returns False when the anonymiser failed in ``fail_closed`` mode (the
        caller must black out the frame); re-raises otherwise."""
        box, _ttl, tier = cached
        h, w = out.shape[:2]
        x1p, y1p, x2p, y2p = self._pad_rect(box, w, h)
        if x2p - x1p < 8 or y2p - y1p < 8:
            return True
        roi = out[y1p:y2p, x1p:x2p]
        if roi.size == 0:
            return True
        painted = self._mosaic(roi, box, tier, anonymize)
        if painted is None:
            return False
        out[y1p:y2p, x1p:x2p] = painted
        return True

    def _render(
        self,
        frame: np.ndarray,
        boxes: list[CachedBox],
        keep: list[Box],
        keep_iou: float,
        *,
        exclusive: bool = False,
    ) -> np.ndarray:
        """Mask every cached box except those exempted by ``keep``.

        Non-exclusive (playback, live, evidence; ``keep`` given only by
        callers that exempt whole boxes): every cached box not overlapping a
        ``keep`` box is painted with its padding.

        ``exclusive`` (reveal): see ``_render_reveal``.
        """
        # Local import: recording_pipeline imports this module too.
        from recording_pipeline import _cubist_anonymize

        if self.fail_closed and self._masking_unavailable:
            return np.zeros_like(frame)
        if exclusive:
            return self._render_reveal(frame, boxes, keep, keep_iou, _cubist_anonymize)
        if not boxes:
            return frame
        out = frame.copy()
        for cached in boxes:
            if keep and any(iou(cached[0], kb) > keep_iou for kb in keep):
                continue
            if not self._paint(out, cached, _cubist_anonymize):
                return np.zeros_like(frame)
        return out

    def _render_reveal(
        self,
        frame: np.ndarray,
        boxes: list[CachedBox],
        keep: list[Box],
        keep_iou: float,
        anonymize,
    ) -> np.ndarray:
        """Reveal render: the playback render, plus every other tracked face,
        then the target's tight box.

        1. Exemption (tracking cache, unchanged): a cached box is exempt only
           when it is the target's own — this frame's detection of it, or a
           persisted box that was exempt on the previous frame — and no other
           face detected on this frame overlaps it as much.
        2. Paint every box of the paint cache (``paint_merge_iou``; the
           tracking cache when it is None) with its padding — exempt target
           boxes INCLUDED. Given the view renderer's detection settings and
           identical detections, these pixels are the playback render.
        3. Also paint every NON-exempt tracking box (what the previous reveal
           render painted), but only on pixels step 2 left raw. The paint
           cache merges at 0.4 and keeps the fresher box's geometry, so two
           faces overlapping with IoU 0.4–0.7 leave part of one face raw in
           playback; the tracking cache (0.7) keeps both boxes.
        4. Copy back from ``frame`` only R = U tight(exempt) - U padded(every
           non-exempt tracking box). The target's padding (hair, ears, a
           bystander's sliver beside or behind it) stays masked, and a
           DETECTED face overlapping the target keeps its whole padded mask.

        Guarantee (given identical detections): outside R every pixel is
        either the playback render's pixel or masked where playback left it
        raw, and every pixel left untouched is also left untouched by the
        previous reveal render. Inside R — the target's tight detection box —
        the source is shown, so a non-target face IN FRONT of the target that
        no detector found (a profile or rotated face) is shown there, as it
        was by every earlier reveal render.
        """
        paint = self.paint_cache if self.paint_merge_iou is not None else boxes
        if not boxes and not paint:  # both empty together: same detections, same TTL
            return frame
        exempt: set[int] = set()
        if keep:
            others = [f for f in self.last_fresh if all(iou(f, kb) <= keep_iou for kb in keep)]
            owned = self._reveal_owned
            for idx, (b, _t, _r) in enumerate(boxes):
                k = max((iou(b, kb) for kb in keep), default=0.0)
                own = k > 0.7 or (k > keep_iou and any(iou(b, o) > 0.9 for o in owned))
                if own and all(iou(b, f) < k for f in others):
                    exempt.add(idx)
        self._reveal_owned = [boxes[i][0] for i in exempt]
        h, w = frame.shape[:2]
        out = frame.copy()
        for cached in paint:
            if not self._paint(out, cached, anonymize):
                return np.zeros_like(frame)
        if paint is not boxes:
            # Step 3: pixels the paint cache covered keep the playback render.
            covered = np.zeros((h, w), dtype=bool)
            for (pb, _t, _r) in paint:
                x1p, y1p, x2p, y2p = self._pad_rect(pb, w, h)
                if x2p - x1p >= 8 and y2p - y1p >= 8:  # the painting floor of ``_paint``
                    covered[y1p:y2p, x1p:x2p] = True
            for idx, cached in enumerate(boxes):
                if idx in exempt:
                    continue
                x1p, y1p, x2p, y2p = self._pad_rect(cached[0], w, h)
                if x2p - x1p < 8 or y2p - y1p < 8:
                    continue
                raw = ~covered[y1p:y2p, x1p:x2p]
                if not raw.any():
                    continue
                patch = self._mosaic(frame[y1p:y2p, x1p:x2p].copy(), cached[0], cached[2], anonymize)
                if patch is None:
                    return np.zeros_like(frame)
                np.copyto(out[y1p:y2p, x1p:x2p], patch, where=raw[:, :, None])
                covered[y1p:y2p, x1p:x2p] = True
        if not exempt:
            return out
        masked_rects = [self._pad_rect(boxes[i][0], w, h) for i in range(len(boxes)) if i not in exempt]
        for i in sorted(exempt):
            x1, y1, x2, y2 = boxes[i][0]
            x1, y1, x2, y2 = max(0, x1), max(0, y1), min(w, x2), min(h, y2)
            if x2 <= x1 or y2 <= y1:
                continue
            # R restricted to this target box (copying from ``frame`` is
            # idempotent, so restoring per exempt box equals restoring the union).
            restore = np.ones((y2 - y1, x2 - x1), dtype=bool)
            for mx1, my1, mx2, my2 in masked_rects:
                ix1, iy1, ix2, iy2 = max(x1, mx1), max(y1, my1), min(x2, mx2), min(y2, my2)
                if ix2 > ix1 and iy2 > iy1:
                    restore[iy1 - y1:iy2 - y1, ix1 - x1:ix2 - x1] = False
            np.copyto(out[y1:y2, x1:x2], frame[y1:y2, x1:x2], where=restore[:, :, None])
        return out
