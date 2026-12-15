# Application modules for awesomemediaserver. Imported by hosts/awesomemediaserver.
# Assumes modules/base provides: users `media` (uid 1000, gid 1001), secrets.nix (sops-nix),
# Caddy (services.caddy.enable) and the VPN-Confinement NixOS module
# (vpnNamespaces / vpnConfinement). The podman oci-containers backend is enabled here.
{ config, lib, ... }:
let
  cfg = config.homelab.apps;
in
{
  imports = [
    ./net.nix
    ./postgres.nix
    ./immich.nix
    ./vaultwarden.nix
    ./notesnook.nix
    ./authentik.nix
    ./files.nix
    ./security.nix
    ./dashboard.nix
    ./gaming.nix
    ./godmode.nix
    ./rauthy-trial.nix
    ./rauthy.nix
    ./container-stop.nix
    ./music/vpn.nix
    ./music/qbittorrent.nix
    ./music/slskd.nix
    ./music/slskr.nix
    ./music/cellarr.nix
    ./music/mornye.nix
    ./music/octo.nix
    ./music/qui.nix
    ./music/reapers.nix
    ./music/navidrome.nix
    ./music/beets.nix
    ./music/flaresolverr.nix
    ./music/prowlarr.nix
    ./music/custom-containers.nix
    ./music/retention.nix
    ./music/opus.nix
    ./music/migration.nix
  ];

  options.homelab.apps = {
    domain = lib.mkOption {
      type = lib.types.str;
      default = "sandstorm.chat";
      description = ''
        Public DNS suffix of every app. Hostnames are kept from the previous cluster
        (immich.<domain>, vaultwarden.<domain>, authentik.<domain>, lidarr.<domain>,
        navidrome.<domain>, octo.<domain>, qui.<domain>, notesnook-*.<domain>) plus
        the new files.<domain>.
      '';
    };
    acmeEmail = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Contact address for the public ACME (Let's Encrypt) account used by Caddy.";
    };
  };

  config = {
    # Prowlarr back, owner request 2026-12-13 (docs/prowlarr.md). Seeded once from the old pool's DB copy
    # (read-only source; skipped once /var/lib/prowlarr/prowlarr.db exists).
    homelab.music.prowlarr = {
      enable = true;
      seedDb = "/oldtank/extra/nfs-csi/prowlarr/prowlarr-config/prowlarr.db";
    };

    # PoC, owner request 2026-12-13, loopback only (docs/rauthy-trial.md).
    homelab.rauthyTrial.enable = true;
    # Rauthy at id.<domain> (owner decisions 2026-12-15, docs/authentik-replacement.md section 8). The dataset
    # rpool/apps/rauthy must exist before this deploys (zfs create, runbook step 0).
    homelab.rauthy.enable = true;

    # slskr: trial, owner request 2026-12-13; turn off after the evaluation. Soulseek login with ONE
    # owner-approved trial username (not a random one; the owner accepts the account risk). The
    # credential files are root-only local files, never in the repo or sops.
    homelab.music.slskr = {
      enable = true;
      soulseekLogin = true;
      soulseekUsernameFile = "/var/lib/homelab-trials/slskr/soulseek_username";
      soulseekPasswordFile = "/var/lib/homelab-trials/slskr/soulseek_password";
      # CUTOVER TEST 2026-12-15 (revert this commit to roll back, docs/slskr.md): slskr takes the one AirVPN-forwarded
      # Soulseek port so peers can reach it; slskd is not started (state and secrets kept).
      listenPort = 6874;
    };

    homelab.music.slskd.enable = false;

    virtualisation.podman.enable = true;
    virtualisation.oci-containers.backend = lib.mkDefault "podman";

    # Public certificates through Caddy's automatic ACME (HTTP-01/TLS-ALPN on 80/443).
    services.caddy.email = lib.mkIf (cfg.acmeEmail != null) cfg.acmeEmail;
  };
}
