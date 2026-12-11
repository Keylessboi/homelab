#!/usr/bin/env python3
"""Status collector for the admin dashboard (homelab-dashboard-status, root oneshot, every 2 min).

Writes STATUS_OUT (json, atomically) with: gaming, maintenance, queues, checks, timers, issues_open.
Metadata only: zfs/zpool/systemctl/cscli output, stat() of a few files, non-recursive scandir of small
directories. It never walks the media or download trees. Every probe is isolated: a failure gives that
item ok=null / "unknown (probe failed)", never a crash. Paths come from the environment (set in dashboard.nix).
"""
import calendar
import json
import os
import re
import subprocess
import time

E = os.environ.get
OUT = E("STATUS_OUT", "/var/lib/homelab-dashboard-status/status.json")
ZFS = E("STATUS_ZFS", "zfs")
ZPOOL = E("STATUS_ZPOOL", "zpool")
SYSTEMCTL = E("STATUS_SYSTEMCTL", "systemctl")
CSCLI = E("STATUS_CSCLI", "")
OPENSSL = E("STATUS_OPENSSL", "openssl")
GAMING = E("STATUS_GAMING_MODE", "homelab-gaming-mode")
MAINT = E("STATUS_MAINT", "homelab-maintenance-window")
WINDOW = E("STATUS_WINDOW", "01:00-05:00")
CADDY_CERTS = E("STATUS_CADDY_CERTS", "/srv/apps/caddy/.local/share/caddy/certificates")
DUMPS = E("STATUS_DUMPS", "/tank/backups/postgres")
REPLICAS = E("STATUS_REPLICAS", "tank/replicas")
SNAP_POOL = E("STATUS_SNAP_POOL", "rpool")
VPN_UNIT = E("STATUS_VPN_UNIT", "airvpn-tunnel.service")
BOUNCER_UNIT = E("STATUS_BOUNCER_UNIT", "crowdsec-firewall-bouncer.service")
MIG_STATE = E("STATUS_MIG_STATE", "/var/lib/music-migration")
OPUS_STATE = E("STATUS_OPUS_STATE", "/var/lib/music-opus")
JOBS_DIR = E("STATUS_JOBS_DIR", "/etc/nixos/homelab/agent-jobs")
JOBS_STATE = E("STATUS_JOBS_STATE", "/var/lib/homelab-agent-jobs")
DECISIONS = E("STATUS_DECISIONS", "/var/lib/homelab-agent-decisions")
BEETS_INBOX = E("STATUS_BEETS_INBOX", "/tank/media/downloads/beets-inbox")
SCAN_FILE = E("STATUS_SCAN_FILE", "/var/lib/homelab-storage-scan/storage.json")
PATH_EXTRA = "/run/wrappers/bin:/run/current-system/sw/bin"
os.environ["PATH"] = os.environ.get("PATH", "") + ":" + PATH_EXTRA

NOW = time.time()
UNKNOWN = "unknown (probe failed)"


def run(cmd, timeout=15):
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    return r.returncode, r.stdout, r.stderr


def safe(fn, default=None):
    try:
        return fn()
    except Exception:
        return default


def unit(name):
    """(load_state, active_state, sub_state, active_enter_epoch|None)"""
    rc, out, _ = run([SYSTEMCTL, "show", name, "-p", "LoadState,ActiveState,SubState,ActiveEnterTimestampMonotonic,ActiveEnterTimestamp"])
    kv = dict(ln.split("=", 1) for ln in out.splitlines() if "=" in ln)
    return kv.get("LoadState", ""), kv.get("ActiveState", ""), kv.get("SubState", ""), kv.get("ActiveEnterTimestamp", "")


def hm(ts):
    return time.strftime("%H:%M", time.localtime(ts))


def ago(sec):
    sec = int(sec)
    if sec < 90:
        return "just now"
    if sec < 5400:
        return "%d min ago" % round(sec / 60)
    if sec < 172800:
        return "%d h ago" % round(sec / 3600)
    return "%d days ago" % round(sec / 86400)


