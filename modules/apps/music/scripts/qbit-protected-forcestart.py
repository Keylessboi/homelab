#!/usr/bin/env python3
"""Force-start every torrent on a protected tracker.

Queued torrents do not announce; private trackers read that as a
hit-and-run. Force start bypasses the queue and keeps them announcing.
"""
import http.cookiejar, json, os, sys, urllib.parse, urllib.request

CATEGORIES = {c.strip() for c in os.environ.get("QBIT_CATEGORIES", "music").split(",") if c.strip()}

URL = os.environ["QBIT_URL"].rstrip("/")
PROTECTED = [d.strip().lower() for d in
             os.environ.get("PROTECTED_TRACKERS",
                            "").split(",")
             if d.strip()]

jar = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

def call(path, data=None, timeout=120):
    d = urllib.parse.urlencode(data).encode() if data else None
    with op.open(URL + path, d, timeout=timeout) as r:
        return r.read().decode()

# qBittorrent 5.2 answers a good login with an empty body (5.1 said
# "Ok.") and a bad one with HTTP 401, which raises. Only 5.1's explicit
# "Fails." is left to catch here.
if "Fails" in call("/api/v2/auth/login",
                    {"username": os.environ["QBIT_USER"],
                     "password": os.environ["QBIT_PASS"]}):
    sys.exit("qbittorrent login failed")

torrents = json.loads(call("/api/v2/torrents/info"))
# Only the music categories: other categories (games from homelab-game-install, ...) are not ours to touch.
torrents = [t for t in torrents if t.get("category") in CATEGORIES]
print(f"{len(torrents)} torrents total")

protected, checked = [], 0
for t in torrents:
    # The info payload carries the CURRENTLY-WORKING tracker, which is
    # empty for a stopped or queued torrent - exactly the ones that matter
    # here. So fall back to the per-torrent tracker list when it is blank,
    # rather than assuming an unmatched torrent is unprotected.
    tr = (t.get("tracker") or "").lower()
    if tr:
        hit = any(d in tr for d in PROTECTED)
    else:
        checked += 1
        try:
            raw = call("/api/v2/torrents/trackers?hash=" + t["hash"], timeout=60).lower()
        except Exception as e:
            # Unreachable tracker list means "do not know". Treat as
            # protected: the cost of force-starting a public torrent is a
            # little disk I/O, the cost of the reverse is the account.
            print(f"  HOLD-SAFE (tracker list unavailable: {e}) {t['name'][:40]}")
            protected.append(t)
            continue
        hit = any(d in raw for d in PROTECTED)
    if hit:
        protected.append(t)

print(f"looked up {checked} torrents with no active tracker")
print(f"{len(protected)} on protected trackers {PROTECTED}")

already = [t for t in protected if t.get("force_start")]
todo = [t for t in protected if not t.get("force_start")]
print(f"  already force-started: {len(already)}")
print(f"  to force-start:        {len(todo)}")

if todo:
    # One batched call rather than N - qBittorrent takes pipe-separated
    # hashes, and 2,000 individual POSTs would be its own IOPS problem.
    for i in range(0, len(todo), 100):
        batch = todo[i:i + 100]
        call("/api/v2/torrents/setForceStart",
             {"hashes": "|".join(t["hash"] for t in batch), "value": "true"})
        for t in batch:
            print(f"  FORCE {t['name'][:60]}")
    print(f"force-started {len(todo)}")
else:
    print("nothing to do - every protected torrent already bypasses the queue")
