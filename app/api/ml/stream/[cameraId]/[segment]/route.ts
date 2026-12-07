/**
 * Live HLS gateway (playlist + segments).
 *
 * Since commit 1ff609b (2026-09-20) the pipeline masks every live frame with
 * the shared FaceMasker before the HLS writer, so these segments hold masked
 * pixels. Masking is detection-based, though: a face the detector misses is
 * visible, so this path keeps the strictest authorization and a trace as
 * defence in depth. Both were missing before the 2026-09-08 audit (when the
 * live feed was still unmasked) — `camera_permissions` is empty in production
 * and `user_can_see_camera` then treated "no rows" as unrestricted, so any
 * authenticated non-admin could watch any enabled camera, silently.
 *
 * Rules enforced here:
 *   • The camera must exist and be enabled — a disabled camera whose capture
 *     session is still running (auto-resume) must not be watchable.
 *   • Admins pass (they can grant themselves anything anyway; the ledger is
 *     the control for them).
 *   • A non-admin needs an explicit `camera_permissions` row for that camera.
 *     "No rows anywhere" is *not* consent to watch faces live. Since migration
 *     20261207100000 the RLS helper applies the same default-deny rule, so the
 *     camera row itself is invisible without a grant; the explicit row check
 *     below stays as defence in depth.
 *   • A camera the caller cannot see answers 403 camera_not_authorized —
 *     the same for a camera that does not exist, so the reply is no
 *     existence oracle. Only refusals of a real camera reach the ledger.
 *   • Watching is recorded (STREAM_VIEWED) and so is being turned away
 *     (STREAM_DENIED), throttled so a polling player cannot flood the ledger.
 */

import { NextResponse, type NextRequest } from "next/server";
import { createClient, createServiceClient } from "@/lib/supabase/server";
import { requireUserApi, isAuthErr, type AuthCtx } from "@/lib/supabase/auth";
import { verifyStreamTicket } from "@/lib/stream-ticket";
import { recordAccess, READ_ACTIONS, ACCESS_THROTTLE_MS } from "@/lib/audit";
import type { StreamDenyCode } from "@/lib/live-access";

const ML_URL = process.env.NEXT_PUBLIC_ML_SERVICE_URL ?? "";
const ML_TOKEN = process.env.ML_SERVICE_TOKEN ?? "";
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function validSegment(segment: string): boolean {
  if (!/^[A-Za-z0-9._-]+$/.test(segment)) return false;
  return segment === "index.m3u8" || segment.endsWith(".ts");
}

/**
 * Refusal codes the player/tile can map to a reason instead of a black box.
 * Shared with lib/live-access.ts, which maps each one to a translated message
 * and computes the same grant verdict up front so tiles lock before asking.
 */
type DenyCode = StreamDenyCode;

