"""The ONLY code that talks to GitHub with the upstream-issue token (shared by the dashboard's Post button
and leakwatch's automatic report). Re-redacts right before sending; refuses anything that is not a plain
issue or comment on a public owner/name repo. Stdlib only."""
import json
import re
import urllib.error
import urllib.request

from redact import redact

REPO_RX = re.compile(r"^[A-Za-z0-9_.-]{1,39}/[A-Za-z0-9_.-]{1,100}$")
API = "https://api.github.com"


def payload(d):
    """What would be sent, exactly: (path, json body, shown title, shown body)."""
    if not REPO_RX.match(d.get("repo", "")):
        raise ValueError("bad repo")
    body, _ = redact(d.get("body", ""))
    if d.get("kind") == "comment":
        n = d.get("issue_number")
        if not (isinstance(n, int) and 0 < n < 10**8):
            raise ValueError("bad issue number")
        return "/repos/%s/issues/%d/comments" % (d["repo"], n), {"body": body}, "", body
    title, _ = redact(d.get("title", ""))
    if not title.strip():
        raise ValueError("empty title")
    return "/repos/%s/issues" % d["repo"], {"title": title, "body": body}, title, body


def post(d, token):
    """Returns (True, html_url) or (False, error text without the token)."""
    try:
        path, data, _, _ = payload(d)
    except ValueError as e:
        return False, str(e)
    req = urllib.request.Request(API + path, data=json.dumps(data).encode(), method="POST", headers={
        "Authorization": "Bearer " + token, "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "homelab-leakwatch", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return True, json.load(r).get("html_url", "")
    except urllib.error.HTTPError as e:
        return False, "GitHub answered HTTP %d" % e.code
    except (urllib.error.URLError, OSError, ValueError) as e:
        return False, "request failed: %s" % type(e).__name__
