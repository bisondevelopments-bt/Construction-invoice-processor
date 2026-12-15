/* BuildTrack ↔ Bison hub (Supabase project grvbeegfftueoyqxitwd).
   BuildTrack's screens speak Supabase's REST style against short table names (projects, invoices,
   budget_lines …) with a project_id column. This file:
     • signs people in with the hub's shared sign-in (the same login as the Job Tracker),
     • sends every request to the hub's bt_ tables, renaming project_id <-> job_id on the way,
     • keeps an in-memory copy (STORE) of the tables the queue and PO screens read,
     • reads invoices with Claude through the hub's jt-ai function, and keeps files in the
       shared "documents" storage bucket.
   The database decides who sees and changes what (supabase/bt.sql); the screens only follow it. */
"use strict";
const CFG = window.BT_CONFIG || {};
const SURL = CFG.url || "";
const SH = {};
const sb = window.supabase.createClient(CFG.url, CFG.anon, { auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true } });
const JOB_TRACKER_URL = "https://bisondevelopments-bt.github.io/bison-job-tracker/";

let BTDB = null, SAMPLE = null, DOWNLOADS = null, ASSETS = null;
let ME = null;                                   // the signed-in person (hub people row)
let VIEWER = { isOps: false, name: "", id: null, role: null, ready: false };
const STORE = {};
const BT_TABLES = ["projects", "cost_categories", "cost_codes", "invoices", "budget_lines", "change_orders", "inbox_queue", "purchase_orders", "vendors"];
BT_TABLES.forEach(t => STORE[t] = new Map());
const num = v => Number(v) || 0;

/* ---------- table and column names: app <-> hub ---------- */
const HUB_TABLE = { projects: "jobs", project_summary: "bt_job_summary", budget_vs_actual: "bt_budget_vs_actual", vendors: "vendors" };
const hubTable = t => HUB_TABLE[t] || ("bt_" + t);
const IS_JOBS = t => t === "projects" || t === "project_summary";
const COLS = {
  bt_invoices: "id job_id cost_code_id po_id vendor_id vendor invoice_number invoice_date due_date amount notes variance_code status payment_status paid_date invoice_group_id document_id file_asset_id queue_id source qb_id",
  bt_budget_lines: "id job_id cost_code_id budgeted_amount original_amount notes",
  bt_change_orders: "id job_id cost_code_id co_number description original_amount change_amount new_amount approved_by approved_date signer_name signed_at signature_file signed_by_staff",
  bt_purchase_orders: "id po_number job_id kind vendor_id vendor cost_code_id reason lines amount status requested_by notes source split_job_ids assigned_to",
  bt_inbox_queue: "id status channel received_at source file_asset_id file_name file_type submitted_by vendor invoice_number po_ref invoice_date due_date amount job_id cost_code_id line_items notes confidence reason po_id invoice_id decided_by decided_at reject_reason filed_at filed_by paid_by cleared_at",
  bt_cost_categories: "id code name sort_order active",
  bt_cost_codes: "id category_id code name active",
};
Object.keys(COLS).forEach(k => COLS[k] = new Set(COLS[k].split(" ")));
const DATE_COLS = new Set(["invoice_date", "due_date", "paid_date", "approved_date"]);
const STAGE_TO_STATUS = { lead: "on_hold", under_contract: "active", active: "active", closed: "completed", archived: "completed" };

