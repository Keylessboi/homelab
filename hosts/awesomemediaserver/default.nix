{ ... }:
{
  imports = [
    ./hardware.nix
    ./disko.nix
    ../../modules/base
  ];

  # Music cutover done 2026-12-25 (docs/music-cutover.md): the library is tank/media/music (Opus).
  homelab.music.migration.active = false;

  networking.hostName = "awesomemediaserver";
  # Kept from the previous install so existing ZFS pools import cleanly.
  networking.hostId = "a8c04301";

  time.timeZone = "America/New_York";
  i18n.defaultLocale = "en_US.UTF-8";

  # Do not change after install.
  system.stateVersion = "26.11";
}
