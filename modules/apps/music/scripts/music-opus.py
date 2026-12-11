#!/usr/bin/env python3
"""music-opus: lossless -> Opus (VBR 192 kbps) conversion of the music library (docs/music-opus.md).

  music-opus mirror SRC DST     mirror a tree into DST (migration): lossless stereo -> .opus,
                                everything else copied as-is. Resumable, parallel, marker on completion.
  music-opus inplace ROOT       convert new lossless stereo files under ROOT in place (timer job):
                                skips files younger than --min-age, verifies, then removes the source.

Rules: lossless = codec flac, alac, ape, wavpack, tta, wmalossless or pcm_*, judged by the CODEC (an AAC
.m4a is lossy). Channels <= 2 are encoded (opusenc --bitrate 192 --vbr; Opus resamples to 48 kHz);
multichannel lossless and every lossy file are copied as-is, never re-encoded. Tags and embedded cover
art are carried over (FLAC straight into opusenc; other formats through ffmpeg -> FLAC pipe -> opusenc).
.cue files that name a converted file get the new extension. A file that fails to convert is copied
as-is (mirror) or left alone (inplace), and listed in errors.txt; it is never dropped.
"""
import argparse
import concurrent.futures as cf
import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time

OPUSENC = os.environ.get("OPUSENC", "opusenc")
FFMPEG = os.environ.get("FFMPEG", "ffmpeg")
FFPROBE = os.environ.get("FFPROBE", "ffprobe")
STATE_DIR = os.environ.get("MUSIC_OPUS_STATE", "/var/lib/music-opus")
MIGRATION_DIR = os.environ.get("MUSIC_MIGRATION_STATE", "/var/lib/music-migration")
BITRATE = os.environ.get("MUSIC_OPUS_BITRATE", "192")
OWNER = (int(os.environ.get("MUSIC_UID", "1000")), int(os.environ.get("MUSIC_GID", "1001")))
CELLARR_URL = os.environ.get("CELLARR_URL", "")
CELLARR_KEYFILE = os.environ.get("CELLARR_KEYFILE", "")

PROBE_EXTS = {".flac", ".m4a", ".mp4", ".wav", ".wave", ".ape", ".wv", ".aif", ".aiff", ".aifc", ".wma", ".tta", ".w64"}
LOSSLESS = {"flac", "alac", "ape", "wavpack", "tta", "wmalossless"}
CUE_EXTS = "flac|m4a|ape|wav|wv|aiff|aif|tta|wma"
DURATION_TOL = 1.0
TMP_SUFFIX = ".opus-part"

lock = threading.Lock()
stats = dict(seen=0, converted=0, copied=0, skipped=0, failed=0, bytes_in=0, bytes_out=0)
errors = []


def log(msg):
    print(time.strftime("%H:%M:%S ") + msg, flush=True)


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, errors="replace", **kw)


def probe(path):
    """-> dict(codec, channels, rate, duration, pic, tags) or None when ffprobe cannot read it."""
    r = run([FFPROBE, "-v", "error", "-print_format", "json", "-show_streams", "-show_format", path])
    if r.returncode != 0:
        return None
    try:
        j = json.loads(r.stdout)
    except ValueError:
        return None
    a = next((s for s in j.get("streams", []) if s.get("codec_type") == "audio"), None)
    if not a:
        return None
    pic = any(s.get("codec_type") == "video" for s in j.get("streams", []))
    fmt = j.get("format", {})
    dur = fmt.get("duration") or a.get("duration")
    tags = {k.lower(): v for k, v in (fmt.get("tags") or {}).items()}
    tags.update({k.lower(): v for k, v in (a.get("tags") or {}).items()})
    return dict(codec=a.get("codec_name", ""), channels=int(a.get("channels") or 0),
                rate=int(a.get("sample_rate") or 0), duration=float(dur) if dur else None, pic=pic, tags=tags)


