-- Edit a login (username, role, linked employee) and delete an employee with all of their records.
create or replace function public.app_user_update(p_key text, p_id bigint, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; t public.users; nm text; rl text; eid bigint;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  select * into t from public.users where id = p_id;
  if not found then raise exception 'User not found'; end if;
  nm := trim(coalesce(p_data->>'username', ''));
  rl := p_data->>'role';
  eid := nullif(p_data->>'emp_id', '')::bigint;
  if nm = '' then raise exception 'Username is required'; end if;
  if rl not in ('admin', 'hr', 'employee') then raise exception 'Role must be admin, hr or employee'; end if;
  if rl = 'employee' and eid is null then raise exception 'Choose the employee this login belongs to'; end if;
  if t.role = 'admin' and rl <> 'admin' and (select count(*) from public.users where role = 'admin') <= 1 then
    raise exception 'There must be at least one admin';
  end if;
  if p_id = u.id and rl <> 'admin' then raise exception 'You cannot remove your own admin role'; end if;
  begin
    update public.users set username = nm, role = rl, emp_id = eid where id = p_id;
  exception when unique_violation then raise exception 'This username already exists';
  end;
  if t.role <> rl or t.emp_id is distinct from eid then delete from public.sessions where user_id = p_id and p_id <> u.id; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.app_employee_delete(p_key text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; e public.employees;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  select * into e from public.employees where id = p_id;
  if not found then raise exception 'Employee not found'; end if;
  if u.emp_id = p_id then raise exception 'You cannot delete the employee linked to your own login'; end if;
  -- logins linked to this employee are removed with it (cascade); never remove the last admin that way
  if (select count(*) from public.users where role = 'admin' and emp_id is distinct from p_id) = 0 then
    raise exception 'There must be at least one admin';
  end if;
  delete from public.employees where id = p_id;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.app_user_update(text, bigint, jsonb) to anon, authenticated;
grant execute on function public.app_employee_delete(text, bigint) to anon, authenticated;
