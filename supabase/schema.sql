-- Nizam: database setup for Supabase
-- Paste this whole file into Supabase → SQL Editor → New query → Run.
-- Safe to run more than once.

-- 1) Profiles: one row per user (answers from the welcome questions)
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  first_name  text,
  last_name   text,
  email       text,
  gender      text check (gender in ('m','f','n')),
  birth_date  date,
  country     text,
  occupation  text,
  purposes    int[] not null default '{}',
  lang        text,
  daily_goal  int,
  created_at  timestamptz not null default now(),
  last_seen   timestamptz not null default now()
);

-- 2) Entries: every tracked session
create table if not exists public.entries (
  id          text primary key,
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  sphere      smallint not null check (sphere between 0 and 4),
  seconds     int not null check (seconds >= 0),
  ended_at    bigint not null,            -- milliseconds since 1970
  activity    text,
  deleted     boolean not null default false,
  updated_at  timestamptz not null default clock_timestamp()
);
create index if not exists entries_user_updated on public.entries (user_id, updated_at);

-- 3) Settings: goal, language, hidden spheres
create table if not exists public.user_settings (
  user_id     uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  data        jsonb not null default '{}',
  updated_at  timestamptz not null default clock_timestamp()
);

-- 4) Notes: short dated notes, optionally tied to a sphere
create table if not exists public.notes (
  id          text primary key,
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  sphere      smallint check (sphere between 0 and 4),
  day         date not null,
  body        text not null default '' check (char_length(body) <= 5000),
  deleted     boolean not null default false,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default clock_timestamp()
);
create index if not exists notes_user_updated on public.notes (user_id, updated_at);

-- 5) Admins: who may see the statistics page
create table if not exists public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

-- updated_at is always set by the server
create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$ begin new.updated_at := clock_timestamp(); return new; end $$;

drop trigger if exists entries_touch on public.entries;
create trigger entries_touch before insert or update on public.entries
  for each row execute function public.touch_updated_at();
drop trigger if exists notes_touch on public.notes;
create trigger notes_touch before insert or update on public.notes
  for each row execute function public.touch_updated_at();
drop trigger if exists settings_touch on public.user_settings;
create trigger settings_touch before insert or update on public.user_settings
  for each row execute function public.touch_updated_at();

-- Row Level Security: everyone sees and changes only their own rows
alter table public.profiles      enable row level security;
alter table public.entries       enable row level security;
alter table public.user_settings enable row level security;
alter table public.notes         enable row level security;
alter table public.admins        enable row level security;

drop policy if exists "own profile read"   on public.profiles;
drop policy if exists "own profile insert" on public.profiles;
drop policy if exists "own profile update" on public.profiles;
create policy "own profile read"   on public.profiles for select to authenticated using (id = auth.uid());
create policy "own profile insert" on public.profiles for insert to authenticated with check (id = auth.uid());
create policy "own profile update" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "own entries read"   on public.entries;
drop policy if exists "own entries insert" on public.entries;
drop policy if exists "own entries update" on public.entries;
create policy "own entries read"   on public.entries for select to authenticated using (user_id = auth.uid());
create policy "own entries insert" on public.entries for insert to authenticated with check (user_id = auth.uid());
create policy "own entries update" on public.entries for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "own settings read"   on public.user_settings;
drop policy if exists "own settings insert" on public.user_settings;
drop policy if exists "own settings update" on public.user_settings;
create policy "own settings read"   on public.user_settings for select to authenticated using (user_id = auth.uid());
create policy "own settings insert" on public.user_settings for insert to authenticated with check (user_id = auth.uid());
create policy "own settings update" on public.user_settings for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "own notes read"   on public.notes;
drop policy if exists "own notes insert" on public.notes;
drop policy if exists "own notes update" on public.notes;
create policy "own notes read"   on public.notes for select to authenticated using (user_id = auth.uid());
create policy "own notes insert" on public.notes for insert to authenticated with check (user_id = auth.uid());
create policy "own notes update" on public.notes for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
-- admins: no policies → nobody can read or change it from the app

-- Table access for signed-in users only (anonymous visitors get nothing)
revoke all on public.profiles, public.entries, public.notes, public.user_settings, public.admins from anon, authenticated;
grant select, insert, update on public.profiles, public.entries, public.notes, public.user_settings to authenticated;

