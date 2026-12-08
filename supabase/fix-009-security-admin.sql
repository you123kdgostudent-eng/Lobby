-- セキュリティ強化と管理者機能。SQL Editorで一度だけ実行してください（何回実行しても大丈夫です）。
-- fix-008 まで実行済みであることが前提です。

-- =========================================================
-- 1. なりすまし・出しっぱなし対策
--    名前とアイコンは Discord のログイン情報から必ず取り直す（自分で書き換えても無視される）
--    表示時間もサーバー側で計算する（100年出しっぱなし、などはできない）
-- =========================================================
create or replace function public.statuses_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  meta jsonb;
  av   text;
begin
  select u.raw_user_meta_data into meta from auth.users u where u.id = new.user_id;
  new.display_name := left(coalesce(
    nullif(meta -> 'custom_claims' ->> 'global_name', ''),
    nullif(meta ->> 'full_name', ''),
    nullif(meta ->> 'name', ''),
    nullif(meta ->> 'user_name', ''),
    'Player'), 40);
  av := meta ->> 'avatar_url';
  new.avatar_url := case when av ~ '^https://cdn\.discordapp\.com/[A-Za-z0-9_./-]+$' then av else null end;

  if tg_op = 'UPDATE'
     and new.state = old.state and new.hours = old.hours and new.updated_at = old.updated_at then
    -- 名前やアイコンだけの更新：時間は変えない
    new.updated_at := old.updated_at;
    new.until := old.until;
  else
    new.updated_at := now();
    new.until := case when new.state = 'off' then now() else now() + make_interval(mins => (new.hours * 60)::int) end;
  end if;
  return new;
end;
$$;

drop trigger if exists statuses_guard on public.statuses;
create trigger statuses_guard
  before insert or update on public.statuses
  for each row execute function public.statuses_guard();

-- アイコンは Discord の画像サーバーのものだけ（任意のURLで閲覧者のIPを抜く、を防ぐ）
update public.statuses set avatar_url = null where avatar_url is not null and avatar_url !~ '^https://cdn\.discordapp\.com/';
alter table public.statuses drop constraint if exists statuses_avatar_url_check;
alter table public.statuses add constraint statuses_avatar_url_check check (avatar_url is null or avatar_url ~ '^https://cdn\.discordapp\.com/');

-- =========================================================
-- 2. 管理者とサイト全体のBAN
-- =========================================================
create table if not exists public.admins (
  user_id   uuid primary key references auth.users(id) on delete cascade,
  added_at  timestamptz not null default now()
);
alter table public.admins enable row level security;
revoke all on public.admins from anon, authenticated;

create table if not exists public.site_bans (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  reason     text not null default '' check (char_length(reason) <= 200),
  banned_by  uuid references auth.users(id) on delete set null,
  banned_at  timestamptz not null default now()
);
alter table public.site_bans enable row level security;
revoke all on public.site_bans from anon, authenticated;

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins a where a.user_id = auth.uid());
$$;

create or replace function public.is_site_banned()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.site_bans b where b.user_id = auth.uid());
$$;

-- BANされた人はステータスを出せない
drop policy if exists "statuses: insert own" on public.statuses;
drop policy if exists "statuses: update own" on public.statuses;
create policy "statuses: insert own" on public.statuses for insert to authenticated
  with check (user_id = auth.uid() and public.is_member(room_id) and not public.is_site_banned());
create policy "statuses: update own" on public.statuses for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and public.is_member(room_id) and not public.is_site_banned());

-- BANされた人はルームを作れない・入れない（fix-003 の上限、fix-008 のルームBANもそのまま）
create or replace function public.create_room(room_name text, auto_del boolean default true)
returns table (id uuid, code text) language plpgsql security definer set search_path = public as $$
#variable_conflict use_column
declare
  new_code text;
  new_id   uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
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

