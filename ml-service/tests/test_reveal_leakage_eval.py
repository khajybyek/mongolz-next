"""Static checks on eval/reveal_leakage_eval.py: method set, masker settings, intervals.

The evaluation itself needs portraits and InsightFace and is run by hand; these
tests pin what it measures so a later edit cannot silently change it.
"""

from __future__ import annotations

import numpy as np
import pytest

import view_renderer
from eval import reveal_leakage_eval as ev


def test_methods_and_thresholds():
    assert ev.METHODS == ("live_pipeline", "playback_view", "reveal_legacy", "reveal_dec6", "reveal")
    assert set(ev.HISTORY) == {"reveal_legacy", "reveal_dec6"}
    assert ev.REFERENCE == "playback_view"
    assert ev.SHOWN_LEVELS == {"shown_ge_50": 0.5, "shown_ge_20": 0.2}


def test_scenarios():
    names = [s.name for s in ev.SCENARIOS]
    assert names[:2] == ["cross", "takeover"] and len(names) == len(set(names)) == 13
    for s in ev.SCENARIOS:
        for i in range(ev.FRAMES):
            for p in ev._positions(s.kind, s.size, i).values():
                if p is not None:
                    x, y = int(p[0]), int(p[1])
                    assert 0 <= x and x + s.size <= ev.W and 0 <= y and y + s.size <= ev.H, (s.name, i)


