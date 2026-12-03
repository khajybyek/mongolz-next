/**
 * Privacy-officer actions: case members, face tiers (app/(app)/cases) and
 * privacy levels (app/(app)/users). Each one needs the officer flag AND a
 * fresh TOTP step-up, and reaches the database only through a service-role
 * RPC that is told who the actor is.
 */
import { buildReauthCookieValue } from "@/lib/auth/step-up";

const OFFICER = "11111111-2222-4333-8444-555555555555";
const TARGET = "22222222-2222-4333-8444-555555555555";
const INCIDENT = "33333333-2222-4333-8444-555555555555";
const FACE = "44444444-2222-4333-8444-555555555555";

const state = {
  role: "viewer" as "admin" | "viewer",
  profile: { privacy_level: 0, is_privacy_officer: true } as Record<string, unknown> | null,
  profileError: false,
  reauthCookie: undefined as string | undefined,
  rpcError: null as { code: string; message: string } | null,
};
const rpcCalls: Array<{ fn: string; args: Record<string, unknown> }> = [];
const inserts: Array<{ table: string; values: Record<string, unknown> }> = [];
const events: Array<{ action: string; detail?: string | null; actorId: string }> = [];
const revalidated: string[] = [];

jest.mock("next/cache", () => ({ revalidatePath: (p: string) => revalidated.push(p) }));
jest.mock("next/headers", () => ({
  headers: async () => new Headers({ "x-forwarded-for": "203.0.113.7" }),
  cookies: async () => ({
    get: (name: string) => (name === "mongolz-reauth" && state.reauthCookie ? { value: state.reauthCookie } : undefined),
  }),
}));
jest.mock("@/lib/notify", () => ({
  scheduleSecurityEvent: (e: { action: string; detail?: string | null; actorId: string }) => events.push(e),
}));
jest.mock("@/lib/supabase/auth", () => ({
  isAuthErr: (r: object) => "error" in r,
  requireOperator: jest.fn(async () => ({
    user: { id: OFFICER, email: "officer@example.test" },
    profile: { id: OFFICER, role: state.role, totp_enabled: true, is_super_admin: false },
  })),
  requireAdmin: jest.fn(async () => ({
    user: { id: OFFICER, email: "officer@example.test" },
    profile: { id: OFFICER, role: "admin", totp_enabled: true, is_super_admin: false },
  })),
}));
jest.mock("@/lib/supabase/server", () => {
  const client = () => ({
    rpc: async (fn: string, args: Record<string, unknown>) => {
      rpcCalls.push({ fn, args });
      return { data: fn === "remove_incident_member" ? true : null, error: state.rpcError };
    },
    from: (table: string) => {
      const q = {
        select: () => q,
        eq: () => q,
        maybeSingle: async () =>
          table === "profiles" && !state.profileError
            ? { data: state.profile, error: null }
            : { data: null, error: table === "profiles" ? { message: "offline" } : null },
        single: async () => ({ data: null, error: null }),
        insert: async (values: Record<string, unknown>) => {
          inserts.push({ table, values });
          return { data: null, error: null };
        },
      };
      return q;
    },
  });
  return { createServiceClient: client, createClient: async () => client() };
});

import {
  addCaseMemberAction,
  removeCaseMemberAction,
  setCaseFaceTierAction,
} from "@/app/(app)/cases/actions";
import { setPrivacyLevelAction } from "@/app/(app)/users/actions";
import { T } from "@/lib/i18n/translations";

const fd = (entries: Record<string, string>) => {
  const f = new FormData();
  for (const [k, v] of Object.entries(entries)) f.set(k, v);
  return f;
};
const soon = () => new Date(Date.now() + 15 * 60_000);
const totp = () => buildReauthCookieValue(OFFICER, soon(), "totp");

const removeMember = () => removeCaseMemberAction(fd({ incident_id: INCIDENT, user_id: TARGET }));

