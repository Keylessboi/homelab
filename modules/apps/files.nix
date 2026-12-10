# Lightweight WebDAV file service replacing Nextcloud: native services.sftpgo
# (nixpkgs 2.7.6) with the web client and WebDAV enabled, bound to loopback behind Caddy.
# Data under /tank/apps/files. SFTP/FTP stay disabled (port 0).
# TODO: OIDC login through Authentik. Create an OIDC application/provider in Authentik
# (redirect https://files.<domain>/web/oidc/redirect), then add the placeholders below to
# settings.httpd.bindings[0].oidc (config_url, client_id, redirect_base_url, scopes,
# username_field) and supply client_secret from the sops file (files/FILES_OIDC_CLIENT_SECRET, to add; declare
# a sops.secrets."files/FILES_OIDC_CLIENT_SECRET" entry when wiring, see secrets/README.md). Until then, create
# local users in the web admin (https://files.<domain>/web/admin).
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # sftpgo's nixpkgs license is marked unfreeRedistributable; allow only it.
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "sftpgo" "claude-code" ];

  services.sftpgo = {
    enable = true;
    dataDir = "/tank/apps/files";
    settings = {
      httpd.bindings = [
        {
          address = "127.0.0.1";
          port = 8090;
          enable_web_admin = true;
          enable_web_client = true;
          # oidc = { config_url = ""; client_id = ""; redirect_base_url = "https://files.${domain}"; };
        }
      ];
      webdavd.bindings = [
        {
          address = "127.0.0.1";
          port = 8091;
        }
      ];
      data_provider.users_base_dir = "/tank/apps/files/data";
    };
  };

  systemd.tmpfiles.settings."10-files" = {
    "/tank/apps/files".d = { user = "sftpgo"; group = "sftpgo"; mode = "0750"; };
    "/tank/apps/files/data".d = { user = "sftpgo"; group = "sftpgo"; mode = "0750"; };
  };
  systemd.services.sftpgo.unitConfig.RequiresMountsFor = [ "/tank/apps/files" ];

  # One hostname: WebDAV lives under /dav, everything else is the web client/admin.
  services.caddy.virtualHosts."files.${domain}".extraConfig = ''
    request_body {
      max_size 20GB
    }
    handle /dav/* {
      uri strip_prefix /dav
      reverse_proxy 127.0.0.1:8091
    }
    handle {
      reverse_proxy 127.0.0.1:8090
    }
  '';
}
