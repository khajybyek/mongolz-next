/**
 * audit_log.subject_id and hash version 2 (migration 20261207120000) — the
 * web side. The SQL side (encoding, verifier, claim, grants) is covered by
 * supabase/tests/audit_hash_v2.test.sql.
 *
 *   • auditRow() names `subject_id` (and `ip`) only when a value is given.
 *     While the web runs ahead of the migration, PostgREST refuses any insert
 *     that names the missing column (PGRST204): only reveal ledger rows, which
 *     must carry a subject, may fail then — never a login, a step-up or any
 *     other audit write.
 *   • recordAccess() (read-access rows) never sends a subject.
 *   • No other source file writes `subject_id` itself.
 *   • The version 2 encoding documented in ADR 0004 / RUNBOOK §5b reproduces
 *     the known answers the SQL test checks against PostgreSQL, so an outside
 *     verifier can recompute a v2 row_hash from the documented rule.
 */
import { createHash } from "node:crypto";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative, sep } from "node:path";

const inserted: Array<Record<string, unknown>> = [];

jest.mock("@/lib/supabase/server", () => ({
  createServiceClient: () => ({
    from: (table: string) => ({
      insert: async (row: Record<string, unknown>) => {
        if (table === "audit_log") inserted.push(row);
        return { error: null };
      },
    }),
  }),
}));

import { auditRow, READ_ACTIONS, recordAccess, resetAccessThrottle, revealLedgerDetail } from "@/lib/audit";

const JOB = "33333333-3333-4333-8333-333333333333";
const USER = "11111111-1111-4111-8111-111111111111";
const ROOT = join(__dirname, "..");
const MIGRATION = join(ROOT, "supabase", "migrations", "20261207120000_audit_subject_and_hash_v2.sql");

beforeEach(() => {
  inserted.length = 0;
  resetAccessThrottle();
});

describe("auditRow — subject_id only when given (deploy-window rule)", () => {
  it("a row without a subject does not name the column at all", () => {
    for (const subjectId of [undefined, null, ""]) {
      const row = auditRow({ action: "LOGIN", detail: "ok", userId: USER, userEmail: "a@example.test", subjectId });
      expect(row).not.toHaveProperty("subject_id");
      expect(row).toEqual({ action: "LOGIN", detail: "ok", user_id: USER, user_email: "a@example.test" });
    }
  });

  it("a ledger row carries the job id as its subject", () => {
    const row = auditRow({
      action: "REVEAL_REQUEST",
      detail: revealLedgerDetail(JOB, "awaiting 4-eyes approval"),
      userId: USER,
      userEmail: "a@example.test",
      subjectId: JOB,
    });
    expect(row).toEqual({
      action: "REVEAL_REQUEST",
      detail: `job ${JOB} · awaiting 4-eyes approval`,
      user_id: USER,
      user_email: "a@example.test",
      subject_id: JOB,
    });
  });

  it("sends ip only when there is one, and never the hash columns (the trigger computes them)", () => {
    expect(auditRow({ action: "X", detail: "d", ip: null })).not.toHaveProperty("ip");
    expect(auditRow({ action: "X", detail: "d", ip: "" })).not.toHaveProperty("ip");
    expect(auditRow({ action: "X", detail: "d", ip: "203.0.113.9" })).toMatchObject({ ip: "203.0.113.9" });
    const row = auditRow({ action: "X", detail: "d", userId: USER, ip: "203.0.113.9", subjectId: JOB });
    for (const key of ["prev_hash", "row_hash", "hash_version", "id", "created_at"]) {
      expect(row).not.toHaveProperty(key);
    }
    // Absent user fields are sent as NULL, exactly as the writers did before.
    expect(auditRow({ action: "X", detail: "d" })).toEqual({ action: "X", detail: "d", user_id: null, user_email: null });
  });
});

describe("recordAccess — read rows never name a subject", () => {
  it("writes the same row as before 20261207120000, with no subject_id key", async () => {
    await recordAccess({
      action: READ_ACTIONS.RECORDING_VIEWED,
      detail: `recording=${JOB}`,
      userId: USER,
      userEmail: "op@example.test",
      request: new Headers({ "x-forwarded-for": "203.0.113.9, 10.0.0.1" }),
    });
    expect(inserted).toEqual([
      {
        action: "RECORDING_VIEWED",
        detail: `recording=${JOB}`,
        user_id: USER,
        user_email: "op@example.test",
        ip: "203.0.113.9",
      },
    ]);
    expect(inserted[0]).not.toHaveProperty("subject_id");
  });
});

/** Every .ts/.tsx/.js/.mjs file under `dir`, skipping build output and deps. */
function sources(dir: string): string[] {
  const out: string[] = [];
  for (const name of readdirSync(dir)) {
    if (name === "node_modules" || name === ".next" || name.startsWith(".")) continue;
    const path = join(dir, name);
    if (statSync(path).isDirectory()) out.push(...sources(path));
    else if (/\.(ts|tsx|js|mjs)$/.test(name)) out.push(path);
  }
  return out;
}

