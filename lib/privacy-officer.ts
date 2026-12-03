/**
 * Gate for every privacy-officer action (case members, face tiers, privacy
 * levels). The privacy officer (개인정보 보호책임자, profiles.is_privacy_officer)
 * is a designation, not a system role: the flag decides, an admin without it
 * is refused and the role only has to be an operator one (admin | viewer).
 *
 * Order matters for the console: the officer flag is checked BEFORE the
 * step-up, so a non-officer is told "no" instead of being asked for a TOTP
 * code that could never help. Every action that can widen who sees which
 * faces needs a fresh TOTP step-up (a password step-up does not count) —
 * `REAUTH_REQUIRED` lets components/step-up-form.tsx prompt and retry the
 * same submission. Narrowing actions (removing a case member) pass
 * `{ stepUp: false }` and stay one click, like every other revoke here.
 *
 * The database re-checks the flag inside each service-role RPC (42501), so a
 * flag revoked between this check and the call still refuses.
 */
import { requireOperator, type AuthCtx } from "@/lib/supabase/auth";
import { createServiceClient } from "@/lib/supabase/server";
import { ensureFreshReauth } from "@/lib/auth/step-up";
import { readPrivacyProfile } from "@/lib/case-access";

export type OfficerGateError = "REAUTH_REQUIRED" | "not_officer" | "unavailable";
export type OfficerGate = { ok: true; ctx: AuthCtx } | { ok: false; error: OfficerGateError };

export const PRIVACY_OFFICER_DENIED = "PRIVACY_OFFICER_DENIED";

async function auditDenied(ctx: AuthCtx, attempted: string): Promise<void> {
  try {
    await createServiceClient().from("audit_log").insert({
      action: PRIVACY_OFFICER_DENIED,
      detail: `not a privacy officer — ${attempted}`.slice(0, 400),
      user_id: ctx.user.id,
      user_email: ctx.user.email,
    });
  } catch {
    // best effort: a refusal must stay a clean "no", never a server error
  }
}

/**
 * `attempted` names the action and its target for the refusal ledger row
 * (ids only, no personal data beyond what the row already carries).
 */
export async function requirePrivacyOfficerStepUp(
  attempted: string,
  { stepUp = true }: { stepUp?: boolean } = {},
): Promise<OfficerGate> {
  const ctx = await requireOperator();
  const profile = await readPrivacyProfile(ctx.user.id);
  if (!profile.ok) return { ok: false, error: "unavailable" };
  if (!profile.isPrivacyOfficer) {
    await auditDenied(ctx, attempted);
    return { ok: false, error: "not_officer" };
  }
  if (stepUp) {
    const reauth = await ensureFreshReauth(ctx.user.id);
    if (reauth) return { ok: false, error: "REAUTH_REQUIRED" };
  }
  return { ok: true, ctx };
}

/** Postgres / PostgREST error code of a privacy RPC → what the console says. */
export function privacyRpcError(error: { code?: string } | null | undefined): "not_officer" | "invalid" | "unavailable" {
  if (error?.code === "42501") return "not_officer";
  if (["22023", "22003", "23503", "23514", "P0002"].includes(error?.code ?? "")) return "invalid";
  return "unavailable";
}
