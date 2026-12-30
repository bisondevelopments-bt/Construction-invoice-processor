// Push an approved vendor invoice or receipt to QuickBooks, the way it's done by hand:
//   a vendor invoice still owed -> a Bill (a credit -> a Vendor Credit); a receipt already paid by debit/card -> an Expense;
//   a check someone wrote in the field -> a Check from the bank account.
// Each line goes on the cost code's product/service (e.g. "3304 Plumbing Package") for the home's customer:job.
// The invoice's file is attached. Nothing is sent until a person has seen the check and clicked Push.
import { admin, connection, qbo, qboPost, qboUpload } from "./qbo.ts";
import { all } from "./billsync.ts";
import { matchHome } from "./jobcosts-core.js";

const esc = (s: string) => s.replace(/\\/g, "\\\\").replace(/'/g, "\\'");
const must = (r: any) => { if (r.error) throw new Error(r.error.message); return r.data; };
const vnorm = (s: string) => String(s || "").toLowerCase().replace(/&/g, "and").replace(/\b(inc|llc|co|corp|company|ltd)\b\.?/g, "").replace(/[^a-z0-9]/g, "");
const money = (n: number) => "$" + Math.abs(Number(n) || 0).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });

async function load(queueId: string) {
  const c = await connection();
  if (!c) throw new Error("QuickBooks isn't connected yet.");
  const sb = admin();
  const q = must(await sb.from("bt_inbox_queue").select("*").eq("id", queueId).maybeSingle());
  if (!q || q.status !== "approved" || !q.invoice_id) throw new Error("Only approved invoices and receipts can be pushed. Refresh the page.");
  const first = must(await sb.from("bt_invoices").select("*").eq("id", q.invoice_id).maybeSingle());
  if (!first) throw new Error("That invoice is gone. Refresh the page.");
  const invs = first.invoice_group_id ? must(await sb.from("bt_invoices").select("*").eq("invoice_group_id", first.invoice_group_id)) : [first];
  if (invs.some((i: any) => i.qb_id)) throw new Error("This one is already in QuickBooks.");
  const check = q.paid_by === "check", receipt = q.paid_by === "debit" || check;
  const total = Math.round(invs.reduce((t: number, i: any) => t + Number(i.amount), 0) * 100) / 100;
  if (Math.abs(total) < 0.005) throw new Error("The amount is $0, so there's nothing to put in QuickBooks.");

  // Vendor: must already be in QuickBooks.
  const vendors = await all(c, "Vendor", "Active = true"), want = vnorm(first.vendor || q.vendor);
  let vhits = vendors.filter((v: any) => vnorm(v.DisplayName) === want || vnorm(v.CompanyName) === want);
  if (vhits.length !== 1 && want.length >= 4) vhits = vendors.filter((v: any) => { const n = vnorm(v.DisplayName); return n.startsWith(want) || want.startsWith(n); });
  const vendor = vhits.length === 1 ? vhits[0] : null;
  const vendorProblem = vendor ? null : vhits.length > 1
    ? `More than one QuickBooks vendor looks like "${first.vendor}": ${vhits.slice(0, 4).map((v: any) => v.DisplayName).join(", ")}. Make the vendor name in BuildTrack match one exactly.`
    : `"${first.vendor}" isn't a vendor in QuickBooks. Add it there (or fix the name in BuildTrack to match), then push again.`;

  // Each line: the cost code's product/service, on the home's customer:job.
  const [custs, jobs, links, codes, items] = await Promise.all([
    all(c, "Customer", "Active = true"), sb.from("jobs").select("id,name,street").then(must), sb.from("bt_bill_homes").select("job_id,qb_customer_id").then(must),
    sb.from("bt_cost_codes").select("id,code,name").then(must), all(c, "Item", "Active = true")]);
  const homeOf = matchHome(custs, jobs, links);
  const custFor = (jobId: string) => {
    if (!jobId || ["tools", "warranty", "admin", "administrative", "shop"].includes(String(jobId).toLowerCase())) return null;
    let hits = custs.filter((x: any) => homeOf(x.Id) === jobId && !(x.ParentRef && homeOf(x.ParentRef.value) === jobId));
    if (hits.length !== 1) { const l = links.find((l: any) => l.job_id === jobId && l.qb_customer_id); if (l) hits = custs.filter((x: any) => String(x.Id) === String(l.qb_customer_id)); }
    const home = jobs.find((j: any) => j.id === jobId);
    if (hits.length !== 1) throw new Error(`No single QuickBooks customer:job matches ${home?.name || "the home"}. Set it under the home's Customer invoices → Fee and customer.`);
    return hits[0];
  };
  const lines = invs.map((i: any) => {
    const code = codes.find((x: any) => x.id === i.cost_code_id);
    if (!code) throw new Error("Every line needs a cost code before it can go to QuickBooks.");
    const item = items.find((x: any) => x.Type !== "Category" && String(x.Name || "").startsWith(code.code + " "));
    if (!item) throw new Error(`QuickBooks has no product/service for ${code.code} ${code.name}. Add it there, then push again.`);
    const cust = custFor(i.job_id);
    return { inv: i, amount: Number(i.amount), code, item, cust };
  });
  // Receipts come out of a bank or card account, picked on each push.
  const accounts = receipt ? (await all(c, "Account", "Active = true")).filter((a: any) => a.AccountType === "Bank" || (!check && a.AccountType === "Credit Card"))
    .map((a: any) => ({ id: String(a.Id), name: a.FullyQualifiedName || a.Name, type: a.AccountType })) : [];
  const kind = check ? "Check" : receipt ? "Expense" : total < 0 ? "Vendor credit" : "Bill";
  return { c, sb, q, invs, first, receipt, total, vendor, vendorProblem, lines, accounts, kind };
}

