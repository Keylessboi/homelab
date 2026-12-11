#!/usr/bin/env python3
"""homelab dashboard backend: stdlib only, computes on request, no background work.

Config comes from the environment (set by modules/apps/dashboard.nix):
DASH_PORT, DASH_HOST, DASH_ADMIN_GROUP, DASH_APPS (json list), DASH_MOUNTS (json list),
DASH_HTML, DASH_STATE, DASH_ZPOOL, DASH_SYSTEMCTL.
"""
import fcntl
import json
import os
import re
import secrets
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:                                    # shared with homelab-leakwatch (PYTHONPATH from dashboard.nix)
    import ghpost
    from redact import redact
except ImportError:
    ghpost = None

PORT = int(os.environ.get("DASH_PORT", "8097"))
HOST = os.environ.get("DASH_HOST", "dash.invalid")
ADMIN_GROUP = os.environ.get("DASH_ADMIN_GROUP", "authentik Admins")
APPS = json.loads(os.environ.get("DASH_APPS", '["other"]'))
MOUNTS = json.loads(os.environ.get("DASH_MOUNTS", '["/"]'))
HTML_PATH = os.environ.get("DASH_HTML", "index.html")
STATE = os.environ.get("DASH_STATE", "/var/lib/homelab-dashboard")
TRIALS_DIR = os.environ.get("DASH_TRIALS", "/var/lib/homelab-dashboard-trials")
TRIALS_HTML = os.environ.get("DASH_TRIALS_HTML", "trials.html")
ZFS = os.environ.get("DASH_ZFS", "zfs")
SCAN_FILE = os.environ.get("DASH_SCAN", "/var/lib/homelab-storage-scan/storage.json")
ZPOOL = os.environ.get("DASH_ZPOOL", "zpool")
SYSTEMCTL = os.environ.get("DASH_SYSTEMCTL", "systemctl")
WOLF_PIN = os.environ.get("DASH_WOLF_PIN", "/run/wolf-pin/latest.json")
PIN_MAX_AGE = 300
PIN_RE = re.compile(r"^http://[0-9.]+:47989/pin/#[0-9A-F]+$")
PIN_WAIT = ("<!doctype html><meta charset=utf-8><meta http-equiv=refresh content=3>"
            "<title>Pair Moonlight</title><body style='font:18px sans-serif;max-width:32em;margin:3em auto;padding:0 1em'>"
            "<p>Start pairing in Moonlight first (add host 192.168.1.67), then reload this page.</p>"
            "<p style='color:#777'>Checking again every 3 seconds.</p>")
COMPLAINTS = os.path.join(STATE, "complaints.jsonl")
STATUS_FILE = os.environ.get("DASH_STATUS", "/var/lib/homelab-dashboard-status/status.json")
LEAK_STATE = os.environ.get("DASH_LEAK_STATE", "/var/lib/homelab-leakwatch")
LEAK_DECISIONS = os.path.join(STATE, "leak-decisions.jsonl")
LEAK_TOKEN = os.path.join(os.environ.get("CREDENTIALS_DIRECTORY", "/nonexistent"), "upstream-token")
DRAFT_ID = re.compile(r"^\d{8}-\d{6}-[A-Za-z0-9]{1,24}$")
CGROOT = "/sys/fs/cgroup"

CACHE_TTL = 3.0
STALE = 60.0            # previous sample older than this: take a fresh short delta
MAX_BODY = 8192
MAX_TEXT = 2000
MAX_FILE = 5 * 1024 * 1024
RATE_N, RATE_WINDOW = 10, 3600
SEVERITIES = ("annoying", "broken", "urgent")

lock = threading.Lock()
cache = {"t": 0.0, "data": None}
prev = {"t": 0.0, "cpu": None, "cg": None}
slow = {}               # name -> (t, value) for zpool/failed units


def rd(path, default=None):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return default


def read_cpu():
    line = (rd("/proc/stat", "cpu 0 0 0 0") or "").splitlines()[0].split()[1:]
    v = [int(x) for x in line]
    return sum(v[:8]), v[3] + (v[4] if len(v) > 4 else 0)   # total, idle+iowait


def cg_usage(path):
    for ln in (rd(path + "/cpu.stat", "") or "").splitlines():
        if ln.startswith("usage_usec"):
            return int(ln.split()[1])
    return None


