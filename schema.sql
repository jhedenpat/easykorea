-- =====================================================================
-- Hangul Path: Korean learning app  |  Supabase schema
-- Run once in: Supabase Dashboard > SQL Editor > New query > paste > Run
-- Safe to re-run: it uses "if not exists" and "create or replace".
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- tables ----------------------------------------------------
create table if not exists public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '',
  created_at   timestamptz not null default now()
);

create table if not exists public.access_codes (
  id           uuid primary key default gen_random_uuid(),
  code_hash    text not null unique,          -- sha256 of the code (letters and digits, upper case)
  code_display text,                          -- readable code, only for timed codes made by an admin
  kind         text not null check (kind in ('timed','unlimited','admin')),
  hours        integer check (hours is null or hours between 1 and 8760),
  max_uses     integer not null default 1 check (max_uses >= 1),
  uses         integer not null default 0,
  redeem_by    timestamptz,                   -- optional last day the code can be entered
  revoked      boolean not null default false,
  note         text,
  created_by   uuid references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now(),
  constraint timed_needs_hours check (kind <> 'timed' or hours is not null)
);

create table if not exists public.redemptions (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references public.profiles(id) on delete cascade,
  code_id      uuid not null references public.access_codes(id) on delete cascade,
  redeemed_at  timestamptz not null default now(),
  expires_at   timestamptz,                   -- null means the access never ends
  unique (user_id, code_id)
);
create index if not exists redemptions_user_idx on public.redemptions (user_id, expires_at);
create index if not exists redemptions_code_idx on public.redemptions (code_id);
create index if not exists access_codes_created_by_idx on public.access_codes (created_by);

create table if not exists public.progress (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  done       jsonb not null default '{}'::jsonb,
  xp         integer not null default 0,
  streak     integer not null default 0,
  last_day   date,
  method     text not null default 'mrl',
  mock       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

create table if not exists public.exam_results (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references public.profiles(id) on delete cascade,
  mode            text not null check (mode in ('r','l','f')),
  reading_score   integer check (reading_score between 0 and 100),
  listening_score integer check (listening_score between 0 and 100),
  total_score     integer not null,
  taken_at        timestamptz not null default now()
);
create index if not exists exam_results_user_idx on public.exam_results (user_id, taken_at desc);

-- ---------- helper functions (not callable from the app) ---------------
create or replace function public.norm_code(p text) returns text
language sql immutable set search_path = ''
as $$ select upper(regexp_replace(coalesce(p, ''), '[^A-Za-z0-9]', '', 'g')) $$;

create or replace function public.hash_code(p text) returns text
language sql immutable set search_path = ''
as $$ select encode(extensions.digest(convert_to(public.norm_code(p), 'utf8'), 'sha256'), 'hex') $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.redemptions r
    join public.access_codes c on c.id = r.code_id
    where r.user_id = (select auth.uid())
      and c.kind = 'admin' and not c.revoked
      and (r.expires_at is null or r.expires_at > now())
  )
$$;

create or replace function public.has_access() returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.redemptions r
    join public.access_codes c on c.id = r.code_id
    where r.user_id = (select auth.uid())
      and not c.revoked
      and (r.expires_at is null or r.expires_at > now())
  )
$$;

-- ---------- functions the app calls -------------------------------------
create or replace function public.my_access() returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare r record; nm text;
begin
  select r2.expires_at, c.kind into r
  from public.redemptions r2
  join public.access_codes c on c.id = r2.code_id
  where r2.user_id = (select auth.uid()) and not c.revoked
    and (r2.expires_at is null or r2.expires_at > now())
  order by (c.kind = 'admin') desc, (r2.expires_at is null) desc, r2.expires_at desc
  limit 1;
  if not found then return jsonb_build_object('ok', false, 'error', 'no_access'); end if;
  select display_name into nm from public.profiles where id = (select auth.uid());
  return jsonb_build_object('ok', true, 'kind', r.kind, 'expires_at', r.expires_at,
                            'name', coalesce(nm, ''), 'is_admin', public.is_admin(), 'server_time', now());
