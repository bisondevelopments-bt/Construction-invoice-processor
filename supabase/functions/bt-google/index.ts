// BuildTrack ↔ Google Drive (vendor certificates), for Operations and accounting:
//   status      is Drive connected, and as whom
//   connect     a link to Google's approval page
//   disconnect  forget the connection
//   import      copy certificates linked from Drive into BuildTrack (a few at a time; call again while more remain)
//   backup      copy certificates uploaded to BuildTrack into the vendor's folder in "Vendors & Subs"
//   send        email a certificate request to the vendor's insurance agent from the connected Bison Gmail
import { admin, cors, json, requirePerson } from "../_shared/qbo.ts";
import { driveDownload, driveIdFrom, driveUpload, G_CLIENT_ID, G_REDIRECT, gConnection, vendorFolder } from "../_shared/google.ts";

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
