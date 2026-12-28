// The one thing BuildTrack writes to QuickBooks: a customer invoice, after Operations approved it and a person clicked
// Send to QuickBooks. It is created as an open invoice. QuickBooks does not email it; a person does that there.
import { admin, connection, qbo, qboPost } from "./qbo.ts";
import { all } from "./billsync.ts";
import { matchHome } from "./jobcosts-core.js";
import { homeCustomer, invoiceBody, nextNumber } from "./invoicepush-core.js";

const esc = (s: string) => s.replace(/\\/g, "\\\\").replace(/'/g, "\\'");
const must = (r: any) => { if (r.error) throw new Error(r.error.message); return r.data; };

async function load(id: string) {
  const c = await connection();
  if (!c) throw Object.assign(new Error("QuickBooks isn't connected yet."), { code: "not_connected" });
  const sb = admin();
  const inv = must(await sb.from("bt_cust_invoices").select("*").eq("id", id).maybeSingle());
  if (!inv) throw new Error("That invoice is gone. Refresh the page.");
  if (inv.status === "void" || !inv.approved_at) throw new Error("Operations has to approve this invoice first.");
  if (inv.qb_invoice_id) throw new Error("This invoice is already in QuickBooks.");
  const [custs, jobs, links] = await Promise.all([all(c, "Customer", "Active = true"), sb.from("jobs").select("id,name,street").then(must), sb.from("bt_bill_homes").select("job_id,qb_customer_id").then(must)]);
  const customer = homeCustomer(custs, matchHome(custs, jobs, links), inv.job_id, links);
  return { c, sb, inv, customer, job: jobs.find((j: any) => j.id === inv.job_id) };
}
async function next(c: any, sb: any) {
  const q = await qbo(c, "/query?query=" + encodeURIComponent("select * from Invoice orderby MetaData.CreateTime desc startposition 1 maxresults 300"));
  const ours = must(await sb.from("bt_cust_invoices").select("number").neq("status", "void").order("created_at", { ascending: false }).limit(1000));
  return nextNumber((q?.QueryResponse?.Invoice || []).map((x: any) => x.DocNumber), ours.map((x: any) => x.number));
}
export async function nextInvoiceNumber() {
  const c = await connection();
  if (!c) throw new Error("QuickBooks isn't connected, so the next invoice number isn't known. Type one in.");
  const number = await next(c, admin());
  if (!number) throw new Error("Couldn't work out the next invoice number from QuickBooks. Type one in.");
  return { number };
}
// Who it will go to in QuickBooks, shown before the person confirms.
export async function checkInvoice(id: string) {
  const { c, sb, inv, customer } = await load(id);
  // Someone may have used the number in QuickBooks since this was made: offer the next one.
  const taken = (await all(c, "Invoice", `DocNumber = '${esc(inv.number)}'`)).some((x: any) => x.PrivateNote !== "BuildTrack invoice " + id);
  const number = taken ? await next(c, sb) : inv.number;
  if (!number) throw new Error(`QuickBooks already has an invoice numbered ${inv.number}. Void this one and make it again with a different number.`);
  return { number, was: taken ? inv.number : null, total: inv.total, customer: customer.FullyQualifiedName || customer.DisplayName };
}
export async function pushInvoice(id: string, personId: string, number: string) {
  const { c, sb, inv, customer, job } = await load(id);
  const lines = must(await sb.from("bt_cust_invoice_lines").select("*").eq("invoice_id", id).order("sort").order("id")).filter((l: any) => !l.part_of); // costs folded into a combined line aren't sent
  const item = (await all(c, "Item", "Name = 'Construction'")).find((x: any) => x.Active !== false && x.Type === "Service");
  if (!item) throw new Error('QuickBooks has no "Construction" service item to put the lines on.');
  if (number && number !== inv.number) {
    if (!/^\d{6}-\d+$/.test(number)) throw new Error("That invoice number doesn't look right. Refresh the page.");
    inv.number = number;
  }
  const body = invoiceBody(inv, lines, customer.Id, item.Id, job?.street || job?.name || "");

  // One sender at a time.
  const stale = new Date(Date.now() - 180_000).toISOString();
  const got = must(await sb.from("bt_cust_invoices").update({ qb_sending_at: new Date().toISOString() }).eq("id", id).is("qb_invoice_id", null).neq("status", "void").not("approved_at", "is", null)
    .or(`qb_sending_at.is.null,qb_sending_at.lt.${stale}`).select("id"));
  if (!got.length) throw new Error("It's already being sent, or it changed. Refresh the page.");
  try {
    // An earlier try may have reached QuickBooks without us hearing back: use that one. Any other invoice with this number stops us.
    const same = await all(c, "Invoice", `DocNumber = '${esc(inv.number)}'`);
    let q = same.find((x: any) => x.PrivateNote === body.PrivateNote);
    if (!q && same.length) throw new Error(`QuickBooks already has an invoice numbered ${inv.number}. Click Send to QuickBooks again to get the next number.`);
    if (!q) must(await sb.from("bt_cust_invoices").update({ number: inv.number }).eq("id", id));
    if (q) inv.number = q.DocNumber;
    if (!q) q = (await qboPost(c, "/invoice?requestid=" + id, body)).Invoice;
    if (!q?.Id) throw new Error("QuickBooks didn't confirm the invoice. Check QuickBooks before trying again.");
    must(await sb.from("bt_cust_invoices").update({ number: inv.number, qb_invoice_id: String(q.Id), qb_sent_at: new Date().toISOString(), qb_sent_by: personId, qb_sending_at: null }).eq("id", id));
    const off = Math.abs(Number(q.TotalAmt) - Number(inv.total)) > 0.005;
    return { ok: !off, message: `Invoice ${inv.number} is in QuickBooks under ${customer.DisplayName}. ` + (off ? `Check it: QuickBooks shows $${q.TotalAmt} and BuildTrack shows $${inv.total}.` : "QuickBooks hasn't emailed it to the customer; send it from there when you're ready.") };
  } catch (e) {
    await sb.from("bt_cust_invoices").update({ qb_sending_at: null }).eq("id", id).is("qb_invoice_id", null);
    throw e;
  }
}
// Paid in full in QuickBooks -> paid here. Runs with the QuickBooks refresh.
export async function syncPaid() {
  const c = await connection(); if (!c) return 0;
  const sb = admin(); let n = 0;
  const open = must(await sb.from("bt_cust_invoices").select("id,qb_invoice_id").in("status", ["approved", "sent"]).not("qb_invoice_id", "is", null));
  for (const i of open) {
    const q = (await qbo(c, "/invoice/" + i.qb_invoice_id).catch(() => null))?.Invoice;
    if (q && Number(q.TotalAmt) > 0 && Number(q.Balance) === 0) { must(await sb.from("bt_cust_invoices").update({ status: "paid" }).eq("id", i.id).neq("status", "void")); n++; }
  }
  return n;
}
