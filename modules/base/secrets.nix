# Secrets with sops-nix. ONE encrypted file, secrets/secrets.yaml, holds every secret the
# apps need; it is exported once from the old cluster (Doppler/Kubernetes) and edited with
# `sops secrets/secrets.yaml` afterwards. The encrypted file is public-safe (age); the
# plaintext is never in the repo or the Nix store (values are decrypted by sops-install-secrets
# at activation into /run/secrets, a tmpfs).
#
# Layout: flat by group. Top-level keys are groups (airvpn, notesnook, octo, authentik, ...),
# each a map of ENV_KEY: value. A single value is `sops.secrets."<group>/<KEY>"`; an env or
# config file that mixes several values is a `sops.templates."<name>"` whose content uses
# `config.sops.placeholder."<group>/<KEY>"` (rendered to /run/secrets/rendered/<name>).
# Consumers are declared in the module that uses them (owner/mode/restartUnits there).
# Group/key -> consumer table: secrets/README.md.
#
# Host key: a dedicated age key at /var/lib/sops-nix/key.txt (generated before install, NOT
# derived from the SSH host key; see docs/install.md). The owner holds a second, offline
# recovery recipient (.sops.yaml).
#
# Not here: the ZFS tank key (/etc/zfs/keys/tank.key, a local root-only file, see zfs.nix) and
# Tailscale (the owner runs `tailscale up` once).
{ ... }:
let
  secretsFile = ../../secrets/secrets.yaml;
in
{
  # Until secrets/secrets.yaml exists, point at a file that does (the README) so evaluation in
  # CI still succeeds; a real build/activation without the file fails in sops-install-secrets.
  sops.defaultSopsFile =
    if builtins.pathExists secretsFile then secretsFile else ../../secrets/README.md;
  sops.validateSopsFiles = false;
  sops.defaultSopsFormat = "yaml";

  sops.age = {
    keyFile = "/var/lib/sops-nix/key.txt";
    sshKeyPaths = [ ];
    generateKey = false;
  };
  # sops-nix also imports GPG keys from the SSH host RSA key by default; this host uses age only.
  sops.gnupg.sshKeyPaths = [ ];
}
