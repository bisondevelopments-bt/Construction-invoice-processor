// Customer billing: pull each custom home's costs, and every home's hours, from QuickBooks (read-only) into bt_bill_costs.
// Rows keep their id between refreshes so what has been invoiced stays tied to its cost. Pay rates are never read or saved.
import { admin, connection, qbo } from "./qbo.ts";
import { all } from "./billsync.ts";
import { hoursOf, matchHome, mergeRows, rowsFromTxn, timeRow } from "./jobcosts-core.js";

const FROM = "2025-01-01";

export async function customers() {
  const c = await connection();
  if (!c) throw Object.assign(new Error("QuickBooks isn't connected yet."), { code: "not_connected" });
  return (await all(c, "Customer", "Active = true")).map((x: any) => ({ id: String(x.Id), name: x.FullyQualifiedName || x.DisplayName }))
    .sort((a: any, b: any) => a.name.localeCompare(b.name));
}

export async function syncCosts() {
  const c = await connection();
  if (!c) throw Object.assign(new Error("QuickBooks isn't connected yet."), { code: "not_connected" });
  const sb = admin();
  const must = (r: any) => { if (r.error) throw new Error(r.error.message); return r.data || []; };
  const [customIds, jobs, links, codes] = await Promise.all([
    sb.rpc("bt_custom_jobs").then(must), sb.from("jobs").select("id,name").then(must),
    sb.from("bt_bill_homes").select("job_id,qb_customer_id").then(must), sb.from("bt_cost_codes").select("id,code").then(must),
  ]);
  const custom = new Set<string>(customIds.map((x: any) => typeof x === "string" ? x : x.bt_custom_jobs));
  const codeBy = new Map<string, string>(codes.map((x: any) => [x.code, x.id]));
  const homeOf = matchHome(await all(c, "Customer", "Active in (true, false)"), jobs, links);

  const incoming: any[] = [];
  let noHome = 0;
  if (custom.size) for (const type of ["Bill", "VendorCredit", "Purchase"]) {
    for (const t of await all(c, type, `TxnDate >= '${FROM}'`)) incoming.push(...rowsFromTxn(type, t, homeOf, custom, codeBy));
  }
  let timeOk = true; const times: any[] = [];
  try { times.push(...await all(c, "TimeActivity", `TxnDate >= '${FROM}'`)); } catch (e) { timeOk = false; console.error("time", e); }
  for (const t of times) { const r = timeRow(t, homeOf, codeBy); if (r) incoming.push(r); else if (hoursOf(t) > 0) noHome++; }

  const have: any[] = [];
  for (let from = 0; ; from += 1000) {
    const d = must(await sb.from("bt_bill_costs").select("id,job_id,kind,txn_type,txn_id,amount,cost_code_id,code_set,skip,skip_set,skip_why,gone").order("id").range(from, from + 999));
    have.push(...d); if (d.length < 1000) break;
  }
  const { rows, gone } = mergeRows(incoming, have, custom, timeOk);
  const at = new Date().toISOString();
  for (let i = 0; i < rows.length; i += 400) must(await sb.from("bt_bill_costs").upsert(rows.slice(i, i + 400).map((r: any) => ({ ...r, synced_at: at })), { onConflict: "id" }));
  for (let i = 0; i < gone.length; i += 100) must(await sb.from("bt_bill_costs").update({ gone: true }).in("id", gone.slice(i, i + 100)));

  // Everyone who may need a billing rate: employees, whoever logged time, and subs paid by the hour. Names only.
  const names = new Map<string, string>();
  const put = (n: unknown) => { const s = String(n || "").trim(); if (s) names.set(s.toLowerCase(), s); };
  try { (await all(c, "Employee", "Active = true")).forEach((e: any) => put(e.DisplayName)); } catch (e) { console.error("employees", e); }
  rows.filter((r: any) => r.kind === "hours" || r.skip_why === "Pay for hours").forEach((r: any) => put(r.name));
  if (names.size) must(await sb.from("bt_bill_people").upsert([...names].map(([person_key, name]) => ({ person_key, name })), { onConflict: "person_key", ignoreDuplicates: true }));
  await sb.from("bt_ap_settings").update({ bill_costs_at: at }).eq("id", "main");

  const costs = rows.filter((r: any) => r.kind === "cost"), hrs = rows.filter((r: any) => r.kind === "hours");
  const total = Math.round(hrs.reduce((s: number, r: any) => s + r.hours, 0) * 100) / 100;
  let message = `Loaded ${costs.length} costs for ${new Set(costs.map((r: any) => r.job_id)).size} custom homes. `;
  message += !timeOk ? "QuickBooks didn't return its time entries." : times.length ? `${total} hours on ${new Set(hrs.map((r: any) => r.job_id)).size} homes.` : "No time entries in QuickBooks yet.";
  if (noHome) message += ` ${noHome} time entries aren't tied to one of our homes in QuickBooks.`;
  const missing = jobs.filter((j: any) => custom.has(j.id) && !costs.some((r: any) => r.job_id === j.id)).map((j: any) => j.name);
  if (missing.length) message += ` Nothing found in QuickBooks for: ${missing.join(", ")}.`;
  return { ok: true, message, costs: costs.length, hours: total, no_home: noHome };
}
