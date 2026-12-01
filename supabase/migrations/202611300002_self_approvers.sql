-- Self-approvers and accounts hidden from team settings.
--
-- profiles.self_approves: the person books their own time off through book_requests_for(). The
-- booking may use any past date and is approved on the spot with their own HR stamp, the same as
-- when HR books for someone else. Only Duc Nam Nguyen and Hannah have it.
--
-- profiles.hidden_from_teams: team settings leave the person out of every member list and count.
-- Membership itself is unchanged, so requests still route as before. Set for Duc Nam Nguyen's two
-- accounts (HR and employee).
--
-- Neither flag has a UI. A browser session cannot change either one, including HR's; only a
-- migration or the service role (auth.uid() is null) can.
--
-- book_requests_for() is the live body read on 2026-11-30, changed only at the self check.
-- Re-runnable.
begin;

alter table public.profiles
  add column if not exists self_approves boolean not null default false,
  add column if not exists hidden_from_teams boolean not null default false;

create or replace function public.guard_profile_owner_flags()
returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.self_approves or new.hidden_from_teams then
      raise exception 'These account settings can only be changed in the database.';
    end if;
  elsif new.self_approves is distinct from old.self_approves
     or new.hidden_from_teams is distinct from old.hidden_from_teams then
    raise exception 'These account settings can only be changed in the database.';
  end if;
  return new;
end
$$;

drop trigger if exists profiles_guard_owner_flags on public.profiles;
create trigger profiles_guard_owner_flags
  before insert or update on public.profiles
  for each row execute function public.guard_profile_owner_flags();

create or replace function public.book_requests_for(p_requester uuid, p_requests jsonb)
returns uuid[]
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  hr uuid := auth.uid();
  ids uuid[];
  booked_id uuid;
  needs_manager boolean;
  manager_override boolean;
begin
  if not public.is_god_admin() then
    raise exception 'Only HR can book time off for someone else.';
  end if;
  if p_requester is null then
    raise exception 'Choose who this time off is for.';
  end if;
  -- A self-approver books their own time off here; every other HR account uses a normal request.
  if p_requester = hr
     and not exists (select 1 from profiles where id = hr and self_approves) then
    raise exception 'Use a normal request for your own time off.';
  end if;
  if not exists (select 1 from profiles where id = p_requester and is_active) then
    raise exception 'That account is not active, so time off cannot be booked for it.';
  end if;

  ids := public.submit_requests_as(p_requester, p_requests, hr);

  needs_manager := public.has_team_approver(p_requester);
  manager_override := not exists (
    select 1
    from team_memberships mine
    join team_memberships theirs on theirs.team_id = mine.team_id
    where mine.user_id = hr and mine.role = 'admin' and theirs.user_id = p_requester
  );

  insert into hr_bookings (request_id, booked_by)
  select unnest(ids), hr;

  update requests
  set god_stamp_by = hr,
      god_stamp_at = now(),
      team_stamp_by = case when needs_manager then hr end,
      team_stamp_at = case when needs_manager then now() end,
      team_stamp_override = needs_manager and manager_override
  where id = any (ids);

  -- Settle now rather than waiting for the deferred trigger at commit, so a failure surfaces here.
  foreach booked_id in array ids loop
    perform public.settle_request(booked_id);
  end loop;
  if exists (select 1 from requests where id = any (ids) and status <> 'approved') then
    raise exception 'The booking could not be approved. Nothing was saved.';
  end if;
  return ids;
end$$;

-- A self-booking is not "booked by HR" for anyone else: booked_by_name stays empty for it.
create or replace function public.request_stamp_facts(p_request_id uuid default null)
returns table (
  request_id uuid,
  team_na_now boolean,
  god_na_now boolean,
  team_stamp_by_name text,
  team_stamp_by_role text,
  god_stamp_by_name text,
  god_stamp_by_role text,
  team_stamp_override_of_name text,
  decided_by_name text,
  booked_by_name text
)
language sql stable security definer set search_path = public as $$
  select
    r.id,
    not public.has_team_approver(r.requester_id),
    not public.has_god_approver(r.requester_id),
    tp.name,
    public.stamp_display_role(tp.id),
    gp.name,
    public.stamp_display_role(gp.id),
    op.name,
    dp.name,
    -- Only HR learns that a request was booked by HR, and only when HR booked it for someone else.
    case when public.is_god_admin() and hb.booked_by <> r.requester_id then bp.name end
  from requests r
  left join profiles tp on tp.id = r.team_stamp_by
  left join profiles gp on gp.id = r.god_stamp_by
  left join profiles op on op.id = r.team_stamp_override_of
  left join profiles dp on dp.id = r.decided_by
  left join hr_bookings hb on hb.request_id = r.id
  left join profiles bp on bp.id = hb.booked_by
  where (p_request_id is null or r.id = p_request_id)
    and (
      r.requester_id = auth.uid()
      or public.is_god_admin()
      or exists (
        select 1
        from team_memberships mine
        join team_memberships theirs on theirs.team_id = mine.team_id
        join profiles me on me.id = mine.user_id
        where mine.user_id = auth.uid()
          and mine.role = 'admin'
          and theirs.user_id = r.requester_id
          and me.is_active
      )
    )
$$;

-- The accounts (live ids, read 2026-11-30). In the tests these ids do not exist and nothing changes.
update public.profiles set self_approves = true
 where id in ('63a20843-b3ef-428d-a4f4-4818eb8af9c4',   -- Duc Nam Nguyen (HR)
              '476ca088-7a3b-47b8-82a0-6dcc8fd5b80b');  -- Hannah (HR)
update public.profiles set hidden_from_teams = true
 where id in ('63a20843-b3ef-428d-a4f4-4818eb8af9c4',   -- Duc Nam Nguyen (HR)
              '1e94201d-9dd5-4656-b434-4868c297e6b4');  -- Nam-employee

revoke execute on function public.guard_profile_owner_flags() from public;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke execute on function public.guard_profile_owner_flags() from anon;
  end if;
  revoke execute on function public.guard_profile_owner_flags() from authenticated;
end
$$;

commit;
