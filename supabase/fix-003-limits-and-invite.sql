-- ルームを作れる数の上限（1人5個）と、招待コードの作り直し。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。
-- fix-002-room-delete.sql を先に実行しておく必要があります。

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
