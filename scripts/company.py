#!/usr/bin/env python3
"""Put the company's own name, email, people, colors and web address into the app, from company.json.

The same script and the same company.json are used in all the apps: fill it in once and copy it to each.
The code is written with Bison's information in it. This runs at the start of every deploy, on GitHub's
temporary copy only, and swaps in whatever company.json says. For Bison nothing changes. To set the app up
for another company: fill in company.json (and cost-codes.csv in BuildTrack), replace the icon files, and deploy.

  python3 scripts/company.py           swap in the information (and hand the names to the deploy steps)
  python3 scripts/company.py --check   only check company.json and list what still needs a person

New code can keep saying "Bison Developments"; it is picked up here without any extra work.
"""
import csv, json, os, re, sys
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BISON = {
    "company_name": "Bison Developments", "legal_name": "Bison Developments, LLC", "short_name": "Bison", "letter": "B",
    "email": "bisondevelopments@gmail.com", "site": "https://bisondevelopments-bt.github.io", "state": "Tennessee",
    "time_zone": "America/Chicago", "main_color": "#F5B700", "dark_color": "#1D2733",
    "owner": "Allen Dixon", "access_manager": "James Monroe",
    "street": "102 S Hartmann Dr, Suite G329", "city_line": "Lebanon, TN 37087",
    "billing_email": "billingbison@gmail.com", "vendor_drive_folder": "1vh1scD3DMzbyhda9-vgsbSAT-hb4O2L0",
}
# These need a person when the company changes; no simple swap is right.
BY_HAND = [
    ("app/tracker.html", "const SCHEDULE=", "Build steps and inspections"),
    ("app/tracker.html", "const OPTIONS=", "Setup questions for each home"),
    ("app/tracker.html", "const PERMIT_LINKS=", "Permit websites"),
    ("static/icon-512.png", None, "App icons (icon-180, icon-192 and icon-512)"),
    ("receipt-icon.png", None, "Receipt link icon"),
    ("supabase/functions/_shared/invoicepush-core.js", "export function nextNumber", "How customer invoices are numbered"),
]
BY_HAND_STATE = [
    ("app/tracker.html", "const STATES=", "States, and the ZIP code table above it (Tennessee and Kentucky only)"),
    ("app/tracker.html", "Tennessee 811 locate request", "811 wording, notice days and ticket life"),
    ("app/tracker.html", "State Fire Marshal", "Who handles permits and septic (Claude's instructions for finding utilities)"),
    ("app/tracker.html", "Tennessee has no required form", "Lien waiver wording: have an attorney check it"),
    ("lw-sign.html", None, "Lien waiver signing page: have an attorney check it"),
    ("co-sign.html", None, "Change order signing page: have an attorney check it"),
    ("supabase/functions/bt-google/index.ts", "Tennessee's Bureau", "Workers' comp exemption papers in the new state"),
]


def load():
    c = json.load(open(os.path.join(ROOT, "company.json"), encoding="utf-8"))
    problems = []
    for k in BISON:
        v = c.get(k)
        if not isinstance(v, str) or not v.strip():
            problems.append(f"{k} is empty")
        elif re.search(r"""['"`\\<>${}\r\n]""", v):
            problems.append(f"{k} can't have quotes, apostrophes or any of ` \\ < > $ {{ }} in it")
    if not problems:
        c = {k: c[k].strip() for k in BISON}
        c["site"] = c["site"].rstrip("/")
        if not re.fullmatch(r"https://[a-z0-9.-]+", c["site"]):
            problems.append("site should look like https://yourcompany.github.io (lowercase, nothing after it)")
        for k in ("email", "billing_email"):
            if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", c[k]):
                problems.append(f"{k} isn't an email address")
        for k in ("main_color", "dark_color"):
            if not re.fullmatch(r"#[0-9A-Fa-f]{6}", c[k]):
                problems.append(f"{k} should look like #F5B700")
        try:
            ZoneInfo(c["time_zone"])
        except Exception:
            problems.append("time_zone should look like America/New_York")
        if len(c["letter"]) != 1:
            problems.append("letter should be one letter")
    if problems:
        sys.exit("company.json needs fixing:\n  - " + "\n  - ".join(problems))
    return c


def zone_label(c):
    """What goes after a time on signed papers: " CT", " ET" and so on; nothing outside the four main US zones."""
    name = datetime(2026, 1, 15, tzinfo=ZoneInfo(c["time_zone"])).tzname()
    return {"EST": " ET", "CST": " CT", "MST": " MT", "PST": " PT"}.get(name, "")


def utc_cron(c, hour, minute):
    """A morning time in the company's own zone, as the UTC "minute hour" the database scheduler needs (winter time)."""
    t = datetime(2026, 1, 15, hour, minute, tzinfo=ZoneInfo(c["time_zone"])).astimezone(timezone.utc)
    return f"{t.minute} {t.hour}"


