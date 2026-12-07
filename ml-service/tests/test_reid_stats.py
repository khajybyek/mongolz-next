"""eval/reid_stats.py statistics and the fixed settings of eval/reid_eval.py.

The attack itself needs InsightFace and face images and is run by hand; these
tests pin the statistics (exact intervals, binomial design limits, AUC,
bootstrap, permutation nulls) and what the attack measures, so a later edit
cannot silently change either.
"""

from __future__ import annotations

import math

import numpy as np
import pytest
from scipy import stats

from eval import reid_stats as rs


@pytest.mark.parametrize("k", [0, 1, 2, 7, 20])
def test_clopper_pearson_matches_scipy_exact(k):
    ci = stats.binomtest(k, 20).proportion_ci(confidence_level=0.95, method="exact")
    assert rs.clopper_pearson(k, 20) == pytest.approx([ci.low, ci.high], abs=1e-12)


def test_zero_and_full_bounds_have_closed_forms():
    assert rs.clopper_pearson(0, 20)[1] == pytest.approx(1 - 0.025 ** (1 / 20))
    assert rs.cp_upper_one_sided(0, 20) == pytest.approx(1 - 0.05 ** (1 / 20))
    assert rs.clopper_pearson(20, 20) == pytest.approx([0.025 ** (1 / 20), 1.0])


def test_binomial_tail_at_chance():
    assert rs.binom_tail(0, 20, 0.05) == 1.0
    assert rs.binom_tail(1, 20, 0.05) == pytest.approx(1 - 0.95**20)
    assert rs.binom_tail(2, 20, 0.05) == pytest.approx(1 - 0.95**20 - 20 * 0.05 * 0.95**19)


def test_min_detectable_rate_for_twenty_identities():
    md = rs.min_detectable_rate(20, 0.05)
    assert md["critical_k"] == 4
    assert rs.binom_tail(3, 20, 0.05) > 0.05 >= md["actual_size"]
    assert md["power_at_rate"] >= 0.80 > rs.binom_tail(4, 20, md["rate"] - 1e-6)


def test_identities_needed_for_a_zero_hit_bound():
    assert rs.n_for_zero_hits(0.10) == 29
    assert rs.n_for_zero_hits(0.10, two_sided=True) == 36
    assert rs.n_for_zero_hits(0.05) == 59
    for b in (0.20, 0.10, 0.05, 0.01):
        n = rs.n_for_zero_hits(b)
        assert rs.cp_upper_one_sided(0, n) < b <= rs.cp_upper_one_sided(0, n - 1)


def test_chance_level_assurance_allows_chance_hits():
    plan = rs.n_for_chance_assurance(0.10)
    n, k = plan["n"], plan["max_hits_allowed"]
    assert rs.cp_upper_one_sided(k, n) < 0.10 <= rs.cp_upper_one_sided(k + 1, n)
    assert plan["probability"] == pytest.approx(stats.binom.cdf(k, n, 1 / n))
    assert plan["probability"] >= 0.80
    assert n > rs.n_for_zero_hits(0.10)


def test_holm_step_down():
    assert rs.holm([0.01, 0.04, 0.03]) == pytest.approx([0.03, 0.06, 0.06])
    assert rs.holm([0.5, 0.9]) == pytest.approx([1.0, 1.0])
    assert rs.holm([0.2]) == [0.2]


def test_auc_counts_ties_as_half():
    assert rs.auc([1, 2, 3], [0, 1.5, 4]) == pytest.approx(5 / 9)
    assert rs.auc([1.0], [1.0]) == 0.5


def test_permutation_auc_of_the_identity_labelling_is_the_auc():
    S = np.random.default_rng(0).normal(size=(12, 12))
    g, i = rs.split_scores(S)
    assert rs.permutation_auc(S, np.arange(12)[None, :])[0] == pytest.approx(rs.auc(g, i))


