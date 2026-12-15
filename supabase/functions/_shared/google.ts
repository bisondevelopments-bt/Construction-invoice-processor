// BuildTrack ↔ Google Drive, for vendor certificates: copy them in from Drive, and back up new ones to Drive.
import { admin } from "./qbo.ts";

export const G_CLIENT_ID = Deno.env.get("GOOGLE_CLIENT_ID") || "";
const G_SECRET = Deno.env.get("GOOGLE_CLIENT_SECRET") || "";
export const G_REDIRECT = Deno.env.get("SUPABASE_URL")!.replace(/\/$/, "") + "/functions/v1/bt-google-callback";
// "Vendors & Subs" in the Bison Drive: one folder per vendor inside it.
export const VENDOR_FOLDER = Deno.env.get("BT_DRIVE_VENDOR_FOLDER") || "1vh1scD3DMzbyhda9-vgsbSAT-hb4O2L0";
const DRIVE = "https://www.googleapis.com/drive/v3/files";

export async function gToken(body: Record<string, string>) {
  const r = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST", headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ client_id: G_CLIENT_ID, client_secret: G_SECRET, ...body }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("Google sign-in failed: " + (j.error_description || j.error || r.status));
  return j as { access_token: string; refresh_token?: string; expires_in: number; id_token?: string };
}

export async function gConnection() {
  const sb = admin();
  const { data: c } = await sb.from("bt_google_conn").select("*").eq("id", "main").maybeSingle();
  if (!c) return null;
  if (c.access_token && c.access_expires_at && new Date(c.access_expires_at).getTime() > Date.now()) return c;
  const t = await gToken({ grant_type: "refresh_token", refresh_token: c.refresh_token });
  const row = { access_token: t.access_token, access_expires_at: new Date(Date.now() + (t.expires_in - 120) * 1000).toISOString() };
  await sb.from("bt_google_conn").update(row).eq("id", "main");
  return { ...c, ...row };
}

async function g(tok: string, url: string, init: RequestInit = {}) {
  const r = await fetch(url, { ...init, headers: { Authorization: "Bearer " + tok, ...(init.headers || {}) } });
  if (!r.ok) { const j = await r.json().catch(() => ({})); throw new Error("Google Drive said: " + (j?.error?.message || r.status)); }
  return r;
}

export const driveIdFrom = (link?: string | null) => (link || "").match(/drive\.google\.com\/(?:file\/d\/|open\?id=)([\w-]{20,})/)?.[1] || null;

export async function driveDownload(tok: string, id: string) {
  const meta = await (await g(tok, `${DRIVE}/${id}?fields=name,mimeType&supportsAllDrives=true`)).json();
  const bytes = new Uint8Array(await (await g(tok, `${DRIVE}/${id}?alt=media&supportsAllDrives=true`)).arrayBuffer());
  return { name: meta.name as string, mimeType: (meta.mimeType as string) || "application/octet-stream", bytes };
}

const q = (s: string) => s.replace(/\\/g, "\\\\").replace(/'/g, "\\'");
export async function vendorFolder(tok: string, company: string) {
  const name = company.trim() || "Unnamed vendor";
  const find = `'${VENDOR_FOLDER}' in parents and name='${q(name)}' and mimeType='application/vnd.google-apps.folder' and trashed=false`;
  const j = await (await g(tok, `${DRIVE}?q=${encodeURIComponent(find)}&fields=files(id)&supportsAllDrives=true&includeItemsFromAllDrives=true`)).json();
  if (j.files?.[0]?.id) return j.files[0].id as string;
  const made = await (await g(tok, `${DRIVE}?fields=id&supportsAllDrives=true`, {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ name, mimeType: "application/vnd.google-apps.folder", parents: [VENDOR_FOLDER] }),
  })).json();
  return made.id as string;
}

export async function driveUpload(tok: string, folder: string, name: string, mimeType: string, bytes: Uint8Array) {
  const boundary = "bt" + crypto.randomUUID().replace(/-/g, "");
  const head = new TextEncoder().encode(`--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${JSON.stringify({ name, parents: [folder] })}\r\n--${boundary}\r\nContent-Type: ${mimeType}\r\n\r\n`);
  const tail = new TextEncoder().encode(`\r\n--${boundary}--`);
  const body = new Uint8Array(head.length + bytes.length + tail.length);
  body.set(head, 0); body.set(bytes, head.length); body.set(tail, head.length + bytes.length);
  const j = await (await g(tok, "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,webViewLink&supportsAllDrives=true", {
    method: "POST", headers: { "Content-Type": `multipart/related; boundary=${boundary}` }, body,
  })).json();
  return { id: j.id as string, link: (j.webViewLink as string) || `https://drive.google.com/file/d/${j.id}/view` };
}

// Send an email from the connected Bison Gmail. Optional attachments: [{ name, type, bytes }].
export async function gmailSend(tok: string, to: string[], subject: string, body: string, attach: { name: string; type: string; bytes: Uint8Array }[] = []) {
  const b64 = (x: string) => btoa(unescape(encodeURIComponent(x)));
  const bin64 = (u: Uint8Array) => { let s = ""; for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode(...u.subarray(i, i + 0x8000)); return btoa(s).replace(/.{76}/g, "$&\r\n"); };
  const head = [`To: ${to.join(", ")}`, `Subject: =?UTF-8?B?${b64(subject)}?=`, "MIME-Version: 1.0"];
  let mime: string;
  if (!attach.length) mime = [...head, "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64", "", b64(body)].join("\r\n");
  else {
    const bd = "bt" + crypto.randomUUID().replace(/-/g, "");
    mime = [...head, `Content-Type: multipart/mixed; boundary="${bd}"`, "", `--${bd}`, "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64", "", b64(body),
      ...attach.flatMap((a) => [`--${bd}`, `Content-Type: ${a.type}; name="${a.name}"`, `Content-Disposition: attachment; filename="${a.name}"`, "Content-Transfer-Encoding: base64", "", bin64(a.bytes)]),
      `--${bd}--`].join("\r\n");
  }
  const raw = b64url(mime);
  const r = await fetch("https://gmail.googleapis.com/gmail/v1/users/me/messages/send", {
    method: "POST", headers: { Authorization: "Bearer " + tok, "Content-Type": "application/json" }, body: JSON.stringify({ raw }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("Gmail said: " + (j?.error?.message || r.status));
  return j;
}
function b64url(s: string) {
  const u = new TextEncoder().encode(s); let bin = "";
  for (let i = 0; i < u.length; i += 0x8000) bin += String.fromCharCode(...u.subarray(i, i + 0x8000));
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
