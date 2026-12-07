# 0004 — Hash-chained immutable audit log

* **Status:** Accepted — amended 2026-12-07 (hash version 2 and
  `subject_id`; see
  [Amendment](#amendment--2026-12-07-hash-version-2-and-subject_id);
  version 1 seal, see
  [Amendment 2](#amendment-2--2026-12-07-the-version-1-history-is-sealed))
* **Date:** 2026-02-22

## Context

Audit trails are useless if a privileged user can edit history. A
"trust me, bro" log makes incident response impossible. We need
*tamper-evident* records of every reveal, every admin action, every
auth event.

Constraints:

- Must live in Postgres (no external Splunk / Datadog logging budget).
- Verifiable by an auditor *without* trusting the application code.
- Storage overhead < 5 % per row.

## Decision

`public.audit_log` has columns:

| col | purpose |
|-----|---------|
| `id` | bigserial PK |
| `action` | enum-like text (`LOGIN`, `REVEAL_REQUEST`, …) |
| `detail` | free-form text |
| `user_id` / `user_email` | who |
| `ip` | inet — where |
| `created_at` | timestamptz — when |
| `subject_id` | uuid — the object the row is about, when its writer names one (since 20261207120000; the reveal job on the reveal ledger rows) |
| `prev_hash` | hex SHA-256 of the previous row's `row_hash` |
| `row_hash` | hex SHA-256 of the row, encoded as `hash_version` says |
| `hash_version` | `1` — `concat_ws('\|', prev_hash, action, detail, user_id, user_email, created_at)`, every row before 20261207120000; `2` — length-prefixed fields covering every column (Amendment below) |

A `BEFORE INSERT` trigger (`audit_log_hash_trigger`, SECURITY DEFINER)
takes a transaction-scoped advisory lock, re-draws an `id` that is not
above the current tail, pins `prev_hash` to the newest row's `row_hash`
and computes `row_hash` — since 20261207120000 always as version 2,
whatever the inserter sent. UPDATE and DELETE are refused by trigger.

`verify_audit_chain()` (SECURITY INVOKER, executable by the service role
only) walks the table and returns any row whose `row_hash` does not
reproduce under the row's own `hash_version` — a one-call forensic
check.

The version 1 formula covered neither `id` nor `ip`, although this ADR
originally said so, and a `|` inside a field could move a field
boundary without changing the hash; both are fixed for new rows by the
Amendment. History is never re-hashed: existing rows stay version 1.

The `/audit` page exports a CSV plus a button to call
`verify_audit_chain()` in real time.

## Consequences

### Positive

- Tampering = chain break = `verify_audit_chain()` flags the row.
- No external dependency, no off-site mirror needed for evidentiary
  integrity.
- Cheap: ~80 bytes overhead per row.

### Negative

- A determined attacker with database-owner rights could rewrite every
  row + re-hash every link. Mitigation (since 2026-12-05): the chain
  head (`id`, `row_hash`, `created_at`) is anchored daily outside the
  database — RFC 3161 timestamp + a comment on the GitHub issue "Audit
  chain anchors" (`.github/workflows/audit-anchor.yml`, RUNBOOK §5b).
  A rewrite at or before an anchored id no longer matches the anchor.
- INSERT order matters under concurrent writes; the trigger takes
  `pg_advisory_xact_lock` and re-draws a stale id (20260923100000), so
  every insert is serialised behind one lock.
- Version 1 rows (everything before 2026-12-07) keep their weaker
  encoding: `ip` and `id` are not covered, and a `|` in `detail` or
  `user_email` can re-attribute such a row to another user without
  changing its hash. Only version 2 rows are protected against that.

### Auditor workflow

```sql
SELECT * FROM verify_audit_chain();
-- expected: zero rows. Any row returned = chain broken at that id.
```

## Amendment — 2026-12-07: hash version 2 and `subject_id`

Migration `20261207120000_audit_subject_and_hash_v2.sql`.

**Problem.** Version 1 hashed `concat_ws('|', prev_hash, action,
detail, user_id, user_email, created_at)`. A `|` inside a field moves a
boundary without changing the bytes: detail `p|<U>`, no user, e-mail
`E` and detail `p`, user `<U>`, e-mail `|E` give the same payload,
hence the same `row_hash`. Whoever can rewrite rows could re-attribute
such a row to another user, and neither `verify_audit_chain()` nor the
external anchor would notice. `id` and `ip` were not hashed at all.
Separately, `claim_reveal_job()` found the reveal ledger rows by their
free-text detail (`starts_with(detail, 'job <id> ')`), so the wording of a
human-readable string was load-bearing.

**Decision.**

- New column `subject_id uuid` (no foreign key: a ledger row is written
  before its job row exists) with a partial index on
  `(action, subject_id) WHERE subject_id IS NOT NULL`. The web sets it to
  the reveal job id on `REVEAL_REQUEST`, `REVEAL_APPROVE`,
  `REVEAL_SUPER_ADMIN_SELF_APPROVED` and their `*_ABORTED` /
  `REVEAL_APPROVE_DEFERRED` follow-ups (`lib/audit.ts#auditRow`); the
  claim compares `subject_id = job.id` and no longer reads `detail`
  (ADR 0003).
- New column `hash_version smallint NOT NULL DEFAULT 1` (CHECK 1–2).
  Adding it rewrites nothing: every existing row reads 1. The trigger
  stamps 2 on every new row.
- **Version 2 encoding** (`private.audit_row_hash_v2`, the one
  definition used by the trigger and the verifier):

  ```
  row_hash = lower-hex SHA-256 over the UTF-8 bytes of
    F("2") F(prev_hash) F(id) F(action) F(detail) F(user_id)
    F(user_email) F(ip) F(created_at) F(subject_id)
  F(NULL) = "-"
  F(s)    = <octet length of s, decimal> ":" s        ("" → "0:")
  ```

  Values are PostgreSQL's text forms: `id` decimal, uuids lower-case,
  `ip` as `text(inet)` (`203.0.113.7/32`), `created_at` with
  `TimeZone = UTC` and `DateStyle = 'ISO, MDY'`
  (`2026-12-07 01:02:03.456789+00`), pinned inside the function.
  Every field is self-delimiting, so no value can move a boundary and
  NULL never equals the empty string; the leading version field keeps
  version 1 and 2 payloads disjoint, so relabelling a row's
  `hash_version` breaks it.
- **Why not canonical JSON (jsonb).** Both are unambiguous, but
  `jsonb::text` is a PostgreSQL output format (spacing, escaping) that no
  JSON library reproduces byte for byte, so an outside verifier would
  have to re-implement PostgreSQL's serializer. The length-prefixed rule
  is specified completely by the rule and text forms above and is a few
  lines in any language (`__tests__/audit-subject-hash-v2.test.ts` recomputes the
  SQL known answers in Node). Octet lengths, not characters, so a
  UTF-16 language cannot miscount.
- `verify_audit_chain()` checks each row by its own version (version 1
  exactly as before); a NULL `row_hash` or an unknown version is always
  reported (the previous condition let a NULL `row_hash` pass when its
  `prev_hash` named an existing row). Version 1 keeps its tolerance for
  rows interleaved by the pre-20260923100000 insert race (accepted when
  they chain to the `prev_hash` stored on them and that predecessor
  exists). Version 2 has none: the stored `prev_hash` must be the
  `row_hash` of the previous row by id. With the tolerance, the table
  owner could disable the trigger, splice a correctly hashed forged row
  into an id gap (or append one with a genesis link) and still verify,
  with the anchored head unchanged; under the strict rule the row after
  the splice is reported. The trigger's advisory lock and id re-draw make
  the strict rule free of false positives (6 concurrent writers × 150
  inserts: every row chained to its predecessor by id).
- Browser roles (`anon`, `authenticated`) lose every privilege on
  `audit_log` (PostgreSQL 17's MAINTAIN included) except authenticated's
  SELECT, so a browser token cannot write a
  ledger row with a chosen `subject_id` even if a later policy allowed
  it. Writers are the service role and postgres-owned SECURITY DEFINER
  functions that insert literal, non-`REVEAL_*` actions.

**Consequences.**

- New rows are protected against field-boundary forgery and cover `id`,
  `ip` and `subject_id`. Version 1 history is unchanged and keeps its
  weaker encoding (see Negative above).
- The daily anchor needs no change: it records `id` + `row_hash`, never
  recomputes a hash.
- A chain restored from a backup is re-inserted through the trigger and
  therefore re-hashed as version 2: it verifies, but its `row_hash`
  values no longer equal the production anchors (RUNBOOK §3.2).
- Deploy order: the web first, then the migration (header of
  `20261207120000`). Until the migration runs, only reveal ledger
  writes fail (closed, `AUDIT_UNAVAILABLE`); logins and every other
  audit write never send `subject_id`. Ledger rows written before the
  web change carry no `subject_id`, so their jobs can never be claimed;
  the migration fails every such `pending_approval` / `queued` job
  (`private.fail_reveal_jobs_without_subject_ledger()`; production: one
  stale `pending_approval` job) so none waits in `queued` for ever.
- Recomputing one row by hand: RUNBOOK §5b.

## Amendment 2 — 2026-12-07: the version 1 history is sealed

Migration `20261207140000_seal_audit_v1_history.sql`. A local tamper test
showed that the version 1 rule left the pre-amendment history outside the
anchor's reach: a forged row at a free id, a rewrite that keeps the
original at a free id, or a changed `ip` / `subject_id` on a version 1 row
verified clean, and `claim_reveal_job()` would have accepted an old version
1 ledger row re-pointed at a new job. The migration writes one
`AUDIT_V1_SEALED` row through the trigger (so it is a version 2 row and the
next anchor covers it) whose detail is a canonical JSON
`{"count","digest","max_id","migration","min_id"}`; the digest is SHA-256
over every column of every version 1 row, length-prefixed as in version 2
(`private.audit_v1_seal_detail()`). `verify_audit_chain()` keeps both
per-row rules and also reports a seal mismatch, version 1 rows above the
seal or with a `subject_id`, other rows inside the sealed id range, and a
second or missing seal; the trigger refuses a second seal; the claim counts
only `hash_version = 2` ledger rows. Not covered: rows since the newest
anchor (the seal included until the next one), a backdated `created_at`
from the service role, and a re-stamped TSA token. A restored chain has no
version 1 rows left, so the seal checks are idle there (RUNBOOK §2.3d).
