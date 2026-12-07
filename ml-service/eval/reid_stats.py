#!/usr/bin/env python3
"""Re-identification statistics that do not depend on gallery size (thesis Table 6-8).

A closed-set rank-1 count out of 20 is a weak measure: chance alone is 1/20,
and 0, 1 or 2 hits are all ordinary chance outcomes. This script reads the
query x gallery cosine matrices written by ``reid_eval.py --scores``
(row i = masked image i, column j = original j, diagonal = genuine pair) and
reports per method:

* genuine (masked vs its own original) and impostor (masked vs the N-1 other
  originals) cosine distributions, and the decidability index d';
* ROC AUC of genuine vs impostor scores with a 95 % identity-level bootstrap
  interval (identities resampled with replacement, impostor pairs restricted
  to distinct identities: the "subsets bootstrap" of Bolle et al., 2004), and
  a one-sided identity-permutation p-value (labels shuffled, H0: the masked
  image carries no information about which original it came from), also
  Holm-adjusted over the methods in the file;
* the rank-1 count with an exact Clopper-Pearson 95 % interval, the binomial
  tail P(X >= k | chance = 1/N), and the exact permutation tail that keeps the
  observed top-1 pattern (masked queries often pile onto one "hub" original,
  which the binomial model ignores);
* true-match counts at the pipeline's cosine thresholds (dedup 0.35, tier
  match 0.40, alert 0.45);
* when the scores carry ``queries.crop_unmasked_fraction``: the rank-1 hits on
  queries whose aligned crop samples unmasked (gallery-identical) pixels, and
  the AUC without those identities;
and once per run the design limits of N identities: the smallest true rank-1
rate an exact one-sided binomial test (alpha 0.05) detects with 80 % power, and
how many identities bound rank-1 below a target when no hit is observed.

Usage:
  python ml-service/eval/reid_stats.py --scores reid_scores.json \
      [--output reid_stats.json] [--markdown reid_stats.md] \
      [--boot 10000] [--perm 20000] [--seed 0]
Needs only numpy and scipy; runs in seconds.
"""
from __future__ import annotations

import argparse
import json
import math
import zlib
from fractions import Fraction
from pathlib import Path
from typing import Sequence

import numpy as np
from scipy import stats

CONF = 0.95
ALPHA = 0.05
POWER = 0.80
# recording_pipeline: DEDUP_THRESHOLD, TIER_MATCH_THRESHOLD, ALERT_THRESHOLD
THRESHOLDS = {"dedup": 0.35, "tier_match": 0.40, "alert": 0.45}
BOUND_TARGETS = (0.10, 0.05)


# ── intervals and binomial design ──────────────────────────────────────────


def clopper_pearson(k: int, n: int, conf: float = CONF) -> list[float]:
    """Exact two-sided Clopper-Pearson interval for k successes in n trials."""
    a = 1.0 - conf
    lo = 0.0 if k == 0 else float(stats.beta.ppf(a / 2, k, n - k + 1))
    hi = 1.0 if k == n else float(stats.beta.ppf(1 - a / 2, k + 1, n - k))
    return [lo, hi]


def cp_upper_one_sided(k: int, n: int, conf: float = CONF) -> float:
    """Exact one-sided upper confidence bound (Clopper-Pearson)."""
    return 1.0 if k == n else float(stats.beta.ppf(conf, k + 1, n - k))


def binom_tail(k: int, n: int, p: float) -> float:
    """P(X >= k) for X ~ Binomial(n, p)."""
    return float(stats.binom.sf(k - 1, n, p))


def critical_count(n: int, p0: float, alpha: float = ALPHA) -> int:
    """Smallest k with P(X >= k | p0) <= alpha (exact one-sided binomial test)."""
    for k in range(n + 2):
        if binom_tail(k, n, p0) <= alpha:
            return k
    return n + 1


