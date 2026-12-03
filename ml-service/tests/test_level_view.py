"""Privacy-level evidence view — ``GET /evidence/{id}/level-view`` (P0–P3).

All video is masked by default; a viewer's privacy level decides whose faces
are restored on a case's evidence clip: tier-1/2 faces of the incident for
P1/P2 (``incident_scope_faces``), everyone for P3, nobody for P0. Privacy
mode frames (ADR 0012) and never-reveal zones mask at every level, and every
P1–P3 frame carries the reveal watermark.

Two layers are pinned here:
  * the endpoint — strict parameters, 404s, which scope is fetched and what
    reaches the renderer, fail-closed errors (renderers stubbed);
  * the renderer — real ``FaceMasker`` + cubist mosaic + watermark on a
    synthetic two-face clip, raw frames captured from a stand-in encoder, so
    "target visible, bystander masked" is checked pixel by pixel. The face
    detector is a stub: no test in this suite loads the InsightFace weights
    (CI has none), so a sample-photo render would only exercise Haar.
"""
from __future__ import annotations

import base64
import math
import os
import secrets
from types import SimpleNamespace
from unittest.mock import Mock

os.environ.setdefault("ML_ENCRYPTION_KEY", base64.urlsafe_b64encode(secrets.token_bytes(32)).decode())
os.environ.setdefault("ML_SERVICE_TOKEN", "test-token")

import cv2  # noqa: E402
import numpy as np  # noqa: E402
import pytest  # noqa: E402

import face_masker  # noqa: E402
import level_view  # noqa: E402
import privacy_protection  # noqa: E402
import privacy_schedule  # noqa: E402
import view_renderer  # noqa: E402
from privacy_protection import ProtectedTimeline  # noqa: E402
from privacy_schedule import CameraSchedule, PrivacyScheduleCache  # noqa: E402
from reveal_job import RevealProcessor  # noqa: E402
from tests.test_view_renderer import _ffmpeg_available  # noqa: E402

EVIDENCE = "5e1d2c3b-4a59-4687-9a1b-2c3d4e5f6a70"
INCIDENT = "6f2e3d4c-5b6a-4798-8b2c-3d4e5f6a7b81"
REC = "22222222-2222-2222-2222-222222222222"
CAM = "7a2b3c4d-5e6f-4a71-8b82-a3c4d5e6f701"
HEADERS = {"Authorization": "Bearer test-token"}

W, H, FPS = 320, 240, 15
# Two faces well below the watermark bar (top 28 px) and clear of its footer.
FACE_A = (40, 60, 120, 150)   # the incident's designated person
FACE_B = (190, 60, 270, 150)  # a bystander


def _unit(i: int) -> np.ndarray:
    v = np.zeros(512, np.float32)
    v[i] = 1.0
    return v


EMB_A, EMB_B = _unit(0), _unit(1)


def _pgvector_text(v: np.ndarray) -> str:
    return "[" + ",".join(f"{x:g}" for x in v) + "]"


def _make_clip(path: str, frames: int = 30) -> None:
    writer = cv2.VideoWriter(path, cv2.VideoWriter_fourcc(*"mp4v"), FPS, (W, H))
    assert writer.isOpened()
    rng = np.random.RandomState(11)
    for _ in range(frames):
        writer.write(rng.randint(0, 255, (H, W, 3), dtype=np.uint8))
    writer.release()


def _decode(path: str) -> list[np.ndarray]:
    cap = cv2.VideoCapture(path)
    frames = []
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        frames.append(frame)
    cap.release()
    return frames


def _region(frame: np.ndarray, box) -> np.ndarray:
    x1, y1, x2, y2 = box
    return frame[y1:y2, x1:x2]


class TwoFaceEngine:
    """Faces A and B on every frame; ``detect_boxes`` is the detector alone."""

    def __init__(self):
        self.calls: list[str] = []

    def detect_all(self, _jpeg):
        self.calls.append("detect_all")
        return [SimpleNamespace(bbox=FACE_A, confidence=0.99, embedding=EMB_A),
                SimpleNamespace(bbox=FACE_B, confidence=0.99, embedding=EMB_B)]

    def detect_boxes(self, _jpeg):
        self.calls.append("detect_boxes")
        return [SimpleNamespace(bbox=FACE_A, confidence=0.99),
                SimpleNamespace(bbox=FACE_B, confidence=0.99)]

    @staticmethod
    def cosine(a, b) -> float:
        return float(np.dot(a, b) / (np.linalg.norm(a) * np.linalg.norm(b) + 1e-8))


