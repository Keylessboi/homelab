# Follows Wolf's journal and keeps the newest Moonlight pairing URL in /run/wolf-pin/latest.json
# ({"url": ..., "ts": unix seconds}). Wolf logs "Insert pin at http://<lan-ip>:47989/pin/#<secret>"
# once per pairing attempt; the dashboard (/moonlight-pin) redirects the owner to it.
import json
import os
import re
import subprocess
import sys
import tempfile

OUT = os.environ.get("PIN_OUT", "/run/wolf-pin/latest.json")
JOURNALCTL = os.environ.get("PIN_JOURNALCTL", "journalctl")
UNIT = os.environ.get("PIN_UNIT", "podman-wolf")
BACKLOG = os.environ.get("PIN_BACKLOG", "-10min")  # replayed on start so a restart keeps the link

ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
LINE = re.compile(r"^(\d+(?:\.\d+)?) \S+ \S+?: (.*)$")  # journalctl -o short-unix
URL = re.compile(r"Insert pin at (\S+)")
VALID = re.compile(r"^http://[0-9.]+:47989/pin/#[0-9A-F]+$")


def parse(line):
    """Return (ts, url) for a valid pairing line, else None."""
    m = LINE.match(ANSI.sub("", line).strip())
    if not m:
        return None
    u = URL.search(m.group(2))
    if not u or not VALID.match(u.group(1)):
        return None
    return int(float(m.group(1))), u.group(1)


def write(ts, url):
    d = os.path.dirname(OUT)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".latest.")
    with os.fdopen(fd, "w") as f:
        json.dump({"url": url, "ts": ts}, f)
    os.chmod(tmp, 0o640)
    os.replace(tmp, OUT)


def main():
    p = subprocess.Popen(
        [JOURNALCTL, "-u", UNIT, "--since", BACKLOG, "-f", "-o", "short-unix", "--no-pager"],
        stdout=subprocess.PIPE, text=True, errors="replace")
    for line in p.stdout:
        r = parse(line)
        if r:
            write(*r)
    return p.wait() or 1  # journalctl ended: exit non-zero so systemd restarts us


if __name__ == "__main__":
    sys.exit(main())
