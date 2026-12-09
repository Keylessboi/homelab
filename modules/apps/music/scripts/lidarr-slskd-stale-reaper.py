#!/usr/bin/env python3
"""Remove Soulseek queue records that are queued, at zero progress, for 7+ days."""
import datetime as dt, json, os, sys, urllib.error, urllib.request

LIDARR = os.environ["LIDARR_URL"].rstrip("/")
LKEY = os.environ["LIDARR_API_KEY"]
CLIENT = os.environ.get("CLIENT_NAME", "Slskd2")
STALE = float(os.environ.get("STALE_DAYS", "7")) * 86400
MAX_REMOVE = int(os.environ.get("MAX_REMOVE", "40"))
APPLY = os.environ.get("APPLY", "false").lower() in ("1", "true", "yes")

def lidarr(method, path, timeout=180):
    req = urllib.request.Request(LIDARR + path, method=method,
                                 headers={"X-Api-Key": LKEY})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode()

def age_seconds(rec, now):
    try:
        added = dt.datetime.fromisoformat(rec["added"].replace("Z", "+00:00"))
    except (KeyError, ValueError, AttributeError):
        return -1                      # unknown age is never stale
    return (now - added).total_seconds()

recs, page = [], 1
while True:
    d = json.loads(lidarr("GET", "/api/v1/queue?page=%d&pageSize=250"
                                 "&includeUnknownArtistItems=true" % page))
    batch = d.get("records") or []
    recs += batch
    if not batch or len(recs) >= (d.get("totalRecords") or 0):
        break
    page += 1
if not recs:
    sys.exit("lidarr returned an empty queue - refusing to act")

now = dt.datetime.now(dt.timezone.utc)
mine = [r for r in recs if r.get("downloadClient") == CLIENT]
stale = []
for r in mine:
    if r.get("trackedDownloadState") != "downloading" or r.get("status") != "queued":
        continue                       # transferring, failed or importing: not ours to remove
    size, left = r.get("size") or 0, r.get("sizeleft") or 0
    if size > 0 and left < size:
        continue                       # some bytes arrived
    if age_seconds(r, now) < STALE:
        continue
    stale.append(r)
stale.sort(key=lambda r: -age_seconds(r, now))

print("%d queue records | %d for %s | %d stale (queued, 0%%, >= %g days) | apply=%s"
      % (len(recs), len(mine), CLIENT, len(stale), STALE / 86400, APPLY))
batch = stale[:MAX_REMOVE]
if len(stale) > MAX_REMOVE:
    print("  capped at MAX_REMOVE=%d of %d" % (MAX_REMOVE, len(stale)))
removed = failed = 0
for r in batch:
    label = "%.0fd %s" % (age_seconds(r, now) / 86400, (r.get("title") or "")[:60])
    if not APPLY:
        print("  WOULD REMOVE", label)
        continue
    try:
        lidarr("DELETE", "/api/v1/queue/%d?removeFromClient=true&blocklist=true"
                         "&skipRedownload=true&changeCategory=false" % r["id"])
        removed += 1
        print("  removed", label)
    except urllib.error.HTTPError as e:
        if e.code == 404:              # already gone (Lidarr removed it first): fine
            print("  already gone", label)
            continue
        failed += 1
        print("  FAILED %s: %s" % (label, e))
    except Exception as e:
        failed += 1
        print("  FAILED %s: %s" % (label, e))
print("removed %d, failed %d, still stale %d" % (removed, failed, len(stale) - removed))
sys.exit(1 if failed else 0)
