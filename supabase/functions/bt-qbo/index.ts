// BuildTrack ↔ QuickBooks (read-only), for Operations and accounting:
//   status      is QuickBooks connected, and to which company
//   connect     a link to QuickBooks' approval page
//   sync        every open bill and vendor credit, with the customer:job on its lines
//   disconnect  forget the connection (and tell QuickBooks)
import { admin, CLIENT_ID, connection, cors, json, qbo, REDIRECT, requirePerson } from "../_shared/qbo.ts";

const today = () => new Date().toLocaleDateString("en-CA", { timeZone: "America/Chicago" });
const days = (a: string, b: string) => Math.round((Date.parse(b) - Date.parse(a)) / 86400000);

async function all(c: any, entity: string, where: string) {
  const out: any[] = [];
  for (let start = 1; ; start += 1000) {
    const q = `select * from ${entity}${where ? " where " + where : ""} startposition ${start} maxresults 1000`;
    const rows = (await qbo(c, "/query?query=" + encodeURIComponent(q)))?.QueryResponse?.[entity] || [];
    out.push(...rows);
    if (rows.length < 1000) return out;
  }
}
// Open items: ask QuickBooks for balance > 0 only; if it won't filter on that, read everything and filter here.
async function open(c: any, entity: string) {
  let rows: any[];
  try { rows = await all(c, entity, "Balance > '0'"); } catch (_) { rows = await all(c, entity, ""); }
  return rows.filter((r) => Number(r.Balance) > 0);
}
// The job a bill is for: the customer on its lines (the one carrying the most money if they differ).
function job(lines: any[] = []) {
  const by = new Map<string, number>();
  for (const l of lines) {
    const d = l.AccountBasedExpenseLineDetail || l.ItemBasedExpenseLineDetail;
    const n = d?.CustomerRef?.name;
    if (n) by.set(n, (by.get(n) || 0) + Math.abs(Number(l.Amount) || 0));
  }
  return [...by.entries()].sort((a, b) => b[1] - a[1])[0]?.[0] || null;
}
function apTotal(rep: any): number | null {
  const find = (rows: any[]): any => { for (const r of rows || []) { if (r.group === "GrandTotal") return r; const x = find(r.Rows?.Row); if (x) return x; } };
  const g = find(rep?.Rows?.Row);
  const v = g?.Summary?.ColData?.at(-1)?.value;
  return v != null && v !== "" ? Number(v) : null;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const me = await requirePerson(req, ["admin", "accounting"]);
  if (!me) return json({ code: "not_granted", message: "Only Operations and accounting can use the QuickBooks connection." }, 403);
  const sb = admin();
  try {
    const a = await req.json().catch(() => ({}));

    if (a.action === "status") {
      const { data } = await sb.from("bt_qbo_conn").select("company_name,connected_at,last_sync_at,refresh_expires_at").eq("id", "main").maybeSingle();
      return json({ ready: !!CLIENT_ID, connected: !!data, ...(data || {}) });
    }

    if (a.action === "connect") {
      if (!CLIENT_ID) return json({ message: "The QuickBooks app keys aren't set up yet." }, 400);
      const state = crypto.randomUUID() + crypto.randomUUID();
      await sb.from("bt_qbo_states").delete().lt("created_at", new Date(Date.now() - 3600_000).toISOString());
      await sb.from("bt_qbo_states").insert({ state, person_id: me.id });
      const u = new URL("https://appcenter.intuit.com/connect/oauth2");
      u.search = new URLSearchParams({ client_id: CLIENT_ID, response_type: "code", scope: "com.intuit.quickbooks.accounting", redirect_uri: REDIRECT, state }).toString();
      return json({ url: u.toString() });
    }

    if (a.action === "sync") {
      const c = await connection();
      if (!c) return json({ code: "not_connected", message: "QuickBooks isn't connected yet." }, 400);
      const day = today();
      const [bills, credits, aging] = await Promise.all([
        open(c, "Bill"), open(c, "VendorCredit"),
        qbo(c, "/reports/AgedPayables?report_date=" + day).catch(() => null),
      ]);
      const rows = [
        ...bills.map((b) => ({ txn_type: "Bill", num: b.DocNumber || null, txn_date: b.TxnDate, due_date: b.DueDate || null,
          vendor: b.VendorRef?.name || "", open_balance: Number(b.Balance), past_due: b.DueDate ? days(b.DueDate, day) : null, customer: job(b.Line) })),
        ...credits.map((v) => ({ txn_type: "Vendor Credit", num: v.DocNumber || null, txn_date: v.TxnDate, due_date: null,
          vendor: v.VendorRef?.name || "", open_balance: -Number(v.Balance), past_due: null, customer: job(v.Line) })),
      ].filter((r) => r.vendor && r.txn_date <= day); // future-dated bills aren't on QuickBooks' report yet either
      await sb.from("bt_qbo_conn").update({ last_sync_at: new Date().toISOString() }).eq("id", "main");
      return json({ report_date: day, company: c.company_name, rows, qbo_total: aging ? apTotal(aging) : null });
    }

    if (a.action === "disconnect") {
      const { data: c } = await sb.from("bt_qbo_conn").select("refresh_token").eq("id", "main").maybeSingle();
      if (c) {
        await fetch("https://developer.api.intuit.com/v2/oauth2/tokens/revoke", {
          method: "POST",
          headers: { Authorization: "Basic " + btoa(CLIENT_ID + ":" + (Deno.env.get("QBO_CLIENT_SECRET") || "")), Accept: "application/json", "Content-Type": "application/json" },
          body: JSON.stringify({ token: c.refresh_token }),
        }).catch(() => null);
        await sb.from("bt_qbo_conn").delete().eq("id", "main");
      }
      return json({ ok: true });
    }
    return json({ message: "Unknown action" }, 400);
  } catch (e) {
    return json({ message: String((e as Error).message || e) }, 500);
  }
});
