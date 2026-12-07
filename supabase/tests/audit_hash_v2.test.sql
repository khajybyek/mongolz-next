-- Run against an isolated local database with all migrations applied
-- (`npm run test:sql`). Exercises 20261207120000:
--   * audit_log.subject_id / hash_version; the trigger hashes every new row
--     as version 2 (private.audit_row_hash_v2) whatever the inserter sends;
--   * the version 2 encoding: a known answer computed outside PostgreSQL, and
--     the '|' ambiguity — identical under the version 1 formula, distinct
--     under version 2;
--   * verify_audit_chain() checks version 1 history and version 2 rows each by
--     its own version, and reports tampering with any version 2 column,
--     subject_id included (the same edits on a version 1 row pass the row's
--     own version 1 check; since 20261207140000 the seal reports them —
--     supabase/tests/audit_v1_seal.test.sql has the full set), and
--     a version 2 row spliced into an id gap or appended with a forged link;
--   * stale jobs whose ledger rows carry no subject_id are failed, not left
--     queued for ever;
--   * claim_reveal_job() matches ledger rows by subject_id, never by detail;
--   * browser roles cannot write audit_log, and no SQL function lets them
--     name a subject or write a REVEAL_* row.
-- anon/authenticated are only ever refused at the TABLE privilege check here;
-- function grants are read with has_function_privilege (a refused FUNCTION
-- call by a supautils hint role crashes the backend). Everything runs in one
-- transaction and rolls back.
begin;

-- ---------------------------------------------------------------------------
-- 1. Shape, grants and writers
-- ---------------------------------------------------------------------------
do $$
declare
  r text;
  p text;
  offenders text[] := '{}';
  refused boolean := false;
  fn text;
begin
  perform set_config('request.jwt.claims', '', true);

  if (select format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull::text
        from pg_attribute a
       where a.attrelid = 'public.audit_log'::regclass and a.attname = 'subject_id' and not a.attisdropped)
     is distinct from 'uuid:false' then
    raise exception 'audit_log.subject_id is not a nullable uuid';
  end if;
  if (select format_type(a.atttypid, a.atttypmod) || ':' || a.attnotnull::text || ':' || pg_get_expr(d.adbin, d.adrelid)
        from pg_attribute a
        left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
       where a.attrelid = 'public.audit_log'::regclass and a.attname = 'hash_version' and not a.attisdropped)
     is distinct from 'smallint:true:1' then
    raise exception 'audit_log.hash_version is not smallint NOT NULL DEFAULT 1';
  end if;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.audit_log'::regclass and conname = 'audit_log_hash_version_known'
                    and contype = 'c' and convalidated) then
    raise exception 'hash_version CHECK constraint missing';
  end if;
  if (select pg_get_indexdef(i.indexrelid) from pg_index i
       where i.indexrelid = 'public.audit_log_action_subject_idx'::regclass)
     not like '%(action, subject_id) WHERE (subject_id IS NOT NULL)' then
    raise exception 'audit_log_action_subject_idx is not the partial (action, subject_id) index';
  end if;

  -- A browser token holds no write privilege on the ledger at all, and anon
  -- cannot even read it (its read used to crash the backend through the RLS
  -- policy's private.is_admin_or_auditor() call).
  foreach r in array array['anon','authenticated'] loop
    -- MAINTAIN (PostgreSQL 17) would allow LOCK TABLE ... ACCESS EXCLUSIVE,
    -- stalling every audited write and the reveal claim.
    foreach p in array array['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN'] loop
      if has_table_privilege(r, 'public.audit_log', p) then
        offenders := offenders || format('%s:%s', r, p);
      end if;
    end loop;
  end loop;
  if has_table_privilege('anon', 'public.audit_log', 'SELECT') then
    offenders := offenders || 'anon:SELECT'::text;
  end if;
  if cardinality(offenders) > 0 then
    raise exception 'browser roles hold privileges on audit_log: %', offenders;
  end if;
  if not has_table_privilege('authenticated', 'public.audit_log', 'SELECT')
     or not has_table_privilege('service_role', 'public.audit_log', 'INSERT') then
    raise exception 'audit_log lost the authenticated read or the service-role insert';
  end if;
  -- ...and no permissive policy would let one in if a grant came back.
  if exists (select 1 from pg_policy
              where polrelid = 'public.audit_log'::regclass and polpermissive
                and polcmd in ('a', 'w', 'd', '*')) then
    raise exception 'audit_log has a permissive write policy';
  end if;
  -- End to end: an admin's browser token cannot plant a ledger row.
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', gen_random_uuid()::text, 'role', 'authenticated', 'amr', jsonb_build_array(jsonb_build_object('method','otp')))::text,
    true);
  begin
    set local role authenticated;
    insert into public.audit_log(action, detail, user_id, subject_id)
      values ('REVEAL_REQUEST', 'forged', gen_random_uuid(), gen_random_uuid());
  exception when insufficient_privilege then refused := true;
  end;
  reset role;
  perform set_config('request.jwt.claims', '', true);
  if not refused then raise exception 'authenticated inserted an audit_log row'; end if;

  -- The encoder and the verifier stay server-side.
  fn := 'private.audit_row_hash_v2(text,bigint,text,text,uuid,text,inet,timestamptz,uuid)';
  if has_function_privilege('anon', fn, 'execute')
     or has_function_privilege('authenticated', fn, 'execute')
     or has_function_privilege('anon', 'public.verify_audit_chain()', 'execute')
     or has_function_privilege('authenticated', 'public.verify_audit_chain()', 'execute')
     or has_function_privilege('anon', 'public.audit_chain_head()', 'execute')
     or has_function_privilege('authenticated', 'public.audit_chain_head()', 'execute') then
    raise exception 'audit hash functions exposed to a browser role';
  end if;
  -- verify_audit_chain() runs as its caller: the service role needs the encoder.
  if not has_function_privilege('service_role', fn, 'execute')
     or not has_function_privilege('service_role', 'public.verify_audit_chain()', 'execute') then
    raise exception 'service role cannot verify version 2 rows';
  end if;

  -- SQL functions that write the ledger (SECURITY DEFINER, some callable by
  -- authenticated) write literal actions and never name a subject.
  select string_agg(p.oid::regprocedure::text, ', ') into fn
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname in ('public', 'private')
     and p.prosrc ~* 'insert\s+into\s+(public\.)?audit_log'
     and (p.prosrc ~* 'subject_id' or p.prosrc ~ 'REVEAL_');
  if fn is not null then
    raise exception 'SQL functions can write subject/REVEAL ledger rows: %', fn;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. The version 2 encoding
