// Receipt links: a project manager or field person sends a debit-card receipt from their phone, with no login.
// Their private link (receipt.html?t=<token>) is the key: bt_receipt_links ties it to one person, and Operations
// can turn it off or make a new one. Each receipt goes on the Invoice Processor queue (bt_inbox_queue) as
// channel "receipt", paid_by "debit", ready for the PM or Operations to approve like any invoice.
//   { action: "me",   t }                                   → { name, homes: [{ id, name, sub, mine }] }
//   { action: "read", t, file: base64, type }               → what Claude reads: vendor, amount, date, cost code …
//   { action: "send", t, file, type, name, job_id, note, read } → puts it on the queue
//   { action: "read_check", t, file, type }                → what Claude reads off a check: payee, amount, number, date, memo
//   { action: "check", t, file, type, payee, amount, number, date, job_ids, note } → a check written in the field, on the queue as paid by check
//   { action: "draw_me", t }                                → draw page: { name, homes, recent } (only links with draws on)
//   { action: "draw", t, job_id, amount, date, what, note } → records a draw in bt_draws
// Secrets: ANTHROPIC_API_KEY (already set for the hub), optional AI_MODEL_DEFAULT.
import { admin, cors, json } from "../_shared/qbo.ts";

// deno-lint-ignore no-explicit-any
type Row = any;
const MODEL = Deno.env.get("AI_MODEL_DEFAULT") || "claude-sonnet-5-5";
const MAX_BYTES = 9_000_000;
const PER_DAY = 60;
const TYPES = ["image/jpeg", "image/png", "image/webp", "image/gif", "application/pdf"];

const isoDate = (s: unknown) => /^\d{4}-\d{2}-\d{2}$/.test(String(s || "")) ? String(s) : null;
const money = (v: unknown) => { const n = Number(String(v ?? "").replace(/[$,\s]/g, "")); return Number.isFinite(n) && String(v ?? "").trim() !== "" ? Math.round(n * 100) / 100 : null; };
const clip = (v: unknown, n: number) => String(v ?? "").slice(0, n).trim();

async function who(sb: Row, t: unknown) {
  const token = String(t || "");
  if (!/^[a-f0-9]{64}$/.test(token)) return null;
  const { data } = await sb.from("bt_receipt_links").select("person_id,active,draws,sent_count,last_used_at,people(id,name,goes_by,active,role)").eq("token", token).maybeSingle();
  if (!data?.active || !data.people?.active) return null;
  return data;
}

async function homes(sb: Row, personId: string, withTest = false) {
  const [{ data }, recent] = await Promise.all([
    sb.from("jobs").select("id,name,subdivision,stage,pm_id,supervisor_id").not("stage", "in", "(closed,archived)"),
    recentHomes(sb, personId)]);
  return (data || []).filter((j: Row) => withTest || !/\btest\b/i.test(j.name || ""))
    .map((j: Row) => ({ id: j.id, name: j.name, sub: j.subdivision || "", mine: j.pm_id === personId || j.supervisor_id === personId,
      ...(recent.has(j.id) ? { recent: recent.get(j.id) } : {}) }))
    .sort((a: Row, b: Row) => (Number(b.mine) - Number(a.mine)) || String(a.name).localeCompare(String(b.name), undefined, { numeric: true }));
}

// The homes this person sent something for most recently (receipts, checks, POs), newest first: rank 1, 2, 3…
async function recentHomes(sb: Row, personId: string) {
  const since = new Date(Date.now() - 90 * 864e5).toISOString();
  const [q, p] = await Promise.all([
    sb.from("bt_inbox_queue").select("job_id,source,received_at").eq("submitted_by", personId).gte("received_at", since).order("received_at", { ascending: false }).limit(40),
    sb.from("bt_purchase_orders").select("job_id,split_job_ids,created_at").eq("requested_by", personId).gte("created_at", since).order("created_at", { ascending: false }).limit(40)]);
  const ev: [string, string[]][] = [
    ...(q.data || []).map((r: Row): [string, string[]] => [r.received_at, r.source?.split_homes?.length ? r.source.split_homes : [r.job_id]]),
    ...(p.data || []).map((r: Row): [string, string[]] => [r.created_at, r.split_job_ids?.length ? r.split_job_ids : [r.job_id]])];
  ev.sort((a, b) => String(b[0]).localeCompare(String(a[0])));
  const out = new Map<string, number>();
  for (const [, ids] of ev) for (const id of ids) if (id && id !== "admin" && !out.has(id) && out.size < 5) out.set(id, out.size + 1);
  return out;
}

