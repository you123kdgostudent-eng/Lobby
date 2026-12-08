# Lobby — VALORANT 募集ボード

フレンドの「募集中」「今ヒマ」「プレイ中」がリアルタイムでわかるサイトです。
ログインはDiscord、データはSupabase（無料枠でOK）に保存されます。ビルドは不要で、HTMLファイルを置くだけで動きます。

```
lobby-site/
├─ index.html          サイト本体
├─ config.js           Supabaseの接続先（ここだけ書き換える）
└─ supabase/schema.sql テーブルと権限の設定
```

見た目だけ先に確認したいときは、`index.html?demo` を開くとサンプルデータで表示されます。

---

## セットアップ（30分くらい）

### 1. Supabaseのプロジェクトを作る
1. https://supabase.com でアカウントを作り、New project を作成（リージョンは Tokyo がおすすめ）
2. 左メニューの **SQL Editor** を開き、`supabase/schema.sql` の中身を全部貼り付けて **Run**
   - ルーム、メンバー、ステータスの3テーブルと、「ルームのメンバーしか見えない」「自分の行しか書けない」という権限がまとめて作られます
   - もう一度実行しても壊れません

### 2. Discordログインを用意する
1. Supabaseで **Authentication → Sign In / Providers → Discord** を開き、表示されている **Callback URL**（`https://xxxx.supabase.co/auth/v1/callback`）をコピー
2. https://discord.com/developers/applications で **New Application** を作成
3. **OAuth2** を開き、**Redirects** に 1. のCallback URLを追加して保存
4. 同じ画面の **Client ID** と **Client Secret** をコピー
5. Supabaseに戻り、Discord を **Enabled** にして Client ID と Client Secret を貼って保存

### 3. config.js を書き換える
Supabaseの **Project Settings → API Keys**（古い画面では **API**）から2つの値をコピーして、`config.js` に入れます。

```js
window.LOBBY_CONFIG = {
  supabaseUrl: 'https://xxxx.supabase.co',   // Project URL
  supabaseAnonKey: 'eyJ... または sb_publishable_...'  // anon key / publishable key
};
```

> この2つはブラウザに公開して大丈夫な値です。**service_role / secret キーは絶対に入れないでください。**

### 4. サイトを公開する
いちばん簡単なのは Netlify です。

1. https://app.netlify.com/drop を開く
2. `lobby-site` フォルダごとドラッグ＆ドロップ
3. 出てきたURL（`https://xxxx.netlify.app`）が自分のサイトです

Vercel、Cloudflare Pages、GitHub Pages でも同じように静的サイトとして置けば動きます。

### 5. 公開URLをSupabaseに登録する
Supabaseの **Authentication → URL Configuration** で、

- **Site URL**：4. で出たURL（例 `https://xxxx.netlify.app`）
- **Redirect URLs**：`https://xxxx.netlify.app/**` を追加

これをしないと、Discordログインの後にエラーになります。

---

## 使い方
1. サイトを開いて「Discordでログイン」
2. 「ルームを作る」で、仲間内のルームを作成
3. 右上の **招待リンク** をコピーして、Discordなどでフレンドに送る
4. フレンドがリンクを開いてログインすると、自動でルームに参加
5. 左のパネルで状態ボタンを押すと、ルームのメンバー全員の画面にすぐ出ます

- ルームは複数作れて、右上で切り替えられます
- 選んだ表示時間が過ぎると、自動でオフライン扱いになります
- Riot IDとランク帯は次回のために覚えています

## 手元で動かす
```
cd lobby-site
python3 -m http.server 8000
```
`http://localhost:8000` を開きます（ファイルを直接ダブルクリックで開くとログインできません）。
ローカルでログインするときは、5. の Redirect URLs に `http://localhost:8000/**` も追加してください。

## 困ったとき
- **ログイン後に真っ白／エラー**：5. の URL Configuration を確認
- **「セットアップが必要です」と出る**：`config.js` の値が入っていない
- **他の人の状態が更新されない**：`schema.sql` の最後（リアルタイム配信の設定）まで実行されたか確認。Supabaseの **Database → Publications → supabase_realtime** に `statuses` が入っていればOK
