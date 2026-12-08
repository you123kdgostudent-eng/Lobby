-- Lobby 募集ボード：Supabase の SQL Editor に貼り付けて一度だけ実行してください。

-- ルーム（招待コードで入るグループ）
create table if not exists public.rooms (
  id          uuid primary key default gen_random_uuid(),
  code        text not null unique,
  name        text not null check (char_length(name) between 1 and 40),
  created_by  uuid not null references auth.users(id) on delete cascade,
  created_at  timestamptz not null default now()
);

-- ルームのメンバー
create table if not exists public.room_members (
  room_id    uuid not null references public.rooms(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  joined_at  timestamptz not null default now(),
  primary key (room_id, user_id)
);

-- 各メンバーのステータス（ルームごとに1行）
create table if not exists public.statuses (
  room_id       uuid not null references public.rooms(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  display_name  text not null default '' check (char_length(display_name) <= 40),
  avatar_url    text check (avatar_url is null or avatar_url like 'https://%'),
  state         text not null default 'off' check (state in ('lfg','free','playing','off')),
  mode          text not null default 'ランク' check (mode in ('ランク','アンレート','スイフト','カスタム','なんでも')),
  need          smallint not null default 1 check (need between 1 and 4),
  hours         numeric(3,1) not null default 2 check (hours in (0.5, 1, 2, 4)),
  riot          text not null default '' check (char_length(riot) <= 40),
  rank          text not null default '' check (char_length(rank) <= 30),
  comment       text not null default '' check (char_length(comment) <= 80),
  updated_at    timestamptz not null default now(),
  until         timestamptz not null default now(),
  primary key (room_id, user_id)
);

-- 自分がそのルームのメンバーか（RLSの判定用）
create or replace function public.is_member(r uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.room_members m where m.room_id = r and m.user_id = auth.uid());
$$;

alter table public.rooms        enable row level security;
alter table public.room_members enable row level security;
alter table public.statuses     enable row level security;

-- メンバーだけがルームとメンバー一覧とステータスを読める
drop policy if exists "rooms: members read"      on public.rooms;
drop policy if exists "members: members read"    on public.room_members;
drop policy if exists "members: leave"           on public.room_members;
drop policy if exists "statuses: members read"   on public.statuses;
drop policy if exists "statuses: insert own"     on public.statuses;
drop policy if exists "statuses: update own"     on public.statuses;
drop policy if exists "statuses: delete own"     on public.statuses;

create policy "rooms: members read"    on public.rooms        for select to authenticated using (public.is_member(id));
create policy "members: members read"  on public.room_members for select to authenticated using (public.is_member(room_id));
create policy "members: leave"         on public.room_members for delete to authenticated using (user_id = auth.uid());
create policy "statuses: members read" on public.statuses     for select to authenticated using (public.is_member(room_id));
-- 書けるのは自分の行だけ
create policy "statuses: insert own"   on public.statuses for insert to authenticated with check (user_id = auth.uid() and public.is_member(room_id));
create policy "statuses: update own"   on public.statuses for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid() and public.is_member(room_id));
create policy "statuses: delete own"   on public.statuses for delete to authenticated using (user_id = auth.uid());

-- ルームを作る（作った人は自動でメンバーになる）
create or replace function public.create_room(room_name text)
returns table (id uuid, code text) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  new_code text;
  new_id   uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  loop
    new_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
    exit when not exists (select 1 from public.rooms r where r.code = new_code);
  end loop;
  insert into public.rooms (code, name, created_by)
    values (new_code, coalesce(nullif(left(trim(room_name), 40), ''), 'ロビー'), auth.uid())
    returning rooms.id into new_id;
  insert into public.room_members (room_id, user_id) values (new_id, auth.uid());
  return query select new_id, new_code;
end;
$$;

-- 招待コードで参加する
create or replace function public.join_room(invite_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  rid uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  select r.id into rid from public.rooms r where r.code = upper(trim(invite_code));
  if rid is null then raise exception 'invalid invite code'; end if;
  insert into public.room_members (room_id, user_id) values (rid, auth.uid()) on conflict do nothing;
  return rid;
end;
$$;

revoke execute on function public.create_room(text) from public, anon;
revoke execute on function public.join_room(text)   from public, anon;
revoke execute on function public.is_member(uuid)   from public, anon;
grant  execute on function public.create_room(text) to authenticated;
grant  execute on function public.join_room(text)   to authenticated;
grant  execute on function public.is_member(uuid)   to authenticated;

-- テーブルをサイトから使えるようにする（Supabaseの新しいプロジェクトでは自動で付かないことがあるため明示）
grant usage on schema public to authenticated;
grant select, delete                 on public.room_members to authenticated;
grant select                         on public.rooms        to authenticated;
grant select, insert, update, delete on public.statuses     to authenticated;

-- ステータスの変更をリアルタイム配信する
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'statuses') then
    alter publication supabase_realtime add table public.statuses;
  end if;
end $$;


-- ===== ルーム削除・自動削除（fix-002 と同じ内容） =====
-- 1. ルームごとに「全員抜けたら自動削除するか」を持たせる（初期はオン）
alter table public.rooms add column if not exists auto_delete boolean not null default true;

-- 2. 最後の1人が抜けたら、自動削除がオンのルームを消す
create or replace function public.cleanup_empty_room()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.room_members m where m.room_id = old.room_id) then
    delete from public.rooms r where r.id = old.room_id and r.auto_delete;
  end if;
  return null;