def min_detectable_rate(n: int, p0: float, alpha: float = ALPHA, power: float = POWER) -> dict:
    """Smallest true rate the exact one-sided test at level alpha detects with `power`."""
    c = critical_count(n, p0, alpha)
    lo, hi = p0, 1.0
    for _ in range(200):
        mid = (lo + hi) / 2
        if binom_tail(c, n, mid) >= power:
            hi = mid
        else:
            lo = mid
    return {"critical_k": c, "actual_size": binom_tail(c, n, p0), "rate": hi,
            "power_at_rate": binom_tail(c, n, hi)}


def n_for_zero_hits(bound: float, conf: float = CONF, two_sided: bool = False) -> int:
    """Fewest trials whose zero-hit upper confidence limit is below `bound`."""
    a = (1.0 - conf) / 2 if two_sided else 1.0 - conf
    n = max(1, math.floor(math.log(a) / math.log(1.0 - bound)) - 1)
    while 1.0 - a ** (1.0 / n) >= bound:
        n += 1
    return n


def n_for_chance_assurance(bound: float, assurance: float = POWER, conf: float = CONF,
                           n_max: int = 2000) -> dict:
    """Closed-set size N at which a mask at chance level (hits ~ Binomial(N, 1/N))
    gets a one-sided upper bound below `bound` with probability >= `assurance`."""
    for n in range(2, n_max + 1):
        k_ok = -1
        for k in range(n + 1):
            if cp_upper_one_sided(k, n, conf) < bound:
                k_ok = k
            else:
                break
        if k_ok < 0:
            continue
        prob = float(stats.binom.cdf(k_ok, n, 1.0 / n))
        if prob >= assurance:
            return {"n": n, "max_hits_allowed": k_ok, "probability": prob}
    raise ValueError("no N up to n_max reaches the requested assurance")


# ── score-based statistics ─────────────────────────────────────────────────


def auc(genuine: np.ndarray, impostor: np.ndarray) -> float:
    """ROC AUC = P(genuine > impostor) + 0.5 P(tie) (Mann-Whitney)."""
    imp = np.sort(np.asarray(impostor, dtype=np.float64))
    gen = np.asarray(genuine, dtype=np.float64)
    lt = np.searchsorted(imp, gen, side="left")
    le = np.searchsorted(imp, gen, side="right")
    return float((lt.sum() + 0.5 * (le - lt).sum()) / (gen.size * imp.size))


