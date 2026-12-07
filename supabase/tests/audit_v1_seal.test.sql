-- Run against an isolated local database with all migrations applied
-- (`npm run test:sql`). Exercises 20261207140000:
--   * private.audit_v1_seal_detail() — a known answer computed outside
--     PostgreSQL (Python hashlib, the documented rule);
--   * private.seal_audit_v1_history() writes ONE version 2 AUDIT_V1_SEALED row
--     through the normal trigger; the trigger refuses a second one;
--   * verify_audit_chain() reports what the version 1 rule let through: a
--     forged row at a free id inside or below the version 1 range (either
--     stamp), a rewrite that keeps the original at a free id, an ip or
--     subject_id change on a version 1 row, a version 1 row appended after
--     version 2 rows, a second seal, a deleted seal (with and without
--     re-hashing what follows), and version 1 rows with no seal at all;
--   * claim_reveal_job() refuses ledger rows that are version 1, even when
--     they name the job in subject_id; version 2 ledger rows still claim.
-- The fixture empties audit_log (TRUNCATE, rolled back) and writes the
-- version 1 history with the hash trigger off, as the 20260923100000 trigger
-- wrote it, so the chain has the production shape: version 1 rows, the seal,
-- version 2 rows. Each case runs in its own DO block and undoes itself (a
-- sentinel exception), so the file can also be run with ON_ERROR_ROLLBACK
-- against the 20261207120000 functions to show that every case is new.
-- anon/authenticated/service_role never call a function they may not execute
-- (grants are read with has_function_privilege: a refused FUNCTION call by a
-- supautils hint role crashes the backend). One transaction, rolled back.
begin;

-- Helpers (temporary, gone with the session).
create function pg_temp.v1_hash(p_prev text, p_action text, p_detail text, p_user uuid, p_email text, p_ts timestamptz)
returns text language sql stable set "TimeZone" = 'UTC' as $$
  -- The version 1 formula (20260923100000), as verify_audit_chain() recomputes it.
  select encode(extensions.digest(concat_ws('|', p_prev, p_action, coalesce(p_detail, ''),
           coalesce(p_user::text, ''), coalesce(p_email, ''), p_ts::text), 'sha256'), 'hex')
$$;
create function pg_temp.broken() returns bigint[] language sql as $$
  select coalesce(array_agg(v.id order by v.id), '{}') from public.verify_audit_chain() v
$$;
create temporary table seal_fx(k text primary key, v bigint);
create function pg_temp.fx(p_key text) returns bigint language sql as $$
  select v from pg_temp.seal_fx where k = p_key
$$;

-- ---------------------------------------------------------------------------
-- 0. Shape and grants
-- ---------------------------------------------------------------------------
do $$
declare
  detail_fn text := 'private.audit_v1_seal_detail()';
  seal_fn text := 'private.seal_audit_v1_history()';
  claim_src text;
