-- Unpaid overhead expenses: a notice of what earlier months still owe, and moving an unpaid amount to a later month.
-- A carried expense keeps its one record in its own month, so that month's total and the project costs do not change and
-- nothing is counted twice; carried_to only says in which month it is to be paid. Its Paid mark then means paid in that month.
-- Needs 12_fixed_overheads.sql. Safe to run more than once. It adds one column and two functions; no record is changed.
begin;
do $$ begin
  if to_regclass('public.overhead_fixed') is null then raise exception 'Nothing was changed. Run 12_fixed_overheads.sql first.'; end if;
end $$;
alter table public.overheads add column if not exists carried_to text;

-- For the month on screen: unpaid = still owed from earlier months (a fixed expense nobody has saved yet comes with id null),
-- carried_in = expenses of earlier months moved to this one, carried_out = this month's expenses moved to a later one.
create or replace function public.app_overhead_dues(p_key text, p_month text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_month is null or p_month !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  return jsonb_build_object(
    'unpaid', (select coalesce(jsonb_agg(to_jsonb(t) order by t.month, t.fixed_id nulls last, t.id), '[]'::jsonb) from (
        select o.id, o.fixed_id, o.month, coalesce(o.carried_to, o.month) due, o.name, o.amount from public.overheads o
          where coalesce(o.carried_to, o.month) < p_month and o.amount > 0 and coalesce(o.paid::text, '') not in ('true', '1')
        union all
        select null, f.id, g.m, g.m, l.name, l.amount from public.overhead_fixed f
          cross join lateral (select min(o.month) m from public.overheads o where o.fixed_id = f.id) b
          cross join lateral (select to_char(d, 'YYYY-MM') m from generate_series((b.m || '-01')::timestamp,
                                (p_month || '-01')::timestamp - interval '1 month', interval '1 month') d) g
          cross join lateral (select o.name, o.amount, o.month from public.overheads o
                                where o.fixed_id = f.id and o.month <= g.m order by o.month desc limit 1) l
          where l.month < g.m and l.amount > 0 and (f.stopped_from is null or g.m < f.stopped_from)) t),
    'carried_in', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'month', o.month, 'name', o.name, 'amount', o.amount,
        'paid', coalesce(o.paid::text in ('true', '1'), false)) order by o.month, o.id), '[]'::jsonb)
        from public.overheads o where o.carried_to = p_month),
    'carried_out', (select coalesce(jsonb_object_agg(o.id, o.carried_to), '{}'::jsonb)
        from public.overheads o where o.month = p_month and o.carried_to is not null));
end $$;

-- p_action: 'carry' (move what is unpaid to p_to), 'paid', 'unpaid', or 'back' (undo a carry).
-- p_items: [{id, fixed_id, month}], month being the expense's own month. All items are changed together or none.
create or replace function public.app_overhead_settle(p_key text, p_action text, p_to text, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; it jsonb; rid bigint; f bigint; m text; r record;
  yes public.overheads.paid%type := '1'; no public.overheads.paid%type := '0';
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_action is null or p_action not in ('carry', 'paid', 'unpaid', 'back') then raise exception 'Invalid action'; end if;
  if p_action = 'carry' and (p_to is null or p_to !~ '^\d{4}-(0[1-9]|1[0-2])$') then raise exception 'Invalid month'; end if;
  for it in select * from jsonb_array_elements(p_items) loop
    rid := (it->>'id')::bigint; f := (it->>'fixed_id')::bigint; m := it->>'month';
    if m is null or m !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
    if rid is null then
      perform 1 from public.overhead_fixed where id = f and (stopped_from is null or m < stopped_from) for update;
      if not found then raise exception 'Expense not found. Reload the page.'; end if;
      insert into public.overheads(month, name, amount, note, paid, fixed_id)
        select m, o.name, o.amount, '', no, f from public.overheads o where o.fixed_id = f and o.month <= m order by o.month desc limit 1
        on conflict (fixed_id, month) do nothing;
      select id into rid from public.overheads where fixed_id = f and month = m;
    end if;
    select o.month, coalesce(o.paid::text in ('true', '1'), false) paid into r from public.overheads o where o.id = rid and o.month = m for update;
    if not found then raise exception 'Expense not found. Reload the page.'; end if;
    if p_action = 'carry' then
      if r.paid then raise exception 'This expense is already paid. Reload the page.'; end if;
      if p_to <= r.month then raise exception 'Choose a later month'; end if;
      update public.overheads set carried_to = p_to where id = rid;
    elsif p_action = 'back' then
      if r.paid then raise exception 'This expense is already paid. Reload the page.'; end if;
      update public.overheads set carried_to = null where id = rid;
    else
      update public.overheads set paid = case when p_action = 'paid' then yes else no end where id = rid;
    end if;
  end loop;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.app_overhead_dues(text, text) to anon, authenticated;
grant execute on function public.app_overhead_settle(text, text, text, jsonb) to anon, authenticated;
notify pgrst, 'reload schema';
commit;
