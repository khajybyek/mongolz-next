-- Test-only helpers for scripts/audit-anchor-tamper-test.sh.
-- Loaded into the THROWAWAY local database that script starts (its own
-- project_id and volume), never into a shared or linked database, and never
-- part of supabase/migrations. Runs as postgres, after every migration
-- (audit_log has hash_version: 20261207120000).
--
-- Everything that touches public.audit_log here is either test scaffolding
-- (snapshot / restore of the pristine state between cases) or an attacker's
-- tool. The attacker has three independent ways to produce a row_hash, and
-- the test cross-checks them so that a "caught" result is never the product
-- of a clumsy forgery:
--   replay  re-insert rows through the live hash trigger
--   oracle  take the hash verify_audit_chain() says it expects
--   direct  compute it: private.audit_row_hash_v2() for a version 2 row (the
--           table owner owns that function), the public concat_ws('|') formula
--           of 20260923100000 for a row stamped version 1
set client_min_messages = warning;

drop schema if exists anchor_test cascade;
create schema anchor_test;

-- Ordinal of each seeded row → its id (row 10 is "the 10th seeded row").
create table anchor_test.seed_ids (ord int primary key, id bigint not null unique);
-- The same for the version 1 history written before 20261207120000 was applied.
create table anchor_test.legacy_ids (ord int primary key, id bigint not null unique);

-- The pristine audit_log (all seeded rows) and its sequence position.
create table anchor_test.pristine as select * from public.audit_log where false;
create table anchor_test.pristine_meta (seq_last bigint not null, fingerprint text not null);

