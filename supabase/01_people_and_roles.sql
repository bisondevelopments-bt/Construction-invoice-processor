-- ============================================================================
-- Step 1: Shared people and roles (used by BuildTrack, the Job Tracker and
-- Lead Gen). Safe to run now: it adds things and doesn't lock anything down.
-- Run it in Supabase -> SQL Editor. Safe to run more than once.
-- ============================================================================

-- Everyone who can sign in to any Bison app. The id is their sign-in account.
create table if not exists public.people (
  id          uuid primary key references auth.users (id) on delete cascade,
  email       text not null,
  full_name   text,
  role        text check (role in ('admin', 'project_manager', 'field_supervisor', 'accounting')),
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

comment on table public.people is
  'Shared hub table: one row per person who can sign in. role decides what they see in every Bison app. No role = no access.';

-- The signed-in person's role, or null if they have none or are switched off.
create or replace function public.my_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select role from public.people where id = auth.uid() and active
$$;

revoke all on function public.my_role() from public, anon;
grant execute on function public.my_role() to authenticated;

-- Shortcut checks used by the security rules in every app.
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() = 'admin', false)
$$;

create or replace function public.can_see_costs() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin', 'accounting', 'project_manager'), false)
$$;

create or replace function public.can_edit_books() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.my_role() in ('admin', 'accounting'), false)
$$;

revoke all on function public.is_admin(), public.can_see_costs(), public.can_edit_books() from public, anon;
grant execute on function public.is_admin(), public.can_see_costs(), public.can_edit_books() to authenticated;

-- When someone is added under Authentication -> Users, give them a row here
-- with no role. An admin then picks their role.
create or replace function public.people_from_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.people (id, email, full_name)
  values (new.id, new.email, nullif(new.raw_user_meta_data ->> 'full_name', ''))
  on conflict (id) do update set email = excluded.email;
  return new;
end
$$;

drop trigger if exists people_from_new_user on auth.users;
create trigger people_from_new_user
  after insert or update of email on auth.users
  for each row execute function public.people_from_new_user();

-- Bring in anyone who already has a sign-in (for example the old team login).
-- They get no role, so they can't see anything until an admin gives them one.
insert into public.people (id, email, full_name)
select u.id, u.email, nullif(u.raw_user_meta_data ->> 'full_name', '')
from auth.users u
on conflict (id) do nothing;

-- Only admins can change roles. A person can't change their own role or
-- switch themselves off, so nobody locks out the last admin by accident.
create or replace function public.people_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null and new.id = auth.uid()
     and (new.role is distinct from old.role or new.active is distinct from old.active) then
    raise exception 'You can''t change your own role or switch yourself off. Ask another admin.';
  end if;
  new.updated_at := now();
  return new;
end
$$;

drop trigger if exists people_guard on public.people;
create trigger people_guard
  before update on public.people
  for each row execute function public.people_guard();

alter table public.people enable row level security;

drop policy if exists people_read on public.people;
drop policy if exists people_admin_insert on public.people;
drop policy if exists people_admin_update on public.people;
drop policy if exists people_admin_delete on public.people;

-- You can always see yourself; anyone with a role can see the team list.
create policy people_read on public.people
  for select to authenticated
  using (id = auth.uid() or public.my_role() is not null);

create policy people_admin_insert on public.people
  for insert to authenticated with check (public.is_admin());

create policy people_admin_update on public.people
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

create policy people_admin_delete on public.people
  for delete to authenticated using (public.is_admin());

revoke all on table public.people from anon;
grant select, insert, update, delete on table public.people to authenticated;
