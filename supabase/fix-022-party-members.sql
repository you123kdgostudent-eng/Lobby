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
