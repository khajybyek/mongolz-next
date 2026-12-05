-- 20261205120000_audit_chain_head.sql — external anchoring of the audit chain
-- ============================================================================
-- The hash chain (audit_log_hash_trigger) detects an edited row only while the
-- verifier trusts the database: a database administrator can recompute every
-- later row_hash after an edit and verify_audit_chain() stays clean. To make
-- such a rewrite detectable, the head of the chain (last id + row_hash) is
-- published daily outside the database: .github/workflows/audit-anchor.yml
-- reads it through GET /api/audit/head and records it, with an RFC 3161
-- timestamp, as a comment on a GitHub issue. A later rewrite of any row at or
-- before an anchored id changes that id's row_hash and no longer matches the
-- anchor (docs/RUNBOOK.md, "Audit chain anchors").
--
-- The function returns only the newest row's id, row_hash and created_at —
-- no action, user, e-mail, IP or detail. Execute is granted to service_role
-- only; the public route calls it server-side.
-- safety: ok — new read-only function; no table, policy or data change.
create or replace function public.audit_chain_head()
returns table (id bigint, row_hash text, created_at timestamptz)
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select a.id, a.row_hash, a.created_at
    from public.audit_log a
   order by a.id desc
   limit 1
$$;

revoke all on function public.audit_chain_head() from public, anon, authenticated;
grant execute on function public.audit_chain_head() to service_role;

comment on function public.audit_chain_head() is
  'Newest audit_log id, row_hash and created_at only, for the daily external anchor '
  '(GET /api/audit/head → .github/workflows/audit-anchor.yml). service_role only.';