begin
  perform set_config('request.jwt.claims', '', true);
  -- verify_audit_chain() runs as its caller: the service role needs the
  -- seal definition; browser roles get nothing.
  if has_function_privilege('anon', detail_fn, 'execute')
     or has_function_privilege('authenticated', detail_fn, 'execute')
     or not has_function_privilege('service_role', detail_fn, 'execute') then
    raise exception '% grants drifted (service_role only)', detail_fn;
  end if;
  if has_function_privilege('anon', seal_fn, 'execute')
     or has_function_privilege('authenticated', seal_fn, 'execute')
     or has_function_privilege('service_role', seal_fn, 'execute') then
    raise exception '% is executable by an API role', seal_fn;
  end if;
  -- Re-created functions keep the 20261207120000 grants.
  if has_function_privilege('anon', 'public.verify_audit_chain()', 'execute')
     or has_function_privilege('authenticated', 'public.verify_audit_chain()', 'execute')
     or not has_function_privilege('service_role', 'public.verify_audit_chain()', 'execute')
     or has_function_privilege('anon', 'public.claim_reveal_job(uuid)', 'execute')
     or has_function_privilege('authenticated', 'public.claim_reveal_job(uuid)', 'execute')
     or not has_function_privilege('service_role', 'public.claim_reveal_job(uuid)', 'execute')
     or has_function_privilege('anon', 'public.audit_log_hash_trigger()', 'execute')
     or has_function_privilege('authenticated', 'public.audit_log_hash_trigger()', 'execute') then
    raise exception 'verify / claim / trigger grants drifted';
  end if;
  select p.prosrc into claim_src from pg_proc p where p.oid = 'public.claim_reveal_job(uuid)'::regprocedure;
  if (select count(*) from regexp_matches(claim_src, '\.hash_version = 2', 'g')) <> 3 then
    raise exception 'claim_reveal_job() does not require hash_version = 2 on all three ledger lookups';
  end if;
  -- A database built from the migrations: version 1 rows and a seal go
  -- together (none on a fresh database, where the migration wrote no seal).
  if exists (select 1 from public.audit_log where hash_version = 1)
     is distinct from exists (select 1 from public.audit_log where action = 'AUDIT_V1_SEALED') then
    raise exception 'fixture precondition: version 1 rows without a seal, or a seal without version 1 rows';
  end if;
  if exists (select 1 from public.verify_audit_chain()) then
    raise exception 'fixture precondition: audit chain already broken before the test';
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 1. Fixture: version 1 history (ids 2,3,4,6,7,9 — 1, 5 and 8 are free), as
--    the version 1 trigger wrote it, and the known answer of the seal.
-- ---------------------------------------------------------------------------
do $$
declare
  u1 uuid := '11111111-1111-4111-8111-111111111111';
  u2 uuid := '22222222-2222-4222-8222-222222222222';
  j text := '33333333-3333-4333-8333-333333333333';
  r record;
  tail text := repeat('0', 64);
begin
  perform set_config('request.jwt.claims', '', true);
  perform set_config('TimeZone', 'UTC', true);
  truncate public.audit_log;
  execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
  for r in
    select * from (values
      (2::bigint, 'SQL_TEST_V1_LOGIN', 'first', u1, 'a@example.test', '192.0.2.1'::inet, '2026-01-02 03:04:05.678901+00'::timestamptz),
      (3, 'SQL_TEST_V1_NOTE', 'p|x · naïve 漢字', null, null, null, '2026-01-02 03:04:06+00'),
      (4, 'SQL_TEST_V1_NOTE', null, u2, '', '2001:db8::1', '2026-01-02 03:04:07.5+00'),
      (6, 'REVEAL_REQUEST', 'job ' || j || ' · old request', u1, 'a@example.test', null, '2026-01-02 03:04:08+00'),
      (7, 'REVEAL_APPROVE', 'job ' || j || ' · old approval', u2, 'b@example.test', null, '2026-01-02 03:04:09+00'),
      (9, 'SQL_TEST_V1_LAST', 'last', null, null, '198.51.100.9', '2026-01-02 03:04:10+00')
    ) as v(id, action, detail, user_id, user_email, ip, created_at)
    order by 1
  loop
    insert into public.audit_log(id, action, detail, user_id, user_email, ip, created_at, prev_hash, row_hash)
      values (r.id, r.action, r.detail, r.user_id, r.user_email, r.ip, r.created_at, tail,
              pg_temp.v1_hash(tail, r.action, r.detail, r.user_id, r.user_email, r.created_at))
      returning row_hash into tail;
  end loop;
  execute 'alter table public.audit_log enable trigger audit_log_hash_chain';

  if (select count(*) from public.audit_log where hash_version = 1) <> 6
     or exists (select 1 from public.audit_log where hash_version <> 1) then
    raise exception 'fixture: expected six version 1 rows and nothing else';
  end if;
  -- Known answers, computed with Python's hashlib from the documented rules
  -- (version 1 row hash; the seal of the migration header) — no PostgreSQL.
  if tail <> '88c4330476553be07fa91e99a4906183afc300c9996494296e069cf73c343e80' then
    raise exception 'fixture: version 1 history differs from the known answer (last row_hash %)', tail;
  end if;
  if private.audit_v1_seal_detail() is distinct from
     '{"count":6,"digest":"86209d97eda80b3b01f455d3a2204602444be087fe96706191bd39d851389b60","max_id":9,"migration":"20261207140000","min_id":2}' then
    raise exception 'the seal drifted from its specification: %', private.audit_v1_seal_detail();
  end if;
  -- The session time zone / DateStyle do not leak into the seal.
  perform set_config('TimeZone', 'Asia/Seoul', true);
  perform set_config('DateStyle', 'SQL, DMY', true);
  if private.audit_v1_seal_detail() not like '{"count":6,"digest":"86209d97eda8%' then
    raise exception 'the seal depends on the session TimeZone / DateStyle';
  end if;
  perform set_config('TimeZone', 'UTC', true);
  perform set_config('DateStyle', 'ISO, MDY', true);
