-- Part payments of overhead expenses: how much was paid in each month. When less than the whole amount is paid, the rest
-- moves to the next month by itself (carried_to). The expense keeps its one record in its own month, so nothing is counted twice.
-- Needs 13_overhead_unpaid.sql. Safe to run more than once. Expenses already marked paid get a payment of their full amount.
-- It replaces the functions of 12 and 13 with versions that know about payments; the page published before this keeps working.
begin;
do $$ begin
  if to_regprocedure('public.app_overhead_settle(text, text, text, jsonb)') is null then
    raise exception 'Nothing was changed. Run 13_overhead_unpaid.sql first.'; end if;
end $$;

create table if not exists public.overhead_payments(
  overhead_id bigint not null references public.overheads(id) on delete cascade,
  month text not null,
  amount numeric not null check (amount > 0),
  primary key (overhead_id, month)
);
alter table public.overhead_payments enable row level security;
revoke all on public.overhead_payments from anon, authenticated;
insert into public.overhead_payments(overhead_id, month, amount)
  select o.id, coalesce(o.carried_to, o.month), round(o.amount::numeric, 2) from public.overheads o
  where o.paid::text in ('true', '1') and round(o.amount::numeric, 2) > 0
    and not exists (select 1 from public.overhead_payments p where p.overhead_id = o.id);

create or replace function app_private.next_month(m text) returns text language sql immutable as
$$ select to_char((m || '-01')::timestamp + interval '1 month', 'YYYY-MM') $$;
revoke all on function app_private.next_month(text) from public, anon, authenticated;

-- Set what was paid for an expense in one month (null = leave it), then work out whether it is fully paid and where the rest is due.
create or replace function app_private.overhead_pay(p_id bigint, p_month text, p_paid numeric) returns void
language plpgsql security definer set search_path = public as $$
declare o public.overheads; before numeric; rem numeric; lastp text; c text;
  yes public.overheads.paid%type := '1'; no public.overheads.paid%type := '0';
begin
  select * into o from public.overheads where id = p_id for update;
  before := coalesce((select amount from public.overhead_payments where overhead_id = p_id and month = p_month), 0);
  p_paid := round(coalesce(p_paid, before), 2);
  if p_paid < 0 or p_paid = 'NaN' then raise exception 'Enter a paid amount of 0 or more'; end if;
  delete from public.overhead_payments where overhead_id = p_id and month = p_month;
  if p_paid > 0 then insert into public.overhead_payments values (p_id, p_month, p_paid); end if;
  select round(o.amount::numeric, 2) - coalesce(sum(amount), 0), max(month) into rem, lastp from public.overhead_payments where overhead_id = p_id;
  if rem < 0 then raise exception 'The paid amount cannot be more than the amount of the expense'; end if;
  if rem = 0 and lastp is not null then
    update public.overheads set paid = yes, carried_to = case when lastp > o.month then lastp end where id = p_id;
    return;
  end if;
  if p_paid <> before then c := greatest(app_private.next_month(lastp), case when p_paid = 0 and p_month > o.month then p_month end);
  elsif o.paid::text in ('true', '1') then c := app_private.next_month(lastp);
  else c := o.carried_to; end if;
  update public.overheads set paid = no, carried_to = c where id = p_id;
end $$;
revoke all on function app_private.overhead_pay(bigint, text, numeric) from public, anon, authenticated;

