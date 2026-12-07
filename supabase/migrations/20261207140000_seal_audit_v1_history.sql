-- ============================================================================
-- The version 1 audit history is sealed inside the version 2 chain, and the
-- reveal claim accepts only version 2 ledger rows                (2026-12-07)
-- ============================================================================
--
-- WHY
-- ---
-- 20261207120000 left every row written before it at hash_version 1 and kept
-- the version 1 verification rule for them: such a row is accepted when it
-- chains to the previous row by id OR to the prev_hash stored on it (the
-- 20260923100000 tolerance for the old insert race), and its hash covers
-- neither id, ip nor subject_id. A local tamper test of the external anchor
-- (RFC 3161, 20261205120000) measured what that leaves to a database
-- administrator, with verify_audit_chain() and every anchor staying clean:
--   (a) the version 1 part is not bounded by the anchor. A forged row at a
--       free id inside the version 1 id range (either stamp), a rewrite of a
--       version 1 row that keeps the original at a free id, a forged version 2
--       row below the first row with a genesis link, and a changed ip /
--       subject_id on a version 1 row all go unseen — the row after each of
--       them is version 1, and its recorded-link fallback accepts it;
--   (b) a row stamped version 1 appended above version 2 rows is accepted
--       (nothing says version 1 rows must lie below version 2 rows);
--   (c) claim_reveal_job() has no hash_version condition and subject_id is
--       not hashed on version 1 rows, so an OLD, already anchored version 1
--       REVEAL_REQUEST / REVEAL_APPROVE row could be re-pointed at a new job
--       and look old and anchored (by reading the code; not run end to end).
--
-- WHAT
-- ----
--   1. claim_reveal_job(): every ledger lookup also requires
--      hash_version = 2. A row carrying a subject_id was necessarily written
--      by the 20261207120000 trigger, which stamps 2 on every row it writes
--      (`new.hash_version := 2;`, whatever the inserter sent); the column did
--      not exist before it. So no job the web can create is affected — the
--      only version 1 rows with a subject_id are rows edited by hand.
--      Everything else is 20261207120000 verbatim.
--   2. private.audit_v1_seal_detail() — the ONE definition of the seal: a
--      canonical JSON text (keys sorted, no whitespace — what JSON.stringify
--      prints for an object built in that key order)
--        {"count":N,"digest":"<hex>","max_id":M,"migration":"20261207140000","min_id":m}
--      over every hash_version = 1 row, where digest is the lower-hex SHA-256
--      over the UTF-8 bytes of
--        F('audit-v1-seal')  and then, for each version 1 row in id order,
--        F(id) F(prev_hash) F(row_hash) F(action) F(detail) F(user_id)
--        F(user_email) F(ip) F(created_at) F(subject_id) F(hash_version)
--      with F(NULL) = '-', F(s) = <octet length of s>:<s> (the rule of
--      private.audit_row_hash_v2) and the same text forms (uuid lower case,
--      ip as text(inet), created_at in UTC with DateStyle ISO). Every column
--      of every version 1 row is covered, including the ones the version 1
--      row_hash leaves out (id, ip, subject_id) and the stored links.
--   3. private.seal_audit_v1_history() writes that detail as ONE ordinary
--      audit row, action AUDIT_V1_SEALED, through the normal trigger — so the
--      seal is a version 2 row in the chain (its hash covers the detail) and
--      the next daily anchor fixes it outside the database. Called once below,
--      only when version 1 rows exist (a database created from these
--      migrations has none: see FRESH DATABASES).
--   4. audit_log_hash_trigger() refuses an AUDIT_V1_SEALED row when one
--      already exists. Everything else is 20261207120000 verbatim.
--   5. verify_audit_chain() keeps the version 1 and version 2 per-row rules
--      exactly, and additionally reports (each row at most once):
--        (a) a version 1 row whose id is above the seal row's id;
--        (b) a version 1 row with a non-NULL subject_id;
--        (c) the seal row, when private.audit_v1_seal_detail() over the
--            current version 1 rows no longer equals its detail (a version 1
--            row added, removed, moved or edited in any column);
--        (d) every AUDIT_V1_SEALED row but the first by id, a seal row that
--            is not version 2, and — when version 1 rows exist but no seal
--            row does — the last version 1 row by id;
--        (e) a row that is not version 1 with an id below the top of the
--            version 1 range: the max_id the seal recorded (unsealed: the
--            highest version 1 id; no version 1 rows: no range). Since
--            20260923100000 the trigger never gives a new row an id at or
--            below the tail, so every version 2 row lies above every version
--            1 row; a version 2 row inside or below the version 1 range was
--            put there by hand (the forged genesis-link row, a forged row at
--            a free id, a moved copy). Bounding by the SEALED max_id keeps a
--            forged version 1 row appended later from flagging every row
--            written since the seal: (a) and (c) report that one.
--      Return shape, SECURITY INVOKER and grants unchanged, so
--      /api/audit/verify and /api/slo-status keep working (both only count or
--      list the rows). For a row reported only by (c) expected_hash is the
--      digest recomputed now and actual_hash the digest recorded in the seal;
--      otherwise the columns mean what they meant (the row's own hash).
--   6. The two functions of 2 and 3 are new; this migration therefore fails
--      if run a second time ("function ... already exists"), and the seal
--      function itself refuses a second seal.
--
-- WHY A TRIGGER GUARD AND NOT ONLY (d)
-- ------------------------------------
-- (d) alone would report a second seal, but the service role (the web, the
-- edge function, anyone holding its key) could then plant one with a normal
-- insert, and since audit_log is immutable that alarm could never be cleared:
-- /api/slo-status would stay red for good. The guard costs one indexed
-- lookup on a single action and runs under the trigger's advisory lock, so
-- two concurrent seals cannot both pass. It refuses only a SECOND seal:
-- scripts/restore-from-backup.ts re-inserts the backup's own seal row into an
-- empty table through this trigger, and must not fail. (d) still reports a
-- second seal written by an administrator with the trigger disabled.
--
-- WHAT IT CLOSES, WHAT IT DOES NOT
-- --------------------------------
-- Closed (version 1 history, once a seal-covering anchor exists): a forged
-- row at a free id inside or below the version 1 range, in either stamp (c or
-- e); a rewrite that keeps the original at a free id (c, e); any edit of a
-- version 1 column, ip and subject_id included (c); a version 1 row appended
-- anywhere above the seal (a, c); re-pointing an old ledger row at a job (b,
-- and the claim refuses it outright). Re-sealing to hide such an edit means
-- editing the seal row, which is version 2: the row after it breaks, or, if
-- every later row is re-hashed, the anchored row_hash differs (like any
-- rewrite before an anchor).
-- Not closed: the unanchored window (rows written since the newest anchor,
-- up to ~a day — including, until the first anchor after this migration, the
-- seal itself); a backdated created_at written through the service role (the
-- trigger keeps a caller-supplied created_at); a re-stamped RFC 3161 token
-- pasted into an old anchor comment (needs the genTime check). Also unchanged:
-- the '|' ambiguity of the version 1 encoding is now irrelevant for edits
-- (the digest covers each column separately) but the version 1 row_hash
-- values themselves stay as they are.
--
-- FRESH DATABASES AND RESTORES
-- ----------------------------
-- A database built from these migrations (local, CI, a restore target) has
-- no version 1 rows, so no seal is written, and rule (d) reports any version
-- 1 row that ever appears there. scripts/restore-from-backup.ts loads
-- audit_log only into an EMPTY table, through the trigger, which hashes
-- every row as version 2: the restored chain has no version 1 rows, and its
-- copy of the production seal row is a version 2 row like the others. With
-- no version 1 rows left, (c) and (e) have nothing to check, so the restored
-- chain verifies. No fresh seal is needed (or possible: there is no version 1
-- history left to seal). As before, a restored chain must be compared with
-- the backup's rows, not with the production anchors (RUNBOOK §3.2).
--
-- PRODUCTION IMPACT
-- -----------------
-- One new audit row (AUDIT_V1_SEALED, no user) written by the migration, and
-- slightly more work per verify_audit_chain() call (one pass over the version
-- 1 rows). The web, the ML worker and the edge functions are unchanged; no
-- deploy order. Before sealing, the migration aborts if the history already
-- shows what rules (b) or (e) report, or holds a seal row — so it never turns
-- /api/slo-status red by itself — and after sealing it checks that
-- verify_audit_chain() does not report the seal.
--
-- ROLLBACK (as postgres)
-- ----------------------
--   * Re-create public.verify_audit_chain(), public.claim_reveal_job() and
--     public.audit_log_hash_trigger() from 20261207120000 verbatim (same
--     grants), then
--       drop function private.seal_audit_v1_history();
--       drop function private.audit_v1_seal_detail();
--     The AUDIT_V1_SEALED row stays (audit_log is immutable); to the
--     20261207120000 verifier it is an ordinary version 2 row.
--   * Do NOT re-create the 20260923100000 (version 1) trigger while this
--     verifier is live: every row it writes is version 1 above the seal and
--     is reported by (a) and (c).
-- ============================================================================

-- ─── 1. Claim: version 2 ledger rows only ──────────────────────────────────
create or replace function public.claim_reveal_job(p_job_id uuid)
returns uuid language plpgsql security definer set search_path = public, pg_catalog as $$
declare token uuid := gen_random_uuid(); claimed uuid;
begin
  update public.reveal_jobs as job set status='processing', worker_lease_token=token,
    worker_lease_until=now()+interval '90 seconds', worker_attempts=worker_attempts+1,
    started_at=now(), completed_at=null, error_message=null, progress=5
  where job.id=p_job_id
    and (
      -- 4-eyes (ADR 0003): a different admin approved, both within scope.
      (
        job.approval_required and job.approved_by is not null
        and job.approved_by <> job.requested_by and job.approved_at is not null
        and exists (
          select 1 from public.profiles requester
          join public.profiles approver on approver.id = job.approved_by
          where requester.id = job.requested_by
            and requester.role = 'admin' and approver.role = 'admin'
            and requester.reveal_level between 0 and 99
            and approver.reveal_level between 0 and 99
            and requester.reveal_level <= job.reveal_level
            and approver.reveal_level <= job.reveal_level
        )
        -- ...and both hash-chained ledger rows must already exist, naming this
        -- job in subject_id (20261207120000; detail text is not consulted):
        -- the requester's REVEAL_REQUEST and the approver's REVEAL_APPROVE.
        -- The web writes them before the job row and before the move to
        -- queued. Served by audit_log_action_subject_idx. Version 2 rows only
        -- (20261207140000): subject_id is outside the version 1 hash, and
        -- every row the trigger has written since subject_id exists is
        -- version 2.
        and exists (
          select 1 from public.audit_log request_row
          where request_row.action = 'REVEAL_REQUEST'
            and request_row.subject_id = job.id
            and request_row.user_id = job.requested_by
            and request_row.hash_version = 2
        )
        and exists (
          select 1 from public.audit_log approval_row
          where approval_row.action = 'REVEAL_APPROVE'
            and approval_row.subject_id = job.id
            and approval_row.user_id = job.approved_by
            and approval_row.hash_version = 2
        )
      )
      or
      -- Super-admin self-approval (20260930120000): the requester must STILL
      -- be the super admin and the kill switch must STILL be on.
      (
        job.approval_required = false
        and job.approved_by = job.requested_by and job.approved_at is not null
        and private.super_admin_self_reveal_allowed(job.requested_by)
        and exists (
          select 1 from public.profiles requester
          where requester.id = job.requested_by
            and requester.role = 'admin'
            and requester.reveal_level between 0 and 99
            and requester.reveal_level <= job.reveal_level
        )
        -- ...and its hash-chained ledger row must already exist (the web
        -- writes it before the job row), naming this job in subject_id:
        -- never an unrecorded single-person reveal. Version 2 only, as above.
        and exists (
          select 1 from public.audit_log ledger
          where ledger.action = 'REVEAL_SUPER_ADMIN_SELF_APPROVED'
            and ledger.subject_id = job.id
            and ledger.user_id = job.requested_by
            and ledger.hash_version = 2
        )
      )
    )
    and job.request_scope is not null and job.reason is not null
    and length(btrim(job.reason)) between 10 and 1000
    and job.worker_attempts < 5
    and (job.status='queued' or (job.status='processing' and (job.worker_lease_until is null or job.worker_lease_until < now())))
  returning job.id into claimed;
  return case when claimed is not null then token else null end;
end;
$$;
revoke all on function public.claim_reveal_job(uuid) from public, anon, authenticated;
grant execute on function public.claim_reveal_job(uuid) to service_role;

comment on function public.claim_reveal_job(uuid) is
  'service_role only: atomically claims a runnable reveal job and returns its lease token. '
  '4-eyes jobs need a different admin''s approval AND the ledger rows REVEAL_REQUEST (requester) '
  '+ REVEAL_APPROVE (approver) with subject_id = the job (20261207120000); super-admin '
  'self-approved jobs need the kill switch, the super admin and their '
  'REVEAL_SUPER_ADMIN_SELF_APPROVED row with subject_id = the job (20260930120000, 20261207120000). '
  'Ledger rows count only at hash_version 2 (20261207140000).';

-- ─── 2. The seal: one definition for writer and verifier ───────────────────
create function private.audit_v1_seal_detail()
returns text
language sql
stable
set search_path = pg_catalog
set "TimeZone" = 'UTC'
set "DateStyle" = 'ISO, MDY'
as $$
  -- F(NULL) = '-', F(s) = octet_length(s) ':' s; 'audit-v1-seal' is 13 octets.
  with v1 as (
    select a.* from public.audit_log a where a.hash_version = 1
  ),
  encoded as (
    select coalesce(string_agg(
             case when field.value is null then '-'
                  else octet_length(field.value)::text || ':' || field.value
             end,
             '' order by v1.id, field.n), '') as body
      from v1
      cross join lateral unnest(array[
        v1.id::text,
        v1.prev_hash,
        v1.row_hash,
        v1.action,
        v1.detail,
        v1.user_id::text,
        v1.user_email,
        v1.ip::text,             -- text(inet): address/masklen
        v1.created_at::text,     -- UTC, ISO (pinned above)
        v1.subject_id::text,
        v1.hash_version::text
      ]) with ordinality as field(value, n)
  )
  select format(
           '{"count":%s,"digest":"%s","max_id":%s,"migration":"20261207140000","min_id":%s}',
           (select count(*) from v1),
           encode(extensions.digest(convert_to('13:audit-v1-seal' || encoded.body, 'UTF8'), 'sha256'), 'hex'),
           coalesce((select max(v1.id) from v1)::text, 'null'),
           coalesce((select min(v1.id) from v1)::text, 'null'))
    from encoded
$$;

revoke all on function private.audit_v1_seal_detail() from public, anon, authenticated;
-- verify_audit_chain() runs as its caller (service_role, or postgres), like
-- private.audit_row_hash_v2(). Reading it reveals nothing the service role
-- cannot already read from audit_log.
grant execute on function private.audit_v1_seal_detail() to service_role;

comment on function private.audit_v1_seal_detail() is
  'The AUDIT_V1_SEALED detail for the current hash_version = 1 rows (20261207140000): '
  '{"count":N,"digest":"<hex>","max_id":M,"migration":"20261207140000","min_id":m}, digest = '
  'sha256 over F(''audit-v1-seal'') then F(id) F(prev_hash) F(row_hash) F(action) F(detail) '
  'F(user_id) F(user_email) F(ip) F(created_at) F(subject_id) F(hash_version) of each row in id '
  'order (F as in private.audit_row_hash_v2). Used by private.seal_audit_v1_history() and '
  'verify_audit_chain().';

create function private.seal_audit_v1_history()
returns bigint
language plpgsql
volatile
set search_path = pg_catalog
as $$
declare
  seal bigint;
begin
  -- The trigger's lock: no row can join the chain between the digest and
  -- the seal row.
  perform pg_advisory_xact_lock(hashtext('public.audit_log.chain'));
  if exists (select 1 from public.audit_log a where a.action = 'AUDIT_V1_SEALED') then
    raise exception 'audit_log already holds an AUDIT_V1_SEALED row: the version 1 history is sealed once';
  end if;
  if not exists (select 1 from public.audit_log a where a.hash_version = 1) then
    raise exception 'audit_log holds no version 1 rows: nothing to seal';
  end if;
  insert into public.audit_log(action, detail)
    values ('AUDIT_V1_SEALED', private.audit_v1_seal_detail())
    returning id into seal;
  return seal;
end;
$$;

revoke all on function private.seal_audit_v1_history()
  from public, anon, authenticated, service_role;

comment on function private.seal_audit_v1_history() is
  'postgres only (20261207140000): writes the one AUDIT_V1_SEALED audit row (detail = '
  'private.audit_v1_seal_detail()) through the normal trigger and returns its id. Refuses when a '
  'seal exists or there are no version 1 rows. Called once by the migration.';

-- ─── 3. Trigger: one seal, ever ────────────────────────────────────────────
create or replace function public.audit_log_hash_trigger()
returns trigger
language plpgsql
security definer
set search_path = public, extensions, pg_catalog
set "TimeZone" = 'UTC'
as $$
declare
  last_id   bigint;
  last_hash text;
begin
  perform pg_advisory_xact_lock(hashtext('public.audit_log.chain'));

  -- One seal of the version 1 history, ever (20261207140000). Checked under
  -- the lock, so two concurrent seals cannot both pass. A restore into an
  -- empty table re-inserts the backup's seal row and is not refused.
  if new.action = 'AUDIT_V1_SEALED'
     and exists (select 1 from public.audit_log s where s.action = 'AUDIT_V1_SEALED') then
    raise exception 'audit_log already holds an AUDIT_V1_SEALED row';
  end if;

  select a.id, a.row_hash into last_id, last_hash
  from public.audit_log a
  order by a.id desc
  limit 1;

  -- The id was drawn by the column default BEFORE the lock (20260923100000).
  -- If a row committed meanwhile carries a higher id, re-draw above it so id
  -- order stays equal to chain order. Explicit ids above the tail (restore
  -- into an empty table, in id order) are kept.
  if last_id is not null and new.id <= last_id then
    perform setval('public.audit_log_id_seq'::regclass,
                   greatest(last_id, (select s.last_value from public.audit_log_id_seq s)));
    new.id := nextval('public.audit_log_id_seq'::regclass);
  end if;

  new.prev_hash := coalesce(last_hash, repeat('0', 64));
  new.created_at := coalesce(new.created_at, now());

  -- Whatever the inserter sent: the version stamped is the encoding used. The
  -- id is final here, so the hash covers it.
  new.hash_version := 2;
  new.row_hash := private.audit_row_hash_v2(
    new.prev_hash, new.id, new.action, new.detail, new.user_id,
    new.user_email, new.ip, new.created_at, new.subject_id
  );
  return new;
end;
$$;

-- ─── 4. Verifier: per-row rules unchanged, plus the seal ───────────────────
create or replace function public.verify_audit_chain()
returns table(id bigint, expected_hash text, actual_hash text, action text, created_at timestamp with time zone)
language plpgsql
stable
set search_path = public, extensions, pg_catalog
set "TimeZone" = 'UTC'
as $$
declare
  genesis constant text := repeat('0', 64);
  prev_row text := repeat('0', 64);  -- row_hash of the previous row by id
  rec record;
  body text;
  by_order text;
  by_link text;
  ok boolean;
  -- The seal (20261207140000).
  seal_id bigint;        -- the first AUDIT_V1_SEALED row by id
  sealed_max bigint;     -- the max_id that seal recorded
  v1_rows bigint;
  v1_max bigint;         -- the highest version 1 id now
  v1_bound bigint;       -- (e): below it, only version 1 rows
  sealed text;           -- what the seal must say about the current version 1 rows
  seal_ok boolean;
  digest_ok boolean;
begin
  select a.id, substring(a.detail from '"max_id":([0-9]{1,18})[,}]')::bigint
    into seal_id, sealed_max
    from public.audit_log a where a.action = 'AUDIT_V1_SEALED'
   order by a.id limit 1;
  select count(*), max(a.id) into v1_rows, v1_max from public.audit_log a where a.hash_version = 1;
  if seal_id is not null and v1_rows > 0 then
    sealed := private.audit_v1_seal_detail();
  end if;
  -- The version 1 range is the sealed one (a version 1 row added above the
  -- seal is (a) and (c), not a reason to report every row after it); with no
  -- seal, the current one. No version 1 row left (a restored chain): none.
  if v1_rows > 0 then
    v1_bound := coalesce(sealed_max, v1_max);
  end if;

  for rec in select * from public.audit_log a order by a.id asc loop
    if rec.hash_version = 1 then
      -- Version 1, exactly as 20260923100000 computed it.
      body := concat_ws(
        '|',
        rec.action,
        coalesce(rec.detail, ''),
        coalesce(rec.user_id::text, ''),
        coalesce(rec.user_email, ''),
        rec.created_at::text
      );
      -- (a) the classic walk: chained to the row before it by id. Rows 1–33
      --     were backfilled this way and never had their prev_hash rewritten.
      by_order := encode(digest(prev_row || '|' || body, 'sha256'), 'hex');
      -- (b) the recorded link: chained to the prev_hash stored on the row,
      --     and that predecessor still exists (an interleaved insert before
      --     20260923100000); an edited or deleted row fails both.
      by_link := encode(digest(coalesce(rec.prev_hash, '') || '|' || body, 'sha256'), 'hex');
      ok := rec.row_hash is not null
            and (by_order = rec.row_hash
                 or (by_link = rec.row_hash
                     and (rec.prev_hash = genesis
                          or exists (select 1 from public.audit_log p
                                     where p.row_hash = rec.prev_hash and p.id <> rec.id))));
    elsif rec.hash_version = 2 then
      -- Strict: the stored prev_hash is the previous row's row_hash (by id;
      -- genesis for the first row, as the trigger's coalesce writes it) and
      -- the row's own hash reproduces over it. The first version 2 row links
      -- to the last version 1 row like any other.
      by_order := private.audit_row_hash_v2(
        coalesce(prev_row, genesis), rec.id, rec.action, rec.detail, rec.user_id,
        rec.user_email, rec.ip, rec.created_at, rec.subject_id);
      ok := rec.row_hash is not null
            and rec.prev_hash = coalesce(prev_row, genesis)
            and by_order = rec.row_hash;
    else
      -- Unknown encoding: never accepted.
      by_order := null;
      ok := false;
    end if;

    -- The seal of the version 1 history (20261207140000).
    if rec.hash_version = 1 then
      seal_ok := rec.subject_id is null                   -- (b) no subject on a v1 row
                 and (seal_id is null or rec.id < seal_id)  -- (a) nothing v1 above the seal
                 and (seal_id is not null or rec.id <> v1_max); -- (d) v1 rows but no seal
    else
      seal_ok := v1_bound is null or rec.id > v1_bound;   -- (e) only v1 rows in the v1 range
    end if;
    digest_ok := true;
    if rec.action = 'AUDIT_V1_SEALED' then
      seal_ok := seal_ok and rec.hash_version = 2 and rec.id = seal_id;  -- (d) one v2 seal
      -- (c) with no version 1 row left (a restored chain) there is nothing to compare.
      digest_ok := rec.id <> seal_id or v1_rows = 0 or rec.detail is not distinct from sealed;
    end if;

    -- NULL-safe: a NULL row_hash or an unknown version is reported.
    if not coalesce(ok, false) or not coalesce(seal_ok, false) or not coalesce(digest_ok, false) then
      id := rec.id;
      if coalesce(ok, false) and coalesce(seal_ok, false) then
        -- Reported for the digest alone: show the digests, now vs. sealed.
        expected_hash := substring(sealed from '"digest":"([0-9a-f]*)"');
        actual_hash := substring(rec.detail from '"digest":"([0-9a-f]*)"');
      else
        expected_hash := by_order;
        actual_hash := rec.row_hash;
      end if;
      action := rec.action;
      created_at := rec.created_at;
      return next;
    end if;
    prev_row := rec.row_hash;
  end loop;
end;
$$;

revoke all on function public.verify_audit_chain() from public, anon, authenticated;
grant execute on function public.verify_audit_chain() to service_role;

comment on function public.verify_audit_chain() is
  'Returns only the audit_log rows whose row_hash does not reproduce, each checked by its own '
  'hash_version (20261207120000): version 1 = the |-joined payload (by id order, or by its recorded '
  'prev_hash when that predecessor exists); version 2 = private.audit_row_hash_v2() over the previous '
  'row''s row_hash by id, with no recorded-link fallback. Since 20261207140000 also: a version 1 row '
  'above the AUDIT_V1_SEALED row or with a subject_id, a non-version-1 row below the sealed max_id '
  '(unsealed: the highest version 1 id), the seal row when private.audit_v1_seal_detail() differs from its detail (expected_hash / '
  'actual_hash = digest now / sealed), a second or non-version-2 seal, and the last version 1 row when '
  'no seal exists. Empty = intact. service_role only.';

-- ─── 5. Seal the production history ────────────────────────────────────────
-- Preflight: never seal a history that the new rules would already report
-- (the migration must not turn /api/slo-status red on its own), nor a second
-- time. Then seal (only when there is version 1 history) and check that the
-- verifier accepts the seal.
do $$
declare
  v1_max bigint;
  offenders bigint[];
  seal bigint;
begin
  if exists (select 1 from public.audit_log a where a.action = 'AUDIT_V1_SEALED') then
    raise exception '20261207140000: an AUDIT_V1_SEALED row already exists';
  end if;
  select max(a.id) into v1_max from public.audit_log a where a.hash_version = 1;
  if v1_max is null then
    raise notice '20261207140000: no version 1 rows, nothing to seal';
    return;
  end if;
  select array_agg(a.id order by a.id) into offenders
    from public.audit_log a
   where (a.hash_version = 1 and a.subject_id is not null)
      or (a.hash_version <> 1 and a.id < v1_max);
  if offenders is not null then
    raise exception '20261207140000: rows % would be reported by the seal rules (version 1 with a subject_id, '
      'or not version 1 below the highest version 1 id %); investigate before sealing', offenders, v1_max;
  end if;

  seal := private.seal_audit_v1_history();
  if exists (select 1 from public.verify_audit_chain() v where v.id = seal) then
    raise exception '20261207140000: verify_audit_chain() reports the seal row % it just wrote', seal;
  end if;
  raise notice '20261207140000: sealed the version 1 history in audit_log row %: %',
    seal, (select a.detail from public.audit_log a where a.id = seal);
end;
$$;
