-- =========================================================
-- fix-021：「乗りたい」を押されたら、募集してる人に Discord の個人DMを送る
--   ・DMを送るのは Supabase の Edge Function「discord-dm」（ボットのトークンはそこだけに置く）
--   ・同じ人から同じ募集者へのDMは30分に1回まで（取り消し→押し直しの連打対策）
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

create table if not exists public.join_dm_log (
  host_id      uuid not null references auth.users(id) on delete cascade,
  requester_id uuid not null references auth.users(id) on delete cascade,
  sent_at      timestamptz not null default now(),
  primary key (host_id, requester_id)
);
alter table public.join_dm_log enable row level security;
revoke all on public.join_dm_log from anon, authenticated;

-- Edge Function だけが呼べる。送ってよければ、送り先のDiscord IDなどを返す
create or replace function public.claim_join_dm(target uuid, host uuid, requester uuid)
returns table (host_discord text, requester_name text, room_name text)
language plpgsql security definer set search_path = public as $$
begin
  if not exists (
    select 1 from public.join_requests r
     where r.room_id = target and r.host_id = host and r.requester_id = requester
       and r.status = 'pending' and r.created_at > now() - interval '5 minutes'
  ) then return; end if;

  if exists (select 1 from public.join_dm_log l where l.host_id = host and l.requester_id = requester and l.sent_at > now() - interval '30 minutes') then
    return;
  end if;
  insert into public.join_dm_log (host_id, requester_id, sent_at) values (host, requester, now())
    on conflict (host_id, requester_id) do update set sent_at = excluded.sent_at;

  return query select public.discord_id_of(host), public.user_label(requester), (select r.name from public.rooms r where r.id = target);
end;
$$;
revoke execute on function public.claim_join_dm(uuid, uuid, uuid) from public, anon, authenticated;
grant  execute on function public.claim_join_dm(uuid, uuid, uuid) to service_role;

notify pgrst, 'reload schema';
