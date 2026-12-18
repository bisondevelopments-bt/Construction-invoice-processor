// Lien waiver signing (lw-sign.html?t=<token>), no login: the link is the key. The home's PM or Operations makes the
// waiver in the Job Tracker (+ Add > Lien waiver); the sub or supplier signs it on their phone.
//   { action: "read", t }                          → the waiver and whether it can be signed
//   { action: "sign", t, name, title, image, agree } → records the drawn signature with name, time, IP and device,
//                                                     makes the signed PDF, files it in the home's Docs and emails copies
//   { action: "notify", t }                        → emails the signing link to the signer from the Bison Gmail
//   { action: "pdf", t }                           → a short-lived link to the signed PDF
import { admin, cors, json } from "../_shared/qbo.ts";
import { PDFDocument, rgb, StandardFonts } from "npm:pdf-lib@1.17.1";
import { gConnection, gmailSend } from "../_shared/google.ts";

// deno-lint-ignore no-explicit-any
type Row = any;
const clip = (v: unknown, n: number) => String(v ?? "").slice(0, n).trim();
const money = (n: unknown) => "$" + Math.abs(Number(n || 0)).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const CT = "America/Chicago";
const when = (s: string) => new Date(s).toLocaleString("en-US", { timeZone: CT, dateStyle: "medium", timeStyle: "short" }) + " CT";
const day = (s: string | null) => s ? new Date(s + "T12:00:00Z").toLocaleDateString("en-US", { timeZone: "UTC", dateStyle: "long" }) : "";
const COMPANY = "Bison Developments, LLC";
const COMPANY_LINE = "102 S Hartmann Dr, Suite G329, Lebanon, TN 37087";
const SITE = Deno.env.get("BT_LW_SIGN_URL") || "https://bisondevelopments-bt.github.io/Construction-invoice-processor/lw-sign.html";
const KIND: Record<string, string> = {
  conditional_progress: "Conditional Waiver and Release on Progress Payment",
  unconditional_progress: "Unconditional Waiver and Release on Progress Payment",
  conditional_final: "Conditional Waiver and Release on Final Payment",
  unconditional_final: "Unconditional Waiver and Release on Final Payment",
};
const okEmail = (e: unknown) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(String(e || "").trim());

async function find(sb: Row, t: unknown) {
  const token = String(t || "");
  if (!/^[a-f0-9]{64}$/.test(token)) return null;
  const { data } = await sb.from("bt_lien_waivers").select("*").eq("token", token).maybeSingle();
  return data;
}
async function jobOf(sb: Row, w: Row) {
  const { data: job } = await sb.from("jobs").select("id,name,street,city,state,zip,subdivision,pm_id").eq("id", w.job_id).maybeSingle();
  const [{ data: pm }, { data: by }] = await Promise.all([
    job?.pm_id ? sb.from("people").select("name,email").eq("id", job.pm_id).maybeSingle() : Promise.resolve({ data: null }),
    w.created_by ? sb.from("people").select("name,email").eq("id", w.created_by).maybeSingle() : Promise.resolve({ data: null }),
  ]);
  return { job, pm, by };
}
const address = (j: Row) => [j?.street || j?.name, [j?.city, [j?.state, j?.zip].filter(Boolean).join(" ")].filter(Boolean).join(", ")].filter(Boolean).join(", ");

function view(w: Row, x: Row) {
  return {
    status: w.status, can_sign: w.status === "sent", kind: w.kind, kind_label: KIND[w.kind] || "Lien waiver",
    company: w.company, signer: w.signer_name || "", amount: Number(w.amount || 0), through_date: w.through_date, payment_ref: w.payment_ref || "",
    exceptions: w.exceptions || "", body: w.body, home: x.job?.name || "", address: address(x.job), subdivision: x.job?.subdivision || "",
    signed_at: w.signed_at, sig_name: w.sig_name || "", sig_title: w.sig_title || "", sig_image: w.status === "signed" ? w.sig_image : null,
    has_pdf: !!w.pdf_path, fingerprint: (w.doc_hash || "").slice(0, 16),
  };
}