def classify(path):
    """-> ('convert', probe) | ('copy', reason) | ('error', reason)."""
    ext = os.path.splitext(path)[1].lower()
    if ext not in PROBE_EXTS:
        return "copy", "not a lossless-capable container"
    p = probe(path)
    if p is None:
        return "error", "ffprobe could not read it"
    c = p["codec"]
    if not (c in LOSSLESS or c.startswith("pcm_")):
        return "copy", "lossy (%s)" % c
    if p["channels"] > 2 or p["channels"] < 1:
        return "copy", "%d channels, kept lossless" % p["channels"]
    if not p["duration"]:
        return "error", "no duration"
    return "convert", p


def chown(path, mode=None):
    try:
        os.chown(path, *OWNER)
    except PermissionError:
        pass
    if mode is not None:
        os.chmod(path, mode)


def encode(src, tmp, p):
    """src -> tmp (Opus). FLAC goes straight into opusenc, everything else through ffmpeg -> FLAC pipe."""
    enc = [OPUSENC, "--quiet", "--bitrate", BITRATE, "--vbr"]
    if p["codec"] == "flac" and src.lower().endswith(".flac"):
        r = run(enc + [src, tmp])
        if r.returncode == 0:
            return None
        err = "opusenc: " + r.stderr.strip()[-200:]
        if os.path.exists(tmp):
            os.unlink(tmp)
    else:
        err = None
    import tempfile
    with tempfile.TemporaryFile() as ferr_f:       # a file, not a pipe: a chatty decoder must never block on stderr
        ff = subprocess.Popen([FFMPEG, "-nostdin", "-v", "error", "-i", src, "-map", "0:a:0", "-map", "0:v?",
                               "-map_metadata", "0", "-c:a", "flac", "-compression_level", "0", "-c:v", "copy",
                               "-disposition:v", "attached_pic", "-f", "flac", "-"],
                              stdout=subprocess.PIPE, stderr=ferr_f)
        oe = subprocess.Popen(enc + ["-", tmp], stdin=ff.stdout, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        ff.stdout.close()
        oerr = oe.communicate()[1].decode("utf-8", "replace")
        ff.wait()
        ferr_f.seek(0)
        ferr = ferr_f.read()[-300:].decode("utf-8", "replace")
    if oe.returncode != 0 or ff.returncode != 0:
        return (err + "; " if err else "") + "ffmpeg|opusenc: " + (ferr.strip() + " " + oerr.strip())[-200:]
    return None


def verify(tmp, sp):
    d = probe(tmp)
    if d is None or d["codec"] != "opus":
        return "output is not readable Opus"
    if d["duration"] is None or abs(d["duration"] - sp["duration"]) > DURATION_TOL:
        return "duration %s vs %s" % (d["duration"], sp["duration"])
    for k in ("title", "artist", "album"):
        if k in sp["tags"] and k not in d["tags"]:
            return "tag %s lost" % k
    if sp["pic"] and not has_picture(tmp, d):
        return "cover art lost"
    return None


def has_picture(path, d):
    if d["pic"]:
        return True
    r = run([FFPROBE, "-v", "error", "-show_entries", "stream_tags:format_tags", "-of", "default=nw=1", path])
    return "metadata_block_picture" in r.stdout.lower()


def finish(tmp, final, src_st, mode=0o664):
    os.utime(tmp, (src_st.st_atime, src_st.st_mtime))
    chown(tmp, mode)
    os.rename(tmp, final)


def convert_file(src, final, p):
    """Encode+verify src into final atomically. Returns None or an error string."""
    st = os.stat(src)
    tmp = os.path.join(os.path.dirname(final), "." + os.path.basename(final) + TMP_SUFFIX)
    try:
        err = encode(src, tmp, p) or verify(tmp, p)
        if err:
            return err
        finish(tmp, final, st)
        return None
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def copy_file(src, final):
    st = os.stat(src)
    tmp = os.path.join(os.path.dirname(final), "." + os.path.basename(final) + TMP_SUFFIX)
    try:
        shutil.copyfile(src, tmp)
        finish(tmp, final, st)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def note_error(rel, why):
    with lock:
        stats["failed"] += 1
        errors.append((rel, why))
        with open(os.path.join(STATE_DIR, "errors.txt"), "a") as f:
            f.write("%s\t%s\t%s\n" % (time.strftime("%FT%TZ", time.gmtime()), rel, why))
    log("FAILED %s: %s" % (rel, why))


def bump(**kw):
    with lock:
        for k, v in kw.items():
            stats[k] += v


def dest_ok(src, final, p):
    """Is final an up-to-date product of src? (exists, not older than the source, duration matches)"""
    try:
        d, s = os.stat(final), os.stat(src)
    except OSError:
        return False
    if d.st_mtime + 1 < s.st_mtime:
        return False
    if p is None:                       # plain copy: same size
        return d.st_size == s.st_size
    if abs(d.st_mtime - s.st_mtime) > 2:
        return False
    q = probe(final)
    return bool(q and q["codec"] == "opus" and q["duration"] is not None and abs(q["duration"] - p["duration"]) <= DURATION_TOL)


def process_mirror_file(src, dst_dir, name, taken_stems, rel):
    ext = os.path.splitext(name)[1]
    kind, info = classify(src)
    if kind == "convert":
        stem = os.path.splitext(name)[0]
        out_name = stem + ".opus"
        if taken_stems.get(stem, 0) > 1 and ext.lower() != ".flac":
            out_name = name + ".opus"              # a.flac and a.m4a in one folder: keep both
        final = os.path.join(dst_dir, out_name)
        if dest_ok(src, final, info):
            bump(skipped=1)
            return name, out_name
        err = convert_file(src, final, info)
        if err:
            note_error(rel, "convert failed, copied as-is: " + err)
            copy_file(src, os.path.join(dst_dir, name))
            bump(copied=1)
            return name, name
        bump(converted=1, bytes_in=os.path.getsize(src), bytes_out=os.path.getsize(final))
        return name, out_name
    final = os.path.join(dst_dir, name)
    if kind == "error":
        note_error(rel, kind + ": " + info + "; copied as-is")
    if dest_ok(src, final, None):
        bump(skipped=1)
        return name, name
    copy_file(src, final)
    bump(copied=1)
    return name, name


def fix_cue(src, final, mapping):
    """Copy a .cue, pointing FILE lines at converted names."""
    with open(src, "rb") as f:
        data = f.read()

    def sub(m):
        fn = (m.group(2) + b"." + m.group(3)).decode("utf-8", "replace")
        new = mapping.get(fn)
        if new and new != fn:
            return m.group(1) + new.encode("utf-8") + m.group(4)
        return m.group(0)
    new = re.sub(rb'(?im)^(\s*FILE\s+")([^"]+)\.(' + CUE_EXTS.encode() + rb')(")', sub, data)
    tmp = os.path.join(os.path.dirname(final), "." + os.path.basename(final) + TMP_SUFFIX)
    with open(tmp, "wb") as f:
        f.write(new)
    finish(tmp, final, os.stat(src))


def mirror(src_root, dst_root, workers, limit):
    os.makedirs(dst_root, exist_ok=True)
    sem = threading.BoundedSemaphore(workers * 4)
    futs = []
    ex = cf.ThreadPoolExecutor(max_workers=workers)
    cues = []                                   # (src, final_dir, name, mapping-future-list)

    def job(*a):
        try:
            return process_mirror_file(*a)
        except Exception as e:   # never lose the walk to one bad file
            note_error(a[4], "exception: %r" % (e,))
            return a[2], a[2]
        finally:
            sem.release()

    def walk(sdir, ddir, rel):
        try:
            entries = sorted(os.scandir(sdir), key=lambda e: e.name)
        except OSError as e:
            note_error(rel or ".", "cannot read directory: %s" % e)
            return
        if not os.path.isdir(ddir):
            os.makedirs(ddir, exist_ok=True)
            chown(ddir, 0o775)
        files = [e for e in entries if e.is_file(follow_symlinks=False)]
        stems = {}
        for e in files:
            if os.path.splitext(e.name)[1].lower() in PROBE_EXTS:
                s = os.path.splitext(e.name)[0]
                stems[s] = stems.get(s, 0) + 1
        mine = []
        for e in files:
            if e.name.startswith(".") and e.name.endswith(TMP_SUFFIX):
                continue
            if limit and stats["seen"] >= limit:
                break
            bump(seen=1)
            r = (rel + "/" if rel else "") + e.name
            if e.name.lower().endswith(".cue"):
                cues.append((e.path, ddir, e.name, mine))
                continue
            sem.acquire()
            f = ex.submit(job, e.path, ddir, e.name, stems, r)
            mine.append(f)
            futs.append(f)
        for e in entries:
            if e.is_dir(follow_symlinks=False):
                walk(e.path, os.path.join(ddir, e.name), (rel + "/" if rel else "") + e.name)
            elif e.is_symlink():
                pass
        # cue sheets of this directory once its files are decided
        for c in [c for c in cues if c[3] is mine]:
            cues.remove(c)
            mapping = dict(f.result() for f in mine)
            final = os.path.join(c[1], c[2])
            try:
                if not (os.path.exists(final) and os.path.getmtime(final) + 1 >= os.path.getmtime(c[0])):
                    fix_cue(c[0], final, mapping)
                bump(copied=1)
            except Exception as ex2:
                note_error((rel + "/" if rel else "") + c[2], "cue: %r" % (ex2,))

    stop = threading.Event()

    def reporter():
        t0 = time.time()
        while not stop.wait(30):
            report(t0)
    threading.Thread(target=reporter, daemon=True).start()
    t0 = time.time()
    walk(src_root, dst_root, "")
    for f in futs:
        f.result()
    stop.set()
    report(t0, final=True)


def report(t0, final=False):
    with lock:
        s = dict(stats)
    el = max(time.time() - t0, 1)
    line = ("%s: seen=%d converted=%d copied=%d skipped=%d failed=%d in=%.1fGB out=%.1fGB %.1f files/s" % (
        "DONE" if final else "progress", s["seen"], s["converted"], s["copied"], s["skipped"], s["failed"],
        s["bytes_in"] / 1e9, s["bytes_out"] / 1e9, (s["converted"] + s["copied"] + s["skipped"]) / el))
    log(line)
    if final:   # convention: modules/base/log-watcher (docs/log-watcher.md): a unit that can finish with failures says so
        log("HOMELAB_RESULT failed=%d converted=%d copied=%d seen=%d errors_file=%s/errors.txt"
            % (s["failed"], s["converted"], s["copied"], s["seen"], STATE_DIR))
    try:
        with open(os.path.join(STATE_DIR, "progress.json"), "w") as f:
            json.dump(dict(s, elapsed=int(el), updated=int(time.time()), final=final), f)
    except OSError:
        pass


# ----------------------------------------------------------------------------- in place
def inplace(root, min_age, workers, limit):
    failed_path = os.path.join(STATE_DIR, "failed.json")
    try:
        failed = json.load(open(failed_path))
    except (OSError, ValueError):
        failed = {}
    now = time.time()
    cands = []
    for dp, dns, fns in os.walk(root):
        dns[:] = [d for d in dns if not d.startswith(".")]
        for n in fns:
            if n.startswith(".") or os.path.splitext(n)[1].lower() not in PROBE_EXTS:
                continue
            p = os.path.join(dp, n)
            try:
                st = os.stat(p)
            except OSError:
                continue
            if now - st.st_mtime < min_age:
                continue
            key = os.path.relpath(p, root)
            if failed.get(key) == [int(st.st_mtime), st.st_size]:
                continue
            cands.append((p, key, st))
    log("inplace: %d candidate files by extension under %s" % (len(cands), root))
    converted_dirs = {}
    done = 0

    def one(item):
        p, key, st = item
        kind, info = classify(p)
        if kind == "copy":
            return None
        if kind == "error":
            note_error(key, info)
            failed[key] = [int(st.st_mtime), st.st_size]
            return None
        dirn, name = os.path.split(p)
        stem = os.path.splitext(name)[0]
        final = os.path.join(dirn, stem + ".opus")
        if os.path.exists(final) and not dest_ok(p, final, info):
            final = os.path.join(dirn, name + ".opus")
        if not dest_ok(p, final, info):
            err = convert_file(p, final, info)
            if err:
                note_error(key, "in-place convert failed, source kept: " + err)
                failed[key] = [int(st.st_mtime), st.st_size]
                return None
        # verified: the source goes (re-check it was not modified meanwhile)
        st2 = os.stat(p)
        if st2.st_mtime != st.st_mtime or st2.st_size != st.st_size:
            os.unlink(final)
            return None
        os.unlink(p)
        bump(converted=1, bytes_in=st.st_size, bytes_out=os.path.getsize(final))
        with lock:
            converted_dirs.setdefault(dirn, {})[name] = os.path.basename(final)
        return final

    with cf.ThreadPoolExecutor(max_workers=workers) as ex:
        n = 0
        for r in ex.map(lambda it: safe(one, it), cands if not limit else cands[:limit]):
            n += 1
    for dirn, mapping in converted_dirs.items():
        for c in os.listdir(dirn):
            if c.lower().endswith(".cue") and not c.startswith("."):
                cp = os.path.join(dirn, c)
                try:
                    st = os.stat(cp)
                    fix_cue(cp, cp, mapping)
                except Exception as e:
                    note_error(os.path.relpath(cp, root), "cue: %r" % (e,))
    try:
        json.dump(failed, open(failed_path, "w"))
    except OSError:
        pass
    report(now, final=True)
    if stats["converted"] and CELLARR_URL and CELLARR_KEYFILE:
        rescan_cellarr()


def safe(fn, it):
    try:
        return fn(it)
    except Exception as e:
        note_error(it[1], "exception: %r" % (e,))
        return None


def rescan_cellarr():
    """Ask cellarr (Lidarr API) to rescan so it maps the new .opus files (never triggers a download)."""
    import urllib.request
    try:
        key = open(CELLARR_KEYFILE).read().strip()
        req = urllib.request.Request(CELLARR_URL.rstrip("/") + "/api/v1/command", method="POST",
                                     data=json.dumps({"name": "RescanFolders"}).encode(),
                                     headers={"X-Api-Key": key, "Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=20).read()
        log("cellarr: RescanFolders requested")
    except Exception as e:
        log("cellarr rescan not requested (%s)" % type(e).__name__)


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="mode", required=True)
    m = sub.add_parser("mirror")
    m.add_argument("src")
    m.add_argument("dst")
    m.add_argument("--workers", type=int, default=6)
    m.add_argument("--limit", type=int, default=0, help="test only: no completion marker")
    m.add_argument("--marker", default=os.path.join(MIGRATION_DIR, "transcode-complete"))
    i = sub.add_parser("inplace")
    i.add_argument("root")
    i.add_argument("--workers", type=int, default=3)
    i.add_argument("--min-age", type=int, default=30, help="minutes since last modification")
    i.add_argument("--limit", type=int, default=0)
    a = ap.parse_args()
    os.makedirs(STATE_DIR, exist_ok=True)
    lockf = open(os.path.join(STATE_DIR, "lock-" + a.mode), "w")
    try:
        fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        log("another music-opus %s run is active" % a.mode)
        return 0
    if a.mode == "mirror":
        if not os.path.isdir(a.src) or not os.listdir(a.src):
            log("source %s missing or empty" % a.src)
            return 1
        mirror(a.src, a.dst, a.workers, a.limit)
        if not a.limit:
            os.makedirs(os.path.dirname(a.marker), exist_ok=True)
            with open(a.marker, "w") as f:
                f.write(time.strftime("%FT%TZ", time.gmtime()) + " failed=%d\n" % stats["failed"])
            log("completion marker written: %s (failures were copied as-is, see %s/errors.txt)" % (a.marker, STATE_DIR))
    else:
        inplace(a.root, a.min_age * 60, a.workers, a.limit)
    return 0


sys.exit(main())