-- ---------------------------------------------------------------------------
do $$
declare
  u uuid := '11111111-1111-4111-8111-111111111111';
  prev text := repeat('ab', 32);
  ts timestamptz := '2026-12-07 01:02:03.456789+00';
  v1_a text;
  v1_b text;
begin
  -- Known answers, computed with Python's hashlib from the documented rule
  -- F(NULL) = '-', F(s) = <octet length>:<s> — no PostgreSQL involved.
  if private.audit_row_hash_v2(
       prev, 42, 'REVEAL_REQUEST', 'job 33333333-3333-4333-8333-333333333333 · naïve | 漢字',
       u, 'a|b@example.test', '203.0.113.7', ts, '33333333-3333-4333-8333-333333333333')
     <> 'd786d072d4af3adb00da9d07a555a93df6d57613c13d585103ac42863594727e' then
    raise exception 'version 2 encoding drifted from its specification (multi-byte, all fields)';
  end if;
  -- NULLs, an empty string, and created_at given in another zone (the hash
  -- formats it in UTC whatever the session says).
  perform set_config('TimeZone', 'Asia/Seoul', true);
  if private.audit_row_hash_v2(
       repeat('0', 64), 1, 'LOGIN', null, null, '', null, '2026-12-07 10:02:03+09', null)
     <> 'cc091a65836cd14a5498f5b19d21728ffdf5b0562e6290bb117383d8a51d6b25' then
    raise exception 'version 2 encoding depends on the session time zone, or NULL/empty handling drifted';
  end if;
  perform set_config('TimeZone', 'UTC', true);

  -- The ambiguity of version 1 (documented, not fixable for history):
  -- detail 'p|U', no user, e-mail 'E'  ==  detail 'p', user U, e-mail '|E'.
  v1_a := encode(extensions.digest(concat_ws('|', prev, 'NOTE', 'p|' || u::text, '', 'E', ts::text), 'sha256'), 'hex');
  v1_b := encode(extensions.digest(concat_ws('|', prev, 'NOTE', 'p', u::text, '|E', ts::text), 'sha256'), 'hex');
  if v1_a is distinct from v1_b then
    raise exception 'fixture: the version 1 formula was expected to collide';
  end if;
  -- Version 2 tells them apart...
  if private.audit_row_hash_v2(prev, 7, 'NOTE', 'p|' || u::text, null, 'E', null, ts, null)
     = private.audit_row_hash_v2(prev, 7, 'NOTE', 'p', u, '|E', null, ts, null) then
    raise exception 'version 2 still lets a ''|'' re-attribute a row';
  end if;
  -- ...and NULL from '' in every nullable text field, and adjacent fields.
  if private.audit_row_hash_v2(prev, 7, 'NOTE', null, null, null, null, ts, null)
     = private.audit_row_hash_v2(prev, 7, 'NOTE', '', null, null, null, ts, null)
     or private.audit_row_hash_v2(prev, 7, 'NOTE', 'x', null, null, null, ts, null)
     = private.audit_row_hash_v2(prev, 7, 'NOTE', null, null, 'x', null, ts, null)
     or private.audit_row_hash_v2(prev, 7, 'NOTE', 'x', null, null, null, ts, null)
     = private.audit_row_hash_v2(prev, 7, 'NOTEx', null, null, null, null, ts, null)
     or private.audit_row_hash_v2(prev, 7, 'NOTE', null, null, null, null, ts, null)
     = private.audit_row_hash_v2(prev, 7, 'NOTE', null, null, null, null, ts, u) then
    raise exception 'version 2 confuses NULL, empty or neighbouring fields';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. claim_reveal_job(): ledger rows by subject_id, never by detail
