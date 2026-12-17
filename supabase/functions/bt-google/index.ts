// BuildTrack ↔ Google Drive (vendor certificates), for Operations and accounting:
//   status      is Drive connected, and as whom
//   connect     a link to Google's approval page
//   disconnect  forget the connection
//   import      copy certificates linked from Drive into BuildTrack (a few at a time; call again while more remain)
//   backup      copy certificates uploaded to BuildTrack into the vendor's folder in "Vendors & Subs"
//   read        have Claude read a certificate just attached in BuildTrack (dates, exemption, holder, agent) and save what it finds
//   send        email a certificate request to the vendor's insurance agent from the connected Bison Gmail
import { admin, cors, json, requirePerson } from "../_shared/qbo.ts";
import { driveDownload, driveIdFrom, driveUpload, G_CLIENT_ID, G_REDIRECT, gConnection, vendorFolder } from "../_shared/google.ts";

const MODEL = Deno.env.get("AI_MODEL_DEFAULT") || "claude-sonnet-5-5";
function b64(u8: Uint8Array) { let s = ""; for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode(...u8.subarray(i, i + 0x8000)); return btoa(s); }
async function readCert(bytes: Uint8Array, mime: string) {
  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) throw new Error("No ANTHROPIC_API_KEY on the server.");
  const t = mime.includes("pdf") ? "application/pdf" : /png/.test(mime) ? "image/png" : /webp/.test(mime) ? "image/webp" : "image/jpeg";
  const block = t === "application/pdf" ? { type: "document", source: { type: "base64", media_type: t, data: b64(bytes) } }
    : { type: "image", source: { type: "base64", media_type: t, data: b64(bytes) } };
  const prompt = `This is an insurance document from a subcontractor of Bison Developments, a home builder. It may be an ACORD certificate of insurance, a workers' comp certificate, or a state workers' compensation EXEMPTION registration (for example Tennessee's Bureau of Workers' Compensation Exemption Registry).
Return ONLY a JSON object, no markdown:
{"doc":"coi | wc | wc_exempt | other",
 "gl_expires":"YYYY-MM-DD: general liability policy expiration, or null",
 "wc_expires":"YYYY-MM-DD: workers' comp policy expiration, or for an exemption the EXEMPTION's expiration date (not a state license or other date), or null",
 "wc_exempt":true if this is a workers' comp exemption, else false,
 "holder":"Bison if the certificate holder is Bison Developments; Blank if the holder box is empty; otherwise the holder's name; null if the document has no certificate holder (like an exemption)",
 "agency":"insurance agency or producer name, or null","agent":"contact person, or null","phone":"agency phone, or null","email":"agency email, or null",
 "insured":"the insured / business name"}`;
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST", headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
    body: JSON.stringify({ model: MODEL, max_tokens: 1000, messages: [{ role: "user", content: [block, { type: "text", text: prompt }] }] }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("Claude couldn't read it: " + (j?.error?.message || r.status));
  let s = (j.content || []).filter((c: { type: string }) => c.type === "text").map((c: { text: string }) => c.text).join("").replace(/```json|```/g, "").trim();
  const a = s.indexOf("{"), b = s.lastIndexOf("}"); if (a >= 0 && b > a) s = s.slice(a, b + 1);
  return JSON.parse(s);
}
const isoOk = (d: unknown) => typeof d === "string" && /^\d{4}-\d{2}-\d{2}$/.test(d) ? d : null;

