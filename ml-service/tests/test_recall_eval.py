"""Recall evaluation helpers: production presets, data basis, WIDER conversion, statistics."""

from __future__ import annotations

import ast
import importlib
import json
from pathlib import Path

import cv2
import numpy as np
import pytest

from eval.evaluate_masking import PRESETS, load_manifest_with_basis, main
from eval.recall_breakdown import sweep_breakdown, wider_breakdown, wilson
from eval import synthetic_recall_sweep as sweep
from eval.synthetic_recall_sweep import FRAME_H, FRAME_W, background, render
from eval.widerface_manifest import convert, parse_ground_truth, stratified_subset

ML_ROOT = Path(__file__).resolve().parent.parent


def _facemasker_calls(filename: str) -> list[dict]:
    """Keyword arguments of every FaceMasker(...) call, module constants resolved."""
    tree = ast.parse((ML_ROOT / filename).read_text(encoding="utf-8"))
    constants = {}
    for node in tree.body:
        if isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name):
            try:
                constants[node.targets[0].id] = ast.literal_eval(node.value)
            except ValueError:
                continue
        # Constants imported from sibling modules (e.g. reveal_job takes the
        # view renderer's detection settings so both caches see the same boxes).
        if isinstance(node, ast.ImportFrom) and node.module and node.level == 0 \
                and (ML_ROOT / f"{node.module}.py").exists():
            module = importlib.import_module(node.module)
            for alias in node.names:
                value = getattr(module, alias.name, None)
                if isinstance(value, (int, float, str, tuple)):
                    constants[alias.asname or alias.name] = value
    calls = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and getattr(node.func, "id", None) == "FaceMasker":
            kwargs = {}
            for kw in node.keywords:
                if kw.arg == "tier_for":  # mask strength per watchlist tier, not placement
                    continue
                value = kw.value
                kwargs[kw.arg] = constants[value.id] if isinstance(value, ast.Name) else ast.literal_eval(value)
            calls.append(kwargs)
    return calls


@pytest.mark.parametrize("preset, filename, count", [
    ("live", "recording_pipeline.py", 1),
    ("view", "view_renderer.py", 2),
    ("reveal", "reveal_job.py", 1),
])
def test_presets_match_the_production_call_sites(preset, filename, count):
    calls = _facemasker_calls(filename)
    assert len(calls) == count
    for kwargs in calls:
        assert kwargs.pop("fail_closed") is True
        assert kwargs == PRESETS[preset]


def _write_manifest(tmp_path, top: dict) -> Path:
    cv2.imwrite(str(tmp_path / "frame.png"), np.zeros((40, 60, 3), dtype=np.uint8))
    path = tmp_path / "manifest.json"
    path.write_text(json.dumps({"schema_version": 1, **top, "assets": [
        {"id": "f", "type": "image", "path": "frame.png", "faces": [[1, 1, 20, 20]]},
    ]}), encoding="utf-8")
    return path


def test_declared_basis_replaces_consent_only_when_complete(tmp_path):
    dataset = {"kind": "public_research_dataset", "name": "WIDER FACE val", "license": "CC BY-NC-ND 4.0"}
    _assets, basis = load_manifest_with_basis(_write_manifest(tmp_path, {"basis": dataset}))
    assert basis == dataset
    _assets, basis = load_manifest_with_basis(_write_manifest(tmp_path, {"consent_confirmed": True}))
    assert basis == {"kind": "consent"}
    synthetic = {"kind": "synthetic", "name": "StyleGAN3 samples"}
    assert load_manifest_with_basis(_write_manifest(tmp_path, {"basis": synthetic}))[1] == synthetic
    for bad, message in (
        ({"basis": {"kind": "public_research_dataset", "name": "x"}}, "license"),
        ({"basis": {"kind": "own_cameras", "name": "x"}}, "kind"),
        ({"basis": synthetic, "consent_confirmed": True}, "either"),
        ({"basis": {"kind": "synthetic", "name": " "}}, "name"),
        ({}, "consent"),
    ):
        with pytest.raises(ValueError, match=message):
            load_manifest_with_basis(_write_manifest(tmp_path, bad))