export async function GET(
  request: NextRequest,
  ctx: { params: Promise<{ cameraId: string; segment: string }> }
) {
  const { cameraId: camIdParam } = await ctx.params;
  const auth = await requireUserApi();
  if (isAuthErr(auth)) return auth.error;

  const ticket = request.nextUrl.searchParams.get("ticket");
  if (ticket) {
    const check = verifyStreamTicket(ticket, camIdParam);
    if (!check.valid || check.userId !== auth.user.id) {
      return NextResponse.json({ error: "invalid or expired stream ticket" }, { status: 403 });
    }
  }

  const { cameraId, segment } = await ctx.params;
  // cameras.id is a uuid: anything else is a 404 before any lookup or ledger row.
  if (!ML_URL || !validSegment(segment) || !UUID_RE.test(cameraId)) {
    return NextResponse.json({ error: "not found" }, { status: 404 });
  }

  const supabase = await createClient();
  const { data: camera, error: cameraErr } = await supabase
    .from("cameras")
    .select("id, enabled")
    .eq("id", cameraId)
    .maybeSingle();

  if (cameraErr) return deny(cameraId, "permission_check_failed", auth, request);
  if (!camera) {
    // RLS hides every camera the caller may not see (default-deny since
    // migration 20261207100000). Admins see them all, so for them this
    // really is a missing camera.
    if (auth.profile.role === "admin") {
      return NextResponse.json({ error: "camera not found" }, { status: 404 });
    }
    // A non-admin gets the same refusal whether the camera exists or not;
    // the ledger row is written only for a real camera, so a walk over
    // random ids cannot flood it.
    return deny(cameraId, "camera_not_authorized", auth, request, {
      record: await cameraExists(cameraId),
    });
  }
  if (!camera.enabled) {
    // A disabled camera can still have a live capture session on the ML side
    // (supervisor auto-resume); the operator turned it off, so refuse.
    return deny(cameraId, "camera_disabled", auth, request);
  }

  // Per-camera authorization. user_can_see_camera runs as the calling user
  // (auth.uid()) and is the helper the RLS policies use: admins always pass;
  // anyone else only with a camera_permissions row naming them (default-deny
  // since migration 20261207100000). The camera read above already went
  // through it; this and the explicit row check below are defence in depth.
  // The optional ?ticket above is a further layer, and authorization must
  // never depend on it (hls.js can drop the query param).
  // Enforced on BOTH playlist and segment requests.
  const { data: canSee, error: permErr } = await supabase.rpc("user_can_see_camera", {
    p_camera_id: cameraId,
  });
  if (permErr) return deny(cameraId, "permission_check_failed", auth, request);
  // The helper answers true or false, never NULL; anything but true refuses.
  if (canSee !== true) return deny(cameraId, "camera_not_authorized", auth, request);

  // Live masking is best-effort (a missed face is visible), so live video
  // must never rest on an implicit rule: a non-admin needs a row naming them
  // on this camera, read here directly — even if the helper above were ever
  // loosened again. (RLS on camera_permissions exposes only the caller's own
  // rows, so this read is safe on the user-scoped client.)
  if (auth.profile.role !== "admin") {
    const { data: grant, error: grantErr } = await supabase
      .from("camera_permissions")
      .select("id")
      .eq("camera_id", cameraId)
      .eq("user_id", auth.user.id)
      .limit(1)
      .maybeSingle();
    if (grantErr) return deny(cameraId, "permission_check_failed", auth, request);
    if (!grant) return deny(cameraId, "camera_not_authorized", auth, request);
  }

  const headers: Record<string, string> = {};
  if (ML_TOKEN) headers.Authorization = `Bearer ${ML_TOKEN}`;

  const upstream = await fetch(
    `${ML_URL}/stream/${encodeURIComponent(cameraId)}/${encodeURIComponent(segment)}`,
    { headers, cache: "no-store" }
  );

  if (!upstream.ok || !upstream.body) {
    return NextResponse.json({ error: "stream not active" }, { status: upstream.status });
  }

  // Ledger: one row per operator per camera per window, for the playlist AND
  // the segments. Logging only the playlist left a trace-free path — segment
  // names are deterministic (index0.ts, index1.ts, … from ffmpeg's writer), so
  // anyone who knew them could watch the live feed without ever
  // requesting index.m3u8. Both request kinds share one detail string, so the
  // throttle collapses a whole viewing session into a single row and the
  // hash-chain lock is touched once per window rather than once per segment.
  await recordAccess({
    action: READ_ACTIONS.STREAM_VIEWED,
    detail: `camera=${cameraId} · live`,
    userId: auth.user.id,
    userEmail: auth.user.email,
    request,
    throttleMs: ACCESS_THROTTLE_MS,
    // Cross-instance guarantee: a viewer's poll loop can be spread over
    // several serverless instances, each with its own in-process map.
    probeDb: true,
  });

  return new NextResponse(upstream.body, {
    status: upstream.status,
    headers: {
      "Content-Type":
        segment === "index.m3u8" ? "application/vnd.apple.mpegurl" : "video/MP2T",
      "Cache-Control": "no-store",
    },
  });
}

/**
 * Refuse a live request and record the attempt under its own action, so the
 * ledger never shows a refusal as a viewing. Same throttle key shape as
 * STREAM_VIEWED: a retrying player writes one row, while a walk across many
 * cameras writes one row per camera — which is exactly the signal worth
 * seeing.
 */
async function deny(
  cameraId: string,
  code: DenyCode,
  auth: AuthCtx,
  request: NextRequest,
  { record = true }: { record?: boolean } = {},
): Promise<NextResponse> {
  if (record) {
    await recordAccess({
      action: READ_ACTIONS.STREAM_DENIED,
      detail: `camera=${cameraId} · reason=${code}`,
      userId: auth.user.id,
      userEmail: auth.user.email,
      request,
      throttleMs: ACCESS_THROTTLE_MS,
      probeDb: true,
    });
  }
  return NextResponse.json(
    { error: "forbidden: no access to this camera", code },
    { status: 403 },
  );
}

/**
 * Whether the camera row exists at all, read past RLS. Only decides whether a
 * non-admin's refusal is worth a ledger row — never sent to the caller. A
 * failed lookup counts as "exists": the ledger errs towards a row.
 */
async function cameraExists(cameraId: string): Promise<boolean> {
  try {
    const { data, error } = await createServiceClient()
      .from("cameras")
      .select("id")
      .eq("id", cameraId)
      .maybeSingle();
    return error ? true : data !== null;
  } catch {
    return true;
  }
}