const KINDS = [["coi", "Insurance"], ["wc", "Workers comp"]] as const;
const extOf = (name: string, mime: string) => (name.match(/\.([a-z0-9]{2,5})$/i)?.[1] || (mime.includes("pdf") ? "pdf" : mime.split("/")[1] || "bin")).toLowerCase();

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const me = await requirePerson(req, ["admin", "accounting"]);
  if (!me) return json({ code: "not_granted", message: "Only Operations and accounting can use the Google Drive connection." }, 403);
  const sb = admin();
  try {
    const a = await req.json().catch(() => ({}));

    if (a.action === "status") {
      const { data } = await sb.from("bt_google_conn").select("email,connected_at").eq("id", "main").maybeSingle();
      return json({ ready: !!G_CLIENT_ID, connected: !!data, ...(data || {}) });
    }
    if (a.action === "connect") {
      if (!G_CLIENT_ID) return json({ message: "The Google app keys aren't set up yet." }, 400);
      const state = crypto.randomUUID() + crypto.randomUUID();
      await sb.from("bt_google_states").delete().lt("created_at", new Date(Date.now() - 3600_000).toISOString());
      await sb.from("bt_google_states").insert({ state, person_id: me.id });
      const u = new URL("https://accounts.google.com/o/oauth2/v2/auth");
      u.search = new URLSearchParams({ client_id: G_CLIENT_ID, response_type: "code", redirect_uri: G_REDIRECT, state,
        scope: "https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/gmail.send", access_type: "offline", prompt: "consent", include_granted_scopes: "true" }).toString();
      return json({ url: u.toString() });
    }
    if (a.action === "disconnect") {
      const { data: c } = await sb.from("bt_google_conn").select("refresh_token").eq("id", "main").maybeSingle();
      if (c) {
        await fetch("https://oauth2.googleapis.com/revoke?token=" + encodeURIComponent(c.refresh_token), { method: "POST" }).catch(() => null);
        await sb.from("bt_google_conn").delete().eq("id", "main");
      }
      return json({ ok: true });
    }

    const conn = await gConnection();
    if (!conn) return json({ code: "not_connected", message: "Connect Google Drive first." }, 400);
    const tok = conn.access_token as string;

    if (a.action === "send") {
      const to = String(a.to || "").split(/[,;\s]+/).filter((x) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(x));
      if (!to.length || !a.subject || !a.body) return json({ message: "Need an email address, a subject and a message." }, 400);
      const b64 = (x: string) => btoa(unescape(encodeURIComponent(x)));
      const mime = [`To: ${to.join(", ")}`, `Subject: =?UTF-8?B?${b64(String(a.subject))}?=`, "MIME-Version: 1.0",
        "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64", "", b64(String(a.body))].join("\r\n");
      const raw = b64(mime).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
      const r = await fetch("https://gmail.googleapis.com/gmail/v1/users/me/messages/send", {
        method: "POST", headers: { Authorization: "Bearer " + tok, "Content-Type": "application/json" }, body: JSON.stringify({ raw }),
      });
      const j = await r.json().catch(() => ({}));
      if (!r.ok) return json({ message: "Gmail said: " + (j?.error?.message || r.status) }, 400);
      if (a.task_id) await sb.from("bt_tasks").update({ requested_at: new Date().toISOString(), requested_to: to.join(", ") }).eq("id", String(a.task_id));
      return json({ ok: true, to });
    }
    let rowsQ = sb.from("bt_vendor_compliance").select("*");
    if (a.vendor_id) rowsQ = rowsQ.eq("vendor_id", String(a.vendor_id));
    const { data: rows, error } = await rowsQ;
    if (error) throw error;
    const done: string[] = [], failed: string[] = [];
    const started = Date.now();

    if (a.action === "import") {
      let left = 0;
      for (const r of rows || []) for (const [k, label] of KINDS) {
        const id = driveIdFrom(r[`${k}_link`]);
        if (!id || r[`${k}_file`]) continue;
        if (Date.now() - started > 90_000) { left++; continue; }
        try {
          const f = await driveDownload(tok, id);
          const path = `bt/vendors/${r.vendor_id}/${k}-${crypto.randomUUID().slice(0, 8)}.${extOf(f.name, f.mimeType)}`;
          const up = await sb.storage.from("documents").upload(path, f.bytes, { contentType: f.mimeType, upsert: false });
          if (up.error) throw up.error;
          const { error: e2 } = await sb.from("bt_vendor_compliance").update({ [`${k}_file`]: path, [`${k}_file_name`]: f.name, [`${k}_drive_id`]: id }).eq("vendor_id", r.vendor_id);
          if (e2) throw e2;
          r[`${k}_file`] = path; done.push(`${label} for ${r.vendor_id}`);
        } catch (e) { failed.push(`${label} for ${r.vendor_id}: ${(e as Error).message}`); }
      }
      return json({ ok: true, copied: done.length, failed, left });
    }

    if (a.action === "read") {
      const k = a.kind === "wc" ? "wc" : "coi";
      const { data: c } = await sb.from("bt_vendor_compliance").select("*").eq("vendor_id", String(a.vendor_id)).maybeSingle();
      const path = c?.[k + "_file"];
      if (!path) return json({ message: "No file attached." }, 400);
      const dl = await sb.storage.from("documents").download(path);
      if (dl.error || !dl.data) throw new Error("Couldn't open the file: " + (dl.error?.message || ""));
      const bytes = new Uint8Array(await dl.data.arrayBuffer());
      if (bytes.length > 20_000_000) return json({ message: "That file is too big for Claude to read." }, 400);
      const name = String(c?.[k + "_file_name"] || path);
      const byExt = /\.pdf$/i.test(name) || /\.pdf$/i.test(path) ? "application/pdf" : /\.png$/i.test(name) ? "image/png" : /\.webp$/i.test(name) ? "image/webp" : /\.jpe?g$/i.test(name) ? "image/jpeg" : /\.hei[cf]$/i.test(name) ? "image/heic" : "";
      const sniff = bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 && bytes[3] === 0x46 ? "application/pdf" : bytes[0] === 0x89 && bytes[1] === 0x50 ? "image/png" : bytes[0] === 0xff && bytes[1] === 0xd8 ? "image/jpeg" : "";
      const mime = sniff || (/pdf|image/.test(dl.data.type || "") ? dl.data.type : byExt);
      if (!/pdf|image/.test(mime)) return json({ message: "Claude can read PDFs and photos." }, 400);
      if (/heic|heif/i.test(mime) || /\.hei[cf]$/i.test(name)) return json({ message: "iPhone HEIC photos can't be read; attach a PDF or a screenshot instead." }, 400);
      const r = await readCert(bytes, mime);
      const upd: Record<string, unknown> = {};
      const gl = isoOk(r.gl_expires), wc = isoOk(r.wc_expires), exempt = r.wc_exempt === true;
      if (k === "coi" && gl) upd.coi_expires = gl;
      if (k === "wc" && wc) { upd.wc_expires = wc; upd.wc_exempt = exempt; }
      if (k === "coi" && r.holder) upd.coi_holder = /^bison/i.test(r.holder) ? "Bison" : /^blank$/i.test(r.holder) ? "Blank" : String(r.holder).slice(0, 120);
      const ag = Object.fromEntries(Object.entries({ agency: r.agency, name: r.agent, phone: r.phone, email: r.email }).filter(([, v]) => typeof v === "string" && v.trim()).map(([x, v]) => [x, String(v).trim()]));
      if (Object.keys(ag).length && !exempt) upd[k + "_agent"] = { ...(c?.[k + "_agent"] || {}), ...Object.fromEntries(Object.entries(ag).filter(([x]) => !(c?.[k + "_agent"] || {})[x])) };
      if (Object.keys(upd).length) {
        const w = await sb.from("bt_vendor_compliance").update(upd).eq("vendor_id", String(a.vendor_id)).select("vendor_id");
        if (w.error) throw new Error("Couldn't save what Claude read: " + w.error.message);
        if (!w.data?.length) throw new Error("Couldn't save what Claude read (vendor not found).");
      }
      return json({ ok: true, read: { doc: r.doc, gl_expires: gl, wc_expires: wc, wc_exempt: exempt, holder: upd.coi_holder || null, insured: r.insured || null }, saved: Object.keys(upd) });
    }
    if (a.action === "backup") {
      const { data: vs } = await sb.from("vendors").select("id,company");
      const name = new Map((vs || []).map((v: any) => [String(v.id), v.company || ""]));
      for (const r of rows || []) for (const [k, label] of KINDS) {
        if (!r[`${k}_file`] || r[`${k}_drive_id`]) continue;
        try {
          const dl = await sb.storage.from("documents").download(r[`${k}_file`]);
          if (dl.error) throw dl.error;
          const bytes = new Uint8Array(await dl.data.arrayBuffer());
          const folder = await vendorFolder(tok, name.get(String(r.vendor_id)) || "");
          const fname = r[`${k}_file_name`] || `${label} certificate.${extOf(r[`${k}_file`], dl.data.type || "")}`;
          const d = await driveUpload(tok, folder, fname, dl.data.type || "application/octet-stream", bytes);
          const { error: e2 } = await sb.from("bt_vendor_compliance").update({ [`${k}_drive_id`]: d.id, [`${k}_link`]: d.link }).eq("vendor_id", r.vendor_id);
          if (e2) throw e2;
          done.push(`${label} for ${name.get(String(r.vendor_id))}`);
        } catch (e) { failed.push(`${label} for ${name.get(String(r.vendor_id))}: ${(e as Error).message}`); }
      }
      return json({ ok: true, backed_up: done.length, failed });
    }
    return json({ message: "Unknown action" }, 400);
  } catch (e) {
    return json({ message: String((e as Error).message || e) }, 500);
  }
});
