#!/usr/bin/env python3
"""homelab-update-verify: judge a GitOps deploy that contains automatic-update commits, roll back on regressions,
and reboot for a new kernel when that is safe (docs/updates.md).

  homelab-update-verify pre    --from OLD                       baseline before the switch (smoke test, failed units, NRestarts)
  homelab-update-verify post   --from OLD --to NEW              after a switch: wait, smoke again, compare; exit 0 = clean,
                                                                10 = regression, rolled back + reverted + issue filed
  homelab-update-verify failed --from OLD --to NEW --reason R   build/switch failed (GitOps already rolled back): revert + issue
  homelab-update-verify reboot [--force-check]                  reboot into a pending kernel/initrd when all gates pass
  homelab-update-verify tpm                                      only run the TPM2 unlock gate and print the verdict

Common: --dry-run (decide and print, change nothing), --state-dir DIR. Test hooks for `post`: --pre-results F --post-results F
(JSONL smoke results; no smoke test is run, no waiting) and --pre-snapshot F --post-snapshot F.
Regression = a smoke check PASS before and FAIL now (still FAIL on a re-run 2 min later), a unit failed now that was not
before, or a service whose restart counter grew by 3 or more.
"""
import argparse, json, os, re, shutil, subprocess, sys, tempfile, time

STATE = os.environ.get("UPD_STATE", "/var/lib/homelab-updates")
REPO = os.environ.get("UPD_REPO", "/etc/nixos/homelab")
GATE = os.environ.get("UPD_GATE", "homelab-update-gate")
WATCHER = os.environ.get("UPD_WATCHER", "homelab-log-watcher")
ROLLBACK_CMD = os.environ.get("UPD_ROLLBACK_CMD", "nixos-rebuild switch --rollback --no-reexec").split()
REMOTE = os.environ.get("UPD_REMOTE", "git@github.com:Keylessboi/homelab.git")
BRANCH = os.environ.get("UPD_BRANCH", "master")
USER = os.environ.get("UPD_USER", "travis")
SSH_KEY = os.environ.get("UPD_SSH_KEY", "")
AUTOREBOOT = os.environ.get("UPD_AUTOREBOOT", "1") == "1"
CRYPT_DEV = os.environ.get("UPD_CRYPT_DEV", "/dev/disk/by-partlabel/disk-nvme-luks")
TOKEN_PATH = os.environ.get("UPD_TOKEN_PATH", "")          # dir with libcryptsetup-token-systemd-tpm2.so
SMOKE_PATH = os.environ.get("UPD_SMOKE_PATH", "")
SMOKE_WAIT = int(os.environ.get("UPD_SMOKE_WAIT", "180"))
CONFIRM_WAIT = int(os.environ.get("UPD_CONFIRM_WAIT", "120"))
RESTART_DELTA = 3
GOOD_TPM_PCRS = {7}
REBOOT_MIN_GAP = 20 * 3600


def log(msg):
    print("update-verify: " + msg, flush=True)


def run(cmd, **kw):
    kw.setdefault("capture_output", True)
    kw.setdefault("text", True)
    try:
        return subprocess.run(cmd, **kw)
    except (OSError, subprocess.TimeoutExpired) as e:
        return subprocess.CompletedProcess(cmd, 127, "", str(e))


def read(path, default=""):
    try:
        return open(path).read().strip()
    except OSError:
        return default


def write(path, text):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


# --------------------------------------------------------------------------- environment checks
def in_window():
    return run(["homelab-maintenance-window", "--quiet"]).returncode == 0


def gaming():
    s = run(["homelab-gaming-mode", "status"]).stdout
    if re.search(r'"(active|gaming_mode)":\s*true', s):
        return True
    pre = [] if os.geteuid() == 0 else ["sudo", "-n"]
    names = run(pre + ["podman", "ps", "--format", "{{.Names}}"]).stdout.split()
    return any(n.startswith("WolfSteam_") for n in names)


# --------------------------------------------------------------------------- smoke results and snapshots
def read_results(path):
    res = {}
    try:
        for ln in open(path):
            try:
                d = json.loads(ln)
            except ValueError:
                continue
            if d.get("name") and d.get("status"):
                res[d["name"]] = d
    except OSError:
        pass
    return res