const safe = (s: unknown) => String(s ?? "").replace(/[“”]/g, '"').replace(/[‘’]/g, "'").replace(/[–—]/g, "-").replace(/[^\x20-\x7E\xA0-\xFF\n]/g, "");
function wrap(text: string, font: Row, size: number, width: number) {
  const out: string[] = [];
  for (const para of String(text || "").split(/\n/)) {
    let line = "";
    for (const w of para.split(/\s+/)) { const t = line ? line + " " + w : w; if (font.widthOfTextAtSize(t, size) > width && line) { out.push(line); line = w; } else line = t; }
    out.push(line);
  }
  return out;
}
async function makePdf(w: Row, x: Row) {
  const pdf = await PDFDocument.create();
  const font = await pdf.embedFont(StandardFonts.Helvetica), bold = await pdf.embedFont(StandardFonts.HelveticaBold);
  let page = pdf.addPage([612, 792]);
  const M = 54, W = 612 - 2 * M; let y = 738;
  const gray = rgb(0.36, 0.41, 0.46), ink = rgb(0.114, 0.153, 0.2);
  const text = (s: string, o: Row = {}) => page.drawText(safe(s), { x: o.x ?? M, y, size: o.size ?? 10, font: o.bold ? bold : font, color: o.color ?? ink });
  const need = (h: number) => { if (y - h < 60) { page = pdf.addPage([612, 792]); y = 738; } };
  const para = (s: string, size = 10, b = false) => { for (const l of wrap(safe(s), b ? bold : font, size, W)) { need(size + 4); text(l, { size, bold: b }); y -= size + 3; } };
  text(COMPANY, { bold: true, size: 15 }); y -= 15;
  text(COMPANY_LINE, { size: 9, color: gray }); y -= 10;
  page.drawRectangle({ x: M, y, width: W, height: 3, color: rgb(0.961, 0.718, 0) }); y -= 26;
  para(KIND[w.kind] || "Lien waiver", 16, true); y -= 8;
  const rows: [string, string][] = [
    ["Property", address(x.job) + (x.job?.subdivision ? ` (${x.job.subdivision})` : "")],
    ["Paid by / Customer", COMPANY],
    ["Claimant (signer's company)", w.company],
    [w.kind.endsWith("final") ? "Final payment amount" : "Payment amount", money(w.amount)],
    ...(w.kind.endsWith("progress") && w.through_date ? [["Work through", day(w.through_date)] as [string, string]] : []),
    ...(w.payment_ref ? [["Payment / check", w.payment_ref] as [string, string]] : []),
  ];
  for (const [k, v] of rows) { need(16); text(k, { size: 10, color: gray }); for (const l of wrap(safe(v), bold, 10, W - 170)) { page.drawText(l, { x: M + 170, y, size: 10, font: bold, color: ink }); y -= 13; } y -= 3; }
  y -= 8; para(w.body, 10); y -= 8;
  para("Exceptions (disputed claims not released): " + (w.exceptions || "None"), 10); y -= 16;
  need(130);
  text("Signed for " + w.company, { bold: true, size: 10 }); y -= 8;
  if (w.sig_image) {
    try {
      const png = await pdf.embedPng(Uint8Array.from(atob(String(w.sig_image).split(",")[1] || ""), (c) => c.charCodeAt(0)));
      const sc = Math.min(200 / png.width, 56 / png.height);
      page.drawImage(png, { x: M, y: y - 58, width: png.width * sc, height: png.height * sc });
    } catch (_) { /* keep going */ }
  }
  y -= 64;
  page.drawLine({ start: { x: M, y }, end: { x: M + 260, y }, thickness: 0.7, color: ink }); y -= 12;
  text(`${w.sig_name}${w.sig_title ? ", " + w.sig_title : ""}  -  signed ${when(w.signed_at)}`, { size: 9 }); y -= 11;
  text(`IP ${w.sig_ip || "unknown"}  -  ${clip(w.sig_agent, 90)}`, { size: 7, color: gray }); y -= 14;
  para("The signer agreed to sign electronically and that this signature counts the same as signing on paper.", 8); y -= 6;
  need(14); text(`Document fingerprint (SHA-256): ${w.doc_hash || ""}`, { size: 7, color: gray });
  return await pdf.save();
}

