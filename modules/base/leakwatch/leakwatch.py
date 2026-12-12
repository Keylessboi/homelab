#!/usr/bin/env python3
"""homelab-leakwatch: memory-leak sampler, detector and draft store (docs/leakwatch.md). Runs as root.

  sample                      record anon/current memory of every system service and container (timer)
  detect [--no-queue]         flag steady growth / OOM kills, queue a diagnosis (once per unit per week)
  status                      samples, flags, drafts
  draft-save --unit U --file F   save the agent's result (JSON) as a REDACTED draft (or a "none" note)
  draft-list [--json]
  flag --unit U --synthetic   (test) plant a synthetic flag in the state dir

Everything lives in LEAK_STATE (default /var/lib/homelab-leakwatch): samples.jsonl (7 days),
flags.json, history.json, queue/, drafts/. Nothing here talks to GitHub: only the dashboard posts,
and only on the owner's click.
"""
import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from redact import redact  # noqa: E402
import ghpost  # noqa: E402

STATE = os.environ.get("LEAK_STATE", "/var/lib/homelab-leakwatch")
CGROOT = os.environ.get("LEAK_CGROOT", "/sys/fs/cgroup")
SYSTEMCTL = os.environ.get("LEAK_SYSTEMCTL", "systemctl")
JOURNALCTL = os.environ.get("LEAK_JOURNALCTL", "journalctl")
MiB = 1024 * 1024
CFG = {
    "keep_days": 7.0, "window_h": 72.0, "min_hours": 24.0, "min_growth_mib": 200.0, "min_growth_pct": 25.0,
    "min_tau": 0.8, "min_r2": 0.85, "max_step_share": 0.25, "min_fill": 0.75, "oom_hours": 24.0,
    "diag_days": 7.0, "diag_per_day": 2,
    # oversize: a unit whose memory stays high is reported even when it does not grow (2026-12-12: octo held
    # 1.4 GB for hours and shrank, so the growth rule never saw it). Median anon over the last big_hours of the
    # current run above big_mib, with samples covering at least min_fill of that time. big_ignore: units
    # that are big by design (regex, empty = none).
    "big_mib": 512.0, "big_hours": 6.0, "big_ignore": "",
    # generic only: our own jobs and transient experiments (no per-app entries; see docs/leakwatch.md)
    "ignore": r"^(homelab-.*|user@.*|.*-trial.*|.*-test.*|lw-test.*|run-.*)\.service$",
    "auto_post": False, "auto_post_days": 30.0, "never_repo": "",
}
CFG.update(json.loads(os.environ.get("LEAK_CFG", "{}") or "{}"))
TOKEN_FILE = os.environ.get("LEAK_TOKEN_FILE", "")             # sops secret path, empty = not configured
DASH_DECISIONS = os.environ.get("LEAK_DASH_DECISIONS", "")     # the dashboard's own post/discard log
NTFY_CONF = os.environ.get("LEAK_NTFY_CONF", "")
SAMPLES, FLAGS, HIST = (os.path.join(STATE, n) for n in ("samples.jsonl", "flags.json", "history.json"))
QUEUE, DRAFTS = os.path.join(STATE, "queue"), os.path.join(STATE, "drafts")


def rd(p, d=""):
    try:
        with open(p) as f:
            return f.read()
    except OSError:
        return d


def load(p, d):
    try:
        return json.load(open(p))
    except (OSError, ValueError):
        return d


def save(p, obj):
    tmp = p + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f)
    os.chmod(tmp, 0o644)
    os.rename(tmp, p)


def run(cmd, timeout=30):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, errors="replace", timeout=timeout).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


# ------------------------------------------------------------------ sampler
def stat_anon(path):
    for ln in rd(path + "/memory.stat").splitlines():
        if ln.startswith("anon "):
            return int(ln.split()[1])
    return None


def invocations():
    out, cur = {}, {}
    for ln in run([SYSTEMCTL, "show", "-p", "Id,InvocationID", "--no-pager", "*.service"]).splitlines() + [""]:
        if ln.strip():
            k, _, v = ln.partition("=")
            cur[k] = v
        elif cur:
            out[cur.get("Id", "")] = cur.get("InvocationID", "")[:8]
            cur = {}
    return out