// What will happen, shown before the person clicks Push.
export async function checkBill(queueId: string) {
  const x = await load(queueId);
  return {
    kind: x.kind, total: x.total, vendor: x.vendor?.DisplayName || null, problem: x.vendorProblem,
    number: x.first.invoice_number || "", date: x.first.invoice_date, file: !!(x.q.file_asset_id || x.first.file_asset_id),
    lines: x.lines.map((l) => ({ amount: l.amount, item: l.item.Name, customer: l.cust ? (l.cust.FullyQualifiedName || l.cust.DisplayName) : "No customer (overhead)" })),
    accounts: x.accounts,
  };
}

export async function pushBill(queueId: string, personId: string, accountId?: string) {
  const x = await load(queueId);
  if (!x.vendor) throw new Error(x.vendorProblem || "Vendor not found in QuickBooks.");
  const acct = x.receipt ? x.accounts.find((a) => a.id === String(accountId || "")) : null;
  if (x.receipt && !acct) throw new Error(x.kind === "Check" ? "Pick the bank account the check came out of." : "Pick the bank or card account it was paid from.");
  const ids = x.invs.map((i: any) => i.id), sb = x.sb, c = x.c;
  // One sender at a time.
  const stale = new Date(Date.now() - 180_000).toISOString();
  const got = must(await sb.from("bt_invoices").update({ qb_pushing_at: new Date().toISOString() }).eq("id", x.first.id).is("qb_id", null)
    .or(`qb_pushing_at.is.null,qb_pushing_at.lt.${stale}`).select("id"));
  if (!got.length) throw new Error("It's already being pushed, or it changed. Refresh the page.");
  const marker = "BuildTrack " + queueId;
  const sign = x.kind === "Vendor credit" ? -1 : 1, credit = x.receipt && x.total < 0;
  try {
    const line = (l: any) => ({
      DetailType: "ItemBasedExpenseLineDetail", Amount: Math.round(Math.abs(l.amount) * 100) / 100,
      Description: [l.code.code + " " + l.code.name, l.inv.notes].filter(Boolean).join(" · ").slice(0, 4000),
      ItemBasedExpenseLineDetail: { ItemRef: { value: String(l.item.Id) }, Qty: 1, UnitPrice: Math.round(Math.abs(l.amount) * 100) / 100, ...(l.cust ? { CustomerRef: { value: String(l.cust.Id) }, BillableStatus: "NotBillable" } : {}) },
    });
    if (x.lines.some((l) => Math.sign(l.amount) * sign < 0 && !x.receipt)) throw new Error("This one mixes charges and credits. Push the credit separately.");
    const entity = x.receipt ? "Purchase" : x.kind === "Vendor credit" ? "VendorCredit" : "Bill";
    // A repeat of the same push is caught by QuickBooks' request id; a bill with the same number from the same vendor stops us.
    let made: any = null;
    if (!x.receipt && x.first.invoice_number) {
      const same = (await all(c, entity, `DocNumber = '${esc(x.first.invoice_number)}'`)).filter((b: any) => String(b.VendorRef?.value) === String(x.vendor.Id));
      if (same.length) throw new Error(`QuickBooks already has ${entity === "Bill" ? "a bill" : "a vendor credit"} #${x.first.invoice_number} from ${x.vendor.DisplayName}. Check it there instead of pushing again.`);
    }
    if (!made) {
      const base: any = { TxnDate: x.first.invoice_date || undefined, PrivateNote: marker, Line: x.lines.map(line) };
      if (x.first.invoice_number) base.DocNumber = String(x.first.invoice_number).slice(0, 21);
      const body = x.receipt
        ? { ...base, PaymentType: x.kind === "Check" ? "Check" : acct!.type === "Credit Card" ? "CreditCard" : "Cash", AccountRef: { value: acct!.id }, EntityRef: { type: "Vendor", value: String(x.vendor.Id) }, ...(credit ? { Credit: true } : {}) }
        : { ...base, VendorRef: { value: String(x.vendor.Id) }, ...(x.first.due_date && entity === "Bill" ? { DueDate: x.first.due_date } : {}) };
      made = (await qboPost(c, `/${entity.toLowerCase()}?requestid=bt-${queueId}`, body))[entity];
    }
    if (!made?.Id) throw new Error("QuickBooks didn't confirm it. Check QuickBooks before trying again.");
    must(await sb.from("bt_invoices").update({ qb_id: String(made.Id), qb_kind: entity, qb_pushed_at: new Date().toISOString(), qb_pushed_by: personId, qb_pushing_at: null }).in("id", ids));
    // Attach the invoice or receipt file, like attaching it by hand.
    let att = "";
    const asset = x.q.file_asset_id || x.first.file_asset_id;
    if (asset) {
      try {
        const dl = await sb.storage.from("documents").download(asset);
        if (dl.error || !dl.data) throw new Error(dl.error?.message || "no file");
        const type = dl.data.type || x.q.file_type || "application/pdf";
        if (!/^(application\/pdf|image\/(jpeg|png|gif|tiff))$/.test(type)) throw new Error("QuickBooks doesn't take " + type + " files");
        const name = (x.q.file_name || `${x.first.vendor || "invoice"} ${x.first.invoice_number || ""}`.trim() + (type === "application/pdf" ? ".pdf" : ".jpg")).slice(0, 100);
        await qboUpload(c, { AttachableRef: [{ EntityRef: { type: entity, value: String(made.Id) } }], FileName: name, ContentType: type }, new Uint8Array(await dl.data.arrayBuffer()), name, type);
        att = " The file is attached.";
      } catch (e) { att = ` The file couldn't be attached (${String((e as any).message || e)}); attach it in QuickBooks.`; }
    } else att = " There was no file to attach.";
    const off = Math.abs(Number(made.TotalAmt) - Math.abs(x.total)) > 0.005;
    return { ok: !off, message: `${x.kind} for ${money(x.total)} from ${x.vendor.DisplayName} is in QuickBooks.${att}` + (off ? ` Check it: QuickBooks shows $${made.TotalAmt}.` : "") };
  } catch (e) {
    await sb.from("bt_invoices").update({ qb_pushing_at: null }).eq("id", x.first.id).is("qb_id", null);
    throw e;
  }
}
