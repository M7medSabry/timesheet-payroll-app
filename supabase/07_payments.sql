-- Salary payments. When a month is paid only in part, the rest (payable - paid) is carried into the next month as a credit.
create table if not exists public.payments(
  emp_id bigint not null references public.employees(id) on delete cascade,
  month text not null,
  payable double precision not null,   -- net + carried-over amount at the moment the payment was recorded
  paid double precision not null,
  note text not null default '',
  updated_at timestamptz not null default now(),
  primary key (emp_id, month)
);
alter table public.payments enable row level security;
revoke all on public.payments from anon, authenticated;

create or replace function public.app_payroll_data(p_key text, p_start date, p_end date, p_month text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; staff boolean; prev text;
begin
  u := app_private.auth(p_key);
  staff := u.role in ('admin', 'hr');
  if p_end - p_start > 400 or p_end < p_start then raise exception 'Invalid date range'; end if;
  prev := to_char((p_month || '-01')::date - interval '1 month', 'YYYY-MM');
  return jsonb_build_object(
    'employees', (select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) from public.employees e where staff or e.id = u.emp_id),
    'entries', (select coalesce(jsonb_agg(jsonb_build_object('emp_id', en.emp_id, 'date', en.date, 'status', en.status,
                'time_in', en.time_in, 'time_out', en.time_out)), '[]'::jsonb)
                from public.entries en where en.date between p_start::text and p_end::text and (staff or en.emp_id = u.emp_id)),
    'pay_history', (select coalesce(jsonb_agg(jsonb_build_object('emp_id', h.emp_id, 'month', h.month, 'salary', h.salary, 'health', h.health)), '[]'::jsonb)
                from public.pay_history h where staff or h.emp_id = u.emp_id),
    'adjustments', (select coalesce(jsonb_agg(to_jsonb(a) order by a.id), '[]'::jsonb)
                from public.adjustments a where a.month = p_month and (staff or a.emp_id = u.emp_id)),
    'payments', (select coalesce(jsonb_agg(jsonb_build_object('emp_id', p.emp_id, 'month', p.month, 'payable', p.payable, 'paid', p.paid, 'note', p.note)), '[]'::jsonb)
                from public.payments p where p.month in (p_month, prev) and (staff or p.emp_id = u.emp_id)));
end $$;

-- record (or change) what was paid; p_paid null removes the record
create or replace function public.app_payment_save(p_key text, p_emp bigint, p_month text, p_payable double precision, p_paid double precision, p_note text default '') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_month !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  if not exists (select 1 from public.employees where id = p_emp) then raise exception 'Employee not found'; end if;
  if p_paid is null then
    delete from public.payments where emp_id = p_emp and month = p_month;
    return jsonb_build_object('ok', true);
  end if;
  if p_paid < 0 then raise exception 'Paid amount cannot be negative'; end if;
  insert into public.payments(emp_id, month, payable, paid, note) values (p_emp, p_month, round(p_payable::numeric, 2), round(p_paid::numeric, 2), coalesce(p_note, ''))
  on conflict (emp_id, month) do update set payable = excluded.payable, paid = excluded.paid, note = excluded.note, updated_at = now();
  return jsonb_build_object('ok', true);
end $$;
grant execute on function public.app_payment_save(text, bigint, text, double precision, double precision, text) to anon, authenticated;