describe("no other writer names subject_id", () => {
  it("only lib/audit.ts#auditRow (and the generated types) put subject_id into a row", () => {
    const writers = ["app", "lib", "components", "scripts", join("supabase", "functions")]
      .flatMap((d) => sources(join(ROOT, d)))
      // `subject_id: x`, a shorthand `{ subject_id }` / `, subject_id,` and a
      // quoted key `"subject_id":` all put the column into a row.
      .filter((f) =>
        /\bsubject_id\s*:|[{,]\s*subject_id\s*[,}]|["'`]subject_id["'`]\s*:/.test(readFileSync(f, "utf8")),
      )
      .map((f) => relative(ROOT, f).split(sep).join("/"))
      .sort();
    // A new writer that always sends subject_id (even null) would fail every
    // insert while the web runs ahead of the migration — logins included.
    expect(writers).toEqual(["lib/audit.ts", "lib/database.generated.ts"]);
  });
});

/**
 * The documented version 2 rule: row_hash = lower-hex SHA-256 over the UTF-8
 * bytes of F("2") F(prev_hash) F(id) F(action) F(detail) F(user_id)
 * F(user_email) F(ip) F(created_at) F(subject_id), where F(NULL) = "-" and
 * F(s) = <octet length of s>:<s>. Values are PostgreSQL's text forms: ip as
 * text(inet) ("203.0.113.7/32"), created_at in UTC ("2026-12-07 01:02:03.456789+00").
 */
function rowHashV2(fields: Array<string | null>): string {
  const body = fields.map((f) => (f === null ? "-" : `${Buffer.byteLength(f, "utf8")}:${f}`)).join("");
  return createHash("sha256").update(body, "utf8").digest("hex");
}

describe("hash version 2 — the documented encoding", () => {
  it("reproduces the known answers that supabase/tests/audit_hash_v2.test.sql checks in PostgreSQL", () => {
    const sqlTest = readFileSync(join(ROOT, "supabase", "tests", "audit_hash_v2.test.sql"), "utf8");
    const allFields = rowHashV2([
      "2",
      "ab".repeat(32),
      "42",
      "REVEAL_REQUEST",
      `job ${JOB} · naïve | 漢字`,
      USER,
      "a|b@example.test",
      "203.0.113.7/32",
      "2026-12-07 01:02:03.456789+00",
      JOB,
    ]);
    const nullsAndEmpty = rowHashV2(["2", "0".repeat(64), "1", "LOGIN", null, null, "", null, "2026-12-07 01:02:03+00", null]);
    expect(allFields).toBe("d786d072d4af3adb00da9d07a555a93df6d57613c13d585103ac42863594727e");
    expect(nullsAndEmpty).toBe("cc091a65836cd14a5498f5b19d21728ffdf5b0562e6290bb117383d8a51d6b25");
    expect(sqlTest).toContain(allFields);
    expect(sqlTest).toContain(nullsAndEmpty);
  });

  it("separates what the version 1 concat_ws('|') formula could not", () => {
    const prev = "ab".repeat(32);
    const ts = "2026-12-07 01:02:03.456789+00";
    const v1 = (detail: string, user: string, email: string) =>
      createHash("sha256").update([prev, "NOTE", detail, user, email, ts].join("|"), "utf8").digest("hex");
    // detail 'p|<user>', no user, e-mail 'E'  ==  detail 'p', user <user>, e-mail '|E'
    expect(v1(`p|${USER}`, "", "E")).toBe(v1("p", USER, "|E"));
    expect(rowHashV2(["2", prev, "7", "NOTE", `p|${USER}`, null, "E", null, ts, null])).not.toBe(
      rowHashV2(["2", prev, "7", "NOTE", "p", USER, "|E", null, ts, null]),
    );
    // NULL and '' differ; so does the subject.
    expect(rowHashV2(["2", prev, "7", "NOTE", null, null, null, null, ts, null])).not.toBe(
      rowHashV2(["2", prev, "7", "NOTE", "", null, null, null, ts, null]),
    );
    expect(rowHashV2(["2", prev, "7", "NOTE", null, null, null, null, ts, null])).not.toBe(
      rowHashV2(["2", prev, "7", "NOTE", null, null, null, null, ts, JOB]),
    );
  });
});

describe("migration 20261207120000 — what the web relies on", () => {
  const sql = readFileSync(MIGRATION, "utf8");

  it("adds the columns the web writes and the trigger stamps", () => {
    expect(sql).toMatch(/alter table public\.audit_log add column subject_id uuid;/);
    expect(sql).toMatch(/add column hash_version smallint not null default 1;/);
    expect(sql).toContain("new.hash_version := 2;");
    expect(sql).toMatch(/create index audit_log_action_subject_idx\s+on public\.audit_log \(action, subject_id\)\s+where subject_id is not null;/);
  });

  it("takes every privilege on audit_log (MAINTAIN included) away from browser roles but authenticated's read", () => {
    expect(sql).toMatch(/revoke all on public\.audit_log from anon, authenticated;/);
    const grants = [...sql.matchAll(/^grant ([^;]+) on public\.audit_log to ([^;]+);/gm)].map((m) => `${m[1]} -> ${m[2]}`);
    expect(grants).toEqual(["select -> authenticated"]);
  });

  it("verifies version 2 rows only against the previous row by id (no recorded-link fallback)", () => {
    const v2 = sql.slice(sql.indexOf("elsif rec.hash_version = 2 then"), sql.indexOf("-- Unknown encoding: never accepted."));
    expect(v2).toContain("rec.prev_hash = coalesce(prev_row, genesis)");
    expect(v2).toContain("by_order = rec.row_hash");
    expect(v2).not.toMatch(/by_link|rec\.prev_hash,\s*rec\.id/);
  });
});