class CollectingEncoder:
    """ffmpeg stand-in: keeps every raw BGR frame, writes a placeholder file."""

    instances: list["CollectingEncoder"] = []

    def __init__(self, argv, **_kwargs):
        self.output = argv[-1]
        self.frames: list[bytes] = []
        self.stdin = self
        CollectingEncoder.instances.append(self)

    def write(self, data: bytes) -> int:
        self.frames.append(bytes(data))
        return len(data)

    def close(self) -> None:
        with open(self.output, "wb") as handle:
            handle.write(b"\0" * 2000)

    def wait(self, timeout=None) -> int:
        return 0

    def terminate(self) -> None:
        pass

    kill = terminate

    def decoded(self) -> list[np.ndarray]:
        return [np.frombuffer(b, np.uint8).reshape(H, W, 3) for b in self.frames]


@pytest.fixture
def encoders(monkeypatch):
    """Real masker + mosaic + watermark; the encoder collects raw frames.
    Haar is off so the stub engine's two boxes are the only faces."""
    CollectingEncoder.instances = []
    monkeypatch.setattr(view_renderer, "ffmpeg", lambda: "ffmpeg")
    monkeypatch.setattr(view_renderer.subprocess, "Popen", CollectingEncoder)
    monkeypatch.setattr(view_renderer, "verify_rendered_video", lambda *a, **k: None)
    monkeypatch.setattr(level_view, "verify_rendered_video", lambda *a, **k: None)
    monkeypatch.setattr(face_masker.FaceMasker, "_detect_haar", lambda self, frame: [])
    return CollectingEncoder.instances


# ── the renderer ──────────────────────────────────────────────────────────
@pytest.fixture
def clip(tmp_path):
    src = str(tmp_path / "in.mp4")
    _make_clip(src)
    return SimpleNamespace(src=src, out=str(tmp_path / "out.mp4"), source=_decode(src))


def _render(clip, engine, level, *, targets=(), zones=(), protection=None, end=1.0):
    return level_view.render_level_view(
        RevealProcessor(engine, SimpleNamespace(client=None)),
        clip.src, clip.out, 0.0, end, protection,
        level=level, targets=list(targets), privacy_zones=list(zones),
        viewer="court@example.test", watermark_at="2026-12-03 09:00 UTC",
    )


def _visible(out: np.ndarray, src: np.ndarray, box) -> bool:
    return np.array_equal(_region(out, box), _region(src, box))


def test_level_1_restores_the_target_and_masks_the_bystander(clip, encoders):
    assert _render(clip, TwoFaceEngine(), 1, targets=[EMB_A]) == 15
    (encoder,) = encoders
    out = encoder.decoded()
    assert len(out) == 15
    for i, frame in enumerate(out):
        assert _visible(frame, clip.source[i], FACE_A), i
        assert not _visible(frame, clip.source[i], FACE_B), i


def test_no_target_in_scope_masks_everyone_without_matching(clip, encoders):
    engine = TwoFaceEngine()
    _render(clip, engine, 2, targets=[])
    out = encoders[0].decoded()
    for i, frame in enumerate(out):
        assert not _visible(frame, clip.source[i], FACE_A), i
        assert not _visible(frame, clip.source[i], FACE_B), i
    # Only the masker's cadence (masker frames 1, 5, 10, 15) — no matching pass.
    assert engine.calls == ["detect_all"] * 4


def test_level_3_restores_every_face(clip, encoders):
    _render(clip, TwoFaceEngine(), 3)
    for i, frame in enumerate(encoders[0].decoded()):
        assert _visible(frame, clip.source[i], FACE_A), i
        assert _visible(frame, clip.source[i], FACE_B), i


def test_level_3_still_masks_a_never_reveal_zone(clip, encoders):
    # Normalised zone around B's centre (230, 105) of the 320x240 frame.
    zone = {"x": 0.55, "y": 0.2, "w": 0.4, "h": 0.5, "never_reveal": True}
    _render(clip, TwoFaceEngine(), 3, zones=[zone])
    for i, frame in enumerate(encoders[0].decoded()):
        assert _visible(frame, clip.source[i], FACE_A), i
        assert not _visible(frame, clip.source[i], FACE_B), i


def test_a_target_inside_a_never_reveal_zone_stays_masked(clip, encoders):
    zone = {"x": 0.0, "y": 0.0, "w": 0.45, "h": 1.0, "never_reveal": True}  # around A
    _render(clip, TwoFaceEngine(), 1, targets=[EMB_A], zones=[zone])
    for i, frame in enumerate(encoders[0].decoded()):
        assert not _visible(frame, clip.source[i], FACE_A), i


