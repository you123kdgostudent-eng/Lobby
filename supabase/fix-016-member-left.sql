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