def smoke(out):
    """Light scheduled smoke test (same mode and environment as homelab-smoke-scheduled)."""
    env = dict(os.environ, SMOKE_BOOTSTRAPPED="1", SMOKE_REPO_DIR=REPO, PATH=SMOKE_PATH + ":" + os.environ.get("PATH", ""))
    if os.path.exists(out):
        os.remove(out)
    run(["nice", "-n", "19", "ionice", "-c3", os.path.join(REPO, "scripts/smoke-test.sh"), "--scheduled", "--no-color",
         "--results", out, "--report", os.path.join(STATE, "smoke-last.md")], env=env, timeout=1500)
    return read_results(out)


def snapshot():
    failed = sorted(l.split()[0] for l in run(["systemctl", "--failed", "--no-legend", "--plain"]).stdout.splitlines() if l.strip())
    restarts, cur = {}, None
    for l in run(["systemctl", "show", "*.service", "-p", "Id", "-p", "NRestarts"]).stdout.splitlines():
        if l.startswith("Id="):
            cur = l[3:]
        elif l.startswith("NRestarts=") and cur:
            try:
                restarts[cur] = int(l[10:])
            except ValueError:
                pass
    return {"ts": int(time.time()), "failed": failed, "restarts": restarts,
            "system": os.path.realpath("/run/current-system")}


def regressions(pre, post, confirm, pre_snap, post_snap):
    """Pure decision. pre/post/confirm: name -> result dict. Returns a list of human-readable regressions."""
    out = []
    for name, r in sorted(post.items()):
        if r["status"] != "FAIL":
            continue
        if pre.get(name, {}).get("status") != "PASS":
            continue                                   # was already bad (or did not exist): not caused by the update
        if confirm is not None and confirm.get(name, {}).get("status") == "PASS":
            continue                                   # transient: fine on the re-run
        out.append("smoke check %s: PASS before, FAIL now (%s)" % (name, r.get("detail", "")[:160]))
    new_failed = sorted(set(post_snap.get("failed", [])) - set(pre_snap.get("failed", [])))
    for u in new_failed:
        out.append("unit %s failed (was not failed before)" % u)
    for u, n in sorted(post_snap.get("restarts", {}).items()):
        d = n - pre_snap.get("restarts", {}).get(u, 0)
        if d >= RESTART_DELTA:
            out.append("unit %s restarted %d times since the switch" % (u, d))
    return out


# --------------------------------------------------------------------------- git: update commits, revert, push
def update_commits(frm, to):
    r = run([GATE, "list", frm, to])
    return [h for h in r.stdout.split() if re.fullmatch(r"[0-9a-f]{40,64}", h)]


def as_user(cmd):
    if os.geteuid() == 0 and USER:
        home = os.path.expanduser("~" + USER)
        return ["runuser", "-u", USER, "--", "env", "HOME=" + home] + cmd
    return cmd


def git_env():
    env = dict(os.environ)
    if SSH_KEY:
        env["GIT_SSH_COMMAND"] = "ssh -i %s -o IdentitiesOnly=yes -o UserKnownHostsFile=%s" % (
            SSH_KEY, os.environ.get("UPD_KNOWN_HOSTS", os.path.join(os.path.dirname(SSH_KEY), "known_hosts_github")))
    return env


def revert_and_push(commits, reason, remote, dry):
    """git revert each update commit (newest first) in a throw-away clone and push with the deploy key.
    Returns (ok, text)."""
    if dry:
        return True, "dry run: would revert %s and push to %s" % (" ".join(c[:10] for c in reversed(commits)), BRANCH)
    tmp = tempfile.mkdtemp(prefix="upd-revert-")
    try:
        if os.geteuid() == 0 and USER:
            run(["chown", USER, tmp])
        wd = os.path.join(tmp, "wt")
        env = git_env()
        g = lambda *a, **k: run(as_user(["git", "-C", wd, "-c", "user.name=homelab-updates",
                                         "-c", "user.email=homelab-updates@users.noreply.github.com"] + list(a)), env=env, **k)
        r = run(as_user(["git", "clone", "--quiet", "--branch", BRANCH, remote, wd]), env=env, timeout=300)
        if r.returncode:
            return False, "clone failed: " + r.stderr.strip()[:300]
        done = []
        for c in reversed(commits):
            if g("cat-file", "-e", c + "^{commit}").returncode:
                return False, "commit %s is not in %s" % (c[:10], BRANCH)
            subj = g("log", "-1", "--format=%s", c).stdout.strip()
            r = g("revert", "--no-commit", c)
            if r.returncode:
                g("revert", "--abort")
                g("reset", "--hard", "HEAD")
                return False, "git revert of %s conflicts with later commits: revert it by hand" % c[:10]
            msg = ("Revert automatic update %s\n\nRolled back automatically: %s\nReverted: %s\n\nHomelab-Update-Reverted: %s\n"
                   % (c[:10], reason, subj, c))
            r = g("commit", "--quiet", "-m", msg)
            if r.returncode:
                g("reset", "--hard", "HEAD")
                return False, "commit of the revert failed: " + (r.stderr or r.stdout).strip()[:300]
            done.append(c[:10])
        for attempt in range(3):
            r = g("push", "--quiet", "origin", "HEAD:" + BRANCH)
            if r.returncode == 0:
                return True, "reverted %s and pushed" % " ".join(done)
            g("pull", "--rebase", "--quiet", "origin", BRANCH)
        return False, "push failed: " + (r.stderr or "").strip()[:300]
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# --------------------------------------------------------------------------- reporting
def closure_diff(a, b):
    if not a or not b or a == b or not os.path.exists(a) or not os.path.exists(b):
        return ""
    r = run(["nix", "store", "diff-closures", a, b], timeout=300)
    return r.stdout.strip()


