-- Run against an isolated local database with all migrations applied
-- (`npm run test:sql`). Covers 20261207110000_mfa_ok_fail_closed:
-- private.mfa_ok() refuses an END-USER request (database role
-- `authenticated`, or claims role `authenticated`) whenever it cannot decide,
-- while service_role, postgres / cron and anon keep their previous answers;
-- both kill switches; settings that cannot be read; public.mfa_session_bound()
-- with the same switch semantics; RLS, a gated RPC and public.mfa_status()
-- end to end.
-- Everything runs in one transaction and rolls back (including the DDL used
-- to make the settings / binding table unreadable). Functions are only ever
-- CALLED as roles that hold EXECUTE on them (postgres, authenticated,
-- service_role): a refused function call by anon/authenticated/service_role
-- kills the backend on the Supabase image (supautils); refusals are checked
-- with has_function_privilege() instead.
begin;

-- ---------------------------------------------------------------------------
-- Helper: private.mfa_ok() as database role p_role (NULL = stay postgres,
-- i.e. direct SQL / cron) with request.jwt.claims = p_claims (raw text, so
-- malformed JSON can be passed; '' = no claims). Restores role and claims.
-- ---------------------------------------------------------------------------
create function pg_temp.mfa_ok_as(p_role text, p_claims text)
returns boolean
language plpgsql
as $$
declare
  v boolean;
begin
  perform set_config('request.jwt.claims', coalesce(p_claims, ''), true);
  if p_role is not null then
    perform set_config('role', p_role, true);
  end if;
  v := private.mfa_ok();
  reset role;
  perform set_config('request.jwt.claims', '', true);
  return v;
end;
$$;

-- Claims of a GoTrue-shaped user token. NULL arguments leave the key out.
create function pg_temp.claims(p_sub text, p_session text, p_amr jsonb, p_role text default 'authenticated')
returns text
language sql
as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'sub', p_sub, 'role', p_role, 'aal', 'aal1', 'session_id', p_session, 'amr', p_amr))::text;
$$;

-- ---------------------------------------------------------------------------
-- Fixtures: a TOTP admin with a bound and an unbound session, a second TOTP
-- admin, a viewer and an admin without TOTP, an auth user whose profile row
-- is gone, a face.
-- ---------------------------------------------------------------------------
do $$
declare
  totp_admin  uuid := gen_random_uuid();
  totp_other  uuid := gen_random_uuid();
  viewer      uuid := gen_random_uuid();
  plain_admin uuid := gen_random_uuid();
  ghost       uuid := gen_random_uuid();
  s_bound     uuid := gen_random_uuid();
  s_unbound   uuid := gen_random_uuid();
  s_viewer    uuid := gen_random_uuid();
  camera      uuid := gen_random_uuid();
  face        uuid := gen_random_uuid();
begin
  perform set_config('request.jwt.claims', '', true);

  insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data) values
    (totp_admin,totp_admin::text || '@fail-closed-test.invalid',now(),'{}'),
    (totp_other,totp_other::text || '@fail-closed-test.invalid',now(),'{}'),
    (viewer,viewer::text || '@fail-closed-test.invalid',now(),'{}'),
    (plain_admin,plain_admin::text || '@fail-closed-test.invalid',now(),'{}'),
    (ghost,ghost::text || '@fail-closed-test.invalid',now(),'{}');
  insert into public.profiles(id,email) values
    (totp_admin,totp_admin::text || '@fail-closed-test.invalid'),
    (totp_other,totp_other::text || '@fail-closed-test.invalid'),
    (viewer,viewer::text || '@fail-closed-test.invalid'),
    (plain_admin,plain_admin::text || '@fail-closed-test.invalid')
  on conflict (id) do nothing;
  update public.profiles set role='admin', totp_enabled=true where id in (totp_admin, totp_other);
  update public.profiles set role='viewer', totp_enabled=false where id=viewer;
  update public.profiles set role='admin', totp_enabled=false where id=plain_admin;
  -- The auth-user trigger created a profile for the ghost; remove it.
  delete from public.profiles where id=ghost;

  insert into auth.sessions(id,user_id,created_at,updated_at) values
    (s_bound,totp_admin,now(),now()),
    (s_unbound,totp_admin,now(),now()),
    (s_viewer,viewer,now(),now());
  insert into private.mfa_sessions(session_id,user_id,method) values (s_bound,totp_admin,'totp');

  insert into public.cameras(id,name,url,cam_type)
    values (camera,'Fail-closed fixture camera','demo://fail-closed-fixture','demo');
  insert into public.faces(id,filename,image_path,embedding,camera_id)
    values (face,'fail-closed-fixture.jpg','fixture/fail-closed.jpg',
            array_fill(1::real, array[512])::extensions.vector,camera);

  perform set_config('mongolz_test.totp_admin', totp_admin::text, true);
  perform set_config('mongolz_test.totp_other', totp_other::text, true);
  perform set_config('mongolz_test.viewer', viewer::text, true);
  perform set_config('mongolz_test.plain_admin', plain_admin::text, true);
  perform set_config('mongolz_test.ghost', ghost::text, true);
  perform set_config('mongolz_test.s_bound', s_bound::text, true);
  perform set_config('mongolz_test.s_unbound', s_unbound::text, true);
  perform set_config('mongolz_test.s_viewer', s_viewer::text, true);
  perform set_config('mongolz_test.face', face::text, true);