def test_original_paths_are_kept():
    # 150 px cross / takeover: the paths of the original evaluation.
    y = (ev.H - ev.FACE) // 2
    for i in range(ev.FRAMES):
        f = i / (ev.FRAMES - 1)
        c = ev._positions("cross", ev.FACE, i)
        assert (int(c["target"][0]), int(c["bystander"][0])) == (
            int(60 + f * (ev.W - ev.FACE - 120)), int(ev.W - ev.FACE - 60 - f * (ev.W - ev.FACE - 120)))
        t = ev._positions("takeover", ev.FACE, i)
        assert int(t["target"][0]) == int(80 + f * (ev.W - ev.FACE - 160)) and t["target"][1] == y
        assert (t["bystander"] is None) == (i < ev.FRAMES // 3)


def test_mcnemar_and_bootstrap():
    assert ev.mcnemar_exact(0, 0) == 1.0
    assert ev.mcnemar_exact(0, 4) == 0.125
    assert ev.mcnemar_exact(14, 4) == pytest.approx(0.0309, abs=1e-4)
    assert ev.clip_bootstrap([1, 2, 3], [1, 2, 3]) == [0.0, 0.0]
    lo, hi = ev.clip_bootstrap([2] * 10, [0] * 10)
    assert lo == hi == 20.0


def test_reveal_runs_the_production_code_path(monkeypatch):
    calls = []
    import reveal_job

    monkeypatch.setattr(reveal_job.RevealProcessor, "_find_target_boxes",
                        lambda self, f, t, thr: calls.append("match") or [])
    orig = reveal_job.RevealProcessor._selective_blur
    monkeypatch.setattr(reveal_job.RevealProcessor, "_selective_blur",
                        lambda self, f, k, identify=True: calls.append("blur") or orig(self, f, k, identify=identify))
    frames = [np.zeros((ev.H, ev.W, 3), dtype=np.uint8)] * 10
    outs, _ = ev.run_method("reveal", None, None, frames)
    assert len(outs) == 10 and calls.count("blur") == 10
    assert calls.count("match") == 3  # frames 0, 4, 9 — the production cadence


def test_playback_view_masker_matches_the_view_renderer():
    m = ev._playback_view_masker(None)
    assert m.haar_scale == view_renderer._HAAR_SCALE == 1.05
    assert m.haar_neighbors == view_renderer._HAAR_MIN_NEIGHBORS == 3
    assert m.haar_min_size == view_renderer._HAAR_MIN_SIZE == (24, 24)
    assert m.pad_ratio == view_renderer._PAD_RATIO == 0.35
    assert m.merge_iou == 0.4  # FaceMasker default, as the renderer leaves it
    assert m.fail_closed is True


def test_historic_reveal_maskers_keep_their_settings():
    assert ev._reveal_masker(None, fixed=False).merge_iou == 0.4
    dec6 = ev._reveal_masker(None, fixed=True)
    assert dec6.merge_iou == 0.7 and isinstance(dec6, ev._Dec6RevealMasker)
    assert dec6.haar_min_size == (20, 20) and dec6.paint_merge_iou is None


@pytest.mark.parametrize(
    ("k", "n", "expected"),
    [(0, 40, [0.0, 0.0876]), (5, 40, [0.0546, 0.2611]), (40, 40, [0.9124, 1.0]), (0, 0, None)],
)
def test_wilson_interval(k, n, expected):
    assert ev.wilson_interval(k, n) == expected


def test_rate_reports_count_rate_and_interval():
    assert ev._rate(3, 60) == {"count": 3, "rate": 0.05, "wilson95": ev.wilson_interval(3, 60)}
    assert ev._rate(0, 0) == {"count": 0, "rate": None, "wilson95": None}


def test_unknown_method_is_refused():
    frames = [np.zeros((ev.H, ev.W, 3), dtype=np.uint8)]
    with pytest.raises(ValueError):
        ev.run_method("playback", None, None, frames)
    with pytest.raises(ValueError):
        ev.run_method("reveal_fixed", None, None, frames)


def test_front_crossings_draw_the_bystander_in_front():
    assert ev.z_order("cross") == ["bystander", "target"]
    assert ev.z_order("cross", front=True) == ["target", "bystander"]
    assert ev.z_order("two_bystanders") == ["bystander", "target", "front"]
    front = {s.name: s for s in ev.SCENARIOS if s.front}
    assert set(front) == {"cross_front", "cross_front_r90", "cross_front_r180"}
    assert {s.rot for s in front.values()} == {0, 90, 180}
    assert ev.DUPLICATE_SCENARIOS == {"cross_aug_enroll": "cross"}


@pytest.mark.parametrize("rot,code", [(90, "ROTATE_90_CLOCKWISE"), (180, "ROTATE_180")])
def test_rotated_core_box_follows_the_rotated_sprite(rot, code):
    img = np.zeros((100, 100), np.uint8)
    img[10:30, 50:90] = 255  # box (0.5, 0.1, 0.9, 0.3)
    rotated = ev.cv2.rotate(img, getattr(ev.cv2, code))
    ys, xs = np.nonzero(rotated)
    got = (xs.min() / 100, ys.min() / 100, (xs.max() + 1) / 100, (ys.max() + 1) / 100)
    assert ev.rotate_box_frac((0.5, 0.1, 0.9, 0.3), rot) == pytest.approx(got)


def _fake_clip(scn, k, rows_by_method):
    return {"scenario": scn, "k": k, "methods": {
        m: {"rows": rows, "sec_per_frame": 0.1, "load_before": (1, 1, 1), "load_after": (1, 1, 1),
            "restored_vs_playback": None if m == ev.REFERENCE else
            {"px": 10, "nontarget_px": 2, "target_px": 8, "frames_with_nontarget": 1}}
        for m, rows in rows_by_method.items()}}


def test_distinct_totals_count_shared_clips_once():
    methods = ["playback_view", "reveal_dec6", "reveal"]
    shown = {"t": [0.0, 0.0], "b": [["bystander", 0.9, 0.9, 100, 10]]}
    hidden = {"t": [0.0, 0.0], "b": [["bystander", 0.0, 0.0, 100, 10]]}
    rows = {"playback_view": [hidden], "reveal_dec6": [shown], "reveal": [hidden]}
    two = {"t": [0.0, 0.0], "b": [["bystander", 0.9, 0.9, 100, 10], ["front", 0.0, 0.0, 100, 10]]}
    rows2 = {"playback_view": [hidden | {"b": hidden["b"] + [["front", 0.0, 0.0, 100, 10]]}],
             "reveal_dec6": [two], "reveal": [two]}
    recs = [_fake_clip("cross", 0, rows), _fake_clip("cross_aug_enroll", 0, rows),
            _fake_clip("two_bystanders", 0, rows2)]
    agg = ev.aggregate(recs, methods)
    assert agg["totals"]["reveal_dec6"]["reveal_only"]["shown_ge_50"] == 3
    d = agg["totals_distinct"]["reveal_dec6"]
    assert d["reveal_only"]["shown_ge_50"] == 1 and d["bystander_frames"] == 2
    assert d["scenarios"] == ["cross", "two_bystanders"]
    assert agg["totals"]["reveal"]["reveal_only"]["shown_ge_50"] == 1
    assert agg["totals_distinct"]["reveal"]["reveal_only"]["shown_ge_50"] == 0
    assert agg["totals"]["reveal"]["vs_reveal_dec6"]["reference_only"]["shown_ge_50"] == 2
    assert agg["results"]["cross"]["reveal"]["restored_vs_playback"]["nontarget_share"] == 0.2
    area = agg["results"]["cross"]["reveal_dec6"]["bystander"]["shown_visible_area"]["shown_ge_50"]
    assert area["count"] == 1 and area["with_visible_core"] == 1
    assert "Totals over distinct clip sets" in ev.markdown(
        {"clips": 1, "frames_per_clip": 1, "frame_size": [ev.W, ev.H], **agg})
