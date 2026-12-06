#!/usr/bin/env python3
"""Copy the approved apps of the ORION App Store into apps/.

Run by .github/workflows/apps.yml every hour. It reads the store's public
export, and for every app whose approved version is not already here it
downloads the package, checks its SHA-256, and rewrites apps/<slug>/ with the
files exactly as they go on the card, plus store.json and LICENSE. An app that
is no longer in the export (hidden by a moderator, kept out of the copy, or
withdrawn) is removed from apps/. The workflow makes one commit per run,
naming every app that changed.

Only the standard library: nothing to install on the runner.

    python3 .github/scripts/mirror_apps.py            # writes apps/, prints what changed
    python3 .github/scripts/mirror_apps.py --dry-run  # only prints
"""
import base64
import hashlib
import json
import os
import re
import shutil
import sys
import urllib.request
from datetime import datetime, timezone

STORE = os.environ.get("ORION_STORE", "https://orion-store.villanimatteo88.workers.dev")
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
APPS = os.path.normpath(os.path.join(ROOT, "apps"))
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{1,26}$")
DATA_RE = re.compile(r"^data/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$")


def get(path):
    req = urllib.request.Request(STORE + path, headers={"User-Agent": "orion-apps-mirror"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def safe_path(slug, p):
    """The same rule as the store and the Companion: the script and data/.
    A package names its data files "data/x", which on the card is
    /apps/data/<slug>/x: the copy uses the card's layout, so the folder can
    be copied onto a card as it is and published again by the Companion."""
    if p == f"{slug}.lua":
        return p
    if DATA_RE.match(p) and not any(s in (".", "..") for s in p.split("/")):
        return f"data/{slug}/{p[5:]}"
    raise ValueError(f"{slug}: path not allowed in the package: {p}")


LICENSE_TEXT = {
    "MIT": """MIT License

Copyright (c) {year} {author}

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
""",
}

LICENSE_URL = {
    "Apache-2.0": "https://www.apache.org/licenses/LICENSE-2.0.txt",
    "BSD-3-Clause": "https://opensource.org/license/bsd-3-clause",
    "GPL-3.0-or-later": "https://www.gnu.org/licenses/gpl-3.0.txt",
    "CC0-1.0": "https://creativecommons.org/publicdomain/zero/1.0/legalcode.txt",
}


def license_file(lic, author, year):
    if lic in LICENSE_TEXT:
        return LICENSE_TEXT[lic].format(year=year, author=author)
    # The other licences are long and fixed: a pointer with the SPDX id is
    # what tools and GitHub recognise, and it does not go stale.
    return (f"SPDX-License-Identifier: {lic}\n\nCopyright (c) {year} {author}\n\n"
            f"This app is released under the {lic} licence:\n{LICENSE_URL.get(lic, '')}\n")


def write_app(app, files):
    slug = app["slug"]
    d = os.path.join(APPS, slug)
    paths = [safe_path(slug, f["path"]) for f in files]  # all checked before touching the folder
    if os.path.isdir(d):
        shutil.rmtree(d)  # files removed in the new version must go too
    os.makedirs(d)
    for f, rel in zip(files, paths):
        dest = os.path.join(d, rel)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as out:
            out.write(base64.b64decode(f["b64"]))
    year = (app.get("approvedAt") or app.get("updatedAt") or "")[:4] or str(datetime.now(timezone.utc).year)
    with open(os.path.join(d, "LICENSE"), "w") as out:
        out.write(license_file(app["license"], app["author"], year))
    meta = {k: app.get(k) for k in ("slug", "title", "summary", "description", "category", "system",
                                     "author", "license", "version", "sha256", "minApi", "changelog",
                                     "approvedAt")}
    meta["store"] = f"{STORE}/v1/apps/{slug}"
    with open(os.path.join(d, "store.json"), "w") as out:
        json.dump(meta, out, indent=2, ensure_ascii=False)
        out.write("\n")


def main():
    dry = "--dry-run" in sys.argv
    exp = json.loads(get("/v1/export"))
    if exp.get("format") != 1:
        sys.exit(f"unknown export format {exp.get('format')}")
    apps = [a for a in exp["apps"] if SLUG_RE.match(a["slug"])]
    os.makedirs(APPS, exist_ok=True)
    changed = []
    errors = []

    for a in apps:
        cur = os.path.join(APPS, a["slug"], "store.json")
        try:
            with open(cur) as f:
                old = json.load(f)
        except (OSError, ValueError):
            old = {}
        if old.get("sha256") == a["sha256"] and old.get("license") == a["license"]:
            continue
        print(f"{a['slug']}: {old.get('version', '-')} -> {a['version']} ({a['license']}, @{a['author']})")
        if dry:
            continue
        # One broken app is skipped and reported; the others are still copied.
        try:
            pkg = get(f"/v1/apps/{a['slug']}/package?version={urllib.request.quote(a['version'])}")
            if hashlib.sha256(pkg).hexdigest() != a["sha256"]:
                raise ValueError("package checksum mismatch")
            p = json.loads(pkg)
            if p.get("format") != 1 or p.get("slug") != a["slug"]:
                raise ValueError("unexpected package")
            write_app(a, p["files"])
        except Exception as e:  # noqa: BLE001 - any failure of one app
            print(f"  ERROR {a['slug']}: {e}, left as it was")
            errors.append(a["slug"])
            continue
        changed.append(f"{a['slug']} {a['version']} by @{a['author']}")

    wanted = {a["slug"] for a in apps} | set(errors)
    for name in sorted(os.listdir(APPS)):
        if os.path.isdir(os.path.join(APPS, name)) and name not in wanted:
            print(f"{name}: no longer in the store export, removed")
            if not dry:
                shutil.rmtree(os.path.join(APPS, name))
                changed.append(f"{name} removed")

    if not dry:
        index = [{k: a.get(k) for k in ("slug", "title", "summary", "category", "system", "author",
                                         "license", "version")}
                 for a in apps if os.path.isdir(os.path.join(APPS, a["slug"]))]
        with open(os.path.join(APPS, "index.json"), "w") as out:
            json.dump({"apps": index}, out, indent=2, ensure_ascii=False)
            out.write("\n")
    with open(os.environ.get("GITHUB_OUTPUT", os.devnull), "a") as out:
        out.write("message=" + ("; ".join(changed) if changed else "") + "\n")
    print("changed:", len(changed))
    if errors:
        sys.exit(f"apps not copied: {', '.join(errors)}")


if __name__ == "__main__":
    main()
