#!/usr/bin/env python3
"""homelab-game-install: put a game the owner already has the right to use into the library
and make it playable in the streamed Steam session.

  homelab-game-install <url|magnet|path> [--name NAME] [--exe REL] [--compat TOOL]
                       [--keep-download] [--timeout HOURS] [--dry-run]
  homelab-game-install sync                  (re)write the Steam shortcuts of all library games
  homelab-game-install list
  homelab-game-install remove NAME --yes     unregister and delete /games/library/NAME
  homelab-game-install selftest

Sources: an http(s) URL (curl), a magnet link / .torrent URL / .torrent file (the qBittorrent
behind the VPN, category "games", save path <games>/incoming; credentials come from sops and
are never printed), or a local file or directory. Supported contents: GOG / itch / Humble
DRM-free Windows installers built with Inno Setup (unpacked with innoextract, no Wine needed),
zip/7z/tar archives of a ready-to-run game, and native Linux archives. The game lands in
<games>/library/NAME and is registered as a Steam "non-Steam game" that runs through Proton
(compat tool default proton_experimental). DRM-free copies only: nothing here touches
licences or protections.
Exit codes: 0 done, 2 usage/unsupported input, 3 installed but Steam registration deferred
(a stream is running or Steam was never logged in; run `sync` later).
"""
import argparse
import http.cookiejar
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zlib

CONF = json.load(open(os.environ.get("HOMELAB_GAMING_CONF", "/etc/homelab-gaming.json")))
GAMES = CONF["gamesRoot"]
LIB = GAMES + "/library"
INCOMING = GAMES + "/incoming"
REGISTRY = GAMES + "/registry.json"
UID, GID = CONF["gamerUid"], CONF["gamerGid"]
CONTAINER_LIB = "/games"  # where Wolf mounts LIB inside the Steam container
STATE = CONF["wolfState"]
TAG = "homelab"


def die(msg, code=2):
    print("error: " + msg, file=sys.stderr)
    sys.exit(code)


def log(msg):
    print(msg, flush=True)


# ---------------------------------------------------------------- binary / text VDF
def bvdf_load(data):
    """Binary VDF (shortcuts.vdf) to nested dicts. Only types 0 (map), 1 (str), 2 (int32)."""
    pos = 0

    def cstr():
        nonlocal pos
        end = data.index(b"\0", pos)
        s = data[pos:end].decode("utf-8", "replace")
        pos = end + 1
        return s

    def mapping():
        nonlocal pos
        out = {}
        while True:
            t = data[pos]
            pos += 1
            if t == 8:
                return out
            k = cstr()
            if t == 0:
                out[k] = mapping()
            elif t == 1:
                out[k] = cstr()
            elif t == 2:
                out[k] = struct.unpack_from("<I", data, pos)[0]
                pos += 4
            else:
                raise ValueError(f"unsupported VDF type {t} for key {k}")

    return mapping()


def bvdf_dump(d):
    out = bytearray()
    for k, v in d.items():
        kb = str(k).encode() + b"\0"
        if isinstance(v, dict):
            out += b"\0" + kb + bvdf_dump(v)
        elif isinstance(v, int):
            out += b"\2" + kb + struct.pack("<I", v & 0xFFFFFFFF)
        else:
            out += b"\1" + kb + str(v).encode() + b"\0"
    return bytes(out) + b"\x08"


def tvdf_load(text):
    toks = re.findall(r'"((?:[^"\\]|\\.)*)"|([{}])', text)
    pos = 0

    def unesc(s):
        return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), s)

    def block():
        nonlocal pos
        out = {}
        while pos < len(toks):
            s, brace = toks[pos]
            pos += 1
            if brace == "}":
                return out
            key = unesc(s)
            s2, b2 = toks[pos]
            pos += 1
            if b2 == "{":
                out[key] = block()
            else:
                out[key] = unesc(s2)
        return out

    return block()


def tvdf_dump(d, depth=0):
    def esc(s):
        return str(s).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")

    t = "\t" * depth
    out = []
    for k, v in d.items():
        if isinstance(v, dict):
            out.append(f'{t}"{esc(k)}"\n{t}{{\n{tvdf_dump(v, depth + 1)}{t}}}\n')
        else:
            out.append(f'{t}"{esc(k)}"\t\t"{esc(v)}"\n')
    return "".join(out)


