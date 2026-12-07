-- Run against an isolated local database with all migrations applied
-- (`npm run test:sql`). Covers 20261207100000_camera_visibility_default_deny:
--   * private.user_can_see_camera() and its public RPC wrapper are default-deny:
--     admin → true with no rows; a viewer only with a camera_permissions row
--     naming them (view or operate); a row for another user grants nothing;
--     auditors never; never NULL; definer, search_path and grants unchanged;
--   * every read path that calls the helper follows it for each role:
--     cameras, recordings, recording_privacy_spans, masking_schedules, the
--     recordings bucket in storage.objects, camera_health(); faces stay
--     admin-only whatever the grants;
--   * camera-less recordings (browser uploads, deleted cameras) are visible to
--     admins and to the uploader named by upload_jobs — nobody else;
--   * adding and removing a grant opens and closes the camera for that viewer.
-- Functions are only ever called by roles that hold EXECUTE on them (a refused
-- function call crashes the backend on the Supabase image — see
-- security_functions.test.sql); grants are checked with has_function_privilege.
-- Only non-TOTP profiles are used, so private.mfa_ok() is true for every
-- session here and the counts measure the camera rule alone.
-- Everything runs in one transaction and rolls back. Ids are handed between
-- the DO blocks through transaction-local `mongolz_test.*` settings.
begin;

-- ---------------------------------------------------------------------------
-- Fixtures: two cameras (one granted, one granted to nobody), recordings of
-- each plus two camera-less ones, spans, schedule windows, a face, recordings
-- bucket objects, and the users whose views are compared.
-- ---------------------------------------------------------------------------
do $$
declare
  admin          uuid := gen_random_uuid();
  viewer         uuid := gen_random_uuid();  -- no grant anywhere
  grantee        uuid := gen_random_uuid();  -- viewer, 'view' row on cam
  operate_viewer uuid := gen_random_uuid();  -- viewer, 'operate' row on cam
  auditor        uuid := gen_random_uuid();  -- auditor, 'view' row on cam (grants nothing)
  uploader       uuid := gen_random_uuid();  -- viewer who uploaded upload_rec
  cam            uuid := gen_random_uuid();
  other_cam      uuid := gen_random_uuid();  -- no camera_permissions rows at all
  rec            uuid := gen_random_uuid();
  other_rec      uuid := gen_random_uuid();
  upload_rec     uuid := gen_random_uuid();  -- camera_id NULL, has an upload job
  orphan_rec     uuid := gen_random_uuid();  -- camera_id NULL, no upload job
  face           uuid := gen_random_uuid();
