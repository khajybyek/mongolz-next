/**
 * GET /api/cases/[id]/evidence/[evidenceId]/view — the privacy-level
 * evidence view. The level comes from the caller's profile + membership on
 * the server, never from the request; non-members are refused (and the
 * refusal is on the ledger); every viewing is on the ledger.
 */
import { NextRequest, NextResponse } from "next/server";

const INCIDENT = "11111111-2222-4333-8444-555555555555";
const OTHER_INCIDENT = "66666666-2222-4333-8444-555555555555";
const EVIDENCE = "22222222-2222-4333-8444-555555555555";
const RECORDING = "33333333-2222-4333-8444-555555555555";
const USER = "44444444-2222-4333-8444-555555555555";

type Member = { incident_id: string; user_id: string; expires_at: string | null };
const state = {
  auth: "ok" as "ok" | "unauthorized",
  role: "viewer" as string,
  profile: { privacy_level: 0, is_privacy_officer: false } as Record<string, unknown> | null,
  profileError: false,
  members: [] as Member[],
  evidence: [{ id: EVIDENCE, incident_id: INCIDENT, recording_id: RECORDING as string | null }],
};
const tables: string[] = [];
const recordAccess = jest.fn(async (_entry: { action: string; detail: string }) => {});
const mlLevelView = jest.fn();

jest.mock("@/lib/supabase/auth", () => ({
  requireUserApi: jest.fn(async () =>
    state.auth === "ok"
      ? { user: { id: USER, email: "member@example.test" }, profile: { id: USER, role: state.role } }
      : { error: NextResponse.json({ error: "unauthorized" }, { status: 401 }) },
  ),
  isAuthErr: (r: object) => "error" in r,
}));

jest.mock("@/lib/supabase/server", () => {
  function from(table: string) {
    tables.push(table);
    const filters: Record<string, unknown> = {};
    const result = async () => {
      if (table === "profiles") {
        return state.profileError
          ? { data: null, error: { message: "offline" } }
          : { data: state.profile, error: null };
      }
      if (table === "incident_members") {
        const hit = state.members.find(
          (m) => m.incident_id === filters.incident_id && m.user_id === filters.user_id,
        );
        return { data: hit ? { expires_at: hit.expires_at } : null, error: null };
      }
      if (table === "incident_recordings") {
        const hit = state.evidence.find((e) => e.id === filters.id && e.incident_id === filters.incident_id);
        return { data: hit ? { id: hit.id, recording_id: hit.recording_id } : null, error: null };
      }
      return { data: null, error: null };
    };
    const q = {
      select: () => q,
      eq: (col: string, value: unknown) => {
        filters[col] = value;
        return q;
      },
      maybeSingle: result,
      single: result,
    };
    return q;
  }
  return { createServiceClient: () => ({ from }), createClient: async () => ({ from }) };
});

jest.mock("@/lib/audit", () => ({
  ...jest.requireActual("@/lib/audit"),
  recordAccess: (entry: { action: string; detail: string }) => recordAccess(entry),
}));

jest.mock("@/lib/ml-client", () => ({
  ...jest.requireActual("@/lib/ml-client"),
  mlLevelView: (...args: unknown[]) => mlLevelView(...args),
}));

import { GET } from "@/app/api/cases/[id]/evidence/[evidenceId]/view/route";
import { MLError } from "@/lib/ml-client";

function call(opts: { incident?: string; evidence?: string; query?: string; headers?: Record<string, string> } = {}) {
  const incident = opts.incident ?? INCIDENT;
  const evidence = opts.evidence ?? EVIDENCE;
  return GET(
    new NextRequest(
      `https://app.test/api/cases/${incident}/evidence/${evidence}/view${opts.query ?? ""}`,
      { headers: opts.headers ?? {} },
    ),
    { params: Promise.resolve({ id: incident, evidenceId: evidence }) },
  );
}

