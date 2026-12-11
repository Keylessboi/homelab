#!/usr/bin/env python3
"""homelab-update-run: the nightly automatic update (docs/updates.md). Runs as the repo user from a timer that ticks
every 30 minutes; it acts only inside the maintenance window, never while the owner is gaming, once per day.

Steps: fresh clone of origin/master, `nix flake update`, scripts/update-images.py --apply, stop when nothing changed,
build BOTH configurations, commit with the trailer "Homelab-Update: true" and a changelog, rebase, push to master.
CI (check.yml) and GitOps (which holds update commits until the window and verifies them: homelab-update-verify) do the rest.

  homelab-update-run [--force] [--dry-run] [--no-build] [--push-url URL] [--repo-url URL]
    --force      ignore the window and the once-per-day rule (never the gaming rule)
    --dry-run    do everything except commit/push and the state files; prints the diff summary
    --push-url   where to push (tests use a bare repo)
"""
import argparse, datetime, json, os, re, subprocess, sys, time

STATE = os.environ.get("UPD_STATE", "/var/lib/homelab-updates")
REPO_URL = os.environ.get("UPD_REPO_URL", "https://github.com/Keylessboi/homelab")
PUSH_URL = os.environ.get("UPD_REMOTE", "git@github.com:Keylessboi/homelab.git")
BRANCH = os.environ.get("UPD_BRANCH", "master")
SSH_KEY = os.environ.get("UPD_SSH_KEY", "")
GATE = os.environ.get("UPD_GATE", "homelab-update-gate")
VERIFY = os.environ.get("UPD_VERIFY", "homelab-update-verify")
DEPLOYED = os.environ.get("UPD_DEPLOYED", "/var/lib/homelab-gitops/deployed")
AUTOREBOOT = os.environ.get("UPD_AUTOREBOOT", "1") == "1"
CONFIGS = os.environ.get("UPD_CONFIGS", "awesomemediaserver awesomemediaserver-base").split()
MIN_MINUTES_LEFT = int(os.environ.get("UPD_MIN_MINUTES_LEFT", "60"))
REVERT_COOLDOWN_DAYS = 3
ONCE_S = 20 * 3600
MAX_TRIES_PER_DAY = 3
TRAILER = "Homelab-Update: true"


def log(msg):
    print("update-run: " + msg, flush=True)


def run(cmd, check=False, **kw):
    kw.setdefault("capture_output", True)
    kw.setdefault("text", True)
    r = subprocess.run(cmd, **kw)
    if check and r.returncode:
        raise RuntimeError("%s failed (%d): %s" % (" ".join(cmd[:3]), r.returncode, (r.stderr or r.stdout).strip()[-400:]))
    return r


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


def record(outcome, ok_run):
    """last-run: 'EPOCH outcome'. ok_run = counts for the freshness check (pushed / nothing / held), failures do not."""
    line = "%d %s" % (time.time(), outcome)
    write(os.path.join(STATE, "last-run"), line + "\n")
    if ok_run:
        write(os.path.join(STATE, "last-ok"), "%d\n" % time.time())
    log("outcome: " + outcome)


def window_minutes_left():
    r = run(["homelab-maintenance-window"])
    if r.returncode != 0:
        return None
    m = re.search(r"(\d+) min left", r.stdout)
    return int(m.group(1)) if m else 0


def gaming():
    s = run(["homelab-gaming-mode", "status"]).stdout
    if re.search(r'"(active|gaming_mode)":\s*true', s):
        return True
    names = run(["sudo", "-n", "podman", "ps", "--format", "{{.Names}}"]).stdout.split()
    return any(n.startswith("WolfSteam_") for n in names)


def git_env():
    env = dict(os.environ)
    if SSH_KEY:
        env["GIT_SSH_COMMAND"] = "ssh -i %s -o IdentitiesOnly=yes -o UserKnownHostsFile=%s" % (
            SSH_KEY, os.environ.get("UPD_KNOWN_HOSTS", os.path.join(os.path.dirname(SSH_KEY), "known_hosts_github")))
    return env