@pytest.mark.parametrize("level", [1, 3])
def test_privacy_mode_frames_mask_everyone_at_every_level(clip, encoders, level):
    # Frames 8.. (t >= 0.5 s) were captured in privacy mode.
    engine = TwoFaceEngine()
    _render(clip, engine, level, targets=[EMB_A], protection=ProtectedTimeline(intervals=((0.5, math.inf),)))
    out = encoders[0].decoded()
    for i, frame in enumerate(out):
        protected = i >= 8
        assert _visible(frame, clip.source[i], FACE_A) is (not protected), i
        if protected or level == 1:
            assert not _visible(frame, clip.source[i], FACE_B), i
        else:
            assert _visible(frame, clip.source[i], FACE_B), i
    # Masker frame 10 (t = 0.6 s) is the first InsightFace pass in privacy
    # mode: the detector alone from there on, never a recognition pass.
    first_blind = engine.calls.index("detect_boxes")
    assert "detect_all" not in engine.calls[first_blind:]


def test_every_frame_is_watermarked(clip, encoders):
    _render(clip, TwoFaceEngine(), 3)
    out = encoders[0].decoded()
    for i, frame in enumerate(out):
        assert not np.array_equal(frame[:28], clip.source[i][:28]), i  # the darkened bar


@pytest.mark.skipif(not _ffmpeg_available(), reason="ffmpeg binary not available")
def test_real_encode_is_verified_and_playable(clip, monkeypatch):
    monkeypatch.setattr(face_masker.FaceMasker, "_detect_haar", lambda self, frame: [])
    assert _render(clip, TwoFaceEngine(), 1, targets=[EMB_A]) == 15
    rendered = _decode(clip.out)
    assert len(rendered) == 15 and rendered[0].shape == (H, W, 3)


def test_clip_interval_bounds_the_render(clip, encoders):
    assert level_view.render_level_view(
        RevealProcessor(TwoFaceEngine(), SimpleNamespace(client=None)),
        clip.src, clip.out, 1.0, 1.6, None,
        level=3, targets=[], privacy_zones=[], viewer="v", watermark_at="t",
    ) == 9
    with pytest.raises(RuntimeError, match="clip range"):
        _render(clip, TwoFaceEngine(), 3, end=301.0)
    with pytest.raises(ValueError):
        _render(clip, TwoFaceEngine(), 0)


# ── the endpoint ──────────────────────────────────────────────────────────
class FakeQuery:
    def __init__(self, data=None, error: Exception | None = None):
        self.data = data
        self.error = error
        self.calls = 0

    def select(self, *_a, **_k):
        return self

    def eq(self, *_a, **_k):
        return self

    def order(self, *_a, **_k):
        return self

    def maybe_single(self):
        return self

    def execute(self):
        self.calls += 1
        if self.error:
            raise self.error
        return SimpleNamespace(data=self.data)


def _scope_rows():
    return [
        {"face_id": "f-1", "tier": 1, "embedding": _pgvector_text(EMB_A)},   # PostgREST text form
        {"face_id": "f-2", "tier": 2, "embedding": EMB_B.tolist()},          # already a list
        {"face_id": "f-3", "tier": 3, "embedding": _pgvector_text(_unit(2))},  # never in scope (defence)
        {"face_id": "f-4", "tier": 1, "embedding": "[1,2,3]"},               # unusable template
    ]