async function fileInJobTracker(sb: Row, w: Row, bytes: Uint8Array) {
  if (w.jt_doc_id) return w.jt_doc_id;
  const hex = [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
  const key = "d-" + [...crypto.getRandomValues(new Uint8Array(8))].map((b) => "abcdefghijklmnopqrstuvwxyz0123456789"[b % 36]).join("");
  const up = await sb.storage.from("documents").upload(hex, bytes, { contentType: "application/pdf", upsert: false });
  if (up.error) throw up.error;
  const id = `${w.job_id}/${key}`;
  const short = (KIND[w.kind] || "Lien waiver").replace("Waiver and Release on ", "").replace(" Payment", "");
  const { error } = await sb.from("documents").insert({ id, doc_key: key, job_id: w.job_id, asset_id: hex, name: `Lien waiver (signed) - ${w.company} - ${money(w.amount)}`.slice(0, 120),
    category: "Lien waivers", mime_type: "application/pdf", size_bytes: bytes.length, sensitivity: "financial",
    added: new Date().toLocaleDateString("en-CA", { timeZone: CT }), sort_order: Date.now(), app: "job-tracker",
    source: { via: "job-tracker", addedBy: "Lien waivers", fileName: `Lien waiver ${w.company}.pdf`, summary: `${short} lien waiver from ${w.company} for ${money(w.amount)}. Signed by ${w.sig_name}.` } });
  if (error) { await sb.storage.from("documents").remove([hex]); throw error; }
  await sb.from("bt_lien_waivers").update({ jt_doc_id: id }).eq("id", w.id);
  return id;
}

async function emailLink(sb: Row, w: Row, x: Row) {
  const fail = async (reason: string) => { await sb.from("bt_lien_waivers").update({ email_note: reason.slice(0, 300) }).eq("id", w.id); return { sent: false, reason }; };
  if (!okEmail(w.signer_email)) return fail(`No email for ${w.signer_name || w.company}`);
  const conn = await gConnection().catch(() => null);
  if (!conn) return fail("The Bison Gmail isn't connected in BuildTrack");
  const first = String(w.signer_name || "").trim().split(/\s+/)[0] || "there";
  try {
    await gmailSend(conn.access_token, [w.signer_email.trim()], `Lien waiver to sign - ${x.job?.name || "Bison Developments"}`,
      `Hi ${first},\n\nBison Developments needs a ${(KIND[w.kind] || "lien waiver").toLowerCase()} from ${w.company} for ${address(x.job)}, for ${money(w.amount)}.\n\nPlease review and sign it with your finger here (it takes about a minute):\n${SITE}?t=${w.token}\n\nThank you,\n${x.by?.name || "Bison Developments"}\nBison Developments`, []);
    await sb.from("bt_lien_waivers").update({ emailed_at: new Date().toISOString(), email_note: null }).eq("id", w.id);
    return { sent: true, to: [w.signer_email.trim()] };
  } catch (e) { return fail((e as Error).message || String(e)); }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const sb = admin();
  try {
    const a = await req.json().catch(() => ({}));
    let w = await find(sb, a.t);
    if (!w) return json({ code: "bad_link", message: "This link isn't working anymore. Ask Bison Developments for a new one." }, 404);
    if (w.status === "void") return json({ code: "void", message: "This lien waiver was cancelled by Bison Developments." }, 410);
    const x = await jobOf(sb, w);
    if (a.action === "read") return json(view(w, x));
    if (a.action === "notify") { if (w.status !== "sent") return json({ sent: false, reason: "It's already signed" }); return json(await emailLink(sb, w, x)); }
    if (a.action === "sign") {
      if (w.status !== "sent") return json({ message: "This lien waiver was already signed." }, 409);
      const name = clip(a.name, 120), title = clip(a.title, 80), image = String(a.image || "");
      if (name.length < 2) return json({ message: "Type your full name." }, 400);
      if (!a.agree) return json({ message: "Check the box to agree to sign electronically." }, 400);
      if (!/^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(image) || image.length > 400_000 || image.length < 800) return json({ message: "Draw your signature in the box." }, 400);
      const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || req.headers.get("cf-connecting-ip") || "";
      const { data: upd, error } = await sb.from("bt_lien_waivers").update({ status: "signed", signed_at: new Date().toISOString(), sig_name: name, sig_title: title || null,
        sig_image: image, sig_ip: ip, sig_agent: clip(req.headers.get("user-agent"), 300), updated_at: new Date().toISOString() }).eq("id", w.id).eq("status", "sent").select("*").maybeSingle();
      if (error) throw error;
      if (!upd) return json({ message: "This lien waiver was already signed." }, 409);
      w = upd;
      try {
        const bytes = await makePdf(w, x);
        const path = `lien-waivers/${w.job_id}/${w.id}.pdf`;
        const up = await sb.storage.from("documents").upload(path, bytes, { contentType: "application/pdf", upsert: true });
        if (!up.error) { await sb.from("bt_lien_waivers").update({ pdf_path: path }).eq("id", w.id); w.pdf_path = path; }
        try { w.jt_doc_id = await fileInJobTracker(sb, w, bytes); } catch (e) { console.error("job tracker", e); }
        const to = [w.signer_email, x.by?.email, x.pm?.email].filter(okEmail).map((e: string) => e.trim());
        const conn = to.length ? await gConnection().catch(() => null) : null;
        if (conn) await gmailSend(conn.access_token, [...new Set(to)], `Signed lien waiver - ${w.company} - ${x.job?.name || ""}`,
          `Hello,\n\nThe lien waiver from ${w.company} for ${address(x.job)} (${money(w.amount)}) has been signed. A copy is attached for your records.\n\nThank you,\nBison Developments`,
          [{ name: `Lien waiver ${w.company}.pdf`, type: "application/pdf", bytes }]).catch((e: Error) => console.error("email", e));
      } catch (e) { console.error("pdf", e); }
      return json(view(w, x));
    }
    if (a.action === "pdf") {
      if (w.status !== "signed" || !w.pdf_path) return json({ message: "The signed copy isn't ready yet." }, 409);
      const { data, error } = await sb.storage.from("documents").createSignedUrl(w.pdf_path, 600, { download: `Lien waiver ${w.company}.pdf` });
      if (error) throw error;
      return json({ url: data.signedUrl });
    }
    return json({ message: "Unknown action" }, 400);
  } catch (e) {
    console.error(e);
    return json({ message: "Something went wrong: " + ((e as Error).message || e) }, 500);
  }
});
