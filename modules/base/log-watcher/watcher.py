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
  homelab-log-watcher --smoke RESULTS.jsonl [--smoke-confirm RERUN.jsonl]
                                       turn the FAIL/WARN lines of a smoke-test run into issues (source smoke-test)

Besides log errors the journal scan also finds jobs that "finished but partially failed": a unit that
exits 0 but logs HOMELAB_RESULT failed=N (the convention, docs/log-watcher.md) or a generic summary such
as "DONE: ... failed=N" with N > 0 is an issue of kind "result".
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
SMOKE_IGNORE_FILE = os.environ.get("LW_SMOKE_IGNORE_FILE", "")
SMOKE_MAX_NEW = int(os.environ.get("LW_SMOKE_MAX_NEW", "8"))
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
# "Finished but partially failed" jobs. Convention: a final line "HOMELAB_RESULT failed=N [k=v ...]".
# Fallback for jobs that do not know it: a completion word and a failure count on the same line.
RESULT_LINE = re.compile(r"\bHOMELAB_RESULT\b(.*)")
RESULT_KEYS = ("failed", "failures", "errors", "error")
RESULT_FALLBACK = re.compile(
    r"(?i)\b(?:done|finished|completed?|summary|result)\b[^\n]{0,200}?"
    r"(?:\b(?:failed|errors?|failures?)\s*[=:]\s*(\d+)|(?<![=\w.])(\d+)\s+(?:failed|errors?|failures?)\b)")


def result_failures(msg):
    """Number of failures a finished-job summary line reports (0 when none or not a summary line)."""
    m = RESULT_LINE.search(msg)
    if m:
        n = 0
        for k, v in re.findall(r"(\w+)=(\d+)", m.group(1)):
            if k in RESULT_KEYS:
                n += int(v)
        return n
    m = RESULT_FALLBACK.search(msg)
    if m:
        return int(m.group(1) or m.group(2))
    return 0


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
SELF_UNIT_RX = re.compile(r"^(homelab-log-watcher|homelab-smoke-scheduled|homelab-autofix[^.]*)\.service$")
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
    if re.match(r"^run-[pu]\d+(-i\d+)?\.service$", unit):
        return True    # systemd-run's default name; once it has exited "systemctl show" no longer says Transient
    if unit not in _transient:
        r = run([SYSTEMCTL, "show", "-p", "Transient", "--value", unit])
        _transient[unit] = r.stdout.strip() == "yes"
    return _transient[unit]


GAMING_STATE = os.environ.get("LW_GAMING_STATE", "/run/homelab-gaming/state.json")
DEV_UID = "1100"           # the dev sandbox user (devrun, docs/devenv.md)
FROZEN_GRACE = 600         # seconds after the thaw during which while-frozen rules still apply
FROZEN_RULES = []          # (unit, regex) from "while-frozen:<unit> REGEX" lines in the ignore file


def load_ignore():
    rx = []
    del FROZEN_RULES[:]
    if IGNORE_FILE and os.path.exists(IGNORE_FILE):
        for ln in open(IGNORE_FILE):
            ln = ln.rstrip("\n")
            if not ln.strip() or ln.lstrip().startswith("#"):
                continue
            unit = None
            if ln.startswith("while-frozen:"):
                unit, _, ln = ln[len("while-frozen:"):].partition(" ")
            try:
                r = re.compile(ln)
            except re.error as ex:
                log("bad ignore regex %r: %s" % (ln, ex))
                continue
            if unit:
                FROZEN_RULES.append((unit, r))
            else:
                rx.append(r)
    return rx


def frozen_windows():
    """{unit: (start, end)} in epoch seconds: units gaming mode froze, now or in the last session."""
    try:
        st = json.load(open(GAMING_STATE))
    except (OSError, ValueError):
        return {}
    since = st.get("since")
    if not since:
        return {}
    if st.get("active"):
        return {u: (since, float("inf")) for u in st.get("frozen", [])}
    if st.get("ended"):
        return {u: (since, st["ended"] + FROZEN_GRACE) for u in st.get("was_frozen", [])}
    return {}