begin
  -- No JWT claims: direct SQL as the owner, as a migration or cron would run.
  perform set_config('request.jwt.claims', '', true);

  insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data) values
    (admin,admin::text || '@camera-visibility.invalid',now(),'{}'),
    (viewer,viewer::text || '@camera-visibility.invalid',now(),'{}'),
    (grantee,grantee::text || '@camera-visibility.invalid',now(),'{}'),
    (operate_viewer,operate_viewer::text || '@camera-visibility.invalid',now(),'{}'),
    (auditor,auditor::text || '@camera-visibility.invalid',now(),'{}'),
    (uploader,uploader::text || '@camera-visibility.invalid',now(),'{}');
  -- Production creates these through the auth-user trigger; the upsert keeps
  -- the file portable to schema-only validation databases.
  insert into public.profiles(id,email) values
    (admin,admin::text || '@camera-visibility.invalid'),
    (viewer,viewer::text || '@camera-visibility.invalid'),
    (grantee,grantee::text || '@camera-visibility.invalid'),
    (operate_viewer,operate_viewer::text || '@camera-visibility.invalid'),
    (auditor,auditor::text || '@camera-visibility.invalid'),
    (uploader,uploader::text || '@camera-visibility.invalid')
  on conflict (id) do nothing;
  update public.profiles set role='admin', totp_enabled=false where id=admin;
  update public.profiles set role='viewer', totp_enabled=false
    where id in (viewer,grantee,operate_viewer,uploader);
  update public.profiles set role='auditor', totp_enabled=false where id=auditor;

  insert into public.cameras(id,name,url,cam_type) values
    (cam,'Visibility fixture camera','demo://visibility-granted','demo'),
    (other_cam,'Visibility fixture camera (ungranted)','demo://visibility-ungranted','demo');

  insert into public.recordings(
    id,filename,storage_path,duration_sec,camera_id,camera_name,started_at,capture_status
  ) values
    (rec,rec::text || '.mp4','visibility-fixture/' || rec::text || '.mp4',
     60,cam,'Visibility fixture camera',now()-interval '2 hours','ready'),
    (other_rec,other_rec::text || '.mp4','visibility-fixture/' || other_rec::text || '.mp4',
     60,other_cam,'Visibility fixture camera (ungranted)',now()-interval '2 hours','ready'),
    (upload_rec,upload_rec::text || '.mp4','visibility-fixture/' || upload_rec::text || '.mp4',
     60,null,'Browser camera',now()-interval '1 hour','ready'),
    (orphan_rec,orphan_rec::text || '.mp4','visibility-fixture/' || orphan_rec::text || '.mp4',
     60,null,'Deleted camera',now()-interval '1 hour','ready');

  insert into public.recording_privacy_spans(recording_id,start_offset_sec,end_offset_sec) values
    (rec,0,10),
    (other_rec,0,10);

  insert into public.masking_schedules(camera_id,window_mode,starts_at,ends_at,weekdays) values
    (cam,'private','09:00','18:00',127),
    (other_cam,'private','09:00','18:00',127);

  insert into public.faces(id,filename,image_path,embedding,camera_id,recording_id)
    values (face,'visibility-fixture.jpg','visibility-fixture/face.jpg',
            array_fill(1::real, array[512])::extensions.vector,cam,rec);

  -- The playback artifacts the recordings-bucket policy decides on.
  insert into storage.buckets(id,name,public) values ('recordings','recordings',false)
    on conflict (id) do nothing;
  insert into storage.objects(bucket_id,name) values
    ('recordings','visibility-fixture/' || rec::text || '.mp4'),
    ('recordings','visibility-fixture/' || other_rec::text || '.mp4');

  insert into public.camera_permissions(camera_id,user_id,permission) values
    (cam,grantee,'view'),
    (cam,operate_viewer,'operate'),
    (cam,auditor,'view');

  -- The ML service files the upload job with the server-side user id. A job
  -- that names a camera-bound recording must not widen anything.
  insert into public.upload_jobs(id,requested_by,camera_name,recording_id,status) values
    (gen_random_uuid(),uploader,'Browser camera',upload_rec,'ready'),
    (gen_random_uuid(),uploader,'Browser camera',other_rec,'ready');

  perform set_config('mongolz_test.admin', admin::text, true);
  perform set_config('mongolz_test.viewer', viewer::text, true);
  perform set_config('mongolz_test.grantee', grantee::text, true);
  perform set_config('mongolz_test.operate_viewer', operate_viewer::text, true);
  perform set_config('mongolz_test.auditor', auditor::text, true);
  perform set_config('mongolz_test.uploader', uploader::text, true);
  perform set_config('mongolz_test.cam', cam::text, true);
  perform set_config('mongolz_test.other_cam', other_cam::text, true);
  perform set_config('mongolz_test.rec', rec::text, true);
  perform set_config('mongolz_test.other_rec', other_rec::text, true);
  perform set_config('mongolz_test.upload_rec', upload_rec::text, true);
  perform set_config('mongolz_test.orphan_rec', orphan_rec::text, true);
  perform set_config('mongolz_test.face', face::text, true);
end;
$$;

-- ---------------------------------------------------------------------------
-- Definition: same signature, SECURITY DEFINER, search_path and grants.
-- ---------------------------------------------------------------------------
do $$
declare
  fn record;
