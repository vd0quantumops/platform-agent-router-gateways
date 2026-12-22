#!/usr/bin/env bash
# get-token.sh - get an Entra ID token for the AI gateway and check every part of it.
#
# Usage:
#   bash get-token.sh                          # check inputs, get token, check claims
#   bash get-token.sh --test-url https://ai-gateway.example.com   # ...and call the gateway with it
#   TOKEN=$(bash get-token.sh --print-token)   # put the token in a variable (zsh or bash)
#
# Reads from the environment:
#   TENANT_ID       Directory (tenant) ID
#   GATEWAY_API_ID  Application (client) ID of ai-gateway-api
#   APP_ID          Application (client) ID of the client app (e.g. ai-gateway-test-client)
#   APP_SECRET      Secret *Value* of that same client app (asked for, hidden, if not set)
#   ROLE            Optional, default AI.Gateway.Invoke
#
# All messages go to stderr; with --print-token only the token goes to stdout.
# Works with the bash 3.2 that ships with macOS.

set -uo pipefail

ROLE="${ROLE:-AI.Gateway.Invoke}"
PRINT_TOKEN=0
TEST_URL=""
ERRORS=0
GUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

usage() {
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//' >&2
}

ok()      { printf '  [OK]    %s\n' "$*" >&2; }
warn()    { printf '  [WARN]  %s\n' "$*" >&2; }
fail()    { printf '  [FAIL]  %s\n' "$*" >&2; ERRORS=$((ERRORS + 1)); }
hint()    { printf '          -> %s\n' "$*" >&2; }
section() { printf '\n== %s\n' "$*" >&2; }
stop_if_errors() {
  if [ "$ERRORS" -gt 0 ]; then
    printf '\nStopped: %d problem(s) above. Fix them and run again.\n' "$ERRORS" >&2
    exit 1
  fi
}
mask() { local v="$1"; printf '%s...%s' "${v:0:8}" "${v: -4}"; }

# ---------------------------------------------------------------- arguments
while [ $# -gt 0 ]; do
  case "$1" in
    --print-token) PRINT_TOKEN=1; shift ;;
    --test-url)
      if [ -z "${2:-}" ]; then echo "--test-url needs a URL, e.g. https://ai-gateway.example.com" >&2; exit 2; fi
      TEST_URL="${2%/}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
done

# ---------------------------------------------------------------- 1. tools
section "1. Tools"
for t in curl jq python3; do
  if command -v "$t" >/dev/null 2>&1; then ok "$t found"; else fail "$t is not installed"; hint "Mac: brew install $t"; fi
done
stop_if_errors

# ---------------------------------------------------------------- 2. inputs
section "2. Inputs"
check_guid() {
  local name="$1" where="$2" val="${!1:-}"
  if [ -z "$val" ]; then
    fail "$name is empty"; hint "export $name=...   ($where)"
  elif [[ ! $val =~ $GUID_RE ]]; then
    fail "$name is not a GUID: '$val'"; hint "copy it again from $where"
  else
    ok "$name = $(mask "$val")"
  fi
}
check_guid TENANT_ID      "either app -> Overview -> Directory (tenant) ID"
check_guid GATEWAY_API_ID "ai-gateway-api -> Overview -> Application (client) ID"
check_guid APP_ID         "ai-gateway-test-client -> Overview -> Application (client) ID"

if [ -n "${APP_ID:-}" ] && [ "${APP_ID:-}" = "${GATEWAY_API_ID:-}" ]; then
  fail "APP_ID and GATEWAY_API_ID are the same"
  hint "APP_ID must be the client app (ai-gateway-test-client), not ai-gateway-api"
fi
case "${APP_ID:-}" in
  00000003-0000-0000-c000-*)
    fail "APP_ID is Microsoft Graph's ID, not your app"
    hint "you copied it from the API permissions list; use the client app's Overview page" ;;
esac
stop_if_errors

if [ -z "${APP_SECRET:-}" ]; then
  if [ -t 0 ]; then
    printf '  App client secret (the Value column, not Secret ID): ' >&2
    IFS= read -rs APP_SECRET; echo >&2
  else
    fail "APP_SECRET is not set and there is no terminal to ask for it"
  fi
