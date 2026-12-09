-- =========================================================
-- fix-020：ルーム名を変更できるようにする（作った人と管理者）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================
create or replace function public.rename_room(target uuid, new_name text)
returns text language plpgsql security definer set search_path = public as $$
declare
  nm text := left(regexp_replace(trim(coalesce(new_name, '')), '\s+', ' ', 'g'), 40);
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  if nm = '' then raise exception 'empty name'; end if;
  update public.rooms set name = nm
   where id = target and (created_by = auth.uid() or public.is_admin());
  if not found then raise exception 'only the room creator can change this'; end if;
  return nm;
end;
$$;
revoke execute on function public.rename_room(uuid, text) from public, anon;
grant  execute on function public.rename_room(uuid, text) to authenticated;

notify pgrst, 'reload schema';
