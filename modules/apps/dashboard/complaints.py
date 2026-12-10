#!/usr/bin/env python3
"""homelab-complaints: list and resolve complaints from the dashboard (run with sudo)."""
import argparse
import fcntl
import json
import os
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
            elif "id" in r and "event" not in r and r["id"] not in items:
                items[r["id"]] = r
                order.append(r["id"])
    return [items[i] for i in order]


def close(cid, status, note):
    if not os.path.exists(FILE):
        sys.exit("no complaints file")
    ids = [c["id"] for c in load()]
    match = [i for i in ids if i == cid] or [i for i in ids if i.startswith(cid)]
    if len(match) != 1:
        sys.exit("no unique complaint matches %r" % cid)
    rec = {"event": "update", "id": match[0], "status": status, "note": note,
           "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
    with open(FILE, "a") as f:     # append only: never creates, never rewrites
        fcntl.flock(f, fcntl.LOCK_EX)
        f.write(json.dumps(rec, separators=(",", ":")) + "\n")
    print("%s -> %s" % (match[0], status))


def main():
    ap = argparse.ArgumentParser(prog="homelab-complaints")
    sub = ap.add_subparsers(dest="cmd", required=True)
    ls = sub.add_parser("list")
    ls.add_argument("--open", action="store_true")
    ls.add_argument("--json", action="store_true")
    for name in ("resolve", "wontfix"):
        p = sub.add_parser(name)
        p.add_argument("id")
        p.add_argument("note")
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
            if c.get("note"):
                print("    note: " + c["note"])
    else:
        close(a.id, "resolved" if a.cmd == "resolve" else "wontfix", a.note)


main()
