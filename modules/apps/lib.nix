# Shared helpers for the app modules: Caddy snippets reproducing the Traefik +
# Authentik forward-auth setup of the previous cluster, and the container network.
{ lib }:
rec {
  # Podman network shared by the container apps (see net.nix). The host is the
  # gateway of this network, so containers reach native services at hostAddr.
  netName = "homelab";
  subnet = "10.89.0.0/24";
  hostAddr = "10.89.0.1";
  # Fixed address of the cellarr container: Prowlarr (inside the airvpn namespace, which routes to this
  # subnet but not to host loopback) pushes indexers to it. Keep in sync with --ip in cellarr.nix.
  cellarrAddr = "10.89.0.20";

  # Old in-cluster service names that are stored inside migrated app databases/configs,
  # mapped to where the (native) service lives now. Containers get these as --add-host
  # entries, so nothing stored in those apps has to be edited. nsAddr is the VPN namespace
  # address (qBittorrent 8080, slskd 5030 live there).
  compatHosts = nsAddr:
    lib.mapAttrsToList (n: ip: "--add-host=${n}:${ip}") {
      "qbittorrent.downloads.svc.cluster.local" = nsAddr;
      "slskd.downloads.svc.cluster.local" = nsAddr;
      "vpn-proxy.downloads.svc.cluster.local" = nsAddr;
      "navidrome.navidrome.svc.cluster.local" = hostAddr;
      "flaresolverr.flaresolverr.svc.cluster.local" = hostAddr;
    };

  # Authentik server (and its embedded outpost) on loopback, see authentik.nix.
  akUpstream = "127.0.0.1:9000";

  # Headers the outpost returns and the apps may trust.
  akHeaders = [
    "X-Authentik-Username"
    "X-Authentik-Groups"
    "X-Authentik-Entitlements"
    "X-Authentik-Email"
    "X-Authentik-Name"
    "X-Authentik-Uid"
    "X-Authentik-Jwt"
    "X-Authentik-Meta-Jwks"
    "X-Authentik-Meta-Outpost"
    "X-Authentik-Meta-Provider"
    "X-Authentik-Meta-App"
    "X-Authentik-Meta-Version"
  ];

  # Outpost endpoints (login redirect, callback) must reach Authentik unauthenticated.
  outpostHandle = ''
    handle /outpost.goauthentik.io/* {
      reverse_proxy ${akUpstream}
    }
  '';

  # Forward auth to the embedded outpost; copies the Authentik identity headers
  # to the upstream (Navidrome uses X-authentik-username as its proxy-auth user).
  forwardAuth = ''
    forward_auth ${akUpstream} {
      uri /outpost.goauthentik.io/auth/caddy
      copy_headers ${lib.concatStringsSep " " akHeaders}
      trusted_proxies private_ranges
    }
  '';

  # Equivalent of the cluster's strip-auth-headers middleware: bypass paths must not
  # let a client smuggle identity headers into the app.
  stripAuthHeaders = lib.concatMapStringsSep "\n" (h: "request_header -${h}") (akHeaders ++ [ "Remote-User" ]);

  # Protected site: everything behind forward auth, outpost endpoints open, and
  # optional bypass path matchers (list of "path" lists) proxied without auth.
  # bypassPaths example: [ "/rest" "/rest/*" ] (a Caddy `path` matcher).
  protectedSite =
    { upstream, bypassPaths ? [ ], extraHandles ? "", extra ? "" }:
    ''
      ${extra}
      ${outpostHandle}
      ${lib.optionalString (bypassPaths != [ ]) ''
        @bypass path ${lib.concatStringsSep " " bypassPaths}
        handle @bypass {
          ${stripAuthHeaders}
          reverse_proxy ${upstream}
        }
      ''}
      ${extraHandles}
      handle {
        ${forwardAuth}
        reverse_proxy ${upstream}
      }
    '';
}
