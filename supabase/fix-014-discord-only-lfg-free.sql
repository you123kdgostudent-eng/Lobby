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
