-- Change log for the History page: who added, changed or deleted what, and when, with the values before and after.
-- It records from the moment it is first run; earlier changes were never stored, so they cannot be shown.
-- Safe to run more than once. It adds one table, one function and a trigger on each data table. No existing record is changed.
-- app_private.auth is kept under the name auth_check and wrapped, so that a change knows who is signed in. If 01_auth.sql is
-- ever run again, run this file again after it (otherwise changes are logged without a name).
begin;

create table if not exists public.change_log(
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  tx bigint not null default txid_current(),  -- everything saved together has the same number
  user_id bigint,                             -- null = changed directly in the database
  user_name text not null default '',         -- names are copied, so they stay after a person or project is deleted
  user_role text not null default '',
  tbl text not null,
  key text not null,
  emp_id bigint,
  emp_name text not null default '',
  label text not null default '',
  old jsonb,                                  -- null = added
  new jsonb                                   -- null = deleted
);
create index if not exists idx_change_log_tx on public.change_log(tx, tbl, key);
create index if not exists idx_change_log_emp on public.change_log(emp_id);
create index if not exists idx_change_log_at on public.change_log(at);
alter table public.change_log enable row level security;
revoke all on public.change_log from public, anon, authenticated;

-- ---------------------------------------------------------------- remember who is signed in, for this request only
do $$ begin
  if to_regprocedure('app_private.auth_check(text)') is null then
    alter function app_private.auth(text) rename to auth_check;
  end if;
end $$;
create or replace function app_private.auth(p_key text) returns public.users
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth_check(p_key);
  perform set_config('app.user_id', u.id::text, true);
  return u;
end $$;
revoke all on function app_private.auth(text) from public, anon, authenticated;
revoke all on function app_private.auth_check(text) from public, anon, authenticated;

-- ---------------------------------------------------------------- write the log
-- Arguments: the columns that identify a record. Saving often deletes and re-adds rows, or updates one twice, so the log keeps
-- one line per record and request, with the values before the first step and after the last one. Nothing changed = no line.
create or replace function app_private.log_change() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  -- never stored: PIN and link codes; and columns that only repeat or date other changes
  skip constant text[] := array['pin_hash', 'link_hash', 'failed_attempts', 'locked_until', 'must_change', 'created_at', 'updated_at', 'history'];
  o jsonb; n jsonb; r jsonb; k text; uid bigint; un text; ur text; eid bigint; en text; lb text; l record;
begin
  begin
    if tg_op <> 'INSERT' then o := to_jsonb(old) - skip; end if;
    if tg_op <> 'DELETE' then n := to_jsonb(new) - skip; end if;
    if tg_table_name = 'users' and tg_op = 'UPDATE' then
      if to_jsonb(old)->'pin_hash' is distinct from to_jsonb(new)->'pin_hash' then n := n || '{"pin": "new"}'; end if;
      if to_jsonb(old)->'link_hash' is distinct from to_jsonb(new)->'link_hash' then n := n || '{"link": "new"}'; end if;
    end if;
    if o is not distinct from n then return null; end if;
    r := coalesce(n, o);
    eid := case when tg_table_name = 'employees' then (r->>'id')::bigint else (r->>'emp_id')::bigint end;
    -- rows removed because their employee, expense or project was deleted: that deletion itself is the line
    if tg_op = 'DELETE' and tg_table_name <> 'employees' and (
         (eid is not null and not exists (select 1 from public.employees where id = eid))
      or (tg_table_name = 'overhead_payments' and not exists (select 1 from public.overheads where id = (r->>'overhead_id')::bigint))
      or (tg_table_name = 'project_hours' and not exists (select 1 from public.projects where id = (r->>'project_id')::bigint))) then return null; end if;
    select string_agg(r->>a, '|' order by i) into k from unnest(tg_argv) with ordinality x(a, i);

    select * into l from public.change_log where tx = txid_current() and tbl = tg_table_name and key = k;
    if found then
      if l.old is not distinct from n then delete from public.change_log where id = l.id;
      else update public.change_log set new = n where id = l.id; end if;
      return null;
    end if;

    uid := nullif(current_setting('app.user_id', true), '')::bigint;
    select coalesce(e.name, u.username), u.role into un, ur from public.users u left join public.employees e on e.id = u.emp_id where u.id = uid;
    if tg_table_name = 'employees' then en := r->>'name';
    elsif eid is not null then select name into en from public.employees where id = eid; end if;
    lb := case tg_table_name
      when 'project_hours' then (select name from public.projects where id = (r->>'project_id')::bigint)
      when 'overhead_payments' then (select name from public.overheads where id = (r->>'overhead_id')::bigint)
      when 'users' then r->>'username' when 'tasks' then r->>'title' when 'settings' then r->>'key' when 'statuses' then r->>'code'
      else r->>'name' end;
    insert into public.change_log(user_id, user_name, user_role, tbl, key, emp_id, emp_name, label, old, new)
      values (uid, coalesce(un, ''), coalesce(ur, ''), tg_table_name, k, eid, coalesce(en, ''), coalesce(lb, ''), o, n);
  exception when others then
    raise warning 'change_log: %', sqlerrm;  -- a problem in the log must never stop someone from saving their work
  end;
  return null;