/** Actions that can widen who sees which faces: officer flag + TOTP step-up. */
const actions = {
  addMember: () => addCaseMemberAction(fd({ incident_id: INCIDENT, user_id: TARGET, expires_on: "" })),
  faceTier: () => setCaseFaceTierAction(fd({ incident_id: INCIDENT, face_id: FACE, tier: "1" })),
  privacyLevel: () => setPrivacyLevelAction(fd({ user_id: TARGET, privacy_level: "2" })),
};

beforeAll(() => {
  process.env.REAUTH_COOKIE_SECRET = "cases-actions-test-secret"; // pragma: allowlist secret
});
beforeEach(() => {
  state.role = "viewer";
  state.profile = { privacy_level: 0, is_privacy_officer: true };
  state.profileError = false;
  state.reauthCookie = undefined;
  state.rpcError = null;
  rpcCalls.length = 0;
  inserts.length = 0;
  events.length = 0;
  revalidated.length = 0;
});

describe.each(Object.entries(actions))("%s", (_name, run) => {
  it("refuses a user who is not a privacy officer — even an admin with a TOTP step-up", async () => {
    state.role = "admin";
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    state.reauthCookie = totp();
    expect(await run()).toEqual({ error: T.cases_err_not_officer.mn });
    expect(rpcCalls).toEqual([]);
    const denied = inserts.filter((i) => i.table === "audit_log" && i.values.action === "PRIVACY_OFFICER_DENIED");
    expect(denied).toHaveLength(1);
    expect(denied[0].values.user_id).toBe(OFFICER);
  });

  it("an officer without a fresh step-up gets REAUTH_REQUIRED and nothing is called", async () => {
    expect(await run()).toEqual({ error: "REAUTH_REQUIRED" });
    expect(rpcCalls).toEqual([]);
  });

  it("a password-minted step-up is not enough", async () => {
    state.reauthCookie = buildReauthCookieValue(OFFICER, soon(), "password");
    expect(await run()).toEqual({ error: "REAUTH_REQUIRED" });
    expect(rpcCalls).toEqual([]);
  });

  it("an unreadable officer flag is refused, not assumed", async () => {
    state.profileError = true;
    state.reauthCookie = totp();
    expect(await run()).toEqual({ error: T.cases_err_unavailable.mn });
    expect(rpcCalls).toEqual([]);
  });

  it("officer + TOTP step-up calls the RPC with p_actor = the caller", async () => {
    state.reauthCookie = totp();
    expect(await run()).toEqual({ ok: true });
    expect(rpcCalls).toHaveLength(1);
    expect(rpcCalls[0].args.p_actor).toBe(OFFICER);
  });

  it("the database's own officer check (42501) is reported as a refusal", async () => {
    state.reauthCookie = totp();
    state.rpcError = { code: "42501", message: "forbidden: not a privacy officer" };
    expect(await run()).toEqual({ error: T.cases_err_not_officer.mn });
  });
});

describe("case members", () => {
  beforeEach(() => {
    state.reauthCookie = totp();
  });

  it("adds a member without expiry", async () => {
    expect(await actions.addMember()).toEqual({ ok: true });
    expect(rpcCalls).toEqual([
      {
        fn: "set_incident_member",
        args: { p_incident: INCIDENT, p_user: TARGET, p_expires_at: null, p_actor: OFFICER },
      },
    ]);
    expect(revalidated).toEqual(expect.arrayContaining(["/cases", `/cases/${INCIDENT}`]));
    expect(events.map((e) => e.action)).toEqual(["CASE_MEMBER_SET"]);
  });

  it("an expiry date ends at the end of that day (KST)", async () => {
    const res = await addCaseMemberAction(fd({ incident_id: INCIDENT, user_id: TARGET, expires_on: "2999-12-31" }));
    expect(res).toEqual({ ok: true });
    expect(rpcCalls[0].args.p_expires_at).toBe("2999-12-31T14:59:59.999Z");
  });

  it("refuses a past or malformed expiry and bad ids before any RPC", async () => {
    expect(await addCaseMemberAction(fd({ incident_id: INCIDENT, user_id: TARGET, expires_on: "2020-01-01" })))
      .toEqual({ error: T.cases_err_expiry_past.mn });
    expect(await addCaseMemberAction(fd({ incident_id: INCIDENT, user_id: TARGET, expires_on: "2026-02-31" })))
      .toEqual({ error: T.cases_err_invalid.mn });
    expect(await addCaseMemberAction(fd({ incident_id: "not-a-uuid", user_id: TARGET })))
      .toEqual({ error: T.cases_err_invalid.mn });
    expect(rpcCalls).toEqual([]);
  });

  it("an officer cannot add themselves to a case", async () => {
    expect(await addCaseMemberAction(fd({ incident_id: INCIDENT, user_id: OFFICER })))
      .toEqual({ error: T.cases_err_member_self.mn });
    expect(rpcCalls).toEqual([]);
  });

  it("removes a member through the RPC", async () => {
    expect(await removeMember()).toEqual({ ok: true });
    expect(rpcCalls[0]).toEqual({
      fn: "remove_incident_member",
      args: { p_incident: INCIDENT, p_user: TARGET, p_actor: OFFICER },
    });
  });
});