end;
$$;

-- ---------------------------------------------------------------------------
-- Shape: same owner, SECURITY DEFINER, STABLE, search_path and grants; every
-- policy that calls the gate is TO authenticated, and anon can execute no
-- function that calls it (so anon never reaches it).
-- ---------------------------------------------------------------------------
do $$
declare
  f record;
  offenders text[] := '{}';
begin
  if (select mfa_required and mfa_session_binding from private.security_settings where id) is not true then
    raise exception 'fixture precondition: mfa_required and mfa_session_binding must both be true';
  end if;

  select p.prosecdef, p.provolatile, pg_get_userbyid(p.proowner) as owner, p.proconfig
    into f from pg_proc p where p.oid = 'private.mfa_ok()'::regprocedure;
  if not f.prosecdef or f.provolatile <> 's' or f.owner <> 'postgres'
     or f.proconfig is distinct from array['search_path=private, public, pg_catalog'] then
    raise exception 'private.mfa_ok() lost its attributes: %', row_to_json(f);
  end if;
  select p.prosecdef, p.provolatile, pg_get_userbyid(p.proowner) as owner, p.proconfig
    into f from pg_proc p where p.oid = 'public.mfa_session_bound(uuid)'::regprocedure;
  if not f.prosecdef or f.provolatile <> 's' or f.owner <> 'postgres'
     or f.proconfig is distinct from array['search_path=private, public, pg_catalog'] then
    raise exception 'public.mfa_session_bound() lost its attributes: %', row_to_json(f);
  end if;

  if not has_function_privilege('authenticated','private.mfa_ok()','execute')
     or not has_function_privilege('service_role','private.mfa_ok()','execute') then
    raise exception 'authenticated / service_role lost EXECUTE on private.mfa_ok()';
  end if;
  if has_function_privilege('anon','private.mfa_ok()','execute') then
    raise exception 'anon can execute private.mfa_ok()';
  end if;
  if has_function_privilege('anon','public.mfa_session_bound(uuid)','execute')
     or has_function_privilege('authenticated','public.mfa_session_bound(uuid)','execute')
     or not has_function_privilege('service_role','public.mfa_session_bound(uuid)','execute') then
    raise exception 'public.mfa_session_bound() grants changed';
  end if;

  select coalesce(array_agg(format('%s.%s %s', schemaname, tablename, policyname)), '{}') into offenders
    from pg_policies
   where coalesce(qual,'') || coalesce(with_check,'') like '%mfa_ok()%'
     and roles <> '{authenticated}'::name[];
  if cardinality(offenders) > 0 then
    raise exception 'policies call mfa_ok() for roles other than authenticated: %', offenders;
  end if;
  if (select count(*) from pg_policies
       where coalesce(qual,'') || coalesce(with_check,'') like '%mfa_ok()%') < 30 then
    raise exception 'expected at least 30 policies to call private.mfa_ok() (16 public restrictive + storage.objects + 13 on 10 more tables)';
  end if;

  select coalesce(array_agg(p.oid::regprocedure::text), '{}') into offenders
    from pg_proc p
   where p.prosrc like '%private.mfa_ok()%'
     and p.oid <> 'private.mfa_ok()'::regprocedure
     and p.pronamespace <> pg_my_temp_schema()
     and has_function_privilege('anon', p.oid, 'execute');
  if cardinality(offenders) > 0 then
    raise exception 'anon can execute functions that call mfa_ok(): %', offenders;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- End-user requests (database role authenticated): every branch.
