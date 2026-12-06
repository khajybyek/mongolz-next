-- ============================================================================
-- The reveal ledger is matched by subject id, and new audit rows are hashed
-- with an unambiguous encoding (hash version 2)            (2026-12-07)
-- ============================================================================
--
-- WHY
-- ---
-- (a) claim_reveal_job() (latest: 20261206120000) proved "recorded before
--     run" by searching audit_log for the job's ledger rows by their
--     free-text detail: starts_with(detail, 'job ' || job.id || ' '). The
--     detail is prose for people. Any change to its wording
--     (lib/audit.ts#revealLedgerDetail, lib/reveal-self-approval.ts) silently
--     stranded every new job, and the check was only as strong as "nobody
--     else can make a detail start with those characters". The job id now
--     travels in a typed column, audit_log.subject_id, and the claim compares
--     uuids.
-- (b) row_hash was sha256 of concat_ws('|', prev_hash, action, detail,
--     user_id, user_email, created_at). A '|' inside detail or user_email
--     moves a field boundary without changing the bytes:
--        detail 'p|U', user_id NULL, user_email 'E'
--        detail 'p',   user_id U,    user_email '|E'
--     produce the same payload 'prev|action|p|U||E|ts', hence the same
--     row_hash. Someone able to rewrite rows (a database administrator)
--     could re-attribute a row to another user without changing its hash, so
--     neither verify_audit_chain() nor the daily external anchor (RFC 3161,
--     20261205120000) would notice. The ip column was not hashed at all, and
--     neither was id (ADR 0004 said both were).
--
-- WHAT
-- ----
--   1. audit_log.subject_id uuid NULL — the object a row is about, when its
--      writer names one. The web sets it to the reveal job id on the reveal
--      ledger rows (REVEAL_REQUEST, REVEAL_APPROVE,
--      REVEAL_SUPER_ADMIN_SELF_APPROVED and their *_ABORTED /
--      REVEAL_APPROVE_DEFERRED follow-ups); every other writer leaves it NULL.
--      No foreign key: the ledger row is written BEFORE its job row exists.
--      Partial index audit_log_action_subject_idx (action, subject_id) WHERE
--      subject_id IS NOT NULL serves the claim's lookups.
--   2. audit_log.hash_version smallint NOT NULL DEFAULT 1, CHECK 1..2. Adding
--      the column with a constant default rewrites nothing and fires no
--      trigger: every existing row reads 1 and keeps its hash — history is not
--      re-hashed (the table is immutable). The default only labels those rows
--      (and would label rows from a rolled-back v1 trigger correctly); the
--      trigger stamps the version it actually used on every new row.
--   3. private.audit_row_hash_v2() — the ONE definition of the version 2
--      encoding, used by the trigger and by the verifier.
--   4. audit_log_hash_trigger() hashes every new row as version 2, whatever
--      the inserter sent for hash_version / prev_hash / row_hash. Unchanged:
--      SECURITY DEFINER, search_path, TimeZone = UTC, the advisory lock and
--      the id re-draw of 20260923100000.
--   5. verify_audit_chain() checks every row by its own version: version 1 is
--      the 20260923100000 code byte for byte (concat_ws, session DateStyle,
--      TimeZone UTC); version 2 calls the function of 3. A row with an unknown
--      version, or a NULL row_hash, is always reported. (The 20260923100000
--      condition let a NULL row_hash through whenever its prev_hash named an
--      existing row: NULL comparisons made the "broken" test NULL, i.e. false.)
--      Same signature and grants: /api/audit/verify and /api/slo-status are
--      unchanged.
--   6. claim_reveal_job(): every ledger lookup is
--        l.action = <action> AND l.subject_id = job.id AND l.user_id = <who>
--      — REVEAL_REQUEST by requested_by and REVEAL_APPROVE by approved_by on
--      the 4-eyes branch, REVEAL_SUPER_ADMIN_SELF_APPROVED by requested_by on
--      the self-approval branch. No detail matching remains. Everything else
--      is 20261206120000 verbatim.
--   7. Browser roles lose every write privilege on audit_log, and anon loses
--      SELECT (see WHO MAY WRITE A LEDGER ROW).
--   Unchanged: audit_log_immutable() and its UPDATE/DELETE triggers,
--   audit_chain_head(), the grants of the trigger / verifier / head
--   functions, and the 'job <id> · …' detail the web still writes (people
--   read it in /audit, and the 20261206120000 claim of ROLLBACK matches it).
--
-- VERSION 2 ENCODING
-- ------------------
--   row_hash = lower-hex SHA-256 over the UTF-8 bytes of
--     F('2') F(prev_hash) F(id) F(action) F(detail) F(user_id) F(user_email)
--     F(ip) F(created_at) F(subject_id)
--   F(NULL) = '-'
--   F(s)    = <octet length of s in decimal> ':' s     ('' → '0:')
--   id decimal; user_id / subject_id canonical lower-case uuid text; ip is
--   text(inet) ('203.0.113.7/32'); created_at is timestamptz text with
--   TimeZone UTC and DateStyle 'ISO, MDY' ('2026-12-07 01:02:03.456789+00')
--   — the format every production session already produced, now pinned in
--   the function instead of inherited from the session.
-- Why length-prefixed fields and not a canonical jsonb array: both are
-- injective, but this one is specified completely by the eight lines above.
-- Every field is self-delimiting ('-' cannot start a length), so no value can
-- move a boundary and NULL never equals ''. jsonb::text is a PostgreSQL
-- output format — spacing after commas, escaping rules — that no JSON library
-- reproduces byte for byte (JSON.stringify emits no spaces), so an
-- independent verifier would have to reimplement PostgreSQL's serializer.
-- Octet lengths, not characters, so a verifier in a language with UTF-16
-- strings cannot miscount. The leading version field keeps v1 and v2 payloads
-- disjoint ('1:2…' can never be a v1 payload, which starts with 64 hex
-- digits and '|'), so a v2 row relabelled as v1 cannot verify, and every
-- column but row_hash and hash_version itself is covered.
--
-- WHO MAY WRITE A LEDGER ROW (and so name a subject)
-- --------------------------------------------------
-- Before: anon and authenticated held the default INSERT/UPDATE/DELETE/
-- TRUNCATE grants on audit_log; only RLS (one permissive policy, FOR SELECT)
-- refused their inserts. After: those grants are revoked, so a browser token
-- is refused at the privilege check whatever policies a later migration
-- adds. Writers: the service role (the web and the claude-analysis edge
-- function; the web writes the ledger only after requireAdmin + step-up; the
-- ML service writes no audit rows) and SECURITY DEFINER functions owned by
-- postgres. Those functions (incidents, evidence holds, face review,
-- retention) insert literal actions with explicit column lists that name
-- neither subject_id nor a REVEAL_* action — the SQL test
-- audit_hash_v2.test.sql keeps it that way. anon also loses SELECT: it never
-- needed the table, and its read made RLS call private.is_admin_or_auditor(),
-- which anon may not execute — on the Supabase image (17.6.1.111) such a
-- refused function call by a supautils hint role crashes the backend
-- (SIGSEGV), so an anonymous GET /rest/v1/audit_log restarted the database.
--
-- DEPLOY ORDER — THE WEB FIRST, THEN THIS MIGRATION (minutes apart)
-- ------------------------------------------------------------------
--   1. Deploy the web. It sends `subject_id` ONLY on reveal ledger rows
--      (lib/audit.ts#auditRow). Until step 2 PostgREST refuses those inserts
--      (PGRST204, unknown column) and every reveal request and approval fails
--      closed with AUDIT_UNAVAILABLE (503 / "AUDIT_UNAVAILABLE"); nothing is
--      created or queued. Logins and every other audit write are unaffected —
--      they never send the key.
--   2. `npx supabase db push --linked`, then `npm run gen:types` (two new
--      columns). The pgrst_ddl_watch event trigger reloads PostgREST's schema
--      cache at commit; if reveals still answer AUDIT_UNAVAILABLE a minute
--      later, run `notify pgrst, 'reload schema';`.
--   No ML deploy: the worker only calls claim_reveal_job() (same signature).
--   Migration first would strand every job the old web requests or approves
--   in between: its ledger rows carry no subject_id, so this claim never
--   starts them (they look approved and sit queued).
--
-- JOBS WHOSE LEDGER ROWS CARRY NO subject_id
-- ------------------------------------------
-- Every row written before step 1 lacks subject_id, so a job requested or
-- approved before it can never be claimed. In production (checked
-- 2026-12-06) that is ONE job, stale in 'pending_approval'; nothing is queued
-- or processing. Leaving it unclaimable is accepted: if a second admin
-- approves it, it becomes queued and stays there. Reject it in
-- /reveal-approvals (audited; the requester resubmits and the new request
-- carries subject_id), or list and fail such jobs (as postgres):
--   select j.id, j.status, j.requested_email, j.approved_email, j.created_at
--     from public.reveal_jobs j
--    where j.status in ('pending_approval', 'queued', 'processing')
--      and (
--        (j.approval_required and (
--           not exists (select 1 from public.audit_log l
--                        where l.action = 'REVEAL_REQUEST' and l.subject_id = j.id
--                          and l.user_id = j.requested_by)
--           or (j.approved_by is not null and not exists (
--                 select 1 from public.audit_log l
--                  where l.action = 'REVEAL_APPROVE' and l.subject_id = j.id
--                    and l.user_id = j.approved_by))))
--        or (not j.approval_required and not exists (
--              select 1 from public.audit_log l
--               where l.action = 'REVEAL_SUPER_ADMIN_SELF_APPROVED'
--                 and l.subject_id = j.id and l.user_id = j.requested_by))
--      );
--   update public.reveal_jobs
--      set status = 'failed', completed_at = now(),
--          error_message = 'Cancelled: reveal ledger rows carry no subject id (20261207120000) — submit the reveal again'
--    where id = '<job id>' and status in ('pending_approval', 'queued', 'processing');
--
-- AFTER A RESTORE
-- ---------------
-- scripts/restore-from-backup.ts re-inserts audit_log rows through this
-- trigger, so a restored chain is re-hashed as version 2: it verifies, but
-- its row_hash values no longer equal the production anchors.
--
-- ROLLBACK (as postgres)
-- ----------------------
--   * Claim: re-create public.claim_reveal_job() from 20261206120000 verbatim.
--     The web keeps writing the 'job <id> · …' detail, so that claim accepts
--     its rows. Roll the web back only AFTER this step: the old web writes no
--     subject_id, so with this claim live its reveals never run.
--   * Keep subject_id, hash_version and this verify_audit_chain(): every row
--     written since this migration is version 2 and only this verifier checks
--     it (dropping subject_id would make those rows unverifiable). To hash
--     new rows as version 1 again, re-create audit_log_hash_trigger() from
--     20260923100000 — it leaves hash_version at its default, 1, which is
--     then correct.
--   * Grants (only if a browser role really needs them back):
--       grant select on public.audit_log to anon;
--       grant insert, update, delete, truncate, references, trigger
--         on public.audit_log to anon, authenticated;
-- ============================================================================

-- ─── 1. subject_id ─────────────────────────────────────────────────────────
alter table public.audit_log add column subject_id uuid;

comment on column public.audit_log.subject_id is
  'The object this row is about, when its writer names one (20261207120000): the reveal job id on '
  'the reveal ledger rows, which claim_reveal_job() matches; NULL elsewhere. No foreign key — the '
  'ledger row is written before its job row exists. Covered by row_hash from hash_version 2.';

create index audit_log_action_subject_idx
  on public.audit_log (action, subject_id)
  where subject_id is not null;

comment on index public.audit_log_action_subject_idx is
  'claim_reveal_job(): ledger rows by (action, subject_id) (20261207120000).';

-- ─── 2. hash_version ───────────────────────────────────────────────────────
alter table public.audit_log
  add column hash_version smallint not null default 1;

alter table public.audit_log
  add constraint audit_log_hash_version_known check (hash_version between 1 and 2);

comment on column public.audit_log.hash_version is
  'Encoding of row_hash. 1 = concat_ws(''|'', prev_hash, action, detail, user_id, user_email, created_at) '
  '— every row before 20261207120000, ambiguous when a field contains ''|''; 2 = length-prefixed '
  'fields incl. id, ip and subject_id (private.audit_row_hash_v2). The default only labels the '
  'historical rows; audit_log_hash_trigger() stamps the version it used on every new row.';

-- ─── 3. The version 2 encoding — one definition for writer and verifier ───
create function private.audit_row_hash_v2(
  p_prev_hash  text,
  p_id         bigint,
  p_action     text,
  p_detail     text,
  p_user_id    uuid,
  p_user_email text,
  p_ip         inet,
  p_created_at timestamptz,
  p_subject_id uuid
)
returns text
language sql
stable
set search_path = pg_catalog
set "TimeZone" = 'UTC'
set "DateStyle" = 'ISO, MDY'
as $$
  -- F(NULL) = '-', F(s) = octet_length(s) ':' s, concatenated in this order.
  select encode(extensions.digest(convert_to(string_agg(
           case when field.value is null then '-'
                else octet_length(field.value)::text || ':' || field.value
           end,
           '' order by field.n), 'UTF8'), 'sha256'), 'hex')
    from unnest(array[
           '2',                    -- hash_version
           p_prev_hash,
           p_id::text,
           p_action,
           p_detail,
           p_user_id::text,
           p_user_email,
           p_ip::text,             -- text(inet): address/masklen
           p_created_at::text,     -- UTC, ISO (pinned above)
           p_subject_id::text
         ]) with ordinality as field(value, n)
$$;

revoke all on function private.audit_row_hash_v2(text, bigint, text, text, uuid, text, inet, timestamptz, uuid)
  from public, anon, authenticated;
-- verify_audit_chain() runs as its caller (service_role, or postgres).
grant execute on function private.audit_row_hash_v2(text, bigint, text, text, uuid, text, inet, timestamptz, uuid)
  to service_role;

comment on function private.audit_row_hash_v2(text, bigint, text, text, uuid, text, inet, timestamptz, uuid) is
  'audit_log row_hash, version 2 (20261207120000): lower-hex sha256 over the UTF-8 bytes of the fields '
  '2, prev_hash, id, action, detail, user_id, user_email, ip, created_at, subject_id, each written as '
  '''-'' when NULL or <octet length>:<text> otherwise; created_at in UTC with DateStyle ISO. Used by '
  'audit_log_hash_trigger() and verify_audit_chain().';

-- ─── 4. Trigger: every new row is version 2 ────────────────────────────────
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

-- ─── 5. Verifier: each row by its own version ──────────────────────────────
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
begin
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
    elsif rec.hash_version = 2 then
      by_order := private.audit_row_hash_v2(
        prev_row, rec.id, rec.action, rec.detail, rec.user_id,
        rec.user_email, rec.ip, rec.created_at, rec.subject_id);
      by_link := private.audit_row_hash_v2(
        rec.prev_hash, rec.id, rec.action, rec.detail, rec.user_id,
        rec.user_email, rec.ip, rec.created_at, rec.subject_id);
    else
      -- Unknown encoding: never accepted.
      by_order := null;
      by_link := null;
    end if;

    -- NULL-safe: a NULL row_hash or an unknown version is reported.
    if not coalesce(
         rec.row_hash is not null
         and (by_order = rec.row_hash
              or (by_link = rec.row_hash
                  and (rec.prev_hash = genesis
                       or exists (select 1 from public.audit_log p
                                  where p.row_hash = rec.prev_hash and p.id <> rec.id)))),
         false) then
      id := rec.id;
      expected_hash := by_order;
      actual_hash := rec.row_hash;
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
  'hash_version (20261207120000): version 1 = the |-joined payload, version 2 = '
  'private.audit_row_hash_v2(). Empty = intact. service_role only.';

-- ─── 6. Claim: ledger rows by subject id ───────────────────────────────────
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
        -- queued. Served by audit_log_action_subject_idx.
        and exists (
          select 1 from public.audit_log request_row
          where request_row.action = 'REVEAL_REQUEST'
            and request_row.subject_id = job.id
            and request_row.user_id = job.requested_by
        )
        and exists (
          select 1 from public.audit_log approval_row
          where approval_row.action = 'REVEAL_APPROVE'
            and approval_row.subject_id = job.id
            and approval_row.user_id = job.approved_by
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
        -- never an unrecorded single-person reveal.
        and exists (
          select 1 from public.audit_log ledger
          where ledger.action = 'REVEAL_SUPER_ADMIN_SELF_APPROVED'
            and ledger.subject_id = job.id
            and ledger.user_id = job.requested_by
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
  'REVEAL_SUPER_ADMIN_SELF_APPROVED row with subject_id = the job (20260930120000, 20261207120000).';

-- ─── 7. Browser roles cannot write the ledger ──────────────────────────────
revoke insert, update, delete, truncate, references, trigger
  on public.audit_log from anon, authenticated;
-- authenticated keeps SELECT: /audit and the dashboard read it under RLS
-- (admin or auditor, second factor) and Realtime streams its inserts.
revoke select on public.audit_log from anon;