-- as in 12, and a later month with a part payment is kept like a paid one
create or replace function app_private.overhead_stop(p_fixed bigint, p_from text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.overheads o where fixed_id = p_fixed and month >= p_from and coalesce(paid::text, '') not in ('true', '1')
    and not exists (select 1 from public.overhead_payments p where p.overhead_id = o.id);
  update public.overheads set fixed_id = null where fixed_id = p_fixed and month >= p_from;
  update public.overhead_fixed set stopped_from = p_from where id = p_fixed;
end $$;

-- as in 12, with what was paid in this month (paid_now) and in other months (paid_other)
create or replace function public.app_overhead_month(p_key text, p_month text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_month is null or p_month !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'fixed_id', t.fixed_id, 'name', t.name, 'amount', t.amount,
            'note', t.note, 'paid', t.paid, 'paid_now', t.paid_now, 'paid_other', t.paid_other) order by t.fixed_id nulls last, t.id), '[]'::jsonb)
          from (select o.id, o.fixed_id, o.name, o.amount, coalesce(o.note, '') note, coalesce(o.paid::text in ('true', '1'), false) paid,
                  coalesce((select p.amount from public.overhead_payments p where p.overhead_id = o.id and p.month = p_month), 0) paid_now,
                  coalesce((select sum(p.amount) from public.overhead_payments p where p.overhead_id = o.id and p.month <> p_month), 0) paid_other
                  from public.overheads o where o.month = p_month
                union all
                select null, f.id, l.name, l.amount, '', false, 0, 0
                  from public.overhead_fixed f
                  cross join lateral (select o.name, o.amount, o.month from public.overheads o
                                      where o.fixed_id = f.id and o.month <= p_month order by o.month desc limit 1) l
                  where l.month < p_month and (f.stopped_from is null or p_month < f.stopped_from)) t);
end $$;

