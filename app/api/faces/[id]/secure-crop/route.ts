/**
 * Unified face-crop endpoint (ADR 0009 — one encrypted source for crops).
 *
 * Every gallery fetches a face crop through here, so the storage layer can be
 * encrypt-only without any display site knowing the difference:
 *   • crop_sealed = true  → the crop lives only as `<image_path>.enc`
 *     (AES-256-GCM with the per-face hash-chain key K_index). Proxied to the
 *     ML service which decrypts it, authority-gated by the caller's
 *     reveal_level (ci < level → 403; ADR 0009 forward chain).
 *   • crop_sealed = false → legacy plaintext crop at `image_path` (these
 *     predate the chain and have no chain_index, so they cannot be sealed).
 *     Streamed directly from the faces bucket. Admin-gated only.
 *
 * Honest threat model: the ML service holds the master key and is the trusted
 * decryptor (it returns the plain crop to this server, which masks it); the level gate is authorization enforced here + at ML, not a
 * cryptographic wall against the service itself (see ADR 0009).
 *
 * Admin-only: face crops are admin-scoped (viewers never see face metadata;
 * the /wall kiosk only fetches crops for admins). reveal_level is read
 * server-side and is not client-forgeable.
 *
 * MASKED, ALWAYS (2026-12-06). Whatever the source, the crop is pixelated
 * server-side (lib/face-crop-mask.ts, 8 cells on the long side) before a byte
 * is sent: the raw decrypted / legacy pixels never reach the browser. The only
 * path to an unmasked face of another person is an approved reveal job's
 * output (/api/reveal/[jobId]/output). A crop that cannot be masked is not
 * served (503 CROP_MASK_FAILED) — there is no fallback to the original.
 *
 * This is also where an ALERT's picture comes from. `alerts.screenshot_path`
 * is an `alert-screenshots` path and the pipeline has nothing to put there
 * (it uploads only `<faces.image_path>.enc`), so the alert's evidence pointer
 * is `alerts.face_id` and every alert preview — /suspects/[id], and anything
 * added later — renders `<FaceThumb faceId={alert.face_id} />`, i.e. this
 * endpoint. Nothing should sign an alert screenshot URL directly.
 */

import { NextResponse, type NextRequest } from "next/server";
import { requireAdminApi, isAuthErr } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { readRevealAuthority } from "@/lib/reveal-authority";
import { recordAccess, READ_ACTIONS, ACCESS_THROTTLE_MS } from "@/lib/audit";
import { FACE_MASK_HEADER, FACE_MASK_NAME, FaceMaskError, pixelateFaceCrop } from "@/lib/face-crop-mask";

const ML_URL = process.env.NEXT_PUBLIC_ML_SERVICE_URL ?? "";
const ML_TOKEN = process.env.ML_SERVICE_TOKEN ?? "";

/** A face crop is a few KB; refuse to buffer anything absurd from upstream. */
const MAX_CROP_BYTES = 5 * 1024 * 1024;

const UUID_RE =
  /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;

