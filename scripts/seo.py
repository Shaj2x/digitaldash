"""Search and share-preview tags for every public page: title, description, canonical, Open Graph, Twitter card and
JSON-LD. Text lives in scripts/seo.json. The tool pages get theirs from scripts/gen-tools.py, which imports tags() from
here. The hand-made pages (app, home, privacy, terms) are updated in place: run `python3 scripts/seo.py`.
Share images: public/og-app.png, og-home.png, og-tools.png (1200x630)."""
import html, json, os, re

HERE = os.path.dirname(os.path.abspath(__file__))
PUBLIC = os.path.join(HERE, "..", "public")
CFG = json.load(open(os.path.join(HERE, "seo.json"), encoding="utf-8"))
SITE = CFG["site"]
PAGES = CFG["pages"]
START, END = "<!-- share tags: scripts/seo.py -->", "<!-- /share tags -->"
FILES = {"app": "digital-dash.html", "home": "index.html", "privacy": "digital-dash-privacy.html", "terms": "terms.html"}

def url(key):
    return SITE + PAGES[key]["path"]

def app_ld():
    a = PAGES["app"]
    return {"@context": "https://schema.org", "@type": "WebApplication", "name": "Digital Dash", "url": url("app"),
            "description": a["desc"], "applicationCategory": "EducationalApplication", "applicationSubCategory": "Study planner",
            "operatingSystem": "Any (works in the browser; installable)", "browserRequirements": "Requires JavaScript",
            "isAccessibleForFree": True, "image": f"{SITE}/og-app.png",
            "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
            "featureList": ["Focus timer", "Tasks and reminders", "Daily goal and streaks", "Week planner",
                            "Courses and grades", "Themes and live backgrounds", "Works offline"],
            "inLanguage": ["en", "es", "fr", "pt", "de", "it", "vi", "hi", "zh", "ja", "ko"]}

def ld_for(key):
    if key == "app":
        return [app_ld()]
    if key == "home":
        return [{"@context": "https://schema.org", "@type": "WebSite", "name": "Digital Dash", "url": SITE + "/",
                 "description": PAGES["home"]["desc"]}, app_ld()]
    return []

def tags(key, ld=None):
    """The block of head tags for a page. ld: extra JSON-LD objects (the tool pages pass their own)."""
    p = PAGES[key]
    e = lambda s: html.escape(s, quote=True)
    img = f"{SITE}/{p['image']}.png"
    out = [START,
           f"<title>{e(p.get('tab') or p['title'])}</title>",  # the browser tab: short where the page has a "tab" title
           f'<meta name="description" content="{e(p["desc"])}">',
           f'<link rel="canonical" href="{url(key)}">',
           '<meta property="og:type" content="website">',
           '<meta property="og:site_name" content="Digital Dash">',
           f'<meta property="og:title" content="{e(p["title"])}">',
           f'<meta property="og:description" content="{e(p["desc"])}">',
           f'<meta property="og:url" content="{url(key)}">',
           f'<meta property="og:image" content="{img}">',
           '<meta property="og:image:type" content="image/png">',
           '<meta property="og:image:width" content="1200">',
           '<meta property="og:image:height" content="630">',
           f'<meta property="og:image:alt" content="{e(p["alt"])}">',
           '<meta property="og:locale" content="en_US">',
           '<meta name="twitter:card" content="summary_large_image">',
           f'<meta name="twitter:title" content="{e(p["title"])}">',
           f'<meta name="twitter:description" content="{e(p["desc"])}">',
           f'<meta name="twitter:image" content="{img}">',
           f'<meta name="twitter:image:alt" content="{e(p["alt"])}">']
    items = ([ld] if isinstance(ld, dict) else list(ld or [])) + ld_for(key)
    for obj in items:
        out.append('<script type="application/ld+json">' + json.dumps(obj, ensure_ascii=False).replace("</", "<\\/") + "</script>")
    out.append(END)
    return "\n".join(out)

# tags the block replaces, wherever they sit in an old <head>
OLD = re.compile(r'[ \t]*(<title>[^<]*</title>|<meta name="description"[^>]*>|<link rel="canonical"[^>]*>|'
                 r'<meta property="og:[^"]*"[^>]*>|<meta name="twitter:[^"]*"[^>]*>)[ \t]*\n?')

def apply(key, fname):
    path = os.path.join(PUBLIC, fname)
    s = open(path, encoding="utf-8").read()
    head_end = s.index("</head>")
    head, rest = s[:head_end], s[head_end:]
    if START in head:  # re-run: swap the existing block
        a, b = head.index(START), head.index(END) + len(END)
        head = head[:a] + tags(key) + head[b:]
    else:
        head = OLD.sub("", head)
        m = re.search(r'<meta name="viewport"[^>]*>\n', head)
        head = head[:m.end()] + tags(key) + "\n" + head[m.end():]
    open(path, "w", encoding="utf-8").write(head + rest)

if __name__ == "__main__":
    for k, f in FILES.items():
        apply(k, f)
    print("share tags written:", ", ".join(FILES.values()))
