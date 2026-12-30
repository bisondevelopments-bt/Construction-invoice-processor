// BuildTrack ↔ QuickBooks, for Operations and accounting (read-only except invoice_send):
//   status      is QuickBooks connected, and to which company
//   connect     a link to QuickBooks' approval page
//   sync        refresh Bill pay with every open bill and vendor credit (and its job) from QuickBooks
//   costs       refresh customer billing: custom homes' costs and every home's hours
//   customers   QuickBooks customer names, to link a home by hand
//   invoice_check, invoice_send   an approved customer invoice: who it goes to, then create it in QuickBooks
//   review_send a customer invoice as a PDF to the home's PM to look over (Notifications + home documents)
//   disconnect  forget the connection (and tell QuickBooks)
import { admin, CLIENT_ID, cors, json, REDIRECT, requirePerson } from "../_shared/qbo.ts";
import { syncBills } from "../_shared/billsync.ts";
import { customers, syncCosts } from "../_shared/jobcosts.ts";
import { checkInvoice, nextInvoiceNumber, pushInvoice, syncPaid } from "../_shared/invoicepush.ts";
import { sendForReview } from "../_shared/invoicereview.ts";
import { checkBill, pushBill } from "../_shared/billpush.ts";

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
      try { return json(await syncBills(me.id, "quickbooks")); }
      catch (e) { const err = e as any; return json({ code: err.code, message: String(err.message || e) }, err.code === "not_connected" ? 400 : 500); }
    }

    if (a.action === "costs" || a.action === "customers") {
      try { 
        if (a.action === "customers") return json({ customers: await customers() });
        await syncPaid().catch((e) => console.error("paid", e));
        return json(await syncCosts());
      }
      catch (e) { const err = e as any; return json({ code: err.code, message: String(err.message || e) }, err.code === "not_connected" ? 400 : 500); }
    }

    if (a.action === "invoice_number") {
      try { return json(await nextInvoiceNumber()); } catch (e) { return json({ message: String((e as any).message || e) }, 400); }
    }
    if (a.action === "invoice_check" || a.action === "invoice_send") {
      try { return json(a.action === "invoice_check" ? await checkInvoice(String(a.id)) : await pushInvoice(String(a.id), me.id, String(a.number || ""))); }
      catch (e) { return json({ message: String((e as any).message || e) }, 400); }
    }

    if (a.action === "bill_check" || a.action === "bill_send") {
      try { return json(a.action === "bill_check" ? await checkBill(String(a.id)) : await pushBill(String(a.id), me.id, a.account ? String(a.account) : undefined)); }
      catch (e) { return json({ message: String((e as any).message || e) }, 400); }
    }

    if (a.action === "review_send") {
      try { return json(await sendForReview(String(a.id), me)); } catch (e) { return json({ message: String((e as any).message || e) }, 400); }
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
