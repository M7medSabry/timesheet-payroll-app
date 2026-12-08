-- 02_data.sql : functions the web page calls for everyday data. Every one starts with app_private.auth(p_key) and
-- then checks the role. Employees can only reach their own rows; HR/admin reach everything except admin screens.

create or replace function public.app_me(p_key text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; staff boolean;
begin
  u := app_private.auth(p_key);
  staff := u.role in ('admin', 'hr');
  return jsonb_build_object(
    'user', jsonb_build_object('id', u.id, 'username', u.username, 'role', u.role, 'emp_id', u.emp_id, 'must_change', u.must_change),
    'settings', (select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) from public.settings),
    'statuses', (select coalesce(jsonb_agg(to_jsonb(s) order by s.sort, s.code), '[]'::jsonb) from public.statuses s),
    'employees', case when staff
        then (select coalesce(jsonb_agg(to_jsonb(e) order by e.active desc, e.name), '[]'::jsonb) from public.employees e)
        else (select coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'name', e.name, 'active', e.active)), '[]'::jsonb)
              from public.employees e where e.id = u.emp_id) end,
    'projects', (select coalesce(jsonb_agg(to_jsonb(p) order by p.active desc, p.name), '[]'::jsonb) from public.projects p));
end $$;

create or replace function public.app_timesheet(p_key text, p_emp bigint, p_start date, p_end date) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.can_see(u, p_emp);
  if p_end - p_start > 400 or p_end < p_start then raise exception 'Invalid date range'; end if;
  return jsonb_build_object(
    'entries', (select coalesce(jsonb_agg(jsonb_build_object('date', en.date, 'status', en.status, 'time_in', en.time_in,
                'time_out', en.time_out, 'note', en.note) order by en.date), '[]'::jsonb)
                from public.entries en where en.emp_id = p_emp and en.date between p_start::text and p_end::text),
    'projects', (select coalesce(jsonb_agg(jsonb_build_object('date', ph.date, 'project_id', ph.project_id, 'hours', ph.hours)), '[]'::jsonb)
                from public.project_hours ph where ph.emp_id = p_emp and ph.date between p_start::text and p_end::text));
end $$;

