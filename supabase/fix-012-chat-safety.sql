-- =========================================================
-- fix-012：ルームチャットの荒らし対策
--   1. ルームごとにチャットをオン・オフ（作った人と管理者）
--   2. URL（リンク）を送れないようにする
--   3. ルームに入って10分は書き込めない（作った人と管理者は除く）
--   4. NGワード（管理画面で追加・削除）
--   5. 管理画面で全ルームのチャットを見て消せる
-- Supabase の SQL Editor に全部貼って Run。何回実行しても大丈夫です。
-- =========================================================

-- 1. チャットのオン・オフ
alter table public.rooms add column if not exists chat_enabled boolean not null default true;

create or replace function public.set_room_chat(target uuid, enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.rooms set chat_enabled = coalesce(enabled, true)
   where id = target and (created_by = auth.uid() or public.is_admin());
  if not found then raise exception 'only the room creator can change this'; end if;
end;
$$;

-- 4. NGワード（中身は誰にも見えない。管理者だけがRPCで触れる）
create table if not exists public.chat_ng_words (
  word       text primary key check (char_length(word) between 1 and 40),
  created_at timestamptz not null default now()
);
alter table public.chat_ng_words enable row level security;
revoke all on public.chat_ng_words from anon, authenticated;

insert into public.chat_ng_words (word) values
  ('死ね'),('氏ね'),('殺す'),('ころす'),('消えろ'),('きえろ'),('ガイジ'),('キチガイ'),('池沼'),('ちんぽ'),('まんこ')
on conflict do nothing;

-- 比べやすい形にそろえる：全角半角・大文字小文字・カタカナ／ひらがな・空白や記号の挟み込み
create or replace function public.chat_norm(t text)
returns text language sql immutable set search_path = public as $$
  select regexp_replace(
           translate(lower(normalize(coalesce(t, ''), NFKC)),
             'ァアィイゥウェエォオカガキギクグケゲコゴサザシジスズセゼソゾタダチヂッツヅテデトドナニヌネノハバパヒビピフブプヘベペホボポマミムメモャヤュユョヨラリルレロヮワヰヱヲンヴヵヶ',
             'ぁあぃいぅうぇえぉおかがきぎくぐけげこごさざしじすずせぜそぞただちぢっつづてでとどなにぬねのはばぱひびぴふぶぷへべぺほぼぽまみむめもゃやゅゆょよらりるれろゎわゐゑをんゔゕゖ'),
           '[[:space:][:punct:]・。、ー〜～＿]', '', 'g')
$$;

-- 2. URLっぽいもの
create or replace function public.chat_has_link(t text)
returns boolean language sql immutable set search_path = public as $$
  select lower(normalize(coalesce(t, ''), NFKC)) ~ '(https?:|www\.|discord\.gg|[a-z0-9-]+\.(com|net|org|jp|gg|io|xyz|me|ly|co|app|site|info|ru|cn|link|to|tv|be|dev|page|online|shop|top|click)(\y|/))'
$$;

-- チャットに書き込むときのチェック（fix-011 のものを置き換え）
create or replace function public.room_messages_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  meta    jsonb;
  av      text;
  r       public.rooms%rowtype;
  joined  timestamptz;
  normed  text;
begin
  select * into r from public.rooms where id = new.room_id;
  if not found then raise exception 'room not found'; end if;
  if r.chat_enabled is false then raise exception 'chat off'; end if;

  if r.created_by is distinct from new.user_id and not public.is_admin() then
    select m.joined_at into joined from public.room_members m where m.room_id = new.room_id and m.user_id = new.user_id;
    if joined is not null and joined > now() - interval '10 minutes' then
      raise exception 'too new %', ceil(extract(epoch from (joined + interval '10 minutes' - now())) / 60)::int;
    end if;
  end if;

  if exists (select 1 from public.room_messages m where m.room_id = new.room_id and m.user_id = new.user_id and m.created_at > now() - interval '3 seconds') then
    raise exception 'too fast';
  end if;

  new.body := left(trim(new.body), 200);
  if public.chat_has_link(new.body) then raise exception 'no links'; end if;
  normed := public.chat_norm(new.body);
  if exists (select 1 from public.chat_ng_words w where public.chat_norm(w.word) <> '' and position(public.chat_norm(w.word) in normed) > 0) then
    raise exception 'ng word';
  end if;

  select u.raw_user_meta_data into meta from auth.users u where u.id = new.user_id;
  new.display_name := left(coalesce(nullif(meta -> 'custom_claims' ->> 'global_name', ''), nullif(meta ->> 'full_name', ''), nullif(meta ->> 'name', ''), 'Player'), 40);
  av := meta ->> 'avatar_url';
  new.avatar_url := case when av ~ '^https://cdn\.discordapp\.com/[A-Za-z0-9_./-]+$' then av else null end;
  new.created_at := now();
  delete from public.room_messages m where m.room_id = new.room_id and m.created_at < now() - interval '24 hours';
  return new;
end;
$$;
drop trigger if exists room_messages_guard on public.room_messages;
create trigger room_messages_guard before insert on public.room_messages
  for each row execute function public.room_messages_guard();

-- 3. 自分がいつ入ったか（書き込めるまでの残り時間の表示用）
create or replace function public.my_joined_at(target uuid)
returns timestamptz language sql stable security definer set search_path = public as $$
  select joined_at from public.room_members where room_id = target and user_id = auth.uid()
$$;

-- 5. 管理者用
create or replace function public.admin_messages(lim int default 300)
returns table (id bigint, room_id uuid, room_name text, user_id uuid, display_name text, avatar_url text, body text, created_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query
    select m.id, m.room_id, r.name, m.user_id, m.display_name, m.avatar_url, m.body, m.created_at
      from public.room_messages m join public.rooms r on r.id = m.room_id
     where m.created_at > now() - interval '24 hours'
     order by m.created_at desc
     limit least(greatest(coalesce(lim, 300), 1), 1000);
end;
$$;

create or replace function public.admin_delete_message(mid bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.room_messages where id = mid;
end;
$$;

create or replace function public.admin_ng_words()
returns setof text language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  return query select word from public.chat_ng_words order by created_at, word;
end;
$$;

create or replace function public.admin_add_ng_word(w text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  if char_length(trim(coalesce(w, ''))) not between 1 and 40 then raise exception 'bad word'; end if;
  insert into public.chat_ng_words (word) values (trim(w)) on conflict do nothing;
end;
$$;

create or replace function public.admin_remove_ng_word(w text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'admin only'; end if;
  delete from public.chat_ng_words where word = w;
end;
$$;

-- 権限
revoke execute on function public.set_room_chat(uuid, boolean)  from public, anon;
revoke execute on function public.my_joined_at(uuid)            from public, anon;
revoke execute on function public.admin_messages(int)           from public, anon;
revoke execute on function public.admin_delete_message(bigint)  from public, anon;
revoke execute on function public.admin_ng_words()              from public, anon;
revoke execute on function public.admin_add_ng_word(text)       from public, anon;
revoke execute on function public.admin_remove_ng_word(text)    from public, anon;
revoke execute on function public.room_messages_guard()         from public, anon, authenticated;
grant  execute on function public.set_room_chat(uuid, boolean)  to authenticated;
grant  execute on function public.my_joined_at(uuid)            to authenticated;
grant  execute on function public.admin_messages(int)           to authenticated;
grant  execute on function public.admin_delete_message(bigint)  to authenticated;
grant  execute on function public.admin_ng_words()              to authenticated;
grant  execute on function public.admin_add_ng_word(text)       to authenticated;
grant  execute on function public.admin_remove_ng_word(text)    to authenticated;

notify pgrst, 'reload schema';