begin
  select p.prosecdef, p.proconfig, p.provolatile
    into fn
    from pg_proc p
   where p.oid = 'private.user_can_see_camera(uuid)'::regprocedure;
  if not fn.prosecdef then
    raise exception 'private.user_can_see_camera is no longer SECURITY DEFINER';
  end if;
  if fn.proconfig is distinct from array['search_path=private, public, pg_catalog'] then
    raise exception 'private.user_can_see_camera search_path changed: %', fn.proconfig;
  end if;
  if fn.provolatile <> 's' then
    raise exception 'private.user_can_see_camera is no longer STABLE';
  end if;

  if not has_function_privilege('authenticated','private.user_can_see_camera(uuid)','execute')
     or not has_function_privilege('service_role','private.user_can_see_camera(uuid)','execute')
     or not has_function_privilege('authenticated','public.user_can_see_camera(uuid)','execute')
     or not has_function_privilege('service_role','public.user_can_see_camera(uuid)','execute') then
    raise exception 'authenticated / service_role lost EXECUTE on user_can_see_camera';
  end if;
  if has_function_privilege('anon','private.user_can_see_camera(uuid)','execute')
     or has_function_privilege('anon','public.user_can_see_camera(uuid)','execute') then
    raise exception 'anon can execute user_can_see_camera';
  end if;
  -- The wrapper stays an invoker-rights delegate (it must evaluate auth.uid()
  -- of the caller, which the definer helper then reads).
  if (select prosecdef from pg_proc where oid = 'public.user_can_see_camera(uuid)'::regprocedure) then
    raise exception 'public.user_can_see_camera became SECURITY DEFINER';
  end if;

  -- The two camera-scoped read policies are TO authenticated: their quals
  -- call private.* functions anon may not execute, and on the Supabase image
  -- such a refused call by anon crashes the backend (supautils), so an
  -- anonymous GET /rest/v1/recordings must never evaluate them.
  if (select count(*) from pg_policies
       where schemaname = 'public'
         and (tablename, policyname) in (('recordings','recordings: operator read (permission aware)'),
                                         ('masking_schedules','masking_schedules: operator read'))) <> 2 then
    raise exception 'a camera-scoped read policy is missing';
  end if;
  if exists (select 1 from pg_policies
              where schemaname = 'public'
                and (tablename, policyname) in (('recordings','recordings: operator read (permission aware)'),
                                                ('masking_schedules','masking_schedules: operator read'))
                and roles <> '{authenticated}'::name[]) then
    raise exception 'camera-scoped read policy is not TO authenticated';
  end if;
  if has_table_privilege('anon','public.recordings','select') and exists (
       select 1 from pg_policies where schemaname = 'public' and tablename = 'recordings'
          and permissive = 'PERMISSIVE' and cmd in ('SELECT','ALL') and roles && '{public,anon}'::name[]
          and coalesce(qual, '') ~ 'private\.') then
    raise exception 'anon can reach a recordings policy that calls private.*';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- The helper's verdict per caller (as `authenticated`, like the gateway RPC).
-- ---------------------------------------------------------------------------
do $$
declare
  cam uuid := current_setting('mongolz_test.cam')::uuid;
  other_cam uuid := current_setting('mongolz_test.other_cam')::uuid;
  who record;
  v_private boolean;
  v_public boolean;
  v_other boolean;
begin
  for who in select * from (values
      (current_setting('mongolz_test.admin'),          true,  true,  'admin (no rows on the other camera)'),
      (current_setting('mongolz_test.viewer'),         false, false, 'viewer without a row'),
      (current_setting('mongolz_test.grantee'),        true,  false, 'viewer with a view row'),
      (current_setting('mongolz_test.operate_viewer'), true,  false, 'viewer with an operate row'),
      (current_setting('mongolz_test.auditor'),        false, false, 'auditor holding a row'),
      (current_setting('mongolz_test.uploader'),       false, false, 'viewer who uploads (no row)'),
      (gen_random_uuid()::text,                        false, false, 'token whose user has no profile')
    ) as t(uid, on_cam, on_other, label)
  loop
    perform set_config('request.jwt.claims', jsonb_build_object(
      'sub',who.uid,'role','authenticated',
      'amr',jsonb_build_array(jsonb_build_object('method','password')))::text, true);
    set local role authenticated;
    v_private := private.user_can_see_camera(cam);
    v_public := public.user_can_see_camera(cam);
    v_other := private.user_can_see_camera(other_cam);
    reset role;
    if v_private is null or v_public is null or v_other is null then
      raise exception '%: user_can_see_camera returned NULL', who.label;
    end if;
    if v_private <> who.on_cam then
      raise exception '%: user_can_see_camera(granted camera) = % (expected %)', who.label, v_private, who.on_cam;
    end if;
    if v_public <> v_private then
      raise exception '%: the public wrapper disagrees with the private helper', who.label;
    end if;
    if v_other <> who.on_other then
      raise exception '%: user_can_see_camera(ungranted camera) = % (expected %)', who.label, v_other, who.on_other;
    end if;
  end loop;

  -- Claim-less owner session (cron, migrations): no user, no camera — and
  -- false, not NULL, so `canSee === false` checks refuse it.
  perform set_config('request.jwt.claims', '', true);
  if private.user_can_see_camera(cam) is distinct from false then
    raise exception 'a claim-less session got % instead of false', private.user_can_see_camera(cam);
  end if;
  -- A camera-less recording has no camera to grant: only admins pass the helper.
  perform set_config('request.jwt.claims', jsonb_build_object(
    'sub',current_setting('mongolz_test.grantee'),'role','authenticated')::text, true);
  if private.user_can_see_camera(null) is distinct from false then
    raise exception 'a viewer passed user_can_see_camera(NULL)';
  end if;
  perform set_config('request.jwt.claims', jsonb_build_object(
    'sub',current_setting('mongolz_test.admin'),'role','authenticated')::text, true);
  if private.user_can_see_camera(null) is distinct from true then
    raise exception 'an admin was refused user_can_see_camera(NULL)';
  end if;
  perform set_config('request.jwt.claims', '', true);