def changelog(commits):
    lines = []
    for c in commits:
        r = run(["git", "-c", "safe.directory=*", "-C", REPO, "log", "-1", "--format=%h %s%n%b", c])
        lines.append(r.stdout.strip())
    return "\n\n".join(lines)


def file_issue(key, title, body_short, full_path, dry):
    text = body_short + "\nFull report on the server: %s" % full_path
    tf = full_path + ".issue"
    write(tf, text)
    cmd = [WATCHER, "--file-issue", "--source", "auto-update", "--key", key, "--title", title, "--text-file", tf, "--no-autofix"]
    if dry:
        log("dry run: would file an issue: %s\n%s" % (title, text))
        return
    r = run(cmd)
    log("issue: " + (r.stdout + r.stderr).strip()[-200:])


def notify(title, text, dry):
    if dry:
        log("dry run: would send ntfy: %s: %s" % (title, text))
        return
    run([WATCHER, "--notify", text, "--title", title])


def handle_regression(frm, to, reasons, pre_snap, post_snap, a, switched):
    """Roll back the system (when it was switched), revert the update commit(s), file the issue."""
    commits = update_commits(frm, to)
    tag = (to or "unknown")[:10]
    rep = os.path.join(STATE, "rollback-%s.txt" % tag)
    notes = []
    if switched:
        if a.dry_run:
            notes.append("dry run: would run: %s" % " ".join(ROLLBACK_CMD))
        else:
            r = run(ROLLBACK_CMD, timeout=1800)
            notes.append("system rollback: %s" % ("ok" if r.returncode == 0 else "FAILED (%s)" % (r.stderr or r.stdout).strip()[-200:]))
    ok, txt = revert_and_push(commits, "; ".join(reasons)[:200], a.remote or REMOTE, a.dry_run) if commits else (False, "no update commit found in the range")
    notes.append("git: " + txt)
    if not a.dry_run:
        with open(os.path.join(STATE, "rolled-back"), "a") as f:
            for c in commits:
                f.write(c + "\n")
        write(os.path.join(STATE, "last-result"), "rolled-back %s %d" % (to, time.time()))
    full = ["Automatic update %s was rolled back." % tag, "", "Regressions:"] + ["  - " + x for x in reasons] + ["", "Actions:"] \
        + ["  - " + n for n in notes] + ["", "Changelog:", changelog(commits) if commits else "(unknown)"]
    d = closure_diff(pre_snap.get("system", ""), post_snap.get("system", ""))
    if d:
        full += ["", "nix store diff-closures (old -> new system):", "\n".join(d.splitlines()[:80])]
    write(rep, "\n".join(full) + "\n")
    short = "The nightly update %s made the server worse and was rolled back automatically.\nRegressions: %s\nActions: %s\n" % (
        tag, "; ".join(reasons)[:600], "; ".join(notes)[:300])
    if not ok:
        short += "ACTION NEEDED: the update commit was NOT reverted in git; GitOps holds it (it will not be deployed again).\n"
    file_issue("rollback-" + tag, "update %s rolled back after a regression" % tag, short, rep, a.dry_run)
    log("rolled back %s: %s" % (tag, "; ".join(reasons)))
    return 10


# --------------------------------------------------------------------------- pre / post / failed
def cmd_pre(a):
    os.makedirs(STATE, exist_ok=True)
    snap = snapshot()
    snap["from"] = a.frm
    res = smoke(os.path.join(STATE, "pre.jsonl"))
    snap["smoke_checks"] = len(res)
    write(os.path.join(STATE, "pre.json"), json.dumps(snap))
    log("baseline: %d smoke checks, %d failed units" % (len(res), len(snap["failed"])))
    return 0


