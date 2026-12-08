-- =========================================================
-- fix-019：アカウント削除は「お問い合わせ → 管理者が削除」にする
--   ・メンバーが自分で削除する機能はなくす
--   ・管理画面の「ユーザー」タブから、管理者が削除できる
--     （ルームから外されていた記録は Discord のIDで控えて引き継ぐ）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

drop function if exists public.delete_my_account();

create table if not exists public.carried_room_bans (
  discord_id    text not null,
  room_id       uuid not null references public.rooms(id) on delete cascade,
  display_name  text not null default '',
  banned_at     timestamptz not null default now(),
  primary key (discord_id, room_id)
);
alter table public.carried_room_bans enable row level security;
revoke all on public.carried_room_bans from anon, authenticated;

create or replace function public.admin_delete_user(target uuid)
returns void language plpgsql security definer set search_path = public, auth as $$
declare
  did text;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if exists (select 1 from public.admins a where a.user_id = target) then raise exception 'cannot delete an admin'; end if;
  if exists (select 1 from public.site_bans b where b.user_id = target) then raise exception 'unban first'; end if;
  did := public.discord_id_of(target);
  if did is not null then
    insert into public.carried_room_bans (discord_id, room_id, display_name, banned_at)
      select did, b.room_id, b.display_name, b.banned_at from public.room_bans b where b.user_id = target
      on conflict do nothing;
  end if;
  delete from auth.users where id = target;
end;
$$;
revoke execute on function public.admin_delete_user(uuid) from public, anon;
grant  execute on function public.admin_delete_user(uuid) to authenticated;

notify pgrst, 'reload schema';
