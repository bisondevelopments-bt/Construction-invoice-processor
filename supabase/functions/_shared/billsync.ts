// Pull every open bill and vendor credit from QuickBooks (read-only) and refresh BuildTrack's Bill pay list.
// Used by Run report (bt-qbo) and the weekday-morning refresh (bt-qbo-cron). Mirrors the page's own import.
import { admin, connection, qbo } from "./qbo.ts";

const today = () => new Date().toLocaleDateString("en-CA", { timeZone: "America/Chicago" });
const days = (a: string, b: string) => Math.round((Date.parse(b) - Date.parse(a)) / 86400000);
const fmt = (n: number) => (n < 0 ? "-$" : "$") + Math.abs(n).toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });

export async function all(c: any, entity: string, where: string) {
  const out: any[] = [];
  for (let start = 1; ; start += 1000) {
    const q = `select * from ${entity}${where ? " where " + where : ""} startposition ${start} maxresults 1000`;
    const rows = (await qbo(c, "/query?query=" + encodeURIComponent(q)))?.QueryResponse?.[entity] || [];
    out.push(...rows);
    if (rows.length < 1000) return out;
  }
}
async function open(c: any, entity: string) {
  let rows: any[];
  try { rows = await all(c, entity, "Balance > '0'"); } catch (_) { rows = await all(c, entity, ""); }
  return rows.filter((r) => Number(r.Balance) > 0);
}
function job(lines: any[] = []) {
  const by = new Map<string, number>();
  for (const l of lines) {
    const n = (l.AccountBasedExpenseLineDetail || l.ItemBasedExpenseLineDetail)?.CustomerRef?.name;
    if (n) by.set(n, (by.get(n) || 0) + Math.abs(Number(l.Amount) || 0));
  }
  return [...by.entries()].sort((a, b) => b[1] - a[1])[0]?.[0] || null;
}
function apTotal(rep: any): number | null {
  const find = (rows: any[]): any => { for (const r of rows || []) { if (r.group === "GrandTotal") return r; const x = find(r.Rows?.Row); if (x) return x; } };
  const v = find(rep?.Rows?.Row)?.Summary?.ColData?.at(-1)?.value;
  return v != null && v !== "" ? Number(v) : null;
}

