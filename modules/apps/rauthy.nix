# Rauthy, the public identity provider id.<domain> that replaces Authentik (docs/authentik-replacement.md,
# owner decisions D1 to D7 of 2026-12-15). DISABLED BY DEFAULT: with `homelab.rauthy.enable = false` this module
# declares nothing (no unit, no vhost, no sops key). Enable it only with the runbook in
# docs/authentik-replacement.md ("Cutover runbook"): dataset, sops keys and DNS must exist first.
#
#  - container ghcr.io/sebadob/rauthy (same pin and update rule as the trial, scripts/update-images.rules) on the host
#    network, plain HTTP on 127.0.0.1:18450 only; Caddy terminates TLS (ACME) for id.<domain>
#  - embedded Hiqlite (single node, raft 18451 / api 18452 on loopback), data on the dataset rpool/apps/rauthy
#    (/srv/apps/rauthy, declared in disko.nix at enable time): sanoid (rpool/apps, recursive) and syncoid
#    (rpool/apps -> tank/replicas/rpool/apps, recursive) cover it like every other app dataset; Rauthy's own nightly
#    backup (02:30) lands in the same dataset and is therefore snapshotted and replicated too
#  - the vhost is NOT behind forward auth (it IS the IdP) but has the access log for CrowdSec and the same rate limit
#    as every public vhost
#  - passkey RP ID is the parent domain (decision D2, permanent): RP_ID = <domain>, RP_ORIGIN = https://id.<domain>
#  - clients are declared here (clients.json, reconciled on every start); their secrets are sops values
#  - mail: the existing relay credentials of Vaultwarden (vaultwarden/SMTP_*, decision D6)
#
# NEW sops keys that must exist in secrets/secrets.yaml before enabling (group `rauthy`, names only):
#   ENC_KEYS (<id>/<base64 of 32 random bytes>), ENC_KEY_ACTIVE (<id>), HQL_SECRET_RAFT, HQL_SECRET_API,
#   BOOTSTRAP_ADMIN_EMAIL, BOOTSTRAP_ADMIN_PASSWORD, FILES_CLIENT_SECRET
# They are declared only under the enable switch, so the file may lack them while the option is false.
{ config, lib, ... }:
let
  cfg = config.homelab.rauthy;
  domain = config.homelab.apps.domain;
  host = "id.${domain}";
  state = "/srv/apps/rauthy";
  httpPort = 18450;
  raftPort = 18451;
  apiPort = 18452;
  uid = 10001; # the image user; the data dir and the bootstrap file must belong to it
  rl = config.homelab.security.rateLimit;
  p = config.sops.placeholder;
  ownKeys = [ "ENC_KEYS" "ENC_KEY_ACTIVE" "HQL_SECRET_RAFT" "HQL_SECRET_API" "BOOTSTRAP_ADMIN_EMAIL" "BOOTSTRAP_ADMIN_PASSWORD" ];

  # Clients (docs/authentik-replacement.md "Rauthy clients to create"). Confidential, so Rauthy does not force PKCE.
  # SFTPGo (go-oidc) only verifies RS256 by default, hence RS256 for tokens of this client. Redirect and origin
  # are the public names of the app. More clients are added here (one small commit per app cutover).
  clients = [
    {
      id = "files";
      name = "Files (SFTPGo)";
      secret = { Plain = p."rauthy/FILES_CLIENT_SECRET"; };
      redirect_uris = [ "https://files.${domain}/web/oidc/redirect" ];
      allowed_origins = [ "https://files.${domain}" ];
      enabled = true;
      flows_enabled = [ "authorization_code" "refresh_token" ];
      access_token_alg = "RS256";
      id_token_alg = "RS256";
      auth_code_lifetime = 60;
      access_token_lifetime = 900;
      scopes = [ "openid" "profile" "email" ];
      default_scopes = [ "openid" "profile" "email" ];
      force_mfa = false;
    }
  ];