fi
if [ -z "${APP_SECRET:-}" ]; then
  fail "APP_SECRET is empty"
elif [[ $APP_SECRET =~ $GUID_RE ]]; then
  fail "APP_SECRET looks like a Secret ID (a GUID), not the secret value"
  hint "ai-gateway-test-client -> Certificates & secrets -> New client secret -> copy the Value column"
elif [[ $APP_SECRET =~ [[:space:]] ]]; then
  fail "APP_SECRET contains a space or line break (copy/paste problem)"
elif [ "${#APP_SECRET}" -lt 30 ]; then
  fail "APP_SECRET is only ${#APP_SECRET} characters; a secret value is about 40"
else
  ok "APP_SECRET set (${#APP_SECRET} characters)"
fi
stop_if_errors

# ---------------------------------------------------------------- 3. tenant
section "3. Tenant"
EXPECTED_ISS="https://login.microsoftonline.com/$TENANT_ID/v2.0"
DISC=$(curl -s -m 15 "https://login.microsoftonline.com/$TENANT_ID/v2.0/.well-known/openid-configuration" || true)
DISC_ISS=$(printf '%s' "$DISC" | jq -r '.issuer // empty' 2>/dev/null || true)
if [ -z "$DISC_ISS" ]; then
  fail "Entra does not know this tenant, or there is no network"
  hint "check TENANT_ID, and that you can reach login.microsoftonline.com"
else
  ok "tenant exists (issuer $DISC_ISS)"
fi
stop_if_errors

# ---------------------------------------------------------------- 4. token request
section "4. Token request"
# The secret is sent from stdin so it does not appear in the process list, and
# every field is URL-encoded so secrets containing + & = ~ work.
RESP=$(printf '%s' "$APP_SECRET" | curl -s -m 30 -X POST \
  "https://login.microsoftonline.com/$TENANT_ID/oauth2/v2.0/token" \
  --data-urlencode "client_id=$APP_ID" \
  --data-urlencode "client_secret@-" \
  --data-urlencode "scope=api://$GATEWAY_API_ID/.default" \
  --data-urlencode "grant_type=client_credentials" || true)
TOKEN=$(printf '%s' "$RESP" | jq -r '.access_token // empty' 2>/dev/null || true)

if [ -z "$TOKEN" ]; then
  CODE=$(printf '%s' "$RESP" | jq -r '.error_codes[0] // empty' 2>/dev/null || true)
  DESC=$(printf '%s' "$RESP" | jq -r '.error_description // empty' 2>/dev/null | head -1 || true)
  fail "Entra refused: ${DESC:-no response}"
  case "$CODE" in
    7000215) hint "wrong secret: use the Value of a secret created on the APP_ID app" ;;
    7000222) hint "secret expired: create a new client secret on the APP_ID app" ;;
    700016)  hint "APP_ID not found in this tenant: check APP_ID and TENANT_ID" ;;
    500011)  hint "gateway API not found: check GATEWAY_API_ID, and that ai-gateway-api -> Expose an API"
             hint "has Application ID URI api://$GATEWAY_API_ID" ;;
    501051)  hint "APP_ID has no '$ROLE' role. On the APP_ID app: API permissions -> Add -> My APIs ->"
             hint "ai-gateway-api -> Application permissions -> $ROLE -> Grant admin consent; wait 5 min."
             hint "Also check APP_ID and APP_SECRET come from the app that has this permission." ;;
    90002)   hint "tenant not found: check TENANT_ID" ;;
    "")      hint "no answer from Entra: check network / proxy" ;;
  esac
  stop_if_errors
fi
ok "token received"

