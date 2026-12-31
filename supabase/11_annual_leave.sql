-- Annual leave balance: each employee has a number of days per year, and every day saved in the timesheet with the
-- status 'أجازة سنوية' (Annual leave) uses one. The balance is counted from the timesheet each time it is shown, so
-- changing or clearing a day gives it back. Other leave types (unpaid, sick, official holiday) do not use the balance.
-- An empty number means the company default (setting annual_leave_days, 21 unless it was changed).
-- Safe to run more than once. It adds one column and two functions; no existing record or function is changed.
alter table public.employees add column if not exists annual_leave_days numeric
  check (annual_leave_days >= 0 and annual_leave_days <= 366);
insert into public.settings(key, value) values ('annual_leave_days', '21') on conflict (key) do nothing;
insert into public.statuses(code, label_en, kind, sort) values ('أجازة سنوية', 'Annual leave', 'leave', 5) on conflict (code) do nothing;

-- Days per year, used and remaining between two dates (the page sends the first and last day of the payroll year).
-- HR/admin get everyone; an employee gets only their own row.
create or replace function public.app_leave(p_key text, p_start date, p_end date) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; staff boolean; def numeric;
begin
  u := app_private.auth(p_key);
  staff := u.role in ('admin', 'hr');
  if p_end - p_start > 400 or p_end < p_start then raise exception 'Invalid date range'; end if;
  def := coalesce(nullif(app_private.setting('annual_leave_days'), '')::numeric, 21);
  return (select coalesce(jsonb_agg(jsonb_build_object('emp_id', t.id, 'own', t.own, 'days', t.days, 'used', t.used,
            'remaining', t.days - t.used)), '[]'::jsonb)
          from (select e.id, e.annual_leave_days own, coalesce(e.annual_leave_days, def) days,
                  (select count(*) from public.entries en where en.emp_id = e.id and en.status = 'أجازة سنوية'
                     and en.date between p_start::text and p_end::text) used
                from public.employees e where staff or e.id = u.emp_id) t);
end $$;

-- HR/admin: set an employee's days per year; null goes back to the company default
create or replace function public.app_leave_set(p_key text, p_emp bigint, p_days numeric) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_days < 0 or p_days > 366 then raise exception 'Annual leave days must be between 0 and 366'; end if;
  update public.employees set annual_leave_days = p_days where id = p_emp;
  if not found then raise exception 'Employee not found'; end if;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.app_leave(text, date, date) to anon, authenticated;
grant execute on function public.app_leave_set(text, bigint, numeric) to anon, authenticated;
notify pgrst, 'reload schema';
