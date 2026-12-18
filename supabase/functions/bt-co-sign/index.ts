// Change order signing (co-sign.html?t=<token>), no login: the link is the key. Each change order has two links,
// one for the project manager and one for the customer; the PM signs first. A link only works while the change
// order is waiting on that person, and stops working if it goes back to draft or is voided.
//   { action: "read", t }                        → what to show: the change order, who has signed, can I sign
//   { action: "sign", t, name, image, agree }    → records the drawn signature (PNG data URL) with name, time, IP, device
//   { action: "decline", t, note }               → the customer says no
//   { action: "notify", t }                      → emails the link to whoever signs next (PM, then customer) from the Bison Gmail
//   { action: "pdf", t }                         → a short-lived link to the signed PDF (once both have signed)
// When the customer signs: status approved, the budget moves (bt_co_apply) and the signed PDF is made and kept.
import { admin, cors, json } from "../_shared/qbo.ts";
import { PDFDocument, rgb, StandardFonts } from "npm:pdf-lib@1.17.1";
import { gConnection, gmailSend } from "../_shared/google.ts";

// deno-lint-ignore no-explicit-any
type Row = any;
const clip = (v: unknown, n: number) => String(v ?? "").slice(0, n).trim();
const money = (n: unknown) => (Number(n) < 0 ? "-$" : "$") + Math.abs(Number(n || 0)).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const CT = "America/Chicago";
const when = (s: string) => new Date(s).toLocaleString("en-US", { timeZone: CT, dateStyle: "medium", timeStyle: "short" }) + " CT";
const COMPANY = "Bison Developments, LLC";
const SITE = Deno.env.get("BT_CO_SIGN_URL") || "https://bisondevelopments-bt.github.io/Construction-invoice-processor/co-sign.html";
const COMPANY_LINE = "102 S Hartmann Dr, Suite G329, Lebanon, TN 37087";
const COMPANY_EMAIL = Deno.env.get("BT_COMPANY_EMAIL") || "bisondevelopments@gmail.com";

async function find(sb: Row, t: unknown) {
  const token = String(t || "");
  if (!/^[a-f0-9]{64}$/.test(token)) return null;
  let { data: d } = await sb.from("bt_co_docs").select("*").eq("pm_token", token).maybeSingle();
  if (d) return { d, role: "pm", idx: 0 } as { d: Row; role: "pm" | "customer"; idx: number };
  ({ data: d } = await sb.from("bt_co_docs").select("*").contains("cust_tokens", [token]).maybeSingle());
  if (!d) ({ data: d } = await sb.from("bt_co_docs").select("*").eq("cust_token", token).maybeSingle());
  if (!d) return null;
  const idx = Math.max(0, (d.cust_tokens || []).indexOf(token));
  return { d, role: "customer", idx } as { d: Row; role: "pm" | "customer"; idx: number };
}

async function details(sb: Row, d: Row) {
  const [{ data: job }, { data: pm }, { data: sigs }] = await Promise.all([
    sb.from("jobs").select("id,name,street,city,state,zip,subdivision").eq("id", d.job_id).maybeSingle(),
    d.pm_id ? sb.from("people").select("name,email").eq("id", d.pm_id).maybeSingle() : Promise.resolve({ data: null }),
    sb.from("bt_co_signatures").select("role,signer,name,image,signed_at,ip,user_agent,doc_hash").eq("co_id", d.id).order("signer"),
  ]);
  return { job, pm, sigs: sigs || [] };
}

