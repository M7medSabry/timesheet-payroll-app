-- 01_auth.sql : users, sessions, sign-in (name + PIN, or personal link), permission helpers.
-- Every table keeps RLS on with no policies and no grants for anon/authenticated, so the web page can only reach data
-- through the app_* functions below (SECURITY DEFINER), exactly like the QCC dashboard.
create extension if not exists pgcrypto with schema extensions;
create schema if not exists app_private;
revoke all on schema app_private from public, anon, authenticated;

alter table public.users drop column if exists salt, drop column if exists pw;
alter table public.users add column if not exists pin_hash text;
alter table public.users add column if not exists link_hash text;
alter table public.users add column if not exists failed_attempts int not null default 0;
alter table public.users add column if not exists locked_until timestamptz;
alter table public.users add column if not exists created_at timestamptz not null default now();
create unique index if not exists users_username_lower on public.users(lower(username));
create unique index if not exists users_link_hash_uq on public.users(link_hash) where link_hash is not null;
do $$ begin
  alter table public.users add constraint users_emp_fk foreign key (emp_id) references public.employees(id) on delete cascade;
exception when duplicate_object then null; end $$;

create table if not exists public.sessions(
  token_hash text primary key,
  user_id bigint not null references public.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
alter table public.sessions enable row level security;
revoke all on public.sessions from anon, authenticated;

-- ---------------------------------------------------------------- private helpers (not reachable from the web)
create or replace function app_private.setting(k text) returns text language sql stable security definer set search_path = public as
$$ select value from public.settings where key = k $$;

create or replace function app_private.auth(p_key text) returns public.users
language plpgsql security definer set search_path = public, extensions as $$
declare h text; u public.users;
begin
  if p_key is null or length(p_key) < 20 then raise exception 'auth' using errcode = '28000'; end if;
  h := encode(digest(p_key, 'sha256'), 'hex');
  select us.* into u from public.users us join public.sessions s on s.user_id = us.id
    where s.token_hash = h and s.expires_at > now();
  if not found then select * into u from public.users where link_hash = h; end if;
  if not found then raise exception 'auth' using errcode = '28000'; end if;
  return u;
end $$;

create or replace function app_private.need_staff(u public.users) returns void language plpgsql as $$
begin if u.role not in ('admin', 'hr') then raise exception 'forbidden' using errcode = '42501'; end if; end $$;

create or replace function app_private.need_admin(u public.users) returns void language plpgsql as $$
begin if u.role <> 'admin' then raise exception 'forbidden' using errcode = '42501'; end if; end $$;

-- staff may use any employee; an employee only their own
create or replace function app_private.can_see(u public.users, p_emp bigint) returns void language plpgsql as $$
begin
  if u.role in ('admin', 'hr') then return; end if;
  if u.emp_id is null or u.emp_id is distinct from p_emp then raise exception 'forbidden' using errcode = '42501'; end if;
end $$;

create or replace function app_private.new_pin() returns text language sql volatile security definer set search_path = extensions as
$$ select lpad((('x' || encode(gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000)::text, 6, '0') $$;

create or replace function app_private.new_token() returns text language sql volatile security definer set search_path = extensions as
$$ select encode(gen_random_bytes(32), 'hex') $$;

create or replace function app_private.worked_minutes(tin text, tout text) returns int language sql immutable as $$
  select case when coalesce(tin, '') = '' or coalesce(tout, '') = '' then 0 else
    (split_part(tout, ':', 1)::int * 60 + split_part(tout, ':', 2)::int)
    - (split_part(tin, ':', 1)::int * 60 + split_part(tin, ':', 2)::int)
    + case when (split_part(tout, ':', 1)::int * 60 + split_part(tout, ':', 2)::int)
              < (split_part(tin, ':', 1)::int * 60 + split_part(tin, ':', 2)::int) then 1440 else 0 end
  end $$;

-- ---------------------------------------------------------------- sign in / out
-- Returns {ok:false,error} instead of raising, so failed attempts are really recorded (a raise would roll them back).
create or replace function public.app_login(p_name text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; tok text; en text;
begin
  if coalesce(trim(p_name), '') = '' or coalesce(p_pin, '') = '' then
    return jsonb_build_object('ok', false, 'error', 'Enter your name and PIN');
  end if;
  select * into u from public.users where lower(username) = lower(trim(p_name));
  if not found then
    select us.* into u from public.users us join public.employees e on e.id = us.emp_id
      where lower(e.name) = lower(trim(p_name)) order by us.id limit 1;
  end if;
  if not found then
    perform pg_sleep(0.4);
    return jsonb_build_object('ok', false, 'error', 'Wrong name or PIN');
  end if;
  if u.locked_until is not null and u.locked_until > now() then
    return jsonb_build_object('ok', false, 'error', 'Too many wrong attempts. Try again in 15 minutes.');
  end if;
  if u.pin_hash is null or crypt(p_pin, u.pin_hash) <> u.pin_hash then
    update public.users set
      failed_attempts = case when failed_attempts + 1 >= 5 then 0 else failed_attempts + 1 end,
      locked_until = case when failed_attempts + 1 >= 5 then now() + interval '15 minutes' else locked_until end
      where id = u.id;
    return jsonb_build_object('ok', false, 'error', 'Wrong name or PIN');
  end if;
  update public.users set failed_attempts = 0, locked_until = null where id = u.id;
  delete from public.sessions where user_id = u.id and expires_at < now();
  tok := app_private.new_token();
  insert into public.sessions(token_hash, user_id, expires_at)
    values (encode(digest(tok, 'sha256'), 'hex'), u.id, now() + interval '30 days');
  select name into en from public.employees where id = u.emp_id;
  return jsonb_build_object('ok', true, 'key', tok, 'name', coalesce(en, u.username), 'role', u.role,
                            'emp_id', u.emp_id, 'must_change', u.must_change);
end $$;

create or replace function public.app_logout(p_key text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
begin
  delete from public.sessions where token_hash = encode(digest(coalesce(p_key, ''), 'sha256'), 'hex');
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.app_set_pin(p_key text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  if length(coalesce(p_pin, '')) < 6 then raise exception 'The PIN must be at least 6 characters'; end if;
  update public.users set pin_hash = crypt(p_pin, gen_salt('bf')), must_change = 0 where id = u.id;
  return jsonb_build_object('ok', true);
end $$;

-- a new personal link for the signed-in person (the previous link stops working)
create or replace function public.app_new_link(p_key text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; tok text;
begin
  u := app_private.auth(p_key);
  tok := app_private.new_token();
  update public.users set link_hash = encode(digest(tok, 'sha256'), 'hex') where id = u.id;
  return jsonb_build_object('ok', true, 'link_key', tok);
end $$;