@pytest.fixture
def api(tmp_path, monkeypatch):
    import crypto_utils
    import main
    from fastapi.testclient import TestClient

    source = tmp_path / "source.mp4"
    _make_clip(str(source))
    monkeypatch.setattr(crypto_utils, "_MASTER_KEY", b"t" * 32)
    monkeypatch.setattr(crypto_utils, "_MASTER_KEY_PREV", None)
    encrypted = crypto_utils.encrypt_bytes(source.read_bytes(), recording_id=REC)

    tables = {
        "incident_recordings": FakeQuery({
            "id": EVIDENCE, "incident_id": INCIDENT, "recording_id": REC,
            "clip_start_sec": "0.000", "clip_end_sec": "1.000",  # numeric(10,3)
        }),
        "recordings": FakeQuery({
            "original_path": "x.enc", "has_original": True, "camera_id": CAM,
            "started_at": "2026-09-28T08:59:50+00:00", "duration_sec": 2.0,
            "storage_path": "x.enc", "capture_status": "ready",
        }),
        "privacy_zones": FakeQuery([]),
    }
    db = Mock()
    db.table.side_effect = lambda name: tables[name]
    scope = FakeQuery(_scope_rows())
    db.rpc.return_value = scope
    db.storage.from_.return_value.download.return_value = encrypted
    store = SimpleNamespace(client=db, list_privacy_spans=Mock(return_value=[]))

    monkeypatch.setattr(main, "storage", store)
    monkeypatch.setattr(main, "face_engine", TwoFaceEngine())
    monkeypatch.setattr(main, "ML_TOKEN", "test-token")
    monkeypatch.setattr(privacy_protection, "PRIVACY_SCHEDULE_PAD_SEC", 0.0)
    _install_schedule(monkeypatch, CameraSchedule("standard"))

    calls = SimpleNamespace(masked=[], level=[])

    def fake_masked(_input, output, engine, start=None, end=None, protection=None):
        calls.masked.append(SimpleNamespace(engine=engine, start=start, end=end, protection=protection))
        with open(output, "wb") as handle:
            handle.write(b"\0" * 2000)
        return 15

    def fake_level(processor, _input, output, start, end, protection, **kwargs):
        calls.level.append(SimpleNamespace(processor=processor, start=start, end=end,
                                           protection=protection, **kwargs))
        with open(output, "wb") as handle:
            handle.write(b"\0" * 2000)
        return 15

    monkeypatch.setattr(main, "render_blurred_view", fake_masked)
    monkeypatch.setattr(main, "render_level_view", fake_level)
    return SimpleNamespace(client=TestClient(main.app), main=main, db=db, tables=tables, scope=scope,
                           store=store, calls=calls, monkeypatch=monkeypatch, source=_decode(str(source)))


def _install_schedule(monkeypatch, schedule):
    loader = Mock(return_value=schedule)
    monkeypatch.setattr(privacy_schedule, "_cache",
                        PrivacyScheduleCache(SimpleNamespace(load_privacy_schedule=loader)))


def _get(api, query: str = "level=1&viewer=court%40example.test", evidence: str = EVIDENCE, headers=HEADERS):
    return api.client.get(f"/evidence/{evidence}/level-view?{query}", headers=headers)


def test_requires_the_service_token(api):
    assert _get(api, headers={}).status_code == 401


@pytest.mark.parametrize("query", [
    "level=-1&viewer=v", "level=4&viewer=v", "level=abc&viewer=v", "level=1.0&viewer=v",
    "level=&viewer=v", "level=%2B1&viewer=v", "viewer=v",
])
def test_level_must_be_0_to_3(api, query):
    response = _get(api, query)
    assert response.status_code == 400
    assert response.json() == {"detail": "invalid level"}
    api.db.table.assert_not_called()


@pytest.mark.parametrize("query", [
    "level=1", "level=0", "level=1&viewer=", "level=1&viewer=%20%20",
    "level=1&viewer=a%0Ab", f"level=1&viewer={'x' * 255}",
])
def test_viewer_is_required_and_bounded(api, query):
    response = _get(api, query)
    assert response.status_code == 400
    assert response.json() == {"detail": "invalid viewer"}
    api.db.table.assert_not_called()


def test_malformed_evidence_id_is_400(api):
    assert _get(api, evidence="not-a-uuid").status_code == 400


def test_unknown_evidence_is_404(api):
    api.tables["incident_recordings"].data = None
    response = _get(api)
    assert response.status_code == 404
    api.db.rpc.assert_not_called()
    api.db.storage.from_.assert_not_called()


def test_evidence_whose_recording_was_released_is_404(api):
    api.tables["incident_recordings"].data["recording_id"] = None
    assert _get(api).status_code == 404
    api.db.storage.from_.assert_not_called()


def test_level_0_is_the_fully_masked_evidence_clip(api):
    response = _get(api, f"level=0&viewer={'x' * 254}")
    assert response.status_code == 200
    assert response.headers["content-type"] == "video/mp4"
    assert response.headers["cache-control"] == "private, no-store"
    api.db.rpc.assert_not_called()                       # no scope at P0
    assert api.tables["privacy_zones"].calls == 0
    assert api.calls.level == []
    (call,) = api.calls.masked
    assert (call.start, call.end) == (0.0, 1.0)          # the row's clip interval
    assert isinstance(call.protection, ProtectedTimeline)


