{ ... }:
let
  secretsFile = ../../secrets/secrets.yaml;
in
{
  # The owner creates secrets/secrets.yaml with `sops`. Until it exists, point
  # at a file that does (README) so evaluation in CI still succeeds; a real
  # build/activation without the file fails at sops-install-secrets instead.
  sops.defaultSopsFile =
    if builtins.pathExists secretsFile then secretsFile else ../../secrets/README.md;
  sops.validateSopsFiles = false;
  sops.defaultSopsFormat = "yaml";

  # Host age identity derived from the SSH host key (ssh-to-age).
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  sops.age.generateKey = false;

  # Base secrets (names documented in secrets/README.md). App secrets are
  # declared by the modules that consume them.
  sops.secrets."zfs/tank-key" = {
    # Hex key text (64 chars, no trailing newline) matching the pool's
    # keylocation, file:///etc/zfs/keys/tank.key.
    path = "/etc/zfs/keys/tank.key";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  sops.secrets."tailscale/authkey" = { };
}