def shortcut_appid(exe_quoted, name):
    return (zlib.crc32((exe_quoted + name).encode()) | 0x80000000) & 0xFFFFFFFF


# ---------------------------------------------------------------- registry
def load_registry():
    try:
        return json.load(open(REGISTRY))
    except FileNotFoundError:
        return {"games": {}}


def save_registry(reg):
    tmp = REGISTRY + ".tmp"
    with open(tmp, "w") as f:
        json.dump(reg, f, indent=1, sort_keys=True)
    os.chmod(tmp, 0o644)
    os.replace(tmp, REGISTRY)


# ---------------------------------------------------------------- helpers
def run(cmd, **kw):
    log("+ " + " ".join(cmd))
    return subprocess.run(cmd, check=True, **kw)


def chown_tree(path):
    for root, dirs, files in os.walk(path):
        for n in dirs + files:
            try:
                os.lchown(os.path.join(root, n), UID, GID)
            except OSError:
                pass
    os.lchown(path, UID, GID)


def slug(name):
    s = re.sub(r"[^A-Za-z0-9._ -]+", "", name).strip().strip(".")
    s = re.sub(r"\s+", " ", s)
    if not s:
        die("empty game name; pass --name")
    return s


def steam_busy():
    r = subprocess.run(["podman", "ps", "--filter", "name=WolfSteam", "--format", "{{.Names}}"],
                       capture_output=True, text=True)
    return bool(r.stdout.strip())


def steam_dirs():
    """Steam install dirs (.../.local/share/Steam) of every Wolf client. Wolf keeps one home per
    client (<state>/<client app_state_folder>/Steam); ask the API and also glob, so a layout
    change does not hide the login."""
    import http.client
    import socket
    import glob

    homes = set(glob.glob(f"{STATE}/Steam") + glob.glob(f"{STATE}/*/Steam") + glob.glob(f"{STATE}/profile_data/*/Steam")
                + glob.glob(f"{STATE}/profile_data/*/*/Steam"))
    try:
        class Conn(http.client.HTTPConnection):
            def connect(self):
                self.sock = socket.socket(socket.AF_UNIX)
                self.sock.settimeout(3)
                self.sock.connect(CONF["wolfSocket"])
        c = Conn("localhost")
        c.request("GET", "/api/v1/clients")
        for cl in json.loads(c.getresponse().read()).get("clients", []):
            homes.add(os.path.join(STATE, cl.get("app_state_folder", ""), "Steam"))
    except Exception:
        pass
    out = [h + "/.local/share/Steam" for h in sorted(homes) if os.path.isdir(h + "/.local/share/Steam")]
    return out


def userdata_dirs():
    out = []
    for sd in steam_dirs():
        base = sd + "/userdata"
        if os.path.isdir(base):
            out += [os.path.join(base, d) for d in sorted(os.listdir(base)) if d.isdigit() and d != "0"]
    return out


# ---------------------------------------------------------------- acquire
def qbit_session():
    env = {}
    for line in open(CONF["qbitEnvFile"]):
        if "=" in line:
            k, v = line.rstrip("\n").split("=", 1)
            env[k] = v
    jar = http.cookiejar.CookieJar()
    op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    base = CONF["qbitUrl"].rstrip("/")

    def call(path, data=None, headers=None, raw=None):
        body = raw if raw is not None else (urllib.parse.urlencode(data).encode() if data is not None else None)
        req = urllib.request.Request(base + path, body, headers or {})
        req.add_header("Referer", base)
        with op.open(req, timeout=60) as r:
            return r.read().decode()

    # qBittorrent 5 answers a good login with 204 and an empty body, a bad one with 200 "Fails."
    if call("/api/v2/auth/login", {"username": env["QBIT_USER"], "password": env["QBIT_PASS"]}).strip() not in ("", "Ok."):
        die("qBittorrent login failed (credentials from sops, not shown)", 1)
    return call


