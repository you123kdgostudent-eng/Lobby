-- Discordへの募集通知。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。
-- fix-002, fix-003 を先に実行しておく必要があります。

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

-- 連投防止用（同じ人の通知は10分に1回まで）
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

-- 5. 「募集中」に切り替わった瞬間に通知する
create or replace function public.notify_lfg()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  hook   text;
  site   text;
  parts  text[] := '{}';
  msg    text;
begin
  if new.state <> 'lfg' or new.until <= now() then return null; end if;
  -- すでに募集中だった（内容を直しただけ）なら送らない
  if tg_op = 'UPDATE' and old.state = 'lfg' and old.until > now() then return null; end if;

  select w.url, w.site_url into hook, site from public.room_webhooks w where w.room_id = new.room_id;
  if hook is null then return null; end if;

  -- 同じ人は10分に1回まで
  if exists (select 1 from public.notify_log l where l.room_id = new.room_id and l.user_id = new.user_id and l.last_at > now() - interval '10 minutes') then
    return null;
  end if;
  insert into public.notify_log (room_id, user_id, last_at) values (new.room_id, new.user_id, now())
    on conflict (room_id, user_id) do update set last_at = now();

  parts := array_append(parts, new.mode);
  parts := array_append(parts, 'あと' || new.need || '人');
  if coalesce(new.rank, '') <> '' then parts := array_append(parts, new.rank); end if;
  msg := '🔴 **' || coalesce(nullif(new.display_name, ''), 'だれか') || '** が募集中｜' || array_to_string(parts, '・');
  if coalesce(new.comment, '') <> '' then msg := msg || chr(10) || '「' || new.comment || '」'; end if;
  if coalesce(new.riot, '') <> '' then msg := msg || chr(10) || 'Riot ID：`' || replace(new.riot, '`', '') || '`'; end if;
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