function colToHub(table, c) {
  if (c === "project_id") return "job_id";
  if (IS_JOBS(table)) { if (c === "address") return "name"; if (c === "status") return "stage"; }
  if (table === "budget_vs_actual" && c === "project") return "job";
  return c;
}
// hub row -> what the screens expect
function rowFromHub(table, r) {
  if (!r) return r;
  const o = { ...r };
  if ("job_id" in o) { o.project_id = o.job_id; }
  if (IS_JOBS(table)) {
    o.address = r.name; o.status = STAGE_TO_STATUS[r.stage] || "active";
    o.start_date = r.expected_start; o.target_close_date = r.closing_date;
    o.buyer_name = r.subdivision || ""; o.lot_number = r.home_type === "mfg" || /manuf/i.test(r.home_type || "") ? "Manufactured" : r.home_type ? "Site-built" : "";
    o.is_test = /\btest\b/i.test(r.name || "");
    o.pm_name = PEOPLE.get(r.pm_id)?.name || "";
  }
  if (table === "budget_vs_actual") o.project = r.job;
  if (table === "inbox_queue") {
    o.file = r.file_asset_id ? { asset_id: r.file_asset_id, name: r.file_name, content_type: r.file_type } : null;
    o.source = { ...(r.source || {}), channel: r.channel };
    o.created_at = r.created_at;
  }
  return o;
}
// screen row -> hub columns (drops anything the hub table doesn't have)
function rowToHub(table, r) {
  const ht = hubTable(table), allow = COLS[ht];
  const o = {};
  for (const [k, v] of Object.entries(r || {})) {
    if (table === "inbox_queue" && k === "file") { if (v) { o.file_asset_id = v.asset_id; o.file_name = v.name; o.file_type = v.content_type; } continue; }
    if (table === "inbox_queue" && k === "source") { const { channel, ...rest } = v || {}; o.source = rest; if (channel && !r.channel) o.channel = channel === "practice" ? "upload" : channel; continue; }
    const hk = colToHub(table, k);
    if (allow && !allow.has(hk)) continue;
    o[hk] = (v === "" && (DATE_COLS.has(hk) || hk.endsWith("_id"))) ? null : v;
  }
  if (allow && allow.has("vendor_id") && o.vendor && !o.vendor_id) { const v = vendorByName(o.vendor); if (v) o.vendor_id = v.id; }
  if (table === "invoices" && o.source && typeof o.source !== "string") o.source = "manual";
  if (table === "invoices" && o.source === "inbox_queue") o.source = "inbox";
  return o;
}

/* ---------- vendors: the hub's shared master list ---------- */
const vKey = s => String(s || "").trim().toLowerCase().replace(/\s+/g, " ");
function vendorByName(name) {
  const k = vKey(name); if (!k) return null;
  // the company name, or another name it goes by (e.g. its name in QuickBooks), kept in extra.aliases
  for (const v of (STORE.vendors || new Map()).values()) if (vKey(v.company) === k || (v.extra?.aliases || []).some(a => vKey(a) === k)) return v;
  return null;
}
async function addVendor(company) {
  const name = String(company || "").trim(); if (!name) throw new Error("Type the vendor's name first.");
  const have = vendorByName(name); if (have) return have;
  const { data, error } = await sb.from("vendors").insert({ company: name }).select().single();
  if (error) throw new Error(/row-level security/i.test(error.message) ? "You don't have permission to add vendors." : error.message);
  STORE.vendors.set(String(data.id), data);
  return data;
}

