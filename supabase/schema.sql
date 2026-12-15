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


-- ===== セキュリティ強化と管理者機能（fix-009 と同じ内容） =====

-- =========================================================
-- 1. なりすまし・出しっぱなし対策
--    名前とアイコンは Discord のログイン情報から必ず取り直す（自分で書き換えても無視される）
--    表示時間もサーバー側で計算する（100年出しっぱなし、などはできない）
-- =========================================================
create or replace function public.statuses_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  meta jsonb;
  av   text;
begin
  select u.raw_user_meta_data into meta from auth.users u where u.id = new.user_id;
  new.display_name := left(coalesce(
    nullif(meta -> 'custom_claims' ->> 'global_name', ''),
    nullif(meta ->> 'full_name', ''),
    nullif(meta ->> 'name', ''),
    nullif(meta ->> 'user_name', ''),
    'Player'), 40);
  av := meta ->> 'avatar_url';
  new.avatar_url := case when av ~ '^https://cdn\.discordapp\.com/[A-Za-z0-9_./-]+$' then av else null end;

  if tg_op = 'UPDATE'
     and new.state = old.state and new.hours = old.hours and new.updated_at = old.updated_at then
    -- 名前やアイコンだけの更新：時間は変えない
    new.updated_at := old.updated_at;
    new.until := old.until;
  else
    new.updated_at := now();
    new.until := case when new.state = 'off' then now() else now() + make_interval(mins => (new.hours * 60)::int) end;
  end if;
  return new;
end;
$$;

drop trigger if exists statuses_guard on public.statuses;
create trigger statuses_guard
  before insert or update on public.statuses
  for each row execute function public.statuses_guard();

-- アイコンは Discord の画像サーバーのものだけ（任意のURLで閲覧者のIPを抜く、を防ぐ）
update public.statuses set avatar_url = null where avatar_url is not null and avatar_url !~ '^https://cdn\.discordapp\.com/';
alter table public.statuses drop constraint if exists statuses_avatar_url_check;
alter table public.statuses add constraint statuses_avatar_url_check check (avatar_url is null or avatar_url ~ '^https://cdn\.discordapp\.com/');

-- =========================================================
-- 2. 管理者とサイト全体のBAN
-- =========================================================
create table if not exists public.admins (
  user_id   uuid primary key references auth.users(id) on delete cascade,
  added_at  timestamptz not null default now()
);
alter table public.admins enable row level security;
revoke all on public.admins from anon, authenticated;

create table if not exists public.site_bans (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  reason     text not null default '' check (char_length(reason) <= 200),
  banned_by  uuid references auth.users(id) on delete set null,
  banned_at  timestamptz not null default now()
);
alter table public.site_bans enable row level security;
revoke all on public.site_bans from anon, authenticated;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins a where a.user_id = auth.uid());
$$;

create or replace function public.is_site_banned()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_bans b where b.user_id = auth.uid());
$$;

-- BANされた人はステータスを出せない
drop policy if exists "statuses: insert own" on public.statuses;
drop policy if exists "statuses: update own" on public.statuses;
create policy "statuses: insert own" on public.statuses for insert to authenticated
  with check (user_id = auth.uid() and public.is_member(room_id) and not public.is_site_banned());
create policy "statuses: update own" on public.statuses for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.is_member(room_id) and not public.is_site_banned());

-- BANされた人はルームを作れない・入れない（fix-003 の上限、fix-008 のルームBANもそのまま）
create or replace function public.create_room(room_name text, auto_del boolean default true)
returns table (id uuid, code text) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  new_code text;
  new_id   uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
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

