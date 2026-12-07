"""Reveal-target exemption tracking (FaceMasker.mask_reveal).

The exemption for a reveal target must follow the target through this
frame's detections and fail closed: a bystander is never shown because a box
was matched on an earlier frame (thesis review 1.2)."""
import numpy as np

import face_masker
from face_masker import FaceMasker

H, W = 240, 480


def _frame():
    rng = np.random.default_rng(7)
    return rng.integers(0, 255, (H, W, 3), dtype=np.uint8)


def _masker(monkeypatch, script):
    """A masker whose Haar pass returns the boxes in ``script[frame_idx]``."""
    m = FaceMasker(None, fail_closed=False, insight_every_n=5)
    monkeypatch.setattr(m, "_detect_haar", lambda frame: [(b, "standard") for b in script[m.frame_idx - 1]])
    monkeypatch.setattr(m, "_detect_insight", lambda frame: [])
    return m


def _shown(out, src, box):
    x1, y1, x2, y2 = box
    return np.array_equal(out[y1:y2, x1:x2], src[y1:y2, x1:x2])


def test_target_followed_between_matches(monkeypatch):
    # The target walks right 6 px a frame; it is matched on frame 0 only.
    boxes = [(40 + 6 * i, 60, 120 + 6 * i, 150) for i in range(5)]
    m = _masker(monkeypatch, [[b] for b in boxes])
    src = _frame()
    for i, b in enumerate(boxes):
        out = m.mask_reveal(src, [boxes[0]] if i == 0 else None)
        assert _shown(out, src, b), i


def test_crossing_bystander_drops_the_exemption(monkeypatch):
    target = (100, 60, 180, 150)
    bystander_far = (300, 60, 380, 150)
    bystander_near = (130, 60, 210, 150)  # overlaps the target (IoU > 0.3)
    script = [[target, bystander_far], [target, bystander_near], [target, bystander_near]]
    m = _masker(monkeypatch, script)
    src = _frame()
    out0 = m.mask_reveal(src, [target])
    assert _shown(out0, src, target) and not _shown(out0, src, bystander_far)
    for _ in range(2):
        out = m.mask_reveal(src, None)
        # Two faces at the target's place: nobody there is shown.
        assert not _shown(out, src, target)
        assert not _shown(out, src, bystander_near)


def test_bystander_in_the_place_the_target_left_stays_masked(monkeypatch):
    # Frame 0: target at A (matched). It walks right 12 px a frame and is
    # followed; on frame 5 a bystander stands where the target was matched.
    A = (40, 60, 120, 150)
    target = [(40 + 12 * i, 60, 120 + 12 * i, 150) for i in range(6)]
    script = [[t] for t in target[:5]] + [[target[5], A]]
    m = _masker(monkeypatch, script)
    src = _frame()
    out = m.mask_reveal(src, [A])
    for _ in range(5):
        out = m.mask_reveal(src, None)
    assert m._reveal_keep == [target[5]]  # the exemption moved with the target
    # The target (100..180) is not masked; only the bystander's padded mask
    # (to x = 148) may reach into it.
    assert _shown(out, src, (150, 60, 180, 150))
    assert not _shown(out, src, A)  # the bystander at the old match position


def test_bystander_next_to_the_target_drops_the_exemption(monkeypatch):
    # The bystander stands close to where the target was (IoU > 0.3 with the
    # carried box): two candidates, so nobody is revealed on that frame.
    A = (40, 60, 120, 150)
    script = [[A], [(50, 60, 130, 150), (5, 60, 85, 150)]]
    m = _masker(monkeypatch, script)
    src = _frame()
    m.mask_reveal(src, [A])
    out = m.mask_reveal(src, None)
    assert m._reveal_keep == []
    assert not _shown(out, src, (50, 60, 130, 150))


def test_target_lost_drops_the_exemption_until_rematch(monkeypatch):
    A = (40, 60, 120, 150)
    script = [[A], [], [A], [A]]  # frame 1: detector misses the target
    m = _masker(monkeypatch, script)
    src = _frame()
    m.mask_reveal(src, [A])
    m.mask_reveal(src, None)
    out = m.mask_reveal(src, None)  # a face is back at A, but nothing was matched
    assert not _shown(out, src, A)
    out = m.mask_reveal(src, [A])  # an identity match restores it
    assert _shown(out, src, A)


def test_exemption_expires_after_the_match_cadence(monkeypatch):
    A = (40, 60, 120, 150)
    m = _masker(monkeypatch, [[A]] * 8)
    src = _frame()
    m.mask_reveal(src, [A])
    shown = [_shown(m.mask_reveal(src, None), src, A) for _ in range(7)]
    # Carried for at most insight_every_n (5) frames after the match.
    assert shown == [True] * 5 + [False] * 2


def test_nothing_may_be_revealed_resets(monkeypatch):
    A = (40, 60, 120, 150)
    m = _masker(monkeypatch, [[A]] * 3)
    src = _frame()
    m.mask_reveal(src, [A])
    assert not _shown(m.mask_reveal(src, []), src, A)
    assert not _shown(m.mask_reveal(src, None), src, A)


def test_module_exports_unchanged():
    assert hasattr(face_masker, "iou") and hasattr(face_masker, "merge_overlapping")