def frozen_ignored(windows, line, ts):
    """True if a while-frozen rule matches and its unit was frozen at the entry's time."""
    for unit, r in FROZEN_RULES:
        w = windows.get(unit) or windows.get(unit + ".service")
        if w and w[0] <= ts <= w[1] and r.search(line):
            return True
    return False


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)


FIELDS = "MESSAGE,PRIORITY,_SYSTEMD_UNIT,_SYSTEMD_SLICE,_UID,SYSLOG_IDENTIFIER,_COMM,_TRANSPORT,CONTAINER_NAME"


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
    windows = frozen_windows() if FROZEN_RULES else {}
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
        if e.get("_SYSTEMD_SLICE") == "dev.slice" or e.get("_UID") == DEV_UID:
            # Dev sandbox (dev.slice, user dev = God Mode / devrun): experiments by the agent, not homelab services.
            # Only the log lines are skipped; a persistent unit there that fails or loops (godmode-opencode.service)
            # is still reported by failed_units/restarts.
            stats["ignored"] += 1
            continue
        if unit and is_transient(unit):
            stats["ignored"] += 1
            continue
        msg = decode_message(e.get("MESSAGE"))
        if not msg or not msg.strip():
            continue
        container = "CONTAINER_NAME" in e or e.get("_COMM") == "conmon"
        nfail = result_failures(msg[:4000])
        if nfail > 0:
            name = label(e)
            text = msg.strip()[:2000]
            if any(r.search(name + ": " + text) for r in ignore):
                stats["ignored"] += 1
                continue
            fp = fingerprint(name, "result")
            h = hits.setdefault(fp, {"fp": fp, "unit": name, "kind": "result", "count": 0, "samples": [],
                                     "title": "finished, but %d failures reported (the job exited normally)" % nfail})
            h["count"] += 1
            s = redact(text)[:300]
            if len(h["samples"]) < 3 and s not in h["samples"]:
                h["samples"].append(s)
            continue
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
        if FROZEN_RULES:
            ts = int(e.get("__REALTIME_TIMESTAMP") or 0) / 1e6
            if frozen_ignored(windows, name + ": " + text, ts):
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
    sev = i.get("sev") or ("annoying" if i["kind"] == "log" else "broken")
    r = run([COMPLAINTS, "add", "--source", i.get("source", "log-watcher"), "--app", i.get("app") or app_for(i["unit"]),
             "--severity", sev, i.get("text") or issue_text(i)])
    if r.returncode != 0:
        log("homelab-complaints add failed: " + r.stderr.strip()[:200])
        return None
    return r.stdout.strip().splitlines()[-1] if r.stdout.strip() else None


def notify(i, cid):
    if not NTFY_CONF or not os.path.exists(NTFY_CONF):
        return
    title = "homelab: %s" % i["unit"]
    body = "%s (%s). Issue %s on the dashboard." % (i["title"], i["kind"], cid)
    if i.get("note"):
        body = "%s %s" % (i["note"], body)
    r = run([CURL, "-s", "--max-time", "15", "-K", NTFY_CONF, "-o", "/dev/null", "-H", "Title: " + title.encode("ascii", "replace").decode(),
             "-H", "Tags: warning", "--data-binary", body.encode("ascii", "replace").decode()])
    if r.returncode != 0:
        log("ntfy push failed (curl exit %d)" % r.returncode)


def enqueue(i, cid):
    if not QUEUE_DIR or NO_AUTOFIX_RE.search(i["unit"]) or i.get("no_autofix"):
        return False
    os.makedirs(QUEUE_DIR, exist_ok=True)
    rec = {"id": cid, "fp": i["fp"], "unit": i["unit"], "kind": i["kind"], "ts": int(time.time())}
    p = os.path.join(QUEUE_DIR, cid + ".json")
    with open(p + ".tmp", "w") as f:
        json.dump(rec, f)
    os.chmod(p + ".tmp", 0o644)
    os.rename(p + ".tmp", p)
    return True