# ------------------------------------------------------------------ gaming / maintenance
def gaming():
    try:
        rc, out, _ = run([GAMING, "status"], 10)
        d = json.loads(out)
        act = d.get("gaming_mode", d.get("active"))
        return {"active": bool(act) if act is not None else None, "since": d.get("gaming_mode_since")}
    except Exception:
        pass
    try:
        rc, out, _ = run(["podman", "ps", "--format", "{{.Names}}"], 10)
        return {"active": any(n.startswith("WolfSteam_") for n in out.split()), "since": None}
    except Exception:
        return {"active": None, "since": None}


def maintenance():
    inside = None
    try:
        rc, _, _ = run([MAINT, "--quiet"], 5)
        inside = rc == 0
    except Exception:
        pass
    return {"inside": inside, "window": WINDOW}


# ------------------------------------------------------------------ zfs helpers
def zfs_snap_times(args):
    rc, out, _ = run([ZFS, "list", "-H", "-p", "-t", "snapshot", "-o", "name,creation"] + args, 30)
    if rc != 0:
        raise RuntimeError("zfs")
    res = []
    for ln in out.splitlines():
        p = ln.split("\t")
        if len(p) == 2 and p[1].isdigit():
            res.append((p[0], int(p[1])))
    return res


def check(cid, label, fn):
    try:
        ok, detail, age = fn()
        return {"id": cid, "label": label, "ok": ok, "detail": detail, "age_s": age}
    except Exception:
        return {"id": cid, "label": label, "ok": None, "detail": UNKNOWN, "age_s": None}


def c_replicas():
    rc, out, _ = run([ZFS, "list", "-H", "-o", "name", "-r", "-t", "filesystem", REPLICAS], 20)
    if rc != 0:
        raise RuntimeError("zfs")
    newest = 0
    for ds in out.split():
        snaps = zfs_snap_times(["-d", "1", ds])
        if snaps:
            newest = max(newest, max(t for _, t in snaps))
    if not newest:
        return False, "No replica snapshots found", None
    age = int(NOW - newest)
    return age < 3 * 3600, "Newest copy %s" % ago(age), age


def c_dumps():
    newest, size = 0, 0
    with os.scandir(DUMPS) as it:
        for e in it:
            if e.is_file(follow_symlinks=False):
                st = e.stat(follow_symlinks=False)
                if st.st_mtime > newest:
                    newest, size = st.st_mtime, st.st_size
    if not newest:
        return False, "No database dumps found", None
    age = int(NOW - newest)
    ok = age < 26 * 3600 and size > 0
    return ok, ("Newest dump %s" % ago(age)) + ("" if size > 0 else " (empty)"), age


def c_snapshots():
    snaps = [t for n, t in zfs_snap_times(["-r", SNAP_POOL]) if "@autosnap_" in n]
    if not snaps:
        return False, "No automatic snapshots found", None
    age = int(NOW - max(snaps))
    return age < 2 * 3600, "Newest snapshot %s" % ago(age), age


def c_pools():
    rc, out, _ = run([ZPOOL, "list", "-H", "-o", "name,health"], 15)
    if rc != 0:
        raise RuntimeError("zpool")
    rows = [ln.split() for ln in out.splitlines() if ln.strip()]
    bad = [r[0] for r in rows if len(r) < 2 or r[1] != "ONLINE"]
    if bad:
        return False, "Not healthy: " + ", ".join(bad), None
    return True, "All %d pools online" % len(rows), None


