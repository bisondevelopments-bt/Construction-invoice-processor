// Google sends the person back here after they approve BuildTrack's Drive access. No app sign-in on this
// request, so it only accepts a one-time "state" that the connect step handed out a few minutes earlier.
import { admin, SITE } from "../_shared/qbo.ts";
import { G_REDIRECT, gToken } from "../_shared/google.ts";

const back = (q: string) => new Response(null, { status: 302, headers: { Location: SITE + "?" + q } });

Deno.serve(async (req) => {
  const u = new URL(req.url);
  const code = u.searchParams.get("code"), state = u.searchParams.get("state") || "";
  if (u.searchParams.get("error")) return back("gdrive=error&m=" + encodeURIComponent("Google Drive access wasn't approved."));
  const sb = admin();
  const { data: s } = await sb.from("bt_google_states").delete().eq("state", state).select().maybeSingle();
  if (!s || !code || Date.now() - new Date(s.created_at).getTime() > 15 * 60 * 1000)
    return back("gdrive=error&m=" + encodeURIComponent("That Google link expired. Click Connect Google Drive again."));
  try {
    const t = await gToken({ grant_type: "authorization_code", code, redirect_uri: G_REDIRECT });
    if (!t.refresh_token) throw new Error("Google didn't give a lasting connection. Click Connect Google Drive again.");
    let email: string | null = null;
    try {
      const me = await (await fetch("https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)", { headers: { Authorization: "Bearer " + t.access_token } })).json();
      email = me?.user?.emailAddress || null;
    } catch (_) { /* optional */ }
    const { error } = await sb.from("bt_google_conn").upsert({
      id: "main", email, refresh_token: t.refresh_token, access_token: t.access_token,
      access_expires_at: new Date(Date.now() + (t.expires_in - 120) * 1000).toISOString(),
      connected_by: s.person_id, connected_at: new Date().toISOString(),
    });
    if (error) throw error;
    return back("gdrive=connected");
  } catch (e) {
    return back("gdrive=error&m=" + encodeURIComponent(String((e as Error).message || e)));
  }
});
