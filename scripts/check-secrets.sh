#!/usr/bin/env bash
# check-secrets.sh - check the three provider keys from Secrets Manager to the cluster,
# without printing any key. Run: bash check-secrets.sh   (needs aws, kubectl, jq)
#   AWS_PROFILE (default "default") and REGION (default eu-west-1) can be overridden.
set -uo pipefail
PROFILE="${AWS_PROFILE:-default}"
REGION="${REGION:-eu-west-1}"
NS=ai-platform

check() {
  local aws_name="$1" k8s_name="$2"
  printf '\n== %s -> %s\n' "$aws_name" "$k8s_name"

  # 1. AWS side: exists, has a value, key name is exactly apiKey
  local keys
  keys=$(aws secretsmanager get-secret-value --secret-id "$aws_name" --profile "$PROFILE" --region "$REGION" \
           --query SecretString --output text 2>&1 | jq -c 'keys' 2>/dev/null || true)
  case "$keys" in
    '["apiKey"]') echo "  [OK]    AWS secret has key apiKey" ;;
    '')           echo "  [FAIL]  AWS secret missing, empty, not JSON, or no permission to read it" ;;
    *)            echo "  [FAIL]  AWS secret keys are $keys - must be exactly [\"apiKey\"]" ;;
  esac

  # 2. ESO: synced?
  local status
  status=$(kubectl get externalsecret "$k8s_name" -n "$NS" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}/{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null || true)
  if [ "${status%%/*}" = "True" ]; then echo "  [OK]    ExternalSecret synced"
  else
    echo "  [FAIL]  ExternalSecret not synced ($status)"
    echo "          -> kubectl logs -n external-secrets deploy/external-secrets --since=10m | grep $aws_name | tail -2"
  fi

  # 3. Kubernetes Secret: present, plausible length
  local len
  len=$(kubectl get secret "$k8s_name" -n "$NS" -o jsonpath='{.data.apiKey}' 2>/dev/null | base64 -d 2>/dev/null | wc -c | tr -d ' ')
  if [ -z "$len" ] || [ "$len" -eq 0 ]; then echo "  [FAIL]  Kubernetes Secret missing or empty"
  elif [ "$len" -lt 20 ]; then echo "  [FAIL]  key is only $len characters - a placeholder, not a real key"
  else echo "  [OK]    Kubernetes Secret has a $len-character key"; fi
}

check ai-gateway/azure-openai/api-key azure-openai-key-1
check ai-gateway/gemini/api-key       gemini-key-1
check ai-gateway/bedrock/api-key      bedrock-key-1
echo
echo "To pull a change now instead of waiting up to 1 hour:"
echo "  kubectl annotate externalsecret azure-openai-key-1 gemini-key-1 bedrock-key-1 -n $NS force-sync=\$(date +%s) --overwrite"