const custs = (d: Row): Row[] => (d.customers?.length ? d.customers : [{ name: d.customer_name, phone: d.customer_phone, email: d.customer_email }]);
const custSig = (x: Row, i: number) => x.sigs.find((z: Row) => z.role === "customer" && (z.signer || 0) === i);
const nextCust = (d: Row, x: Row, skip = -1) => { const n = custs(d).length; for (let i = 0; i < n; i++) if (i !== skip && !custSig(x, i)) return i; return -1; };
// What a signer sees: never the internal cost column.
function view(d: Row, role: string, x: Row, idx = 0) {
  const canSign = (role === "pm" && d.status === "pm") || (role === "customer" && d.status === "customer" && !custSig(x, idx));
  return {
    role, status: d.status, can_sign: canSign, co: "CO #" + d.co_seq, title: d.title, reason: d.reason || "",
    home: x.job?.name || "", home_city: [x.job?.city, x.job?.state].filter(Boolean).join(", "), subdivision: x.job?.subdivision || "",
    lines: (d.lines || []).map((l: Row) => ({ desc: l.desc || "", price: Number(l.price || 0) })),
    total: Number(d.total_price || 0), days_added: d.days_added || 0,
    customer: custs(d).map((c: Row) => c.name).filter(Boolean).join(" & "), me: role === "pm" ? x.pm?.name || "" : custs(d)[idx]?.name || "",
    customers: custs(d).map((c: Row, i: number) => ({ name: c.name || "", signed: !!custSig(x, i), me: role === "customer" && i === idx })), pm: x.pm?.name || "", sent_at: d.sent_at, approved_at: d.approved_at,
    declined_note: d.status === "declined" ? d.declined_note || "" : "",
    signatures: x.sigs.map((s: Row) => ({ role: s.role, signer: s.signer || 0, name: s.name, signed_at: s.signed_at, image: s.image })),
    fingerprint: (d.doc_hash || "").slice(0, 16), has_pdf: !!d.pdf_asset_id,
    // the PM's page can hand the device straight to the customer once the PM has signed
    // hand the device to the next customer: after the PM signs, or after one customer signs and another hasn't
    ...(() => { if (d.status !== "customer") return {};
      const n = nextCust(d, x, role === "customer" ? idx : -1);
      if (n < 0 || (role === "customer" && !custSig(x, idx))) return {};
      return { next_token: (d.cust_tokens || [d.cust_token])[n], next_name: custs(d)[n]?.name || "" }; })(),
  };
}

const okEmail = (e: unknown) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(String(e || "").trim());
// Email whoever signs next (or, once signed, the signed PDF to the customer and PM). Never throws: returns what happened.
async function notify(sb: Row, d: Row, x: Row, opt: { pdf?: Uint8Array; only?: number } = {}) {
  const home = [x.job?.name, x.job?.city].filter(Boolean).join(", ");
  const first = (n: string) => String(n || "").trim().split(/\s+/)[0] || "there";
  const conn = await gConnection().catch(() => null);
  const fail = async (reason: string) => { await sb.from("bt_co_docs").update({ email_note: reason.slice(0, 300) }).eq("id", d.id); return { sent: false, reason }; };
  if (!conn) return fail("The Bison Gmail isn't connected in BuildTrack");
  const send = async (to: string[], subject: string, body: string, attach: Row[] = []) => { await gmailSend(conn.access_token, to, subject, body, attach); };
  try {
    if (d.status === "pm") {
      if (!okEmail(x.pm?.email)) return fail(`${x.pm?.name || "The PM"} has no email on file`);
      await send([x.pm.email.trim()], `Sign change order #${d.co_seq} - ${home}`,
        `Hi ${first(x.pm.name)},\n\nChange order #${d.co_seq} for ${home} is ready for your signature:\n\n${d.title}\nTotal to customer: ${money(d.total_price)}\n\nReview and sign with your finger here:\n${SITE}?t=${d.pm_token}\n\nOnce you sign, it goes to ${custs(d).map((c: Row) => c.name).join(" & ") || "the customer"}.\n\nBison Developments`);
      await sb.from("bt_co_docs").update({ emailed_pm_at: new Date().toISOString(), email_note: null }).eq("id", d.id);
      return { sent: true, to: [x.pm.email.trim()] };
    }
    if (d.status === "customer") {
      const toks = d.cust_tokens || [d.cust_token], list = custs(d), sentTo: string[] = [], missing: string[] = [];
      const stamps = { ...(d.emailed_customers || {}) };
      for (let i = 0; i < list.length; i++) {
        if (opt.only != null && i !== opt.only) continue;
        if (custSig(x, i)) continue;
        const c = list[i];
        if (!okEmail(c.email)) { missing.push(c.name || `Signer ${i + 1}`); continue; }
        await send([c.email.trim()], `Change order #${d.co_seq} for your home - please sign`,
          `Hi ${first(c.name)},\n\nHere's change order #${d.co_seq} for your home at ${home}:\n\n${d.title}\nChange to contract price: ${money(d.total_price)}${d.days_added ? `\nChange to schedule: ${d.days_added > 0 ? "+" : ""}${d.days_added} days` : ""}\n\nPlease review it and sign with your finger (works on a phone or computer, no login):\n${SITE}?t=${toks[i]}\n\nThank you,\nBison Developments`);
        sentTo.push(c.email.trim()); stamps[String(i)] = new Date().toISOString();
      }
      await sb.from("bt_co_docs").update({ emailed_customers: stamps, ...(stamps["0"] ? { emailed_customer_at: stamps["0"] } : {}),
        email_note: missing.length ? `No email for ${missing.join(", ")}` : null }).eq("id", d.id);
      if (!sentTo.length) return { sent: false, reason: missing.length ? `No email for ${missing.join(", ")}` : "Nothing to send" };
      return { sent: true, to: sentTo, missing };
    }
    if (d.status === "approved") {
      // the customer(s), the PM, and the Bison office inbox each get the signed copy
      const to = [...new Set([...custs(d).map((c: Row) => c.email), x.pm?.email, COMPANY_EMAIL].filter(okEmail).map((e: string) => e.trim().toLowerCase()))];
      if (!to.length) return { sent: false, reason: "No email to send the signed copy to" };
      await send(to, `Signed change order #${d.co_seq} - ${home}`,
        `Hello,\n\nChange order #${d.co_seq} for ${home} has been signed by everyone. A signed copy is attached for your records.\n\nThank you,\nBison Developments`,
        opt.pdf ? [{ name: `Change order ${d.co_seq}.pdf`, type: "application/pdf", bytes: opt.pdf }] : []);
      return { sent: true, to };
    }
    return { sent: false, reason: "Nothing to send" };
  } catch (e) { return fail((e as Error).message || String(e)); }
}

