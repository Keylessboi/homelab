{ ... }:
{
  users.mutableUsers = false;

  users.groups.travis.gid = 1000;
  users.groups.media.gid = 1001;

  users.users.travis = {
    isNormalUser = true;
    uid = 1001;
    group = "travis";
    extraGroups = [
      "wheel"
      "media"
    ];
    # Key-only login; no password (console login disabled, recover via installer).
    # "godmode-dev" is the Chromebook key (~/.ssh/id_ed25519.pub); "servers" is the owner key.
    # These keys also unlock the LUKS volume over SSH in the initrd (modules/base/boot.nix).
    openssh.authorizedKeys.keys = [
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQCkEiT+TLIoxatlxrx2VzACHncrWWCwyxjeDdy901TFMfkKNIQ/l+Rx0HfxcR4gWk7DnHRNRQRjIfu35VkViJIhPiPuJAmF8vrhrDPRM1FNRxnpdq/vUjIOGe7vocsjCTbKwMexy7VU4gvioeGsPGJNe9VsRNVN2XncejuIRLzLJ80dHtt0aWgLquVd4xzVND6S1b+4nmFF5buI6rVUqLvU1a8n3UkGWGNDIi1ao+wrroJDHgkqu3KtWYI+wFuYLaM4xZ2bdjW9zMcdsoMI7Nwd7xw46M+FHdo2Y4nHuC0PYIprTQ0n73rRcqP7Xog0QJ08AYvw8yn5AiFFQIowQ6cpRPNxQVPFpzaHTXGuZMy3OxWiSpNTJJZGeFJC/FV73Fyayg3f7JsgMzFgZLWT/iBlBWth0SzJ64egU05KKZUeYINGnO0Uf0+KPRP1Qo4F2jKDffNw3FyFFrRoncs75d/ni9QPU+rYsL37Wfy70heOlLmzKbDYsV5eRpdi8JQPSk/Yym+pTJXqxMNHUcbQXt+6OTu+4En6jCNrzgTJYGw9IpT1TfvBgInHr7mG3Os6hXGXUR7dt+C6TRxjOAL6Awca9HqRxllOK4hBSHhrkaNH4uYsQLvP5UK+Q77Nf52ODcoQhWxgP4nrE2BOeubxbwwQLhdGc64MyuzJhRLvS2cQhw== servers"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKEwy3HyGNQ5wlREOasyEaTJBOBt2Wd8shMbRbpm4XNq k8s-worker@opencode"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILOXepR0LRumuET3uLC8UYAWEF56MOC+oTTxby6YILrD godmode-dev"
    ];
  };

  # Service account that owns media files (uid/gid match the existing data).
  users.users.media = {
    isSystemUser = true;
    uid = 1000;
    group = "media";
  };

  security.sudo.wheelNeedsPassword = false;
}
