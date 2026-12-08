-- ルームの削除と「全員抜けたら自動で消す」機能。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。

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
