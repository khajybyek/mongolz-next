"""Reveal output never shows a non-target more than playback (thesis RQ2).

The reveal masker paints what playback paints (a second persistence cache
merged at the view renderer's IoU, the target's own box and padding included)
and then copies back only the target's TIGHT box minus the padded box of every
other tracked face. These tests pin that rule, its fail-closed behaviour, and
that the playback / live masking path (``FaceMasker.mask`` and the
non-exclusive ``_render``) is byte-identical to the implementation it replaced.
"""

from __future__ import annotations

import numpy as np
import pytest

import face_masker
import recording_pipeline
import reveal_job
import view_renderer
from face_masker import DEFAULT_MERGE_IOU, FaceMasker, iou

H, W = 240, 480
PAD = 0.35


def _frame(seed: int = 7, h: int = H, w: int = W) -> np.ndarray:
    rng = np.random.default_rng(seed)
    return rng.integers(0, 255, (h, w, 3), dtype=np.uint8)


def _scripted(monkeypatch, script, *, cls=FaceMasker, **kw):
    """A masker whose Haar pass returns ``script[frame_idx]`` (InsightFace: none)."""
    kw.setdefault("fail_closed", True)
    m = cls(None, **kw)
    monkeypatch.setattr(m, "_detect_haar", lambda frame: [(b, "standard") for b in script[m.frame_idx - 1]])
    monkeypatch.setattr(m, "_detect_insight", lambda frame: [])
    return m


def _reveal_masker(monkeypatch, script, **kw):
    return _scripted(monkeypatch, script, merge_iou=0.7, paint_merge_iou=DEFAULT_MERGE_IOU, **kw)


def _playback_masker(monkeypatch, script, **kw):
    return _scripted(monkeypatch, script, **kw)  # merge IoU 0.4, as view_renderer builds it


def _untouched(out, src, box) -> np.ndarray:
    x1, y1, x2, y2 = box
    return np.all(out[y1:y2, x1:x2] == src[y1:y2, x1:x2], axis=2)


def _pad(box, w=W, h=H, ratio=PAD):
    x1, y1, x2, y2 = box
    px, py = int((x2 - x1) * ratio), int((y2 - y1) * ratio)
    return max(0, x1 - px), max(0, y1 - py), min(w, x2 + px), min(h, y2 + py)


# ── reference: the masking code this change replaced (origin/main a860853) ──
class _ReferenceMasker(FaceMasker):
    """``FaceMasker._render`` exactly as it was before the reveal fix."""

    def _render(self, frame, boxes, keep, keep_iou, *, exclusive=False):
        from recording_pipeline import _cubist_anonymize

        if self.fail_closed and self._masking_unavailable:
            return np.zeros_like(frame)
        if not boxes:
            return frame
        h, w = frame.shape[:2]
        out = frame.copy()
        exempt: set[int] = set()
        if keep and exclusive:
            others = [f for f in self.last_fresh if all(iou(f, kb) <= keep_iou for kb in keep)]
            owned = self._reveal_owned
            for idx, (b, _t, _r) in enumerate(boxes):
                k = max((iou(b, kb) for kb in keep), default=0.0)
                own = k > 0.7 or (k > keep_iou and any(iou(b, o) > 0.9 for o in owned))
                if own and all(iou(b, f) < k for f in others):
                    exempt.add(idx)
        if exclusive:
            self._reveal_owned = [boxes[i][0] for i in exempt]
        for idx, ((x1, y1, x2, y2), _ttl, tier) in enumerate(boxes):
            if exclusive:
                if idx in exempt:
                    continue
            elif keep and any(iou((x1, y1, x2, y2), kb) > keep_iou for kb in keep):
                continue
            bw, bh = x2 - x1, y2 - y1
            pad_x = int(bw * self.pad_ratio)
            pad_y = int(bh * self.pad_ratio)
            x1p, y1p = max(0, x1 - pad_x), max(0, y1 - pad_y)
            x2p, y2p = min(w, x2 + pad_x), min(h, y2 + pad_y)
            if x2p - x1p < 8 or y2p - y1p < 8:
                continue
            roi = out[y1p:y2p, x1p:x2p]
            if roi.size == 0:
                continue
            cx, cy = (x1 + x2) // 2, (y1 + y2) // 2
            seed = (cx >> 5) * 7919 + (cy >> 5) * 31
            try:
                out[y1p:y2p, x1p:x2p] = _cubist_anonymize(roi, seed=seed, privacy_tier=tier)
            except Exception:  # noqa: BLE001
                if not self.fail_closed:
                    raise
                return np.zeros_like(frame)
        return out


