"""Build BuildTrack's website into site/: the page, the hub connection and its settings."""
import json, os, shutil, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SITE = os.path.join(ROOT, "site")
url = os.environ.get("SUPABASE_URL", "").strip()
anon = os.environ.get("SUPABASE_ANON_KEY", "").strip()
if not url or not anon:
    sys.exit("Set the SUPABASE_URL and SUPABASE_ANON_KEY repository variables")

shutil.rmtree(SITE, ignore_errors=True)
os.makedirs(SITE)
for f in ("index.html", "bt-hub.js", "receipt.html", "receipt-icon.png"):
    shutil.copy(os.path.join(ROOT, f), SITE)
shutil.copytree(os.path.join(ROOT, "legal"), os.path.join(SITE, "legal"))
with open(os.path.join(SITE, "config.js"), "w") as fh:
    fh.write("window.BT_CONFIG=" + json.dumps({"url": url, "anon": anon}) + ";\n")
open(os.path.join(SITE, ".nojekyll"), "w").close()
print("Built", sorted(os.listdir(SITE)))