end $$;

create or replace function public.redeem_code(p_code text, p_name text default '') returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  c public.access_codes; r public.redemptions;
  nm text := left(trim(coalesce(p_name, '')), 60);
begin
  if uid is null then return jsonb_build_object('ok', false, 'error', 'not_signed_in'); end if;
  select * into c from public.access_codes where code_hash = public.hash_code(p_code) for update;
  if not found or c.revoked then return jsonb_build_object('ok', false, 'error', 'invalid_code'); end if;

  select * into r from public.redemptions where user_id = uid and code_id = c.id;
  if found then
    if r.expires_at is not null and r.expires_at <= now() then
      return jsonb_build_object('ok', false, 'error', 'expired');
    end if;
  else
    if c.redeem_by is not null and c.redeem_by < now() then
      return jsonb_build_object('ok', false, 'error', 'code_closed');
    end if;
    if c.uses >= c.max_uses then return jsonb_build_object('ok', false, 'error', 'code_used_up'); end if;
  end if;

  insert into public.profiles (id, display_name) values (uid, nm)
  on conflict (id) do update
    set display_name = case when excluded.display_name <> '' then excluded.display_name else public.profiles.display_name end;

  if r.id is null then
    insert into public.redemptions (user_id, code_id, expires_at)
    values (uid, c.id, case when c.kind = 'timed' then now() + make_interval(hours => c.hours) else null end);
    update public.access_codes set uses = uses + 1 where id = c.id;
  end if;
  return public.my_access();
end $$;

-- ---------- admin-only functions -----------------------------------------
-- (when upgrading an older database, first run: drop function if exists public.admin_create_code(integer, integer, text);)
create or replace function public.admin_create_code(
  p_kind text default 'timed',
  p_hours integer default null,
  p_max_uses integer default 1,
  p_note text default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  al text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; raw text := ''; b bytea; i integer;
  pre text; disp text; cid uuid; hrs integer;
begin
  if not public.is_admin() then raise exception 'admin only' using errcode = '42501'; end if;
  if p_kind is null or p_kind not in ('timed', 'unlimited', 'admin') then
    raise exception 'kind must be timed, unlimited or admin';
  end if;
  if p_kind = 'timed' then
    if p_hours is null or p_hours < 1 or p_hours > 8760 then raise exception 'hours must be between 1 and 8760'; end if;
    hrs := p_hours;
  else
    hrs := null;
  end if;
  if p_max_uses is null or p_max_uses < 1 or p_max_uses > 1000 then raise exception 'max_uses must be between 1 and 1000'; end if;
  pre := case p_kind when 'timed' then 'HP' when 'unlimited' then 'VIP' else 'ADM' end;
  b := extensions.gen_random_bytes(16);
  for i in 0..15 loop raw := raw || substr(al, (get_byte(b, i) % 32) + 1, 1); end loop;
  disp := pre || '-' || substr(raw,1,4) || '-' || substr(raw,5,4) || '-' || substr(raw,9,4) || '-' || substr(raw,13,4);
  insert into public.access_codes (code_hash, code_display, kind, hours, max_uses, note, created_by)
  values (public.hash_code(disp), disp, p_kind, hrs, p_max_uses, p_note, (select auth.uid()))
  returning id into cid;
  return jsonb_build_object('id', cid, 'code', disp, 'kind', p_kind, 'hours', hrs, 'max_uses', p_max_uses);
end $$;

create or replace function public.admin_list_codes(p_limit integer default 30) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not public.is_admin() then raise exception 'admin only' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.created_at desc) from (
      select id, code_display as code, kind, hours, max_uses, uses, revoked, note, created_at
      from public.access_codes order by created_at desc limit least(greatest(coalesce(p_limit, 30), 1), 200)
    ) x
  ), '[]'::jsonb);
end $$;

