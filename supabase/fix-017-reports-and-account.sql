-- =========================================================
-- fix-017：通報・問い合わせと、自分でアカウントを削除する機能
--   ・メンバーは、人やメッセージを通報したり、管理者に連絡したりできる（1時間に10件まで）
--   ・通報は管理者だけが見られる。メッセージは24時間で消えるので、通報時に内容を控えておく
--   ・自分でアカウントを削除できる（BAN中の人と管理者はできない）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

create table if not exists public.reports (
  id            bigint generated always as identity primary key,
  reporter_id   uuid references auth.users(id) on delete set null,
  reporter_name text not null default '',
  kind          text not null check (kind in ('user', 'message', 'bug', 'other')),
  target_user   uuid references auth.users(id) on delete set null,
  target_name   text not null default '',
  room_id       uuid references public.rooms(id) on delete set null,
  room_name     text not null default '',
  message_body  text not null default '',
  body          text not null default '' check (char_length(body) <= 500),
  resolved      boolean not null default false,
  created_at    timestamptz not null default now()
);
create index if not exists reports_open on public.reports (resolved, created_at desc);
alter table public.reports enable row level security;
revoke all on public.reports from anon, authenticated;   -- 直接は誰も読めない・書けない（RPC経由だけ）

create or replace function public.submit_report(kind text, target_user uuid default null, room uuid default null, message_id bigint default null, body text default '')
returns void language plpgsql security definer set search_path = public as $$
declare
  m   public.room_messages%rowtype;
  tu  uuid := target_user;
  rm  uuid := room;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if kind not in ('user', 'message', 'bug', 'other') then raise exception 'bad kind'; end if;
  if (select count(*) from public.reports r where r.reporter_id = auth.uid() and r.created_at > now() - interval '1 hour') >= 10 then
    raise exception 'too many reports';
  end if;

  if message_id is not null then
    select * into m from public.room_messages x where x.id = message_id;
    if not found or not public.is_member(m.room_id) then raise exception 'message not found'; end if;
    tu := m.user_id; rm := m.room_id;
  end if;
  if rm is not null and not public.is_member(rm) then raise exception 'not a member'; end if;
  if kind in ('user', 'message') and tu is null then raise exception 'no target'; end if;

  insert into public.reports (reporter_id, reporter_name, kind, target_user, target_name, room_id, room_name, message_body, body)
  values (auth.uid(), public.user_label(auth.uid()), kind, tu, coalesce(public.user_label(tu), ''),
          rm, coalesce((select name from public.rooms where id = rm), ''), coalesce(m.body, ''),
          left(trim(coalesce(body, '')), 500));
end;
$$;

create or replace function public.admin_reports()
returns setof public.reports language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query select * from public.reports order by resolved, created_at desc limit 500;
end;
$$;

create or replace function public.admin_resolve_report(rid bigint, done boolean default true)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  update public.reports set resolved = coalesce(done, true) where id = rid;
end;
$$;

-- 自分のアカウントを削除（ステータス・参加・作ったルーム・メッセージなども全部消える）
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  if public.is_admin() then raise exception 'admin cannot delete'; end if;
  if public.is_site_banned() then raise exception 'account suspended'; end if;
  delete from auth.users where id = auth.uid();
end;
$$;

revoke execute on function public.submit_report(text, uuid, uuid, bigint, text) from public, anon;
revoke execute on function public.admin_reports()                              from public, anon;
revoke execute on function public.admin_resolve_report(bigint, boolean)        from public, anon;
revoke execute on function public.delete_my_account()                          from public, anon;
grant  execute on function public.submit_report(text, uuid, uuid, bigint, text) to authenticated;
grant  execute on function public.admin_reports()                              to authenticated;
grant  execute on function public.admin_resolve_report(bigint, boolean)        to authenticated;
grant  execute on function public.delete_my_account()                          to authenticated;

notify pgrst, 'reload schema';
