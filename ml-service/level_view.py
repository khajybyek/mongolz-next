"""
level_view
==========

A case's evidence clip rendered for one privacy level (P0–P3).

All stored video is masked by default and the encrypted original is the
single source (ADR 0010). A viewer's privacy level decides whose faces are
restored when they open a case's evidence:

  * faces attached to the incident carry a tier — 1 = designated person
    (driver, suspect), 2 = other involved person; every other face is a
    bystander (tier 3);
  * a viewer at level L sees the faces with tier ≤ L unmasked: P0 nobody,
    P1 the designated persons, P2 every involved person, P3 (court) everyone.

Level 0 is the fully masked evidence clip — the endpoint renders it with
``view_renderer.render_blurred_view``, exactly like ``/evidence-clip``. This
module renders levels 1–3:

  * levels 1/2 run the reveal job's per-frame selective masking
    (``RevealProcessor._mask_frame_selectively``): faces matching a target
    embedding of the incident's scope at cosine ≥ ``threshold`` stay visible,
    every other face is masked. No targets → every face masked.
  * level 3 keeps every face the masker finds visible.

Whatever the level, the existing privacy protections still mask: a face
centred in a never-reveal privacy zone stays masked, and a frame captured in
privacy mode (ADR 0012 spans ∪ the camera's private schedule / consent gate)
is masked entirely with the detector alone — no embedding is computed for it.

Every frame carries the reveal watermark (viewer + time). Synchronous and
CPU-bound: call it via ``asyncio.to_thread`` under the render semaphore.
"""

from __future__ import annotations

import logging
from typing import TYPE_CHECKING

import cv2
import numpy as np

from view_renderer import (
    abort_encoder,
    discard_partial,
    finish_encoder,
    start_encoder,
    verify_rendered_video,
)

if TYPE_CHECKING:
    from privacy_protection import ProtectedTimeline
    from reveal_job import RevealProcessor

log = logging.getLogger("mongolz-ml.level-view")

# The reveal job's default match threshold (``reveal_jobs.threshold``).
LEVEL_MATCH_THRESHOLD = 0.45
# Same bound as the masked evidence clip.
MAX_CLIP_SEC = 300.0

Box = tuple[int, int, int, int]


def render_level_view(
    processor: RevealProcessor,
    input_mp4: str,
    output_mp4: str,
    start_sec: float,
    end_sec: float,
    protection: ProtectedTimeline | None,
    *,
    level: int,
    targets: list[np.ndarray],
    privacy_zones: list[dict],
    viewer: str,
    watermark_at: str,
    threshold: float = LEVEL_MATCH_THRESHOLD,
) -> int:
    """Render ``[start_sec, end_sec)`` of ``input_mp4`` for ``level`` 1–3.

    ``processor`` supplies the reveal job's frame primitives and owns the
    stateful masker: pass a fresh ``RevealProcessor`` per render. ``targets``
    are the scope's embeddings (levels 1/2; ignored at level 3).

    Returns the number of frames written. Raises ``RuntimeError`` on input,
    encoder or verification failure, leaving no output file behind.
    """
    try:
        return _render(
            processor, input_mp4, output_mp4, start_sec, end_sec, protection,
            level=level, targets=targets, privacy_zones=privacy_zones,
            viewer=viewer, watermark_at=watermark_at, threshold=threshold,
        )
    except BaseException:
        discard_partial(output_mp4)
        raise