def swaps(c):
    """(what to look for, what to put). Longer matches come first, and the text is read once, so a new name is never swapped again."""
    first = lambda k: c[k].split()[0]
    host = lambda s: s.split("//", 1)[1]
    return [
        (r"Bison Developments, LLC", c["legal_name"]),
        (r"Bison Developments", c["company_name"]),
        (re.escape(BISON["email"]), c["email"]), (re.escape(BISON["billing_email"]), c["billing_email"]),
        (re.escape(BISON["street"]), c["street"]), (re.escape(BISON["city_line"]), c["city_line"]),
        (re.escape(BISON["vendor_drive_folder"]), c["vendor_drive_folder"]),
        (re.escape(host(BISON["site"])), host(c["site"])),
        (r"James Monroe", c["access_manager"]), (r"'james monroe'", f"'{c['access_manager'].lower()}'"),
        (r"Allen Dixon", c["owner"]), (r"'allen dixon'", f"'{c['owner'].lower()}'"),
        (r"\b([Oo])nly James\b", lambda m: f"{m.group(1)}nly {first('access_manager')}"),
        (r"\bAllen('{1,2})s master access is permanent; his sign-in", lambda m: f"{first('owner')}{m.group(1)}s master access is permanent; this sign-in"),
        (r"\bAllen('{1,2})s master access", lambda m: f"{first('owner')}{m.group(1)}s master access"),
        (r"\(Allen(, for example)?\)", lambda m: f"({first('owner')}{m.group(1) or ''})"),
        (r"the yellow Bison icon", f"the {c['short_name']} icon"),
        (r"/\^bison/i", f"/^{re.escape(c['short_name'].lower())}/i"),   # who an insurance certificate is made out to
        (r'(?<=\+ )" CT"', f'"{zone_label(c)}"'),
        (r"\bColey Ct\b", "Maple Ct"), (r"\bColey Court\b", "Maple Court"), (r"\bAnnie Hollow\b", "Oak Hill"), (r"\bDog Branch\b", "River Bend"),   # practice homes
        (r"\['Jacob Guffey', 'James Webb'\]", "['Sam Smith', 'Pat Jones']"),
        (r"What's left on 185 Northside\?", "Which homes are running late?"),
        (r"\bin Tennessee\b(?=[.,)\s])", f"in {c['state']}"),
        (re.escape(BISON["time_zone"]), c["time_zone"]),
        (r"(?i:#F5B700)", c["main_color"]), (r"(?i:#1D2733)", c["dark_color"]),
        (r'(?<=<div class="bxsw-m">)B(?=</div>)', c["letter"]),
        (r'(?<=o\.mark \|\| ")B(?=")', c["letter"]),
        (r"\bBison\b", c["short_name"]),   # the word on its own; code names such as BisonHub and bison-hub.js stay
    ]


def files():
    out = []
    for d, dirs, names in os.walk(ROOT):
        dirs[:] = [x for x in dirs if x not in (".git", ".github", "tests", "static", "site", "node_modules")]
        for n in names:
            rel = os.path.relpath(os.path.join(d, n), ROOT)
            if n.endswith((".html", ".js", ".ts", ".sql")) or rel == os.path.join("scripts", "build.py"):
                out.append(rel)
    return sorted(out)


