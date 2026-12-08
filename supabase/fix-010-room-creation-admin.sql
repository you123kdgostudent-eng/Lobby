-- ルームを作れるのを管理者だけにする（管理画面で「誰でも」に切り替え可能）。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。
-- fix-009 まで実行済みであることが前提です。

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
