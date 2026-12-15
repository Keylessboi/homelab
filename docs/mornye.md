# Mornye beside Octo (download source)

Mornye (formerly SpotiFLAC) runs as a small container on the `homelab` podman network and
serves as an optional **download source for Octo hearts**, alongside Soulseek. It is not a
music server: Navidrome/Octo keep the library and Octo keeps validation, tagging and filing.

## What the module sets up

`modules/apps/music/mornye.nix`:

- image `ghcr.io/mornyeapp/mornye-python` pinned by digest (`homelab.music.mornye.image`);
- `--web --host 0.0.0.0 --port 8000` on the `homelab` network only (aliases `mornye` and
  `spotiflac`); **no host port** and no Caddy vhost, so there is no new public or LAN surface;
- data on `/srv/apps/mornye/data` (`/data` in the container), music folder mounted at
  `/music` with the same host path as Octo's `/music`, so Octo's hidden staging folder and
  path checks work without `Spotiflac__Folder`;
- `mornye-token` generates a random shared token once in
  `/var/lib/mornye-token/token.env` (root-only StateDirectory, never in the repo);
  Mornye reads `MORNYE_WEB_TOKEN` and Octo reads `Spotiflac__Token` from that file.

`modules/apps/music/octo.nix` enables `Spotiflac__*` when `homelab.music.mornye.enable`
is on, drops the retired Lidarr source/config, and orders hearts Soulseek → Mornye
(`Spotiflac__Placement = "AfterSoulseek"`) → YouTube (lossy Opus last).

While `homelab.music.migration.active` is true, `migration.nix` mounts the Opus staging
dataset at `/music` for Mornye as well as Octo.

## Before deploying

1. No sops key is needed: `mornye-token` creates the shared token at deploy/boot.
   Install the Mornye download extensions into
   `/srv/apps/mornye/data/extensions/<name>/` (each directory needs `manifest.json` and
   its runtime file), or configure a registry. The image ships no download providers:
   without extensions Mornye cannot fetch anything. Extensions are user-installed code;
   review them before installing.
2. Keep the Mornye service order lossless-first and MP3-only-last; that order is Mornye
   state in its data directory, not in this repo. Octo requests `LOSSLESS`.

## Opus policy check

Homelab policy stores the library as Opus VBR 192: lossless stereo files are converted by
`music-opus-convert`, lossy files are kept as-is. Octo validates Mornye files like
Soulseek downloads; if Octo rejects a lossless source that a Mornye extension already
converted to Opus, make that extension hand Octo the lossless file and let the converter
produce the Opus copy.

## P2P stays separate

Mornye is HTTP-only. Soulseek P2P remains `slskd`/`slskr` inside the `airvpn` namespace;
Mornye does not replace it and runs outside the VPN namespace.
