#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h:h}"
WEBSITE="$ROOT/website"

python3 - "$WEBSITE" <<'PY'
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlparse
import sys

root = Path(sys.argv[1]).resolve()
index = root / "index.html"

class SiteParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.refs = []
        self.ids = set()
        self.title = ""
        self.in_title = False
        self.description = None
        self.canonical = None
        self.order = []

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "nav":
            self.order.append(values.get("id"))
        if tag == "button" and "aria-controls" in values:
            self.order.append(("controls", values["aria-controls"]))
        if "id" in values:
            self.ids.add(values["id"])
        for attribute in ("href", "src"):
            if attribute in values:
                self.refs.append((tag, attribute, values[attribute]))
        if tag == "title":
            self.in_title = True
        if tag == "meta" and values.get("name") == "description":
            self.description = values.get("content")
        if tag == "link" and values.get("rel") == "canonical":
            self.canonical = values.get("href")

    def handle_endtag(self, tag):
        if tag == "title":
            self.in_title = False

    def handle_data(self, data):
        if self.in_title:
            self.title += data

parser = SiteParser()
parser.feed(index.read_text(encoding="utf-8"))
errors = []

if not parser.title.strip():
    errors.append("index.html is missing a title")
if not parser.description:
    errors.append("index.html is missing a meta description")
if not parser.canonical:
    errors.append("index.html is missing a canonical URL")

# Tab must go from the menu button into the menu it opens.
control, menu = ("controls", "primary-navigation"), "primary-navigation"
if control not in parser.order or menu not in parser.order:
    errors.append("the navigation menu or its button is missing")
elif parser.order.index(control) > parser.order.index(menu):
    errors.append("the menu button must come before the navigation it opens")

for tag, attribute, value in parser.refs:
    if not value or value.startswith(("mailto:", "tel:", "data:")):
        continue
    parsed = urlparse(value)
    if parsed.scheme in ("http", "https"):
        continue
    if value.startswith("#"):
        if value[1:] not in parser.ids:
            errors.append(f"broken fragment {value}")
        continue
    target = (root / parsed.path).resolve()
    if root not in target.parents and target != root:
        errors.append(f"local reference escapes website root: {value}")
    elif not target.exists():
        errors.append(f"missing local asset: {value}")

for required in ("robots.txt", "sitemap.xml", "styles.css", "script.js"):
    if not (root / required).is_file():
        errors.append(f"missing website file: {required}")

callback = root / "lastfm-callback.html"
if not callback.is_file():
    errors.append("missing Last.fm callback page")
else:
    callback_source = callback.read_text(encoding="utf-8")
    if "aura://now-playing" not in callback_source:
        errors.append("Last.fm callback page has no link back to Aura")

if errors:
    print("Website verification failed:", file=sys.stderr)
    for error in errors:
        print(f"- {error}", file=sys.stderr)
    raise SystemExit(1)

print(f"Verified website metadata, fragments, and {len(parser.refs)} references")
PY
