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
for f in ("bt-hub.js", "receipt.html", "receipt-test.html", "receipt-help.html", "receipt-icon.png", "privacy.html", "co-sign.html", "lw-sign.html", "draw.html"):
    shutil.copy(os.path.join(ROOT, f), SITE)
# The app page, with what a phone or computer needs to install it as an app (own icon, opens full-screen).
HEAD = """<meta name="theme-color" content="#1D2733">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="apple-mobile-web-app-title" content="BuildTrack">
<link rel="manifest" href="manifest.webmanifest">
<link rel="apple-touch-icon" href="icon-180.png?v=2">
<link rel="icon" href="icon-192.png?v=2">
"""
html = open(os.path.join(ROOT, "index.html"), encoding="utf-8").read()
if "</head>" not in html:
    sys.exit("index.html: no </head> found")
open(os.path.join(SITE, "index.html"), "w", encoding="utf-8").write(html.replace("</head>", HEAD + "</head>", 1))
for f in os.listdir(os.path.join(ROOT, "static")):
    shutil.copy(os.path.join(ROOT, "static", f), SITE)
json.dump({
    "name": "Bison BuildTrack", "short_name": "BuildTrack", "start_url": "./", "scope": "./",
    "display": "standalone", "background_color": "#2E7D4F", "theme_color": "#2E7D4F",
    "icons": [{"src": "icon-192.png?v=2", "sizes": "192x192", "type": "image/png", "purpose": "any"},
              {"src": "icon-512.png?v=2", "sizes": "512x512", "type": "image/png", "purpose": "any"}],
}, open(os.path.join(SITE, "manifest.webmanifest"), "w"))
shutil.copytree(os.path.join(ROOT, "legal"), os.path.join(SITE, "legal"))
with open(os.path.join(SITE, "config.js"), "w") as fh:
    fh.write("window.BT_CONFIG=" + json.dumps({"url": url, "anon": anon}) + ";\n")
open(os.path.join(SITE, ".nojekyll"), "w").close()
print("Built", sorted(os.listdir(SITE)))