-- md5 over every column of every row, in id order.
create function anchor_test.fingerprint(p_tbl regclass) returns text
language plpgsql stable as $$
declare r text;
begin
  execute format(
    'select md5(coalesce(string_agg(t::text, E''\n'' order by t.id), '''')) from %s t', p_tbl)
  into r;
  return r;
end $$;

create procedure anchor_test.snapshot()
language plpgsql as $$
begin
  truncate anchor_test.pristine;
  insert into anchor_test.pristine select * from public.audit_log;
  truncate anchor_test.pristine_meta;
  insert into anchor_test.pristine_meta
    select s.last_value, anchor_test.fingerprint('public.audit_log')
    from public.audit_log_id_seq s;
end $$;

-- Scaffolding: put audit_log back to the pristine state between cases.
create procedure anchor_test.restore()
language plpgsql as $$
declare want text; got text;
begin
  alter table public.audit_log disable trigger user;
  delete from public.audit_log;
  insert into public.audit_log select * from anchor_test.pristine;
  alter table public.audit_log enable trigger user;
  perform setval('public.audit_log_id_seq', (select m.seq_last from anchor_test.pristine_meta m), true);
  select m.fingerprint into want from anchor_test.pristine_meta m;
  got := anchor_test.fingerprint('public.audit_log');
  if got is distinct from want then
    raise exception 'restore failed: fingerprint % <> %', got, want;
  end if;
end $$;

-- The linear rule: each row's prev_hash is the row_hash of the row before it
-- by id (genesis for the first). verify_audit_chain() enforces it for
-- hash_version 2 rows only (20261207120000). A version 1 row is also accepted
-- when its recorded prev_hash names ANY existing row, or genesis
-- (20260923100000), so a row whose SUCCESSOR by id is version 1 can still be
-- spliced in or replaced. Applying the rule to every row is NOT in the repo;
-- p_allow lists documented historical exceptions (production would need e.g.
-- the 2026-09-23 race rows).
create function anchor_test.linear_violations(p_allow bigint[] default '{}')
returns table (id bigint, prev_hash text, expected_prev text)
language sql stable as $$
  select s.id, s.prev_hash, s.expected_prev
    from (select a.id, a.prev_hash,
                 coalesce(lag(a.row_hash) over (order by a.id), repeat('0', 64)) as expected_prev
            from public.audit_log a) s
   where s.prev_hash is distinct from s.expected_prev
     and not (s.id = any (p_allow))
   order by s.id
$$;

-- A rule that is NOT in the repo: hash_version never goes back by id — no
-- version 1 row above a version 2 row. Every row written since 20261207120000
-- is version 2 and ids only grow, so a violation means a row was placed or
-- stamped by hand. It does not see a version 1 row forged inside the version
-- 1 history.
create function anchor_test.version_order_violations()
returns table (id bigint)
language sql stable as $$
  select a.id
    from public.audit_log a
   where a.hash_version = 1
     and exists (select 1 from public.audit_log b where b.id < a.id and b.hash_version > 1)
   order by a.id
$$;

-- Another rule that is NOT in the repo: created_at never goes backwards by id
-- by more than p_tolerance. audit_log_hash_trigger keeps a caller-supplied
-- created_at (coalesce(new.created_at, now())), so anyone who may INSERT —
-- the service-role key included — can stamp a new row with an old time; the
-- row_hash covers that time but nothing compares it with the rows around it.
-- Legitimate rows can go back slightly (created_at is the transaction start,
-- ids follow the order the chain lock is taken), so production would need a
-- tolerance; the test seeds one row per transaction and uses 0.
create function anchor_test.created_at_regressions(p_tolerance interval default '0 seconds')
returns table (id bigint, created_at timestamptz, max_before timestamptz)
language sql stable as $$
  select s.id, s.created_at, s.max_before
    from (select a.id, a.created_at,
                 max(a.created_at) over (order by a.id rows between unbounded preceding and 1 preceding)
                   as max_before
            from public.audit_log a) s
   where s.created_at < s.max_before - p_tolerance
   order by s.id
$$;

-- Hash oracle: the row_hash verify_audit_chain() expects for a row it flags
-- (chained to the previous row by id).
create function anchor_test.oracle_hash(p_id bigint) returns text
language sql stable as $$
  select v.expected_hash from public.verify_audit_chain() v where v.id = p_id
$$;

-- Direct computation: the row_hash of a row over its OWN recorded prev_hash,
-- in the encoding its hash_version names. Version 1 is the published formula
-- (20260923100000); version 2 is private.audit_row_hash_v2(), which the table
-- owner owns and a superuser may always call.
create function anchor_test.self_hash(p_id bigint) returns text
language sql stable
set search_path = public, extensions, pg_catalog
set "TimeZone" = 'UTC'
as $$
  select case a.hash_version
           when 1 then encode(digest(concat_ws('|', a.prev_hash, a.action, coalesce(a.detail, ''),
                                               coalesce(a.user_id::text, ''), coalesce(a.user_email, ''),
                                               a.created_at::text), 'sha256'), 'hex')
           when 2 then private.audit_row_hash_v2(a.prev_hash, a.id, a.action, a.detail, a.user_id,
                                                 a.user_email, a.ip, a.created_at, a.subject_id)
         end
    from public.audit_log a
   where a.id = p_id
$$;

-- Attacker tool: give one forged or edited row a valid row_hash for the
-- prev_hash and hash_version it carries (direct computation). When the row is
-- chained to its predecessor by id the verifier's own expected hash must be
-- the same value — checked, so a broken forgery fails the test instead of
-- showing up as "detected".
create procedure anchor_test.forge_hash(p_id bigint)
language plpgsql as $$
declare h text; o text; prev text; own_prev text;
begin
  h := anchor_test.self_hash(p_id);
  if h is null then
    raise exception 'row % does not exist or has an unknown hash_version', p_id;
  end if;
  select a.prev_hash into own_prev from public.audit_log a where a.id = p_id;
  select a.row_hash into prev from public.audit_log a where a.id < p_id order by a.id desc limit 1;
  if own_prev = coalesce(prev, repeat('0', 64)) then
    o := anchor_test.oracle_hash(p_id);
    if o is distinct from h then
      raise exception 'forgery cross-check failed for row %: direct % <> verifier %', p_id, h, o;
    end if;
  end if;
  alter table public.audit_log disable trigger audit_log_no_update;
  update public.audit_log a set row_hash = h where a.id = p_id;
  alter table public.audit_log enable trigger audit_log_no_update;
end $$;

-- Attacker recompute strategies: make every row with id >= p_from hash
-- correctly again after an edit or a delete.
--
-- replay: copy the rows, delete them, insert them again in id order (same id,
-- created_at and content) through the live hash trigger, which stamps every
-- one of them hash_version 2.
create procedure anchor_test.recompute_replay(p_from bigint)
language plpgsql as $$
declare r record;
begin
  create temp table if not exists anchor_replay (like public.audit_log) on commit drop;
  delete from anchor_replay;
  insert into anchor_replay select * from public.audit_log a where a.id >= p_from;
  alter table public.audit_log disable trigger audit_log_no_delete;
  delete from public.audit_log a where a.id >= p_from;
  alter table public.audit_log enable trigger audit_log_no_delete;
  for r in select * from anchor_replay order by id loop
    insert into public.audit_log (id, action, detail, user_id, user_email, ip, created_at, subject_id)
    values (r.id, r.action, r.detail, r.user_id, r.user_email, r.ip, r.created_at, r.subject_id);
  end loop;
end $$;

-- oracle: repeatedly set the first flagged row (id >= p_from) to the hash
-- verify_audit_chain() expects, chained to the previous row by id.
create procedure anchor_test.recompute_oracle(p_from bigint)
language plpgsql as $$
declare v record; prev text; n int := 0;
begin
  alter table public.audit_log disable trigger audit_log_no_update;
  loop
    select b.id, b.expected_hash into v
      from public.verify_audit_chain() b
     where b.id >= p_from
     order by b.id
     limit 1;
    exit when not found;
    select a.row_hash into prev from public.audit_log a where a.id < v.id order by a.id desc limit 1;
    update public.audit_log a
       set prev_hash = coalesce(prev, repeat('0', 64)), row_hash = v.expected_hash
     where a.id = v.id;
    n := n + 1;
    if n > 100000 then raise exception 'oracle recompute did not converge'; end if;
  end loop;
  alter table public.audit_log enable trigger audit_log_no_update;
end $$;

-- sql_v2: direct computation with private.audit_row_hash_v2(), re-linking
-- every row to the one before it by id and stamping it hash_version 2 — what
-- an administrator does who never touches the trigger or the verifier.
create procedure anchor_test.recompute_sql_v2(p_from bigint)
language plpgsql
set search_path = public, extensions, pg_catalog
as $$
declare r record; prev text; h text;
begin
  select a.row_hash into prev from public.audit_log a where a.id < p_from order by a.id desc limit 1;
  prev := coalesce(prev, repeat('0', 64));
  alter table public.audit_log disable trigger audit_log_no_update;
  for r in select * from public.audit_log a where a.id >= p_from order by a.id loop
    h := private.audit_row_hash_v2(prev, r.id, r.action, r.detail, r.user_id, r.user_email, r.ip,
                                   r.created_at, r.subject_id);
    update public.audit_log a set prev_hash = prev, row_hash = h, hash_version = 2 where a.id = r.id;
    prev := h;
  end loop;
  alter table public.audit_log enable trigger audit_log_no_update;
end $$;

-- sql_v1 (downgrade): relabel every row from p_from on as hash_version 1 and
-- hash it with the version 1 formula over the row before it by id. Not a
-- default recompute strategy: case viii_d uses it to ask whether relabelling
-- version 2 rows gets a rewrite past the verifier.
create procedure anchor_test.recompute_sql_v1(p_from bigint)
language plpgsql
set search_path = public, extensions, pg_catalog
set "TimeZone" = 'UTC'
as $$
declare r record; prev text; h text;
begin
  select a.row_hash into prev from public.audit_log a where a.id < p_from order by a.id desc limit 1;
  prev := coalesce(prev, repeat('0', 64));
  alter table public.audit_log disable trigger audit_log_no_update;
  for r in select * from public.audit_log a where a.id >= p_from order by a.id loop
    h := encode(digest(concat_ws('|', prev, r.action, coalesce(r.detail, ''),
                                 coalesce(r.user_id::text, ''), coalesce(r.user_email, ''),
                                 r.created_at::text), 'sha256'), 'hex');
    update public.audit_log a set prev_hash = prev, row_hash = h, hash_version = 1 where a.id = r.id;
    prev := h;
  end loop;
  alter table public.audit_log enable trigger audit_log_no_update;
end $$;

create procedure anchor_test.recompute(p_from bigint, p_strategy text)
language plpgsql as $$
begin
  case p_strategy
    when 'replay' then call anchor_test.recompute_replay(p_from);
    when 'oracle' then call anchor_test.recompute_oracle(p_from);
    when 'sql_v2' then call anchor_test.recompute_sql_v2(p_from);
    when 'sql_v1' then call anchor_test.recompute_sql_v1(p_from);
    else raise exception 'unknown recompute strategy %', p_strategy;
  end case;
end $$;

-- Everything the detectors look at, as one JSON object. Anchored rows are
-- rendered like GET /api/audit/head renders the head (UTC timestamptz).
create function anchor_test.state(p_anchor_ids bigint[]) returns json
language sql stable
set "TimeZone" = 'UTC'
as $$
  select json_build_object(
    'rows', (select count(*) from public.audit_log),
    'max_id', (select max(a.id) from public.audit_log a),
    'verify_broken', (select coalesce(json_agg(v.id order by v.id), '[]'::json)
                        from public.verify_audit_chain() v),
    'linear_violations', (select coalesce(json_agg(l.id order by l.id), '[]'::json)
                            from anchor_test.linear_violations() l),
    'created_at_regressions', (select coalesce(json_agg(c.id order by c.id), '[]'::json)
                                 from anchor_test.created_at_regressions() c),
    'version_order_violations', (select coalesce(json_agg(o.id order by o.id), '[]'::json)
                                   from anchor_test.version_order_violations() o),
    'hash_versions', (select json_build_object(
                               'v1', count(*) filter (where a.hash_version = 1),
                               'v2', count(*) filter (where a.hash_version = 2))
                        from public.audit_log a),
    -- ground truth, not a detector: what differs from the pristine snapshot
    'tampered', json_build_object(
      'changed', (select coalesce(json_agg(a.id order by a.id), '[]'::json)
                    from public.audit_log a join anchor_test.pristine p on p.id = a.id
                   where a::text is distinct from p::text),
      'added', (select coalesce(json_agg(a.id order by a.id), '[]'::json)
                  from public.audit_log a
                 where not exists (select 1 from anchor_test.pristine p where p.id = a.id)),
      'removed', (select coalesce(json_agg(p.id order by p.id), '[]'::json)
                    from anchor_test.pristine p
                   where not exists (select 1 from public.audit_log a where a.id = p.id))),
    'head', (select json_build_object('id', h.id, 'row_hash', h.row_hash, 'created_at', h.created_at)
               from public.audit_chain_head() h),
    'anchor_rows', (select coalesce(json_object_agg(x.id::text,
                       (select json_build_object('id', a.id, 'row_hash', a.row_hash, 'created_at', a.created_at)
                          from public.audit_log a where a.id = x.id)), '{}'::json)
                      from unnest(p_anchor_ids) as x(id))
  )
$$;