-- as in 12, with paid_amount = what was paid in this month
create or replace function public.app_overhead_put(p_key text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; m text := p_data->>'month'; nm text := trim(coalesce(p_data->>'name', ''));
  amt numeric := round(nullif(p_data->>'amount', '')::numeric, 2); nt text := coalesce(p_data->>'note', '');
  no public.overheads.paid%type := '0'; pay numeric; fx boolean := coalesce((p_data->>'fixed')::boolean, false);
  rid bigint := (p_data->>'id')::bigint; f bigint := (p_data->>'fixed_id')::bigint;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if m is null or m !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  if nm = '' then raise exception 'Enter the expense name'; end if;
  if amt is null or amt < 0 or amt = 'NaN' then raise exception 'Enter an amount of 0 or more'; end if;
  if rid is not null then
    select fixed_id into f from public.overheads where id = rid and month = m for update;
    if not found then raise exception 'Expense not found. Reload the page.'; end if;
    update public.overheads set name = nm, amount = amt, note = nt where id = rid;
  elsif f is not null then
    perform 1 from public.overhead_fixed where id = f and (stopped_from is null or m < stopped_from) for update;
    if not found then raise exception 'Expense not found. Reload the page.'; end if;
    insert into public.overheads(month, name, amount, note, paid, fixed_id) values (m, nm, amt, nt, no, f)
      on conflict (fixed_id, month) do update set name = excluded.name, amount = excluded.amount, note = excluded.note
      returning id into rid;
  else
    insert into public.overheads(month, name, amount, note, paid) values (m, nm, amt, nt, no) returning id into rid;
  end if;
  if p_data ? 'paid_amount' then pay := coalesce(nullif(p_data->>'paid_amount', '')::numeric, 0);
  elsif p_data ? 'paid' then
    pay := case when (p_data->>'paid')::boolean then amt - coalesce((select sum(p.amount) from public.overhead_payments p where p.overhead_id = rid and p.month <> m), 0) else 0 end;
  end if;
  perform app_private.overhead_pay(rid, m, pay);
  if fx and f is null then
    insert into public.overhead_fixed default values returning id into f;
    update public.overheads set fixed_id = f where id = rid;
  elsif not fx and f is not null then
    update public.overheads set fixed_id = null where id = rid;
    perform app_private.overhead_stop(f, m);
  end if;
  return jsonb_build_object('ok', true, 'id', rid);
end $$;

-- as in 13; amounts are what is still owed. partial tells the page that part payments are available
create or replace function public.app_overhead_dues(p_key text, p_month text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_month is null or p_month !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  return jsonb_build_object(
    'unpaid', (select coalesce(jsonb_agg(to_jsonb(t) order by t.month, t.fixed_id nulls last, t.id), '[]'::jsonb) from (
        select o.id, o.fixed_id, o.month, coalesce(o.carried_to, o.month) due, o.name,
            o.amount::numeric - coalesce((select sum(p.amount) from public.overhead_payments p where p.overhead_id = o.id), 0) amount from public.overheads o
          where coalesce(o.carried_to, o.month) < p_month and o.amount > 0 and coalesce(o.paid::text, '') not in ('true', '1')
        union all
        select null, f.id, g.m, g.m, l.name, l.amount::numeric from public.overhead_fixed f
          cross join lateral (select min(o.month) m from public.overheads o where o.fixed_id = f.id) b
          cross join lateral (select to_char(d, 'YYYY-MM') m from generate_series((b.m || '-01')::timestamp,
                                (p_month || '-01')::timestamp - interval '1 month', interval '1 month') d) g
          cross join lateral (select o.name, o.amount, o.month from public.overheads o
                                where o.fixed_id = f.id and o.month <= g.m order by o.month desc limit 1) l
          where l.month < g.m and l.amount > 0 and (f.stopped_from is null or g.m < f.stopped_from)) t),
    'carried_in', (select coalesce(jsonb_agg(to_jsonb(c) order by c.month, c.id), '[]'::jsonb) from (
        select o.id, o.month, o.name, o.carried_to, coalesce(o.paid::text in ('true', '1'), false) paid,
            o.amount::numeric - coalesce((select sum(p.amount) from public.overhead_payments p where p.overhead_id = o.id and p.month < p_month), 0) amount,
            coalesce((select p.amount from public.overhead_payments p where p.overhead_id = o.id and p.month = p_month), 0) paid_now,
            exists (select 1 from public.overhead_payments p where p.overhead_id = o.id and p.month < p_month) part
          from public.overheads o where o.month < p_month
            and (o.carried_to = p_month or exists (select 1 from public.overhead_payments p where p.overhead_id = o.id and p.month = p_month))) c),
    'partial', true,
    'carried_out', (select coalesce(jsonb_object_agg(o.id, o.carried_to), '{}'::jsonb)
        from public.overheads o where o.month = p_month and o.carried_to is not null));
end $$;

-- as in 13, and 'pay' sets what was paid in month p_to (items carry an amount)
create or replace function public.app_overhead_settle(p_key text, p_action text, p_to text, p_items jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; it jsonb; rid bigint; f bigint; m text; r record;
  no public.overheads.paid%type := '0'; lastp text; rem numeric; here numeric;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_action is null or p_action not in ('carry', 'paid', 'unpaid', 'back', 'pay') then raise exception 'Invalid action'; end if;
  if p_action in ('carry', 'pay') and (p_to is null or p_to !~ '^\d{4}-(0[1-9]|1[0-2])$') then raise exception 'Invalid month'; end if;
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
    select o.month, coalesce(o.paid::text in ('true', '1'), false) paid, coalesce(o.carried_to, o.month) due, o.amount::numeric amount into r from public.overheads o where o.id = rid and o.month = m for update;
    if not found then raise exception 'Expense not found. Reload the page.'; end if;
    select max(p.month), r.amount - coalesce(sum(p.amount), 0), coalesce(sum(p.amount) filter (where p.month = r.due), 0) into lastp, rem, here
      from public.overhead_payments p where p.overhead_id = rid;
    if p_action = 'carry' then
      if r.paid then raise exception 'This expense is already paid. Reload the page.'; end if;
      if p_to <= greatest(r.month, lastp) then raise exception 'Choose a later month'; end if;
      update public.overheads set carried_to = p_to where id = rid;
    elsif p_action = 'back' then
      if r.paid then raise exception 'This expense is already paid. Reload the page.'; end if;
      update public.overheads set carried_to = app_private.next_month(lastp) where id = rid;
    elsif p_action = 'pay' then
      if p_to < r.month then raise exception 'Invalid month'; end if;
      perform app_private.overhead_pay(rid, p_to, coalesce(nullif(it->>'amount', '')::numeric, 0));
    elsif p_action = 'paid' then
      if rem > 0 then perform app_private.overhead_pay(rid, r.due, here + rem); end if;
    else
      perform app_private.overhead_pay(rid, r.due, 0);
    end if;
  end loop;
  return jsonb_build_object('ok', true);
end $$;

notify pgrst, 'reload schema';
commit;