class Repo:
    def __init__(self, path):
        self.path = path
        self.env = git_env()

    def g(self, *args, check=True):
        return run(["git", "-c", "user.name=homelab-updates", "-c", "user.email=homelab-updates@users.noreply.github.com",
                    "-C", self.path] + list(args), check=check, env=self.env)


def lock_inputs(path):
    try:
        nodes = json.load(open(path)).get("nodes", {})
    except (OSError, ValueError):
        return {}
    out = {}
    for name, n in nodes.items():
        lk = n.get("locked")
        if lk:
            out[name] = (lk.get("rev") or lk.get("narHash", "")[:12], lk.get("lastModified"))
    return out


def lock_changes(old, new):
    lines = []
    for name in sorted(set(old) | set(new)):
        o, n = old.get(name), new.get(name)
        if o == n:
            continue
        day = lambda t: datetime.datetime.fromtimestamp(t[1], datetime.timezone.utc).strftime("%Y-%m-%d") if t and t[1] else "?"
        if o and n:
            lines.append("- %s: %s (%s) -> %s (%s)" % (name, o[0][:9], day(o), n[0][:9], day(n)))
        else:
            lines.append("- %s: %s" % (name, "added" if n else "removed"))
    return lines


def undeployed_updates(repo):
    base = read(DEPLOYED)
    if not base or repo.g("cat-file", "-e", base + "^{commit}", check=False).returncode:
        return []
    r = run([GATE, "list", base, "origin/" + BRANCH], env=dict(os.environ, UPD_REPO=repo.path))
    return r.stdout.split()


def recent_revert(repo):
    r = repo.g("log", "origin/" + BRANCH, "--since=%d days ago" % REVERT_COOLDOWN_DAYS, "--format=%(trailers:key=Homelab-Update-Reverted,valueonly)", check=False)
    return bool(r.stdout.strip())


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--push-url")
    ap.add_argument("--repo-url")
    ap.add_argument("--state-dir")
    ap.add_argument("--clone-dir")
    a = ap.parse_args()
    global STATE
    if a.state_dir:
        STATE = a.state_dir
    os.makedirs(STATE, exist_ok=True)
    dry = a.dry_run

    left = window_minutes_left()
    if not a.force and left is None:
        return 0                                    # outside the window: silent (the timer ticks all day)
    if not a.force and left < MIN_MINUTES_LEFT:
        log("only %d min of the window left: not starting an update" % left)
        return 0
    if gaming():
        log("owner is gaming: skipped, retried on the next tick")
        return 0

    # once per day (failures are retried a few times)
    lr = read(os.path.join(STATE, "last-run")).split(None, 1)
    if not a.force and lr and lr[0].isdigit() and time.time() - int(lr[0]) < ONCE_S:
        failed_today = len(lr) > 1 and lr[1].startswith("failed")
        tries = int(read(os.path.join(STATE, "tries"), "0") or 0)
        if not failed_today or tries >= MAX_TRIES_PER_DAY:
            reboot_retry()
            return 0

    clone = a.clone_dir or os.path.join(STATE, "clone")
    try:
        outcome = update(a, clone, dry)
    except Exception as e:                           # noqa: any failure is reported, never swallowed
        outcome = "failed: " + str(e)[:300]
        log(outcome)
        if not dry:
            n = int(read(os.path.join(STATE, "tries"), "0") or 0) + 1
            write(os.path.join(STATE, "tries"), str(n))
            record(outcome, False)
        return 1
    if not dry:
        write(os.path.join(STATE, "tries"), "0")
        record(outcome, True)
        if outcome.startswith(("nothing", "held")):
            reboot_retry()
    else:
        log("dry run, would record: " + outcome)
    return 0


def reboot_retry():
    """No update pending: a kernel from an earlier update may still wait for a reboot (it was deferred)."""
    if AUTOREBOOT:
        r = run(["sudo", "-n", VERIFY, "reboot"])
        log("reboot check: " + (r.stdout + r.stderr).strip()[-200:])


