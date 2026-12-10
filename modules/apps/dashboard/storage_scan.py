#!/usr/bin/env python3
"""homelab-storage-scan: per-folder storage sizes for mixed ZFS datasets (daily, idle IO).

One pass per dataset collects BOTH allocated bytes (st_blocks*512, i.e. compressed on-disk)
and apparent bytes (st_size) per folder at depth 2. A dataset is rescanned only when its
`used`/`logicalused` moved by 1% or more since the last scan, or the last scan is older than
7 days (a scan walks every inode and so wakes the HDDs). Read-only; writes one JSON cache.

Env: SCAN_DATASETS (json list), SCAN_OUT, SCAN_ZFS, SCAN_MAX_SECONDS, SCAN_FORCE=1.
"""
import json
import os
import subprocess
import sys
import time

DATASETS = json.loads(os.environ.get("SCAN_DATASETS", "[]"))
OUT = os.environ.get("SCAN_OUT", "/var/lib/homelab-storage-scan/storage.json")
ZFS = os.environ.get("SCAN_ZFS", "zfs")
MAX_SECONDS = int(os.environ.get("SCAN_MAX_SECONDS", "3600"))
FORCE = os.environ.get("SCAN_FORCE") == "1"
CHANGE = 0.01
MAX_AGE = 7 * 86400


class Timeout(Exception):
    pass


def zfs_props(ds):
    r = subprocess.run([ZFS, "list", "-Hp", "-o", "name,used,logicalused,mountpoint", ds],
                       capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        return None
    n, used, lused, mp = r.stdout.strip().split("\t")
    return {"used": int(used), "logicalused": int(lused), "mountpoint": mp}


def mounts():
    out = []
    for ln in open("/proc/self/mountinfo"):
        p = ln.split()
        i = p.index("-")
        out.append((p[4].replace("\\040", " "), p[i + 1], p[i + 2]))   # target, fstype, source
    return out


def scan_root(ds, mp):
    """A mount of the dataset with no other mounts below it (the music migration binds an
    old-pool dataset inside tank/media; the real copy is reachable at a second, clean mount)."""
    ms = mounts()
    clean = [t for t, fs, src in ms if fs == "zfs" and src == ds
             and not any(o != t and o.startswith(t.rstrip("/") + "/") for o, _, _ in ms)]
    return clean[0] if clean and mp not in clean else mp


def walk(root, deadline):
    root_dev = os.stat(root).st_dev
    agg, seen, nfiles = {}, set(), 0
    stack = [(root, ())]
    while stack:
        path, rel = stack.pop()
        if time.time() > deadline:
            raise Timeout()
        key = "/".join(rel[:2]) if rel else "."
        if len(rel) == 1:
            key = rel[0] + "/(files)"
        try:
            it = os.scandir(path)
        except OSError:
            continue
        with it:
            for e in it:
                try:
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if e.is_dir(follow_symlinks=False):
                    if st.st_dev == root_dev:
                        stack.append((e.path, rel + (e.name,)))
                    continue
                if st.st_nlink > 1:
                    if (st.st_dev, st.st_ino) in seen:
                        continue
                    seen.add((st.st_dev, st.st_ino))
                a = agg.setdefault(key, [0, 0, 0])
                a[0] += st.st_blocks * 512
                a[1] += st.st_size
                a[2] += 1
                nfiles += 1
    return agg, nfiles


def main():
    try:
        old = json.load(open(OUT))
    except (OSError, ValueError):
        old = {}
    new = {"datasets": dict(old.get("datasets", {}))}
    t_all = time.time()
    deadline_all = t_all + MAX_SECONDS
    for ds in DATASETS:
        props = zfs_props(ds)
        if not props or props["mountpoint"] in ("none", "-", "legacy"):
            print("%s: not available, skipped" % ds)
            continue
        prev = new["datasets"].get(ds)
        if prev and not FORCE and time.time() - prev["scanned"] < MAX_AGE:
            ch = max(abs(props[k] - prev[k]) / max(prev[k], 1) for k in ("used", "logicalused"))
            if ch < CHANGE:
                print("%s: unchanged (%.2f%%), kept scan from %s" % (
                    ds, ch * 100, time.strftime("%F %T", time.localtime(prev["scanned"]))))
                continue
        root = scan_root(ds, props["mountpoint"])
        t0 = time.time()
        try:
            agg, nfiles = walk(root, deadline_all)
        except Timeout:
            print("%s: hit the runtime cap, keeping old numbers" % ds)
            continue
        dur = time.time() - t0
        new["datasets"][ds] = {
            "scanned": int(time.time()), "duration": round(dur, 1), "root": root, "files": nfiles,
            "used": props["used"], "logicalused": props["logicalused"],
            "folders": sorted(({"path": k, "alloc": v[0], "apparent": v[1], "files": v[2]}
                               for k, v in agg.items()), key=lambda x: -x["alloc"])[:60]}
        print("%s: scanned %s, %d files, %.1fs" % (ds, root, nfiles, dur))
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    tmp = OUT + ".tmp"
    with open(tmp, "w") as f:
        json.dump(new, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, OUT)
    print("total %.1fs" % (time.time() - t_all))


if __name__ == "__main__":
    sys.exit(main())
