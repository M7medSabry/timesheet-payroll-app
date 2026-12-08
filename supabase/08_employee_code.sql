-- Employee code (staff number): free text, unique when filled. app_employee_save now stores it (see migration "employee_code").
alter table public.employees add column if not exists code text not null default '';
create unique index if not exists employees_code_uq on public.employees (lower(code)) where code <> '';
