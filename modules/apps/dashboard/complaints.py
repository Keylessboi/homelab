#!/usr/bin/env python3
"""homelab-complaints: list, add, annotate and resolve complaints (run with sudo).

File format (JSON lines, append only, backward compatible): a record with an "id" is a complaint
(optional "source": "dashboard" when absent, e.g. "log-watcher"); {"event":"update"} lines change
status and note; {"event":"note"} lines add a note without changing the status.
"""
import argparse
import fcntl
import json
import os
import secrets
import sys
import time

FILE = os.environ.get("HOMELAB_COMPLAINTS", "/var/lib/homelab-dashboard/complaints.jsonl")


def load():
    items, order = {}, []
    with open(FILE) as f:
        fcntl.flock(f, fcntl.LOCK_SH)
        for ln in f:
            try:
                r = json.loads(ln)
            except ValueError:
                continue
            if r.get("event") == "update" and r.get("id") in items:
                items[r["id"]].update(status=r["status"], note=r.get("note", ""), resolved_at=r.get("ts"))
            elif r.get("event") == "note" and r.get("id") in items:
                items[r["id"]].setdefault("notes", []).append({"ts": r.get("ts"), "text": r.get("note", "")})
            elif "id" in r and "event" not in r and r["id"] not in items:
                items[r["id"]] = r
                order.append(r["id"])
    return [items[i] for i in order]


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def append(rec):
    with open(FILE, "a") as f:     # append only: never rewrites
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(json.dumps(rec, separators=(",", ":")) + "\n")


def match_id(cid):
    if not os.path.exists(FILE):
        sys.exit("no complaints file")
    ids = [c["id"] for c in load()]
    match = [i for i in ids if i == cid] or [i for i in ids if i.startswith(cid)]
    if len(match) != 1:
        sys.exit("no unique complaint matches %r" % cid)
    return match[0]


def close(cid, status, note):
    cid = match_id(cid)
    append({"event": "update", "id": cid, "status": status, "note": note, "ts": now()})
    print("%s -> %s" % (cid, status))


def add_note(cid, note):
    cid = match_id(cid)
    append({"event": "note", "id": cid, "note": note[:4000], "ts": now()})
    print("%s noted" % cid)


def add(source, app, severity, text):
    """File a new complaint (same record shape as the dashboard form; submitter = source)."""
    d = os.path.dirname(FILE)
    os.makedirs(d, exist_ok=True)
    new = not os.path.exists(FILE)
    rec = {"id": time.strftime("%Y%m%d-%H%M%S") + "-" + secrets.token_hex(2), "ts": now(),
           "epoch": int(time.time()), "submitter": source, "source": source, "app": app,
           "severity": severity, "text": text[:2000], "status": "open"}
    append(rec)
    if new:   # the dashboard runs as a dynamic user that owns the directory: keep the file readable to it
        st = os.stat(d)
        os.chown(FILE, st.st_uid, st.st_gid)
        os.chmod(FILE, 0o640)
    print(rec["id"])


def main():
    ap = argparse.ArgumentParser(prog="homelab-complaints")
    sub = ap.add_subparsers(dest="cmd", required=True)
    ls = sub.add_parser("list")
    ls.add_argument("--open", action="store_true")
    ls.add_argument("--json", action="store_true")
    for name in ("resolve", "wontfix", "note"):
        p = sub.add_parser(name)
        p.add_argument("id")
        p.add_argument("note")
    p = sub.add_parser("add", help="file a complaint from a tool (prints the new id)")
    p.add_argument("--source", default="cli")
    p.add_argument("--app", default="other")
    p.add_argument("--severity", default="broken", choices=("annoying", "broken", "urgent"))
    p.add_argument("text")
    a = ap.parse_args()
    if a.cmd == "list":
        if not os.path.exists(FILE):
            print("no complaints")
            return
        for c in load():
            if a.open and c["status"] != "open":
                continue
            if a.json:
                print(json.dumps(c))
                continue
            print("[%s] %s  %s/%s  by %s  (%s)" % (c["id"], c["status"].upper(), c["app"],
                                                   c["severity"], c["submitter"], c["ts"]))
            print("    " + c["text"].replace("\n", "\n    "))
            for n in c.get("notes", []):
                print("    note (%s): %s" % (n["ts"], n["text"].replace("\n", "\n        ")))
            if c.get("note"):
                print("    resolution: " + c["note"])
    elif a.cmd == "add":
        add(a.source, a.app, a.severity, a.text)
    elif a.cmd == "note":
        add_note(a.id, a.note)
    else:
        close(a.id, "resolved" if a.cmd == "resolve" else "wontfix", a.note)


main()