def cmd_post(a):
    os.makedirs(STATE, exist_ok=True)
    pre_snap = json.load(open(a.pre_snapshot or os.path.join(STATE, "pre.json"))) if os.path.exists(a.pre_snapshot or os.path.join(STATE, "pre.json")) else {}
    pre = read_results(a.pre_results or os.path.join(STATE, "pre.jsonl"))
    synthetic = bool(a.post_results)
    if a.post_snapshot:
        post_snap = json.load(open(a.post_snapshot))
    else:
        if not synthetic:
            log("waiting %ds for the services to settle" % SMOKE_WAIT)
            time.sleep(SMOKE_WAIT)
        post_snap = snapshot()
    post = read_results(a.post_results) if synthetic else smoke(os.path.join(STATE, "post.jsonl"))
    if not post:
        log("post-deploy smoke test produced no results: cannot judge, treating as a regression")
        return handle_regression(a.frm, a.to, ["the smoke test produced no results after the switch"], pre_snap, post_snap, a, True)
    confirm = None
    if any(r["status"] == "FAIL" for r in post.values()) and not synthetic:
        log("FAIL seen: re-running after %ds to drop transients" % CONFIRM_WAIT)
        time.sleep(CONFIRM_WAIT)
        confirm = smoke(os.path.join(STATE, "confirm.jsonl"))
        post_snap = snapshot()
    elif synthetic and a.confirm_results:
        confirm = read_results(a.confirm_results)
    bad = regressions(pre, post, confirm, pre_snap, post_snap)
    if bad:
        return handle_regression(a.frm, a.to, bad, pre_snap, post_snap, a, True)
    log("clean: no regression (%d checks compared)" % len(pre))
    if not a.dry_run:
        record_good(a.frm, a.to)
    maybe_reboot(a.dry_run)
    return 0


def cmd_failed(a):
    pre_snap = {}
    return handle_regression(a.frm, a.to, [a.reason or "the build or the switch failed"], pre_snap, {}, a, False)


def record_good(frm, to):
    d = os.path.join(STATE, "last-good")
    os.makedirs(d, exist_ok=True)
    commits = update_commits(frm, to)
    write(os.path.join(d, "commit"), to + "\n")
    try:
        shutil.copy(os.path.join(REPO, "flake.lock"), os.path.join(d, "flake.lock"))
    except OSError:
        pass
    imgs = run(["grep", "-rhoE", r'"([a-z0-9-]+\.)+[a-z]{2,}(:[0-9]+)?/[A-Za-z0-9._/-]+(:[A-Za-z0-9._${}-]+)?(@sha256:[0-9a-f]{64})?"',
                os.path.join(REPO, "modules")]).stdout
    write(os.path.join(d, "images.txt"), "\n".join(sorted(set(imgs.split()))) + "\n")
    write(os.path.join(d, "changelog.txt"), (changelog(commits) if commits else "(no update commit)") + "\n")
    write(os.path.join(STATE, "last-result"), "ok %s %d" % (to, time.time()))


# --------------------------------------------------------------------------- reboot gate
def kernel_pending():
    def sig(root):
        return tuple(os.path.realpath(os.path.join(root, f)) for f in ("kernel", "initrd", "kernel-modules"))
    return sig("/run/booted-system") != sig("/run/current-system")


def tpm_gate():
    """(ok, text). The root LUKS volume must still unlock by TPM2 on the next boot. Proven live, non-destructively:
    cryptsetup --test-passphrase unseals the keyslot against the TPM's CURRENT PCR values (no mapping is opened or closed,
    no keyslot or token is touched). Also required: the token is bound to PCR 7 only (secure-boot policy), which a
    kernel/initrd update does not change (it would be PCR 4/9/11)."""
    r = run(["cryptsetup", "luksDump", "--dump-json-metadata", CRYPT_DEV])
    if r.returncode:
        return False, "cannot read the LUKS header: " + r.stderr.strip()[:120]
    try:
        toks = [t for t in json.loads(r.stdout).get("tokens", {}).values() if t.get("type") == "systemd-tpm2"]
    except ValueError:
        return False, "unreadable LUKS metadata"
    if not toks:
        return False, "no systemd-tpm2 token on the root volume (a reboot would wait for a passphrase)"
    for t in toks:
        pcrs = set(t.get("tpm2-pcrs", []))
        if not pcrs or not pcrs <= GOOD_TPM_PCRS:
            return False, "token bound to PCRs %s, only %s survive kernel updates" % (sorted(pcrs), sorted(GOOD_TPM_PCRS))
    env = dict(os.environ)
    if TOKEN_PATH:
        env["LD_LIBRARY_PATH"] = TOKEN_PATH + ((":" + env["LD_LIBRARY_PATH"]) if env.get("LD_LIBRARY_PATH") else "")
    r = run(["cryptsetup", "open", "--test-passphrase", "--token-only", "--token-type", "systemd-tpm2", CRYPT_DEV],
            env=env, stdin=subprocess.DEVNULL, timeout=90)
    if r.returncode != 0:
        return False, "TPM2 unseal test failed (exit %d): %s" % (r.returncode, (r.stderr or r.stdout).strip()[-120:])
    return True, "TPM2 token bound to PCR 7 only and the live unseal test succeeded"


