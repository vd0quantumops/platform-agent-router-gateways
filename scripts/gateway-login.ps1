# gateway-login.ps1 - sign in to the AI gateway with SSO (Windows)
# Usage:  .\gateway-login.ps1  [--check | --test | --browser | --print-token | --logout]
# These values are not secrets: share this file with every user.
# If scripts are blocked: Set-ExecutionPolicy -Scope CurrentUser RemoteSigned

$env:GATEWAY_TENANT_ID  = "YOUR_TENANT_ID"
$env:GATEWAY_API_ID     = "YOUR_GATEWAY_API_CLIENT_ID"     # ai-gateway-api
$env:GATEWAY_CLI_APP_ID = "YOUR_CLI_APP_CLIENT_ID"         # ai-gateway-cli
$env:GATEWAY_URL        = "https://ai-gateway.example.com" # no /v1 at the end

python "$PSScriptRoot\gateway-login.py" @args
