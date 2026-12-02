# BuildTrack

Bison Developments' accounting app: budgets, invoices, change orders, accounts payable. It feeds QuickBooks.
The whole app is `construction-cost-tracker.html`, and its data lives in Supabase.

## Sign-ins

Everyone signs in with their own email and password. The same accounts work in every Bison app.
Each person's role is kept in the shared `people` table:

| Role | In BuildTrack |
|---|---|
| Admin | Everything, plus the **Team** tab to set roles |
| Accounting | Everything |
| Project Manager | Dashboard, Projects, Change Orders and POs: view only, but can create POs |
| Field Supervisor | No access (no costs, budgets or pay) |
| No role | No access |

The database rules in `supabase/` enforce this. Hiding tabs is only there to keep the screen simple.

### One-time setup (in this order)

1. **Supabase → SQL Editor:** run `supabase/01_people_and_roles.sql`. This adds the shared team list and locks nothing.
2. **Supabase → Authentication → Users → Add user → Create new user:** add yourself and Allen, with Auto Confirm on.
3. **SQL Editor:** make the two of you admins:
   `update people set role = 'admin', full_name = 'Allen Dixon' where email = 'ALLEN-EMAIL';`
   (repeat for yourself)
4. Put the new `construction-cost-tracker.html` wherever BuildTrack runs, sign in, and check that you see your data.
5. **SQL Editor:** run `supabase/02_buildtrack_lockdown.sql`. From now on the database only answers signed-in people with the right role, and the old page without a sign-in stops working.
6. Add everyone else (step 2), then give them roles in the **Team** tab.
7. For **Forgot password?** emails: Authentication → URL Configuration → Redirect URLs → add BuildTrack's address.
8. **SQL Editor:** run `supabase/03_purchase_orders.sql` to turn on the **POs** tab. This can run any time after step 1.

## Purchase orders

**POs → Create PO** asks which job the PO is for (from the loaded jobs) and what the purchase is for. It then gives a PO number and logs it with who asked for it and when.

PO number = 2 letters from the job's street, then a number only when more than one job shares those letters, then a dash and that job's next PO number:

| Job | POs |
|---|---|
| 123 Oak Street (the only "OA" job) | OA-001, OA-002 … |
| 110 Maple Dr and 140 Maple Dr | MA1-001 …, MA2-001 … (lowest house number first) |

- House numbers, "Lot 12" and N/S/E/W are skipped when picking the 2 letters.
- Streets that start with the same 2 letters count as one group (Oak St and Oakland Ct become OA1 and OA2), so no two jobs ever share a PO number.
- A job keeps its letters once its first PO is made, so a new job on the same street never changes old numbers.
- The database hands out the numbers, so two people creating POs at once never get the same one. POs can't be edited or deleted, so a number is never reused.

Both SQL files are safe to run again.
