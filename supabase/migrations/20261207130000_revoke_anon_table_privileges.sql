-- ============================================================================
-- anon holds no privileges on public tables or views (2026-12-07)
-- ============================================================================
--
-- WHY
-- ---
-- The Supabase default privileges gave the `anon` role table privileges on
-- every relation created in `public`. Earlier migrations revoked them table
-- by table, and sixteen relations were missed: alert_rules, alerts,
-- audit_log (closed in 20261207120000), camera_permissions, cameras,
-- clusters, faces, recordings, retention_policies, totp_used_codes,
-- web_vitals, webhooks and the views alerts_by_date, faces_by_date,
-- faces_by_hour, top_suspects.
--
-- RLS already returned no rows to anon on all of them, but the grant meant an
-- unauthenticated PostgREST request got as far as evaluating the table's
-- policies. Several of those policies are TO public and call private.*
-- helpers that anon cannot execute; a refused function call under the
-- Supabase image (supautils) has been seen to end the backend instead of
-- raising 42501. Without the table grant the request stops at the privilege
-- check, before any policy expression runs.
--
-- WHO IS AFFECTED
-- ---------------
-- Nobody. No code path reads or writes a table as anon: the pre-login pages
-- (/, /login, /setup), /api/uptime and the passkey routes use the service
-- client or the SECURITY DEFINER RPC public.ping(); /api/vitals requires a
-- signed-in user. EXECUTE on functions is not touched (ping() stays callable).
-- `authenticated` and `service_role` are not touched.
--
-- ALSO
-- ----
-- New tables created by migrations (role postgres) no longer start with an
-- anon grant.
--
-- Re-runnable.
--
-- ROLLBACK (restores the previous, broader state; not recommended)
-- ---------------------------------------------------------------
--   alter default privileges for role postgres in schema public
--     grant all on tables to anon;
--   grant select on public.alert_rules, public.alerts, public.camera_permissions,
--     public.cameras, public.clusters, public.faces, public.recordings,
--     public.retention_policies, public.webhooks to anon;
-- ============================================================================

revoke all on all tables in schema public from anon;

alter default privileges for role postgres in schema public
  revoke all on tables from anon;
