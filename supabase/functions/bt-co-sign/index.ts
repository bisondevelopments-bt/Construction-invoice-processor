// Change order signing (co-sign.html?t=<token>), no login: the link is the key. Each change order has two links,
// one for the project manager and one for the customer; the PM signs first. A link only works while the change
// order is waiting on that person, and stops working if it goes back to draft or is voided.
//   { action: "read", t }                        → what to show: the change order, who has signed, can I sign
//   { action: "sign", t, name, image, agree }    → records the drawn signature (PNG data URL) with name, time, IP, device
//   { action: "decline", t, note }               → the customer says no
//   { action: "pdf", t }                         → a short-lived link to the signed PDF (once both have signed)
// When the customer signs: status approved, the budget moves (bt_co_apply) and the signed PDF is made and kept.
import { admin, cors, json } from "../_shared/qbo.ts";
import { PDFDocument, rgb, StandardFonts } from "npm:pdf-lib@1.17.1";

// deno-lint-ignore no-explicit-any
type Row = any;
const clip = (v: unknown, n: number) => String(v ?? "").slice(0, n).trim();
const money = (n: unknown) => (Number(n) < 0 ? "-$" : "$") + Math.abs(Number(n || 0)).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const CT = "America/Chicago";
const when = (s: string) => new Date(s).toLocaleString("en-US", { timeZone: CT, dateStyle: "medium", timeStyle: "short" }) + " CT";
const COMPANY = "Bison Developments, LLC";
const COMPANY_LINE = "102 S Hartmann Dr, Suite G329, Lebanon, TN 37087";

async function find(sb: Row, t: unknown) {
  const token = String(t || "");
  if (!/^[a-f0-9]{64}$/.test(token)) return null;
  const { data: d } = await sb.from("bt_co_docs").select("*").or(`pm_token.eq.${token},cust_token.eq.${token}`).maybeSingle();
  if (!d) return null;
  return { d, role: d.pm_token === token ? "pm" : "customer" } as { d: Row; role: "pm" | "customer" };
}

async function details(sb: Row, d: Row) {
  const [{ data: job }, { data: pm }, { data: sigs }] = await Promise.all([
    sb.from("jobs").select("id,name,street,city,state,zip,subdivision").eq("id", d.job_id).maybeSingle(),
    d.pm_id ? sb.from("people").select("name").eq("id", d.pm_id).maybeSingle() : Promise.resolve({ data: null }),
    sb.from("bt_co_signatures").select("role,name,image,signed_at,ip,user_agent,doc_hash").eq("co_id", d.id),
  ]);
  return { job, pm, sigs: sigs || [] };
}

// What a signer sees: never the internal cost column.
function view(d: Row, role: string, x: Row) {
  const canSign = (role === "pm" && d.status === "pm") || (role === "customer" && d.status === "customer");
  return {
    role, status: d.status, can_sign: canSign, co: "CO #" + d.co_seq, title: d.title, reason: d.reason || "",
    home: x.job?.name || "", home_city: [x.job?.city, x.job?.state].filter(Boolean).join(", "), subdivision: x.job?.subdivision || "",
    lines: (d.lines || []).map((l: Row) => ({ desc: l.desc || "", price: Number(l.price || 0) })),
    total: Number(d.total_price || 0), days_added: d.days_added || 0,
    customer: d.customer_name || "", pm: x.pm?.name || "", sent_at: d.sent_at, approved_at: d.approved_at,
    declined_note: d.status === "declined" ? d.declined_note || "" : "",
    signatures: x.sigs.map((s: Row) => ({ role: s.role, name: s.name, signed_at: s.signed_at, image: s.image })),
    fingerprint: (d.doc_hash || "").slice(0, 16), has_pdf: !!d.pdf_asset_id,
  };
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
  text(`Customer: ${d.customer_name || ""}`, { size: 11 }); y -= 15;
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

  for (const role of ["pm", "customer"]) {
    const s = x.sigs.find((z: Row) => z.role === role);
    need(110);
    text(role === "pm" ? "Bison Developments - Project manager" : "Customer", { bold: true, size: 10 }); y -= 8;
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

    if (a.action === "read") return json(view(d, role, await details(sb, d)));

    if (a.action === "sign") {
      if (!((role === "pm" && d.status === "pm") || (role === "customer" && d.status === "customer")))
        return json({ message: role === "customer" && d.status === "pm" ? "The project manager hasn't signed yet." : "This change order isn't waiting on your signature." }, 409);
      const name = clip(a.name, 120), image = String(a.image || "");
      if (name.length < 2) return json({ message: "Type your full name." }, 400);
      if (!a.agree) return json({ message: "Check the box to agree to sign electronically." }, 400);
      if (!/^data:image\/png;base64,[A-Za-z0-9+/=]+$/.test(image) || image.length > 400_000 || image.length < 800) return json({ message: "Draw your signature in the box." }, 400);
      const ip = (req.headers.get("x-forwarded-for") || "").split(",")[0].trim() || req.headers.get("cf-connecting-ip") || "";
      const { error } = await sb.from("bt_co_signatures").insert({ co_id: d.id, role, name, image, doc_hash: d.doc_hash, ip, user_agent: clip(req.headers.get("user-agent"), 300) });
      if (error) return json({ message: error.code === "23505" ? "This was already signed." : error.message }, 409);
      const next = role === "pm" ? { status: "customer" } : { status: "approved", approved_at: new Date().toISOString() };
      const { data: upd, error: e2 } = await sb.from("bt_co_docs").update({ ...next, updated_at: new Date().toISOString() }).eq("id", d.id).eq("status", d.status).select("*").single();
      if (e2) throw e2;
      d = upd;
      if (d.status === "approved") {
        await sb.rpc("bt_co_apply", { p_id: d.id });
        try {
          const x = await details(sb, d);
          const bytes = await makePdf(d, x);
          const path = `change-orders/${d.job_id}/CO-${d.co_seq}-${d.id.slice(0, 8)}.pdf`;
          const up = await sb.storage.from("documents").upload(path, bytes, { contentType: "application/pdf", upsert: true });
          if (!up.error) await sb.from("bt_co_docs").update({ pdf_asset_id: path }).eq("id", d.id);
          d.pdf_asset_id = up.error ? null : path;
        } catch (e) { console.error("pdf", e); }
      }
      return json(view(d, role, await details(sb, d)));
    }

    if (a.action === "decline") {
      if (role !== "customer" || d.status !== "customer") return json({ message: "This change order isn't waiting on you." }, 409);
      await sb.from("bt_co_docs").update({ status: "declined", declined_at: new Date().toISOString(), declined_note: clip(a.note, 1000) || null, updated_at: new Date().toISOString() }).eq("id", d.id);
      const { data } = await sb.from("bt_co_docs").select("*").eq("id", d.id).single();
      return json(view(data, role, await details(sb, data)));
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