-- ---------------------------------------------------------------------------
do $$
declare
  totp_admin  text := current_setting('mongolz_test.totp_admin');
  viewer      text := current_setting('mongolz_test.viewer');
  plain_admin text := current_setting('mongolz_test.plain_admin');
  ghost       text := current_setting('mongolz_test.ghost');
  s_bound     text := current_setting('mongolz_test.s_bound');
  s_unbound   text := current_setting('mongolz_test.s_unbound');
  otp  constant jsonb := '[{"method":"otp","timestamp":1}]';
  pwd  constant jsonb := '[{"method":"password","timestamp":1}]';
  amr  jsonb;
  bad  text;
begin
  -- The app's own session: TOTP profile, amr otp, bound session.
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, otp)) is not true then
    raise exception 'refused a bound otp session of a TOTP profile';
  end if;
  -- Passkey / native-MFA shapes and the RFC 8176 string form, bound.
  foreach amr in array array['["otp"]','[{"method":"password"},{"method":"totp"}]','[{"method":"mfa/webauthn"}]']::jsonb[] loop
    if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, amr)) is not true then
      raise exception 'refused bound session with amr %', amr;
    end if;
  end loop;

  -- Claims absent, not JSON, not an object.
  foreach bad in array array['', 'not-json', '{"role":', '[]', '"authenticated"', 'null', '42'] loop
    if pg_temp.mfa_ok_as('authenticated', bad) is not false then
      raise exception 'accepted an end-user request with claims %', quote_literal(bad);
    end if;
  end loop;

  -- No sub / sub not a uuid (with otherwise perfect claims).
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(null, s_bound, otp)) is not false then
    raise exception 'accepted claims without sub';
  end if;
  foreach bad in array array['', 'not-a-uuid', '42'] loop
    if pg_temp.mfa_ok_as('authenticated',
         jsonb_build_object('role','authenticated','sub',bad,'session_id',s_bound,'amr',otp)::text) is not false then
      raise exception 'accepted sub %', quote_literal(bad);
    end if;
  end loop;
  if pg_temp.mfa_ok_as('authenticated',
       jsonb_build_object('role','authenticated','sub',42,'session_id',s_bound,'amr',otp)::text) is not false then
    raise exception 'accepted a numeric sub';
  end if;

  -- A sub without a profile row.
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(ghost, null, otp)) is not false then
    raise exception 'accepted a user whose profile row is gone';
  end if;

  -- Profiles without TOTP: true whatever the token proves (policy).
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(viewer, null, null)) is not true
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(viewer, current_setting('mongolz_test.s_viewer'), pwd)) is not true
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(plain_admin, null, '[]')) is not true then
    raise exception 'refused a profile without TOTP';
  end if;

  -- TOTP profile, bound session, amr absent / not an array / empty / unreadable.
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, null)) is not false then
    raise exception 'accepted a TOTP token without amr';
  end if;
  foreach amr in array array['"otp"','{"method":"otp"}','42','[]',
                             '[{}]','[42]','[null]','[{"method":5}]','[{"method":""}]','[""]',
                             '[{"method":"otp"},{}]','[{"method":"otp"},{"method":null}]']::jsonb[] loop
    if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, amr)) is not false then
      raise exception 'accepted a bound TOTP token with amr %', amr;
    end if;
  end loop;
  if pg_temp.mfa_ok_as('authenticated',
       jsonb_build_object('role','authenticated','sub',totp_admin,'session_id',s_bound,'amr',null)::text) is not false then
    raise exception 'accepted amr: null';
  end if;

  -- Nothing but password: refused, bound or not (unchanged).
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, pwd)) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, '["password"]')) is not false then
    raise exception 'accepted a password-only token of a TOTP profile';
  end if;

  -- session_id absent / empty / not a uuid / unbound / bound to someone else.
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, null, otp)) is not false then
    raise exception 'accepted a TOTP token without session_id';
  end if;
  foreach bad in array array['', 'not-a-uuid'] loop
    if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, bad, otp)) is not false then
      raise exception 'accepted session_id %', quote_literal(bad);
    end if;
  end loop;
  if pg_temp.mfa_ok_as('authenticated',
       jsonb_build_object('role','authenticated','sub',totp_admin,'session_id',42,'amr',otp)::text) is not false then
    raise exception 'accepted a numeric session_id';
  end if;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, otp)) is not false then
    raise exception 'accepted an unbound session';
  end if;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, gen_random_uuid()::text, otp)) is not false then
    raise exception 'accepted a session id that does not exist';
  end if;
  if pg_temp.mfa_ok_as('authenticated',
       pg_temp.claims(current_setting('mongolz_test.totp_other'), s_bound, otp)) is not false then
    raise exception 'accepted a session bound to another user';
  end if;

  -- Running as authenticated, the claims' role is not trusted.
  if pg_temp.mfa_ok_as('authenticated', '{"role":"service_role"}') is not false
     or pg_temp.mfa_ok_as('authenticated', '{"role":"supabase_admin"}') is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, null, otp, 'service_role')) is not false then
    raise exception 'an authenticated request was trusted on a service_role claim';
  end if;
  -- ...but a user without TOTP is still judged on the profile.
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(viewer, null, null, 'anon')) is not true then
    raise exception 'refused a no-TOTP user whose claims carry another role';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- The claims alone make a request an end-user one: claims role authenticated
