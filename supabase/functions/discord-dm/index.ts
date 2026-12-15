// Supabase Edge Function「discord-dm」
// 「乗りたい」を押した人のブラウザから呼ばれ、募集している人に Discord の個人DMを送る。
// 必要なシークレット（Edge Functions → Secrets）
//   DISCORD_BOT_TOKEN … Discord のボットのトークン（絶対にGitHubやサイトに書かない）
//   SITE_URL          … 任意。DMに載せるサイトのURL（未設定なら https://lobby-drab.vercel.app）
// SUPABASE_URL と SUPABASE_SERVICE_ROLE_KEY は Supabase が自動で用意する。
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// Discord の書式記号を無効にする
const plain = (s: unknown) => String(s ?? "").slice(0, 60).replace(/[\\*_`~|>#\[\]()@]/g, (c) => "\\" + c);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ sent: false, reason: "method" }, 405);
  try {
    const token = Deno.env.get("DISCORD_BOT_TOKEN");
    if (!token) return json({ sent: false, reason: "no bot token" });

    const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    // 呼んだ人が本当にログインしている本人かを確かめる
    const jwt = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const { data: u, error: ue } = await admin.auth.getUser(jwt);
    if (ue || !u?.user) return json({ sent: false, reason: "unauthorized" }, 401);

    const { room, host } = await req.json().catch(() => ({}));
    if (!UUID.test(String(room)) || !UUID.test(String(host))) return json({ sent: false, reason: "bad input" }, 400);

    // 送ってよいか（本当に「乗りたい」を押したか・連打でないか）はデータベースが判断する
    const { data, error } = await admin.rpc("claim_join_dm", { target: room, host, requester: u.user.id });
    if (error) return json({ sent: false, reason: "db" }, 400);
    const row = Array.isArray(data) ? data[0] : data;
    if (!row?.host_discord) return json({ sent: false, reason: "skip" });

    const H = { Authorization: `Bot ${token}`, "Content-Type": "application/json" };
    const ch = await fetch("https://discord.com/api/v10/users/@me/channels", {
      method: "POST", headers: H, body: JSON.stringify({ recipient_id: row.host_discord }),
    });
    if (!ch.ok) return json({ sent: false, reason: "dm " + ch.status });
    const { id } = await ch.json();

    const site = Deno.env.get("SITE_URL") || "https://lobby-drab.vercel.app";
    const content = `**${plain(row.requester_name)}** が「${plain(row.room_name)}」のあなたの募集に乗りたいって！\nOKするかはサイトで選んでね → ${site}`;
    const m = await fetch(`https://discord.com/api/v10/channels/${id}/messages`, {
      method: "POST", headers: H, body: JSON.stringify({ content, allowed_mentions: { parse: [] } }),
    });
    return json({ sent: m.ok, reason: m.ok ? undefined : "send " + m.status });
  } catch (_e) {
    return json({ sent: false, reason: "error" }, 500);
  }
});