-- ---------------------------------------------------------------------------
do $$
declare
  admin_a uuid := gen_random_uuid();
  admin_b uuid := gen_random_uuid();
  recording uuid := gen_random_uuid();
  suspect uuid := gen_random_uuid();
  prefix_job uuid := gen_random_uuid();
  subject_job uuid := gen_random_uuid();
  request_job uuid := gen_random_uuid();
  scope jsonb;
  embedding extensions.vector := array_fill(0::real, array[512])::extensions.vector;
begin
  perform set_config('request.jwt.claims', '', true);
  insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data) values
    (admin_a,admin_a::text || '@audit-v2-test.invalid',now(),'{}'),
    (admin_b,admin_b::text || '@audit-v2-test.invalid',now(),'{}');
  insert into public.profiles(id,email) values
    (admin_a,admin_a::text || '@audit-v2-test.invalid'),
    (admin_b,admin_b::text || '@audit-v2-test.invalid')
  on conflict (id) do nothing;
  update public.profiles set role='admin', reveal_level=0 where id in (admin_a, admin_b);
  insert into public.recordings(id,filename,storage_path,duration_sec) values
    (recording,'audit-v2.mp4','audit-v2.enc',12.5);
  insert into public.suspects(id,name,image_path,embedding) values
    (suspect,'Audit v2 subject','audit-v2.jpg',embedding);
  scope := jsonb_build_object(
    'version',1,
    'recording',jsonb_build_object('id',recording::text,'filename','audit-v2.mp4','duration_sec',12.5),
    'method','suspect',
    'targets',jsonb_build_array(jsonb_build_object('id',suspect::text,'label','Audit v2 subject')),
    'threshold',0.45,
    'start_sec',null,
    'end_sec',null
  );
  insert into public.reveal_jobs(
    id,recording_id,method,suspect_id,query_embedding,requested_by,approved_by,
    approved_at,status,reason,request_scope,reveal_level
  ) values
    (prefix_job,recording,'suspect',suspect,embedding,admin_a,admin_b,
     now(),'queued','Second admin approved the prefix-only job',scope,0),
    (subject_job,recording,'suspect',suspect,embedding,admin_a,admin_b,
     now(),'queued','Second admin approved the subject job',scope,0),
    (request_job,recording,'suspect',suspect,embedding,admin_a,admin_b,
     now(),'queued','Second admin approved the requester-side job',scope,0);

  -- The 20261206120000 format, without subject_id: the old claim accepted
  -- these rows; this one does not.
  insert into public.audit_log(action,detail,user_id) values
    ('REVEAL_REQUEST','job ' || prefix_job::text || ' · recording=x · awaiting 4-eyes approval',admin_a),
    ('REVEAL_APPROVE','job ' || prefix_job::text || ' · requested_by=x → approved for durable processing',admin_b);
  if public.claim_reveal_job(prefix_job) is not null then
    raise exception 'a job was claimed on ledger rows matched only by their detail prefix';
  end if;

  -- subject_id naming the job, but by the wrong person, of the wrong action,
  -- or naming another job: none counts.
  insert into public.audit_log(action,detail,user_id,subject_id) values
    ('REVEAL_REQUEST','request',admin_b,subject_job),
    ('REVEAL_APPROVE','approve',admin_a,subject_job),
    ('REVEAL_REQUEST_ABORTED','request',admin_a,subject_job),
    ('REVEAL_APPROVE_ABORTED','approve',admin_b,subject_job),
    ('REVEAL_REQUEST','request',admin_a,prefix_job),
    ('REVEAL_APPROVE','job ' || subject_job::text || ' · approve',admin_b,gen_random_uuid());
  if public.claim_reveal_job(subject_job) is not null then
    raise exception 'a job was claimed on ledger rows that do not name it as subject';
  end if;
  -- prefix_job now has a subject REVEAL_REQUEST but still no subject REVEAL_APPROVE.
  if public.claim_reveal_job(prefix_job) is not null then
    raise exception 'a job was claimed without a subject REVEAL_APPROVE row';
  end if;
  if (select count(*) from public.reveal_jobs
       where id in (prefix_job, subject_job) and status = 'queued' and worker_attempts = 0) <> 2 then
    raise exception 'an unclaimable job changed state';
  end if;

  -- The requester's side on its own: a correct REVEAL_APPROVE is present, so
  -- only the REVEAL_REQUEST checks decide. A REVEAL_REQUEST by the approver
  -- (not the requester) and a request-shaped row of another action do not
  -- count; the requester's own REVEAL_REQUEST does.
  insert into public.audit_log(action,detail,user_id,subject_id) values
    ('REVEAL_APPROVE','approve',admin_b,request_job),
    ('REVEAL_REQUEST','request by the wrong admin',admin_b,request_job),
    ('REVEAL_REQUEST_ABORTED','request row of the wrong action',admin_a,request_job);
  if public.claim_reveal_job(request_job) is not null then
    raise exception '4-eyes job claimed without the REQUESTER''s REVEAL_REQUEST row';
  end if;
  insert into public.audit_log(action,detail,user_id,subject_id) values
    ('REVEAL_REQUEST','request',admin_a,request_job);
  if public.claim_reveal_job(request_job) is null then
    raise exception 'job with the requester''s REVEAL_REQUEST and the approver''s REVEAL_APPROVE not claimable';
  end if;

  -- The right rows, with detail that does not even mention the job: the
  -- claim reads subject_id, not prose.
  insert into public.audit_log(action,detail,user_id,subject_id) values
    ('REVEAL_REQUEST','free text',admin_a,subject_job),
    ('REVEAL_APPROVE','free text',admin_b,subject_job);
  if public.claim_reveal_job(subject_job) is null then
    raise exception 'a job with subject ledger rows by requester and approver was not claimable';
  end if;
  if (select status from public.reveal_jobs where id = subject_job) <> 'processing' then
    raise exception 'the claimed job is not processing';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3b. Jobs whose ledger rows carry no subject_id are failed, not left queued