-- is judged strictly even when the statement runs as postgres / service_role.
-- ---------------------------------------------------------------------------
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  s_bound    text := current_setting('mongolz_test.s_bound');
begin
  if pg_temp.mfa_ok_as(null, pg_temp.claims(totp_admin, null, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as('service_role', pg_temp.claims(totp_admin, null, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as(null, pg_temp.claims(totp_admin, s_bound, '[]')) is not false
     or pg_temp.mfa_ok_as(null, pg_temp.claims(null, null, null)) is not false then
    raise exception 'claims role authenticated escaped the strict path';
  end if;
  if pg_temp.mfa_ok_as(null, pg_temp.claims(totp_admin, s_bound, '[{"method":"otp"}]')) is not true then
    raise exception 'a bound session was refused outside the authenticated role';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Internal callers keep the previous answers.
-- ---------------------------------------------------------------------------
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  s_bound    text := current_setting('mongolz_test.s_bound');
  s_unbound  text := current_setting('mongolz_test.s_unbound');
begin
  -- Direct SQL / pg_cron / migrations: no claims.
  if pg_temp.mfa_ok_as(null, '') is not true then raise exception 'refused claim-less postgres'; end if;
  -- Server code: service_role (claims and role), with or without claims.
  if pg_temp.mfa_ok_as('service_role', '{"role":"service_role"}') is not true
     or pg_temp.mfa_ok_as('service_role', '') is not true
     or pg_temp.mfa_ok_as(null, '{"role":"service_role"}') is not true
     or pg_temp.mfa_ok_as(null, '{"role":"supabase_admin"}') is not true then
    raise exception 'refused a server role';
  end if;
  -- anon: an anon key carries no sub -> true, as before. (anon itself cannot
  -- execute mfa_ok(); asserted with has_function_privilege above.)
  if pg_temp.mfa_ok_as(null, '{"role":"anon"}') is not true
     or pg_temp.mfa_ok_as('service_role', '{"role":"anon","iss":"supabase"}') is not true then
    raise exception 'anon claims changed verdict';
  end if;
  -- Hand-built claims that do not claim to be a user keep the old
  -- "cannot determine -> allow" answers outside the authenticated role, and
  -- the old refusals: password-only and unbound.
  if pg_temp.mfa_ok_as(null, 'not-json') is not true
     or pg_temp.mfa_ok_as(null, '[]') is not true
     or pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'amr','[{"method":"otp"}]'::jsonb)::text) is not true
     or pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_bound)::text) is not true then
    raise exception 'internal callers lost a previous "allow"';
  end if;
  if pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_bound,'amr','[{"method":"password"}]'::jsonb)::text) is not false
     or pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_unbound,'amr','[{"method":"otp"}]'::jsonb)::text) is not false then
    raise exception 'internal callers lost a previous refusal';
  end if;
  -- The internal halves of branches (d), (e) and (g): "cannot determine"
  -- still allows a caller outside the authenticated role.
  if pg_temp.mfa_ok_as(null, jsonb_build_object('sub','not-a-uuid','amr','[{"method":"otp"}]'::jsonb)::text) is not true then
    raise exception 'internal caller: non-uuid sub no longer allowed';
  end if;
  if pg_temp.mfa_ok_as(null, jsonb_build_object('sub',current_setting('mongolz_test.ghost'),'amr','[{"method":"otp"}]'::jsonb)::text) is not true then
    raise exception 'internal caller: sub without profile no longer allowed';
  end if;
  if pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id','not-a-uuid','amr','[{"method":"otp"}]'::jsonb)::text) is not true then
    raise exception 'internal caller: non-uuid session_id no longer allowed';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Kill switches: unchanged semantics; the strict checks stay armed under the
