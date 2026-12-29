#!/usr/bin/env python3
"""Bump the container images pinned in modules/**/*.nix, and the release pins in PINS, to the latest release of the same track.

Finds every string literal that looks like a registry image ("host.tld/path[:tag][@sha256:digest]"),
resolves the registry (anonymous bearer-token API; no skopeo needed) and rewrites it to
"repo:newtag@sha256:newdigest". Never jumps across a breaking track: what it will not do automatically is
written to update/flagged.txt (one line per image) for the owner (smoke check update.flagged).

Track rules (a tag is split into prefix, version numbers and suffix; candidates must have the same prefix and
the same suffix shape, so "-alpine" never turns into "-slim" and "v" never disappears):
  * semver (major >= 1):        same major, any newer minor/patch;           a newer major is flagged
  * 0.x:                         same minor, newer patch;                      newer minor is flagged
  * calendar versions (2026.8.7, first number >= 1000): same year and month, newer patch; a newer
                                 month/year is flagged
  * floating tags (stable, latest, fedora, ...): same tag, new digest
  * pre-releases are never chosen unless the current tag is one (same suffix shape)
  * digest pins without a tag, "localhost/", ${...} registries: left alone (flagged when digest only)
Per-image overrides: scripts/update-images.rules ("<regex on repo> <hold|patch-only|digest-only>  # why").

  update-images.py [--apply] [--root DIR] [--report FILE]    default: dry run, prints the plan
"""
import argparse, json, os, re, sys, urllib.request, urllib.error, urllib.parse

IMG = re.compile(r'"((?:[a-z0-9-]+\.)+[a-z]{2,}(?::\d+)?/[A-Za-z0-9._/-]+?)(?::([A-Za-z0-9._-]+|\$\{[A-Za-z0-9_]+\}))?(@sha256:[0-9a-f]{64})?"')
TAGVER = re.compile(r'^(?P<prefix>[A-Za-z_.-]*?)(?P<ver>\d+(?:\.\d+)*)(?P<suffix>(?:[-_.][A-Za-z0-9._-]*)?)$')
PRE = re.compile(r'(?i)(rc|alpha|beta|pre|dev|nightly|snapshot|canary|unstable|test|edge)')
ACCEPT = ", ".join(["application/vnd.oci.image.index.v1+json", "application/vnd.docker.distribution.manifest.list.v2+json",
                    "application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json"])
REGISTRY_HOST = {"docker.io": "registry-1.docker.io", "lscr.io": "ghcr.io"}


def http(url, headers=None, method="GET"):
    req = urllib.request.Request(url, headers=headers or {}, method=method)
    return urllib.request.urlopen(req, timeout=30)


class Registry:
    def __init__(self):
        self.tokens = {}

    def _token(self, host, repo):
        key = (host, repo)
        if key in self.tokens:
            return self.tokens[key]
        tok = None
        try:
            http("https://%s/v2/" % host)
        except urllib.error.HTTPError as e:
            ch = e.headers.get("WWW-Authenticate", "")
            m = dict(re.findall(r'(\w+)="([^"]*)"', ch))
            if "realm" in m:
                q = urllib.parse.urlencode({"service": m.get("service", ""), "scope": "repository:%s:pull" % repo})
                tok = json.load(http(m["realm"] + "?" + q)).get("token")
        self.tokens[key] = tok
        return tok

    def _h(self, host, repo, extra=None):
        h = dict(extra or {})
        t = self._token(host, repo)
        if t:
            h["Authorization"] = "Bearer " + t
        return h

    @staticmethod
    def split(image):
        reg, _, repo = image.partition("/")
        host = REGISTRY_HOST.get(reg, reg)
        if reg == "docker.io" and "/" not in repo:
            repo = "library/" + repo
        return host, repo

    def tags(self, image):
        host, repo = self.split(image)
        url, out = "https://%s/v2/%s/tags/list?n=1000" % (host, repo), []
        for _ in range(30):
            r = http(url, self._h(host, repo))
            out += json.load(r).get("tags") or []
            link = r.headers.get("Link", "")
            m = re.search(r'<([^>]+)>;\s*rel="next"', link)
            if not m:
                break
            url = m.group(1) if m.group(1).startswith("http") else "https://%s%s" % (host, m.group(1))
        return out

    def digest(self, image, tag):
        host, repo = self.split(image)
        r = http("https://%s/v2/%s/manifests/%s" % (host, repo, tag), self._h(host, repo, {"Accept": ACCEPT}), "HEAD")
        return r.headers.get("Docker-Content-Digest")


