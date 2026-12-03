-- ============================================================
-- Groups: join with a code, weekly ranking of total time.
-- Members see only each other's name (first name + last initial),
-- weekly total and hours per sphere. Nothing else is shared.
-- ============================================================
create table if not exists public.groups (
  id          uuid primary key default gen_random_uuid(),
  code        text not null unique,
  name        text not null check (char_length(name) between 1 and 60),
  owner       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at  timestamptz not null default now()
);
create table if not exists public.group_members (
  group_id    uuid not null references public.groups(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  joined_at   timestamptz not null default now(),
  primary key (group_id, user_id)
);
create index if not exists group_members_user_idx on public.group_members(user_id);
create index if not exists entries_user_ended_idx on public.entries(user_id, ended_at);
alter table public.groups enable row level security;
alter table public.group_members enable row level security;
-- No direct access to these tables: everything goes through the functions below.
revoke all on public.groups, public.group_members from anon, authenticated;

create or replace function public.group_json(g public.groups) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', g.id, 'code', g.code, 'name', g.name, 'own', g.owner = auth.uid(),
    'n', (select count(*) from group_members m where m.group_id = g.id))
$$;

create or replace function public.create_group(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare g public.groups; c text; tries int := 0;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  p_name := btrim(coalesce(p_name, ''));
  if char_length(p_name) < 1 or char_length(p_name) > 60 then raise exception 'bad name'; end if;
  if (select count(*) from group_members where user_id = auth.uid()) >= 20 then raise exception 'too many groups'; end if;
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '')
      into c from generate_series(1, 6);
    exit when not exists (select 1 from groups where code = c);
    tries := tries + 1;
    if tries > 20 then raise exception 'try again'; end if;
  end loop;
  insert into groups(code, name, owner) values (c, p_name, auth.uid()) returning * into g;
  insert into group_members(group_id, user_id) values (g.id, auth.uid());
  return group_json(g);
end $$;

create or replace function public.join_group(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare g public.groups;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select * into g from groups where code = upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  if g.id is null then raise exception 'no such group'; end if;
  if not exists (select 1 from group_members where group_id = g.id and user_id = auth.uid()) then
    if (select count(*) from group_members where user_id = auth.uid()) >= 20 then raise exception 'too many groups'; end if;
    if (select count(*) from group_members where group_id = g.id) >= 200 then raise exception 'group full'; end if;
    insert into group_members(group_id, user_id) values (g.id, auth.uid());
  end if;
  return group_json(g);
end $$;

create or replace function public.leave_group(p_group uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from group_members where group_id = p_group and user_id = auth.uid();
  delete from groups g where g.id = p_group and not exists (select 1 from group_members m where m.group_id = g.id);
end $$;

create or replace function public.my_groups() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(group_json(g) order by m.joined_at), '[]')
  from group_members m join groups g on g.id = m.group_id
  where m.user_id = auth.uid()
$$;

-- Ranking for one week (p_from / p_to: milliseconds since 1970, at most 8 days apart).
create or replace function public.group_board(p_group uuid, p_from bigint, p_to bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from group_members where group_id = p_group and user_id = auth.uid()) then
    raise exception 'not a member';
  end if;
  if p_to <= p_from or p_to - p_from > 8 * 86400000 then raise exception 'bad range'; end if;
  return (select coalesce(jsonb_agg(x order by x.t desc, x.nm), '[]') from (
    select (m.user_id = auth.uid()) as me,
           coalesce(nullif(btrim(coalesce(btrim(p.first_name), '') ||
             coalesce(' ' || left(nullif(btrim(p.last_name), ''), 1) || '.', '')), ''), '—') as nm,
           coalesce(sum(e.seconds), 0)::bigint as t,
           jsonb_build_array(
             coalesce(sum(e.seconds) filter (where e.sphere = 0), 0),
             coalesce(sum(e.seconds) filter (where e.sphere = 1), 0),
             coalesce(sum(e.seconds) filter (where e.sphere = 2), 0),
             coalesce(sum(e.seconds) filter (where e.sphere = 3), 0),
             coalesce(sum(e.seconds) filter (where e.sphere = 4), 0)) as s
    from group_members m
    left join profiles p on p.id = m.user_id
    left join entries e on e.user_id = m.user_id and not e.deleted and e.ended_at >= p_from and e.ended_at < p_to
    where m.group_id = p_group
    group by m.user_id, p.first_name, p.last_name) x);
end $$;

revoke all on function public.group_json(public.groups), public.create_group(text), public.join_group(text),
  public.leave_group(uuid), public.my_groups(), public.group_board(uuid, bigint, bigint) from public, anon;
grant execute on function public.create_group(text), public.join_group(text),
  public.leave_group(uuid), public.my_groups(), public.group_board(uuid, bigint, bigint) to authenticated;
