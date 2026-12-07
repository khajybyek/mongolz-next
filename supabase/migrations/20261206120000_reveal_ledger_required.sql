-- ============================================================================
-- A 4-eyes reveal runs only while its request AND approval are in the ledger
-- (2026-12-06)
-- ============================================================================
--
-- WHY
-- ---
-- The claim under test: "the only path to an unmasked face of another person
-- is an approved reveal job — a second admin approves, and
-- claim_reveal_job() re-checks at execution". Until now the hash-chained
-- ledger was not part of that check on the 4-eyes path:
--   * app/api/reveal/start inserted the pending_approval job, THEN wrote
--     REVEAL_REQUEST best-effort (a failed insert was ignored);
--   * approveRevealAction moved the job to queued and triggered the ML
--     worker, THEN wrote REVEAL_APPROVE best-effort;
--   * claim_reveal_job() (latest: 20260930120000) required a ledger row only
--     on the super-admin self-approval branch.
-- The durable ML worker claims a queued row within seconds without waiting
-- for the web, so an audit outage (or a crash between the two writes) could
-- let a reveal decrypt with no REVEAL_REQUEST / REVEAL_APPROVE row at all.
--
-- The web now writes each row FIRST — REVEAL_REQUEST before the job row is
-- inserted, REVEAL_APPROVE before the compare-and-set to queued — refuses the
-- action when that write fails (503 AUDIT_UNAVAILABLE / "AUDIT_UNAVAILABLE"),
-- and corrects the ledger (REVEAL_REQUEST_ABORTED / REVEAL_APPROVE_ABORTED)
-- when the state change then does not happen. Both rows' detail starts with
-- 'job <job id> ' (lib/audit.ts#revealLedgerDetail).
--
-- WHAT
-- ----
--   1. public.claim_reveal_job(): the 4-eyes branch ALSO requires
--        * a REVEAL_REQUEST row by job.requested_by, and
--        * a REVEAL_APPROVE row by job.approved_by,
--      each with detail starting 'job ' || job.id || ' '. Every other
--      condition — both branches, scope, reason length, attempts, lease,
--      status, roles, reveal levels, the self-approval ledger row — is
--      copied verbatim from 20260930120000.
--      Index: both lookups are equality on (user_id, action) plus a prefix
--      filter on detail, served by audit_log_user_action_time_idx
--      (user_id, action, created_at desc; 20260908100000) — the residual
--      filter only walks ONE admin's rows of ONE action (REVEAL_REQUEST is
--      capped by REVEAL_LIMIT, 20 per admin per hour). No new index.
--   2. private.security_settings.super_admin_self_reveal defaults to FALSE and
--      is set false where it is true (production is already false). The
--      super admin's reveals then take the 4-eyes path like everyone else's;
--      re-arming stays a deliberate one-statement decision (see the
--      20260930120000 header). Nothing else about the self-approval branch
--      changes.
--
-- DEPLOY ORDER — THE WEB FIRST, THEN THIS MIGRATION
-- -------------------------------------------------
--   1. Deploy the web. From then on every new request and approval writes its
--      ledger row first, with the 'job <id> ' prefix. Against the OLD claim
--      that changes nothing (the old claim ignores the 4-eyes ledger).
--   2. `npx supabase db push --linked`. No `gen:types` change (no signature
--      changes). No ML deploy: the worker only calls claim_reveal_job().
--   Migration first would strand every job approved by the old web in the
--   meantime (its rows lack the prefix) — see below.
--
-- JOBS WITHOUT LEDGER ROWS (created or approved by the old web)
-- -------------------------------------------------------------
-- The old web wrote REVEAL_REQUEST as 'recording=… · awaiting 4-eyes
-- approval' (no job id) and REVEAL_APPROVE as 'job <id> (requested_by=…)'.
-- So after this migration:
--   * a job APPROVED by the old web passes the approval check but not the
--     request check; a job REQUESTED by the old web fails the request check
--     whoever approves it. Such a job stays queued (or, if approved later,
--     becomes queued and stays there) — the claim never starts it.
--   * a job already processing whose lease expires is re-claimed through the
--     same check and is likewise left alone.
-- List them (read-only):
--   select j.id, j.status, j.requested_email, j.approved_email, j.created_at
--     from public.reveal_jobs j
--    where j.approval_required
--      and j.status in ('pending_approval', 'queued', 'processing')
--      and (
--        not exists (select 1 from public.audit_log l
--                     where l.user_id = j.requested_by and l.action = 'REVEAL_REQUEST'
--                       and starts_with(l.detail, 'job ' || j.id::text || ' '))
--        or (j.approved_by is not null and not exists (
--                    select 1 from public.audit_log l
--                     where l.user_id = j.approved_by and l.action = 'REVEAL_APPROVE'
--                       and starts_with(l.detail, 'job ' || j.id::text || ' ')))
--      );
-- Fail one by id (the requester resubmits; the new request carries the
-- ledger rows):
--   update public.reveal_jobs
--      set status = 'failed', completed_at = now(),
--          error_message = 'Cancelled: no reveal ledger rows (20261206120000) — submit the reveal again'
--    where id = '<job id>' and status in ('pending_approval', 'queued', 'processing');
-- A processing job is fenced by its lease: a late worker write is refused.
--
-- ROLLBACK (paste as-is, as postgres)
-- -----------------------------------
--   Re-create public.claim_reveal_job() from 20260930120000 (verbatim) — the
--   web keeps writing the ledger first, which the old claim simply ignores.
--   The kill-switch default can stay false; re-arm self-reveal only by an
--   explicit owner decision:
--     update private.security_settings
--        set super_admin_self_reveal = true, updated_at = now(),
--            updated_by = '<who> — <reason>';
--   Roll the web back only AFTER the claim: the old web writes no prefixed
--   REVEAL_REQUEST row, so with this claim live its requests never run.
-- ============================================================================