def busy_reason():
    zs = run(["zpool", "status"]).stdout
    if re.search(r"scrub in progress|resilver in progress", zs):
        return "a scrub or resilver is running"
    for u in ("beets-import.service", "music-opus-convert.service", "music-migration-transcode.service",
              "music-migration-rsync.service", "homelab-game-install.service"):
        if run(["systemctl", "is-active", "--quiet", u]).returncode == 0:
            return "%s is running" % u
    act = run(["systemctl", "list-units", "--state=active", "--no-legend", "--plain", "syncoid-*.service", "postgresqlBackup-*.service"]).stdout.split()
    if act:
        return "backup job active (%s)" % act[0]
    f = run(["find", "/srv/scratch", "-type", "f", "-mmin", "-5"]).stdout.strip()
    if f:
        return "downloads are writing to the scratch dataset"
    return ""


def maybe_reboot(dry, quiet_skips=True):
    """Reboot into a pending kernel/initrd. Returns a short status string."""
    if not kernel_pending():
        return "no kernel/initrd change pending"
    if not AUTOREBOOT:
        return "kernel pending, homelab.updates.autoReboot is off"
    res = read(os.path.join(STATE, "last-result"))
    if not res.startswith("ok"):
        return "kernel pending, last update not verified clean"
    for why, bad in (("outside the maintenance window", not in_window()), ("the owner is gaming", gaming())):
        if bad:
            log("kernel pending, reboot deferred: " + why)
            return "deferred: " + why
    last = read(os.path.join(STATE, "last-reboot"))
    if last.isdigit() and time.time() - int(last) < REBOOT_MIN_GAP:
        return "deferred: rebooted less than 20 h ago"
    b = busy_reason()
    if b:
        log("kernel pending, reboot deferred: " + b)
        return "deferred: " + b
    ok, why = tpm_gate()
    if not ok:
        key = os.path.realpath("/run/current-system/kernel")
        if read(os.path.join(STATE, "reboot-skip-notified")) != key + why and not dry:
            write(os.path.join(STATE, "reboot-skip-notified"), key + why)
            notify("homelab: reboot skipped", "A new kernel is installed but the automatic reboot was skipped: %s. Reboot by hand when you can type the disk passphrase." % why, False)
        log("reboot skipped: " + why)
        return "skipped: " + why
    if dry:
        log("dry run: would reboot (%s)" % why)
        return "dry run: would reboot"
    write(os.path.join(STATE, "last-reboot"), str(int(time.time())))
    notify("homelab: rebooting", "Rebooting now for a kernel update (%s)." % why, False)
    log("rebooting for the pending kernel/initrd: " + why)
    run(["systemctl", "reboot"])
    return "rebooting"


def cmd_reboot(a):
    print(maybe_reboot(a.dry_run))
    return 0


def cmd_tpm(a):
    ok, why = tpm_gate()
    print(("OK: " if ok else "NO: ") + why)
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["pre", "post", "failed", "reboot", "tpm"])
    ap.add_argument("--from", dest="frm", default="")
    ap.add_argument("--to", default="")
    ap.add_argument("--reason", default="")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--state-dir")
    ap.add_argument("--remote", help="push/clone URL for the revert (default: the GitHub repo; tests use a bare repo)")
    ap.add_argument("--pre-results"), ap.add_argument("--post-results"), ap.add_argument("--confirm-results")
    ap.add_argument("--pre-snapshot"), ap.add_argument("--post-snapshot")
    ap.add_argument("--force-check", action="store_true")
    a = ap.parse_args()
    global STATE
    if a.state_dir:
        STATE = a.state_dir
    return {"pre": cmd_pre, "post": cmd_post, "failed": cmd_failed, "reboot": cmd_reboot, "tpm": cmd_tpm}[a.mode](a)


sys.exit(main() or 0)
