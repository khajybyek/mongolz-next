-- Privacy levels (P0–P3) and case-scoped face restoration.
--
-- A privacy level is separate from the system role. Admins and the super
-- admin start at P0 and, like everyone else, see only masked video. A privacy
-- officer (CPO) grants levels, adds users to a case and marks every face
-- attached to the case as tier 1 (designated person) or tier 2 (involved
-- person). Faces that are not attached are tier 3 (bystanders).
--
-- An active case member sees a face unmasked in that case's evidence clips
-- only when tier(face, case) <= member's level (no read-up). P3 restores
-- every face in the clip. Nobody approves a viewing; the grant is the
-- authorisation, and every grant is written to the case history and the
-- hash-chained audit ledger in the same transaction.
--
-- Writes go through service-role RPCs that re-check the acting privacy
-- officer (the web tier passes the verified caller as p_actor), the same
-- pattern as the rest of the guarded tables.

-- ---------------------------------------------------------------------------
-- Profiles: level + privacy-officer flag. Readable by the user's own session
-- (column grant), writable only by the service role.
-- ---------------------------------------------------------------------------
alter table public.profiles
  add column if not exists privacy_level smallint not null default 0
    constraint profiles_privacy_level_check check (privacy_level between 0 and 3),
  add column if not exists is_privacy_officer boolean not null default false;

grant select (privacy_level, is_privacy_officer) on public.profiles to authenticated;

comment on column public.profiles.privacy_level is
  'Privacy level P0–P3. Applies only inside cases the user is an active member of. Set by a privacy officer through set_privacy_level().';
comment on column public.profiles.is_privacy_officer is
  'Privacy officer (CPO): grants privacy levels, case membership and face tiers. Appointed by the operator with SQL; every change is audited by trigger.';

-- ---------------------------------------------------------------------------
-- Face tier inside a case. Existing attachments become tier 2 (involved).
-- ---------------------------------------------------------------------------
alter table public.incident_faces
  add column if not exists tier smallint not null default 2
    constraint incident_faces_tier_check check (tier in (1, 2));

comment on column public.incident_faces.tier is
  '1 = designated person (restored from P1), 2 = involved person (from P2). Unattached faces are bystanders (P3 only).';