ctr_names = {}          # container id -> name (learned from conmon command lines)


def learn_names():
    """podman-<name>.service holds conmon, whose argv has `-c <id> ... -n <name>`."""
    base = os.path.join(CGROOT, "system.slice")
    try:
        units = [u for u in os.listdir(base) if u.startswith("podman-") and u.endswith(".service")]
    except OSError:
        return
    for u in units:
        for pid in (rd(os.path.join(base, u, "cgroup.procs"), "") or "").split():
            args = (rd("/proc/%s/cmdline" % pid, "") or "").split("\0")
            if "conmon" in args[0] and "-c" in args and "-n" in args:
                try:
                    ctr_names[args[args.index("-c") + 1]] = args[args.index("-n") + 1]
                except IndexError:
                    pass


def cg_entries():
    """List (key, kind, name, path) for service and container cgroups."""
    out, unknown = [], False
    for sl in ("system.slice", "machine.slice", "user.slice"):
        base = os.path.join(CGROOT, sl)
        try:
            names = os.listdir(base)
        except OSError:
            continue
        if sl == "user.slice":
            out.append((sl, "service", "user sessions", base))
            continue
        for n in names:
            p = os.path.join(base, n)
            if n.startswith("libpod-") and n.endswith(".scope"):
                cid = n[7:-6]
                if cid not in ctr_names:
                    unknown = True
                out.append((n, "container", cid, p))
            elif n.startswith("podman-") and n.endswith(".service"):
                continue    # conmon only; the container itself is the libpod scope
            elif n.endswith(".service"):
                out.append((n, "service", n[:-8], p))
    if unknown:
        learn_names()
    return [(k, kind, ctr_names.get(nm, nm[:12]) if kind == "container" else nm, p)
            for k, kind, nm, p in out]


dev_info = {}           # "maj:min" -> (name, class) for whole disks, None for others


def dev_class(mm):
    if mm not in dev_info:
        info = None
        try:
            real = os.path.realpath("/sys/dev/block/" + mm)
            nm = os.path.basename(real)
            if os.path.isdir(real + "/queue") and re.match(r"(sd[a-z]+|nvme\d+n\d+|vd[a-z]+)$", nm):
                rot = (rd(real + "/queue/rotational", "0") or "0").strip() == "1"
                info = (nm, "hdd" if rot else "nvme" if nm.startswith("nvme") else "ssd")
        except OSError:
            pass
        dev_info[mm] = info
    return dev_info[mm]


def cg_io(path):
    """Sum io.stat over whole disks: [rbytes, wbytes, rios, wios] and bytes per device class."""
    tot, cls = [0, 0, 0, 0], {}
    for ln in (rd(path + "/io.stat", "") or "").splitlines():
        p = ln.split()
        di = dev_class(p[0]) if p else None
        if not di:
            continue
        kv = dict(x.split("=") for x in p[1:] if "=" in x)
        v = [int(kv.get(k, 0)) for k in ("rbytes", "wbytes", "rios", "wios")]
        for i in range(4):
            tot[i] += v[i]
        cls[di[1]] = cls.get(di[1], 0) + v[0] + v[1]
    return tot, cls


def disk_stats():
    """Per whole disk counters from /proc/diskstats: name -> (class, rsect, wsect, rios, wios, io_ms)."""
    out = {}
    for ln in (rd("/proc/diskstats", "") or "").splitlines():
        p = ln.split()
        if len(p) < 14:
            continue
        di = dev_class("%s:%s" % (p[0], p[1]))
        if di:
            out[di[0]] = (di[1], int(p[5]), int(p[9]), int(p[3]), int(p[7]), int(p[12]))
    return out


def sample():
    cg = {}
    for key, kind, name, p in cg_entries():
        u = cg_usage(p)
        if u is not None:
            cg[key] = (u, kind, name, p, cg_io(p))
    return time.time(), read_cpu(), cg, disk_stats()


def cached_slow(key, ttl, fn):
    now = time.time()
    t, v = slow.get(key, (0, None))
    if now - t > ttl:
        try:
            v = fn()
        except Exception:
            v = None
        slow[key] = (now, v)
    return v


