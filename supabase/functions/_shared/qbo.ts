// Shared helpers for BuildTrack's QuickBooks functions. QuickBooks is only read, except qboPost, used by invoicepush.ts for an approved customer invoice.
import { createClient } from "npm:@supabase/supabase-js@2.118.0";

export const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
export const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

export function admin() {
  const key = Deno.env.get("HUB_SERVICE_KEY") || Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
  return createClient(Deno.env.get("SUPABASE_URL")!, key, { auth: { persistSession: false, autoRefreshToken: false } });
}

export const CLIENT_ID = Deno.env.get("QBO_CLIENT_ID") || "";
const CLIENT_SECRET = Deno.env.get("QBO_CLIENT_SECRET") || "";
export const SITE = (Deno.env.get("BT_SITE_URL") || "").replace(/\/?$/, "/");
export const REDIRECT = Deno.env.get("SUPABASE_URL")!.replace(/\/$/, "") + "/functions/v1/bt-qbo-callback";
const TOKEN_URL = "https://oauth.platform.intuit.com/oauth2/v1/tokens/bearer";
const API = "https://quickbooks.api.intuit.com/v3/company/";

// Who is calling (Supabase has already checked the sign-in token's signature).
export async function requirePerson(req: Request, roles: string[]) {
  const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
  const part = token.split(".")[1];
  if (!part) return null;
  let c: { sub?: string; role?: string; exp?: number };
  try { c = JSON.parse(atob(part.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(part.length / 4) * 4, "="))); } catch { return null; }
  if (c.role !== "authenticated" || !c.sub || (c.exp && c.exp * 1000 < Date.now())) return null;
  const { data } = await admin().from("people").select("id,name,role,active").eq("auth_user_id", c.sub).eq("active", true).maybeSingle();
  return data && roles.includes(data.role) ? data : null;
}

export async function tokenRequest(body: Record<string, string>) {
  const r = await fetch(TOKEN_URL, {
    method: "POST",
    headers: { Authorization: "Basic " + btoa(CLIENT_ID + ":" + CLIENT_SECRET), Accept: "application/json", "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams(body),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("QuickBooks sign-in failed: " + (j.error_description || j.error || r.status));
  return j as { access_token: string; refresh_token: string; expires_in: number; x_refresh_token_expires_in: number };
}
const plus = (s: number) => new Date(Date.now() + s * 1000).toISOString();
export const tokenRow = (t: Awaited<ReturnType<typeof tokenRequest>>) => ({
  access_token: t.access_token, access_expires_at: plus(t.expires_in - 120),
  refresh_token: t.refresh_token, refresh_expires_at: plus(t.x_refresh_token_expires_in),
});

// A live connection with a fresh access token (refreshing and saving the new refresh token as needed).
export async function connection() {
  const sb = admin();
  const { data: c } = await sb.from("bt_qbo_conn").select("*").eq("id", "main").maybeSingle();
  if (!c) return null;
  if (c.access_token && c.access_expires_at && new Date(c.access_expires_at).getTime() > Date.now()) return c;
  const t = await tokenRequest({ grant_type: "refresh_token", refresh_token: c.refresh_token });
  const row = tokenRow(t);
  await sb.from("bt_qbo_conn").update(row).eq("id", "main");
  return { ...c, ...row };
}

export async function qbo(c: { realm_id: string; access_token: string }, path: string) {
  const sep = path.includes("?") ? "&" : "?";
  const r = await fetch(API + c.realm_id + path + sep + "minorversion=75", { headers: { Authorization: "Bearer " + c.access_token, Accept: "application/json" } });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("QuickBooks said: " + (j?.Fault?.Error?.[0]?.Detail || j?.Fault?.Error?.[0]?.Message || r.status));
  return j;
}

// Writes. Only invoicepush.ts (customer invoices) and billpush.ts (bills, expenses, their attachments) may use these.
export async function qboPost(c: { realm_id: string; access_token: string }, path: string, body: unknown) {
  const sep = path.includes("?") ? "&" : "?";
  const r = await fetch(API + c.realm_id + path + sep + "minorversion=75", { method: "POST", headers: { Authorization: "Bearer " + c.access_token, Accept: "application/json", "Content-Type": "application/json" }, body: JSON.stringify(body) });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("QuickBooks said: " + (j?.Fault?.Error?.[0]?.Detail || j?.Fault?.Error?.[0]?.Message || r.status));
  return j;
}

// Attach a file to a QuickBooks transaction (multipart upload).
export async function qboUpload(c: { realm_id: string; access_token: string }, meta: unknown, bytes: Uint8Array, name: string, type: string) {
  const fd = new FormData();
  fd.append("file_metadata_01", new Blob([JSON.stringify(meta)], { type: "application/json" }), "attachment.json");
  fd.append("file_content_01", new Blob([bytes], { type }), name);
  const r = await fetch(API + c.realm_id + "/upload?minorversion=75", { method: "POST", headers: { Authorization: "Bearer " + c.access_token, Accept: "application/json" }, body: fd });
  const j = await r.json().catch(() => ({}));
  const f = j?.AttachableResponse?.[0]?.Fault;
  if (!r.ok || f) throw new Error("QuickBooks said: " + (f?.Error?.[0]?.Detail || j?.Fault?.Error?.[0]?.Detail || r.status));
  return j;
}