@pytest.mark.parametrize("level", [1, 2])
def test_levels_1_and_2_restore_their_scope(api, level):
    response = _get(api, f"level={level}&viewer=court%40example.test")
    assert response.status_code == 200
    api.db.rpc.assert_called_once_with("incident_scope_faces", {"p_incident": INCIDENT, "p_level": level})
    assert api.calls.masked == []
    (call,) = api.calls.level
    assert call.level == level
    assert (call.start, call.end) == (0.0, 1.0)
    # Text and list pgvector forms parse; tier > level and malformed rows never become targets.
    expected = [EMB_A] if level == 1 else [EMB_A, EMB_B]
    assert len(call.targets) == len(expected)
    for got, want in zip(call.targets, expected):
        np.testing.assert_array_equal(got, want)
    assert call.viewer == "court@example.test"
    assert call.privacy_zones == []
    assert isinstance(call.processor, RevealProcessor)


def test_empty_scope_still_renders_fully_masked(api):
    api.scope.data = []
    assert _get(api, "level=2&viewer=v").status_code == 200
    (call,) = api.calls.level
    assert call.targets == []


def test_level_3_keeps_everyone_without_a_scope_lookup(api):
    assert _get(api, "level=3&viewer=judge").status_code == 200
    api.db.rpc.assert_not_called()
    (call,) = api.calls.level
    assert call.level == 3 and call.targets == []


def test_zones_reach_the_renderer(api):
    zone = {"x": 0.1, "y": 0.1, "w": 0.2, "h": 0.2, "name": "door", "never_reveal": True}
    api.tables["privacy_zones"].data = [zone]
    assert _get(api, "level=3&viewer=judge").status_code == 200
    assert api.calls.level[0].privacy_zones == [zone]


def test_privacy_mode_reaches_every_level(api):
    _install_schedule(api.monkeypatch, CameraSchedule("private"))
    assert _get(api, "level=3&viewer=judge").status_code == 200
    assert _get(api, "level=0&viewer=judge").status_code == 200
    protections = [api.calls.level[0].protection, api.calls.masked[0].protection]
    assert all(p.covers(0.0) and p.covers(1.9) for p in protections)


def test_scope_outage_is_503_never_an_unmasked_or_empty_scope(api):
    api.scope.error = ConnectionError("database down")
    response = _get(api)
    assert response.status_code == 503
    assert response.json() == {"detail": "evidence scope unavailable"}
    api.db.storage.from_.assert_not_called()             # nothing decrypted
    assert api.calls.level == [] and api.calls.masked == []


def test_malformed_scope_response_is_503(api):
    api.scope.data = {"face_id": "f-1"}
    assert _get(api).status_code == 503


def test_zone_outage_is_503(api):
    api.tables["privacy_zones"].error = ConnectionError("database down")
    response = _get(api, "level=3&viewer=judge")
    assert response.status_code == 503
    assert response.json() == {"detail": "privacy rules unavailable"}
    assert api.calls.level == []


def test_levels_above_0_need_the_face_engine(api):
    api.monkeypatch.setattr(api.main, "face_engine", None)
    assert _get(api, "level=1&viewer=v").status_code == 503
    api.db.table.assert_not_called()


def test_render_failure_body_is_generic(api):
    def broken(*_a, **_k):
        raise RuntimeError("ffmpeg said something revealing about /tmp/x")

    api.monkeypatch.setattr(api.main, "render_level_view", broken)
    response = _get(api)
    assert response.status_code == 500
    assert response.json() == {"detail": "evidence level view render failed"}


def test_clip_beyond_the_recording_is_rejected(api):
    api.tables["incident_recordings"].data["clip_end_sec"] = "5.000"  # recording is 2 s
    assert _get(api, "level=3&viewer=judge").status_code == 400


# ── endpoint × real renderers: the watermark is a level ≥ 1 property ──────
@pytest.mark.parametrize("level", [0, 1, 2, 3])
def test_watermark_only_above_level_0(api, encoders, level):
    api.monkeypatch.setattr(api.main, "render_blurred_view", view_renderer.render_blurred_view)
    api.monkeypatch.setattr(api.main, "render_level_view", level_view.render_level_view)
    response = _get(api, f"level={level}&viewer=judge%40court.test")
    assert response.status_code == 200
    (encoder,) = encoders
    out = encoder.decoded()
    assert len(out) == 15
    for i, frame in enumerate(out):
        bar_unchanged = np.array_equal(frame[:28], api.source[i][:28])
        assert bar_unchanged is (level == 0), i
        # Who is visible: P0/P1 → not the bystander; P0 → not the target either.
        assert _visible(frame, api.source[i], FACE_A) is (level >= 1), i
        assert _visible(frame, api.source[i], FACE_B) is (level >= 2), i
