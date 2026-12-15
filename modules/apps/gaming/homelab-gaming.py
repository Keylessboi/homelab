#!/usr/bin/env python3
"""Gaming mode and status for the Wolf game-streaming stack.

  homelab-gaming watch     daemon: polls Wolf's API; the first session enters gaming mode,
                           the end of the last session (after a grace period) leaves it;
                           writes the world-readable status file every few seconds.
  homelab-gaming on [--hours N]   enter gaming mode by hand; stays on until `off` or N hours (default 4)
  homelab-gaming off              leave gaming mode and undo everything it did (idempotent)
  homelab-gaming status           print the status JSON
  homelab-gaming watchdog         timer entry point: leave if the watcher is dead or Wolf is gone
  (enter/leave are the internal names of on/off)

Gaming mode never stops anything user-facing. It (1) lowers the ZFS ARC ceiling so the page
cache gives RAM back to the game, (2) stops the timers of heavy background jobs, freezes those
jobs' cgroups (cgroup freezer: lossless, they resume where they stopped) and drops their
CPU/IO weight to the minimum as a fallback, (3) pauses listed containers and (4) sets the CPU
energy preference to performance (homelab-epp if present, else sysfs). The game container
itself gets high CPU/IO weight from its create options (modules/apps/gaming.nix). Vaultwarden, Authentik, Immich, Notesnook and Navidrome are never touched:
only names in the Nix lists (homelab.gaming.pause*) are acted on, and units that do not exist
are skipped. State of what was changed lives in /run/homelab-gaming/state.json so `leave` is
exact even after a crash of the watcher.
"""
import glob
import http.client
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time

CONF = json.load(open(os.environ.get("HOMELAB_GAMING_CONF", "/etc/homelab-gaming.json")))
RUN = "/run/homelab-gaming"
STATE = RUN + "/state.json"
STATUS = RUN + "/status.json"
ARC_PARAM = "/sys/module/zfs/parameters/zfs_arc_max"
ARCSTATS = "/proc/spl/kstat/zfs/arcstats"
POLL = 5
GRACE = int(CONF.get("leaveGraceSeconds", 90))


def sh(*cmd, check=False):
    return subprocess.run(cmd, capture_output=True, text=True, check=check)


def unit_exists(name):
    return sh("systemctl", "cat", name).returncode == 0


def unit_active(name):
    return sh("systemctl", "is-active", "--quiet", name).returncode == 0


def load_state():
    try:
        return json.load(open(STATE))
    except Exception:
        return {}


def save_state(st):
    os.makedirs(RUN, exist_ok=True)
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(st, f)
    os.replace(tmp, STATE)


def read_arcstats():
    out = {}
    try:
        for line in open(ARCSTATS).read().splitlines()[2:]:
            k, _, v = line.split()
            out[k] = int(v)
    except Exception:
        pass
    return out


def epp_files():
    return glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/energy_performance_preference")


def set_epp(value):
    helper = shutil.which("homelab-epp")
    if helper and value in ("balance_power", "performance"):
        if sh(helper, value).returncode == 0:
            return
    for f in epp_files():
        try:
            with open(f, "w") as fh:
                fh.write(value)
        except OSError:
            pass


def enter(manual_hours=None):
    st = load_state()
    if st.get("active"):
        if manual_hours:
            st["manual_until"] = int(time.time() + manual_hours * 3600)
            save_state(st)
        return
    st = {"active": True, "since": int(time.time()), "timers": [], "frozen": [], "containers": [],
          "weights": []}
    if manual_hours:
        st["manual_until"] = int(time.time() + manual_hours * 3600)
    # 0. CPU energy preference
    try:
        files = epp_files()
        if files:
            st["epp_orig"] = open(files[0]).read().strip()
            set_epp("performance")
    except Exception as e:
        print(f"epp: {e}", file=sys.stderr)
    # 1. ARC ceiling (kept as a runtime tunable; the boot value from modules/base/zfs.nix is restored)
    try:
        orig = int(open(ARC_PARAM).read())
        target = int(CONF["arcGamingBytes"])
        if 0 < target < orig or orig == 0:
            st["arc_orig"] = orig
            with open(ARC_PARAM, "w") as f:
                f.write(str(target))
    except Exception as e:
        print(f"arc: {e}", file=sys.stderr)
    # 2. background jobs: no new runs (timer stopped), running ones frozen
    for name in CONF["pauseServices"]:
        t, s = name + ".timer", name + ".service"
        if unit_exists(t) and unit_active(t):
            if sh("systemctl", "stop", t).returncode == 0:
                st["timers"].append(t)
        if unit_exists(s) and unit_active(s):
            # lowest weights first (works even if the freeze fails), then freeze
            if sh("systemctl", "set-property", "--runtime", s, "CPUWeight=1", "IOWeight=1").returncode == 0:
                st["weights"].append(s)
            if sh("systemctl", "freeze", s).returncode == 0:
                st["frozen"].append(s)
    # 2b. jobs that keep running, only at the lowest CPU/IO weight (no timer stop, no freeze)
    for name in CONF.get("deprioritizeServices", []):
        s = name + ".service"
        if unit_exists(s) and unit_active(s):
            if sh("systemctl", "set-property", "--runtime", s, "CPUWeight=1", "IOWeight=1").returncode == 0:
                st["weights"].append(s)
                st.setdefault("deprioritized", []).append(s)
    # 3. containers
    for c in CONF["pauseContainers"]:
        r = sh("podman", "inspect", "--format", "{{.State.Status}}", c)
        if r.returncode == 0 and r.stdout.strip() == "running":
            if sh("podman", "pause", c).returncode == 0:
                st["containers"].append(c)
    save_state(st)
    print("gaming mode on:", json.dumps({k: v for k, v in st.items() if k != "active"}))