def parse_tag(tag):
    m = TAGVER.match(tag)
    if not m:
        return None
    ver = tuple(int(x) for x in m.group("ver").split("."))
    suf = m.group("suffix")
    key = (m.group("prefix"), len(ver), re.sub(r"(?<![A-Za-z])\d+", "#", suf))
    sufnums = tuple(int(x) for x in re.findall(r"(?<![A-Za-z])\d+", suf))
    return key, ver, sufnums


def load_rules(root):
    rules = []
    p = os.path.join(root, "scripts", "update-images.rules")
    if os.path.exists(p):
        for ln in open(p):
            ln = ln.split("#")[0].strip()
            if ln:
                rx, _, pol = ln.rpartition(" ")
                rules.append((re.compile(rx.strip()), pol))
    return rules


def pick(cur, cands, policy):
    """-> (best tag in the track or None, newer tag outside the track or None)."""
    pc = parse_tag(cur)
    if not pc:
        return None, None
    key, ver, sn = pc
    calver = ver[0] >= 1000
    best, bestv, flag, flagv = None, (ver, sn), None, (ver, sn)
    for t in cands:
        if PRE.search(t) and not PRE.search(cur):
            continue
        p = parse_tag(t)
        if not p or p[0] != key:
            continue
        v = (p[1], p[2])
        if v <= (ver, sn):
            continue
        if calver:
            same = p[1][:2] == ver[:2]
        elif ver[0] == 0 or policy == "patch-only":
            same = p[1][:2] == ver[:2] if len(ver) >= 2 else p[1][:1] == ver[:1]
        else:
            same = p[1][0] == ver[0]
        if same and v > bestv:
            best, bestv = t, v
        elif not same and v > flagv:
            flag, flagv = t, v
    return best, flag


# Release binaries and npm packages pinned by version in modules (no container image to follow).
def get(url):
    return http(url, {"User-Agent": "homelab-updates"}).read().decode()


def latest_larpcode():
    m = json.loads(get("https://github.com/Tazmyan/LarpCode/releases/latest/download/cli.json"))
    sha = m["assets"]["linux-x64"]["sha256"]
    if not re.fullmatch(r"[0-9a-f]{64}", sha):
        raise ValueError("unexpected manifest contents")
    return m["version"], {"sha256": sha}


def latest_t3code():
    v = json.loads(get("https://api.github.com/repos/pingdotgg/t3code/releases/latest"))["tag_name"].lstrip("v")
    sums = get("https://github.com/pingdotgg/t3code/releases/download/v%s/SHA256SUMS" % v)
    m = re.search(r"^([0-9a-f]{64})\s+\*?t3-%s-linux-x64\.tar\.gz$" % re.escape(v), sums, re.M)
    if not m:
        raise ValueError("no linux-x64 checksum for " + v)
    return v, {"sha256": m.group(1)}


def latest_agy():
    m = json.loads(get("https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/linux_amd64.json"))
    if not (m["url"].startswith("https://storage.googleapis.com/antigravity-public/") and re.fullmatch(r"[0-9a-f]{128}", m["sha512"])):
        raise ValueError("unexpected manifest contents")
    return m["version"], {"url": m["url"], "sha512": m["sha512"]}


# (name, file, regex that ends right before the version, lookup)
PINS = [
    ("larpcode", "modules/apps/larpcode.nix", r'pname = "larpcode-cli";\s*version = "', latest_larpcode),
    ("t3code", "modules/apps/t3code.nix", r'pname = "t3code-server";\s*version = "', latest_t3code),
    ("antigravity-cli", "modules/apps/t3code.nix", r'pname = "antigravity-cli-bin";\s*version = "', latest_agy),
]