end;
$$;

-- ---------------------------------------------------------------------------
-- What each role reads through RLS (and camera_health(), which filters with
-- the helper inside SECURITY DEFINER). Counts are limited to the fixture ids.
-- ---------------------------------------------------------------------------
do $$
declare
  cam uuid := current_setting('mongolz_test.cam')::uuid;
  other_cam uuid := current_setting('mongolz_test.other_cam')::uuid;
  rec uuid := current_setting('mongolz_test.rec')::uuid;
  other_rec uuid := current_setting('mongolz_test.other_rec')::uuid;
  upload_rec uuid := current_setting('mongolz_test.upload_rec')::uuid;
  orphan_rec uuid := current_setting('mongolz_test.orphan_rec')::uuid;
  face uuid := current_setting('mongolz_test.face')::uuid;
  paths text[] := array[
    'visibility-fixture/' || current_setting('mongolz_test.rec') || '.mp4',
    'visibility-fixture/' || current_setting('mongolz_test.other_rec') || '.mp4'];
  who record;
  seen record;
  n_health bigint;
  got text;
  want text;
begin
  for who in select * from (values
      -- uid, operator, cameras, recordings, spans, schedules, faces, objects, health, label
      (current_setting('mongolz_test.admin'),          true,  2, 4, 2, 2, 1, 2, 2, 'admin'),
      (current_setting('mongolz_test.viewer'),         true,  0, 0, 0, 0, 0, 0, 0, 'viewer without a row'),
      (current_setting('mongolz_test.grantee'),        true,  1, 1, 1, 1, 0, 1, 1, 'viewer with a view row'),
      (current_setting('mongolz_test.operate_viewer'), true,  1, 1, 1, 1, 0, 1, 1, 'viewer with an operate row'),
      (current_setting('mongolz_test.uploader'),       true,  0, 1, 0, 0, 0, 0, 0, 'uploader without a row'),
      (current_setting('mongolz_test.auditor'),        false, 0, 0, 0, 0, 0, 0, 0, 'auditor holding a row')
    ) as t(uid, operator, cameras, recordings, spans, schedules, faces, objects, health, label)
  loop
    perform set_config('request.jwt.claims', jsonb_build_object(
      'sub',who.uid,'role','authenticated',
      'amr',jsonb_build_array(jsonb_build_object('method','password')))::text, true);
    set local role authenticated;
    select
      (select count(*) from public.cameras where id in (cam, other_cam)) as cameras,
      (select count(*) from public.recordings where id in (rec, other_rec, upload_rec, orphan_rec)) as recordings,
      (select count(*) from public.recording_privacy_spans where recording_id in (rec, other_rec)) as spans,
      (select count(*) from public.masking_schedules where camera_id in (cam, other_cam)) as schedules,
      (select count(*) from public.faces where id = face) as faces,
      (select count(*) from storage.objects where bucket_id = 'recordings' and name = any(paths)) as objects
      into seen;
    -- camera_health() refuses non-operators by raising; only operators call it.
    n_health := 0;
    if who.operator then
      select count(*) into n_health from public.camera_health() h where h.camera_id in (cam, other_cam);
    end if;
    reset role;
    got := format('cameras=%s recordings=%s spans=%s schedules=%s faces=%s objects=%s health=%s',
      seen.cameras, seen.recordings, seen.spans, seen.schedules, seen.faces, seen.objects, n_health);
    want := format('cameras=%s recordings=%s spans=%s schedules=%s faces=%s objects=%s health=%s',
      who.cameras, who.recordings, who.spans, who.schedules, who.faces, who.objects, who.health);
    if got <> want then
      raise exception '%: saw [%], expected [%]', who.label, got, want;
    end if;
  end loop;

  -- Which rows, not just how many: the grantee's camera and recording, the
  -- uploader's own upload — never the other camera, its recording (although
  -- an upload job names it) or the camera-less recording nobody uploaded.
  perform set_config('request.jwt.claims', jsonb_build_object(
    'sub',current_setting('mongolz_test.grantee'),'role','authenticated')::text, true);
  set local role authenticated;
  if not exists (select 1 from public.cameras where id = cam)
     or exists (select 1 from public.cameras where id = other_cam)
     or not exists (select 1 from public.recordings where id = rec)
     or exists (select 1 from public.recordings where id in (other_rec, upload_rec, orphan_rec)) then
    reset role;
    raise exception 'grantee saw the wrong camera / recording rows';
  end if;
  reset role;

  perform set_config('request.jwt.claims', jsonb_build_object(
    'sub',current_setting('mongolz_test.uploader'),'role','authenticated')::text, true);
  set local role authenticated;
  if not exists (select 1 from public.recordings where id = upload_rec)
     or exists (select 1 from public.recordings where id in (rec, other_rec, orphan_rec)) then
    reset role;
    raise exception 'uploader saw the wrong recordings';
  end if;
  reset role;
  perform set_config('request.jwt.claims', '', true);
