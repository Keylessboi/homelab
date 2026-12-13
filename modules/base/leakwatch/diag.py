#!/usr/bin/env python3
"""homelab-leakdiag: let the server agent diagnose one flagged memory leak and write a REDACTED upstream draft.

Started by `homelab-leakwatch detect` (queue in /var/lib/homelab-leakwatch/queue); one run at a time. Same
pattern as homelab-autofix: fresh git worktree of the clone, homelab-agent-run (backend: modules/base/agent.nix),
hard timeout, transcript summarized into the journal. The agent saves its result ONLY through
`sudo homelab-leakwatch draft-save` (deterministic redaction, auto-post gates), never to GitHub itself.
Skipped (queue kept) while the owner is gaming. See docs/leakwatch.md.
"""
import fcntl
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import threading

STATE = os.environ.get("LD_STATE", "/var/lib/homelab-leakdiag")
LEAK = os.environ.get("LD_LEAK_STATE", "/var/lib/homelab-leakwatch")
REPO = os.environ.get("LD_REPO", "/etc/nixos/homelab")
BRANCH = "master"
TIMEOUT = int(os.environ.get("LD_TIMEOUT_MIN", "45")) * 60
PROMPT = os.environ.get("LD_PROMPT", "diag-prompt.md")
AGENT = os.environ.get("LD_AGENT", "homelab-agent-run")
GAMING = shlex.split(os.environ.get("LD_GAMING_CMD", "homelab-gaming-mode status"))
WINDOW = shlex.split(os.environ.get("LD_WINDOW_CMD", "homelab-maintenance-window"))
GIT_ID = ["-c", "user.name=Keylessboi", "-c", "user.email=Keylessboi@users.noreply.github.com"]
SECRET = re.compile(r"(?i)((?:pass(?:word|wd)?|secret|token|api[_-]?key|authorization|cookie)[\"']?\s*[:=]\s*[\"']?)[^\s\"',;&}]+")


def log(m):
    print(m, flush=True)


def sh(cmd, **kw):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)
    except OSError as e:
        return subprocess.CompletedProcess(cmd, 127, "", str(e))


def gaming():
    r = sh(GAMING, timeout=20)
    try:
        j = json.loads(r.stdout)
        if j.get("active") or j.get("gaming_mode"):
            return True
    except ValueError:
        pass
    return "WolfSteam_" in sh(["podman", "ps", "--format", "{{.Names}}"], timeout=20).stdout


def git(*a, cwd=REPO):
    return sh(["git"] + list(a), cwd=cwd)


def summarize(ev):
    if ev.get("type") == "assistant":
        for b in ev.get("message", {}).get("content", []):
            if b.get("type") == "text" and b["text"].strip():
                log("agent: " + SECRET.sub(r"\1<redacted>", b["text"].strip())[:500].replace("\n", " | "))
            elif b.get("type") == "tool_use":
                i = b.get("input", {})
                log("tool %s: %s" % (b.get("name"), SECRET.sub(r"\1<redacted>", str(i.get("command") or i.get("file_path") or i.get("pattern") or ""))[:200].replace("\n", " ; ")))
    elif ev.get("type") == "result":
        log("result: %s turns=%s cost=$%s" % (ev.get("subtype"), ev.get("num_turns"), ev.get("total_cost_usd")))