// File the signed copy in the home's Docs in Job Tracker (Contracts, money document so field supervisors don't see it).
async function fileInJobTracker(sb: Row, d: Row, bytes: Uint8Array) {
  if (d.jt_doc_id) return d.jt_doc_id;
  const hex = [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
  const key = "d-" + [...crypto.getRandomValues(new Uint8Array(8))].map((b) => "abcdefghijklmnopqrstuvwxyz0123456789"[b % 36]).join("");
  const up = await sb.storage.from("documents").upload(hex, bytes, { contentType: "application/pdf", upsert: false });
  if (up.error) throw up.error;
  const id = `${d.job_id}/${key}`;
  const names = custs(d).map((c: Row) => c.name).filter(Boolean).join(" & ");
  const { error } = await sb.from("documents").insert({ id, doc_key: key, job_id: d.job_id, asset_id: hex, name: `Change order #${d.co_seq} (signed) - ${d.title}`.slice(0, 120),
    category: "Contracts", mime_type: "application/pdf", size_bytes: bytes.length, sensitivity: "financial",
    added: new Date().toLocaleDateString("en-CA", { timeZone: CT }), sort_order: Date.now(), app: "job-tracker",
    source: { via: "buildtrack", addedBy: "BuildTrack change orders", fileName: `Change order ${d.co_seq}.pdf`,
      summary: `${d.title}. ${money(d.total_price)}${d.days_added ? `, ${d.days_added > 0 ? "+" : ""}${d.days_added} days` : ""}. Signed by ${names}.` } });
  if (error) { await sb.storage.from("documents").remove([hex]); throw error; }
  await sb.from("bt_co_docs").update({ jt_doc_id: id }).eq("id", d.id);
  return id;
}

function wrap(text: string, font: Row, size: number, width: number) {
  const out: string[] = [];
  for (const para of String(text || "").split(/\n/)) {
    let line = "";
    for (const w of para.split(/\s+/)) {
      const t = line ? line + " " + w : w;
      if (font.widthOfTextAtSize(t, size) > width && line) { out.push(line); line = w; } else line = t;
    }
    out.push(line);
  }
  return out;
}
// pdf-lib's standard fonts only know WinAnsi characters.
const safe = (s: unknown) => String(s ?? "").replace(/[“”]/g, '"').replace(/[‘’]/g, "'").replace(/[–—]/g, "-").replace(/[^\x20-\x7E\xA0-\xFF\n]/g, "");

async function makePdf(d: Row, x: Row) {
  const pdf = await PDFDocument.create();
  const font = await pdf.embedFont(StandardFonts.Helvetica), bold = await pdf.embedFont(StandardFonts.HelveticaBold);
  let page = pdf.addPage([612, 792]);
  const M = 54, W = 612 - 2 * M;
  let y = 738;
  const gray = rgb(0.36, 0.41, 0.46), ink = rgb(0.114, 0.153, 0.2);
  const text = (s: string, o: Row = {}) => { page.drawText(safe(s), { x: o.x ?? M, y, size: o.size ?? 10, font: o.bold ? bold : font, color: o.color ?? ink }); };
  const need = (h: number) => { if (y - h < 60) { page = pdf.addPage([612, 792]); y = 738; } };

  text(COMPANY, { bold: true, size: 15 }); y -= 15;
  text(COMPANY_LINE, { size: 9, color: gray }); y -= 10;
  page.drawRectangle({ x: M, y, width: W, height: 3, color: rgb(0.961, 0.718, 0) }); y -= 26;
  text(`Change Order  CO #${d.co_seq}`, { bold: true, size: 18 }); y -= 22;
  const home = [x.job?.name, [x.job?.city, x.job?.state].filter(Boolean).join(", ")].filter(Boolean).join(", ");
  text(`Home: ${home}${x.job?.subdivision ? " (" + x.job.subdivision + ")" : ""}`, { size: 11 }); y -= 15;
  text(`Customer: ${custs(d).map((c: Row) => c.name).filter(Boolean).join(" & ")}`, { size: 11 }); y -= 15;
  text(`Project manager: ${x.pm?.name || ""}`, { size: 11 }); y -= 15;
  text(`Date: ${new Date(d.sent_at || d.created_at).toLocaleDateString("en-US", { timeZone: CT, dateStyle: "long" })}`, { size: 11 }); y -= 26;

  text(d.title, { bold: true, size: 13 }); y -= 16;
  if (d.reason) { for (const l of wrap(safe(d.reason), font, 10, W)) { need(14); text(l); y -= 13; } y -= 6; }

  need(30);
  page.drawRectangle({ x: M, y: y - 6, width: W, height: 20, color: rgb(0.93, 0.93, 0.93) });
  text("Description", { bold: true, x: M + 6, size: 10 }); text("Amount", { bold: true, x: M + W - 60, size: 10 }); y -= 24;
  for (const l of d.lines || []) {
    const ls = wrap(safe(l.desc), font, 10, W - 110);
    need(ls.length * 13 + 8);
    const amt = money(l.price);
    page.drawText(amt, { x: M + W - 6 - font.widthOfTextAtSize(amt, 10), y, size: 10, font, color: ink });
    for (const s of ls) { text(s, { x: M + 6 }); y -= 13; }
    page.drawLine({ start: { x: M, y: y + 4 }, end: { x: M + W, y: y + 4 }, thickness: 0.5, color: rgb(0.85, 0.85, 0.85) }); y -= 8;
  }
  need(40); y -= 6;
  const tot = money(d.total_price);
  text("Total change to contract price", { bold: true, x: M + 6, size: 11 });
  page.drawText(tot, { x: M + W - 6 - bold.widthOfTextAtSize(tot, 11), y, size: 11, font: bold, color: ink }); y -= 16;
  text(`Change to schedule: ${d.days_added ? (d.days_added > 0 ? "+" : "") + d.days_added + " day" + (Math.abs(d.days_added) === 1 ? "" : "s") : "none"}`, { size: 10 }); y -= 22;
  for (const l of wrap("By signing, the customer and Bison Developments agree to this change to the contract price and schedule. All other terms of the contract stay the same. Each signer agreed to sign electronically.", font, 9, W)) { need(12); text(l, { size: 9, color: gray }); y -= 12; }
  y -= 14;

  const blocks = [{ role: "pm", i: 0, label: "Bison Developments - Project manager" }, ...custs(d).map((c: Row, i: number) => ({ role: "customer", i, label: "Customer" + (custs(d).length > 1 ? ` - ${c.name || ""}` : "") }))];
  for (const b of blocks) {
    const s = b.role === "pm" ? x.sigs.find((z: Row) => z.role === "pm") : custSig(x, b.i);
    need(110);
    text(b.label, { bold: true, size: 10 }); y -= 8;
    if (s) {
      try {
        const png = await pdf.embedPng(Uint8Array.from(atob(String(s.image).split(",")[1] || ""), (c) => c.charCodeAt(0)));
        const sc = Math.min(200 / png.width, 56 / png.height);
        page.drawImage(png, { x: M, y: y - 58, width: png.width * sc, height: png.height * sc });
      } catch (_) { /* keep going without the picture */ }
      y -= 64;
      page.drawLine({ start: { x: M, y }, end: { x: M + 260, y }, thickness: 0.7, color: ink }); y -= 12;
      text(`${s.name}  -  signed ${when(s.signed_at)}`, { size: 9 }); y -= 11;
      text(`IP ${s.ip || "unknown"}  -  ${clip(s.user_agent, 90)}`, { size: 7, color: gray }); y -= 20;
    } else { y -= 70; }
  }
  need(20);
  text(`Document fingerprint (SHA-256): ${d.doc_hash || ""}`, { size: 7, color: gray });
  return await pdf.save();
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const sb = admin();
  try {
    const a = await req.json().catch(() => ({}));
    const f = await find(sb, a.t);
    if (!f) return json({ code: "bad_link", message: "This link isn't working anymore. Ask Bison Developments for a new one." }, 404);
    let { d } = f; const role = f.role;
    if (d.status === "void") return json({ code: "void", message: "This change order was cancelled." }, 410);

    if (a.action === "read") return json(view(d, role, await details(sb, d), f.idx));

    if (a.action === "sign") {
      if (!((role === "pm" && d.status === "pm") || (role === "customer" && d.status === "customer")))
        return json({ message: role === "customer" && d.status === "pm" ? "The project manager hasn't signed yet." : "This change order isn't waiting on your signature." }, 409);
      const name = clip(a.name, 120), image = String(a.image || "");
      if (name.length < 2) return json({ message: "Type your full name." }, 400);
      if (!a.agree) return json({ message: "Check the box to agree to sign electronically." }, 400);
      if (!/^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(image) || image.length > 400_000 || image.length < 800) return json({ message: "Draw your signature in the box." }, 400);
      const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || req.headers.get("cf-connecting-ip") || "";
      const signer = role === "customer" ? f.idx : 0;
      const { error } = await sb.from("bt_co_signatures").insert({ co_id: d.id, role, signer, name, image, doc_hash: d.doc_hash, ip, user_agent: clip(req.headers.get("user-agent"), 300) });
      if (error) return json({ message: error.code === "23505" ? "This was already signed." : error.message }, 409);
      let next: Row = null;
      if (role === "pm") next = { status: "customer" };
      else { const x0 = await details(sb, d); if (nextCust(d, x0) < 0) next = { status: "approved", approved_at: new Date().toISOString() }; }
      if (next) {
        const { data: upd, error: e2 } = await sb.from("bt_co_docs").update({ ...next, updated_at: new Date().toISOString() }).eq("id", d.id).eq("status", d.status).select("*").single();
        if (e2) throw e2;
        d = upd;
        if (d.status === "customer") await notify(sb, d, await details(sb, d));
      } else await sb.from("bt_co_docs").update({ updated_at: new Date().toISOString() }).eq("id", d.id);
      if (d.status === "approved") {
        await sb.rpc("bt_co_apply", { p_id: d.id });
        try {
          const x = await details(sb, d);
          const bytes = await makePdf(d, x);
          await notify(sb, d, x, { pdf: bytes });
          const path = `change-orders/${d.job_id}/CO-${d.co_seq}-${d.id.slice(0, 8)}.pdf`;
          const up = await sb.storage.from("documents").upload(path, bytes, { contentType: "application/pdf", upsert: true });
          if (!up.error) await sb.from("bt_co_docs").update({ pdf_asset_id: path }).eq("id", d.id);
          d.pdf_asset_id = up.error ? null : path;
          try { d.jt_doc_id = await fileInJobTracker(sb, d, bytes); } catch (e) { console.error("job tracker", e); }
        } catch (e) { console.error("pdf", e); }
      }
      return json(view(d, role, await details(sb, d), f.idx));
    }

    if (a.action === "decline") {
      if (role !== "customer" || d.status !== "customer") return json({ message: "This change order isn't waiting on you." }, 409);
      await sb.from("bt_co_docs").update({ status: "declined", declined_at: new Date().toISOString(), declined_note: clip(a.note, 1000) || null, updated_at: new Date().toISOString() }).eq("id", d.id);
      const { data } = await sb.from("bt_co_docs").select("*").eq("id", d.id).single();
      return json(view(data, role, await details(sb, data), f.idx));
    }

    if (a.action === "notify") {
      if (!["pm", "customer"].includes(d.status)) return json({ sent: false, reason: "It isn't waiting on anyone" });
      return json(await notify(sb, d, await details(sb, d), { only: role === "customer" ? f.idx : undefined }));
    }

    if (a.action === "file") {
      if (d.status !== "approved") return json({ message: "It isn't signed by everyone yet." }, 409);
      if (d.jt_doc_id) return json({ ok: true, document_id: d.jt_doc_id, already: true });
      let bytes: Uint8Array;
      if (d.pdf_asset_id) { const { data, error } = await sb.storage.from("documents").download(d.pdf_asset_id); if (error) throw error; bytes = new Uint8Array(await data.arrayBuffer()); }
      else bytes = await makePdf(d, await details(sb, d));
      return json({ ok: true, document_id: await fileInJobTracker(sb, d, bytes) });
    }

    if (a.action === "pdf") {
      if (d.status !== "approved" || !d.pdf_asset_id) return json({ message: "The signed copy isn't ready yet." }, 409);
      const { data, error } = await sb.storage.from("documents").createSignedUrl(d.pdf_asset_id, 600, { download: `Change order CO-${d.co_seq}.pdf` });
      if (error) throw error;
      return json({ url: data.signedUrl });
    }
    return json({ message: "Unknown action" }, 400);
  } catch (e) {
    console.error(e);
    return json({ message: "Something went wrong: " + ((e as Error).message || e) }, 500);
  }
});
