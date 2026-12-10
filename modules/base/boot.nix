# Headless-safe boot: systemd initrd with LUKS unlock by TPM2 (once enrolled) or, as the
# always-available fallback, by SSH into the initrd, plus "never stop at an unseen console".
#
# The machine has no screen/keyboard access. If the TPM cannot unlock (nothing enrolled yet,
# PCRs changed), the initrd waits for the passphrase indefinitely (see disko.nix: timeout=0,
# tries=0) and answers on 192.168.1.67:2222 (static address, modules/base/networking.nix):
#
#   ssh -p 2222 root@192.168.1.67 systemd-tty-ask-password-agent --query
#   (or log in and run `systemd-tty-ask-password-agent --query`; type the passphrase)
#
# The initrd SSH host key is generated before install and passed with nixos-anywhere
# --extra-files as /etc/secrets/initrd/ssh_host_ed25519_key (docs/install.md). It is a plain
# string path on purpose: it must never be copied into the Nix store.
{ config, ... }:
{
  boot.initrd.systemd.enable = true;

  boot.initrd.network = {
    enable = true;
    ssh = {
      enable = true;
      port = 2222; # distinct from the running system's sshd so known_hosts do not clash
      hostKeys = [ "/etc/secrets/initrd/ssh_host_ed25519_key" ];
      # Same keys as travis (users.nix): Chromebook/godmode-dev key, owner key, k8s-worker key.
      authorizedKeys = config.users.users.travis.openssh.authorizedKeys.keys;
    };
  };

  # Reboot 30 s after a kernel panic instead of hanging.
  boot.kernelParams = [ "panic=30" ];
}