end;
$$;

-- ---------------------------------------------------------------------------
-- 2. Version 1 rows and no seal: the last version 1 row is reported (d)
-- ---------------------------------------------------------------------------
do $$
declare got bigint[] := pg_temp.broken();
begin
  if got is distinct from array[9::bigint] then
    raise exception 'CASE unsealed: version 1 rows without a seal reported % instead of {9}', got;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 3. Seal, then version 2 rows. The seal is an ordinary version 2 row.
-- ---------------------------------------------------------------------------
do $$
declare
  seal bigint;
  r public.audit_log%rowtype;
  a_id bigint;
  b_id bigint;
  c_id bigint;
begin
  seal := private.seal_audit_v1_history();
  select * into r from public.audit_log where id = seal;
  if r.action <> 'AUDIT_V1_SEALED' or r.hash_version <> 2 or r.user_id is not null or r.subject_id is not null
     or r.prev_hash <> '88c4330476553be07fa91e99a4906183afc300c9996494296e069cf73c343e80'
     or r.row_hash is distinct from private.audit_row_hash_v2(
          r.prev_hash, r.id, r.action, r.detail, r.user_id, r.user_email, r.ip, r.created_at, r.subject_id)
     or r.detail <> '{"count":6,"digest":"86209d97eda80b3b01f455d3a2204602444be087fe96706191bd39d851389b60","max_id":9,"migration":"20261207140000","min_id":2}' then
    raise exception 'the seal row is not the version 2 row the trigger would write after the history: %', row_to_json(r);
  end if;
  -- Once only.
  begin
    perform private.seal_audit_v1_history();
    raise exception 'a second seal was written';
  exception when raise_exception then
    if sqlerrm not like 'audit_log already holds an AUDIT_V1_SEALED row%' then raise; end if;
  end;

  insert into public.audit_log(action, detail, user_id, ip) values
    ('SQL_TEST_V2_A', 'first after the seal', '11111111-1111-4111-8111-111111111111', '203.0.113.7')
    returning id into a_id;
  insert into public.audit_log(action, detail) values ('SQL_TEST_V2_B', 'second') returning id into b_id;
  insert into public.audit_log(action, detail) values ('SQL_TEST_V2_C', 'the head') returning id into c_id;
  if not (seal > 9 and a_id > seal and b_id > a_id and c_id > b_id) then
    raise exception 'fixture: unexpected ids (seal %, a %, b %, c %)', seal, a_id, b_id, c_id;
  end if;
  insert into pg_temp.seal_fx values ('seal', seal), ('a', a_id), ('b', b_id), ('c', c_id);

  if pg_temp.broken() <> '{}' then
    raise exception 'a sealed chain (version 1, seal, version 2) does not verify: %', pg_temp.broken();
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Attacks by the table owner (triggers off). Each undoes itself.
-- ---------------------------------------------------------------------------

