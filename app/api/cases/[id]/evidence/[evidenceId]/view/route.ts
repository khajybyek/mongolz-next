/**
 * Privacy-level evidence view (P0–P3).
 *
 * Streams one evidence clip of a case (an incident_recordings row) rendered
 * by the ML service for the CALLER'S privacy level: every face is masked by
 * default, and the level decides whose faces the renderer restores from the
 * encrypted original (lib/privacy-levels.ts). No approval is involved at
 * viewing time — membership of the case plus the level a privacy officer
 * granted are the whole decision.
 *
 * The level is computed here, from the caller's own profile and their
 * incident_members row, and is never read from the request: a `?level=3`
 * on this URL changes nothing.
 *
 *   • admin | viewer only; the auditor role is /audit-only (403)
 *   • active member            → profiles.privacy_level
 *   • admin, not a member      → P0 (fully masked)
 *   • anyone else              → 403 + LEVEL_VIEW_DENIED ledger row
 *
 * Media semantics mirror /api/recordings/[id]/view: Range is forwarded (Safari
 * will not play an MP4 whose `bytes=0-1` probe gets a plain 200), a 416 is
 * passed through, and the browser may not cache the derived view — a level or
 * membership can change while the page is open.
 */
import { NextResponse, type NextRequest } from "next/server";
import { requireUserApi, isAuthErr } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { recordAccess, READ_ACTIONS, ACCESS_THROTTLE_MS } from "@/lib/audit";
import { resolveCaseAccess } from "@/lib/case-access";
import { mlLevelView, MLError } from "@/lib/ml-client";
import { formatPrivacyLevel } from "@/lib/privacy-levels";
import { UUID_RE } from "@/lib/workflow-query";

const NO_STORE = "private, no-store";

function json(body: Record<string, unknown>, status: number) {
  return NextResponse.json(body, { status, headers: { "Cache-Control": NO_STORE } });
}

export async function GET(
  request: NextRequest,
  ctx: { params: Promise<{ id: string; evidenceId: string }> },
) {
  const { id, evidenceId } = await ctx.params;
  if (!UUID_RE.test(id) || !UUID_RE.test(evidenceId)) {
    return json({ error: "invalid id" }, 400);
  }

  const auth = await requireUserApi();
  if (isAuthErr(auth)) return auth.error;
  // Explicit, like the recordings view: the auditor role never gets footage.
  if (auth.profile.role === "auditor") {
    return json({ error: "forbidden" }, 403);
  }

  // Access first, so a non-member learns nothing about which evidence rows
  // exist in a case they cannot open.
  const access = await resolveCaseAccess(id, { id: auth.user.id, role: auth.profile.role });
  if (!access.ok) {
    return json({ error: "case access unavailable" }, 503);
  }
  if (access.level === null) {
    await recordAccess({
      action: READ_ACTIONS.LEVEL_VIEW_DENIED,
      detail: `incident=${id} evidence=${evidenceId} reason=not_a_member`,
      userId: auth.user.id,
      userEmail: auth.user.email,
      request,
      throttleMs: ACCESS_THROTTLE_MS,
    });
    return json({ error: "forbidden: not a member of this case" }, 403);
  }
  const level = access.level;

  let evidence: { id: string; recording_id: string | null } | null = null;
  try {
    const { data, error } = await createServiceClient()
      .from("incident_recordings")
      .select("id, recording_id")
      .eq("id", evidenceId)
      .eq("incident_id", id)
      .maybeSingle();
    if (error) return json({ error: "evidence unavailable" }, 503);
    evidence = data;
  } catch {
    return json({ error: "evidence unavailable" }, 503);
  }
  if (!evidence) {
    return json({ error: "evidence not found" }, 404);
  }
  // A released legal hold lets retention delete the source; the evidence row
  // stays for the record but there is nothing left to render.
  if (!evidence.recording_id) {
    return json({ error: "source recording no longer available" }, 404);
  }

  let upstream: Response;
  try {
    upstream = await mlLevelView(evidenceId, level, auth.user.email, {
      range: request.headers.get("range"),
      ifRange: request.headers.get("if-range"),
      signal: request.signal,
    });
  } catch (e) {
    // Never relay the ML body: it may describe the renderer's internals.
    if (e instanceof MLError && e.status === 404) {
      return json({ error: "evidence render unavailable" }, 404);
    }
    return json({ error: "evidence renderer unavailable" }, 502);
  }

  // The requested range lies outside the file — not a viewing, no ledger row.
  if (upstream.status === 416) {
    await upstream.body?.cancel().catch(() => {});
    const refused = new Headers({ "Cache-Control": NO_STORE, "Accept-Ranges": "bytes" });
    const contentRange = upstream.headers.get("content-range");
    if (contentRange) refused.set("Content-Range", contentRange);
    return new NextResponse(null, { status: 416, headers: refused });
  }
  if (!upstream.body) {
    return json({ error: "evidence renderer unavailable" }, 502);
  }

  // Written only once the renderer accepted the request: who watched which
  // evidence of which case, and at what level. Collapsed to one row per
  // viewer per clip per level per window (range requests repeat).
  await recordAccess({
    action: READ_ACTIONS.LEVEL_VIEW,
    detail: `incident=${id} evidence=${evidenceId} level=${formatPrivacyLevel(level)}`,
    userId: auth.user.id,
    userEmail: auth.user.email,
    request,
    throttleMs: ACCESS_THROTTLE_MS,
  });

  const headers = new Headers({
    "Content-Type": "video/mp4",
    "Cache-Control": NO_STORE,
    "Accept-Ranges": "bytes",
  });
  for (const name of ["Content-Length", "Content-Range", "Accept-Ranges"]) {
    const value = upstream.headers.get(name);
    if (value) headers.set(name, value);
  }
  return new NextResponse(upstream.body, {
    status: upstream.status === 206 ? 206 : 200,
    headers,
  });
}