def c_certs():
    paths = []
    for root, _dirs, files in os.walk(CADDY_CERTS):  # tiny tree on NVMe, a few dozen certs
        paths += [os.path.join(root, f) for f in files if f.endswith(".crt")]
    if not paths:
        return None, "No managed certificates found", None
    soonest = None
    for p in paths:
        try:
            rc, out, _ = run([OPENSSL, "x509", "-enddate", "-noout", "-in", p], 10)
            m = re.match(r"notAfter=(.*)", out.strip())
            if rc == 0 and m:
                t = calendar.timegm(time.strptime(re.sub(r"\s+", " ", m.group(1)).replace(" GMT", ""), "%b %d %H:%M:%S %Y"))
                soonest = t if soonest is None else min(soonest, t)
        except Exception:
            continue
    if soonest is None:
        raise RuntimeError("no parse")
    days = int((soonest - NOW) // 86400)
    return days > 14, "Earliest expiry in %d days" % days, None


def c_blocking():
    parts, ok = [], True
    n = None
    if CSCLI:
        rc, out, _ = run([CSCLI, "decisions", "list", "-o", "json"], 20)
        if rc == 0:
            data = json.loads(out) if out.strip() and out.strip() != "null" else []
            n = sum(len(a.get("decisions") or []) for a in data)
    bouncer = unit(BOUNCER_UNIT)[1] == "active"
    vpn = unit(VPN_UNIT)[1] == "active"
    if n is None:
        raise RuntimeError("cscli")
    ok = bouncer
    return ok, "%d addresses blocked · VPN %s%s" % (n, "up" if vpn else "down", "" if bouncer else " · blocker not running"), None


# ------------------------------------------------------------------ queues
def q(qid, label, state, detail, progress=None, count=None):
    return {"id": qid, "label": label, "state": state, "detail": detail, "progress": progress, "count": count}


def q_failed(qid, label):
    return q(qid, label, "idle", UNKNOWN)


def q_decisions():
    """Owner decisions registered with homelab-agent-decision (modules/base/agent-decisions.nix)."""
    out = []
    try:
        names = sorted(n for n in os.listdir(DECISIONS) if n.endswith(".json"))
    except OSError:
        return out
    for n in names[:10]:
        try:
            d = rj(os.path.join(DECISIONS, n))
            url, title = str(d.get("url", "")), str(d.get("title", ""))[:160]
            if not re.fullmatch(r"https://claude\.ai/[A-Za-z0-9/_.?=#-]+", url) or not title:
                continue
            item = q("decision-" + n[:-5][:80], title, "held", "Waiting for your decision · asked " + ago(NOW - int(d.get("asked", NOW))))
            item["url"] = url
            out.append(item)
        except Exception:
            continue
    return out


def rj(path):
    with open(path) as f:
        return json.load(f)


def q_migration():
    load, act, _sub, _ = unit("music-migration-transcode.service")
    rsync = None
    if load == "not-found":
        load2, act2, _, _ = unit("music-migration-rsync.service")
        if load2 == "not-found":
            return None
        load, act, rsync = load2, act2, True
    label = "Music library copy"
    done = None
    for m in ("copy-complete", "transcode-complete"):
        p = os.path.join(MIG_STATE, m)
        if os.path.exists(p):
            done = os.stat(p).st_mtime
    if done:
        return q("migration", label, "done", "Done at %s" % hm(done), 100, None)
    count = None
    detail = "Running" if act == "active" else "Not running"
    try:
        pr = rj(os.path.join(OPUS_STATE, "progress.json"))
        count = int(pr.get("seen", 0))
        if act == "active":
            detail = "%d files processed" % count
    except Exception:
        pass
    if act == "active":
        return q("migration", label, "running", detail, None, count)
    if act == "failed":
        return q("migration", label, "failed", "Stopped with an error")
    return q("migration", label, "waiting", detail, None, count)


def q_opus():
    load, act, _s, _ = unit("music-opus-convert.service")
    if load == "not-found":
        return None
    if act in ("active", "activating"):
        return q("opus", "Opus conversion", "running", "Converting now")
    if act == "failed":
        return q("opus", "Opus conversion", "failed", "Last run failed")
    detail = "Idle"
    try:
        pr = rj(os.path.join(OPUS_STATE, "progress.json"))
        if pr.get("failed"):
            detail = "Idle · %d failed last run" % pr["failed"]
    except Exception:
        pass
    return q("opus", "Opus conversion", "idle", detail)


def q_jobs():
    if not os.path.isdir(JOBS_STATE):
        return None
    pending = 0
    names = []
    try:
        with os.scandir(JOBS_DIR) as it:
            for e in it:
                if e.name.endswith(".md") and e.name != "README.md":
                    n = e.name[:-3]
                    if not (os.path.exists(os.path.join(JOBS_STATE, "done", n)) or os.path.exists(os.path.join(JOBS_STATE, "failed", n))):
                        names.append(n)
    except OSError:
        pass
    pending = len(names)
    failed = 0
    try:
        failed = len(os.listdir(os.path.join(JOBS_STATE, "failed")))
    except OSError:
        pass
    _l, act, _s, _ = unit("homelab-agent-jobs.service")
    running = 1 if act in ("active", "activating") else 0
    waiting = max(pending - running, 0)
    held_until = 0
    for n in names:
        try:
            held_until = max(held_until, int(open(os.path.join(JOBS_STATE, "next", n)).read().strip() or 0))
        except Exception:
            pass
    if running:
        return q("jobs", "Agent jobs", "running", "1 running · %d waiting" % waiting, None, pending)
    if pending and held_until > NOW:
        return q("jobs", "Agent jobs", "held", "%d waiting · retry at %s" % (pending, hm(held_until)), None, pending)
    if pending:
        return q("jobs", "Agent jobs", "waiting", "%d waiting" % pending, None, pending)
    return q("jobs", "Agent jobs", "idle", "Empty" + (" · %d failed earlier" % failed if failed else ""), None, 0)


def q_downloads():
    load, act, _s, _ = unit("qbittorrent.service")
    if load == "not-found":
        return None
    # The WebUI needs authentication, so only the unit state is reported (no secrets handled here).
    if act == "active":
        return q("downloads", "Downloads", "running", "Client running")
    return q("downloads", "Downloads", "failed" if act == "failed" else "idle", "Client not running")


def q_inbox():
    if not os.path.isdir(BEETS_INBOX):
        return None
    with os.scandir(BEETS_INBOX) as it:
        n = sum(1 for _ in it)
    load, act, _s, _ = unit("beets-import.service")
    if act in ("active", "activating"):
        return q("inbox", "Music import inbox", "running", "Importing · %d items" % n, None, n)
    if n == 0:
        return q("inbox", "Music import inbox", "idle", "Empty", None, 0)
    return q("inbox", "Music import inbox", "waiting", "%d items waiting" % n, None, n)


def q_scan():
    load, act, _s, _ = unit("homelab-storage-scan.service")
    if load == "not-found":
        return None
    if act in ("active", "activating"):
        return q("scan", "Storage scan", "running", "Scanning now")
    if act == "failed":
        return q("scan", "Storage scan", "failed", "Last scan failed")
    try:
        mt = os.stat(SCAN_FILE).st_mtime
        return q("scan", "Storage scan", "done", "Last run %s" % ago(NOW - mt))
    except OSError:
        return q("scan", "Storage scan", "idle", "Not run yet")


def q_scrub():
    rc, out, _ = run([ZPOOL, "status"], 20)
    if rc != 0:
        raise RuntimeError("zpool")
    pool = None
    last = None
    for ln in out.splitlines():
        s = ln.strip()
        if s.startswith("pool:"):
            pool = s.split(":", 1)[1].strip()
        if s.startswith("scan:") and "scrub in progress" in s:
            # next lines carry "xx% done"; collect them below
            idx = out.index(ln)
            block = out[idx: idx + 600]
            m = re.search(r"([\d.]+)% done", block)
            pct = float(m.group(1)) if m else None
            eta = re.search(r"(?:(\d+) days )?(\d+):(\d+):(\d+) to go", block)
            det = "%s%% · " % int(pct) if pct is not None else "Running"
            if eta:
                h = int(eta.group(1) or 0) * 24 + int(eta.group(2))
                det += "about %d h left" % max(h, 1) if h else "under 1 h left"
            return q("scrub", "Pool scrub", "running", det.rstrip(" ·"), pct, None)
        m = re.search(r"scrub repaired .* with (\d+) errors on (.+)$", s)
        if m:
            try:
                t = time.mktime(time.strptime(re.sub(r"\s+", " ", m.group(2)), "%a %b %d %H:%M:%S %Y"))
            except Exception:
                t = None
            if t and (last is None or t > last[0]):
                last = (t, int(m.group(1)))
    if last:
        errs = last[1]
        return q("scrub", "Pool scrub", "failed" if errs else "done",
                 "Last scrub %s%s" % (time.strftime("%d %b", time.localtime(last[0])), " · %d errors" % errs if errs else ""))
    return q("scrub", "Pool scrub", "idle", "No scrub yet")


# ------------------------------------------------------------------ timers
TIMERS = [  # (regex, label, weight)
    (r"^sanoid\.timer$", "Snapshots", "light"),
    (r"^syncoid-.*apps", "Replicate app data", "light"),
    (r"^syncoid-.*postgres", "Replicate databases", "light"),
    (r"^syncoid-", "Replication", "light"),
    (r"^postgresqlBackup-", "Database dump", "moderate"),
    (r"^music-opus-convert\.timer$", "Opus conversion", "light"),
    (r"^beets-import\.timer$", "Music import", "light"),
    (r"^seed-reaper\.timer$", "Torrent cleanup", "light"),
    (r"^soulseek-cleanup\.timer$", "Soulseek cleanup", "light"),
    (r"^homelab-smoke-scheduled\.timer$", "Health check", "light"),
    (r"^homelab-storage-scan\.timer$", "Storage scan", "moderate"),
    (r"^zfs-scrub\.timer$", "Pool scrub", "heavy"),
    (r"^zpool-scrub", "Pool scrub", "heavy"),
    (r"^homelab-updates\.timer$", "Nightly updates", "moderate"),
    (r"^homelab-agent-jobs\.timer$", "Agent jobs", "light"),
]


def timers():
    rc, out, _ = run([SYSTEMCTL, "list-timers", "--all", "--output=json"], 15)
    if rc != 0:
        raise RuntimeError("systemctl")
    rows = json.loads(out)
    res = []
    for r in rows:
        u = r.get("unit", "")
        for rx, label, w in TIMERS:
            if re.search(rx, u):
                n = r.get("next") or 0
                la = r.get("last") or 0
                name = label
                if u.startswith("postgresqlBackup-"):
                    name = "Database dump (%s)" % u[len("postgresqlBackup-"):-len(".timer")]
                res.append({"unit": u, "label": name, "next": int(n / 1e6) if n else None,
                            "last": int(la / 1e6) if la else None, "weight": w})
                break
    res.sort(key=lambda t: (t["next"] is None, t["next"] or 0))
    return res[:10]


def main():
    checks = [
        check("replicas", "Backup copies", c_replicas),
        check("dumps", "Database dumps", c_dumps),
        check("snapshots", "Snapshots", c_snapshots),
        check("pools", "Disk pools", c_pools),
        check("certs", "Certificates", c_certs),
        check("blocking", "Intrusion blocking", c_blocking),
    ]
    queues = safe(q_decisions, []) or []
    for fn, qid, label in ((q_migration, "migration", "Music library copy"), (q_opus, "opus", "Opus conversion"),
                           (q_jobs, "jobs", "Agent jobs"), (q_downloads, "downloads", "Downloads"),
                           (q_inbox, "inbox", "Music import inbox"), (q_scan, "scan", "Storage scan"),
                           (q_scrub, "scrub", "Pool scrub")):
        try:
            item = fn()
        except Exception:
            item = q_failed(qid, label)
        if item:
            queues.append(item)
    data = {
        "generated": int(NOW),
        "gaming": safe(gaming, {"active": None, "since": None}),
        "maintenance": safe(maintenance, {"inside": None, "window": WINDOW}),
        "queues": queues,
        "checks": checks,
        "timers": safe(timers, []),
        "issues_open": None,  # filled by the dashboard backend from the complaints file
    }
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    tmp = OUT + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f, separators=(",", ":"))
    os.chmod(tmp, 0o644)
    os.replace(tmp, OUT)


if __name__ == "__main__":
    main()