# ----------------------------------------------------------------------------- smoke-test results
# scripts/smoke-test.sh --scheduled --results FILE (modules/base/smoke-scheduled.nix) -> issues, routed
# exactly like journal issues (complaint, ntfy, auto-fix queue). One issue per check name:
#   unchanged FAIL/WARN      not filed again (state["smoke"][check])
#   WARN -> FAIL             new complaint, the old one is closed as superseded
#   changed text or worse    a note on the open complaint plus an ntfy push (at most one per 5 h per check)
#   check passes again       the complaint is resolved
#   smoke-ignore.txt         "ignore: REGEX" or a bare REGEX (full match on the check name): never an issue;
#                            "report-only: REGEX": complaint and ntfy but no auto-fix (owner decides)
#   WARN marked "off by design" or TODO (known manual step): not an issue
SMOKE_NOISE_RE = re.compile(r"off by design|\bTODO\b")
SMOKE_ESC_COOLDOWN_S = 5 * 3600
SMOKE_REFILE_S = 24 * 3600
SMOKE_GROWTH = 1.25
RANK = {"WARN": 1, "FAIL": 2}


def load_smoke_ignore():
    ign, ro = [], []
    if SMOKE_IGNORE_FILE and os.path.exists(SMOKE_IGNORE_FILE):
        for ln in open(SMOKE_IGNORE_FILE):
            ln = ln.split(" #")[0].strip()
            if not ln or ln.startswith("#"):
                continue
            kind = "ignore"
            for pre in ("ignore:", "report-only:"):
                if ln.startswith(pre):
                    kind, ln = pre[:-1], ln[len(pre):].strip()
            try:
                (ro if kind == "report-only" else ign).append(re.compile(ln))
            except re.error as ex:
                log("bad smoke-ignore regex %r: %s" % (ln, ex))
    return ign, ro


def read_smoke(path):
    meta, res = {}, {}
    for ln in open(path):
        try:
            d = json.loads(ln)
        except ValueError:
            continue
        if d.get("meta"):
            meta = d
        elif d.get("name"):
            res[d["name"]] = d
    return meta, res


def complaint_status():
    r = run([COMPLAINTS, "list", "--json"])
    out = {}
    for ln in r.stdout.splitlines():
        try:
            c = json.loads(ln)
            out[c["id"]] = c.get("status", "open")
        except (ValueError, KeyError):
            pass
    return out


def peak(detail):
    n = [int(x) for x in re.findall(r"\d+", detail)]
    return max(n) if n else 0


def smoke_issue(name, r, ro):
    det = redact(r["detail"])[:400]
    text = ("[smoke-test] %s: %s\ncheck: %s\nsection: %s\nstatus: %s\ndetail: %s\n"
            "run: scripts/smoke-test.sh --no-color (find this check name); accepted on purpose: add it to "
            "modules/base/log-watcher/smoke-ignore.txt with a reason" % (name, det[:160], name, r.get("section", ""), r["status"], det))
    return {"fp": fingerprint("smoke", name), "unit": "smoke:" + name, "kind": "smoke", "title": det[:120],
            "count": 1, "samples": [], "source": "smoke-test", "sev": "broken" if r["status"] == "FAIL" else "annoying",
            "text": text[:1900], "no_autofix": ro}


