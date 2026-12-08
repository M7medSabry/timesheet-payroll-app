create or replace function public.app_user_unlock(p_key text, p_id bigint) returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users;
begin
  u := app_private.auth(p_key);
  perform app_private.need_admin(u);
  update public.users set failed_attempts = 0, locked_until = null where id = p_id;
  if not found then raise exception 'User not found'; end if;
  return jsonb_build_object('ok', true);
end $$;
grant execute on function public.app_user_unlock(text, bigint) to anon, authenticated;
