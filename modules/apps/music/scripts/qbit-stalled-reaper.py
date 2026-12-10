#!/usr/bin/env python3
"""Pause downloads that have stalled long enough to be holding a queue slot.

The queue in apps/downloads/qbittorrent.yaml is deliberate - 2,199 torrents
were consuming the NAS pool's entire IOPS budget. What was not anticipated
is that qBittorrent counts a STALLED download as an active one, so three
seedless torrents were enough to consume all three download slots and
freeze the download queue for three weeks.

A torrent observed stalled for STALL_HOURS continuously is paused. A paused
torrent does not count against the queue, so the next queued torrent is
promoted and downloads resume.
"""
import http.cookiejar, json, os, sys, time, urllib.error, urllib.parse, urllib.request

CATEGORIES = {c.strip() for c in os.environ.get("QBIT_CATEGORIES", "music").split(",") if c.strip()}

URL = os.environ["QBIT_URL"].rstrip("/")
STALL_HOURS = float(os.environ.get("STALL_HOURS", "24"))
STALLED_STATES = {s.strip() for s in
                  os.environ.get("STALLED_STATES", "stalledDL").split(",")
                  if s.strip()}
PROTECTED = [d.strip().lower() for d in
             os.environ.get("PROTECTED_TRACKERS",
                            "").split(",")
             if d.strip()]
# APPLY=0 reports the plan and writes nothing.
APPLY = os.environ.get("APPLY", "1") == "1"

# The stall clock lives in qBittorrent as a tag, because qBittorrent exposes
# no "time spent stalled" field and a Job has no persistent disk to keep one
# in. A tag written by the previous run is the entire state machine.
SINCE = "stalled-since="
PAUSED = "stalled-paused="

jar = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))

def call(path, data=None, timeout=120):
    body = urllib.parse.urlencode(data).encode() if data else None
    with op.open(URL + path, body, timeout=timeout) as r:
        return r.read().decode()

# qBittorrent 5.2 answers a good login with an empty body (5.1 said
# "Ok.") and a bad one with HTTP 401, which raises. Only 5.1's explicit
# "Fails." is left to catch here.
if "Fails" in call("/api/v2/auth/login",
                    {"username": os.environ["QBIT_USER"],
                     "password": os.environ["QBIT_PASS"]}):
    sys.exit("qbittorrent login failed")

def stop_torrents(hashes):
    """Pause these torrents. qBittorrent 5.0 renamed /torrents/pause to
    /torrents/stop; this box runs v5.1.2, so prefer the new name and fall
    back for an older server."""
    try:
        call("/api/v2/torrents/stop", {"hashes": "|".join(hashes)})
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise
        call("/api/v2/torrents/pause", {"hashes": "|".join(hashes)})

def protected_tracker(t):
    """Same rule as qbit-protected-forcestart-cronjob.yaml.

    The info payload's tracker field is the CURRENTLY-WORKING tracker, which
    is blank for a stalled torrent - exactly the ones that matter here - so
    the per-torrent tracker list has to be consulted. An unreachable tracker
    list means "do not know", and unknown is treated as protected: the cost
    of pausing a public torrent is a lost stall, the cost of the reverse is
    a private-tracker account.
    """
    tr = (t.get("tracker") or "").lower()
    if tr:
        return any(d in tr for d in PROTECTED)
    try:
        raw = call("/api/v2/torrents/trackers?hash=" + t["hash"], timeout=60).lower()
    except Exception as e:
        print("  HOLD-SAFE (tracker list unavailable: %s) %s" % (e, t["name"][:40]))
        return True
    return any(d in raw for d in PROTECTED)

torrents = json.loads(call("/api/v2/torrents/info"))
# Only the music categories: other categories (games from homelab-game-install, ...) are not ours to touch.
torrents = [t for t in torrents if t.get("category") in CATEGORIES]
now = int(time.time())
grace = STALL_HOURS * 3600
print("%d torrents total | stalled_states=%s | grace=%gh | apply=%s"
      % (len(torrents), sorted(STALLED_STATES), STALL_HOURS, APPLY))

tag_new, tag_untag, to_pause, held = {}, {}, [], 0
for t in torrents:
    tags = [x for x in (t.get("tags") or "").split(",") if x]
    since = [x for x in tags if x.startswith(SINCE)]
    paused = [x for x in tags if x.startswith(PAUSED)]
    state = t.get("state")

    if state in STALLED_STATES:
        if protected_tracker(t):
            held += 1
            continue
        if not since:
            tag_new.setdefault(SINCE + str(now), []).append(t)
            continue
        try:
            started = int(since[0][len(SINCE):])
        except ValueError:
            started = None
        if started is None or now - started >= grace:
            to_pause.append((t, since[0]))
        # A duplicate clock would keep a torrent paused forever, so clear
        # any beyond the first.
        for extra in since[1:]:
            tag_untag.setdefault(extra, []).append(t)
    elif state not in ("pausedDL", "pausedUP", "stoppedDL", "stoppedUP"):
        # Not stalled and not paused: it recovered, so the clock restarts.
        # stalled-paused is cleared too, or a torrent that later downloads
        # fine would keep a tag claiming it was retired.
        for tag in since + paused:
            tag_untag.setdefault(tag, []).append(t)

n_new = sum(len(v) for v in tag_new.values())
n_clear = sum(len(v) for v in tag_untag.values())
print("  stalled now:  %d" % (held + n_new + len(to_pause)))
print("  protected:    %d" % held)
print("  start clock:  %d" % n_new)
print("  due to pause: %d" % len(to_pause))
print("  clear clock:  %d" % n_clear)

if not APPLY:
    for t, tag in to_pause:
        print("  WOULD PAUSE (%s) %s" % (tag, t["name"][:70]))
    for tag, ts in tag_new.items():
        print("  WOULD TAG %s on %d torrent(s)" % (tag, len(ts)))
    print("APPLY=0 - nothing written")
    sys.exit(0)

def batch_tag(path, tag, items):
    for i in range(0, len(items), 100):
        chunk = items[i:i + 100]
        call(path, {"hashes": "|".join(x["hash"] for x in chunk), "tags": tag})

for tag, ts in tag_new.items():
    batch_tag("/api/v2/torrents/addTags", tag, ts)
for tag, ts in tag_untag.items():
    batch_tag("/api/v2/torrents/removeTags", tag, ts)

stop_torrents([t["hash"] for t, _ in to_pause])

# The clock is spent. Leaving the since tag on a paused torrent would pause
# it again the instant anyone resumed it, with no grace period at all.
for t, tag in to_pause:
    call("/api/v2/torrents/removeTags", {"hashes": t["hash"], "tags": tag})
    call("/api/v2/torrents/addTags", {"hashes": t["hash"], "tags": PAUSED + str(now)})
    print("  PAUSED %s" % t["name"][:70])

print("paused %d stalled download(s); started %d clock(s); cleared %d"
      % (len(to_pause), n_new, n_clear))
