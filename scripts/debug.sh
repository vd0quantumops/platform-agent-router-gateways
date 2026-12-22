#!/usr/bin/env bash
# debug.sh - read-only health snapshot of the AI gateway. Prints no keys or tokens.
#   bash scripts/debug.sh                 (HOST, CLUSTER_NAME, AWS_PROFILE, AWS_REGION can be overridden)
set -uo pipefail
HOST="${HOST:-ai-gateway.example.com}"
CLUSTER_NAME="${CLUSTER_NAME:-YOUR_EKS_CLUSTER}"
export AWS_PROFILE="${AWS_PROFILE:-default}" AWS_REGION="${AWS_REGION:-eu-west-1}"
NS=ai-platform
ENVOY=(-n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway)

h() { printf '\n==== %s\n' "$*"; }

h "Identity"
aws sts get-caller-identity --query Arn --output text
kubectl config current-context

h "DNS and TLS for $HOST (expect HTTP 401 without a token)"
dig +short "$HOST" 2>/dev/null || nslookup "$HOST"
curl -sv "https://$HOST/v1/models" -o /dev/null 2>&1 | grep -E 'subject:|expire date|HTTP/' || echo "no answer from $HOST"

h "NLB target health"
for TG in $(aws elbv2 describe-target-groups --query "TargetGroups[?contains(TargetGroupName,'envoy')].TargetGroupArn" --output text 2>/dev/null); do
  aws elbv2 describe-target-health --target-group-arn "$TG" \
    --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table
done

h "Envoy pods"
kubectl get pods "${ENVOY[@]}" -o wide

h "Gateway objects"
kubectl get gateway,aigatewayroute,httproute -n "$NS"
kubectl get backend,aiservicebackend,backendsecuritypolicy,backendtlspolicy -n "$NS"
kubectl get aiservicebackend -n "$NS" -o custom-columns=NAME:.metadata.name,SCHEMA:.spec.schema
kubectl get securitypolicy,backendtrafficpolicy,clienttrafficpolicy -n "$NS"

h "Route: model -> backend / provider model"
kubectl get aigatewayroute ai-gateway-route -n "$NS" \
  -o jsonpath='{range .spec.rules[*]}{.name}{" -> "}{.backendRefs[0].name}{" / "}{.backendRefs[0].modelNameOverride}{"\n"}{end}'

h "Route conditions"
kubectl describe aigatewayroute ai-gateway-route -n "$NS" | grep -A6 Conditions

h "Recent 4xx/5xx in the Envoy access log (last 15 min)"
kubectl logs "${ENVOY[@]}" -c envoy --since=15m --prefix 2>/dev/null \
  | grep -E '"response_code":(4|5)[0-9][0-9]' | tail -5 \
  | jq -rc '{code: .response_code, who: .response_code_details, host: .":authority", path: ."x-envoy-origin-path"}' 2>/dev/null \
  || echo "none"

h "Agent Router errors (last 15 min)"
kubectl logs "${ENVOY[@]}" -c ai-gateway-extproc --since=15m --prefix 2>/dev/null | grep -i -E 'error|warn' | tail -5
kubectl logs -n envoy-ai-gateway-system deploy/ai-gateway-controller --since=15m 2>/dev/null | grep -i error | tail -3
kubectl logs -n envoy-gateway-system deploy/envoy-gateway --since=15m 2>/dev/null | grep -i error | tail -3

h "Rate limit and Redis"
kubectl get pods -n envoy-gateway-system | grep -i ratelimit
kubectl exec -n "$NS" deploy/redis -- redis-cli ping 2>/dev/null || echo "redis-cli ping failed"

h "Secrets and ESO"
kubectl get clustersecretstore aws-secrets-manager
kubectl get externalsecret -n "$NS"
for s in azure-openai-key-1 gemini-key-1 bedrock-key-1; do
  len=$(kubectl get secret "$s" -n "$NS" -o jsonpath='{.data.apiKey}' 2>/dev/null | base64 -d 2>/dev/null | wc -c | tr -d ' ')
  printf '  %-20s key length %s\n' "$s" "${len:-missing}"
done
kubectl logs -n external-secrets deploy/external-secrets --since=15m 2>/dev/null | grep ai-gateway/ | grep -i error | tail -3

h "Pod Identity associations"
aws eks list-pod-identity-associations --cluster-name "$CLUSTER_NAME" \
  --query 'associations[].[namespace,serviceAccount,associationId]' --output table

echo
echo "Next: bash scripts/get-token.sh --test-url https://$HOST, then python scripts/test.py"
