# Rauthy trial (proof of concept for replacing Authentik, docs/authentik-replacement.md, docs/rauthy-trial.md).
# LOOPBACK ONLY: no public hostname, no DNS, no sops entry, no Postgres, no ZFS dataset.
#  - container ghcr.io/sebadob/rauthy on the host network, bound to 127.0.0.1:18443 (embedded Hiqlite, single node)
#  - Caddy sites bound to 127.0.0.1 only: 18444 = Rauthy behind a proxy (the issuer), 18445 = a dummy
#    app ("ok") behind Rauthy's advanced forward auth, to test the Caddy <-> Rauthy flow
#  - every secret is generated on the host by rauthy-trial-secrets (root, umask 077) under
#    /var/lib/homelab-trials/rauthy, never in the Nix store and never printed
# Settings and their documentation: docs/rauthy-trial.md (book at the pinned tag).
{ config, lib, pkgs, ... }:
let
  cfg = config.homelab.rauthyTrial;
  state = "/var/lib/homelab-trials/rauthy";
  # Rauthy itself (plain HTTP, loopback), the proxied login/issuer origin, the protected dummy app,
  # and the Hiqlite raft/api ports (default 8100/8200 moved out of the way).
  backend = 18443;
  uiPort = 18444;
  appPort = 18445;
  raftPort = 18446;
  apiPort = 18447;
  # "localhost" (not 127.0.0.1): a WebAuthn RP ID must be a domain name and localhost is a secure
  # context in browsers, so passkeys can be tried through an SSH tunnel.
  uiOrigin = "http://localhost:${toString uiPort}";
  appOrigin = "http://localhost:${toString appPort}";
  fwdClient = "fwd-auth-test";

  secretsScript = pkgs.writeShellScript "rauthy-trial-secrets" ''
    set -eu
    umask 077
    d=${state}
    install -d -m 0700 /var/lib/homelab-trials "$d"
    install -d -m 0700 -o 10001 -g 10001 "$d/data" "$d/bootstrap"
    if [ -s "$d/container.env" ] && [ -s "$d/trial.env" ] && [ -s "$d/bootstrap/users.json" ]; then
      exit 0   # already provisioned: never rotate (keys are tied to the database)
    fi
    # Fresh start (or half-written earlier run): the old database would not match the new keys.
    find "$d/data" -mindepth 1 -delete
    rnd() { openssl rand -base64 192 | tr -dc 'A-Za-z0-9' | head -c "$1"; }
    enc_id=$(openssl rand -hex 4)
    enc_key=$(openssl rand -base64 32)
    admin_pw="$(rnd 28)Aa1-"
    user_pw="$(rnd 28)Aa1-"
    api_secret=$(rnd 64)
    fwd_secret=$(rnd 64)
    oidc_secret=$(rnd 64)
    exp=$(( $(date +%s) + 30 * 86400 ))

    {
      echo "ENC_KEYS=$enc_id/$enc_key"
      echo "ENC_KEY_ACTIVE=$enc_id"
      echo "HQL_SECRET_RAFT=$(rnd 40)"
      echo "HQL_SECRET_API=$(rnd 40)"
      echo "BOOTSTRAP_ADMIN_PASSWORD_PLAIN=$admin_pw"
    } > "$d/container.env.tmp"
    {
      echo "TRIAL_ADMIN_EMAIL=admin@localhost"
      echo "TRIAL_ADMIN_PASSWORD=$admin_pw"
      echo "TRIAL_USER_EMAIL=trial-user@localhost"
      echo "TRIAL_USER_PASSWORD=$user_pw"
      echo "TRIAL_API_KEY=trial-bootstrap\$$api_secret"
      echo "TRIAL_FWD_CLIENT_SECRET=$fwd_secret"
      echo "TRIAL_OIDC_CLIENT_SECRET=$oidc_secret"
    } > "$d/trial.env.tmp"

    # Bootstrap files are only read by Rauthy on an empty database (docs: config/bootstrap.md).
    ${pkgs.jq}/bin/jq -n --arg s "$api_secret" --argjson exp "$exp" '[{
      name: "trial-bootstrap", exp: $exp, secret: {Plain: $s},
      access: [ {group: "Clients", access_rights: ["read"]}, {group: "Users", access_rights: ["read"]},
                {group: "Groups", access_rights: ["read"]} ] }]' > "$d/bootstrap/api_keys.json"
    ${pkgs.jq}/bin/jq -n --arg p "$user_pw" '[{
      email: "trial-user@localhost", preferred_username: "trialuser", given_name: "Trial", family_name: "User",
      password: {Plain: $p}, roles: ["user"], enabled: true, email_verified: true }]' > "$d/bootstrap/users.json"
    # Both clients are confidential (secret set), so Rauthy does not force PKCE; the forward auth client
    # must have no PKCE, an allowed origin of the app and an absolute first redirect URI (book: work/forward_auth.md).
    ${pkgs.jq}/bin/jq -n --arg fs "$fwd_secret" --arg os "$oidc_secret" '[
      { id: "${fwdClient}", name: "Forward auth test", secret: {Plain: $fs},
        redirect_uris: ["${appOrigin}/oidc/rauthy/callback"], allowed_origins: ["${appOrigin}"],
        enabled: true, flows_enabled: ["authorization_code"], access_token_alg: "EdDSA", id_token_alg: "EdDSA",
        auth_code_lifetime: 60, access_token_lifetime: 900, scopes: ["openid","profile","email","groups"],
        default_scopes: ["openid","profile","email"], force_mfa: false },
      { id: "trial-oidc", name: "Trial OIDC", secret: {Plain: $os},
        redirect_uris: ["${appOrigin}/oidc-unused/callback"], allowed_origins: ["${appOrigin}"],
        enabled: true, flows_enabled: ["authorization_code","password","refresh_token"],
        access_token_alg: "EdDSA", id_token_alg: "EdDSA", auth_code_lifetime: 60, access_token_lifetime: 900,
        scopes: ["openid","profile","email","groups"], default_scopes: ["openid","profile","email"], force_mfa: false } ]' \
      > "$d/bootstrap/clients.json"

    chown 10001:10001 "$d"/bootstrap/*.json
    mv "$d/container.env.tmp" "$d/container.env"
    mv "$d/trial.env.tmp" "$d/trial.env"
  '';
in
{
  options.homelab.rauthyTrial.enable = lib.mkEnableOption "loopback-only Rauthy trial (no public name, see docs/rauthy-trial.md)";

  config = lib.mkIf cfg.enable {
    systemd.services.rauthy-trial-secrets = {
      description = "Generate the Rauthy trial secrets and bootstrap files (idempotent, root only)";
      path = [ pkgs.openssl pkgs.coreutils pkgs.findutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = secretsScript;
      };
    };

    virtualisation.oci-containers.containers.rauthy-trial = {
      # Pinned by tag and digest (digest of the multi-arch index, read from ghcr.io 2026-12-13).
      # 0.38.3 is the newest release and contains the fix for GHSA-8m35-jwfx-w547 (patched in 0.37.2).
      image = "ghcr.io/sebadob/rauthy:0.38.4@sha256:59681c630b6665947a28561fd25267741c6163663eb5ec7acd048bb2846fe51c";
      autoStart = true;
      environment = {
        # Plain HTTP on loopback; PUB_URL is host:port (scheme comes from LISTEN_SCHEME), behind Caddy (uiPort).
        LISTEN_ADDRESS = "127.0.0.1";
        LISTEN_PORT_HTTP = toString backend;
        LISTEN_SCHEME = "http";
        PUB_URL = "localhost:${toString uiPort}";
        PROXY_MODE = "true";
        TRUSTED_PROXIES = "127.0.0.1/32";
        # Cookies without the __Host-/Secure flags: only for a plain-HTTP localhost trial.
        COOKIE_MODE = "danger-insecure";
        # WebAuthn: RP ID must be a domain, localhost is accepted by browsers as a secure context.
        RP_ID = "localhost";
        RP_ORIGIN = uiOrigin;
        # Embedded Hiqlite, single node, everything on loopback.
        HIQLITE = "true";
        HQL_NODE_ID = "1";
        HQL_NODES = "1 127.0.0.1:${toString raftPort} 127.0.0.1:${toString apiPort}";
        HQL_LISTEN_ADDR_API = "127.0.0.1";
        HQL_LISTEN_ADDR_RAFT = "127.0.0.1";
        HQL_DATA_DIR = "/app/data";
        BOOTSTRAP_DIR = "/app/bootstrap";
        BOOTSTRAP_ADMIN_EMAIL = "admin@localhost";
        # No mail: SMTP_URL unset, so Rauthy skips mail entirely (a set URL without username/password panics at
        # startup, D-20261213-5); the trial users come from the bootstrap files.
        RAUTHY_ADMIN_EMAIL = "admin@localhost";
        EVENT_EMAIL = "admin@localhost";
        # No calls to GitHub, no sponsor mails, no metrics/swagger/LDAP listeners.
        DISABLE_APP_VERSION_CHECK = "true";
        SPONSOR_EMAIL_REMINDER_DISABLE = "true";
        METRICS_ENABLE = "false";
        SWAGGER_UI_ENABLE = "false";
        LDAP_ENABLE = "false";
        LOG_LEVEL = "info";
      };
      environmentFiles = [ "${state}/container.env" ];
      volumes = [
        "${state}/data:/app/data"
        "${state}/bootstrap:/app/bootstrap:ro"
      ];
      extraOptions = [
        "--network=host"
        "--memory=256m"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
      ];
    };
    systemd.services.podman-rauthy-trial = {
      requires = [ "rauthy-trial-secrets.service" ];
      after = [ "rauthy-trial-secrets.service" ];
    };

    # Both sites are bound to 127.0.0.1 explicitly (the http:// scheme also turns off automatic HTTPS):
    # nothing is reachable from the LAN or the internet, only through an SSH tunnel.
    # Explicit log names: the default (access-<site address>.log) contains "http:" and Caddy fails to open it,
    # which made the whole Caddy reload fail (D-20261213-4). Mode 0640 like every other site: Caddy's default 0600
    # is unreadable for the crowdsec user (group caddy), D-20261215-1.
    services.caddy.virtualHosts."http://localhost:${toString uiPort}" = {
      logFormat = ''
        output file ${config.services.caddy.logDir}/access-rauthy-trial-ui.log {
          mode 0640
        }
        format json
      '';
      extraConfig = ''
        bind 127.0.0.1
        reverse_proxy 127.0.0.1:${toString backend}
      '';
    };
    services.caddy.virtualHosts."http://localhost:${toString appPort}" = {
      logFormat = ''
        output file ${config.services.caddy.logDir}/access-rauthy-trial-app.log {
          mode 0640
        }
        format json
      '';
      extraConfig = ''
      bind 127.0.0.1
      # Rauthy's /callback injected into the protected app (book: work/forward_auth.md, "Caddy").
      handle /oidc/rauthy/callback {
        reverse_proxy 127.0.0.1:${toString backend} {
          rewrite /auth/v1/clients/${fwdClient}/forward_auth/callback?{query}
        }
      }
      # Simple forward auth (valid Rauthy JWT in the Authorization header), for a scripted check.
      handle /bearer {
        forward_auth 127.0.0.1:${toString backend} {
          uri /auth/v1/oidc/forward_auth
        }
        respond "ok" 200
      }
      # Advanced forward auth with the session cookie; Caddy expects 302 on a failed check.
      handle {
        forward_auth 127.0.0.1:${toString backend} {
          uri /auth/v1/clients/${fwdClient}/forward_auth?redirect_state=302&danger_cookie_insecure=true
        }
        respond "ok" 200
      }
    '';
    };
  };
}
