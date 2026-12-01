-- Removes Viewer accounts. Refuses while any profile is still a Viewer: change those people to
-- 'member' (or delete them) first. An enum value cannot be dropped, so on an enum column the
-- 'viewer' value stays, unused.
begin;

do $$
begin
  if exists (select 1 from public.profiles where org_role::text = 'viewer') then
    raise exception 'Some profiles are still Viewers. Change their org_role first.';
  end if;
end
$$;

-- set_profile_org_role() goes back to the live body read on 2026-11-30.
create or replace function public.set_profile_org_role(p_user_id uuid, p_org_role text)
returns void
language plpgsql security invoker set search_path to '' as $$
begin
  if not public.is_god_admin() then
    raise exception 'Only a God Admin can change organization roles.';
  end if;
  if p_org_role not in ('member', 'god_admin') then
    raise exception 'Organization role must be member or god_admin.';
  end if;
  if p_user_id = auth.uid() and p_org_role <> 'god_admin' then
    raise exception 'You cannot remove your own God Admin access.';
  end if;

  update public.profiles set org_role = p_org_role where id = p_user_id;
  if not found then raise exception 'Employee not found.'; end if;
  if p_org_role = 'god_admin' then
    delete from public.team_memberships where user_id = p_user_id;
  end if;
end
$$;

drop trigger if exists profiles_viewer_leaves_teams on public.profiles;
drop trigger if exists team_memberships_refuse_viewer on public.team_memberships;
drop trigger if exists requests_refuse_viewer on public.requests;
drop function if exists public.viewer_leaves_teams();
drop function if exists public.refuse_viewer_membership();
drop function if exists public.refuse_viewer_request();

do $$
begin
  if exists (
    select 1 from pg_constraint
     where conrelid = 'public.profiles'::regclass and conname = 'profiles_org_role_check'
  ) then
    alter table public.profiles drop constraint profiles_org_role_check;
    alter table public.profiles
      add constraint profiles_org_role_check check (org_role in ('member', 'god_admin'));
  end if;
end
$$;

commit;

-- who_is_off() and team_directory() go back to their 202610140001 bodies.
begin;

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
begin
  if not exists (select 1 from profiles me where me.id = auth.uid() and me.is_active) then
    raise exception 'Not authenticated.';
  end if;
  return query
    select r.id, r.requester_id, r.status::text, l.pto_type_id, l.start_date::date,
           l.end_date::date, l.holiday_id, l.holiday_name::text
    from requests r
    join request_lines l on l.request_id = r.id
    join profiles p on p.id = r.requester_id
    where p.is_active
      and r.status in ('approved', 'pending');
end
$$;

-- The roster behind the team and person filters and the Timeline rows. Names and teams only.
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
    where p.is_active;
end
$$;

revoke execute on function public.who_is_off() from public;
revoke execute on function public.team_directory() from public;
grant execute on function public.who_is_off() to authenticated;
grant execute on function public.team_directory() to authenticated;
-- Supabase grants new functions to anon by default; anon exists on Supabase but not in the tests.
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke execute on function public.who_is_off() from anon;
    revoke execute on function public.team_directory() from anon;
  end if;
end
$$;

commit;
