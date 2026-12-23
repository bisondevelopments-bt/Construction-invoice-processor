// The weekday-morning Bill pay refresh. Called by the database's scheduler (pg_cron) with a private key,
// not by a person, so the gateway's sign-in check is off and the key is checked here instead.
import { json } from "../_shared/qbo.ts";
import { syncBills } from "../_shared/billsync.ts";
import { syncCosts } from "../_shared/jobcosts.ts";
import { syncPaid } from "../_shared/invoicepush.ts";

Deno.serve(async (req) => {
  const key = Deno.env.get("BT_CRON_KEY") || "";
  if (!key || req.headers.get("x-bt-cron") !== key) return json({ message: "Not allowed" }, 403);
  // Customer billing (custom homes' costs, and hours) refreshes too; a problem with one doesn't stop the other.
  const [bills, costs] = [await syncBills(null, "quickbooks-auto").catch((e) => ({ error: String(e?.message || e) })), await syncCosts().catch((e) => ({ error: String(e?.message || e) }))];
  await syncPaid().catch((e) => console.error("paid", e));
  return json({ bills, costs }, "error" in bills || "error" in costs ? 500 : 200);
});
