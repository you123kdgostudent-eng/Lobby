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
  game          text not null default 'VALORANT' constraint statuses_game_check check (char_length(game) between 1 and 30),
  mode          text not null default 'ランク' constraint statuses_mode_check check (char_length(mode) between 1 and 20),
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


-- ===== Discord通知（fix-004 と同じ内容） =====

-- 1. 外部にHTTPリクエストを送る拡張（Supabaseに最初から入っているものを有効にするだけ）
create extension if not exists pg_net with schema extensions;

-- 2. ルームごとのウェブフックURL（誰からも直接は読めない。サイトからは関数経由でだけ扱う）
create table if not exists public.room_webhooks (
  room_id     uuid primary key references public.rooms(id) on delete cascade,
  url         text not null check (url ~ '^https://(discord\.com|discordapp\.com|ptb\.discord\.com|canary\.discord\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$'),
  site_url    text check (site_url is null or site_url ~ '^https://[^\s]+$'),
  updated_by  uuid references auth.users(id) on delete set null,
  updated_at  timestamptz not null default now()
);
alter table public.room_webhooks enable row level security;   -- ポリシーなし＝サイトから直接は読めない
revoke all on public.room_webhooks from anon, authenticated;

-- 連投防止用（同じ人の通知は1分に1回まで）
create table if not exists public.notify_log (
  room_id  uuid not null references public.rooms(id) on delete cascade,
  user_id  uuid not null references auth.users(id) on delete cascade,
  last_at  timestamptz not null,
  primary key (room_id, user_id)
);
alter table public.notify_log enable row level security;
revoke all on public.notify_log from anon, authenticated;

-- 3. Discordに1件送る
create or replace function public.post_discord(hook text, msg text)
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform net.http_post(
    url     := hook,
    body    := jsonb_build_object('content', left(msg, 1900), 'username', 'Lobby', 'allowed_mentions', jsonb_build_object('parse', jsonb_build_array())),
    headers := '{"Content-Type":"application/json"}'::jsonb
  );
end;
$$;

-- 4. 作った人だけ：ウェブフックを設定・解除（空にすると通知オフ）。設定時にテスト投稿する
create or replace function public.set_room_webhook(target uuid, hook text, site text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  rname text;
begin
  select r.name into rname from public.rooms r where r.id = target and r.created_by = auth.uid();
  if rname is null then raise exception 'only the room creator can do this'; end if;
  if hook is null or trim(hook) = '' then
    delete from public.room_webhooks where room_id = target;
    return;
  end if;
  insert into public.room_webhooks (room_id, url, site_url, updated_by, updated_at)
    values (target, trim(hook), nullif(trim(site), ''), auth.uid(), now())
    on conflict (room_id) do update set url = excluded.url, site_url = excluded.site_url, updated_by = excluded.updated_by, updated_at = now();
  perform public.post_discord(trim(hook), '✅ Lobbyの通知をこのチャンネルに設定しました（ルーム：' || rname || '）');
end;
$$;

-- メンバーなら「通知が設定済みか」だけ分かる（URLは見えない）
create or replace function public.room_webhook_enabled(target uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_member(target) and exists (select 1 from public.room_webhooks w where w.room_id = target);
$$;

-- 5. 「募集中」「今ヒマ」に切り替わった瞬間に通知する
create or replace function public.notify_lfg()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  hook   text;
  site   text;
  parts  text[] := '{}';
  msg    text;
  who    text;
begin
  -- 通知するのは「募集中」と「今ヒマ」だけ
  if new.state not in ('lfg', 'free') or new.until <= now() then return null; end if;
  -- 同じ状態のまま内容を直しただけなら送らない（今ヒマ→募集中のような切り替えや、ゲームを変えたときは送る）
  if tg_op = 'UPDATE' and old.state = new.state and old.until > now() and old.game = new.game then return null; end if;

  select w.url, w.site_url into hook, site from public.room_webhooks w where w.room_id = new.room_id;
  if hook is null then return null; end if;

  -- 同じ人は1分に1回まで
  if exists (select 1 from public.notify_log l where l.room_id = new.room_id and l.user_id = new.user_id and l.last_at > now() - interval '1 minute') then
    return null;
  end if;
  insert into public.notify_log (room_id, user_id, last_at) values (new.room_id, new.user_id, now())
    on conflict (room_id, user_id) do update set last_at = now();

  who := coalesce(nullif(new.display_name, ''), 'だれか');
  if new.game <> 'なんでも' then parts := array_append(parts, new.game); end if;
  if new.mode <> 'なんでも' then parts := array_append(parts, new.mode); end if;
  if new.state = 'lfg' then
    parts := array_append(parts, 'あと' || new.need || '人');
    if coalesce(new.rank, '') <> '' then parts := array_append(parts, new.rank); end if;
    msg := '🔴 **' || who || '** が募集中｜' || array_to_string(parts, '・');
  else
    if coalesce(new.rank, '') <> '' then parts := array_append(parts, new.rank); end if;
    msg := '🟢 **' || who || '** が今ヒマ｜誘ってくれたら行けます' || case when array_length(parts, 1) > 0 then '（' || array_to_string(parts, '・') || '）' else '' end;
  end if;
  if coalesce(new.comment, '') <> '' then msg := msg || chr(10) || '「' || new.comment || '」'; end if;
  if coalesce(new.riot, '') <> '' then msg := msg || chr(10) || 'ID：`' || replace(new.riot, '`', '') || '`'; end if;
  if site is not null then msg := msg || chr(10) || site; end if;

  perform public.post_discord(hook, msg);
  return null;
exception when others then
  -- 通知に失敗しても、ステータスの保存は止めない
  return null;
end;
$$;

drop trigger if exists statuses_notify_lfg on public.statuses;
create trigger statuses_notify_lfg
  after insert or update on public.statuses
  for each row execute function public.notify_lfg();

revoke execute on function public.post_discord(text, text)               from public, anon, authenticated;
revoke execute on function public.notify_lfg()                           from public, anon, authenticated;
revoke execute on function public.set_room_webhook(uuid, text, text)     from public, anon;
revoke execute on function public.room_webhook_enabled(uuid)             from public, anon;
grant  execute on function public.set_room_webhook(uuid, text, text)     to authenticated;
grant  execute on function public.room_webhook_enabled(uuid)             to authenticated;


-- ===== メンバーを外す・ブロック（fix-008 と同じ内容） =====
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