def read_status():
    """Output of homelab-dashboard-status (root collector, every 2 min); None if missing or invalid."""
    try:
        with open(STATUS_FILE) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else None
    except (OSError, ValueError):
        return None


def zpools():
    r = subprocess.run([ZPOOL, "list", "-H", "-o", "name,health,size,alloc,cap"],
                       capture_output=True, text=True, timeout=5)
    if r.returncode != 0:
        return None
    return [dict(zip(("name", "health", "size", "alloc", "cap"), ln.split("\t")))
            for ln in r.stdout.splitlines() if ln]


def failed_units():
    r = subprocess.run([SYSTEMCTL, "--failed", "--output=json", "--no-pager"],
                       capture_output=True, text=True, timeout=5)
    if r.returncode != 0:
        return None
    return [u.get("unit") for u in json.loads(r.stdout or "[]")]


STORAGE_TTL = 600
MIXED = {"tank/apps": "tank/apps (mixed)", "tank/media": "media (mixed)",
         "tank/migration-staging": "migration staging"}


def app_for(ds):
    """Map a dataset to a display name; None means not shown in the app ranking."""
    p = ds.split("/")
    if p[0] == "oldtank":
        return None
    if ds.startswith("tank/replicas"):
        return "backups (replicas)"
    if ds == "tank/backups":
        return "backups (dumps)"
    if ds in MIXED:
        return MIXED[ds]
    if ds == "rpool/postgres":
        return "postgres (immich, vaultwarden, authentik)"
    if ds.startswith("rpool/apps/"):
        return p[2]
    if ds == "rpool/scratch":
        return "scratch"
    if p[0] == "rpool" and len(p) == 2 and p[1] in ("nix", "var", "root", "home"):
        return "system"
    return ds


def storage():
    r = subprocess.run([ZFS, "list", "-Hp", "-t", "filesystem", "-o",
                        "name,used,logicalused,usedbysnapshots,compressratio"],
                       capture_output=True, text=True, timeout=20)
    if r.returncode != 0:
        return None
    rows = []
    for ln in r.stdout.splitlines():
        f = ln.split("\t")
        if len(f) == 5:
            rows.append((f[0], int(f[1]), int(f[2]), int(f[3]), f[4]))
    names = [x[0] for x in rows]
    pools, apps, old = [], {}, None
    for n, used, lused, snaps, ratio in rows:
        if "/" not in n:
            if n == "oldtank":
                old = {"name": "old pool (migration)", "used": used, "logical": lused, "snaps": snaps}
            else:
                pools.append({"name": n, "used": used, "logical": lused, "ratio": ratio})
            continue
        if n.startswith("oldtank/") or any(o.startswith(n + "/") for o in names):
            continue            # containers and old pool children: counted via their leaves
        a = app_for(n)
        if a:
            d = apps.setdefault(a, {"name": a, "used": 0, "logical": 0, "snaps": 0, "datasets": []})
            d["used"] += used
            d["logical"] += lused
            d["snaps"] += snaps
            d["datasets"].append(n)
    scan = None
    try:
        with open(SCAN_FILE) as f:
            scan = json.load(f).get("datasets", {})
    except (OSError, ValueError):
        pass
    for d in apps.values():
        for ds in d["datasets"]:
            if scan and ds in scan:
                d["folders"] = scan[ds]["folders"][:25]
                d["scanned"] = scan[ds]["scanned"]
    ranked = sorted(apps.values(), key=lambda x: -x["used"])
    return {"pools": pools, "apps": ranked, "old": old}


def unit_info(name):
    r = subprocess.run([SYSTEMCTL, "show", name, "--no-pager", "-p",
                        "ActiveState,SubState,Result,ActiveEnterTimestamp,ExecMainExitTimestamp"],
                       capture_output=True, text=True, timeout=5)
    if r.returncode != 0:
        return None
    d = dict(ln.split("=", 1) for ln in r.stdout.splitlines() if "=" in ln)
    return {"state": d.get("ActiveState"), "sub": d.get("SubState"), "result": d.get("Result"),
            "since": d.get("ActiveEnterTimestamp") or None,
            "last_exit": d.get("ExecMainExitTimestamp") or None}


