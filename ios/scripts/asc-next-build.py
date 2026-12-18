#!/usr/bin/env python3
"""Prints the next build number for Boop on App Store Connect: one more than
the highest build uploaded for any platform (iPhone / iPad, Mac, Apple TV
share one record and one number), and never below the project's own.
Reads ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 (the .p8 text) from the
environment. Used by .github/workflows/testflight.yml."""
import json, os, sys, time, urllib.request

import jwt  # pyjwt[crypto]

BUNDLE_ID = "drome.app"
FLOOR = int(sys.argv[1]) if len(sys.argv) > 1 else 0


def get(path):
    now = int(time.time())
    token = jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"},
        os.environ["ASC_KEY_P8"], algorithm="ES256",
        headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"})
    req = urllib.request.Request("https://api.appstoreconnect.apple.com" + path,
                                 headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(req) as r:
        return json.loads(r.read())


apps = get(f"/v1/apps?filter[bundleId]={BUNDLE_ID}&fields[apps]=bundleId")["data"]
if not apps:
    sys.exit(f"No App Store Connect app with bundle ID {BUNDLE_ID}")
highest = FLOOR
path = f"/v1/builds?filter[app]={apps[0]['id']}&limit=200&fields[builds]=version"
while path:
    page = get(path)
    for build in page["data"]:
        try:
            highest = max(highest, int(build["attributes"]["version"]))
        except ValueError:
            pass
    nxt = page.get("links", {}).get("next")
    path = nxt.replace("https://api.appstoreconnect.apple.com", "") if nxt else None
print(highest + 1)