-- ---------------------------------------------------------------------------
-- Case members.
-- ---------------------------------------------------------------------------
create table public.incident_members (
  incident_id uuid not null references public.incidents(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  added_by uuid references public.profiles(id) on delete set null,
  added_at timestamptz not null default now(),
  expires_at timestamptz,
  primary key (incident_id, user_id)
);
create index incident_members_user_idx on public.incident_members(user_id);

alter table public.incident_members enable row level security;

-- ---------------------------------------------------------------------------
-- Helpers.
-- ---------------------------------------------------------------------------
create or replace function private.is_privacy_officer()
returns boolean
language sql
stable
security definer
set search_path = private, public, pg_catalog
as $$
  select coalesce(
    (select p.is_privacy_officer from public.profiles p where p.id = auth.uid()),
    false)
$$;
revoke execute on function private.is_privacy_officer() from public, anon;
grant execute on function private.is_privacy_officer() to authenticated, service_role;

-- The member's privacy level in this case, or NULL when the user is not an
-- active member (no row, membership expired, or an auditor account).
create or replace function private.incident_level(p_incident uuid, p_user uuid)
returns smallint
language sql
stable
security definer
set search_path = private, public, pg_catalog
as $$
  select p.privacy_level
  from public.incident_members m
  join public.profiles p on p.id = m.user_id
  where m.incident_id = p_incident
    and m.user_id = p_user
    and (m.expires_at is null or m.expires_at > now())
    and p.role::text in ('admin', 'viewer')
$$;
revoke execute on function private.incident_level(uuid, uuid) from public, anon;
grant execute on function private.incident_level(uuid, uuid) to authenticated, service_role;
comment on function private.incident_level(uuid, uuid) is
  'Privacy level of an active case member, NULL for non-members, expired members and auditor accounts.';

-- Returns the acting privacy officer's e-mail or raises 42501.
create or replace function private.assert_privacy_officer(p_actor uuid)
returns text
language plpgsql
stable
security definer
set search_path = private, public, pg_catalog
as $$
declare
  v_email text;
begin
  select p.email into v_email
  from public.profiles p
  where p.id = p_actor and p.is_privacy_officer;
  if not found then
    raise exception 'forbidden: privacy officer required' using errcode = '42501';
  end if;
  return v_email;
end;
$$;
revoke execute on function private.assert_privacy_officer(uuid) from public, anon, authenticated;
grant execute on function private.assert_privacy_officer(uuid) to service_role;

-- ---------------------------------------------------------------------------
-- Read policies. Admin read policies from the incident workspace stay; these
-- are additional permissive policies.
-- ---------------------------------------------------------------------------
create policy "incident members: own, admin or privacy officer read" on public.incident_members
  for select to authenticated
  using (
    (select private.mfa_ok())
    and (
      user_id = (select auth.uid())
      or (select private.is_admin())
      or (select private.is_privacy_officer())
    )
  );

create policy "incidents: privacy officer read" on public.incidents
  for select to authenticated
  using ((select private.is_privacy_officer()) and (select private.mfa_ok()));
create policy "incidents: active member read" on public.incidents
  for select to authenticated
  using ((select private.mfa_ok()) and private.incident_level(id, (select auth.uid())) is not null);

create policy "incident faces: privacy officer read" on public.incident_faces
  for select to authenticated
  using ((select private.is_privacy_officer()) and (select private.mfa_ok()));
-- Members see only the attachments their level restores (no read-up).
create policy "incident faces: member read within level" on public.incident_faces
  for select to authenticated
  using ((select private.mfa_ok()) and tier <= private.incident_level(incident_id, (select auth.uid())));

create policy "incident recordings: active member read" on public.incident_recordings
  for select to authenticated
  using ((select private.mfa_ok()) and private.incident_level(incident_id, (select auth.uid())) is not null);

revoke all on table public.incident_members from public, anon, authenticated;
grant select on table public.incident_members to authenticated;
grant all on table public.incident_members to service_role;

-- ---------------------------------------------------------------------------
-- Case history event types.
-- ---------------------------------------------------------------------------
-- safety: ok — the CHECK is dropped and re-added in one transaction with a strict superset of the allowed values, so no existing row can fail it.
alter table public.incident_events drop constraint incident_events_event_type_check;
alter table public.incident_events add constraint incident_events_event_type_check check (event_type in (
  'created', 'updated', 'note_added', 'alert_attached', 'face_attached',
  'recording_attached', 'hold_changed', 'package_exported',
  'member_added', 'member_removed', 'tier_changed'
));

-- ---------------------------------------------------------------------------
-- Audit every change of privacy_level / is_privacy_officer, whichever path
-- made it (the RPC below or the operator's SQL). The RPC names the acting
-- officer through the transaction-local setting mongolz.privacy_actor.
-- ---------------------------------------------------------------------------
create or replace function private.audit_privacy_profile_change()
returns trigger
language plpgsql
security definer
set search_path = private, public, pg_catalog
as $$
declare
  v_actor uuid := coalesce(nullif(current_setting('mongolz.privacy_actor', true), '')::uuid, auth.uid());
  v_actor_email text;
begin
  if v_actor is not null then
    select email into v_actor_email from public.profiles where id = v_actor;
  end if;
  if new.privacy_level is distinct from old.privacy_level then
    insert into public.audit_log(action, detail, user_id, user_email)
      values ('PRIVACY_LEVEL_CHANGED',
              'user=' || new.id::text || ' (' || coalesce(new.email, '?') || ') · P'
                || old.privacy_level::text || '→P' || new.privacy_level::text,
              v_actor, v_actor_email);
  end if;
  if new.is_privacy_officer is distinct from old.is_privacy_officer then
    insert into public.audit_log(action, detail, user_id, user_email)
      values (case when new.is_privacy_officer then 'PRIVACY_OFFICER_APPOINTED' else 'PRIVACY_OFFICER_REMOVED' end,
              'user=' || new.id::text || ' (' || coalesce(new.email, '?') || ')',
              v_actor, v_actor_email);
  end if;
  return new;
end;
$$;
revoke execute on function private.audit_privacy_profile_change() from public, anon, authenticated;

create trigger profiles_audit_privacy_change
  after update of privacy_level, is_privacy_officer on public.profiles
  for each row execute function private.audit_privacy_profile_change();

-- ---------------------------------------------------------------------------
-- Service-role RPCs. p_actor is the verified caller; each RPC re-checks it.
-- ---------------------------------------------------------------------------
create or replace function public.set_privacy_level(p_user uuid, p_level smallint, p_actor uuid)
returns void
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_role text;
begin
  perform private.assert_privacy_officer(p_actor);
  if p_user = p_actor then
    raise exception 'forbidden: a privacy officer cannot change their own level' using errcode = '42501';
  end if;
  if p_level is null or p_level not between 0 and 3 then
    raise exception 'privacy level must be 0–3' using errcode = '22023';
  end if;
  select role::text into v_role from public.profiles where id = p_user;
  if not found then
    raise exception 'user not found' using errcode = 'P0002';
  end if;
  if v_role not in ('admin', 'viewer') and p_level > 0 then
    raise exception 'only admin or viewer accounts can hold a privacy level' using errcode = '22023';
  end if;
  perform set_config('mongolz.privacy_actor', p_actor::text, true);
  update public.profiles set privacy_level = p_level, updated_at = now()
    where id = p_user and privacy_level is distinct from p_level;
  perform set_config('mongolz.privacy_actor', '', true);
end;
$$;

create or replace function public.set_incident_member(
  p_incident uuid,
  p_user uuid,
  p_expires_at timestamptz,
  p_actor uuid
)
returns void
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_actor_email text := private.assert_privacy_officer(p_actor);
  v_role text;
  v_email text;
  v_level smallint;
begin
  if p_user = p_actor then
    raise exception 'forbidden: a privacy officer cannot add themselves to a case' using errcode = '42501';
  end if;
  if not exists (select 1 from public.incidents where id = p_incident) then
    raise exception 'incident not found' using errcode = 'P0002';
  end if;
  select role::text, email, privacy_level into v_role, v_email, v_level
    from public.profiles where id = p_user;
  if not found then
    raise exception 'user not found' using errcode = 'P0002';
  end if;
  if v_role not in ('admin', 'viewer') then
    raise exception 'only admin or viewer accounts can be case members' using errcode = '22023';
  end if;
  if p_expires_at is not null and p_expires_at <= now() then
    raise exception 'expiry must be in the future' using errcode = '22023';
  end if;

  insert into public.incident_members(incident_id, user_id, added_by, expires_at)
    values (p_incident, p_user, p_actor, p_expires_at)
    on conflict (incident_id, user_id) do update
      set expires_at = excluded.expires_at,
          added_by = excluded.added_by,
          added_at = now();

  update public.incidents set updated_at = now() where id = p_incident;
  insert into public.incident_events(incident_id, event_type, detail, actor_id, actor_email)
    values (p_incident, 'member_added',
            coalesce(v_email, p_user::text) || ' · P' || v_level::text
              || coalesce(' · expires=' || to_char(p_expires_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI"Z"'), ''),
            p_actor, v_actor_email);
  insert into public.audit_log(action, detail, user_id, user_email)
    values ('INCIDENT_MEMBER_ADDED',
            p_incident::text || ' · user=' || p_user::text || ' · P' || v_level::text
              || coalesce(' · expires=' || to_char(p_expires_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI"Z"'), ''),
            p_actor, v_actor_email);
end;
$$;

create or replace function public.remove_incident_member(p_incident uuid, p_user uuid, p_actor uuid)
returns boolean
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_actor_email text := private.assert_privacy_officer(p_actor);
  v_email text;
  v_removed integer;
begin
  delete from public.incident_members where incident_id = p_incident and user_id = p_user;
  get diagnostics v_removed = row_count;
  if v_removed = 0 then
    return false;
  end if;
  select email into v_email from public.profiles where id = p_user;
  update public.incidents set updated_at = now() where id = p_incident;
  insert into public.incident_events(incident_id, event_type, detail, actor_id, actor_email)
    values (p_incident, 'member_removed', coalesce(v_email, p_user::text), p_actor, v_actor_email);
  insert into public.audit_log(action, detail, user_id, user_email)
    values ('INCIDENT_MEMBER_REMOVED', p_incident::text || ' · user=' || p_user::text, p_actor, v_actor_email);
  return true;
end;
$$;

create or replace function public.set_incident_face_tier(
  p_incident uuid,
  p_face uuid,
  p_tier smallint,
  p_actor uuid
)
returns void
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_actor_email text := private.assert_privacy_officer(p_actor);
  v_old smallint;
begin
  if p_tier is null or p_tier not in (1, 2) then
    raise exception 'tier must be 1 or 2' using errcode = '22023';
  end if;
  select tier into v_old from public.incident_faces
    where incident_id = p_incident and face_id = p_face
    for update;
  if not found then
    raise exception 'face is not attached to this incident' using errcode = 'P0002';
  end if;
  if v_old = p_tier then
    return;
  end if;
  update public.incident_faces set tier = p_tier
    where incident_id = p_incident and face_id = p_face;
  update public.incidents set updated_at = now() where id = p_incident;
  insert into public.incident_events(incident_id, event_type, detail, actor_id, actor_email)
    values (p_incident, 'tier_changed',
            'face=' || p_face::text || ' · tier ' || v_old::text || '→' || p_tier::text,
            p_actor, v_actor_email);
  insert into public.audit_log(action, detail, user_id, user_email)
    values ('INCIDENT_FACE_TIER_CHANGED',
            p_incident::text || ' · face=' || p_face::text || ' · tier ' || v_old::text || '→' || p_tier::text,
            p_actor, v_actor_email);
end;
$$;

-- Faces the ML renderer restores for a given level: attached faces with
-- tier <= level, with the embedding it matches against. P0 gets nothing.
create or replace function public.incident_scope_faces(p_incident uuid, p_level smallint)
returns table (face_id uuid, tier smallint, embedding extensions.vector)
language sql
stable
security definer
set search_path = public, extensions, pg_catalog
as $$
  select f.id, i.tier, f.embedding
  from public.incident_faces i
  join public.faces f on f.id = i.face_id
  where i.incident_id = p_incident
    and i.tier <= coalesce(p_level, 0)
    and f.embedding is not null
  order by i.tier, f.id
$$;

revoke all on function public.set_privacy_level(uuid, smallint, uuid) from public, anon, authenticated;
revoke all on function public.set_incident_member(uuid, uuid, timestamptz, uuid) from public, anon, authenticated;
revoke all on function public.remove_incident_member(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.set_incident_face_tier(uuid, uuid, smallint, uuid) from public, anon, authenticated;
revoke all on function public.incident_scope_faces(uuid, smallint) from public, anon, authenticated;
grant execute on function public.set_privacy_level(uuid, smallint, uuid) to service_role;
grant execute on function public.set_incident_member(uuid, uuid, timestamptz, uuid) to service_role;
grant execute on function public.remove_incident_member(uuid, uuid, uuid) to service_role;
grant execute on function public.set_incident_face_tier(uuid, uuid, smallint, uuid) to service_role;
grant execute on function public.incident_scope_faces(uuid, smallint) to service_role;
