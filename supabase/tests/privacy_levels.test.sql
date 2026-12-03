-- Run against an isolated local database with all migrations applied
-- (`npm run test:sql`). Exercises the privacy-level model of
-- 20261203120000_privacy_levels.sql:
--   set_privacy_level / set_incident_member / remove_incident_member /
--   set_incident_face_tier (privacy-officer checks, input checks, history and
--   audit rows), private.incident_level(), incident_scope_faces() and the
--   member read policies (no read-up).
-- Parking-lot fixture: driver A (tier 1), passenger B (tier 2), bystander C
-- (not attached). Everything runs in one transaction and rolls back.
begin;

-- ---------------------------------------------------------------------------
-- Fixtures.
-- ---------------------------------------------------------------------------
do $$
declare
  cpo uuid := gen_random_uuid();
  cpo2 uuid := gen_random_uuid();
  admin_p0 uuid := gen_random_uuid();
  police_p0 uuid := gen_random_uuid();
  investigator uuid := gen_random_uuid();
  prosecutor uuid := gen_random_uuid();
  judge uuid := gen_random_uuid();
  outsider uuid := gen_random_uuid();
  expired uuid := gen_random_uuid();
  auditor uuid := gen_random_uuid();
  camera uuid := gen_random_uuid();
  face_a uuid := gen_random_uuid();
  face_b uuid := gen_random_uuid();
  face_c uuid := gen_random_uuid();
  incident uuid := gen_random_uuid();
  u uuid;
begin
  perform set_config('request.jwt.claims', '', true);

  foreach u in array array[cpo,cpo2,admin_p0,police_p0,investigator,prosecutor,judge,outsider,expired,auditor] loop
    insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
      values (u,u::text || '@privacy-levels.invalid',now(),'{}');
    insert into public.profiles(id,email)
      values (u,u::text || '@privacy-levels.invalid')
      on conflict (id) do nothing;
  end loop;
  update public.profiles set role='viewer', totp_enabled=false
    where id in (cpo,cpo2,police_p0,investigator,prosecutor,judge,outsider,expired);
  update public.profiles set role='admin', totp_enabled=false where id=admin_p0;
  update public.profiles set role='auditor', totp_enabled=false where id=auditor;

  -- Appointing a privacy officer is an operator SQL step; the trigger audits it.
  update public.profiles set is_privacy_officer=true where id in (cpo,cpo2);
  if (select count(*) from public.audit_log
      where action='PRIVACY_OFFICER_APPOINTED' and detail like 'user=' || cpo::text || '%') <> 1 then
    raise exception 'appointing a privacy officer was not audited';
  end if;

  insert into public.cameras(id,name,url,cam_type)
    values (camera,'Privacy level fixture','demo://privacy-levels','demo');
  insert into public.faces(id,filename,image_path,embedding,camera_id) values
    (face_a,'a.jpg','fixture/a.jpg',array_fill(0.1::real, array[512])::extensions.vector,camera),
    (face_b,'b.jpg','fixture/b.jpg',array_fill(0.2::real, array[512])::extensions.vector,camera),
    (face_c,'c.jpg','fixture/c.jpg',array_fill(0.3::real, array[512])::extensions.vector,camera);
  insert into public.incidents(id,title) values (incident,'Parking lot collision');
  insert into public.incident_faces(incident_id,face_id) values (incident,face_a),(incident,face_b);

  perform set_config('mongolz_test.cpo', cpo::text, true);
  perform set_config('mongolz_test.cpo2', cpo2::text, true);
  perform set_config('mongolz_test.admin_p0', admin_p0::text, true);
  perform set_config('mongolz_test.police_p0', police_p0::text, true);
  perform set_config('mongolz_test.investigator', investigator::text, true);
  perform set_config('mongolz_test.prosecutor', prosecutor::text, true);
  perform set_config('mongolz_test.judge', judge::text, true);
  perform set_config('mongolz_test.outsider', outsider::text, true);
  perform set_config('mongolz_test.expired', expired::text, true);
  perform set_config('mongolz_test.auditor', auditor::text, true);
  perform set_config('mongolz_test.face_a', face_a::text, true);
  perform set_config('mongolz_test.face_b', face_b::text, true);
  perform set_config('mongolz_test.face_c', face_c::text, true);
  perform set_config('mongolz_test.incident', incident::text, true);