--     (private.fail_reveal_jobs_without_subject_ledger(), called once by the
--     migration; postgres only)
-- ---------------------------------------------------------------------------
do $$
declare
  admin_a uuid := gen_random_uuid();
  admin_b uuid := gen_random_uuid();
  recording uuid := gen_random_uuid();
  suspect uuid := gen_random_uuid();
  old_pending uuid := gen_random_uuid();   -- old-web REVEAL_REQUEST, awaiting approval
  old_queued uuid := gen_random_uuid();    -- old-web rows, approved
  half_queued uuid := gen_random_uuid();   -- subject request, old-web approval
  wrong_pending uuid := gen_random_uuid(); -- subject request by the wrong admin
  new_pending uuid := gen_random_uuid();   -- new-web request
  new_queued uuid := gen_random_uuid();    -- new-web request + approval
  old_processing uuid := gen_random_uuid();-- left to its lease
  mine uuid[];
  failed uuid[];
  fn text := 'private.fail_reveal_jobs_without_subject_ledger()';
  scope jsonb;
  embedding extensions.vector := array_fill(0::real, array[512])::extensions.vector;
begin
  perform set_config('request.jwt.claims', '', true);
  if has_function_privilege('anon', fn, 'execute')
     or has_function_privilege('authenticated', fn, 'execute')
     or has_function_privilege('service_role', fn, 'execute') then
    raise exception '% is executable by an API role', fn;
  end if;

  insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data) values
    (admin_a,admin_a::text || '@audit-v2-stale.invalid',now(),'{}'),
    (admin_b,admin_b::text || '@audit-v2-stale.invalid',now(),'{}');
  insert into public.profiles(id,email) values
    (admin_a,admin_a::text || '@audit-v2-stale.invalid'),
    (admin_b,admin_b::text || '@audit-v2-stale.invalid')
  on conflict (id) do nothing;
  update public.profiles set role='admin', reveal_level=0 where id in (admin_a, admin_b);
  insert into public.recordings(id,filename,storage_path,duration_sec) values
    (recording,'audit-v2-stale.mp4','audit-v2-stale.enc',12.5);
  insert into public.suspects(id,name,image_path,embedding) values
    (suspect,'Audit v2 stale subject','audit-v2-stale.jpg',embedding);
  scope := jsonb_build_object(
    'version',1,
    'recording',jsonb_build_object('id',recording::text,'filename','audit-v2-stale.mp4','duration_sec',12.5),
    'method','suspect',
    'targets',jsonb_build_array(jsonb_build_object('id',suspect::text,'label','Audit v2 stale subject')),
    'threshold',0.45,
    'start_sec',null,
    'end_sec',null
  );
  insert into public.reveal_jobs(
    id,recording_id,method,suspect_id,query_embedding,requested_by,approved_by,
    approved_at,status,reason,request_scope,reveal_level
  ) values
    (old_pending,recording,'suspect',suspect,embedding,admin_a,null,null,'pending_approval','Old web request awaiting approval',scope,0),
    (old_queued,recording,'suspect',suspect,embedding,admin_a,admin_b,now(),'queued','Old web request already approved',scope,0),
    (half_queued,recording,'suspect',suspect,embedding,admin_a,admin_b,now(),'queued','New request approved by the old web',scope,0),
    (wrong_pending,recording,'suspect',suspect,embedding,admin_a,null,null,'pending_approval','Request row written by the wrong admin',scope,0),
    (new_pending,recording,'suspect',suspect,embedding,admin_a,null,null,'pending_approval','New web request awaiting approval',scope,0),
    (new_queued,recording,'suspect',suspect,embedding,admin_a,admin_b,now(),'queued','New web request approved by the new web',scope,0),
    (old_processing,recording,'suspect',suspect,embedding,admin_a,admin_b,now(),'processing','Old web job already processing',scope,0);
  mine := array[old_pending, old_queued, half_queued, wrong_pending, new_pending, new_queued, old_processing];

  insert into public.audit_log(action,detail,user_id,subject_id) values
    ('REVEAL_REQUEST','recording=x · awaiting 4-eyes approval',admin_a,null),
    ('REVEAL_REQUEST','job ' || old_queued::text || ' · request',admin_a,null),
    ('REVEAL_APPROVE','job ' || old_queued::text || ' · approve',admin_b,null),
    ('REVEAL_REQUEST','request',admin_a,half_queued),
    ('REVEAL_APPROVE','job ' || half_queued::text || ' · approve',admin_b,null),
    ('REVEAL_REQUEST','request',admin_b,wrong_pending),
    ('REVEAL_REQUEST','request',admin_a,new_pending),
    ('REVEAL_REQUEST','request',admin_a,new_queued),
    ('REVEAL_APPROVE','approve',admin_b,new_queued);

  select coalesce(array_agg(f.id order by f.id), '{}') into failed
    from private.fail_reveal_jobs_without_subject_ledger() as f(id)
   where f.id = any(mine);
  if failed is distinct from (select array_agg(x order by x) from unnest(array[old_pending, old_queued, half_queued, wrong_pending]) x) then
    raise exception 'fail_reveal_jobs_without_subject_ledger() failed % instead of the four unclaimable jobs', failed;
  end if;
  if (select count(*) from public.reveal_jobs
       where id in (old_pending, old_queued, half_queued, wrong_pending)
         and status = 'failed' and completed_at is not null
         and error_message like 'Cancelled: reveal ledger rows carry no subject id%') <> 4 then
    raise exception 'unclaimable jobs were not failed with the resubmit message';
  end if;
  if (select string_agg(id::text || '=' || status, ',' order by id) from public.reveal_jobs
       where id in (new_pending, new_queued, old_processing))
     is distinct from (select string_agg(x.id::text || '=' || x.st, ',' order by x.id)
                         from (values (new_pending,'pending_approval'), (new_queued,'queued'),
                                      (old_processing,'processing')) as x(id, st)) then
    raise exception 'a claimable or processing job was touched';
  end if;
  -- Idempotent: nothing left to fail among these jobs.
  if exists (select 1 from private.fail_reveal_jobs_without_subject_ledger() as f(id) where f.id = any(mine)) then
    raise exception 'a second call failed more jobs';
  end if;
  -- The surviving new-web job still runs.
  if public.claim_reveal_job(new_queued) is null then
    raise exception 'a new-web job with subject ledger rows is not claimable';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. History (version 1) + new rows (version 2) + tampering. Kept last:
--    disabling a trigger takes an ACCESS EXCLUSIVE lock until the rollback.
-- ---------------------------------------------------------------------------
do $$
declare
  u uuid := gen_random_uuid();
  other uuid := gen_random_uuid();
  subj uuid := gen_random_uuid();
  t0 timestamptz := '2026-01-02 03:04:05.678901+00';
  tail text;
  v1_x bigint;
  v1_y bigint;
  seal_id bigint;
  a_id bigint;
  b_id bigint;
  c_id bigint;
  moved bigint;
  d_id bigint;
  d_hash text;
  e_id bigint;
  f_id bigint;
  head_hash text;
  orig public.audit_log%rowtype;
  r public.audit_log%rowtype;
  broken bigint[];
  expected bigint[];
  tamper text[];
  cases text[][] := array[
    -- set clause                                           , expected
    array[format('detail = %L, user_id = %L, user_email = %L', 'p', u, '|E'), 'b'],  -- the '|' re-attribution
    array['action = ''SQL_TEST_V2_RENAMED''',                                     'b'],
    array['detail = ''p|x''',                                                     'b'],
    array[format('user_id = %L', other),                                          'b'],
    array['user_email = ''someone@example.test''',                                'b'],
    array['ip = ''198.51.100.1''',                                                'b'],
    array['created_at = created_at + interval ''1 second''',                      'b'],
    array[format('subject_id = %L', other),                                       'b'],
    array['subject_id = null',                                                    'b'],
    -- 20261207140000: a version 1 row above the seal; the seal's digest changes.
    array['hash_version = 1',                                                     'seal,b'],
    array['row_hash = null',                                                      'b,c'],
    array['id = id + 1000000',                                                    'moved']
  ];
  i int;