create or replace function public.join_room(invite_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  rid uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  select r.id into rid from public.rooms r where r.code = upper(trim(invite_code));
  if rid is null then raise exception 'invalid invite code'; end if;
  if exists (select 1 from public.room_bans b where b.room_id = rid and b.user_id = auth.uid()) then
    raise exception 'you cannot join this room';
  end if;
  insert into public.room_members (room_id, user_id) values (rid, auth.uid()) on conflict do nothing;
  return rid;
end;
$$;

-- =========================================================
-- 3. 管理者だけが使える関数（管理画面用）
--    すべて最初に is_admin() を確認する。管理者でなければエラー
-- =========================================================
create or replace function public.admin_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  res jsonb;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select jsonb_build_object(
    'users',        (select count(*) from auth.users),
    'users_7d',     (select count(*) from auth.users u where u.created_at > now() - interval '7 days'),
    'active_7d',    (select count(*) from auth.users u where u.last_sign_in_at > now() - interval '7 days'),
    'rooms',        (select count(*) from public.rooms),
    'rooms_7d',     (select count(*) from public.rooms r where r.created_at > now() - interval '7 days'),
    'online',       (select count(distinct s.user_id) from public.statuses s where s.state <> 'off' and s.until > now()),
    'lfg',          (select count(*) from public.statuses s where s.state = 'lfg' and s.until > now()),
    'free',         (select count(*) from public.statuses s where s.state = 'free' and s.until > now()),
    'playing',      (select count(*) from public.statuses s where s.state = 'playing' and s.until > now()),
    'banned',       (select count(*) from public.site_bans),
    'webhooks',     (select count(*) from public.room_webhooks),
    'games',        coalesce((select jsonb_agg(jsonb_build_object('game', g.game, 'n', g.n) order by g.n desc)
                      from (select s.game, count(*) n from public.statuses s
                            where s.updated_at > now() - interval '7 days' and s.state <> 'off' group by s.game) g), '[]'::jsonb)
  ) into res;
  return res;
end;
$$;

create or replace function public.admin_rooms()
returns table (id uuid, name text, code text, created_at timestamptz, creator_id uuid, creator_name text,
               members int, online int, webhook boolean, auto_delete boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query
  select r.id, r.name, r.code, r.created_at, r.created_by,
         left(coalesce(nullif(u.raw_user_meta_data -> 'custom_claims' ->> 'global_name', ''), u.raw_user_meta_data ->> 'full_name', 'Player'), 40),
         (select count(*)::int from public.room_members m where m.room_id = r.id),
         (select count(*)::int from public.statuses s where s.room_id = r.id and s.state <> 'off' and s.until > now()),
         exists (select 1 from public.room_webhooks w where w.room_id = r.id),
         r.auto_delete
  from public.rooms r left join auth.users u on u.id = r.created_by
  order by r.created_at desc
  limit 1000;
end;
$$;

create or replace function public.admin_users()
returns table (id uuid, name text, avatar_url text, created_at timestamptz, last_sign_in_at timestamptz,
               rooms_created int, rooms_joined int, banned boolean, ban_reason text, is_admin boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query
  select u.id,
         left(coalesce(nullif(u.raw_user_meta_data -> 'custom_claims' ->> 'global_name', ''), u.raw_user_meta_data ->> 'full_name', u.raw_user_meta_data ->> 'name', 'Player'), 40),
         case when (u.raw_user_meta_data ->> 'avatar_url') ~ '^https://cdn\.discordapp\.com/' then u.raw_user_meta_data ->> 'avatar_url' end,
         u.created_at, u.last_sign_in_at,
         (select count(*)::int from public.rooms r where r.created_by = u.id),
         (select count(*)::int from public.room_members m where m.user_id = u.id),
         exists (select 1 from public.site_bans b where b.user_id = u.id),
         (select b.reason from public.site_bans b where b.user_id = u.id),
         exists (select 1 from public.admins a where a.user_id = u.id)
  from auth.users u
  order by u.created_at desc
  limit 2000;
end;
$$;

create or replace function public.admin_delete_room(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.rooms where id = target;
end;
$$;

-- サイト全体からBAN：その人のステータスとメンバー情報を消し、ログインしても何もできなくする
-- with_rooms = true なら、その人が作ったルームもまとめて消す
create or replace function public.admin_ban_user(target uuid, why text default '', with_rooms boolean default false)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if target = auth.uid() then raise exception 'cannot ban yourself'; end if;
  if exists (select 1 from public.admins a where a.user_id = target) then raise exception 'cannot ban an admin'; end if;
  insert into public.site_bans (user_id, reason, banned_by) values (target, left(coalesce(why, ''), 200), auth.uid())
    on conflict (user_id) do update set reason = excluded.reason, banned_by = excluded.banned_by, banned_at = now();
  if with_rooms then delete from public.rooms where created_by = target; end if;
  delete from public.statuses     where user_id = target;
  delete from public.room_members where user_id = target;
end;
$$;

create or replace function public.admin_unban_user(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.site_bans where user_id = target;
end;
$$;

-- 権限：内部用は誰からも呼べない、画面用はログインした人だけ（中で管理者チェック）
revoke execute on function public.statuses_guard()                          from public, anon, authenticated;
revoke execute on function public.is_site_banned()                          from public, anon;
revoke execute on function public.is_admin()                                from public, anon;
revoke execute on function public.admin_overview()                          from public, anon;
revoke execute on function public.admin_rooms()                             from public, anon;
revoke execute on function public.admin_users()                             from public, anon;
revoke execute on function public.admin_delete_room(uuid)                   from public, anon;
revoke execute on function public.admin_ban_user(uuid, text, boolean)       from public, anon;
revoke execute on function public.admin_unban_user(uuid)                    from public, anon;
grant  execute on function public.is_site_banned()                          to authenticated;
grant  execute on function public.is_admin()                                to authenticated;
grant  execute on function public.admin_overview()                          to authenticated;
grant  execute on function public.admin_rooms()                             to authenticated;
grant  execute on function public.admin_users()                             to authenticated;
grant  execute on function public.admin_delete_room(uuid)                   to authenticated;
grant  execute on function public.admin_ban_user(uuid, text, boolean)       to authenticated;
grant  execute on function public.admin_unban_user(uuid)                    to authenticated;

-- =========================================================
-- 4. あなたを管理者にする
--    下の select で一覧を見て、自分（sunsun）の id を確認してから、
--    最後の insert の 'ここにid' を書き換えて実行してください。
-- =========================================================
-- select id, raw_user_meta_data ->> 'full_name' as name, created_at from auth.users order by created_at;
-- insert into public.admins (user_id) values ('ここにid') on conflict do nothing;


-- ===== ルーム作成を管理者だけに（fix-010 と同じ内容） =====

-- 1. サイト全体の設定（1行だけのテーブル）
create table if not exists public.site_settings (
  id          int primary key default 1 check (id = 1),
  rooms_open  boolean not null default false,   -- false = 管理者だけがルームを作れる
  updated_at  timestamptz not null default now()
);
insert into public.site_settings (id) values (1) on conflict do nothing;
alter table public.site_settings enable row level security;
revoke all on public.site_settings from anon, authenticated;

-- 2. 今ログインしている人がルームを作れるか
create or replace function public.room_creation_open()
returns boolean language sql stable security definer set search_path = public as $$
  select public.is_admin() or coalesce((select s.rooms_open from public.site_settings s where s.id = 1), false);
$$;

-- 3. 管理者だけ：設定を見る・切り替える
create or replace function public.admin_settings()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return (select jsonb_build_object('rooms_open', s.rooms_open, 'updated_at', s.updated_at) from public.site_settings s where s.id = 1);
end;
$$;

create or replace function public.admin_set_rooms_open(open boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.site_settings set rooms_open = coalesce(open, false), updated_at = now() where id = 1;
end;
$$;

-- 4. ルームを作る：作成が閉じていれば管理者以外は作れない。管理者は5個の上限なし
create or replace function public.create_room(room_name text, auto_del boolean default true)
returns table (id uuid, code text) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  new_code text;
  new_id   uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  if not public.room_creation_open() then raise exception 'room creation closed'; end if;
  perform pg_advisory_xact_lock(hashtext('create_room:' || auth.uid()::text));
  if not public.is_admin() and (select count(*) from public.rooms r where r.created_by = auth.uid()) >= 5 then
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

revoke execute on function public.room_creation_open()          from public, anon;
revoke execute on function public.admin_settings()              from public, anon;
revoke execute on function public.admin_set_rooms_open(boolean) from public, anon;
grant  execute on function public.room_creation_open()          to authenticated;
grant  execute on function public.admin_settings()              to authenticated;
grant  execute on function public.admin_set_rooms_open(boolean) to authenticated;


-- ===== 乗りたい！とルームチャット（fix-011 と同じ内容） =====

-- =========================================================
-- 1. 「乗りたい！」
-- =========================================================
create table if not exists public.join_requests (
  room_id       uuid not null references public.rooms(id) on delete cascade,
  host_id       uuid not null references auth.users(id) on delete cascade,
  requester_id  uuid not null references auth.users(id) on delete cascade,
  created_at    timestamptz not null default now(),
  primary key (room_id, host_id, requester_id)
);
alter table public.join_requests enable row level security;
revoke all on public.join_requests from anon, authenticated;
grant select on public.join_requests to authenticated;

drop policy if exists "join_requests: members read" on public.join_requests;
create policy "join_requests: members read" on public.join_requests for select to authenticated using (public.is_member(room_id));

-- Discordへ送る（メンションしてよい相手を指定できる版）
create or replace function public.post_discord_mention(hook text, msg text, users text[])
returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform net.http_post(
    url     := hook,
    body    := jsonb_build_object('content', left(msg, 1900), 'username', 'Lobby',
                 'allowed_mentions', jsonb_build_object('parse', jsonb_build_array(), 'users', to_jsonb(coalesce(users, '{}'::text[])))),
    headers := '{"Content-Type":"application/json"}'::jsonb
  );
end;
$$;

-- Discordの本人ID（数字）をログイン情報から取り出す
create or replace function public.discord_id_of(uid uuid)
returns text language sql stable security definer set search_path = public as $$
  select case when x ~ '^[0-9]{15,21}$' then x end
  from (select coalesce(u.raw_user_meta_data ->> 'provider_id', u.raw_user_meta_data ->> 'sub') as x from auth.users u where u.id = uid) t;
$$;

-- 乗りたい！を押す：同じ募集には1回だけ。初回だけ通知を送る。戻り値＝新しく押せたか
create or replace function public.request_join(target uuid, host uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  hook   text;
  site   text;
  hname  text;
  rname  text;
  did    text;
  msg    text;
  n      int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  if not public.is_member(target) then raise exception 'not a member'; end if;
  if host = auth.uid() then raise exception 'cannot join yourself'; end if;
  if not exists (select 1 from public.statuses s where s.room_id = target and s.user_id = host and s.state = 'lfg' and s.until > now()) then
    raise exception 'not recruiting';
  end if;

  insert into public.join_requests (room_id, host_id, requester_id) values (target, host, auth.uid())
    on conflict do nothing;
  get diagnostics n = row_count;
  if n = 0 then return false; end if;

  select w.url, w.site_url into hook, site from public.room_webhooks w where w.room_id = target;
  if hook is not null then
    select s.display_name into hname from public.statuses s where s.room_id = target and s.user_id = host;
    select s.display_name into rname from public.statuses s where s.room_id = target and s.user_id = auth.uid();
    did := public.discord_id_of(host);
    msg := '🙋 **' || coalesce(nullif(rname, ''), 'だれか') || '** が **' || coalesce(nullif(hname, ''), 'だれか') || '** の募集に乗りたい！';
    if did is not null then msg := msg || ' <@' || did || '>'; end if;
    if site is not null then msg := msg || chr(10) || site; end if;
    begin
      perform public.post_discord_mention(hook, msg, case when did is null then '{}'::text[] else array[did] end);
    exception when others then null;   -- 通知に失敗しても「乗りたい」は記録する
    end;
  end if;
  return true;
end;
$$;

create or replace function public.cancel_join(target uuid, host uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.join_requests where room_id = target and host_id = host and requester_id = auth.uid();
end;
$$;

-- 新しく「募集中」にしたら、前回の「乗りたい」は消す（新しい募集として数え直す）
create or replace function public.reset_join_requests()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.state = 'lfg' and new.until > now()
     and (tg_op = 'INSERT' or old.state <> 'lfg' or old.until <= now()) then
    delete from public.join_requests where room_id = new.room_id and host_id = new.user_id;
  end if;
  return null;
end;
$$;
drop trigger if exists statuses_reset_join on public.statuses;
create trigger statuses_reset_join after insert or update on public.statuses
  for each row execute function public.reset_join_requests();

-- 抜けた・外された人の「乗りたい」も消す
create or replace function public.cleanup_member_requests()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  delete from public.join_requests where room_id = old.room_id and (requester_id = old.user_id or host_id = old.user_id);
  return null;
end;
$$;
drop trigger if exists room_members_cleanup_requests on public.room_members;
create trigger room_members_cleanup_requests after delete on public.room_members
  for each row execute function public.cleanup_member_requests();

-- =========================================================
-- 2. ルームチャット（ルームのメンバー全員が見える。24時間で消える）
-- =========================================================
create table if not exists public.room_messages (
  id            bigint generated always as identity primary key,
  room_id       uuid not null references public.rooms(id) on delete cascade,
  user_id       uuid not null references auth.users(id) on delete cascade,
  display_name  text not null default '',
  avatar_url    text check (avatar_url is null or avatar_url ~ '^https://cdn\.discordapp\.com/'),
  body          text not null check (char_length(trim(body)) between 1 and 200),
  created_at    timestamptz not null default now()
);
create index if not exists room_messages_room_time on public.room_messages (room_id, created_at desc);
alter table public.room_messages enable row level security;
revoke all on public.room_messages from anon, authenticated;
grant select, insert, delete on public.room_messages to authenticated;

drop policy if exists "messages: members read"   on public.room_messages;
drop policy if exists "messages: members write"  on public.room_messages;
drop policy if exists "messages: delete"         on public.room_messages;
create policy "messages: members read" on public.room_messages for select to authenticated
  using (public.is_member(room_id) and created_at > now() - interval '24 hours');
create policy "messages: members write" on public.room_messages for insert to authenticated
  with check (user_id = auth.uid() and public.is_member(room_id) and not public.is_site_banned());
-- 消せるのは：自分のメッセージ、ルームを作った人、管理者
create policy "messages: delete" on public.room_messages for delete to authenticated
  using (user_id = auth.uid()
         or exists (select 1 from public.rooms r where r.id = room_id and r.created_by = auth.uid())
         or public.is_admin());

-- 書き込み時：名前・アイコンはDiscordから取り直す、時刻はサーバー、連投は3秒に1回、24時間より古いものは掃除
create or replace function public.room_messages_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  meta jsonb;
  av   text;
begin
  if exists (select 1 from public.room_messages m where m.room_id = new.room_id and m.user_id = new.user_id and m.created_at > now() - interval '3 seconds') then
    raise exception 'too fast';
  end if;
  select u.raw_user_meta_data into meta from auth.users u where u.id = new.user_id;
  new.display_name := left(coalesce(nullif(meta -> 'custom_claims' ->> 'global_name', ''), nullif(meta ->> 'full_name', ''), nullif(meta ->> 'name', ''), 'Player'), 40);
  av := meta ->> 'avatar_url';
  new.avatar_url := case when av ~ '^https://cdn\.discordapp\.com/[A-Za-z0-9_./-]+$' then av else null end;
  new.body := left(trim(new.body), 200);
  new.created_at := now();
  delete from public.room_messages m where m.room_id = new.room_id and m.created_at < now() - interval '24 hours';
  return new;
end;
$$;
drop trigger if exists room_messages_guard on public.room_messages;
create trigger room_messages_guard before insert on public.room_messages
  for each row execute function public.room_messages_guard();

-- =========================================================
-- 3. リアルタイム配信と権限
-- =========================================================
do $$
begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'join_requests') then
    alter publication supabase_realtime add table public.join_requests;
  end if;
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'room_messages') then
    alter publication supabase_realtime add table public.room_messages;
  end if;
end $$;

revoke execute on function public.post_discord_mention(text, text, text[]) from public, anon, authenticated;
revoke execute on function public.discord_id_of(uuid)                     from public, anon, authenticated;
revoke execute on function public.reset_join_requests()                   from public, anon, authenticated;
revoke execute on function public.cleanup_member_requests()               from public, anon, authenticated;
revoke execute on function public.room_messages_guard()                   from public, anon, authenticated;
revoke execute on function public.request_join(uuid, uuid)                from public, anon;
revoke execute on function public.cancel_join(uuid, uuid)                 from public, anon;
grant  execute on function public.request_join(uuid, uuid)                to authenticated;
grant  execute on function public.cancel_join(uuid, uuid)                 to authenticated;
-- =========================================================
-- fix-012：ルームチャットの荒らし対策
--   1. ルームごとにチャットをオン・オフ（作った人と管理者）
--   2. URL（リンク）を送れないようにする
--   3. ルームに入って10分は書き込めない（作った人と管理者は除く）
--   4. NGワード（管理画面で追加・削除）
--   5. 管理画面で全ルームのチャットを見て消せる
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

-- 1. チャットのオン・オフ
alter table public.rooms add column if not exists chat_enabled boolean not null default true;

create or replace function public.set_room_chat(target uuid, enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.rooms set chat_enabled = coalesce(enabled, true)
   where id = target and (created_by = auth.uid() or public.is_admin());
  if not found then raise exception 'only the room creator can change this'; end if;
end;
$$;

-- 4. NGワード（中身は誰にも見えない。管理者だけがRPCで触れる）
create table if not exists public.chat_ng_words (
  word       text primary key check (char_length(word) between 1 and 40),
  created_at timestamptz not null default now()
);
alter table public.chat_ng_words enable row level security;
revoke all on public.chat_ng_words from anon, authenticated;

insert into public.chat_ng_words (word) values
  ('死ね'),('氏ね'),('殺す'),('ころす'),('消えろ'),('きえろ'),('ガイジ'),('キチガイ'),('池沼'),('ちんぽ'),('まんこ')
on conflict do nothing;

-- 比べやすい形にそろえる：全角半角・大文字小文字・カタカナ／ひらがな・空白や記号の挟み込み
create or replace function public.chat_norm(t text)
returns text language sql immutable set search_path = public as $$
  select regexp_replace(
           translate(lower(normalize(coalesce(t, ''), NFKC)),
             'ァアィイゥウェエォオカガキギクグケゲコゴサザシジスズセゼソゾタダチヂッツヅテデトドナニヌネノハバパヒビピフブプヘベペホボポマミムメモャヤュユョヨラリルレロヮワヰヱヲンヴヵヶ',
             'ぁあぃいぅうぇえぉおかがきぎくぐけげこごさざしじすずせぜそぞただちぢっつづてでとどなにぬねのはばぱひびぴふぶぷへべぺほぼぽまみむめもゃやゅゆょよらりるれろゎわゐゑをんゔゕゖ'),
           '[[:space:][:punct:]・。、ー〜～＿]', '', 'g')
$$;

-- 2. URLっぽいもの
create or replace function public.chat_has_link(t text)
returns boolean language sql immutable set search_path = public as $$
  select lower(normalize(coalesce(t, ''), NFKC)) ~ '(https?:|www\.|discord\.gg|[a-z0-9-]+\.(com|net|org|jp|gg|io|xyz|me|ly|co|app|site|info|ru|cn|link|to|tv|be|dev|page|online|shop|top|click)(\y|/))'
$$;

-- チャットに書き込むときのチェック（fix-011 のものを置き換え）
create or replace function public.room_messages_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  meta    jsonb;
  av      text;
  r       public.rooms%rowtype;
  joined  timestamptz;
  normed  text;
begin
  select * into r from public.rooms where id = new.room_id;
  if not found then raise exception 'room not found'; end if;
  if r.chat_enabled is false then raise exception 'chat off'; end if;

  if r.created_by is distinct from new.user_id and not public.is_admin() then
    select m.joined_at into joined from public.room_members m where m.room_id = new.room_id and m.user_id = new.user_id;
    if joined is not null and joined > now() - interval '10 minutes' then
      raise exception 'too new %', ceil(extract(epoch from (joined + interval '10 minutes' - now())) / 60)::int;
    end if;
  end if;

  if exists (select 1 from public.room_messages m where m.room_id = new.room_id and m.user_id = new.user_id and m.created_at > now() - interval '3 seconds') then
    raise exception 'too fast';
  end if;

  new.body := left(trim(new.body), 200);
  if public.chat_has_link(new.body) then raise exception 'no links'; end if;
  normed := public.chat_norm(new.body);
  if exists (select 1 from public.chat_ng_words w where public.chat_norm(w.word) <> '' and position(public.chat_norm(w.word) in normed) > 0) then
    raise exception 'ng word';
  end if;

  select u.raw_user_meta_data into meta from auth.users u where u.id = new.user_id;
  new.display_name := left(coalesce(nullif(meta -> 'custom_claims' ->> 'global_name', ''), nullif(meta ->> 'full_name', ''), nullif(meta ->> 'name', ''), 'Player'), 40);
  av := meta ->> 'avatar_url';
  new.avatar_url := case when av ~ '^https://cdn\.discordapp\.com/[A-Za-z0-9_./-]+$' then av else null end;
  new.created_at := now();
  delete from public.room_messages m where m.room_id = new.room_id and m.created_at < now() - interval '24 hours';
  return new;
end;
$$;
drop trigger if exists room_messages_guard on public.room_messages;
create trigger room_messages_guard before insert on public.room_messages
  for each row execute function public.room_messages_guard();

-- 3. 自分がいつ入ったか（書き込めるまでの残り時間の表示用）
create or replace function public.my_joined_at(target uuid)
returns timestamptz language sql stable security definer set search_path = public as $$
  select joined_at from public.room_members where room_id = target and user_id = auth.uid()
$$;

-- 5. 管理者用
create or replace function public.admin_messages(lim int default 300)
returns table (id bigint, room_id uuid, room_name text, user_id uuid, display_name text, avatar_url text, body text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query
    select m.id, m.room_id, r.name, m.user_id, m.display_name, m.avatar_url, m.body, m.created_at
      from public.room_messages m join public.rooms r on r.id = m.room_id
     where m.created_at > now() - interval '24 hours'
     order by m.created_at desc
     limit least(greatest(coalesce(lim, 300), 1), 1000);
end;
$$;

create or replace function public.admin_delete_message(mid bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.room_messages where id = mid;
end;
$$;

create or replace function public.admin_ng_words()
returns setof text language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query select word from public.chat_ng_words order by created_at, word;
end;
$$;

create or replace function public.admin_add_ng_word(w text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if char_length(trim(coalesce(w, ''))) not between 1 and 40 then raise exception 'bad word'; end if;
  insert into public.chat_ng_words (word) values (trim(w)) on conflict do nothing;
end;
$$;

create or replace function public.admin_remove_ng_word(w text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.chat_ng_words where word = w;
end;
$$;

-- 権限
revoke execute on function public.set_room_chat(uuid, boolean)  from public, anon;
revoke execute on function public.my_joined_at(uuid)            from public, anon;
revoke execute on function public.admin_messages(int)           from public, anon;
revoke execute on function public.admin_delete_message(bigint)  from public, anon;
revoke execute on function public.admin_ng_words()              from public, anon;
revoke execute on function public.admin_add_ng_word(text)       from public, anon;
revoke execute on function public.admin_remove_ng_word(text)    from public, anon;
revoke execute on function public.room_messages_guard()         from public, anon, authenticated;
grant  execute on function public.set_room_chat(uuid, boolean)  to authenticated;
grant  execute on function public.my_joined_at(uuid)            to authenticated;
grant  execute on function public.admin_messages(int)           to authenticated;
grant  execute on function public.admin_delete_message(bigint)  to authenticated;
grant  execute on function public.admin_ng_words()              to authenticated;
grant  execute on function public.admin_add_ng_word(text)       to authenticated;
grant  execute on function public.admin_remove_ng_word(text)    to authenticated;

notify pgrst, 'reload schema';
-- =========================================================
-- fix-013：「乗りたい！」を募集してる人が選べるようにする
--   ・押された人ごとに「OK」「ごめん」を選べる
--   ・OKされた人には Discord でもメンションして知らせる
--   ・OKした人数が募集人数に届いたら自動で締め切る（プレイ中にする）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

alter table public.join_requests add column if not exists status text not null default 'pending';
alter table public.join_requests add column if not exists decided_at timestamptz;
alter table public.join_requests drop constraint if exists join_requests_status_check;
alter table public.join_requests add constraint join_requests_status_check check (status in ('pending', 'ok', 'no', 'closed'));

-- Discordの表示名（ステータスをまだ出していない人でも名前が出るように）
create or replace function public.user_label(uid uuid)
returns text language sql stable security definer set search_path = public as $$
  select left(coalesce(nullif(u.raw_user_meta_data -> 'custom_claims' ->> 'global_name', ''),
                       nullif(u.raw_user_meta_data ->> 'full_name', ''),
                       nullif(u.raw_user_meta_data ->> 'name', ''), 'だれか'), 40)
    from auth.users u where u.id = uid
$$;
revoke execute on function public.user_label(uuid) from public, anon, authenticated;

-- 「乗りたい」の Discord 通知でも同じ名前を使う（fix-011 のものを置き換え）
create or replace function public.request_join(target uuid, host uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  hook   text;
  site   text;
  hname  text;
  rname  text;
  did    text;
  msg    text;
  n      int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  if not public.is_member(target) then raise exception 'not a member'; end if;
  if host = auth.uid() then raise exception 'cannot join yourself'; end if;
  if not exists (select 1 from public.statuses s where s.room_id = target and s.user_id = host and s.state = 'lfg' and s.until > now()) then
    raise exception 'not recruiting';
  end if;

  insert into public.join_requests (room_id, host_id, requester_id) values (target, host, auth.uid())
    on conflict do nothing;
  get diagnostics n = row_count;
  if n = 0 then return false; end if;

  select w.url, w.site_url into hook, site from public.room_webhooks w where w.room_id = target;
  if hook is not null then
    hname := public.user_label(host);
    rname := public.user_label(auth.uid());
    did := public.discord_id_of(host);
    msg := '🙋 **' || coalesce(nullif(rname, ''), 'だれか') || '** が **' || coalesce(nullif(hname, ''), 'だれか') || '** の募集に乗りたい！';
    if did is not null then msg := msg || ' <@' || did || '>'; end if;
    if site is not null then msg := msg || chr(10) || site; end if;
    begin
      perform public.post_discord_mention(hook, msg, case when did is null then '{}'::text[] else array[did] end);
    exception when others then null;   -- 通知に失敗しても「乗りたい」は記録する
    end;
  end if;
  return true;
end;
$$;

-- 取り消せるのは、まだ返事をもらっていないときだけ
create or replace function public.cancel_join(target uuid, host uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  delete from public.join_requests
   where room_id = target and host_id = host and requester_id = auth.uid() and status = 'pending';
end;
$$;

-- 募集してる人が返事をする。戻り値：{"left": 残りの募集人数, "closed": 締め切ったか}
create or replace function public.decide_join(target uuid, requester uuid, accept boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  st     public.statuses%rowtype;
  hook   text;
  site   text;
  did    text;
  msg    text;
  rname  text;
  n      int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;

  select * into st from public.statuses s where s.room_id = target and s.user_id = auth.uid() for update;
  if not found or st.state <> 'lfg' or st.until <= now() then raise exception 'not recruiting'; end if;

  update public.join_requests
     set status = case when accept then 'ok' else 'no' end, decided_at = now()
   where room_id = target and host_id = auth.uid() and requester_id = requester and status = 'pending';
  get diagnostics n = row_count;
  if n = 0 then raise exception 'no such request'; end if;

  if not accept then
    return jsonb_build_object('left', st.need, 'closed', false);
  end if;

  -- OKを Discord で知らせる（OKされた人だけをメンション）
  select w.url, w.site_url into hook, site from public.room_webhooks w where w.room_id = target;
  if hook is not null then
    rname := public.user_label(requester);
    did := public.discord_id_of(requester);
    msg := '✅ **' || coalesce(nullif(st.display_name, ''), 'だれか') || '** が **' || coalesce(nullif(rname, ''), 'だれか') || '** をOK！';
    if did is not null then msg := msg || ' <@' || did || '>'; end if;
    begin
      perform public.post_discord_mention(hook, msg, case when did is null then '{}'::text[] else array[did] end);
    exception when others then null;
    end;
  end if;

  if st.need > 1 then
    -- 枠がまだ残っている：あと何人を1つ減らす（表示時間はそのまま）
    update public.statuses set need = st.need - 1 where room_id = target and user_id = auth.uid();
    return jsonb_build_object('left', st.need - 1, 'closed', false);
  end if;

  -- 枠が埋まった：締め切ってプレイ中にする。返事していない人には「締め切り」
  update public.join_requests set status = 'closed', decided_at = now()
   where room_id = target and host_id = auth.uid() and status = 'pending';
  update public.statuses set state = 'playing' where room_id = target and user_id = auth.uid();
  return jsonb_build_object('left', 0, 'closed', true);
end;
$$;

-- 自分で募集をやめた（プレイ中・オフラインなど）ときも、返事待ちの人には「締め切り」
create or replace function public.close_join_requests()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.state = 'lfg' and new.state <> 'lfg' then
    update public.join_requests set status = 'closed', decided_at = now()
     where room_id = new.room_id and host_id = new.user_id and status = 'pending';
  end if;
  return null;
end;
$$;
drop trigger if exists statuses_close_join on public.statuses;
create trigger statuses_close_join after update on public.statuses
  for each row execute function public.close_join_requests();

revoke execute on function public.decide_join(uuid, uuid, boolean) from public, anon;
grant  execute on function public.decide_join(uuid, uuid, boolean) to authenticated;
revoke execute on function public.close_join_requests()            from public, anon, authenticated;

notify pgrst, 'reload schema';

-- =========================================================
-- fix-014：Discord に飛ばすのは「募集中」と「今ヒマ」だけにする
--   「乗りたい」と「OK」は Discord には送らない（サイトの画面とPC通知には出る）
-- fix-013 のあとに実行してください。何回実行しても大丈夫です。
-- =========================================================

create or replace function public.request_join(target uuid, host uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  n      int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  if not public.is_member(target) then raise exception 'not a member'; end if;
  if host = auth.uid() then raise exception 'cannot join yourself'; end if;
  if not exists (select 1 from public.statuses s where s.room_id = target and s.user_id = host and s.state = 'lfg' and s.until > now()) then
    raise exception 'not recruiting';
  end if;

  insert into public.join_requests (room_id, host_id, requester_id) values (target, host, auth.uid())
    on conflict do nothing;
  get diagnostics n = row_count;
  if n = 0 then return false; end if;

  return true;
end;
$$;

create or replace function public.decide_join(target uuid, requester uuid, accept boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  st     public.statuses%rowtype;
  n      int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;

  select * into st from public.statuses s where s.room_id = target and s.user_id = auth.uid() for update;
  if not found or st.state <> 'lfg' or st.until <= now() then raise exception 'not recruiting'; end if;

  update public.join_requests
     set status = case when accept then 'ok' else 'no' end, decided_at = now()
   where room_id = target and host_id = auth.uid() and requester_id = requester and status = 'pending';
  get diagnostics n = row_count;
  if n = 0 then raise exception 'no such request'; end if;

  if not accept then
    return jsonb_build_object('left', st.need, 'closed', false);
  end if;

  if st.need > 1 then
    -- 枠がまだ残っている：あと何人を1つ減らす（表示時間はそのまま）
    update public.statuses set need = st.need - 1 where room_id = target and user_id = auth.uid();
    return jsonb_build_object('left', st.need - 1, 'closed', false);
  end if;

  -- 枠が埋まった：締め切ってプレイ中にする。返事していない人には「締め切り」
  update public.join_requests set status = 'closed', decided_at = now()
   where room_id = target and host_id = auth.uid() and status = 'pending';
  update public.statuses set state = 'playing' where room_id = target and user_id = auth.uid();
  return jsonb_build_object('left', 0, 'closed', true);
end;
$$;

notify pgrst, 'reload schema';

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

-- =========================================================
-- fix-016：パーティから1人抜けたら、ボタン1つで募集を再開
--   ・募集してた人が、OKした人の横の「抜けた」を押す
--   ・その人を外して「募集中・あと1人」に戻る（もう募集中なら、あと何人を1つ増やす）
--   ・残っているメンバー（OK済みの人）はそのまま残す
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

-- 新しく募集を始めたら「乗りたい」をリセットする（ただし募集再開のときは残す）
create or replace function public.reset_join_requests()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('lobby.keep_reqs', true), '') = '1' then return null; end if;
  if new.state = 'lfg' and new.until > now()
     and (tg_op = 'INSERT' or old.state <> 'lfg' or old.until <= now()) then
    delete from public.join_requests where room_id = new.room_id and host_id = new.user_id;
  end if;
  return null;
end;
$$;

-- 戻り値：再開後の「あと何人」
create or replace function public.member_left(target uuid, requester uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  st  public.statuses%rowtype;
  n   int;
  nxt int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  select * into st from public.statuses s where s.room_id = target and s.user_id = auth.uid() for update;
  if not found then raise exception 'no status'; end if;

  delete from public.join_requests
   where room_id = target and host_id = auth.uid() and requester_id = requester and status = 'ok';
  get diagnostics n = row_count;
  if n = 0 then raise exception 'no such member'; end if;

  -- 締め切りで返事をもらえなかった人は、また「乗りたい」を押せるようにする
  delete from public.join_requests where room_id = target and host_id = auth.uid() and status = 'closed';

  perform set_config('lobby.keep_reqs', '1', true);
  if st.state = 'lfg' and st.until > now() then
    nxt := least(st.need + 1, 4);
    update public.statuses set need = nxt where room_id = target and user_id = auth.uid();
  else
    nxt := 1;
    update public.statuses set state = 'lfg', need = 1 where room_id = target and user_id = auth.uid();
  end if;
  perform set_config('lobby.keep_reqs', '', true);
  return nxt;
end;
$$;
revoke execute on function public.member_left(uuid, uuid) from public, anon;
grant  execute on function public.member_left(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';

-- =========================================================
-- fix-017：通報・問い合わせと、自分でアカウントを削除する機能
--   ・メンバーは、人やメッセージを通報したり、管理者に連絡したりできる（1時間に10件まで）
--   ・通報は管理者だけが見られる。メッセージは24時間で消えるので、通報時に内容を控えておく
--   ・自分でアカウントを削除できる（BAN中の人と管理者はできない）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

create table if not exists public.reports (
  id            bigint generated always as identity primary key,
  reporter_id   uuid references auth.users(id) on delete set null,
  reporter_name text not null default '',
  kind          text not null check (kind in ('user', 'message', 'bug', 'other')),
  target_user   uuid references auth.users(id) on delete set null,
  target_name   text not null default '',
  room_id       uuid references public.rooms(id) on delete set null,
  room_name     text not null default '',
  message_body  text not null default '',
  body          text not null default '' check (char_length(body) <= 500),
  resolved      boolean not null default false,
  created_at    timestamptz not null default now()
);
create index if not exists reports_open on public.reports (resolved, created_at desc);
alter table public.reports enable row level security;
revoke all on public.reports from anon, authenticated;   -- 直接は誰も読めない・書けない（RPC経由だけ）

create or replace function public.submit_report(kind text, target_user uuid default null, room uuid default null, message_id bigint default null, body text default '')
returns void language plpgsql security definer set search_path = public as $$
declare
  m   public.room_messages%rowtype;
  tu  uuid := target_user;
  rm  uuid := room;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if kind not in ('user', 'message', 'bug', 'other') then raise exception 'bad kind'; end if;
  if (select count(*) from public.reports r where r.reporter_id = auth.uid() and r.created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too many reports';
  end if;

  if message_id is not null then
    select * into m from public.room_messages x where x.id = message_id;
    if not found or not public.is_member(m.room_id) then raise exception 'message not found'; end if;
    tu := m.user_id; rm := m.room_id;
  end if;
  if rm is not null and not public.is_member(rm) then raise exception 'not a member'; end if;
  if kind in ('user', 'message') and tu is null then raise exception 'no target'; end if;

  insert into public.reports (reporter_id, reporter_name, kind, target_user, target_name, room_id, room_name, message_body, body)
  values (auth.uid(), public.user_label(auth.uid()), kind, tu, coalesce(public.user_label(tu), ''),
          rm, coalesce((select name from public.rooms where id = rm), ''), coalesce(m.body, ''),
          left(trim(coalesce(body, '')), 500));
end;
$$;

create or replace function public.admin_reports()
returns setof public.reports language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query select * from public.reports order by resolved, created_at desc limit 500;
end;
$$;

create or replace function public.admin_resolve_report(rid bigint, done boolean default true)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.reports set resolved = coalesce(done, true) where id = rid;
end;
$$;

-- 自分のアカウントを削除（ステータス・参加・作ったルーム・メッセージなども全部消える）
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_admin() then raise exception 'admin cannot delete'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  delete from auth.users where id = auth.uid();
end;
$$;

revoke execute on function public.submit_report(text, uuid, uuid, bigint, text) from public, anon;
revoke execute on function public.admin_reports()                              from public, anon;
revoke execute on function public.admin_resolve_report(bigint, boolean)        from public, anon;
revoke execute on function public.delete_my_account()                          from public, anon;
grant  execute on function public.submit_report(text, uuid, uuid, bigint, text) to authenticated;
grant  execute on function public.admin_reports()                              to authenticated;
grant  execute on function public.admin_resolve_report(bigint, boolean)        to authenticated;
grant  execute on function public.delete_my_account()                          to authenticated;

notify pgrst, 'reload schema';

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

-- =========================================================
-- fix-021：「乗りたい」を押されたら、募集してる人に Discord の個人DMを送る
--   ・DMを送るのは Supabase の Edge Function「discord-dm」（ボットのトークンはそこだけに置く）
--   ・同じ人から同じ募集者へのDMは30分に1回まで（取り消し→押し直しの連打対策）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

create table if not exists public.join_dm_log (
  host_id      uuid not null references auth.users(id) on delete cascade,
  requester_id uuid not null references auth.users(id) on delete cascade,
  sent_at      timestamptz not null default now(),
  primary key (host_id, requester_id)
);
alter table public.join_dm_log enable row level security;
revoke all on public.join_dm_log from anon, authenticated;

-- Edge Function だけが呼べる。送ってよければ、送り先のDiscord IDなどを返す
create or replace function public.claim_join_dm(target uuid, host uuid, requester uuid)
returns table (host_discord text, requester_name text, room_name text)
language plpgsql security definer set search_path = public as $$
begin
  if not exists (
    select 1 from public.join_requests r
     where r.room_id = target and r.host_id = host and r.requester_id = requester
       and r.status = 'pending' and r.created_at > now() - interval '5 minutes'
  ) then return; end if;

  if exists (select 1 from public.join_dm_log l where l.host_id = host and l.requester_id = requester and l.sent_at > now() - interval '30 minutes') then
    return;
  end if;
  insert into public.join_dm_log (host_id, requester_id, sent_at) values (host, requester, now())
    on conflict (host_id, requester_id) do update set sent_at = excluded.sent_at;

  return query select public.discord_id_of(host), public.user_label(requester), (select r.name from public.rooms r where r.id = target);
end;
$$;
revoke execute on function public.claim_join_dm(uuid, uuid, uuid) from public, anon, authenticated;
grant  execute on function public.claim_join_dm(uuid, uuid, uuid) to service_role;

notify pgrst, 'reload schema';

-- =========================================================
-- fix-022：OKされた人を自動でパーティに入れる
--   ・OKされた人のステータスが自動で「プレイ中」になる（ゲーム・モード・時間は募集者に合わせる）
--   ・カードに「〇〇のパーティ」と出す。募集者のカードにはメンバーのアイコンが並ぶ
--   ・自分でステータスを変えたら、パーティの表示は外れる
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

alter table public.statuses add column if not exists party_host uuid references auth.users(id) on delete set null;

-- party_host は、OK・抜けたの処理の中でしか書き換えられない（なりすまし防止）
create or replace function public.statuses_party_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if coalesce(current_setting('lobby.party', true), '') = '1' then return new; end if;
  if tg_op = 'INSERT' then
    new.party_host := null;
  elsif new.state is distinct from old.state then
    new.party_host := null;            -- 自分で状態を変えたらパーティから外れる
  else
    new.party_host := old.party_host;  -- それ以外は今の値のまま
  end if;
  return new;
end;
$$;
drop trigger if exists statuses_party_guard on public.statuses;
create trigger statuses_party_guard before insert or update on public.statuses
  for each row execute function public.statuses_party_guard();
revoke execute on function public.statuses_party_guard() from public, anon, authenticated;

create or replace function public.decide_join(target uuid, requester uuid, accept boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  st     public.statuses%rowtype;
  n      int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;

  select * into st from public.statuses s where s.room_id = target and s.user_id = auth.uid() for update;
  if not found or st.state <> 'lfg' or st.until <= now() then raise exception 'not recruiting'; end if;

  update public.join_requests
     set status = case when accept then 'ok' else 'no' end, decided_at = now()
   where room_id = target and host_id = auth.uid() and requester_id = requester and status = 'pending';
  get diagnostics n = row_count;
  if n = 0 then raise exception 'no such request'; end if;

  if not accept then
    return jsonb_build_object('left', st.need, 'closed', false);
  end if;

  -- OKされた人は、募集者のパーティに入ってプレイ中にする（ゲーム・モード・表示時間は募集者に合わせる）
  perform set_config('lobby.party', '1', true);
  insert into public.statuses (room_id, user_id, state, game, mode, hours, party_host)
  values (target, requester, 'playing', st.game, st.mode, st.hours, auth.uid())
  on conflict (room_id, user_id) do update
    set state = 'playing', game = excluded.game, mode = excluded.mode, hours = excluded.hours,
        party_host = excluded.party_host, updated_at = now();
  perform set_config('lobby.party', '', true);
  -- パーティが決まったので、その人がほかの募集に出していた「乗りたい」は取り下げる
  delete from public.join_requests
   where room_id = target and requester_id = requester and host_id <> auth.uid() and status = 'pending';

  if st.need > 1 then
    -- 枠がまだ残っている：あと何人を1つ減らす（表示時間はそのまま）
    update public.statuses set need = st.need - 1 where room_id = target and user_id = auth.uid();
    return jsonb_build_object('left', st.need - 1, 'closed', false);
  end if;

  -- 枠が埋まった：締め切ってプレイ中にする。返事していない人には「締め切り」
  update public.join_requests set status = 'closed', decided_at = now()
   where room_id = target and host_id = auth.uid() and status = 'pending';
  update public.statuses set state = 'playing' where room_id = target and user_id = auth.uid();
  return jsonb_build_object('left', 0, 'closed', true);
end;
$$;

create or replace function public.member_left(target uuid, requester uuid)
returns int language plpgsql security definer set search_path = public as $$
declare
  st  public.statuses%rowtype;
  n   int;
  nxt int;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  select * into st from public.statuses s where s.room_id = target and s.user_id = auth.uid() for update;
  if not found then raise exception 'no status'; end if;

  delete from public.join_requests
   where room_id = target and host_id = auth.uid() and requester_id = requester and status = 'ok';
  get diagnostics n = row_count;
  if n = 0 then raise exception 'no such member'; end if;

  -- 抜けた人のカードから「〇〇のパーティ」の表示を外す
  perform set_config('lobby.party', '1', true);
  update public.statuses set party_host = null where room_id = target and user_id = requester and party_host = auth.uid();
  perform set_config('lobby.party', '', true);

  -- 締め切りで返事をもらえなかった人は、また「乗りたい」を押せるようにする
  delete from public.join_requests where room_id = target and host_id = auth.uid() and status = 'closed';

  perform set_config('lobby.keep_reqs', '1', true);
  if st.state = 'lfg' and st.until > now() then
    nxt := least(st.need + 1, 4);
    update public.statuses set need = nxt where room_id = target and user_id = auth.uid();
  else
    nxt := 1;
    update public.statuses set state = 'lfg', need = 1 where room_id = target and user_id = auth.uid();
  end if;
  perform set_config('lobby.keep_reqs', '', true);
  return nxt;
end;
$$;

notify pgrst, 'reload schema';

-- =========================================================
-- fix-023：「乗りたい」のDMを、同じ人から同じ募集者へ10分に1回までにする（前は30分）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

create or replace function public.claim_join_dm(target uuid, host uuid, requester uuid)
returns table (host_discord text, requester_name text, room_name text)
language plpgsql security definer set search_path = public as $$
begin
  if not exists (
    select 1 from public.join_requests r
     where r.room_id = target and r.host_id = host and r.requester_id = requester
       and r.status = 'pending' and r.created_at > now() - interval '5 minutes'
  ) then return; end if;

  if exists (select 1 from public.join_dm_log l where l.host_id = host and l.requester_id = requester and l.sent_at > now() - interval '10 minutes') then
    return;
  end if;
  insert into public.join_dm_log (host_id, requester_id, sent_at) values (host, requester, now())
    on conflict (host_id, requester_id) do update set sent_at = excluded.sent_at;

  return query select public.discord_id_of(host), public.user_label(requester), (select r.name from public.rooms r where r.id = target);
end;
$$;
revoke execute on function public.claim_join_dm(uuid, uuid, uuid) from public, anon, authenticated;
grant  execute on function public.claim_join_dm(uuid, uuid, uuid) to service_role;

notify pgrst, 'reload schema';