def _random_script(seed: int, n_frames: int = 24):
    """Faces that walk, overlap, vanish and re-appear; some boxes poke out of
    the frame and some are tiny (below the 8 px painting floor)."""
    rng = np.random.default_rng(seed)
    tracks = []
    for _ in range(4):
        x, y = int(rng.integers(-20, W - 40)), int(rng.integers(-10, H - 40))
        s = int(rng.integers(4, 110))
        vx, vy = int(rng.integers(-9, 10)), int(rng.integers(-4, 5))
        tracks.append((x, y, s, vx, vy, rng.random(n_frames) < 0.7))
    script = []
    for i in range(n_frames):
        frame_boxes = []
        for x, y, s, vx, vy, seen in tracks:
            if seen[i]:
                frame_boxes.append((x + vx * i, y + vy * i, x + vx * i + s, y + vy * i + s))
        script.append(frame_boxes)
    return script


@pytest.mark.parametrize("seed", range(6))
@pytest.mark.parametrize("fail_closed", [True, False])
def test_playback_and_live_mask_is_byte_identical(monkeypatch, seed, fail_closed):
    script = _random_script(seed)
    keep = [script[0][0]] if seed % 2 and script[0] else []
    for kw in ({}, {"pad_ratio": 0.2, "merge_iou": 0.55}):
        new = _scripted(monkeypatch, script, fail_closed=fail_closed, **kw)
        ref = _scripted(monkeypatch, script, cls=_ReferenceMasker, fail_closed=fail_closed, **kw)
        for i in range(len(script)):
            src = _frame(seed * 100 + i)
            a, b = new.mask(src, keep), ref.mask(src, keep)
            assert a.dtype == b.dtype and np.array_equal(a, b), (seed, i, kw)
        # No second cache is built for a masker that does not reveal.
        assert new.paint_merge_iou is None and new.paint_cache == []


@pytest.mark.parametrize("seed", range(4))
def test_non_exclusive_render_is_byte_identical(monkeypatch, seed):
    script = _random_script(seed + 50)
    new = _scripted(monkeypatch, script)
    ref = _scripted(monkeypatch, script, cls=_ReferenceMasker)
    for i in range(len(script)):
        src = _frame(i)
        boxes_new, boxes_ref = new.step(src), ref.step(src)
        assert boxes_new == boxes_ref
        keep = [boxes_new[0][0]] if boxes_new and i % 3 == 0 else []
        assert np.array_equal(new._render(src, boxes_new, keep, 0.3), ref._render(src, boxes_ref, keep, 0.3))


def test_real_detectors_playback_view_unchanged():
    """The real Haar cascade on a real portrait: the view renderer's masker is
    unchanged by this fix (frame-by-frame, three frames)."""
    sample = face_masker.cv2.imread(str(__import__("pathlib").Path(__file__).resolve().parent.parent / "samples" / "00.jpg"))
    if sample is None:
        pytest.skip("samples/00.jpg not present")
    src = face_masker.cv2.resize(sample, (480, 480))
    kw = dict(haar_scale=view_renderer._HAAR_SCALE, haar_neighbors=view_renderer._HAAR_MIN_NEIGHBORS,
              haar_min_size=view_renderer._HAAR_MIN_SIZE, pad_ratio=view_renderer._PAD_RATIO, fail_closed=True)
    new, ref = FaceMasker(None, **kw), _ReferenceMasker(None, **kw)
    new._detect_insight = ref._detect_insight = lambda frame: []
    for _ in range(3):
        a, b = new.mask(src), ref.mask(src)
        assert np.array_equal(a, b)
    assert new.cache, "the cascade found no face in the sample; the comparison would be vacuous"