def update(a, clone, dry):
    repo_url = a.repo_url or REPO_URL
    if not os.path.isdir(os.path.join(clone, ".git")) or run(["git", "-C", clone, "rev-parse", "HEAD"]).returncode:
        run(["rm", "-rf", clone])
        run(["git", "clone", "--quiet", repo_url, clone], check=True, env=git_env(), timeout=600)
    repo = Repo(clone)
    repo.g("remote", "set-url", "origin", repo_url)
    repo.g("fetch", "--quiet", "origin", BRANCH)
    repo.g("checkout", "--quiet", "--detach", "origin/" + BRANCH)
    repo.g("reset", "--quiet", "--hard", "origin/" + BRANCH)
    repo.g("clean", "-fdxq")

    held = undeployed_updates(repo)
    if held and not a.force:
        return "held: an update commit (%s) is not deployed yet" % held[0][:10]
    if recent_revert(repo):
        return "held: an update was rolled back less than %d days ago" % REVERT_COOLDOWN_DAYS

    old_inputs = lock_inputs(os.path.join(clone, "flake.lock"))
    log("nix flake update")
    run(["nix", "flake", "update", "--flake", "path:" + clone], check=True, timeout=1800)
    new_inputs = lock_inputs(os.path.join(clone, "flake.lock"))
    log("container images")
    report = os.path.join(STATE, "images-report.json")
    r = run([sys.executable, os.path.join(clone, "scripts/update-images.py"), "--apply", "--root", clone, "--report", report],
            timeout=1800)
    log("images: " + (r.stdout.strip().splitlines() or ["(no output)"])[-1])
    if r.returncode:
        raise RuntimeError("update-images.py failed: " + r.stderr.strip()[-300:])
    try:
        rep = json.load(open(report))
    except (OSError, ValueError):
        rep = {"changes": [], "flagged": [], "errors": []}

    if not repo.g("status", "--porcelain").stdout.strip():
        return "nothing to update"

    changes = lock_changes(old_inputs, new_inputs)
    imgs = ["- %s: %s -> %s" % (c["image"], c["from"], c["to"]) if c["from"] != c["to"] else "- %s: %s (new digest)" % (c["image"], c["from"])
            for c in rep.get("changes", [])]
    if not a.no_build:
        for cfg in CONFIGS:
            log("building " + cfg)
            run(["nice", "-n", "19", "ionice", "-c3", "nix", "build", "--no-link", "path:%s#nixosConfigurations.%s.config.system.build.toplevel" % (clone, cfg)],
                check=True, timeout=3 * 3600)
    body = ["auto-update: flake.lock and container images (%s)" % datetime.date.today().isoformat(), ""]
    body += ["flake inputs:"] + (changes or ["- (no input changed)"]) + [""]
    body += ["container images:"] + (imgs or ["- (none)"]) + [""]
    fl = rep.get("flagged", [])
    if fl:
        body += ["flagged for the owner, not applied (update/flagged.txt): %d" % len(fl), ""]
    if rep.get("errors"):
        body += ["registry errors (skipped, retried tomorrow): %d" % len(rep["errors"]), ""]
    body += [TRAILER]
    msg = "\n".join(body) + "\n"
    if dry:
        print(msg)
        print(repo.g("diff", "--stat").stdout)
        return "dry run: would commit %d file(s)" % len(repo.g("status", "--porcelain").stdout.splitlines())

    repo.g("add", "-A")
    repo.g("commit", "--quiet", "-m", msg)
    push = a.push_url or PUSH_URL
    last = None
    for attempt in range(3):
        repo.g("fetch", "--quiet", "origin", BRANCH)
        rb = repo.g("rebase", "--quiet", "origin/" + BRANCH, check=False)
        if rb.returncode:
            repo.g("rebase", "--abort", check=False)
            raise RuntimeError("rebase onto the new master failed; retried tomorrow")
        last = repo.g("push", "--quiet", push, "HEAD:" + BRANCH, check=False)
        if last.returncode == 0:
            h = repo.g("rev-parse", "--short=10", "HEAD").stdout.strip()
            return "pushed %s (%d input(s), %d image(s))" % (h, len(changes), len(imgs))
    raise RuntimeError("push failed: " + (last.stderr if last else "").strip()[-300:])


sys.exit(main() or 0)
