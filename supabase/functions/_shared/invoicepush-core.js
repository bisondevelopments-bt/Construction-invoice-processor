// The rules behind invoicepush.ts, with no network calls, so they can be tested on their own.
const r2 = (n) => Math.round((Number(n) + Number.EPSILON) * 100) / 100;

// The one QuickBooks customer an invoice for this home goes under. A hand-picked link wins; sub-jobs of the home's customer don't count.
export function homeCustomer(custs, homeOf, jobId, links) {
  const pick = links.find((l) => l.job_id === jobId && l.qb_customer_id);
  const hits = pick ? custs.filter((c) => String(c.Id) === String(pick.qb_customer_id)) : custs.filter((c) => homeOf(c.Id) === jobId && !(c.ParentRef && homeOf(c.ParentRef.value) === jobId));
  if (hits.length !== 1) throw new Error((hits.length ? "QuickBooks has more than one customer for this home" : "No active QuickBooks customer matches this home") + ". Pick the right one under Fee and customer.");
  return hits[0];
}
// Same layout Bison uses in QuickBooks: a $0 Progress Billing line, one line per cost (hours added up per person), then Builder Fee.
export function invoiceBody(inv, lines, customerId, itemId, address) {
  if (!(Number(inv.total) > 0)) throw new Error("QuickBooks only takes invoices above $0.");
  const out = [], line = (d, a, qty, rate) => { const s = { ItemRef: { value: String(itemId) }, TaxCodeRef: { value: "NON" } }; if (qty != null) { s.Qty = qty; s.UnitPrice = rate; } out.push({ DetailType: "SalesItemLineDetail", Amount: r2(a), Description: d, SalesItemLineDetail: s }); };
  line("Progress Billing | " + address, 0);
  const per = new Map(), rows = [];
  for (const l of lines) {
    if (l.kind !== "hours") { rows.push({ d: l.description, a: Number(l.amount) }); continue; }
    const k = l.person + "|" + l.rate; let g = per.get(k);
    if (!g) { g = { d: l.description, a: 0, h: 0, r: Number(l.rate) }; per.set(k, g); rows.push(g); }
    g.a += Number(l.amount); g.h += Number(l.hours);
  }
  for (const g of rows) {
    if (g.h == null) { line(g.d, g.a); continue; }
    const h = r2(g.h); // QuickBooks insists hours x rate equals the amount; when rounding is a penny off, the hours go in the words instead
    if (r2(h * g.r) === r2(g.a)) line(g.d, g.a, h, g.r); else line(`${g.d} (${h} hrs at $${g.r})`, g.a);
  }
  if (Number(inv.fee)) line("Builder Fee", Number(inv.fee));
  const sum = r2(out.reduce((t, l) => t + l.Amount, 0));
  if (sum !== r2(inv.total)) throw new Error("The lines don't add up to the total, so nothing was sent.");
  const b = { CustomerRef: { value: String(customerId) }, DocNumber: inv.number, TxnDate: inv.inv_date, Line: out, PrivateNote: "BuildTrack invoice " + inv.id };
  if (inv.due_date) b.DueDate = inv.due_date;
  if (inv.note) b.CustomerMemo = { value: String(inv.note).slice(0, 1000) };
  return b;
}
// Bison's invoice numbers: a six-digit start, a dash and a running count (010126-13, 010126-14 …). Follows the newest one in
// QuickBooks, so a new start typed there carries on here. qb = QuickBooks numbers, newest first; ours = BuildTrack's live numbers.
export function nextNumber(qb, ours = []) {
  const re = /^(\d{6})-(\d+)$/, last = qb.map((n) => String(n || "").trim().match(re)).find(Boolean) || ours.map((n) => String(n || "").trim().match(re)).find(Boolean);
  if (!last) return null;
  const max = [...qb, ...ours].reduce((t, n) => { const m = String(n || "").trim().match(re); return m && m[1] === last[1] ? Math.max(t, Number(m[2])) : t; }, 0);
  return last[1] + "-" + String(max + 1).padStart(Math.max(2, last[2].length), "0");
}
