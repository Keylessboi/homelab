#!/usr/bin/env python3
"""Hourly search for a small batch of missing albums (replaces the old cluster's lidarr-search-sniper).

The old CronJob posted the custom Lidarr command "SearchSniper". cellarr has no such command (only
AlbumSearch / MissingAlbumSearch), and an unbounded MissingAlbumSearch would query every indexer for
every missing album. So: take the monitored missing albums that were searched longest ago (never
searched first; by the later of cellarr's lastSearchTime and this job's own record in STATE_FILE, so it
rotates even if cellarr does not report lastSearchTime) and run AlbumSearch for BATCH of them. Over the day this rotates through the wanted list.
"""
import json, os, sys, time, urllib.request

B = os.environ["LIDARR_URL"].rstrip("/") + "/api/v1"
K = os.environ["LIDARR_API_KEY"]
BATCH = int(os.environ.get("BATCH", "10"))
STATE = os.environ.get("STATE_FILE", "/var/lib/lidarr-search-sniper/state.json")

def call(method, path, payload=None, timeout=120):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(B + path, data=data, method=method,
                                 headers={"X-Api-Key": K, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        body = r.read()
        return json.loads(body) if body else {}

def select(recs, mine, batch):
    """Albums to search now: oldest max(lastSearchTime, own record) first, never searched first."""
    def last(a):
        return max(a.get("lastSearchTime") or "", mine.get(str(a["id"]), ""))  # ISO strings sort by time
    return [a["id"] for a in sorted(recs, key=last)[:batch]]

def main():
    recs, page = [], 1
    while True:
        d = call("GET", "/wanted/missing?page=%d&pageSize=250&monitored=true" % page)
        batch = d.get("records") or []
        recs += batch
        if len(batch) < 250 or len(recs) >= 5000:
            break
        page += 1
    try:
        mine = json.load(open(STATE))
    except (OSError, ValueError):
        mine = {}
    wanted = {str(a["id"]) for a in recs}
    mine = {k: v for k, v in mine.items() if k in wanted}     # prune albums no longer wanted
    if not recs:
        print("no missing monitored albums")
        json.dump(mine, open(STATE, "w"))
        return 0
    ids = select(recs, mine, BATCH)
    cmd = call("POST", "/command", {"name": "AlbumSearch", "albumIds": ids})
    cid = cmd.get("id")
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    mine.update({str(i): now for i in ids})
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    json.dump(mine, open(STATE + ".tmp", "w")); os.replace(STATE + ".tmp", STATE)
    print("AlbumSearch for %d of %d missing albums, command %s" % (len(ids), len(recs), cid), flush=True)
    for _ in range(60):
        st = call("GET", "/command/%s" % cid)
        if st.get("status") in ("completed", "failed", "aborted", "cancelled", "orphaned"):
            print("AlbumSearch %s: %s" % (st["status"], st.get("message")), flush=True)
            return 0 if st["status"] == "completed" else 1
        time.sleep(10)
    print("AlbumSearch still running after 10 min; leaving it to finish", flush=True)
    return 0

if __name__ == "__main__":
    sys.exit(main())