def attempt(item):
    unit = item["unit"]
    flag = {}
    try:
        flag = json.load(open(os.path.join(LEAK, "flags.json"))).get(unit, {})
    except (OSError, ValueError):
        pass
    in_window = sh(WINDOW + ["--quiet"]).returncode == 0
    tag = re.sub(r"[^A-Za-z0-9._-]", "_", unit)
    wt = os.path.join(STATE, "wt-" + tag)
    if sh(["git", "fetch", "--quiet", "origin", BRANCH], cwd=REPO).returncode != 0:
        log("git fetch failed")
        return False
    git("worktree", "prune")
    if os.path.exists(wt):
        git("worktree", "remove", "--force", wt)
    if git("worktree", "add", "--detach", wt, "origin/" + BRANCH).returncode != 0:
        log("worktree add failed")
        return False
    base = git("rev-parse", "HEAD", cwd=wt).stdout.strip()
    out = os.path.join(STATE, "out-" + tag)
    os.makedirs(out, exist_ok=True)
    branch = "leakdiag/" + tag
    push = ("Commit in this worktree on a branch (`git switch -c %s`), with `git %s commit`, a clear message without secrets, "
            "ending with the trailer `Doctor: D-YYYYMMDD-N` (add or update that entry in docs/doctor.md in the same commit; `Doctor: none` only if nothing is fixed) and the line `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`; then `git fetch origin %s && git rebase "
            "origin/%s` if needed and `git push origin HEAD:%s` (deploy key configured; never force)." % (branch, " ".join(GIT_ID), BRANCH, BRANCH, BRANCH))
    tpl = open(PROMPT).read()
    ev = dict(flag.get("evidence") or {})
    ev["series"] = "(%d hourly points, MiB) %s" % (len(ev.get("series", [])), [p[1] for p in ev.get("series", [])])
    prompt = (tpl.replace("@UNIT@", unit).replace("@FLAG@", flag.get("kind", "?")).replace("@EVIDENCE@", json.dumps(ev, indent=1))
              .replace("@OOM@", str(flag.get("oom_kills", 0))).replace("@WORKTREE@", wt).replace("@OUT@", out)
              .replace("@PUSH_POLICY@", push).replace("@SYNTHETIC@", "YES, a drill: nothing is real, never restart or push" if item.get("synthetic") else "no")
              .replace("@IN_WINDOW@", "INSIDE the nightly maintenance window (restarts and temporary profiling allowed, still never while the owner is gaming)"
                       if in_window else "OUTSIDE the maintenance window: diagnosis that needs NO restart only; propose profiling or restarts through the git flow for the next window"))
    pf = os.path.join(STATE, "prompt-%d.md" % os.getpid())
    open(pf, "w").write(prompt)
    log("== leak diagnosis for %s (%s) in_window=%s" % (unit, flag.get("kind"), in_window))
    cmd = [AGENT, "--prompt-file", pf, "--cwd", wt, "--max-minutes", str(TIMEOUT // 60)]
    if item.get("synthetic"):
        cmd += ["--no-push"]
    p = subprocess.Popen(cmd, cwd=wt, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                         errors="replace", start_new_session=True)
    t = threading.Timer(TIMEOUT, lambda: os.killpg(p.pid, signal.SIGTERM))
    t.start()
    for ln in p.stdout:
        try:
            summarize(json.loads(ln))
        except ValueError:
            if ln.strip():
                log("agent: " + SECRET.sub(r"\1<redacted>", ln.strip())[:300])
    rc = p.wait()
    t.cancel()
    os.unlink(pf)
    head = git("rev-parse", "HEAD", cwd=wt).stdout.strip()
    git("fetch", "--quiet", "origin", BRANCH)
    unpushed = git("log", "--oneline", "origin/%s..HEAD" % BRANCH, cwd=wt).stdout.strip()
    if unpushed:
        git("branch", "-f", branch, head, cwd=wt)
        log("unpushed commits kept on branch %s:\n%s" % (branch, unpushed))
    git("worktree", "remove", "--force", wt)
    git("worktree", "prune")
    log("agent exit=%s" % rc)
    return True


def main():
    os.makedirs(STATE, exist_ok=True)
    lock = open(os.path.join(STATE, "lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("another diagnosis is running")
        return
    q = os.path.join(LEAK, "queue")
    while True:
        items = sorted(f for f in os.listdir(q) if f.endswith(".json")) if os.path.isdir(q) else []
        if not items:
            break
        if gaming():
            log("owner is gaming: %d diagnosis(es) stay queued" % len(items))
            return
        f = os.path.join(q, items[0])
        try:
            item = json.load(open(f))
        except (OSError, ValueError):
            item = None
        try:
            os.unlink(f)
        except OSError:
            pass
        if item and item.get("unit"):
            attempt(item)


main()