describe("removing a member (narrowing: one click)", () => {
  it("an officer removes a member without a step-up", async () => {
    expect(state.reauthCookie).toBeUndefined();
    expect(await removeMember()).toEqual({ ok: true });
    expect(rpcCalls.map((c) => c.fn)).toEqual(["remove_incident_member"]);
  });

  it("still refuses a user who is not a privacy officer", async () => {
    state.role = "admin";
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    expect(await removeMember()).toEqual({ error: T.cases_err_not_officer.mn });
    expect(rpcCalls).toEqual([]);
  });

  it("an unreadable officer flag is refused, not assumed", async () => {
    state.profileError = true;
    expect(await removeMember()).toEqual({ error: T.cases_err_unavailable.mn });
    expect(rpcCalls).toEqual([]);
  });
});

describe("face tiers", () => {
  beforeEach(() => {
    state.reauthCookie = totp();
  });

  it("sets tier 1 or 2 and nothing else", async () => {
    expect(await actions.faceTier()).toEqual({ ok: true });
    expect(rpcCalls[0]).toEqual({
      fn: "set_incident_face_tier",
      args: { p_incident: INCIDENT, p_face: FACE, p_tier: 1, p_actor: OFFICER },
    });
    for (const tier of ["0", "3", "1.5", "x"]) {
      expect(await setCaseFaceTierAction(fd({ incident_id: INCIDENT, face_id: FACE, tier })))
        .toEqual({ error: T.cases_err_invalid.mn });
    }
    expect(rpcCalls).toHaveLength(1);
  });

  it("a face not attached to the case is reported as invalid", async () => {
    state.rpcError = { code: "P0002", message: "face not attached" };
    expect(await actions.faceTier()).toEqual({ error: T.cases_err_invalid.mn });
  });
});

describe("privacy levels (/users)", () => {
  beforeEach(() => {
    state.reauthCookie = totp();
  });

  it("sets another user's level through set_privacy_level", async () => {
    expect(await actions.privacyLevel()).toEqual({ ok: true });
    expect(rpcCalls).toEqual([
      { fn: "set_privacy_level", args: { p_user: TARGET, p_level: 2, p_actor: OFFICER } },
    ]);
    expect(events.map((e) => e.action)).toEqual(["USER_PRIVACY_LEVEL"]);
    expect(revalidated).toContain("/users");
  });

  it("refuses the officer's own row and levels outside 0..3", async () => {
    expect(await setPrivacyLevelAction(fd({ user_id: OFFICER, privacy_level: "3" })))
      .toEqual({ error: T.users_err_privacy_level_self.mn });
    for (const level of ["4", "-1", "1.5", ""]) {
      expect(await setPrivacyLevelAction(fd({ user_id: TARGET, privacy_level: level })))
        .toEqual({ error: T.users_err_privacy_level_range.mn });
    }
    expect(rpcCalls).toEqual([]);
  });
});