// The POs waiting on this person (last 30 days, still open) that no receipt or invoice has been sent with yet.
async function waitingPOs(sb: Row, personId: string) {
  const since = new Date(Date.now() - 30 * 864e5).toISOString();
  // theirs: assigned to them by the office, or made by them and not handed to someone else
  const { data: pos } = await sb.from("bt_purchase_orders").select("id,po_number,vendor,reason,job_id,split_job_ids,created_at,assigned_to,requested_by")
    .or(`assigned_to.eq.${personId},and(assigned_to.is.null,requested_by.eq.${personId})`).eq("status", "open").eq("charge_account", false).gte("created_at", since)
    .order("created_at", { ascending: false }).limit(20);
  if (!pos?.length) return [];
  const ids = pos.map((p: Row) => p.id), nums = pos.map((p: Row) => p.po_number);
  const [{ data: q1 }, { data: q2 }, { data: inv }] = await Promise.all([
    sb.from("bt_inbox_queue").select("po_id").in("po_id", ids).neq("status", "rejected"),
    sb.from("bt_inbox_queue").select("po_ref").in("po_ref", nums).neq("status", "rejected"),
    sb.from("bt_invoices").select("po_id").in("po_id", ids),
  ]);
  const used = new Set([...(q1 || []).map((r: Row) => r.po_id), ...(inv || []).map((r: Row) => r.po_id)]);
  const usedNum = new Set((q2 || []).map((r: Row) => r.po_ref));
  const left = pos.filter((p: Row) => !used.has(p.id) && !usedNum.has(p.po_number));
  const jobIds = [...new Set(left.flatMap((p: Row) => (p.split_job_ids?.length ? p.split_job_ids : [p.job_id])))];
  const { data: js } = jobIds.length ? await sb.from("jobs").select("id,name").in("id", jobIds) : { data: [] };
  const nm = (id: string) => (js || []).find((j: Row) => j.id === id)?.name || "";
  return left.map((p: Row) => { const h = p.split_job_ids?.length ? p.split_job_ids : [p.job_id];
    return { po: p.po_number, vendor: p.vendor === "To be filled in" ? "" : p.vendor, reason: p.reason === "Field purchase" ? "" : (p.reason || ""), homes: h, home_names: h.map(nm).filter(Boolean), created_at: p.created_at }; });
}

function decode(file: unknown, type: unknown) {
  const t = String(type || "").toLowerCase();
  if (!TYPES.includes(t)) throw new Error("Send a photo (JPG or PNG) or a PDF.");
  const s = String(file || "").replace(/^data:[^,]*,/, "");
  if (s.length > MAX_BYTES * 1.4) throw new Error("That file is too big. Try a smaller photo.");
  const bin = atob(s); const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return { type: t, bytes, b64: s };
}

