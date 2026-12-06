-- ============================================================================
-- Camera visibility: default-DENY for every role but admin (2026-12-07)
-- ============================================================================
--
-- WHY
-- ---
-- private.user_can_see_camera() (20260516085512) answered true for any
-- authenticated caller when the camera had NO camera_permissions rows:
--
--     is_admin() OR NOT EXISTS (rows for the camera) OR EXISTS (row for me)
--
-- Production has 0 rows, so the one viewer account saw every camera and,
-- through the policies that call the helper, every recording, the recordings
-- bucket objects behind them, their privacy spans and camera_health(). The
-- first row anybody added then flipped the camera to allow-list mode for
-- everyone else. Live HLS has demanded an explicit grant for non-admins since
-- 2026-09-08 (app/api/ml/stream/[cameraId]/[segment]/route.ts); this makes the
-- database rule the same one.
--
-- WHAT
-- ----
--   1. private.user_can_see_camera(uuid) — same signature, SECURITY DEFINER,
--      search_path and grants. New rule:
--        admin                                   → true (unchanged)
--        viewer with a camera_permissions row    → true
--          naming them for this camera (any `permission` value: view and
--          operate grant the same access, as on /cameras/<id>/permissions)
--        everyone else                           → false
--          (a viewer without a row, a row naming another user, auditors —
--          who never see camera video — and callers with no profile)
--      Never NULL. public.user_can_see_camera(uuid), the SECURITY INVOKER RPC
--      wrapper the stream gateway calls, delegates and is unchanged; its
--      grants are re-stated below.
--
--   Callers that now deny without a grant (no change needed in them):
--      * policy "cameras: operator read (permission aware)"
--      * policy "recordings: operator read (permission aware)" (recreated in 2)
--      * policy "recording_privacy_spans: operator read (permission aware)"
--        (EXISTS over recordings under the caller's RLS)
--      * policy "storage: operator read recordings (permission aware)"
--        (recordings bucket, storage.objects)
--      * public.camera_health() (SECURITY DEFINER, filters per camera)
--      * public.user_can_see_camera(uuid) → the HLS gateway
--
--   2. recordings with camera_id NULL. The old helper treated them as
--      "no rows → unrestricted", so every operator saw every browser upload
--      (and every recording whose camera was deleted, ON DELETE SET NULL).
--      With the new helper they are admin-only; the policy adds one narrow
--      path back: the operator who uploaded the recording (upload_jobs,
--      written by the ML service with the server-side user id; users hold
--      SELECT only on that table) still sees it, so /live's "it appears
--      under /playback" and /jobs' link keep working for the uploader. The
--      policy is now `to authenticated`: anon has no use for it, and anon
--      evaluating private.* is refused (on the local Supabase image such a
--      refusal even kills the backend) instead of returning no rows.
--      Legacy uploads without an upload_jobs row, and the recordings bucket
--      object of a `baked` upload, stay admin-only.
--
--   3. masking_schedules: "operator read" let any viewer list every camera's
--      windows (camera ids, times, free-text note). Scoped to cameras the
--      caller can see, like the other camera-keyed tables. The ML service and
--      the admin pages read it with the service role (bypasses RLS).
--
-- EFFECT IN PRODUCTION (0 camera_permissions rows today)
-- -----------------------------------------------------
-- The viewer account sees no camera, recording, span, schedule or
-- camera_health row until an admin grants a camera on
-- /cameras/<id>/permissions. Admins and the auditor are unaffected (the
-- auditor already saw none of these tables).
--
-- DEPLOY ORDER
-- ------------
-- Either order works; web first is tidier (the stream gateway then answers a
-- hidden camera with 403 camera_not_authorized at once, and viewer pages say
-- "no camera has been shared with you"). `supabase db push --linked`; no ML
-- deploy; no type change (signatures unchanged).
--
-- ROLLBACK (paste as-is, as postgres — restores the previous behaviour)
-- -------------------------------------------------------------------
--   create or replace function private.user_can_see_camera(p_camera_id uuid)
--   returns boolean language sql stable security definer
--   set search_path = private, public, pg_catalog as $$
--     select private.is_admin()
--       or not exists (select 1 from public.camera_permissions where camera_id = p_camera_id)
--       or exists (select 1 from public.camera_permissions
--                   where camera_id = p_camera_id and user_id = (select auth.uid()));
--   $$;
--   drop policy if exists "recordings: operator read (permission aware)" on public.recordings;
--   create policy "recordings: operator read (permission aware)" on public.recordings
--     for select using (private.is_operator() and private.user_can_see_camera(camera_id));
--   drop policy if exists "masking_schedules: operator read" on public.masking_schedules;
--   create policy "masking_schedules: operator read" on public.masking_schedules
--     for select using (private.is_operator());
--   (upload_jobs_recording_id_idx may stay.)
-- ============================================================================

-- ── 1. the helper ───────────────────────────────────────────────────────────
create or replace function private.user_can_see_camera(p_camera_id uuid)
returns boolean
language sql
stable
security definer
set search_path = private, public, pg_catalog
as $$
  select coalesce(
    private.is_admin()
    or (
      private.current_user_role() = 'viewer'
      and exists (
        select 1
          from public.camera_permissions cp
         where cp.camera_id = p_camera_id
           and cp.user_id = (select auth.uid())
      )
    ),
    false
  );
$$;

revoke all on function private.user_can_see_camera(uuid) from public, anon;
grant execute on function private.user_can_see_camera(uuid) to authenticated, service_role;

comment on function private.user_can_see_camera(uuid) is
  'Default-deny camera visibility (20261207100000): true for admins, and for a viewer holding a camera_permissions row for this camera (any permission value); false for everyone else — no rows means admin-only, a row for another user grants nothing, auditors never see camera video. Used by the cameras / recordings / recordings-bucket / spans / masking_schedules policies, camera_health() and the HLS gateway.';

-- The RPC wrapper the stream gateway calls (20260906120100): body unchanged.
revoke execute on function public.user_can_see_camera(uuid) from public, anon;
grant execute on function public.user_can_see_camera(uuid) to authenticated, service_role;

comment on function public.user_can_see_camera(uuid) is
  'RPC wrapper around private.user_can_see_camera (default-deny since 20261207100000: admin, or a camera_permissions row naming the caller). SECURITY INVOKER; anon revoked.';

-- ── 2. recordings: camera-less uploads → admins + their uploader ────────────
create index if not exists upload_jobs_recording_id_idx
  on public.upload_jobs (recording_id);

drop policy if exists "recordings: operator read (permission aware)" on public.recordings;
create policy "recordings: operator read (permission aware)" on public.recordings
  for select to authenticated
  using (
    private.is_operator()
    and (
      private.user_can_see_camera(camera_id)
      or (
        camera_id is null
        and exists (
          select 1
            from public.upload_jobs j
           where j.recording_id = recordings.id
             and j.requested_by = (select auth.uid())
        )
      )
    )
  );

-- ── 3. masking_schedules: only for cameras the caller can see ──────────────
drop policy if exists "masking_schedules: operator read" on public.masking_schedules;
create policy "masking_schedules: operator read" on public.masking_schedules
  for select to authenticated
  using (private.is_operator() and private.user_can_see_camera(camera_id));