def test_cli_preset_and_basis_are_recorded(tmp_path):
    manifest = _write_manifest(tmp_path, {"basis": {"kind": "synthetic", "name": "noise"}})
    report = tmp_path / "report.json"
    assert main(["--manifest", str(manifest), "--detector", "haar", "--preset", "reveal",
                 "--report", str(report)]) in (0, 2)
    config = json.loads(report.read_text(encoding="utf-8"))["configuration"]
    assert config["preset"] == "reveal"
    assert config["masker"]["haar_min_size"] == [24, 24]
    assert config["masker"]["merge_iou"] == 0.7
    assert config["data_basis"] == {"kind": "synthetic", "name": "noise"}


GT = """0--Parade/a.jpg
2
10 20 30 40 2 0 0 0 1 0
5 5 0 9 0 0 0 1 0 0
1--Handshaking/b.jpg
0
0 0 0 0 0 0 0 0 0 0
1--Handshaking/c.jpg
1
90 70 30 40 0 1 1 0 2 1
"""


def test_wider_ground_truth_parsing_and_conversion():
    images = parse_ground_truth(GT)
    assert [name for name, _rows in images] == ["0--Parade/a.jpg", "1--Handshaking/b.jpg", "1--Handshaking/c.jpg"]
    assert [len(rows) for _name, rows in images] == [2, 0, 1]
    assets, sidecar, counts = convert(images, lambda _name: (100, 100))
    assert counts == {"images": 3, "faces": 2, "dropped_without_area": 1, "clipped": 1}
    assert assets[0]["faces"] == [[10, 20, 40, 60]]
    assert assets[2]["faces"] == [[90, 70, 100, 100]]  # clipped to the decoded frame
    # height, width, blur, expression, illumination, invalid, occlusion, pose, clipped
    assert sidecar["wv0003"]["faces"] == [[40, 30, 0, 1, 1, 0, 2, 1, 1]]
    assert sidecar["wv0001"]["dropped_without_area"] == 1
    with pytest.raises(ValueError, match="ten integers"):
        parse_ground_truth("x/a.jpg\n1\n1 2 3\n")


def test_stratified_subset_is_proportional_and_seeded():
    names = [f"{event}--E/{i}.jpg" for event in range(3) for i in range(10 * (event + 1))]
    subset = stratified_subset(names, 12, seed=1)
    assert len(subset) == 12
    per_event = [sum(name.startswith(f"{e}--") for name in subset) for e in range(3)]
    assert per_event == [2, 4, 6]
    assert subset == stratified_subset(names, 12, seed=1)
    assert stratified_subset(names, 0, seed=1) == set(names)


def test_wilson_interval_known_values():
    assert wilson(0, 10) == pytest.approx((0.0, 0.2775), abs=1e-4)
    assert wilson(5, 10) == pytest.approx((0.2366, 0.7634), abs=1e-4)
    assert wilson(0, 0) is None


def _report(faces: int, misses: list[tuple[str, int, float]]) -> dict:
    return {
        "thresholds": {"min_coverage": 0.9, "min_altered_fraction": 0.1},
        "summary": {"annotated_faces": faces, "suspected_exposures": len(misses),
                    "detector_unavailable_frames": 0, "blackout_frames": 0,
                    "latency": {"mean_ms": 50.0, "p95_ms": 60.0, "max_ms": 70.0}},
        "assets": [],
        "suspected_exposures": [{"asset_id": a, "frame": 0, "face_index": i, "coverage": c,
                                 "altered_fraction": 0.0, "mean_abs_delta": 0.0} for a, i, c in misses],
    }


