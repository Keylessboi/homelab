{ ... }:
{
  # No auth key in the secrets file: after the first boot the owner runs `tailscale up` once
  # (state persists in /var/lib/tailscale). See docs/install.md.
  services.tailscale = {
    enable = true;
    openFirewall = true;
    useRoutingFeatures = "client";
  };
}
