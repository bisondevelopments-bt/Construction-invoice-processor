// The weekday-morning Bill pay refresh. Called by the database's scheduler (pg_cron) with a private key,
// not by a person, so the gateway's sign-in check is off and the key is checked here instead.
import { json } from "../_shared/qbo.ts";
import { syncBills } from "../_shared/billsync.ts";

Deno.serve(async (req) => {
  const key = Deno.env.get("BT_CRON_KEY") || "";
  if (!key || req.headers.get("x-bt-cron") !== key) return json({ message: "Not allowed" }, 403);
  try { return json(await syncBills(null, "quickbooks-auto")); }
  catch (e) { return json({ message: String((e as Error).message || e) }, 500); }
});