-- 4a. A forged row stamped version 1 at a free id inside the version 1 range,
--     correctly hashed over the row before it. The row after it (version 1)
--     still passes by its recorded link: only the seal sees it.
do $$
declare got bigint[]; h4 text := (select row_hash from public.audit_log where id = 4);
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    insert into public.audit_log(id, action, detail, user_id, created_at, prev_hash, row_hash)
      values (5, 'REVEAL_APPROVE', 'forged', '22222222-2222-4222-8222-222222222222', '2026-01-02 03:04:07.9+00', h4,
              pg_temp.v1_hash(h4, 'REVEAL_APPROVE', 'forged', '22222222-2222-4222-8222-222222222222', null, '2026-01-02 03:04:07.9+00'));
    got := pg_temp.broken();
    if got is distinct from array[pg_temp.fx('seal')] then
      raise exception 'CASE v1_forged_free_id: reported % instead of {seal %}', got, pg_temp.fx('seal');
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4b. The same splice stamped version 2 (it chains strictly to row 4, and
--     row 6 passes by its recorded link): a version 2 row inside the version
--     1 range (e).
do $$
declare got bigint[]; h4 text := (select row_hash from public.audit_log where id = 4);
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    insert into public.audit_log(id, action, detail, created_at, prev_hash, hash_version, row_hash)
      values (5, 'REVEAL_APPROVE', 'forged', '2026-01-02 03:04:07.9+00', h4, 2,
              private.audit_row_hash_v2(h4, 5, 'REVEAL_APPROVE', 'forged', null, null, null, '2026-01-02 03:04:07.9+00', null));
    got := pg_temp.broken();
    if got is distinct from array[5::bigint] then
      raise exception 'CASE v2_forged_in_v1_range: reported % instead of {5}', got;
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4c. A forged version 2 row below the first row, with a genesis link (the
--     first row, version 1, passes by its recorded genesis link).
do $$
declare got bigint[];
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    insert into public.audit_log(id, action, detail, created_at, prev_hash, hash_version, row_hash)
      values (1, 'REVEAL_APPROVE', 'forged, genesis link', '2026-01-01 00:00:00+00', repeat('0', 64), 2,
              private.audit_row_hash_v2(repeat('0', 64), 1, 'REVEAL_APPROVE', 'forged, genesis link',
                                        null, null, null, '2026-01-01 00:00:00+00', null));
    got := pg_temp.broken();
    if got is distinct from array[1::bigint] then
      raise exception 'CASE v2_genesis_below_first: reported % instead of {1}', got;
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4d. Re-attribute version 1 row 6 (re-hashed over its stored link) and keep
--     its original at free id 8: every per-row check still passes.
do $$
declare got bigint[]; o public.audit_log%rowtype;
begin
  begin
    select * into o from public.audit_log where id = 6;
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    execute 'alter table public.audit_log disable trigger audit_log_no_update';
    insert into public.audit_log(id, action, detail, user_id, user_email, ip, created_at, prev_hash, row_hash, subject_id, hash_version)
      values (8, o.action, o.detail, o.user_id, o.user_email, o.ip, o.created_at, o.prev_hash, o.row_hash, o.subject_id, o.hash_version);
    update public.audit_log
       set user_id = '22222222-2222-4222-8222-222222222222', user_email = 'b@example.test',
           row_hash = pg_temp.v1_hash(o.prev_hash, o.action, o.detail, '22222222-2222-4222-8222-222222222222',
                                      'b@example.test', o.created_at)
     where id = 6;
    got := pg_temp.broken();
    if got is distinct from array[pg_temp.fx('seal')] then
      raise exception 'CASE v1_rewrite_keep_original: reported % instead of {seal %}', got, pg_temp.fx('seal');
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4e. ip of a version 1 row (outside its row_hash).
do $$
declare got bigint[];
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_no_update';
    update public.audit_log set ip = '198.51.100.1' where id = 3;
    got := pg_temp.broken();
    if got is distinct from array[pg_temp.fx('seal')] then
      raise exception 'CASE v1_ip: reported % instead of {seal %}', got, pg_temp.fx('seal');
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4f. subject_id of a version 1 row (outside its row_hash): the row (b) and
--     the seal (c). The digest of the seal is what (c) reports.
do $$
declare got bigint[]; v record;
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_no_update';
    update public.audit_log set subject_id = '44444444-4444-4444-8444-444444444444' where id = 6;
    got := pg_temp.broken();
    if got is distinct from array[6::bigint, pg_temp.fx('seal')] then
      raise exception 'CASE v1_subject_id: reported % instead of {6, seal %}', got, pg_temp.fx('seal');
    end if;
    select * into v from public.verify_audit_chain() x where x.id = pg_temp.fx('seal');
    if v.actual_hash <> '86209d97eda80b3b01f455d3a2204602444be087fe96706191bd39d851389b60'
       or v.expected_hash is null or v.expected_hash = v.actual_hash or v.action <> 'AUDIT_V1_SEALED' then
      raise exception 'CASE v1_subject_id: the seal row does not report digest now / sealed (got %, %)',
        v.expected_hash, v.actual_hash;
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4g. A row stamped version 1 appended after the version 2 head, correctly
--     hashed over the head (a, c).
do $$
declare got bigint[]; head text := (select row_hash from public.audit_log order by id desc limit 1);
  nid bigint := pg_temp.fx('c') + 1;
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    insert into public.audit_log(id, action, detail, created_at, prev_hash, row_hash)
      values (nid, 'REVEAL_APPROVE', 'appended v1', now(), head,
              pg_temp.v1_hash(head, 'REVEAL_APPROVE', 'appended v1', null, null, now()));
    got := pg_temp.broken();
    if got is distinct from array[pg_temp.fx('seal'), nid] then
      raise exception 'CASE v1_append_after_v2: reported % instead of {seal %, %}', got, pg_temp.fx('seal'), nid;
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4h. A second seal: refused by the trigger for the service role (no
--     permanent alarm can be planted); written by the owner with the trigger
--     off and correctly hashed, it is reported (d).
do $$
declare got bigint[]; refused boolean := false;
  head text := (select row_hash from public.audit_log order by id desc limit 1);
  nid bigint := pg_temp.fx('c') + 1;
  d text := (select detail from public.audit_log where id = pg_temp.fx('seal'));
  ts timestamptz := now();