# ── the reveal rule ─────────────────────────────────────────────────────────
TARGET = (180, 60, 280, 160)


def test_target_tight_box_is_untouched_and_its_padding_ring_is_masked(monkeypatch):
    m = _reveal_masker(monkeypatch, [[TARGET]])
    src = _frame()
    out = m.mask_reveal(src, [TARGET])
    assert _untouched(out, src, TARGET).all()  # the whole tight box is revealed
    x1p, y1p, x2p, y2p = _pad(TARGET)
    ring = ~_untouched(out, src, (x1p, y1p, x2p, y2p))
    inner = np.zeros_like(ring)
    inner[TARGET[1] - y1p:TARGET[3] - y1p, TARGET[0] - x1p:TARGET[2] - x1p] = True
    # Every column / row of the ring was painted (cubist cells may repeat a
    # source pixel, so check coverage rather than every single pixel).
    assert ring[~inner].mean() > 0.9
    assert m._reveal_owned == [TARGET]
    # Nothing outside the padded box was touched.
    outside = np.ones((H, W), bool)
    outside[y1p:y2p, x1p:x2p] = False
    assert np.array_equal(out[outside], src[outside])


def test_undetected_bystander_sliver_beside_the_target_is_masked(monkeypatch):
    """Diagnosis case: the bystander is 85 % hidden behind the target (drawn
    in front) and is not detected; its visible sliver lies in the target's
    padding. Playback covers it with the target's padded mask — so must reveal."""
    bystander = (265, 60, 365, 160)  # visible part: x 280..295 (15 % of the tile)
    src = _frame()
    reveal = _reveal_masker(monkeypatch, [[TARGET]])
    playback = _playback_masker(monkeypatch, [[TARGET]])
    out = reveal.mask_reveal(src, [TARGET])
    pb = playback.mask(src)
    sliver = (TARGET[2], bystander[1], _pad(TARGET)[2], bystander[3])
    assert _untouched(pb, src, sliver).mean() < 0.1
    assert _untouched(out, src, sliver).mean() < 0.1
    assert np.array_equal(out[:, TARGET[2]:], pb[:, TARGET[2]:])  # identical to playback there
    assert _untouched(out, src, TARGET).all()


def test_detected_bystander_overlapping_the_target_keeps_its_padded_mask(monkeypatch):
    """A tracked bystander in front of / overlapping the target: its padded
    box is subtracted from the restored target box."""
    bystander = (250, 70, 330, 150)  # IoU with TARGET < 0.3 → never exempt
    assert iou(bystander, TARGET) < 0.3
    script = [[TARGET, bystander]]
    src = _frame()
    out = _reveal_masker(monkeypatch, script).mask_reveal(src, [TARGET])
    bx1, by1, bx2, by2 = _pad(bystander)
    assert _untouched(out, src, bystander).mean() < 0.1
    # The target is revealed only where no other face's padded box reaches.
    restored = (TARGET[0], TARGET[1], bx1, TARGET[3])
    assert _untouched(out, src, restored).all()
    overlap = (bx1, max(TARGET[1], by1), TARGET[2], min(TARGET[3], by2))
    assert _untouched(out, src, overlap).mean() < 0.1


