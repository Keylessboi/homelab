{ ... }:
{
  # Exporters listen on all interfaces but the firewall only opens them on
  # tailscale0 (trusted). Prometheus/Grafana are not deployed here.
  services.prometheus.exporters.node = {
    enable = true;
    enabledCollectors = [ "systemd" ];
  };
  services.prometheus.exporters.zfs.enable = true;
}
