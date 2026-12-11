"""Deterministic redaction for text that may be posted to a PUBLIC upstream issue tracker.

Shared by the leakwatch CLI (when a draft is saved) and the dashboard (preview and again right before
posting). Idempotent: redact(redact(x)) == redact(x). Configuration comes from the environment
(set by modules/base/leakwatch.nix): LEAK_REDACT = JSON {"domains": [...], "hosts": [...],
"users": [...], "terms": [...]}. Returns (clean_text, [reasons]); the reasons are shown to the owner.
"""
import json
import os
import re

_CFG = json.loads(os.environ.get("LEAK_REDACT", "{}") or "{}")

SECRET_KV = re.compile(r"(?i)((?:pass(?:word|wd)?|secret|token|api[_-]?key|apikey|auth(?:orization)?|cookie|credential|private[_-]?key)"
                       r"[\"']?\s*[:=]\s*[\"']?)(?!<)[^\s\"',;&}]+")
RULES = [
    ("private key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\Z)", re.S), "<private-key>"),
    ("secret", re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,}|AKIA[0-9A-Z]{16}|xox[a-z]-[A-Za-z0-9-]{10,})\b"), "<secret>"),
    ("secret", re.compile(r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]*"), "<secret>"),
    ("secret", re.compile(r"(?i)\bbearer\s+(?!<)\S+"), "Bearer <secret>"),
    ("url credentials", re.compile(r"(?<=://)[^/\s:@]+:[^/\s@]+@"), "<credentials>@"),
    ("email", re.compile(r"\b[\w.+-]+@[\w-]+(?:\.[\w-]+)+\b"), "<email>"),
    ("mac address", re.compile(r"\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b"), "<mac>"),
    ("ip address", re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b"), "<ip>"),
    ("ip address", re.compile(r"(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?![\w:])"), "<ip>"),
    ("ip address", re.compile(r"(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){0,6}:(?::?[0-9A-Fa-f]{1,4}){1,7}(?![\w:])"), "<ip>"),
    ("hostname", re.compile(r"(?i)\b[\w-]+(?:\.[\w-]+)*\.(?:ts\.net|sandstorm\.chat|local|lan|internal|home\.arpa)\b"), "<host>"),
    ("nix store path", re.compile(r"/nix/store/[a-z0-9]{32}-"), "/nix/store/"),
    ("path", re.compile(r"(?<![\w.<-])/(?:srv|tank|oldtank|home|root|mnt|media|run/secrets|var/lib/sops-nix|etc/zfs/keys|etc/nixos)(?:/[^\s\"'`:;,)\]}>]*)?"), "<path>"),
    ("media or file name", re.compile(r"[^\s/\"'`<>]*\.(?:mkv|mp4|avi|mov|m4a|m4b|mp3|flac|opus|ogg|wav|jpe?g|png|heic|webp|gif|cbz|cbr|epub|pdf|torrent|iso|nfo|srt)\b", re.I), "<file>"),
    ("uuid", re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b", re.I), "<uuid>"),
    ("long opaque string", re.compile(r"\b(?=[A-Za-z0-9+_=/-]*\d)(?=[A-Za-z0-9+_=/-]*[A-Za-z])[A-Za-z0-9+_=/-]{40,}\b"), "<opaque>"),
]


def _words(key, tag):
    out = []
    for w in _CFG.get(key, []):
        if w and len(w) >= 3:
            out.append((tag, re.compile(r"(?i)(?<![\w<])" + re.escape(w) + r"(?![\w>])"), "<%s>" % tag))
    return out


def _rules():
    dom = [(t, p, r) for d in _CFG.get("domains", []) if d
           for t, p, r in [("domain", re.compile(r"(?i)(?:[\w-]+\.)*" + re.escape(d)), "<host>")]]
    return (dom + _words("hosts", "host") + RULES[:1] + RULES[1:] + _words("users", "user") + _words("terms", "private-term"))


_CACHE = []


def redact(text):
    if not _CACHE:
        _CACHE.append(_rules())
    reasons = []
    t = text or ""
    for tag, pat, rep in _CACHE[0]:
        t, n = pat.subn(rep, t)
        if n and tag not in reasons:
            reasons.append(tag)
    t, n = SECRET_KV.subn(lambda m: m.group(1) + "<secret>", t)
    if n and "secret" not in reasons:
        reasons.append("secret")
    return t, reasons