-- Save (or, when status and times are all empty, delete) one day. p_projects = {"<project id>": hours}.
create or replace function public.app_save_entry(p_key text, p_emp bigint, p_date date, p_status text, p_in text,
                                                 p_out text, p_note text, p_projects jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; k text; mins int := 0; total numeric := 0; lockd text; d text := p_date::text; tm text := '^([01][0-9]|2[0-3]):[0-5][0-9]$';
begin
  u := app_private.auth(p_key);
  perform app_private.can_see(u, p_emp);
  lockd := nullif(app_private.setting('lock_through'), '');
  if u.role = 'employee' and lockd is not null and d <= lockd then
    raise exception 'This period is locked. Ask HR to make the change.';
  end if;
  p_status := coalesce(p_status, ''); p_in := coalesce(p_in, ''); p_out := coalesce(p_out, '');
  if (p_in <> '' and p_in !~ tm) or (p_out <> '' and p_out !~ tm) then raise exception 'Time must be HH:MM'; end if;
  if p_status = '' and p_in = '' and p_out = '' then
    delete from public.project_hours where emp_id = p_emp and date = d;
    delete from public.entries where emp_id = p_emp and date = d;
    return jsonb_build_object('ok', true, 'deleted', true, 'hours', 0);
  end if;
  if p_status <> '' then
    select s.kind into k from public.statuses s where s.code = p_status;
    if not found then raise exception 'Unknown status'; end if;
  end if;
  if k in ('work', 'off') then mins := app_private.worked_minutes(p_in, p_out); end if;
  select coalesce(sum(value::numeric), 0) into total from jsonb_each_text(coalesce(p_projects, '{}'::jsonb)) where value::numeric > 0;
  if total > 0 then
    if abs(total - round(mins / 60.0, 2)) > 0.01 then
      raise exception 'Project hours (%) must equal the day''s worked hours (%)', total, round(mins / 60.0, 2);
    end if;
    if exists (select 1 from jsonb_each_text(p_projects) j where j.value::numeric > 0
               and not exists (select 1 from public.projects pr where pr.id = j.key::bigint)) then
      raise exception 'Unknown project';
    end if;
  end if;
  insert into public.entries(emp_id, date, status, time_in, time_out, note)
    values (p_emp, d, p_status, p_in, p_out, coalesce(p_note, ''))
    on conflict (emp_id, date) do update set status = excluded.status, time_in = excluded.time_in,
                                              time_out = excluded.time_out, note = excluded.note;
  delete from public.project_hours where emp_id = p_emp and date = d;
  if total > 0 then
    insert into public.project_hours(emp_id, date, project_id, hours)
      select p_emp, d, j.key::bigint, j.value::numeric from jsonb_each_text(p_projects) j where j.value::numeric > 0;
  end if;
  return jsonb_build_object('ok', true, 'hours', mins / 60.0);
end $$;

-- Raw material for payroll; the page does the arithmetic. Employees get only their own rows.
create or replace function public.app_payroll_data(p_key text, p_start date, p_end date, p_month text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; staff boolean;
begin
  u := app_private.auth(p_key);
  staff := u.role in ('admin', 'hr');
  if p_end - p_start > 400 or p_end < p_start then raise exception 'Invalid date range'; end if;
  return jsonb_build_object(
    'employees', (select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) from public.employees e where staff or e.id = u.emp_id),
    'entries', (select coalesce(jsonb_agg(jsonb_build_object('emp_id', en.emp_id, 'date', en.date, 'status', en.status,
                'time_in', en.time_in, 'time_out', en.time_out)), '[]'::jsonb)
                from public.entries en where en.date between p_start::text and p_end::text and (staff or en.emp_id = u.emp_id)),
    'pay_history', (select coalesce(jsonb_agg(jsonb_build_object('emp_id', h.emp_id, 'month', h.month, 'salary', h.salary, 'health', h.health)), '[]'::jsonb)
                from public.pay_history h where staff or h.emp_id = u.emp_id),
    'adjustments', (select coalesce(jsonb_agg(to_jsonb(a) order by a.id), '[]'::jsonb)
                from public.adjustments a where a.month = p_month and (staff or a.emp_id = u.emp_id)));
end $$;

create or replace function public.app_report_projects(p_key text, p_start date, p_end date) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  return (select coalesce(jsonb_agg(jsonb_build_object('emp', t.emp, 'project', t.project, 'hours', t.hours) order by t.project, t.emp), '[]'::jsonb)
          from (select e.name emp, p.name project, sum(h.hours) hours
                from public.project_hours h join public.employees e on e.id = h.emp_id join public.projects p on p.id = h.project_id
                where h.date between p_start::text and p_end::text group by e.id, p.id) t);
end $$;

-- ---------------------------------------------------------------- employees, projects, adjustments (HR / admin)
create or replace function public.app_employee_save(p_key text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; nm text; sal double precision; hl double precision; sh double precision; act smallint; eid bigint;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  nm := trim(coalesce(p_data->>'name', ''));
  if nm = '' then raise exception 'Name is required'; end if;
  sal := coalesce(nullif(p_data->>'salary', '')::double precision, 0);
  hl := coalesce(nullif(p_data->>'health', '')::double precision, 0);
  sh := nullif(p_data->>'std_hours', '')::double precision;
  if sal < 0 or hl < 0 or (sh is not null and sh <= 0) then raise exception 'Salary, health and standard hours must be positive numbers'; end if;
  act := case when p_data->>'active' in ('false', '0') then 0 else 1 end;
  begin
    if nullif(p_data->>'id', '') is null then
      insert into public.employees(name, salary, health, std_hours, active, note)
        values (nm, sal, hl, sh, act, coalesce(p_data->>'note', '')) returning id into eid;
    else
      eid := (p_data->>'id')::bigint;
      update public.employees set name = nm, salary = sal, health = hl, std_hours = sh, active = act,
             note = coalesce(p_data->>'note', note) where id = eid;
      if not found then raise exception 'Employee not found'; end if;
    end if;
  exception when unique_violation then raise exception 'An employee with this name already exists';
  end;
  if coalesce(p_data->>'month', '') ~ '^\d{4}-\d{2}$' then
    insert into public.pay_history(emp_id, month, salary, health) values (eid, p_data->>'month', sal, hl)
      on conflict (emp_id, month) do update set salary = excluded.salary, health = excluded.health;
  end if;
  return jsonb_build_object('ok', true, 'id', eid);
end $$;

-- create or reset the sign-in for an employee: returns a one-time PIN and personal link key (shown once)
create or replace function public.app_employee_login(p_key text, p_emp bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; en public.employees; ex public.users; pin text; tok text; uname text; base text; i int := 1;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  select * into en from public.employees where id = p_emp;
  if not found then raise exception 'Employee not found'; end if;
  pin := app_private.new_pin(); tok := app_private.new_token();
  select * into ex from public.users where emp_id = p_emp and role = 'employee' order by id limit 1;
  if found then
    update public.users set pin_hash = crypt(pin, gen_salt('bf')), link_hash = encode(digest(tok, 'sha256'), 'hex'),
           must_change = 1, failed_attempts = 0, locked_until = null where id = ex.id;
    delete from public.sessions where user_id = ex.id;
    uname := ex.username;
  else
    base := trim(both '.' from regexp_replace(lower(en.name), '[^a-z0-9]+', '.', 'g'));
    if base = '' then base := 'emp' || p_emp; end if;
    uname := base;
    while exists (select 1 from public.users where lower(username) = uname) loop i := i + 1; uname := base || i; end loop;
    insert into public.users(username, role, emp_id, pin_hash, link_hash, must_change)
      values (uname, 'employee', p_emp, crypt(pin, gen_salt('bf')), encode(digest(tok, 'sha256'), 'hex'), 1);
  end if;
  return jsonb_build_object('ok', true, 'username', uname, 'name', en.name, 'pin', pin, 'link_key', tok);
end $$;

create or replace function public.app_project_save(p_key text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; nm text; act smallint; pid bigint;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  nm := trim(coalesce(p_data->>'name', ''));
  if nm = '' then raise exception 'Project name is required'; end if;
  act := case when p_data->>'active' in ('false', '0') then 0 else 1 end;
  begin
    if nullif(p_data->>'id', '') is null then
      insert into public.projects(name, active) values (nm, act) returning id into pid;
    else
      pid := (p_data->>'id')::bigint;
      update public.projects set name = nm, active = act where id = pid;
    end if;
  exception when unique_violation then raise exception 'A project with this name already exists';
  end;
  return jsonb_build_object('ok', true, 'id', pid);
end $$;

create or replace function public.app_adjust_add(p_key text, p_emp bigint, p_month text, p_kind text, p_amount numeric, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; aid bigint;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_kind not in ('credit', 'debit', 'advance') then raise exception 'Type must be credit, debit or advance'; end if;
  if p_month !~ '^\d{4}-\d{2}$' then raise exception 'Invalid month'; end if;
  if p_amount is null or p_amount < 0 then raise exception 'Amount must be zero or more'; end if;
  insert into public.adjustments(emp_id, month, kind, amount, note) values (p_emp, p_month, p_kind, p_amount, coalesce(p_note, ''))
    returning id into aid;
  return jsonb_build_object('ok', true, 'id', aid);
end $$;

create or replace function public.app_adjust_delete(p_key text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  delete from public.adjustments where id = p_id;
  return jsonb_build_object('ok', true);
end $$;
