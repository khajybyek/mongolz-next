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
    assert names[:2] == ["cross", "takeover"] and len(names) == len(set(names)) == 10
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
