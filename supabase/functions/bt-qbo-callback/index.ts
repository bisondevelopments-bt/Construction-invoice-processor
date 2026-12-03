// QuickBooks sends the person back here after they approve BuildTrack. No app sign-in on this request,
// so it only accepts a one-time "state" that the connect step handed out a few minutes earlier.
import { admin, REDIRECT, SITE, tokenRequest, tokenRow, qbo } from "../_shared/qbo.ts";

const back = (q: string) => new Response(null, { status: 302, headers: { Location: SITE + "?" + q } });

Deno.serve(async (req) => {
  const u = new URL(req.url);
  const code = u.searchParams.get("code"), state = u.searchParams.get("state") || "", realm = u.searchParams.get("realmId");
  if (u.searchParams.get("error")) return back("qbo=error&m=" + encodeURIComponent("QuickBooks access wasn't approved."));
  const sb = admin();
  const { data: s } = await sb.from("bt_qbo_states").delete().eq("state", state).select().maybeSingle();
  if (!s || !code || !realm || Date.now() - new Date(s.created_at).getTime() > 15 * 60 * 1000)
    return back("qbo=error&m=" + encodeURIComponent("That QuickBooks link expired. Click Connect QuickBooks again."));
  try {
    const t = await tokenRequest({ grant_type: "authorization_code", code, redirect_uri: REDIRECT });
    const row = { id: "main", realm_id: realm, connected_by: s.person_id, connected_at: new Date().toISOString(), ...tokenRow(t) };
    let name: string | null = null;
    try { name = (await qbo({ realm_id: realm, access_token: t.access_token }, "/companyinfo/" + realm))?.CompanyInfo?.CompanyName || null; } catch (_) { /* name is optional */ }
    const { error } = await sb.from("bt_qbo_conn").upsert({ ...row, company_name: name });
    if (error) throw error;
    return back("qbo=connected");
  } catch (e) {
    return back("qbo=error&m=" + encodeURIComponent(String((e as Error).message || e)));
  }
});
