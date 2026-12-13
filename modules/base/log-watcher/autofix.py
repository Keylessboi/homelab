#!/usr/bin/env python3
"""homelab-autofix: let headless Claude diagnose and fix one log-watcher issue (runs as the repo user).

  homelab-autofix                         process the queue the log watcher filled (systemd oneshot)
  homelab-autofix --id ID --unit U --text T [--no-push] [--force] [--model M]
                                          run one issue by hand (a complaint with that id must exist)

Guards: one run at a time (flock), max runs per day, a fingerprint is given up on after N failed
attempts, a hard timeout per run, issues from the auto-fix / watcher units themselves are skipped.
Each run uses a fresh git worktree of the clone and removes it afterwards. The Claude transcript
is summarized into the journal of this unit. See docs/log-watcher.md.
"""
import argparse
import fcntl
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import threading
import time

STATE_DIR = os.environ.get("AF_STATE_DIR", "/var/lib/homelab-autofix")
REPO = os.environ.get("AF_REPO", "/etc/nixos/homelab")
BRANCH = os.environ.get("AF_BRANCH", "master")
MAX_RUNS = int(os.environ.get("AF_MAX_RUNS_PER_DAY", "6"))
MAX_FAILS = int(os.environ.get("AF_MAX_FAILS", "2"))
TIMEOUT = int(os.environ.get("AF_TIMEOUT_MIN", "20")) * 60
MODEL = os.environ.get("AF_MODEL", "")      # empty: the backend default
PROMPT = os.environ.get("AF_PROMPT", "autofix-prompt.md")
AGENT = os.environ.get("AF_AGENT", "homelab-agent-run")   # backend wrapper, modules/base/agent.nix
CLI = shlex.split(os.environ.get("AF_CLI", "sudo -n homelab-complaints"))   # root-only CLI
NO_AUTOFIX_RE = re.compile(os.environ.get("AF_NO_AUTOFIX_RE", r"homelab-autofix|homelab-log-watcher"))
QUEUE = os.path.join(STATE_DIR, "queue")
STATE_FILE = os.path.join(STATE_DIR, "state.json")
GIT_ID = ["-c", "user.name=Keylessboi", "-c", "user.email=Keylessboi@users.noreply.github.com"]

SECRET = re.compile(r"(?i)((?:pass(?:word|wd)?|secret|token|api[_-]?key|apikey|auth(?:orization)?|cookie|credential)"
                    r"[\"']?\s*[:=]\s*[\"']?)[^\s\"',;&}]+|\b(?=[A-Za-z0-9+_=]*\d)[A-Za-z0-9+_=]{32,}\b|(?i:bearer)\s+\S+")


def log(msg):
    print(msg, flush=True)


def scrub(s):
    return SECRET.sub(lambda m: (m.group(1) or "") + "<redacted>", s)


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)


def load_state():
    try:
        return json.load(open(STATE_FILE))
    except (OSError, ValueError):
        return {}


def save_state(st):
    tmp = STATE_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.rename(tmp, STATE_FILE)


def complaint(cid):
    r = sh(CLI + ["list", "--json"])
    for ln in r.stdout.splitlines():
        try:
            c = json.loads(ln)
        except ValueError:
            continue
        if c.get("id") == cid:
            return c
    return None


def note(cid, text):
    r = sh(CLI + ["note", cid, text[:3500]])
    if r.returncode != 0:
        log("note failed: " + r.stderr.strip()[:200])


def git(*args, cwd=REPO):
    return sh(["git"] + list(args), cwd=cwd)


def summarize(ev, out):
    """Turn one stream-json event into a journal line; collects the final result in out."""
    t = ev.get("type")
    if t == "assistant":
        for b in ev.get("message", {}).get("content", []):
            if b.get("type") == "text" and b.get("text", "").strip():
                log("claude: " + scrub(b["text"].strip())[:600].replace("\n", " | "))
            elif b.get("type") == "tool_use":
                i = b.get("input", {})
                arg = i.get("command") or i.get("file_path") or i.get("pattern") or i.get("path") or ""
                log("tool %s: %s" % (b.get("name"), scrub(str(arg))[:240].replace("\n", " ; ")))
    elif t == "result":
        out["result"] = ev
        log("claude result: %s, turns=%s, cost=$%s, %.0fs" % (
            ev.get("subtype"), ev.get("num_turns"), ev.get("total_cost_usd"), (ev.get("duration_ms") or 0) / 1000))
        log("claude final: " + scrub(str(ev.get("result", "")))[:1500].replace("\n", " | "))


