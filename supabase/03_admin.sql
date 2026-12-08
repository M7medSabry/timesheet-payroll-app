-- 03_admin.sql : settings, users, Excel import (admin only) and default data.
insert into public.settings(key, value) values
  ('company', 'QINWAN'), ('day_hours', '9'), ('std_hours', '192'), ('ot_mult', '1.25'), ('cycle_start_day', '27'),
  ('annual_leave_days', '21'), ('currency', 'EGP'), ('lock_through', '')
  on conflict (key) do nothing;
insert into public.statuses(code, label_en, kind, sort) values
  ('عمل', 'Work', 'work', 0), ('عمل من المنزل', 'Work from home', 'work', 1), ('إذن', 'Permission', 'work', 2),
  ('غياب', 'Absence', 'absent', 3), ('أجازة', 'Leave (unpaid)', 'absent', 4), ('أجازة سنوية', 'Annual leave', 'leave', 5),
  ('أجازة رسمية', 'Official holiday', 'leave', 6), ('أجازة مرضية', 'Sick leave', 'leave', 7),
  ('عطلة أسبوعية', 'Weekly day off', 'off', 8), ('كورس ريفيت', 'Revit course', 'leave', 9)
  on conflict (code) do nothing;

create or replace function public.app_settings_save(p_key text, p_settings jsonb, p_statuses jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; r record; v numeric;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  for r in select key, value from jsonb_each_text(coalesce(p_settings, '{}'::jsonb)) loop
    if r.key not in ('company', 'day_hours', 'std_hours', 'ot_mult', 'cycle_start_day', 'annual_leave_days', 'currency', 'lock_through') then
      raise exception 'Unknown setting %', r.key;
    end if;
    if r.key in ('day_hours', 'std_hours', 'ot_mult', 'cycle_start_day', 'annual_leave_days') then
      begin v := r.value::numeric; exception when others then raise exception '% must be a number', r.key; end;
      if (r.key = 'day_hours' and (v < 1 or v > 24)) or (r.key = 'std_hours' and (v < 1 or v > 744))
         or (r.key = 'ot_mult' and (v < 1 or v > 5)) or (r.key = 'cycle_start_day' and (v < 1 or v > 28 or v <> trunc(v)))
         or (r.key = 'annual_leave_days' and v < 0) then raise exception '% is out of range', r.key; end if;
    end if;
    if r.key = 'lock_through' and r.value <> '' and r.value !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'Lock date must be YYYY-MM-DD'; end if;
    insert into public.settings(key, value) values (r.key, trim(r.value)) on conflict (key) do update set value = excluded.value;
  end loop;
  for r in select * from jsonb_to_recordset(coalesce(p_statuses, '[]'::jsonb)) as x(code text, label_en text, kind text) loop
    if r.kind not in ('work', 'leave', 'off', 'absent') then raise exception 'Invalid status type'; end if;
    update public.statuses set kind = r.kind, label_en = coalesce(r.label_en, label_en) where code = r.code;
  end loop;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.app_users_list(p_key text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  return (select coalesce(jsonb_agg(jsonb_build_object('id', us.id, 'username', us.username, 'role', us.role, 'emp_id', us.emp_id,
            'emp', e.name, 'locked', us.locked_until is not null and us.locked_until > now()) order by us.role, us.username), '[]'::jsonb)
          from public.users us left join public.employees e on e.id = us.emp_id);
end $$;

create or replace function public.app_user_save(p_key text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; nm text; rl text; pin text; tok text; eid bigint;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  nm := trim(coalesce(p_data->>'username', ''));
  rl := p_data->>'role';
  eid := nullif(p_data->>'emp_id', '')::bigint;
  if nm = '' then raise exception 'Username is required'; end if;
  if rl not in ('admin', 'hr', 'employee') then raise exception 'Role must be admin, hr or employee'; end if;
  if rl = 'employee' and eid is null then raise exception 'Choose the employee this login belongs to'; end if;
  pin := app_private.new_pin(); tok := app_private.new_token();
  begin
    insert into public.users(username, role, emp_id, pin_hash, link_hash, must_change)
      values (nm, rl, eid, crypt(pin, gen_salt('bf')), encode(digest(tok, 'sha256'), 'hex'), 1);
  exception when unique_violation then raise exception 'This username already exists';
  end;
  return jsonb_build_object('ok', true, 'username', nm, 'pin', pin, 'link_key', tok);
end $$;

create or replace function public.app_user_reset(p_key text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; t public.users; pin text; tok text;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  select * into t from public.users where id = p_id;
  if not found then raise exception 'User not found'; end if;
  pin := app_private.new_pin(); tok := app_private.new_token();
  update public.users set pin_hash = crypt(pin, gen_salt('bf')), link_hash = encode(digest(tok, 'sha256'), 'hex'),
         must_change = 1, failed_attempts = 0, locked_until = null where id = p_id;
  delete from public.sessions where user_id = p_id;
  return jsonb_build_object('ok', true, 'username', t.username, 'pin', pin, 'link_key', tok);
end $$;

create or replace function public.app_user_delete(p_key text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; t public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  if p_id = u.id then raise exception 'You cannot delete your own account'; end if;
  select * into t from public.users where id = p_id;
  if found and t.role = 'admin' and (select count(*) from public.users where role = 'admin') <= 1 then
    raise exception 'There must be at least one admin';
  end if;
  delete from public.users where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

-- Excel import: the page reads the workbooks and sends the rows in chunks. Any subset of keys may be present:
-- statuses[], employees[{name,active}], projects[], entries[{name,date,status,time_in,time_out}],
-- project_hours[{name,date,project,hours}], new_staff[names], pay[{name,month,salary,health}]
create or replace function public.app_import(p_key text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; n int; res jsonb := '{}'::jsonb;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  if p_data ? 'statuses' then
    insert into public.statuses(code, label_en, kind, sort) select distinct s, s, 'work', 99 from jsonb_array_elements_text(p_data->'statuses') s
      on conflict (code) do nothing;
  end if;
  if p_data ? 'employees' then
    insert into public.employees(name, active)
      select distinct on (lower(trim(x.name))) trim(x.name), coalesce(x.active, 1)::smallint
      from jsonb_to_recordset(p_data->'employees') as x(name text, active int)
      where coalesce(trim(x.name), '') <> '' and not exists (select 1 from public.employees e where lower(e.name) = lower(trim(x.name)));
    get diagnostics n = row_count; res := res || jsonb_build_object('employees', n);
  end if;
  if p_data ? 'new_staff' then
    insert into public.employees(name, active)
      select distinct on (lower(trim(s))) trim(s), 1 from jsonb_array_elements_text(p_data->'new_staff') s
      where trim(s) <> '' and not exists (select 1 from public.employees e where lower(e.name) = lower(trim(s)));
    get diagnostics n = row_count; res := res || jsonb_build_object('new_staff', n);
  end if;
  if p_data ? 'projects' then
    insert into public.projects(name) select distinct on (lower(trim(s))) trim(s) from jsonb_array_elements_text(p_data->'projects') s
      where trim(s) <> '' and not exists (select 1 from public.projects p where lower(p.name) = lower(trim(s)));
    get diagnostics n = row_count; res := res || jsonb_build_object('projects', n);
  end if;
  if p_data ? 'entries' then
    insert into public.entries(emp_id, date, status, time_in, time_out)
      select distinct on (e.id, x.date) e.id, x.date, coalesce(x.status, ''), coalesce(x.time_in, ''), coalesce(x.time_out, '')
      from jsonb_to_recordset(p_data->'entries') as x(name text, date text, status text, time_in text, time_out text)
      join public.employees e on lower(e.name) = lower(trim(x.name))
      where x.date ~ '^\d{4}-\d{2}-\d{2}$'
      on conflict (emp_id, date) do update set status = excluded.status, time_in = excluded.time_in, time_out = excluded.time_out;
    get diagnostics n = row_count; res := res || jsonb_build_object('entries', n);
  end if;
  if p_data ? 'project_hours' then
    insert into public.project_hours(emp_id, date, project_id, hours)
      select distinct on (e.id, x.date, p.id) e.id, x.date, p.id, x.hours
      from jsonb_to_recordset(p_data->'project_hours') as x(name text, date text, project text, hours numeric)
      join public.employees e on lower(e.name) = lower(trim(x.name))
      join public.projects p on lower(p.name) = lower(trim(x.project))
      where x.date ~ '^\d{4}-\d{2}-\d{2}$' and x.hours > 0
      on conflict (emp_id, date, project_id) do update set hours = excluded.hours;
    get diagnostics n = row_count; res := res || jsonb_build_object('project_hours', n);
  end if;
  if p_data ? 'pay' then
    insert into public.pay_history(emp_id, month, salary, health)
      select distinct on (e.id, x.month) e.id, x.month, x.salary, coalesce(x.health, 0)
      from jsonb_to_recordset(p_data->'pay') as x(name text, month text, salary double precision, health double precision)
      join public.employees e on lower(e.name) = lower(trim(x.name))
      where x.month ~ '^\d{4}-\d{2}$' and x.salary >= 0
      on conflict (emp_id, month) do update set salary = excluded.salary, health = excluded.health;
    get diagnostics n = row_count; res := res || jsonb_build_object('pay', n);
    update public.employees e set salary = h.salary, health = h.health
      from (select distinct on (emp_id) emp_id, salary, health from public.pay_history order by emp_id, month desc) h
      where h.emp_id = e.id;
  end if;
  return jsonb_build_object('ok', true) || res;
end $$;

-- Only the app_* functions are callable from the web; helper functions live in the private schema.
revoke all on all functions in schema app_private from public, anon, authenticated;