def gitops():
    d = unit_info("homelab-gitops.service")
    if d is not None:
        c = (rd("/var/lib/homelab-gitops/deployed", "") or "").strip()
        d["deployed"] = c[:12] if re.fullmatch(r"[0-9a-f]{7,64}", c) else None
    return d


def meminfo():
    m = {}
    for ln in (rd("/proc/meminfo", "") or "").splitlines():
        k, _, v = ln.partition(":")
        m[k] = int(v.split()[0]) * 1024
    return m


def arc():
    d = {}
    for ln in (rd("/proc/spl/kstat/zfs/arcstats", "") or "").splitlines()[2:]:
        p = ln.split()
        if len(p) == 3 and p[0] in ("size", "c_max"):
            d[p[0]] = int(p[2])
    return {"size": d.get("size"), "max": d.get("c_max")} if d else None


def temps():
    out = []
    base = "/sys/class/hwmon"
    try:
        dirs = sorted(os.listdir(base))
    except OSError:
        return out
    for d in dirs:
        p = os.path.join(base, d)
        name = (rd(p + "/name", d) or d).strip()
        for f in sorted(os.listdir(p)):
            if re.fullmatch(r"temp\d+_input", f):
                v = rd(os.path.join(p, f))
                if v and v.strip().lstrip("-").isdigit():
                    lab = (rd(os.path.join(p, f.replace("_input", "_label")), "") or "").strip()
                    out.append({"chip": name, "label": lab or f[:-6], "c": int(v) / 1000.0})
    return out


def disks():
    out, seen = [], set()
    for m in MOUNTS:
        try:
            s = os.statvfs(m)
            dev = os.stat(m).st_dev
        except OSError:
            continue
        if (dev, s.f_blocks) in seen or not s.f_blocks:
            continue
        seen.add((dev, s.f_blocks))
        tot = s.f_blocks * s.f_frsize
        free = s.f_bavail * s.f_frsize
        out.append({"mount": m, "total": tot, "used": tot - free})
    return out


def compute():
    t1, cpu1, cg1, ds1 = sample()
    if prev["cpu"] is None or t1 - prev["t"] > STALE:
        time.sleep(0.4)
        p_t, p_cpu, p_cg, p_ds = t1, cpu1, cg1, ds1
        t1, cpu1, cg1, ds1 = sample()
    else:
        p_t, p_cpu, p_cg, p_ds = prev["t"], prev["cpu"], prev["cg"], prev["ds"]
    prev.update(t=t1, cpu=cpu1, cg=cg1, ds=ds1)
    dt = max(t1 - p_t, 0.001)
    dtot = cpu1[0] - p_cpu[0]
    cpu_pct = 100.0 * (1 - (cpu1[1] - p_cpu[1]) / dtot) if dtot > 0 else 0.0
    ncpu = os.cpu_count() or 1
    procs = []
    for key, (u, kind, name, path, (io, iocls)) in cg1.items():
        pc = p_cg.get(key)
        pio = pc[4][0] if pc else io
        pct = 100.0 * max(u - pc[0], 0) / 1e6 / dt if pc else 0.0   # percent of one core
        mem = rd(path + "/memory.current")
        procs.append({"name": name, "kind": kind, "cpu": round(pct, 1),
                      "mem": int(mem) if mem and mem.strip().isdigit() else 0,
                      "rbps": max(io[0] - pio[0], 0) / dt, "wbps": max(io[1] - pio[1], 0) / dt,
                      "iops": (max(io[2] - pio[2], 0) + max(io[3] - pio[3], 0)) / dt,
                      "dev": max(iocls, key=iocls.get) if iocls else None})
    top_cpu = sorted(procs, key=lambda x: -x["cpu"])[:10]
    top_mem = sorted(procs, key=lambda x: -x["mem"])[:10]
    top_io = sorted(procs, key=lambda x: -(x["rbps"] + x["wbps"]))[:10]
    top_io = [dict(x, rbps=int(x["rbps"]), wbps=int(x["wbps"]), iops=round(x["iops"], 1))
              for x in top_io if x["rbps"] + x["wbps"] > 0]
    disk_io = []
    for nm, v in ds1.items():
        pv = p_ds.get(nm, v)
        disk_io.append({"name": nm, "class": v[0], "rbps": int((v[1] - pv[1]) * 512 / dt),
                        "wbps": int((v[2] - pv[2]) * 512 / dt), "iops": round((v[3] - pv[3] + v[4] - pv[4]) / dt, 1),
                        "util": round(min(100.0, (v[5] - pv[5]) / (dt * 10)), 1)})
    mi = meminfo()
    total = mi.get("MemTotal", 0)
    avail = mi.get("MemAvailable", 0)
    la = (rd("/proc/loadavg", "0 0 0") or "0 0 0").split()[:3]
    up = float((rd("/proc/uptime", "0") or "0").split()[0])
    fu = cached_slow("failed", 30, failed_units)
    return {
        "time": int(time.time()), "ncpu": ncpu,
        "cpu": round(cpu_pct, 1), "load": [float(x) for x in la], "uptime": int(up),
        "mem": {"total": total, "used": total - avail, "arc": arc(),
                "swap_total": mi.get("SwapTotal", 0),
                "swap_used": mi.get("SwapTotal", 0) - mi.get("SwapFree", 0)},
        "temps": temps(), "disks": disks(),
        "pools": cached_slow("zpool", 30, zpools),
        "failed": fu,
        "storage": cached_slow("storage", STORAGE_TTL, storage),
        "claude": cached_slow("claude", 30, lambda: unit_info("claude-remote-control.service")),
        "gitops": cached_slow("gitops", 30, gitops),
        "top_cpu": top_cpu, "top_mem": top_mem, "top_io": top_io, "disk_io": sorted(disk_io, key=lambda x: x["name"]),
        "apps": APPS, "host": HOST,
    }