-- binding-only switch.
-- ---------------------------------------------------------------------------
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  s_unbound  text := current_setting('mongolz_test.s_unbound');
begin
  update private.security_settings set mfa_required = false where id;
  if pg_temp.mfa_ok_as('authenticated', '') is not true
     or pg_temp.mfa_ok_as('authenticated', 'not-json') is not true
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, null, '[{"method":"password"}]')) is not true then
    raise exception 'mfa_required = false did not open the gate';
  end if;
  if public.mfa_session_bound(s_unbound::uuid) is not true then
    raise exception 'mfa_session_bound ignored mfa_required = false';
  end if;
  update private.security_settings set mfa_required = true where id;

  update private.security_settings set mfa_session_binding = false where id;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"otp"}]')) is not true
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, null, '[{"method":"otp"}]')) is not true then
    raise exception 'mfa_session_binding = false did not skip the binding branch';
  end if;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"password"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, null)) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[]')) is not false
     or pg_temp.mfa_ok_as('authenticated', '') is not false then
    raise exception 'the binding-only switch disarmed the claim / amr checks';
  end if;
  if public.mfa_session_bound(s_unbound::uuid) is not true then
    raise exception 'mfa_session_bound ignored mfa_session_binding = false';
  end if;
  update private.security_settings set mfa_session_binding = true where id;

  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"otp"}]')) is not false
     or public.mfa_session_bound(s_unbound::uuid) is not false then
    raise exception 'did not re-arm after the kill switches';
  end if;

end;
$$;

-- A missing settings row disarms nothing (as before).
savepoint settings_row;
delete from private.security_settings;
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  s_unbound  text := current_setting('mongolz_test.s_unbound');
begin
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', '') is not false
     or public.mfa_session_bound(s_unbound::uuid) is not false then
    raise exception 'a missing settings row opened the gate';
  end if;
end;
$$;
rollback to savepoint settings_row;

-- ---------------------------------------------------------------------------
-- Settings that cannot be read: an end user gets the secure defaults (both
-- switches on), internal callers are allowed as before, and the two switches
-- are read independently.
-- ---------------------------------------------------------------------------
savepoint settings_unreadable;
alter table private.security_settings rename to security_settings_unreadable;
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  viewer     text := current_setting('mongolz_test.viewer');
  s_bound    text := current_setting('mongolz_test.s_bound');
  s_unbound  text := current_setting('mongolz_test.s_unbound');