begin
  begin
    set local role service_role;
    insert into public.audit_log(action, detail) values ('AUDIT_V1_SEALED', d);
  exception when raise_exception then
    refused := sqlerrm = 'audit_log already holds an AUDIT_V1_SEALED row';
  end;
  reset role;
  if not refused then
    raise exception 'CASE second_seal_service_role: the trigger accepted a second AUDIT_V1_SEALED row';
  end if;
end;
$$;

do $$
declare got bigint[];
  head text := (select row_hash from public.audit_log order by id desc limit 1);
  nid bigint := pg_temp.fx('c') + 1;
  d text := (select detail from public.audit_log where id = pg_temp.fx('seal'));
  ts timestamptz := now();
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
    insert into public.audit_log(id, action, detail, created_at, prev_hash, hash_version, row_hash)
      values (nid, 'AUDIT_V1_SEALED', d, ts, head, 2,
              private.audit_row_hash_v2(head, nid, 'AUDIT_V1_SEALED', d, null, null, null, ts, null));
    got := pg_temp.broken();
    if got is distinct from array[nid] then
      raise exception 'CASE second_seal_owner: reported % instead of {%}', got, nid;
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4i. Delete the seal. Left as is, the row after it breaks (strict version
--     2) and the history has no seal (d); with every later row re-hashed only
--     (d) is left — and only (d) shows it.
do $$
declare got bigint[]; prev text; r record;
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_no_delete';
    delete from public.audit_log where id = pg_temp.fx('seal');
    got := pg_temp.broken();
    if got is distinct from array[9::bigint, pg_temp.fx('a')] then
      raise exception 'CASE delete_seal: reported % instead of {9, %}', got, pg_temp.fx('a');
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

