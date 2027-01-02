-- ============================================================
-- Leaderboards for everyone: top 10 people today / this week / this month.
-- Shown: first name + last initial, total time and hours per sphere.
-- People can switch themselves off (profiles.lb). Nothing else is shared.
-- Run once in the Supabase SQL editor. Safe to run again.
-- ============================================================
alter table public.profiles add column if not exists lb boolean not null default true;
create index if not exists entries_ended_idx on public.entries(ended_at);

create or replace function public.my_lb() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select lb from profiles where id = auth.uid()), true)
$$;

create or replace function public.set_lb(p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  update profiles set lb = coalesce(p_on, true) where id = auth.uid();
end $$;

-- p_from / p_to: milliseconds since 1970, at most 32 days apart.
create or replace function public.leaderboard(p_from bigint, p_to bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if p_to <= p_from or p_to - p_from > 32 * 86400000::bigint then raise exception 'bad range'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('me', z.me, 'nm', z.nm, 't', z.t, 's', z.s, 'rk', z.rk) order by z.rk), '[]') from (
    select r.* from (
      select a.*, row_number() over (order by a.t desc, a.nm) as rk from (
        select (p.id = auth.uid()) as me,
               coalesce(nullif(btrim(coalesce(btrim(p.first_name), '') ||
                 coalesce(' ' || left(nullif(btrim(p.last_name), ''), 1) || '.', '')), ''), '—') as nm,
               sum(e.seconds)::bigint as t,
               jsonb_build_array(
                 coalesce(sum(e.seconds) filter (where e.sphere = 0), 0),
                 coalesce(sum(e.seconds) filter (where e.sphere = 1), 0),
                 coalesce(sum(e.seconds) filter (where e.sphere = 2), 0),
                 coalesce(sum(e.seconds) filter (where e.sphere = 3), 0),
                 coalesce(sum(e.seconds) filter (where e.sphere = 4), 0)) as s
        from entries e
        join profiles p on p.id = e.user_id
        where not e.deleted and e.ended_at >= p_from and e.ended_at < p_to
        group by p.id, p.first_name, p.last_name
        having sum(e.seconds) > 0) a) r
    where r.rk <= 10 or r.me) z);
end $$;

revoke all on function public.my_lb(), public.set_lb(boolean), public.leaderboard(bigint, bigint) from public, anon;
grant execute on function public.my_lb(), public.set_lb(boolean), public.leaderboard(bigint, bigint) to authenticated;