def boot_arc_max():
    """The ARC ceiling set at boot (zfs.zfs_arc_max= on the kernel command line, modules/base/zfs.nix)."""
    try:
        m = re.search(r"zfs\.zfs_arc_max=(\d+)", open("/proc/cmdline").read())
        return int(m.group(1)) if m else None
    except Exception:
        return None


def leave():
    st = load_state()
    if not st.get("active"):
        return
    for c in st.get("containers", []):
        sh("podman", "unpause", c)
    for s in st.get("frozen", []):
        sh("systemctl", "thaw", s)
    for s_ in st.get("weights", []):
        sh("systemctl", "set-property", "--runtime", s_, "CPUWeight=", "IOWeight=")
    for t in st.get("timers", []):
        sh("systemctl", "start", t)
    if st.get("epp_orig"):
        set_epp(st["epp_orig"])
    # Restore the boot value, not just what enter() saw: if one leave was ever missed, the value it
    # saw was already the gaming ceiling and the ARC stayed at 2 GiB for days (2026-12-15).
    arc_target = boot_arc_max() or st.get("arc_orig")
    if arc_target:
        try:
            with open(ARC_PARAM, "w") as f:
                f.write(str(arc_target))
        except Exception as e:
            print(f"arc restore: {e}", file=sys.stderr)
    # Keep when the session ran and what was frozen: the log watcher ignores errors that a
    # frozen unit causes elsewhere (homelab-log-watcher "while-frozen:" rules) up to a grace
    # period after the thaw.
    save_state({"active": False, "since": st.get("since"), "ended": int(time.time()),
                "was_frozen": st.get("frozen", [])})
    print("gaming mode off")


class UnixConn(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=3)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(3)
        self.sock.connect(self.path)


def wolf_sessions():
    """None when Wolf's API is not reachable, else the list of sessions."""
    try:
        c = UnixConn(CONF["wolfSocket"])
        c.request("GET", "/api/v1/sessions")
        r = c.getresponse()
        data = json.loads(r.read())
        c.close()
        return data.get("sessions", [])
    except Exception:
        return None


def wolf_stop_session(session_id):
    """Ends a Wolf session (its app container stops). True on success."""
    try:
        c = UnixConn(CONF["wolfSocket"])
        c.request("POST", "/api/v1/sessions/stop", json.dumps({"session_id": str(session_id)}),
                  {"Content-Type": "application/json"})
        ok = bool(json.loads(c.getresponse().read()).get("success"))
        c.close()
        return ok
    except Exception as e:
        print(f"stop session: {e}", file=sys.stderr)
        return False


_STOP_TRIED = set()


def one_client_only(sessions, first_seen):
    """All clients share one Steam profile: a second client's Steam exits at once (\"Steam is already
    running\") while another client's session holds it. So the newest client wins and older clients'
    sessions are ended. first_seen: client_id -> first time seen, kept by the caller."""
    now = time.time()
    ids = [str(s.get("client_id")) for s in sessions if s.get("client_id") is not None]
    for i, cid in enumerate(ids):
        first_seen.setdefault(cid, now + i * 1e-3)   # same poll: later in the list = newer
    for cid in list(first_seen):
        if cid not in ids:
            del first_seen[cid]
            _STOP_TRIED.discard(cid)
    if len(set(ids)) < 2:
        return
    newest = max(set(ids), key=lambda c: first_seen[c])
    for cid in set(ids) - {newest}:
        if cid in _STOP_TRIED:
            continue   # tried once; do not hammer Wolf (or the log) every poll
        _STOP_TRIED.add(cid)
        ok = wolf_stop_session(cid)
        print(f"one client at a time: a newer client connected; ended the older session ({'ok' if ok else 'FAILED'})",
              file=sys.stderr if not ok else sys.stdout, flush=True)


def acf_name(appid):
    try:
        txt = open(f"{CONF['gamesRoot']}/steam/appmanifest_{appid}.acf", errors="replace").read()
        m = re.search(r'"name"\s+"([^"]*)"', txt)
        return m.group(1) if m else None
    except Exception:
        return None