def smoke_run(state, path, confirm_path, dry):
    now = time.time()
    meta, cur = read_smoke(path)
    if not cur:
        log("smoke: no results in %s" % path)
        return 1
    if confirm_path and os.path.exists(confirm_path):
        _, again = read_smoke(confirm_path)
        for n, r in cur.items():          # a FAIL that is fine on the immediate re-run was a transient (deploy, restart)
            if r["status"] == "FAIL" and again.get(n, {}).get("status") == "PASS":
                r["status"] = "SKIP"
                r["detail"] = "transient: passed on the re-run"
    ign, ro = load_smoke_ignore()
    sm = state.setdefault("smoke", {})
    cs = complaint_status()
    nnew = nresolved = nesc = ndup = 0

    def close(name, how, note):
        nonlocal nresolved
        st = sm.pop(name, None)
        if st and st.get("id") and cs.get(st["id"]) == "open":
            if not dry:
                run([COMPLAINTS, how, st["id"], note])
            nresolved += 1
            log("smoke: %s %s: %s" % (how, name, note))

    def file_new(name, r):
        nonlocal nnew
        i = smoke_issue(name, r, any(x.fullmatch(name) for x in ro))
        if dry:
            log("WOULD FILE [smoke] %s %s: %s" % (r["status"], name, r["detail"][:160]))
            nnew += 1
            return
        cid = file_issue(i)
        sm[name] = {"id": cid, "status": r["status"], "sig": re.sub(r"\d+", "#", r["detail"]), "peak": peak(r["detail"]),
                    "filed": now, "esc": now, "seen": now}
        nnew += 1
        log("filed %s [smoke] %s %s: %s" % (cid, r["status"], name, r["detail"][:120]))
        if cid:
            notify(i, cid)
            if enqueue(i, cid):
                state["queued"] = True

    for name, r in sorted(cur.items(), key=lambda kv: (-RANK.get(kv[1]["status"], 0), kv[0])):
        stt, det = r["status"], r["detail"]
        st = sm.get(name)
        if stt == "SKIP":
            continue
        if stt == "PASS" or (stt == "WARN" and SMOKE_NOISE_RE.search(det)):
            if st:
                close(name, "resolve", "smoke check passes again" if stt == "PASS" else "check now reports an expected state (off by design / TODO)")
            continue
        if any(x.fullmatch(name) for x in ign):
            if st:
                close(name, "wontfix", "acknowledged in smoke-ignore.txt")
            continue
        if st is None:
            if nnew >= SMOKE_MAX_NEW:
                log("smoke: %s waits for the next run (new-issue cap)" % name)
                continue
            file_new(name, r)
            continue
        status = cs.get(st.get("id"))
        if status == "wontfix":                       # the owner (or the agent) accepted it: stay quiet while it fails
            st["seen"] = now
            ndup += 1
            continue
        if status != "open":                          # closed while the check still fails: ask again, but not daily
            if now - st.get("filed", 0) >= SMOKE_REFILE_S and nnew < SMOKE_MAX_NEW:
                sm.pop(name, None)
                file_new(name, r)
            else:
                ndup += 1
            continue
        if RANK[stt] > RANK.get(st["status"], 0):     # WARN -> FAIL: a new, louder complaint
            if not dry and nnew < SMOKE_MAX_NEW:
                old = st.get("id")
                sm.pop(name, None)
                file_new(name, r)
                if old:
                    run([COMPLAINTS, "resolve", old, "superseded: the check is now FAIL (see the newer complaint)"])
            nesc += 1
            continue
        sig, pk = re.sub(r"\d+", "#", det), peak(det)
        worse = pk > st.get("peak", 0) * SMOKE_GROWTH and pk - st.get("peak", 0) >= 1
        changed = sig != st.get("sig")
        if (worse or changed) and now - st.get("esc", 0) >= SMOKE_ESC_COOLDOWN_S:
            why = "worse" if worse else "changed"
            msg = "%s since filing: now %s (was %s)" % (why, redact(det)[:300], redact(st.get("sig", ""))[:100])
            if not dry:
                run([COMPLAINTS, "note", st["id"], msg])
                i = smoke_issue(name, r, False)
                i["note"] = "Check %s %s." % (name, why)
                notify(i, st["id"])
                st.update(sig=sig, peak=pk, esc=now)
            nesc += 1
            log("smoke: %s %s" % (name, why))
        else:
            if not changed:
                st["peak"] = max(st.get("peak", 0), pk) if pk <= st.get("peak", 0) else st.get("peak", 0)
            ndup += 1
        st["seen"] = now
    if meta.get("full"):                              # a complete run that no longer has the check at all
        for name in [n for n in sm if n not in cur]:
            close(name, "resolve", "the check no longer exists in the smoke test")
    log("smoke done: checks=%d new=%d escalated=%d resolved=%d unchanged=%d" % (len(cur), nnew, nesc, nresolved, ndup))
    return 0