export async function GET(
  request: NextRequest,
  ctx: { params: Promise<{ id: string }> },
) {
  const { id } = await ctx.params;
  if (!UUID_RE.test(id)) {
    return NextResponse.json({ error: "invalid face id" }, { status: 400 });
  }

  const auth = await requireAdminApi();
  if (isAuthErr(auth)) return auth.error;
  const authority = await readRevealAuthority(auth.user.id);
  if ("error" in authority) return authority.error;

  const svc = createServiceClient();
  const { data: face } = await svc
    .from("faces")
    .select("image_path, crop_sealed")
    .eq("id", id)
    .maybeSingle();

  if (!face || !face.image_path) {
    return NextResponse.json({ error: "face not found" }, { status: 404 });
  }

  // ── Legacy plaintext crop: stream directly from storage (admin-gated). ──
  if (!(face as { crop_sealed?: boolean }).crop_sealed) {
    // Legacy crops have no chain index proving a restricted caller's scope.
    if (authority.level !== 0) {
      return NextResponse.json({ error: "REVEAL_FORBIDDEN" }, { status: 403 });
    }
    const { data: blob, error } = await svc.storage
      .from("faces")
      .download(face.image_path as string);
    if (error || !blob) {
      return NextResponse.json({ error: "crop unavailable" }, { status: 404 });
    }
    if (blob.size > MAX_CROP_BYTES) {
      return NextResponse.json({ error: "crop unavailable" }, { status: 502 });
    }
    return maskedResponse(id, "legacy-plain", new Uint8Array(await blob.arrayBuffer()), authority.level, auth.user, request);
  }

  // ── Sealed crop: authority-gated decrypt via ML. ──
  if (!ML_URL) {
    return NextResponse.json({ error: "ML service unavailable" }, { status: 502 });
  }

  const headers: Record<string, string> = {};
  if (ML_TOKEN) headers.Authorization = `Bearer ${ML_TOKEN}`;

  let upstream: Response;
  try {
    upstream = await fetch(
      `${ML_URL}/face/${encodeURIComponent(id)}/secure-crop?level=${encodeURIComponent(String(authority.level))}`,
      { headers, cache: "no-store", signal: AbortSignal.timeout(10_000) },
    );
  } catch {
    return NextResponse.json({ error: "ML service unreachable" }, { status: 502 });
  }

  if (!upstream.ok || !upstream.body) {
    // 403 = below the caller's authority (forward-chain block) — the UI
    // renders a lock. 404 = not sealed / missing.
    return NextResponse.json(
      { error: `crop unavailable (${upstream.status})` },
      { status: upstream.status === 403 ? 403 : upstream.status === 404 ? 404 : 502 },
    );
  }

  let sealedBytes: Uint8Array;
  try {
    const declared = Number(upstream.headers.get("content-length") ?? "0");
    if (declared > MAX_CROP_BYTES) throw new Error("crop too large");
    sealedBytes = new Uint8Array(await upstream.arrayBuffer());
    if (sealedBytes.byteLength > MAX_CROP_BYTES) throw new Error("crop too large");
  } catch {
    return NextResponse.json({ error: "crop unavailable" }, { status: 502 });
  }
  return maskedResponse(id, "sealed", sealedBytes, authority.level, auth.user, request);
}

/**
 * Pixelate the crop, log the read, answer with the masked JPEG. The source
 * bytes (decrypted or legacy plain) stay in this function's memory; if the
 * mask fails nothing is sent and nothing is logged as a look.
 */
async function maskedResponse(
  faceId: string,
  kind: "sealed" | "legacy-plain",
  source: Uint8Array,
  level: number,
  user: { id: string; email: string },
  request: NextRequest,
): Promise<NextResponse> {
  let masked: Buffer;
  try {
    masked = await pixelateFaceCrop(source);
  } catch (e) {
    console.error(
      "[secure-crop] mask failed — crop withheld:",
      e instanceof FaceMaskError ? e.message : e instanceof Error ? e.message : "unknown",
    );
    return NextResponse.json({ error: "CROP_MASK_FAILED", code: "CROP_MASK_FAILED" }, { status: 503 });
  }

  await logCropRead(faceId, kind, level, user, request);

  return new NextResponse(new Uint8Array(masked), {
    status: 200,
    headers: {
      "Content-Type": "image/jpeg",
      "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
      [FACE_MASK_HEADER]: FACE_MASK_NAME,
    },
  });
}

/**
 * One ledger row per operator per face per throttle window. Written only once
 * the pixels are on their way back — a 403 from the authority gate or a 404
 * from storage is a refusal, not a look, and must not appear as one.
 *
 * Galleries render dozens of crops at once and `no-store` means a revisit
 * re-fetches every one of them, so an un-throttled row per request would bury
 * the ledger (and serialise on its hash-chain lock) without adding meaning.
 */
async function logCropRead(
  faceId: string,
  kind: "sealed" | "legacy-plain",
  level: number,
  user: { id: string; email: string },
  request: NextRequest,
): Promise<void> {
  await recordAccess({
    action: READ_ACTIONS.FACE_CROP_VIEWED,
    detail: `face=${faceId} · ${kind} · masked=${FACE_MASK_NAME} · level=${level}`,
    userId: user.id,
    userEmail: user.email,
    request,
    throttleMs: ACCESS_THROTTLE_MS,
  });
}