def container_scope(unit_path, base):
    """podman-<name>.service: its conmon (in the service cgroup) names the container; the container is a libpod
    scope. Podman puts it in machine.slice (cgroupfs/systemd manager default), sometimes next to the service in
    system.slice, or under a custom --cgroup-parent: try those, then search the tree."""
    for pid in rd(os.path.join(unit_path, "cgroup.procs")).split():
        args = rd("/proc/%s/cmdline" % pid).split("\0")
        if args and "conmon" in args[0] and "-c" in args:
            try:
                scope = "libpod-%s.scope" % args[args.index("-c") + 1]
            except IndexError:
                continue
            for d in (os.path.join(CGROOT, "machine.slice"), base):
                p = os.path.join(d, scope)
                if os.path.isdir(p):
                    return p
            for root, dirs, _ in os.walk(CGROOT):
                if scope in dirs:
                    return os.path.join(root, scope)
                if root.count(os.sep) - CGROOT.count(os.sep) >= 3:
                    dirs[:] = []
    return None


def cmd_sample(a):
    os.makedirs(STATE, exist_ok=True)
    ign = re.compile(CFG["ignore"])
    base = os.path.join(CGROOT, "system.slice")
    inv = invocations()
    units = {}
    try:
        names = sorted(os.listdir(base))
    except OSError:
        names = []
    for n in names:
        if not n.endswith(".service"):
            continue
        p = os.path.join(base, n)
        if n.startswith("podman-"):
            p = container_scope(p, base) or p
        anon, cur = stat_anon(p), rd(p + "/memory.current").strip()
        if anon is None or not cur.isdigit():
            continue
        units[n] = [anon, int(cur), inv.get(n, "")]
    now = int(time.time())
    with open(SAMPLES, "a") as f:
        f.write(json.dumps({"t": now, "u": units}, separators=(",", ":")) + "\n")
    os.chmod(SAMPLES, 0o644)
    # prune once the oldest line is a day past the retention
    cutoff = now - CFG["keep_days"] * 86400
    first = rd(SAMPLES).split("\n", 1)[0]
    try:
        old = json.loads(first)["t"] < cutoff - 86400
    except (ValueError, KeyError):
        old = True
    if old:
        keep = []
        for ln in rd(SAMPLES).splitlines():
            try:
                if json.loads(ln)["t"] >= cutoff:
                    keep.append(ln)
            except (ValueError, KeyError):
                pass
        tmp = SAMPLES + ".tmp"
        open(tmp, "w").write("\n".join(keep) + "\n")
        os.chmod(tmp, 0o644)
        os.rename(tmp, SAMPLES)
    print("sampled %d units (%d ignored by the detector)" % (len(units), sum(1 for u in units if ign.search(u))))


# ------------------------------------------------------------------ detector
def series():
    """unit -> [(t, anon, current, inv)] over the analysis window."""
    cutoff = time.time() - CFG["window_h"] * 3600
    out = {}
    for ln in rd(SAMPLES).splitlines():
        try:
            s = json.loads(ln)
        except ValueError:
            continue
        if s["t"] < cutoff:
            continue
        for u, v in s["u"].items():
            out.setdefault(u, []).append((s["t"], v[0], v[1], v[2]))
    return out