begin
  update private.security_settings_unreadable set mfa_required = false, mfa_session_binding = false;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, '[{"method":"otp"}]')) is not true then
    raise exception 'unreadable settings: refused a bound session';
  end if;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(viewer, null, null)) is not true then
    raise exception 'unreadable settings: refused a profile without TOTP';
  end if;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, null, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, '[{"method":"password"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', '') is not false then
    raise exception 'unreadable settings opened the gate for an end user';
  end if;
  if pg_temp.mfa_ok_as(null, '') is not true
     or pg_temp.mfa_ok_as('service_role', '{"role":"service_role"}') is not true
     or pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_unbound,'amr','[{"method":"password"}]'::jsonb)::text) is not true then
    raise exception 'unreadable settings: internal callers are no longer allowed (previous behaviour)';
  end if;
  -- The web's question gets the same answer as the data tier.
  if public.mfa_session_bound(s_unbound::uuid) is not false
     or public.mfa_session_bound(s_bound::uuid) is not true then
    raise exception 'unreadable settings: mfa_session_bound disagrees with mfa_ok()';
  end if;
end;
$$;
rollback to savepoint settings_unreadable;

-- One switch column gone: the other one still works, the missing one counts
-- as on.
savepoint settings_column;
alter table private.security_settings drop column mfa_session_binding;
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  s_bound    text := current_setting('mongolz_test.s_bound');
  s_unbound  text := current_setting('mongolz_test.s_unbound');
begin
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, '[{"method":"otp"}]')) is not true then
    raise exception 'missing mfa_session_binding column: binding not enforced as the default';
  end if;
  if public.mfa_session_bound(s_unbound::uuid) is not false then
    raise exception 'missing mfa_session_binding column: mfa_session_bound reports an unbound session as bound';
  end if;
  -- An internal caller keeps the previous "allow" when the switch is unreadable.
  if pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_unbound,'amr','[{"method":"otp"}]'::jsonb)::text) is not true then
    raise exception 'missing mfa_session_binding column: internal caller no longer allowed (previous behaviour)';
  end if;
  update private.security_settings set mfa_required = false where id;
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_unbound, '[{"method":"otp"}]')) is not true
     or public.mfa_session_bound(s_unbound::uuid) is not true then
    raise exception 'mfa_required = false no longer works when the other switch column is gone';
  end if;
end;
$$;
rollback to savepoint settings_column;

-- ---------------------------------------------------------------------------
-- Exceptions: the binding lookup and the profile lookup failing.
-- ---------------------------------------------------------------------------
savepoint binding_table;
alter table private.mfa_sessions rename to mfa_sessions_unreadable;
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  s_bound    text := current_setting('mongolz_test.s_bound');
begin
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, '[{"method":"otp"}]')) is not false then
    raise exception 'a failing binding lookup let an end user through';
  end if;
  if pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_bound,'amr','[{"method":"otp"}]'::jsonb)::text) is not true then
    raise exception 'a failing binding lookup changed the internal verdict (previously allow)';
  end if;
end;
$$;
rollback to savepoint binding_table;

savepoint profile_column;
alter table public.profiles rename column totp_enabled to totp_enabled_unreadable;
do $$
declare
  totp_admin text := current_setting('mongolz_test.totp_admin');
  viewer     text := current_setting('mongolz_test.viewer');
  s_bound    text := current_setting('mongolz_test.s_bound');
  raised     boolean := false;
begin
  if pg_temp.mfa_ok_as('authenticated', pg_temp.claims(totp_admin, s_bound, '[{"method":"otp"}]')) is not false
     or pg_temp.mfa_ok_as('authenticated', pg_temp.claims(viewer, null, null)) is not false then
    raise exception 'a failing profile lookup let an end user through';
  end if;
  -- Internal callers see the error, as before (the old function had no
  -- handler there either).
  begin
    perform pg_temp.mfa_ok_as(null, jsonb_build_object('sub',totp_admin,'session_id',s_bound,'amr','[{"method":"otp"}]'::jsonb)::text);
  exception when undefined_column then raised := true;
  end;
  if not raised then raise exception 'a failing profile lookup was swallowed for an internal caller'; end if;
  -- ...and claim-less internal callers never get that far.
  if pg_temp.mfa_ok_as(null, '') is not true then raise exception 'claim-less postgres refused'; end if;
