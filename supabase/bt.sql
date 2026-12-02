-- BuildTrack tables in the Bison hub (Supabase project grvbeegfftueoyqxitwd).
-- Runs AFTER the hub's own script (bison-job-tracker/supabase/sql/hub.sql). It only adds bt_ tables,
-- their rules and helper functions. It never creates or changes people, jobs, vendors or documents.
-- Safe to run again: every statement checks before it creates or replaces.
--
-- Who may do what (uses the hub's shared checks):
--   admin (Operations)  everything
--   accounting          everything in BuildTrack (owns the books)
--   project_manager     sees costs; approves invoices, creates and links POs, logs change orders
--                       on the jobs where they are the PM (jobs.pm_id). Budgets: view only for now.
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
  street_key  text primary key,      -- street name without the house number, upper case: NORTHSIDE LANDING
  code        text not null unique check (code ~ '^[A-Z]{2}$'),
  created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid
);
create or replace function public.bt_street_key(p_job text) returns text
language sql stable security definer set search_path = public as $$
  select trim(regexp_replace(regexp_replace(regexp_replace(upper(coalesce(nullif(j.street,''), j.name, '')),
           '\(.*?\)', '', 'g'), '^\s*\d+\s*', ''), '\s+', ' ', 'g'))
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
create or replace function public.bt_next_po_number(p_job text, p_kind text) returns text
language plpgsql volatile security definer set search_path = public as $$
declare jc public.bt_job_codes; pre text; n integer; k text := case p_kind when 'labor' then 'L' else 'M' end;
begin
  if not public.bt_can_manage_job(p_job) then raise exception 'Not allowed to create a PO on this job'; end if;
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
alter table public.bt_invoices drop constraint if exists bt_invoices_queue_fk;
alter table public.bt_invoices add constraint bt_invoices_queue_fk foreign key (queue_id) references public.bt_inbox_queue (id) on delete set null;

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

-------------------------------------------------------------------------------
-- Stamps and activity log (same as the hub's tables)
-------------------------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['bt_cost_categories','bt_cost_codes','bt_budget_lines','bt_street_codes','bt_job_codes','bt_purchase_orders','bt_invoices','bt_change_orders','bt_inbox_queue'] loop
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
  foreach t in array array['bt_cost_categories','bt_cost_codes','bt_budget_lines','bt_street_codes','bt_job_codes','bt_purchase_orders','bt_invoices','bt_change_orders','bt_inbox_queue'] loop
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

-- Budgets: cost roles read; books editors change (PMs view only until the budget split is decided)
create policy bt_bl_read  on public.bt_budget_lines for select to authenticated using (public.can_see_costs());
create policy bt_bl_write on public.bt_budget_lines for all to authenticated using (public.can_edit_books()) with check (public.can_edit_books());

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

-- Queue: books editors see everything; a PM sees the items on their jobs (and unmatched ones);
-- anyone sees what they sent in themselves. Anyone on staff can send one in as their own.
create policy bt_q_read on public.bt_inbox_queue for select to authenticated using (
  public.can_edit_books()
  or (public.my_role() = 'project_manager' and (job_id is null or public.bt_is_job_pm(job_id)))
  or submitted_by = public.hub_person_id());
create policy bt_q_submit on public.bt_inbox_queue for insert to authenticated with check (
  public.can_edit_books()
  or (status = 'queued' and submitted_by = public.hub_person_id() and public.my_role() is not null));
create policy bt_q_decide on public.bt_inbox_queue for update to authenticated
  using (public.can_edit_books() or (public.my_role() = 'project_manager' and (job_id is null or public.bt_is_job_pm(job_id))))
  with check (public.can_edit_books() or (job_id is not null and public.bt_is_job_pm(job_id)));
create policy bt_q_delete on public.bt_inbox_queue for delete to authenticated using (public.can_edit_books());

grant execute on function public.bt_next_po_number(text, text) to authenticated;
grant select on public.bt_budget_vs_actual, public.bt_job_summary to authenticated;
