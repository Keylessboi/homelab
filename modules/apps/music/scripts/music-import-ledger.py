#!/usr/bin/env python3
"""Import ledger: which downloads cellarr has imported into the library.

Why: the library is its own ZFS dataset (and files are converted to Opus), so a download can never be
hardlinked into it; the reapers' old "st_nlink > 1 means imported" test no longer works. cellarr's history is
the reliable record: every finished import writes a downloadImported event (Lidarr event type 8) carrying
the download id (the qBittorrent infohash for torrents).

  music-import-ledger sync              append new downloadImported events to the ledger (idempotent)
  music-import-ledger add-hash H [--title T]   manual entry (e.g. an import done by hand)
  music-import-ledger list              print the ledger

Ledger: LEDGER (default /var/lib/music-imports/ledger.jsonl), one JSON object per line:
  {"id": "<lowercase download id / infohash>", "ts": <epoch of the import>, "title": "..."}
Readers (seed-reaper) only need the "id" and "ts" keys. First entry wins (earliest import time).
"""
import argparse, json, os, re, sys, time, urllib.error, urllib.request, urllib.parse, datetime

LEDGER = os.environ.get("LEDGER", "/var/lib/music-imports/ledger.jsonl")
URL = os.environ.get("CELLARR_URL", "http://127.0.0.1:8686").rstrip("/")
KEYFILE = os.environ.get("CELLARR_KEYFILE", "")


def load():
    ids = {}
    try:
        for line in open(LEDGER):
            try:
                e = json.loads(line)
                ids.setdefault(e["id"], e)
            except (ValueError, KeyError):
                pass
    except OSError:
        pass
    return ids


def append(entries):
    if not entries:
        return
    os.makedirs(os.path.dirname(LEDGER), exist_ok=True)
    with open(LEDGER, "a") as f:
        for e in entries:
            f.write(json.dumps(e) + "\n")


def epoch(s):
    m = re.match(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?", s)
    d = datetime.datetime.strptime(m.group(1), "%Y-%m-%dT%H:%M:%S").replace(tzinfo=datetime.timezone.utc)
    return d.timestamp() + float("0." + (m.group(2) or "0"))


def sync():
    key = os.environ.get("CELLARR_API_KEY") or os.environ.get("LIDARR_API_KEY") or (open(KEYFILE).read().strip() if KEYFILE else "")
    if not key:
        sys.exit("no cellarr API key (CELLARR_API_KEY or CELLARR_KEYFILE)")
    known = load()
    new, page = [], 1
    while True:
        q = urllib.parse.urlencode({"page": page, "pageSize": 500, "eventType": 8, "sortKey": "date", "sortDirection": "descending"})
        req = urllib.request.Request(URL + "/api/v1/history?" + q, headers={"X-Api-Key": key})
        try:
            d = json.load(urllib.request.urlopen(req, timeout=60))
        except (urllib.error.URLError, OSError) as e:      # cellarr down (migration, restart): try next time
            print("cellarr not reachable (%s), nothing synced" % type(e).__name__)
            return
        recs = d.get("records", [])
        stop = False
        for r in recs:
            if r.get("eventType") not in (8, "downloadImported"):
                continue
            did = (r.get("downloadId") or "").lower()
            if not did:
                continue
            if did in known:
                stop = True            # newest first: everything older is already in the ledger
                continue
            known[did] = e = {"id": did, "ts": epoch(r["date"]), "title": (r.get("sourceTitle") or "")[:120]}
            new.append(e)
        if stop or len(recs) < 500:
            break
        page += 1
    append(new)
    print("ledger: %d new imports, %d total" % (len(new), len(known)))


ap = argparse.ArgumentParser()
sub = ap.add_subparsers(dest="m")   # the timer runs it without arguments: sync
sub.add_parser("sync")
a = sub.add_parser("add-hash"); a.add_argument("hash"); a.add_argument("--title", default="manual")
sub.add_parser("list")
x = ap.parse_args()
x.m = x.m or "sync"
if x.m == "sync":
    sync()
elif x.m == "add-hash":
    if x.hash.lower() not in load():
        append([{"id": x.hash.lower(), "ts": time.time(), "title": x.title}])
else:
    for e in load().values():
        print(e["id"], time.strftime("%F", time.gmtime(e["ts"])), e.get("title", ""))