def fetch_torrent(src, name, timeout_h):
    call = qbit_session()
    dest = f"{INCOMING}/{name}"
    os.makedirs(dest, exist_ok=True)
    os.chmod(dest, 0o2775)
    os.lchown(dest, os.stat(INCOMING).st_uid, os.stat(INCOMING).st_gid)
    try:
        call("/api/v2/torrents/createCategory", {"category": "games", "savePath": INCOMING})
    except urllib.error.HTTPError:
        pass  # exists
    tag = "game-" + uuid.uuid4().hex[:8]
    fields = {"savepath": dest, "category": "games", "tags": tag, "autoTMM": "false"}
    if os.path.isfile(src):
        b = uuid.uuid4().hex
        parts = []
        for k, v in fields.items():
            parts.append(f'--{b}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
        parts.append(f'--{b}\r\nContent-Disposition: form-data; name="torrents"; filename="a.torrent"\r\n'
                     f'Content-Type: application/x-bittorrent\r\n\r\n'.encode() + open(src, "rb").read() + b"\r\n")
        parts.append(f"--{b}--\r\n".encode())
        res = call("/api/v2/torrents/add", headers={"Content-Type": "multipart/form-data; boundary=" + b},
                   raw=b"".join(parts))
    else:
        res = call("/api/v2/torrents/add", dict(fields, urls=src))
    if "Fail" in res:
        die("qBittorrent refused the torrent: " + res.strip()[:100], 1)
    log(f"queued in qBittorrent (tag {tag}), waiting for the download ...")
    deadline = time.time() + timeout_h * 3600
    done_states = {"uploading", "stalledUP", "pausedUP", "stoppedUP", "queuedUP", "forcedUP", "checkingUP"}
    last = -1
    while time.time() < deadline:
        info = json.loads(call("/api/v2/torrents/info?tag=" + tag))
        if info:
            t = info[0]
            pct = int(t["progress"] * 100)
            if pct != last and pct % 5 == 0:
                log(f"  {pct}%  {t['state']}")
                last = pct
            if t["progress"] >= 1 and t["state"] in done_states:
                return t["hash"], t["content_path"], call
            if t["state"] in ("error", "missingFiles"):
                die("qBittorrent reports " + t["state"], 1)
        time.sleep(15)
    die("download timeout; the torrent stays in qBittorrent (category games)", 1)


def fetch_http(url, name):
    dest = f"{INCOMING}/{name}"
    os.makedirs(dest, exist_ok=True)
    before = set(os.listdir(dest))
    run(["curl", "--fail", "--location", "--proto", "=https,http", "--retry", "5", "--continue-at", "-",
         "--remote-name", "--remote-header-name", "--output-dir", dest, "--", url])
    new = sorted(set(os.listdir(dest)) - before) or sorted(os.listdir(dest))
    if not new:
        die("download produced no file", 1)
    return dest


# ---------------------------------------------------------------- unpack
ARCHIVE_RE = re.compile(r"\.(zip|7z|tar|tar\.gz|tgz|tar\.xz|txz|tar\.bz2|tbz2)$", re.I)


def inno_installers(src):
    """GOG-style setup exes: setup_*.exe next to optional -N.bin parts."""
    if os.path.isfile(src):
        files = [src]
    else:
        files = [os.path.join(r, f) for r, _, fs in os.walk(src) for f in fs]
    exes = [f for f in files if f.lower().endswith(".exe")]
    named = [f for f in exes if re.search(r"setup|install", os.path.basename(f), re.I)]
    return sorted(named or exes), files


def unpack(src, dest):
    """Fill dest with the game files. Returns a description of what was done."""
    os.makedirs(dest)
    exes, files = inno_installers(src)
    archives = [f for f in files if ARCHIVE_RE.search(f)]
    if exes and not archives:
        inst = exes[0]
        r = subprocess.run(["innoextract", "--silent", "--exclude-temp", "-d", dest, inst],
                           capture_output=True, text=True)
        if r.returncode != 0:
            shutil.rmtree(dest, ignore_errors=True)
            die("this .exe is not an Inno Setup installer innoextract can unpack (" +
                (r.stderr.strip().splitlines() or ["?"])[-1][:120] + "). Install it by hand: see the "
                "fallback in docs/gaming.md (run the installer inside Steam under Proton).")
        app = os.path.join(dest, "app")
        if os.path.isdir(app):  # GOG: payload is under app/
            for n in os.listdir(app):
                shutil.move(os.path.join(app, n), os.path.join(dest, n))
            os.rmdir(app)
        return "innoextract " + os.path.basename(inst)
    if archives:
        a = archives[0]
        if re.search(r"\.zip$", a, re.I):
            run(["unzip", "-q", "-o", a, "-d", dest])
        elif re.search(r"\.7z$", a, re.I):
            run(["7zz", "x", "-y", "-o" + dest, a], stdout=subprocess.DEVNULL)
        else:
            run(["tar", "-xf", a, "-C", dest])
        flatten_single_dir(dest)
        return "archive " + os.path.basename(a)
    if os.path.isdir(src):  # already a ready-to-run game folder
        shutil.copytree(src, dest, dirs_exist_ok=True, symlinks=True)
        flatten_single_dir(dest)
        return "copied folder"
    shutil.rmtree(dest, ignore_errors=True)
    die("unsupported input (need an Inno Setup .exe, a zip/7z/tar archive, or a game folder)")


def flatten_single_dir(dest):
    names = os.listdir(dest)
    if len(names) == 1 and os.path.isdir(os.path.join(dest, names[0])):
        inner = os.path.join(dest, names[0])
        for n in os.listdir(inner):
            shutil.move(os.path.join(inner, n), os.path.join(dest, n))
        os.rmdir(inner)


# ---------------------------------------------------------------- find the executable
SKIP_EXE = re.compile(r"(unins\d*|uninstall|setup|install|vcredist|vc_redist|dxsetup|dotnet|redist|crashhandler|"
                      r"crashreport|unitycrash|launcherhelper|cefprocess|7z|notification_helper|touchup|oalinst)", re.I)


def find_exe(root, name):
    # GOG metadata names the primary play task exactly.
    for info in sorted(f for f in os.listdir(root) if re.match(r"goggame-\d+\.info$", f)):
        try:
            d = json.load(open(os.path.join(root, info)))
            tasks = [t for t in d.get("playTasks", []) if t.get("path")]
            prim = [t for t in tasks if t.get("isPrimary")] or tasks
            if prim:
                rel = prim[0]["path"].replace("\\", "/")
                if os.path.exists(os.path.join(root, rel)):
                    return rel, d.get("name")
        except Exception:
            pass
    cands = []
    for r, dirs, files in os.walk(root):
        depth = os.path.relpath(r, root).count(os.sep) if r != root else 0
        if depth > 2:
            dirs[:] = []
            continue
        for f in files:
            p = os.path.join(r, f)
            low = f.lower()
            if low.endswith(".exe") and not SKIP_EXE.search(low):
                cands.append((0, p))
            elif low in ("start.sh", "run.sh") or (os.access(p, os.X_OK) and not low.endswith((".so", ".dll", ".sh"))
                                                     and open(p, "rb").read(4) == b"\x7fELF"):
                cands.append((1, p))
    if not cands:
        return None, None
    toks = [t for t in re.split(r"\W+", name.lower()) if len(t) > 2]

    def score(c):
        pri, p = c
        base = os.path.basename(p).lower()
        return (-sum(t in base for t in toks), pri, os.path.relpath(p, root).count(os.sep), -os.path.getsize(p))

    best = sorted(cands, key=score)[0][1]
    return os.path.relpath(best, root), None


# ---------------------------------------------------------------- Steam registration
def sync_shortcuts(reg, quiet=False):
    """Make the managed non-Steam shortcuts match the registry. Returns True if written."""
    if steam_busy():
        log("a Steam session is running: registration deferred (run `homelab-game-install sync` after it ends)")
        return False
    uds = userdata_dirs()
    if not uds:
        log("Steam has not been logged in yet (no userdata): registration deferred; log in once in the "
            "stream, quit Steam, then run `homelab-game-install sync`")
        return False
    for ud in uds:
        cfgdir = ud + "/config"
        os.makedirs(cfgdir, exist_ok=True)
        path = cfgdir + "/shortcuts.vdf"
        cur = {"shortcuts": {}}
        if os.path.exists(path):
            try:
                cur = bvdf_load(open(path, "rb").read())
            except Exception as e:
                die(f"cannot parse {path}: {e}; not touching it", 1)
        entries = [v for _, v in sorted(cur.get("shortcuts", {}).items(), key=lambda kv: int(kv[0]))]
        keep = [e for e in entries if TAG not in (e.get("tags") or {}).values()]
        for name, g in sorted(reg["games"].items()):
            exe = '"%s"' % (f"{CONTAINER_LIB}/{name}/{g['exe']}")
            sub = os.path.dirname(g["exe"])
            start = '"%s"' % (f"{CONTAINER_LIB}/{name}" + (f"/{sub}" if sub else ""))
            appid = shortcut_appid(exe, name)
            g["appid"] = appid
            keep.append({
                "appid": appid, "AppName": name, "Exe": exe, "StartDir": start, "icon": "", "ShortcutPath": "",
                "LaunchOptions": g.get("launch_options", ""), "IsHidden": 0, "AllowDesktopConfig": 1,
                "AllowOverlay": 1, "OpenVR": 0, "Devkit": 0, "DevkitGameID": "", "DevkitOverrideAppID": 0,
                "LastPlayTime": 0, "FlatpakAppID": "", "tags": {"0": TAG},
            })
        doc = {"shortcuts": {str(i): e for i, e in enumerate(keep)}}
        tmp = path + ".tmp"
        with open(tmp, "wb") as f:
            f.write(bvdf_dump(doc))
        os.replace(tmp, path)
        os.lchown(path, UID, GID)
        # Proton for the shortcuts: Steam's CompatToolMapping, keyed by the shortcut app id.
        cfgv = ud.rsplit("/userdata/", 1)[0] + "/config/config.vdf"
        if os.path.exists(cfgv):
            if not os.path.exists(cfgv + ".homelab-bak"):
                shutil.copy2(cfgv, cfgv + ".homelab-bak")
            vdf = tvdf_load(open(cfgv, errors="replace").read())
            st = vdf.setdefault("InstallConfigStore", {}).setdefault("Software", {}) \
                .setdefault("Valve", {}).setdefault("Steam", {})
            m = st.setdefault("CompatToolMapping", {})
            for name, g in reg["games"].items():
                if g.get("compat"):
                    m[str(g["appid"])] = {"name": g["compat"], "config": "", "priority": "250"}
            tmp = cfgv + ".tmp"
            with open(tmp, "w") as f:
                f.write(tvdf_dump(vdf))
            os.replace(tmp, cfgv)
            os.lchown(cfgv, UID, GID)
        else:
            log("note: config.vdf not found; choose Proton once in the shortcut's Properties > Compatibility")
    for g in reg["games"].values():
        g["registered"] = True
    save_registry(reg)
    return True


# ---------------------------------------------------------------- commands
def cmd_install(a):
    os.makedirs(INCOMING, exist_ok=True)
    src_arg = a.source
    is_url = re.match(r"^https?://", src_arg, re.I)
    is_magnet = src_arg.startswith("magnet:")
    is_torrent_file = os.path.isfile(src_arg) and src_arg.lower().endswith(".torrent")
    is_torrent_url = bool(is_url and re.search(r"\.torrent(\?|$)", src_arg, re.I))
    if not (is_url or is_magnet or os.path.exists(src_arg)):
        die("source must be an http(s) URL, a magnet link, or an existing path")
    name = slug(a.name) if a.name else None
    work_name = name or "dl-" + uuid.uuid4().hex[:8]
    if a.dry_run:
        log(f"dry run: would fetch {'torrent' if (is_magnet or is_torrent_file or is_torrent_url) else 'file'} "
            f"into {INCOMING}/{work_name}, unpack into {LIB}/<name>, register in Steam")
        return 0
    qbit_hash = None
    call = None
    if is_magnet or is_torrent_file or is_torrent_url:
        qbit_hash, content, call = fetch_torrent(src_arg, work_name, a.timeout)
        src, dl_dir = content, f"{INCOMING}/{work_name}"
    elif is_url:
        dl_dir = fetch_http(src_arg, work_name)
        src = dl_dir
    else:
        src, dl_dir = os.path.abspath(src_arg), None
    tmp_dest = f"{LIB}/.tmp-{uuid.uuid4().hex[:8]}"
    os.makedirs(LIB, exist_ok=True)
    how = unpack(src, tmp_dest)
    rel_exe, info_name = (a.exe, None) if a.exe else find_exe(tmp_dest, name or work_name)
    if not name:
        name = slug(info_name or re.sub(r"^setup_|_\(?\d.*$", "", os.path.splitext(os.path.basename(src.rstrip("/")))[0])
                    .replace("_", " ").strip() or work_name)
    final = f"{LIB}/{name}"
    if os.path.exists(final):
        shutil.rmtree(tmp_dest, ignore_errors=True)
        die(f"{final} already exists (use `remove {name} --yes` first)")
    if not rel_exe or not os.path.exists(os.path.join(tmp_dest, rel_exe)):
        shutil.rmtree(tmp_dest, ignore_errors=True)
        die("could not find the game executable; re-run with --exe <path inside the game folder>")
    os.rename(tmp_dest, final)
    chown_tree(final)
    log(f"unpacked ({how}) to {final}; executable: {rel_exe}")
    reg = load_registry()
    reg["games"][name] = {"exe": rel_exe, "compat": a.compat, "added": int(time.time()), "registered": False}
    save_registry(reg)
    if not a.keep_download:
        if qbit_hash:
            call("/api/v2/torrents/delete", {"hashes": qbit_hash, "deleteFiles": "true"})
        elif dl_dir and dl_dir.startswith(INCOMING + "/"):
            shutil.rmtree(dl_dir, ignore_errors=True)
        if qbit_hash or dl_dir:
            log("download removed from incoming (use --keep-download to keep it)")
    if sync_shortcuts(reg):
        log(f"done: '{name}' is in the Steam library of the stream (non-Steam games). First launch builds a "
            f"Proton prefix, which takes a minute.")
        return 0
    return 3


def cmd_list(_):
    reg = load_registry()
    for n, g in sorted(reg["games"].items()):
        print(f"{n}\t{g['exe']}\t{'registered' if g.get('registered') else 'pending'}")
    return 0


def cmd_remove(a):
    reg = load_registry()
    if a.name not in reg["games"]:
        die("no such game; see `list`")
    if not a.yes:
        die(f"this deletes {LIB}/{a.name} (the Proton prefix and saves stay in the Steam state); pass --yes")
    del reg["games"][a.name]
    shutil.rmtree(f"{LIB}/{a.name}", ignore_errors=True)
    save_registry(reg)
    sync_shortcuts(reg)
    return 0


def cmd_sync(_):
    return 0 if sync_shortcuts(load_registry()) else 3


def cmd_selftest(_):
    d = {"shortcuts": {"0": {"appid": 2415236013, "AppName": "A B", "Exe": '"/games/x/y.exe"', "IsHidden": 0,
                             "tags": {"0": "homelab"}}}}
    assert bvdf_load(bvdf_dump(d)) == d, "binary vdf roundtrip"
    t = {"InstallConfigStore": {"Software": {"Valve": {"Steam": {"CompatToolMapping": {
        "1": {"name": "proton_experimental", "config": "", "priority": "250"}}, "path": "C:\\a\\\"b\""}}}}}
    assert tvdf_load(tvdf_dump(t)) == t, "text vdf roundtrip"
    assert shortcut_appid('"/games/x/y.exe"', "X") & 0x80000000
    with tempfile.TemporaryDirectory() as td:
        os.makedirs(td + "/sub")
        open(td + "/goggame-1.info", "w").write(json.dumps({"name": "Demo", "playTasks": [
            {"isPrimary": True, "path": "sub\\demo.exe"}]}))
        open(td + "/sub/demo.exe", "w").write("x")
        open(td + "/unins000.exe", "w").write("x")
        assert find_exe(td, "demo") == ("sub/demo.exe", "Demo"), find_exe(td, "demo")
    print("selftest ok")
    return 0


def main():
    argv = sys.argv[1:]
    if argv and argv[0] in ("sync", "list", "remove", "selftest"):
        p = argparse.ArgumentParser(prog="homelab-game-install " + argv[0])
        if argv[0] == "remove":
            p.add_argument("name")
            p.add_argument("--yes", action="store_true")
        a = p.parse_args(argv[1:])
        return {"sync": cmd_sync, "list": cmd_list, "remove": cmd_remove, "selftest": cmd_selftest}[argv[0]](a)
    p = argparse.ArgumentParser(prog="homelab-game-install", description=__doc__.split("\n\n")[0])
    p.add_argument("source", help="http(s) URL, magnet link, .torrent file/URL, or local path")
    p.add_argument("--name", help="game name shown in Steam (default: from GOG metadata or file name)")
    p.add_argument("--exe", help="executable relative to the game folder (default: detected)")
    p.add_argument("--compat", default="proton_experimental", help="Steam compat tool (default proton_experimental; "
                   "'' for native Linux games)")
    p.add_argument("--keep-download", action="store_true")
    p.add_argument("--timeout", type=float, default=24, help="hours to wait for a torrent")
    p.add_argument("--dry-run", action="store_true")
    if os.geteuid() != 0 and "--dry-run" not in argv:
        die("run as root (sudo homelab-game-install ...)")
    return cmd_install(p.parse_args(argv))


if __name__ == "__main__":
    sys.exit(main())