create or replace function public.admin_revoke_code(p_id uuid, p_revoked boolean default true) returns jsonb
language plpgsql security definer set search_path = ''
as $$
begin
  if not public.is_admin() then raise exception 'admin only' using errcode = '42501'; end if;
  update public.access_codes set revoked = coalesce(p_revoked, true) where id = p_id;
  return jsonb_build_object('ok', found);
end $$;

-- ---------- row level security -------------------------------------------
alter table public.profiles      enable row level security;
alter table public.access_codes  enable row level security;   -- no policies: only the functions above can touch it
alter table public.redemptions   enable row level security;
alter table public.progress      enable row level security;
alter table public.exam_results  enable row level security;

drop policy if exists profiles_select_own on public.profiles;
create policy profiles_select_own on public.profiles for select to authenticated
  using (id = (select auth.uid()));

drop policy if exists redemptions_select_own on public.redemptions;
create policy redemptions_select_own on public.redemptions for select to authenticated
  using (user_id = (select auth.uid()));

drop policy if exists progress_select_own on public.progress;
create policy progress_select_own on public.progress for select to authenticated
  using (user_id = (select auth.uid()));
drop policy if exists progress_insert_own on public.progress;
create policy progress_insert_own on public.progress for insert to authenticated
  with check (user_id = (select auth.uid()) and public.has_access());
drop policy if exists progress_update_own on public.progress;
create policy progress_update_own on public.progress for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.has_access());

drop policy if exists results_select_own on public.exam_results;
create policy results_select_own on public.exam_results for select to authenticated
  using (user_id = (select auth.uid()));
drop policy if exists results_insert_own on public.exam_results;
create policy results_insert_own on public.exam_results for insert to authenticated
  with check (user_id = (select auth.uid()) and public.has_access());

-- ---------- permissions ----------------------------------------------------
revoke all on all tables in schema public from anon;
revoke all on public.access_codes from authenticated;
revoke insert, update, delete on public.profiles, public.redemptions from authenticated;

revoke execute on all functions in schema public from public, anon;
revoke execute on function public.norm_code(text), public.hash_code(text) from authenticated;
grant execute on function public.my_access() to authenticated;
grant execute on function public.redeem_code(text, text) to authenticated;
grant execute on function public.admin_create_code(text, integer, integer, text) to authenticated;
grant execute on function public.admin_list_codes(integer) to authenticated;
grant execute on function public.admin_revoke_code(uuid, boolean) to authenticated;
grant execute on function public.has_access(), public.is_admin() to authenticated;

-- ---------- starter codes ---------------------------------------------------
-- Same admin and unlimited codes the app used before. Only the scrambled form is stored.
insert into public.access_codes (code_hash, kind, max_uses, note) values
  ('105cbd51b1798096e965d71cac0579d838fed4b9303dd824016a66acc52240e0', 'admin',     1000,   'Starter admin code'),
  ('ce61a22910607b7aa941ae40303c2623d46600197ea9461f9eea4bd1b83802b7', 'unlimited', 100000, 'Starter unlimited code')
on conflict (code_hash) do nothing;

-- =====================================================================
-- Upgrade: study time is metered on the server (counts only while the app is open)
-- =====================================================================
alter table public.redemptions
  add column if not exists seconds_allowed integer,
  add column if not exists seconds_used integer not null default 0,
  add column if not exists last_ping timestamptz;
alter table public.profiles add column if not exists last_seen timestamptz;

create or replace function public.has_access() returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.redemptions r
    join public.access_codes c on c.id = r.code_id
    where r.user_id = (select auth.uid()) and not c.revoked
      and (c.kind <> 'timed' or r.seconds_used < coalesce(r.seconds_allowed, 0))
  )
$$;