do $$
declare got bigint[]; prev text; r record;
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_no_delete';
    delete from public.audit_log where id = pg_temp.fx('seal');
    execute 'alter table public.audit_log disable trigger audit_log_no_update';
    prev := (select row_hash from public.audit_log where id = 9);
    for r in select * from public.audit_log where id > 9 order by id loop
      update public.audit_log
         set prev_hash = prev,
             row_hash = private.audit_row_hash_v2(prev, r.id, r.action, r.detail, r.user_id, r.user_email,
                                                  r.ip, r.created_at, r.subject_id)
       where id = r.id
       returning row_hash into prev;
    end loop;
    got := pg_temp.broken();
    if got is distinct from array[9::bigint] then
      raise exception 'CASE delete_seal_rehash: reported % instead of {9}', got;
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 4j. Documented limit (not a mutation target): edit a version 1 row, then
--     re-seal by rewriting the seal row and re-hashing every later row. The
--     verifier is clean; only the external anchor of the seal (or of any
--     later row) shows it, as for any rewrite before an anchor.
do $$
declare prev text; r record; old_head text := (select row_hash from public.audit_log order by id desc limit 1);
begin
  begin
    execute 'alter table public.audit_log disable trigger audit_log_no_update';
    update public.audit_log set ip = '198.51.100.1' where id = 3;
    update public.audit_log set detail = private.audit_v1_seal_detail() where id = pg_temp.fx('seal');
    prev := (select row_hash from public.audit_log where id = 9);
    for r in select * from public.audit_log where id > 9 order by id loop
      update public.audit_log
         set prev_hash = prev,
             row_hash = private.audit_row_hash_v2(prev, r.id, r.action, r.detail, r.user_id, r.user_email,
                                                  r.ip, r.created_at, r.subject_id)
       where id = r.id
       returning row_hash into prev;
    end loop;
    if pg_temp.broken() <> '{}' or prev = old_head then
      raise exception 'documented limit changed: re-seal + re-hash should verify clean with a new head';
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

do $$ begin
  if pg_temp.broken() <> '{}' then
    raise exception 'fixture: a case was not undone: %', pg_temp.broken();
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 5. claim_reveal_job(): version 1 ledger rows never count, subject_id or not
-- ---------------------------------------------------------------------------
-- Fixture (called inside each case's undo block): two admins, the super
-- admin with self-reveal armed, three queued jobs, and ledger rows that name
-- the jobs, by the right people, of the right actions — but stamped version 1
-- (an old row re-pointed by hand, or a row forged with the trigger off).
create function pg_temp.claim_fixture() returns jsonb language plpgsql as $f$
declare
  admin_a uuid := gen_random_uuid();
  admin_b uuid := gen_random_uuid();
  super_admin uuid;
  recording uuid := gen_random_uuid();
  suspect uuid := gen_random_uuid();
  v1_job uuid := gen_random_uuid();
  v2_job uuid := gen_random_uuid();
  self_job uuid := gen_random_uuid();
  scope jsonb;
  embedding extensions.vector := array_fill(0::real, array[512])::extensions.vector;
begin
  perform set_config('request.jwt.claims', '', true);
  insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data) values
    (admin_a,admin_a::text || '@audit-v1-seal.invalid',now(),'{}'),
    (admin_b,admin_b::text || '@audit-v1-seal.invalid',now(),'{}');
  insert into public.profiles(id,email) values
    (admin_a,admin_a::text || '@audit-v1-seal.invalid'),
    (admin_b,admin_b::text || '@audit-v1-seal.invalid')
  on conflict (id) do nothing;
  update public.profiles set role='admin', reveal_level=0 where id in (admin_a, admin_b);
  -- At most one super admin (partial unique index): reuse or create.
  select id into super_admin from public.profiles where is_super_admin limit 1;
  if super_admin is null then
    super_admin := gen_random_uuid();
    insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
      values (super_admin,super_admin::text || '@audit-v1-seal.invalid',now(),'{}');
    insert into public.profiles(id,email)
      values (super_admin,super_admin::text || '@audit-v1-seal.invalid')
      on conflict (id) do nothing;
    update public.profiles set is_super_admin=true where id=super_admin;
  end if;
  update public.profiles set role='admin', reveal_level=0 where id=super_admin;
  update private.security_settings set super_admin_self_reveal = true;

  insert into public.recordings(id,filename,storage_path,duration_sec) values
    (recording,'audit-v1-seal.mp4','audit-v1-seal.enc',12.5);
  insert into public.suspects(id,name,image_path,embedding) values
    (suspect,'Audit v1 seal subject','audit-v1-seal.jpg',embedding);
  scope := jsonb_build_object(
    'version',1,
    'recording',jsonb_build_object('id',recording::text,'filename','audit-v1-seal.mp4','duration_sec',12.5),
    'method','suspect',
    'targets',jsonb_build_array(jsonb_build_object('id',suspect::text,'label','Audit v1 seal subject')),
    'threshold',0.45,
    'start_sec',null,
    'end_sec',null
  );
  insert into public.reveal_jobs(
    id,recording_id,method,suspect_id,query_embedding,requested_by,approved_by,
    approved_at,approval_required,status,reason,request_scope,reveal_level
  ) values
    (v1_job,recording,'suspect',suspect,embedding,admin_a,admin_b,now(),true,'queued',
     'Second admin approved, ledger rows are version 1',scope,0),
    (v2_job,recording,'suspect',suspect,embedding,admin_a,admin_b,now(),true,'queued',
     'Second admin approved, ledger rows are version 2',scope,0),
    (self_job,recording,'suspect',suspect,embedding,super_admin,super_admin,now(),false,'queued',
     'Super admin self-approved, ledger row is version 1',scope,0);

  execute 'alter table public.audit_log disable trigger audit_log_hash_chain';
  insert into public.audit_log(action, detail, user_id, subject_id, prev_hash, row_hash) values
    ('REVEAL_REQUEST', 'old request', admin_a, v1_job, 'x', 'x'),
    ('REVEAL_APPROVE', 'old approval', admin_b, v1_job, 'x', 'x'),
    ('REVEAL_SUPER_ADMIN_SELF_APPROVED', 'old self-approval', super_admin, self_job, 'x', 'x');
  execute 'alter table public.audit_log enable trigger audit_log_hash_chain';
  if (select count(*) from public.audit_log where subject_id in (v1_job, self_job) and hash_version = 1) <> 3 then
    raise exception 'fixture: the forged ledger rows are not version 1';
  end if;
  return jsonb_build_object('admin_a', admin_a, 'admin_b', admin_b, 'super_admin', super_admin,
                            'v1_job', v1_job, 'v2_job', v2_job, 'self_job', self_job);