end;
$$;

-- ---------------------------------------------------------------------------
-- Defaults: attached faces are tier 2, everyone starts at P0.
-- ---------------------------------------------------------------------------
do $$
declare
  incident uuid := current_setting('mongolz_test.incident')::uuid;
begin
  if exists (select 1 from public.incident_faces where incident_id=incident and tier <> 2) then
    raise exception 'attached faces did not default to tier 2';
  end if;
  if exists (select 1 from public.profiles where email like '%@privacy-levels.invalid' and privacy_level <> 0) then
    raise exception 'profiles did not default to P0';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- set_privacy_level(): only a privacy officer, never their own level, 0–3,
-- auditors stay at P0, every change audited with the acting officer.
-- ---------------------------------------------------------------------------
do $$
declare
  cpo uuid := current_setting('mongolz_test.cpo')::uuid;
  cpo2 uuid := current_setting('mongolz_test.cpo2')::uuid;
  admin_p0 uuid := current_setting('mongolz_test.admin_p0')::uuid;
  investigator uuid := current_setting('mongolz_test.investigator')::uuid;
  prosecutor uuid := current_setting('mongolz_test.prosecutor')::uuid;
  judge uuid := current_setting('mongolz_test.judge')::uuid;
  auditor uuid := current_setting('mongolz_test.auditor')::uuid;
  audit_rows bigint;
begin
  begin
    perform public.set_privacy_level(investigator, 1::smallint, admin_p0);
    raise exception 'an admin without the privacy-officer flag set a privacy level';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.set_privacy_level(cpo, 3::smallint, cpo);
    raise exception 'a privacy officer raised their own level';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.set_privacy_level(investigator, 4::smallint, cpo);
    raise exception 'level 4 was accepted';
  exception when invalid_parameter_value then null;
  end;
  begin
    perform public.set_privacy_level(auditor, 2::smallint, cpo);
    raise exception 'an auditor account received a privacy level';
  exception when invalid_parameter_value then null;
  end;
  begin
    perform public.set_privacy_level(gen_random_uuid(), 1::smallint, cpo);
    raise exception 'an unknown user received a privacy level';
  exception when no_data_found then null;
  end;

  perform public.set_privacy_level(investigator, 1::smallint, cpo);
  perform public.set_privacy_level(prosecutor, 2::smallint, cpo);
  perform public.set_privacy_level(judge, 3::smallint, cpo);
  -- Another officer may set the first officer's level.
  perform public.set_privacy_level(cpo, 1::smallint, cpo2);
  perform public.set_privacy_level(cpo, 0::smallint, cpo2);

  if (select privacy_level from public.profiles where id=investigator) <> 1
     or (select privacy_level from public.profiles where id=prosecutor) <> 2
     or (select privacy_level from public.profiles where id=judge) <> 3 then
    raise exception 'set_privacy_level did not store the levels';
  end if;

  select count(*) into audit_rows from public.audit_log
    where action='PRIVACY_LEVEL_CHANGED' and user_id=cpo
      and detail like 'user=' || judge::text || '%P0→P3';
  if audit_rows <> 1 then
    raise exception 'level change was not audited with the acting officer (rows=%)', audit_rows;
  end if;

  -- An unchanged level writes no audit row.
  perform public.set_privacy_level(judge, 3::smallint, cpo);
  if (select count(*) from public.audit_log
      where action='PRIVACY_LEVEL_CHANGED' and detail like 'user=' || judge::text || '%') <> 1 then
    raise exception 'a no-op level change was audited';
  end if;
  if coalesce(current_setting('mongolz.privacy_actor', true), '') <> '' then
    raise exception 'set_privacy_level left the actor setting behind';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Membership: privacy officer only, not themselves, operators only, future
-- expiry, history + audit rows, upsert.
-- ---------------------------------------------------------------------------
do $$
declare
  cpo uuid := current_setting('mongolz_test.cpo')::uuid;
  admin_p0 uuid := current_setting('mongolz_test.admin_p0')::uuid;
  police_p0 uuid := current_setting('mongolz_test.police_p0')::uuid;
  investigator uuid := current_setting('mongolz_test.investigator')::uuid;
  prosecutor uuid := current_setting('mongolz_test.prosecutor')::uuid;
  judge uuid := current_setting('mongolz_test.judge')::uuid;
  expired uuid := current_setting('mongolz_test.expired')::uuid;
  auditor uuid := current_setting('mongolz_test.auditor')::uuid;
  incident uuid := current_setting('mongolz_test.incident')::uuid;