-- ─── 1. Claim: 4-eyes now needs both ledger rows ───────────────────────────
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
        -- ...and both hash-chained ledger rows must already exist (20261206120000):
        -- the requester's REVEAL_REQUEST and the approver's REVEAL_APPROVE,
        -- each naming this job. The web writes them before the job row and
        -- before the move to queued. Served by audit_log_user_action_time_idx.
        and exists (
          select 1 from public.audit_log request_row
          where request_row.user_id = job.requested_by
            and request_row.action = 'REVEAL_REQUEST'
            and starts_with(request_row.detail, 'job ' || job.id::text || ' ')
        )
        and exists (
          select 1 from public.audit_log approval_row
          where approval_row.user_id = job.approved_by
            and approval_row.action = 'REVEAL_APPROVE'
            and starts_with(approval_row.detail, 'job ' || job.id::text || ' ')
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
        -- writes it before the job row): never an unrecorded single-person
        -- reveal. Served by audit_log_user_action_time_idx.
        and exists (
          select 1 from public.audit_log ledger
          where ledger.user_id = job.requested_by
            and ledger.action = 'REVEAL_SUPER_ADMIN_SELF_APPROVED'
            and starts_with(ledger.detail, 'job ' || job.id::text || ' ')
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
  '+ REVEAL_APPROVE (approver) whose detail starts with ''job <id> '' (20261206120000); '
  'super-admin self-approved jobs need the kill switch, the super admin and their '
  'REVEAL_SUPER_ADMIN_SELF_APPROVED row (20260930120000).';

-- ─── 2. Self-reveal off by default ──────────────────────────────────────────
alter table private.security_settings
  alter column super_admin_self_reveal set default false;

update private.security_settings
   set super_admin_self_reveal = false,
       updated_at = now(),
       updated_by = '20261206120000 — self-reveal off by default; re-arm only by owner decision'
 where super_admin_self_reveal;

comment on column private.security_settings.super_admin_self_reveal is
  'Default false since 20261206120000. When true, a reveal requested by the super admin runs '
  'without a second admin''s approval (20260930120000, ADR 0003 amendment). false = kill switch: '
  'the web falls back to pending_approval, the guard trigger refuses new self-approved rows and '
  'claim_reveal_job() refuses queued ones.';