/* ---------- REST calls in the old style, sent to the hub ---------- */
async function token() { const { data } = await sb.auth.getSession(); return data.session?.access_token || CFG.anon; }
function btResponse(status, body) {
  return { ok: status < 300, status, statusText: status < 300 ? "OK" : "Error", json: async () => body, text: async () => body == null ? "" : JSON.stringify(body) };
}
function rewriteUrl(url) {
  const u = new URL(url);
  const table = decodeURIComponent(u.pathname.replace(/^\/rest\/v1\//, ""));
  const out = new URLSearchParams();
  let select = null;
  u.searchParams.forEach((v, k) => {
    if (k === "select") { select = v; return; }
    if (k === "order") { out.set("order", v.split(",").map(s => { const [c, ...rest] = s.split("."); return [colToHub(table, c), ...rest].join("."); }).join(",")); return; }
    if (k === "on_conflict") { out.set("on_conflict", v.split(",").map(c => colToHub(table, c)).join(",")); return; }
    if (k === "limit" || k === "offset") { out.set(k, v); return; }
    if (IS_JOBS(table) && k === "status") {
      const want = v.replace(/^eq\./, "");
      const stages = Object.entries(STAGE_TO_STATUS).filter(([, s]) => s === want).map(([st]) => st);
      out.append("stage", "in.(" + (stages.join(",") || "none") + ")"); return;
    }
    out.append(colToHub(table, k), v);
  });
  out.set("select", "*");
  return { table, hub: hubTable(table), qs: out.toString(), select };
}
function pick(rows, select) {
  if (!select || select === "*") return rows;
  const cols = select.split(",").map(s => s.trim()).filter(Boolean);
  return rows.map(r => { const o = {}; cols.forEach(c => o[c] = r[c] === undefined ? null : r[c]); return o; });
}
async function sbFetch(url, opts = {}) {
  try {
    await btReady;
    const method = (opts.method || "GET").toUpperCase();
    const q = rewriteUrl(url);
    if (method !== "GET" && IS_JOBS(q.table)) throw new Error("Homes are set up in the Job Tracker. Open it to add or change a home.");
    const headers = { apikey: CFG.anon, Authorization: "Bearer " + await token(), "Content-Type": "application/json" };
    const prefer = (opts.headers && (opts.headers.Prefer || opts.headers.prefer)) || "";
    if (prefer) headers.Prefer = prefer;
    let body = opts.body;
    if (body && method !== "GET") {
      const b = JSON.parse(body);
      body = JSON.stringify(Array.isArray(b) ? b.map(r => rowToHub(q.table, r)) : rowToHub(q.table, b));
    }
    const r = await fetch(`${SURL}/rest/v1/${q.hub}?${q.qs}`, { method, headers, body: method === "GET" ? undefined : body });
    const txt = await r.text();
    let data = null; try { data = txt ? JSON.parse(txt) : null; } catch (_) { data = txt; }
    if (!r.ok) {
      const msg = data && data.message ? data.message : `HTTP ${r.status}`;
      const nice = /row-level security|permission denied/i.test(msg) ? "You don't have permission to change this. Ask Operations if you should." : msg;
      return btResponse(r.status, { message: nice });
    }
    if (method !== "GET") btReload(q.table);
    const rows = Array.isArray(data) ? data.map(x => rowFromHub(q.table, x)) : data;
    return btResponse(r.status, method === "GET" ? pick(rows || [], q.select) : rows);
  } catch (e) {
    console.error("BuildTrack data error:", e);
    return btResponse(400, { message: e.message });
  }
}
async function sbGet(path) {
  const r = await sbFetch(`${SURL}/rest/v1/${path}`, { headers: SH });
  if (!r.ok) { const d = await r.json().catch(() => ({})); throw new Error(d.message || d.error || `HTTP ${r.status}`); }
  return r.json();
}
async function sbPost(table, body) {
  const r = await sbFetch(`${SURL}/rest/v1/${table}`, { method: "POST", headers: { ...SH, "Prefer": "resolution=merge-duplicates,return=representation" }, body: JSON.stringify(body) });
  const d = await r.json();
  if (!r.ok) throw new Error(d.message || d.error || `HTTP ${r.status}`);
  return d;
}

/* ---------- STORE: in-memory copy for the queue, POs and dashboard ---------- */
const PEOPLE = new Map();
async function fetchAll(hub) {
  const out = []; const page = 1000;
  for (let from = 0; ; from += page) {
    const { data, error } = await sb.from(hub).select("*").range(from, from + page - 1);
    if (error) throw new Error(error.message);
    out.push(...data); if (data.length < page) break;
  }
  return out;
}
async function loadTable(t) {
  let rows;
  if (t === "projects") rows = (await fetchAll("jobs")).filter(j => j.stage !== "lead");
  else rows = await fetchAll(hubTable(t));
  const m = new Map(); rows.forEach(r => m.set(String(r.id), rowFromHub(t, r)));
  STORE[t] = m;
  try { window.btOnChange && window.btOnChange(t); } catch (e) { console.warn(e); }
}
const reloadTimers = {};
function btReload(t) { clearTimeout(reloadTimers[t]); reloadTimers[t] = setTimeout(() => loadTable(t).catch(e => console.warn("reload", t, e)), 150); }
async function btWrite(table, row) {
  const { data, error } = await sb.from(hubTable(table)).upsert(rowToHub(table, row)).select().single();
  if (error) throw new Error(/row-level security/i.test(error.message) ? "You don't have permission to change this." : error.message);
  const back = rowFromHub(table, data);
  STORE[table].set(String(back.id), back);
  try { window.btOnChange && window.btOnChange(table); } catch (_) {}
  return back;
}
async function btDelete(table, id) {
  const { error } = await sb.from(hubTable(table)).delete().eq("id", id);
  if (error) throw new Error(error.message);
  STORE[table].delete(String(id));
}

/* ---------- files: shared "documents" bucket ---------- */
ASSETS = {
  async upload(file, folder) {
    const ext = (file.name || "").split(".").pop().toLowerCase().replace(/[^a-z0-9]/g, "") || "bin";
    const id = "bt/" + (folder ? folder.replace(/[^a-z0-9-]/gi, "") + "/" : "") + crypto.randomUUID() + "." + ext;
    const { error } = await sb.storage.from("documents").upload(id, file, { contentType: file.type || undefined, upsert: false });
    if (error) throw new Error(error.message);
    return { id, url: null, sizeBytes: file.size, contentType: file.type };
  },
};
async function btFileUrl(id) {
  const { data, error } = await sb.storage.from("documents").createSignedUrl(id, 900);
  if (error) throw new Error(error.message);
  return data.signedUrl;
}

/* ---------- Claude, through the hub's jt-ai function ---------- */
const b64 = blob => new Promise((res, rej) => { const r = new FileReader(); r.onload = () => res(String(r.result).split(",")[1] || ""); r.onerror = () => rej(r.error); r.readAsDataURL(blob); });
SAMPLE = Object.assign(async (input, opts = {}) => {
  const msgs = typeof input === "string" ? [{ role: "user", content: input }] : input.map(m => ({ role: m.role, content: String(m.content) }));
  if (opts.images) {
    const imgs = await Promise.all(Array.from(opts.images).slice(0, 5).map(async b => ({ media_type: b.type || "image/jpeg", data: await b64(b) })));
    for (let i = msgs.length - 1; i >= 0; i--) if (msgs[i].role === "user") { msgs[i].images = imgs; break; }
  }
  const { data, error } = await sb.functions.invoke("jt-ai", { body: { messages: msgs, tier: opts.modelTier || "default", json: !!opts.json } });
  if (error) { let info = {}; try { info = await error.context.json(); } catch (_) {} const e = new Error(info.message || error.message); e.code = info.code || "unavailable"; throw e; }
  return { text: data.text || "", truncated: data.stop === "truncated" };
}, { limits: async () => ({ images: true }) });

/* ---------- downloads: an ordinary browser download ---------- */
DOWNLOADS = {
  async save({ filename, data }) {
    const blob = data instanceof Blob ? data : new Blob([data], { type: filename.endsWith(".csv") ? "text/csv" : "application/octet-stream" });
    const a = document.createElement("a"); a.href = URL.createObjectURL(blob); a.download = filename;
    document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(a.href), 4000);
    return { status: "saved" };
  },
};

/* ---------- sign-in ---------- */
const LOGIN_CSS = `<style>
#bt-login{position:fixed;inset:0;z-index:9999;display:grid;place-items:center;background:#1D2733;font:16px/1.45 "Barlow",system-ui,-apple-system,sans-serif;padding:16px;overflow:auto}
#bt-login form{background:#fff;color:#1D2733;border-radius:12px;padding:28px 24px;width:min(380px,100%);display:grid;gap:14px;box-shadow:0 20px 50px rgba(0,0,0,.35)}
#bt-login .b{display:flex;align-items:center;gap:10px;font:700 24px "Barlow Semi Condensed","Barlow",system-ui,sans-serif}
#bt-login .m{width:32px;height:32px;background:#F5B700;border-radius:5px;display:grid;place-items:center;font-size:19px}
#bt-login label{display:grid;gap:4px;font-size:14px;font-weight:600;color:#5C6975}
#bt-login input{font:inherit;padding:10px 12px;border:1px solid #D2D8D5;border-radius:6px;color:#1D2733;background:#fff;min-height:44px;width:100%;color-scheme:light}
#bt-login button{font:inherit;font-weight:700;border:0;border-radius:6px;padding:11px;background:#F5B700;color:#1D2733;min-height:44px;cursor:pointer}
#bt-login .link{background:none;color:#2F5F8A;font-weight:600;padding:4px;min-height:0}
#bt-login .msg{font-size:14px;color:#B83227;min-height:1em;margin:0}
#bt-login .msg.ok{color:#2E7D4F}
#bt-login p.sub{margin:0;color:#5C6975;font-size:14px}
</style>`;
const whenBody = f => document.body ? f() : document.addEventListener("DOMContentLoaded", f, { once: true });
function loginScreen(msg, ok) { whenBody(() => showLogin(msg, ok)); }
function showLogin(msg, ok) {
  let el = document.getElementById("bt-login");
  if (!el) { el = document.createElement("div"); el.id = "bt-login"; document.body.appendChild(el); }
  el.innerHTML = LOGIN_CSS + `<form novalidate>
    <div class="b"><span class="m">B</span>BuildTrack</div>
    <p class="sub">Sign in with your Bison login, the same one you use for the Job Tracker.</p>
    <label>Email<input id="bt-email" type="email" autocomplete="username" required></label>
    <label>Password<input id="bt-pass" type="password" autocomplete="current-password" required></label>
    <p class="msg${ok ? " ok" : ""}" role="status"></p>
    <button type="submit">Sign in</button>
    <button type="button" class="link" id="bt-forgot">Forgot your password?</button>
  </form>`;
  el.querySelector(".msg").textContent = msg || "";
  el.querySelector("form").onsubmit = async e => {
    e.preventDefault();
    const email = el.querySelector("#bt-email").value.trim();
    el.querySelector(".msg").textContent = "Signing in…"; el.querySelector(".msg").className = "msg ok";
    const { error } = await sb.auth.signInWithPassword({ email, password: el.querySelector("#bt-pass").value });
    if (error) { el.querySelector(".msg").className = "msg"; el.querySelector(".msg").textContent = /invalid/i.test(error.message) ? "That email and password don't match." : error.message; }
  };
  el.querySelector("#bt-forgot").onclick = async () => {
    const email = el.querySelector("#bt-email").value.trim();
    if (!email) { el.querySelector(".msg").textContent = "Type your email first."; return; }
    await sb.auth.resetPasswordForEmail(email, { redirectTo: JOB_TRACKER_URL });
    el.querySelector(".msg").className = "msg ok";
    el.querySelector(".msg").textContent = "Check your email for a link to set a new password.";
  };
  setTimeout(() => el.querySelector("#bt-email")?.focus(), 50);
}
function noAccessScreen(text) { whenBody(() => showNoAccess(text)); }
function showNoAccess(text) {
  let el = document.getElementById("bt-login");
  if (!el) { el = document.createElement("div"); el.id = "bt-login"; document.body.appendChild(el); }
  el.innerHTML = LOGIN_CSS + `<form><div class="b"><span class="m">B</span>BuildTrack</div><p class="sub"></p><button type="button" id="bt-out">Sign out</button></form>`;
  el.querySelector(".sub").textContent = text;
  el.querySelector("#bt-out").onclick = () => sb.auth.signOut();
}
async function btSignOut() { await sb.auth.signOut(); location.reload(); }

let readyResolve, readyReject;
const btReady = new Promise((res, rej) => { readyResolve = res; readyReject = rej; });
btReady.catch(() => {});
let started = false;
async function start(session) {
  if (started) return; started = true;
  try {
    const { data: me, error } = await sb.rpc("hub_me");
    if (error || !me || !me.id) { started = false; noAccessScreen("Your login isn't on the Bison team list yet. Ask an admin to add you on the Job Tracker's People page."); return; }
    ME = me;
    VIEWER = { isOps: ["admin", "accounting"].includes(me.role), name: me.name || "", id: me.id, role: me.role, ready: true };
    document.getElementById("bt-login")?.remove();
    const ppl = await fetchAll("people"); ppl.forEach(p => PEOPLE.set(p.id, p));
    BTDB = sb;
    await Promise.all(BT_TABLES.map(t => loadTable(t).catch(e => { console.warn("load", t, e); })));
    readyResolve();
  } catch (e) { readyReject(e); }
}
sb.auth.onAuthStateChange((ev, session) => {
  if (session && (ev === "SIGNED_IN" || ev === "INITIAL_SESSION" || ev === "TOKEN_REFRESHED")) start(session);
  if (ev === "SIGNED_OUT") { started = false; loginScreen(); }
});
sb.auth.getSession().then(({ data }) => { if (data.session) start(data.session); else loginScreen(); });
// Keep the copy fresh while the page is open.
setInterval(() => { if (!document.hidden && ME) BT_TABLES.forEach(t => btReload(t)); }, 60000);
document.addEventListener("visibilitychange", () => { if (!document.hidden && ME) BT_TABLES.forEach(t => btReload(t)); });