end;
$$;

drop trigger if exists room_members_cleanup on public.room_members;
create trigger room_members_cleanup
  after delete on public.room_members
  for each row execute function public.cleanup_empty_room();

-- 3. ルームを作る（自動削除のオン／オフを選べる）
drop function if exists public.create_room(text);
create or replace function public.create_room(room_name text, auto_del boolean default true)
returns table (id uuid, code text) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  new_code text;
  new_id   uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  loop
    new_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
    exit when not exists (select 1 from public.rooms r where r.code = new_code);
  end loop;
  insert into public.rooms (code, name, created_by, auto_delete)
    values (new_code, coalesce(nullif(left(trim(room_name), 40), ''), 'ロビー'), auth.uid(), coalesce(auto_del, true))
    returning rooms.id into new_id;
  insert into public.room_members (room_id, user_id) values (new_id, auth.uid());
  return query select new_id, new_code;
end;
$$;

-- 4. 作った人だけ：自動削除の切り替え
create or replace function public.set_room_auto_delete(target uuid, enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.rooms set auto_delete = coalesce(enabled, true)
   where id = target and created_by = auth.uid();
  if not found then raise exception 'only the room creator can change this'; end if;
end;
$$;

-- 5. 作った人だけ：ルームを削除（メンバーとステータスもまとめて消える）
create or replace function public.delete_room(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.rooms where id = target and created_by = auth.uid();
  if not found then raise exception 'only the room creator can delete this room'; end if;
end;
$$;

revoke execute on function public.create_room(text, boolean)          from public, anon;
revoke execute on function public.set_room_auto_delete(uuid, boolean) from public, anon;
revoke execute on function public.delete_room(uuid)                   from public, anon;
revoke execute on function public.cleanup_empty_room()                from public, anon, authenticated;
grant  execute on function public.create_room(text, boolean)          to authenticated;
grant  execute on function public.set_room_auto_delete(uuid, boolean) to authenticated;
grant  execute on function public.delete_room(uuid)                   to authenticated;


-- ===== ルーム数の上限・招待コードの作り直し（fix-003 と同じ内容） =====

-- 1. ルームを作る（1人5個まで）
create or replace function public.create_room(room_name text, auto_del boolean default true)
returns table (id uuid, code text) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  new_code text;
  new_id   uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  -- 同じ人が同時に作っても上限を超えないよう、その人単位で順番待ちにする
  perform pg_advisory_xact_lock(hashtext('create_room:' || auth.uid()::text));
  if (select count(*) from public.rooms r where r.created_by = auth.uid()) >= 5 then
    raise exception 'room limit reached';
  end if;
  loop
    new_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
    exit when not exists (select 1 from public.rooms r where r.code = new_code);
  end loop;
  insert into public.rooms (code, name, created_by, auto_delete)
    values (new_code, coalesce(nullif(left(trim(room_name), 40), ''), 'ロビー'), auth.uid(), coalesce(auto_del, true))
    returning rooms.id into new_id;
  insert into public.room_members (room_id, user_id) values (new_id, auth.uid());
  return query select new_id, new_code;
end;
$$;

-- 2. 作った人だけ：招待コードを作り直す（古いリンクとコードは使えなくなる）
create or replace function public.regenerate_invite(target uuid)
returns text language plpgsql security definer set search_path = public as $$
declare
  new_code text;
begin
  if not exists (select 1 from public.rooms r where r.id = target and r.created_by = auth.uid()) then
    raise exception 'only the room creator can do this';
  end if;
  loop
    new_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 10));
    exit when not exists (select 1 from public.rooms r where r.code = new_code);
  end loop;
  update public.rooms set code = new_code where id = target;
  return new_code;
end;
$$;

revoke execute on function public.regenerate_invite(uuid) from public, anon;
grant  execute on function public.regenerate_invite(uuid) to authenticated;