create or replace function public.my_access() returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare r record; nm text;
begin
  select c.kind as kind, (r2.seconds_allowed - r2.seconds_used) as rem into r
  from public.redemptions r2
  join public.access_codes c on c.id = r2.code_id
  where r2.user_id = (select auth.uid()) and not c.revoked
    and (c.kind <> 'timed' or r2.seconds_used < coalesce(r2.seconds_allowed, 0))
  order by (c.kind = 'admin') desc, (c.kind <> 'timed') desc, (r2.seconds_allowed - r2.seconds_used) desc nulls last
  limit 1;
  if not found then return jsonb_build_object('ok', false, 'error', 'no_access'); end if;
  select display_name into nm from public.profiles where id = (select auth.uid());
  return jsonb_build_object('ok', true, 'kind', r.kind,
    'seconds_left', case when r.kind = 'timed' then r.rem else null end, 'expires_at', null,
    'name', coalesce(nm, ''), 'is_admin', public.is_admin(), 'server_time', now());
end $$;

create or replace function public.redeem_code(p_code text, p_name text default '') returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  c public.access_codes; r public.redemptions;
  nm text := left(trim(coalesce(p_name, '')), 60);
begin
  if uid is null then return jsonb_build_object('ok', false, 'error', 'not_signed_in'); end if;
  select * into c from public.access_codes where code_hash = public.hash_code(p_code) for update;
  if not found or c.revoked then return jsonb_build_object('ok', false, 'error', 'invalid_code'); end if;

  select * into r from public.redemptions where user_id = uid and code_id = c.id;
  if found then
    if c.kind = 'timed' and r.seconds_used >= coalesce(r.seconds_allowed, 0) then
      return jsonb_build_object('ok', false, 'error', 'expired');
    end if;
  else
    if c.redeem_by is not null and c.redeem_by < now() then
      return jsonb_build_object('ok', false, 'error', 'code_closed');
    end if;
    if c.uses >= c.max_uses then return jsonb_build_object('ok', false, 'error', 'code_used_up'); end if;
  end if;

  insert into public.profiles (id, display_name, last_seen) values (uid, nm, now())
  on conflict (id) do update
    set display_name = case when excluded.display_name <> '' then excluded.display_name else public.profiles.display_name end,
        last_seen = now();

  if r.id is null then
    insert into public.redemptions (user_id, code_id, seconds_allowed)
    values (uid, c.id, case when c.kind = 'timed' then c.hours * 3600 else null end);
    update public.access_codes set uses = uses + 1 where id = c.id;
  end if;
  return public.my_access();
end $$;

-- The app calls this every 30 seconds while it is open and visible. Study time is counted here.
create or replace function public.ping_usage() returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare uid uuid := (select auth.uid()); r public.redemptions; has_free boolean; delta numeric;
begin
  if uid is null then return jsonb_build_object('ok', false, 'error', 'not_signed_in'); end if;
  update public.profiles set last_seen = now() where id = uid;
  select exists (
    select 1 from public.redemptions x join public.access_codes c on c.id = x.code_id
    where x.user_id = uid and not c.revoked and c.kind <> 'timed'
  ) into has_free;
  if not has_free then
    select x.* into r
    from public.redemptions x join public.access_codes c on c.id = x.code_id
    where x.user_id = uid and c.kind = 'timed' and not c.revoked
      and x.seconds_used < coalesce(x.seconds_allowed, 0)
    order by x.redeemed_at limit 1
    for update of x;
    if found then
      delta := case when r.last_ping is null or now() - r.last_ping > interval '120 seconds' then 0
                    else least(extract(epoch from (now() - r.last_ping)), 75) end;
      update public.redemptions
         set seconds_used = least(seconds_allowed, seconds_used + round(delta)::integer), last_ping = now()
       where id = r.id;
    end if;
  end if;
  return public.my_access();
end $$;

