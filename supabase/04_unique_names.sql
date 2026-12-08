-- 04_unique_names.sql : employee and project names are unique regardless of capital letters
create unique index if not exists employees_name_lower_uq on public.employees(lower(name));
create unique index if not exists projects_name_lower_uq on public.projects(lower(name));

-- fixed search_path on the private helpers (Supabase security advisor)
alter function app_private.worked_minutes(text, text) set search_path = pg_catalog;
alter function app_private.need_staff(public.users) set search_path = pg_catalog, public;
alter function app_private.need_admin(public.users) set search_path = pg_catalog, public;
alter function app_private.can_see(public.users, bigint) set search_path = pg_catalog, public;