def _render(
    processor: RevealProcessor,
    input_mp4: str,
    output_mp4: str,
    start_sec: float,
    end_sec: float,
    protection: ProtectedTimeline | None,
    *,
    level: int,
    targets: list[np.ndarray],
    privacy_zones: list[dict],
    viewer: str,
    watermark_at: str,
    threshold: float,
) -> int:
    if level not in (1, 2, 3):
        raise ValueError(f"level view renders levels 1-3, not {level!r}")
    if start_sec < 0 or end_sec <= start_sec or end_sec - start_sec > MAX_CLIP_SEC:
        raise RuntimeError("clip range is invalid")

    cap = cv2.VideoCapture(input_mp4)
    if not cap.isOpened():
        raise RuntimeError("input MP4 open failed")
    w = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH))
    h = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
    fps = cap.get(cv2.CAP_PROP_FPS) or 15.0
    if w <= 0 or h <= 0:
        cap.release()
        raise RuntimeError(f"input MP4 has invalid dimensions: {w}x{h}")
    # Same frames as the level-0 evidence clip (view_renderer): seek to the
    # start, take round(duration × fps) frames, time = start + n / fps on the
    # recording's own timeline.
    cap.set(cv2.CAP_PROP_POS_MSEC, start_sec * 1000.0)
    max_frames = max(1, int(round((end_sec - start_sec) * fps)))

    encoder = start_encoder(output_mp4, w, h, fps)
    processor._begin_selective_render()
    zones = list(privacy_zones or [])
    frame_size = (w, h)
    scope = list(targets or []) if level < 3 else []

    def match(frame: np.ndarray) -> list[Box]:
        if not scope:
            return []  # nobody in scope: no detection, no embedding
        return processor._find_target_boxes(frame, scope, threshold)

    frame_count = 0
    protected_count = 0
    try:
        try:
            while frame_count < max_frames:
                ok, frame = cap.read()
                if not ok or frame is None:
                    break
                frame_time_sec = start_sec + frame_count / fps
                if level == 3:
                    output, protected = _mask_frame_keep_all(
                        processor, frame, frame_time_sec,
                        privacy_zones=zones, protection=protection, frame_size=frame_size,
                    )
                else:
                    output, protected = processor._mask_frame_selectively(
                        frame, frame_count, frame_time_sec,
                        match=match, privacy_zones=zones,
                        protection=protection, frame_size=frame_size,
                    )
                protected_count += protected
                output = processor._draw_watermark(output, viewer, watermark_at)
                try:
                    if encoder.stdin is None:
                        raise RuntimeError("level view encoder input unavailable")
                    encoder.stdin.write(output.tobytes())
                except (BrokenPipeError, OSError) as exc:
                    raise RuntimeError("level view encoder input failed") from exc
                frame_count += 1

            if frame_count == 0:
                raise RuntimeError("level view input contains no readable frames")
        except BaseException:
            # Reap ffmpeg without masking the failure that got us here.
            abort_encoder(encoder)
            raise
    finally:
        cap.release()

    finish_encoder(encoder, label="level view")
    verify_rendered_video(output_mp4, frame_count, label="level view")
    log.info(
        "level view rendered: P%d, %d frame(s), %d target(s), %d in privacy mode",
        level, frame_count, len(scope), protected_count,
    )
    return frame_count


def _mask_frame_keep_all(
    processor: RevealProcessor,
    frame: np.ndarray,
    frame_time_sec: float,
    *,
    privacy_zones: list[dict],
    protection: ProtectedTimeline | None,
    frame_size: tuple[int, int],
) -> tuple[np.ndarray, bool]:
    """Level 3: every face visible except the ones privacy protection masks.

    The masker still runs on every frame, so its persistence cache is warm
    when a protected stretch begins. A protected frame is masked entirely
    with the detector alone (no embedding); otherwise only faces centred in a
    never-reveal zone are masked — the same centre test the reveal applies
    to its matches.
    """
    protected = protection is not None and protection.covers(frame_time_sec)
    if protected:
        return processor._selective_blur(frame, [], identify=False), True
    frame_w, frame_h = frame_size

    def outside_zones(box: Box) -> bool:
        return not any(
            processor._box_center_in_zone(box, frame_w, frame_h, zone) for zone in privacy_zones
        )

    return processor._selective_blur(frame, [], keep_if=outside_zones), False