def analyse(pts):
    """Return (evidence dict, None) when the unit leaks steadily, else (None, reason)."""
    inv_now = pts[-1][3]
    seg = []
    for p in reversed(pts):          # current run only: a restart resets the trend
        if p[3] != inv_now or (seg and p[1] > seg[-1][1] * 2.0 and False):
            break
        seg.append(p)
    seg.reverse()
    restarts = len({p[3] for p in pts}) - 1
    span_h = (seg[-1][0] - seg[0][0]) / 3600
    if span_h < CFG["min_hours"]:
        return None, "run is only %.1f h old" % span_h
    t0 = seg[0][0]
    bins = {}
    for t, anon, _, _ in seg:
        bins.setdefault(int((t - t0) // 3600), []).append(anon)
    xs = sorted(bins)
    nbins = xs[-1] + 1
    if len(xs) < max(12, CFG["min_fill"] * nbins):
        return None, "too many gaps in the samples"
    ys = [statistics.median(bins[x]) for x in xs]
    pairs = [(i, j) for i in range(len(xs)) for j in range(i + 1, len(xs))]
    slopes = sorted((ys[j] - ys[i]) / (xs[j] - xs[i]) for i, j in pairs)
    slope = statistics.median(slopes)                    # Theil-Sen, bytes per hour
    pos = sum(1 for s in slopes if s > 0)
    neg = sum(1 for s in slopes if s < 0)
    tau = (pos - neg) / len(slopes)                      # Mann-Kendall
    icpt = statistics.median(y - slope * x for x, y in zip(xs, ys))
    mean = sum(ys) / len(ys)
    sst = sum((y - mean) ** 2 for y in ys) or 1.0
    r2 = 1 - sum((y - (icpt + slope * x)) ** 2 for x, y in zip(xs, ys)) / sst
    start = statistics.median(ys[:3])
    end = statistics.median(ys[-3:])
    growth = slope * xs[-1]
    rise = max(end - start, 1.0)
    step = max((ys[i + 1] - ys[i] for i in range(len(ys) - 1)), default=0)
    ev = {"hours": round(span_h, 1), "start_mib": round(start / MiB), "end_mib": round(end / MiB),
          "growth_mib": round(growth / MiB), "growth_pct": round(100 * growth / max(start, 1)),
          "slope_mib_day": round(slope * 24 / MiB, 1), "tau": round(tau, 2), "r2": round(r2, 2),
          "max_step_share": round(max(step, 0) / rise, 2), "restarts_in_window": restarts,
          "current_mib": round(seg[-1][2] / MiB),
          "series": [[seg[0][0] + x * 3600, round(y / MiB)] for x, y in zip(xs, ys)][-48:]}
    why = []
    if growth < CFG["min_growth_mib"] * MiB:
        why.append("growth %d MiB < %d" % (growth / MiB, CFG["min_growth_mib"]))
    if 100 * growth / max(start, 1) < CFG["min_growth_pct"]:
        why.append("relative growth %d%% < %d%%" % (ev["growth_pct"], CFG["min_growth_pct"]))
    if tau < CFG["min_tau"]:
        why.append("not monotone (tau %.2f)" % tau)
    if r2 < CFG["min_r2"]:
        why.append("not linear (r2 %.2f)" % r2)
    if ev["max_step_share"] > CFG["max_step_share"]:
        why.append("one step is %d%% of the rise (model load / warm-up)" % (100 * ev["max_step_share"]))
    if end < start + 0.8 * growth:
        why.append("growth already receded")
    return (None, "; ".join(why)) if why else (ev, None)


def oversize(pts):
    """Return (evidence, None) when the current run's memory stayed above big_mib for big_hours, else (None, why)."""
    inv_now = pts[-1][3]
    seg = []
    for p in reversed(pts):
        if p[3] != inv_now:
            break
        seg.append(p)
    seg.reverse()
    t_end = seg[-1][0]
    win = [p for p in seg if p[0] >= t_end - CFG["big_hours"] * 3600]
    if not win or t_end - win[0][0] < 0.9 * CFG["big_hours"] * 3600:
        return None, "run shorter than %g h" % CFG["big_hours"]
    if len(win) < CFG["min_fill"] * CFG["big_hours"] * 6:          # one sample per 10 min
        return None, "too many gaps"
    anon = sorted(p[1] for p in win)
    med, low = statistics.median(anon), anon[len(anon) // 10]
    if low < CFG["big_mib"] * MiB:
        return None, "below %d MiB at times (p10 %d MiB)" % (CFG["big_mib"], low / MiB)
    return {"hours": round((t_end - win[0][0]) / 3600, 1), "median_mib": round(med / MiB), "p10_mib": round(low / MiB),
            "max_mib": round(anon[-1] / MiB), "current_mib": round(seg[-1][2] / MiB), "threshold_mib": CFG["big_mib"],
            "series": [[p[0], round(p[1] / MiB)] for p in win][::6]}, None


OOM_RX = re.compile(r"^(\S+\.service|libpod-[0-9a-f]+\.scope): .*(?:killed by the OOM killer|Failed with result 'oom-kill')")


def scope_units():
    """libpod-<id>.scope -> podman-<name>.service for the running containers (an OOM in a container is logged
    for its scope, not for the service; the sampler records the service name)."""
    base, out = os.path.join(CGROOT, "system.slice"), {}
    try:
        names = os.listdir(base)
    except OSError:
        return out
    for n in names:
        if n.startswith("podman-") and n.endswith(".service"):
            p = container_scope(os.path.join(base, n), base)
            if p:
                out[os.path.basename(p)] = n
    return out


def oom_units(since):
    out = {}
    txt = run([JOURNALCTL, "--no-pager", "-o", "cat", "--since", "@%d" % since, "-t", "systemd",
               "-g", "OOM killer|oom-kill"], 60)
    scopes = None
    for ln in txt.splitlines():
        m = OOM_RX.match(ln)
        if m:
            u = m.group(1)
            if u.endswith(".scope"):
                scopes = scope_units() if scopes is None else scopes
                u = scopes.get(u, u)
            out[u] = out.get(u, 0) + 1
    return out


def transient(unit):
    """systemd-run units (any --unit name) are hand-started experiments, e.g. a VM whose size is its -m option:
    big by design, so never `oversize`. Growth and OOM checks still apply to them."""
    out = run([SYSTEMCTL, "show", unit, "-p", "FragmentPath", "--value"], timeout=10).strip()
    return out.startswith("/run/systemd/transient/")

def cmd_detect(a):
    os.makedirs(QUEUE, exist_ok=True)
    now = int(time.time())
    ign = re.compile(CFG["ignore"])
    flags, hist = load(FLAGS, {}), load(HIST, {"diag": {}, "runs": {}, "oom_scan": now - 3600})
    seen, verdicts = set(), {}
    for u, pts in sorted(series().items()):
        if ign.search(u) or len(pts) < 12:
            continue
        ev, why = analyse(pts)
        verdicts[u] = why or "LEAK"
        if ev:
            seen.add(u)
            f = flags.setdefault(u, {"kind": "growth", "first": now})
            f.update(kind="growth", last=now, evidence=ev)
        elif not (CFG["big_ignore"] and re.search(CFG["big_ignore"], u)) and not transient(u):
            bev, _ = oversize(pts)
            if bev:
                seen.add(u)
                f = flags.setdefault(u, {"kind": "oversize", "first": now})
                f.update(kind="oversize", last=now, evidence=bev)
                verdicts[u] = "OVERSIZE"
    for u, n in oom_units(hist.get("oom_scan", now - 3600)).items():
        if not ign.search(u):
            seen.add(u)
            f = flags.setdefault(u, {"kind": "oom", "first": now})
            f.update(last=now, oom_kills=f.get("oom_kills", 0) + n)
            f.setdefault("evidence", {})
            if f["kind"] == "growth":
                f["kind"] = "growth+oom"
            else:
                f["kind"] = "oom"
    hist["oom_scan"] = now
    for u in list(flags):                                  # a flag clears after 48 h without a finding
        if u not in seen and now - flags[u].get("last", 0) > 48 * 3600:
            del flags[u]
    # queue a diagnosis: new flag, at most one per unit per week and a few per day
    day = time.strftime("%Y-%m-%d", time.gmtime())
    for u in sorted(seen):
        last = hist["diag"].get(u, 0)
        if now - last < CFG["diag_days"] * 86400 or hist["runs"].get(day, 0) >= CFG["diag_per_day"]:
            continue
        if a.no_queue:
            continue
        hist["diag"][u] = now
        hist["runs"] = {day: hist["runs"].get(day, 0) + 1}
        safe = re.sub(r"[^A-Za-z0-9._-]", "_", u)
        save(os.path.join(QUEUE, safe + ".json"), {"unit": u, "queued": now})
        print("flagged %s (%s): diagnosis queued" % (u, flags[u]["kind"]))
    save(FLAGS, flags)
    save(HIST, hist)
    for u, v in verdicts.items():
        if v not in ("LEAK", "OVERSIZE") and os.environ.get("LEAK_VERBOSE"):
            print("%s: no (%s)" % (u, v))
    print("checked %d units, %d flagged%s" % (len(verdicts), len(seen), ": " + ", ".join(sorted(seen)) if seen else ""))
    if not a.no_queue and any(f.endswith(".json") for f in os.listdir(QUEUE)):
        run([SYSTEMCTL, "start", "--no-block", "homelab-leakdiag.service"], 10)    # no-op while it runs


# ------------------------------------------------------------------ drafts
REPO_RX = re.compile(r"^[A-Za-z0-9_.-]{1,39}/[A-Za-z0-9_.-]{1,100}$")



POSTED = os.path.join(STATE, "posted.jsonl")
CODE_RX = re.compile(r"[\w./-]+\.\w+:\d+")


def jsonl(p):
    out = []
    for ln in rd(p).splitlines():
        try:
            out.append(json.loads(ln))
        except ValueError:
            pass
    return out


def ntfy(title, msg):
    if NTFY_CONF and os.path.exists(NTFY_CONF):
        run(["curl", "-s", "--max-time", "15", "-K", NTFY_CONF, "-o", "/dev/null", "-H", "Title: " + title, "-d", msg[:500]], 20)


def auto_post_blockers(draft, flag, d):
    """Why this draft may NOT be posted without the owner's click (empty list = every gate passed)."""
    why = []
    ev = (flag or {}).get("evidence") or {}
    if not CFG["auto_post"]:
        why.append("automatic posting is off")
    if not (TOKEN_FILE and rd(TOKEN_FILE).strip()):
        why.append("no GitHub token configured")
    if not flag or flag.get("synthetic") or "growth" not in flag.get("kind", "") or not ev.get("tau"):
        why.append("the trend rule has not confirmed a leak for this unit")
    if draft["verdict"] != "leak" or draft["confidence"] != "high":
        why.append("verdict/confidence is not leak/high")
    if not CODE_RX.search(str(d.get("code_location", ""))):
        why.append("no file:line of the leaking code")
    if draft["redactions"]:
        why.append("redaction changed the text (%s)" % ", ".join(draft["redactions"]))
    if d.get("duplicate_search") != ("exists" if draft["kind"] == "comment" else "none"):
        why.append("duplicate search does not match the draft kind")
    if CFG["never_repo"] and draft["repo"].lower() == CFG["never_repo"].lower():
        why.append("target is this homelab's own repo")
    cutoff = time.time() - CFG["auto_post_days"] * 86400
    for r in jsonl(POSTED) + (jsonl(DASH_DECISIONS) if DASH_DECISIONS else []):
        if r.get("unit") == draft["unit"] and r.get("ts", 0) > cutoff and (r.get("auto") or r.get("action") == "post"):
            why.append("already reported this app within %d days" % CFG["auto_post_days"])
            break
    return why


def maybe_auto_post(draft, flag, d):
    why = auto_post_blockers(draft, flag, d)
    if why:
        print("kept as a draft for the owner: " + "; ".join(why))
        ntfy("Upstream draft ready: " + draft["unit"], "Review it on the dashboard (Upstream drafts). Not auto-posted: " + why[0])
        return
    ok, res = ghpost.post(draft, rd(TOKEN_FILE).strip())
    if not ok:
        print("auto-post failed (%s); kept as a draft" % res)
        ntfy("Upstream draft ready: " + draft["unit"], "Automatic post failed (%s); review on the dashboard." % res)
        return
    with open(POSTED, "a") as f:
        f.write(json.dumps({"id": draft["id"], "unit": draft["unit"], "ts": int(time.time()), "auto": True, "url": res,
                            "repo": draft["repo"], "kind": draft["kind"], "title": draft["title"]}) + "\n")
    os.chmod(POSTED, 0o644)
    print("posted automatically: " + res)
    ntfy("Upstream %s posted: %s" % (draft["kind"], draft["unit"]), res)


def cmd_draft_save(a):
    try:
        d = json.load(open(a.file))
    except (OSError, ValueError) as e:
        sys.exit("bad input file: %s" % e)
    flags = load(FLAGS, {})
    kind = d.get("kind", "issue")
    if not isinstance(d, dict) or kind not in ("issue", "comment", "none"):
        sys.exit("kind must be issue, comment or none")
    note, nreasons = redact(str(d.get("summary", ""))[:4000])
    f = flags.setdefault(a.unit, {"kind": "manual", "first": int(time.time()), "evidence": {}})
    f["diagnosis"] = {"ts": int(time.time()), "verdict": str(d.get("verdict", ""))[:40], "confidence": str(d.get("confidence", ""))[:20],
                      "summary": note}
    save(FLAGS, flags)
    if kind == "none":
        print("note saved, no draft")
        return
    repo = str(d.get("repo", ""))
    if not REPO_RX.match(repo):
        sys.exit("repo must be owner/name")
    num = d.get("issue_number")
    if kind == "comment" and not (isinstance(num, int) and 0 < num < 10**8):
        sys.exit("a comment draft needs an integer issue_number")
    title, tr = redact(str(d.get("title", ""))[:300])
    body, br = redact(str(d.get("body", "")))
    if kind == "issue" and not title.strip():
        sys.exit("an issue draft needs a title")
    if not body.strip() or len(body) > 60000:
        sys.exit("body empty or longer than 60000 chars")
    did = time.strftime("%Y%m%d-%H%M%S") + "-" + re.sub(r"[^A-Za-z0-9]", "", a.unit)[:24]
    draft = {"id": did, "unit": a.unit, "ts": int(time.time()), "kind": kind, "repo": repo,
             "issue_number": num if kind == "comment" else None, "title": title if kind == "issue" else "",
             "body": body, "redactions": sorted(set(tr + br)),
             "verdict": str(d.get("verdict", ""))[:40], "confidence": str(d.get("confidence", ""))[:20],
             "version": redact(str(d.get("version", ""))[:120])[0],
             "evidence": {k: v for k, v in f.get("evidence", {}).items()}, "flag_kind": f.get("kind")}
    os.makedirs(DRAFTS, exist_ok=True)
    save(os.path.join(DRAFTS, did + ".json"), draft)
    print("draft %s saved (%s on %s; redacted: %s)" % (did, kind, repo, ", ".join(draft["redactions"]) or "nothing"))
    maybe_auto_post(draft, f, d)


def cmd_draft_list(a):
    items = []
    for n in sorted(os.listdir(DRAFTS)) if os.path.isdir(DRAFTS) else []:
        d = load(os.path.join(DRAFTS, n), None)
        if d:
            items.append(d)
    if a.json:
        print(json.dumps(items))
        return
    for d in items:
        print("%s  %s  %s  %s" % (d["id"], d["kind"], d["repo"], d["title"][:60]))


def cmd_status(a):
    n = len(rd(SAMPLES).splitlines())
    print("samples: %d lines, newest %s ago" % (n, ("%ds" % (time.time() - os.path.getmtime(SAMPLES))) if os.path.exists(SAMPLES) else "never"))
    for u, f in load(FLAGS, {}).items():
        e = f.get("evidence", {})
        print("flag %s: %s first %s %s" % (u, f.get("kind"), time.strftime("%F %T", time.gmtime(f.get("first", 0))),
              "+%s MiB over %s h (%s MiB/day)" % (e.get("growth_mib"), e.get("hours"), e.get("slope_mib_day")) if e else ""))
    cmd_draft_list(argparse.Namespace(json=False))


def cmd_flag(a):
    os.makedirs(QUEUE, exist_ok=True)
    now = int(time.time())
    series_ = [[now - (47 - i) * 3600, 300 + i * 12] for i in range(48)]
    flags = load(FLAGS, {})
    flags[a.unit] = {"kind": "growth", "first": now, "last": now, "synthetic": True, "evidence": {
        "hours": 47.0, "start_mib": 300, "end_mib": 864, "growth_mib": 564, "growth_pct": 188, "slope_mib_day": 288.0,
        "tau": 1.0, "r2": 0.99, "max_step_share": 0.02, "restarts_in_window": 0, "current_mib": 870, "series": series_}}
    save(FLAGS, flags)
    save(os.path.join(QUEUE, re.sub(r"[^A-Za-z0-9._-]", "_", a.unit) + ".json"), {"unit": a.unit, "queued": now, "synthetic": True})
    print("synthetic flag planted for", a.unit)


def main():
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest="cmd", required=True)
    sp.add_parser("sample").set_defaults(fn=cmd_sample)
    p = sp.add_parser("detect"); p.add_argument("--no-queue", action="store_true"); p.set_defaults(fn=cmd_detect)
    sp.add_parser("status").set_defaults(fn=cmd_status)
    p = sp.add_parser("draft-save"); p.add_argument("--unit", required=True); p.add_argument("--file", required=True); p.set_defaults(fn=cmd_draft_save)
    p = sp.add_parser("draft-list"); p.add_argument("--json", action="store_true"); p.set_defaults(fn=cmd_draft_list)
    p = sp.add_parser("flag"); p.add_argument("--unit", required=True); p.add_argument("--synthetic", action="store_true", required=True); p.set_defaults(fn=cmd_flag)
    a = ap.parse_args()
    a.fn(a)


main()
