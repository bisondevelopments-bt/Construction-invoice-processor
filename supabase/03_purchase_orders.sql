-- ============================================================================
-- Step 3: Purchase orders. Adds the PO log and the "Create PO" numbering.
-- Run after step 1 (people and roles). Safe to run more than once.
--
-- PO number:  NS01-M001
--   NS   = 2 letters for the job's street (suggested, can be changed the
--          first time a job gets a PO; after that the job keeps them)
--   01   = which job on that street: 01, 02, 03 … in the order each job
--          gets its first PO
--   -    = dash
--   M    = M for material, L for labor
--   001  = that job's next material (or labor) PO: M001, M002 … L001, L002 …
--
-- Who can make a PO: admins, accounting and project managers.
-- Who can see the PO list: the same people.
-- ============================================================================

-- The suggested street letters. Skips the house number, "Lot 12" and N/S/E/W.
--   "123 Northside Dr" -> NS   "Lakeview Ln" -> LV    "Oak Ridge Rd" -> OR
--   "123 Oak Street"   -> OA   "55 N Main St" -> MA
create or replace function public.bt_street_abbr(addr text)
returns text
language plpgsql
immutable
as $$
declare
  w     text;
  words text[] := '{}';
  skip_lot boolean := false;
  first_word text;
  second_word text;
  part text;
  street_types text[] := array['st','street','rd','road','dr','drive','ln','lane','ave','av','avenue',
    'ct','court','blvd','boulevard','way','pl','place','cir','circle','trl','trail','pike','hwy',
    'highway','pkwy','parkway','loop','cv','cove','ter','terrace','run','pt','point','xing','sq'];
  -- Word endings that make a two-part street name: Northside -> N + S
  endings text[] := array['side','view','wood','woods','field','fields','brook','dale','ridge',
    'crest','land','lands','ville','hill','hills','haven','port','gate','stone','mont','ford',
    'ton','shire','wick','bury','burg','creek','lake','park','point','glen','grove','meadow',
    'spring','springs','water','bend','berry','hurst','shore','top','vale'];
begin
  foreach w in array regexp_split_to_array(lower(split_part(coalesce(addr, ''), ',', 1)), '\s+') loop
    w := regexp_replace(w, '[^a-z0-9]', '', 'g');
    continue when w = '';
    if skip_lot then skip_lot := false; continue; end if;
    if w in ('lot', 'tract', 'parcel', 'unit') then skip_lot := true; continue; end if;
    if cardinality(words) = 0 then
      continue when w ~ '^[0-9]+[a-z]?$';                       -- house number
      continue when w in ('n','s','e','w','ne','nw','se','sw','north','south','east','west','old','new');
    end if;
    words := words || w;
  end loop;

  first_word := words[1];
  second_word := words[2];
  if first_word is null then
    return 'XX';
  end if;

  -- Two-word street names: Oak Ridge Rd -> OR
  if second_word is not null and not (second_word = any(street_types)) then
    return upper(left(first_word, 1) || left(second_word, 1));
  end if;

  -- One word made of two parts: Northside -> NS
  foreach part in array endings loop
    if length(first_word) >= length(part) + 3 and right(first_word, length(part)) = part then
      return upper(left(first_word, 1) || left(part, 1));
    end if;
  end loop;

  return upper(rpad(left(first_word, 2), 2, 'X'));
end
$$;

-- An earlier draft of this script made a bt_house_number helper; it's no longer used.
drop function if exists public.bt_house_number(text);

alter table public.projects add column if not exists po_prefix text;   -- e.g. NS01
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
        po_type            text not null check (po_type in ('L', 'M')),
        seq                integer not null,
        reason             text not null check (length(trim(reason)) > 0),
        requested_by       uuid references public.people (id) on delete set null,
        requested_by_name  text,
        created_at         timestamptz not null default now(),
        unique (project_id, po_type, seq)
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

-- Shared by the preview and create_po: the job's street + number, either the
-- one it already has or the one it would get now.
create or replace function public.bt_po_prefix_for(job_id text, wanted_letters text,
  out letters text, out prefix text, out is_new boolean)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  job record;
  n integer;
