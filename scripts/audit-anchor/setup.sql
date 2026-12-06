-- Test-only helpers for scripts/audit-anchor-tamper-test.sh.
-- Loaded into the THROWAWAY local database that script starts (its own
-- project_id and volume), never into a shared or linked database, and never
-- part of supabase/migrations. Runs as postgres.
--
-- Everything that touches public.audit_log here is either test scaffolding
-- (snapshot / restore of the pristine state between cases) or an attacker's
-- tool. The attacker never re-implements the row-hash formula: it either
-- replays rows through the live hash trigger or asks verify_audit_chain()
-- what hash it expects, so the same attacks keep working when the trigger
-- and the verifier move to a new encoding (hash_version 2). recompute_sql_v1
-- is the explicit v1 formula, kept only as a cross-check.
set client_min_messages = warning;

drop schema if exists anchor_test cascade;
create schema anchor_test;

-- Ordinal of each seeded row → its id (row 10 is "the 10th seeded row").
create table anchor_test.seed_ids (ord int primary key, id bigint not null unique);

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

-- A stricter structural rule that is NOT in the repo: the chain must be
-- linear by id — each row's prev_hash is the row_hash of the row before it
-- by id (genesis for the first). verify_audit_chain() (20260923100000) also
-- accepts a row whose recorded prev_hash names ANY existing row, or genesis,
-- which is what cases v and vi exploit. p_allow lists documented historical
-- exceptions (production would need e.g. the 2026-09-23 race rows).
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

-- Attacker tool: give one forged or edited row the hash the verifier expects.
create procedure anchor_test.forge_hash(p_id bigint)
language plpgsql as $$
declare h text;
begin
  h := anchor_test.oracle_hash(p_id);
  if h is null then
    raise exception 'row % is not flagged by verify_audit_chain(); nothing to forge', p_id;
  end if;
  alter table public.audit_log disable trigger audit_log_no_update;
  update public.audit_log a set row_hash = h where a.id = p_id;
  alter table public.audit_log enable trigger audit_log_no_update;
end $$;

-- Attacker recompute strategies: make every row with id >= p_from hash
-- correctly again after an edit or a delete.
--
-- replay: copy the rows, delete them, insert them again in id order (same id,
-- created_at and content) through the live hash trigger.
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
    insert into public.audit_log (id, action, detail, user_id, user_email, ip, created_at)
    values (r.id, r.action, r.detail, r.user_id, r.user_email, r.ip, r.created_at);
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

-- sql_v1: the explicit v1 formula of audit_log_hash_trigger (20260923100000),
-- as the 20260510135540 backfill did. Cross-check only.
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
    update public.audit_log a set prev_hash = prev, row_hash = h where a.id = r.id;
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
    'head', (select json_build_object('id', h.id, 'row_hash', h.row_hash, 'created_at', h.created_at)
               from public.audit_chain_head() h),
    'anchor_rows', (select coalesce(json_object_agg(x.id::text,
                       (select json_build_object('id', a.id, 'row_hash', a.row_hash, 'created_at', a.created_at)
                          from public.audit_log a where a.id = x.id)), '{}'::json)
                      from unnest(p_anchor_ids) as x(id))
  )
$$;
