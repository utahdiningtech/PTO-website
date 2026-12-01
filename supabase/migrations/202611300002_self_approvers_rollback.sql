-- Rolls back 202611300002_self_approvers.sql. Requests already booked stay approved.
begin;

drop trigger if exists profiles_guard_owner_flags on public.profiles;
drop function if exists public.guard_profile_owner_flags();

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
  if p_requester = hr then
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

  foreach booked_id in array ids loop
    perform public.settle_request(booked_id);
  end loop;
  if exists (select 1 from requests where id = any (ids) and status <> 'approved') then
    raise exception 'The booking could not be approved. Nothing was saved.';
  end if;
  return ids;
end$$;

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
    case when public.is_god_admin() then bp.name end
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

alter table public.profiles
  drop column if exists self_approves,
  drop column if exists hidden_from_teams;

commit;
