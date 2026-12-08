-- ゲームのカテゴリー（VALORANT / Apex / OW など）を追加。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。

-- 1. ステータスに「ゲーム」を追加（今までの行は VALORANT 扱い）
alter table public.statuses add column if not exists game text not null default 'VALORANT';
alter table public.statuses drop constraint if exists statuses_game_check;
alter table public.statuses add constraint statuses_game_check check (char_length(game) between 1 and 30);

-- 2. モードはゲームごとに違うので、決め打ちのリストをやめて長さだけチェックする
alter table public.statuses drop constraint if exists statuses_mode_check;
alter table public.statuses add constraint statuses_mode_check check (char_length(mode) between 1 and 20);

-- 3. 通知の文面にゲーム名を入れる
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
