-- Fixed overhead expenses: an expense marked "Fixed" appears in every following month by itself.
-- A month shows the name and amount last saved for that expense, so a change applies to that month and the ones after it;
-- earlier months, and later months that already have their own saved record (for example, already paid), keep theirs.
-- "Paid" and the note belong to one month only. A record is stored for a month only when something is saved in it.
-- The expenses saved for December 2026 become fixed when this is first run.
-- Safe to run more than once. Everything is applied together or not at all. The functions of 09_overheads.sql are not changed.
begin;

do $$
declare bad text;
begin
  select string_agg(want.c, ', ') into bad
    from (values ('id'), ('month'), ('name'), ('amount'), ('note'), ('paid')) want(c)
    where not exists (select 1 from information_schema.columns k where k.table_schema = 'public' and k.table_name = 'overheads' and k.column_name = want.c);
  if bad is not null then raise exception 'Nothing was changed. Table overheads has no column: %', bad; end if;
  select string_agg(column_name || ' ' || data_type, ', ') into bad from information_schema.columns
    where table_schema = 'public' and table_name = 'overheads'
      and ((column_name in ('month', 'name', 'note') and data_type not in ('text', 'character varying'))
        or (column_name = 'paid' and data_type not in ('boolean', 'smallint', 'integer', 'bigint'))
        or (column_name not in ('month', 'name', 'amount', 'note', 'paid') and is_nullable = 'NO' and column_default is null and is_identity = 'NO'));
  if bad is not null then raise exception 'Nothing was changed. Table overheads is not as expected: %', bad; end if;
end $$;

-- one row per fixed expense; it is not shown from the month stopped_from onwards
create table if not exists public.overhead_fixed(
  id bigint generated always as identity primary key,
  stopped_from text,
  created_at timestamptz not null default now()
);
alter table public.overhead_fixed enable row level security;
revoke all on public.overhead_fixed from anon, authenticated;
alter table public.overheads add column if not exists fixed_id bigint references public.overhead_fixed(id);
create unique index if not exists overheads_fixed_month on public.overheads(fixed_id, month);

-- First run only: December 2026 becomes fixed. If the same name was already typed by hand once in a later month, that
-- record is used for that month instead of showing the expense twice.
do $$
declare r record; f bigint;
begin
  if exists (select 1 from public.overhead_fixed) then return; end if;
  for r in select id, name from public.overheads where month = '2026-12' order by id loop
    insert into public.overhead_fixed default values returning id into f;
    update public.overheads set fixed_id = f where id = r.id;
    update public.overheads o set fixed_id = f
      where o.month > '2026-12' and o.fixed_id is null and lower(trim(o.name)) = lower(trim(r.name))
        and (select count(*) from public.overheads x where x.month in (o.month, '2026-12') and lower(trim(x.name)) = lower(trim(r.name))) = 2
        and (select count(*) from public.overheads x where x.month = o.month and lower(trim(x.name)) = lower(trim(r.name))) = 1;
  end loop;
end $$;

-- The expenses of one month. A fixed expense with no record in that month yet comes with id null.
create or replace function public.app_overhead_month(p_key text, p_month text) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_month is null or p_month !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'fixed_id', t.fixed_id, 'name', t.name, 'amount', t.amount,
            'note', t.note, 'paid', t.paid) order by t.fixed_id nulls last, t.id), '[]'::jsonb)
          from (select o.id, o.fixed_id, o.name, o.amount, coalesce(o.note, '') note, coalesce(o.paid::text in ('true', '1'), false) paid
                  from public.overheads o where o.month = p_month
                union all
                select null, f.id, l.name, l.amount, '', false
                  from public.overhead_fixed f
                  cross join lateral (select o.name, o.amount, o.month from public.overheads o
                                      where o.fixed_id = f.id and o.month <= p_month order by o.month desc limit 1) l
                  where l.month < p_month and (f.stopped_from is null or p_month < f.stopped_from)) t);
end $$;

-- End a fixed expense from p_from onwards. Later records already marked paid stay, as one-time expenses.
create or replace function app_private.overhead_stop(p_fixed bigint, p_from text) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.overheads where fixed_id = p_fixed and month >= p_from and coalesce(paid::text, '') not in ('true', '1');
  update public.overheads set fixed_id = null where fixed_id = p_fixed and month >= p_from;
  update public.overhead_fixed set stopped_from = p_from where id = p_fixed;
end $$;
revoke all on function app_private.overhead_stop(bigint, text) from public, anon, authenticated;

-- Add or change an expense in one month: {month, id, fixed_id, name, amount, note, paid, fixed}
create or replace function public.app_overhead_put(p_key text, p_data jsonb) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; m text := p_data->>'month'; nm text := trim(coalesce(p_data->>'name', ''));
  amt numeric := round(nullif(p_data->>'amount', '')::numeric, 2); nt text := coalesce(p_data->>'note', '');
  pd public.overheads.paid%type := case when (p_data->>'paid')::boolean then '1' else '0' end; fx boolean := coalesce((p_data->>'fixed')::boolean, false);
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
    update public.overheads set name = nm, amount = amt, note = nt, paid = pd where id = rid;
  elsif f is not null then
    perform 1 from public.overhead_fixed where id = f and (stopped_from is null or m < stopped_from) for update;
    if not found then raise exception 'Expense not found. Reload the page.'; end if;
    insert into public.overheads(month, name, amount, note, paid, fixed_id) values (m, nm, amt, nt, pd, f)
      on conflict (fixed_id, month) do update set name = excluded.name, amount = excluded.amount, note = excluded.note, paid = excluded.paid
      returning id into rid;
  else
    insert into public.overheads(month, name, amount, note, paid) values (m, nm, amt, nt, pd) returning id into rid;
  end if;
  if fx and f is null then
    insert into public.overhead_fixed default values returning id into f;
    update public.overheads set fixed_id = f where id = rid;
  elsif not fx and f is not null then
    update public.overheads set fixed_id = null where id = rid;
    perform app_private.overhead_stop(f, m);
  end if;
  return jsonb_build_object('ok', true, 'id', rid);
end $$;

-- Delete an expense from one month; a fixed one also stops from that month onwards. Earlier months stay.
create or replace function public.app_overhead_remove(p_key text, p_month text, p_id bigint, p_fixed bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; f bigint := p_fixed;
begin
  u := app_private.auth(p_key);
  perform app_private.need_staff(u);
  if p_month is null or p_month !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Invalid month'; end if;
  if p_id is not null then
    delete from public.overheads where id = p_id and month = p_month returning fixed_id into f;
    if not found then raise exception 'Expense not found. Reload the page.'; end if;
  end if;
  if f is not null then perform app_private.overhead_stop(f, p_month); end if;
  return jsonb_build_object('ok', true);
end $$;

grant execute on function public.app_overhead_month(text, text) to anon, authenticated;
grant execute on function public.app_overhead_put(text, jsonb) to anon, authenticated;
grant execute on function public.app_overhead_remove(text, text, bigint, bigint) to anon, authenticated;
notify pgrst, 'reload schema';
commit;