def test_wider_breakdown_joins_exposures_to_face_attributes():
    sidecar = {"face_fields": ["height", "width", "blur", "expression", "illumination",
                               "invalid", "occlusion", "pose", "clipped"],
               "images": {"wv0001": {"width": 1024, "height": 768,
                                     "faces": [[10, 8, 2, 0, 0, 1, 0, 0, 0], [70, 60, 0, 0, 0, 0, 1, 0, 0]]},
                          "wv0002": {"width": 1280, "height": 720,
                                     "faces": [[200, 150, 0, 0, 0, 0, 0, 1, 0]]}}}
    report = _report(3, [("wv0001", 0, 0.0), ("wv0002", 0, 0.95)])
    out = wider_breakdown(report, sidecar, reps=50, seed=1)
    assert out["overall"]["faces"] == 3 and out["overall"]["exposed"] == 2
    assert out["by_height"]["<16"]["exposed"] == 1
    assert out["by_height"]["64-128"]["exposed"] == 0
    assert out["by_height"][">=128"]["exposure"] == 1.0
    assert out["by_flag"]["invalid"]["invalid"]["exposed"] == 1
    assert out["valid_faces"]["faces"] == 2
    assert out["overall"]["placement_failures"] == 1
    assert out["overall"]["application_only_failures"] == 1
    assert out["overall"]["exposed_by_coverage"] == {
        "unmasked (coverage 0)": 1, "coverage <0.5": 0, "coverage 0.5-<min": 0,
        "covered, too few pixels changed": 1}
    assert (out["overall"]["images"]["faces"], out["overall"]["images"]["exposed"]) == (2, 2)
    assert (out["by_height"]["64-128"]["images"]["faces"],
            out["by_height"]["64-128"]["images"]["exposed"]) == (1, 0)
    assert out["latency"]["images_per_s_masking_only"] == 20.0
    # 8 px wide at 640/1024 scale is under InsightFace's 20 px box floor; 60 px is not
    floor = out["insightface_box_floor"]
    assert floor["below floor, all"]["faces"] == 1 and floor["below floor, all"]["exposed"] == 1
    assert floor["above floor, all"]["faces"] == 2
    assert floor["above floor, height 64-128"]["faces"] == 1
    with pytest.raises(ValueError, match="different faces"):
        wider_breakdown(_report(4, []), sidecar, reps=10, seed=1)


def test_sweep_breakdown_and_safe_height():
    images = {}
    for h in (16, 32, 64):
        for f in range(4):
            images[f"clean_h{h:03d}_f{f:02d}"] = {"variant": "clean", "height": h}
    sidecar = {"variants": ["clean"], "heights": [16, 32, 64], "images": images}
    misses = [(f"clean_h016_f{f:02d}", 0, 0.0) for f in range(4)] + [("clean_h032_f00", 0, 0.0)]
    out = sweep_breakdown(_report(12, misses), sidecar)["by_variant"]["clean"]
    assert out["by_height"]["16"]["exposure"] == 1.0
    assert out["by_height"]["32"]["exposure"] == 0.25
    assert out["min_height_all_above_exposure_le_5pct"] == 64


@pytest.mark.parametrize("variant", ["clean", "jpeg30", "low_light", "rot30", "yaw45"])
def test_sweep_render_places_one_face_of_the_requested_size(variant):
    source = np.random.default_rng(3).integers(0, 256, (400, 300, 3), dtype=np.uint8)
    frame, gt = render(source, (80.0, 100.0, 220.0, 300.0), 64, variant, -1, seed=5,
                       backdrop=background(1))
    assert frame.shape == (FRAME_H, FRAME_W, 3) and frame.dtype == np.uint8
    x1, y1, x2, y2 = gt
    assert 0 <= x1 < x2 <= FRAME_W and 0 <= y1 < y2 <= FRAME_H
    if variant in ("clean", "jpeg30", "low_light"):
        assert abs((y2 - y1) - 64) <= 1
    else:
        assert 50 <= y2 - y1 <= 80


def test_sweep_frames_do_not_depend_on_the_height_list(tmp_path):
    """A run over a subset of heights reproduces those frames of the full run."""
    source = np.random.default_rng(4).integers(0, 256, (300, 240, 3), dtype=np.uint8)
    faces = [("a.png", source, (60.0, 70.0, 180.0, 230.0))]
    frames = {}
    for name, heights in (("full", [16, 24, 32]), ("subset", [32])):
        out = tmp_path / name
        out.mkdir()
        sweep._init_worker(faces, heights, 11, str(out))
        frames[name] = sweep._render_one((sweep.VARIANTS.index("low_light"), heights.index(32), 0))
        frames[name + "_png"] = (out / "low_light_h032_f00.png").read_bytes()
    assert frames["full"] == frames["subset"]
    assert frames["full_png"] == frames["subset_png"]