// A photo of a check someone wrote: who to, how much, the check number, date and memo.
// The memo line (bottom left) usually says which job(s) it's for: match that to the homes list.
async function readCheck(f: { type: string; b64: string }, list: Row[] = []) {
  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) throw new Error("No ANTHROPIC_API_KEY on the server.");
  const block = f.type === "application/pdf"
    ? { type: "document", source: { type: "base64", media_type: "application/pdf", data: f.b64 } }
    : { type: "image", source: { type: "base64", media_type: f.type, data: f.b64 } };
  const prompt = `This is a photo of a paper check written by Bison Developments (a home builder) to pay someone.
Return ONLY a JSON object, no markdown:
{"isCheck":true or false,"payee":"the name on the 'Pay to the order of' line, as written, or null","amount":number or null (the numeric amount in the box; if only the written-out words are readable, use those),"checkNumber":"the check number printed in the top right corner (it also appears in the MICR line at the bottom), or null","date":"YYYY-MM-DD or null","memo":"the memo / for line in the bottom left, exactly as written, or null","purpose":"what the check paid for, from the memo, leaving out the job/address part (e.g. memo 'Coley Lot 5 - framing draw' -> 'framing draw'), or null","jobIds":["id of each home below that the memo refers to"]}
The memo often names the job(s): an address, street, lot number, subdivision, or the owner's name, sometimes several separated by commas or "&". Match them to these homes (id: name · subdivision). Only include a home when the memo clearly points to it; [] if none or unsure.
${list.map((h: Row) => `${h.id}: ${h.name}${h.sub ? " · " + h.sub : ""}`).join("\n")}
Use null for anything you can't read clearly. Never guess.`;
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
    body: JSON.stringify({ model: MODEL, max_tokens: 1200, messages: [{ role: "user", content: [block, { type: "text", text: prompt }] }] }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("Claude couldn't read it: " + (j?.error?.message || r.status));
  let t = (j.content || []).filter((c: Row) => c.type === "text").map((c: Row) => c.text).join("").replace(/```json|```/g, "").trim();
  const a = t.indexOf("{"), b = t.lastIndexOf("}"); if (a >= 0 && b > a) t = t.slice(a, b + 1);
  const d = JSON.parse(t);
  const ids = new Set(list.map((h: Row) => String(h.id)));
  const jobIds = Array.isArray(d.jobIds) ? [...new Set(d.jobIds.map(String))].filter((id) => ids.has(id)).slice(0, 20) : [];
  return { jobIds, purpose: clip(d.purpose, 200) || null, isCheck: d.isCheck !== false, payee: clip(d.payee, 120) || null, amount: money(d.amount), number: clip(d.checkNumber, 20).replace(/[^0-9A-Za-z-]/g, "") || null, date: isoDate(d.date) || null, memo: clip(d.memo, 200) || null };
}

async function readWithClaude(f: { type: string; b64: string }, homeName: string | null, codes: string[]) {
  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) throw new Error("No ANTHROPIC_API_KEY on the server.");
  const block = f.type === "application/pdf"
    ? { type: "document", source: { type: "base64", media_type: "application/pdf", data: f.b64 } }
    : { type: "image", source: { type: "base64", media_type: f.type, data: f.b64 } };
  const prompt = `This is a receipt a Bison Developments crew member paid with the company debit card. Bison builds homes.${homeName ? `\nIt's for the home: ${homeName}` : ""}
