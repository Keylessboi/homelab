#!/usr/bin/env bash
# Static migration-parity check (no server, no secrets): evaluates the NixOS configuration and
# asserts that configuration which lived OUTSIDE the databases on the old k3s cluster (config
# files, env vars, ConfigMaps, Authentik wiring) is still declared. It exists because the cutover
# restored every database and still lost Immich's "Sign in with Authentik" (immich.json) and
# Notesnook's DISABLE_SIGNUPS (ConfigMap): a restored database says nothing about those.
#
#   scripts/check-parity.sh            # from the repo root; needs nix and python3
#
# Run in CI (.github/workflows/check.yml). The runtime counterpart is `scripts/smoke-test.sh
# --only parity` on the server. Where each app keeps its config: docs/migration-data-map.md
# ("Migration parity"). Add a line to PARITY below when a new app or setting is migrated.
# Exit status 1 if an assertion fails. Never prints secret values (it only sees sops placeholders).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
HOST=${PARITY_HOST:-awesomemediaserver}

json=$(nix eval --json "path:$PWD#nixosConfigurations.$HOST.config" --apply 'c: {
  immichOauth = c.services.immich.settings.oauth;
  containers = builtins.mapAttrs (n: v: v.environment) c.virtualisation.oci-containers.containers;
  navidrome = c.services.navidrome.settings;
  scenarios = map (s: s.name) c.services.crowdsec.settings.scenarios;
  simulation = c.services.crowdsec.settings.simulation;
  templates = builtins.mapAttrs (n: t: t.content) c.sops.templates;
  secrets = builtins.attrNames c.sops.secrets;
  sftpgo = c.services.sftpgo.settings;
  vhosts = builtins.mapAttrs (n: v: v.extraConfig) c.services.caddy.virtualHosts;
}')

PARITY_JSON=$json python3 -I - <<'PYEOF'
import json, os, re, sys

c = json.loads(os.environ["PARITY_JSON"])
fails = []

def check(name, ok, why):
    print(("PASS " if ok else "FAIL ") + name + ("" if ok else ": " + why))
    if not ok:
        fails.append(name)

def tpl(name):
    return c["templates"].get(name, "")

# --- SSO: the app side of every Authentik OIDC provider that is kept
o = c["immichOauth"]
check("immich.oauth", o.get("enabled") is True and "/application/o/immich/" in o.get("issuerUrl", "")
      and o.get("buttonText"), "services.immich.settings.oauth missing (immich.json was not carried over)")
check("immich.oauth.secret", "_secret" in o.get("clientSecret", {}), "clientSecret must come from a sops-fed file")
vw = c["containers"].get("vaultwarden", {})
check("vaultwarden.sso", vw.get("SSO_ENABLED") == "true" and "/application/o/vaultwarden/" in vw.get("SSO_AUTHORITY", ""),
      "SSO_ENABLED/SSO_AUTHORITY missing")
check("vaultwarden.sso.client", "SSO_CLIENT_ID=" in tpl("vaultwarden.env") and "SSO_CLIENT_SECRET=" in tpl("vaultwarden.env"),
      "SSO client id/secret not in vaultwarden.env")
qui = c["containers"].get("qui", {})
check("qui.oidc", qui.get("QUI__OIDC_ENABLED") == "true" and "/application/o/qui-oidc/" in qui.get("QUI__OIDC_ISSUER", "")
      and qui.get("QUI__OIDC_REDIRECT_URL", "").endswith("/api/auth/oidc/callback"), "QUI__OIDC_* env missing")
check("qui.oidc.client", "QUI__OIDC_CLIENT_ID=" in tpl("qui.env") and "QUI__OIDC_CLIENT_SECRET=" in tpl("qui.env"),
      "OIDC client id/secret not in qui.env")
nd = c["navidrome"]
check("navidrome.proxy-auth", nd.get("ReverseProxyUserHeader") == "X-authentik-username" and nd.get("ReverseProxyWhitelist"),
      "ReverseProxyUserHeader/Whitelist missing (forward-auth users would see Navidrome's own login)")