const video = (status = 200, headers: Record<string, string> = {}) =>
  new Response(new Uint8Array([0, 0, 0, 1]), { status, headers: { "content-length": "4", ...headers } });

const audited = (action: string) => recordAccess.mock.calls.map(([e]) => e).filter((e) => e.action === action);
const mlLevel = () => (mlLevelView.mock.calls[0] as unknown[] | undefined)?.[1];

beforeEach(() => {
  jest.clearAllMocks();
  tables.length = 0;
  state.auth = "ok";
  state.role = "viewer";
  state.profile = { privacy_level: 0, is_privacy_officer: false };
  state.profileError = false;
  state.members = [];
  state.evidence = [{ id: EVIDENCE, incident_id: INCIDENT, recording_id: RECORDING }];
  mlLevelView.mockResolvedValue(video());
});

describe("who may view, and at which level", () => {
  it("a viewer who is not a member is refused, and the refusal is recorded", async () => {
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    const res = await call();
    expect(res.status).toBe(403);
    expect(mlLevelView).not.toHaveBeenCalled();
    expect(tables).not.toContain("incident_recordings");
    const [denied] = audited("LEVEL_VIEW_DENIED");
    expect(denied.detail).toContain(`incident=${INCIDENT}`);
    expect(audited("LEVEL_VIEW")).toHaveLength(0);
  });

  it("an admin who is not a member gets the P0 (fully masked) render", async () => {
    state.role = "admin";
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    const res = await call();
    expect(res.status).toBe(200);
    expect(mlLevelView).toHaveBeenCalledTimes(1);
    const [evidenceId, level, viewer] = mlLevelView.mock.calls[0] as [string, number, string];
    expect(evidenceId).toBe(EVIDENCE);
    expect(level).toBe(0);
    expect(viewer).toBe("member@example.test");
  });

  it("a member views at their profile level — a ?level=3 in the URL changes nothing", async () => {
    state.profile = { privacy_level: 2, is_privacy_officer: false };
    state.members = [{ incident_id: INCIDENT, user_id: USER, expires_at: null }];
    const res = await call({ query: "?level=3&viewer=someone@else" });
    expect(res.status).toBe(200);
    expect(mlLevel()).toBe(2);
    expect(mlLevelView.mock.calls[0]?.[2]).toBe("member@example.test");
  });

  it("an admin member views at their granted level", async () => {
    state.role = "admin";
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    state.members = [{ incident_id: INCIDENT, user_id: USER, expires_at: "2999-01-01T00:00:00Z" }];
    await call();
    expect(mlLevel()).toBe(3);
  });

  it("a membership of ANOTHER case grants nothing here", async () => {
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    state.members = [{ incident_id: OTHER_INCIDENT, user_id: USER, expires_at: null }];
    expect((await call()).status).toBe(403);
    expect(mlLevelView).not.toHaveBeenCalled();
  });

  it("an expired membership: a viewer is refused, an admin drops to P0", async () => {
    state.profile = { privacy_level: 3, is_privacy_officer: false };
    state.members = [{ incident_id: INCIDENT, user_id: USER, expires_at: "2020-01-01T00:00:00Z" }];
    expect((await call()).status).toBe(403);
    expect(mlLevelView).not.toHaveBeenCalled();

    state.role = "admin";
    expect((await call()).status).toBe(200);
    expect(mlLevel()).toBe(0);
  });

  it("the privacy officer flag alone opens no evidence", async () => {
    state.profile = { privacy_level: 3, is_privacy_officer: true };
    expect((await call()).status).toBe(403);
    expect(mlLevelView).not.toHaveBeenCalled();
  });

  it("the auditor role is refused before any data is read", async () => {
    state.role = "auditor";
    state.members = [{ incident_id: INCIDENT, user_id: USER, expires_at: null }];
    const res = await call();
    expect(res.status).toBe(403);
    expect(tables).toEqual([]);
    expect(mlLevelView).not.toHaveBeenCalled();
  });

  it("passes an authentication failure through untouched", async () => {
    state.auth = "unauthorized";
    expect((await call()).status).toBe(401);
    expect(tables).toEqual([]);
  });

  it("an unreadable profile is 503, never a guessed level", async () => {
    state.profileError = true;
    state.role = "admin";
    expect((await call()).status).toBe(503);
    expect(mlLevelView).not.toHaveBeenCalled();
  });
});

