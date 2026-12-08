-- ルームを作った人だけがメンバーを外せる（外した人は入り直せない）。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。

-- 1. ブロックした人の一覧（サイトから直接は読めない。関数経由でだけ扱う）
create table if not exists public.room_bans (
  room_id       uuid not null references public.rooms(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  display_name  text not null default '',
  banned_at     timestamptz not null default now(),
  primary key (room_id, user_id)
);
alter table public.room_bans enable row level security;
revoke all on public.room_bans from anon, authenticated;

-- 2. 作った人だけ：メンバーを外してブロックする
create or replace function public.kick_member(target uuid, member uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  nm text;
begin
  if not exists (select 1 from public.rooms r where r.id = target and r.created_by = auth.uid()) then
    raise exception 'only the room creator can do this';
  end if;
  if member = auth.uid() then raise exception 'cannot kick yourself'; end if;
  select s.display_name into nm from public.statuses s where s.room_id = target and s.user_id = member;
  insert into public.room_bans (room_id, user_id, display_name) values (target, member, coalesce(nm, ''))
    on conflict (room_id, user_id) do update set banned_at = now();
  delete from public.statuses     where room_id = target and user_id = member;
  delete from public.room_members where room_id = target and user_id = member;
end;
$$;

-- 3. 作った人だけ：ブロック中の人を見る・解除する
create or replace function public.list_bans(target uuid)
returns table (user_id uuid, display_name text, banned_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not exists (select 1 from public.rooms r where r.id = target and r.created_by = auth.uid()) then
    raise exception 'only the room creator can do this';
  end if;
  return query select b.user_id, b.display_name, b.banned_at from public.room_bans b where b.room_id = target order by b.banned_at desc;
end;
$$;

create or replace function public.unban_member(target uuid, member uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.rooms r where r.id = target and r.created_by = auth.uid()) then
    raise exception 'only the room creator can do this';
  end if;
  delete from public.room_bans where room_id = target and user_id = member;
end;
$$;

-- 4. 招待コードで参加するとき、ブロックされていたら入れない
create or replace function public.join_room(invite_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  rid uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select r.id into rid from public.rooms r where r.code = upper(trim(invite_code));
  if rid is null then raise exception 'invalid invite code'; end if;
  if exists (select 1 from public.room_bans b where b.room_id = rid and b.user_id = auth.uid()) then
    raise exception 'you cannot join this room';
  end if;
  insert into public.room_members (room_id, user_id) values (rid, auth.uid()) on conflict do nothing;
  return rid;
end;
$$;

revoke execute on function public.kick_member(uuid, uuid)  from public, anon;
revoke execute on function public.list_bans(uuid)          from public, anon;
revoke execute on function public.unban_member(uuid, uuid) from public, anon;
grant  execute on function public.kick_member(uuid, uuid)  to authenticated;
grant  execute on function public.list_bans(uuid)          to authenticated;
grant  execute on function public.unban_member(uuid, uuid) to authenticated;
