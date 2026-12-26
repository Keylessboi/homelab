#!/usr/bin/env python3
"""Serve lucida.to through FlareSolverr so Lidarr's plugin can reach it."""
import os, json, urllib.request, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FS   = os.environ.get("FLARESOLVERR", "http://flaresolverr.flaresolverr.svc.cluster.local:8191/v1")
UP   = os.environ.get("UPSTREAM", "https://lucida.to").rstrip("/")
PORT = int(os.environ.get("PORT", "8080"))

def solve(url, timeout=90):
    body = json.dumps({"cmd": "request.get", "url": url,
                       "maxTimeout": timeout * 1000}).encode()
    req = urllib.request.Request(FS, body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout + 30) as r:
        d = json.load(r)
    sol = d.get("solution") or {}
    return d.get("status"), sol.get("status", 502), sol.get("response", "") or ""

def unwrap(text):
    """FlareSolverr renders in a browser, so JSON arrives inside <pre>."""
    low = text.lower()
    i = low.find("<pre>")
    if i == -1:
        return text, "text/html; charset=utf-8"
    j = low.find("</pre>", i)
    inner = text[i + 5: j if j != -1 else len(text)]
    inner = (inner.replace("&amp;", "&").replace("&lt;", "<")
                  .replace("&gt;", ">").replace("&quot;", '"'))
    s = inner.strip()
    if s[:1] in "{[":
        return s, "application/json"
    return text, "text/html; charset=utf-8"

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *a):
        print("%s - %s" % (self.address_string(), fmt % a), flush=True)

    def do_GET(self):
        if self.path in ("/healthz", "/health"):
            return self._send(200, b"ok", "text/plain")
        try:
            st, code, html = solve(UP + self.path)
        except Exception as e:
            # FlareSolverr answers 500 when a challenge times out: one line, not a traceback.
            print(f"lucida-solver: upstream failed: {type(e).__name__}: {e}", flush=True)
            return self._send(502, json.dumps({"error": str(e)}).encode(), "application/json")
        if st != "ok":
            return self._send(502, json.dumps({"error": "challenge not solved"}).encode(),
                              "application/json")
        payload, ctype = unwrap(html)
        self._send(code if isinstance(code, int) else 200, payload.encode("utf-8"), ctype)

    def _send(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        try:
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            # The client (Lidarr plugin) gave up before a slow solve finished; nothing to send.
            self.close_connection = True
            print(f"lucida-solver: client closed the connection before the {code} reply", flush=True)

print(f"lucida-solver: {UP} via {FS} on :{PORT}", flush=True)
ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