end $$;
revoke all on function app_private.log_change() from public, anon, authenticated;

do $$
declare r record;
begin
  for r in select * from (values
      ('entries', '''emp_id'', ''date'''), ('project_hours', '''emp_id'', ''date'', ''project_id'''),
      ('adjustments', '''id'''), ('payments', '''emp_id'', ''month'''), ('pay_history', '''emp_id'', ''month'''),
      ('employees', '''id'''), ('projects', '''id'''), ('tasks', '''id'''), ('overheads', '''id'''),
      ('overhead_payments', '''overhead_id'', ''month'''), ('users', '''id'''), ('settings', '''key'''), ('statuses', '''code''')) v(t, k) loop
    if to_regclass('public.' || r.t) is null then raise exception 'Nothing was changed. Table % is missing: run the earlier files first.', r.t; end if;
    execute format('drop trigger if exists log_change on public.%I', r.t);
    execute format('create trigger log_change after insert or update or delete on public.%I for each row execute function app_private.log_change(%s)', r.t, r.k);
  end loop;
end $$;

-- ---------------------------------------------------------------- read the log (HR / admin; sign-in accounts: admin only)
-- Newest first, 50 saves at a time; p_before = the id of the last save already shown. Each save carries at most 40 records
-- and "count", how many there are (an Excel import has hundreds). p_area: timesheet, payroll, overhead, employees, projects, tasks, admin.
create or replace function public.app_history(p_key text, p_before bigint default null, p_area text default null, p_emp bigint default null,
  p_user bigint default null, p_from timestamptz default null, p_to timestamptz default null) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; res jsonb;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  with c as (
    select * from (select l.*, case when tbl in ('entries', 'project_hours') then 'timesheet' when tbl in ('adjustments', 'payments', 'pay_history') then 'payroll'
        when tbl in ('overheads', 'overhead_payments') then 'overhead' when tbl in ('users', 'settings', 'statuses') then 'admin' else tbl end area
      from public.change_log l) x
    where (u.role = 'admin' or tbl <> 'users') and (p_area is null or area = p_area) and (p_emp is null or emp_id = p_emp)
      and (p_user is null or user_id = p_user) and (p_from is null or at >= p_from) and (p_to is null or at < p_to)
  ), s as (
    select tx, max(id) id, min(at) at, min(user_name) by_name, min(user_role) by_role, count(*) n from c group by tx
      having p_before is null or max(id) < p_before order by max(id) desc limit 51
  ), page as (select * from s order by id desc limit 50)
  select jsonb_build_object(
    'since', (select min(at) from public.change_log),
    'more', (select count(*) > 50 from s),
    'people', (select coalesce(jsonb_agg(jsonb_build_object('id', user_id, 'name', name) order by name), '[]'::jsonb)
                 from (select user_id, max(user_name) as name from public.change_log where user_id is not null group by user_id) p),
    'saves', (select coalesce(jsonb_agg(jsonb_build_object('id', page.id, 'at', page.at, 'by', page.by_name, 'role', page.by_role, 'count', page.n,
        'items', (select jsonb_agg(jsonb_build_object('tbl', i.tbl, 'area', i.area, 'emp', i.emp_name, 'label', i.label, 'old', i.old, 'new', i.new) order by i.id)
                    from (select * from c where c.tx = page.tx order by c.id limit 40) i)) order by page.id desc), '[]'::jsonb) from page)) into res;
  return res;
end $$;
revoke all on function public.app_history(text, bigint, text, bigint, bigint, timestamptz, timestamptz) from public;
grant execute on function public.app_history(text, bigint, text, bigint, bigint, timestamptz, timestamptz) to anon, authenticated;

notify pgrst, 'reload schema';
commit;