def running_game():
    """AppId of the game Steam launched, found through its 'SteamLaunch AppId=N' wrapper."""
    for p in glob.glob("/proc/[0-9]*/cmdline"):
        try:
            cmd = open(p, "rb").read().replace(b"\0", b" ").decode(errors="replace")
        except Exception:
            continue
        m = re.search(r"SteamLaunch AppId=(\d+)", cmd)
        if m:
            appid = int(m.group(1))
            name = acf_name(appid)
            if name is None:
                try:
                    reg = json.load(open(CONF["gamesRoot"] + "/registry.json"))
                    for n, e in reg.get("games", {}).items():
                        if e.get("appid") == appid:
                            name = n
                except Exception:
                    pass
            return {"app_id": appid, "name": name or "unknown"}
    return None


def gpu():
    base = glob.glob("/sys/class/drm/card*/device/mem_info_vram_used")
    if not base:
        return None
    d = os.path.dirname(base[0])

    def rd(n):
        try:
            return int(open(f"{d}/{n}").read())
        except Exception:
            return None
    used, total, busy = rd("mem_info_vram_used"), rd("mem_info_vram_total"), rd("gpu_busy_percent")
    return {
        "vram_used_mib": used // 2**20 if used is not None else None,
        "vram_total_mib": total // 2**20 if total is not None else None,
        "busy_percent": busy,
    }


def mem_available_mib():
    for line in open("/proc/meminfo"):
        if line.startswith("MemAvailable:"):
            return int(line.split()[1]) // 1024


def write_status(sessions):
    st = load_state()
    arc = read_arcstats()
    active = bool(sessions)
    doc = {
        "updated": int(time.time()),
        "wolf_up": sessions is not None,
        "active": active,
        "sessions": len(sessions or []),
        "app": None,
        "game": running_game() if active else None,
        "gaming_mode": bool(st.get("active")),
        "gaming_mode_since": st.get("since") if st.get("active") else None,
        "paused": {
            "timers": st.get("timers", []),
            "frozen": st.get("frozen", []),
            "deprioritized": st.get("deprioritized", []),
            "containers": st.get("containers", []),
        } if st.get("active") else None,
        "gpu": gpu(),
        "memory": {
            "available_mib": mem_available_mib(),
            "arc_mib": arc.get("size", 0) // 2**20,
            "arc_max_mib": arc.get("c_max", 0) // 2**20,
        },
    }
    if active:
        doc["app"] = "Steam"  # the only app Wolf is configured with
    os.makedirs(RUN, exist_ok=True)
    tmp = STATUS + ".tmp"
    with open(tmp, "w") as f:
        json.dump(doc, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, STATUS)
    return doc


def watch():
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    signal.signal(signal.SIGINT, lambda *_: stop.append(1))
    first_seen = {}
    idle_since = None
    # A crash or `systemctl restart` may have left things paused: leave first if no session.
    while not stop:
        sessions = wolf_sessions()
        if sessions:
            one_client_only(sessions, first_seen)
        n = len(sessions or [])
        if n > 0:
            idle_since = None
            if not load_state().get("active"):
                enter()
        elif load_state().get("active"):
            until = load_state().get("manual_until")
            if until and time.time() < until:
                idle_since = None  # switched on by hand: stays on until `off` or expiry
                try:
                    write_status(sessions)
                except Exception:
                    pass
                time.sleep(POLL)
                continue
            idle_since = idle_since or time.time()
            if sessions is None or time.time() - idle_since >= GRACE:
                leave()
                idle_since = None
        try:
            write_status(sessions)
        except Exception as e:
            print(f"status: {e}", file=sys.stderr)
        for _ in range(POLL * 2):
            if stop:
                break
            time.sleep(0.5)
    leave()


def watchdog():
    """Runs from a timer, independent of the watcher: never leave the box in gaming mode."""
    st = load_state()
    if not st.get("active"):
        return
    until = st.get("manual_until")
    if until and time.time() < until:
        return
    fresh = False
    try:
        fresh = time.time() - json.load(open(STATUS))["updated"] < 30
    except Exception:
        pass
    sessions = wolf_sessions()
    # Wolf unreachable (crashed/stopped): nothing to protect. Watcher dead or stuck and no
    # session running: nobody else will restore normal mode.
    if sessions is None or (not fresh and not sessions):
        print("watchdog: leaving gaming mode")
        leave()
        write_status(sessions)


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "status"
    if cmd == "watch":
        watch()
    elif cmd in ("enter", "on"):
        hours = 4.0
        if "--hours" in sys.argv:
            hours = float(sys.argv[sys.argv.index("--hours") + 1])
        enter(manual_hours=hours)
        write_status(wolf_sessions())
    elif cmd in ("leave", "off"):
        leave()
        write_status(wolf_sessions())
    elif cmd == "watchdog":
        watchdog()
    elif cmd == "status":
        try:
            print(open(STATUS).read())
        except FileNotFoundError:
            print(json.dumps(write_status(wolf_sessions())))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
