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
    assert ev.METHODS == ("live_pipeline", "playback_view", "reveal_legacy", "reveal_fixed")
    assert ev.SHOWN_LEVELS == {"shown_ge_50": 0.5, "shown_ge_20": 0.2}


def test_playback_view_masker_matches_the_view_renderer():
    m = ev._playback_view_masker(None)
    assert m.haar_scale == view_renderer._HAAR_SCALE == 1.05
    assert m.haar_neighbors == view_renderer._HAAR_MIN_NEIGHBORS == 3
    assert m.haar_min_size == view_renderer._HAAR_MIN_SIZE == (24, 24)
    assert m.pad_ratio == view_renderer._PAD_RATIO == 0.35
    assert m.merge_iou == 0.4  # FaceMasker default, as the renderer leaves it
    assert m.fail_closed is True


def test_reveal_legacy_keeps_its_merge_iou():
    assert ev._reveal_masker(None, fixed=False).merge_iou == 0.4
    assert ev._reveal_masker(None, fixed=True).merge_iou == 0.7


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
        ev.run_method("playback", None, lambda f: [], frames)
