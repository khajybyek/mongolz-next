/**
 * Camera visibility for non-admins is default-deny
 * (supabase/migrations/20261207100000_camera_visibility_default_deny.sql):
 * a viewer sees a camera — in lists, camera_health(), playback and live —
 * only when a camera_permissions row names them. Admins see every camera;
 * auditors see none. Admins grant access on /cameras/<id>/permissions
 * (TOTP step-up).
 *
 * A viewer nobody has shared a camera with therefore reads every camera list
 * as empty. These helpers let a page say so — "no camera has been shared with
 * you, ask an administrator" — instead of a generic "no cameras" that reads
 * like a fault or like an invitation to add one.
 */
import type { SupabaseClient } from "@supabase/supabase-js";
import type { Database } from "@/lib/database.generated";
import type { TranslationKey } from "@/lib/i18n/translations";
import { readMfaOk, type RpcCapableClient } from "@/lib/metrics";

/** What every page says to a non-admin who can see no camera at all. */
export const NONE_SHARED_KEY: TranslationKey = "cam_none_shared";

/**
 * Whether to tell this caller that no camera has been shared with them: not
 * an admin, and a camera read that worked found none. `visibleCameras` is
 * `null` when the read failed or was not allowed for this session (no second
 * factor, for instance) — that is "unavailable", never "nothing shared".
 */
export function noCameraShared(
  role: string | null | undefined,
  visibleCameras: number | null | undefined,
): boolean {
  return role !== "admin" && visibleCameras === 0;
}

/** Cameras a PostgREST reply proves visible; `null` if it failed or carried no number. */
export function visibleCameraCount(reply: {
  data?: readonly unknown[] | null;
  count?: number | null;
  error?: unknown;
}): number | null {
  if (reply.error) return null;
  if (typeof reply.count === "number" && Number.isFinite(reply.count)) return reply.count;
  return Array.isArray(reply.data) ? reply.data.length : null;
}

/**
 * Server-side, for pages whose own list is narrower than "every camera I can
 * see" (enabled cameras only, camera_health rows) or that ignore read errors:
 * count every camera visible to the caller through RLS, enabled or not, and
 * check the session holds its second factor — a session without it reads
 * every camera as empty, which is not "nothing shared". Admins: false without
 * a query. Any failure: false, so the page keeps its ordinary empty state.
 */
export async function loadNoCameraShared(
  supabase: SupabaseClient<Database>,
  role: string | null | undefined,
): Promise<boolean> {
  if (role === "admin") return false;
  try {
    const [reply, mfaOk] = await Promise.all([
      supabase.from("cameras").select("id", { count: "exact", head: true }),
      readMfaOk(supabase as unknown as RpcCapableClient),
    ]);
    return mfaOk && noCameraShared(role, visibleCameraCount(reply));
  } catch {
    return false;
  }
}
