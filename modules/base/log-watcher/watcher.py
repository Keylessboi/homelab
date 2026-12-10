#!/usr/bin/env python3
"""homelab-log-watcher: cheap error detection on top of journald (run by a timer, as root).

Each run reads only the journal entries since the last cursor and files at most a few issues:
  (a) units in failed state (systemctl list-units --failed),
  (b) real application errors: the app's own level (JSON level/severity, level=error, [ERROR],
      ERROR, FATAL, panic:, Traceback ...) and priority <= err for NATIVE units. podman tags every
      container stderr line "err", so priority is NOT used for containers,
  (c) services restarted repeatedly (NRestarts delta).
An issue is one fingerprint (unit + normalized message) per dedupe window (12 h). New issues go to
the dashboard (homelab-complaints add, source log-watcher), to ntfy, and, when enabled, into the
auto-fix queue. See docs/log-watcher.md.

  homelab-log-watcher                  normal run (timer)
  homelab-log-watcher --dry-run        print what would be filed, change nothing
  homelab-log-watcher --dry-run --since -24h   same over a time window (ignores the cursor) for tuning
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time

STATE_DIR = os.environ.get("LW_STATE_DIR", "/var/lib/homelab-log-watcher")
IGNORE_FILE = os.environ.get("LW_IGNORE_FILE", "")
COMPLAINTS = os.environ.get("LW_COMPLAINTS", "homelab-complaints")
NTFY_CONF = os.environ.get("LW_NTFY_CONF", "")            # curl config file holding the topic URL
QUEUE_DIR = os.environ.get("LW_AUTOFIX_QUEUE", "")        # empty = auto-fix disabled
AUTOFIX_UNIT = os.environ.get("LW_AUTOFIX_UNIT", "homelab-autofix.service")
NO_AUTOFIX_RE = re.compile(os.environ.get("LW_NO_AUTOFIX_RE", r"homelab-autofix|homelab-log-watcher"))
APPS = json.loads(os.environ.get("LW_APPS", '["other"]'))
MAX_ENTRIES = int(os.environ.get("LW_MAX_ENTRIES", "20000"))
DEDUPE_S = float(os.environ.get("LW_DEDUPE_HOURS", "12")) * 3600
MAX_NEW = int(os.environ.get("LW_MAX_NEW", "5"))
RESTART_DELTA = int(os.environ.get("LW_RESTART_DELTA", "3"))
JOURNALCTL = os.environ.get("LW_JOURNALCTL", "journalctl")
SYSTEMCTL = os.environ.get("LW_SYSTEMCTL", "systemctl")
CURL = os.environ.get("LW_CURL", "curl")
STATE_FILE = os.path.join(STATE_DIR, "state.json")
KEEP_S = 7 * 86400

ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
# Container logs: only the app's own level counts. Case-sensitive on purpose (a word "error" in
# a sentence is not an error level), except the logfmt/JSON forms.
ERR_PATTERNS = [re.compile(p) for p in (
    r"(?i)\blevel=\"?(error|eror|fatal|panic|critical|crit|dpanic)\b",
    r"(?i)\blvl=\"?(error|eror|fatal|panic|critical|crit)\b",
    r"(?i)\"(level|severity|lvl|levelname)\"\s*:\s*\"(error|fatal|panic|critical|crit|alert|emerg)\"",
    r"\[(ERROR|FATAL|CRITICAL|CRIT|PANIC|ERR)\]",
    r"(?:^|[\s:|(])(ERROR|FATAL|CRITICAL|PANIC)(?:[\s:\]|)]|$)",
    r"^\s*(?:panic|fatal error):",
    r"\bpanic: ",
    r"Traceback \(most recent call last\)",
    r"^(?:fail|crit): ",                       # .NET console logger
    r"(?i)unhandled (?:exception|rejection)",
    r"^[EF]\d{4} \d\d:\d\d:\d\d",              # klog / glog
)]
JSON_LEVEL_KEYS = ("level", "severity", "lvl", "levelname", "log.level", "loglevel")
JSON_ERR = {"error", "err", "fatal", "critical", "crit", "panic", "alert", "emerg", "dpanic", "eror"}

REDACT = [
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*", re.S), "<redacted key>"),
    (re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"), r"\1 <redacted>"),
    (re.compile(r"(?i)(pass(?:word|wd)?|secret|token|api[_-]?key|apikey|auth(?:orization)?|cookie|"
                r"credential|private[_-]?key|access[_-]?key|session(?:id)?)(\"?\s*[:=]\s*\"?)[^\s\"',;&}]+"),
     r"\1\2<redacted>"),
    (re.compile(r"(?i)([?&](?:key|token|secret|password|apikey|api_key|sig|signature)=)[^&\s\"']+"), r"\1<redacted>"),
    (re.compile(r"(://[^/\s:@]+:)[^@\s/]+@"), r"\1<redacted>@"),
    (re.compile(r"\b(?:eyJ[A-Za-z0-9_-]{8,}\.){1,2}[A-Za-z0-9_-]{8,}\b"), "<redacted jwt>"),
    (re.compile(r"\b(?=[A-Za-z0-9+_=]*\d)[A-Za-z0-9+_=]{32,}\b"), "<redacted>"),   # long opaque tokens (needs a digit: not plain words)
]


def log(msg):
    print(msg, flush=True)


def redact(s):
    for rx, rep in REDACT:
        s = rx.sub(rep, s)
    return s


def normalize(s):
    s = ANSI.sub("", s)
    s = re.sub(r"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", "<uuid>", s)
    s = re.sub(r"\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:[.,]\d+)?(?:Z|[+-]\d\d:?\d\d)?", "<ts>", s)
    s = re.sub(r"(?i)\b0x[0-9a-f]+\b|\b[0-9a-f]{12,}\b", "<hex>", s)
    s = re.sub(r"\b(?=[A-Za-z0-9]*\d)(?=[A-Za-z0-9]*[A-Za-z])[A-Za-z0-9]{8,}\b", "<id>", s)   # mixed ids (request ids, store hashes)
    s = re.sub(r"\d+", "<n>", s)
    return re.sub(r"\s+", " ", s).strip()[:240]


def fingerprint(unit, norm):
    return hashlib.sha1((unit + "|" + norm).encode()).hexdigest()[:12]


def decode_message(m):
    if m is None:
        return None
    if isinstance(m, list):            # journald encodes non-printable lines as a byte array
        m = bytes(m).decode("utf-8", "replace")
    return ANSI.sub("", str(m))


def app_level_error(msg):
    """True/False when the line carries its own level, None when it does not."""
    t = msg.lstrip()
    if t.startswith("{"):
        try:
            d = json.loads(t)
        except ValueError:
            d = None
        if isinstance(d, dict):
            for k in JSON_LEVEL_KEYS:
                v = d.get(k)
                if isinstance(v, str):
                    return v.strip().lower() in JSON_ERR
            return None
    return None


def is_error(e, msg, container):
    lv = app_level_error(msg)
    if lv is not None:
        return lv
    if not container:
        try:
            if int(e.get("PRIORITY", 6)) <= 3:
                return True
        except ValueError:
            pass
    return any(p.search(msg) for p in ERR_PATTERNS)


def label(e):
    unit = e.get("_SYSTEMD_UNIT") or ""
    ident = e.get("SYSLOG_IDENTIFIER") or e.get("_COMM") or "unknown"
    if e.get("_TRANSPORT") == "kernel":
        return "kernel"
    if not unit or unit.endswith(".scope"):
        return ident
    return unit


# Lines from these units are never findings (feedback loop: the watcher's own "filed ... [log] <quoted
# error>" lines and the auto-fix output quote the original ERROR text and would file new issues forever).
# Only their unit failures count (failed_units/restarts are not affected).
SELF_UNIT_RX = re.compile(r"^(homelab-log-watcher|homelab-autofix[^.]*)\.service$")
SELF_IDENTS = {"homelab-complaints", "homelab-log-watcher", "homelab-agent-run"}
# Devices homelab-spindown-idle stopped on purpose: the next probe of a stopped disk logs kernel I/O
# errors ("Not Ready, initializing command required") that are expected while it is listed there.
STOPPED_FILE = os.environ.get("LW_SPINDOWN_FILE", "/run/homelab-spindown/stopped")
KERNEL_DEV_RX = re.compile(r"(?:\bdev |\[)(sd[a-z]+|nvme\d+n\d+|hd[a-z]+)(?:p?\d+)?[\],\s]")
_transient = {}


def stopped_disks():
    try:
        return {x.strip() for x in open(STOPPED_FILE) if x.strip()}
    except OSError:
        return set()


def is_transient(unit):
    """Ad-hoc units started with systemd-run (trials, tests) are somebody's experiment, not the system's
    config: their output is not a finding. Also by name: *-trial*, *-test*, lw-test*."""
    if not unit.endswith(".service"):
        return False
    if re.search(r"(-trial|-test)[^.]*\.service$|^lw-test", unit):
        return True
    if unit not in _transient:
        r = run([SYSTEMCTL, "show", "-p", "Transient", "--value", unit])
        _transient[unit] = r.stdout.strip() == "yes"
    return _transient[unit]


def load_ignore():
    rx = []
    if IGNORE_FILE and os.path.exists(IGNORE_FILE):
        for ln in open(IGNORE_FILE):
            ln = ln.rstrip("\n")
            if not ln.strip() or ln.lstrip().startswith("#"):
                continue
            try:
                rx.append(re.compile(ln))
            except re.error as ex:
                log("bad ignore regex %r: %s" % (ln, ex))
    return rx


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)


FIELDS = "MESSAGE,PRIORITY,_SYSTEMD_UNIT,SYSLOG_IDENTIFIER,_COMM,_TRANSPORT,CONTAINER_NAME"


def read_journal(cursor, since):
    """Yield (entry) newest-last; stops after MAX_ENTRIES. Returns via generator + holder for cursor."""
    cmd = [JOURNALCTL, "--no-pager", "-q", "-o", "json", "--all", "--output-fields=" + FIELDS]
    if since:
        cmd += ["--since", since]
    elif cursor:
        cmd += ["--after-cursor", cursor]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace")
    n = 0
    for ln in p.stdout:
        try:
            yield json.loads(ln)
        except ValueError:
            continue
        n += 1
        if n >= MAX_ENTRIES:
            log("entry cap (%d) reached; the rest is read next run" % MAX_ENTRIES)
            p.kill()
            break
    p.wait()
    err = p.stderr.read().strip()
    if err and p.returncode not in (0, -9):
        log("journalctl: " + err[:300])
        yield {"__ERROR__": err}


def tail_cursor():
    r = run([JOURNALCTL, "--no-pager", "-q", "-n", "1", "-o", "json", "--output-fields=MESSAGE"])
    try:
        return json.loads(r.stdout.strip().splitlines()[-1])["__CURSOR"]
    except (ValueError, IndexError, KeyError):
        return None


def scan(cursor, since, ignore, stats):
    hits = {}          # fp -> issue
    stopped = stopped_disks()
    last = cursor
    for e in read_journal(cursor, since):
        if "__ERROR__" in e:
            last = None            # unusable cursor: restart from the tail next run
            stats["journal_error"] = True
            break
        last = e.get("__CURSOR", last)
        stats["entries"] += 1
        unit = e.get("_SYSTEMD_UNIT") or ""
        if unit == "init.scope" or e.get("_TRANSPORT") == "audit":
            continue               # unit failures are handled through systemctl, not PID 1's lines
        if SELF_UNIT_RX.match(unit) or e.get("SYSLOG_IDENTIFIER") in SELF_IDENTS:
            continue
        if unit and is_transient(unit):
            stats["ignored"] += 1
            continue
        msg = decode_message(e.get("MESSAGE"))
        if not msg or not msg.strip():
            continue
        container = "CONTAINER_NAME" in e or e.get("_COMM") == "conmon"
        if not is_error(e, msg[:4000], container):
            continue
        name = label(e)
        text = msg.strip()[:2000]
        if name == "kernel" and stopped:
            m = KERNEL_DEV_RX.search(text + " ")
            if m and m.group(1) in stopped:
                stats["ignored"] += 1
                continue
        if any(r.search(name + ": " + text) for r in ignore):
            stats["ignored"] += 1
            continue
        fp = fingerprint(name, normalize(text))
        h = hits.setdefault(fp, {"fp": fp, "unit": name, "kind": "log", "title": normalize(text)[:120],
                                 "count": 0, "samples": [], "ts": e.get("__REALTIME_TIMESTAMP")})
        h["count"] += 1
        s = redact(text)[:300]
        if len(h["samples"]) < 3 and s not in h["samples"]:
            h["samples"].append(s)
    return hits, last


def failed_units(ignore, stats):
    r = run([SYSTEMCTL, "list-units", "--failed", "--plain", "--no-legend", "--no-pager"])
    out = {}
    for ln in r.stdout.splitlines():
        parts = ln.split()
        if not parts:
            continue
        unit = parts[0]
        if is_transient(unit):
            stats["ignored"] += 1
            continue
        if any(x.search(unit + ": failed") for x in ignore):
            stats["ignored"] += 1
            continue
        j = run([JOURNALCTL, "--no-pager", "-q", "-u", unit, "-n", "6", "-o", "cat"])
        samples = [redact(x)[:300] for x in j.stdout.splitlines() if x.strip()][-4:]
        fp = fingerprint(unit, "failed")
        out[fp] = {"fp": fp, "unit": unit, "kind": "failed", "title": "unit entered failed state",
                   "count": 1, "samples": samples}
    return out


def restarts(state, ignore, stats, dry):
    r = run([SYSTEMCTL, "show", "--type=service", "--property=Id,NRestarts", "--no-pager"])
    cur, uid = {}, None
    for ln in r.stdout.splitlines():
        if ln.startswith("Id="):
            uid = ln[3:]
        elif ln.startswith("NRestarts=") and uid:
            try:
                cur[uid] = int(ln[10:])
            except ValueError:
                pass
    prev = state.get("restarts")
    out = {}
    if prev is not None:
        for u, n in cur.items():
            d = n - prev.get(u, 0) if n >= prev.get(u, 0) else n
            if d < RESTART_DELTA or is_transient(u):
                continue
            if any(x.search(u + ": restarted repeatedly") for x in ignore):
                stats["ignored"] += 1
                continue
            j = run([JOURNALCTL, "--no-pager", "-q", "-u", u, "-n", "6", "-o", "cat"])
            samples = [redact(x)[:300] for x in j.stdout.splitlines() if x.strip()][-4:]
            fp = fingerprint(u, "restarts")
            out[fp] = {"fp": fp, "unit": u, "kind": "restarts", "count": d, "samples": samples,
                       "title": "restarted %d times in one watcher interval" % d}
    if not dry:
        state["restarts"] = cur
    return out


def app_for(unit):
    u = unit.lower()
    m = {"sftpgo": "files", "homelab-dashboard": "dashboard", "caddy": "network", "tailscale": "network",
         "airvpn": "network", "crowdsec": "network", "cellarr": "cellarr", "lidarr": "cellarr"}
    for k, v in m.items():
        if k in u and v in APPS:
            return v
    for a in APPS:
        if a not in ("other", "network", "dashboard") and a in u:
            return a
    return "other"


def issue_text(i):
    head = "[log-watcher] %s: %s" % (i["unit"], i["title"])
    body = ["unit: %s" % i["unit"], "kind: %s" % i["kind"], "fingerprint: %s" % i["fp"],
            "occurrences this run: %d" % i["count"], "sample lines:"] + ["  " + s for s in i["samples"]]
    body.append("diagnose: journalctl -u %s --since -1h" % i["unit"] if i["unit"].endswith((".service", ".timer")) else "diagnose: journalctl -t %s --since -1h" % i["unit"])
    return (head + "\n" + "\n".join(body))[:1900]


def file_issue(i):
    sev = "annoying" if i["kind"] == "log" else "broken"
    r = run([COMPLAINTS, "add", "--source", "log-watcher", "--app", app_for(i["unit"]), "--severity", sev,
             issue_text(i)])
    if r.returncode != 0:
        log("homelab-complaints add failed: " + r.stderr.strip()[:200])
        return None
    return r.stdout.strip().splitlines()[-1] if r.stdout.strip() else None


def notify(i, cid):
    if not NTFY_CONF or not os.path.exists(NTFY_CONF):
        return
    title = "homelab: %s" % i["unit"]
    body = "%s (%s). Issue %s on the dashboard." % (i["title"], i["kind"], cid)
    r = run([CURL, "-s", "--max-time", "15", "-K", NTFY_CONF, "-o", "/dev/null", "-H", "Title: " + title.encode("ascii", "replace").decode(),
             "-H", "Tags: warning", "--data-binary", body.encode("ascii", "replace").decode()])
    if r.returncode != 0:
        log("ntfy push failed (curl exit %d)" % r.returncode)


def enqueue(i, cid):
    if not QUEUE_DIR or NO_AUTOFIX_RE.search(i["unit"]):
        return False
    os.makedirs(QUEUE_DIR, exist_ok=True)
    rec = {"id": cid, "fp": i["fp"], "unit": i["unit"], "kind": i["kind"], "ts": int(time.time())}
    p = os.path.join(QUEUE_DIR, cid + ".json")
    with open(p + ".tmp", "w") as f:
        json.dump(rec, f)
    os.chmod(p + ".tmp", 0o644)
    os.rename(p + ".tmp", p)
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--since", help="read this journal window instead of using the cursor (e.g. -24h)")
    a = ap.parse_args()
    dry = a.dry_run
    t0 = time.time()
    now = time.time()
    os.makedirs(STATE_DIR, exist_ok=True)
    try:
        state = json.load(open(STATE_FILE))
    except (OSError, ValueError):
        state = {}
    state.setdefault("issues", {})
    ignore = load_ignore()
    stats = {"entries": 0, "ignored": 0}

    cursor = state.get("cursor")
    if not cursor and not a.since:
        last = tail_cursor()
        log("first run: baseline at the journal tail, nothing to scan")
        hits = {}
    else:
        hits, last = scan(cursor, a.since, ignore, stats)
    cands = dict(hits)
    cands.update(failed_units(ignore, stats))
    cands.update(restarts(state, ignore, stats, dry or bool(a.since)))

    issues = state["issues"]
    new, dup = [], 0
    for fp, i in sorted(cands.items(), key=lambda kv: -kv[1]["count"]):
        st = issues.get(fp)
        if st and now - st["filed"] < DEDUPE_S:
            st["seen"] = now
            st["count"] = st.get("count", 0) + i["count"]
            dup += 1
            continue
        new.append(i)

    extra = new[MAX_NEW:]
    new = new[:MAX_NEW]
    if extra:
        names = sorted({x["unit"] for x in extra})
        new.append({"fp": fingerprint("overflow", ",".join(names)), "unit": "several", "kind": "log",
                    "title": "%d more distinct problems" % len(extra), "count": len(extra),
                    "samples": ["%s: %s" % (x["unit"], x["title"]) for x in extra[:6]]})

    for i in new:
        if dry:
            log("WOULD FILE [%s] %s: %s (x%d)" % (i["kind"], i["unit"], i["title"], i["count"]))
            for s in i["samples"]:
                log("    " + s)
            continue
        cid = file_issue(i)
        issues[i["fp"]] = {"filed": now, "seen": now, "count": i["count"], "id": cid, "unit": i["unit"]}
        log("filed %s [%s] %s: %s" % (cid, i["kind"], i["unit"], i["title"]))
        if cid:
            notify(i, cid)
            if i["fp"] and enqueue(i, cid):
                state["queued"] = True

    if not dry:
        for fp in [k for k, v in issues.items() if now - v["seen"] > KEEP_S]:
            del issues[fp]
        if stats.get("journal_error"):
            state["cursor"] = tail_cursor()
        elif last and not a.since:
            state["cursor"] = last
        state["last_run"] = int(now)
        tmp = STATE_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump(state, f)
        os.rename(tmp, STATE_FILE)
        if QUEUE_DIR and os.path.isdir(QUEUE_DIR) and any(x.endswith(".json") for x in os.listdir(QUEUE_DIR)):
            run([SYSTEMCTL, "start", "--no-block", AUTOFIX_UNIT])
    log("run done: entries=%d ignored=%d deduped=%d new=%d failed_or_restarting=%d in %.1fs"
        % (stats["entries"], stats["ignored"], dup, len(new),
           sum(1 for c in cands.values() if c["kind"] != "log"), time.time() - t0))


main()
