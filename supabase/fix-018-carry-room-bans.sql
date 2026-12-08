-- =========================================================
-- fix-018：アカウントを削除して作り直しても、ルームから外された状態は残す
--   ・削除するときに「外されたルーム」を Discord のIDで控えておく
--   ・同じ Discord アカウントで作り直しても、そのルームには入れない
--   ・ログインし直したら、ルームの「ブロック中の人」にまた表示される（解除もできる）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

create table if not exists public.carried_room_bans (
  discord_id    text not null,
  room_id       uuid not null references public.rooms(id) on delete cascade,
  display_name  text not null default '',
  banned_at     timestamptz not null default now(),
  primary key (discord_id, room_id)
);
alter table public.carried_room_bans enable row level security;
revoke all on public.carried_room_bans from anon, authenticated;

-- アカウント削除（外されたルームを控えてから消す）
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public, auth as $$
declare
  did text;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_admin() then raise exception 'admin cannot delete'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  did := public.discord_id_of(auth.uid());
  if did is not null then
    insert into public.carried_room_bans (discord_id, room_id, display_name, banned_at)
      select did, b.room_id, b.display_name, b.banned_at from public.room_bans b where b.user_id = auth.uid()
      on conflict do nothing;
  end if;
  delete from auth.users where id = auth.uid();
end;
$$;

-- ルームに入るときのチェック（どの入り方でも効くように、メンバー追加の直前で見る）
create or replace function public.check_carried_room_ban()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  did text;
begin
  did := public.discord_id_of(new.user_id);
  if did is not null and exists (select 1 from public.carried_room_bans c where c.discord_id = did and c.room_id = new.room_id) then
    raise exception 'you cannot join this room';
  end if;
  return new;
end;
$$;
drop trigger if exists room_members_carried_ban on public.room_members;
create trigger room_members_carried_ban before insert on public.room_members
  for each row execute function public.check_carried_room_ban();

-- ログイン後に呼ぶ：控えておいた「外された」記録を、新しいアカウントに付け直す
create or replace function public.claim_carried_bans()
returns void language plpgsql security definer set search_path = public as $$
declare
  did text;
begin
  if auth.uid() is null then return; end if;
  did := public.discord_id_of(auth.uid());
  if did is null then return; end if;
  insert into public.room_bans (room_id, user_id, display_name, banned_at)
    select c.room_id, auth.uid(), c.display_name, c.banned_at from public.carried_room_bans c where c.discord_id = did
    on conflict do nothing;
  delete from public.carried_room_bans where discord_id = did;
end;
$$;

revoke execute on function public.check_carried_room_ban() from public, anon, authenticated;
revoke execute on function public.claim_carried_bans()     from public, anon;
grant  execute on function public.claim_carried_bans()     to authenticated;

notify pgrst, 'reload schema';
