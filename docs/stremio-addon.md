# Stremio add-on

`modules/apps/stremio-addon.nix` runs a small Stremio add-on for openly licensed media (Blender open movies,
Prelinger Archives, NASA video) on `127.0.0.1:7010`, and offers it to the tailnet with Tailscale Serve on HTTPS
port 7443. Nothing is opened on the LAN or the internet. The add-on has no login: anyone the tailnet ACLs allow
to reach this node can use it.

In Stremio, add `https://<server>.<tailnet>.ts.net:7443/manifest.json` (or open `/configure` there first).

## Code

The code is not in this repo. It lives in `/srv/dev/stremio-addon` (dev dataset: not snapshotted, not backed up),
with `node_modules` installed by `devrun npm install`. Sources are listed in its `config/sources.json`.
After changing code or sources: `sudo systemctl restart stremio-addon`.

The service runs as a throwaway system user in `dev.slice`, so it has no sudo rights.

## Checks

`stremio.health` in `scripts/smoke-test.sh`; logs: `journalctl -u stremio-addon`.
