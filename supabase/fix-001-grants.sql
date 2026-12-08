-- 「ルームを作る」を押しても進まない場合の修正。SQL Editorで一度だけ実行してください。
grant usage on schema public to authenticated;
grant select, delete                 on public.room_members to authenticated;
grant select                         on public.rooms        to authenticated;
grant select, insert, update, delete on public.statuses     to authenticated;
