#!/usr/bin/env python3
"""Remove seeded music torrents that were imported and have seeded long enough.

Owner policy: a torrent is removed (with its files) only after it was imported
AND has seeded for MIN_SEED_DAYS (default 14). "Imported" means either the torrent's
infohash is in the import ledger (LEDGER, written by music-import-ledger from cellarr's
downloadImported history; the library is a separate dataset so there are no hardlinks) and
the import is at least the minimum days old, or every file has st_nlink > 1 (hardlink
import, kept as a second signal), so removing the torrent cannot lose data. Protected trackers (PROTECTED_TRACKERS) are held for
PROTECTED_MIN_SEED_DAYS (default 30) instead.

Deletes nothing unless APPLY=1. MIN_RATIO defaults to 0 (no ratio requirement).
"""
import os, sys, json, urllib.request, urllib.parse, http.cookiejar

URL   = os.environ["QBIT_URL"].rstrip("/")
CAT   = os.environ.get("QBIT_CATEGORY", "music")
MINR  = float(os.environ.get("MIN_RATIO", "0"))
# Substrings matched against a torrent's tracker URLs. Anything matching is
# held for MIN_SEED_DAYS regardless of ratio.
PROTECTED_TRACKERS = [d.strip().lower() for d in
                      os.environ.get("PROTECTED_TRACKERS",
                                     "").split(",")
                      if d.strip()]
MIN_SEED_DAYS = float(os.environ.get("MIN_SEED_DAYS", "14"))
PROTECTED_MIN_SEED_DAYS = float(os.environ.get("PROTECTED_MIN_SEED_DAYS", "30"))
APPLY = os.environ.get("APPLY", "0") == "1"
LEDGER = os.environ.get("LEDGER", "/var/lib/music-imports/ledger.jsonl")
import time

def load_ledger():
    ids = {}
    try:
        for line in open(LEDGER):
            try:
                e = json.loads(line); ids.setdefault(e["id"], e["ts"])
            except (ValueError, KeyError):
                pass
    except OSError:
        pass
    return ids
ledger = load_ledger()

jar = http.cookiejar.CookieJar()
op  = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

def call(path, data=None):
    d = urllib.parse.urlencode(data).encode() if data else None
    with op.open(URL + path, d, timeout=60) as r:
        return r.read().decode()

# qBittorrent 5.2 answers a good login with an empty body (5.1 said
# "Ok.") and a bad one with HTTP 401, which raises. Only 5.1's explicit
# "Fails." is left to catch here.
if "Fails" in call("/api/v2/auth/login",
                    {"username": os.environ["QBIT_USER"],
                     "password": os.environ["QBIT_PASS"]}):
    sys.exit("qbittorrent login failed")

torrents = json.loads(call("/api/v2/torrents/info?category=" + urllib.parse.quote(CAT)))
print(f"{len(torrents)} torrents in category '{CAT}'")

reaped = kept = unsafe = 0
freed = 0
held_seedtime = 0
for t in torrents:
    if t.get("ratio", 0) < MINR:
        kept += 1
        continue
    # PRIVATE TRACKERS GET A MINIMUM SEED TIME, ratio notwithstanding.
    #
    # Protected trackers are private trackers with hit-and-run rules: reaching
    # ratio 1.0 does not entitle you to stop seeding, and removing a
    # torrent early costs the ACCOUNT, not the disk. Ratio can pass 1.0 in
    # hours on a well-seeded book, so without this the reaper would have
    # deleted MAM torrents almost immediately - it had no seed-time check
    # and no tracker check at all.
    #
    # PROTECTED_MIN_SEED_DAYS (30), measured from qBittorrent's own seeding_time (seconds spent
    # seeding, not wall-clock since it was added - a torrent paused for a
    # week has not been seeding for that week).
    #
    # Matching is on the tracker URL rather than the qBittorrent category,
    # because the category says where a file went, not who it came from:
    # Lidarr files MAM audiobook grabs under `music` like anything else.
    # An unreachable tracker list is treated as "private" and held; the
    # cost of holding a torrent too long is disk, and the cost of the
    # opposite is the account.
    trackers_raw = ""
    try:
        trackers_raw = call("/api/v2/torrents/trackers?hash=" + t["hash"])
    except Exception as e:
        print(f"  HOLD  (tracker list unavailable: {e}) {t['name'][:45]}")
        held_seedtime += 1
        continue
    is_protected = any(d in trackers_raw.lower() for d in PROTECTED_TRACKERS)
    need_days = PROTECTED_MIN_SEED_DAYS if is_protected else MIN_SEED_DAYS
    seeded_days = t.get("seeding_time", 0) / 86400.0
    if seeded_days < need_days:
        kind = "private tracker" if is_protected else "seed window"
        print(f"  HOLD  ({kind}, seeded {seeded_days:.1f}d of "
              f"{need_days}d) ratio={t['ratio']:.2f} {t['name'][:42]}")
        held_seedtime += 1
        continue
    path = t.get("content_path") or t.get("save_path")
    if not path or not os.path.exists(path):
        print(f"  SKIP (no path on disk): {t['name'][:60]}")
        unsafe += 1
        continue
    # imported = in the import ledger (import at least need_days old) or every file hardlinked into the library
    imp_ts = ledger.get(t["hash"].lower())
    if imp_ts is not None:
        age_d = (time.time() - imp_ts) / 86400.0
        if age_d < need_days:
            print(f"  HOLD  (imported {age_d:.1f}d ago, need {need_days}d) {t['name'][:50]}")
            held_seedtime += 1
            continue
        files, linked, size = 1, 1, t.get("size", 0)
    else:
        files, linked, size = 0, 0, 0
        if os.path.isfile(path):
            st = os.lstat(path); files, linked, size = 1, (1 if st.st_nlink > 1 else 0), st.st_size
        else:
            for dp, _, fns in os.walk(path):
                for fn in fns:
                    try: st = os.lstat(os.path.join(dp, fn))
                    except OSError: continue
                    files += 1; size += st.st_size
                    if st.st_nlink > 1: linked += 1
        if files == 0 or linked != files:
            print(f"  KEEP  (not imported: not in ledger, {linked}/{files} linked) ratio={t['ratio']:.2f} {t['name'][:50]}")
            unsafe += 1
            continue
    print(f"  REAP  ratio={t['ratio']:.2f} files={files} {t['name'][:55]}")
    reaped += 1; freed += size
    if APPLY:
        call("/api/v2/torrents/delete",
             {"hashes": t["hash"], "deleteFiles": "true"})

print(f"\nreaped={reaped} kept_below_ratio={kept} kept_unsafe={unsafe} "
      f"held_min_seed_time={held_seedtime} "
      f"bytes_in_reaped={freed/1073741824:.1f} GB")
print("DRY RUN - set APPLY=1 to actually remove" if not APPLY else "APPLIED")
