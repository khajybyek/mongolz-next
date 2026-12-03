/**
 * Privacy levels (P0–P3) for case evidence — pure helpers, no I/O.
 *
 * Every video is masked by default and the encrypted original is kept. When
 * someone views a case's (incident's) evidence, their privacy level decides
 * whose faces the ML renderer restores:
 *
 *   P0  general           — no faces
 *   P1  designated person — the case's tier-1 faces
 *   P2  involved persons  — the case's tier-1 and tier-2 faces
 *   P3  court             — every face in the clip
 *
 * The system role (admin / viewer / auditor, super admin) is a separate axis:
 * an admin who is not a member of the case still sees it, but at P0. A
 * privacy officer (profiles.is_privacy_officer) grants levels, adds members
 * and sets face tiers; nobody approves a viewing.
 *
 * The level is always computed on the server from the caller's own profile
 * and membership — never taken from the request.
 */

import type { TranslationKey } from "@/lib/i18n/translations";

export const PRIVACY_LEVELS = [0, 1, 2, 3] as const;
export type PrivacyLevel = (typeof PRIVACY_LEVELS)[number];

/** incident_faces.tier: 1 = designated person, 2 = involved person (default). */
export const FACE_TIERS = [1, 2] as const;
export type FaceTier = (typeof FACE_TIERS)[number];

export const MIN_PRIVACY_LEVEL: PrivacyLevel = 0;
export const MAX_PRIVACY_LEVEL: PrivacyLevel = 3;

export function isPrivacyLevel(value: unknown): value is PrivacyLevel {
  return typeof value === "number" && Number.isInteger(value) && value >= 0 && value <= 3;
}

export function isFaceTier(value: unknown): value is FaceTier {
  return value === 1 || value === 2;
}

/**
 * Clamp a stored level into 0..3. Anything that is not a finite number
 * (null, a string, NaN) becomes P0 — the level that restores nothing — so an
 * unreadable value can never widen what a viewer sees.
 */
export function clampPrivacyLevel(value: unknown): PrivacyLevel {
  if (typeof value !== "number" || !Number.isFinite(value)) return MIN_PRIVACY_LEVEL;
  const n = Math.trunc(value);
  if (n <= MIN_PRIVACY_LEVEL) return MIN_PRIVACY_LEVEL;
  if (n >= MAX_PRIVACY_LEVEL) return MAX_PRIVACY_LEVEL;
  return n as PrivacyLevel;
}

/** One incident_members row, as far as the level decision needs it. */
export interface CaseMembership {
  /** ISO timestamp; null = never expires. */
  expiresAt: string | null;
}

/**
 * A membership counts while it has no expiry or the expiry is still ahead.
 * An expiry that does not parse is treated as already passed (fail closed).
 */
export function isMembershipActive(
  membership: CaseMembership | null | undefined,
  now: Date = new Date(),
): boolean {
  if (!membership) return false;
  if (membership.expiresAt === null) return true;
  const at = Date.parse(membership.expiresAt);
  return Number.isFinite(at) && at > now.getTime();
}

export interface CaseLevelInput {
  /** System role from profiles.role. */
  role: string;
  /** profiles.privacy_level (anything; clamped). */
  privacyLevel: unknown;
  /** The caller's incident_members row for this case, if any. */
  membership: CaseMembership | null | undefined;
  now?: Date;
}

/**
 * The level the caller views this case's evidence at, or null = no access.
 *
 *   • active member (admin or viewer)  → their own privacy_level, clamped
 *   • not a member (or expired), admin → P0 (masked view only)
 *   • anyone else                      → null
 *
 * Only operator roles qualify: the auditor role is restricted to the audit
 * log, so even a membership row for an auditor grants nothing.
 */
export function effectiveCaseLevel(input: CaseLevelInput): PrivacyLevel | null {
  if (input.role !== "admin" && input.role !== "viewer") return null;
  if (isMembershipActive(input.membership, input.now)) {
    return clampPrivacyLevel(input.privacyLevel);
  }
  return input.role === "admin" ? MIN_PRIVACY_LEVEL : null;
}

/**
 * Whether a face with this case tier is restored at this level. `tier` null
 * = the face is not attached to the case; only P3 (court) restores those.
 */
export function canSeeTier(level: PrivacyLevel, tier: number | null | undefined): boolean {
  if (level >= 3) return true;
  if (tier !== 1 && tier !== 2) return false;
  if (level === 2) return true;
  if (level === 1) return tier === 1;
  return false;
}

/** Compact badge text: "P0" … "P3". */
export function formatPrivacyLevel(level: PrivacyLevel): string {
  return `P${level}`;
}

/** Translation keys for each level's name and one-line description. */
export const PRIVACY_LEVEL_LABEL_KEYS = {
  0: "privacy_level_0",
  1: "privacy_level_1",
  2: "privacy_level_2",
  3: "privacy_level_3",
} as const satisfies Record<PrivacyLevel, TranslationKey>;

export const PRIVACY_LEVEL_DESC_KEYS = {
  0: "privacy_level_0_desc",
  1: "privacy_level_1_desc",
  2: "privacy_level_2_desc",
  3: "privacy_level_3_desc",
} as const satisfies Record<PrivacyLevel, TranslationKey>;

export const FACE_TIER_LABEL_KEYS = {
  1: "case_face_tier_1",
  2: "case_face_tier_2",
} as const satisfies Record<FaceTier, TranslationKey>;

export function privacyLevelLabelKey(level: PrivacyLevel) {
  return PRIVACY_LEVEL_LABEL_KEYS[level];
}

export function privacyLevelDescKey(level: PrivacyLevel) {
  return PRIVACY_LEVEL_DESC_KEYS[level];
}

/**
 * `<input type="date">` value (YYYY-MM-DD) → the END of that day in Korea
 * Standard Time (the console's timezone), as an ISO string. null = no expiry
 * (empty input); undefined = not a real calendar date.
 */
export function membershipExpiryFromDate(value: string | null | undefined): string | null | undefined {
  if (value === null || value === undefined || value.trim() === "") return null;
  const m = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value.trim());
  if (!m) return undefined;
  const [, y, mo, d] = m;
  const year = Number(y);
  const month = Number(mo);
  const day = Number(d);
  // Reject 2026-02-31 and friends: Date would silently roll them over.
  const probe = new Date(Date.UTC(year, month - 1, day));
  if (probe.getUTCFullYear() !== year || probe.getUTCMonth() !== month - 1 || probe.getUTCDate() !== day) {
    return undefined;
  }
  // 23:59:59.999 KST = 14:59:59.999 UTC the same day.
  return new Date(Date.UTC(year, month - 1, day, 14, 59, 59, 999)).toISOString();
}
