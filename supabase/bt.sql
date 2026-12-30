-- needs-hub-version: 2026121801   (crew and sales_rep roles, hub_log_action; deploy waits for the Job Tracker to deliver it)
-- BuildTrack tables in the Bison hub (Supabase project grvbeegfftueoyqxitwd).
-- Runs AFTER the hub's own script (bison-job-tracker/supabase/sql/hub.sql). It only adds bt_ tables,
-- their rules and helper functions. It never creates or changes people, jobs, vendors or documents.
-- Safe to run again: every statement checks before it creates or replaces.
--
-- Who may do what (uses the hub's shared checks):
--   admin (Operations)  everything
--   accounting          everything in BuildTrack (owns the books)
--   project_manager     sees costs; on the jobs where they are the PM (jobs.pm_id): sets and edits
--                       budgets, approves invoices, creates and links POs, logs change orders.
--   field_supervisor    never sees costs. Can send in an invoice or receipt for a job, and see
--                       only what they sent in. It goes to that job's PM to approve.

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
-- Is the signed-in person the PM on this job? security definer so it works under the rules it serves.
create or replace function public.bt_is_job_pm(p_job text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.jobs j where j.id = p_job and j.pm_id = public.hub_person_id()
                 and public.my_role() = 'project_manager')
$$;
-- May approve, create POs or log change orders on this job.
create or replace function public.bt_can_manage_job(p_job text) returns boolean
language sql stable as $$ select public.can_edit_books() or public.bt_is_job_pm(p_job) $$;

-------------------------------------------------------------------------------
-- Cost codes (Bison's list; accounting keeps it)
-------------------------------------------------------------------------------
create table if not exists public.bt_cost_categories (
  id          text primary key,              -- e.g. cat-3100
  code        text not null unique,          -- 3100
  name        text not null,                 -- Framing
  sort_order  integer,
  active      boolean not null default true,
  created_at  timestamptz not null default now(), created_by uuid,
  updated_at  timestamptz not null default now(), updated_by uuid
);
create table if not exists public.bt_cost_codes (
  id           text primary key,             -- e.g. cc-3101
  category_id  text not null references public.bt_cost_categories (id),
  code         text not null unique,         -- 3101
  name         text not null,                -- Framing Material
  active       boolean not null default true,
  created_at   timestamptz not null default now(), created_by uuid,
  updated_at   timestamptz not null default now(), updated_by uuid
);

-------------------------------------------------------------------------------
-- Budgets: one line per job and cost code
-------------------------------------------------------------------------------
create table if not exists public.bt_budget_lines (
  id               uuid primary key default gen_random_uuid(),
  job_id           text not null references public.jobs (id) on delete cascade,
  cost_code_id     text not null references public.bt_cost_codes (id),
  budgeted_amount  numeric(12,2) not null default 0,   -- current budget, after change orders
  original_amount  numeric(12,2),                       -- as first set
  notes            text,
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid,
  unique (job_id, cost_code_id)
);

-------------------------------------------------------------------------------
-- Purchase orders. Number: street code + job number on that street + -L/-M + 3 digits,
-- counted separately for labor and material on each job (e.g. NS01-M001).
-------------------------------------------------------------------------------
create table if not exists public.bt_job_codes (
  job_id       text primary key references public.jobs (id) on delete cascade,
  street_code  text not null,      -- 2 letters, e.g. NS for Northside Landing (accounting can change it)
  street_seq   integer not null,   -- 1, 2, 3 … for each job on that street
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid,
  unique (street_code, street_seq)
);
create table if not exists public.bt_purchase_orders (
  id            uuid primary key default gen_random_uuid(),
  po_number     text not null unique,
  job_id        text not null references public.jobs (id),
  kind          text not null check (kind in ('labor','material')),
  vendor_id     text references public.vendors (id) on delete set null,
  vendor        text not null,
  cost_code_id  text references public.bt_cost_codes (id),
  reason        text not null,                       -- why it's needed
  lines         jsonb not null default '[]'::jsonb,  -- [{description, amount}]
  amount        numeric(12,2) not null check (amount >= 0),
  status        text not null default 'open' check (status in ('open','closed','void')),
  requested_by  uuid references public.people (id),  -- who asked for it (logged)
  notes         text,
  source        text not null default 'manual',      -- manual / from_invoice
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create index if not exists bt_po_job_idx on public.bt_purchase_orders (job_id);

-- The two-letter code for each street, set once by accounting (e.g. Northside Landing = NS).
create table if not exists public.bt_street_codes (
  street_key  text primary key,      -- street name only, upper case, no number or Ln/Rd/Hwy: NORTHSIDE LANDING, OAK KNOB
  code        text not null unique check (code ~ '^[A-Z]{2}$'),
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create or replace function public.bt_street_key(p_job text) returns text
language sql stable security definer set search_path = public as $$
  -- street name only: no house number, lot number, brackets or Ln/Rd/Hwy endings ("1180 Coconut Ridge (Lot 6)" -> COCONUT RIDGE)
  select trim(regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(
           upper(coalesce(nullif(j.street,''), j.name, '')),
           '\(.*?\)', ' ', 'g'), '\mLOT\s*\d+\M', ' ', 'g'), '^\s*\d+\s*', ''),
           '\m(LN|LANE|RD|ROAD|ST|STREET|DR|DRIVE|HWY|HIGHWAY|AVE|AVENUE|CT|COURT|WAY|BLVD)\M', ' ', 'g'), '[^A-Z ]|\s+', ' ', 'g'))
    from public.jobs j where j.id = p_job
$$;

-- Two letters for a street: the code set in bt_street_codes, otherwise the first letters of its
-- first two words ("Coconut Ridge" -> CR). Accounting can also override one job in bt_job_codes.
create or replace function public.bt_street_code(p_job text) returns text
language plpgsql stable security definer set search_path = public as $$
declare s text; w text[]; c text;
begin
  select code into c from public.bt_street_codes where street_key = public.bt_street_key(p_job);
  if c is not null then return c; end if;
  s := coalesce(public.bt_street_key(p_job), '');
  w := regexp_split_to_array(trim(regexp_replace(upper(s), '[^A-Z ]', '', 'g')), '\s+');
  w := array(select x from unnest(w) x where x not in ('LN','LANE','RD','ROAD','ST','STREET','DR','DRIVE','HWY','HIGHWAY','AVE','CT','WAY','LOT',''));
  if array_length(w,1) >= 2 then return left(w[1],1) || left(w[2],1); end if;
  if array_length(w,1) = 1 then return left(w[1],1) || substr(w[1], greatest(2, length(w[1])/2+1), 1); end if;
  return 'XX';
end $$;

-- Next PO number for a job and kind. Gives the job its street number the first time.
-- Hands out the next PO number for a job (no permission check: only called by the functions below).
create or replace function public.bt_po_number_for(p_job text, p_kind text) returns text
language plpgsql volatile security definer set search_path = public as $$
declare jc public.bt_job_codes; pre text; n integer; k text := case p_kind when 'labor' then 'L' else 'M' end;
begin
  perform pg_advisory_xact_lock(hashtext('bt_po_' || p_job));
  select * into jc from public.bt_job_codes where job_id = p_job;
  if not found then
    perform pg_advisory_xact_lock(hashtext('bt_street'));
    insert into public.bt_job_codes (job_id, street_code, street_seq)
      select p_job, sc, coalesce((select max(street_seq) from public.bt_job_codes where street_code = sc), 0) + 1
      from (select public.bt_street_code(p_job) sc) x
    returning * into jc;
  end if;
  pre := jc.street_code || lpad(jc.street_seq::text, 2, '0') || '-' || k;
  select coalesce(max(substring(po_number from length(pre) + 1)::integer), 0) + 1 into n
    from public.bt_purchase_orders where job_id = p_job and po_number like pre || '%';
  return pre || lpad(n::text, 3, '0');
end $$;
revoke all on function public.bt_po_number_for(text, text) from public, anon, authenticated;
create or replace function public.bt_next_po_number(p_job text, p_kind text) returns text
language plpgsql volatile security definer set search_path = public as $$
begin
  if not public.bt_can_manage_job(p_job) then raise exception 'Not allowed to create a PO on this job'; end if;
  return public.bt_po_number_for(p_job, p_kind);
end $$;