create or replace function public.admin_list_sessions(p_limit integer default 50) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not public.is_admin() then raise exception 'admin only' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.last_seen desc nulls last) from (
      select p.id, p.display_name as name, p.last_seen,
        (p.last_seen is not null and p.last_seen > now() - interval '90 seconds') as running,
        (select c.kind from public.redemptions r join public.access_codes c on c.id = r.code_id
          where r.user_id = p.id and not c.revoked
          order by (c.kind = 'admin') desc, (c.kind <> 'timed') desc limit 1) as kind,
        (select sum(r.seconds_allowed - r.seconds_used)::integer from public.redemptions r
          join public.access_codes c on c.id = r.code_id
          where r.user_id = p.id and c.kind = 'timed' and not c.revoked) as seconds_left
      from public.profiles p
      order by p.last_seen desc nulls last
      limit least(greatest(coalesce(p_limit, 50), 1), 200)
    ) x
  ), '[]'::jsonb);
end $$;

revoke execute on function public.ping_usage() from public, anon;
revoke execute on function public.admin_list_sessions(integer) from public, anon;
grant execute on function public.ping_usage() to authenticated;
grant execute on function public.admin_list_sessions(integer) to authenticated;

-- =====================================================================
-- Upgrade 2: the timer runs on the clock again (keeps running even when the app is closed).
-- The end time is stored on the server; the app only reports "last seen".
-- =====================================================================
create or replace function public.has_access() returns boolean
language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.redemptions r
    join public.access_codes c on c.id = r.code_id
    where r.user_id = (select auth.uid()) and not c.revoked
      and (r.expires_at is null or r.expires_at > now())
  )
$$;

create or replace function public.my_access() returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare r record; nm text;
begin
  select c.kind as kind, r2.expires_at as exp into r
  from public.redemptions r2
  join public.access_codes c on c.id = r2.code_id
  where r2.user_id = (select auth.uid()) and not c.revoked
    and (r2.expires_at is null or r2.expires_at > now())
  order by (c.kind = 'admin') desc, (r2.expires_at is null) desc, r2.expires_at desc
  limit 1;
  if not found then return jsonb_build_object('ok', false, 'error', 'no_access'); end if;
  select display_name into nm from public.profiles where id = (select auth.uid());
  return jsonb_build_object('ok', true, 'kind', r.kind,
    'seconds_left', case when r.exp is not null then floor(extract(epoch from (r.exp - now())))::integer else null end,
    'expires_at', r.exp,
    'name', coalesce(nm, ''), 'is_admin', public.is_admin(), 'server_time', now());
end $$;

create or replace function public.redeem_code(p_code text, p_name text default '') returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  uid uuid := (select auth.uid());
  c public.access_codes; r public.redemptions;
  nm text := left(trim(coalesce(p_name, '')), 60);
begin
  if uid is null then return jsonb_build_object('ok', false, 'error', 'not_signed_in'); end if;
  select * into c from public.access_codes where code_hash = public.hash_code(p_code) for update;
  if not found or c.revoked then return jsonb_build_object('ok', false, 'error', 'invalid_code'); end if;

  select * into r from public.redemptions where user_id = uid and code_id = c.id;
  if found then
    if r.expires_at is not null and r.expires_at <= now() then
      return jsonb_build_object('ok', false, 'error', 'expired');
    end if;
  else
    if c.redeem_by is not null and c.redeem_by < now() then
      return jsonb_build_object('ok', false, 'error', 'code_closed');
    end if;
    if c.uses >= c.max_uses then return jsonb_build_object('ok', false, 'error', 'code_used_up'); end if;
  end if;

  insert into public.profiles (id, display_name, last_seen) values (uid, nm, now())
  on conflict (id) do update
    set display_name = case when excluded.display_name <> '' then excluded.display_name else public.profiles.display_name end,
        last_seen = now();

  if r.id is null then
    insert into public.redemptions (user_id, code_id, expires_at, seconds_allowed)
    values (uid, c.id,
            case when c.kind = 'timed' then now() + make_interval(hours => c.hours) else null end,
            case when c.kind = 'timed' then c.hours * 3600 else null end);
    update public.access_codes set uses = uses + 1 where id = c.id;
  end if;
  return public.my_access();
end $$;

create or replace function public.ping_usage() returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare uid uuid := (select auth.uid());
begin
  if uid is null then return jsonb_build_object('ok', false, 'error', 'not_signed_in'); end if;
  update public.profiles set last_seen = now() where id = uid;
  update public.redemptions set last_ping = now() where user_id = uid;
  return public.my_access();