create or replace function public.join_room(invite_code text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  rid uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  select r.id into rid from public.rooms r where r.code = upper(trim(invite_code));
  if rid is null then raise exception 'invalid invite code'; end if;
  if exists (select 1 from public.room_bans b where b.room_id = rid and b.user_id = auth.uid()) then
    raise exception 'you cannot join this room';
  end if;
  insert into public.room_members (room_id, user_id) values (rid, auth.uid()) on conflict do nothing;
  return rid;
end;
$$;

-- =========================================================
-- 3. 管理者だけが使える関数（管理画面用）
--    すべて最初に is_admin() を確認する。管理者でなければエラー
-- =========================================================
create or replace function public.admin_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  res jsonb;
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  select jsonb_build_object(
    'users',        (select count(*) from auth.users),
    'users_7d',     (select count(*) from auth.users u where u.created_at > now() - interval '7 days'),
    'active_7d',    (select count(*) from auth.users u where u.last_sign_in_at > now() - interval '7 days'),
    'rooms',        (select count(*) from public.rooms),
    'rooms_7d',     (select count(*) from public.rooms r where r.created_at > now() - interval '7 days'),
    'online',       (select count(distinct s.user_id) from public.statuses s where s.state <> 'off' and s.until > now()),
    'lfg',          (select count(*) from public.statuses s where s.state = 'lfg' and s.until > now()),
    'free',         (select count(*) from public.statuses s where s.state = 'free' and s.until > now()),
    'playing',      (select count(*) from public.statuses s where s.state = 'playing' and s.until > now()),
    'banned',       (select count(*) from public.site_bans),
    'webhooks',     (select count(*) from public.room_webhooks),
    'games',        coalesce((select jsonb_agg(jsonb_build_object('game', g.game, 'n', g.n) order by g.n desc)
                      from (select s.game, count(*) n from public.statuses s
                            where s.updated_at > now() - interval '7 days' and s.state <> 'off' group by s.game) g), '[]'::jsonb)
  ) into res;
  return res;
end;
$$;

create or replace function public.admin_rooms()
returns table (id uuid, name text, code text, created_at timestamptz, creator_id uuid, creator_name text,
               members int, online int, webhook boolean, auto_delete boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query
  select r.id, r.name, r.code, r.created_at, r.created_by,
         left(coalesce(nullif(u.raw_user_meta_data -> 'custom_claims' ->> 'global_name', ''), u.raw_user_meta_data ->> 'full_name', 'Player'), 40),
         (select count(*)::int from public.room_members m where m.room_id = r.id),
         (select count(*)::int from public.statuses s where s.room_id = r.id and s.state <> 'off' and s.until > now()),
         exists (select 1 from public.room_webhooks w where w.room_id = r.id),
         r.auto_delete
  from public.rooms r left join auth.users u on u.id = r.created_by
  order by r.created_at desc
  limit 1000;
end;
$$;

create or replace function public.admin_users()
returns table (id uuid, name text, avatar_url text, created_at timestamptz, last_sign_in_at timestamptz,
               rooms_created int, rooms_joined int, banned boolean, ban_reason text, is_admin boolean)
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query
  select u.id,
         left(coalesce(nullif(u.raw_user_meta_data -> 'custom_claims' ->> 'global_name', ''), u.raw_user_meta_data ->> 'full_name', u.raw_user_meta_data ->> 'name', 'Player'), 40),
         case when (u.raw_user_meta_data ->> 'avatar_url') ~ '^https://cdn\.discordapp\.com/' then u.raw_user_meta_data ->> 'avatar_url' end,
         u.created_at, u.last_sign_in_at,
         (select count(*)::int from public.rooms r where r.created_by = u.id),
         (select count(*)::int from public.room_members m where m.user_id = u.id),
         exists (select 1 from public.site_bans b where b.user_id = u.id),
         (select b.reason from public.site_bans b where b.user_id = u.id),
         exists (select 1 from public.admins a where a.user_id = u.id)
  from auth.users u
  order by u.created_at desc
  limit 2000;
end;
$$;

create or replace function public.admin_delete_room(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.rooms where id = target;
end;
$$;

-- サイト全体からBAN：その人のステータスとメンバー情報を消し、ログインしても何もできなくする
-- with_rooms = true なら、その人が作ったルームもまとめて消す
create or replace function public.admin_ban_user(target uuid, why text default '', with_rooms boolean default false)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if target = auth.uid() then raise exception 'cannot ban yourself'; end if;
  if exists (select 1 from public.admins a where a.user_id = target) then raise exception 'cannot ban an admin'; end if;
  insert into public.site_bans (user_id, reason, banned_by) values (target, left(coalesce(why, ''), 200), auth.uid())
    on conflict (user_id) do update set reason = excluded.reason, banned_by = excluded.banned_by, banned_at = now();
  if with_rooms then delete from public.rooms where created_by = target; end if;
  delete from public.statuses     where user_id = target;
  delete from public.room_members where user_id = target;
end;
$$;

create or replace function public.admin_unban_user(target uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.site_bans where user_id = target;
end;
$$;

-- 権限：内部用は誰からも呼べない、画面用はログインした人だけ（中で管理者チェック）
revoke execute on function public.statuses_guard()                          from public, anon, authenticated;
revoke execute on function public.is_site_banned()                          from public, anon;
revoke execute on function public.is_admin()                                from public, anon;
revoke execute on function public.admin_overview()                          from public, anon;
revoke execute on function public.admin_rooms()                             from public, anon;
revoke execute on function public.admin_users()                             from public, anon;
revoke execute on function public.admin_delete_room(uuid)                   from public, anon;
revoke execute on function public.admin_ban_user(uuid, text, boolean)       from public, anon;
revoke execute on function public.admin_unban_user(uuid)                    from public, anon;
grant  execute on function public.is_site_banned()                          to authenticated;
grant  execute on function public.is_admin()                                to authenticated;
grant  execute on function public.admin_overview()                          to authenticated;
grant  execute on function public.admin_rooms()                             to authenticated;
grant  execute on function public.admin_users()                             to authenticated;
grant  execute on function public.admin_delete_room(uuid)                   to authenticated;
grant  execute on function public.admin_ban_user(uuid, text, boolean)       to authenticated;
grant  execute on function public.admin_unban_user(uuid)                    to authenticated;

-- =========================================================
-- 4. あなたを管理者にする
--    下の select で一覧を見て、自分（sunsun）の id を確認してから、
--    最後の insert の 'ここにid' を書き換えて実行してください。
-- =========================================================
-- select id, raw_user_meta_data ->> 'full_name' as name, created_at from auth.users order by created_at;
-- insert into public.admins (user_id) values ('ここにid') on conflict do nothing;
