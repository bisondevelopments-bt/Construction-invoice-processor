// "Send for approval": a PDF of a customer invoice, filed with the home's documents (financial),
// and a notice in the home's PM's Notifications box with the PDF attached.
import { PDFDocument, rgb, StandardFonts } from "npm:pdf-lib@1.17.1";
import { admin } from "./qbo.ts";

// pdf-lib's standard fonts only know WinAnsi characters.
const wa = (s: unknown) => String(s ?? "").replace(/[\u2018\u2019]/g, "'").replace(/[\u201C\u201D]/g, '"').replace(/[\u2013\u2014]/g, "-").replace(/[^\x20-\x7E\xA0-\xFF]/g, "");
const money = (n: number) => "$" + (Number(n) || 0).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const day = (d: string | null) => d ? new Date(d + "T12:00:00Z").toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric", timeZone: "UTC" }) : "";

export async function invoicePdf(inv: any, lines: any[], job: any): Promise<Uint8Array> {
  const pdf = await PDFDocument.create();
  const f = await pdf.embedFont(StandardFonts.Helvetica), b = await pdf.embedFont(StandardFonts.HelveticaBold);
  const ink = rgb(0.11, 0.15, 0.2), soft = rgb(0.4, 0.45, 0.5), line = rgb(0.82, 0.85, 0.84);
  let page = pdf.addPage([612, 792]), y = 740;
  const text = (t: string, x: number, size = 11, font = f, color = ink) => page.drawText(wa(t), { x, y, size, font, color });
  const right = (t: string, xr: number, size = 11, font = f) => text(t, xr - font.widthOfTextAtSize(wa(t), size), size, font);
  const wrap = (t: string, w: number, size = 11) => { const out: string[] = []; let cur = ""; for (const word of wa(t).split(/\s+/)) { const n = cur ? cur + " " + word : word; if (f.widthOfTextAtSize(n, size) > w && cur) { out.push(cur); cur = word; } else cur = n; } if (cur) out.push(cur); return out.length ? out : [""]; };
  const need = (h: number) => { if (y - h < 60) { page = pdf.addPage([612, 792]); y = 740; } };

  text("Bison Developments, LLC", 54, 16, b);
  right("Invoice", 558, 24, b); y -= 22;
  right("No. " + inv.number, 558); y -= 15;
  right("Date " + day(inv.inv_date), 558); y -= 15;
  if (inv.due_date) { right("Due " + day(inv.due_date), 558); y -= 15; }
  if (!inv.approved_at) { y -= 4; text("DRAFT - for review, not approved", 54, 11, b, rgb(0.72, 0.2, 0.15)); y -= 10; }
  y -= 16; text("Bill to", 54, 10, b, soft); y -= 14; text(inv.customer_name || "", 54); y -= 22;
  const addr = [job.street || job.name, [job.city, job.state].filter(Boolean).join(", ")].filter(Boolean).join(", ");
  text("Progress billing", 54, 10, b, soft); y -= 14; text(addr, 54); y -= 28;

  const hide = !!inv.hide_amounts;
  text("Description", 54, 10, b); if (!hide) right("Amount", 558, 10, b); y -= 6;
  page.drawLine({ start: { x: 54, y }, end: { x: 558, y }, thickness: 1.5, color: ink }); y -= 16;
  for (const l of lines) {
    const desc = l.kind === "hours" && l.hours ? `${l.description} (${Number(l.hours).toFixed(2)} hrs at ${money(l.rate)})` : l.description;
    const rows = wrap(desc || "", hide ? 500 : 400);
    need(rows.length * 14 + 10);
    rows.forEach((r, k) => { text(r, 54); if (k === 0 && !hide) right(money(l.amount), 558); y -= 14; });
    y -= 2; page.drawLine({ start: { x: 54, y: y + 6 }, end: { x: 558, y: y + 6 }, thickness: 0.5, color: line }); y -= 8;
  }
  need(90); y -= 6;
  if (!hide) {
    text("Subtotal", 380, 11, f, soft); right(money(inv.subtotal), 558); y -= 16;
    if (Number(inv.fee)) { text(`Builder Fee (${Number(inv.fee_pct)}%)`, 380, 11, f, soft); right(money(inv.fee), 558); y -= 16; }
  }
  page.drawLine({ start: { x: 380, y: y + 8 }, end: { x: 558, y: y + 8 }, thickness: 1.5, color: ink }); y -= 8;
  text("Total due", 380, 14, b); right(money(inv.total), 558, 14, b); y -= 28;
  if (inv.note) for (const r of String(inv.note).split("\n").flatMap((p) => wrap(p, 500))) { need(16); text(r, 54, 10, f, soft); y -= 13; }
  return await pdf.save();
}

export async function sendForReview(id: string, me: { id: string; name: string }) {
  const sb = admin();
  const { data: inv } = await sb.from("bt_cust_invoices").select("*").eq("id", id).maybeSingle();
  if (!inv) throw new Error("That invoice is gone. Refresh the page.");
  if (inv.status === "void") throw new Error("That invoice is voided.");
  const { data: job } = await sb.from("jobs").select("id,name,street,city,state,pm_id").eq("id", inv.job_id).maybeSingle();
  if (!job?.pm_id) throw new Error("This home has no project manager. Set one in the Job Tracker, then send it again.");
  const { data: pm } = await sb.from("people").select("id,name,active").eq("id", job.pm_id).maybeSingle();
  if (!pm?.active) throw new Error("This home's project manager isn't active in the Job Tracker.");
  const { data: ls } = await sb.from("bt_cust_invoice_lines").select("*").eq("invoice_id", id).is("part_of", null).order("sort").order("id");
  const bytes = await invoicePdf(inv, ls || [], job);
  const name = `Invoice ${inv.number}${inv.approved_at ? "" : " (draft)"}.pdf`;
  const key = "inv-" + crypto.randomUUID().slice(0, 12), asset = `${job.id}/${key}.pdf`;
  const up = await sb.storage.from("documents").upload(asset, bytes, { contentType: "application/pdf", upsert: false });
  if (up.error) throw new Error("Couldn't save the PDF: " + up.error.message);
  const docId = `${job.id}/${key}`;
  const d = await sb.from("documents").insert({ id: docId, job_id: job.id, doc_key: key, asset_id: asset, name, category: "Invoices", mime_type: "application/pdf",
    size_bytes: bytes.length, sensitivity: "financial", added: new Date().toISOString().slice(0, 10), source: { buildtrack_invoice: id }, app: "buildtrack", created_by: me.id });
  if (d.error) throw new Error("Couldn't file the PDF: " + d.error.message);
  const n = await sb.from("notifications").insert({
    title: `Look over invoice ${inv.number} for ${job.name}`.slice(0, 200),
    detail: `${money(inv.total)} to ${inv.customer_name || "the customer"}. Open the PDF to look it over, then approve it in BuildTrack (the home's Customer invoices tab) or tell ${me.name} what to change.`,
    job_id: job.id, attachment: { document_id: docId, asset_id: asset, name, type: "application/pdf" },
    to_people: [pm.id], to_roles: [], cost: true, source: "BuildTrack", posted_by: me.id, posted_by_name: me.name });
  if (n.error) throw new Error("Couldn't send the notice: " + n.error.message);
  await sb.from("bt_cust_invoices").update({ review_sent_at: new Date().toISOString(), review_sent_to: pm.id }).eq("id", id);
  return { message: `Sent to ${pm.name} to look over. The PDF is in their Notifications and in the home's documents.` };
}
