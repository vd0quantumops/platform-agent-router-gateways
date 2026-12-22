#!/usr/bin/env bash
# gateway-login.sh - sign in to the AI gateway with SSO (Mac/Linux)
# Usage:  ./gateway-login.sh  [--check | --test | --browser | --print-token | --logout]
# These values are not secrets: share this file with every user.

export GATEWAY_TENANT_ID="YOUR_TENANT_ID"
export GATEWAY_API_ID="YOUR_GATEWAY_API_CLIENT_ID"     # ai-gateway-api
export GATEWAY_CLI_APP_ID="YOUR_CLI_APP_CLIENT_ID"     # ai-gateway-cli
export GATEWAY_URL="https://ai-gateway.example.com"   # no /v1 at the end

# use the first Python that has msal installed (Anaconda and Homebrew can both be present)
for PY in python python3 /usr/bin/python3; do
  if command -v "$PY" >/dev/null 2>&1 && "$PY" -c "import msal" 2>/dev/null; then
    exec "$PY" "$(dirname "$0")/gateway-login.py" "$@"
  fi
done
echo "[FAIL] no Python with msal found -> run: python -m pip install msal openai" >&2
exit 1
