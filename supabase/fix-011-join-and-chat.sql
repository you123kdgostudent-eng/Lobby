-- 「乗りたい！」ボタンとルームチャット。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。
-- fix-010 まで実行済みであることが前提です。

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
