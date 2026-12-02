-- ============================================================================
-- Step 2: Lock BuildTrack's data to signed-in people with the right role.
-- Run this AFTER step 1, after your own role is set to admin, and after the
-- new BuildTrack page (with the sign-in screen) is in place. From this point,
-- the old page without a sign-in stops working.
--
--   admin, accounting  -> see and change everything in BuildTrack
--   project_manager    -> see job costs and budgets, change nothing (for now)
--   field_supervisor   -> no costs, budgets or pay
--   no role / signed out -> nothing
--
-- Safe to run more than once. Only touches BuildTrack's tables; the Job
-- Tracker's jt_ tables are left alone.
-- ============================================================================

-- Fills in who added / changed a row. The person can't fake it.
create or replace function public.bt_audit()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return new;  -- changes made in the SQL editor or by the server
  end if;
  if tg_op = 'INSERT' then
    new.created_by := auth.uid();
  else
    new.created_by := old.created_by;
  end if;
  new.updated_by := auth.uid();
  new.updated_at := now();
  return new;
end
$$;

do $$
declare
  t   text;
  pol record;
  cost_tables text[] := array['projects', 'invoices', 'budget_lines', 'change_orders'];
  ref_tables  text[] := array['cost_categories', 'cost_codes'];
begin
  foreach t in array cost_tables || ref_tables loop
    -- Remove whatever rules were there before (including any "allow everyone").
    for pol in select policyname from pg_policies where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', pol.policyname, t);
    end loop;

    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on table public.%I from anon', t);
    execute format('grant select, insert, update, delete on table public.%I to authenticated', t);

    -- Only accounting and admins change the books.
    execute format('create policy bt_insert on public.%I for insert to authenticated with check (public.can_edit_books())', t);
    execute format('create policy bt_update on public.%I for update to authenticated using (public.can_edit_books()) with check (public.can_edit_books())', t);
    execute format('create policy bt_delete on public.%I for delete to authenticated using (public.can_edit_books())', t);

    -- Record who added and who last changed each row.
    execute format('alter table public.%I add column if not exists created_by uuid references public.people (id) on delete set null', t);
    execute format('alter table public.%I add column if not exists updated_by uuid references public.people (id) on delete set null', t);
    execute format('alter table public.%I add column if not exists updated_at timestamptz', t);
    execute format('drop trigger if exists bt_audit on public.%I', t);
    execute format('create trigger bt_audit before insert or update on public.%I for each row execute function public.bt_audit()', t);
  end loop;

  -- Cost data: admins, accounting and project managers can read it.
  foreach t in array cost_tables loop
    execute format('create policy bt_read on public.%I for select to authenticated using (public.can_see_costs())', t);
  end loop;

  -- Cost codes and categories are just a list of names: anyone with a role can read them.
  foreach t in array ref_tables loop
    execute format('create policy bt_read on public.%I for select to authenticated using (public.my_role() is not null)', t);
  end loop;
end
$$;

-- The dashboard's summary views must follow the same rules as the tables
-- underneath them (by default a view would skip them).
do $$
declare v text;
begin
  foreach v in array array['budget_vs_actual', 'project_summary'] loop
    if exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = 'public' and c.relname = v and c.relkind = 'v') then
      execute format('alter view public.%I set (security_invoker = true)', v);
      execute format('revoke all on table public.%I from anon', v);
      execute format('grant select on table public.%I to authenticated', v);
    else
      raise notice 'Skipped %: not a plain view. Tell Claude so it can be locked down another way.', v;
    end if;
  end loop;
end
$$;