end;
$f$;

-- 5a. 4-eyes job, version 1 REVEAL_REQUEST + REVEAL_APPROVE naming it.
do $$
declare fx jsonb;
begin
  begin
    fx := pg_temp.claim_fixture();
    if public.claim_reveal_job((fx->>'v1_job')::uuid) is not null then
      raise exception 'CASE claim_v1_ledger: a 4-eyes job was claimed on version 1 ledger rows';
    end if;
    if (select status from public.reveal_jobs where id = (fx->>'v1_job')::uuid) <> 'queued' then
      raise exception 'CASE claim_v1_ledger: the unclaimable job changed state';
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 5b. Self-approved job, version 1 REVEAL_SUPER_ADMIN_SELF_APPROVED naming it.
do $$
declare fx jsonb;
begin
  begin
    fx := pg_temp.claim_fixture();
    if public.claim_reveal_job((fx->>'self_job')::uuid) is not null then
      raise exception 'CASE claim_v1_self_ledger: a self-approved job was claimed on a version 1 ledger row';
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

-- 5c. The web's rows, through the trigger: version 2, and both kinds run.
do $$
declare fx jsonb;
begin
  begin
    fx := pg_temp.claim_fixture();
    insert into public.audit_log(action, detail, user_id, subject_id) values
      ('REVEAL_REQUEST', 'request', (fx->>'admin_a')::uuid, (fx->>'v2_job')::uuid),
      ('REVEAL_APPROVE', 'approve', (fx->>'admin_b')::uuid, (fx->>'v2_job')::uuid),
      ('REVEAL_SUPER_ADMIN_SELF_APPROVED', 'self-approval', (fx->>'super_admin')::uuid, (fx->>'self_job')::uuid);
    if public.claim_reveal_job((fx->>'v2_job')::uuid) is null then
      raise exception 'a 4-eyes job with version 2 ledger rows was not claimable';
    end if;
    if public.claim_reveal_job((fx->>'self_job')::uuid) is null then
      raise exception 'a self-approved job with a version 2 ledger row was not claimable';
    end if;
    raise exception 'mongolz_test_undo';
  exception when raise_exception then
    if sqlerrm <> 'mongolz_test_undo' then raise; end if;
  end;
end;
$$;

do $$ begin raise notice 'Audit v1 seal SQL: grants, seal known answer, once-only seal, 11 tamper cases, version 2 claim passed'; end $$;
rollback;
