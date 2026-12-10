# Lightweight WebDAV file service replacing Nextcloud: native services.sftpgo
# (nixpkgs 2.7.6) with the web client and WebDAV enabled, bound to loopback behind Caddy.
# Data under /tank/apps/files. SFTP/FTP stay disabled (port 0).
# OIDC login through Authentik (application `files`, client id files-oidc, redirect
# https://files.<domain>/web/oidc/redirect; the old Nextcloud logged in the same way). The client secret is
# files/FILES_OIDC_CLIENT_SECRET in sops, read by SFTPGo from a file. Users are matched by the
# preferred_username claim to EXISTING SFTPGo users (they keep their home directories); SFTPGo creates no
# user on first OIDC login (no pre-login hook) and, without role_field, OIDC never yields an admin.
# Create the users in the web admin (https://files.<domain>/web/admin) with the Authentik usernames.
{ config, lib, ... }:
let
  domain = config.homelab.apps.domain;
in
{
  # sftpgo's nixpkgs license is marked unfreeRedistributable; allow only it.
  homelab.unfreePackages = [ "sftpgo" ];

  sops.secrets."files/FILES_OIDC_CLIENT_SECRET" = {
    owner = "sftpgo";
    restartUnits = [ "sftpgo.service" ];
  };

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
          oidc = {
            config_url = "https://authentik.${domain}/application/o/files/";
            client_id = "files-oidc";
            client_secret_file = config.sops.secrets."files/FILES_OIDC_CLIENT_SECRET".path;
            redirect_base_url = "https://files.${domain}";
            scopes = [ "openid" "profile" "email" ];
            username_field = "preferred_username";
          };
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