def update_pins(root, apply, changes, flagged, errors):
    for name, rel, before, lookup in PINS:
        path = os.path.join(root, rel)
        try:
            src = open(path).read()
            m = re.search("(" + before + r')([0-9][0-9.]*)"', src)
            if not m:
                raise ValueError("pin not found in " + rel)
            cur = m.group(2)
            new, fields = lookup()
            best, flag = pick(cur, [new], "")
            if flag:
                flagged.append("%s: newer track available %s, not applied (owner decides)" % (name, flag))
            if not best:
                continue
            head, tail = src[:m.start(2)] + best, src[m.end(2):]
            for key, val in fields.items():          # url/hash follow the version in the same block
                tail, n = re.subn(r'(\b%s = ")[^"]*"' % key, lambda k: k.group(1) + val + '"', tail, count=1)
                if n != 1:
                    raise ValueError("no %s next to the version" % key)
            if apply:
                open(path, "w").write(head + tail)
            changes.append({"file": rel, "image": name, "from": cur, "to": best, "digest_from": "pin", "digest_to": "pin"})
        except Exception as e:                       # one broken source never stops the others
            errors.append("%s: %s" % (name, type(e).__name__ + " " + str(e)[:80]))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--report")
    a = ap.parse_args()
    root = os.path.abspath(a.root)
    rules = load_rules(root)
    reg = Registry()
    files = []
    for d, _, fs in os.walk(os.path.join(root, "modules")):
        files += [os.path.join(d, f) for f in fs if f.endswith(".nix")]
    changes, flagged, errors, held = [], [], [], []
    memo = {}
    for path in sorted(files):
        src = open(path).read()
        lines = src.split("\n")
        tagvars = dict(re.findall(r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*"([^"$]+)";', src, re.M))
        changed = False
        for n, ln in enumerate(lines):
            if ln.lstrip().startswith("#"):
                continue
            for m in list(IMG.finditer(ln)):
                if "#" in ln[:m.start()] and ln[:m.start()].count('"') % 2 == 0:
                    continue          # the image only appears in a trailing comment
                image, tag, dig = m.group(1), m.group(2), m.group(3)
                if image.startswith("localhost/") or "${" in image:
                    continue
                var = None
                if tag and tag.startswith("${"):
                    var = tag[2:-1]
                    tag = tagvars.get(var)
                    if not tag:
                        continue
                name = "%s:%s" % (image, tag) if tag else image
                policy = next((p for rx, p in rules if rx.search(image)), "")
                if policy == "hold":
                    held.append(name)
                    continue
                if not tag:
                    flagged.append("%s: pinned by digest only (no tag to follow)" % image)
                    continue
                try:
                    if image not in memo:
                        memo[image] = reg.tags(image)
                    tags = memo[image]
                    new = tag
                    # a tag that is not in the list (truncated listing, private tag) is simply kept
                    if parse_tag(tag) and policy != "digest-only":
                        best, flag = pick(tag, tags, policy)
                        new = best or tag
                        if flag:
                            flagged.append("%s: newer track available %s, not applied (owner decides)" % (image, flag))
                    nd = reg.digest(image, new)
                except Exception as e:   # one broken registry/image never stops the others
                    errors.append("%s: %s" % (name, type(e).__name__ + " " + str(e)[:80]))
                    continue
                if not nd:
                    errors.append("%s: no digest" % name)
                    continue
                olddig = dig[1:] if dig else None
                if new == tag and olddig == nd:
                    continue
                oldref = m.group(0)[1:-1]
                newref = "%s:%s@%s" % (image, "${%s}" % var if var else new, nd)
                changes.append({"file": os.path.relpath(path, root), "image": image, "from": tag, "to": new,
                                "digest_from": (olddig or "none")[:19], "digest_to": nd[:19]})
                new_ln = ln.replace(oldref, newref, 1)
                if var and new != tag:     # the variable definition carries the version
                    for k, l2 in enumerate(lines):
                        if re.match(r'^\s*%s\s*=\s*"%s";' % (re.escape(var), re.escape(tag)), l2):
                            lines[k] = l2.replace('"%s"' % tag, '"%s"' % new, 1)
                            tagvars[var] = new
                lines[n] = new_ln
                ln = new_ln
                changed = True
        if changed and a.apply:
            open(path, "w").write("\n".join(lines))   # lines keep the original newlines (split on "\n")
    update_pins(root, a.apply, changes, flagged, errors)
    flagged = sorted(set(flagged))
    out = {"changes": changes, "flagged": flagged, "held": sorted(set(held)), "errors": errors}
    for c in changes:
        print("%s: %s -> %s  (%s -> %s)  [%s]" % (c["image"], c["from"], c["to"], c["digest_from"], c["digest_to"], c["file"]))
    for f in flagged:
        print("FLAG", f)
    for e in errors:
        print("ERROR", e)
    if a.report:
        json.dump(out, open(a.report, "w"), indent=1)
    if a.apply:
        os.makedirs(os.path.join(root, "update"), exist_ok=True)
        open(os.path.join(root, "update", "flagged.txt"), "w").write("".join(f + "\n" for f in flagged))
    print("%d change(s), %d flagged, %d held, %d error(s)" % (len(changes), len(flagged), len(set(held)), len(errors)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