sf = c["sftpgo"]["httpd"]["bindings"][0].get("oidc", {})
check("sftpgo.oidc", ("/application/o/files/" in sf.get("config_url", "") or sf.get("config_url", "").endswith("/auth/v1/")) and sf.get("client_secret_file")
      and sf.get("username_field") == "preferred_username" and "role_field" not in sf,
      "SFTPGo OIDC block missing (no admin mapping via role_field is intended)")
check("crowdsec.owner-whitelist", "ip: [<SOPS:" in tpl("crowdsec-owner-whitelist.yaml"),
      "owner WAN whitelist is not rendered from sops")

# --- forward auth on every protected host (old: authentik-forward-auth middleware)
for h in ("lidarr", "navidrome", "qui", "octo", "dash", "claude-proxy"):
    vh = c["vhosts"].get(h + ".sandstorm.chat", "")
    check("forward-auth." + h, "forward_auth" in vh and "/outpost.goauthentik.io/*" in vh, "no forward_auth in the vhost")
for h in ("immich", "vaultwarden", "authentik", "lidarr", "navidrome", "octo", "qui", "files",
          "notesnook-api", "notesnook-auth", "notesnook-events", "notesnook-mono", "notesnook-files"):
    check("rate-limit." + h, "rate_limit" in c["vhosts"].get(h + ".sandstorm.chat", ""), "rate_limit (old Traefik rate-limit) missing")

# --- app env that came from ConfigMaps / Secrets
for f, want in (("notesnook-identity.env", ("DISABLE_SIGNUPS=true", "INSTANCE_NAME=sandstorm")),
                ("notesnook-sync.env", ("INSTANCE_NAME=sandstorm", "S3_BUCKET_NAME=attachments"))):
    check(f, all(w in tpl(f) for w in want), "missing one of " + ", ".join(want))
ak = c["containers"].get("authentik-server", {})
check("authentik.env", "AUTHENTIK_EMAIL__HOST=" in tpl("authentik.env") and ak.get("AUTHENTIK_EMAIL__USE_TLS") == "true",
      "SMTP settings missing")

# --- CrowdSec: custom scenarios and the hub scenario they replace
check("crowdsec.scenarios", {"custom/http-generic-bf-loose", "custom/http-generic-401-bf", "custom/http-generic-403-bf"} <= set(c["scenarios"]),
      "ported custom scenarios missing")
check("crowdsec.simulation", "crowdsecurity/http-generic-bf" in c["simulation"].get("exclusions", []),
      "hub http-generic-bf must only simulate while the loose copy is active")

# --- secrets: every declared key must exist in secrets.yaml (else sops-install-secrets fails the whole
# activation), and every exported key should have a consumer (an unconsumed export is exactly how
# config gets lost: it was exported from the old cluster and never wired).
names = {}
group = None
for line in open("secrets/secrets.yaml"):
    if line.startswith("sops:"):
        break
    m = re.match(r"^([A-Za-z0-9_.-]+):\s*$", line)
    if m:
        group = m.group(1)
        continue
    m = re.match(r"^\s+([A-Za-z0-9_.-]+):", line)
    if m and group:
        names[group + "/" + m.group(1)] = True
declared = set(c["secrets"])
# Declared here and legitimately absent from the file are only the keys a module guards itself.
missing = sorted(declared - set(names))
check("secrets.declared-exist", not missing, "declared but not in secrets.yaml: " + ", ".join(missing))
unused = sorted(set(names) - declared)
# Known, reviewed exceptions (name -> reason). New unused keys fail until wired or listed here.
EXPECTED_UNUSED = {
    "mam/MAM_ID": "optional seedboxapi helper (homelab.music.custom.seedboxapi), disabled",
}
new_unused = [k for k in unused if k not in EXPECTED_UNUSED]
for k in unused:
    if k in EXPECTED_UNUSED:
        print("INFO  exported, not consumed by a module (reviewed): %s: %s" % (k, EXPECTED_UNUSED[k]))
for k in sorted(set(EXPECTED_UNUSED) - set(unused)):
    print("INFO  stale exception, now consumed: " + k)
check("secrets.all-consumed", not new_unused,
      "in secrets.yaml but no module consumes them (exported from the old cluster and never wired?): " + ", ".join(new_unused))

print("%d failure(s)" % len(fails))
sys.exit(1 if fails else 0)
PYEOF