def save_state(state):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.rename(tmp, STATE_FILE)


def notify_text(title, body):
    if not NTFY_CONF or not os.path.exists(NTFY_CONF):
        return
    r = run([CURL, "-s", "--max-time", "15", "-K", NTFY_CONF, "-o", "/dev/null", "-H",
             "Title: " + title.encode("ascii", "replace").decode(), "-H", "Tags: warning",
             "--data-binary", redact(body).encode("ascii", "replace").decode()])
    if r.returncode != 0:
        log("ntfy push failed (curl exit %d)" % r.returncode)


def file_issue_mode(state, a, dry):
    """One issue from another tool (homelab-update-verify): same complaint + ntfy path, deduplicated per key."""
    if not (a.source and a.key and a.title and a.text_file):
        log("--file-issue needs --source, --key, --title and --text-file")
        return 2
    try:
        text = redact(open(a.text_file).read())
    except OSError as ex:
        log("cannot read %s: %s" % (a.text_file, ex))
        return 2
    fp = fingerprint(a.source, a.key)
    st = state["issues"].get(fp)
    now = time.time()
    if st and now - st["filed"] < DEDUPE_S and st.get("id"):
        st["seen"] = now
        log("issue for %s/%s already filed (%s)" % (a.source, a.key, st["id"]))
        return 0
    i = {"fp": fp, "unit": "%s:%s" % (a.source, a.key), "kind": a.source, "title": a.title[:160], "count": 1, "samples": [],
         "source": a.source, "sev": a.severity, "text": ("[%s] %s\n%s" % (a.source, a.title, text))[:1900],
         "no_autofix": a.no_autofix, "app": "other"}
    if dry:
        log("WOULD FILE [%s] %s\n%s" % (a.source, a.title, i["text"]))
        return 0
    cid = file_issue(i)
    state["issues"][fp] = {"filed": now, "seen": now, "count": 1, "id": cid, "unit": i["unit"]}
    log("filed %s [%s] %s" % (cid, a.source, a.title))
    if cid:
        notify(i, cid)
        if enqueue(i, cid):
            state["queued"] = True
    return 0 if cid else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--since", help="read this journal window instead of using the cursor (e.g. -24h)")
    ap.add_argument("--smoke", metavar="RESULTS", help="file issues from a smoke-test --results file")
    ap.add_argument("--smoke-confirm", metavar="RESULTS", help="immediate re-run: a FAIL that passes there is ignored")
    ap.add_argument("--file-issue", action="store_true",
                    help="file one issue from another tool (needs --source --key --title --text-file): complaint + ntfy, deduplicated per key")
    ap.add_argument("--source")
    ap.add_argument("--key")
    ap.add_argument("--title")
    ap.add_argument("--text-file")
    ap.add_argument("--severity", default="broken")
    ap.add_argument("--no-autofix", action="store_true", help="with --file-issue: the owner decides, the auto-fix agent is not started")
    ap.add_argument("--notify", metavar="TEXT", help="ntfy push only (no issue); optional --title")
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
    if a.notify:
        notify_text(a.title or "homelab", a.notify)
        return 0
    if a.file_issue:
        rc = file_issue_mode(state, a, dry)
        if not dry:
            save_state(state)
            if QUEUE_DIR and os.path.isdir(QUEUE_DIR) and any(x.endswith(".json") for x in os.listdir(QUEUE_DIR)):
                run([SYSTEMCTL, "start", "--no-block", AUTOFIX_UNIT])
        return rc
    if a.smoke:
        rc = smoke_run(state, a.smoke, a.smoke_confirm, dry)
        if not dry:
            tmp = STATE_FILE + ".tmp"
            with open(tmp, "w") as f:
                json.dump(state, f)
            os.rename(tmp, STATE_FILE)
            if QUEUE_DIR and os.path.isdir(QUEUE_DIR) and any(x.endswith(".json") for x in os.listdir(QUEUE_DIR)):
                run([SYSTEMCTL, "start", "--no-block", AUTOFIX_UNIT])
        return rc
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


sys.exit(main() or 0)