end;
$$;

-- ---------------------------------------------------------------------------
-- Grant lifecycle: a row naming the viewer opens the camera for them alone;
-- removing it closes it again.
-- ---------------------------------------------------------------------------
do $$
declare
  cam uuid := current_setting('mongolz_test.cam')::uuid;
  other_cam uuid := current_setting('mongolz_test.other_cam')::uuid;
  other_rec uuid := current_setting('mongolz_test.other_rec')::uuid;
  viewer text := current_setting('mongolz_test.viewer');
  grantee text := current_setting('mongolz_test.grantee');
  n_viewer bigint;
  n_grantee bigint;
  verdict boolean;
begin
  perform set_config('request.jwt.claims', '', true);
  insert into public.camera_permissions(camera_id,user_id,permission)
    values (other_cam, viewer::uuid, 'view');

  perform set_config('request.jwt.claims', jsonb_build_object('sub',viewer,'role','authenticated')::text, true);
  set local role authenticated;
  verdict := private.user_can_see_camera(other_cam);
  select count(*) into n_viewer from public.recordings where id = other_rec;
  reset role;
  if verdict is distinct from true or n_viewer <> 1 then
    raise exception 'a new grant did not open the camera for its viewer (helper %, recordings %)', verdict, n_viewer;
  end if;

  -- The same row grants nothing to anybody else.
  perform set_config('request.jwt.claims', jsonb_build_object('sub',grantee,'role','authenticated')::text, true);
  set local role authenticated;
  verdict := private.user_can_see_camera(other_cam);
  select count(*) into n_grantee from public.recordings where id = other_rec;
  reset role;
  if verdict is distinct from false or n_grantee <> 0 then
    raise exception 'a row naming another viewer opened the camera (helper %, recordings %)', verdict, n_grantee;
  end if;

  perform set_config('request.jwt.claims', '', true);
  delete from public.camera_permissions where camera_id = other_cam and user_id = viewer::uuid;

  perform set_config('request.jwt.claims', jsonb_build_object('sub',viewer,'role','authenticated')::text, true);
  set local role authenticated;
  verdict := private.user_can_see_camera(other_cam);
  select count(*) into n_viewer from public.recordings where id = other_rec;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  if verdict is distinct from false or n_viewer <> 0 then
    raise exception 'revoking the last grant left the camera open (helper %, recordings %)', verdict, n_viewer;
  end if;

  -- A camera with no rows at all is admin-only (the old default-allow case).
  if exists (select 1 from public.camera_permissions where camera_id = other_cam) then
    raise exception 'fixture precondition: the other camera should have no rows again';
  end if;
end;
$$;

do $$ begin raise notice 'Camera visibility SQL: default-deny helper, RLS per role, camera-less uploads and grant lifecycle passed'; end $$;
rollback;