Return ONLY a JSON object, no markdown:
{"isReceipt":true or false,"vendor":"only the store or company name as printed, like \"BP\" or \"Home Depot\". No notes, guesses or parentheses","receiptNumber":"string or null","date":"YYYY-MM-DD or null","totalAmount":number,
"costCode":"exactly one of: ${codes.join(" | ")} — or null","lineItems":[{"description":"string","amount":number}],
"confidence":"high | medium | low","reason":"one plain sentence on the cost code you picked and why"}`;
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "content-type": "application/json", "x-api-key": key, "anthropic-version": "2023-06-01" },
    body: JSON.stringify({ model: MODEL, max_tokens: 3000, messages: [{ role: "user", content: [block, { type: "text", text: prompt }] }] }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error("Claude couldn't read it: " + (j?.error?.message || r.status));
  let t = (j.content || []).filter((c: Row) => c.type === "text").map((c: Row) => c.text).join("").replace(/```json|```/g, "").trim();
  const a = t.indexOf("{"), b = t.lastIndexOf("}"); if (a >= 0 && b > a) t = t.slice(a, b + 1);
  return JSON.parse(t);
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const body = await req.json().catch(() => ({}));
    const sb = admin();
    const link = await who(sb, body.t);
    if (!link) return json({ error: "This receipt link doesn't work anymore. Ask the office for a new one." }, 403);
    const person = link.people;

    if (body.action === "draw_me" || body.action === "draw") {
      if (!link.draws) return json({ error: "This link isn't set up for draws. Ask the office to turn it on." }, 403);
      const recent = async () => {
        const { data } = await sb.from("bt_draws").select("id,job_id,amount,draw_date,description,created_at,jobs(name)").eq("submitted_by", person.id).is("voided_at", null)
          .order("created_at", { ascending: false }).limit(10);
        return (data || []).map((d: Row) => ({ home: d.jobs?.name || "", amount: Number(d.amount), date: d.draw_date, what: d.description }));
      };
      if (body.action === "draw_me") return json({ name: person.name, goes_by: person.goes_by || null, homes: await homes(sb, person.id), recent: await recent() });
      const amount = money(body.amount), date = isoDate(body.date), what = clip(body.what, 200), jobId = clip(body.job_id, 80);
      if (!jobId) return json({ error: "Pick the home." }, 400);
      if (amount == null || amount === 0) return json({ error: "Enter the amount drawn." }, 400);
      if (Math.abs(amount) > 5_000_000) return json({ error: "That amount looks too big. Check it." }, 400);
      if (!date) return json({ error: "Pick the date." }, 400);
      if (what.length < 2) return json({ error: "Say what was drawn." }, 400);
      const { data: job } = await sb.from("jobs").select("id,name").eq("id", jobId).maybeSingle();
      if (!job) return json({ error: "That home wasn't found." }, 400);
      const since = new Date(Date.now() - 864e5).toISOString();
      const { count } = await sb.from("bt_draws").select("id", { count: "exact", head: true }).eq("submitted_by", person.id).gte("created_at", since);
      if ((count || 0) >= 50) return json({ error: "That's a lot of draws in one day. Call the office." }, 429);
      const { error } = await sb.from("bt_draws").insert({ job_id: job.id, amount, draw_date: date, description: what, note: clip(body.note, 500) || null,
        channel: "link", submitted_by: person.id, created_by: person.id });
      if (error) throw error;
      await sb.from("bt_receipt_links").update({ last_used_at: new Date().toISOString() }).eq("person_id", person.id);
      return json({ ok: true, home: job.name, amount, date, what, recent: await recent() });
    }

    // Checks written in the field: project managers, field supervisors and Operations.
    const canCheck = ["admin", "project_manager", "field_supervisor"].includes(person.role);
    if (body.action === "me") return json({ name: person.name, goes_by: person.goes_by || null, homes: await homes(sb, person.id, body.test === true), pos: await waitingPOs(sb, person.id), can_check: canCheck });

    if (body.action === "read_check") {
      if (!canCheck) return json({ error: "Checks are sent in by project managers, field supervisors and Operations." }, 403);
      return json({ read: await readCheck(decode(body.file, body.type), await homes(sb, person.id, body.test === true)) });
    }

    // A check they wrote: who to, how much, which home, what for, and a photo of it. It goes on the invoice queue as already paid by check.
    if (body.action === "check") {
      if (!canCheck) return json({ error: "Checks are sent in by project managers, field supervisors and Operations." }, 403);
      const since = new Date(Date.now() - 864e5).toISOString();
      const { count } = await sb.from("bt_inbox_queue").select("id", { count: "exact", head: true }).eq("channel", "receipt").eq("submitted_by", person.id).gte("received_at", since);
      if ((count || 0) >= PER_DAY) return json({ error: "That's a lot for one day. Call the office." }, 429);
      const payee = clip(body.payee, 120), amount = money(body.amount), note = clip(body.note, 500), num = clip(body.number, 20).replace(/[^0-9A-Za-z-]/g, "");
      if (payee.length < 2) return json({ error: "Who was the check written to?" }, 400);
      if (amount === null || !(amount > 0)) return json({ error: "How much was the check for?" }, 400);
      if (note.length < 3) return json({ error: "Say what it was for." }, 400);
      // One or more homes; several means it's split evenly between them, like a receipt.
      const want = (Array.isArray(body.job_ids) && body.job_ids.length ? [...new Set(body.job_ids.map(String))] : [String(body.job_id || "admin")]).slice(0, 20);
      const { data: found } = await sb.from("jobs").select("id,name").in("id", want);
      const split: Row[] = want.map((id) => (found || []).find((j: Row) => j.id === id)).filter(Boolean);
      if (!split.length || split.length !== want.length) return json({ error: "Pick the projects again." }, 400);
      const job = split[0];
      const f = decode(body.file, body.type);
      const ext = f.type === "application/pdf" ? "pdf" : (f.type.split("/")[1] || "jpg").replace("jpeg", "jpg");
      const path = `bt/${crypto.randomUUID()}.${ext}`;
      const up = await sb.storage.from("documents").upload(path, f.bytes, { contentType: f.type, upsert: false });
      if (up.error) throw up.error;
      const today = isoDate(body.date) || new Date().toISOString().slice(0, 10);
      const ins = await sb.from("bt_inbox_queue").insert({
        status: "queued", channel: "receipt", paid_by: "check", submitted_by: person.id, received_at: new Date().toISOString(),
        source: { from: person.name, subject: "Check sent from a phone", via: "receipt link", what: "Check", ...(split.length > 1 ? { split_homes: split.map((j: Row) => j.id) } : {}) },
        file_asset_id: path, file_name: `check${num ? "-" + num : ""}.${ext}`, file_type: f.type,
        vendor: payee, invoice_number: num || null, invoice_date: today, amount, job_id: job.id,
        line_items: [{ description: note, amount }], confidence: "high", reason: null,
        notes: [`Check written by ${person.name}${num ? `, check #${num}` : ""}.`, job.id === "admin" ? "Shop / office (no home)." : "", split.length > 1 ? `Split evenly between ${split.length} homes: ${split.map((j: Row) => j.name).join(", ")}.` : "", `For: ${note}`].filter(Boolean).join(" "),
      }).select("id").single();
      if (ins.error) throw ins.error;
      await sb.from("bt_receipt_links").update({ last_used_at: new Date().toISOString(), sent_count: (link.sent_count || 0) + 1 }).eq("person_id", person.id);
      return json({ ok: true, id: ins.data.id, payee, amount, home: split.map((j: Row) => j.id === "admin" ? "Shop / office" : j.name).join(", "), number: num || null });
    }

    // "Generate PO": they make their own PO for a home (no amount needed), then give the number at the store.
    if (body.action === "po") {
      // Charge account: job material, or fuel (truck and equipment fuel both go to Administrative).
      const fuel = body.fuel === "truck" || body.fuel === "equipment" ? body.fuel : null;
      if (fuel) { body.job_ids = ["admin"]; body.job_id = "admin"; } // fuel isn't charged to a home
      const ids: string[] = [...new Set((Array.isArray(body.job_ids) && body.job_ids.length ? body.job_ids : [body.job_id]).filter(Boolean).map(String))].slice(0, 20);
      const job = ids[0] || "";
      if (!job) return json({ error: "Pick the home." }, 400);
      if (clip(body.reason, 300).length < 3) return json({ error: "Say what the PO is for." }, 400);
      const since = new Date(Date.now() - 864e5).toISOString();
      const { count } = await sb.from("bt_purchase_orders").select("id", { count: "exact", head: true }).eq("requested_by", person.id).eq("source", "receipt_link").gte("created_at", since);
      if ((count || 0) >= 25) return json({ error: "That's a lot of POs for one day. Call the office." }, 429);
      const amt = money(body.amount);
      const { data: num, error } = await sb.rpc("bt_receipt_po", { p_person: person.id, p_job: job, p_vendor: clip(body.vendor, 120),
        p_amount: amt && amt > 0 ? amt : 0, p_reason: clip(body.reason, 300), p_kind: body.kind === "labor" ? "labor" : "material", p_split: ids.length > 1 ? ids : null,
        p_charge: body.charge === true || !!fuel, p_fuel: fuel });
      if (error) throw error;
      const { data: js } = await sb.from("jobs").select("id,name").in("id", ids);
      const names = ids.map((id) => (js || []).find((x: Row) => x.id === id)?.name).filter(Boolean);
      return json({ ok: true, po: num, home: names.join(", ") || null, homes: ids });
    }

    const { data: codes } = await sb.from("bt_cost_codes").select("id,code,name").eq("active", true).order("code");
    const codeLabels = (codes || []).map((c: Row) => `${c.code} ${c.name}`);

    if (body.action === "read") {
      const f = decode(body.file, body.type);
      const d = await readWithClaude(f, null, codeLabels);
      const cc = (codes || []).find((c: Row) => `${c.code} ${c.name}` === d.costCode);
      return json({ ok: true, read: {
        isReceipt: d.isReceipt !== false, vendor: clip(cleanVendor(d.vendor), 120), number: clip(d.receiptNumber, 60) || null,
        date: isoDate(d.date), amount: money(d.totalAmount), cost_code_id: cc?.id || null,
        line_items: Array.isArray(d.lineItems) ? d.lineItems.slice(0, 60).map((l: Row) => ({ description: clip(l.description, 300), amount: money(l.amount) })) : [],
        confidence: ["high", "medium", "low"].includes(d.confidence) ? d.confidence : "medium", reason: clip(d.reason, 400) || null,
      } });
    }

    if (body.action === "send") {
      const since = new Date(Date.now() - 864e5).toISOString();
      const { count } = await sb.from("bt_inbox_queue").select("id", { count: "exact", head: true }).eq("channel", "receipt").eq("submitted_by", person.id).gte("received_at", since);
      if ((count || 0) >= PER_DAY) return json({ error: "That's a lot of receipts for one day. Call the office." }, 429);
      const f = decode(body.file, body.type);
      if (body.po && (!Array.isArray(body.job_ids) || body.job_ids.length <= 1)) {
        const { data: p0 } = await sb.from("bt_purchase_orders").select("split_job_ids,status").ilike("po_number", clip(body.po, 40).toUpperCase().replace(/\s+/g, "")).maybeSingle();
        if (p0 && p0.status !== "void" && Array.isArray(p0.split_job_ids) && p0.split_job_ids.length > 1) { body.job_ids = p0.split_job_ids; body.job_id = p0.split_job_ids[0]; }
      }
      let job: Row = null;
      if (!body.job_id) { // Shop / office: the Administrative bucket
        const { data } = await sb.from("jobs").select("id,name").eq("id", "admin").maybeSingle();
        job = data || null;
      } else {
        const { data } = await sb.from("jobs").select("id,name").eq("id", String(body.job_id)).maybeSingle();
        if (!data) return json({ error: "Pick the home again." }, 400);
        job = data;
      }
      // Several homes picked: the receipt goes to the first home's PM, and the queue opens it already split evenly between them.
      let split: Row[] = [];
      const ids = Array.isArray(body.job_ids) ? [...new Set(body.job_ids.map(String))].slice(0, 20) : [];
      if (ids.length > 1) {
        const { data } = await sb.from("jobs").select("id,name").in("id", ids);
        split = ids.map((id) => (data || []).find((j: Row) => j.id === id)).filter(Boolean);
        if (split.length !== ids.length) return json({ error: "Pick the homes again." }, 400);
        job = split[0];
      }
      let d: Row = body.read && typeof body.read === "object" ? body.read : null;
      if (!d) { // the read didn't finish on the phone: read it now
        // If Claude can't read it (key problem, outage), save the receipt anyway with what the person typed; the office checks it.
        try {
          const r = await readWithClaude(f, job?.name || null, codeLabels);
          d = { vendor: r.vendor, number: r.receiptNumber, date: r.date, amount: r.totalAmount, line_items: r.lineItems, confidence: r.confidence, reason: r.reason,
            cost_code_id: (codes || []).find((c: Row) => `${c.code} ${c.name}` === r.costCode)?.id || null };
        } catch (e) {
          console.error("receipt read failed", (e as Error).message);
          d = { vendor: null, number: null, date: null, amount: null, line_items: [], confidence: "low", reason: "Claude couldn't read this receipt, so it was saved with what was typed on the phone. Check the store, total and date against the photo.", cost_code_id: null };
        }
      }
      const ext = f.type === "application/pdf" ? "pdf" : (f.type.split("/")[1] || "jpg").replace("jpeg", "jpg");
      const path = `bt/${crypto.randomUUID()}.${ext}`;
      const up = await sb.storage.from("documents").upload(path, f.bytes, { contentType: f.type, upsert: false });
      if (up.error) throw up.error;
      const vendor = clip(body.vendor ?? cleanVendor(d.vendor), 120) || null;
      const amount = money(body.amount ?? d.amount);
      const note = clip(body.note, 500);
      // The PO number the office gave them (optional): link the receipt to it, and take the PO's cost code if Claude found none.
      const poRef = clip(body.po, 40).toUpperCase().replace(/\s+/g, "") || null;
      let po: Row = null;
      if (poRef) {
        const { data } = await sb.from("bt_purchase_orders").select("id,po_number,job_id,cost_code_id,status").ilike("po_number", poRef).maybeSingle();
        po = data && data.status !== "void" ? data : null;
      }
      const what = ["Fuel", "Job material", "Other"].includes(body.what) ? body.what : "";
      const notes = [`Receipt paid by debit card, sent in by ${person.name}.`, what ? `Type: ${what}.` : "", body.job_id ? "" : "Shop / office (no home).", split.length > 1 ? `Split evenly between ${split.length} homes: ${split.map((j: Row) => j.name).join(", ")}.` : "", poRef ? (po ? `PO ${po.po_number}.` : `They gave PO ${poRef}, which doesn't match a PO in BuildTrack.`) : "", note ? `Note: ${note}` : ""].filter(Boolean).join(" ");
      const ins = await sb.from("bt_inbox_queue").insert({
        status: "queued", channel: "receipt", paid_by: "debit", submitted_by: person.id, received_at: new Date().toISOString(),
        source: { from: person.name, subject: "Receipt sent from a phone", via: "receipt link", ...(what ? { what } : {}), ...(split.length > 1 ? { split_homes: split.map((j: Row) => j.id) } : {}) },
        file_asset_id: path, file_name: clip(body.name, 120) || `receipt.${ext}`, file_type: f.type,
        vendor, invoice_number: clip(d.number, 60) || null, invoice_date: isoDate(d.date) || new Date().toISOString().slice(0, 10),
        amount, job_id: job?.id || po?.job_id || null, po_ref: poRef, po_id: po?.id || null,
        cost_code_id: (codes || []).some((c: Row) => c.id === d.cost_code_id) ? d.cost_code_id : (po?.cost_code_id || null),
        line_items: Array.isArray(d.line_items) ? d.line_items.slice(0, 60).map((l: Row) => ({ description: clip(l.description, 300), amount: money(l.amount) })) : [],
        confidence: ["high", "medium", "low"].includes(d.confidence) ? d.confidence : "medium", reason: clip(d.reason, 400) || null, notes,
      }).select("id").single();
      if (ins.error) throw ins.error;
      await sb.from("bt_receipt_links").update({ last_used_at: new Date().toISOString(), sent_count: (link.sent_count || 0) + 1 }).eq("person_id", person.id);
      return json({ ok: true, id: ins.data.id, po: po?.po_number || poRef, po_found: !!po, home: split.length > 1 ? split.map((j: Row) => j.name).join(", ") : job?.name || null, vendor, amount });
    }
    return json({ error: "Unknown action" }, 400);
  } catch (e) {
    return json({ error: (e as Error).message || String(e) }, 500);
  }
});

// The store name only: drop any note the reader added in parentheses, e.g. "bp (partly hidden; fuel station)" -> "bp".
function cleanVendor(v: unknown): string {
  const t = String(v ?? "").trim(), s = t.replace(/\s*[\(\[].*$/, "").replace(/[;,:.\s]+$/, "").trim();
  return s || t;
}