-------------------------------------------------------------------------------
-- Invoices (approved bills; what counts as spent). Feeds QuickBooks later.
-------------------------------------------------------------------------------
create table if not exists public.bt_invoices (
  id                uuid primary key default gen_random_uuid(),
  job_id            text not null references public.jobs (id),
  cost_code_id      text references public.bt_cost_codes (id),
  po_id             uuid references public.bt_purchase_orders (id) on delete set null,
  vendor_id         text references public.vendors (id) on delete set null,
  vendor            text not null,
  invoice_number    text,
  invoice_date      date,
  due_date          date,
  amount            numeric(12,2) not null,
  notes             text,
  variance_code     text,
  status            text not null default 'approved' check (status in ('approved','pending','void')),
  payment_status    text not null default 'unpaid' check (payment_status in ('unpaid','paid')),
  paid_date         date,
  invoice_group_id  uuid,                  -- one bill split across codes or jobs
  document_id       text references public.documents (id) on delete set null,
  file_asset_id     text,                  -- the invoice file in storage bucket "documents"
  queue_id          uuid,                  -- the queue item it came from
  source            text not null default 'manual',   -- manual / upload / inbox / field / import
  qb_id             text,                  -- QuickBooks bill id, once synced
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create index if not exists bt_inv_job_idx on public.bt_invoices (job_id);
create index if not exists bt_inv_po_idx on public.bt_invoices (po_id);

-------------------------------------------------------------------------------
-- Change orders (each one moves a budget line)
-------------------------------------------------------------------------------
create table if not exists public.bt_change_orders (
  id               uuid primary key default gen_random_uuid(),
  job_id           text not null references public.jobs (id),
  cost_code_id     text not null references public.bt_cost_codes (id),
  co_number        text,
  description      text not null,
  original_amount  numeric(12,2) not null,
  change_amount    numeric(12,2) not null,
  new_amount       numeric(12,2) not null,
  approved_by      text,
  approved_date    date,
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);

-------------------------------------------------------------------------------
-- Invoice queue: invoices read from the accounting inbox, uploaded, or sent in from the field,
-- waiting for the job's PM, Operations or accounting to approve.
-------------------------------------------------------------------------------
create table if not exists public.bt_inbox_queue (
  id              uuid primary key default gen_random_uuid(),
  status          text not null default 'queued' check (status in ('queued','approved','rejected')),
  channel         text not null default 'inbox' check (channel in ('inbox','upload','field')),
  received_at     timestamptz not null default now(),
  source          jsonb not null default '{}'::jsonb,   -- email from / subject / message id
  file_asset_id   text,                                 -- file in storage bucket "documents"
  file_name       text,
  file_type       text,
  submitted_by    uuid references public.people (id),   -- who sent it in (field)
  vendor          text,
  invoice_number  text,
  po_ref          text,                                 -- PO number printed on the invoice
  invoice_date    date,
  due_date        date,
  amount          numeric(12,2),
  job_id          text references public.jobs (id) on delete set null,
  cost_code_id    text references public.bt_cost_codes (id),
  line_items      jsonb not null default '[]'::jsonb,
  notes           text,
  confidence      text check (confidence in ('high','medium','low')),
  reason          text,                                 -- why Claude picked the job and code
  po_id           uuid references public.bt_purchase_orders (id) on delete set null,
  invoice_id      uuid references public.bt_invoices (id) on delete set null,
  decided_by      uuid references public.people (id),
  decided_at      timestamptz,
  reject_reason   text,
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create index if not exists bt_q_status_idx on public.bt_inbox_queue (status, received_at desc);
alter table public.bt_invoices add column if not exists file_asset_id text;
alter table public.bt_invoices drop constraint if exists bt_invoices_queue_fk;
alter table public.bt_invoices add constraint bt_invoices_queue_fk foreign key (queue_id) references public.bt_inbox_queue (id) on delete set null;


-------------------------------------------------------------------------------
-- Bill pay (Accounts Payable): open bills from QuickBooks' Unpaid Bills report, uploaded
-- weekly until QuickBooks is connected. Operations marks what to pay; accounting pays in
-- QuickBooks and marks them paid. Only Operations (admin) and accounting see these.
-------------------------------------------------------------------------------
create table if not exists public.bt_ap_bills (
  id            uuid primary key default gen_random_uuid(),
  qb_key        text not null unique,        -- type|num|date|vendor from the report (QuickBooks has no id in it)
  txn_type      text not null,               -- Bill / Vendor Credit
  num           text,
  txn_date      date,
  due_date      date,
  vendor        text not null,
  vendor_id     text references public.vendors (id) on delete set null,
  open_balance  numeric(12,2) not null,
  past_due      integer,                     -- days, as of the report
  customer      text,                        -- QuickBooks customer:job, e.g. "Overhead Expenses"
  job_id        text references public.jobs (id) on delete set null,
  to_pay        boolean not null default false,
  pay_amount    numeric(12,2),               -- defaults to the open balance
  marked_by     uuid references public.people (id),
  marked_at     timestamptz,
  paid_at       timestamptz,
  paid_by       uuid references public.people (id),
  status        text not null default 'open' check (status in ('open','paid','cleared')),  -- cleared = gone from the latest report
  last_report   date,
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create index if not exists bt_ap_status_idx on public.bt_ap_bills (status, vendor);

create table if not exists public.bt_ap_settings (
  id              text primary key default 'main',
  available_cash  numeric(12,2),
  cash_as_of      date,
  report_date     date,                      -- date of the last uploaded report
  report_rows     integer,
  report_by       uuid references public.people (id),
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
alter table public.bt_ap_settings add column if not exists report_source text;
alter table public.bt_ap_settings add column if not exists refreshed_at timestamptz;
alter table public.bt_ap_settings add column if not exists not_vendors text[] not null default '{}';

-------------------------------------------------------------------------------
-- Summaries the dashboard reads (follow each reader's own rules)
-------------------------------------------------------------------------------
create or replace view public.bt_budget_vs_actual with (security_invoker = true) as
  with b as (select job_id, cost_code_id, budgeted_amount from public.bt_budget_lines),
       a as (select job_id, cost_code_id, sum(amount) actual from public.bt_invoices where status = 'approved' and cost_code_id is not null group by 1,2),
       c as (select job_id, cost_code_id, sum(greatest(po.amount - coalesce(i.inv,0), 0)) committed
               from public.bt_purchase_orders po
               left join (select po_id, sum(amount) inv from public.bt_invoices where status = 'approved' group by 1) i on i.po_id = po.id
              where po.status = 'open' and po.cost_code_id is not null group by 1,2),
       k as (select job_id, cost_code_id from b union select job_id, cost_code_id from a union select job_id, cost_code_id from c)
  select k.job_id, j.name as job, k.cost_code_id, cc.code as cost_code, cc.name as cost_code_name,
         coalesce(b.budgeted_amount,0) budgeted, coalesce(a.actual,0) actual, coalesce(c.committed,0) committed,
         coalesce(b.budgeted_amount,0) - coalesce(a.actual,0) remaining,
         case when coalesce(b.budgeted_amount,0) > 0 then round(coalesce(a.actual,0) / b.budgeted_amount * 100, 1) end pct_spent
    from k join public.jobs j on j.id = k.job_id join public.bt_cost_codes cc on cc.id = k.cost_code_id
    left join b on b.job_id = k.job_id and b.cost_code_id = k.cost_code_id
    left join a on a.job_id = k.job_id and a.cost_code_id = k.cost_code_id
    left join c on c.job_id = k.job_id and c.cost_code_id = k.cost_code_id;

create or replace view public.bt_job_summary with (security_invoker = true) as
  select j.id, j.name, j.stage, j.subdivision, j.pm_id,
         coalesce(sum(v.budgeted),0) total_budget, coalesce(sum(v.actual),0) total_spent, coalesce(sum(v.committed),0) total_committed
    from public.jobs j left join public.bt_budget_vs_actual v on v.job_id = j.id
   where j.stage in ('under_contract','active','closed')
   group by j.id;

-- Vendor insurance: certificate of insurance (COI) and workers' comp, per vendor on the shared list.
create table if not exists public.bt_vendor_compliance (
  vendor_id     text primary key references public.vendors (id) on delete cascade,
  coi_expires   date,
  coi_link      text,            -- where the certificate is kept (Drive link or BuildTrack file)
  wc_expires    date,
  wc_exempt     boolean not null default false,   -- has a state workers' comp exemption instead
  wc_link       text,
  notes         text,
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);

-------------------------------------------------------------------------------
-- Stamps and activity log (same as the hub's tables)
-------------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['bt_cost_categories','bt_cost_codes','bt_budget_lines','bt_street_codes','bt_job_codes','bt_purchase_orders','bt_invoices','bt_change_orders','bt_inbox_queue','bt_ap_bills','bt_ap_settings','bt_vendor_compliance'] loop
    execute format('drop trigger if exists %I_stamp on public.%I', t, t);
    execute format('create trigger %I_stamp before insert or update on public.%I for each row execute function public.hub_stamp()', t, t);
    execute format('drop trigger if exists %I_created on public.%I', t, t);
    execute format('create trigger %I_created before insert on public.%I for each row execute function public.hub_stamp_created()', t, t);
    execute format('drop trigger if exists %I_log on public.%I', t, t);
    execute format('create trigger %I_log after insert or update or delete on public.%I for each row execute function public.hub_log()', t, t);
  end loop;
end $$;

-------------------------------------------------------------------------------
-- Access rules
-------------------------------------------------------------------------------
do $$
declare t text; p record;
begin
  foreach t in array array['bt_cost_categories','bt_cost_codes','bt_budget_lines','bt_street_codes','bt_job_codes','bt_purchase_orders','bt_invoices','bt_change_orders','bt_inbox_queue','bt_ap_bills','bt_ap_settings','bt_vendor_compliance'] loop
    execute format('alter table public.%I enable row level security', t);
    for p in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', p.policyname, t);
    end loop;
  end loop;
end $$;

-- Cost codes: all staff read (field supervisors pick a code when sending in a receipt); books editors keep the list
create policy bt_cat_read  on public.bt_cost_categories for select to authenticated using (public.my_role() is not null);
create policy bt_cat_write on public.bt_cost_categories for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
create policy bt_cc_read   on public.bt_cost_codes for select to authenticated using (public.my_role() is not null);
create policy bt_cc_write  on public.bt_cost_codes for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

-- Budgets: cost roles read; books editors, or the job's PM, set and change them; books editors delete
create policy bt_bl_read   on public.bt_budget_lines for select to authenticated using (public.can_see_costs());
create policy bt_bl_insert on public.bt_budget_lines for insert to authenticated with check (public.bt_can_manage_job(job_id));
create policy bt_bl_update on public.bt_budget_lines for update to authenticated using (public.bt_can_manage_job(job_id)) with check (public.bt_can_manage_job(job_id));
create policy bt_bl_delete on public.bt_budget_lines for delete to authenticated using (public.can_edit_books());

-- Street codes: staff read; books editors set them
create policy bt_sc_read  on public.bt_street_codes for select to authenticated using (public.my_role() is not null);
create policy bt_sc_write on public.bt_street_codes for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

-- Job street codes: cost roles read; books editors change (new ones are made by bt_next_po_number)
create policy bt_jc_read  on public.bt_job_codes for select to authenticated using (public.can_see_costs());
create policy bt_jc_write on public.bt_job_codes for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

-- POs: cost roles read; books editors, or the job's PM, create and change; only books editors delete
create policy bt_po_read   on public.bt_purchase_orders for select to authenticated using (public.can_see_costs());
create policy bt_po_insert on public.bt_purchase_orders for insert to authenticated with check (public.bt_can_manage_job(job_id));
create policy bt_po_update on public.bt_purchase_orders for update to authenticated using (public.bt_can_manage_job(job_id)) with check (public.bt_can_manage_job(job_id));
create policy bt_po_delete on public.bt_purchase_orders for delete to authenticated using (public.can_edit_books());

-- Invoices: cost roles read; books editors, or the job's PM (approving from the queue), add; books editors change and delete
create policy bt_inv_read   on public.bt_invoices for select to authenticated using (public.can_see_costs());
create policy bt_inv_insert on public.bt_invoices for insert to authenticated with check (public.bt_can_manage_job(job_id));
create policy bt_inv_update on public.bt_invoices for update to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
create policy bt_inv_delete on public.bt_invoices for delete to authenticated using (public.can_edit_books());

-- Change orders: cost roles read; books editors or the job's PM log them
create policy bt_co_read   on public.bt_change_orders for select to authenticated using (public.can_see_costs());
create policy bt_co_insert on public.bt_change_orders for insert to authenticated with check (public.bt_can_manage_job(job_id));
create policy bt_co_change on public.bt_change_orders for update to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
create policy bt_co_delete on public.bt_change_orders for delete to authenticated using (public.can_edit_books());

-- Queue: books editors see everything; a PM sees every open item (so nothing sits unassigned) and the decided ones on their jobs;
-- anyone sees what they sent in themselves. Anyone on staff can send one in as their own.
create policy bt_q_read on public.bt_inbox_queue for select to authenticated using (
  public.can_edit_books()
  or (public.my_role() = 'project_manager' and (status = 'queued' or job_id is null or public.bt_is_job_pm(job_id)))
  or submitted_by = public.hub_person_id());
create policy bt_q_submit on public.bt_inbox_queue for insert to authenticated with check (
  public.can_edit_books()
  or (status = 'queued' and submitted_by = public.hub_person_id() and public.my_role() is not null));
create policy bt_q_decide on public.bt_inbox_queue for update to authenticated
  using (public.can_edit_books() or (public.my_role() = 'project_manager' and (job_id is null or public.bt_is_job_pm(job_id))))
  with check (public.can_edit_books() or (job_id is not null and public.bt_is_job_pm(job_id)));
create policy bt_q_delete on public.bt_inbox_queue for delete to authenticated using (public.can_edit_books());

-- Bill pay: Operations (admin) and accounting only
create policy bt_ap_read  on public.bt_ap_bills for select to authenticated using (public.can_edit_books());
create policy bt_ap_write on public.bt_ap_bills for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
create policy bt_aps_read  on public.bt_ap_settings for select to authenticated using (public.can_edit_books());
create policy bt_aps_write on public.bt_ap_settings for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

-------------------------------------------------------------------------------
-- Starting data: Bison's cost codes (Cost Codes - October 2025) and street codes.
-- Only adds what's missing, so edits made in the app are kept.
-------------------------------------------------------------------------------
insert into public.bt_cost_categories (id, code, name, sort_order) values
  ('cat-1000', '1000', 'Permits & Fees', 1),
  ('cat-1100', '1100', 'Architectural & Engineering', 2),
  ('cat-1200', '1200', 'Preliminary Setup', 3),
  ('cat-2000', '2000', 'Footing & Foundation', 4),
  ('cat-2100', '2100', 'Site Work', 5),
  ('cat-2200', '2200', 'Concrete', 6),
  ('cat-2300', '2300', 'Utility Connections', 7),
  ('cat-3000', '3000', 'Steel', 8),
  ('cat-3100', '3100', 'Framing', 9),
  ('cat-3200', '3200', 'Roofing', 10),
  ('cat-3300', '3300', 'Plumbing', 11),
  ('cat-3400', '3400', 'Electrical', 12),
  ('cat-3500', '3500', 'HVAC', 13),
  ('cat-3600', '3600', 'Fireplace', 14),
  ('cat-4100', '4100', 'Insulation', 15),
  ('cat-4200', '4200', 'Drywall', 16),
  ('cat-4300', '4300', 'Interior Paint', 17),
  ('cat-4400', '4400', 'Cabinet Specifications', 18),
  ('cat-4600', '4600', 'Interior Trim', 19),
  ('cat-4700', '4700', 'Flooring', 20),
  ('cat-4800', '4800', 'Tile', 21),
  ('cat-4900', '4900', 'Bathroom Shower Glass', 22),
  ('cat-4910', '4910', 'Closet Shelving & Hardware', 23),
  ('cat-4920', '4920', 'Appliances', 24),
  ('cat-5100', '5100', 'Exterior Trim', 25),
  ('cat-5200', '5200', 'Exterior Paint/Stain', 26),
  ('cat-6100', '6100', 'Landscaping', 27),
  ('cat-6200', '6200', 'Cleaning', 28),
  ('cat-6300', '6300', 'Pest Control', 29),
  ('cat-6400', '6400', 'Fences', 30),
  ('cat-7000', '7000', 'Overhead Costs', 31)
on conflict (id) do nothing;
insert into public.bt_cost_codes (id, category_id, code, name) values
  ('cc-1001', 'cat-1000', '1001', 'Permits'),
  ('cc-1101', 'cat-1100', '1101', 'Blueprints'),
  ('cc-1102', 'cat-1100', '1102', 'Site Plans & Surveys'),
  ('cc-1201', 'cat-1200', '1201', 'Dumpsters'),
  ('cc-1202', 'cat-1200', '1202', 'Portable Toilets'),
  ('cc-1203', 'cat-1200', '1203', 'Job Specific Insurance'),
  ('cc-1204', 'cat-1200', '1204', 'Fuel'),
  ('cc-1205', 'cat-1200', '1205', 'Temporary Utility Bills'),
  ('cc-2001', 'cat-2000', '2001', 'Footers Material'),
  ('cc-2002', 'cat-2000', '2002', 'Footers Labor'),
  ('cc-2003', 'cat-2000', '2003', 'Concrete Blocks Material'),
  ('cc-2004', 'cat-2000', '2004', 'Concrete Block Labor'),
  ('cc-2005', 'cat-2000', '2005', 'Waterproofing/Crawlspace Prep'),
  ('cc-2006', 'cat-2000', '2006', 'Fill Piers'),
  ('cc-2007', 'cat-2000', '2007', 'Retainer Wall Install'),
  ('cc-2101', 'cat-2100', '2101', 'Preliminary Site Grading - Machine'),
  ('cc-2102', 'cat-2100', '2102', 'Preliminary Site Grading - Manual'),
  ('cc-2104', 'cat-2100', '2104', 'Finish Grading - Machine'),
  ('cc-2105', 'cat-2100', '2105', 'Finish Grading - Manual'),
  ('cc-2107', 'cat-2100', '2107', 'Installing Culvert'),
  ('cc-2108', 'cat-2100', '2108', 'Driveway Materials'),
  ('cc-2109', 'cat-2100', '2109', 'Driveway Labor - Machine'),
  ('cc-2110', 'cat-2100', '2110', 'Driveway Labor - Manual'),
  ('cc-2112', 'cat-2100', '2112', 'Asphalt'),
  ('cc-2113', 'cat-2100', '2113', 'Demolition'),
  ('cc-2115', 'cat-2100', '2115', 'Rough Grading - Machine'),
  ('cc-2116', 'cat-2100', '2116', 'Rough Grading - Manual'),
  ('cc-2201', 'cat-2200', '2201', 'Structural Slab Material'),
  ('cc-2202', 'cat-2200', '2202', 'Structural Slab Labor'),
  ('cc-2203', 'cat-2200', '2203', 'Concrete Patio/HVAC Slab Material'),
  ('cc-2204', 'cat-2200', '2204', 'Concrete Patio/HVAC Slab Labor'),
  ('cc-2205', 'cat-2200', '2205', 'Garage/Carport Slab Material'),
  ('cc-2206', 'cat-2200', '2206', 'Garage/Carport Slab Labor'),
  ('cc-2210', 'cat-2200', '2210', 'Sidewalks Material'),
  ('cc-2211', 'cat-2200', '2211', 'Sidewalks Labor'),
  ('cc-2301', 'cat-2300', '2301', 'Temporary Electric'),
  ('cc-2302', 'cat-2300', '2302', 'Water Tap Fee'),
  ('cc-2303', 'cat-2300', '2303', 'Run Water Line'),
  ('cc-2304', 'cat-2300', '2304', 'Install Septic System/Interceptor Drains'),
  ('cc-2306', 'cat-2300', '2306', 'Sewer Fees'),
  ('cc-2307', 'cat-2300', '2307', 'Sewer Lines - Excavation & Labor'),
  ('cc-2308', 'cat-2300', '2308', 'NES Fees (Pole Sets)'),
  ('cc-2309', 'cat-2300', '2309', 'Gas Service'),
  ('cc-2310', 'cat-2300', '2310', 'Other Utility Connections'),
  ('cc-3001', 'cat-3000', '3001', 'Steel'),
  ('cc-3101', 'cat-3100', '3101', 'Framing Material'),
  ('cc-3102', 'cat-3100', '3102', 'Framing Labor'),
  ('cc-3104', 'cat-3100', '3104', 'Windows'),
  ('cc-3106', 'cat-3100', '3106', 'Exterior/Garage Doors'),
  ('cc-3110', 'cat-3100', '3110', 'Deck Material'),
  ('cc-3111', 'cat-3100', '3111', 'Deck Labor'),
  ('cc-3201', 'cat-3200', '3201', 'Roofing Material'),
  ('cc-3202', 'cat-3200', '3202', 'Roofing Labor'),
  ('cc-3301', 'cat-3300', '3301', 'Plumbing Labor'),
  ('cc-3302', 'cat-3300', '3302', 'Tubs/Shower Kit'),
  ('cc-3303', 'cat-3300', '3303', 'Toilets/Water Heater'),
  ('cc-3304', 'cat-3300', '3304', 'Plumbing Package'),
  ('cc-3401', 'cat-3400', '3401', 'Electrical Install'),
  ('cc-3403', 'cat-3400', '3403', 'Lighting Package'),
  ('cc-3501', 'cat-3500', '3501', 'HVAC Material'),
  ('cc-3502', 'cat-3500', '3502', 'HVAC Labor'),
  ('cc-3601', 'cat-3600', '3601', 'Fireplace Material'),
  ('cc-3602', 'cat-3600', '3602', 'Fireplace Labor'),
  ('cc-3604', 'cat-3600', '3604', 'Masonry Material'),
  ('cc-3605', 'cat-3600', '3605', 'Masonry Labor'),
  ('cc-4101', 'cat-4100', '4101', 'Insulation Material'),
  ('cc-4103', 'cat-4100', '4103', 'Insulation Labor'),
  ('cc-4201', 'cat-4200', '4201', 'Drywall Material'),
  ('cc-4202', 'cat-4200', '4202', 'Drywall Labor - Hang & Finish'),
  ('cc-4301', 'cat-4300', '4301', 'Interior Painting Material'),
  ('cc-4302', 'cat-4300', '4302', 'Interior Painting Labor'),
  ('cc-4401', 'cat-4400', '4401', 'Cabinets'),
  ('cc-4402', 'cat-4400', '4402', 'Countertops'),
  ('cc-4403', 'cat-4400', '4403', 'Vanities'),
  ('cc-4601', 'cat-4600', '4601', 'Door/Trim Package'),
  ('cc-4602', 'cat-4600', '4602', 'Door/Trim Installation'),
  ('cc-4606', 'cat-4600', '4606', 'Baluster Railing Material'),
  ('cc-4607', 'cat-4600', '4607', 'Baluster Railing Labor'),
  ('cc-4609', 'cat-4600', '4609', 'Specialty Trim'),
  ('cc-4701', 'cat-4700', '4701', 'Flooring Material'),
  ('cc-4702', 'cat-4700', '4702', 'Flooring Labor'),
  ('cc-4705', 'cat-4700', '4705', 'Flooring Subcontractor'),
  ('cc-4801', 'cat-4800', '4801', 'Tile Material'),
  ('cc-4802', 'cat-4800', '4802', 'Tile Labor'),
  ('cc-4901', 'cat-4900', '4901', 'Shower Glass Doors'),
  ('cc-4911', 'cat-4910', '4911', 'Closet Shelving Material'),
  ('cc-4912', 'cat-4910', '4912', 'Punchout Material'),
  ('cc-4913', 'cat-4910', '4913', 'Punchout Labor'),
  ('cc-4921', 'cat-4920', '4921', 'Appliance Package'),
  ('cc-4922', 'cat-4920', '4922', 'Appliances Installation'),
  ('cc-5101', 'cat-5100', '5101', 'Siding'),
  ('cc-5102', 'cat-5100', '5102', 'Brick/Stone Material (Sand/Cement/Etc)'),
  ('cc-5103', 'cat-5100', '5103', 'Brick/Stone Labor'),
  ('cc-5106', 'cat-5100', '5106', 'Shutters'),
  ('cc-5107', 'cat-5100', '5107', 'Gutters'),
  ('cc-5201', 'cat-5200', '5201', 'Exterior Paint/Stain Material'),
  ('cc-5202', 'cat-5200', '5202', 'Exterior Paint/Stain Labor'),
  ('cc-6101', 'cat-6100', '6101', 'Landscaping Material'),
  ('cc-6102', 'cat-6100', '6102', 'Landscaping Installation'),
  ('cc-6103', 'cat-6100', '6103', 'Mailboxes/Exterior Misc.'),
  ('cc-6201', 'cat-6200', '6201', 'Construction Cleanup'),
  ('cc-6203', 'cat-6200', '6203', 'Cleaning - Final'),
  ('cc-6301', 'cat-6300', '6301', 'Termite Protection'),
  ('cc-6302', 'cat-6300', '6302', 'Pest Control'),
  ('cc-6401', 'cat-6400', '6401', 'Fences Materials'),
  ('cc-6402', 'cat-6400', '6402', 'Fences Labor'),
  ('cc-7001', 'cat-7000', '7001', 'General Labor'),
  ('cc-7006', 'cat-7000', '7006', 'Management'),
  ('cc-7003', 'cat-7000', '7003', 'Equipment Rental'),
  ('cc-7004', 'cat-7000', '7004', 'Drive Time'),
  ('cc-7005', 'cat-7000', '7005', 'Meeting Time'),
  ('cc-7007', 'cat-7000', '7007', 'Code Not Found'),
  ('cc-7008', 'cat-7000', '7008', 'Reinvestment'),
  ('cc-7009', 'cat-7000', '7009', 'PTO'),
  ('cc-7010', 'cat-7000', '7010', 'Withheld Taxes'),
  ('cc-7011', 'cat-7000', '7011', 'Interest Payment'),
  ('cc-7012', 'cat-7000', '7012', 'Overhead Insurance'),
  ('cc-7013', 'cat-7000', '7013', 'Workman''s Comp'),
  ('cc-7014', 'cat-7000', '7014', 'Auto/Equipment Maintenance'),
  ('cc-7015', 'cat-7000', '7015', 'Storage'),
  ('cc-7016', 'cat-7000', '7016', 'Subscriptions'),
  ('cc-7017', 'cat-7000', '7017', 'Dues/Professional Fees'),
  ('cc-7018', 'cat-7000', '7018', 'Office Rental'),
  ('cc-7019', 'cat-7000', '7019', 'Phone/Internet Bills'),
  ('cc-7020', 'cat-7000', '7020', 'Meals and Entertainment'),
  ('cc-7021', 'cat-7000', '7021', 'Advertising/Marketing')
on conflict (id) do nothing;
insert into public.bt_street_codes (street_key, code) values
  ('NORTHSIDE LANDING', 'NS'),
  ('COCONUT RIDGE', 'CR'),
  ('ANNIE HOLLOW', 'AH'),
  ('OAKMERE', 'OA'),
  ('OAK KNOB', 'OK'),
  ('CLAY COUNTY', 'CC'),
  ('DOG BRANCH', 'DB'),
  ('CARTHAGE', 'CA'),
  ('SMITH', 'SM'),
  ('PLEASANT SHADE', 'PS')
on conflict do nothing;

grant execute on function public.bt_next_po_number(text, text) to authenticated;
grant select on public.bt_budget_vs_actual, public.bt_job_summary to authenticated;

-- ── QuickBooks connection (read-only bill sync) ─────────────────────────────
-- Tokens live only here; no policies, so only the server functions (service key) can read them.
create table if not exists public.bt_qbo_conn (
  id text primary key default 'main',
  realm_id text not null,
  company_name text,
  access_token text,
  access_expires_at timestamptz,
  refresh_token text not null,
  refresh_expires_at timestamptz,
  connected_by uuid,
  connected_at timestamptz default now(),
  last_sync_at timestamptz
);
alter table public.bt_qbo_conn enable row level security;
create table if not exists public.bt_qbo_states (
  state text primary key,
  person_id uuid,
  created_at timestamptz default now()
);
alter table public.bt_qbo_states enable row level security;
revoke all on public.bt_qbo_conn from anon, authenticated;
revoke all on public.bt_qbo_states from anon, authenticated;

-- A bill on Bill pay can be tied to the purchase order it's for (set by Operations/accounting in BuildTrack;
-- the QuickBooks refresh never touches it).
alter table public.bt_ap_bills add column if not exists po_id uuid references public.bt_purchase_orders (id) on delete set null;

-- "Might already be paid" flag, and what was found when it was checked.
alter table public.bt_ap_bills add column if not exists flagged boolean not null default false;
alter table public.bt_ap_bills add column if not exists flagged_by uuid references public.people (id);
alter table public.bt_ap_bills add column if not exists flagged_at timestamptz;
alter table public.bt_ap_bills add column if not exists paid_on date;          -- the day it was actually paid
alter table public.bt_ap_bills add column if not exists paid_by_name text;     -- who paid it
alter table public.bt_ap_bills add column if not exists pay_method text;       -- check, ACH, card, cash, other
alter table public.bt_ap_bills add column if not exists pay_ref text;          -- check # or confirmation
alter table public.bt_ap_bills add column if not exists paid_note text;

-- Vendor insurance: all office staff can see it; books editors keep it up to date.
drop policy if exists bt_vc_read on public.bt_vendor_compliance;
drop policy if exists bt_vc_write on public.bt_vendor_compliance;
create policy bt_vc_read  on public.bt_vendor_compliance for select to authenticated using (public.can_see_costs());
create policy bt_vc_write on public.bt_vendor_compliance for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

-- Certificate files kept in BuildTrack (storage bucket "documents") with a backup copy in Google Drive.
alter table public.bt_vendor_compliance add column if not exists coi_file text;       -- storage path
alter table public.bt_vendor_compliance add column if not exists coi_file_name text;
alter table public.bt_vendor_compliance add column if not exists coi_drive_id text;   -- the Drive copy
alter table public.bt_vendor_compliance add column if not exists wc_file text;
alter table public.bt_vendor_compliance add column if not exists wc_file_name text;
alter table public.bt_vendor_compliance add column if not exists wc_drive_id text;

-- The Google Drive connection (one shared Bison Google account). Only the server functions read it.
create table if not exists public.bt_google_conn (
  id text primary key default 'main',
  email text,
  refresh_token text not null,
  access_token text,
  access_expires_at timestamptz,
  connected_by uuid,
  connected_at timestamptz default now()
);
alter table public.bt_google_conn enable row level security;
create table if not exists public.bt_google_states (
  state text primary key,
  person_id uuid,
  created_at timestamptz default now()
);
alter table public.bt_google_states enable row level security;
revoke all on public.bt_google_conn from anon, authenticated;
revoke all on public.bt_google_states from anon, authenticated;

-- Earlier certificates (when one is replaced), so a past payment can be checked against what was on file then.
alter table public.bt_vendor_compliance add column if not exists coi_history jsonb not null default '[]'::jsonb;
alter table public.bt_vendor_compliance add column if not exists wc_history jsonb not null default '[]'::jsonb;

-- Every payment to a vendor, from QuickBooks (bill payments, checks, card charges, cash expenses), read-only,
-- refreshed with Bill pay. Used to show whether each payment was made while the vendor's certificates were good.
create table if not exists public.bt_vendor_payments (
  qb_key     text primary key,            -- type|QuickBooks id
  vendor_id  text references public.vendors (id) on delete set null,
  vendor     text,                        -- the payee's name in QuickBooks
  pay_date   date not null,
  amount     numeric(14,2),
  pay_type   text,                        -- Bill payment, Check, Credit card, Cash
  num        text,
  synced_at  timestamptz default now()
);
create index if not exists bt_vendor_payments_vendor on public.bt_vendor_payments (vendor_id, pay_date);
alter table public.bt_vendor_payments enable row level security;
drop policy if exists bt_vp_read on public.bt_vendor_payments;
create policy bt_vp_read on public.bt_vendor_payments for select to authenticated using (public.can_see_costs());
revoke insert, update, delete on public.bt_vendor_payments from anon, authenticated;
-- Payments are tracked from this date on (earlier ones weren't checked against certificates).
alter table public.bt_ap_settings add column if not exists pay_track_from date default '2026-12-01';
-- How far back the payment list goes (12 months); the compliance pill still only judges payments from pay_track_from on.
alter table public.bt_ap_settings add column if not exists pay_history_from date;
-- Who insures the vendor (the agency/agent on each certificate), so renewals can be requested from the agent.
alter table public.bt_vendor_compliance add column if not exists coi_agent jsonb;   -- {agency, name, phone, email}
alter table public.bt_vendor_compliance add column if not exists wc_agent jsonb;
-- Who the certificate is made out to ("Bison", "Blank", or another name), so the ones not issued to Bison stand out.
alter table public.bt_vendor_compliance add column if not exists coi_holder text;

-------------------------------------------------------------------------------
-- Tasks: the accounting team's running to-do list. People add their own; BuildTrack adds certificate
-- requests on its own (source_key 'cert:<vendor>') and closes them when the certificates are current.
-------------------------------------------------------------------------------
create table if not exists public.bt_tasks (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  detail      text,
  kind        text not null default 'manual',          -- manual | certificates
  vendor_id   text references public.vendors (id) on delete cascade,
  source_key  text unique,                              -- set on tasks BuildTrack makes itself
  status      text not null default 'open',             -- open | done
  due         date,
  assigned_to uuid,
  done_at     timestamptz,
  done_by     uuid,
  done_note   text,
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create index if not exists bt_tasks_open on public.bt_tasks (status, due);
drop trigger if exists bt_tasks_stamp on public.bt_tasks;
create trigger bt_tasks_stamp before insert or update on public.bt_tasks for each row execute function public.hub_stamp();
drop trigger if exists bt_tasks_created on public.bt_tasks;
create trigger bt_tasks_created before insert on public.bt_tasks for each row execute function public.hub_stamp_created();
drop trigger if exists bt_tasks_log on public.bt_tasks;
create trigger bt_tasks_log after insert or update or delete on public.bt_tasks for each row execute function public.hub_log();
alter table public.bt_tasks enable row level security;
drop policy if exists bt_tasks_read on public.bt_tasks;
drop policy if exists bt_tasks_write on public.bt_tasks;
create policy bt_tasks_read  on public.bt_tasks for select to authenticated using (public.can_see_costs());
create policy bt_tasks_write on public.bt_tasks for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

-- Make, update or close a "Get updated certificates" task for every subcontractor we've paid in the last 6 months or
-- owe on an open bill, whose certificate of insurance or workers' comp is missing, expired, expiring within 30 days,
-- or not made out to Bison. Safe to run any time (page load, the weekday refresh).
create or replace function public.bt_refresh_cert_tasks() returns integer
language plpgsql security definer set search_path = public as $$
declare
  v record; c record; issues text[]; vdue date; d date := (now() at time zone 'America/Chicago')::date;
  t record; n integer := 0; f text := 'FMMM/FMDD/YYYY';
begin
  if auth.uid() is not null and not public.can_edit_books() then raise exception 'not allowed'; end if;
  for v in
    select x.id, x.company from public.vendors x
    where exists (select 1 from unnest(x.types) ty where lower(ty) = 'sub')
      and (exists (select 1 from public.bt_vendor_payments p where p.vendor_id = x.id and p.pay_date >= d - 182)
        or exists (select 1 from public.bt_ap_bills b where b.vendor_id = x.id and b.status = 'open'))
  loop
    select * into c from public.bt_vendor_compliance where vendor_id = v.id;
    issues := '{}'; vdue := null;
    if c.coi_expires is null then issues := array_append(issues, ('No certificate of insurance on file')::text); vdue := d;
    elsif c.coi_expires < d then issues := array_append(issues, (('Insurance expired ' || to_char(c.coi_expires, f)))::text); vdue := d;
    elsif c.coi_expires <= d + 30 then issues := array_append(issues, (('Insurance expires ' || to_char(c.coi_expires, f)))::text); vdue := least(coalesce(vdue, c.coi_expires), c.coi_expires);
    end if;
    if not coalesce(c.wc_exempt, false) then
      if c.wc_expires is null then issues := array_append(issues, ('No workers'' comp (or exemption) on file')::text); vdue := d;
      elsif c.wc_expires < d then issues := array_append(issues, (('Workers'' comp expired ' || to_char(c.wc_expires, f)))::text); vdue := d;
      elsif c.wc_expires <= d + 30 then issues := array_append(issues, (('Workers'' comp expires ' || to_char(c.wc_expires, f)))::text); vdue := least(coalesce(vdue, c.wc_expires), c.wc_expires);
      end if;
    elsif c.wc_expires is not null and c.wc_expires <= d + 30 then
      issues := array_append(issues, (('Workers'' comp exemption ' || case when c.wc_expires < d then 'expired ' else 'expires ' end || to_char(c.wc_expires, f)))::text);
      vdue := least(coalesce(vdue, c.wc_expires), greatest(c.wc_expires, d));
    end if;
    if c.coi_expires is not null and c.coi_holder is not null and c.coi_holder <> 'Bison' then
      issues := array_append(issues, (case c.coi_holder when 'Blank' then 'Certificate holder is blank — needs to be made out to Bison'
                                           when 'Unknown' then 'Can''t see the certificate holder — confirm it''s made out to Bison'
                                           else 'Made out to ' || c.coi_holder || ', not Bison' end)::text);
    end if;
    select * into t from public.bt_tasks where source_key = 'cert:' || v.id;
    if array_length(issues, 1) > 0 then
      if t.id is null then
        insert into public.bt_tasks (title, detail, kind, vendor_id, source_key, due)
        values ('Get updated certificates from ' || v.company, array_to_string(issues, E'\n'), 'certificates', v.id, 'cert:' || v.id, vdue);
        n := n + 1;
      elsif t.status = 'open' then
        update public.bt_tasks set detail = array_to_string(issues, E'\n'), due = vdue, title = 'Get updated certificates from ' || v.company
          where id = t.id and (detail is distinct from array_to_string(issues, E'\n') or bt_tasks.due is distinct from vdue);
      elsif t.done_by is null or t.done_at < now() - interval '14 days' then
        -- closed on its own earlier, or checked off over two weeks ago and still not fixed: back on the list
        update public.bt_tasks set status = 'open', done_at = null, done_by = null, done_note = null,
          detail = array_to_string(issues, E'\n'), due = vdue where id = t.id;
        n := n + 1;
      end if;
    elsif t.id is not null and t.status = 'open' then
      update public.bt_tasks set status = 'done', done_at = now(), done_by = null, done_note = 'Certificates are current now' where id = t.id;
    end if;
  end loop;
  -- not used in 6 months (no payment, no open bill): stop asking for their papers
  update public.bt_tasks tk set status = 'done', done_at = now(), done_by = null, done_note = 'Not used in the last 6 months'
  where tk.kind = 'certificates' and tk.status = 'open'
    and not exists (select 1 from public.bt_vendor_payments p where p.vendor_id = tk.vendor_id and p.pay_date >= d - 182)
    and not exists (select 1 from public.bt_ap_bills b where b.vendor_id = tk.vendor_id and b.status = 'open');
  return n;
end $$;
revoke all on function public.bt_refresh_cert_tasks() from public, anon;
grant execute on function public.bt_refresh_cert_tasks() to authenticated, service_role;

-- When each certificate request was last emailed to the agent (from BuildTrack's Send request button).
alter table public.bt_tasks add column if not exists requested_at timestamptz;
alter table public.bt_tasks add column if not exists requested_to text;

-- Where the billing-inbox watcher (bt-inbox) left off: the last email it read, and what happened last time.
create table if not exists public.bt_inbox_state (
  id           text primary key,      -- 'billing'
  mailbox      text,
  uid_validity text,
  last_uid     bigint,
  checked_at   timestamptz,
  last_error   text,
  last_result  jsonb
);
alter table public.bt_inbox_state enable row level security;
revoke all on public.bt_inbox_state from anon, authenticated;
create index if not exists bt_q_source_key on public.bt_inbox_queue ((source->>'key'));
alter table public.bt_inbox_state add column if not exists running_since timestamptz;

-- Every job gets its four-character code (street + number, e.g. NS01) the moment it's created, so the code is known
-- before the first PO and every PO on the job starts with it. Test homes don't get one (they'd use up numbers).
create or replace function public.bt_assign_job_code(p_job text) returns text
language plpgsql volatile security definer set search_path = public as $$
declare jc public.bt_job_codes; nm text;
begin
  select * into jc from public.bt_job_codes where job_id = p_job;
  if found then return jc.street_code || lpad(jc.street_seq::text, 2, '0'); end if;
  select name into nm from public.jobs where id = p_job;
  if nm is null or nm ~* '\mtest\M' then return null; end if;
  perform pg_advisory_xact_lock(hashtext('bt_street'));
  insert into public.bt_job_codes (job_id, street_code, street_seq)
    select p_job, sc, coalesce((select max(street_seq) from public.bt_job_codes where street_code = sc), 0) + 1
    from (select public.bt_street_code(p_job) sc) x
  returning * into jc;
  return jc.street_code || lpad(jc.street_seq::text, 2, '0');
end $$;
revoke all on function public.bt_assign_job_code(text) from public, anon;

create or replace function public.bt_jobs_code_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform public.bt_assign_job_code(new.id);
  return new;
end $$;
drop trigger if exists bt_jobs_code on public.jobs;
create trigger bt_jobs_code after insert on public.jobs for each row execute function public.bt_jobs_code_trg();

-- Give every existing job its code now, oldest first (jobs that already have one keep it).
do $$ declare r record; begin
  for r in select id from public.jobs order by created_at, id loop perform public.bt_assign_job_code(r.id); end loop;
end $$;

-- Approved invoices get "Filed" once accounting has put them away; filed ones leave the Approved tab.
alter table public.bt_inbox_queue add column if not exists filed_at timestamptz;
alter table public.bt_inbox_queue add column if not exists filed_by uuid references public.people (id);

-------------------------------------------------------------------------------
-- Receipt links: every project manager and field person gets a private link (no login) to send in
-- debit-card receipts from their phone. Each one lands on the Invoice Processor queue as
-- "Receipt · paid by debit card · from <name>". New people get a link when they're added; a
-- link stops working when the person is turned off, or when Operations turns it off / makes a new one.
-------------------------------------------------------------------------------
alter table public.bt_inbox_queue drop constraint if exists bt_inbox_queue_channel_check;
alter table public.bt_inbox_queue add constraint bt_inbox_queue_channel_check check (channel in ('inbox','upload','field','receipt'));
alter table public.bt_inbox_queue add column if not exists paid_by text;   -- 'debit' for receipts already paid with the company card

create table if not exists public.bt_receipt_links (
  person_id     uuid primary key references public.people (id) on delete cascade,
  token         text not null unique,
  active        boolean not null default true,
  last_used_at  timestamptz,
  sent_count    integer not null default 0,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
alter table public.bt_receipt_links enable row level security;
drop policy if exists bt_rl_read on public.bt_receipt_links;
create policy bt_rl_read on public.bt_receipt_links for select to authenticated using (public.my_role() in ('admin','accounting'));
drop policy if exists bt_rl_write on public.bt_receipt_links;
create policy bt_rl_write on public.bt_receipt_links for update to authenticated using (public.my_role() = 'admin') with check (public.my_role() = 'admin');

create or replace function public.bt_receipt_token() returns text language sql volatile as $$
  select replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-','')
$$;
create or replace function public.bt_wants_receipt_link(p public.people) returns boolean language sql immutable as $$
  select p.active and (p.master_permanent or p.role in ('project_manager','field_supervisor','crew')   -- the owner sends receipts too
    or coalesce(p.work_role,'') in ('Project manager','Field supervisor','Excavation field supervisor'))
$$;
create or replace function public.bt_people_receipt_link() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.bt_wants_receipt_link(new) then
    insert into public.bt_receipt_links (person_id, token) values (new.id, public.bt_receipt_token())
    on conflict (person_id) do nothing;
    if tg_op = 'UPDATE' then
      if not old.active then  -- turned back on: their link works again
        update public.bt_receipt_links set active = true, updated_at = now() where person_id = new.id;
      end if;
    end if;
  elsif not new.active then
    update public.bt_receipt_links set active = false, updated_at = now() where person_id = new.id;
  end if;
  return new;
end $$;
drop trigger if exists bt_people_receipt_link on public.people;
create trigger bt_people_receipt_link after insert or update of role, work_role, active, master_permanent on public.people
  for each row execute function public.bt_people_receipt_link();
insert into public.bt_receipt_links (person_id, token)
  select p.id, public.bt_receipt_token() from public.people p where public.bt_wants_receipt_link(p)
  on conflict (person_id) do nothing;

-- Operations: a fresh link for someone (the old one stops working right away).
create or replace function public.bt_new_receipt_link(p_person uuid) returns text
language plpgsql security definer set search_path = public as $$
declare t text := public.bt_receipt_token();
begin
  if public.my_role() is distinct from 'admin' then raise exception 'Only Operations can make a new receipt link'; end if;
  insert into public.bt_receipt_links (person_id, token) values (p_person, t)
  on conflict (person_id) do update set token = excluded.token, active = true, updated_at = now();
  return t;
end $$;
grant execute on function public.bt_new_receipt_link(uuid) to authenticated;

-- Queue: a project manager can put an open invoice on any home (it then waits on that home's PM).
-- Ops and accounting can too. It says who moved it in the notes.
create or replace function public.bt_queue_assign(p_id uuid, p_job text) returns void
language plpgsql security definer set search_path = public as $$
declare me public.people := public.hub_me(); q public.bt_inbox_queue; j public.jobs;
begin
  if me.id is null or not (public.can_edit_books() or me.role = 'project_manager') then raise exception 'Only project managers and Operations can assign invoices'; end if;
  select * into q from public.bt_inbox_queue where id = p_id for update;
  if q.id is null then raise exception 'That invoice is gone'; end if;
  if q.status <> 'queued' then raise exception 'That invoice was already decided'; end if;
  select * into j from public.jobs where id = p_job;
  if j.id is null then raise exception 'Pick a home'; end if;
  update public.bt_inbox_queue set job_id = j.id,
    notes = trim(both ' ' from coalesce(notes,'') || ' Assigned to ' || j.name || ' by ' || me.name || ' on ' || to_char(now() at time zone 'America/Chicago','MM/DD') || '.'),
    updated_at = now(), updated_by = me.id
  where id = p_id;
end $$;
grant execute on function public.bt_queue_assign(uuid, text) to authenticated;

-- The Job Tracker's "Send a receipt" button: your own receipt link (Operations may ask for anyone's,
-- to see what they see). Returns null when there is none or it's turned off.
create or replace function public.bt_receipt_link_for(p_person uuid default null) returns text
language plpgsql stable security definer set search_path = public as $$
declare me public.people := public.hub_me(); who uuid := coalesce(p_person, me.id); t text;
begin
  if me.id is null then return null; end if;
  if who <> me.id and me.role <> 'admin' then return null; end if;
  select l.token into t from public.bt_receipt_links l join public.people p on p.id = l.person_id
   where l.person_id = who and l.active and p.active;
  return t;
end $$;
grant execute on function public.bt_receipt_link_for(uuid) to authenticated;

-- Rejected invoices can be cleared off the Rejected tab (kept for the record).
alter table public.bt_inbox_queue add column if not exists cleared_at timestamptz;

-- "Administrative (not a home)": where office / overhead invoices and shop receipts are coded. It's a jobs row so
-- invoices keep their required home, but it's archived and hidden from the Job Tracker's homes. Only Operations
-- and accounting approve on it (no PM).
insert into public.jobs (id, name, stage) values ('admin', 'Administrative (not a home)', 'archived')
on conflict (id) do nothing;
-- "Tools (not a home)": tools and equipment bought for the company, not one home. Same rules as Administrative.
insert into public.jobs (id, name, stage) values ('tools', 'Tools (not a home)', 'archived')
on conflict (id) do nothing;
-- "Warranty (not a home)": warranty work and parts after a home is sold. Same rules as Administrative.
insert into public.jobs (id, name, stage) values ('warranty', 'Warranty (not a home)', 'archived')
on conflict (id) do nothing;

-------------------------------------------------------------------------------
-- Uncategorized bank and card activity: the rows waiting "For review" in QuickBooks' bank feeds.
-- QuickBooks' API doesn't share bank feeds, so Claude reads them with the QuickBooks connector and loads
-- them here (btImportBankFeed). The Invoice Processor matches each one to a receipt or invoice on the queue
-- so accounting knows how to categorize it. Read-only in QuickBooks.
-------------------------------------------------------------------------------
create table if not exists public.bt_bank_feed (
  id                  text primary key,          -- QuickBooks bank feed row id
  account_id          text,
  account_name        text,
  txn_date            date,
  amount              numeric(14,2),             -- signed: negative = money out
  description         text,
  original_description text,
  merchant            text,
  suggested_category  text,
  suggested_payee     text,
  loaded_at           timestamptz not null default now()
);
alter table public.bt_bank_feed enable row level security;
drop policy if exists bt_bf_rw on public.bt_bank_feed;
create policy bt_bf_rw on public.bt_bank_feed for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
alter table public.bt_ap_settings add column if not exists feed_refreshed_at timestamptz;

-- "Generate PO" on a receipt link: a PM or field person makes their own PO for a home (the link's
-- edge function checks the link first; only the server can call this).
alter table public.bt_purchase_orders add column if not exists split_job_ids text[];  -- a field PO for several homes: the receipt is split evenly between them
drop function if exists public.bt_receipt_po(uuid, text, text, numeric, text);
drop function if exists public.bt_receipt_po(uuid, text, text, numeric, text, text);
create or replace function public.bt_receipt_po(p_person uuid, p_job text, p_vendor text, p_amount numeric, p_reason text, p_kind text default 'material', p_split text[] default null) returns text
language plpgsql volatile security definer set search_path = public as $$
declare num text; k text := case when p_kind = 'labor' then 'labor' else 'material' end;
begin
  if not exists (select 1 from public.bt_receipt_links l join public.people p on p.id = l.person_id where l.person_id = p_person and l.active and p.active)
    then raise exception 'This receipt link is turned off'; end if;
  if not exists (select 1 from public.jobs where id = p_job) then raise exception 'Pick the home'; end if;
  num := public.bt_po_number_for(p_job, k);
  insert into public.bt_purchase_orders (po_number, job_id, kind, vendor, reason, lines, amount, status, requested_by, notes, source, split_job_ids)
  values (num, p_job, k, coalesce(nullif(trim(p_vendor),''),'To be filled in'), coalesce(nullif(trim(p_reason),''),'Field purchase'),
    case when coalesce(p_amount,0) > 0 then jsonb_build_array(jsonb_build_object('description', coalesce(nullif(trim(p_reason),''),'Field purchase'), 'amount', p_amount)) else '[]'::jsonb end,
    greatest(coalesce(p_amount,0),0), 'open', p_person,
    case when coalesce(array_length(p_split,1),0) > 1 then 'Made from a receipt link. Split evenly between ' || (select string_agg(j.name, ', ' order by array_position(p_split, j.id)) from public.jobs j where j.id = any(p_split)) || '.' else 'Made from a receipt link.' end,
    'receipt_link', case when coalesce(array_length(p_split,1),0) > 1 then p_split end);
  return num;
end $$;
revoke all on function public.bt_receipt_po(uuid, text, text, numeric, text, text, text[]) from public, anon, authenticated;
grant execute on function public.bt_receipt_po(uuid, text, text, numeric, text, text, text[]) to service_role;
grant execute on function public.bt_po_number_for(text, text) to service_role;

-- A PO can be put on someone's Send a receipt page ("Who's buying it"): it waits there until a receipt is sent with it.
alter table public.bt_purchase_orders add column if not exists assigned_to uuid references public.people (id) on delete set null;

-- Operations adds someone who only sends receipts (no login, no Job Tracker): a people row with no work role,
-- so they stay off the Job Tracker team lists; the trigger above gives them their receipt link.
-- people.goes_by (nickname for the receipt page) is added by the hub script (bison-job-tracker/supabase/sql/hub.sql).
drop function if exists public.bt_add_receipt_person(text, text);
create or replace function public.bt_add_receipt_person(p_name text, p_phone text, p_goes_by text default null) returns uuid
language plpgsql volatile security definer set search_path = public as $$
declare pid uuid; n text := trim(coalesce(p_name,''));
begin
  if public.my_role() is distinct from 'admin' then raise exception 'Only Operations can add people'; end if;
  if length(n) < 2 then raise exception 'Enter their name'; end if;
  if exists (select 1 from public.people where lower(name) = lower(n) and active) then
    raise exception 'Someone named % is already in the system. Add their last name or initial.', n; end if;
  insert into public.people (name, phone, role, work_role, goes_by) values (n, nullif(trim(coalesce(p_phone,'')),''), 'crew', null, nullif(trim(coalesce(p_goes_by,'')),''))
  returning id into pid;
  return pid;
end $$;
grant execute on function public.bt_add_receipt_person(text, text, text) to authenticated;

-- 2026-12-13 vendor fixes James asked for (each runs once: only while the vendor still looks the old way)
update public.vendors set types = array['Professional'], updated_at = now()
 where company ilike 'Jenner Design%' and types = array['Supplier'];          -- designs the layouts
update public.vendors set types = array['Sub'], updated_at = now()
 where company ilike 'Walton%Janitorial%' and types = array['Supplier'];     -- a subcontractor
insert into public.vendors (company, types, notes)
select 'Circle S Electric', array['Sub'], 'Added to BuildTrack 12/13/2026.'
 where not exists (select 1 from public.vendors where company ilike 'Circle S Electric%');

-------------------------------------------------------------------------------
-- Customer change orders with signatures. Built in BuildTrack, signed by the PM and then the customer
-- with a finger on a phone (co-sign.html?t=<token>, edge function bt-co-sign). When both have signed it
-- locks, makes a signed PDF and moves the budget on each line's cost code (bt_change_orders keeps the audit).
--   status: draft → pm (waiting on the PM) → customer (waiting on the customer) → approved
--           declined (customer said no) · void
-------------------------------------------------------------------------------
create table if not exists public.bt_co_docs (
  id              uuid primary key default gen_random_uuid(),
  job_id          text not null references public.jobs (id),
  co_seq          integer not null,                     -- CO #1, #2 … per home
  title           text not null,                        -- what's changing, e.g. "Upgrade to LVP in bedrooms"
  reason          text,                                  -- why / requested by
  lines           jsonb not null default '[]',           -- [{desc, cost_code_id, price, cost}] price = customer pays; cost = budget change
  total_price     numeric(12,2) not null default 0,
  days_added      integer not null default 0,
  customer_name   text,
  customer_email  text,
  customer_phone  text,
  pm_id           uuid references public.people (id),
  status          text not null default 'draft' check (status in ('draft','pm','customer','approved','declined','void')),
  doc_hash        text,                                  -- fingerprint of what's being signed (set when sent)
  pm_token        text unique,
  cust_token      text unique,
  sent_at         timestamptz,
  approved_at     timestamptz,
  declined_at     timestamptz,
  declined_note   text,
  pdf_asset_id    text,                                  -- signed PDF in storage bucket "documents"
  applied_at      timestamptz,                           -- budget moved
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid,
  unique (job_id, co_seq)
);
create table if not exists public.bt_co_signatures (
  id          uuid primary key default gen_random_uuid(),
  co_id       uuid not null references public.bt_co_docs (id) on delete cascade,
  role        text not null check (role in ('pm','customer')),
  name        text not null,                             -- typed by the signer
  image       text not null,                             -- the drawn signature, PNG data URL
  doc_hash    text not null,                             -- what they saw when they signed
  signed_at   timestamptz not null default now(),
  ip          text,
  user_agent  text,
  unique (co_id, role)
);
alter table public.bt_co_docs enable row level security;
alter table public.bt_co_signatures enable row level security;
drop policy if exists bt_cod_read on public.bt_co_docs;
drop policy if exists bt_cod_insert on public.bt_co_docs;
drop policy if exists bt_cod_update on public.bt_co_docs;
drop policy if exists bt_cod_delete on public.bt_co_docs;
create policy bt_cod_read   on public.bt_co_docs for select to authenticated using (public.can_see_costs() or public.bt_is_job_pm(job_id));
create policy bt_cod_insert on public.bt_co_docs for insert to authenticated with check (public.bt_can_manage_job(job_id) and status = 'draft');
create policy bt_cod_update on public.bt_co_docs for update to authenticated using (public.bt_can_manage_job(job_id) and status = 'draft') with check (public.bt_can_manage_job(job_id) and status = 'draft');
create policy bt_cod_delete on public.bt_co_docs for delete to authenticated using (public.bt_can_manage_job(job_id) and status = 'draft');
drop policy if exists bt_cos_read on public.bt_co_signatures;
create policy bt_cos_read on public.bt_co_signatures for select to authenticated
  using (exists (select 1 from public.bt_co_docs d where d.id = co_id and (public.can_see_costs() or public.bt_is_job_pm(d.job_id))));
create index if not exists bt_cod_job_idx on public.bt_co_docs (job_id);

-- The fingerprint of what's being signed: home, title, reason, lines, total, days, customer.
create or replace function public.bt_co_hash(d public.bt_co_docs) returns text language sql immutable as $$
  select encode(sha256(convert_to(jsonb_build_object('job', d.job_id, 'co', d.co_seq, 'title', d.title, 'reason', coalesce(d.reason,''),
    'lines', d.lines, 'total', d.total_price, 'days', d.days_added, 'customer', coalesce(d.customer_name,''),
    'email', coalesce(d.customer_email,''), 'phone', coalesce(d.customer_phone,''))::text, 'UTF8')), 'hex')
$$;

-- Next CO number on a home.
create or replace function public.bt_co_next_seq(p_job text) returns integer
language sql stable security definer set search_path = public as $$
  select coalesce(max(co_seq), 0) + 1 from public.bt_co_docs where job_id = p_job
$$;
grant execute on function public.bt_co_next_seq(text) to authenticated;

-- Send for signatures: locks the content, makes the two links. The PM signs first.
create or replace function public.bt_co_send(p_id uuid) returns public.bt_co_docs
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or not public.bt_can_manage_job(d.job_id) then raise exception 'Not allowed'; end if;
  if d.status <> 'draft' then raise exception 'This change order was already sent'; end if;
  if coalesce(trim(d.title),'') = '' then raise exception 'Give it a title'; end if;
  if jsonb_array_length(d.lines) = 0 then raise exception 'Add at least one line'; end if;
  if coalesce(trim(d.customer_name),'') = '' then raise exception 'Add the customer''s name'; end if;
  if d.pm_id is null then raise exception 'Pick the project manager who signs'; end if;
  update public.bt_co_docs set status = 'pm', doc_hash = public.bt_co_hash(d), sent_at = now(),
    pm_token = coalesce(pm_token, public.bt_receipt_token()), cust_token = coalesce(cust_token, public.bt_receipt_token()),
    updated_at = now(), updated_by = public.hub_person_id()
   where id = p_id returning * into d;
  return d;
end $$;
grant execute on function public.bt_co_send(uuid) to authenticated;

-- Back to draft to change something: wipes the signatures and makes new links (old ones stop working).
create or replace function public.bt_co_to_draft(p_id uuid) returns public.bt_co_docs
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or not public.bt_can_manage_job(d.job_id) then raise exception 'Not allowed'; end if;
  if d.status in ('approved','void') then raise exception 'A signed or voided change order can''t be changed. Make a new one.'; end if;
  delete from public.bt_co_signatures where co_id = p_id;
  update public.bt_co_docs set status = 'draft', doc_hash = null, pm_token = null, cust_token = null, sent_at = null,
    declined_at = null, declined_note = null, updated_at = now(), updated_by = public.hub_person_id()
   where id = p_id returning * into d;
  return d;
end $$;
grant execute on function public.bt_co_to_draft(uuid) to authenticated;

create or replace function public.bt_co_void(p_id uuid) returns void
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or not public.bt_can_manage_job(d.job_id) then raise exception 'Not allowed'; end if;
  if d.status = 'approved' and not public.can_edit_books() then raise exception 'Only Operations or accounting can void a signed change order'; end if;
  update public.bt_co_docs set status = 'void', pm_token = null, cust_token = null, updated_at = now(), updated_by = public.hub_person_id() where id = p_id;
end $$;
grant execute on function public.bt_co_void(uuid) to authenticated;

-- Both signed: move the budget on each line's cost code (server only, called by bt-co-sign).
create or replace function public.bt_co_apply(p_id uuid) returns void
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs; l jsonb; c numeric; bl public.bt_budget_lines;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or d.status <> 'approved' or d.applied_at is not null then return; end if;
  for l in select * from jsonb_array_elements(d.lines) loop
    c := nullif(l->>'cost','')::numeric;
    if coalesce(l->>'cost_code_id','') = '' or c is null or c = 0 then continue; end if;
    if not exists (select 1 from public.bt_cost_codes where id = l->>'cost_code_id') then continue; end if;
    select * into bl from public.bt_budget_lines where job_id = d.job_id and cost_code_id = l->>'cost_code_id' for update;
    if not found then
      insert into public.bt_budget_lines (job_id, cost_code_id, budgeted_amount, original_amount, notes)
      values (d.job_id, l->>'cost_code_id', 0, 0, 'Added by change order') returning * into bl;
    end if;
    insert into public.bt_change_orders (job_id, cost_code_id, co_number, description, original_amount, change_amount, new_amount, approved_by, approved_date)
    values (d.job_id, l->>'cost_code_id', 'CO #' || d.co_seq, left(coalesce(l->>'desc', d.title), 300), bl.budgeted_amount, c, bl.budgeted_amount + c,
            public.bt_co_signers(p_id), d.approved_at::date);
    update public.bt_budget_lines set budgeted_amount = budgeted_amount + c, updated_at = now() where id = bl.id;
  end loop;
  update public.bt_co_docs set applied_at = now() where id = p_id;
end $$;
revoke all on function public.bt_co_apply(uuid) from public, anon, authenticated;
grant execute on function public.bt_co_apply(uuid) to service_role;
alter table public.bt_co_docs add column if not exists emailed_pm_at timestamptz;
alter table public.bt_co_docs add column if not exists emailed_customer_at timestamptz;
alter table public.bt_co_docs add column if not exists email_note text;   -- the last emailing problem, shown in BuildTrack

-- More than one customer can sign (e.g. both buyers). customers = [{name, phone, email}]; the first is also kept in
-- customer_name/phone/email. Each customer gets their own link (cust_tokens, same order); all must sign.
alter table public.bt_co_docs add column if not exists customers jsonb not null default '[]';
alter table public.bt_co_docs add column if not exists cust_tokens text[];
alter table public.bt_co_docs add column if not exists emailed_customers jsonb not null default '{}';  -- {"0": time, "1": time}
update public.bt_co_docs set customers = jsonb_build_array(jsonb_build_object('name', customer_name, 'phone', customer_phone, 'email', customer_email))
 where customers = '[]' and customer_name is not null;
update public.bt_co_docs set cust_tokens = array[cust_token] where cust_tokens is null and cust_token is not null;
create index if not exists bt_cod_ctok_idx on public.bt_co_docs using gin (cust_tokens);
alter table public.bt_co_signatures add column if not exists signer integer not null default 0;   -- which customer (0, 1, …); 0 for the PM
alter table public.bt_co_signatures drop constraint if exists bt_co_signatures_co_id_role_key;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'bt_co_signatures_one_each') then
    alter table public.bt_co_signatures add constraint bt_co_signatures_one_each unique (co_id, role, signer);
  end if;
end $$;

create or replace function public.bt_co_hash(d public.bt_co_docs) returns text language sql immutable as $$
  select encode(sha256(convert_to(jsonb_build_object('job', d.job_id, 'co', d.co_seq, 'title', d.title, 'reason', coalesce(d.reason,''),
    'lines', d.lines, 'total', d.total_price, 'days', d.days_added, 'customer', coalesce(d.customer_name,''),
    'email', coalesce(d.customer_email,''), 'phone', coalesce(d.customer_phone,''), 'customers', d.customers)::text, 'UTF8')), 'hex')
$$;

create or replace function public.bt_co_send(p_id uuid) returns public.bt_co_docs
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs; n int; toks text[] := '{}'; i int;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or not public.bt_can_manage_job(d.job_id) then raise exception 'Not allowed'; end if;
  if d.status <> 'draft' then raise exception 'This change order was already sent'; end if;
  if coalesce(trim(d.title),'') = '' then raise exception 'Give it a title'; end if;
  if jsonb_array_length(d.lines) = 0 then raise exception 'Add at least one line'; end if;
  if jsonb_array_length(d.customers) = 0 and coalesce(trim(d.customer_name),'') <> '' then
    d.customers := jsonb_build_array(jsonb_build_object('name', d.customer_name, 'phone', d.customer_phone, 'email', d.customer_email));
  end if;
  n := jsonb_array_length(d.customers);
  if n = 0 or exists (select 1 from jsonb_array_elements(d.customers) c where coalesce(trim(c->>'name'),'') = '') then raise exception 'Every customer who signs needs a name'; end if;
  if d.pm_id is null then raise exception 'Pick the project manager who signs'; end if;
  for i in 1..n loop toks := toks || public.bt_receipt_token(); end loop;
  update public.bt_co_docs set customers = d.customers,
    customer_name = d.customers->0->>'name', customer_phone = nullif(d.customers->0->>'phone',''), customer_email = nullif(d.customers->0->>'email',''),
    updated_at = now(), updated_by = public.hub_person_id() where id = p_id returning * into d;
  update public.bt_co_docs set status = 'pm', doc_hash = public.bt_co_hash(d), sent_at = now(),
    pm_token = coalesce(pm_token, public.bt_receipt_token()), cust_tokens = toks, cust_token = toks[1], emailed_customers = '{}'
   where id = p_id returning * into d;
  return d;
end $$;
grant execute on function public.bt_co_send(uuid) to authenticated;

create or replace function public.bt_co_to_draft(p_id uuid) returns public.bt_co_docs
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or not public.bt_can_manage_job(d.job_id) then raise exception 'Not allowed'; end if;
  if d.status in ('approved','void') then raise exception 'A signed or voided change order can''t be changed. Make a new one.'; end if;
  delete from public.bt_co_signatures where co_id = p_id;
  update public.bt_co_docs set status = 'draft', doc_hash = null, pm_token = null, cust_token = null, cust_tokens = null, sent_at = null,
    declined_at = null, declined_note = null, emailed_pm_at = null, emailed_customer_at = null, emailed_customers = '{}', email_note = null,
    updated_at = now(), updated_by = public.hub_person_id()
   where id = p_id returning * into d;
  return d;
end $$;

create or replace function public.bt_co_void(p_id uuid) returns void
language plpgsql volatile security definer set search_path = public as $$
declare d public.bt_co_docs;
begin
  select * into d from public.bt_co_docs where id = p_id for update;
  if not found or not public.bt_can_manage_job(d.job_id) then raise exception 'Not allowed'; end if;
  if d.status = 'approved' and not public.can_edit_books() then raise exception 'Only Operations or accounting can void a signed change order'; end if;
  update public.bt_co_docs set status = 'void', pm_token = null, cust_token = null, cust_tokens = null, updated_at = now(), updated_by = public.hub_person_id() where id = p_id;
end $$;

-- approved_by on the budget audit: everyone who signed
create or replace function public.bt_co_signers(p_id uuid) returns text language sql stable security definer set search_path = public as $$
  select string_agg(name, ' & ' order by role desc, signer) from public.bt_co_signatures where co_id = p_id
$$;
alter table public.bt_co_docs add column if not exists jt_doc_id text;   -- the signed copy filed in the home's Docs in Job Tracker (public.documents)

-- Change order request from the Job Tracker (+ → Change order). Anyone on the team can start one, field supervisors
-- included; it is saved as a draft for the home's PM with no prices (field supervisors never see costs). The PM adds the
-- prices in BuildTrack and sends it for signatures, so the approval stays with the PM.
alter table public.bt_co_docs add column if not exists requested_by_name text;
create or replace function public.bt_co_request(p_job text, p_title text, p_reason text, p_lines jsonb, p_days integer, p_customers jsonb)
returns integer language plpgsql security definer set search_path = public as $$
declare v_pm uuid; v_name text; v_me uuid := public.hub_person_id(); v_who text; v_seq integer; v_lines jsonb; v_cust jsonb; v_id uuid;
begin
  if not public.hub_is('{admin,project_manager,field_supervisor}') then raise exception 'Only the team can start a change order.'; end if;
  select pm_id, name into v_pm, v_name from public.jobs where id = p_job;
  if v_name is null then raise exception 'Home not found.'; end if;
  if coalesce(btrim(p_title), '') = '' then raise exception 'Say what''s changing.'; end if;
  select name into v_who from public.people where id = v_me;
  select coalesce(jsonb_agg(jsonb_build_object('desc', left(btrim(x->>'desc'), 500), 'cost_code_id', null, 'price', 0, 'cost', null)), '[]'::jsonb)
    into v_lines from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) x where btrim(coalesce(x->>'desc', '')) <> '';
  select coalesce(jsonb_agg(jsonb_build_object('name', left(btrim(coalesce(x->>'name', '')), 120), 'phone', left(btrim(coalesce(x->>'phone', '')), 40), 'email', left(btrim(coalesce(x->>'email', '')), 200))), '[]'::jsonb)
    into v_cust from jsonb_array_elements(coalesce(p_customers, '[]'::jsonb)) x
    where btrim(coalesce(x->>'name', '')) <> '' or btrim(coalesce(x->>'phone', '')) <> '' or btrim(coalesce(x->>'email', '')) <> '';
  for i in 1..4 loop
    v_seq := public.bt_co_next_seq(p_job);
    begin
      insert into public.bt_co_docs (job_id, co_seq, title, reason, lines, total_price, days_added, customers, customer_name, customer_email, customer_phone,
                                     pm_id, status, requested_by_name, created_by, updated_by)
      values (p_job, v_seq, left(btrim(p_title), 200), nullif(left(btrim(coalesce(p_reason, '')), 2000), ''), v_lines, 0, greatest(coalesce(p_days, 0), 0), v_cust,
              v_cust->0->>'name', v_cust->0->>'email', v_cust->0->>'phone', v_pm, 'draft', v_who, v_me, v_me)
      returning id into v_id;
      exit;
    exception when unique_violation then if i = 4 then raise; end if;
    end;
  end loop;
  insert into public.notifications (title, detail, job_id, to_people, to_roles, source, posted_by_name)
  values (left('Change order to price: ' || v_name, 200),
          coalesce(v_who, 'Someone') || ' started change order #' || v_seq || ' (' || left(btrim(p_title), 120) || '). Open the home in the Job Tracker, tap + then Change order, continue the draft, add the prices and send it for signatures.',
          p_job, case when v_pm is null then '{}'::uuid[] else array[v_pm] end, case when v_pm is null then array['admin'] else '{}'::text[] end,
          'Change order', v_who);
  return v_seq;
end $$;
revoke all on function public.bt_co_request(text, text, text, jsonb, integer, jsonb) from public;
grant execute on function public.bt_co_request(text, text, text, jsonb, integer, jsonb) to authenticated;

-- Live updates for change orders (the Job Tracker's Change Orders page refreshes when one is signed, sent or edited).
do $$
declare t text;
begin
  foreach t in array array['bt_co_docs','bt_co_signatures'] loop
    execute format('alter table public.%I replica identity full', t);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-------------------------------------------------------------------------------
-- QuickBooks job costs: each home's Construction In Progress account in QuickBooks, split by QuickBooks class
-- (Job Material, Subcontractor Costs, Labor, Permits …). Loaded by the Bison connector (buildtrack_load_job_costs)
-- from the Balance Sheet by Class; replaced on each load. job_id is matched from the account name (null = no match).
-------------------------------------------------------------------------------
create table if not exists public.bt_qb_jobcost (
  qb_account_id   text not null,
  qb_account_name text not null,
  class_name      text not null,
  amount          numeric(14,2) not null default 0,
  job_id          text references public.jobs (id) on delete set null,
  sold            boolean not null default false,     -- QuickBooks moved the cost out when the home sold
  as_of           date not null,
  loaded_at       timestamptz not null default now(),
  primary key (qb_account_id, class_name)
);
alter table public.bt_qb_jobcost enable row level security;
drop policy if exists bt_qbjc_read on public.bt_qb_jobcost;
create policy bt_qbjc_read on public.bt_qb_jobcost for select to authenticated using (public.can_see_costs());
drop policy if exists bt_qbjc_write on public.bt_qb_jobcost;
create policy bt_qbjc_write on public.bt_qb_jobcost for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
grant select, insert, update, delete on public.bt_qb_jobcost to authenticated;
create index if not exists bt_qbjc_job_idx on public.bt_qb_jobcost (job_id);
alter table public.bt_ap_settings add column if not exists qb_jobcost_at timestamptz;

-- Which home a QuickBooks job account belongs to: same street number, and the street names start the same way
-- ("659 Annie Hollow Rd (lot 7)" ↔ "659 Annie Hollow (Lot 7)", "88 Dogbranch" ↔ "88 Dog Branch Road (Lot 9)").
create or replace function public.bt_qb_match_job(p_name text) returns text
language sql stable security definer set search_path = public as $$
  with q as (
    select substring(n from '^\s*(\d+)') num,
           regexp_replace(lower(substring(n from '^\s*\d+\s+([^(]+)')), '[^a-z]', '', 'g') street
      from (select regexp_replace(regexp_replace(p_name, '^\s*(CIP\s*\|\s*|Construction in Progress\s*-\s*|New Construction \(CIP\):\s*)?(C\d+\s*-\s*)?', '', 'i'), '\s+', ' ', 'g') n) x
  ), j as (
    select id, substring(name from '^\s*(\d+)') num,
           regexp_replace(lower(substring(name from '^\s*\d+\s+([^(]+)')), '[^a-z]', '', 'g') street
      from public.jobs
  )
  select j.id from q join j on j.num = q.num and q.num is not null and length(q.street) >= 3 and length(j.street) >= 3
   and (j.street like left(q.street, 6) || '%' or q.street like left(j.street, 6) || '%')
   order by (j.street = q.street) desc limit 1
$$;
grant execute on function public.bt_qb_match_job(text) to authenticated;

-- Every expense on a home from QuickBooks: bills, checks, card charges, payroll (one line per pay date, no names)
-- and checks written straight to the home's Construction In Progress account. The month-end "Allocate costs to CIP"
-- journal entries are left out (they only move money already listed). Replaced per home on each load.
create table if not exists public.bt_qb_txn (
  id              text primary key,                 -- <qb customer id>:<txn type>:<txn id>:<line>
  qb_customer_id  text not null,
  qb_customer     text not null,
  job_id          text references public.jobs (id) on delete set null,
  txn_id          text,
  txn_type        text,
  txn_date        date,
  doc_num         text,
  name            text,                              -- vendor / payee
  account         text,                              -- QuickBooks account it hit
  class_name      text,
  memo            text,
  amount          numeric(14,2) not null default 0,
  loaded_at       timestamptz not null default now()
);
alter table public.bt_qb_txn enable row level security;
drop policy if exists bt_qbtx_read on public.bt_qb_txn;
create policy bt_qbtx_read on public.bt_qb_txn for select to authenticated using (public.can_see_costs());
drop policy if exists bt_qbtx_write on public.bt_qb_txn;
create policy bt_qbtx_write on public.bt_qb_txn for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
grant select, insert, update, delete on public.bt_qb_txn to authenticated;
create index if not exists bt_qbtx_job_idx on public.bt_qb_txn (job_id, txn_date desc);
create index if not exists bt_qbtx_cust_idx on public.bt_qb_txn (qb_customer_id);

-- Purchase orders from the Job Tracker. Field supervisors, PMs and Operations can all start one. A field
-- supervisor's comes in as "requested" (no prices; field supervisors never see costs) and waits for the home's
-- PM or Operations to approve it, which opens it (then it shows on the buyer's Send a receipt page).
-- A PO a PM or Operations makes is approved when it's made.
alter table public.bt_purchase_orders drop constraint if exists bt_purchase_orders_status_check;
alter table public.bt_purchase_orders add constraint bt_purchase_orders_status_check check (status in ('draft','requested','open','closed','void'));
alter table public.bt_purchase_orders add column if not exists approved_by uuid references public.people (id) on delete set null;
alter table public.bt_purchase_orders add column if not exists approved_at timestamptz;
create or replace function public.bt_po_request(p_job text, p_kind text, p_vendor text, p_reason text, p_lines jsonb, p_notes text, p_assigned uuid)
returns text language plpgsql security definer set search_path = public as $$
declare v_me uuid := public.hub_person_id(); v_who text; v_name text; v_pm uuid; num text; k text := case when p_kind = 'labor' then 'labor' else 'material' end; v_lines jsonb;
begin
  if not public.hub_is('{admin,project_manager,field_supervisor}') then raise exception 'Only the team can request a purchase order.'; end if;
  select name, pm_id into v_name, v_pm from public.jobs where id = p_job;
  if v_name is null then raise exception 'Pick the home.'; end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'Say what the PO is for.'; end if;
  select name into v_who from public.people where id = v_me;
  select coalesce(jsonb_agg(jsonb_build_object('description', left(btrim(x->>'description'), 300), 'amount', 0)), '[]'::jsonb)
    into v_lines from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) x where btrim(coalesce(x->>'description', '')) <> '';
  num := public.bt_po_number_for(p_job, k);
  insert into public.bt_purchase_orders (po_number, job_id, kind, vendor, reason, lines, amount, status, requested_by, assigned_to, notes, source)
  values (num, p_job, k, coalesce(nullif(btrim(p_vendor), ''), 'To be filled in'), left(btrim(p_reason), 300), v_lines, 0, 'requested', v_me,
          coalesce(p_assigned, v_me), nullif(left(btrim(coalesce(p_notes, '')), 1000), ''), 'job_tracker');
  insert into public.notifications (title, detail, job_id, to_people, to_roles, source, posted_by_name)
  values (left('PO to approve: ' || v_name, 200),
          coalesce(v_who, 'Someone') || ' requested ' || num || ' (' || coalesce(nullif(btrim(p_vendor), ''), 'vendor not set') || ': ' || left(btrim(p_reason), 120) || '). Open Purchase orders in the Job Tracker to approve it.',
          p_job, case when v_pm is null then '{}'::uuid[] else array[v_pm] end, case when v_pm is null then array['admin'] else '{}'::text[] end, 'Purchase order', v_who);
  return num;
end $$;
revoke all on function public.bt_po_request(text, text, text, text, jsonb, text, uuid) from public;
grant execute on function public.bt_po_request(text, text, text, text, jsonb, text, uuid) to authenticated;

-------------------------------------------------------------------------------
-- Draws: construction loan money drawn for a home. Recorded from a private draw link (draw.html?t=<receipt-link token>,
-- edge function bt-receipt actions "draw_me" / "draw") by the people Operations turns it on for, or in BuildTrack.
-------------------------------------------------------------------------------
create table if not exists public.bt_draws (
  id            uuid primary key default gen_random_uuid(),
  job_id        text not null references public.jobs (id),
  amount        numeric(12,2) not null check (amount <> 0),
  draw_date     date not null,
  description   text not null,                 -- what was drawn, e.g. "Draw #3 - framing"
  note          text,
  channel       text not null default 'app' check (channel in ('app','link')),
  submitted_by  uuid references public.people (id),
  voided_at     timestamptz,
  voided_by     uuid,
  void_reason   text,
  created_at    timestamptz not null default now(),
  created_by    uuid
);
alter table public.bt_draws enable row level security;
drop policy if exists bt_draws_read on public.bt_draws;
create policy bt_draws_read on public.bt_draws for select to authenticated using (public.can_see_costs());
drop policy if exists bt_draws_insert on public.bt_draws;
create policy bt_draws_insert on public.bt_draws for insert to authenticated with check (public.can_edit_books());
drop policy if exists bt_draws_update on public.bt_draws;
create policy bt_draws_update on public.bt_draws for update to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
grant select, insert, update on public.bt_draws to authenticated;
create index if not exists bt_draws_job_idx on public.bt_draws (job_id, draw_date desc);

-- Who gets the "Record a draw" page: a person's receipt link with draws turned on (Operations decides).
alter table public.bt_receipt_links add column if not exists draws boolean not null default false;

-- Operations: turn the draw page on or off for someone (makes their link if they don't have one yet). Returns the link token.
create or replace function public.bt_draw_access(p_person uuid, p_on boolean) returns text
language plpgsql security definer set search_path = public as $$
declare t text;
begin
  if public.my_role() is distinct from 'admin' then raise exception 'Only Operations can change who records draws'; end if;
  select token into t from public.bt_receipt_links where person_id = p_person;
  if t is null then
    t := public.bt_receipt_token();
    insert into public.bt_receipt_links (person_id, token, active, draws) values (p_person, t, true, p_on);
  else
    update public.bt_receipt_links set draws = p_on, active = case when p_on then true else active end, updated_at = now() where person_id = p_person;
  end if;
  return t;
end $$;
grant execute on function public.bt_draw_access(uuid, boolean) to authenticated;

-- The Job Tracker's "Record a draw" button: your own draw link, if Operations turned draws on for you.
create or replace function public.bt_draw_link_for() returns text
language sql stable security definer set search_path = public as $$
  select l.token from public.bt_receipt_links l join public.people p on p.id = l.person_id
   where l.person_id = (public.hub_me()).id and l.active and l.draws and p.active
$$;
grant execute on function public.bt_draw_link_for() to authenticated;

-- ── Charge account POs from the staff purchase link ──
-- charge_account: bought on a Bison charge account; the store's invoice comes later, so no receipt photo is waited on.
-- fuel: 'truck' (goes to Administrative) or 'equipment' (goes to the home).
alter table public.bt_purchase_orders add column if not exists charge_account boolean not null default false;
alter table public.bt_purchase_orders add column if not exists fuel text;
alter table public.bt_purchase_orders drop constraint if exists bt_purchase_orders_fuel_check;
alter table public.bt_purchase_orders add constraint bt_purchase_orders_fuel_check check (fuel is null or fuel in ('truck','equipment'));
drop function if exists public.bt_receipt_po(uuid, text, text, numeric, text, text, text[]);
create or replace function public.bt_receipt_po(p_person uuid, p_job text, p_vendor text, p_amount numeric, p_reason text, p_kind text default 'material', p_split text[] default null, p_charge boolean default false, p_fuel text default null) returns text
language plpgsql volatile security definer set search_path = public as $$
declare num text; k text := case when p_kind = 'labor' then 'labor' else 'material' end;
  f text := case when p_fuel in ('truck','equipment') then p_fuel end; how text;
begin
  if not exists (select 1 from public.bt_receipt_links l join public.people p on p.id = l.person_id where l.person_id = p_person and l.active and p.active)
    then raise exception 'This receipt link is turned off'; end if;
  if not exists (select 1 from public.jobs where id = p_job) then raise exception 'Pick the home'; end if;
  num := public.bt_po_number_for(p_job, k);
  how := case when f = 'truck' then 'Charge account, truck fuel. ' when f = 'equipment' then 'Charge account, equipment fuel. ' when coalesce(p_charge,false) then 'Charge account, job material. ' else '' end;
  insert into public.bt_purchase_orders (po_number, job_id, kind, vendor, reason, lines, amount, status, requested_by, notes, source, split_job_ids, charge_account, fuel)
  values (num, p_job, k, coalesce(nullif(trim(p_vendor),''),'To be filled in'), coalesce(nullif(trim(p_reason),''),'Field purchase'),
    case when coalesce(p_amount,0) > 0 then jsonb_build_array(jsonb_build_object('description', coalesce(nullif(trim(p_reason),''),'Field purchase'), 'amount', p_amount)) else '[]'::jsonb end,
    greatest(coalesce(p_amount,0),0), 'open', p_person,
    how || case when coalesce(array_length(p_split,1),0) > 1 then 'Made from a receipt link. Split evenly between ' || (select string_agg(j.name, ', ' order by array_position(p_split, j.id)) from public.jobs j where j.id = any(p_split)) || '.' else 'Made from a receipt link.' end,
    'receipt_link', case when coalesce(array_length(p_split,1),0) > 1 then p_split end, coalesce(p_charge,false) or f is not null, f);
  return num;
end $$;
revoke all on function public.bt_receipt_po(uuid, text, text, numeric, text, text, text[], boolean, text) from public, anon, authenticated;
grant execute on function public.bt_receipt_po(uuid, text, text, numeric, text, text, text[], boolean, text) to service_role;

-------------------------------------------------------------------------------
-- Lien waivers (Job Tracker: + Add > Lien waiver). The home's PM or Operations fills one in for a sub or supplier;
-- the sub signs on their phone from a private link (lw-sign.html?t=TOKEN, function bt-lw-sign). The wording is
-- saved on the row when it's made and can't be changed afterwards. Only the status (void) and email stamps can.
-------------------------------------------------------------------------------
create table if not exists public.bt_lien_waivers (
  id            uuid primary key default gen_random_uuid(),
  job_id        text not null references public.jobs (id) on delete cascade,
  vendor_id     text,
  company       text not null,
  signer_name   text,
  signer_email  text,
  signer_phone  text,
  kind          text not null check (kind in ('conditional_progress','unconditional_progress','conditional_final','unconditional_final')),
  amount        numeric(14,2) not null check (amount >= 0),
  through_date  date,
  payment_ref   text,
  exceptions    text,
  body          text not null,
  doc_hash      text,
  token         text unique default public.bt_receipt_token(),
  status        text not null default 'sent' check (status in ('sent','signed','void')),
  created_by    uuid default public.hub_person_id(),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  emailed_at    timestamptz,
  email_note    text,
  voided_at     timestamptz,
  signed_at     timestamptz,
  sig_name      text,
  sig_title     text,
  sig_image     text,
  sig_ip        text,
  sig_agent     text,
  pdf_path      text,
  jt_doc_id     text
);
create index if not exists bt_lw_job_idx on public.bt_lien_waivers (job_id);
alter table public.bt_lien_waivers enable row level security;
drop policy if exists bt_lw_read on public.bt_lien_waivers;
drop policy if exists bt_lw_insert on public.bt_lien_waivers;
drop policy if exists bt_lw_update on public.bt_lien_waivers;
create policy bt_lw_read   on public.bt_lien_waivers for select to authenticated using (public.can_see_costs() or public.bt_is_job_pm(job_id));
create policy bt_lw_insert on public.bt_lien_waivers for insert to authenticated with check (public.bt_can_manage_job(job_id) and status = 'sent' and signed_at is null and sig_image is null);
create policy bt_lw_update on public.bt_lien_waivers for update to authenticated using (public.bt_can_manage_job(job_id) and status = 'sent') with check (public.bt_can_manage_job(job_id) and status in ('sent','void'));
-- After it's made, people in the app can only void it or stamp that it was emailed; the wording and amounts stay as sent.
revoke update on public.bt_lien_waivers from authenticated, anon;
grant select, insert on public.bt_lien_waivers to authenticated;
grant update (status, voided_at, emailed_at, email_note, updated_at) on public.bt_lien_waivers to authenticated;
create or replace function public.bt_lw_hash() returns trigger language plpgsql as $$
begin
  new.doc_hash := encode(sha256(convert_to(jsonb_build_object('job', new.job_id, 'company', new.company, 'kind', new.kind, 'amount', new.amount,
    'through', new.through_date, 'ref', coalesce(new.payment_ref,''), 'exceptions', coalesce(new.exceptions,''), 'body', new.body)::text, 'UTF8')), 'hex');
  return new;
end $$;
drop trigger if exists bt_lw_hash on public.bt_lien_waivers;
create trigger bt_lw_hash before insert on public.bt_lien_waivers for each row execute function public.bt_lw_hash();
do $$ begin
  execute 'alter table public.bt_lien_waivers replica identity full';
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'bt_lien_waivers') then
    execute 'alter publication supabase_realtime add table public.bt_lien_waivers';
  end if;
end $$;

-------------------------------------------------------------------------------
-- Work done → budget → draws. Banks fund each budget line by how much of it is done, so BuildTrack reads the
-- Job Tracker's checklist straight from the same database (nothing is copied, so the two can't drift apart):
--   bt_code_tasks     which Job Tracker tasks show each cost code's work is done (a starting map; editable)
--   bt_work_override  a PM/Operations % for partly-done work (e.g. drywall 50%), used instead of the checklist %
--   bt_work_progress  live % complete per home and cost code
--   bt_draw_lines     which lines (and what %) each draw covered, so nothing is drawn twice
--   bt_draw_ready     what's done but not drawn yet, in dollars, per home and line
-------------------------------------------------------------------------------
create table if not exists public.bt_code_tasks (
  cost_code_id text not null references public.bt_cost_codes (id) on delete cascade,
  task_key     text not null,                   -- Job Tracker task key, e.g. p3-framing
  cond         jsonb not null default '{}'::jsonb, -- the task's own "only on homes with…" rule, copied from the build template
  primary key (cost_code_id, task_key)
);
alter table public.bt_code_tasks enable row level security;
drop policy if exists bt_ct_read on public.bt_code_tasks;
drop policy if exists bt_ct_write on public.bt_code_tasks;
create policy bt_ct_read  on public.bt_code_tasks for select to authenticated using (true);
create policy bt_ct_write on public.bt_code_tasks for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());
grant select, insert, update, delete on public.bt_code_tasks to authenticated;
do $$ begin
  if not exists (select 1 from public.bt_code_tasks) then
    insert into public.bt_code_tasks (cost_code_id, task_key, cond)
    select c.id, m.k, m.cond from (values
      ('1001','p1-pre-build','{}'::jsonb),
      ('1101','p1-pre-build','{}'::jsonb),
      ('1102','p1-pre-build','{}'::jsonb),
      ('2001','p2-install-footers','{}'::jsonb),
      ('2002','p2-install-footers','{}'::jsonb),
      ('2003','p2-install-block','{"foundation":"crawl","homeType":"site"}'::jsonb),
      ('2004','p2-install-block','{"foundation":"crawl","homeType":"site"}'::jsonb),
      ('2005','p2-install-block','{"foundation":"crawl","homeType":"site"}'::jsonb),
      ('2006','p2-install-block','{"foundation":"crawl","homeType":"site"}'::jsonb),
      ('2006','m3-install-piers','{"homeType":"mfg"}'::jsonb),
      ('2101','p2-site-prep-excavation','{}'::jsonb),
      ('2101','m3-bush-hog-site','{"homeType":"mfg"}'::jsonb),
      ('2102','p2-site-prep-excavation','{}'::jsonb),
      ('2102','m3-bush-hog-site','{"homeType":"mfg"}'::jsonb),
      ('2104','p5-exterior-final','{"homeType":"site"}'::jsonb),
      ('2104','m5-final-grade','{"homeType":"mfg"}'::jsonb),
      ('2105','p5-exterior-final','{"homeType":"site"}'::jsonb),
      ('2105','m5-final-grade','{"homeType":"mfg"}'::jsonb),
      ('2107','p2-site-prep-excavation','{}'::jsonb),
      ('2108','p2-site-prep-excavation','{}'::jsonb),
      ('2109','p2-site-prep-excavation','{}'::jsonb),
      ('2110','p2-site-prep-excavation','{}'::jsonb),
      ('2112','p5-exterior-final','{"homeType":"site"}'::jsonb),
      ('2113','p2-site-prep-excavation','{}'::jsonb),
      ('2115','p2-site-prep-excavation','{}'::jsonb),
      ('2116','p2-site-prep-excavation','{}'::jsonb),
      ('2201','p2-pour-slab','{"foundation":"slab","homeType":"site"}'::jsonb),
      ('2202','p2-pour-slab','{"foundation":"slab","homeType":"site"}'::jsonb),
      ('2203','p3-additional-concrete','{"homeType":"site"}'::jsonb),
      ('2204','p3-additional-concrete','{"homeType":"site"}'::jsonb),
      ('2205','p2-pour-slab','{"foundation":"slab","homeType":"site"}'::jsonb),
      ('2206','p2-pour-slab','{"foundation":"slab","homeType":"site"}'::jsonb),
      ('2210','p3-additional-concrete','{"homeType":"site"}'::jsonb),
      ('2211','p3-additional-concrete','{"homeType":"site"}'::jsonb),
      ('2301','p1-pre-build','{}'::jsonb),
      ('2302','p1-pre-build','{}'::jsonb),
      ('2303','p3-water-line','{"homeType":"site"}'::jsonb),
      ('2303','m3-run-water-line','{"homeType":"mfg"}'::jsonb),
      ('2304','p2-install-septic','{"sewer":"septic","homeType":"site"}'::jsonb),
      ('2304','m3-install-septic-system','{"homeType":"mfg","sewer":"septic"}'::jsonb),
      ('2304','m4-connect-septic','{"homeType":"mfg","sewer":"septic"}'::jsonb),
      ('2306','p1-pre-build','{}'::jsonb),
      ('2307','p2-install-sewer-line','{"sewer":"sewer","homeType":"site"}'::jsonb),
      ('2307','m4-connect-sewer','{"homeType":"mfg","sewer":"sewer"}'::jsonb),
      ('2308','p1-pre-build','{}'::jsonb),
      ('2308','m3-run-electric-line','{"homeType":"mfg"}'::jsonb),
      ('2309','p3-gas-rough-in','{"homeType":"site","extras":"gas"}'::jsonb),
      ('3001','p3-framing','{"homeType":"site"}'::jsonb),
      ('3101','p3-lumber-package','{"homeType":"site"}'::jsonb),
      ('3101','p3-framing','{"homeType":"site"}'::jsonb),
      ('3102','p3-framing','{"homeType":"site"}'::jsonb),
      ('3104','p3-window-package-doors','{"homeType":"site"}'::jsonb),
      ('3106','p3-window-package-doors','{"homeType":"site"}'::jsonb),
      ('3106','p4-garage-door','{"homeType":"site"}'::jsonb),
      ('3110','p3-deck-lumber-package','{"homeType":"site","porch":["wood","both"]}'::jsonb),
      ('3110','p3-install-decks','{"homeType":"site","porch":["wood","both"]}'::jsonb),
      ('3110','m4-build-decks','{"homeType":"mfg"}'::jsonb),
      ('3111','p3-install-decks','{"homeType":"site","porch":["wood","both"]}'::jsonb),
      ('3111','m4-build-decks','{"homeType":"mfg"}'::jsonb),
      ('3201','p3-roofing','{"homeType":"site"}'::jsonb),
      ('3202','p3-roofing','{"homeType":"site"}'::jsonb),
      ('3301','p2-plumbing-under-slab-rough-in','{"foundation":"slab","homeType":"site"}'::jsonb),
      ('3301','p3-plumbing-rough-in','{"homeType":"site"}'::jsonb),
      ('3301','p4-plumbing-trim-out','{"homeType":"site"}'::jsonb),
      ('3301','m4-connect-plumbing','{"homeType":"mfg"}'::jsonb),
      ('3302','p3-plumbing-rough-in','{"homeType":"site"}'::jsonb),
      ('3303','p4-plumbing-trim-out','{"homeType":"site"}'::jsonb),
      ('3304','p3-plumbing-rough-in','{"homeType":"site"}'::jsonb),
      ('3304','p4-plumbing-trim-out','{"homeType":"site"}'::jsonb),
      ('3401','p3-electrical-rough-in','{"homeType":"site"}'::jsonb),
      ('3401','p4-electrical-trim-out','{"homeType":"site"}'::jsonb),
      ('3401','p4-electrical-state-final','{"homeType":"site"}'::jsonb),
      ('3401','m4-connect-electric','{"homeType":"mfg"}'::jsonb),
      ('3403','p4-electrical-trim-out','{"homeType":"site"}'::jsonb),
      ('3501','p3-hvac-rough-in','{"homeType":"site"}'::jsonb),
      ('3501','p4-hvac-trim-out','{"homeType":"site"}'::jsonb),
      ('3501','m4-install-hvac','{"homeType":"mfg"}'::jsonb),
      ('3502','p3-hvac-rough-in','{"homeType":"site"}'::jsonb),
      ('3502','p4-hvac-trim-out','{"homeType":"site"}'::jsonb),
      ('3502','p4-hvac-state-final','{"homeType":"site"}'::jsonb),
      ('3502','m4-install-hvac','{"homeType":"mfg"}'::jsonb),
      ('3601','p4-fireplace','{"homeType":"site","extras":"fireplace"}'::jsonb),
      ('3602','p4-fireplace','{"homeType":"site","extras":"fireplace"}'::jsonb),
      ('3604','p3-siding','{"homeType":"site"}'::jsonb),
      ('3605','p3-siding','{"homeType":"site"}'::jsonb),
      ('4101','p3-insulation','{"homeType":"site"}'::jsonb),
      ('4101','p4-insulation-trimout','{"homeType":"site"}'::jsonb),
      ('4103','p3-insulation','{"homeType":"site"}'::jsonb),
      ('4103','p4-insulation-trimout','{"homeType":"site"}'::jsonb),
      ('4201','p4-drywall','{"homeType":"site"}'::jsonb),
      ('4202','p4-drywall','{"homeType":"site"}'::jsonb),
      ('4301','p4-paint-rough-in','{"homeType":"site"}'::jsonb),
      ('4301','p4-paint-trim-out','{"homeType":"site"}'::jsonb),
      ('4302','p4-paint-rough-in','{"homeType":"site"}'::jsonb),
      ('4302','p4-paint-trim-out','{"homeType":"site"}'::jsonb),
      ('4401','p4-cabinets','{"homeType":"site"}'::jsonb),
      ('4402','p4-cabinets','{"homeType":"site"}'::jsonb),
      ('4403','p4-cabinets','{"homeType":"site"}'::jsonb),
      ('4601','p4-door-trim','{"homeType":"site"}'::jsonb),
      ('4601','m4-interior-trim-out','{"homeType":"mfg"}'::jsonb),
      ('4602','p4-door-trim','{"homeType":"site"}'::jsonb),
      ('4602','m4-interior-trim-out','{"homeType":"mfg"}'::jsonb),
      ('4606','p4-door-trim','{"homeType":"site"}'::jsonb),
      ('4607','p4-door-trim','{"homeType":"site"}'::jsonb),
      ('4609','p4-door-trim','{"homeType":"site"}'::jsonb),
      ('4701','p4-floors','{"homeType":"site"}'::jsonb),
      ('4702','p4-floors','{"homeType":"site"}'::jsonb),
      ('4705','p4-floors','{"homeType":"site"}'::jsonb),
      ('4801','p4-tile','{"homeType":"site","extras":["tileShower","tileFloor","tileBacksplash"]}'::jsonb),
      ('4802','p4-tile','{"homeType":"site","extras":["tileShower","tileFloor","tileBacksplash"]}'::jsonb),
      ('4901','p4-punchout','{"homeType":"site"}'::jsonb),
      ('4911','p4-punchout','{"homeType":"site"}'::jsonb),
      ('4912','p4-punchout','{"homeType":"site"}'::jsonb),
      ('4913','p4-punchout','{"homeType":"site"}'::jsonb),
      ('4921','p4-appliances','{"homeType":"site"}'::jsonb),
      ('4922','p4-appliances','{"homeType":"site"}'::jsonb),
      ('5101','p3-siding','{"homeType":"site"}'::jsonb),
      ('5101','m4-tie-in-siding','{"homeType":"mfg"}'::jsonb),
      ('5102','p3-siding','{"homeType":"site"}'::jsonb),
      ('5103','p3-siding','{"homeType":"site"}'::jsonb),
      ('5106','p3-siding','{"homeType":"site"}'::jsonb),
      ('5107','p3-gutters','{"homeType":"site"}'::jsonb),
      ('5107','m4-install-gutters','{"homeType":"mfg"}'::jsonb),
      ('5201','p4-paint-trim-out','{"homeType":"site"}'::jsonb),
      ('5202','p4-paint-trim-out','{"homeType":"site"}'::jsonb),
      ('6101','p5-exterior-final','{"homeType":"site"}'::jsonb),
      ('6101','m4-install-landscaping','{"homeType":"mfg"}'::jsonb),
      ('6102','p5-exterior-final','{"homeType":"site"}'::jsonb),
      ('6102','m4-install-landscaping','{"homeType":"mfg"}'::jsonb),
      ('6103','p5-exterior-final','{"homeType":"site"}'::jsonb),
      ('6203','p5-final-clean','{"homeType":"site"}'::jsonb),
      ('6203','m5-final-clean','{"homeType":"mfg"}'::jsonb),
      ('6301','p5-close-out','{"homeType":"site"}'::jsonb),
      ('6301','m5-close-out','{"homeType":"mfg"}'::jsonb)
    ) as m(code, k, cond) join public.bt_cost_codes c on c.code = m.code
    on conflict do nothing;
  end if;
end $$;

-- Does a task apply to a home with these options? Same rule as the Job Tracker: an unanswered option counts as yes.
create or replace function public.bt_task_applies(p_opts jsonb, p_cond jsonb) returns boolean language plpgsql immutable as $$
declare k text; v jsonb; a jsonb; want jsonb;
begin
  for k, v in select * from jsonb_each(coalesce(p_cond, '{}'::jsonb)) loop
    a := p_opts -> k;
    if a is null or a = 'null'::jsonb or a = '""'::jsonb then continue; end if;
    want := case when jsonb_typeof(v) = 'array' then v else jsonb_build_array(v) end;
    if jsonb_typeof(a) = 'array' then
      if not exists (select 1 from jsonb_array_elements(want) w where a @> jsonb_build_array(w)) then return false; end if;
    elsif not (want @> jsonb_build_array(a)) then return false;
    end if;
  end loop;
  return true;
end $$;

create table if not exists public.bt_work_override (
  job_id       text not null references public.jobs (id) on delete cascade,
  cost_code_id text not null references public.bt_cost_codes (id) on delete cascade,
  pct          numeric(5,2) not null check (pct >= 0 and pct <= 100),
  note         text,
  set_by       uuid default public.hub_person_id(),
  set_at       timestamptz not null default now(),
  primary key (job_id, cost_code_id)
);
alter table public.bt_work_override enable row level security;
drop policy if exists bt_wo_read on public.bt_work_override;
drop policy if exists bt_wo_write on public.bt_work_override;
create policy bt_wo_read  on public.bt_work_override for select to authenticated using (public.can_see_costs() or public.bt_is_job_pm(job_id));
create policy bt_wo_write on public.bt_work_override for all to authenticated using (public.bt_can_manage_job(job_id)) with check (public.bt_can_manage_job(job_id));
grant select, insert, update, delete on public.bt_work_override to authenticated;

create or replace view public.bt_work_progress with (security_invoker = true) as
  with j as (
    select jb.id job_id, coalesce(d.data -> 'opts', '{}'::jsonb) || jsonb_strip_nulls(jsonb_build_object('homeType', jb.home_type)) opts,
           coalesce(d.data -> 'state', '{}'::jsonb) st
      from public.jobs jb left join public.jt_job_details d on d.job_id = jb.id),
  t as (
    select j.job_id, m.cost_code_id, m.task_key, j.st -> m.task_key x
      from j join public.bt_code_tasks m on public.bt_task_applies(j.opts, m.cond)),
  g as (
    select job_id, cost_code_id,
           count(*) filter (where coalesce(x ->> 'na', '') <> 'true') tasks_total,
           count(*) filter (where coalesce(x ->> 'na', '') <> 'true' and x ->> 'done' = 'true') tasks_done,
           max(nullif(x ->> 'doneOn', '')) filter (where x ->> 'done' = 'true') last_done_on,
           jsonb_agg(jsonb_build_object('key', task_key, 'done', x ->> 'done' = 'true', 'na', x ->> 'na' = 'true') order by task_key) tasks
      from t group by 1, 2)
  select coalesce(g.job_id, o.job_id) job_id, coalesce(g.cost_code_id, o.cost_code_id) cost_code_id,
         coalesce(g.tasks_total, 0) tasks_total, coalesce(g.tasks_done, 0) tasks_done,
         case when g.tasks_total > 0 then round(100.0 * g.tasks_done / g.tasks_total, 2) end auto_pct,
         o.pct override_pct, o.note override_note,
         coalesce(o.pct, case when g.tasks_total > 0 then round(100.0 * g.tasks_done / g.tasks_total, 2) end) pct,
         g.last_done_on, coalesce(g.tasks, '[]'::jsonb) tasks
    from g full join public.bt_work_override o on o.job_id = g.job_id and o.cost_code_id = g.cost_code_id;
grant select on public.bt_work_progress to authenticated;

create table if not exists public.bt_draw_lines (
  id           uuid primary key default gen_random_uuid(),
  draw_id      uuid not null references public.bt_draws (id) on delete cascade,
  job_id       text not null references public.jobs (id),
  cost_code_id text not null references public.bt_cost_codes (id),
  pct          numeric(5,2) not null check (pct > 0 and pct <= 100),  -- share of the line's budget this draw covered
  amount       numeric(12,2) not null,
  created_at   timestamptz not null default now()
);
create index if not exists bt_dl_job_idx on public.bt_draw_lines (job_id, cost_code_id);
alter table public.bt_draw_lines enable row level security;
drop policy if exists bt_dl_read on public.bt_draw_lines;
drop policy if exists bt_dl_insert on public.bt_draw_lines;
create policy bt_dl_read   on public.bt_draw_lines for select to authenticated using (public.can_see_costs());
create policy bt_dl_insert on public.bt_draw_lines for insert to authenticated with check (public.can_edit_books());
grant select, insert on public.bt_draw_lines to authenticated;

create or replace view public.bt_draw_ready with (security_invoker = true) as
  with dl as (
    select l.job_id, l.cost_code_id, sum(l.pct) drawn_pct, sum(l.amount) drawn_amount
      from public.bt_draw_lines l join public.bt_draws d on d.id = l.draw_id and d.voided_at is null group by 1, 2)
  select b.job_id, b.cost_code_id, b.budgeted_amount budget, coalesce(w.pct, 0) pct, w.auto_pct, w.override_pct, w.last_done_on,
         w.tasks_total, w.tasks_done, coalesce(dl.drawn_pct, 0) drawn_pct, coalesce(dl.drawn_amount, 0) drawn_amount,
         greatest(coalesce(w.pct, 0) - coalesce(dl.drawn_pct, 0), 0) ready_pct,
         round(b.budgeted_amount * greatest(coalesce(w.pct, 0) - coalesce(dl.drawn_pct, 0), 0) / 100, 2) ready_amount,
         coalesce(dl.drawn_pct, 0) > coalesce(w.pct, 0) + 0.01 over_drawn
    from public.bt_budget_lines b
    left join public.bt_work_progress w on w.job_id = b.job_id and w.cost_code_id = b.cost_code_id
    left join dl on dl.job_id = b.job_id and dl.cost_code_id = b.cost_code_id
   where b.budgeted_amount > 0;
grant select on public.bt_draw_ready to authenticated;

do $$
declare t text;
begin
  foreach t in array array['bt_work_override','bt_draw_lines','bt_code_tasks','bt_draws','bt_budget_lines'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- What the billing inbox reader thinks a document is: invoice, receipt, payment (a paid confirmation for a bill we already have), credit.
alter table public.bt_inbox_queue add column if not exists doc_kind text;
alter table public.bt_invoices add column if not exists qb_kind text;            -- Bill, VendorCredit or Purchase, once pushed from BuildTrack
alter table public.bt_invoices add column if not exists qb_pushed_at timestamptz;
alter table public.bt_invoices add column if not exists qb_pushed_by uuid;
alter table public.bt_invoices add column if not exists qb_pushing_at timestamptz;
alter table public.bt_inbox_queue add column if not exists sent_back_note text;   -- why an approved invoice was sent back to the queue (cleared when it's approved again)
alter table public.bt_inbox_queue add column if not exists sent_back_by uuid references public.people (id);
alter table public.bt_inbox_queue add column if not exists sent_back_at timestamptz;

-- ── Lender on each draw ──
-- The lender is set once per home in the Job Tracker's Setup File (jt_job_details.data.setup.info.lender).
-- Every new draw fills it in by itself: from the setup file, else from that home's last draw.
alter table public.bt_draws add column if not exists lender text;
create or replace function public.bt_job_lender(p_job text) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    nullif(trim((select d.data->'setup'->'info'->>'lender' from public.jt_job_details d where d.job_id = p_job)), ''),
    (select x.lender from public.bt_draws x where x.job_id = p_job and x.lender is not null and x.voided_at is null order by x.draw_date desc, x.created_at desc limit 1));
$$;
grant execute on function public.bt_job_lender(text) to authenticated, service_role;
create or replace function public.bt_draws_fill_lender() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if nullif(trim(coalesce(new.lender, '')), '') is null then new.lender := public.bt_job_lender(new.job_id); end if;
  return new;
end $$;
drop trigger if exists bt_draws_fill_lender on public.bt_draws;
create trigger bt_draws_fill_lender before insert on public.bt_draws for each row execute function public.bt_draws_fill_lender();

-- ── Draw fee, from the lender's contact ──
-- A lender is a Contact with type "Lender"; its fee is in vendors.extra.drawFee = {flat: $ per draw, pct: % of each draw}.
alter table public.bt_draws add column if not exists draw_fee numeric(12,2);
create or replace function public.bt_lender_fee(p_lender text, p_amount numeric) returns numeric
language sql stable security definer set search_path = public as $$
  select round((coalesce((v.extra->'drawFee'->>'flat')::numeric, 0) + coalesce((v.extra->'drawFee'->>'pct')::numeric, 0) / 100 * abs(coalesce(p_amount, 0)))::numeric, 2)
  from public.vendors v
  where nullif(trim(coalesce(p_lender, '')), '') is not null
    and 'Lender' = any(v.types) and lower(trim(v.company)) = lower(trim(p_lender))
    and v.extra ? 'drawFee'
  limit 1;
$$;
grant execute on function public.bt_lender_fee(text, numeric) to authenticated, service_role;
create or replace function public.bt_draws_fill_lender() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if nullif(trim(coalesce(new.lender, '')), '') is null then new.lender := public.bt_job_lender(new.job_id); end if;
  if new.draw_fee is null then new.draw_fee := public.bt_lender_fee(new.lender, new.amount); end if;
  return new;
end $$;

-------------------------------------------------------------------------------
-- Customer billing (custom homes). Costs and hours come from QuickBooks (read-only: functions/_shared/jobcosts.ts),
-- BuildTrack adds the billing rules, keeps track of what has been invoiced, and makes the invoice.
-- Billing rates and customer invoices are for Operations and accounting only.
-------------------------------------------------------------------------------
-- The homes marked Custom in the Job Tracker (Setup File: "Is this a spec home or a custom?").
create or replace function public.bt_custom_jobs() returns setof text
language sql stable security definer set search_path = public as $$
  select d.job_id from public.jt_job_details d where d.data->'opts'->>'saleType' = 'custom'
$$;
revoke all on function public.bt_custom_jobs() from public;
grant execute on function public.bt_custom_jobs() to authenticated, service_role;

create table if not exists public.bt_bill_homes (          -- billing setup, one row per custom home
  job_id          text primary key references public.jobs (id) on delete cascade,
  fee_pct         numeric(5,2) check (fee_pct >= 0 and fee_pct <= 100),
  fee_on_hours    boolean not null default true,
  customer_name   text,
  qb_customer_id  text,                                    -- set by hand when the QuickBooks name doesn't match the home
  updated_at      timestamptz not null default now()
);
create table if not exists public.bt_bill_people (         -- what the customer is charged per hour (never what the person is paid)
  person_key  text primary key,                            -- lower-case name as QuickBooks has it
  name        text not null,
  rate        numeric(8,2) check (rate >= 0),
  updated_at  timestamptz not null default now()
);
create table if not exists public.bt_bill_job_rates (      -- a different billing rate for one person on one home (no row = their typical rate)
  job_id      text not null,
  person_key  text not null,
  rate        numeric(8,2) not null check (rate >= 0),
  updated_at  timestamptz not null default now(),
  primary key (job_id, person_key)
);
create table if not exists public.bt_bill_code_rules (     -- how each cost code is billed, on every custom home (no row = at cost)
  cost_code_id text primary key references public.bt_cost_codes (id) on delete cascade,
  mode         text not null default 'cost' check (mode in ('cost','set'))
);
create table if not exists public.bt_bill_prices (         -- the set price for a code on one home
  job_id       text not null references public.jobs (id) on delete cascade,
  cost_code_id text not null references public.bt_cost_codes (id) on delete cascade,
  price        numeric(12,2) not null check (price >= 0),
  primary key (job_id, cost_code_id)
);
-- One row per QuickBooks cost line (custom homes) or time entry (every home). Rows are updated in place, never replaced,
-- so an invoice line always points at the cost it billed. gone = no longer in QuickBooks.
create table if not exists public.bt_bill_costs (
  id            text primary key,                          -- <txn type>:<txn id>:<line id>
  job_id        text not null references public.jobs (id) on delete cascade,
  kind          text not null default 'cost' check (kind in ('cost','hours')),
  txn_type      text, txn_id text, txn_date date, doc_num text,
  name          text, item text, account text, memo text,
  amount        numeric(14,2) not null default 0,
  hours         numeric(8,2),
  cost_code_id  text references public.bt_cost_codes (id) on delete set null,
  code_set      boolean not null default false,            -- code picked by hand: the refresh leaves it alone
  skip          boolean not null default false,            -- left off invoices
  skip_set      boolean not null default false,            -- left off / put back by hand
  skip_why      text,
  gone          boolean not null default false,
  synced_at     timestamptz not null default now()
);
create index if not exists bt_bc_job_idx on public.bt_bill_costs (job_id, txn_date desc);
alter table public.bt_bill_costs add column if not exists bill_amount numeric(14,2);
alter table public.bt_bill_costs add column if not exists pushed boolean not null default false;  -- pushed to the next invoice from the Billing tab
alter table public.bt_bill_homes add column if not exists draft jsonb not null default '{}'::jsonb;    -- the next invoice being put together: combined lines, edits, other lines  -- billed amount typed by hand (no value = bill what it cost); the refresh leaves it alone
create table if not exists public.bt_cust_invoices (
  id            uuid primary key default gen_random_uuid(),
  job_id        text not null references public.jobs (id),
  number        text not null,
  inv_date      date not null,
  due_date      date,
  customer_name text,
  note          text,
  fee_pct       numeric(5,2) not null default 0,
  subtotal      numeric(12,2) not null,
  fee           numeric(12,2) not null,
  total         numeric(12,2) not null,
  status        text not null default 'draft' check (status in ('draft','sent','paid','void')),
  created_at    timestamptz not null default now(), created_by uuid,
  voided_at     timestamptz, voided_by uuid
);
alter table public.bt_cust_invoices add column if not exists hide_amounts boolean not null default false;  -- print only the total, not each line's amount
create unique index if not exists bt_ci_num_idx on public.bt_cust_invoices (number) where status <> 'void';
create index if not exists bt_ci_job_idx on public.bt_cust_invoices (job_id, inv_date desc);
create table if not exists public.bt_cust_invoice_lines (
  id            uuid primary key default gen_random_uuid(),
  invoice_id    uuid not null references public.bt_cust_invoices (id) on delete cascade,
  job_id        text not null references public.jobs (id),
  sort          integer not null default 0,
  kind          text not null check (kind in ('cost','hours','set','other')),
  cost_id       text references public.bt_bill_costs (id) on delete set null,
  cost_code_id  text references public.bt_cost_codes (id) on delete set null,
  person        text,
  description   text not null,
  hours         numeric(8,2), rate numeric(8,2),
  amount        numeric(12,2) not null,
  live          boolean not null default true              -- false once the invoice is voided
);
alter table public.bt_cust_invoice_lines add column if not exists part_of uuid references public.bt_cust_invoice_lines (id) on delete cascade; -- folded into a combined line
create unique index if not exists bt_cil_once_idx on public.bt_cust_invoice_lines (cost_id) where live and cost_id is not null; -- a cost is billed once
create index if not exists bt_cil_job_idx on public.bt_cust_invoice_lines (job_id);
alter table public.bt_ap_settings add column if not exists bill_costs_at timestamptz;

do $$
declare t text;
begin
  foreach t in array array['bt_bill_homes','bt_bill_people','bt_bill_job_rates','bt_bill_code_rules','bt_bill_prices','bt_bill_costs'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_books', t);
    execute format('create policy %I on public.%I for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books())', t || '_books', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
  -- Invoices are only made and voided through the functions below.
  foreach t in array array['bt_cust_invoices','bt_cust_invoice_lines'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_read', t);
    execute format('create policy %I on public.%I for select to authenticated using (public.can_edit_books())', t || '_read', t);
    execute format('revoke insert, update, delete on public.%I from authenticated, anon', t);
    execute format('grant select on public.%I to authenticated', t);
  end loop;
  -- A home's PM can read its billing and customer invoices (to look over and approve what's sent to them).
  foreach t in array array['bt_bill_homes','bt_bill_job_rates','bt_bill_prices','bt_bill_costs','bt_cust_invoices','bt_cust_invoice_lines'] loop
    execute format('drop policy if exists %I on public.%I', t || '_pm_read', t);
    execute format('create policy %I on public.%I for select to authenticated using (exists (select 1 from public.jobs j where j.id = %I.job_id and j.pm_id = public.hub_person_id()))', t || '_pm_read', t, t);
  end loop;
  foreach t in array array['bt_bill_people','bt_bill_code_rules'] loop
    execute format('drop policy if exists %I on public.%I', t || '_pm_read', t);
    execute format('create policy %I on public.%I for select to authenticated using (coalesce(public.my_role(), '''') = ''project_manager'')', t || '_pm_read', t);
  end loop;
end $$;

-- Make an invoice. p = {job_id, number?, inv_date, due_date?, customer_name?, note?, fee_pct, fee_on_hours,
--   cost_ids:[…], set:[{cost_code_id, amount}], other:[{description, amount, fee}]}. Amounts come from the saved costs and rates.
create or replace function public.bt_cust_invoice_make(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_job text := p->>'job_id'; v_date date := coalesce((p->>'inv_date')::date, current_date); v_pct numeric := coalesce((p->>'fee_pct')::numeric, 0);
        v_id uuid; v_num text := nullif(btrim(p->>'number'), ''); v_sort int := 0; v_sub numeric := 0; v_base numeric := 0; v_rate numeric; v_amt numeric;
        v_price numeric; v_done numeric; v_code text; v_want int; v_got int := 0; r record; x jsonb;
begin
  if not public.can_edit_books() then raise exception 'Only Operations and accounting can make customer invoices.'; end if;
  if v_job is null or v_job not in (select public.bt_custom_jobs()) then raise exception 'This home isn''t marked Custom in the Job Tracker.'; end if;
  if v_pct < 0 or v_pct > 100 then raise exception 'The fee has to be between 0 and 100%%.'; end if;
  perform pg_advisory_xact_lock(hashtext('bt_cust_invoice'));
  if v_num is null then
    select to_char(v_date, 'MMDDYY') || lpad((n)::text, 2, '0') into v_num from generate_series(1, 99) n
     where not exists (select 1 from public.bt_cust_invoices i where i.status <> 'void' and i.number = to_char(v_date, 'MMDDYY') || lpad(n::text, 2, '0')) order by n limit 1;
  elsif exists (select 1 from public.bt_cust_invoices i where i.status <> 'void' and i.number = v_num) then raise exception 'Invoice number % is already used.', v_num;
  end if;
  insert into public.bt_cust_invoices (job_id, number, inv_date, due_date, customer_name, note, fee_pct, subtotal, fee, total, created_by, hide_amounts)
  values (v_job, v_num, v_date, coalesce((p->>'due_date')::date, v_date + 30), nullif(btrim(p->>'customer_name'), ''), nullif(btrim(p->>'note'), ''), v_pct, 0, 0, 0, public.hub_person_id(), coalesce((p->>'hide_amounts')::boolean, false))
  returning id into v_id;

  select count(distinct e) into v_want from jsonb_array_elements_text(coalesce(p->'cost_ids', '[]'::jsonb)) e;
  for r in select c.*, cc.name code_name, coalesce(ru.mode, 'cost') mode from public.bt_bill_costs c
             left join public.bt_cost_codes cc on cc.id = c.cost_code_id left join public.bt_bill_code_rules ru on ru.cost_code_id = c.cost_code_id
            where c.job_id = v_job and c.id in (select jsonb_array_elements_text(coalesce(p->'cost_ids', '[]'::jsonb)))
            order by c.kind, cc.code nulls last, c.txn_date, c.id for update of c loop
    v_got := v_got + 1; v_sort := v_sort + 1;
    if r.gone or r.skip then raise exception '"%" on % is left off invoices. Refresh the page.', coalesce(r.name, r.item, 'A cost'), r.txn_date; end if;
    if exists (select 1 from public.bt_cust_invoice_lines l where l.live and l.cost_id = r.id) then raise exception '"%" on % is already on an invoice. Refresh the page.', coalesce(r.name, r.item, 'A cost'), r.txn_date; end if;
    if r.kind = 'hours' then
      select coalesce((select jr.rate from public.bt_bill_job_rates jr where jr.job_id = v_job and jr.person_key = lower(btrim(r.name))),
                      (select bp.rate from public.bt_bill_people bp where bp.person_key = lower(btrim(r.name)))) into v_rate;
      if v_rate is null then raise exception 'Set a billing rate for % first.', r.name; end if;
      v_amt := round(coalesce(r.hours, 0) * v_rate, 2);
      if coalesce((p->>'fee_on_hours')::boolean, true) then v_base := v_base + v_amt; end if;
      insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, cost_id, cost_code_id, person, description, hours, rate, amount)
      values (v_id, v_job, v_sort, 'hours', r.id, r.cost_code_id, r.name, 'Labor - ' || r.name, r.hours, v_rate, v_amt);
    else
      if r.mode = 'set' and r.bill_amount is null then raise exception '% is billed at a set price, so its costs can''t go on at cost.', r.code_name; end if;
      v_amt := coalesce(r.bill_amount, r.amount); v_base := v_base + v_amt;
      insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, cost_id, cost_code_id, description, amount)
      values (v_id, v_job, v_sort, 'cost', r.id, r.cost_code_id, coalesce(r.code_name, nullif(btrim(r.memo), ''), r.account, 'Cost'), v_amt);
    end if;
    v_sub := v_sub + v_amt;
  end loop;
  if v_got <> v_want then raise exception 'Some of those costs changed. Refresh the page and try again.'; end if;

  for x in select * from jsonb_array_elements(coalesce(p->'set', '[]'::jsonb)) loop
    v_code := x->>'cost_code_id'; v_amt := round((x->>'amount')::numeric, 2);
    if coalesce(v_amt, 0) = 0 then continue; end if;
    if not exists (select 1 from public.bt_bill_code_rules where cost_code_id = v_code and mode = 'set') then raise exception 'That cost code isn''t billed at a set price.'; end if;
    select price into v_price from public.bt_bill_prices where job_id = v_job and cost_code_id = v_code;
    select coalesce(sum(amount), 0) into v_done from public.bt_cust_invoice_lines where live and job_id = v_job and cost_code_id = v_code and kind in ('cost','set');
    if v_price is null or v_amt < 0 or v_done + v_amt > v_price + 0.005 then raise exception 'That is more than what''s left of the set price for %.', (select name from public.bt_cost_codes where id = v_code); end if;
    v_sort := v_sort + 1; v_sub := v_sub + v_amt; v_base := v_base + v_amt;
    insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, cost_code_id, description, amount)
    values (v_id, v_job, v_sort, 'set', v_code, (select name from public.bt_cost_codes where id = v_code), v_amt);
  end loop;

  -- Combined: several costs billed as one line at a flat amount (e.g. all the plumbing at a set price).
  -- The costs go on as zero-amount lines tied to that line (part_of), so they count as billed and aren't shown twice.
  for x in select * from jsonb_array_elements(coalesce(p->'combine', '[]'::jsonb)) loop
    declare v_parent uuid; v_n int := 0;
    begin
      v_amt := round((x->>'amount')::numeric, 2);
      if v_amt is null then raise exception 'Enter the amount for "%".', x->>'description'; end if;
      v_sort := v_sort + 1; v_sub := v_sub + v_amt; if coalesce((x->>'fee')::boolean, true) then v_base := v_base + v_amt; end if;
      insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, cost_code_id, description, amount)
      values (v_id, v_job, v_sort, 'other', nullif(x->>'cost_code_id', ''), coalesce(nullif(btrim(x->>'description'), ''), 'Combined'), v_amt)
      returning id into v_parent;
      for r in select c.* from public.bt_bill_costs c where c.job_id = v_job and c.id in (select jsonb_array_elements_text(coalesce(x->'cost_ids', '[]'::jsonb))) for update of c loop
        if r.gone or r.skip then raise exception '"%" on % is left off invoices. Refresh the page.', coalesce(r.name, r.item, 'A cost'), r.txn_date; end if;
        if exists (select 1 from public.bt_cust_invoice_lines l where l.live and l.cost_id = r.id) then raise exception '"%" on % is already on an invoice. Refresh the page.', coalesce(r.name, r.item, 'A cost'), r.txn_date; end if;
        v_n := v_n + 1;
        insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, cost_id, cost_code_id, person, description, hours, amount, part_of)
        values (v_id, v_job, v_sort, r.kind, r.id, r.cost_code_id, case when r.kind = 'hours' then r.name end, 'Included in ' || coalesce(nullif(btrim(x->>'description'), ''), 'Combined'), r.hours, 0, v_parent);
      end loop;
      if v_n <> (select count(distinct e) from jsonb_array_elements_text(coalesce(x->'cost_ids', '[]'::jsonb)) e) then raise exception 'Some of those costs changed. Refresh the page and try again.'; end if;
    end;
  end loop;

  for x in select * from jsonb_array_elements(coalesce(p->'other', '[]'::jsonb)) loop
    v_amt := round((x->>'amount')::numeric, 2);
    if coalesce(v_amt, 0) = 0 then continue; end if;
    v_sort := v_sort + 1; v_sub := v_sub + v_amt; if coalesce((x->>'fee')::boolean, false) then v_base := v_base + v_amt; end if;
    insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, description, amount)
    values (v_id, v_job, v_sort, 'other', coalesce(nullif(btrim(x->>'description'), ''), 'Other'), v_amt);
  end loop;
  if v_sort = 0 then raise exception 'Pick something to put on the invoice first.'; end if;
  update public.bt_cust_invoices set subtotal = v_sub, fee = round(v_base * v_pct / 100, 2), total = v_sub + round(v_base * v_pct / 100, 2) where id = v_id;
  update public.bt_bill_costs c set pushed = false where c.job_id = v_job and c.pushed and exists (select 1 from public.bt_cust_invoice_lines l where l.live and l.cost_id = c.id);
  update public.bt_bill_homes set draft = '{}'::jsonb where job_id = v_job;
  return v_id;
end $$;
revoke all on function public.bt_cust_invoice_make(jsonb) from public;
grant execute on function public.bt_cust_invoice_make(jsonb) to authenticated;

-- Put costs under a line already on an invoice, at no charge (it was already billed, e.g. straggling hours after a flat-rate line).
create or replace function public.bt_cust_line_attach(p_line uuid, p_cost_ids jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare v_l record; r record; v_n int := 0;
begin
  if not public.can_edit_books() then raise exception 'Only Operations and accounting can change customer invoices.'; end if;
  select l.*, i.status inv_status into v_l from public.bt_cust_invoice_lines l join public.bt_cust_invoices i on i.id = l.invoice_id where l.id = p_line;
  if v_l.id is null or not v_l.live or v_l.part_of is not null or v_l.inv_status = 'void' then raise exception 'That line isn''t on a live invoice anymore. Refresh the page.'; end if;
  perform pg_advisory_xact_lock(hashtext('bt_cust_invoice'));
  for r in select c.* from public.bt_bill_costs c where c.job_id = v_l.job_id and c.id in (select jsonb_array_elements_text(coalesce(p_cost_ids, '[]'::jsonb))) for update of c loop
    if exists (select 1 from public.bt_cust_invoice_lines l where l.live and l.cost_id = r.id) then raise exception '"%" on % is already on an invoice. Refresh the page.', coalesce(r.name, r.item, 'A cost'), r.txn_date; end if;
    v_n := v_n + 1;
    insert into public.bt_cust_invoice_lines (invoice_id, job_id, sort, kind, cost_id, cost_code_id, person, description, hours, amount, part_of)
    values (v_l.invoice_id, v_l.job_id, v_l.sort, r.kind, r.id, r.cost_code_id, case when r.kind = 'hours' then r.name end, 'Included in ' || v_l.description, r.hours, 0, v_l.id);
    update public.bt_bill_costs set pushed = false where id = r.id;
  end loop;
  if v_n <> (select count(distinct e) from jsonb_array_elements_text(coalesce(p_cost_ids, '[]'::jsonb)) e) then raise exception 'Some of those costs changed. Refresh the page and try again.'; end if;
  return v_n;
end $$;
revoke all on function public.bt_cust_line_attach(uuid, jsonb) from public;
grant execute on function public.bt_cust_line_attach(uuid, jsonb) to authenticated;

-- Mark an invoice draft, sent, paid or void. Voiding puts its costs and hours back on the "not invoiced" list.
create or replace function public.bt_cust_invoice_status(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_edit_books() then raise exception 'Only Operations and accounting can change customer invoices.'; end if;
  if p_status not in ('draft','sent','paid','void') then raise exception 'Unknown status.'; end if;
  update public.bt_cust_invoices set status = p_status, voided_at = case when p_status = 'void' then now() end, voided_by = case when p_status = 'void' then public.hub_person_id() end
   where id = p_id and status <> 'void';
  if not found then raise exception 'That invoice is voided. Make a new one.'; end if;
  if p_status = 'void' then update public.bt_cust_invoice_lines set live = false where invoice_id = p_id; end if;
end $$;
revoke all on function public.bt_cust_invoice_status(uuid, text) from public;
grant execute on function public.bt_cust_invoice_status(uuid, text) to authenticated;

-- Customer invoices need Operations' approval before they can be marked sent or created in QuickBooks (functions/_shared/invoicepush.ts).
-- An invoice's lines never change after it's made, so what was approved is what goes out.
alter table public.bt_cust_invoices drop constraint if exists bt_cust_invoices_status_check;
alter table public.bt_cust_invoices add constraint bt_cust_invoices_status_check check (status in ('draft','approved','sent','paid','void'));
alter table public.bt_cust_invoices add column if not exists approved_at   timestamptz;
alter table public.bt_cust_invoices add column if not exists approved_by   uuid;
alter table public.bt_cust_invoices add column if not exists qb_invoice_id text;          -- the invoice it became in QuickBooks
alter table public.bt_cust_invoices add column if not exists qb_sending_at timestamptz;   -- being sent right now
alter table public.bt_cust_invoices add column if not exists qb_sent_at    timestamptz;
alter table public.bt_cust_invoices add column if not exists qb_sent_by    uuid;
alter table public.bt_cust_invoices add column if not exists review_sent_at timestamptz;  -- sent to the home's PM to look over
alter table public.bt_cust_invoices add column if not exists review_sent_to uuid;
create or replace function public.bt_cust_invoice_status(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare i public.bt_cust_invoices;
begin
  if p_status is null or p_status not in ('draft','approved','sent','paid','void') then raise exception 'Unknown status.'; end if;
  select * into i from public.bt_cust_invoices where id = p_id for update;
  -- the home's PM may approve an invoice sent to them to look over; everything else is Operations and accounting
  if not public.can_edit_books() and not (p_status = 'approved' and i.job_id is not null
     and exists (select 1 from public.jobs j where j.id = i.job_id and j.pm_id = public.hub_person_id())) then
    raise exception 'Only Operations and accounting can change customer invoices.'; end if;
  if i.id is null then raise exception 'That invoice is gone. Refresh the page.'; end if;
  if i.status = 'void' then raise exception 'That invoice is voided. Make a new one.'; end if;
  if i.qb_invoice_id is null and i.qb_sending_at > now() - interval '3 minutes' then raise exception 'It''s being sent to QuickBooks right now. Try again in a few minutes.'; end if;
  if p_status = 'approved' and coalesce(public.my_role(), '') <> 'admin'
     and not exists (select 1 from public.jobs j where j.id = i.job_id and j.pm_id = public.hub_person_id()) then raise exception 'Only Operations or the home''s PM can approve a customer invoice.'; end if;
  if p_status in ('sent','paid') and i.approved_at is null then raise exception 'Operations has to approve this invoice first.'; end if;
  if p_status = 'draft' and i.qb_invoice_id is not null then raise exception 'It''s already in QuickBooks, so it can''t go back to a draft. Void it instead.'; end if;
  update public.bt_cust_invoices set status = p_status,
         approved_at = case when p_status = 'draft' then null when p_status = 'approved' then coalesce(approved_at, now()) else approved_at end,
         approved_by = case when p_status = 'draft' then null when p_status = 'approved' then coalesce(approved_by, public.hub_person_id()) else approved_by end,
         voided_at = case when p_status = 'void' then now() end, voided_by = case when p_status = 'void' then public.hub_person_id() end
   where id = p_id;
  if p_status = 'void' then update public.bt_cust_invoice_lines set live = false where invoice_id = p_id; end if;
end $$;

-- ── Every QuickBooks expense gets a cost code ──
-- QuickBooks has no BuildTrack cost codes, so each QuickBooks expense on a home (bt_qb_txn) is matched to its approved
-- BuildTrack invoice (same home, same amount, same vendor or invoice #, within 45 days) and takes that invoice's code.
-- Anything that doesn't match is coded by hand. Codes live in bt_qb_codes, keyed on the transaction itself,
-- so they survive the daily QuickBooks reload (which replaces bt_qb_txn rows).
create table if not exists public.bt_qb_codes (
  key          text primary key,
  job_id       text references public.jobs (id) on delete cascade,
  cost_code_id text,
  set_by       uuid,
  set_at       timestamptz not null default now()
);
alter table public.bt_qb_codes enable row level security;
drop policy if exists bt_qb_codes_read on public.bt_qb_codes;
create policy bt_qb_codes_read on public.bt_qb_codes for select using (public.can_see_costs() or public.bt_is_job_pm(job_id));

create or replace function public.bt_qb_key(p_type text, p_txn text, p_date date, p_amount numeric, p_name text) returns text
language sql immutable as $$
  select case when lower(coalesce(p_type,'')) = 'payroll' then 'payroll|' || coalesce(p_date::text,'')
    else md5(concat_ws('|', lower(coalesce(p_type,'')), coalesce(p_txn,''), coalesce(p_date::text,''), round(coalesce(p_amount,0),2)::text, lower(coalesce(p_name,'')))) end;
$$;
create or replace function public.bt_vnorm(p text) returns text language sql immutable as $$
  select regexp_replace(regexp_replace(lower(coalesce(p,'')), '\m(llc|inc|co|company|corp|corporation|the|ltd|lp|pllc)\M', '', 'g'), '[^a-z0-9]', '', 'g');
$$;

-- One home's QuickBooks expenses with their cost code: set by hand, else matched to an approved BuildTrack invoice.
create or replace function public.bt_qb_coded(p_job text)
returns table (id text, key text, txn_type text, txn_date date, doc_num text, name text, account text, class_name text, memo text, amount numeric,
               cost_code_id text, code_source text, invoice_id uuid)
language sql stable security invoker set search_path = public as $$
  select t.id, k.key, t.txn_type, t.txn_date, t.doc_num, t.name, t.account, t.class_name, t.memo, t.amount,
    coalesce(c.cost_code_id, m.cost_code_id) as cost_code_id,
    case when c.cost_code_id is not null then 'manual' when m.cost_code_id is not null then 'invoice' end as code_source,
    m.id as invoice_id
  from public.bt_qb_txn t
  cross join lateral (select public.bt_qb_key(t.txn_type, t.txn_id, t.txn_date, t.amount, t.name) as key) k
  left join public.bt_qb_codes c on c.key = k.key
  left join lateral (
    select i.id, i.cost_code_id from public.bt_invoices i
    where i.job_id = t.job_id and i.status = 'approved' and i.cost_code_id is not null
      and abs(abs(i.amount) - abs(t.amount)) < 0.005
      and ( (nullif(i.invoice_number,'') is not null and lower(i.invoice_number) = lower(coalesce(t.doc_num,'')))
            or (length(public.bt_vnorm(i.vendor)) >= 4 and left(public.bt_vnorm(i.vendor), 6) = left(public.bt_vnorm(t.name), 6)) )
      and (i.invoice_date is null or t.txn_date is null or abs(i.invoice_date - t.txn_date) <= 45)
    order by (lower(coalesce(i.invoice_number,'')) = lower(coalesce(t.doc_num,''))) desc, abs(coalesce(i.invoice_date - t.txn_date, 0))
    limit 1) m on c.cost_code_id is null
  where t.job_id = p_job
  order by t.txn_date desc nulls last, t.id;
$$;
grant execute on function public.bt_qb_coded(text) to authenticated;

-- Set (or clear) the cost code on one QuickBooks expense.
create or replace function public.bt_qb_set_code(p_job text, p_key text, p_code text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.can_edit_books() or public.bt_can_manage_job(p_job)) then raise exception 'Only Operations, accounting or the home''s PM can code expenses'; end if;
  if nullif(p_code,'') is null then delete from public.bt_qb_codes where key = p_key; return; end if;
  if not exists (select 1 from public.bt_cost_codes where id = p_code) then raise exception 'Pick a cost code'; end if;
  insert into public.bt_qb_codes (key, job_id, cost_code_id, set_by) values (p_key, p_job, p_code, auth.uid())
  on conflict (key) do update set cost_code_id = excluded.cost_code_id, set_by = excluded.set_by, set_at = now();
end $$;
revoke all on function public.bt_qb_set_code(text, text, text) from public, anon;
grant execute on function public.bt_qb_set_code(text, text, text) to authenticated;


-- Test numbers for a test home (its name has the word "test"): a budget, QuickBooks-style costs and crew hours
-- so billing, invoices and the budget can be tried. Running it again replaces the test costs that aren't invoiced.
-- Test costs have ids starting "test:", which the QuickBooks refresh leaves alone.
create or replace function public.bt_test_fill(p_job text) returns int
language plpgsql security definer set search_path = public as $$
declare v_name text; v_n int := 0; r record; c text; d date := current_date;
begin
  if not public.can_edit_books() then raise exception 'Only Operations and accounting can do this.'; end if;
  select name into v_name from public.jobs where id = p_job;
  if v_name is null or v_name !~* '\mtest\M' then raise exception 'Test numbers only go on a test home (its name must have the word "test").'; end if;
  -- custom sale, so the Billing tab and customer invoices show
  insert into public.jt_job_details (job_id, data) values (p_job, '{"opts":{"saleType":"custom"}}'::jsonb)
    on conflict (job_id) do update set data = jsonb_set(coalesce(public.jt_job_details.data, '{}'::jsonb), '{opts,saleType}', '"custom"', true);
  insert into public.bt_bill_homes (job_id, fee_pct, fee_on_hours, customer_name) values (p_job, 20, true, 'Test Customer')
    on conflict (job_id) do update set fee_pct = coalesce(public.bt_bill_homes.fee_pct, 20), customer_name = coalesce(public.bt_bill_homes.customer_name, 'Test Customer');
  delete from public.bt_bill_costs b where b.job_id = p_job and b.id like 'test:%'
    and not exists (select 1 from public.bt_cust_invoice_lines l where l.cost_id = b.id);
  for r in select * from (values
      ('1202', 1500, null::numeric), ('2201', 18000, null), ('3301', 4200, null), ('3302', 850, null), ('3304', 1200, null),
      ('4301', 900, null), ('4801', 2400, null), ('4802', 3800, null), ('7003', 1500, null), ('7006', 3000, null)) t(code, amt, x) loop
    select id into c from public.bt_cost_codes where code = r.code limit 1;
    if c is not null then
      insert into public.bt_budget_lines (job_id, cost_code_id, budgeted_amount, original_amount, notes) values (p_job, c, r.amt, r.amt, 'Test number')
        on conflict (job_id, cost_code_id) do update set budgeted_amount = excluded.budgeted_amount, notes = 'Test number';
    end if;
  end loop;
  for r in select * from (values
      -- days ago, kind, type, vendor, detail, amount, hours, code
      (60,'cost','Bill','TN Site Services','Portable toilet rental',110.00,null::numeric,'1202'),
      (30,'cost','Bill','TN Site Services','Portable toilet rental',110.00,null,'1202'),
      (45,'cost','Bill','84 Lumber','Framing package',6840.25,null,'2201'),
      (44,'cost','Bill','84 Lumber','Framing package, 2nd drop',3215.60,null,'2201'),
      (40,'cost','Bill','Home Depot','Lumber',412.18,null,'2201'),
      (40,'cost','Bill','Home Depot','Lumber',412.18,null,'2201'),
      (38,'cost','Vendor Credit','84 Lumber','Returned studs',-286.40,null,'2201'),
      (20,'cost','Bill','Wholesale Supply Group, Inc.','Tub/shower kit',846.08,null,'3302'),
      (18,'cost','Bill','Tuck''s Building Center','Plumbing parts',57.03,null,'3304'),
      (18,'cost','Bill','Tuck''s Building Center','Plumbing parts',8.32,null,'3304'),
      (12,'cost','Bill','Tuck''s Building Center','Paint',132.78,null,'4301'),
      (10,'cost','Bill','Lowes','Tile',764.49,null,'4801'),
      (8,'cost','Bill','Jason Reddy','Tile labor',3100.00,null,'4802'),
      (25,'cost','Bill','Contain It','Dumpster',409.50,null,'7003'),
      (5,'cost','Check','TDEC','Septic permit',500.00,null,null),
      (7,'cost','Bill','Michael Davis','Hours - test week',75.00,null,'7006'),
      (16,'hours','Time','Test Plumber A','Plumbing rough-in',0,6.50,'3301'),
      (15,'hours','Time','Test Plumber A','Plumbing rough-in',0,7.25,'3301'),
      (15,'hours','Time','Test Plumber B','Plumbing rough-in',0,5.00,'3301'),
      (9,'hours','Time','Test Laborer','Cleanup',0,4.00,'7006')
    ) t(ago, kind, typ, vend, det, amt, hrs, code) loop
    v_n := v_n + 1;
    insert into public.bt_bill_costs (id, job_id, kind, txn_type, txn_id, txn_date, doc_num, name, item, memo, amount, hours, cost_code_id, skip, skip_why)
    values ('test:' || p_job || ':' || v_n, p_job, r.kind, r.typ, 'test' || v_n, d - r.ago, 'T-' || (1000 + v_n), r.vend, r.det, r.det, r.amt, r.hrs,
            (select id from public.bt_cost_codes where code = r.code limit 1),
            r.det like 'Hours -%', case when r.det like 'Hours -%' then 'Pay for hours' end)
    on conflict (id) do nothing;
  end loop;
  insert into public.bt_bill_people (person_key, name, rate) values ('test plumber a','Test Plumber A',65),('test plumber b','Test Plumber B',55)
    on conflict (person_key) do nothing;
  return v_n;
end $$;
revoke all on function public.bt_test_fill(text) from public;
grant execute on function public.bt_test_fill(text) to authenticated;

-------------------------------------------------------------------------------
-- Budgets section: budgets built ahead of time by cost code, with what past homes really cost as a guide,
-- then put on a home (bt_budget_lines is still the home's own budget).
-------------------------------------------------------------------------------
create table if not exists public.bt_budgets (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  home_type   text check (home_type in ('site','mfg')),
  sqft        integer check (sqft > 0),
  lines       jsonb not null default '{}'::jsonb,          -- {cost_code_id: amount}
  used_job_id text references public.jobs (id) on delete set null,  -- the last home it was put on
  used_at     timestamptz,
  created_at  timestamptz not null default now(), created_by uuid,
  updated_at  timestamptz not null default now(), updated_by uuid
);
alter table public.bt_budgets enable row level security;
drop policy if exists bt_bud_read on public.bt_budgets;
drop policy if exists bt_bud_add on public.bt_budgets;
drop policy if exists bt_bud_change on public.bt_budgets;
drop policy if exists bt_bud_delete on public.bt_budgets;
create policy bt_bud_read   on public.bt_budgets for select to authenticated using (public.can_see_costs());
create policy bt_bud_add    on public.bt_budgets for insert to authenticated with check (public.can_see_costs());
create policy bt_bud_change on public.bt_budgets for update to authenticated using (public.can_see_costs()) with check (public.can_see_costs());
create policy bt_bud_delete on public.bt_budgets for delete to authenticated using (public.can_edit_books() or created_by = auth.uid());
grant select, insert, update, delete on public.bt_budgets to authenticated;
drop trigger if exists bt_budgets_stamp on public.bt_budgets;
create trigger bt_budgets_stamp before insert or update on public.bt_budgets for each row execute function public.hub_stamp();
drop trigger if exists bt_budgets_created on public.bt_budgets;
create trigger bt_budgets_created before insert on public.bt_budgets for each row execute function public.hub_stamp_created();
drop trigger if exists bt_budgets_log on public.bt_budgets;
create trigger bt_budgets_log after insert or update or delete on public.bt_budgets for each row execute function public.hub_log();

-- What every home has cost so far by cost code, counted the same way as the home's own breakdown: its QuickBooks expenses
-- plus approved invoices QuickBooks doesn't have yet. cost_code_id is null for spending nobody has coded.
-- done = the number is final: the home is closed, or that work is checked off in the Job Tracker.
create or replace function public.bt_past_costs()
returns table (job_id text, job_name text, home_type text, stage text, cost_code_id text, amount numeric, done boolean)
language sql stable security definer set search_path = public as $$
  with j as (
    select b.id, b.name, b.stage, coalesce(d.data -> 'opts' ->> 'homeType', b.home_type) home_type,
           exists (select 1 from public.bt_qb_txn t where t.job_id = b.id and coalesce(t.account,'') !~* '\mincome\M') qb,
           d.data -> 'opts' ->> 'saleType' = 'custom' and exists (select 1 from public.bt_bill_costs c where c.job_id = b.id and c.kind = 'cost' and not c.gone) bill
      from public.jobs b left join public.jt_job_details d on d.job_id = b.id
     where public.can_see_costs() and b.stage in ('active','closed') and b.name !~* '\mtest\M'),
  q as (select j.id jid, c.cost_code_id, c.amount, c.invoice_id from j cross join lateral public.bt_qb_coded(j.id) c where j.qb and coalesce(c.account,'') !~* '\mincome\M'),
  s as (
    select q.jid job_id, q.cost_code_id, q.amount from q
    union all
    select c.job_id, c.cost_code_id, c.amount from public.bt_bill_costs c join j on j.id = c.job_id where j.bill and not j.qb and not c.gone
    union all
    select i.job_id, i.cost_code_id, i.amount from public.bt_invoices i join j on j.id = i.job_id
     where i.status = 'approved'
       and not (j.qb and exists (select 1 from q where q.jid = j.id and q.invoice_id = i.id))
       and not (j.bill is true and not j.qb and exists (select 1 from public.bt_bill_costs c where c.job_id = j.id and c.kind = 'cost' and not c.gone
             and abs(abs(c.amount) - abs(i.amount)) < 0.005 and left(public.bt_vnorm(c.name), 6) = left(public.bt_vnorm(i.vendor), 6)
             and (c.txn_date is null or i.invoice_date is null or abs(c.txn_date - i.invoice_date) <= 45))))
  select j.id, j.name, j.home_type, j.stage, s.cost_code_id, sum(s.amount), j.stage = 'closed' or coalesce(max(w.pct), 0) >= 100
    from s join j on j.id = s.job_id
    left join public.bt_work_progress w on w.job_id = s.job_id and w.cost_code_id = s.cost_code_id
   group by j.id, j.name, j.home_type, j.stage, s.cost_code_id having sum(s.amount) <> 0
$$;
revoke all on function public.bt_past_costs() from public, anon;
grant execute on function public.bt_past_costs() to authenticated;

-- Put a budget on a home. It replaces the home's budget, so it stops once a signed change order or a draw depends on it.
create or replace function public.bt_budget_use(p_budget uuid, p_job text) returns numeric
language plpgsql security definer set search_path = public as $$
declare b public.bt_budgets; v numeric;
begin
  if not public.can_see_costs() or not public.bt_can_manage_job(p_job) then raise exception 'Only Operations, accounting or the home''s PM can set its budget.'; end if;
  select * into b from public.bt_budgets where id = p_budget;
  if b.id is null then raise exception 'That budget is gone. Refresh and try again.'; end if;
  if exists (select 1 from public.bt_change_orders where job_id = p_job) or exists (select 1 from public.bt_co_docs where job_id = p_job and applied_at is not null) then
    raise exception 'This home has change orders on its budget. Change the lines on the home instead.'; end if;
  if exists (select 1 from public.bt_draws where job_id = p_job and voided_at is null) then
    raise exception 'This home has draws taken against its budget. Change the lines on the home instead.'; end if;
  if not exists (select 1 from jsonb_each_text(b.lines) x join public.bt_cost_codes c on c.id = x.key where x.value::numeric > 0) then
    raise exception 'This budget has no amounts yet.'; end if;
  delete from public.bt_budget_lines where job_id = p_job;
  insert into public.bt_budget_lines (job_id, cost_code_id, budgeted_amount, original_amount, notes)
    select p_job, x.key, round(x.value::numeric, 2), round(x.value::numeric, 2), 'From budget: ' || b.name
      from jsonb_each_text(b.lines) x join public.bt_cost_codes c on c.id = x.key where x.value::numeric > 0;
  update public.bt_budgets set used_job_id = p_job, used_at = now() where id = p_budget;
  select sum(budgeted_amount) into v from public.bt_budget_lines where job_id = p_job;
  return v;
end $$;
revoke all on function public.bt_budget_use(uuid, text) from public, anon;
grant execute on function public.bt_budget_use(uuid, text) to authenticated;

-------------------------------------------------------------------------------
-- Home library: the purchase orders and costs each layout needs (the layouts themselves are the Job Tracker's
-- "library" records, which everyone on staff can read; prices live here so field supervisors never see them).
-- One list makes both the POs and the budget: a PO's total is the budget for its cost code.
--   kind  po   a purchase order that goes on the home as a draft
--         cost a budget amount with no PO (permits, insurance)
--         lot  depends on the lot (grading, septic): a budget line that says "Needs a number"
--   fd / ev = only for that foundation (slab / crawl) and/or that elevation; '' = every home
--   replaces = used instead of that item when this one applies
-------------------------------------------------------------------------------
create table if not exists public.bt_layout_items (
  id           uuid primary key default gen_random_uuid(),
  layout_id    text not null,
  kind         text not null default 'po' check (kind in ('po','cost','lot')),
  name         text not null,
  vendor       text,
  po_kind      text not null default 'material' check (po_kind in ('labor','material')),
  cost_code_id text references public.bt_cost_codes (id),
  lines        jsonb not null default '[]'::jsonb,        -- [{description, qty, unit, price, amount}]
  amount       numeric(12,2) not null default 0,
  notes        text,
  fd           text not null default '' check (fd in ('','slab','crawl')),
  ev           text not null default '',
  replaces     uuid references public.bt_layout_items (id) on delete set null,
  price_on     date,                                       -- when the prices were last changed
  sort         double precision not null default 0,
  created_at   timestamptz not null default now(), created_by uuid,
  updated_at   timestamptz not null default now(), updated_by uuid
);
create index if not exists bt_li_layout_idx on public.bt_layout_items (layout_id);
alter table public.bt_layout_items enable row level security;
drop policy if exists bt_li_all on public.bt_layout_items;
create policy bt_li_all on public.bt_layout_items for all to authenticated using (public.can_see_costs()) with check (public.can_see_costs());
grant select, insert, update, delete on public.bt_layout_items to authenticated;
drop trigger if exists bt_layout_items_stamp on public.bt_layout_items;
create trigger bt_layout_items_stamp before insert or update on public.bt_layout_items for each row execute function public.hub_stamp();
drop trigger if exists bt_layout_items_created on public.bt_layout_items;
create trigger bt_layout_items_created before insert on public.bt_layout_items for each row execute function public.hub_stamp_created();
drop trigger if exists bt_layout_items_log on public.bt_layout_items;
create trigger bt_layout_items_log after insert or update or delete on public.bt_layout_items for each row execute function public.hub_log();

-- A draft PO came from the layout and hasn't been ordered: it isn't open, so it doesn't count as committed.
alter table public.bt_purchase_orders drop constraint if exists bt_purchase_orders_status_check;
alter table public.bt_purchase_orders add constraint bt_purchase_orders_status_check check (status in ('draft','requested','open','closed','void'));
alter table public.bt_purchase_orders add column if not exists layout_item_id uuid references public.bt_layout_items (id) on delete set null;
alter table public.bt_purchase_orders add column if not exists layout_amount numeric(12,2);   -- what the layout said, so a change shows

-- Put a layout's budget and draft POs on a home. Safe to run again: a budget that's already there is left alone,
-- and a PO already made from an item isn't made twice.
create or replace function public.bt_layout_use(p_layout text, p_job text, p_found text, p_ev text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare i record; n_pos int := 0; n_bud int := 0; n_void int := 0; v_kept boolean; v_me uuid := public.hub_person_id();
begin
  if not public.can_see_costs() or not public.bt_can_manage_job(p_job) then raise exception 'Only Operations, accounting or the home''s PM can add its budget and purchase orders.'; end if;
  perform 1 from public.jobs where id = p_job for update;
  if not found then raise exception 'That home is gone. Refresh and try again.'; end if;
  create temp table if not exists _li (like public.bt_layout_items) on commit drop;
  truncate _li;
  insert into _li select * from public.bt_layout_items where layout_id = p_layout and fd in ('', coalesce(p_found,'')) and ev in ('', coalesce(p_ev,''));
  delete from _li a using _li b where b.replaces = a.id and b.id <> a.id;
  v_kept := exists (select 1 from public.bt_budget_lines where job_id = p_job and budgeted_amount > 0);
  if not v_kept then
    insert into public.bt_budget_lines (job_id, cost_code_id, budgeted_amount, original_amount, notes)
      select p_job, cost_code_id, sum(case when kind = 'lot' then 0 else amount end), sum(case when kind = 'lot' then 0 else amount end),
             case when bool_or(kind = 'lot') then 'Needs a number' else 'From the layout' end
        from _li where cost_code_id is not null group by cost_code_id having bool_or(kind = 'lot') or sum(amount) > 0
      on conflict (job_id, cost_code_id) do update set budgeted_amount = excluded.budgeted_amount, original_amount = excluded.original_amount, notes = excluded.notes;
    get diagnostics n_bud = row_count;
  end if;
  -- the home changed layout, foundation or elevation: drafts it no longer needs go away (anything approved stays)
  update public.bt_purchase_orders set status = 'void', updated_at = now()
   where job_id = p_job and status = 'draft' and layout_item_id is not null and layout_item_id not in (select id from _li);
  get diagnostics n_void = row_count;
  for i in select * from _li where kind = 'po' order by sort, name loop
    if exists (select 1 from public.bt_purchase_orders where job_id = p_job and layout_item_id = i.id and status <> 'void') then continue; end if;
    insert into public.bt_purchase_orders (po_number, job_id, kind, vendor, cost_code_id, reason, lines, amount, status, requested_by, notes, source, layout_item_id, layout_amount)
    values (public.bt_po_number_for(p_job, i.po_kind), p_job, i.po_kind, coalesce(nullif(btrim(i.vendor),''), 'To be filled in'), i.cost_code_id, i.name, i.lines, greatest(i.amount,0), 'draft', v_me, i.notes, 'layout', i.id, i.amount);
    n_pos := n_pos + 1;
  end loop;
  return jsonb_build_object('budget_lines', n_bud, 'budget_kept', v_kept, 'pos', n_pos, 'voided', n_void);
end $$;
revoke all on function public.bt_layout_use(text, text, text, text) from public, anon;
grant execute on function public.bt_layout_use(text, text, text, text) to authenticated;


-- Dashboard ideas: the team's suggestions for what the dashboard should show (anyone signed in can add and read).
create table if not exists public.bt_dash_ideas (
  id         uuid primary key default gen_random_uuid(),
  text       text not null check (length(btrim(text)) between 1 and 2000),
  person_id  uuid references public.people (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.bt_dash_ideas enable row level security;
drop policy if exists bt_dash_ideas_read on public.bt_dash_ideas;
create policy bt_dash_ideas_read on public.bt_dash_ideas for select to authenticated using (true);
drop policy if exists bt_dash_ideas_add on public.bt_dash_ideas;
create policy bt_dash_ideas_add on public.bt_dash_ideas for insert to authenticated with check (person_id is null or person_id = public.hub_person_id());
grant select, insert on public.bt_dash_ideas to authenticated;


-- Messages (test): the admin team's message board. 'general' is the team channel; 'home:<job id>' is a thread about one home.
create or replace function public.bt_msg_member() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin', 'accounting'), false)
$$;
revoke all on function public.bt_msg_member() from public, anon;
grant execute on function public.bt_msg_member() to authenticated;
create table if not exists public.bt_messages (
  id         uuid primary key default gen_random_uuid(),
  channel    text not null check (channel = 'general' or channel like 'home:%'),
  job_id     text references public.jobs (id) on delete cascade,
  body       text not null check (length(btrim(body)) between 1 and 4000),
  mentions   uuid[] not null default '{}',
  person_id  uuid not null references public.people (id) on delete cascade default public.hub_person_id(),
  created_at timestamptz not null default now(),
  edited_at  timestamptz,
  check ((channel = 'general') = (job_id is null)),
  check (job_id is null or channel = 'home:' || job_id)
);
create index if not exists bt_messages_channel_idx on public.bt_messages (channel, created_at);
create table if not exists public.bt_msg_reads (
  person_id uuid not null references public.people (id) on delete cascade default public.hub_person_id(),
  channel   text not null,
  read_at   timestamptz not null default now(),
  primary key (person_id, channel)
);
alter table public.bt_messages enable row level security;
alter table public.bt_msg_reads enable row level security;
drop policy if exists bt_messages_read on public.bt_messages;
create policy bt_messages_read on public.bt_messages for select to authenticated using (public.bt_msg_member());
drop policy if exists bt_messages_add on public.bt_messages;
create policy bt_messages_add on public.bt_messages for insert to authenticated
  with check (public.bt_msg_member() and person_id = public.hub_person_id());
drop policy if exists bt_messages_edit on public.bt_messages;
create policy bt_messages_edit on public.bt_messages for update to authenticated
  using (public.bt_msg_member() and person_id = public.hub_person_id()) with check (person_id = public.hub_person_id());
drop policy if exists bt_messages_remove on public.bt_messages;
create policy bt_messages_remove on public.bt_messages for delete to authenticated
  using (public.bt_msg_member() and (person_id = public.hub_person_id() or public.my_role() = 'admin'));
grant select, insert, update (body, edited_at), delete on public.bt_messages to authenticated;
drop policy if exists bt_msg_reads_own on public.bt_msg_reads;
create policy bt_msg_reads_own on public.bt_msg_reads for all to authenticated
  using (person_id = public.hub_person_id()) with check (person_id = public.hub_person_id() and public.bt_msg_member());
grant select, insert, update on public.bt_msg_reads to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'bt_messages') then
    execute 'alter publication supabase_realtime add table public.bt_messages';
  end if;
exception when undefined_object then null; end $$;
-- Operations can see who has read what, so "Switch to" shows that person's unread messages.
drop policy if exists bt_msg_reads_ops on public.bt_msg_reads;
create policy bt_msg_reads_ops on public.bt_msg_reads for select to authenticated using (public.my_role() = 'admin');

-- Messages: channels anyone on the admin team can add ('ch:<id>'), and private direct messages ('dm:<person id>:<person id>', ids in order).
create table if not exists public.bt_msg_channels (
  id         uuid primary key default gen_random_uuid(),
  name       text not null check (length(btrim(name)) between 1 and 60),
  created_by uuid references public.people (id) on delete set null default public.hub_person_id(),
  created_at timestamptz not null default now()
);
create unique index if not exists bt_msg_channels_name_idx on public.bt_msg_channels (lower(btrim(name)));
alter table public.bt_msg_channels enable row level security;
drop policy if exists bt_msg_channels_read on public.bt_msg_channels;
create policy bt_msg_channels_read on public.bt_msg_channels for select to authenticated using (public.bt_msg_member());
drop policy if exists bt_msg_channels_add on public.bt_msg_channels;
create policy bt_msg_channels_add on public.bt_msg_channels for insert to authenticated with check (public.bt_msg_member() and created_by = public.hub_person_id());
drop policy if exists bt_msg_channels_remove on public.bt_msg_channels;
create policy bt_msg_channels_remove on public.bt_msg_channels for delete to authenticated using (public.my_role() = 'admin');
grant select, insert, delete on public.bt_msg_channels to authenticated;
do $$ begin
  if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'bt_msg_channels') then
    execute 'alter publication supabase_realtime add table public.bt_msg_channels';
  end if;
exception when undefined_object then null; end $$;

-- Who may see a conversation: the whole admin team, except a direct message, which only its two people see.
create or replace function public.bt_msg_can(ch text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.bt_msg_member() and (
    ch = 'general' or ch like 'home:%'
    or (ch like 'ch:%' and exists (select 1 from public.bt_msg_channels c where 'ch:' || c.id::text = ch))
    or (ch ~ '^dm:[0-9a-f-]{36}:[0-9a-f-]{36}$' and public.hub_person_id()::text in (split_part(ch, ':', 2), split_part(ch, ':', 3))))
$$;
revoke all on function public.bt_msg_can(text) from public, anon;
grant execute on function public.bt_msg_can(text) to authenticated;
do $$ declare c record; begin
  for c in select conname from pg_constraint where conrelid = 'public.bt_messages'::regclass and contype = 'c' loop
    execute format('alter table public.bt_messages drop constraint %I', c.conname);
  end loop;
end $$;
alter table public.bt_messages add constraint bt_messages_body_ck check (length(btrim(body)) between 1 and 4000);
alter table public.bt_messages add constraint bt_messages_channel_ck check (
  channel = 'general' or channel like 'ch:%' or channel ~ '^dm:[0-9a-f-]{36}:[0-9a-f-]{36}$'
  or (channel like 'home:%' and job_id is not null and channel = 'home:' || job_id));
alter table public.bt_messages add constraint bt_messages_job_ck check ((channel like 'home:%') = (job_id is not null));
drop policy if exists bt_messages_read on public.bt_messages;
create policy bt_messages_read on public.bt_messages for select to authenticated using (public.bt_msg_can(channel));
drop policy if exists bt_messages_add on public.bt_messages;
create policy bt_messages_add on public.bt_messages for insert to authenticated
  with check (public.bt_msg_can(channel) and person_id = public.hub_person_id());
