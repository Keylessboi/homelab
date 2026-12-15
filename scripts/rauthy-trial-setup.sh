#!/usr/bin/env bash
# Checks for the loopback-only Rauthy trial (modules/apps/rauthy-trial.nix, docs/rauthy-trial.md).
# Run as root after the deploy: scripts/rauthy-trial-setup.sh
# The test clients, the test user and the admin are created by Rauthy's own bootstrap files (written by
# rauthy-trial-secrets, applied on the first start with an empty database), so this script only VERIFIES
# through the API and curl. Credentials are read from /var/lib/homelab-trials/rauthy/trial.env and never printed.
set -u
STATE=/var/lib/homelab-trials/rauthy
UI_PORT=18444
APP_PORT=18445
UI="http://localhost:$UI_PORT"
APP="http://localhost:$APP_PORT"
RESOLVE=(--resolve "localhost:$UI_PORT:127.0.0.1" --resolve "localhost:$APP_PORT:127.0.0.1")
failed=0

# jq: root's PATH on this host has none (D-20261215-60); fall back to the one in the Nix store.
if ! command -v jq >/dev/null 2>&1; then
  for j in /run/current-system/sw/bin/jq /nix/store/*-jq-*-bin/bin/jq /nix/store/*-jq-*/bin/jq; do
    [[ -x $j ]] && { PATH="$(dirname "$j"):$PATH"; break; }
  done
fi
command -v jq >/dev/null 2>&1 || { echo "FAIL  prereq: jq not found (nix shell nixpkgs#jq -c $0)"; echo "HOMELAB_RESULT failed=1"; exit 1; }

ok()   { echo "PASS  $1: $2"; }
bad()  { echo "FAIL  $1: $2"; failed=$((failed + 1)); }
# val KEY: read a value from trial.env WITHOUT sourcing it (values contain a literal $).
val()  { grep -m1 "^$1=" "$STATE/trial.env" | cut -d= -f2-; }
cu()   { curl -sS --max-time 15 "${RESOLVE[@]}" "$@"; }

[[ $EUID -eq 0 ]] || { echo "run as root"; exit 2; }
[[ -r $STATE/trial.env ]] || { echo "FAIL  prereq: $STATE/trial.env missing (is rauthy-trial-secrets.service done?)"; echo "HOMELAB_RESULT failed=1"; exit 1; }

# 0. wait for Rauthy (first start initialises Hiqlite and applies the bootstrap files)
for _ in $(seq 1 60); do
  [[ $(cu -o /dev/null -w '%{http_code}' "$UI/auth/v1/health" 2>/dev/null) == 200 ]] && break
  sleep 2
done
code=$(cu -o /dev/null -w '%{http_code}' "$UI/auth/v1/health" 2>/dev/null)
[[ $code == 200 ]] && ok health "GET /auth/v1/health -> 200 through the loopback proxy" || bad health "GET /auth/v1/health -> ${code:-none}"

# 1. OIDC discovery: reachable, issuer matches the public URL. With PROXY_MODE=true Rauthy always builds its
# URLs with https (it assumes TLS at the proxy), although the trial proxy itself speaks plain http: the issuer is
# https://localhost:18444/auth/v1/ and only host and port are compared. (Browser flows therefore cannot work on the
# trial, only on the production https instance; the scripted checks below do not follow these redirects.)
disc=$(cu "$UI/.well-known/openid-configuration" 2>/dev/null)
issuer=$(jq -r '.issuer // empty' <<<"$disc" 2>/dev/null)
if [[ -n $issuer ]]; then
  [[ $issuer == "http://localhost:$UI_PORT/"* || $issuer == "https://localhost:$UI_PORT/"* ]] \
    && ok oidc.discovery "issuer $issuer" || bad oidc.discovery "issuer '$issuer' is not localhost:$UI_PORT"
else
  bad oidc.discovery "no issuer in /.well-known/openid-configuration"
fi
for k in authorization_endpoint token_endpoint jwks_uri; do
  [[ -n $(jq -r ".$k // empty" <<<"$disc" 2>/dev/null) ]] && ok "oidc.$k" "present" || bad "oidc.$k" "missing"