begin
  perform set_config('request.jwt.claims', '', true);
  perform set_config('TimeZone', 'UTC', true);
  if exists (select 1 from public.verify_audit_chain()) then
    raise exception 'fixture precondition: audit chain already broken before the test';
  end if;

  -- Production shape (20261207140000): version 1 history, its seal, then
  -- version 2 rows. Sections 3/3b wrote version 2 rows above any history this
  -- block could add, and a version 2 row below the highest version 1 id is
  -- reported — so start from an empty ledger (rolled back with the file).
  truncate public.audit_log;

  -- 4a. History, written as the version 1 trigger wrote it (simulated with the
  -- trigger off; hash_version takes its default, 1).
  execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
  select a.row_hash into tail from public.audit_log a order by a.id desc limit 1;
  tail := coalesce(tail, repeat('0', 64));
  insert into public.audit_log(action, detail, user_id, user_email, created_at, prev_hash, row_hash)
    values ('SQL_TEST_V1_X', 'p|' || u::text, null, 'E', t0, tail,
            encode(extensions.digest(concat_ws('|', tail, 'SQL_TEST_V1_X', 'p|' || u::text, '', 'E', t0::text), 'sha256'), 'hex'))
    returning id, row_hash into v1_x, tail;
  insert into public.audit_log(action, detail, user_id, user_email, ip, created_at, prev_hash, row_hash)
    values ('SQL_TEST_V1_Y', 'with ip', u, 'y@example.test', '192.0.2.1', t0, tail,
            encode(extensions.digest(concat_ws('|', tail, 'SQL_TEST_V1_Y', 'with ip', u::text, 'y@example.test', t0::text), 'sha256'), 'hex'))
    returning id, row_hash into v1_y, tail;
  execute 'alter table public.audit_log enable trigger audit_log_hash_chain';
  if (select count(*) from public.audit_log where id in (v1_x, v1_y) and hash_version = 1 and subject_id is null) <> 2 then
    raise exception 'history rows are not version 1';
  end if;
  -- Unsealed, the last version 1 row is reported (20261207140000); sealed,
  -- the history verifies, and the seal (a version 2 row) follows its tail.
  select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
  if broken is distinct from array[v1_y] then
    raise exception 'unsealed version 1 history: verify_audit_chain() reported % instead of {%}', broken, v1_y;
  end if;
  seal_id := private.seal_audit_v1_history();
  if (select prev_hash from public.audit_log where id = seal_id) is distinct from tail then
    raise exception 'the seal is not chained to the version 1 tail';
  end if;
  select row_hash into tail from public.audit_log where id = seal_id;
  if exists (select 1 from public.verify_audit_chain()) then
    raise exception 'sealed version 1 history does not verify';
  end if;

  -- 4b. New rows: version 2, whatever the inserter sends for the hash columns.
  insert into public.audit_log(action, detail, user_id, user_email, ip, hash_version, prev_hash, row_hash)
    values ('SQL_TEST_V2_A', 'first', u, 'a@example.test', '203.0.113.7', 1, 'forged', 'forged')
    returning id into a_id;
  insert into public.audit_log(action, detail, user_id, user_email, ip, subject_id)
    values ('SQL_TEST_V2_B', 'p|' || u::text, null, 'E', '203.0.113.8', subj)
    returning id into b_id;
  insert into public.audit_log(action, detail)
    values ('SQL_TEST_V2_C', null)
    returning id into c_id;
  for r in select * from public.audit_log where id in (a_id, b_id, c_id) order by id loop
    if r.hash_version <> 2 then raise exception 'row % was not stamped version 2', r.id; end if;
    if r.row_hash is distinct from private.audit_row_hash_v2(
         r.prev_hash, r.id, r.action, r.detail, r.user_id, r.user_email, r.ip, r.created_at, r.subject_id) then
      raise exception 'row % does not carry its version 2 hash', r.id;
    end if;
  end loop;
  if (select prev_hash from public.audit_log where id = a_id) is distinct from tail then
    raise exception 'the first version 2 row is not chained to the seal of the version 1 tail';
  end if;
  if (select prev_hash from public.audit_log where id = b_id)
     is distinct from (select row_hash from public.audit_log where id = a_id) then
    raise exception 'version 2 rows are not chained to each other';
  end if;
  if exists (select 1 from public.verify_audit_chain()) then
    raise exception 'a chain of version 1 history and version 2 rows does not verify';
  end if;

  -- 4d. Splicing and forking, as the table owner with the hash trigger off.
  --     Undone by the sentinel exception at the end of the sub-block.
  begin
    insert into public.audit_log(action, detail) values ('SQL_TEST_V2_D', 'before the gap')
      returning id, row_hash into d_id, d_hash;
    -- An explicit id above the tail is kept: ids d+1 and d+2 stay free.
    insert into public.audit_log(id, action, detail) values (d_id + 3, 'SQL_TEST_V2_E', 'after the gap')
      returning id into e_id;
    insert into public.audit_log(action, detail) values ('SQL_TEST_V2_F', 'the anchored head')
      returning id, row_hash into f_id, head_hash;
    if e_id <> d_id + 3 or f_id <= e_id then
      raise exception 'fixture: expected a gap before e (d=%, e=%, f=%)', d_id, e_id, f_id;
    end if;
    if exists (select 1 from public.verify_audit_chain()) then
      raise exception 'a chain with an id gap does not verify';
    end if;

    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    -- A forged approval in the gap, chained to the row before it and hashed
    -- correctly over its own fields.
    insert into public.audit_log(id, action, detail, user_id, subject_id, created_at, prev_hash, hash_version, row_hash)
      values (d_id + 1, 'REVEAL_APPROVE', 'forged', other, subj, now(), d_hash, 2,
              private.audit_row_hash_v2(d_hash, d_id + 1, 'REVEAL_APPROVE', 'forged', other, null, null, now(), subj));
    execute 'alter table public.audit_log enable trigger audit_log_hash_chain';
    if (select row_hash from public.audit_log order by id desc limit 1) is distinct from head_hash then
      raise exception 'fixture: the head moved';
    end if;
    select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
    if broken is distinct from array[e_id] then
      raise exception 'a version 2 row spliced into an id gap went unseen: verify_audit_chain() reported % instead of {%}',
        broken, e_id;
    end if;

    -- A forged row appended far above the head with a genesis link.
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    insert into public.audit_log(id, action, detail, created_at, prev_hash, hash_version, row_hash)
      values (f_id + 100, 'REVEAL_APPROVE', 'forged, genesis link', now() - interval '30 days', repeat('0', 64), 2,
              private.audit_row_hash_v2(repeat('0', 64), f_id + 100, 'REVEAL_APPROVE', 'forged, genesis link',
                                        null, null, null, now() - interval '30 days', null));
    execute 'alter table public.audit_log enable trigger audit_log_hash_chain';
    select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
    if broken is distinct from array[e_id, f_id + 100] then
      raise exception 'a version 2 row with a forged genesis link went unseen: verify_audit_chain() reported %', broken;
    end if;

    raise exception using errcode = 'P0001', message = 'mongolz_test_undo_splice';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo_splice' then raise; end if;
  end;
  if exists (select 1 from public.verify_audit_chain()) then
    raise exception 'fixture: the splice sub-block was not undone';
  end if;

  -- 4c. Tampering, as the table owner with the guard off (rolled back).
  execute 'alter table public.audit_log disable trigger audit_log_no_update';

  -- On version 1 history the '|' re-attribution keeps the row's own hash,
  -- and ip is not covered by it: the version 1 rule cannot see either. Since
  -- 20261207140000 the seal does (it reports the seal row).
  update public.audit_log set detail = 'p', user_id = u, user_email = '|E' where id = v1_x;
  select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
  if broken is distinct from array[seal_id] then
    raise exception 'the ''|'' re-attribution of a version 1 row: reported % instead of the seal {%}', broken, seal_id;
  end if;
  update public.audit_log set detail = 'p|' || u::text, user_id = null, user_email = 'E' where id = v1_x;
  update public.audit_log set ip = '198.51.100.1' where id = v1_y;
  select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
  if broken is distinct from array[seal_id] then
    raise exception 'a changed ip on a version 1 row: reported % instead of the seal {%}', broken, seal_id;
  end if;
  update public.audit_log set ip = '192.0.2.1' where id = v1_y;
  if exists (select 1 from public.verify_audit_chain()) then
    raise exception 'fixture: restoring the version 1 rows left the chain broken';
  end if;

  -- On a version 2 row every change is reported.
  select * into orig from public.audit_log where id = b_id;
  for i in 1 .. array_length(cases, 1) loop
    execute format('update public.audit_log set %s where id = %s', cases[i][1], b_id);
    if cases[i][2] = 'moved' then
      -- Version 2 rows must link to the previous row by id: moving b away
      -- breaks c (its prev_hash is b's, its predecessor is now a) and the
      -- moved row (its predecessor is now c).
      moved := b_id + 1000000;
      expected := array[c_id, moved];
    elsif cases[i][2] = 'b,c' then
      moved := b_id;
      expected := array[b_id, c_id];
    elsif cases[i][2] = 'seal,b' then
      moved := b_id;
      expected := array[seal_id, b_id];
    else
      moved := b_id;
      expected := array[b_id];
    end if;
    select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
    if broken is distinct from expected then
      raise exception 'tampering "%" on a version 2 row: verify_audit_chain() reported % instead of %',
        cases[i][1], broken, expected;
    end if;
    update public.audit_log set
      id = orig.id, action = orig.action, detail = orig.detail, user_id = orig.user_id,
      user_email = orig.user_email, ip = orig.ip, created_at = orig.created_at,
      prev_hash = orig.prev_hash, row_hash = orig.row_hash,
      subject_id = orig.subject_id, hash_version = orig.hash_version
    where id = moved;
    if exists (select 1 from public.verify_audit_chain()) then
      raise exception 'fixture: restoring the row after "%" left the chain broken', cases[i][1];
    end if;
  end loop;

  -- An unknown version is never accepted (the CHECK is the first line).
  execute 'alter table public.audit_log drop constraint audit_log_hash_version_known';
  update public.audit_log set hash_version = 3 where id = c_id;
  select array_agg(v.id order by v.id) into broken from public.verify_audit_chain() v;
  if broken is distinct from array[c_id] then
    raise exception 'a row with an unknown hash_version was not reported (got %)', broken;
  end if;
  execute 'alter table public.audit_log enable trigger audit_log_no_update';
end;
$$;

do $$ begin raise notice 'Audit hash v2 SQL: shape, grants, writers, encoding, ambiguity, subject claim, history and tampering assertions passed'; end $$;
rollback;
