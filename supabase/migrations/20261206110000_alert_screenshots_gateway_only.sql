-- ============================================================================
-- alert-screenshots: no browser path to unmasked pixels (2026-12-06)
-- ============================================================================
--
-- WHY
-- ---
-- The claim under test: the only path to an unmasked face of another person
-- is an approved reveal job (4-eyes, re-checked by claim_reveal_job()). Face
-- crops now leave the server pixelated (/api/faces/[id]/secure-crop,
-- lib/face-crop-mask.ts), and the `faces` bucket was already gateway-only
-- (20260908111000, "storage: faces are gateway only").
--
-- The `alert-screenshots` bucket was the remaining direct path: policy
-- "storage: admin read alert screenshots" (20260908111000) let any admin
-- token read — and sign URLs for — every object in it, and the suspect page
-- signed one when an alert had no face row. Anything stored there is an
-- unmasked camera frame. The recording pipeline has never written to the
-- bucket (20260909110000 measured 0 objects and nulled every dangling
-- alerts.screenshot_path), and the web no longer signs it, so nothing loses
-- access it actually uses.
--
-- WHAT
-- ----
--   * drop the permissive admin read policy;
--   * add a RESTRICTIVE fence (same shape as the faces fence) so a permissive
--     policy added later cannot silently re-open the bucket to user tokens.
-- The service role bypasses RLS: the backup manifest, retention and the
-- offline recovery bundle keep working.
--
-- DEPLOY ORDER — WEB FIRST, THEN THIS MIGRATION
-- ---------------------------------------------
--   1. Deploy the web (the suspect page no longer signs alert-screenshots).
--      Deploying the migration first only makes the old page's preview show
--      the "no screenshot" placeholder for an alert without a face row
--      (none exist), so the order is not load-bearing either way.
--   2. `npx supabase db push --linked`. No ML deploy; no type changes.
--
-- ROLLBACK (paste as-is, as postgres)
-- -----------------------------------
--   drop policy if exists "storage: alert screenshots are gateway only" on storage.objects;
--   create policy "storage: admin read alert screenshots" on storage.objects
--     for select to authenticated
--     using (bucket_id = 'alert-screenshots' and private.is_admin());
-- ============================================================================

drop policy if exists "storage: admin read alert screenshots" on storage.objects;

drop policy if exists "storage: alert screenshots are gateway only" on storage.objects;
create policy "storage: alert screenshots are gateway only" on storage.objects
  as restrictive for all to anon, authenticated
  using (bucket_id <> 'alert-screenshots')
  with check (bucket_id <> 'alert-screenshots');