def _restore_region(masker, boxes, exempt_boxes):
    R = np.zeros((H, W), bool)
    for b in exempt_boxes:
        x1, y1, x2, y2 = (max(0, b[0]), max(0, b[1]), min(W, b[2]), min(H, b[3]))
        if x2 > x1 and y2 > y1:
            R[y1:y2, x1:x2] = True
    for b, _t, _r in boxes:
        if b not in exempt_boxes:
            x1, y1, x2, y2 = _pad(b, ratio=masker.pad_ratio)
            if x2 > x1 and y2 > y1:  # a box wholly off-frame pads to an empty (negative) rect
                R[y1:y2, x1:x2] = False
    return R


@pytest.mark.parametrize("seed", range(8))
def test_reveal_equals_playback_outside_the_restored_target_box(monkeypatch, seed):
    """Pixel-exact superset: with the same detections, every pixel outside
    R = tight(exempt) - padded(other tracked faces) equals the playback render."""
    script = _random_script(seed + 200, n_frames=30)
    reveal = _reveal_masker(monkeypatch, script)
    playback = _playback_masker(monkeypatch, script)
    restored_any = False
    for i in range(len(script)):
        src = _frame(seed * 1000 + i)
        matched = ([script[i][0]] if script[i] else []) if i % 5 == 0 else None
        out = reveal.mask_reveal(src, matched)
        pb = playback.mask(src)
        R = _restore_region(reveal, reveal.cache, reveal._reveal_owned)
        assert np.array_equal(out[~R], pb[~R]), (seed, i)
        assert np.array_equal(out[R], src[R]), (seed, i)
        assert reveal.paint_cache == playback.cache
        restored_any |= bool(R.any())
    assert restored_any or seed % 2  # most seeds exercise a real exemption


def test_crossing_overlap_from_the_diagnosis(monkeypatch):
    """cross clips, peak crossing: the bystander walks behind the target and
    is detected only while (almost) unoccluded; at peak occlusion its old
    boxes have expired and only the target is detected and matched. The old
    rule left the target's padding unpainted and showed the bystander's
    visible sliver; playback covers it with the target's padded mask. No
    bystander pixel may be shown that playback masks, on any frame."""
    size, y = 100, 70
    rng = np.random.default_rng(3)
    bg = rng.integers(60, 200, (H, W, 3), dtype=np.uint8)
    tgt_tile = rng.integers(0, 255, (size, size, 3), dtype=np.uint8)
    by_tile = rng.integers(0, 255, (size, size, 3), dtype=np.uint8)
    frames, script, gt, hidden = [], [], [], []
    for i in range(36):
        tx, bx = 100 + 4 * i, 300 - 4 * i
        fr = bg.copy()
        fr[y:y + size, bx:bx + size] = by_tile
        fr[y:y + size, tx:tx + size] = tgt_tile  # target in front
        t, b = (tx, y, tx + size, y + size), (bx, y, bx + size, y + size)
        h = max(0, min(t[2], b[2]) - max(t[0], b[0])) / size
        frames.append(fr)
        gt.append((t, b))
        hidden.append(h)
        script.append([t, b] if h < 0.15 else [t])  # an occluded bystander is not detected
    reveal = _reveal_masker(monkeypatch, script)
    playback = _playback_masker(monkeypatch, script)
    reveal_only, peak_revealed = [], []
    for i, fr in enumerate(frames):
        out = reveal.mask_reveal(fr, [gt[i][0]])
        pb = playback.mask(fr)
        t, b = gt[i]
        vis = np.ones((size, size), bool)
        ox1, ox2 = max(t[0], b[0]) - b[0], min(t[2], b[2]) - b[0]
        if ox2 > ox1:
            vis[:, ox1:ox2] = False
        shown_r = _untouched(out, fr, b) & vis
        shown_p = _untouched(pb, fr, b) & vis
        reveal_only.append(int((shown_r & ~shown_p).sum()))
        if hidden[i] > 0.65 and len(reveal.cache) == 1:
            peak_revealed.append(bool(_untouched(out, fr, t).all()))
    assert reveal_only == [0] * len(frames)
    # The case was exercised: peak-occlusion frames on which only the target
    # is cached and its whole tight box is revealed.
    assert peak_revealed and all(peak_revealed)