end;
$$;
rollback to savepoint profile_column;

-- ---------------------------------------------------------------------------
-- End to end: RLS on faces, a gated SECURITY DEFINER RPC and the diagnostic
-- as `authenticated`; the cron's service-role call of a gated RPC.
-- ---------------------------------------------------------------------------
do $$
declare
  totp_admin  text := current_setting('mongolz_test.totp_admin');
  plain_admin text := current_setting('mongolz_test.plain_admin');
  s_bound     text := current_setting('mongolz_test.s_bound');
  face        uuid := current_setting('mongolz_test.face')::uuid;
  seen_bound bigint;
  seen_nosid bigint;
  seen_none  bigint;
  seen_plain bigint;
  status_bound jsonb;
  status_nosid jsonb;
  health_rows  bigint;
  refused      boolean := false;
  refused_srv  boolean := false;
  msg          text;
begin
  perform set_config('request.jwt.claims', pg_temp.claims(totp_admin, s_bound, '[{"method":"otp"}]'), true);
  set local role authenticated;
  select count(*) into seen_bound from public.faces where id = face;
  select public.mfa_status() into status_bound;
  select count(*) into health_rows from public.camera_health();
  reset role;

  perform set_config('request.jwt.claims', pg_temp.claims(totp_admin, null, '[{"method":"otp"}]'), true);
  set local role authenticated;
  select count(*) into seen_nosid from public.faces where id = face;
  select public.mfa_status() into status_nosid;
  begin
    perform * from public.camera_health();
  exception when insufficient_privilege then
    get stacked diagnostics msg = message_text;
    refused := msg like '%second factor required%';
  end;
  reset role;

  perform set_config('request.jwt.claims', '', true);
  set local role authenticated;
  select count(*) into seen_none from public.faces where id = face;
  reset role;

  -- Inside a gated SECURITY DEFINER RPC (current_user = owner) the request
  -- is still judged by its database role: claims that say service_role do
  -- not make an `authenticated` request internal.
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  set local role authenticated;
  begin
    perform * from public.camera_health();
  exception when insufficient_privilege then
    get stacked diagnostics msg = message_text;
    refused_srv := msg like '%second factor required%';
  end;
  reset role;

  -- faces are admin-only; an admin without TOTP and with a bare token.
  perform set_config('request.jwt.claims', pg_temp.claims(plain_admin, null, null), true);
  set local role authenticated;
  select count(*) into seen_plain from public.faces where id = face;
  reset role;
  perform set_config('request.jwt.claims', '', true);

  if seen_bound <> 1 then raise exception 'RLS hid the face from a bound TOTP session (saw %)', seen_bound; end if;
  if seen_nosid <> 0 then raise exception 'RLS showed the face to a TOTP token without session_id (saw %)', seen_nosid; end if;
  if seen_none <> 0 then raise exception 'RLS showed the face to a claim-less authenticated request (saw %)', seen_none; end if;
  if seen_plain <> 1 then raise exception 'RLS hid the face from an admin without TOTP (saw %)', seen_plain; end if;
  if health_rows < 1 then raise exception 'camera_health() returned nothing to a bound TOTP admin'; end if;
  if not refused then raise exception 'camera_health() did not refuse a TOTP token without session_id'; end if;
  if not refused_srv then raise exception 'camera_health() trusted service_role claims on an authenticated request'; end if;
  if (status_bound->>'mfa_ok')::boolean is not true
     or (status_nosid->>'mfa_ok')::boolean is not false
     or (status_nosid->>'session_id_present')::boolean is not false then
    raise exception 'mfa_status misreports: bound % / no session_id %', status_bound, status_nosid;
  end if;

  -- app/api/cron/anomaly-sweep: service_role calls camera_anomaly_scores().
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  set local role service_role;
  perform count(*) from public.camera_anomaly_scores(24, 28);
  reset role;
  perform set_config('request.jwt.claims', '', true);
end;
$$;

do $$ begin raise notice 'mfa_ok fail-closed SQL: shape, end-user branches, internal callers, kill switches, unreadable settings, exceptions, RLS/RPC end to end passed'; end $$;
rollback;