done

# 2. API key from the bootstrap file: both test clients exist (no client_secret is read or printed)
api=$(val TRIAL_API_KEY)
clients=$(cu -H "Authorization: API-Key $api" "$UI/auth/v1/clients" 2>/dev/null)
for c in fwd-auth-test trial-oidc; do
  jq -e --arg c "$c" 'any(.[]?; .id == $c)' <<<"$clients" >/dev/null 2>&1 && ok "client.$c" "exists" || bad "client.$c" "not found via /auth/v1/clients (API key, bootstrap files applied?)"
done
users=$(cu -H "Authorization: API-Key $api" "$UI/auth/v1/users" 2>/dev/null)
jq -e --arg e "$(val TRIAL_USER_EMAIL)" 'any(.[]?; .email == $e)' <<<"$users" >/dev/null 2>&1 && ok user.test "test user exists" || bad user.test "test user not found via /auth/v1/users"

# 3. forward auth, unauthenticated: must be sent to the login (302 with Location, https because of PROXY_MODE)
# or refused (401), never 200
out=$(cu -o /dev/null -D - -w 'CODE=%{http_code}\n' "$APP/" 2>/dev/null)
code=$(sed -n 's/^CODE=//p' <<<"$out")
loc=$(grep -i '^location:' <<<"$out" | head -1 | tr -d '\r')
if [[ $code == 302 && $loc == *"/auth/v1/"* ]]; then ok fwd.unauth "302 to Rauthy ($(sed 's/[?].*//' <<<"$loc"))"
elif [[ $code == 401 ]]; then ok fwd.unauth "401"
else bad fwd.unauth "unauthenticated GET / -> ${code:-none} (location: ${loc:-none}), expected 302 to Rauthy or 401"; fi

# 3b. the injected callback is routed to Rauthy (a bare call without state must be rejected by Rauthy, not 404 from Caddy)
code=$(cu -o /dev/null -w '%{http_code}' "$APP/oidc/rauthy/callback" 2>/dev/null)
[[ $code =~ ^(400|401|403|302)$ ]] && ok fwd.callback "callback route reaches Rauthy (HTTP $code)" || bad fwd.callback "callback route -> ${code:-none} (expected a Rauthy 4xx/302)"

# 4. forward auth, authenticated (simple type, Bearer JWT from the password grant of the test client)
tok=$(cu -X POST "$UI/auth/v1/oidc/token" \
  --data-urlencode grant_type=password --data-urlencode "username=$(val TRIAL_USER_EMAIL)" \
  --data-urlencode "password=$(val TRIAL_USER_PASSWORD)" --data-urlencode client_id=trial-oidc \
  --data-urlencode "client_secret=$(val TRIAL_OIDC_CLIENT_SECRET)" 2>/dev/null | jq -r '.access_token // empty' 2>/dev/null)
if [[ -z $tok ]]; then
  bad fwd.auth "no access token from the password grant (check the grant settings of client trial-oidc)"
else
  code=$(cu -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" "$APP/bearer" 2>/dev/null)
  [[ $code == 200 ]] && ok fwd.auth "valid bearer token -> 200 ok" || bad fwd.auth "valid bearer token -> ${code:-none}"
  code=$(cu -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${tok}x" "$APP/bearer" 2>/dev/null)
  [[ $code =~ ^(400|401|403)$ || $code == 302 ]] && ok fwd.badtoken "tampered token refused ($code)" || bad fwd.badtoken "tampered token -> ${code:-none}, expected a refusal"
fi
echo "INFO  the browser flow (login, then 200 'ok' on $APP/) needs a human or a browser: docs/rauthy-trial.md"

# 5. nothing may listen outside loopback
wild=$(ss -H -tln | awk '{print $4}' | grep -E ":(18443|18444|18445|18446|18447)$" | grep -vE '^(127\.|\[::1\])' || true)
[[ -z $wild ]] && ok net.loopback "trial ports listen on loopback only" || bad net.loopback "non-loopback listener: $wild"

echo "HOMELAB_RESULT failed=$failed"
[[ $failed -eq 0 ]]