def split_scores(S: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    off = ~np.eye(S.shape[0], dtype=bool)
    return np.diag(S).copy(), S[off]


def identity_bootstrap_auc(S: np.ndarray, B: int, rng: np.random.Generator) -> np.ndarray:
    """AUC over B identity resamples (genuine = resampled diagonal, impostor =
    pairs of distinct underlying identities)."""
    n = S.shape[0]
    out = np.empty(B)
    for b in range(B):
        idx = rng.integers(0, n, n)
        sub = S[np.ix_(idx, idx)]
        same = idx[:, None] == idx[None, :]
        imp = sub[~same]
        out[b] = auc(np.diag(sub), imp) if imp.size else np.nan
    return out


def random_permutations(n: int, B: int, rng: np.random.Generator) -> np.ndarray:
    return np.argsort(rng.random((B, n)), axis=1)


def permutation_auc(S: np.ndarray, perms: np.ndarray) -> np.ndarray:
    """AUC when query i is (wrongly) labelled as identity perms[:, i]."""
    n = S.shape[0]
    ranks = stats.rankdata(S.ravel(), method="average").reshape(S.shape)
    r_gen = ranks[np.arange(n), perms].sum(axis=1)
    n_imp = n * n - n
    return (r_gen - n * (n + 1) / 2) / (n * n_imp)


def genuine_ranks(S: np.ndarray) -> np.ndarray:
    """1 + number of originals scoring strictly above the query's own."""
    return 1 + (S > np.diag(S)[:, None]).sum(axis=1)


def holm(pvalues: Sequence[float]) -> list[float]:
    """Holm step-down adjusted p-values (family-wise error control)."""
    p = np.asarray(pvalues, dtype=np.float64)
    m = p.size
    adj = np.empty(m)
    running = 0.0
    for rank, i in enumerate(np.argsort(p, kind="stable")):
        running = max(running, min(1.0, (m - rank) * p[i]))
        adj[i] = running
    return adj.tolist()


def rank1_permutation_null(top1: Sequence[int], n: int) -> list[float]:
    """Exact P(X = k), k = 0..n, of rank-1 hits under a uniformly random
    labelling, given each query's top-1 original (rook polynomial of the
    board {(i, top1[i])})."""
    counts = np.bincount(np.asarray(top1, dtype=int), minlength=n)
    e = [1] + [0] * n                      # elementary symmetric polys of counts
    for c in (int(x) for x in counts if x):
        for m in range(n, 0, -1):
            e[m] += e[m - 1] * c
    total = math.factorial(n)
    probs = []
    for k in range(n + 1):
        s = sum((-1) ** (m - k) * math.comb(m, k) * e[m] * math.factorial(n - m)
                for m in range(k, n + 1))
        probs.append(float(Fraction(s, total)))
    return probs


def _describe(x: np.ndarray) -> dict:
    return {"n": int(x.size), "mean": float(x.mean()), "sd": float(x.std(ddof=1)),
            "min": float(x.min()), "median": float(np.median(x)), "max": float(x.max())}


def _rng(seed: int, name: str, purpose: int) -> np.random.Generator:
    return np.random.default_rng([seed, zlib.crc32(name.encode()), purpose])


def analyse_method(name: str, S: np.ndarray, detected: Sequence[bool] | None,
                   B: int, P: int, seed: int, unmasked: Sequence[float] | None = None) -> dict:
    n = S.shape[0]
    gen, imp = split_scores(S)
    obs_auc = auc(gen, imp)
    boot = identity_bootstrap_auc(S, B, _rng(seed, name, 1))
    boot = boot[np.isfinite(boot)]
    perms = random_permutations(n, P, _rng(seed, name, 2))
    null_auc = permutation_auc(S, perms)
    top1 = S.argmax(axis=1)
    hits = np.flatnonzero(top1 == np.arange(n))
    k = int(hits.size)
    indegree = np.bincount(top1, minlength=n)
    pnull = rank1_permutation_null(top1, n)
    ranks = genuine_ranks(S)
    det = None
    if detected is not None:
        kd = int(sum(bool(d) for d in detected))
        det = {"count": kd, "n": n, "cp95": clopper_pearson(kd, n)}
    sd_pool = math.sqrt((gen.var(ddof=1) + imp.var(ddof=1)) / 2)
    auc_clean = None
    if unmasked is not None and any(u > 0 for u in unmasked):
        keep = [i for i in range(n) if unmasked[i] <= 0]
        if len(keep) >= 2:
            auc_clean = auc(*split_scores(S[np.ix_(keep, keep)]))
    return {
        "genuine": _describe(gen),
        "impostor": _describe(imp),
        "d_prime": float((gen.mean() - imp.mean()) / sd_pool) if sd_pool > 0 else None,
        "auc": {
            "value": obs_auc,
            "bootstrap95": [float(np.quantile(boot, 0.025)), float(np.quantile(boot, 0.975))],
            "bootstrap_resamples": int(boot.size),
            "perm_p_one_sided": float((1 + np.sum(null_auc >= obs_auc - 1e-12)) / (P + 1)),
            "perm_null95": [float(np.quantile(null_auc, 0.025)), float(np.quantile(null_auc, 0.975))],
            "permutations": P,
            # same AUC without the identities whose aligned crop sampled unmasked pixels
            "without_unmasked_crop_queries": auc_clean,
        },
        "rank1": {
            "count": k,
            "n": n,
            "cp95": clopper_pearson(k, n),
            "cp95_upper_one_sided": cp_upper_one_sided(k, n),
            "binom_p_ge_k_chance": binom_tail(k, n, 1.0 / n),
            "perm_p_ge_k_exact": float(sum(pnull[k:])),
            "perm_null_pmf_k0_to_5": [float(x) for x in pnull[:6]],
            "top1_indegree_max": int(indegree.max()),
            # how many masked queries share each hit's original as their top-1;
            # > 1 means the hit landed on a "hub" that other masked faces pick
            # too, so the hit is explained without any identity cue
            "hit_original_indegree": [int(indegree[i]) for i in hits],
            "hits_on_hub_originals": int(sum(indegree[i] > 1 for i in hits)),
            # hits whose aligned crop also sampled unmasked (gallery-identical) pixels
            "hits_on_queries_with_unmasked_crop": (
                None if unmasked is None else int(sum(unmasked[i] > 0 for i in hits))),
        },
        "genuine_rank": {
            "per_query": ranks.tolist(),
            "mean": float(ranks.mean()),
            "chance_mean": (n + 1) / 2,
            "mean_query_auc": float(((n - ranks) / (n - 1)).mean()),
        },
        "detector_survival": det,
        "true_match_at": {
            key: {"threshold": t, "genuine_ge": int((gen >= t).sum()),
                  "cp95": clopper_pearson(int((gen >= t).sum()), n),
                  "impostor_ge": int((imp >= t).sum()), "impostor_n": int(imp.size)}
            for key, t in THRESHOLDS.items()
        },
    }


def analyse_tessellations(name: str, mats: Sequence[np.ndarray], B: int, P: int, seed: int) -> dict:
    """Seed sensitivity of one cubist tier; mats[0] is the main (Table 6-8) run.

    Also scores a "mean-similarity attacker" who sees each face under every
    tessellation (in video the seed changes whenever the face crosses a 32-px
    cell) and averages its cosine to each original."""
    n = mats[0].shape[0]
    per = []
    for t, S in enumerate(mats):
        gen, imp = split_scores(S)
        a = auc(gen, imp)
        key = name if t == 0 else f"{name}#{t}"  # t = 0 reuses the main run's permutations
        null = permutation_auc(S, random_permutations(n, P, _rng(seed, key, 2)))
        per.append({"auc": a, "perm_p_one_sided": float((1 + np.sum(null >= a - 1e-12)) / (P + 1)),
                    "rank1": int((S.argmax(axis=1) == np.arange(n)).sum()),
                    "genuine_mean": float(gen.mean())})
    aucs = np.array([p["auc"] for p in per])
    return {
        "tessellations": len(mats),
        "per_tessellation": per,
        "auc_mean": float(aucs.mean()),
        "auc_min": float(aucs.min()),
        "auc_max": float(aucs.max()),
        "tessellations_perm_p_le_alpha": int(sum(p["perm_p_one_sided"] <= ALPHA for p in per)),
        "rank1_pooled_not_independent": {"count": int(sum(p["rank1"] for p in per)),
                                         "queries": len(mats) * n},
        "mean_similarity_attacker": analyse_method(f"{name}#mean", np.mean(mats, axis=0), None, B, P, seed),
    }


def design_limits(n: int) -> dict:
    chance = 1.0 / n
    md = min_detectable_rate(n, chance)
    return {
        "n": n,
        "chance_rank1": chance,
        "binom_p_ge_k_chance": {str(k): binom_tail(k, n, chance) for k in range(6)},
        "one_sided_exact_test_alpha": ALPHA,
        "critical_rank1_count": md["critical_k"],
        "critical_count_actual_size": md["actual_size"],
        "min_detectable_rank1_rate_80pct_power": md["rate"],
        "power_at_rate": {str(p): binom_tail(md["critical_k"], n, p) for p in (0.10, 0.15, 0.20, 0.30)},
        "zero_hit_bounds_at_n": {"cp95_two_sided_upper": clopper_pearson(0, n)[1],
                                 "one_sided_upper95": cp_upper_one_sided(0, n)},
        "identities_needed_zero_hits": {
            str(b): {"one_sided95": n_for_zero_hits(b), "two_sided95_upper": n_for_zero_hits(b, two_sided=True)}
            for b in BOUND_TARGETS
        },
        "identities_needed_chance_level_mask_80pct": {
            str(b): n_for_chance_assurance(b) for b in BOUND_TARGETS
        },
    }


def _matrix(sim, n: int | None, label: str) -> np.ndarray:
    S = np.asarray(sim, dtype=np.float64)
    if S.ndim != 2 or S.shape[0] != S.shape[1] or S.shape[0] < 3:
        raise ValueError(f"{label}: need a square N x N score matrix with N >= 3")
    if n is not None and S.shape[0] != n:
        raise ValueError(f"{label}: all matrices must use the same identities")
    return S


def analyse(scores: dict, B: int = 10000, P: int = 20000, seed: int = 0) -> dict:
    methods, mats = {}, {}
    n = None
    unmasked = (scores.get("queries") or {}).get("crop_unmasked_fraction")
    for name, block in scores["methods"].items():
        mats[name] = _matrix(block["sim"], n, name)
        n = mats[name].shape[0]
        if unmasked is not None and len(unmasked) != n:
            raise ValueError("crop_unmasked_fraction: one value per query expected")
        methods[name] = analyse_method(name, mats[name], block.get("query_detected"), B, P, seed,
                                       unmasked)
    # several methods are tested on the same identities: Holm step-down over all of them
    for name, p_adj in zip(methods, holm([r["auc"]["perm_p_one_sided"] for r in methods.values()])):
        methods[name]["auc"]["perm_p_holm_across_methods"] = p_adj
    tess = {}
    for name, entries in (scores.get("tessellations") or {}).items():
        if name in mats and entries:
            extra = [_matrix(e["sim"], n, f"{name} tessellation") for e in entries]
            tess[name] = analyse_tessellations(name, [mats[name], *extra], B, P, seed)
    crop = None
    if unmasked is not None:
        crop = {"queries_with_unmasked_pixels": int(sum(u > 0 for u in unmasked)), "n": n,
                "max_fraction": float(max(unmasked)), "mean_fraction": float(np.mean(unmasked))}
    return {
        "meta": {"source": scores.get("meta", {}), "bootstrap_resamples": B,
                 "permutations": P, "seed": seed, "confidence": CONF},
        "crop_unmasked": crop,
        "design": design_limits(n),
        "methods": methods,
        "tessellations": tess,
    }


# ── markdown ───────────────────────────────────────────────────────────────


def _f(x: float, d: int = 3) -> str:
    return f"{x:.{d}f}"


def _p(x: float) -> str:
    return f"{x:.2g}" if x < 0.001 else f"{x:.3f}"


def _ci(ci: Sequence[float], d: int = 3) -> str:
    return f"[{ci[0]:.{d}f}, {ci[1]:.{d}f}]"


def _hubs(k: dict) -> str:
    deg = k["hit_original_indegree"]
    if not deg:
        return f"– (max in-degree {k['top1_indegree_max']})"
    shown = f" ({', '.join(map(str, deg))})" if len(deg) <= 5 else ""
    return f"{k['hits_on_hub_originals']} of {len(deg)}{shown}"


def render_markdown(rep: dict) -> str:
    d = rep["design"]
    n = d["n"]
    m = rep["meta"]
    lines = [
        f"# Re-identification statistics (n = {n} identities, closed set)",
        "",
        f"Source: `reid_eval.py --scores` (inputs sha256 `{str(m['source'].get('inputs_sha256', '?'))[:16]}…`); "
        f"{m['bootstrap_resamples']} identity-bootstrap resamples, {m['permutations']} label permutations, seed {m['seed']}.",
        "",
        "## Genuine vs impostor cosine (gallery-size independent)",
        "",
        f"Genuine = masked image vs its own original ({n}); impostor = vs the {n - 1} other originals "
        f"({n * (n - 1)}). AUC 0.5 = the masked image says nothing about which original it came from.",
        "",
        "| Method | Genuine mean ± sd [min, max] | Impostor mean ± sd [min, max] | d′ | ROC AUC | 95 % bootstrap CI "
        "| perm. p (AUC ≥ obs.) | Holm over methods | perm. null 95 % |",
        "|---|---|---|---|---|---|---|---|---|",
    ]
    for name, r in rep["methods"].items():
        g, i, a = r["genuine"], r["impostor"], r["auc"]
        holm_p = a.get("perm_p_holm_across_methods")
        lines.append(
            f"| {name} | {_f(g['mean'])} ± {g['sd']:.3f} [{_f(g['min'])}, {_f(g['max'])}] "
            f"| {_f(i['mean'])} ± {i['sd']:.3f} [{_f(i['min'])}, {_f(i['max'])}] "
            f"| {r['d_prime']:.2f} | {a['value']:.3f} | {_ci(a['bootstrap95'])} "
            f"| {_p(a['perm_p_one_sided'])} | {'–' if holm_p is None else _p(holm_p)} | {_ci(a['perm_null95'])} |"
        )
    lines += [
        "",
        f"## Rank-1 (chance = 1/{n})",
        "",
        "| Method | Rank-1 | Clopper–Pearson 95 % | one-sided 95 % upper | P(X ≥ k), binomial chance | P(X ≥ k), exact permutation | hits on hub originals (their in-degree) | mean genuine rank (chance "
        f"{(n + 1) / 2:g}) | detector survival [CP 95 %] | genuine ≥ 0.45 [CP 95 %] |",
        "|---|---|---|---|---|---|---|---|---|---|",
    ]
    for name, r in rep["methods"].items():
        k = r["rank1"]
        det = r["detector_survival"]
        dets = f"{det['count']}/{det['n']} {_ci(det['cp95'])}" if det else "–"
        tm = r["true_match_at"]["alert"]
        lines.append(
            f"| {name} | {k['count']}/{k['n']} | {_ci(k['cp95'])} | {k['cp95_upper_one_sided']:.3f} "
            f"| {_p(k['binom_p_ge_k_chance'])} | {_p(k['perm_p_ge_k_exact'])} "
            f"| {_hubs(k)} "
            f"| {r['genuine_rank']['mean']:.2f} | {dets} | {tm['genuine_ge']}/{n} {_ci(tm['cp95'])} |"
        )
    crop = rep.get("crop_unmasked")
    if crop:
        per = ", ".join(f"{name} {r['rank1']['hits_on_queries_with_unmasked_crop']}"
                        for name, r in rep["methods"].items())
        clean = [(name, r["auc"]["without_unmasked_crop_queries"]) for name, r in rep["methods"].items()]
        lines += [
            "",
            f"The recogniser's aligned crop also samples unmasked pixels (identical in the gallery photo) for "
            f"{crop['queries_with_unmasked_pixels']}/{crop['n']} queries, at most {crop['max_fraction']:.1%} "
            f"of the crop. Rank-1 hits on those queries: {per}.",
        ]
        if all(a is not None for _, a in clean):
            lines[-1] += " ROC AUC without those identities: " + ", ".join(f"{name} {a:.3f}" for name, a in clean) + "."

    if rep.get("tessellations"):
        lines += [
            "",
            "## Tessellation sensitivity (cubist tiers)",
            "",
            "Table 6-8 masks each face with one Voronoi tessellation. Here every face is also masked with further "
            "seeds. Mean-similarity attacker = cosine to each original averaged over all tessellations of a face "
            "(in video the seed changes whenever the face crosses a 32-px cell).",
            "",
            "| Tier | Tessellations | AUC per tessellation: mean [min, max] | tessellations with perm. p ≤ 0.05 "
            "| rank-1 pooled (not independent) | mean-similarity attacker: AUC [95 % CI] | perm. p | rank-1 [CP 95 %] |",
            "|---|---|---|---|---|---|---|---|",
        ]
        for name, t in rep["tessellations"].items():
            av = t["mean_similarity_attacker"]
            r1 = av["rank1"]
            pooled = t["rank1_pooled_not_independent"]
            lines.append(
                f"| {name} | {t['tessellations']} | {t['auc_mean']:.3f} [{t['auc_min']:.3f}, {t['auc_max']:.3f}] "
                f"| {t['tessellations_perm_p_le_alpha']}/{t['tessellations']} | {pooled['count']}/{pooled['queries']} "
                f"| {av['auc']['value']:.3f} {_ci(av['auc']['bootstrap95'])} | {_p(av['auc']['perm_p_one_sided'])} "
                f"| {r1['count']}/{r1['n']} {_ci(r1['cp95'])} |"
            )
    z = d["identities_needed_zero_hits"]
    c = d["identities_needed_chance_level_mask_80pct"]
    lines += [
        "",
        f"## What n = {n} can show",
        "",
        f"- Exact one-sided binomial test against chance {d['chance_rank1']:.3f} at α = {d['one_sided_exact_test_alpha']}: "
        f"rank-1 must reach **{d['critical_rank1_count']}/{n}** (actual size {d['critical_count_actual_size']:.4f}).",
        f"- Smallest true rank-1 rate detected with 80 % power: **{d['min_detectable_rank1_rate_80pct_power']:.3f}**; "
        "power at 0.10 / 0.15 / 0.20 / 0.30 = "
        + " / ".join(f"{v:.2f}" for v in d["power_at_rate"].values()) + ".",
        f"- Zero hits out of {n} only bound rank-1 below {d['zero_hit_bounds_at_n']['one_sided_upper95']:.3f} "
        f"(one-sided 95 %) or {d['zero_hit_bounds_at_n']['cp95_two_sided_upper']:.3f} (two-sided CP upper).",
    ]
    for b in z:
        lines.append(
            f"- Bound rank-1 below {float(b):.0%} with zero hits: **{z[b]['one_sided95']} identities** (one-sided 95 %), "
            f"{z[b]['two_sided95_upper']} with the two-sided CP upper limit. A mask that is exactly at chance level "
            f"(hits ~ Binomial(N, 1/N)) reaches that bound with 80 % probability only at N = {c[b]['n']} "
            f"(allowing ≤ {c[b]['max_hits_allowed']} chance hits)."
        )
    lines += [
        "",
        "Notes: bootstrap = identities resampled with replacement, impostor pairs limited to distinct identities; "
        "a perfectly separated method gives a degenerate [1, 1] interval. Permutation p-values are one-sided with "
        "+1 smoothing, so the smallest reportable value is 1/(permutations + 1). The exact permutation tail keeps "
        "each query's observed top-1 original; when masked queries pile onto one original it differs from the "
        "binomial tail. A hub original is the top-1 of more than one masked query, so a hit on it is explained "
        "without any identity cue. Holm adjusts the permutation p over the methods in this table only, not over "
        "the tessellation runs. Scores come from one naive attacker (unmodified ArcFace, original landmarks on "
        "detector failure); none of this is an upper bound on leakage.",
        "",
    ]
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--scores", required=True, type=Path)
    ap.add_argument("--output", type=Path)
    ap.add_argument("--markdown", type=Path)
    ap.add_argument("--boot", type=int, default=10000)
    ap.add_argument("--perm", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=0)
    a = ap.parse_args()
    rep = analyse(json.loads(a.scores.read_text()), B=a.boot, P=a.perm, seed=a.seed)
    text = json.dumps(rep, indent=1)
    if a.output:
        a.output.write_text(text)
    md = render_markdown(rep)
    if a.markdown:
        a.markdown.write_text(md)
    print(md)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