end $$;

create or replace function public.admin_list_sessions(p_limit integer default 50) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
begin
  if not public.is_admin() then raise exception 'admin only' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(to_jsonb(x) order by x.last_seen desc nulls last) from (
      select p.id, p.display_name as name, p.last_seen,
        (p.last_seen is not null and p.last_seen > now() - interval '90 seconds') as running,
        (select c.kind from public.redemptions r join public.access_codes c on c.id = r.code_id
          where r.user_id = p.id and not c.revoked
          order by (c.kind = 'admin') desc, (c.kind <> 'timed') desc limit 1) as kind,
        (select greatest(max(extract(epoch from (r.expires_at - now()))), 0)::integer
           from public.redemptions r join public.access_codes c on c.id = r.code_id
          where r.user_id = p.id and c.kind = 'timed' and not c.revoked and r.expires_at is not null) as seconds_left
      from public.profiles p
      order by p.last_seen desc nulls last
      limit least(greatest(coalesce(p_limit, 50), 1), 200)
    ) x
  ), '[]'::jsonb);
end $$;

-- =====================================================================
-- Upgrade 3: admin learner list with filters, search and pages
-- =====================================================================
drop function if exists public.admin_list_sessions(integer);

create or replace function public.admin_list_sessions(
  p_limit integer default 6,
  p_offset integer default 0,
  p_filter text default 'active',
  p_search text default ''
) returns jsonb
language plpgsql stable security definer set search_path = ''
as $$
declare result jsonb;
begin
  if not public.is_admin() then raise exception 'admin only' using errcode = '42501'; end if;
  with base as (
    select p.id, p.display_name as name, p.last_seen,
           (p.last_seen is not null and p.last_seen > now() - interval '90 seconds') as running,
           k.kind, k.seconds_left, (k.kind is not null) as active
    from public.profiles p
    left join lateral (
      select c.kind,
             case when c.kind = 'timed' then greatest(floor(extract(epoch from (r.expires_at - now()))), 0)::integer end as seconds_left
      from public.redemptions r
      join public.access_codes c on c.id = r.code_id
      where r.user_id = p.id and not c.revoked and (r.expires_at is null or r.expires_at > now())
      order by (c.kind = 'admin') desc, (r.expires_at is null) desc, r.expires_at desc
      limit 1
    ) k on true
    where coalesce(p_search, '') = ''
       or p.display_name ilike '%' || replace(replace(p_search, '%', '\%'), '_', '\_') || '%'
  ),
  filtered as (
    select * from base
    where case coalesce(p_filter, 'active')
            when 'running'  then running
            when 'standard' then kind = 'timed'
            when 'vip'      then kind = 'unlimited'
            when 'admin'    then kind = 'admin'
            when 'ended'    then not active
            when 'all'      then true
            else active end
  )
  select jsonb_build_object(
    'counts', (select jsonb_build_object(
        'active',   count(*) filter (where active),
        'running',  count(*) filter (where running),
        'standard', count(*) filter (where kind = 'timed'),
        'vip',      count(*) filter (where kind = 'unlimited'),
        'admin',    count(*) filter (where kind = 'admin'),
        'ended',    count(*) filter (where not active),
        'all',      count(*)) from base),
    'total', (select count(*) from filtered),
    'rows', coalesce((
      select jsonb_agg(to_jsonb(f) order by f.running desc, f.last_seen desc nulls last)
      from (select * from filtered
            order by running desc, last_seen desc nulls last
            limit least(greatest(coalesce(p_limit, 6), 1), 50)
            offset greatest(coalesce(p_offset, 0), 0)) f), '[]'::jsonb)
  ) into result;
  return result;
end $$;

revoke execute on function public.admin_list_sessions(integer, integer, text, text) from public, anon;
grant execute on function public.admin_list_sessions(integer, integer, text, text) to authenticated;
