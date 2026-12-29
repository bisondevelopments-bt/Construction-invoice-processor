// The rules behind jobcosts.ts, with no network calls, so they can be tested on their own.
const r2 = (n) => Math.round(Number(n) * 100) / 100;
const words = (s) => String(s || "").toLowerCase().replace(/[^a-z0-9]+/g, " ").trim();

// QuickBooks customer id -> home id. A hand-picked link wins; then street number + first street word; then the parent's home (sub-jobs, projects).
export function matchHome(customers, jobs, links) {
  const by = new Map(customers.map((c) => [String(c.Id), c]));
  const linked = new Map(links.filter((l) => l.qb_customer_id).map((l) => [String(l.qb_customer_id), l.job_id]));
  const homes = jobs.filter((j) => !/\btest\b/i.test(j.name || "")).map((j) => { const m = words(j.name).match(/^([1-9]\d*) ([a-z]+)/); return m && { id: j.id, re: new RegExp(`(^| )${m[1]} ${m[2]}`) }; }).filter(Boolean);
  const cache = new Map();
  const find = (id, depth = 0) => {
    id = String(id || ""); if (!id || depth > 5) return null;
    if (cache.has(id)) return cache.get(id);
    const c = by.get(id);
    const own = linked.get(id) || (c && homes.find((h) => h.re.test(words(c.DisplayName || c.FullyQualifiedName)))?.id) || null;
    const v = own || (c && c.ParentRef ? find(c.ParentRef.value, depth + 1) : null);
    cache.set(id, v); return v;
  };
  return (id) => find(id);
}
const codeOf = (item, codeBy) => { const m = String(item || "").split(":").pop().trim().match(/^(\d{4})\b/); return (m && codeBy.get(m[1])) || null; };

// Money that isn't the customer's cost of building, or that is billed another way: left off to start with, can be put back by hand.
function why(memo, account, billable) {
  if (billable === "HasBeenBilled") return "Already invoiced in QuickBooks";
  if (/^\s*hours\b/i.test(memo || "")) return "Pay for hours";
  if (/income|prepayment|loan|interest|closing cost|property acquisition|commission|construction in progress|\bcip\b/i.test(account || "")) return "Not a building cost";
  return null;
}
export function rowsFromTxn(type, t, homeOf, custom, codeBy) {
  const sign = type === "VendorCredit" || (type === "Purchase" && t.Credit) ? -1 : 1;
  const out = [];
  for (const l of t.Line || []) {
    const d = l.ItemBasedExpenseLineDetail || l.AccountBasedExpenseLineDetail; if (!d) continue;
    const job = homeOf(d.CustomerRef && d.CustomerRef.value); if (!job || !custom.has(job)) continue;
    const amount = r2(sign * Number(l.Amount || 0)); if (!amount) continue;
    const item = d.ItemRef?.name || null, account = d.AccountRef?.name || null, memo = l.Description || t.PrivateNote || null;
    const w = why(memo, account, d.BillableStatus);
    out.push({ id: `${type}:${t.Id}:${l.Id}`, job_id: job, kind: "cost", txn_type: type === "VendorCredit" ? "Vendor credit" : type === "Purchase" ? (t.PaymentType === "CreditCard" ? "Card" : "Check / expense") : "Bill",
      txn_id: `${type}:${t.Id}`, txn_date: t.TxnDate, doc_num: t.DocNumber || null, name: (t.VendorRef || t.EntityRef)?.name || null, item, account,
      memo: memo && String(memo).slice(0, 300), amount, hours: null, cost_code_id: codeOf(item, codeBy), skip: !!w, skip_why: w });
  }
  return out;
}
export function hoursOf(t) {
  let h = Number(t.Hours || 0) + Number(t.Minutes || 0) / 60;
  if (!h && t.StartTime && t.EndTime) h = (Date.parse(t.EndTime) - Date.parse(t.StartTime)) / 3600000 - Number(t.BreakHours || 0) - Number(t.BreakMinutes || 0) / 60;
  return h > 0 ? r2(h) : 0;
}
export function timeRow(t, homeOf, codeBy) {
  const job = homeOf(t.CustomerRef?.value), hours = hoursOf(t), name = (t.EmployeeRef || t.VendorRef)?.name;
  if (!job || !hours || !name) return null;
  const w = t.BillableStatus === "HasBeenBilled" ? "Already invoiced in QuickBooks" : null;
  return { id: `TimeActivity:${t.Id}:0`, job_id: job, kind: "hours", txn_type: "Time", txn_id: `TimeActivity:${t.Id}`, txn_date: t.TxnDate, doc_num: null, name: name.trim(), item: t.ItemRef?.name || null, account: null,
    memo: t.Description ? String(t.Description).slice(0, 300) : null, amount: 0, hours, cost_code_id: codeOf(t.ItemRef?.name, codeBy), skip: !!w, skip_why: w };
}
// Keep ids and hand choices. If QuickBooks renumbered a line when a bill was edited, the same amount on the same bill keeps its old id.
export function mergeRows(incoming, have, custom, timeOk) {
  const inIds = new Set(incoming.map((r) => r.id)), old = new Map(have.map((h) => [h.id, h]));
  const spare = have.filter((h) => !inIds.has(h.id)), used = new Set();
  const rows = incoming.map((r) => {
    let h = old.get(r.id);
    if (!h) { h = spare.find((s) => !used.has(s.id) && s.txn_id === r.txn_id && Number(s.amount) === r.amount && s.kind === r.kind); if (h) used.add(h.id); }
    const o = { ...r, id: h ? h.id : r.id, gone: false, code_set: !!h?.code_set, skip_set: !!h?.skip_set };
    if (h?.code_set) o.cost_code_id = h.cost_code_id;
    if (h?.skip_set) { o.skip = h.skip; o.skip_why = h.skip_why; }
    return o;
  });
  const keep = new Set(rows.map((r) => r.id));
  const gone = have.filter((h) => !keep.has(h.id) && !h.gone && !String(h.id).startsWith("test:") && (h.kind === "hours" ? timeOk : custom.has(h.job_id))).map((h) => h.id);
  return { rows, gone };
}