def test_tracking_cache_paints_when_no_paint_cache(monkeypatch):
    """Without ``paint_merge_iou`` a reveal render paints its tracking cache
    (exempt box included) and restores the same tight region."""
    m = _scripted(monkeypatch, [[TARGET]], merge_iou=0.7)
    src = _frame()
    out = m.mask_reveal(src, [TARGET])
    assert m.paint_cache == []
    assert _untouched(out, src, TARGET).all()
    x1p, y1p, x2p, y2p = _pad(TARGET)
    assert not _untouched(out, src, (x1p, y1p, TARGET[0], y2p)).all()


def test_no_exemption_is_the_playback_render(monkeypatch):
    script = _random_script(9)
    reveal = _reveal_masker(monkeypatch, script)
    playback = _playback_masker(monkeypatch, script)
    for i in range(len(script)):
        src = _frame(i)
        assert np.array_equal(reveal.mask_reveal(src, []), playback.mask(src))


# ── fail closed ─────────────────────────────────────────────────────────────
def test_anonymiser_failure_blacks_out_the_reveal_frame(monkeypatch):
    m = _reveal_masker(monkeypatch, [[TARGET, (20, 20, 80, 80)]])

    def boom(*_a, **_k):
        raise RuntimeError("anonymiser down")

    monkeypatch.setattr(recording_pipeline, "_cubist_anonymize", boom)
    out = m.mask_reveal(_frame(), [TARGET])
    assert not out.any()  # the target is NOT shown on a black frame either


def test_anonymiser_failure_raises_when_not_fail_closed(monkeypatch):
    m = _reveal_masker(monkeypatch, [[TARGET]], fail_closed=False)
    monkeypatch.setattr(recording_pipeline, "_cubist_anonymize",
                        lambda *_a, **_k: (_ for _ in ()).throw(RuntimeError("x")))
    with pytest.raises(RuntimeError):
        m.mask_reveal(_frame(), [TARGET])


def test_detector_outage_blacks_out_the_reveal_frame(monkeypatch):
    m = _reveal_masker(monkeypatch, [[TARGET]])
    monkeypatch.setattr(m, "_detect_insight", lambda frame: None)  # detector unavailable
    out = m.mask_reveal(_frame(), [TARGET])
    assert not out.any()


def test_step_failure_blacks_out_the_reveal_frame(monkeypatch):
    m = _reveal_masker(monkeypatch, [[TARGET]])

    def broken(_frame):
        raise ValueError("cache corrupted")

    monkeypatch.setattr(m, "step", broken)
    assert not m.mask_reveal(_frame(), [TARGET]).any()


# ── production wiring ───────────────────────────────────────────────────────
def test_reveal_processor_masker_uses_the_view_renderer_settings():
    rp = reveal_job.RevealProcessor.__new__(reveal_job.RevealProcessor)
    rp.engine = None
    rp._selective_blur(_frame(), [])
    m = rp._masker
    view = FaceMasker(None, haar_scale=view_renderer._HAAR_SCALE, haar_neighbors=view_renderer._HAAR_MIN_NEIGHBORS,
                      haar_min_size=view_renderer._HAAR_MIN_SIZE, pad_ratio=view_renderer._PAD_RATIO,
                      fail_closed=True)
    for attr in ("haar_scale", "haar_neighbors", "haar_min_size", "pad_ratio", "insight_every_n",
                 "insight_min_confidence", "persist_frames", "max_side", "blind_tier", "fail_closed"):
        assert getattr(m, attr) == getattr(view, attr), attr
    assert m.paint_merge_iou == view.merge_iou == DEFAULT_MERGE_IOU
    assert m.merge_iou == 0.7  # tracking cache: a bystander is not swallowed by the target box
