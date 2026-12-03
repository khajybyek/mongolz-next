import {
  FACE_TIERS,
  PRIVACY_LEVELS,
  canSeeTier,
  clampPrivacyLevel,
  effectiveCaseLevel,
  formatPrivacyLevel,
  isFaceTier,
  isMembershipActive,
  isPrivacyLevel,
  membershipExpiryFromDate,
  privacyLevelDescKey,
  privacyLevelLabelKey,
} from "@/lib/privacy-levels";
import { T } from "@/lib/i18n/translations";

const NOW = new Date("2026-12-03T12:00:00Z");
const FUTURE = "2026-12-04T00:00:00Z";
const PAST = "2026-12-02T00:00:00Z";

describe("effectiveCaseLevel", () => {
  it("an active member views at their own privacy level, admin or viewer", () => {
    for (const role of ["admin", "viewer"]) {
      for (const level of PRIVACY_LEVELS) {
        expect(effectiveCaseLevel({ role, privacyLevel: level, membership: { expiresAt: null }, now: NOW })).toBe(level);
        expect(effectiveCaseLevel({ role, privacyLevel: level, membership: { expiresAt: FUTURE }, now: NOW })).toBe(level);
      }
    }
  });

  it("an admin who is not a member views at P0; a viewer gets no access", () => {
    expect(effectiveCaseLevel({ role: "admin", privacyLevel: 3, membership: null, now: NOW })).toBe(0);
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: 3, membership: null, now: NOW })).toBeNull();
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: 3, membership: undefined, now: NOW })).toBeNull();
  });

  it("an expired membership is no membership", () => {
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: 2, membership: { expiresAt: PAST }, now: NOW })).toBeNull();
    // The admin falls back to the non-member level, never their P3.
    expect(effectiveCaseLevel({ role: "admin", privacyLevel: 3, membership: { expiresAt: PAST }, now: NOW })).toBe(0);
    // Expiring exactly now is expired.
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: 2, membership: { expiresAt: NOW.toISOString() }, now: NOW })).toBeNull();
  });

  it("the auditor (and any unknown role) gets nothing, even with a membership row", () => {
    for (const role of ["auditor", "super_admin", "", "ADMIN"]) {
      expect(effectiveCaseLevel({ role, privacyLevel: 3, membership: { expiresAt: null }, now: NOW })).toBeNull();
    }
  });

  it("clamps a stored level into 0..3 and treats garbage as P0", () => {
    const member = { expiresAt: null };
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: 7, membership: member, now: NOW })).toBe(3);
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: -2, membership: member, now: NOW })).toBe(0);
    expect(effectiveCaseLevel({ role: "viewer", privacyLevel: 2.9, membership: member, now: NOW })).toBe(2);
    for (const junk of [null, undefined, "3", Number.NaN, Number.POSITIVE_INFINITY, {}]) {
      expect(effectiveCaseLevel({ role: "viewer", privacyLevel: junk, membership: member, now: NOW })).toBe(0);
    }
  });
});

describe("isMembershipActive", () => {
  it("no row, a passed or an unparseable expiry are inactive", () => {
    expect(isMembershipActive(null, NOW)).toBe(false);
    expect(isMembershipActive(undefined, NOW)).toBe(false);
    expect(isMembershipActive({ expiresAt: PAST }, NOW)).toBe(false);
    expect(isMembershipActive({ expiresAt: "not a date" }, NOW)).toBe(false);
    expect(isMembershipActive({ expiresAt: null }, NOW)).toBe(true);
    expect(isMembershipActive({ expiresAt: FUTURE }, NOW)).toBe(true);
  });
});

describe("canSeeTier", () => {
  it("P0 restores nothing", () => {
    expect(canSeeTier(0, 1)).toBe(false);
    expect(canSeeTier(0, 2)).toBe(false);
    expect(canSeeTier(0, null)).toBe(false);
  });
  it("P1 restores only the designated person", () => {
    expect(canSeeTier(1, 1)).toBe(true);
    expect(canSeeTier(1, 2)).toBe(false);
    expect(canSeeTier(1, null)).toBe(false);
  });
  it("P2 restores every attached face", () => {
    expect(canSeeTier(2, 1)).toBe(true);
    expect(canSeeTier(2, 2)).toBe(true);
    expect(canSeeTier(2, null)).toBe(false);
    expect(canSeeTier(2, 3)).toBe(false);
  });
  it("P3 (court) restores everyone, attached or not", () => {
    expect(canSeeTier(3, 1)).toBe(true);
    expect(canSeeTier(3, 2)).toBe(true);
    expect(canSeeTier(3, null)).toBe(true);
  });
});

describe("value guards and labels", () => {
  it("recognises levels and tiers", () => {
    expect(PRIVACY_LEVELS.every(isPrivacyLevel)).toBe(true);
    expect([4, -1, 1.5, "1", null].some(isPrivacyLevel)).toBe(false);
    expect(FACE_TIERS.every(isFaceTier)).toBe(true);
    expect([0, 3, "1", null].some(isFaceTier)).toBe(false);
    expect(clampPrivacyLevel(1)).toBe(1);
  });

  it("every level has a translated name and description", () => {
    for (const level of PRIVACY_LEVELS) {
      expect(formatPrivacyLevel(level)).toBe(`P${level}`);
      expect(T).toHaveProperty(privacyLevelLabelKey(level));
      expect(T).toHaveProperty(privacyLevelDescKey(level));
    }
  });
});

describe("membershipExpiryFromDate", () => {
  it("empty input = no expiry", () => {
    expect(membershipExpiryFromDate("")).toBeNull();
    expect(membershipExpiryFromDate(undefined)).toBeNull();
    expect(membershipExpiryFromDate(null)).toBeNull();
  });
  it("a date means the end of that day in Korea Standard Time", () => {
    expect(membershipExpiryFromDate("2026-12-31")).toBe("2026-12-31T14:59:59.999Z");
  });
  it("rejects anything that is not a real calendar date", () => {
    for (const bad of ["2026-02-31", "2026-13-01", "31-12-2026", "tomorrow", "2026-12-31T00:00"]) {
      expect(membershipExpiryFromDate(bad)).toBeUndefined();
    }
  });
});