def test_rank1_permutation_null_known_cases():
    n = 8
    rencontres = rs.rank1_permutation_null(range(n), n)
    assert rencontres[0] == pytest.approx(sum((-1) ** k / math.factorial(k) for k in range(n + 1)))
    assert sum(rencontres) == pytest.approx(1.0)
    hub = rs.rank1_permutation_null([3] * n, n)  # every query's top-1 is the same original
    assert hub[1] == pytest.approx(1.0)


def test_rank1_permutation_null_matches_monte_carlo():
    rng = np.random.default_rng(1)
    n = 10
    top1 = rng.integers(0, n, n)
    exact = np.array(rs.rank1_permutation_null(top1, n))
    perms = rs.random_permutations(n, 50000, rng)
    mc = np.bincount((perms == top1[None, :]).sum(axis=1), minlength=n + 1) / perms.shape[0]
    assert np.abs(exact - mc).max() < 0.01


def test_identity_bootstrap_never_counts_a_genuine_pair_as_impostor():
    boots = rs.identity_bootstrap_auc(np.eye(6), 300, np.random.default_rng(3))
    assert np.all(boots[np.isfinite(boots)] == 1.0)


def test_separable_and_null_matrices():
    rng = np.random.default_rng(2)
    n = 20
    noise = rng.normal(0, 0.05, (n, n))
    strong = rs.analyse_method("strong", noise + np.eye(n), [True] * n, B=500, P=999, seed=0)
    assert strong["auc"]["value"] == 1.0
    assert strong["auc"]["bootstrap95"] == [1.0, 1.0]
    assert strong["auc"]["perm_p_one_sided"] == pytest.approx(1 / 1000)
    assert strong["rank1"]["count"] == n
    assert strong["detector_survival"]["count"] == n
    null = rs.analyse_method("null", noise, None, B=500, P=999, seed=0)
    lo, hi = null["auc"]["bootstrap95"]
    assert lo < 0.5 < hi
    assert null["auc"]["perm_p_one_sided"] > 0.05


def test_hits_on_hub_originals_are_flagged():
    S = np.zeros((5, 5))
    S[:4, 0] = 1.0  # queries 0-3 all rank original 0 first; only query 0 is a hit
    S[4, 4] = 1.0
    r = rs.analyse_method("hub", S, None, B=50, P=99, seed=0)["rank1"]
    assert r["count"] == 2
    assert r["hit_original_indegree"] == [4, 1]
    assert r["hits_on_hub_originals"] == 1
    assert r["top1_indegree_max"] == 4


def test_analyse_with_tessellations_and_markdown():
    rng = np.random.default_rng(4)
    n = 10
    mats = [rng.normal(0, 0.04, (n, n)) for _ in range(3)]
    scores = {
        "meta": {"n": n},
        "methods": {
            "cubist_vip": {"sim": mats[0].tolist(), "query_detected": [False] * n},
            "gaussian": {"sim": (mats[0] + np.eye(n)).tolist(), "query_detected": [True] * n},
        },
        "tessellations": {"cubist_vip": [{"seed_offset": 1, "sim": mats[1].tolist()},
                                         {"seed_offset": 2, "sim": mats[2].tolist()}]},
    }
    rep = rs.analyse(scores, B=200, P=199, seed=0)
    t = rep["tessellations"]["cubist_vip"]
    main = rep["methods"]["cubist_vip"]["auc"]
    assert t["tessellations"] == 3
    assert t["per_tessellation"][0]["auc"] == main["value"]
    assert t["per_tessellation"][0]["perm_p_one_sided"] == main["perm_p_one_sided"]
    g, i = rs.split_scores(np.mean(mats, axis=0))
    assert t["mean_similarity_attacker"]["auc"]["value"] == pytest.approx(rs.auc(g, i))
    assert rep["design"]["critical_rank1_count"] == rs.critical_count(n, 1 / n)
    raw = [rep["methods"][m]["auc"]["perm_p_one_sided"] for m in ("cubist_vip", "gaussian")]
    holm = [rep["methods"][m]["auc"]["perm_p_holm_across_methods"] for m in ("cubist_vip", "gaussian")]
    assert holm == pytest.approx(rs.holm(raw))
    md = rs.render_markdown(rep)
    assert "Tessellation sensitivity" in md and "| gaussian |" in md


