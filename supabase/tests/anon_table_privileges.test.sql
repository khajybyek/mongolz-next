-- Run against an isolated local database with all migrations applied
-- (`npm run test:sql`). Covers 20261207130000_revoke_anon_table_privileges:
-- the anon role holds no privilege on any table or view in `public`, a table
-- created afterwards does not start with one, an anon read stops at the
-- privilege check (42501) before any RLS policy expression runs, and the
-- pre-login RPC public.ping() stays callable.
-- Everything runs in one transaction and rolls back.
begin;

do $$
declare
  r record;
  leaked text := '';
begin
  for r in
    select c.relname, p.priv
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    cross join unnest(array['select','insert','update','delete','truncate','references','trigger']) as p(priv)
    where n.nspname = 'public'
      and c.relkind in ('r','p','v','m','f')
      and has_table_privilege('anon', c.oid, p.priv)
  loop
    leaked := leaked || r.relname || ':' || r.priv || ' ';
  end loop;
  if leaked <> '' then
    raise exception 'anon still holds table privileges in public: %', leaked;
  end if;
end $$;

-- A table created by a later migration (role postgres) must not start with an
-- anon grant.
create table public.__anon_default_priv_probe (id int);
do $$
begin
  if has_table_privilege('anon', 'public.__anon_default_priv_probe', 'select')
     or has_table_privilege('anon', 'public.__anon_default_priv_probe', 'insert') then
    raise exception 'default privileges still grant anon access to new public tables';
  end if;
  if not has_table_privilege('service_role', 'public.__anon_default_priv_probe', 'select') then
    raise exception 'service_role lost its default table privileges';
  end if;
end $$;

-- authenticated keeps the grants its policies rely on.
do $$
begin
  if not has_table_privilege('authenticated', 'public.cameras', 'select')
     or not has_table_privilege('authenticated', 'public.alerts', 'select')
     or not has_table_privilege('authenticated', 'public.faces', 'select') then
    raise exception 'authenticated lost a read grant it needs';
  end if;
end $$;

-- An anon read is refused by the privilege check itself. This is a refused
-- TABLE access, raised by the executor's permission check before any policy
-- is planned, so no private.* function call is attempted.
do $$
declare
  t text;
  refused boolean;
begin
  foreach t in array array['alert_rules','alerts','camera_permissions','cameras',
                           'clusters','faces','recordings','retention_policies',
                           'webhooks','audit_log'] loop
    refused := false;
    perform set_config('request.jwt.claims', jsonb_build_object('role','anon')::text, true);
    set local role anon;
    begin
      execute format('select 1 from public.%I limit 1', t);
    exception when insufficient_privilege then
      refused := true;
    end;
    reset role;
    perform set_config('request.jwt.claims', '', true);
    if not refused then
      raise exception 'anon read of public.% was not refused with 42501', t;
    end if;
  end loop;
end $$;

-- The anonymous uptime probe still works.
do $$
begin
  if not has_function_privilege('anon', 'public.ping()', 'execute') then
    raise exception 'anon lost EXECUTE on public.ping()';
  end if;
end $$;

rollback;
