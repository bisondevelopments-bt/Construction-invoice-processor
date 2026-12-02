# BuildTrack

Bison Developments' job-cost app: budgets, invoices, the invoice queue, purchase orders, change orders and accounts payable. It feeds QuickBooks.

- **Live site:** https://bisondevelopments-bt.github.io/Construction-invoice-processor/
- **Data:** the Bison hub (Supabase project `grvbeegfftueoyqxitwd`), shared with the Job Tracker. Same sign-in, same people, jobs, vendors and documents. BuildTrack's own tables start with `bt_` and are defined in `supabase/bt.sql`.
- **Who can do what** (enforced by the database):
  - Operations (admin) and accounting: everything.
  - Project managers: on their own homes, set budgets, approve invoices (including receipts from the field), create and link POs, log change orders.
  - Field supervisors: send in invoices and receipts, and see only what they sent. Never costs or budgets.
- **PO numbers:** street code + job number on that street + `-L` (labor) or `-M` (material) + count, e.g. `NS01-M001`. Street codes live in `bt_street_codes`.

## Files

| File | What it is |
|---|---|
| `index.html` | The app (screens) |
| `bt-hub.js` | Sign-in and the connection to the hub (tables, files, Claude via the hub's `jt-ai` function) |
| `supabase/bt.sql` | BuildTrack's tables, rules and starting cost codes. Run after the hub's own `hub.sql` |
| `scripts/build.py` | Builds the site into `site/` with the hub settings |
| `.github/workflows/deploy.yml` | On every push to `main`: runs `bt.sql` on the hub, then publishes the site |
| `construction-cost-tracker.html` | The old version (own Supabase + local Python server). Kept for reference only |

## Setup (once)

In this repo's **Settings → Secrets and variables → Actions**, add the same values the Job Tracker repo uses:

- secret `SUPABASE_ACCESS_TOKEN`
- variable `SUPABASE_URL` = `https://grvbeegfftueoyqxitwd.supabase.co`
- variable `SUPABASE_ANON_KEY` = the hub's public (anon) key

Then **Settings → Pages → Source: GitHub Actions**, and re-run the latest **Deploy BuildTrack** workflow.
