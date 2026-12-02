-- ============================================================================
-- Step 3: Purchase orders. Adds the PO log and the "Create PO" numbering.
-- Run after step 1 (people and roles). Safe to run more than once.
--
-- PO number = 2 letters from the job's street + (a number, only when more than
-- one job shares those 2 letters) + "-" + that job's next PO number.
--   123 Oak Street (only job on Oak)    -> OA-001, OA-002, ...
--   110 and 140 Maple Dr (two jobs)     -> MA1-001 ... and MA2-001 ...
-- A job keeps its letters for good once its first PO is made, so adding
-- another job on the same street later never changes old PO numbers.
--
-- Who can make a PO: admins, accounting and project managers.
-- Who can see the PO list: the same people.
-- ============================================================================

-- The job's street letters: skips the house number, "Lot 12" and N/S/E/W.
--   "123 N Oak Street, Lafayette TN" -> OA     "Lot 7 Maple Dr" -> MA
create or replace function public.bt_street_abbr(addr text)
returns text
language plpgsql
immutable
as $$
declare
  w    text;
  word text := null;
  skip_lot boolean := false;
begin
  foreach w in array regexp_split_to_array(lower(split_part(coalesce(addr, ''), ',', 1)), '\s+') loop
    w := regexp_replace(w, '[^a-z0-9]', '', 'g');
    continue when w = '';
    if skip_lot then skip_lot := false; continue; end if;
    if w in ('lot', 'tract', 'parcel', 'unit') then skip_lot := true; continue; end if;
    continue when w ~ '^[0-9]+[a-z]?$' and word is null and w !~ '(st|nd|rd|th)$';  -- house number
    continue when w in ('n', 's', 'e', 'w', 'ne', 'nw', 'se', 'sw', 'north', 'south', 'east', 'west', 'old', 'new');
    word := w;
    exit;
  end loop;
  return upper(rpad(left(coalesce(word, 'xx'), 2), 2, 'x'));
end
$$;

-- The house number, used to put jobs on the same street in order (lowest first).
create or replace function public.bt_house_number(addr text)
returns integer
language sql
immutable
as $$
  select nullif(substring(coalesce(addr, '') from '^\s*(?:lot\s+\S+\s+)?([0-9]{1,7})'), '')::integer
$$;

alter table public.projects add column if not exists po_prefix text;
create unique index if not exists projects_po_prefix_key on public.projects (po_prefix);

-- The PO log. project_id matches whatever type projects.id already is.
do $$
declare id_type text;
begin
  if to_regclass('public.purchase_orders') is null then
    select format_type(a.atttypid, a.atttypmod) into id_type
    from pg_attribute a
    where a.attrelid = 'public.projects'::regclass and a.attname = 'id';

    execute format($t$
      create table public.purchase_orders (
        id                 bigint generated always as identity primary key,
        po_number          text not null unique,
        project_id         %s not null references public.projects (id) on delete restrict,
        seq                integer not null,
        reason             text not null check (length(trim(reason)) > 0),
        requested_by       uuid references public.people (id) on delete set null,
        requested_by_name  text,
        created_at         timestamptz not null default now(),
        unique (project_id, seq)
      )$t$, id_type);
  end if;
end
$$;

comment on table public.purchase_orders is
  'BuildTrack PO log. Rows are only added through create_po(), which assigns the PO number.';

alter table public.purchase_orders enable row level security;
drop policy if exists po_read on public.purchase_orders;
create policy po_read on public.purchase_orders
  for select to authenticated using (public.can_see_costs());
-- No insert/update/delete rules: POs are only made by create_po() below, and
-- a PO number is never reused or changed once given out.

revoke all on table public.purchase_orders from anon;
revoke insert, update, delete on table public.purchase_orders from authenticated;
grant select on table public.purchase_orders to authenticated;

-- Make a PO: picks the number and logs who asked for it and why.
create or replace function public.create_po(p_project_id text, p_reason text)
returns public.purchase_orders
language plpgsql
security definer
set search_path = public
as $$
declare
  me      public.people;
  job     record;
  abbr    text;
  prefix  text;
  n       integer;
  taken   integer[];
  next_seq integer;
  po      public.purchase_orders;
begin
  select * into me from public.people where id = auth.uid() and active;
  if me.id is null or coalesce(me.role, '') not in ('admin', 'accounting', 'project_manager') then
    raise exception 'You don''t have permission to create purchase orders.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Say what the purchase is for.';
  end if;

  -- One PO at a time per job, so numbers never collide.
  select id, address, po_prefix into job
  from public.projects where id::text = p_project_id
  for update;
  if job.id is null then
    raise exception 'That job wasn''t found.';
  end if;

  prefix := job.po_prefix;
  if prefix is null then
    -- Only one job gets its street letters at a time.
    perform pg_advisory_xact_lock(hashtext('bt_po_prefix'));
    abbr := public.bt_street_abbr(job.address);

    -- Numbers already used by jobs with the same letters (plain "OA" counts as 1).
    select coalesce(array_agg(case when po_prefix = abbr then 1
                                   else substring(po_prefix from length(abbr) + 1)::integer end), '{}')
      into taken
    from public.projects
    where po_prefix = abbr or po_prefix ~ ('^' || abbr || '[0-9]+$');

    if (select count(*) from public.projects where public.bt_street_abbr(address) = abbr) = 1
       and cardinality(taken) = 0 then
      prefix := abbr;                                  -- only job with these letters
    else
      -- Its place among jobs with the same letters, by house number.
      select r into n from (
        select id, row_number() over (order by public.bt_house_number(address) nulls last, address, id::text) r
        from public.projects where public.bt_street_abbr(address) = abbr
      ) x where x.id = job.id;
      while n = any(taken) loop n := n + 1; end loop;  -- skip numbers already given out
      prefix := abbr || n;
    end if;

    update public.projects set po_prefix = prefix where id = job.id;
  end if;

  select coalesce(max(seq), 0) + 1 into next_seq from public.purchase_orders where project_id = job.id;

  insert into public.purchase_orders (po_number, project_id, seq, reason, requested_by, requested_by_name)
  values (prefix || '-' || lpad(next_seq::text, 3, '0'), job.id, next_seq, trim(p_reason),
          me.id, coalesce(nullif(me.full_name, ''), me.email))
  returning * into po;
  return po;
end
$$;

revoke all on function public.create_po(text, text) from public, anon;
grant execute on function public.create_po(text, text) to authenticated;