begin
  begin
    perform public.set_incident_member(incident, investigator, null, admin_p0);
    raise exception 'an admin without the privacy-officer flag added a case member';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.set_incident_member(incident, cpo, null, cpo);
    raise exception 'a privacy officer added themselves to a case';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.set_incident_member(incident, auditor, null, cpo);
    raise exception 'an auditor became a case member';
  exception when invalid_parameter_value then null;
  end;
  begin
    perform public.set_incident_member(incident, investigator, now() - interval '1 minute', cpo);
    raise exception 'a past expiry was accepted';
  exception when invalid_parameter_value then null;
  end;
  begin
    perform public.set_incident_member(gen_random_uuid(), investigator, null, cpo);
    raise exception 'membership of an unknown incident was accepted';
  exception when no_data_found then null;
  end;

  perform public.set_incident_member(incident, police_p0, null, cpo);
  perform public.set_incident_member(incident, investigator, now() + interval '30 days', cpo);
  perform public.set_incident_member(incident, prosecutor, null, cpo);
  perform public.set_incident_member(incident, judge, null, cpo);
  -- Re-adding updates the row instead of duplicating it.
  perform public.set_incident_member(incident, investigator, null, cpo);
  if (select count(*) from public.incident_members where incident_id=incident and user_id=investigator) <> 1 then
    raise exception 'set_incident_member duplicated a member';
  end if;
  if (select expires_at from public.incident_members where incident_id=incident and user_id=investigator) is not null then
    raise exception 'set_incident_member did not update the expiry';
  end if;

  -- Expired membership, written directly (the RPC refuses past expiries).
  update public.profiles set privacy_level=3 where id=expired;
  insert into public.incident_members(incident_id,user_id,added_by,expires_at)
    values (incident,expired,cpo,now() - interval '1 day');
  -- An auditor row written behind the RPC's back still grants nothing.
  update public.profiles set privacy_level=3 where id=auditor;
  insert into public.incident_members(incident_id,user_id,added_by) values (incident,auditor,cpo);

  if (select count(*) from public.incident_events where incident_id=incident and event_type='member_added') <> 5 then
    raise exception 'member_added history rows missing';
  end if;
  if (select count(*) from public.audit_log
      where action='INCIDENT_MEMBER_ADDED' and user_id=cpo and detail like incident::text || '%') <> 5 then
    raise exception 'INCIDENT_MEMBER_ADDED audit rows missing';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- private.incident_level(): level for active members, NULL otherwise.
-- ---------------------------------------------------------------------------
do $$
declare
  incident uuid := current_setting('mongolz_test.incident')::uuid;
begin
  if private.incident_level(incident, current_setting('mongolz_test.police_p0')::uuid) is distinct from 0::smallint
     or private.incident_level(incident, current_setting('mongolz_test.investigator')::uuid) is distinct from 1::smallint
     or private.incident_level(incident, current_setting('mongolz_test.prosecutor')::uuid) is distinct from 2::smallint
     or private.incident_level(incident, current_setting('mongolz_test.judge')::uuid) is distinct from 3::smallint then
    raise exception 'incident_level returned the wrong level for an active member';
  end if;
  if private.incident_level(incident, current_setting('mongolz_test.outsider')::uuid) is not null then
    raise exception 'incident_level returned a level for a non-member';
  end if;
  if private.incident_level(incident, current_setting('mongolz_test.expired')::uuid) is not null then
    raise exception 'incident_level returned a level for an expired member';
  end if;
  if private.incident_level(incident, current_setting('mongolz_test.auditor')::uuid) is not null then
    raise exception 'incident_level returned a level for an auditor';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- set_incident_face_tier(): attached faces only, tier 1/2, history + audit.
-- ---------------------------------------------------------------------------
do $$
declare
  cpo uuid := current_setting('mongolz_test.cpo')::uuid;
  admin_p0 uuid := current_setting('mongolz_test.admin_p0')::uuid;
  face_a uuid := current_setting('mongolz_test.face_a')::uuid;
  face_c uuid := current_setting('mongolz_test.face_c')::uuid;
  incident uuid := current_setting('mongolz_test.incident')::uuid;