def test_rejects_a_non_square_matrix():
    with pytest.raises(ValueError):
        rs.analyse({"methods": {"x": {"sim": [[0.1, 0.2], [0.3, 0.4], [0.5, 0.6]]}}})


def test_thresholds_are_the_pipeline_constants():
    import recording_pipeline as rp

    assert rs.THRESHOLDS == {
        "dedup": rp.DEDUP_THRESHOLD,
        "tier_match": rp.TIER_MATCH_THRESHOLD,
        "alert": rp.ALERT_THRESHOLD,
    }


def test_reid_eval_settings_are_pinned():
    import view_renderer
    from eval import reid_eval as ev

    assert list(ev.ALGOS) == ["cubist_relaxed", "cubist_standard", "cubist_vip", "pixelate", "gaussian"]
    assert ev.SEEDED == ("cubist_relaxed", "cubist_standard", "cubist_vip")
    assert ev.PAD_RATIO == view_renderer._PAD_RATIO == 0.35
    assert ev.DET_SIZE == (320, 320)
    assert (ev.PIXELATE_BLOCKS, ev.GAUSSIAN_KERNEL, ev.GAUSSIAN_SIGMA) == (8, (21, 21), 8)


def test_reid_eval_mask_region_and_seed():
    from eval import reid_eval as ev

    box = np.array([100.5, 200.25, 300.75, 450.5], dtype=np.float32)
    assert ev.mask_region(box, (1024, 1024, 3)) == ((30, 112, 370, 538), 6 * 7919 + 10 * 104729)
    edge = np.array([0.0, 0.0, 50.0, 50.0], dtype=np.float32)
    assert ev.mask_region(edge, (60, 60, 3))[0] == (0, 0, 60, 60)


def test_crop_unmasked_fraction_counts_only_in_image_pixels_outside_the_mask():
    from insightface.utils import face_align

    from eval import reid_eval as ev

    tpl = face_align.arcface_dst  # landmarks at the template: the crop is the image's top-left 112 px
    assert ev.crop_unmasked_fraction(tpl, (0, 0, 112, 112), (112, 112, 3)) == 0.0
    assert ev.crop_unmasked_fraction(tpl, (0, 0, 56, 112), (112, 112, 3)) == pytest.approx(0.5, abs=0.02)
    assert ev.crop_unmasked_fraction(tpl, (200, 200, 300, 300), (400, 400, 3)) == 1.0
    # crop hanging 50 px off the left edge: border pixels are black, not unmasked
    shifted = tpl - np.array([50.0, 0.0], dtype=np.float32)
    assert ev.crop_unmasked_fraction(shifted, (0, 0, 112, 112), (112, 112, 3)) == 0.0


def test_hits_on_queries_with_unmasked_crop_pixels():
    S = np.full((4, 4), 0.1)
    np.fill_diagonal(S, 0.5)  # every query is a rank-1 hit
    scores = {"methods": {"m": {"sim": S.tolist()}},
              "queries": {"crop_unmasked_fraction": [0.0, 0.07, 0.0, 0.01]}}
    rep = rs.analyse(scores, B=20, P=19)
    assert rep["methods"]["m"]["rank1"]["hits_on_queries_with_unmasked_crop"] == 2
    assert rep["methods"]["m"]["auc"]["without_unmasked_crop_queries"] == 1.0  # queries 0 and 2 only
    assert rep["crop_unmasked"] == {"queries_with_unmasked_pixels": 2, "n": 4,
                                    "max_fraction": 0.07, "mean_fraction": pytest.approx(0.02)}
    assert "for 2/4 queries" in rs.render_markdown(rep)
    scores["queries"]["crop_unmasked_fraction"] = [0.0]
    with pytest.raises(ValueError):
        rs.analyse(scores, B=20, P=19)
