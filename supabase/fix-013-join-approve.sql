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