begin
  select id, address, po_prefix into job from public.projects where id::text = job_id;
  if job.id is null then
    raise exception 'That job wasn''t found.';
  end if;
  if job.po_prefix is not null then
    letters := left(job.po_prefix, 2); prefix := job.po_prefix; is_new := false;
    return;
  end if;
  letters := upper(regexp_replace(coalesce(nullif(trim(wanted_letters), ''), public.bt_street_abbr(job.address)), '\s', '', 'g'));
  if letters !~ '^[A-Z0-9]{2}$' then
    raise exception 'Street letters must be exactly 2 letters, like NS.';
  end if;
  -- Next free number for these letters: 01, 02, 03 …
  select coalesce(max(substring(po_prefix from 3)::integer), 0) + 1 into n
  from public.projects where po_prefix ~ ('^' || letters || '[0-9]{2}$');
  if n > 99 then
    raise exception 'There are already 99 jobs using %. Pick different letters.', letters;
  end if;
  prefix := letters || lpad(n::text, 2, '0');
  is_new := true;
end
$$;

revoke all on function public.bt_po_prefix_for(text, text) from public, anon, authenticated;

-- What the next PO number would be (for the Create PO screen). Makes nothing.
create or replace function public.po_preview(p_project_id text, p_type text, p_letters text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  pre record;
  t text := upper(coalesce(p_type, ''));
  next_seq integer;
begin
  if not public.can_see_costs() then
    raise exception 'You don''t have permission to create purchase orders.';
  end if;
  select * into pre from public.bt_po_prefix_for(p_project_id, p_letters);
  if t not in ('L', 'M') then
    return jsonb_build_object('letters', pre.letters, 'letters_locked', not pre.is_new, 'po_number', null);
  end if;
  select coalesce(max(seq), 0) + 1 into next_seq
  from public.purchase_orders where project_id::text = p_project_id and po_type = t;
  return jsonb_build_object('letters', pre.letters, 'letters_locked', not pre.is_new,
                            'po_number', pre.prefix || '-' || t || lpad(next_seq::text, 3, '0'));
end
$$;

revoke all on function public.po_preview(text, text, text) from public, anon;
grant execute on function public.po_preview(text, text, text) to authenticated;

-- The first draft of create_po (without labor/material) is replaced below.
drop function if exists public.create_po(text, text);

-- Make a PO: picks the number and logs who asked for it and why.
create or replace function public.create_po(p_project_id text, p_type text, p_reason text, p_letters text default null)
returns public.purchase_orders
language plpgsql
security definer
set search_path = public
as $$
declare
  me       public.people;
  job      record;
  pre      record;
  t        text := upper(coalesce(p_type, ''));
  next_seq integer;
  po       public.purchase_orders;
begin
  select * into me from public.people where id = auth.uid() and active;
  if me.id is null or coalesce(me.role, '') not in ('admin', 'accounting', 'project_manager') then
    raise exception 'You don''t have permission to create purchase orders.';
  end if;
  if t not in ('L', 'M') then
    raise exception 'Pick labor or material.';
  end if;
  if length(trim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Say what the purchase is for.';
  end if;

  -- One PO at a time per job, and one new street number at a time, so
  -- numbers never collide.
  select id into job from public.projects where id::text = p_project_id for update;
  if job.id is null then
    raise exception 'That job wasn''t found.';
  end if;
  perform pg_advisory_xact_lock(hashtext('bt_po_prefix'));

  select * into pre from public.bt_po_prefix_for(p_project_id, p_letters);
  if pre.is_new then
    update public.projects set po_prefix = pre.prefix where id = job.id;
  end if;

  select coalesce(max(seq), 0) + 1 into next_seq
  from public.purchase_orders where project_id = job.id and po_type = t;

  insert into public.purchase_orders (po_number, project_id, po_type, seq, reason, requested_by, requested_by_name)
  values (pre.prefix || '-' || t || lpad(next_seq::text, 3, '0'), job.id, t, next_seq, trim(p_reason),
          me.id, coalesce(nullif(me.full_name, ''), me.email))
  returning * into po;
  return po;
end
$$;

revoke all on function public.create_po(text, text, text, text) from public, anon;
grant execute on function public.create_po(text, text, text, text) to authenticated;
