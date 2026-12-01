-- Viewer accounts: a third org role, 'viewer', for someone who only watches who is off.
--
-- A Viewer signs in to the Dashboard and the Calendar and sees every approved time off as a
-- plain bar with a name. who_is_off() gives a Viewer no leave type, no holiday and no pending
-- requests, so the browser never receives them. A Viewer has no team, takes no time off and is
-- left out of everyone's timeline and directory.
--
-- Only HR sets the role. set_profile_org_role() already refuses anyone else, and the column
-- check below bounds the value. Every role comparison casts to text, so this runs whether
-- profiles.org_role is text with a check constraint (the repo's bootstrap) or an enum.
-- Additive and re-runnable.
begin;

-- 1. Allow the value.
do $$
declare
  v_type text;
  v_constraint record;
begin
  select c.data_type, c.udt_name into v_type
    from information_schema.columns c
   where c.table_schema = 'public' and c.table_name = 'profiles' and c.column_name = 'org_role';
  if v_type = 'USER-DEFINED' then
    execute format(
      'alter type %I add value if not exists %L',
      (select c.udt_name from information_schema.columns c
        where c.table_schema = 'public' and c.table_name = 'profiles'
          and c.column_name = 'org_role'),
      'viewer');
  else
    for v_constraint in
      select con.conname
        from pg_constraint con
       where con.conrelid = 'public.profiles'::regclass
         and con.contype = 'c'
         and pg_get_constraintdef(con.oid) like '%org_role%'
    loop
      execute format('alter table public.profiles drop constraint %I', v_constraint.conname);
    end loop;
    alter table public.profiles
      add constraint profiles_org_role_check
      check (org_role in ('member', 'god_admin', 'viewer'));
  end if;
end
$$;

-- The live set_profile_org_role() (read 2026-11-30) has its own allow list of member and
-- god_admin. This is that body with 'viewer' added; a Viewer, like HR, leaves their teams. It is
-- security definer so it runs the same on the bootstrap, which has no update policy on profiles;
-- the HR check comes first, as before.
create or replace function public.set_profile_org_role(p_user_id uuid, p_org_role text)
returns void
language plpgsql security definer set search_path to '' as $$
begin
  if not public.is_god_admin() then
    raise exception 'Only a God Admin can change organization roles.';
  end if;
  if p_org_role not in ('member', 'god_admin', 'viewer') then
    raise exception 'Organization role must be member, god_admin or viewer.';
  end if;
  if p_user_id = auth.uid() and p_org_role <> 'god_admin' then
    raise exception 'You cannot remove your own God Admin access.';
  end if;

  update public.profiles set org_role = p_org_role where id = p_user_id;
  if not found then raise exception 'Employee not found.'; end if;
  if p_org_role in ('god_admin', 'viewer') then
    delete from public.team_memberships where user_id = p_user_id;
  end if;
end
$$;

-- 2. A Viewer belongs to no team. Turning someone into a Viewer takes them off their teams, and
--    no membership can be added for a Viewer afterwards.
create or replace function public.viewer_leaves_teams()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from team_memberships where user_id = new.id;
  return new;
end
$$;

drop trigger if exists profiles_viewer_leaves_teams on public.profiles;
create trigger profiles_viewer_leaves_teams
  after update of org_role on public.profiles
  for each row
  when (new.org_role::text = 'viewer' and old.org_role::text is distinct from 'viewer')
  execute function public.viewer_leaves_teams();

create or replace function public.refuse_viewer_membership()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from profiles where id = new.user_id and org_role::text = 'viewer') then
    raise exception 'A Viewer account cannot belong to a team.';
  end if;
  return new;
end
$$;

drop trigger if exists team_memberships_refuse_viewer on public.team_memberships;
create trigger team_memberships_refuse_viewer
  before insert or update of user_id on public.team_memberships
  for each row execute function public.refuse_viewer_membership();

-- 3. A Viewer takes no time off, whoever files it (the Viewer, or HR booking for them).
create or replace function public.refuse_viewer_request()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from profiles where id = new.requester_id and org_role::text = 'viewer') then
    raise exception 'A Viewer account cannot have time off.';
  end if;
  return new;
end
$$;

drop trigger if exists requests_refuse_viewer on public.requests;
create trigger requests_refuse_viewer
  before insert or update of requester_id on public.requests
  for each row execute function public.refuse_viewer_request();

-- 4. who_is_off(): Viewers are never listed. A Viewer caller gets approved time off only, with
--    the leave type and the holiday removed.
create or replace function public.who_is_off()
returns table (
  request_id uuid,
  requester_id uuid,
  status text,
  pto_type_id uuid,
  start_date date,
  end_date date,
  holiday_id uuid,
  holiday_name text
)
language plpgsql stable security definer set search_path = public as $$
declare
  v_viewer boolean;
begin
  select me.org_role::text = 'viewer' into v_viewer
    from profiles me where me.id = auth.uid() and me.is_active;
  if not found then
    raise exception 'Not authenticated.';
  end if;
  return query
    select r.id, r.requester_id, r.status::text,
           case when v_viewer then null else l.pto_type_id end,
           l.start_date::date, l.end_date::date,
           case when v_viewer then null else l.holiday_id end,
           case when v_viewer then null else l.holiday_name::text end
    from requests r
    join request_lines l on l.request_id = r.id
    join profiles p on p.id = r.requester_id
    where p.is_active
      and p.org_role::text <> 'viewer'
      and (r.status::text = 'approved' or (r.status::text = 'pending' and not v_viewer));
end
$$;

-- 5. team_directory(): Viewers are not on anyone's roster.
create or replace function public.team_directory()
returns table (
  id uuid,
  name text,
  memberships jsonb
)
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from profiles me where me.id = auth.uid() and me.is_active) then
    raise exception 'Not authenticated.';
  end if;
  return query
    select p.id, p.name::text,
           coalesce(
             (select jsonb_agg(jsonb_build_object('team_id', m.team_id, 'role', m.role::text)
                               order by m.team_id)
              from team_memberships m where m.user_id = p.id),
             '[]'::jsonb
           )
    from profiles p
    where p.is_active
      and p.org_role::text <> 'viewer';
end
$$;

-- The trigger functions run only as triggers.
revoke execute on function public.viewer_leaves_teams() from public;
revoke execute on function public.refuse_viewer_membership() from public;
revoke execute on function public.refuse_viewer_request() from public;
revoke execute on function public.who_is_off() from public;
revoke execute on function public.team_directory() from public;
grant execute on function public.who_is_off() to authenticated;
grant execute on function public.team_directory() to authenticated;
-- Supabase grants new functions to anon and authenticated by default; neither role exists here
-- in the tests except authenticated.
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke execute on function public.viewer_leaves_teams() from anon;
    revoke execute on function public.refuse_viewer_membership() from anon;
    revoke execute on function public.refuse_viewer_request() from anon;
    revoke execute on function public.who_is_off() from anon;
    revoke execute on function public.team_directory() from anon;
  end if;
  revoke execute on function public.viewer_leaves_teams() from authenticated;
  revoke execute on function public.refuse_viewer_membership() from authenticated;
  revoke execute on function public.refuse_viewer_request() from authenticated;
end
$$;

commit;
