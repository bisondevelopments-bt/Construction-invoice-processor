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

**POs → Create PO** asks three things: which job (from the loaded jobs), labor or material, and what the purchase is for. It shows the PO number before you create it, then logs it with who asked for it and when.

**PO number: `NS01-M001`**

| Part | Means |
|---|---|
| `NS` | 2 letters for the job's street |
| `01` | Which job on that street: 01, 02, 03 … in the order each job gets its first PO |
| `-` | Dash |
| `M` / `L` | Material or labor |
| `001` | That job's next material (or labor) PO. Labor and material count separately: one job can have M001 and L001. |

Examples: 123 Northside Dr → `NS01-M001`, `NS01-M002`, `NS01-L001`. 140 Northside Dr → `NS02-M001`.

- **Street letters** are suggested from the address (Northside → NS, Lakeview → LV, Oak Ridge → OR, Oak St → OA), skipping the house number, "Lot 12" and N/S/E/W. On a job's first PO, the person can change them. After that the job keeps them, so its numbers never change.
- The database hands out the numbers, so two people creating POs at once never get the same one. POs can't be edited or deleted, so a number is never reused.
- Admins, accounting and project managers can create POs and see the list. Field supervisors can't.