begin
  begin
    perform public.set_incident_face_tier(incident, face_a, 1::smallint, admin_p0);
    raise exception 'an admin without the privacy-officer flag set a face tier';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.set_incident_face_tier(incident, face_c, 1::smallint, cpo);
    raise exception 'a bystander was given a tier without being attached';
  exception when no_data_found then null;
  end;
  begin
    perform public.set_incident_face_tier(incident, face_a, 3::smallint, cpo);
    raise exception 'tier 3 was accepted';
  exception when invalid_parameter_value then null;
  end;

  perform public.set_incident_face_tier(incident, face_a, 1::smallint, cpo);
  perform public.set_incident_face_tier(incident, face_a, 1::smallint, cpo);  -- no-op
  if (select tier from public.incident_faces where incident_id=incident and face_id=face_a) <> 1 then
    raise exception 'set_incident_face_tier did not store tier 1';
  end if;
  if (select count(*) from public.incident_events where incident_id=incident and event_type='tier_changed') <> 1 then
    raise exception 'tier_changed history should have exactly one row';
  end if;
  if (select count(*) from public.audit_log
      where action='INCIDENT_FACE_TIER_CHANGED' and user_id=cpo and detail like incident::text || '%tier 2→1') <> 1 then
    raise exception 'INCIDENT_FACE_TIER_CHANGED audit row missing';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- incident_scope_faces(): the parking-lot matrix (tier <= level).
-- ---------------------------------------------------------------------------
do $$
declare
  incident uuid := current_setting('mongolz_test.incident')::uuid;
  face_a uuid := current_setting('mongolz_test.face_a')::uuid;
  face_b uuid := current_setting('mongolz_test.face_b')::uuid;
  got uuid[];
begin
  select coalesce(array_agg(face_id order by tier, face_id), '{}') into got
    from public.incident_scope_faces(incident, 0::smallint);
  if got <> '{}'::uuid[] then raise exception 'P0 scope was not empty: %', got; end if;

  select coalesce(array_agg(face_id order by tier, face_id), '{}') into got
    from public.incident_scope_faces(incident, 1::smallint);
  if got <> array[face_a] then raise exception 'P1 scope should be driver only: %', got; end if;

  select coalesce(array_agg(face_id order by tier, face_id), '{}') into got
    from public.incident_scope_faces(incident, 2::smallint);
  if got <> array[face_a, face_b] then raise exception 'P2 scope should be driver + passenger: %', got; end if;

  -- P3 restores every face in the clip; the bystander is matched by the
  -- renderer, not listed here.
  select coalesce(array_agg(face_id order by tier, face_id), '{}') into got
    from public.incident_scope_faces(incident, 3::smallint);
  if got <> array[face_a, face_b] then raise exception 'P3 scope should list attached faces only: %', got; end if;

  if (select extensions.vector_dims(embedding) from public.incident_scope_faces(incident, 1::smallint) limit 1) <> 512 then
    raise exception 'incident_scope_faces did not return the 512-d embedding';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Member read policies (no read-up) and service-role-only writes.
-- ---------------------------------------------------------------------------
do $$
declare
  incident uuid := current_setting('mongolz_test.incident')::uuid;
  who text;
  n_incidents bigint;
  n_faces bigint;
  n_members bigint;
  expected record;
begin
  for expected in
    select * from (values
      ('police_p0',    1, 0, 1),
      ('investigator', 1, 1, 1),
      ('prosecutor',   1, 2, 1),
      ('judge',        1, 2, 1),
      ('outsider',     0, 0, 0),
      ('expired',      0, 0, 1),
      ('cpo',          1, 2, 6)
    ) as t(name, incidents, faces, members)
  loop
    who := current_setting('mongolz_test.' || expected.name);
    perform set_config('request.jwt.claims', jsonb_build_object(
      'sub',who,'role','authenticated',
      'amr',jsonb_build_array(jsonb_build_object('method','otp')))::text, true);
    set local role authenticated;
    select count(*) into n_incidents from public.incidents where id = incident;
    select count(*) into n_faces from public.incident_faces where incident_id = incident;
    select count(*) into n_members from public.incident_members where incident_id = incident;
    reset role;
    perform set_config('request.jwt.claims', '', true);

    if n_incidents <> expected.incidents or n_faces <> expected.faces or n_members <> expected.members then
      raise exception '% saw incidents=% faces=% members=% (expected %/%/%)',
        expected.name, n_incidents, n_faces, n_members,
        expected.incidents, expected.faces, expected.members;
    end if;
  end loop;
