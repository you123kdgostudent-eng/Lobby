-- =========================================================
-- fix-015：ルームを作った人（と管理者）が、ほかの人の募集・ステータスを消せる
--   消された人はオフラインに戻るだけ。ルームからは外れない
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================
create or replace function public.clear_status(target uuid, member uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if not exists (select 1 from public.rooms r where r.id = target and r.created_by = auth.uid()) and not public.is_admin() then
    raise exception 'only the room creator can do this';
  end if;
  update public.statuses set state = 'off' where room_id = target and user_id = member;
end;
$$;
revoke execute on function public.clear_status(uuid, uuid) from public, anon;
grant  execute on function public.clear_status(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';