# ---------------------------------------------------------------- 5. token claims
section "5. Token claims"
CLAIMS=$(TOKEN="$TOKEN" python3 -c '
import os, base64, json
p = os.environ["TOKEN"].split(".")[1]
p += "=" * (-len(p) % 4)
print(json.dumps(json.loads(base64.urlsafe_b64decode(p))))
' 2>/dev/null || true)
if [ -z "$CLAIMS" ]; then
  fail "could not decode the token"; stop_if_errors
fi

claim() { printf '%s' "$CLAIMS" | jq -r "$1 // empty"; }
ISS=$(claim '.iss'); AUD=$(claim '.aud'); AZP=$(claim '.azp // .appid')
TID=$(claim '.tid'); EXP=$(claim '.exp'); VER=$(claim '.ver')
ROLES=$(claim '(.roles // []) | join(", ")')

if [ "$ISS" = "$EXPECTED_ISS" ]; then ok "iss   = $ISS"
else
  fail "iss   = $ISS (expected $EXPECTED_ISS)"
  case "$ISS" in https://sts.windows.net/*)
    hint "this is a v1 token: ai-gateway-api -> Manifest -> requestedAccessTokenVersion = 2, Save, wait 5 min" ;;
  esac
fi

if [ "$AUD" = "$GATEWAY_API_ID" ] || [ "$AUD" = "api://$GATEWAY_API_ID" ]; then ok "aud   = $AUD"
else fail "aud   = $AUD (expected $GATEWAY_API_ID)"; fi

if [ "$AZP" = "$APP_ID" ]; then ok "azp   = $AZP (the calling app)"
else fail "azp   = $AZP (expected $APP_ID)"; fi

if [ "$TID" = "$TENANT_ID" ]; then ok "tid   = $TID"
else fail "tid   = $TID (expected $TENANT_ID)"; fi

if [ "$VER" = "2.0" ]; then ok "ver   = 2.0"
else warn "ver   = ${VER:-missing} (expected 2.0)"; fi

if printf '%s' "$CLAIMS" | jq -e --arg r "$ROLE" '(.roles // []) | index($r)' >/dev/null 2>&1; then
  ok "roles = $ROLES"
else
  fail "roles = ${ROLES:-none} (must contain $ROLE)"
  hint "grant admin consent for $ROLE on the APP_ID app, wait 5 min, run again"
fi

NOW=$(date +%s)
if [ -n "$EXP" ] && [ "$EXP" -gt "$NOW" ]; then ok "exp   = valid for $(( (EXP - NOW) / 60 )) more minutes"
else fail "exp   = token already expired"; fi
stop_if_errors

# ---------------------------------------------------------------- 6. optional gateway call
if [ -n "$TEST_URL" ]; then
  section "6. Gateway call: GET $TEST_URL/v1/models"
  BODY=$(mktemp)
  HTTP=$(printf 'Authorization: Bearer %s\n' "$TOKEN" | curl -s -m 30 -o "$BODY" -w '%{http_code}' -H @- "$TEST_URL/v1/models" || true)
  case "$HTTP" in
    200) ok "HTTP 200 - the gateway accepted the token"
         jq -r '.data[]?.id' "$BODY" 2>/dev/null | sed 's/^/          model: /' >&2 ;;
    401) fail "HTTP 401 - the gateway rejected the token"
         hint "check issuer/audiences in security/gateway-auth.yaml match iss and aud above, and that it is applied" ;;
    403) fail "HTTP 403 - token valid but not allowed"
         hint "the SecurityPolicy wants role '$ROLE' in the roles claim" ;;
    404) fail "HTTP 404 - no route for this host/path"
         hint "check the AIGatewayRoute hostnames and that applications/gateway-route.yaml is applied" ;;
    000) fail "no connection - check DNS for the hostname and the NLB" ;;
    *)   fail "HTTP $HTTP"; head -c 300 "$BODY" >&2; echo >&2 ;;
  esac
  rm -f "$BODY"
fi

# ---------------------------------------------------------------- result
if [ "$ERRORS" -gt 0 ]; then
  printf '\nFinished with %d problem(s).\n' "$ERRORS" >&2
  exit 1
fi
printf '\nAll checks passed.\n' >&2
if [ "$PRINT_TOKEN" -eq 1 ]; then
  printf '%s\n' "$TOKEN"
else
  printf 'To use the token in your shell:  TOKEN=$(bash %s --print-token)\n' "$0" >&2
fi