end;
$$;

-- Function grants are checked with has_function_privilege() instead of a
-- call: on the Supabase image, a refused function call by anon,
-- authenticated or service_role crashes the backend (supautils hint_roles)
-- instead of raising 42501. Table writes raise normally and are exercised.
do $$
declare
  r text;
  f text;
  offenders text[] := '{}';
begin
  foreach r in array array['anon','authenticated'] loop
    foreach f in array array[
      'public.set_privacy_level(uuid,smallint,uuid)',
      'public.set_incident_member(uuid,uuid,timestamptz,uuid)',
      'public.remove_incident_member(uuid,uuid,uuid)',
      'public.set_incident_face_tier(uuid,uuid,smallint,uuid)',
      'public.incident_scope_faces(uuid,smallint)',
      'private.assert_privacy_officer(uuid)',
      'private.audit_privacy_profile_change()'
    ] loop
      if has_function_privilege(r, f, 'execute') then
        offenders := offenders || format('%s:%s', r, f);
      end if;
    end loop;
  end loop;
  foreach f in array array[
    'public.set_privacy_level(uuid,smallint,uuid)',
    'public.set_incident_member(uuid,uuid,timestamptz,uuid)',
    'public.remove_incident_member(uuid,uuid,uuid)',
    'public.set_incident_face_tier(uuid,uuid,smallint,uuid)',
    'public.incident_scope_faces(uuid,smallint)'
  ] loop
    if not has_function_privilege('service_role', f, 'execute') then
      offenders := offenders || format('service_role:%s missing', f);
    end if;
  end loop;
  if cardinality(offenders) > 0 then
    raise exception 'unexpected EXECUTE grants on privacy-level functions: %', offenders;
  end if;
end;
$$;

do $$
declare
  cpo text := current_setting('mongolz_test.cpo');
  incident uuid := current_setting('mongolz_test.incident')::uuid;
begin
  perform set_config('request.jwt.claims', jsonb_build_object(
    'sub',cpo,'role','authenticated',
    'amr',jsonb_build_array(jsonb_build_object('method','otp')))::text, true);
  set local role authenticated;
  begin
    insert into public.incident_members(incident_id,user_id) values (incident, cpo::uuid);
    raise exception 'authenticated inserted an incident member';
  exception when insufficient_privilege then null;
  end;
  begin
    update public.profiles set privacy_level=3 where id = cpo::uuid;
    raise exception 'authenticated updated privacy_level';
  exception when insufficient_privilege then null;
  end;
  begin
    update public.incident_faces set tier=1 where incident_id = incident;
    raise exception 'authenticated updated a face tier';
  exception when insufficient_privilege then null;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
end;
$$;

-- ---------------------------------------------------------------------------
-- remove_incident_member(): true once, false after, history + audit.
-- ---------------------------------------------------------------------------
do $$
declare
  cpo uuid := current_setting('mongolz_test.cpo')::uuid;
  investigator uuid := current_setting('mongolz_test.investigator')::uuid;
  incident uuid := current_setting('mongolz_test.incident')::uuid;
begin
  if not public.remove_incident_member(incident, investigator, cpo) then
    raise exception 'remove_incident_member returned false for a member';
  end if;
  if public.remove_incident_member(incident, investigator, cpo) then
    raise exception 'remove_incident_member returned true twice';
  end if;
  if private.incident_level(incident, investigator) is not null then
    raise exception 'a removed member kept a level';
  end if;
  if (select count(*) from public.incident_events where incident_id=incident and event_type='member_removed') <> 1
     or (select count(*) from public.audit_log
         where action='INCIDENT_MEMBER_REMOVED' and user_id=cpo and detail like incident::text || '%') <> 1 then
    raise exception 'member removal was not recorded exactly once';
  end if;
  if (select count(*) from public.verify_audit_chain()) <> 0 then
    raise exception 'privacy-level audit rows broke the hash chain';
  end if;
end;
$$;

do $$ begin raise notice 'Privacy levels SQL: levels, membership, tiers, scope and member read policies passed'; end $$;
rollback;