-- Is the current user an admin?
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins where user_id = auth.uid())
$$;

-- Statistics for the admin page (only admins can call it)
create or replace function public.admin_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare r jsonb;
begin
  if not exists (select 1 from public.admins where user_id = auth.uid()) then
    raise exception 'not allowed';
  end if;
  select jsonb_build_object(
    'users',      (select count(*) from profiles),
    'new_today',  (select count(*) from profiles where created_at >= date_trunc('day', now())),
    'new_7d',     (select count(*) from profiles where created_at > now() - interval '7 days'),
    'new_30d',    (select count(*) from profiles where created_at > now() - interval '30 days'),
    'active_1d',  (select count(*) from profiles where last_seen > now() - interval '1 day'),
    'active_7d',  (select count(*) from profiles where last_seen > now() - interval '7 days'),
    'active_30d', (select count(*) from profiles where last_seen > now() - interval '30 days'),
    'avg_age',    (select round(avg(extract(year from age(birth_date)))::numeric, 1) from profiles where birth_date is not null),
    'hours',      (select round(coalesce(sum(seconds),0) / 3600.0) from entries where not deleted),
    'sessions',   (select count(*) from entries where not deleted),
    'countries',  (select coalesce(jsonb_agg(jsonb_build_object('k', country, 'n', n) order by n desc), '[]') from
                    (select country, count(*) n from profiles where country is not null group by country) x),
    'gender',     (select coalesce(jsonb_agg(jsonb_build_object('k', gender, 'n', n) order by n desc), '[]') from
                    (select gender, count(*) n from profiles where gender is not null group by gender) x),
    'occupation', (select coalesce(jsonb_agg(jsonb_build_object('k', occupation, 'n', n) order by n desc), '[]') from
                    (select occupation, count(*) n from profiles where occupation is not null group by occupation) x),
    'purposes',   (select coalesce(jsonb_agg(jsonb_build_object('k', p, 'n', n) order by n desc), '[]') from
                    (select unnest(purposes) p, count(*) n from profiles group by 1) x),
    'langs',      (select coalesce(jsonb_agg(jsonb_build_object('k', lang, 'n', n) order by n desc), '[]') from
                    (select lang, count(*) n from profiles where lang is not null group by lang) x),
    'ages',       (select coalesce(jsonb_agg(jsonb_build_object('k', g, 'n', n) order by g), '[]') from
                    (select case when a < 18 then '13–17' when a < 25 then '18–24' when a < 35 then '25–34'
                                 when a < 45 then '35–44' when a < 55 then '45–54' else '55+' end g, count(*) n
                       from (select extract(year from age(birth_date))::int a from profiles where birth_date is not null) y
                      group by 1) x),
    'spheres',    (select coalesce(jsonb_agg(jsonb_build_object('k', sphere, 'n', round(h)) order by sphere), '[]') from
                    (select sphere, sum(seconds) / 3600.0 h from entries where not deleted group by sphere) x),
    'signups',    (select coalesce(jsonb_agg(jsonb_build_object('d', d, 'n', n) order by d), '[]') from
                    (select to_char(date_trunc('day', created_at), 'YYYY-MM-DD') d, count(*) n from profiles
                      where created_at > now() - interval '30 days' group by 1) x),
    'recent',     (select coalesce(jsonb_agg(x order by x.created_at desc), '[]') from
                    (select first_name, last_name, country, created_at, last_seen from profiles
                      order by created_at desc limit 50) x)
  ) into r;
  return r;
end $$;

-- Let a user delete their own account and all their data
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from auth.users where id = auth.uid();
end $$;

revoke all on function public.is_admin(), public.admin_stats(), public.delete_my_account() from public, anon;
grant execute on function public.is_admin(), public.admin_stats(), public.delete_my_account() to authenticated;

-- Keep-alive: a tiny public function that a scheduled GitHub job calls every 2 days,
-- so the free project is never paused for inactivity. It reads no data.
create or replace function public.ping() returns int
language sql stable as $$ select 1 $$;
grant execute on function public.ping() to anon, authenticated;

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