describe("evidence lookup", () => {
  it("rejects ids that are not UUIDs", async () => {
    expect((await call({ incident: "nope" })).status).toBe(400);
    expect((await call({ evidence: "../../etc" })).status).toBe(400);
    expect(tables).toEqual([]);
  });

  it("evidence that belongs to another incident is 404", async () => {
    state.role = "admin";
    state.evidence = [{ id: EVIDENCE, incident_id: OTHER_INCIDENT, recording_id: RECORDING }];
    const res = await call();
    expect(res.status).toBe(404);
    expect(mlLevelView).not.toHaveBeenCalled();
    expect(audited("LEVEL_VIEW")).toHaveLength(0);
  });

  it("evidence whose source recording is gone is 404 without a render", async () => {
    state.role = "admin";
    state.evidence = [{ id: EVIDENCE, incident_id: INCIDENT, recording_id: null }];
    expect((await call()).status).toBe(404);
    expect(mlLevelView).not.toHaveBeenCalled();
  });
});

describe("streaming and the ledger", () => {
  beforeEach(() => {
    state.profile = { privacy_level: 1, is_privacy_officer: false };
    state.members = [{ incident_id: INCIDENT, user_id: USER, expires_at: null }];
  });

  it("writes one LEVEL_VIEW row naming the incident, the evidence and the level", async () => {
    const res = await call();
    expect(res.status).toBe(200);
    const rows = audited("LEVEL_VIEW");
    expect(rows).toHaveLength(1);
    expect(rows[0].detail).toContain(`incident=${INCIDENT}`);
    expect(rows[0].detail).toContain(`evidence=${EVIDENCE}`);
    expect(rows[0].detail).toContain("level=P1");
    expect(recordAccess.mock.calls[0]?.[0]).toMatchObject({ userId: USER, userEmail: "member@example.test" });
  });

  it("forwards Range and answers 206 with no browser caching", async () => {
    mlLevelView.mockResolvedValue(
      video(206, { "content-range": "bytes 0-3/4096", "accept-ranges": "bytes" }),
    );
    const res = await call({ headers: { Range: "bytes=0-3" } });
    const opts = mlLevelView.mock.calls[0]?.[3] as { range?: string };
    expect(opts.range).toBe("bytes=0-3");
    expect(res.status).toBe(206);
    expect(res.headers.get("content-range")).toBe("bytes 0-3/4096");
    expect(res.headers.get("content-type")).toBe("video/mp4");
    expect(res.headers.get("cache-control")).toBe("private, no-store");
  });

  it("passes a 416 through without a ledger row", async () => {
    mlLevelView.mockResolvedValue(new Response(null, { status: 416, headers: { "content-range": "bytes */4096" } }));
    const res = await call({ headers: { Range: "bytes=99999-" } });
    expect(res.status).toBe(416);
    expect(res.headers.get("content-range")).toBe("bytes */4096");
    expect(audited("LEVEL_VIEW")).toHaveLength(0);
  });

  it("an ML failure is 502 (404 stays 404), without relaying ML text or writing a row", async () => {
    mlLevelView.mockRejectedValueOnce(new MLError("ML level-view: 500 traceback at /srv/secret.py", 500));
    const failed = await call();
    expect(failed.status).toBe(502);
    expect(JSON.stringify(await failed.json())).not.toContain("secret");

    mlLevelView.mockRejectedValueOnce(new MLError("ML level-view: 404", 404));
    expect((await call()).status).toBe(404);
    expect(audited("LEVEL_VIEW")).toHaveLength(0);
  });
});