def snapshot():
    with lock:
        if cache["data"] is None or time.time() - cache["t"] > CACHE_TTL:
            cache["data"] = compute()
            cache["t"] = time.time()
        return cache["data"]


# ---------------------------------------------------------------- complaints
def load_complaints():
    items, order = {}, []
    try:
        f = open(COMPLAINTS)
    except OSError:
        return []
    with f:
        for ln in f:
            try:
                r = json.loads(ln)
            except ValueError:
                continue
            if not isinstance(r, dict) or "id" not in r:
                continue
            if r.get("event") == "note":
                c = items.get(r["id"])
                if c:
                    c.setdefault("notes", []).append({"ts": r.get("ts"), "text": r.get("note", "")})
            elif r.get("event") == "update":
                c = items.get(r["id"])
                if c:
                    c["status"] = r.get("status", c["status"])
                    c["note"] = r.get("note", "")
                    c["resolved_at"] = r.get("ts")
            elif r["id"] not in items:
                items[r["id"]] = r
                order.append(r["id"])
    return [items[i] for i in reversed(order)]


def add_complaint(user, app, sev, text):
    os.makedirs(STATE, exist_ok=True)
    fd = os.open(COMPLAINTS, os.O_RDWR | os.O_APPEND | os.O_CREAT, 0o640)
    with os.fdopen(fd, "r+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        if os.fstat(f.fileno()).st_size > MAX_FILE:
            return None, "complaint log is full"
        cutoff = time.time() - RATE_WINDOW
        n = 0
        for c in load_complaints():
            if c.get("submitter") == user and c.get("epoch", 0) > cutoff:
                n += 1
        if n >= RATE_N:
            return None, "rate limit: %d complaints per hour" % RATE_N
        rec = {"id": time.strftime("%Y%m%d-%H%M%S") + "-" + secrets.token_hex(2),
               "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "epoch": int(time.time()),
               "submitter": user, "app": app, "severity": sev, "text": text, "status": "open"}
        f.write(json.dumps(rec, separators=(",", ":")) + "\n")
        f.flush()
        return rec, None


# ---------------------------------------------------------------- upstream drafts (docs/leakwatch.md)
def jsonl(path):
    out = []
    for ln in (rd(path, "") or "").splitlines():
        try:
            out.append(json.loads(ln))
        except ValueError:
            pass
    return out


def token_configured():
    return bool((rd(LEAK_TOKEN, "") or "").strip())


def leaks():
    """Pending drafts (exactly what would be posted), recently posted reports and the units currently flagged."""
    if ghpost is None:
        return {"error": "leakwatch library missing", "drafts": [], "posted": [], "flags": []}
    decided = {r.get("id"): r for r in jsonl(LEAK_DECISIONS)}
    auto = {r.get("id"): r for r in jsonl(os.path.join(LEAK_STATE, "posted.jsonl"))}
    drafts, posted = [], []
    d = os.path.join(LEAK_STATE, "drafts")
    for n in sorted(os.listdir(d), reverse=True)[:60] if os.path.isdir(d) else []:
        try:
            dr = json.loads(rd(os.path.join(d, n), "{}"))
            did = dr["id"]
            path, _, title, body = ghpost.payload(dr)
        except (ValueError, KeyError):
            continue
        done = decided.get(did) or auto.get(did)
        if done:
            if done.get("action") == "post" or done.get("auto"):
                posted.append({"id": did, "unit": dr["unit"], "repo": dr["repo"], "kind": dr["kind"], "title": title,
                               "url": done.get("url"), "ts": done.get("ts"), "auto": bool(done.get("auto"))})
            continue
        base = "https://github.com/" + dr["repo"]
        drafts.append({"id": did, "unit": dr["unit"], "ts": dr["ts"], "kind": dr["kind"], "repo": dr["repo"],
                       "issue_number": dr.get("issue_number"), "title": title, "body": body,
                       "redactions": dr.get("redactions", []), "verdict": dr.get("verdict"), "confidence": dr.get("confidence"),
                       "version": dr.get("version"), "evidence": dr.get("evidence", {}),
                       "target_url": base + ("/issues/%d" % dr["issue_number"] if dr["kind"] == "comment" else "/issues/new")})
    flags = []
    for u, f in (json.loads(rd(os.path.join(LEAK_STATE, "flags.json"), "{}") or "{}")).items():
        flags.append({"unit": u, "kind": f.get("kind"), "first": f.get("first"), "evidence": f.get("evidence", {}),
                      "diagnosis": f.get("diagnosis")})
    return {"drafts": drafts, "posted": posted[:20], "flags": flags, "token_configured": token_configured()}


def leak_decide(user, did, action):
    """Post or discard one draft. Returns (http code, body)."""
    if ghpost is None or not DRAFT_ID.match(did or ""):
        return 400, {"error": "bad request"}
    try:
        dr = json.loads(rd(os.path.join(LEAK_STATE, "drafts", did + ".json"), ""))
    except ValueError:
        return 404, {"error": "no such draft"}
    os.makedirs(STATE, exist_ok=True)
    fd = os.open(LEAK_DECISIONS, os.O_RDWR | os.O_APPEND | os.O_CREAT, 0o640)
    with os.fdopen(fd, "r+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        if any(r.get("id") == did for r in jsonl(LEAK_DECISIONS)) or any(
                r.get("id") == did for r in jsonl(os.path.join(LEAK_STATE, "posted.jsonl"))):
            return 409, {"error": "already decided"}
        rec = {"id": did, "unit": dr.get("unit"), "action": action, "ts": int(time.time()), "user": user}
        if action == "post":
            tok = (rd(LEAK_TOKEN, "") or "").strip()
            if not tok:
                return 409, {"error": "token not configured", "token_configured": False}
            ok, res = ghpost.post(dr, tok)
            if not ok:
                return 502, {"error": res}
            rec["url"] = res
        f.write(json.dumps(rec, separators=(",", ":")) + "\n")
        f.flush()
    return 200, rec


# ---------------------------------------------------------------- http
class H(BaseHTTPRequestHandler):
    server_version = "dash"
    sys_version = ""

    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json", cache="no-store"):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
        elif isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", cache)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
                         "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(body)

    def admin(self):
        groups = (self.headers.get("X-Authentik-Groups") or "").split("|")
        user = self.headers.get("X-Authentik-Username") or ""
        if ADMIN_GROUP in groups and user:
            return user
        self.send(403, {"error": "forbidden"})
        return None

    def do_GET(self):
        user = self.admin()
        if not user:
            return
        path = self.path.split("?")[0]
        if path == "/":
            self.send(200, rd(HTML_PATH, "missing page"), "text/html")
        elif path == "/moonlight-pin":
            self.moonlight_pin()
        elif path == "/trials":
            self.send(200, rd(TRIALS_HTML, "missing page"), "text/html")
        elif path == "/api/trials":
            body = rd(os.path.join(TRIALS_DIR, "images", "manifest.json"))
            self.send(200, body if body else {"images": []})
        elif path.startswith("/trials/img/"):
            self.trial_file(path)
        elif path == "/api":
            d = dict(snapshot())
            d["complaints"] = load_complaints()[:100]
            d["user"] = user
            d["leaks"] = leaks()
            st = cached_slow("status", 5, read_status)
            if st:
                st = dict(st)
                st["issues_open"] = sum(1 for c in load_complaints() if c.get("status", "open") == "open")
                try:
                    d["status_age"] = max(0, int(time.time() - st.get("generated", 0)))
                except (TypeError, ValueError):
                    d["status_age"] = None
            else:
                d["status_age"] = None
            d["status"] = st
            self.send(200, d)
        elif path == "/api/leaks":
            self.send(200, leaks())
        else:
            self.send(404, {"error": "not found"})

    def moonlight_pin(self):
        # Wolf's one-time pairing page is plain HTTP on the LAN (pairing only works from there).
        try:
            d = json.loads(rd(WOLF_PIN, "{}") or "{}")
            url, ts = d.get("url", ""), float(d.get("ts", 0))
        except (ValueError, TypeError, AttributeError):
            url, ts = "", 0.0
        if PIN_RE.match(url) and 0 <= time.time() - ts < PIN_MAX_AGE:
            self.send_response(302)
            self.send_header("Location", url)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", "0")
            self.end_headers()
        else:
            self.send(200, PIN_WAIT, "text/html")

    def trial_file(self, path):
        m = re.fullmatch(r"/trials/img/(\d{1,3})/view/([A-Za-z0-9._~%-]{1,80}\.(?:png|jpg))", path)
        if not m:
            return self.send(404, {"error": "not found"})
        name = urllib.parse.unquote(m.group(2))
        if "/" in name or name.startswith(".") or not re.fullmatch(r"[A-Za-z0-9._~-]+", name):
            return self.send(404, {"error": "not found"})
        fp = os.path.join(TRIALS_DIR, "images", m.group(1), "view", name)
        try:
            with open(fp, "rb") as f:
                data = f.read()
        except OSError:
            return self.send(404, {"error": "not found"})
        self.send(200, data, "image/png" if name.endswith(".png") else "image/jpeg", cache="private, max-age=600")

    def do_POST(self):
        user = self.admin()
        if not user:
            return
        path = self.path.split("?")[0]
        if path not in ("/api/complaints", "/api/leaks/post", "/api/leaks/discard"):
            return self.send(404, {"error": "not found"})
        origin = self.headers.get("Origin") or ""
        ref = self.headers.get("Referer") or ""
        want = "https://" + HOST
        if not (origin == want or (not origin and (ref == want or ref.startswith(want + "/")))):
            return self.send(403, {"error": "bad origin"})
        if (self.headers.get("Content-Type") or "").split(";")[0].strip() != "application/json":
            return self.send(415, {"error": "json only"})
        try:
            n = int(self.headers.get("Content-Length") or "-1")
        except ValueError:
            n = -1
        if n < 0 or n > MAX_BODY:
            return self.send(413, {"error": "body too large"})
        if path != "/api/complaints":
            try:
                did = json.loads(self.rfile.read(n))["id"]
            except (ValueError, KeyError, TypeError):
                return self.send(400, {"error": "bad request"})
            code, body = leak_decide(user, did, path.rsplit("/", 1)[1])
            return self.send(code, body)
        try:
            d = json.loads(self.rfile.read(n))
            text, app, sev = d["text"], d["app"], d["severity"]
        except (ValueError, KeyError, TypeError):
            return self.send(400, {"error": "bad request"})
        if not isinstance(text, str) or not text.strip() or len(text) > MAX_TEXT:
            return self.send(400, {"error": "text required, max %d chars" % MAX_TEXT})
        if app not in APPS or sev not in SEVERITIES:
            return self.send(400, {"error": "bad app or severity"})
        rec, err = add_complaint(user, app, sev, text.strip())
        if err:
            return self.send(429, {"error": err})
        self.send(201, rec)


if __name__ == "__main__":
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