def cost_codes():
    """BuildTrack only: put cost-codes.csv in place of Bison's starting list, and take out Bison's streets and vendor fixes."""
    p, sheet = os.path.join(ROOT, "supabase", "bt.sql"), os.path.join(ROOT, "cost-codes.csv")
    if not os.path.exists(p):
        return
    sql = open(p, encoding="utf-8").read()
    rows, bad, seen = [], [], set()
    with open(sheet, encoding="utf-8-sig", newline="") as fh:
        for n, r in enumerate(csv.DictReader(fh), 2):
            r = {k: (v or "").strip() for k, v in r.items() if k}
            if not any(r.values()):
                continue
            miss = [k for k in ("code", "name", "category_code", "category") if not r.get(k)]
            if miss:
                bad.append(f"row {n}: missing {', '.join(miss)}")
            elif not re.fullmatch(r"[A-Za-z0-9.-]+", r["code"] + r["category_code"]):
                bad.append(f"row {n}: codes can only have letters, numbers, dots and dashes")
            elif r["code"] in seen:
                bad.append(f"row {n}: {r['code']} is on the list twice")
            else:
                seen.add(r["code"]); rows.append(r)
    m = lambda start: re.search(re.escape(start) + r".*?on conflict[^;]*;\n", sql, re.S)
    # which Job Tracker tasks finish each code; every task keeps its own "only on homes with..." rule
    t = re.search(r"(select c\.id, m\.k, m\.cond from \(values\n)(.*?)(\n\s*\) as )", sql, re.S)
    if not t:
        sys.exit("cost-codes.csv: the task list in bt.sql has moved; update cost_codes() in scripts/company.py")
    rules = {k: cond for k, cond in re.findall(r"\('[^']+','([^']+)','(\{.*?\})'::jsonb\)", t.group(2))}
    links = []
    for r in rows:
        for k in filter(None, re.split(r"[;\s]+", r.get("done_when", ""))):
            if k in rules:
                links.append(f"      ('{r['code']}','{k}','{rules[k]}'::jsonb)")
            else:
                bad.append(f"{r['code']}: {k} isn't a Job Tracker task")
    if bad or not rows:
        sys.exit("cost-codes.csv needs fixing:\n  - " + "\n  - ".join(bad or ["the list is empty"]))
    q = lambda x: "'" + x.replace("'", "''") + "'"
    cats = {}
    for r in rows:
        cats.setdefault(r["category_code"], r["category"])
    new_cats = ("insert into public.bt_cost_categories (id, code, name, sort_order) values\n" + ",\n".join(
        f"  ({q('cat-' + k)}, {q(k)}, {q(v)}, {i})" for i, (k, v) in enumerate(cats.items(), 1)) + "\non conflict (id) do nothing;\n")
    new_codes = ("insert into public.bt_cost_codes (id, category_id, code, name) values\n" + ",\n".join(
        f"  ({q('cc-' + r['code'])}, {q('cat-' + r['category_code'])}, {q(r['code'])}, {q(r['name'])})" for r in rows) + "\non conflict (id) do nothing;\n")
    fixes = re.search(r"-- 2026-12-13 vendor fixes James asked for.*?Circle S Electric%'\);\n", sql, re.S)
    spots = [(m("insert into public.bt_cost_categories (id, code, name, sort_order) values"), new_cats),
             (m("insert into public.bt_cost_codes (id, category_id, code, name) values"), new_codes),
             (m("insert into public.bt_street_codes (street_key, code) values"), "-- Street codes are made from each street's name as homes are added.\n"),
             (fixes, "")]
    if not all(x for x, _ in spots):
        sys.exit("cost-codes.csv: a list in bt.sql has moved; update cost_codes() in scripts/company.py")
    spots.append((t, t.group(1) + (",\n".join(links) or "      (null::text,null::text,'{}'::jsonb)") + t.group(3)))
    for x, put in sorted(spots, key=lambda z: -z[0].start()):
        sql = sql[:x.start()] + put + sql[x.end():]
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(sql)
    print(f"Cost codes: {len(rows)} codes in {len(cats)} groups, {len(links)} linked to Job Tracker tasks.")


def stamp(text, rules):
    pat = re.compile("|".join(f"(?P<r{i}>{p})" for i, (p, _) in enumerate(rules)))
    def put(m):
        i = int(m.lastgroup[1:])
        want = rules[i][1]
        return want(re.match(rules[i][0], m.string[m.start():])) if callable(want) else want
    return pat.sub(put, text)


def by_hand(c):
    todo = BY_HAND + (BY_HAND_STATE if c["state"] != BISON["state"] else [])
    print("Still needs a person:")
    for f, mark, what in todo:
        if not os.path.exists(os.path.join(ROOT, f)):
            continue   # another app's file
        line = ""
        if mark:
            src = open(os.path.join(ROOT, f), encoding="utf-8").read()
            at = src.find(mark)
            line = f", line {src.count(chr(10), 0, at) + 1}" if at >= 0 else ""
        print(f"  - {what}: {f}{line}")


def main():
    c = load()
    same = c == BISON
    if "--check" in sys.argv:
        print(f"company.json is fine: {c['company_name']}")
        if not same:
            by_hand(c)
        return
    rules, changed = swaps(c), 0
    if not same:
        cost_codes()
        for f in files():
            p = os.path.join(ROOT, f)
            with open(p, encoding="utf-8", newline="") as fh:
                old = fh.read()
            new = stamp(old, rules)
            if new != old:
                with open(p, "w", encoding="utf-8", newline="") as fh:
                    fh.write(new)
                changed += 1
    env = os.environ.get("GITHUB_ENV")
    if env:
        with open(env, "a", encoding="utf-8") as fh:
            for k in ("company_name", "site", "main_color", "dark_color"):
                fh.write(f"CO_{k.upper()}={c[k]}\n")
            fh.write(f"CO_BILL_PAY_CRON={utc_cron(c, 6, 30)}\n")
    print(f"{c['company_name']}: " + ("the code already says this, nothing to swap." if same else f"swapped in {changed} files."))
    if not same:
        by_hand(c)


if __name__ == "__main__":
    main()
