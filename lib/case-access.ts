/**
 * Server-side reads behind the privacy-level model (lib/privacy-levels.ts).
 *
 * Everything here uses the service client on purpose: the level and the
 * officer flag must come from the database row, never from anything the
 * browser sent, and the callers (the /cases pages, their actions and the
 * level-view route) have already authenticated the session with the auth
 * helpers. A read that fails answers `{ ok: false }` so the caller can say
 * "unavailable" instead of guessing — a guess here is either a wrongly
 * refused officer or, worse, a wrongly granted level.
 */
import { createServiceClient } from "@/lib/supabase/server";
import {
  clampPrivacyLevel,
  effectiveCaseLevel,
  type CaseMembership,
  type PrivacyLevel,
} from "@/lib/privacy-levels";

export interface PrivacyProfile {
  privacyLevel: PrivacyLevel;
  isPrivacyOfficer: boolean;
}

type Read<T> = ({ ok: true } & T) | { ok: false };

/** profiles.privacy_level + profiles.is_privacy_officer of one user. */
export async function readPrivacyProfile(userId: string): Promise<Read<PrivacyProfile>> {
  try {
    const { data, error } = await createServiceClient()
      .from("profiles")
      .select("privacy_level, is_privacy_officer")
      .eq("id", userId)
      .maybeSingle();
    if (error || !data) return { ok: false };
    return {
      ok: true,
      privacyLevel: clampPrivacyLevel(data.privacy_level),
      // Only a literal `true` makes someone an officer.
      isPrivacyOfficer: data.is_privacy_officer === true,
    };
  } catch {
    return { ok: false };
  }
}

/** The caller's incident_members row for one case (null = not a member). */
export async function readCaseMembership(
  incidentId: string,
  userId: string,
): Promise<Read<{ membership: CaseMembership | null }>> {
  try {
    const { data, error } = await createServiceClient()
      .from("incident_members")
      .select("expires_at")
      .eq("incident_id", incidentId)
      .eq("user_id", userId)
      .maybeSingle();
    if (error) return { ok: false };
    return { ok: true, membership: data ? { expiresAt: data.expires_at ?? null } : null };
  } catch {
    return { ok: false };
  }
}

export interface CaseAccess extends PrivacyProfile {
  /** Level this caller views the case's evidence at; null = no access. */
  level: PrivacyLevel | null;
  membership: CaseMembership | null;
}

/**
 * Everything one request needs to decide what the caller may do with a case.
 * `{ ok: false }` when either read failed.
 */
export async function resolveCaseAccess(
  incidentId: string,
  user: { id: string; role: string },
  now: Date = new Date(),
): Promise<Read<CaseAccess>> {
  const [profile, member] = await Promise.all([
    readPrivacyProfile(user.id),
    readCaseMembership(incidentId, user.id),
  ]);
  if (!profile.ok || !member.ok) return { ok: false };
  return {
    ok: true,
    privacyLevel: profile.privacyLevel,
    isPrivacyOfficer: profile.isPrivacyOfficer,
    membership: member.membership,
    level: effectiveCaseLevel({
      role: user.role,
      privacyLevel: profile.privacyLevel,
      membership: member.membership,
      now,
    }),
  };
}