def run_claude(prompt, wt, no_push, model):
    pf = os.path.join(STATE_DIR, "prompt-%d.md" % os.getpid())
    with open(pf, "w") as f:
        f.write(prompt)
    cmd = [AGENT, "--prompt-file", pf, "--cwd", wt, "--max-minutes", str(max(1, TIMEOUT // 60))]
    if model:
        cmd += ["--model", model]
    if no_push:
        cmd += ["--no-push"]
    p = subprocess.Popen(cmd, cwd=wt, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         text=True, errors="replace", start_new_session=True)
    timed_out = []

    def kill():
        timed_out.append(1)
        try:
            os.killpg(p.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass

    timer = threading.Timer(TIMEOUT, kill)
    timer.start()
    out = {}
    for ln in p.stdout:
        ln = ln.rstrip("\n")
        try:
            summarize(json.loads(ln), out)
        except ValueError:
            if ln.strip():
                log("agent: " + scrub(ln)[:300])
    rc = p.wait()
    timer.cancel()
    try:
        os.unlink(pf)
    except OSError:
        pass
    if timed_out:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    return rc, bool(timed_out), out.get("result")


def attempt(issue, no_push, force, model):
    cid, fp = issue["id"], issue.get("fp") or issue["id"]
    unit = issue.get("unit", "")
    st = load_state()
    day = time.strftime("%Y-%m-%d", time.gmtime())
    if NO_AUTOFIX_RE.search(unit):
        log("%s: issue from %s itself, skipped (no loops)" % (cid, unit))
        return "skipped"
    c = complaint(cid)
    if c is None:
        log("%s: no such complaint" % cid)
        return "skipped"
    if c.get("status") != "open":
        log("%s: already %s, skipped" % (cid, c.get("status")))
        return "skipped"
    if not force:
        if st.get("runs", {}).get(day, 0) >= MAX_RUNS:
            log("%s: daily cap of %d auto-fix runs reached; left open" % (cid, MAX_RUNS))
            return "capped"
        if st.get("fails", {}).get(fp, 0) >= MAX_FAILS:
            log("%s: fingerprint %s failed %d times already; left open" % (cid, fp, MAX_FAILS))
            if not st.setdefault("gaveup", {}).get(fp):
                note(cid, "Auto-fix gave up on this problem after %d failed attempts; it needs a human or an "
                          "interactive Claude session." % MAX_FAILS)
                st["gaveup"][fp] = True
                save_state(st)
            return "gaveup"
        st["runs"] = {day: st.get("runs", {}).get(day, 0) + 1}      # keeps only today
        save_state(st)

    wt = os.path.join(STATE_DIR, "wt-" + re.sub(r"[^A-Za-z0-9._-]", "_", cid))
    branch = "autofix/" + re.sub(r"[^A-Za-z0-9._-]", "_", cid)
    fetch = git("fetch", "--quiet", "origin", BRANCH)
    if fetch.returncode != 0:
        log("git fetch failed: " + scrub(fetch.stderr)[:300])
        return "error"
    git("worktree", "prune")
    if os.path.exists(wt):
        git("worktree", "remove", "--force", wt)
    r = git("worktree", "add", "--detach", wt, "origin/" + BRANCH)
    if r.returncode != 0:
        log("worktree add failed: " + scrub(r.stderr)[:300])
        return "error"
    base = git("rev-parse", "HEAD", cwd=wt).stdout.strip()
    push_policy = (
        "THIS IS A TEST RUN: do not push, and do not change anything outside this worktree except what is "
        "needed to diagnose. Diagnose only; describe the fix you would make in the note." if no_push else
        "Commit in this worktree on a branch (`git switch -c %s`), with `git %s commit`, a clear message "
        "that does not contain secrets, ending with the trailer `Doctor: D-YYYYMMDD-N` (add or update that entry in docs/doctor.md in the same commit; `Doctor: none` only if nothing is fixed) and the line `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. "
        "Then `git fetch origin %s && git rebase origin/%s` if needed and push with "
        "`git push origin HEAD:%s` (the clone's deploy key is configured; never force). If the push is rejected "
        "because master moved, rebase once and retry." % (branch, " ".join(GIT_ID), BRANCH, BRANCH, BRANCH))
    tpl = open(PROMPT).read()
    prompt = (tpl.replace("@ID@", cid).replace("@UNIT@", unit).replace("@KIND@", issue.get("kind", "log"))
              .replace("@FP@", fp).replace("@WORKTREE@", wt).replace("@PUSH_POLICY@", push_policy)
              .replace("@CLI@", " ".join(CLI[:1] + [x for x in CLI[1:] if x != "-n"]))
              .replace("@TEXT@", c.get("text", "")))
    log("== auto-fix run for %s (%s, %s) model=%s no_push=%s" % (cid, unit, issue.get("kind"), model or "default", no_push))
    rc, timed_out, res = run_claude(prompt, wt, no_push, model)
    log("agent exit=%s timed_out=%s" % (rc, timed_out))

    # what is left behind
    head = git("rev-parse", "HEAD", cwd=wt).stdout.strip()
    br = git("branch", "--show-current", cwd=wt).stdout.strip()
    pending = git("log", "--oneline", "origin/%s..HEAD" % BRANCH, cwd=wt).stdout.strip()
    dirty = git("status", "--porcelain", cwd=wt).stdout.strip()
    git("fetch", "--quiet", "origin", BRANCH)
    unpushed = git("log", "--oneline", "origin/%s..HEAD" % BRANCH, cwd=wt).stdout.strip()
    if unpushed:
        if not br:
            git("branch", branch, head, cwd=wt)
            br = branch
        log("unpushed commits kept on branch %s in %s:\n%s" % (br, REPO, unpushed))
    if dirty:
        log("uncommitted changes in the worktree were discarded:\n" + dirty[:600])
    git("worktree", "remove", "--force", wt)
    git("worktree", "prune")
    if head != base and not unpushed and br and br != BRANCH:
        git("branch", "-D", br)       # pushed: the local branch is only a pointer to a commit on master

    after = complaint(cid) or {}
    closed = after.get("status") in ("resolved", "wontfix")
    st = load_state()
    if closed:
        st.setdefault("fails", {}).pop(fp, None)
        save_state(st)
        log("%s: %s by Claude" % (cid, after.get("status")))
        return "fixed"
    if not no_push:
        fails = st.setdefault("fails", {})
        fails[fp] = fails.get(fp, 0) + 1
        save_state(st)
    msg = "Auto-fix finished without closing this issue (left open for a human or a retry)"
    if timed_out:
        msg += " (timed out after %d min)" % (TIMEOUT // 60)
    elif rc != 0:
        msg += " (agent exit %s)" % rc
    if not (after.get("notes") or []):
        final = scrub(str((res or {}).get("result", ""))).strip()
        msg += ". " + (final[:1500] if final else "No diagnosis was recorded.")
    if unpushed:
        msg += " Unpushed commits are on branch %s in the clone." % br
    note(cid, msg)
    return "open"


def process_queue(args):
    done = 0
    while True:
        items = sorted(f for f in os.listdir(QUEUE) if f.endswith(".json")) if os.path.isdir(QUEUE) else []
        if not items:
            break
        f = os.path.join(QUEUE, items[0])
        try:
            issue = json.load(open(f))
        except (OSError, ValueError):
            os.unlink(f)
            continue
        os.unlink(f)
        res = attempt(issue, False, False, args.model)
        done += 1
        if res == "capped":
            for g in items[1:]:                 # nothing more today: leave the issues open, drop the queue
                try:
                    os.unlink(os.path.join(QUEUE, g))
                except OSError:
                    pass
            break
    log("queue done: %d processed" % done)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--id")
    ap.add_argument("--unit", default="manual")
    ap.add_argument("--kind", default="log")
    ap.add_argument("--no-push", action="store_true", help="diagnose only; push is denied and the prompt says so")
    ap.add_argument("--force", action="store_true", help="ignore the daily cap and the failure limit")
    ap.add_argument("--model", default=MODEL, help="override the backend model (claude backend)")
    args = ap.parse_args()
    os.makedirs(QUEUE, exist_ok=True)
    lock = open(os.path.join(STATE_DIR, "lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("another auto-fix run is active; the queue is picked up by it or by the next start")
        return
    if args.id:
        log("result: " + attempt({"id": args.id, "unit": args.unit, "kind": args.kind}, args.no_push, args.force, args.model))
    else:
        process_queue(args)


main()