// Same rules as the page's apMatchJob: house number + street, or street words + lot number.
const norm = (x: unknown) => String(x || "").toLowerCase().replace(/[^a-z0-9#()\s-]/g, " ").replace(/\s+/g, " ").trim();
const lotOf = (x: string) => { const m = x.match(/lot\s*-?\s*#?\s*(\d+)/) || x.match(/\((\d+)\)\s*$/) || x.match(/#\s*(\d+)\s*$/); return m ? m[1] : null; };
function matcher(jobs: { id: string; name: string }[]) {
  const homes = jobs.filter((j) => !/\btest\b/i.test(j.name || ""));
  return (customer: string | null) => {
    if (!customer || /overhead/i.test(customer)) return null;
    const c = norm(customer.split(":").pop()); const cLot = lotOf(c);
    let best: string | null = null;
    for (const p of homes) {
      const raw = norm(p.name); const name = raw.replace(/\(.*?\)/g, " ").replace(/\s+/g, " ").trim();
      const m = name.match(/^(\d+)\s+([a-z]+)/);
      if (m && m[1] !== "0") { if (c.includes(m[1] + " " + m[2])) return p.id; continue; }
      const words = name.replace(/^0\s+/, "").split(" ").filter((w) => /^[a-z]+$/.test(w) && !["lot", "hwy", "highway", "rd", "road", "ln", "lane"].includes(w)).slice(0, 2);
      if (!words.length || !words.every((w) => c.includes(w))) continue;
      const pLot = lotOf(raw);
      if (pLot && pLot !== cLot) continue;
      if (!pLot && cLot && homes.some((q) => q !== p && lotOf(norm(q.name)) === cLot && words.every((w) => norm(q.name).includes(w)))) continue;
      best = best || p.id;
    }
    return best;
  };
}

export async function syncBills(personId: string | null, source: string) {
  const c = await connection();
  if (!c) throw Object.assign(new Error("QuickBooks isn't connected yet."), { code: "not_connected" });
  const sb = admin();
  const day = today();
  const [bills, credits, aging] = await Promise.all([
    open(c, "Bill"), open(c, "VendorCredit"),
    qbo(c, "/reports/AgedPayables?report_date=" + day).catch(() => null),
  ]);
  const items = [
    ...bills.map((b) => ({ txn_type: "Bill", num: b.DocNumber || null, txn_date: b.TxnDate, due_date: b.DueDate || null,
      vendor: (b.VendorRef?.name || "").trim(), open_balance: Math.round(Number(b.Balance) * 100) / 100,
      past_due: b.DueDate ? days(b.DueDate, day) : null, customer: job(b.Line) })),
    ...credits.map((v) => ({ txn_type: "Vendor Credit", num: v.DocNumber || null, txn_date: v.TxnDate, due_date: null,
      vendor: (v.VendorRef?.name || "").trim(), open_balance: -Math.round(Number(v.Balance) * 100) / 100, past_due: null, customer: job(v.Line) })),
  ].filter((r) => r.vendor && r.txn_date <= day); // future-dated bills aren't on QuickBooks' own report yet either
  if (!items.length) throw new Error("QuickBooks returned no open bills, so the list was left as it was.");

  const [{ data: vendors }, { data: jobs }] = await Promise.all([sb.from("vendors").select("id,company,extra"), sb.from("jobs").select("id,name")]);
  const vKey = (s: unknown) => String(s || "").trim().toLowerCase().replace(/\s+/g, " ");
  const vmap = new Map<string, string>();
  for (const v of (vendors || []) as any[]) { vmap.set(vKey(v.company), v.id); for (const a of v.extra?.aliases || []) vmap.set(vKey(a), v.id); }
  const match = matcher((jobs || []) as any);
  const seen = new Set<string>(); const rows: any[] = [];
  for (const b of items) {
    let key = [b.txn_type, b.num || "", b.txn_date || "", b.vendor].join("|").toLowerCase();
    while (seen.has(key)) key += "+";
    seen.add(key);
    rows.push({ ...b, qb_key: key, vendor_id: vmap.get(vKey(b.vendor)) || null, job_id: match(b.customer), last_report: day });
  }
  for (let i = 0; i < rows.length; i += 400) {
    const { error } = await sb.from("bt_ap_bills").upsert(rows.slice(i, i + 400), { onConflict: "qb_key" });
    if (error) throw error;
  }
  const existing: any[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await sb.from("bt_ap_bills").select("id,qb_key,status").order("id").range(from, from + 999);
    if (error) throw error;
    existing.push(...(data || []));
    if (!data || data.length < 1000) break;
  }
  const gone = existing.filter((b: any) => !seen.has(b.qb_key) && b.status !== "cleared").map((b: any) => b.id);
  for (let i = 0; i < gone.length; i += 200) await sb.from("bt_ap_bills").update({ status: "cleared", to_pay: false }).in("id", gone.slice(i, i + 200));
  const back = existing.filter((b: any) => seen.has(b.qb_key) && b.status === "cleared").map((b: any) => b.id);
  if (back.length) await sb.from("bt_ap_bills").update({ status: "open" }).in("id", back);
  await sb.from("bt_ap_settings").upsert({ id: "main", report_date: day, report_rows: rows.length, report_by: personId, report_source: source, refreshed_at: new Date().toISOString() });
  await sb.from("bt_qbo_conn").update({ last_sync_at: new Date().toISOString() }).eq("id", "main");
  let paid = 0;
  try { paid = await syncPayments(c, sb, vmap, vKey); } catch (e) { console.error("payments", e); }
  try { await sb.rpc("bt_refresh_cert_tasks"); } catch (e) { console.error("cert tasks", e); }

  const total = rows.reduce((s, r) => s + r.open_balance, 0);
  const qboTotal = aging ? apTotal(aging) : null;
  const withJob = rows.filter((r) => r.customer).length;
  let message = `Loaded ${rows.length} open bills from ${new Set(rows.map((r) => r.vendor)).size} vendors straight from QuickBooks. ${withJob} of ${rows.length} have a job in QuickBooks.` +
    (gone.length ? ` ${gone.length} no longer open in QuickBooks were taken off the list.` : "");
  const mismatch = qboTotal != null && Math.abs(total - qboTotal) > 0.01;
  if (paid) message += ` ${paid} vendor payments on record.`;
  if (mismatch) message += ` Check: these add up to ${fmt(total)} but QuickBooks' A/P aging says ${fmt(qboTotal!)}.`;
  return { ok: !mismatch, message, rows: rows.length, total, qbo_total: qboTotal };
}

// Every payment to a vendor since tracking began (bt_ap_settings.pay_track_from), read-only from QuickBooks.
async function syncPayments(c: any, sb: any, vmap: Map<string, string>, vKey: (s: unknown) => string) {
  // the last 12 months (or from an earlier date if one is set)
  const { data: set } = await sb.from("bt_ap_settings").select("pay_history_from").eq("id", "main").maybeSingle();
  const year = new Date(); year.setFullYear(year.getFullYear() - 1);
  const from = set?.pay_history_from || year.toLocaleDateString("en-CA", { timeZone: "America/Chicago" });
  const where = `TxnDate >= '${from}'`;
  const [bps, purchases] = await Promise.all([all(c, "BillPayment", where), all(c, "Purchase", where)]);
  const rows: any[] = [];
  for (const p of bps) {
    const vendor = (p.VendorRef?.name || "").trim();
    if (!vendor) continue;
    rows.push({ qb_key: "BillPayment|" + p.Id, vendor, pay_date: p.TxnDate, amount: Number(p.TotalAmt) || 0,
      pay_type: p.PayType === "CreditCard" ? "Bill payment (card)" : "Bill payment (check)", num: p.DocNumber || null });
  }
  for (const p of purchases) {
    if (p.EntityRef?.type && p.EntityRef.type !== "Vendor") continue;
    const vendor = (p.EntityRef?.name || "").trim();
    if (!vendor || p.Credit) continue; // a card refund isn't a payment
    rows.push({ qb_key: "Purchase|" + p.Id, vendor, pay_date: p.TxnDate, amount: Number(p.TotalAmt) || 0,
      pay_type: p.PaymentType === "Check" ? "Check" : p.PaymentType === "CreditCard" ? "Credit card" : "Cash / bank", num: p.DocNumber || null });
  }
  for (const r of rows) r.vendor_id = vmap.get(vKey(r.vendor)) || null;
  const real = rows.filter((r) => r.amount > 0); // a voided payment shows as $0
  rows.length = 0; rows.push(...real);
  for (let i = 0; i < rows.length; i += 400) {
    const { error } = await sb.from("bt_vendor_payments").upsert(rows.slice(i, i + 400).map((r) => ({ ...r, synced_at: new Date().toISOString() })), { onConflict: "qb_key" });
    if (error) throw error;
  }
  // a payment deleted or voided in QuickBooks comes off too
  const keep = new Set(rows.map((r) => r.qb_key));
  const { data: have } = await sb.from("bt_vendor_payments").select("qb_key").gte("pay_date", from);
  const drop = (have || []).map((r: any) => r.qb_key).filter((k: string) => !keep.has(k));
  if (drop.length) await sb.from("bt_vendor_payments").delete().in("qb_key", drop);
  return rows.length;
}