in
{
  options.homelab.rauthy.enable = lib.mkEnableOption "Rauthy identity provider at id.<domain> (replaces Authentik, see docs/authentik-replacement.md)";

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.fileSystems ? "/srv/apps/rauthy";
        message = "homelab.rauthy: dataset rpool/apps/rauthy is not declared (add \"apps/rauthy\" with mountpoint /srv/apps/rauthy to hosts/awesomemediaserver/disko.nix and create it, docs/authentik-replacement.md runbook)";
      }
    ];

    sops.secrets = lib.genAttrs (map (k: "rauthy/" + k) ownKeys ++ [ "rauthy/FILES_CLIENT_SECRET" ]) (_: { });

    sops.templates."rauthy.env" = {
      restartUnits = [ "podman-rauthy.service" ];
      content = ''
        ENC_KEYS=${p."rauthy/ENC_KEYS"}
        ENC_KEY_ACTIVE=${p."rauthy/ENC_KEY_ACTIVE"}
        HQL_SECRET_RAFT=${p."rauthy/HQL_SECRET_RAFT"}
        HQL_SECRET_API=${p."rauthy/HQL_SECRET_API"}
        BOOTSTRAP_ADMIN_EMAIL=${p."rauthy/BOOTSTRAP_ADMIN_EMAIL"}
        BOOTSTRAP_ADMIN_PASSWORD_PLAIN=${p."rauthy/BOOTSTRAP_ADMIN_PASSWORD"}
        RAUTHY_ADMIN_EMAIL=${p."rauthy/BOOTSTRAP_ADMIN_EMAIL"}
        EVENT_EMAIL=${p."rauthy/BOOTSTRAP_ADMIN_EMAIL"}
        SMTP_URL=${p."vaultwarden/SMTP_HOST"}
        SMTP_PORT=${p."vaultwarden/SMTP_PORT"}
        SMTP_USERNAME=${p."vaultwarden/SMTP_USERNAME"}
        SMTP_PASSWORD=${p."vaultwarden/SMTP_PASSWORD"}
        SMTP_FROM=${p."vaultwarden/SMTP_FROM"}
      '';
    };
    # clients.json (bootstrap format of 0.38.3, same shape as the verified trial); readable by the image user only.
    sops.templates."rauthy-clients.json" = {
      owner = "rauthy";
      mode = "0400";
      restartUnits = [ "podman-rauthy.service" ];
      content = builtins.toJSON clients;
    };

    users.groups.rauthy.gid = uid;
    users.users.rauthy = {
      isSystemUser = true;
      uid = uid;
      group = "rauthy";
      description = "Rauthy container user (owner of the data directory)";
    };

    systemd.tmpfiles.settings."10-rauthy" = {
      "${state}".d = { user = "root"; group = "root"; mode = "0755"; };
      "${state}/data".d = { user = "rauthy"; group = "rauthy"; mode = "0700"; };
    };

    virtualisation.oci-containers.containers.rauthy = {
      # Same image pin and update rule as the trial (patch-only, scripts/update-images.rules); 0.38.3 contains the
      # fix for GHSA-8m35-jwfx-w547.
      image = "ghcr.io/sebadob/rauthy:0.38.4@sha256:59681c630b6665947a28561fd25267741c6163663eb5ec7acd048bb2846fe51c";
      autoStart = true;
      environment = {
        LISTEN_ADDRESS = "127.0.0.1";
        LISTEN_PORT_HTTP = toString httpPort;
        LISTEN_SCHEME = "http";
        # Host (no scheme, port 443 is implied) as seen by browsers; behind Caddy, which sets X-Forwarded-For.
        PUB_URL = host;
        PROXY_MODE = "true";
        TRUSTED_PROXIES = "127.0.0.1/32";
        # Passkeys (decision D2): the RP ID is the parent domain so a later host rename keeps them. PERMANENT.
        RP_ID = domain;
        RP_ORIGIN = "https://${host}:443";
        RP_NAME = "Homelab";
        OPEN_USER_REG = "false";
        # Owner decision 2026-12-16: no passkeys. Rauthy otherwise forces MFA (a passkey) on admin accounts, which would lock
        # the admin UI. The admin login is then password-only (the random bootstrap password or one the owner sets); the
        # rate limit and CrowdSec on this vhost still apply. Passkeys can be added later and this set back to true.
        ADMIN_FORCE_MFA = "false";
        # Embedded Hiqlite, single node, everything on loopback (default listen address is 0.0.0.0).
        HIQLITE = "true";
        HQL_NODE_ID = "1";
        HQL_NODES = "1 127.0.0.1:${toString raftPort} 127.0.0.1:${toString apiPort}";
        HQL_LISTEN_ADDR_API = "127.0.0.1";
        HQL_LISTEN_ADDR_RAFT = "127.0.0.1";
        HQL_DATA_DIR = "/app/data";
        BOOTSTRAP_DIR = "/app/bootstrap";
        # clients.json is re-applied on every start (missing created, changed updated, nothing deleted).
        BOOTSTRAP_RECONCILE = "true";
        SMTP_TLS_MODE = "starttls";
        # Updates come from the nightly updater, not from a GitHub version check; no sponsor mails, no extras.
        DISABLE_APP_VERSION_CHECK = "true";
        SPONSOR_EMAIL_REMINDER_DISABLE = "true";
        METRICS_ENABLE = "false";
        SWAGGER_UI_ENABLE = "false";
        LDAP_ENABLE = "false";
        LOG_LEVEL = "info";
      };
      environmentFiles = [ config.sops.templates."rauthy.env".path ];
      volumes = [
        "${state}/data:/app/data"
        "${config.sops.templates."rauthy-clients.json".path}:/app/bootstrap/clients.json:ro"
      ];
      extraOptions = [
        "--network=host"
        "--memory=384m"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
      ];
    };
    systemd.services.podman-rauthy.unitConfig.RequiresMountsFor = [ state ];

    # Public vhost: no forward auth (this is the IdP), CrowdSec access log (0640, group caddy, like every vhost)
    # and the shared rate limit (same numbers as modules/apps/security.nix; not in rateLimitedHosts because that
    # option replaces its default list and the vhost must exist only while Rauthy is enabled).
    services.caddy.virtualHosts.${host} = {
      logFormat = ''
        output file ${config.services.caddy.logDir}/access-${host}.log {
          mode 0640
        }
        format json
      '';
      extraConfig = ''
        rate_limit {
          zone ${lib.replaceStrings [ "." ] [ "_" ] host} {
            key    {client_ip}
            events ${toString rl.burst}
            window ${toString (rl.burst / rl.average)}s
          }
        }
        reverse_proxy 127.0.0.1:${toString httpPort}
      '';
    };

    # Native services (SFTPGo) and host-network containers reach the issuer through its public name; resolve it
    # locally instead of hairpinning through the router (same as authentik.nix).
    networking.hosts."127.0.0.1" = [ host ];
  };
}
