# platform-agent-router-gateways

Kubernetes-native LLM gateway on Amazon EKS.

One secure HTTPS endpoint in front of three LLM providers (Azure OpenAI, Google Gemini and Amazon Bedrock), built with [Agent Router](https://theagentrouter.ai) (formerly Envoy AI Gateway) on Envoy Gateway and Kubernetes.

Applications and people call a single OpenAI-compatible URL with a Microsoft Entra ID token: applications with a client ID and secret, people by signing in with their own work account (SSO). The gateway authenticates the caller, applies rate and token limits, picks the provider from the model name, translates the request, and adds the provider's API key. Applications never see a provider key.

```mermaid
flowchart TB
  A["Application or developer<br/>OpenAI SDK + Entra ID token"]
  A -->|"HTTPS ai-gateway.example.com/v1"| R53["Route 53"]
  R53 --> NLB["Network Load Balancer<br/>TLS ends here, ACM certificate"]
  NLB -->|"HTTP inside the VPC"| ENV
  subgraph EKS["Amazon EKS"]
    ENV["Envoy Gateway pods x3, 3 AZs<br/>JWT check, rate limits"]
    AR["Agent Router filter<br/>model to backend, translation, provider key"]
    REDIS[("Redis<br/>limit counters")]
    ESO["External Secrets Operator"]
    KS[("Kubernetes Secrets")]
    ENV --> AR
    ENV --- REDIS
    ESO --> KS --> AR
  end
  ENTRA["Microsoft Entra ID"] -.->|"signing keys (JWKS)"| ENV
  SM[("AWS Secrets Manager")] -->|"EKS Pod Identity"| ESO
  AR -->|"gpt-4o, api-key header"| AZ["Azure OpenAI"]
  AR -->|"gemini-3.5-flash, Bearer key"| GEM["Google Gemini"]
  AR -->|"eu.anthropic.claude-sonnet-4-6, Bearer key, Converse API"| BR["Amazon Bedrock"]
  ENV -.->|"metrics"| PROM["Prometheus"] --> GRAF["Grafana"]
```

Requests flow top to bottom. Provider keys never leave the gateway: they flow from Secrets Manager through External Secrets into Kubernetes Secrets that only Agent Router reads.

## Contents

- [How it works](#how-it-works)
- [Step-by-step setup](#step-by-step-setup): [Order of work](#order-of-work), [Phase 0](#phase-0--tools-access-and-inputs) to [Phase 14](#phase-14--rotate-keys-with-zero-downtime), [Troubleshooting](#troubleshooting-and-debug-notes), [Go-live](#go-live-checklist-and-rollback)
- [Lessons learned](#lessons-learned)
- [Sources](#sources)

## Features

- **One URL, many providers.** Clients use the standard OpenAI SDK; the `model` field (`gpt-4o`, `gemini-3.5-flash`, `eu.anthropic.claude-sonnet-4-6`) selects the provider. Clients send the provider's real model name; adding a model is one more rule in the route.
- **Caller authentication.** Entra ID JWT validation (issuer, audience, signature) plus an app-role check; unassigned apps and people are refused by Entra itself.
- **SSO for people.** Developers sign in on Microsoft's page with their own account and MFA (device code or browser) and use the token as `api_key`. No secret on laptops; the gateway never sees a password.
- **Per-user limits and usage.** The signed-in user's name becomes a header (spoofed copies are stripped), which drives per-user request and daily token limits and a `user` label on the token metrics.
- **No keys in code or Git.** Provider keys live in AWS Secrets Manager and sync into Kubernetes through External Secrets Operator using EKS Pod Identity (no static AWS credentials).
- **Rate and token limits.** Global request limit, per-model token budgets and per-user limits, counted from real provider usage and stored in Redis.
- **Resilience.** 3 replicas spread across availability zones, PodDisruptionBudget, HPA, connection draining, one retry on 502/503/504, passive health checks.
- **Observability.** Token usage, latency (incl. time to first token) and error rates per model and per user in Prometheus, with a ready-made Grafana dashboard: usage and per-user daily limit on top, errors and health below.
- **Operational scripts.** SSO sign-in helper for people (Mac, Linux, Windows), token checker, end-to-end model test, secret sync checker and a read-only health snapshot.

## Tech stack

Amazon EKS · Envoy Gateway · Agent Router (Envoy AI Gateway) · Gateway API · External Secrets Operator · AWS Secrets Manager · EKS Pod Identity · AWS Load Balancer Controller (NLB) · ACM · Route 53 · Microsoft Entra ID · Redis · Prometheus Operator · Grafana · Python (MSAL, OpenAI SDK)

## Repository layout

```text
helm/            Values for Envoy Gateway and Agent Router
platform/        Namespace, Redis, Envoy service account, EnvoyProxy (creates the NLB), Gateway, client traffic policy
security/        ClusterSecretStore, one ExternalSecret per provider key, JWT SecurityPolicy
providers/       One backend per provider (Backend, AIServiceBackend, BackendSecurityPolicy, BackendTLSPolicy)
  alternatives/  Keyless Bedrock backend using EKS Pod Identity (not applied by default)
applications/    AIGatewayRoute (model -> provider) and traffic policy (limits, retries, health checks)
observability/   PodMonitors and Grafana dashboard (JSON for import, ConfigMap for the Grafana sidecar)
aws/             IAM policy documents used by the setup
scripts/         gateway-login.py/.sh/.ps1 (SSO for people), get-token.sh, test.py, test-simple.py, check-secrets.sh, debug.sh
INPUTS-CHECKLIST.md   Everything to collect before deploying
```

## How it works

### What happens to one request

1. The caller gets an access token from Entra ID: an application with its client ID and secret (MSAL), or a person who signs in with their own work account (SSO, Step 8.3). It calls `https://ai-gateway.example.com/v1/chat/completions` with `"model": "gpt-4o"`.
2. Route 53 resolves the name to an internet-facing Network Load Balancer (NLB). The NLB ends HTTPS with your ACM certificate and passes the traffic to the Envoy pods inside the VPC (3 replicas across 3 Availability Zones).
3. Envoy validates the JWT: issuer, audience, signature and the app role. Bad token → 401, wrong app → 403.
4. Envoy checks the request and token limits in Redis. Over the limit → 429.
5. The Agent Router filter reads the model name, picks the backend with the highest priority, translates the request to the provider's format and injects that provider's API key.
6. The provider answers. The filter records input and output tokens, which feed the token limits and the metrics.


### How the keys reach the gateway

1. You store each key in AWS Secrets Manager, encrypted with your own KMS key.
2. External Secrets Operator (ESO) reads the secrets using EKS Pod Identity (no static AWS keys) and writes them as Kubernetes Secrets in the `ai-platform` namespace.
3. Agent Router's `BackendSecurityPolicy` points at those Kubernetes Secrets and adds the key to each upstream request.

### Design decisions

| Decision | What this guide does | Change it if |
| --- | --- | --- |
| One key per provider | Each provider starts with one key, stored as `key-1`. Rotation still has zero downtime (Phase 14). A second key can be added later as a standby. | You later want a standby key, or a second account or region for capacity: follow "Adding a second key later" in Phase 14. |
| Caller authentication | Entra ID JWT, one shared role (AI.Gateway.Invoke). Applications get it with a client ID and secret (Step 8.2); people get it by signing in with their own account, SSO (Step 8.3). | You use another identity provider: only the issuer, audience and JWKS URL change. |
| Public hostnames | One public URL, `ai-gateway.example.com`, for every application and every provider. The model name in each request decides which provider answers. | — |
| Azure OpenAI | API key (`api-key` header). | — |
| Google | Gemini API key, through Gemini's OpenAI-compatible endpoint. | You must use Vertex AI for enterprise data controls: use keyless Workload Identity Federation instead (noted in Phase 6). |
| Amazon Bedrock | A Bedrock API key in Secrets Manager, called through Bedrock's native Converse API, which serves Claude in eu-west-1 (the OpenAI-compatible endpoint does not). EKS Pod Identity (no key) remains the alternative when someone can create the IAM role. | — |

### Versions

| Component | Version | Note |
| --- | --- | --- |
| Kubernetes (EKS) | 1.32 or later | Agent Router's minimum. Upgrade first if you are on 1.31. |
| Envoy Gateway | v1.10.0 | Confirm it against Agent Router's compatibility matrix before installing. |
| Agent Router | v1.3.0 | Pin CRD chart and controller chart to the same version. |
| External Secrets Operator | latest stable 0.x/1.x | Syncs Secrets Manager → Kubernetes. |


# Step-by-step setup

Every phase ends with a check; finish it before starting the next. Anything in capitals starting with `YOUR_` is a placeholder, and `ai-gateway.example.com` stands for your domain. Every YAML block is also a file in this repository.

## Order of work

The phases are sequential: do them top to bottom, and finish each phase's check step before starting the next. Each phase uses something the previous one created, as shown in the "Needs" column. The only exceptions are the paperwork tasks listed under "Start these early", which other teams can do in parallel.

| Order | Phase | What you get at the end | Needs |
| --- | --- | --- | --- |
| 1 | Phase 0 – Inputs | Every value in the inputs tables, with owners | — |
| 2 | Phase 1 – Prepare EKS | Cluster checked, Pod Identity and Load Balancer Controller running, namespaces created | Phase 0 |
| 3 | Phase 2 – Secrets Manager | KMS key and the provider keys stored, locked down | Phase 0 (provider keys) |
| 4 | Phase 3 – External Secrets | Kubernetes Secrets with the keys in `ai-platform` | Phases 1 and 2 |
| 5 | Phase 4 – Install gateway | Redis, Envoy Gateway and Agent Router running | Phase 1 |
| 6 | Phase 5 – Public URL | NLB with your ACM certificate and DNS; the URL answers 404 | Phase 4 |
| 7 | Phase 6 – Backends | Azure, Gemini and Bedrock registered and `Accepted` | Phases 3 and 4 |
| 8 | Phases 7 + 8 + 9 – Routes, auth, limits | Apply the route, its SecurityPolicy and its BackendTrafficPolicy together | Phases 5 and 6, Entra setup |
| 9 | Phase 10 – Retries | Nothing new to apply (already inside the Phase 9 file); read it to understand failure behaviour | Phase 9 |
| 10 | Phase 11 – Network hardening | Keys locked to your NAT IPs, VPC endpoints | Phase 8 working, so you can test after each change |
| 11 | Phase 12 – Observability | Logs, metrics, alerts | Phase 8 |
| 12 | Phase 13 – Tests | Every test row passed | All of the above |
| 13 | Phase 14 – Rotation | Runbook run once end to end | Phase 13 |
| 14 | Go-live checklist | First app in production | Phase 14 |

### Start these early, in parallel

These are done by other teams and often take days, so request them on day one:

- Entra ID: Steps 8.1, 8.2 and 8.3 (gateway API registration, app roles, client apps, the SSO sign-in app, admin consent, user assignments).
- ACM certificate request and its DNS validation record (Step 5.2), if another team owns DNS.
- Provider keys, quotas and network rules from the Azure, Google and AWS owners.

### Common ordering mistakes

- Bedrock uses a Bedrock API key (Step 6.3), so it needs its secret in Step 2.4 and its ExternalSecret in Step 3.5, like Azure and Gemini. Ask your AWS admin for the key early: your own user usually cannot create it.
- Make sure the ACM certificate is in eu-west-1: the NLB can only use a certificate from its own region.
- Never apply a route (Phase 7) without its SecurityPolicy (Phase 8): in between, anyone on the internet could call the models without a token.
- Steps 8.6 and 8.7 are not installation steps. They are what application teams and users do after go-live; you only run them yourself as a test.

## Phase 0 – Tools, access and inputs

Collect everything in this section before you touch the cluster; most delays in this kind of rollout come from missing access, not from YAML.

### Tools on your workstation

| Tool | Minimum | Check with |
| --- | --- | --- |
| AWS CLI | v2 | `aws --version` |
| kubectl | within one minor version of the cluster | `kubectl version --client` |
| Helm | 3.14 or later | `helm version` |
| jq, curl, openssl | any recent | `jq --version` |

### Run AWS commands with your own profile

Add `--profile <your profile>` (for example `--profile my-profile`) to every `aws` command, or `export AWS_PROFILE=my-profile` once. Without it, a command run on an EC2 host uses the instance’s role (`AmazonSSMRoleForInstances...`) and fails with `AccessDenied`. Check who you are with `aws sts get-caller-identity`.

### Access you need

| Where | Permission | Used for |
| --- | --- | --- |
| EKS | cluster-admin access entry | Installing charts and CRDs |
| AWS IAM | create roles, policies, Pod Identity associations | ESO (and Bedrock with the keyless alternative) |
| AWS KMS + Secrets Manager | create keys and secrets | Storing API keys |
| Route 53 | edit the public hosted zone | DNS records and certificate validation |
| Azure | Cognitive Services Contributor on the Azure OpenAI resource | Reading and regenerating KEY1 / KEY2 |
| Google Cloud | API Keys Admin on the project | Creating and restricting Gemini keys |
| Amazon Bedrock | model access enabled in eu-west-1 | Invoking models |
| Entra ID | Application Administrator | Gateway API registration and app roles |

### Inputs you must provide before starting

Collect every item below, with its owner, before Phase 1. Secret values (provider keys, certificate private keys, client secrets) are never sent by email, chat or ticket: their owner types them straight into AWS Secrets Manager or ACM with the commands in this guide.

**AWS account and cluster**

| Input | Example | Usually from |
| --- | --- | --- |
| AWS account ID and region | `123456789012`, `eu-west-1` | Cloud team |
| EKS cluster name and version (1.32+) | `prod-eks`, `1.32` | Platform team |
| VPC ID and 3 private subnets (one per AZ) for nodes | `vpc-0abc…`, `subnet-0a…` | Network team |
| 3 public subnets for the NLB, tagged `kubernetes.io/role/elb = 1` | `subnet-0p…` | Network team |
| NAT gateway public IPs of the VPC | `52.18.x.x` | Network team |
| Break-glass admin IAM role ARN | `arn:aws:iam::123456789012:role/PlatformAdmin` | Security team |
| S3 bucket for NLB access logs (optional, eu-west-1) | `ai-gateway-nlb-logs-prod` | Platform team |
| CloudTrail log group for the security alert | `aws-cloudtrail-logs-prod` | Security team |
| A non-production cluster for testing | `nonprod-eks` | Platform team |

**DNS and certificates**

| Input | Example | Usually from |
| --- | --- | --- |
| Public domain for the gateway | `ai-gateway.example.com` | DNS owner |
| Route 53 public hosted zone ID for that domain | `Z0123456789ABC` | DNS owner |
| The single public hostname | `ai-gateway.example.com` | You + app owners |
| Certificate choice: AWS ACM public certificate (recommended: free, auto-renews, no key file) or your company CA certificate | ACM | Security team |
| Only if company CA: certificate, chain and private key in PEM, imported into ACM by the security team | `wildcard.pem`, `chain.pem`, `key.pem` | Security team |
| If DNS is not in Route 53: who will add the ACM validation CNAME and the app CNAME records | DNS team contact | DNS owner |

With ACM you do not need any DNS key or certificate file: you add one CNAME record that ACM gives you, and ACM issues and renews the certificate itself.

**Microsoft Entra ID**

| Input | Example | Usually from |
| --- | --- | --- |
| Tenant ID | `11111111-2222-…` | Identity team |
| Gateway API app registration (client ID) with v2 tokens | `ai-gateway-api` | Identity team |
| App role per consuming application | `AI.AppA.Invoke` | Identity team |
| Client app registration per application, and its credential type (certificate or federated identity) | `my-app-client` | App owners |
| Person who grants admin consent | Entra admin | Identity team |

**Azure OpenAI**

| Input | Example | Usually from |
| --- | --- | --- |
| Subscription, resource group, resource name, region | `rg-ai-prod`, `myaoai`, Sweden Central | Azure team |
| Endpoint hostname | `myaoai.openai.azure.com` | Azure team |
| Deployment names, model and model version | `gpt-prod-deploy`, model and version as deployed | Azure team |
| Approved API version | `2024-12-01-preview` | Azure team |
| KEY1 (entered directly into Secrets Manager); KEY2 stays unused for now | — | Azure team |
| Tokens-per-minute quota per deployment | 300K TPM | Azure team |
| Network mode: public with IP allow-list, or private endpoint | IP allow-list | Azure + network team |

**Google Gemini**

| Input | Example | Usually from |
| --- | --- | --- |
| GCP project ID with billing enabled | `ai-gateway-prod` | GCP team |
| Generative Language API enabled on that project | — | GCP team |
| One API key, restricted to that API and the NAT IPs (entered directly into Secrets Manager) | — | GCP team |
| Gemini model names to expose | as listed in Google's model docs | App owners |
| Project quota caps | requests per minute | GCP team |
| Approval of the Gemini API data terms, or a decision to use Vertex AI | — | Legal / security |

**Amazon Bedrock**

| Input | Example | Usually from |
| --- | --- | --- |
| Model IDs or inference profile IDs | `anthropic.…`, `eu.anthropic.…` | App owners |
| Model access enabled in eu-west-1 (and every region a cross-region profile uses) | — | Cloud team |
| Auth method | Bedrock API key (Pod Identity is the keyless alternative) | You + security |
| Exactly one Bedrock API key, created by an AWS admin with an expiry date, entered directly into Secrets Manager | — | Cloud team |
| Service quotas for those models | tokens per minute | Cloud team |

**Limits, cost and operations**

| Input | Example | Usually from |
| --- | --- | --- |
| Requests per minute for the gateway | 600 | App owners |
| Tokens per hour per model | `gpt-4o`: 2,000,000 | App owners |
| Monthly budget per provider and alert recipients | $5,000, `#ai-platform-alerts` | Finance + platform |
| Data residency rules: which providers and regions are allowed | EU only | Legal / security |
| Monitoring destinations (Prometheus, Grafana, log store) | `http://prometheus.monitoring:9090` | Observability team |
| On-call owner and alert channel | Platform on-call | Platform team |
| Change window for production cutover | Tuesday 22:00 UTC | Change board |

### Shell variables used in every phase

Open one terminal and keep it for the whole setup:

```bash
export AWS_REGION=eu-west-1
export CLUSTER_NAME=YOUR_EKS_CLUSTER
export AWS_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export DOMAIN=ai-gateway.example.com
export ENV=prod
export HOSTED_ZONE_ID=YOUR_ROUTE53_ZONE_ID

# point kubectl at the cluster
aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$AWS_REGION"
kubectl config current-context
```

## Phase 1 – Prepare the EKS cluster

The cluster must run Kubernetes 1.32 or later, have the Pod Identity Agent and AWS Load Balancer Controller healthy, and have room for about 4 vCPU and 6 GiB of new workloads.

### Step 1.1 – Check the Kubernetes version

```bash
aws eks describe-cluster --name "$CLUSTER_NAME" --query 'cluster.version' --output text
kubectl get nodes -o wide
```

If the version is below 1.32, stop and upgrade the cluster first. Installing on an unsupported version gives errors that are hard to diagnose.

### Step 1.2 – Check capacity and spread across zones

```bash
kubectl get nodes -L topology.kubernetes.io/zone
kubectl top nodes   # needs metrics-server
```

You need nodes in at least 3 Availability Zones and roughly this much free capacity:

| Workload | Replicas | CPU request each | Memory request each |
| --- | --- | --- | --- |
| Envoy proxy + Agent Router sidecar | 3 | 1 vCPU | 1 GiB |
| Agent Router controller | 2 | 200m | 256 MiB |
| Envoy Gateway controller | 2 | 200m | 256 MiB |
| Redis (rate-limit counters) | 1 | 200m | 256 MiB |
| External Secrets Operator | 3 pods | 100m | 128 MiB |

### Step 1.3 – Make sure the EKS Pod Identity Agent is installed

Pod Identity lets a pod use an IAM role without any stored AWS keys. ESO uses it; Bedrock does only with the keyless alternative in Step 6.3.

```bash
aws eks describe-addon --cluster-name "$CLUSTER_NAME" --addon-name eks-pod-identity-agent \
  --query 'addon.status' --output text
```

If it says `ResourceNotFoundException`, install it and wait for `ACTIVE`:

```bash
aws eks create-addon --cluster-name "$CLUSTER_NAME" --addon-name eks-pod-identity-agent
aws eks wait addon-active --cluster-name "$CLUSTER_NAME" --addon-name eks-pod-identity-agent
kubectl get ds -n kube-system eks-pod-identity-agent
```

### Step 1.4 – Make sure the AWS Load Balancer Controller is running

The controller builds the public NLB from Envoy's Service in Phase 5. Without it, no public endpoint is created.

```bash
kubectl get deployment -n kube-system aws-load-balancer-controller
```

You should see `2/2` ready. If it is missing, install it with the AWS guide "Install the AWS Load Balancer Controller with Helm" before continuing.

### Step 1.5 – Block pods from using the node's IAM role (optional)

Optional hardening, not done in this setup; the gateway works without it. It sets the instance metadata hop limit to 1 with IMDSv2 required on every node group (launch template: `HttpTokens=required`, `HttpPutResponseHopLimit=1`). Pods then cannot borrow the node role, so the only AWS permissions a pod has are the ones you grant through Pod Identity. Without it, a pod that has no Pod Identity credentials silently uses the node’s role; that is why ESO reported `no EC2 IMDS role found` before it was restarted (Step 3.3). Coordinate with the cluster owners before changing node groups: other workloads may rely on the node role.

```bash
aws ec2 describe-instances --filters "Name=tag:eks:cluster-name,Values=$CLUSTER_NAME" \
  --query 'Reservations[].Instances[].MetadataOptions.[HttpTokens,HttpPutResponseHopLimit]' --output text
```

Every line should show `required 1`.

### Step 1.6 – Create the namespaces

`ai-platform` holds your gateway, routes, backends and secrets. The Pod Security label blocks privileged pods there.

```yaml
# platform/namespaces.yaml
apiVersion: v1
kind: Namespace
metadata:
  name: ai-platform
  labels:
    pod-security.kubernetes.io/enforce: restricted
```

```bash
kubectl apply -f platform/namespaces.yaml
```

Do not put the Gateway in `envoy-gateway-system` or `envoy-ai-gateway-system`. A Gateway in a control-plane namespace may not get the AI filter and security policy attached, which silently breaks routing and authentication.

## Phase 2 – Store the API keys in AWS Secrets Manager

You create one customer-managed KMS key and one secret per provider. Only the ESO role and a break-glass admin role can read the secret values.

### Step 2.1 – Create a KMS key for the secrets

A customer-managed key lets you control and audit who can decrypt the secrets, separately from the default AWS-managed key.

If your user may not use this key, creating a secret fails with `Access to KMS is not allowed`. Either ask the key admin to add your role under **Key users**, or create the secrets without `--kms-key-id` for now. They then use the AWS-managed key `aws/secretsmanager`, which needs no extra permission for you or ESO. To move them to this key later, run `aws secretsmanager update-secret --secret-id <name> --kms-key-id alias/ai-gateway-secrets`, store each value again, and give the ESO role `kms:Decrypt` (`aws/eso-policy-with-cmk.json`).

```bash
KMS_KEY_ID=$(aws kms create-key \
  --description "AI gateway provider API keys" \
  --tags TagKey=app,TagValue=ai-gateway \
  --query KeyMetadata.KeyId --output text)

aws kms create-alias --alias-name alias/ai-gateway-secrets --target-key-id "$KMS_KEY_ID"
aws kms enable-key-rotation --key-id "$KMS_KEY_ID"
echo "$KMS_KEY_ID"   # save this, Phase 3 needs it
```

**Or in the AWS console:**

1. Region **Europe (Ireland) eu-west-1** → **Key Management Service (KMS)** → **Customer managed keys** → **Create key**.
2. Configure key: **Symmetric**, **Encrypt and decrypt**; advanced options: origin **KMS**, **Single-Region key** → **Next**.
3. Add labels: Alias `ai-gateway-secrets` (the console adds `alias/`), Description `AI gateway provider API keys`, Tag `app` = `ai-gateway` → **Next**.
4. Key administrators: tick your platform admin or break-glass role → **Next**.
5. Key usage permissions: leave **empty** → **Next**. The External Secrets role gets access through its own IAM policy in Step 3.1.
6. Review: keep the **"Enable IAM User Permissions"** statement in the key policy → **Finish**.
7. Open the key → **Key rotation** tab → **Edit** → tick automatic yearly rotation → **Save**.
8. From **General configuration**, note the **Key ID** and **ARN**; Step 3.1 needs the ARN.

### Step 2.2 – Agree the secret names

Each secret is **Key/value** with exactly one key, `apiKey`: lowercase a, capital K. The name is case-sensitive: `api-key`, `apikey` or `ApiKey` make the sync fail with `key apiKey does not exist`.

| Secret name | Holds | Kubernetes Secret it becomes |
| --- | --- | --- |
| `ai-gateway/azure-openai/api-key` | Azure OpenAI KEY1 | `azure-openai-key-1` |
| `ai-gateway/gemini/api-key` | Gemini API key | `gemini-key-1` |
| `ai-gateway/bedrock/api-key` | Bedrock API key | `bedrock-key-1` |

If you add a second key later, name its secret with a `-2` suffix, e.g. `ai-gateway/azure-openai/api-key-2` (Phase 14).

The names have no environment in them (`ai-gateway/azure-openai/api-key`). Keep non-production in a separate AWS account; if it shares this account, give its secrets a different prefix, or the two environments will read the same keys.

A deleted secret keeps its name for its recovery window (7–30 days). Creating a new secret with that name fails with `a secret with this name is already scheduled for deletion`. Either restore it (`aws secretsmanager restore-secret --secret-id <name>`) and reuse it, or delete it for good (`--force-delete-without-recovery`) and create it again.

### Step 2.3 – Get the keys from each provider

**Azure OpenAI**

1. Azure portal → your Azure OpenAI resource → Resource Management → Keys and Endpoint.
2. Copy KEY1 (leave KEY2 unused for now), and note the Endpoint host (e.g. `YOUR_AZURE_RESOURCE.openai.azure.com`).
3. CLI alternative: `az cognitiveservices account keys list -n YOUR_AZURE_RESOURCE -g YOUR_RESOURCE_GROUP`.

**Google Gemini**

1. Google Cloud console → select a billing-enabled project dedicated to the gateway.
2. APIs & Services → Library → enable Generative Language API.
3. APIs & Services → Credentials → Create credentials → API key. Name it `ai-gateway-prod-key-1`.
4. Edit the key → API restrictions → Restrict key → tick only Generative Language API → Save.
5. Copy the key value; you paste it in Step 2.4 and nowhere else.
6. Check the Gemini API terms for your billing tier on how prompts and responses may be used before you send company data.

**Amazon Bedrock (an AWS admin does this)**

1. Bedrock console (eu-west-1) → API keys → Generate long-term API key, with an expiry (for example 90 days).
2. Bedrock creates an IAM user for the key. Replace its broad Bedrock policy with one that allows only `bedrock:InvokeModel*` on your approved model ARNs.
3. Copy the key value; you paste it in Step 2.4 and nowhere else.
4. Make sure Anthropic models are enabled for the account: Bedrock → **Model catalog** → Claude Sonnet 4.6 → submit the one-time use-case form if the page asks for it.

### Step 2.4 – Create the secrets

Create the three secrets from the Step 2.2 table, either in the AWS console or with the CLI. Both give the same result.

**Option 1 – AWS console**

1. Top right, region **Europe (Ireland) eu-west-1** → search **Secrets Manager** → **Store a new secret**.
2. **Choose secret type:**
   - Secret type: **Other type of secret**
   - **Key/value** tab: Key `apiKey` (lowercase a, capital K), Value = paste the provider key. One row only.
   - Encryption key: `alias/ai-gateway-secrets`; if your user may not use that key (Step 2.1), choose `aws/secretsmanager`.
   - **Next**.
3. **Configure secret:**
   - Secret name: exactly as in the Step 2.2 table, e.g. `ai-gateway/azure-openai/api-key`
   - Description: `Provider API key used by the AI gateway`
   - Tags: `app` = `ai-gateway`, `env` = `prod`, `owner` = your team
   - Resource permissions: leave empty (Step 2.5 adds them, optional)
   - Replicate secret: off → **Next**.
4. **Configure rotation:** leave automatic rotation off → **Next** → **Store**.
5. Repeat for `ai-gateway/gemini/api-key` and `ai-gateway/bedrock/api-key`.
6. Check: open each secret → **Retrieve secret value**. The **Key/value** tab shows exactly one row, `apiKey`.

**Option 2 – AWS CLI**

This helper reads the key without echoing it and pipes it to the CLI, so the key never lands in your shell history or on disk. Leave out `--kms-key-id` if your user may not use the KMS key.

```bash
export AWS_PROFILE=my-profile AWS_REGION=eu-west-1 ENV=prod

create_secret () {
  local name="$1"
  printf "Paste the API key for %s: " "$name"; read -rs KEY; echo
  jq -n --arg k "$KEY" '{apiKey:$k}' | aws secretsmanager create-secret \
    --name "$name" \
    --kms-key-id alias/ai-gateway-secrets \
    --description "Provider API key used by the AI gateway" \
    --secret-string file:///dev/stdin \
    --tags Key=app,Value=ai-gateway Key=env,Value="$ENV" Key=owner,Value=YOUR_TEAM
  unset KEY
}

create_secret ai-gateway/azure-openai/api-key
create_secret ai-gateway/gemini/api-key
create_secret ai-gateway/bedrock/api-key
```

Check that they exist (this does not print the values):

```bash
aws secretsmanager list-secrets --filters Key=name,Values=ai-gateway/ \
  --query 'SecretList[].[Name,KmsKeyId]' --output table

# key names only, never the value: must print ["apiKey"]
aws secretsmanager get-secret-value --secret-id ai-gateway/gemini/api-key \
  --query SecretString --output text | jq -c 'keys'
```

**Key not available yet?** Create the secret without a value (leave out `--secret-string` and the `jq` line) and add it later. Console: open the secret → **Retrieve secret value** → **Set secret value** → **Key/value** → key `apiKey`. CLI: the same helper with `put-secret-value --secret-id "$name"` in place of `create-secret --name "$name"` and its flags. Until a value exists, that ExternalSecret shows `SecretSyncedError`; the others are not affected.

Never store a placeholder such as `test` as the value. It syncs like a real key and the provider then answers with a misleading error (Gemini answered 404). `scripts/check-secrets.sh` checks each secret’s key name, sync status and key length without printing any key.

### Step 2.5 – Lock down who can read the values (optional)

The gateway works without this step. It adds a resource policy to each secret that denies `GetSecretValue` to everyone except the ESO role and one break-glass admin role. A Deny wins over any Allow, so even a developer with broad IAM rights cannot read the keys. Do it before go-live if your security team asks for it.

**Find your break-glass role (`YOUR_BREAK_GLASS_ADMIN_ROLE`).** This is the admin role your team uses in emergencies; it stays able to read the values. Ask your cloud team which role that is, or use your own admin role:

- **Console:** IAM → **Roles** → search for the admin role (for SSO sign-ins it starts with `AWSReservedSSO_`, e.g. `AWSReservedSSO_AdministratorAccess_1a2b3c`) → open it → copy the **Role name** and the **ARN**.
- **CLI:** `aws sts get-caller-identity --query Arn --output text` shows the role you are signed in with (the part after `assumed-role/`). List admin roles with `aws iam list-roles --query "Roles[?contains(RoleName,'Admin')].Arn" --output text`.

An SSO role’s ARN has a path, e.g. `arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/eu-west-1/AWSReservedSSO_AdministratorAccess_1a2b3c`. Paste that full ARN into the policy, or use the pattern `arn:aws:iam::YOUR_AWS_ACCOUNT_ID:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_AdministratorAccess_*`; `ArnNotLike` accepts `*`. If the ARN is wrong, nobody but ESO can read the values; you can still edit or delete the policy.

**AWS console** (once per secret)

1. **Secrets Manager** → open the secret → **Overview** tab → **Resource permissions** → **Edit permissions**.
2. Paste the policy below with your 12-digit account ID and the break-glass role ARN filled in → **Save**.
3. Repeat for the other two secrets.
4. Check: **Retrieve secret value** with a normal admin role (not the break-glass one) returns **Access denied**. ESO keeps syncing (`kubectl get externalsecret -n ai-platform` stays `True`).

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "OnlyGatewaySyncAndBreakGlass",
    "Effect": "Deny",
    "Principal": "*",
    "Action": "secretsmanager:GetSecretValue",
    "Resource": "*",
    "Condition": {
      "ArnNotLike": {
        "aws:PrincipalArn": [
          "arn:aws:iam::YOUR_AWS_ACCOUNT_ID:role/ai-gateway-external-secrets",
          "YOUR_BREAK_GLASS_ADMIN_ROLE_ARN"
        ]
      }
    }
  }]
}
```

**AWS CLI** (all `ai-gateway/` secrets at once)

```bash
BREAK_GLASS_ARN='arn:aws:iam::123456789012:role/YOUR_BREAK_GLASS_ADMIN_ROLE'   # from the step above

cat > secret-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "OnlyGatewaySyncAndBreakGlass",
    "Effect": "Deny",
    "Principal": "*",
    "Action": "secretsmanager:GetSecretValue",
    "Resource": "*",
    "Condition": {
      "ArnNotLike": {
        "aws:PrincipalArn": [
          "arn:aws:iam::${AWS_ACCOUNT_ID}:role/ai-gateway-external-secrets",
          "${BREAK_GLASS_ARN}"
        ]
      }
    }
  }]
}
EOF

for s in $(aws secretsmanager list-secrets --filters Key=name,Values=ai-gateway/ \
           --query 'SecretList[].Name' --output text); do
  aws secretsmanager put-resource-policy --secret-id "$s" \
    --resource-policy file://secret-policy.json --block-public-policy
done
```

### Step 2.6 – Secrets Manager best practices to keep

- Keep the default 30-day recovery window on delete, so an accidental delete can be undone with `restore-secret`.
- Do not enable Secrets Manager automatic rotation yet; it needs a Lambda that calls each provider. Use the manual runbook in Phase 14 every 90 days.
- CloudTrail records every `GetSecretValue`. Phase 12 adds an alert for any reader other than the ESO role.
- Never put keys in Helm values, ConfigMaps, Git, CI variables or tickets.

## Phase 3 – Sync the secrets into Kubernetes with External Secrets Operator

External Secrets Operator (ESO) reads the secrets with an IAM role given through Pod Identity and keeps matching Kubernetes Secrets up to date every hour. When you rotate a key in Secrets Manager, the cluster picks it up without anyone running kubectl.

### Step 3.1 – Create the IAM role for ESO

Trust policy (who can use the role): only pods in your cluster, through Pod Identity.

```bash
cat > eso-trust.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "pods.eks.amazonaws.com" },
    "Action": ["sts:AssumeRole", "sts:TagSession"],
    "Condition": {
      "StringEquals": { "aws:SourceAccount": "${AWS_ACCOUNT_ID}" },
      "ArnEquals": { "aws:SourceArn": "arn:aws:eks:${AWS_REGION}:${AWS_ACCOUNT_ID}:cluster/${CLUSTER_NAME}" }
    }
  }]
}
EOF

aws iam create-role --role-name ai-gateway-external-secrets \
  --assume-role-policy-document file://eso-trust.json
```

Permission policy (what the role can do): read only the `ai-gateway/*` secrets and decrypt only through Secrets Manager.

```bash
KMS_KEY_ARN=$(aws kms describe-key --key-id alias/ai-gateway-secrets --query KeyMetadata.Arn --output text)

cat > eso-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ReadGatewaySecrets",
      "Effect": "Allow",
      "Action": ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"],
      "Resource": "arn:aws:secretsmanager:${AWS_REGION}:${AWS_ACCOUNT_ID}:secret:ai-gateway/*"
    },
    {
      "Sid": "DecryptViaSecretsManagerOnly",
      "Effect": "Allow",
      "Action": "kms:Decrypt",
      "Resource": "${KMS_KEY_ARN}",
      "Condition": { "StringEquals": { "kms:ViaService": "secretsmanager.${AWS_REGION}.amazonaws.com" } }
    }
  ]
}
EOF

aws iam put-role-policy --role-name ai-gateway-external-secrets \
  --policy-name read-ai-gateway-secrets --policy-document file://eso-policy.json
```

### Step 3.2 – Install External Secrets Operator

```bash
helm repo add external-secrets https://charts.external-secrets.io
helm repo update
helm search repo external-secrets/external-secrets --versions | head -5   # pick the latest stable

helm upgrade --install external-secrets external-secrets/external-secrets \
  --namespace external-secrets --create-namespace \
  --version YOUR_ESO_VERSION \
  --set installCRDs=true \
  --set replicaCount=2 \
  --set serviceAccount.name=external-secrets

kubectl get pods -n external-secrets
```

### Step 3.3 – Give the ESO pods the IAM role

```bash
aws eks create-pod-identity-association --cluster-name "$CLUSTER_NAME" \
  --namespace external-secrets --service-account external-secrets \
  --role-arn arn:aws:iam::${AWS_ACCOUNT_ID}:role/ai-gateway-external-secrets

# credentials are injected when a pod starts, so restart ESO once
kubectl rollout restart deployment -n external-secrets external-secrets
```

**Restart ESO after creating the association.** Pods receive Pod Identity credentials only when they start. If the ESO pods are older than the association, they have no AWS credentials, and the store from Step 3.4 shows `InvalidProviderConfig` with `no EC2 IMDS role found` in the ESO log. ESO is often shared with other teams, so tell them before you restart it:

```bash
kubectl rollout restart deploy -n external-secrets
kubectl get pod -n external-secrets -l app.kubernetes.io/name=external-secrets -o yaml | grep AWS_CONTAINER_CREDENTIALS_FULL_URI
```

The second command must print the variable. The same rule applies to every pod that uses Pod Identity: create the association first, then (re)start the pods.

### Step 3.4 – Point ESO at Secrets Manager

The `conditions` block means only the `ai-platform` namespace may use this store, so another team cannot create an ExternalSecret that pulls your keys into their namespace.

```yaml
# security/cluster-secret-store.yaml
apiVersion: external-secrets.io/v1      # use v1beta1 on ESO versions older than 0.17
kind: ClusterSecretStore
metadata:
  name: aws-secrets-manager
spec:
  provider:
    aws:
      service: SecretsManager
      region: eu-west-1
      # no auth block: ESO uses its Pod Identity role
  conditions:
  - namespaces: ["ai-platform"]
```

### Step 3.5 – Create one ExternalSecret per key

Each ExternalSecret turns one Secrets Manager secret into one Kubernetes Secret whose only data key is `apiKey`, which is the key name Agent Router expects. `deletionPolicy: Retain` keeps the Kubernetes Secret if someone deletes the AWS secret by mistake, so traffic keeps flowing while you restore it.

```yaml
# security/external-secret-azure.yaml
apiVersion: external-secrets.io/v1        # use v1beta1 on ESO versions older than 0.17
kind: ExternalSecret
metadata:
  name: azure-openai-key-1
  namespace: ai-platform
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: aws-secrets-manager
  target:
    name: azure-openai-key-1
    creationPolicy: Owner
    deletionPolicy: Retain
  data:
  - secretKey: apiKey
    remoteRef:
      key: ai-gateway/azure-openai/api-key
      property: apiKey
```

```yaml
# security/external-secret-gemini.yaml
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: gemini-key-1
  namespace: ai-platform
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: aws-secrets-manager
  target:
    name: gemini-key-1
    creationPolicy: Owner
    deletionPolicy: Retain
  data:
  - secretKey: apiKey
    remoteRef:
      key: ai-gateway/gemini/api-key
      property: apiKey
```

```yaml
# security/external-secret-bedrock.yaml  (Bedrock API key)
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: bedrock-key-1
  namespace: ai-platform
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: aws-secrets-manager
  target:
    name: bedrock-key-1
    creationPolicy: Owner
    deletionPolicy: Retain
  data:
  - secretKey: apiKey
    remoteRef:
      key: ai-gateway/bedrock/api-key
      property: apiKey
```

```bash
kubectl apply --server-side -f security/cluster-secret-store.yaml
kubectl apply --server-side -f security/external-secret-azure.yaml
kubectl apply --server-side -f security/external-secret-gemini.yaml
kubectl apply --server-side -f security/external-secret-bedrock.yaml
```

### Step 3.6 – Verify without printing the keys

```bash
kubectl get clustersecretstore aws-secrets-manager        # STATUS Valid, READY True
kubectl get externalsecret -n ai-platform                # every row: SecretSynced, True
kubectl get secret -n ai-platform

# prints only the length of the key, never the key itself

kubectl get secret azure-openai-key-1 -n ai-platform -o jsonpath='{.data.apiKey}' | base64 -d | wc -c
```

ESO checks each secret once an hour (`refreshInterval: 1h`). To pull a change now:

```bash
kubectl annotate externalsecret azure-openai-key-1 gemini-key-1 bedrock-key-1 -n ai-platform force-sync=$(date +%s) --overwrite
```

If a row says `SecretSyncedError`, read the reason with `kubectl describe externalsecret NAME -n ai-platform` and `kubectl logs -n external-secrets deploy/external-secrets --since=10m | grep ai-gateway/`:

| Message | Cause | Fix |
| --- | --- | --- |
| `no EC2 IMDS role found` | ESO pods started before the Pod Identity association | Restart ESO (Step 3.3) |
| `Secret does not exist` | Secret name differs, or it is in another region | Use the exact names from Step 2.2, in eu-west-1 |
| `can't find the specified secret value for staging label: AWSCURRENT` | The secret has no value yet | Set the value (key `apiKey`) |
| `key apiKey does not exist in secret` | Key saved as `api-key`, `apikey` or plaintext | Edit the value: Key/value, key `apiKey` |
| `not authorized to perform: secretsmanager:GetSecretValue` | The ESO role has no policy for `ai-gateway/*` | Attach `aws/eso-policy.json` to `ai-gateway-external-secrets` |
| `explicit deny in a resource-based policy` | Step 2.5 resource policy does not list the ESO role | Fix the secret’s resource policy |
| `AccessDeniedException` from KMS | Secret uses the CMK; the ESO role lacks `kms:Decrypt` | Use `aws/eso-policy-with-cmk.json` |

The Kubernetes Secret keeps its last good value while a sync fails (`deletionPolicy: Retain`). A provider that keeps working is therefore no proof that syncing works: run `scripts/check-secrets.sh` after every key change.

### Step 3.7 – Protect the Kubernetes copies (optional)

- Only platform admins may `get` or `list` Secrets in `ai-platform`. Check with `kubectl auth can-i get secrets -n ai-platform --as=SOME_DEVELOPER`.
- Confirm the cluster encrypts Secrets at rest with KMS (`aws eks describe-cluster --name $CLUSTER_NAME --query cluster.encryptionConfig`). Recent EKS versions encrypt by default; add your own KMS key if your policy requires it.

## Phase 4 – Install Redis, Envoy Gateway and Agent Router

Order matters: Redis first (Envoy Gateway's rate-limit service needs it), then Envoy Gateway, then Agent Router's CRDs, then its controller. Install all charts at pinned versions, never "latest".

### Step 4.1 – Deploy Redis for rate-limit counters

Redis only stores short-lived counters (requests and tokens per minute or hour). Losing them resets the current window, nothing more, so a single in-cluster instance without persistence is enough to start. Use Amazon ElastiCache if you later need multi-AZ counters.

```yaml
# platform/redis.yaml  (Redis runs in ai-platform; it passes the restricted Pod Security rules)
apiVersion: apps/v1
kind: Deployment
metadata:
  name: redis
  namespace: ai-platform
spec:
  replicas: 1
  selector:
    matchLabels: { app: redis }
  template:
    metadata:
      labels: { app: redis }
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 999
        seccompProfile: { type: RuntimeDefault }
      containers:
      - name: redis
        image: redis:7.4-alpine          # pin a digest in production
        args: ["--save", "", "--appendonly", "no", "--maxmemory", "200mb", "--maxmemory-policy", "allkeys-lru"]
        ports: [{ containerPort: 6379 }]
        resources:
          requests: { cpu: 200m, memory: 256Mi }
          limits: { memory: 256Mi }
        readinessProbe:
          exec: { command: ["redis-cli", "ping"] }
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities: { drop: ["ALL"] }
        volumeMounts: [{ name: data, mountPath: /data }]
      volumes: [{ name: data, emptyDir: {} }]
---
apiVersion: v1
kind: Service
metadata:
  name: redis
  namespace: ai-platform
spec:
  selector: { app: redis }
  ports: [{ port: 6379, targetPort: 6379 }]
---
# only the rate-limit service (in envoy-gateway-system) may talk to Redis
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: redis-allow-ratelimit-only
  namespace: ai-platform
spec:
  podSelector: { matchLabels: { app: redis } }
  policyTypes: ["Ingress"]
  ingress:
  - from:
    - namespaceSelector:
        matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system }
    ports: [{ port: 6379 }]
```

```bash
kubectl apply -f platform/redis.yaml
kubectl rollout status deployment/redis -n ai-platform
kubectl get pods -n ai-platform -l app=redis        # 1/1 Running
```

NetworkPolicies only take effect if network policy enforcement is on in the VPC CNI add-on (`enableNetworkPolicy: "true"`) or you run Calico or Cilium. Check before relying on them.

### Step 4.2 – Prepare the Envoy Gateway values

Use this one values file. It is Agent Router's official base file (it turns on the `Backend` API and connects Envoy Gateway to the Agent Router controller) with one block added at the end: global rate limiting backed by the Redis you just created in `ai-platform`.

```yaml
# helm/envoy-gateway-values.yaml
config:
  envoyGateway:
    gateway:
      controllerName: gateway.envoyproxy.io/gatewayclass-controller
    logging:
      level:
        default: info
    provider:
      type: Kubernetes
    extensionApis:
      # Recommended for backward/future compatibility.
      enableEnvoyPatchPolicy: true
      # Required: Backend API for the AI service backends.
      enableBackend: true
    # Required: Agent Router fine-tunes the xDS resources generated by Envoy Gateway.
    extensionManager:
      hooks:
        xdsTranslator:
          translation:
            listener:
              includeAll: true
            route:
              includeAll: true
            cluster:
              includeAll: true
            secret:
              includeAll: true
          post:
            - Translation
            - Cluster
            - Route
      service:
        fqdn:
          # Agent Router controller service: <service>.<namespace>.svc.cluster.local
          # Matches the install in Step 4.4 (release "aieg" in envoy-ai-gateway-system).
          hostname: ai-gateway-controller.envoy-ai-gateway-system.svc.cluster.local
          port: 1063
    # Added: global rate limiting (Phase 9) with Redis in the ai-platform namespace.
    rateLimit:
      backend:
        type: Redis
        redis:
          url: redis.ai-platform.svc.cluster.local:6379
```

If you install the Agent Router controller (Step 4.4) under another release name or namespace, change the `hostname` line to match its Service: `kubectl get svc -n envoy-ai-gateway-system`.

### Step 4.3 – Install Envoy Gateway

```bash
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version v1.10.0 \
  --namespace envoy-gateway-system --create-namespace \
  -f helm/envoy-gateway-values.yaml

kubectl wait --timeout=5m -n envoy-gateway-system deployment/envoy-gateway --for=condition=Available
```

Run `helm show values oci://docker.io/envoyproxy/gateway-helm --version v1.10.0` and set the controller to 2 replicas with the chart's replica key, so a node failure does not stop configuration updates.

### Step 4.4 – Install Agent Router CRDs, then the controller

```bash
helm upgrade --install aieg-crd oci://docker.io/envoyproxy/ai-gateway-crds-helm \
  --version v1.3.0 \
  --namespace envoy-ai-gateway-system --create-namespace

# look at the available settings before writing your values file
helm show values oci://docker.io/envoyproxy/ai-gateway-helm --version v1.3.0 > helm/agent-router-defaults.yaml

helm upgrade --install aieg oci://docker.io/envoyproxy/ai-gateway-helm \
  --version v1.3.0 \
  --namespace envoy-ai-gateway-system \
  -f helm/agent-router-values.yaml

kubectl wait --timeout=5m -n envoy-ai-gateway-system deployment/ai-gateway-controller --for=condition=Available
```

In `helm/agent-router-values.yaml`, copy only the keys you change from `agent-router-defaults.yaml`: controller replicas (2), resource requests and limits, and the log level. Keep it in Git next to the other values files.

### Step 4.5 – Verify the installation

```bash
kubectl get pods -n envoy-gateway-system          # envoy-gateway and envoy-ratelimit Running
kubectl get pods -n envoy-ai-gateway-system       # ai-gateway-controller Running
kubectl get crds | grep -E 'aigateway.envoyproxy.io|gateway.envoyproxy.io|gateway.networking.k8s.io'

# rate limiting and the Backend API must both be on
kubectl -n envoy-gateway-system get configmap envoy-gateway-config \
  -o jsonpath='{.data.envoy-gateway\.yaml}' | grep -E -A3 'extensionApis|rateLimit'
```

You should see `enableBackend: true` and the Redis URL. If `envoy-ratelimit` is missing, the rateLimit block of the values file was not applied.

## Phase 5 – Public URL: NLB with your ACM certificate

Clients connect to `https://ai-gateway.example.com`. The NLB ends HTTPS with your ACM certificate and passes plain HTTP to the Envoy pods inside your VPC. No certificate is stored in the cluster, and nothing extra (such as cert-manager) needs to be installed.

### Step 5.1 – How the entry point works

```text
Client ── HTTPS (your ACM certificate) ──▶ NLB ── HTTP, inside the VPC ──▶ Envoy pods (3, one per zone)
```

| Topic | Setting |
| --- | --- |
| Who creates the NLB | The AWS Load Balancer Controller, from the annotations in the EnvoyProxy (Step 5.4) |
| HTTPS certificate | Your existing ACM certificate, on the NLB; ACM renews it automatically |
| Who can connect | Anyone on the internet can connect; every request still needs a valid Entra ID token (Phase 8) |
| NLB → Envoy | Plain HTTP inside your private VPC network |
| Long LLM calls | NLB idle timeout is 350 s, longer than the 300 s route timeout |

### Step 5.2 – Your ACM certificate

The certificate must be in eu-west-1 (an NLB can only use a certificate from its own region), cover `ai-gateway.example.com` (a wildcard `*.ai-gateway.example.com` does not cover `ai-gateway.example.com` itself), and show status Issued.

```bash
aws acm list-certificates --region eu-west-1 \
  --query 'CertificateSummaryList[].[DomainName,CertificateArn,Status]' --output table
export CERT_ARN=arn:aws:acm:YOUR_REGION:YOUR_AWS_ACCOUNT_ID:certificate/YOUR_CERTIFICATE_ID
```

Keep the ACM DNS-validation CNAME record in place: ACM needs it to renew the certificate automatically.

### Step 5.3 – Service account for the Envoy pods

The Envoy pods run under their own service account, `ai-gateway-envoy`, set in the EnvoyProxy (Step 5.4). It gets **no Role and no RoleBinding** on purpose: the Envoy pods never call the Kubernetes API. The provider keys reach them through the Agent Router controller, not by reading Secrets, so a Role that lets this account read Secrets would only widen what an attacker inside an Envoy pod could take. Its only use is as the identity for the Bedrock Pod Identity alternative (Step 6.3).

```yaml
# platform/envoy-serviceaccount.yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ai-gateway-envoy
  namespace: envoy-gateway-system
```

### Step 5.4 – EnvoyProxy: creates the NLB

This EnvoyProxy creates an internet-facing NLB that ends TLS with your ACM certificate and passes HTTP to Envoy inside the VPC.

```yaml
# platform/envoy-proxy.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: ai-gateway-proxy
  namespace: ai-platform
spec:
  shutdown:
    drainTimeout: 300s          # let long LLM answers finish during rollouts
  provider:
    type: Kubernetes
    kubernetes:
      envoyServiceAccount:
        name: ai-gateway-envoy
      envoyService:
        type: LoadBalancer
        annotations:
          service.beta.kubernetes.io/aws-load-balancer-type: external
          service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
          service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip
          # HTTPS on the NLB with your ACM certificate
          service.beta.kubernetes.io/aws-load-balancer-ssl-cert: arn:aws:acm:YOUR_REGION:YOUR_AWS_ACCOUNT_ID:certificate/YOUR_CERTIFICATE_ID
          service.beta.kubernetes.io/aws-load-balancer-ssl-ports: "443"
          service.beta.kubernetes.io/aws-load-balancer-ssl-negotiation-policy: ELBSecurityPolicy-TLS13-1-2-2021-06
          service.beta.kubernetes.io/aws-load-balancer-backend-protocol: tcp   # plain HTTP to Envoy
          # health check on Envoy's readiness endpoint
          service.beta.kubernetes.io/aws-load-balancer-healthcheck-protocol: http
          service.beta.kubernetes.io/aws-load-balancer-healthcheck-port: "19003"
          service.beta.kubernetes.io/aws-load-balancer-healthcheck-path: /ready
          service.beta.kubernetes.io/aws-load-balancer-attributes: load_balancing.cross_zone.enabled=true,deletion_protection.enabled=true
          service.beta.kubernetes.io/aws-load-balancer-target-group-attributes: deregistration_delay.timeout_seconds=300
      envoyDeployment:
        replicas: 3
        pod:
          topologySpreadConstraints:
          - maxSkew: 1
            topologyKey: topology.kubernetes.io/zone
            whenUnsatisfiable: DoNotSchedule
            labelSelector:
              matchLabels:
                gateway.envoyproxy.io/owning-gateway-name: ai-gateway
                gateway.envoyproxy.io/owning-gateway-namespace: ai-platform
        container:
          resources:
            requests: { cpu: 500m, memory: 512Mi }
            limits: { memory: 1Gi }
      envoyHpa:
        minReplicas: 3
        maxReplicas: 10
        metrics:
        - type: Resource
          resource:
            name: cpu
            target: { type: Utilization, averageUtilization: 60 }
      envoyPDB:
        minAvailable: 2
```

| Setting | Why |
| --- | --- |
| `ssl-cert` + `ssl-ports: 443` | The NLB serves HTTPS on 443 with your ACM certificate |
| `ssl-negotiation-policy` | TLS 1.2 and 1.3 only |
| `backend-protocol: tcp` | The NLB sends the decrypted traffic to Envoy as plain HTTP |
| Health check on 19003 `/ready` | A pod that is shutting down stops getting new connections |
| `deregistration_delay` 300 s, `drainTimeout` 300 s | Rollouts do not cut long answers |
| `deletion_protection` | An accidental `kubectl delete` cannot remove the public endpoint |
| `DoNotSchedule`, `envoyPDB`, `envoyHpa` | 3 pods in 3 zones, at least 2 always up, more pods under load |

### Step 5.5 – GatewayClass and Gateway

The listener is plain HTTP, because HTTPS already ended at the NLB. It uses port 443 so that the NLB listens on 443.

```yaml
# platform/gateway.yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: ai-gateway-class
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: ai-gateway
  namespace: ai-platform
spec:
  gatewayClassName: ai-gateway-class
  infrastructure:
    parametersRef:
      group: gateway.envoyproxy.io
      kind: EnvoyProxy
      name: ai-gateway-proxy
  listeners:
  - name: http
    protocol: HTTP              # HTTPS ends at the NLB
    port: 443                   # so the NLB listens on 443
    hostname: "ai-gateway.example.com"
    allowedRoutes:
      namespaces: { from: Same }
```

### Step 5.6 – ClientTrafficPolicy: timeouts and request size

```yaml
# platform/client-traffic-policy.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: ClientTrafficPolicy
metadata:
  name: ai-gateway-client
  namespace: ai-platform
spec:
  targetRefs:
  - group: gateway.networking.k8s.io
    kind: Gateway
    name: ai-gateway
  timeout:
    http:
      requestReceivedTimeout: 30s   # client must finish sending the request within 30 s
      idleTimeout: 300s
  connection:
    bufferLimit: 10Mi               # largest request body (prompts, images) Envoy will buffer
  headers:
    withUnderscoresAction: RejectRequest
    earlyRequestHeaders:
      remove: ["x-gateway-user"]       # only the gateway may set this, from the token (Step 8.8)
```

`earlyRequestHeaders` removes the `x-gateway-user` header from every incoming request before any filter runs. The gateway sets that header itself from the signed-in user's token (Step 8.4), so a caller cannot pretend to be someone else in the metrics or the per-user limits.

### Step 5.7 – Apply, open the NLB ports, and check

**Apply the files.** `--server-side` lets the cluster check the files itself, which avoids the OpenAPI download timeouts some connections hit.

```bash
kubectl apply --server-side -f platform/envoy-serviceaccount.yaml -f platform/envoy-proxy.yaml \
  -f platform/gateway.yaml -f platform/client-traffic-policy.yaml

kubectl get gateway ai-gateway -n ai-platform      # PROGRAMMED True after 2-4 minutes
kubectl get pods -n envoy-gateway-system \
  -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway -o wide   # 3 pods, 2/2 Running
```

**Open the two ports the NLB needs (required).** The NLB has no security group of its own, so the worker nodes' security group must allow your VPC's address range on these ports, or every target stays unhealthy:

| Port | Used for |
| --- | --- |
| 10443 | Requests from the NLB to Envoy |
| 19003 | NLB health check (Envoy's readiness page `/ready`) |

```bash
# security group of the worker nodes (EC2 console: Instances → a worker node → Security tab)
NODE_SG=YOUR_NODE_GROUP_SG_ID
VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.vpcId --output text)
VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$VPC_ID" --query 'Vpcs[0].CidrBlock' --output text)
echo "$NODE_SG $VPC_CIDR"

aws ec2 authorize-security-group-ingress --group-id "$NODE_SG" --protocol tcp --port 10443 --cidr "$VPC_CIDR"
aws ec2 authorize-security-group-ingress --group-id "$NODE_SG" --protocol tcp --port 19003 --cidr "$VPC_CIDR"
```

An "already exists" error means the rule is there; that is fine. In the console instead: EC2 → Security Groups → the node group's security group → **Edit inbound rules** → **Add rule** twice: Custom TCP, port `10443`, source = VPC range (e.g. `10.0.0.0/16`); Custom TCP, port `19003`, same source → **Save rules**.

**Check the targets** (wait 1–2 minutes after opening the ports):

```bash
NLB_DNS=$(kubectl get svc -n envoy-gateway-system \
  -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway \
  -o jsonpath='{.items[0].status.loadBalancer.ingress[0].hostname}')
NLB_ARN=$(aws elbv2 describe-load-balancers --query "LoadBalancers[?DNSName=='$NLB_DNS'].LoadBalancerArn" --output text)
TG_ARN=$(aws elbv2 describe-target-groups --load-balancer-arn "$NLB_ARN" --query 'TargetGroups[0].TargetGroupArn' --output text)

aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
  --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table
# three rows: healthy
```

**If targets stay unhealthy:**

- Reason `Target.Timeout`: a port rule is missing, or it was added to a security group the worker nodes do not use.
- Reason `Target.FailedHealthChecks`: the health-check port does not match Envoy's readiness port. Check the real port with `kubectl get pod <envoy-pod-name> -n envoy-gateway-system -o jsonpath="{.spec.containers[?(@.name=='envoy')].readinessProbe.httpGet}"` and use it in `healthcheck-port` (Step 5.4) and in the security group rule. On Envoy Gateway v1.10 it is 19003; port 19001 is Envoy's metrics port and answers 404 for `/ready`.

### Step 5.8 – DNS record

```bash
NLB_ZONE=$(aws elbv2 describe-load-balancers \
  --query "LoadBalancers[?DNSName=='$NLB_DNS'].CanonicalHostedZoneId" --output text)

# one A-alias record: ai-gateway.example.com -> NLB
aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" --change-batch "{
  \"Changes\": [{ \"Action\": \"UPSERT\", \"ResourceRecordSet\": {
    \"Name\": \"$DOMAIN\", \"Type\": \"A\",
    \"AliasTarget\": { \"HostedZoneId\": \"$NLB_ZONE\", \"DNSName\": \"$NLB_DNS\", \"EvaluateTargetHealth\": true }
  }}]}"
```

In the Route 53 console instead: hosted zone → **Create record** → name empty (the zone apex) or your sub-name, type **A**, **Alias** on → **Alias to Network Load Balancer**, region eu-west-1, pick the NLB → **Create records**. If your DNS is not in Route 53, ask the DNS team for a CNAME to `$NLB_DNS`.

### Step 5.9 – Check the public URL

```bash
curl -sv https://$DOMAIN/v1/models -o /dev/null 2>&1 | grep -E 'SSL connection|subject|HTTP/'
```

You should see TLS 1.2 or 1.3, your ACM certificate for `ai-gateway.example.com`, and HTTP 404 (no routes yet).

## Phase 6 – Register the provider backends

Every key gets its own chain of four objects. With one key per provider, you create one chain per provider.

| Object | What it does |
| --- | --- |
| `Backend` (Envoy Gateway) | The provider's hostname and port |
| `AIServiceBackend` (Agent Router) | Which API format the provider speaks, so the gateway can translate the request |
| `BackendSecurityPolicy` (Agent Router) | Which Kubernetes Secret holds the key and how to send it (header) |
| `BackendTLSPolicy` (Gateway API) | Verify the provider's certificate against public CAs, so traffic leaves the cluster encrypted and checked |

Only one BackendSecurityPolicy may target an AIServiceBackend; two on the same one is a reconcile error. That is why a second key, if you add one later, gets its own AIServiceBackend.

Before applying any file in this phase, check it against the installed CRDs:

```bash
kubectl explain backendsecuritypolicy.spec --recursive | head -60
kubectl apply --server-side --dry-run=server -f providers/azure-openai.yaml
```

### Step 6.1 – Azure OpenAI (API key in the `api-key` header)

```yaml
# providers/azure-openai.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: Backend
metadata: { name: azure-openai-1, namespace: ai-platform }
spec:
  endpoints:
  - fqdn: { hostname: YOUR_AZURE_RESOURCE.openai.azure.com, port: 443 }
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIServiceBackend
metadata: { name: azure-openai-1, namespace: ai-platform }
spec:
  schema: { name: AzureOpenAI, version: "2024-12-01-preview" }   # your approved API version
  backendRef: { name: azure-openai-1, kind: Backend, group: gateway.envoyproxy.io }
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: BackendSecurityPolicy
metadata: { name: azure-openai-1-key, namespace: ai-platform }
spec:
  targetRefs:
  - { group: aigateway.envoyproxy.io, kind: AIServiceBackend, name: azure-openai-1 }
  type: AzureAPIKey
  azureAPIKey:
    secretRef: { name: azure-openai-key-1 }   # Secret from Phase 3, data key "apiKey"
---
apiVersion: gateway.networking.k8s.io/v1      # v1alpha3 on Gateway API releases before v1.4
kind: BackendTLSPolicy
metadata: { name: azure-openai-tls, namespace: ai-platform }
spec:
  targetRefs:
  - { group: gateway.envoyproxy.io, kind: Backend, name: azure-openai-1 }
  validation:
    wellKnownCACertificates: System
    hostname: YOUR_AZURE_RESOURCE.openai.azure.com
```

With Azure, the **deployment name** goes in the route (`modelNameOverride`, Phase 7) and becomes part of the URL the gateway calls (`/openai/deployments/<deployment>/chat/completions`). It is the name in Azure AI Foundry → **Deployments** → **Name**, not the model name: a deployment called `gpt4o-legacy` may run a different model entirely. A wrong name, or a hostname that belongs to another Azure resource, returns `DeploymentNotFound`. List the names of the resource in the Backend with `az cognitiveservices account deployment list -g YOUR_RESOURCE_GROUP -n YOUR_AZURE_RESOURCE --query "[].{deployment:name, model:properties.model.name}" -o table`. Use a chat deployment: embedding, image (`dall-e`), realtime, transcribe and `*-instruct` deployments do not answer chat requests.

### Step 6.2 – Google Gemini (API key as a Bearer token)

Gemini offers an OpenAI-compatible endpoint at `generativelanguage.googleapis.com/v1beta/openai/`, so the backend uses the `OpenAI` schema with that path as its prefix, and the `APIKey` type sends `Authorization: Bearer <key>`.

```yaml
# providers/gemini.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: Backend
metadata: { name: gemini-1, namespace: ai-platform }
spec:
  endpoints:
  - fqdn: { hostname: generativelanguage.googleapis.com, port: 443 }
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIServiceBackend
metadata: { name: gemini-1, namespace: ai-platform }
spec:
  schema: { name: OpenAI, prefix: /v1beta/openai }   # prefix, not version
  backendRef: { name: gemini-1, kind: Backend, group: gateway.envoyproxy.io }
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: BackendSecurityPolicy
metadata: { name: gemini-1-key, namespace: ai-platform }
spec:
  targetRefs:
  - { group: aigateway.envoyproxy.io, kind: AIServiceBackend, name: gemini-1 }
  type: APIKey
  apiKey:
    secretRef: { name: gemini-key-1 }
---
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata: { name: gemini-tls, namespace: ai-platform }
spec:
  targetRefs:
  - { group: gateway.envoyproxy.io, kind: Backend, name: gemini-1 }
  validation:
    wellKnownCACertificates: System
    hostname: generativelanguage.googleapis.com
```

**Use `prefix`, not `version`.** Agent Router 1.3 ignores `version` for the `OpenAI` schema and calls `/v1/chat/completions`, which Google answers with a bare 404 (`OpenAIBackendError`). Check what is applied with `kubectl get aiservicebackend gemini-1 -n ai-platform -o jsonpath='{.spec.schema}'`: it must print `{"name":"OpenAI","prefix":"/v1beta/openai"}`.

**Pick a model that answers with your key.** Google retires older models for new projects: `gemini-2.5-flash` still appears in the model list but answers `no longer available to new users`. Test before you put a name in the route:

```bash
printf "Gemini key: "; read -rs GKEY; echo
curl -s https://generativelanguage.googleapis.com/v1beta/openai/models -H "Authorization: Bearer $GKEY" | jq -r '.data[].id' | grep -i flash
curl -s https://generativelanguage.googleapis.com/v1beta/openai/chat/completions -H "Authorization: Bearer $GKEY" \
  -H "Content-Type: application/json" -d '{"model":"gemini-3.5-flash","messages":[{"role":"user","content":"hi"}]}' \
  | jq -r '.choices[0].message.content // .'
unset GKEY
```

In the route use the ID without `models/` (for example `gemini-3.5-flash`). Prefer a numbered model to `-latest` or `-preview` names, which change or disappear without notice.

If your company requires Vertex AI instead of the Gemini API (for regional data residency or enterprise terms), do not use an API key: use the `GCPVertexAI` schema with a `GCPCredentials` policy and Workload Identity Federation from AWS to Google Cloud. That is keyless and is the better long-term option.

### Step 6.3 – Amazon Bedrock (Bedrock API key, native Converse API)

Claude on Bedrock uses a Bedrock API key from Secrets Manager (`ai-gateway/bedrock/api-key` → `bedrock-key-1`), the same pattern as Azure and Gemini. The backend uses the `AWSBedrock` schema: the gateway turns each OpenAI chat request into a call to Bedrock's native Converse API (`/model/<model id>/converse` on `bedrock-runtime`) and sends the key as `Authorization: Bearer`. The model, the EU inference profile `eu.anthropic.claude-sonnet-4-6`, is set in the route (Phase 7).

```yaml
# providers/bedrock.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: Backend
metadata: { name: bedrock-1, namespace: ai-platform }
spec:
  endpoints:
  - fqdn: { hostname: bedrock-runtime.eu-west-1.amazonaws.com, port: 443 }
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIServiceBackend
metadata: { name: bedrock-1, namespace: ai-platform }
spec:
  schema: { name: AWSBedrock }          # native Converse API
  backendRef: { name: bedrock-1, kind: Backend, group: gateway.envoyproxy.io }
---
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: BackendSecurityPolicy
metadata: { name: bedrock-1-key, namespace: ai-platform }
spec:
  targetRefs:
  - { group: aigateway.envoyproxy.io, kind: AIServiceBackend, name: bedrock-1 }
  type: APIKey                          # Bedrock API key as a Bearer token
  apiKey:
    secretRef: { name: bedrock-key-1 }
---
apiVersion: gateway.networking.k8s.io/v1
kind: BackendTLSPolicy
metadata: { name: bedrock-tls, namespace: ai-platform }
spec:
  targetRefs:
  - { group: gateway.envoyproxy.io, kind: Backend, name: bedrock-1 }
  validation:
    wellKnownCACertificates: System
    hostname: bedrock-runtime.eu-west-1.amazonaws.com
```

Test the key and the model directly before applying (prints only the answer):

```bash
printf "Bedrock API key: "; read -rs BKEY; echo
curl -s https://bedrock-runtime.eu-west-1.amazonaws.com/model/eu.anthropic.claude-sonnet-4-6/converse \
  -H "Authorization: Bearer $BKEY" -H "Content-Type: application/json" \
  -d '{"messages":[{"role":"user","content":[{"text":"hi"}]}],"inferenceConfig":{"maxTokens":50}}' \
  | jq -r '.output.message.content[0].text // .'
unset BKEY
```

An `AccessDeniedException` means the key's IAM user may not invoke the model, or the Anthropic use-case form was not submitted. The key's IAM user needs `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream` on the profile **and** on `arn:aws:bedrock:*::foundation-model/anthropic.*`: the EU profile runs requests in other EU regions too, so a policy for eu-west-1 alone fails some requests. List Claude profile IDs with `aws bedrock list-inference-profiles --type-equals SYSTEM_DEFINED --query "inferenceProfileSummaries[?starts_with(inferenceProfileId,'eu.anthropic')].inferenceProfileId"`.

**Why not Bedrock's OpenAI-compatible endpoint.** In eu-west-1, Sonnet 4.6 is not offered on Bedrock's Chat Completions API (`bedrock-mantle` and `bedrock-runtime/openai/v1` both answer "model does not exist"). The Claude models that `bedrock-mantle` does list, such as `anthropic.claude-sonnet-5`, reject `/v1/chat/completions` there. Converse serves them all.

**Alternative without a key: EKS Pod Identity.** `providers/alternatives/bedrock-option-a-pod-identity.yaml` uses `type: AWSCredentials`, so no key is stored. It needs someone with IAM rights to create the role `ai-gateway-bedrock-invoke` (permissions: `aws/alternatives/bedrock-option-a-policy.json`; trust: `pods.eks.amazonaws.com`), a Pod Identity association for `envoy-gateway-system/ai-gateway-envoy`, and an Envoy restart after the association. Without the association, Envoy falls back to the node's role and Bedrock answers 403. To switch: apply that file, point `eu.anthropic.claude-sonnet-4-6` at `bedrock-eu`, then delete `bedrock-1`.

### Step 6.4 – Apply and check every backend is accepted

```bash
kubectl apply --server-side -f providers/azure-openai.yaml -f providers/gemini.yaml -f providers/bedrock.yaml
kubectl get backend,aiservicebackend,backendsecuritypolicy,backendtlspolicy -n ai-platform
kubectl describe backendsecuritypolicy azure-openai-1-key gemini-1-key bedrock-1-key -n ai-platform | grep -A5 Conditions
```

Every policy should report `Accepted`. A `secret not found` condition means the ExternalSecret name and the `secretRef` name differ.

## Phase 7 – Model routes

All applications call one URL, `https://ai-gateway.example.com/v1`, and ask for a model by its real name, such as `gpt-4o`. One route maps each name to a provider, deployment and key. Applications never see deployment names, model ARNs or keys, so you can switch provider or rotate keys without any application change. Applications are told apart by their Entra ID identity (Phase 8), not by the URL.

### Step 7.1 – Agree the model catalogue

| Model name (what clients send) | Backend | Real model sent to provider |
| --- | --- | --- |
| `gpt-4o` | `azure-openai-1` | Azure deployment `gpt-4o` |
| `gemini-3.5-flash` | `gemini-1` | `gemini-3.5-flash` |
| `eu.anthropic.claude-sonnet-4-6` | `bedrock-1` | `eu.anthropic.claude-sonnet-4-6` |

Every application that has the gateway role (Phase 8) can use every model in this table. A name that is not in the table returns 404.

If one application must later be limited to some models only, put those models in a second AIGatewayRoute on the same hostname, with its own SecurityPolicy and Entra role. The pattern is the same as Phase 8.

### Step 7.2 – One AIGatewayRoute for the URL

The gateway reads `model` from the request body and puts it in the `x-ai-eg-model` header, which the rules match on. `hostnames` ties the route to `ai-gateway.example.com`. `llmRequestCosts` tells the gateway to record token counts, which Phase 9 uses for token limits.

```yaml
# applications/gateway-route.yaml
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIGatewayRoute
metadata:
  name: ai-gateway-route            # the generated HTTPRoute gets the same name
  namespace: ai-platform
spec:
  parentRefs:
  - { name: ai-gateway, kind: Gateway, group: gateway.networking.k8s.io }
  hostnames: ["ai-gateway.example.com"]
  llmRequestCosts:
  - { metadataKey: llm_input_token,  type: InputToken }
  - { metadataKey: llm_output_token, type: OutputToken }
  - { metadataKey: llm_total_token,  type: TotalToken }
  rules:
  - name: gpt-4o
    matches:
    - headers:
      - { type: Exact, name: x-ai-eg-model, value: gpt-4o }
    backendRefs:
    - { name: azure-openai-1, priority: 0, modelNameOverride: gpt-4o }        # Azure deployment name
    timeouts:
      request: 300s                 # default is 60 s, too short for long completions
  - name: gemini-3-5-flash          # rule names: lowercase, digits and "-" only (no dots)
    matches:
    - headers:
      - { type: Exact, name: x-ai-eg-model, value: gemini-3.5-flash }
    backendRefs:
    - { name: gemini-1, priority: 0, modelNameOverride: gemini-3.5-flash }
    timeouts:
      request: 300s
  - name: claude-sonnet-4-6
    matches:
    - headers:
      - { type: Exact, name: x-ai-eg-model, value: eu.anthropic.claude-sonnet-4-6 }
    backendRefs:
    - { name: bedrock-1, priority: 0, modelNameOverride: eu.anthropic.claude-sonnet-4-6 }
    timeouts:
      request: 300s
```

Add a rule only for a backend that is already applied. Apply with `kubectl apply --server-side -f applications/gateway-route.yaml`; if the route was first applied without `--server-side`, the apply stops with `conflict with "kubectl-client-side-apply"`: add `--force-conflicts` once. Check what the gateway will send to each provider:

```bash
kubectl get aigatewayroute ai-gateway-route -n ai-platform -o jsonpath='{range .spec.rules[*]}{.name}{" -> "}{.backendRefs[0].name}{" / "}{.backendRefs[0].modelNameOverride}{"\n"}{end}'
```

### Step 7.3 – Apply and check

```bash
kubectl explain aigatewayroute.spec.rules --recursive | head -40
kubectl apply --dry-run=server -f applications/gateway-route.yaml
kubectl apply -f applications/gateway-route.yaml

kubectl get aigatewayroute,httproute -n ai-platform     # HTTPRoute ai-gateway-route exists
```

Do not send traffic yet: until Phase 8 is applied the route has no authentication. Apply the route, its SecurityPolicy (Phase 8) and its BackendTrafficPolicy (Phase 9) in the same commit.

### How priority works

Each model has one backend, at `priority: 0`. If you add a second key or a second account later, you add it to the same rule with `priority: 1`; it then receives traffic only when priority 0 fails. Phase 14 shows the steps.

## Phase 8 – Caller authentication

Every request must carry a valid Entra ID access token for the gateway API, and the token must contain the app role for that hostname; everything else is rejected before it reaches a provider. Nobody ever uses a provider key.

There are two ways to get that token, and both work side by side on the same URL:

| Who calls | How they get the token | Steps |
| --- | --- | --- |
| An application (service, batch job) | Its own client ID and client secret (or certificate) | 8.2, 8.6 |
| A person (developer, analyst) | Signs in on Microsoft's own sign-in page with their work username, password and MFA (SSO). The gateway never sees the password, only the token. | 8.3, 8.7 |

### Step 8.1 – Register the gateway API in Entra ID

This app registration **is** the gateway: it defines the role callers need. It never logs in itself, so it gets no secret. You need an Entra role that can create app registrations; step 7 needs an administrator.

**Register the app**

1. Open **portal.azure.com** (or entra.microsoft.com) → **Microsoft Entra ID** → **App registrations** → **New registration**.
2. Fill in the form, then click **Register**:
   - Name: `ai-gateway-api`
   - Supported account types: **Accounts in this organizational directory only** (single tenant)
   - Redirect URI: leave empty
3. On the **Overview** page, copy two values with the copy icon next to each:
   - **Directory (tenant) ID** → `TENANT_ID`
   - **Application (client) ID** → `GATEWAY_API_ID`

**Give it an API identifier**

4. Left menu → **Expose an API** → next to **Application ID URI** click **Add** → keep the proposed `api://<GATEWAY_API_ID>` → **Save**.
   Then, for people who sign in (SSO, Step 8.3), click **+ Add a scope** and fill in:
   - Scope name: `access_as_user`
   - Who can consent: **Admins only**
   - Admin consent display name: `Access AI gateway as the signed-in user`
   - Admin consent description: `Lets a signed-in user call the AI gateway with their own account`
   - State: **Enabled** → **Add scope**

   The list now shows `api://<GATEWAY_API_ID>/access_as_user`. Applications do not use this scope; they use the app role from step 6.

**Issue v2 tokens**

5. Left menu → **Manifest** → find `"requestedAccessTokenVersion"` (older manifest view: `"accessTokenAcceptedVersion"`) → change `null` to `2` → **Save**. v2 tokens have the issuer `https://login.microsoftonline.com/<tenant>/v2.0`, which Step 8.4 checks; v1 tokens (`https://sts.windows.net/...`) would all fail with 401.

**Create the app role**

6. Left menu → **App roles** → **Create app role**, fill in, then click **Apply**:
   - Display name: `AI Gateway invoke`
   - Allowed member types: **Both (Users/Groups + Applications)**: Applications for client apps (Step 8.2), Users/Groups for people who sign in (Step 8.3)
   - Value: `AI.Gateway.Invoke` (exactly; Step 8.4 checks this text)
   - Description: `Call the AI gateway`
   - **Do you want to enable this app role?** ticked

   One role is enough, because all applications use the same URL and models.

**Allow only assigned callers**

7. **Microsoft Entra ID** → **Enterprise applications** → set the filter to **All applications** → search `ai-gateway-api` (it was created with the registration) → **Properties** → **Assignment required?** = **Yes** → **Save**. Entra now refuses a token to any app that has not been given the role (error `AADSTS501051`), and refuses sign-in to any person who has not been assigned (error `AADSTS50105`).

You now have `TENANT_ID` and `GATEWAY_API_ID`; they go into `security/gateway-auth.yaml` in Step 8.4.

### Step 8.2 – Give each consuming application its role

Each application that calls the gateway gets its **own** app registration, the client app. Do these steps once per application; for your own tests, use `ai-gateway-test-client`. Never use `ai-gateway-api` itself as the caller.

**Register the client app**

1. **Microsoft Entra ID** → **App registrations** → **New registration** → fill in, then **Register**:
   - Name: `<application>-client`, for example `ai-gateway-test-client` or `chatbot-client`
   - Supported account types: **Accounts in this organizational directory only**
   - Redirect URI: leave empty
2. On its **Overview** page, copy **Application (client) ID** → `APP_ID`. It must be **different** from `GATEWAY_API_ID`; if both are equal, you are on the wrong app.

**Give it the role**

3. Left menu → **API permissions** → **Add a permission** → tab **My APIs** → click `ai-gateway-api`. Not listed? Use the tab **APIs my organization uses** and search for the name.
4. Choose **Application permissions** (not Delegated: the app calls as itself, no user signs in) → tick `AI.Gateway.Invoke` → **Add permissions**. The row shows a warning, *Not granted*, until step 5.
5. Click **Grant admin consent for \<your tenant>** → **Yes**. The **Status** column turns to a green tick, *Granted for \<tenant>*. This needs the Global Administrator, Privileged Role Administrator or Cloud Application Administrator role; if the button is grey, send the admin the client app’s name and the permission name.
6. Optional: a background service never signs users in, so remove `Microsoft Graph – User.Read` (⋯ → **Remove permission**).
7. Check from the gateway side: **Enterprise applications** → `ai-gateway-api` → **Users and groups**. The client app must be listed with the role **AI Gateway invoke**.

**Give it a credential**

8. Left menu → **Certificates & secrets** → tab **Client secrets** → **New client secret** → description (e.g. `test`), expiry (e.g. 6 months) → **Add**. Copy the **Value** column at once (about 40 characters): it is shown only now. That is `APP_SECRET`. The **Secret ID** column is a GUID and is not the secret.
9. For production applications use a certificate instead (**Certificates** → **Upload certificate**, the private key stays with the application) or a federated credential (**Federated credentials** → **Add credential**, no secret at all). Secrets leak and expire.

**Record it**

10. Write down the application name, `APP_ID`, owner, credential type and expiry date. Logs, limits and dashboards show only the client ID (the `azp` claim), and the expiry date is when the application stops working.

| Value | App registration | Where |
| --- | --- | --- |
| `TENANT_ID` | either | Overview → Directory (tenant) ID |
| `GATEWAY_API_ID` | `ai-gateway-api` | Overview → Application (client) ID |
| `APP_ID` | client app | Overview → Application (client) ID |
| `APP_SECRET` | the **same** client app | Certificates & secrets → Client secrets → Value |

The client ID and the client secret always come from the **same** client app, the one that shows `AI.Gateway.Invoke` as **Application** permission with a green **Granted** status. Copy the secret’s **Value** column right after creating it; the **Secret ID** column is a GUID and does not work as a secret. The errors you meet when one of these is off:

| Entra error | Cause | Fix |
| --- | --- | --- |
| `AADSTS7000215` Invalid client secret | Secret ID pasted instead of the Value, or the secret belongs to another app | New client secret on the `APP_ID` app, copy its **Value** |
| `AADSTS501051` not assigned to a role | Admin consent missing, or `APP_ID` is a different app than the one with the permission (Assignment required = Yes, Step 8.1) | Grant admin consent on the client app; check `APP_ID` against that app’s Overview |
| `AADSTS500011` resource not found | Wrong `GATEWAY_API_ID`, or no Application ID URI on the gateway API app | Expose an API → `api://<gateway API client ID>` |
| `AADSTS700016` application not found | `APP_ID` or `TENANT_ID` wrong | Copy both from the client app’s Overview |
| Token has `iss` `https://sts.windows.net/...` | v1 token | Manifest of the gateway API app: `requestedAccessTokenVersion` = 2 |
| Token has `roles` null | Consent not granted, or the token was fetched before consent | Grant consent, wait a few minutes, get a new token |

If `APP_ID` starts with `00000003-0000-0000-c000`, it is Microsoft Graph’s ID copied from the API permissions list, not your app’s.

### Step 8.3 – Let people sign in with their own account (SSO)

People do not get a client secret. They sign in on Microsoft's sign-in page with their own work account, password and MFA, and Entra ID gives them a token for the gateway API. The token carries the same `AI.Gateway.Invoke` role as an application token, so the SecurityPolicy in Step 8.4 accepts both. It also carries the person's sign-in name (`preferred_username`), which the gateway uses for per-user metrics and limits (Step 8.8).

```text
 Person  --(username + password + MFA on Microsoft's page)-->  Entra ID  --user token-->  gateway URL
 App     --(client ID + client secret)------------------------> Entra ID  --app token--->  same gateway URL
```

This needs the scope and the "Users/Groups" member type from Step 8.1 (steps 4 and 6), one extra app registration for signing in, and an assignment for every person.

**Register the sign-in app**

1. **Microsoft Entra ID** → **App registrations** → **New registration** → fill in, then **Register**:
   - Name: `ai-gateway-cli`
   - Supported account types: **Accounts in this organizational directory only** (single tenant)
   - Redirect URI: platform **Public client/native (mobile & desktop)**, value `http://localhost`
2. On its **Overview** page, copy **Application (client) ID** → `CLI_APP_ID`. It is different from `GATEWAY_API_ID` and from every client app's `APP_ID`.
3. Left menu → **Authentication** → **Advanced settings** → **Allow public client flows** = **Yes** → **Save**. This allows sign-in from a terminal (device code). In the newer portal layout the switch is on the **Settings** tab of Authentication.

**Give it permission to call the gateway as the signed-in user**

4. Left menu → **API permissions** → **Add a permission** → tab **My APIs** (or **APIs my organization uses**) → `ai-gateway-api`.
5. Choose **Delegated permissions** (the app acts as the signed-in person) → tick `access_as_user` → **Add permissions**.
6. Click **Grant admin consent for \<your tenant>** → **Yes**. The row shows a green tick, *Granted for \<tenant>*. `Microsoft Graph – User.Read` can stay.
7. Do **not** create a client secret for `ai-gateway-cli`. People prove who they are with their own password and MFA.

**Give people access**

8. **Microsoft Entra ID** → **Enterprise applications** → `ai-gateway-api` → **Users and groups** → **Add user/group** → **Users** → select the person → **Select a role**: `AI Gateway invoke` → **Assign**. Start with yourself and one tester.
   - Assigning a **group** needs Microsoft Entra ID P1 or P2. On the free tier the picker shows only users, with the note *Groups are not available for assignment due to your Active Directory plan level*: assign people one by one, or with the script below.
   - With P1/P2, assign one security group (for example `AI-Gateway-Users`) instead and manage its members. Only direct members count; nested groups are ignored.
   - If the role is not offered, step 6 of Step 8.1 still says **Applications** only.
9. Check: **Users and groups** lists each person, type **User**, role **AI Gateway invoke**.

<details><summary>Assign many people at once (Azure CLI)</summary>

Needs the Application Administrator or Cloud Application Administrator role. `users.txt` holds one email address per line.

```bash
az login --tenant <TENANT_ID> --allow-no-subscriptions

GATEWAY_API_ID=<ai-gateway-api Application (client) ID>
SP_ID=$(az ad sp show --id "$GATEWAY_API_ID" --query id -o tsv)
ROLE_ID=$(az ad sp show --id "$GATEWAY_API_ID" --query "appRoles[?value=='AI.Gateway.Invoke'].id" -o tsv)
echo "SP=$SP_ID ROLE=$ROLE_ID"      # both must be filled

while read -r EMAIL; do
  [ -z "$EMAIL" ] && continue
  USER_ID=$(az ad user show --id "$EMAIL" --query id -o tsv 2>/dev/null)
  if [ -z "$USER_ID" ]; then echo "[SKIP] $EMAIL not found"; continue; fi
  az rest --method POST \
    --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$SP_ID/appRoleAssignedTo" \
    --headers "Content-Type=application/json" \
    --body "{\"principalId\":\"$USER_ID\",\"resourceId\":\"$SP_ID\",\"appRoleId\":\"$ROLE_ID\"}" \
    >/dev/null 2>&1 && echo "[OK]   $EMAIL" || echo "[WARN] $EMAIL (maybe already assigned)"
done < users.txt

# who has access now
az rest --uri "https://graph.microsoft.com/v1.0/servicePrincipals/$SP_ID/appRoleAssignedTo" \
  --query "value[].principalDisplayName" -o tsv
```

</details>

When someone leaves the team, remove their row from **Users and groups**: they can no longer get a token, and their existing token expires within about an hour.

**Values people need** (none of them is a secret; you can share them in the team wiki):

| Value | App registration | Where |
| --- | --- | --- |
| `TENANT_ID` | either | Overview → Directory (tenant) ID |
| `GATEWAY_API_ID` | `ai-gateway-api` | Overview → Application (client) ID |
| `CLI_APP_ID` | `ai-gateway-cli` | Overview → Application (client) ID |
| Gateway URL | – | `https://ai-gateway.example.com` (without `/v1`) |

| Entra error at sign-in | Cause | Fix |
| --- | --- | --- |
| `AADSTS50105` user not assigned | The person has no assignment on `ai-gateway-api` | Step 8.3 item 8 |
| `AADSTS65001` consent required | Admin consent missing on `ai-gateway-cli` | Step 8.3 item 6 |
| `AADSTS7000218` client secret required | Public client flows are off | Step 8.3 item 3 |
| Device code refused (Conditional Access) | Your tenant blocks the device code flow | Sign in with `--browser` instead (Step 8.7) |
| Token has no `roles` | Assigned only minutes ago, or role not allowed for users | Wait 5 minutes, `--logout`, sign in again; check Step 8.1 item 6 |

### Step 8.4 – One SecurityPolicy for the route

The policy targets the HTTPRoute that Agent Router generated from the AIGatewayRoute (same name, `ai-gateway-route`). It validates the token's signature against Entra's published keys, checks issuer and audience, and allows only tokens whose `roles` claim contains `AI.Gateway.Invoke`.

```yaml
# security/gateway-auth.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: SecurityPolicy
metadata:
  name: gateway-auth
  namespace: ai-platform
spec:
  targetRefs:
  - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: ai-gateway-route }
  jwt:
    providers:
    - name: entra-id
      issuer: https://login.microsoftonline.com/YOUR_TENANT_ID/v2.0
      audiences:
      - YOUR_GATEWAY_API_CLIENT_ID            # v2 tokens carry the API's client ID as audience
      - api://YOUR_GATEWAY_API_CLIENT_ID
      remoteJWKS:
        uri: https://login.microsoftonline.com/YOUR_TENANT_ID/discovery/v2.0/keys
      claimToHeaders:                        # signed-in user's name -> header, for per-user limits and metrics (Step 8.8)
      - { claim: preferred_username, header: x-gateway-user }
  authorization:
    defaultAction: Deny
    rules:
    - name: allow-gateway-role
      action: Allow
      principal:
        jwt:
          provider: entra-id
          claims:
          - name: roles
            valueType: StringArray
            values: ["AI.Gateway.Invoke"]
```

```bash
kubectl apply -f security/gateway-auth.yaml
kubectl get securitypolicy -n ai-platform      # gateway-auth Accepted
```

The same policy accepts application tokens and user tokens: both carry `AI.Gateway.Invoke` in `roles`. `claimToHeaders` copies the person's sign-in name (for example `name@company.com`) into the `x-gateway-user` header. Application tokens have no `preferred_username`, so the header stays empty for applications.

Do not add CORS settings: these are server-to-server APIs, and browsers should not call the gateway directly with a token.

### Step 8.5 – Get a test token and look inside it

```bash
export TENANT_ID=YOUR_TENANT_ID
export GATEWAY_API_ID=YOUR_GATEWAY_API_CLIENT_ID   # gateway API app (Step 8.1)
export APP_ID=YOUR_APP_CLIENT_ID                   # client app (Step 8.2), NOT the gateway API app
bash scripts/get-token.sh                          # asks for the client secret Value, input hidden
TOKEN=$(bash scripts/get-token.sh --print-token)   # the token in a variable, for the tests in Phase 13
```

`scripts/get-token.sh` checks the inputs first: all IDs are GUIDs, `APP_ID` is not the gateway API’s ID or Microsoft Graph’s, and the secret is not a Secret ID. It then requests the token, explains any `AADSTS` error, decodes the token with Python and checks every claim. With `--test-url https://ai-gateway.example.com` it also calls the gateway’s `/v1/models` and explains a 401, 403 or 404.

Check that `iss` ends in `/v2.0`, `aud` is the gateway API's client ID, `azp` is the calling app's client ID, and `roles` contains `AI.Gateway.Invoke`.

### Step 8.6 – How applications call the gateway

Applications use the normal OpenAI SDK with the gateway URL and the Entra token as the API key. MSAL caches and refreshes the token.

```python
# python -m pip install openai msal   (with the same python that runs the app)
import os
import msal
from openai import OpenAI

TENANT = "YOUR_TENANT_ID"
auth = msal.ConfidentialClientApplication(
    client_id="YOUR_APP_CLIENT_ID",
    # production: a certificate, e.g. {"private_key_pfx_path": "my-app.pfx"}
    # testing:    the client secret Value, read from the environment, never written in code
    client_credential=os.environ["APP_SECRET"],
    authority=f"https://login.microsoftonline.com/{TENANT}",
)

def token() -> str:
    result = auth.acquire_token_for_client(scopes=["api://YOUR_GATEWAY_API_CLIENT_ID/.default"])
    if "access_token" not in result:
        raise RuntimeError(f"{result.get('error')}: {result.get('error_description')}")
    return result["access_token"]

# one URL for every provider; the model name picks Azure, Gemini or Bedrock
client = OpenAI(base_url="https://ai-gateway.example.com/v1", api_key=token(), timeout=300)
reply = client.chat.completions.create(
    model="gpt-4o",              # or "gemini-3.5-flash", "eu.anthropic.claude-sonnet-4-6"
    messages=[{"role": "user", "content": "Say hello in one sentence."}],
    max_tokens=100,                # o3 and gpt-5.x deployments need max_completion_tokens
)
print(reply.choices[0].message.content)
```

Where each value in this code comes from:

| In the code | Replace with | Where to find it |
| --- | --- | --- |
| `YOUR_TENANT_ID` | Your Entra tenant ID | Entra admin center → Overview → Tenant ID |
| `YOUR_APP_CLIENT_ID` | The calling application's client ID | App registrations → the calling app (e.g. `my-app-client`) → Application (client) ID |
| `my-app.pfx` | The application's certificate (or its client secret) | Created by the application team in Step 8.2; kept in their own secret store |
| `YOUR_GATEWAY_API_CLIENT_ID` | The gateway API's client ID (the API being called), not the calling app's | App registrations → `ai-gateway-api` → Application (client) ID, from Step 8.1 |
| `https://ai-gateway.example.com/v1` | The gateway URL + `/v1` (the same for every app) | Step 5.9 DNS records |
| `gpt-4o` | A model name from Step 7.1 | Step 7.1 model catalogue |

The scope `api://<gateway API client ID>/.default` means "give me a token for the gateway API with all roles granted to my app". The two client IDs are different on purpose: one says who is calling, the other says which API the token is for.

In a long-running service, create the client per request or refresh `api_key` before the token expires (about one hour). Clients do not need to send an `x-ai-eg-model` header; the gateway fills it from the body.

To test all three models at once, run `scripts/test.py`. Fill in the four IDs and the URL at the top of the file (or set them as environment variables). It asks for the secret, sends the same question to every model, and prints each answer with its token count, with the provider’s error body when a call fails. `ModuleNotFoundError: No module named 'msal'` means the packages went into a different Python: install with `python -m pip install msal openai`, using the same `python` you run the script with. `scripts/test-simple.py` is the shortest version of the same test: type the IDs and URL into the block at the top; leave `APP_SECRET` empty and it reads the secret from the environment or asks for it.

### Step 8.7 – How people sign in and call the gateway (SSO)

People use three small files from `scripts/`. Only the wrapper is edited, once, with the values from Step 8.3; it contains no secret and can be shared with every user.

| File | Used on | What it does |
| --- | --- | --- |
| `gateway-login.py` | all | Signs in with MSAL, caches and refreshes the token, checks it, calls the models |
| `gateway-login.sh` | Mac, Linux | Sets the four values, picks a Python that has `msal`, runs `gateway-login.py` |
| `gateway-login.ps1` | Windows | Sets the four values, runs `gateway-login.py` |

**One-time setup**

1. Install the two packages into the Python you will run the script with:
   ```bash
   python -m pip install msal openai
   python -c "import msal, openai; print('ok')"     # must print ok
   ```
2. Fill in the wrapper, `gateway-login.sh` (Mac) or `gateway-login.ps1` (Windows):
   ```bash
   export GATEWAY_TENANT_ID="<TENANT_ID>"
   export GATEWAY_API_ID="<GATEWAY_API_ID>"        # ai-gateway-api
   export GATEWAY_CLI_APP_ID="<CLI_APP_ID>"        # ai-gateway-cli
   export GATEWAY_URL="https://ai-gateway.example.com"        # no /v1 at the end: the script adds it
   ```
   On Windows the same lines are written `$env:GATEWAY_TENANT_ID = "<TENANT_ID>"`.
3. Mac: `chmod +x scripts/gateway-login.sh` once. Windows: if scripts are blocked, run `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` once.

**Sign in and test**

| Mac / Linux | Windows | What happens |
| --- | --- | --- |
| `./gateway-login.sh` | `.\gateway-login.ps1` | Shows a code: open `https://microsoft.com/devicelogin`, enter it, sign in with your account and MFA |
| `./gateway-login.sh --browser` | `.\gateway-login.ps1 --browser` | Same, with a normal browser sign-in instead of a code |
| `./gateway-login.sh --check` | `.\gateway-login.ps1 --check` | Decodes the token and checks `ver`, `iss`, `aud`, `scp`, `roles`, `preferred_username`, `azp`, expiry |
| `./gateway-login.sh --test` | `.\gateway-login.ps1 --test` | Calls every model and prints each answer with its token counts |
| `./gateway-login.sh --print-token` | `.\gateway-login.ps1 --print-token` | Prints only the token, for curl |
| `./gateway-login.sh --logout` | `.\gateway-login.ps1 --logout` | Forgets the cached sign-in |

`--check` must show `[OK]` on every line, with `scp = access_as_user`, `roles` containing `AI.Gateway.Invoke` and `preferred_username` = your email. The sign-in is cached in `~/.ai-gateway/token-cache.json` (Windows: `C:\Users\<you>\.ai-gateway\`), readable only by you, and refreshed automatically: people sign in again only every few days.

**Use it in code**

```python
# rename the file to gateway_login.py so it can be imported
from gateway_login import get_token
from openai import OpenAI

client = OpenAI(base_url="https://ai-gateway.example.com/v1", api_key=get_token())
reply = client.chat.completions.create(
    model="gpt-4o",                       # or gemini-3.5-flash, eu.anthropic.claude-sonnet-4-6
    messages=[{"role": "user", "content": "Say hello in one sentence."}],
)
print(reply.choices[0].message.content)

# long-running code: refresh before each call (cheap, served from the cache)
client.api_key = get_token()
```

With curl:

```bash
TOKEN=$(./gateway-login.sh --print-token)
curl -s https://ai-gateway.example.com/v1/chat/completions \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-4o","messages":[{"role":"user","content":"hi"}]}'
```

| Problem | Cause | Fix |
| --- | --- | --- |
| `[FAIL] msal is not installed`, although `pip install msal` worked | `pip` and `python3` belong to different Pythons (e.g. Anaconda and Homebrew on a Mac) | `python -m pip install msal openai`; the `.sh` wrapper uses the first Python that has `msal` |
| Every model returns `Error code: 404` with no message | `GATEWAY_URL` ends with `/v1`, so the call goes to `/v1/v1/chat/completions` | Remove `/v1` from `GATEWAY_URL` |
| `helm upgrade requires 2 arguments` (or similar) on Windows | `\` does not continue a line in PowerShell | Write the command on one line, or use a backtick `` ` `` |
| Sign-in errors `AADSTS...` | Entra setup | Table at the end of Step 8.3 |

### Step 8.8 – Per-user identity: header, limits and metrics

Signed-in users are identified by the `x-gateway-user` header. Four pieces work together; apply them in this order and test both paths (`gateway-login.sh --test` for a person, `scripts/test.py` for an application) after each one.

| # | Where | What it does |
| --- | --- | --- |
| 1 | Step 5.6, `platform/client-traffic-policy.yaml` | Removes any `x-gateway-user` the caller sends |
| 2 | Step 8.4, `security/gateway-auth.yaml` | Sets `x-gateway-user` from the token's `preferred_username` |
| 3 | Step 9.2, `applications/gateway-traffic.yaml` | Per-user limits: requests per minute and tokens per day |
| 4 | Below, `helm/agent-router-values.yaml` | Adds a `user` label to the `gen_ai_*` metrics for Grafana |

**Add the user label to the metrics**

Agent Router copies request headers into metric labels with the controller setting `metricsRequestHeaderAttributes` (format `header:label`). Add it to `helm/agent-router-values.yaml`:

```yaml
controller:
  metricsRequestHeaderAttributes: "x-gateway-user:user"
```

```bash
helm upgrade aieg oci://docker.io/envoyproxy/ai-gateway-helm --version v1.3.0 \
  -n envoy-ai-gateway-system --reuse-values -f helm/agent-router-values.yaml

helm get values aieg -n envoy-ai-gateway-system | grep metricsRequestHeaderAttributes
kubectl -n envoy-ai-gateway-system get deploy -o yaml | grep metricsRequestHeaderAttributes   # x-gateway-user:user

# the Agent Router sidecar in the Envoy pods reads the setting at start-up
kubectl -n envoy-gateway-system rollout restart deploy -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway
kubectl -n envoy-gateway-system rollout status  deploy -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway
```

Only `metricsRequestHeaderAttributes` is set. `requestHeaderAttributes` would also copy the email into traces and access logs; leave it empty unless you need that.

**Check**

```bash
./scripts/gateway-login.sh --test; ./scripts/gateway-login.sh --test

POD=$(kubectl -n envoy-gateway-system get pod -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway -o name | head -1)
kubectl -n envoy-gateway-system port-forward $POD 1064:1064 &
sleep 2
curl -s localhost:1064/metrics | grep gen_ai_client_token_usage_sum | grep 'user="'    # your email appears
kill %1
```

Each of the three Envoy pods keeps its own counters, so make a few calls if the first pod shows nothing. In Grafana the **User** list and the per-user panels fill in within a minute or two. Application calls carry no user, so they are counted per model only.

**Rollback**: `helm rollback aieg <previous revision> -n envoy-ai-gateway-system` (see `helm history aieg -n envoy-ai-gateway-system`), then restart the Envoy pods as above.

## Phase 9 – Rate limits and token budgets

Limits work in three layers: per-app request and token limits at the gateway (enforced with Redis), hard quota caps at each provider, and budget alerts on each cloud bill. The gateway layer stops one noisy app from starving the others; the provider and billing layers cap the damage if a key ever leaks.

### Step 9.1 – Agree the numbers with each app owner

| Limit | Example value |
| --- | --- |
| Requests per minute, whole gateway | 600 |
| Tokens per hour, `gpt-4o` | 2,000,000 |
| Tokens per hour, `gemini-3.5-flash` | 2,000,000 |
| Tokens per hour, `eu.anthropic.claude-sonnet-4-6` | 1,000,000 |
| Requests per minute, per signed-in person | 60 |
| Tokens per day, per signed-in person | 500,000 |

These are example values: replace them with the expected traffic + 30 % headroom. Applications share the gateway and per-model limits. Each person who signs in with SSO (Step 8.3) also has their own per-minute and per-day limit, so one heavy user cannot use up a model's budget for everyone. Per-application limits can be added later if one application starts using too much.

The sum of all apps' token limits for a model should stay below that provider's quota for the model (Azure deployment TPM, Gemini project quota, Bedrock service quota). Otherwise the provider throttles you before your own limits do.

### Step 9.2 – One BackendTrafficPolicy per application route

Envoy Gateway accepts only one BackendTrafficPolicy per route, so rate limits, retries and health checks all live in this one file. Phase 10 explains the retry and health-check blocks.

```yaml
# applications/gateway-traffic.yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: BackendTrafficPolicy
metadata:
  name: gateway-traffic
  namespace: ai-platform
spec:
  targetRefs:
  - { group: gateway.networking.k8s.io, kind: HTTPRoute, name: ai-gateway-route }

  rateLimit:
    type: Global
    global:
      rules:
      # 1) whole gateway: 600 requests per minute
      - limit: { requests: 600, unit: Minute }

      # 2) per signed-in person ("Distinct" = one counter per x-gateway-user value, Step 8.8)
      #    application tokens have no x-gateway-user, so these two rules never apply to them
      - clientSelectors:
        - headers:
          - { name: x-gateway-user, type: Distinct }
        limit: { requests: 60, unit: Minute }
      - clientSelectors:
        - headers:
          - { name: x-gateway-user, type: Distinct }
        limit: { requests: 500000, unit: Day }               # tokens per person per day (UTC day)
        cost:
          request: { from: Number, number: 0 }
          response:
            from: Metadata
            metadata: { namespace: io.envoy.ai_gateway, key: llm_total_token }

      # 3) token budget per model per hour: the request costs 0, the response costs its total tokens
      - clientSelectors:
        - headers:
          - { name: x-ai-eg-model, type: Exact, value: gpt-4o }
        limit: { requests: 2000000, unit: Hour }
        cost:
          request: { from: Number, number: 0 }
          response:
            from: Metadata
            metadata: { namespace: io.envoy.ai_gateway, key: llm_total_token }
      - clientSelectors:
        - headers:
          - { name: x-ai-eg-model, type: Exact, value: gemini-3.5-flash }
        limit: { requests: 2000000, unit: Hour }
        cost:
          request: { from: Number, number: 0 }
          response:
            from: Metadata
            metadata: { namespace: io.envoy.ai_gateway, key: llm_total_token }
      - clientSelectors:
        - headers:
          - { name: x-ai-eg-model, type: Exact, value: eu.anthropic.claude-sonnet-4-6 }
        limit: { requests: 1000000, unit: Hour }
        cost:
          request: { from: Number, number: 0 }
          response:
            from: Metadata
            metadata: { namespace: io.envoy.ai_gateway, key: llm_total_token }

  # Phase 10
  retry:
    numRetries: 1
    numAttemptsPerPriority: 1          # with a second key, the retry moves to the standby
    retryOn:
      triggers: [connect-failure, reset, retriable-status-codes]
      httpStatusCodes: [502, 503, 504]
    perRetry:
      backOff: { baseInterval: 250ms, maxInterval: 2s }
  healthCheck:
    passive:
      consecutive5XxErrors: 5
      interval: 10s
      baseEjectionTime: 30s
      maxEjectionPercent: 100
  timeout:
    tcp: { connectTimeout: 5s }
```

The `llm_total_token` key matches the `metadataKey` in the route's `llmRequestCosts` (Phase 7); if the two names differ, token limits silently never count anything.

```bash
kubectl get backendtrafficpolicy -n ai-platform        # check nothing else already targets ai-gateway-route
kubectl apply -f applications/gateway-traffic.yaml
kubectl describe backendtrafficpolicy gateway-traffic -n ai-platform | grep -A4 Conditions
```

### Step 9.3 – Know how the limits behave

- Over a limit, the caller gets HTTP 429. Apps should back off and retry later, not loop.
- Token usage is only known after the response, so the request that crosses the limit still completes; the following ones get 429 until the window frees up. A long stream is never cut in the middle.
- Applications share the gateway and per-model limits. If one application ever uses too much, add a per-application limit then.
- Per-person limits count only for people signed in with SSO. The daily window is the UTC day: it resets at 00:00 UTC. The per-user rules need the `x-gateway-user` header from Step 8.4; without it they never match and nothing is limited per person.
- If you change the daily number, change the `user_daily_limit` variable of the Grafana dashboard too, so the "% of daily limit" panels stay correct.
- A request without a valid token is rejected with 401 before any limit is counted.
- If Redis or the rate-limit service is down, Envoy lets traffic through by default (fail open). Phase 12 alerts on it.

### Step 9.4 – Cap each provider at the source

| Provider | Hard cap | Where |
| --- | --- | --- |
| Azure OpenAI | Tokens-per-minute quota on each deployment | Azure AI Foundry → Deployments → Edit → Rate limit |
| Google Gemini | Requests per minute/day on the gateway's project | Google Cloud console → APIs & Services → Generative Language API → Quotas |
| Amazon Bedrock | Service quotas for the model in eu-west-1 | Service Quotas console → Amazon Bedrock |

Agent Router also has a `QuotaPolicy` resource for a platform-wide token budget per backend and model across all apps. It needs extra setup, so add it later, and only after you have proven with test traffic that it enforces.

### Step 9.5 – Budget alerts on every bill

- AWS Budgets: a monthly budget filtered to Amazon Bedrock with alerts at 50 %, 80 % and 100 %.
- Azure Cost Management: a budget on the resource group of the Azure OpenAI resource.
- Google Cloud Billing: a budget on the gateway's project.

Send all alerts to the platform team's channel, not to one person's inbox.

## Phase 10 – Retries, timeouts and failover

Retry once, only for failures that happen before the provider started answering, and, once a second key exists, send that retry to the standby backend. Every retry of an LLM call re-sends the whole prompt and can double the cost, so retries are kept few and narrow.

### What the settings in `gateway-traffic.yaml` do

| Setting | Value | Reason |
| --- | --- | --- |
| `numRetries` | 1 | One second chance is enough; more retries multiply cost and load during an outage |
| `numAttemptsPerPriority` | 1 | With one key the retry goes to the same backend; after you add a second key it moves to the standby (priority 1) |
| `retryOn` | connect failure, reset, 502/503/504 | Transient infrastructure errors only |
| No `perRetry.timeout` | — | A per-try timeout of 30 s would cut off and re-run normal long completions |
| Route `timeouts.request` | 300 s (Phase 7) | Upper bound for one non-streaming completion |
| `healthCheck.passive` | eject after 5 consecutive 5xx for 30 s | A failing backend is skipped for a while instead of being tried on every request |
| `connectTimeout` | 5 s | Unreachable provider fails fast |

### What happens for each kind of failure

| Failure | Gateway behaviour | Your action |
| --- | --- | --- |
| Connection failure or 502/503/504 | Retry once (on the standby once a second key exists) | Provider-error alert fires; check the provider's status page |
| Provider 429 (throttled) | No retry; 429 goes back to the app | Raise the provider quota or lower the app's limit; retrying would only add load |
| Provider 401/403 | No retry; error goes back to the app | Treat as an incident: the key is wrong, expired or revoked (see Phase 14) |
| 400 or unknown model | No retry | Fix the route mapping or the app's request |
| Stream breaks after it started | Cannot be retried by the gateway; the app sees an error | Apps must handle partial output and retry themselves |
| Gateway's own rate limit | 429 from the gateway itself | App backs off |

### Cross-provider failover

The routes in Phase 7 never send a model's traffic to a different provider. Do not add, for example, Gemini as a fallback behind Azure until the business has accepted that answers, tool calling, structured output, context length, safety filters and data residency differ between the two. If it is approved, add the other provider as `priority: 2` in the same rule.

### Availability boundary

The gateway survives the loss of one Availability Zone (3 replicas spread across zones, NLB cross-zone). It does not survive the loss of the whole eu-west-1 region; that would need a second gateway in another region with DNS failover, which is outside this guide.

## Phase 11 – Network hardening

The strongest protection for an API key is making it useless outside your network: each provider can be told to accept requests only from your VPC's public egress IPs. Add private AWS endpoints and an egress allow-list on top.

### Step 11.1 – Find your cluster's outbound IPs

```bash
VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --query cluster.resourcesVpcConfig.vpcId --output text)
aws ec2 describe-nat-gateways --filter Name=vpc-id,Values="$VPC_ID" \
  --query 'NatGateways[].NatGatewayAddresses[].PublicIp' --output text
```

### Step 11.2 – Lock each key to those IPs

| Provider | Setting |
| --- | --- |
| Azure OpenAI | Resource → Networking → Firewalls and virtual networks → Selected networks and private endpoints → add each NAT IP. CLI: `az cognitiveservices account network-rule add -n YOUR_AZURE_RESOURCE -g YOUR_RESOURCE_GROUP --ip-address NAT_IP` |
| Google Gemini | Credentials → the key → Application restrictions → IP addresses → add each NAT IP (keep the API restriction from Phase 2) |
| Bedrock (API key) | Add a `Deny` with `aws:SourceIp` / `aws:SourceVpce` conditions to the API key's IAM user policy |
| Bedrock (Pod Identity alternative) | No key exists; the IAM role only works from pods in your cluster |

Test one provider at a time from the gateway after each change. If your developers also call the providers directly, give them separate keys; never share the gateway's keys.

### Step 11.3 – Keep AWS calls on the AWS network

Create interface VPC endpoints with private DNS in the cluster's private subnets, so these calls never cross the internet:

| Endpoint service | Used by |
| --- | --- |
| `com.amazonaws.eu-west-1.secretsmanager` | ESO reading the keys |
| `com.amazonaws.eu-west-1.kms` | Decrypting the secrets |
| `com.amazonaws.eu-west-1.sts` and `com.amazonaws.eu-west-1.eks-auth` | Pod Identity credentials |
| `com.amazonaws.eu-west-1.bedrock-runtime` | Bedrock calls |

```bash
aws ec2 create-vpc-endpoint --vpc-id "$VPC_ID" --vpc-endpoint-type Interface \
  --service-name com.amazonaws.eu-west-1.secretsmanager \
  --subnet-ids YOUR_PRIVATE_SUBNET_1 YOUR_PRIVATE_SUBNET_2 YOUR_PRIVATE_SUBNET_3 \
  --security-group-ids YOUR_ENDPOINT_SG --private-dns-enabled
# repeat for kms, sts, eks-auth, bedrock-runtime
```

The endpoint security group must allow TCP 443 from the node security group.

### Step 11.4 – Restrict outbound traffic from the gateway

Kubernetes NetworkPolicies cannot filter by domain name. To allow only the hosts below, use AWS Network Firewall with a domain allow-list on the NAT path, an egress proxy (Agent Router supports an HTTP CONNECT forward proxy in `GatewayConfig`), or Cilium FQDN policies.

| Destination | Port | Why |
| --- | --- | --- |
| `YOUR_AZURE_RESOURCE.openai.azure.com` | 443 | Azure OpenAI |
| `generativelanguage.googleapis.com` | 443 | Gemini |
| `login.microsoftonline.com` | 443 | Entra ID signing keys (JWKS) |
| `acme-v02.api.letsencrypt.org` | 443 | Only if you use Let's Encrypt; not needed with ACM |
| AWS services | 443 | Through the VPC endpoints above |

### Step 11.5 – Check the rest of the path

- NLB security group: only port 443 is open to the internet. The AWS Load Balancer Controller writes this rule; confirm it in the EC2 console.
- Node security group: allows the NLB to reach the Envoy pods on 10443 (traffic) and 19003 (health check); nothing else is exposed publicly.
- Run every connectivity test from a pod in the cluster, not from your laptop: `kubectl run nettest -n ai-platform --rm -it --image=curlimages/curl -- curl -sI https://generativelanguage.googleapis.com`.

## Phase 12 – Observability and alerts

You need to see, per model: requests, errors, latency, tokens and how often requests are retried. Collect metrics, access logs and traces, but never prompts, responses, tokens or keys.

### Step 12.1 – Access logs without secrets

Add this block under `spec:` in `platform/envoy-proxy.yaml` and re-apply. It writes one JSON line per request with the caller, model, backend, status and token counts, and deliberately leaves out the Authorization header and the body.

```yaml
  telemetry:
    accessLog:
      settings:
      - format:
          type: JSON
          json:
            time: "%START_TIME%"
            path: "%REQ(:PATH)%"
            status: "%RESPONSE_CODE%"
            flags: "%RESPONSE_FLAGS%"
            duration_ms: "%DURATION%"
            model: "%REQ(X-AI-EG-MODEL)%"
            upstream: "%UPSTREAM_HOST%"
            input_tokens: "%DYNAMIC_METADATA(io.envoy.ai_gateway:llm_input_token)%"
            output_tokens: "%DYNAMIC_METADATA(io.envoy.ai_gateway:llm_output_token)%"
            request_id: "%REQ(X-REQUEST-ID)%"
        sinks:
        - type: File
          file: { path: /dev/stdout }
```

Ship container logs from `envoy-gateway-system`, `envoy-ai-gateway-system`, `external-secrets` and `ai-platform (Redis)` to CloudWatch Logs (Fluent Bit or the CloudWatch Observability add-on) with 90-day retention.

### Step 12.2 – Metrics and traces

Metrics go to an existing Prometheus (kube-prometheus-stack) through two PodMonitors in `observability/podmonitors.yaml`:

| Source | Container port | Path | Metrics |
| --- | --- | --- | --- |
| Agent Router sidecar (`ai-gateway-extproc`) | `aigw-admin` (1064) | `/metrics` | `gen_ai_client_token_usage_*`, `gen_ai_server_request_duration_*`, time to first token, time per output token; labels `gen_ai_original_model`, `gen_ai_request_model`, `gen_ai_provider_name`, `gen_ai_token_type` |
| Envoy | `metrics` (19001) | `/stats/prometheus` | `envoy_*`: requests, status classes, rate-limit rejections |

1. Find the label your Prometheus selects PodMonitors by, and set it in both PodMonitors (`release: <your release>`):

   ```bash
   kubectl get prometheus -A -o jsonpath='{.items[0].spec.podMonitorSelector}{"\n"}'
   ```
2. Apply and check that 6 targets (3 pods x 2 endpoints) are `up`:

   ```bash
   kubectl apply --server-side -f observability/podmonitors.yaml
   kubectl port-forward -n monitoring svc/<prometheus-service> 9090:9090
   curl -s 'http://localhost:9090/api/v1/targets?state=active' \
     | jq -r '.data.activeTargets[] | select(.labels.namespace=="envoy-gateway-system") | "\(.scrapePool)  \(.health)"'
   ```
3. Send a few requests (`python scripts/test.py`), then confirm token data:

   ```bash
   curl -s 'http://localhost:9090/api/v1/query' --data-urlencode \
     'query=sum by (gen_ai_original_model, gen_ai_token_type) (increase(gen_ai_client_token_usage_sum{gen_ai_token_type=~"input|output"}[1h]))' \
     | jq -r '.data.result[] | "\(.metric.gen_ai_original_model)  \(.metric.gen_ai_token_type)  \(.value[1])"'
   ```

Token counts are only filled in when the route has `llmRequestCosts` (Phase 7).

- For traces, set the standard `OTEL_EXPORTER_OTLP_ENDPOINT` for the Agent Router data plane in `helm/agent-router-values.yaml` (look for the ext-proc env settings in `agent-router-defaults.yaml`) and point it at your collector on 4317/4318.
- Keep prompt and response capture off. If your tracing setup records LLM inputs or outputs, set it to hide them (for OpenInference: `OPENINFERENCE_HIDE_INPUTS=true` and `OPENINFERENCE_HIDE_OUTPUTS=true`).

### Step 12.3 – Alerts

| Alert | Condition (starting point) | Severity |
| --- | --- | --- |
| Provider errors | 5xx from any backend > 5 % for 5 min | Page |
| Provider auth failure | Any 401/403 from a provider | Page: key revoked or expired |
| Standby in use (only after a second key is added) | Traffic to a priority-1 backend for > 5 min | Ticket |
| Gateway 429s | 429s > 2 % of requests for 15 min | Ticket to app owner |
| Token spike | A model's hourly tokens > 2× its 7-day average | Ticket |
| Envoy health | Ready replicas < 3, or CPU > 80 % for 10 min | Page |
| Rate-limit path down | `envoy-ratelimit` or Redis not ready | Page (limits are failing open) |
| Secret sync | Any ExternalSecret not `SecretSynced` for 2 h | Ticket |
| Certificate | ACM certificate expires in < 30 days (renewal failed) | Ticket |
| Unexpected key read | CloudTrail `GetSecretValue` on `ai-gateway/*` by a principal other than the ESO role | Page: security |

The last alert is a CloudWatch Logs metric filter on your CloudTrail log group:

```text
{ ($.eventName = "GetSecretValue") && ($.requestParameters.secretId = "*ai-gateway/*") && ($.userIdentity.sessionContext.sessionIssuer.userName != "ai-gateway-external-secrets") }
```

### Step 12.4 – Dashboards

`observability/` ships one Grafana dashboard, **AI Gateway**, in two forms; use one of them:

- `grafana-dashboard-configmap.yaml`: a ConfigMap the Grafana sidecar loads automatically (label `grafana_dashboard: "1"`; check yours with `kubectl get deploy -n monitoring <grafana-deployment> -o yaml | grep -A1 -E 'name: LABEL$'`). Kept in Git, survives Grafana restarts.
- `grafana-dashboard-ai-gateway.json`: import by hand in Grafana (**Dashboards → New → Import**).

| Row | Panels |
| --- | --- |
| Overview | Requests, input tokens, output tokens, active users, provider 5xx %, rate-limited 429s |
| Traffic and errors | Requests per second by model; provider responses by status class |
| Latency | Duration p50/p95, time to first token p95, time per output token p95 |
| Tokens | Tokens per minute by model (stacked input/output); tokens by provider model |
| Users | Top 10 users, daily limit used %, tokens per user over time, usage per user and model |
| Gateway health | Envoy pods available, provider keys synced, rate-limit rejections |

Filters: data source, model, user, time range. The **Users** row needs a `user` metric label: copy the caller's identity from the JWT into a header with `claimToHeaders` in the SecurityPolicy, and map that header to a label with the Agent Router Helm value `controller.metricsRequestHeaderAttributes` (for example `x-gateway-user:user`). Strip that header from incoming requests first, so callers cannot set it themselves.

## Phase 13 – Test plan

Run every test below in the non-production cluster first, then again in production before onboarding the first app. Record the result of each row; a go-live needs every row to pass.

### Step 13.1 – Kubernetes health

```bash
kubectl get gatewayclass,gateway -A
kubectl get pods -n envoy-gateway-system -o wide          # 3 Envoy pods in 3 different zones
kubectl get pods -n envoy-ai-gateway-system
kubectl get externalsecret,secret -n ai-platform
kubectl get backend,aiservicebackend,backendsecuritypolicy,backendtlspolicy -n ai-platform
kubectl get aigatewayroute,httproute,securitypolicy,backendtrafficpolicy -n ai-platform
kubectl get pdb,hpa -n envoy-gateway-system
```

### Step 13.2 – Functional and security tests

Use `$TOKEN` from Step 8.5, and `$TOKEN_NOROLE` from an app registration that was not given the `AI.Gateway.Invoke` role.

```bash
URL=https://$DOMAIN/v1/chat/completions
BODY='{"model":"gpt-4o","messages":[{"role":"user","content":"Say hi"}],"max_tokens":20}'

# 1. happy path -> 200
curl -s -o /dev/null -w '%{http_code}\n' $URL -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d "$BODY"
# 2. no token -> 401
curl -s -o /dev/null -w '%{http_code}\n' $URL -H 'Content-Type: application/json' -d "$BODY"
# 3. valid token without the gateway role -> 403
curl -s -o /dev/null -w '%{http_code}\n' $URL -H "Authorization: Bearer $TOKEN_NOROLE" -H 'Content-Type: application/json' -d "$BODY"
# 4. unknown model -> 404
curl -s -o /dev/null -w '%{http_code}\n' $URL -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"model":"not-a-model","messages":[{"role":"user","content":"hi"}]}'
# 5. streaming works end to end
curl -sN $URL -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"model":"gpt-4o","stream":true,"messages":[{"role":"user","content":"Count to 5"}]}' | head -5
# 6. every provider through the same URL
for m in gpt-4o gemini-3.5-flash eu.anthropic.claude-sonnet-4-6; do
  curl -s -o /dev/null -w "$m %{http_code}\n" $URL -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":10}"
done
```

| # | Test | Expected |
| --- | --- | --- |
| 1 | Valid token, known model | 200 from the priority-0 backend |
| 2 | No token, expired token, wrong audience | 401 |
| 3 | Valid token without the gateway role | 403 |
| 4 | Unknown model | 404, nothing reaches a provider |
| 5 | Streaming request | Chunks arrive continuously, no buffering |
| 6 | Every model, same URL | 200 for each |
| 7 | Person signed in with SSO: `gateway-login.sh --check` and `--test` | All checks `[OK]`; 200 for each model |
| 8 | Person not assigned to `ai-gateway-api` tries to sign in | Refused by Entra with `AADSTS50105`; no token |
| 8b | SSO token plus a faked header `-H "x-gateway-user: someone@else"` | 200, and metrics show the real user, not the faked one |
| 9 | Access logs and traces | No Authorization header, no prompt, no key anywhere |

### Step 13.3 – Rate-limit test

Temporarily lower the request limit to 5 per minute in the non-production cluster, then:

```bash
for i in $(seq 1 10); do
  curl -s -o /dev/null -w '%{http_code} ' https://$DOMAIN/v1/chat/completions \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d '{"model":"gemini-3.5-flash","messages":[{"role":"user","content":"hi"}],"max_tokens":5}'
done; echo
```

Expected: five `200` then `429`. Do the same with a small token limit to prove token counting works. Restore the real limits afterwards.

Per-person limit: set the per-user request limit (Step 9.2) to 3 per minute, apply, then call four times quickly as a signed-in person:

```bash
TOKEN_USER=$(./scripts/gateway-login.sh --print-token)
for i in 1 2 3 4; do
  curl -s -o /dev/null -w '%{http_code} ' https://$DOMAIN/v1/chat/completions     -H "Authorization: Bearer $TOKEN_USER" -H 'Content-Type: application/json'     -d '{"model":"gemini-3.5-flash","messages":[{"role":"user","content":"hi"}],"max_tokens":5}'
done; echo
```

Expected: `200 200 200 429`, while an application token at the same moment still gets `200`. Set the limit back to 60.

### Step 13.4 – Failover and resilience tests (non-production only)

| Test | How | Expected |
| --- | --- | --- |
| Primary backend unreachable | Point `azure-openai-1` Backend at an unused hostname, apply | After one retry the app gets a 503 and the provider-error alert fires |
| Wrong key | Put an invalid value in the `azure-openai-key-1` secret, force sync | 401 returned to the app (no silent failover); auth alert fires |
| Key rotation | Run the Phase 14 runbook end to end | Zero failed requests during the rotation |
| Envoy pod loss | `kubectl delete pod` one Envoy pod under load | No errors beyond in-flight requests on that pod |
| Node drain | `kubectl drain` a node running Envoy | PDB keeps at least 2 pods; no outage |
| Redis down | Scale Redis to 0 | Traffic continues (fail open); rate-limit alert fires |
| Load | `hey` or `k6` at 2× the expected peak for 15 min | p95 gateway overhead stays low; HPA scales out |

## Phase 14 – API key rotation runbook

Rotate every provider key every 90 days, and immediately if a key may have leaked. With one secret per provider, rotation still has zero downtime: every provider lets an old and a new key work at the same time, so you put the new key into the existing secret, confirm traffic works, and only then switch the old key off.

### Rotating the key (one key per provider)

1. **Create the new key at the provider, without disabling the current one.**
   - Azure: the resource always has two working keys, KEY1 and KEY2. If the secret holds KEY1, regenerate KEY2 and use it as the new key. Next time, swap back.
   - Gemini: create a new key with the same restrictions as Phase 2 and Phase 11 (API and IP address).
   - Bedrock: generate a new API key.
2. **Put the new key into the existing secret** (Secrets Manager keeps the old version for audit):

   ```bash
   read -r -s -p "New key: " KEY; echo
   jq -n --arg k "$KEY" '{apiKey:$k}' | aws secretsmanager put-secret-value \
     --secret-id ai-gateway/azure-openai/api-key --secret-string file:///dev/stdin
   unset KEY
   ```
3. **Sync it now instead of waiting for the hourly refresh:**

   ```bash
   kubectl annotate externalsecret azure-openai-key-1 -n ai-platform force-sync=$(date +%s) --overwrite
   kubectl get externalsecret azure-openai-key-1 -n ai-platform     # SecretSynced, recent time
   ```
4. **Check the gateway uses the new key.** Send a test request for every model on that provider (Step 13.2), then watch provider 401 errors for 10 minutes. Both keys still work at this point, so nothing breaks even if the gateway is slow to pick up the change.
5. **Switch the old key off.** Azure: regenerate the old key (KEY1 in this example) so its old value stops working. Gemini and Bedrock: delete the old key.
6. **Record** the rotation date and who did it in the change ticket.

In the non-production cluster, check after step 3 that the gateway really switched to the new key (step 5 would otherwise cause 401s). If it did not switch, add `kubectl rollout restart deployment -n envoy-ai-gateway-system ai-gateway-controller` after step 3 and note it in this runbook.

### Adding a second key later

Add a second key when you want a standby for incidents, or a second account or region for more capacity. For Azure, as an example:

1. Create the secret `ai-gateway/azure-openai/api-key-2` with the Step 2.4 helper, then re-run the Step 2.5 loop so it gets the same resource policy.
2. Copy the `azure-openai-key-1` ExternalSecret from Step 3.5, change every `key-1` to `key-2`, apply it and check it shows `SecretSynced`.
3. Copy the three `azure-openai-1` objects from Step 6.1 (`Backend`, `AIServiceBackend`, `BackendSecurityPolicy`) and change every `-1` to `-2`. For a second account or region, also change the hostname.
4. Add `azure-openai-2` to the `targetRefs` of `azure-openai-tls`. If the hostname is different, create a second BackendTLSPolicy with that hostname instead.
5. In every route that uses the model, add one line under the existing backend: `- { name: azure-openai-2, priority: 1, modelNameOverride: gpt-4o }`.
6. Apply, then run the failover test in Step 13.4. Traffic should move to `azure-openai-2` when `azure-openai-1` fails.

With two keys, rotation becomes: replace the standby key, swap the two priorities in the routes, then replace the other key.

### If a key has leaked

Do steps 1–4 straight away, then switch the leaked key off immediately (step 5). There is no outage, because the new key is already serving traffic. Then check the provider's usage logs for calls you did not make, and review CloudTrail for who read the secret.

## Troubleshooting and debug notes

Reference only: open a note when something fails. None of these commands prints a key or a token.

<details><summary>Errors we hit and the fix</summary>

| Symptom | Cause | Fix |
| --- | --- | --- |
| `kubectl apply`: `failed to download openapi` | Slow API server connection | `--server-side` |
| `conflict with "kubectl-client-side-apply"` | File first applied without `--server-side` | Add `--force-conflicts` once |
| AWS `AccessDenied` for `AmazonSSMRoleForInstances...` | Ran on an EC2 host without a profile | `--profile <your profile>` |
| NLB targets unhealthy | Health check on 19001 (metrics, 404) or ports closed | Port 19003, path `/ready`; open 10443 and 19003 from the VPC CIDR (Step 5.7) |
| `CreateSecret`: `Access to KMS is not allowed` | Your user may not use the KMS key | Key users, or `aws/secretsmanager` for now (Step 2.1) |
| ExternalSecret `SecretSyncedError` | Name, key name, permission or ESO credentials | Table in Step 3.6 |
| `gpt-4o` 404 `DeploymentNotFound` | `modelNameOverride` is not a deployment name on that Azure resource | Step 6.1 |
| `gemini-3.5-flash` 404, path `/v1/chat/completions` | `version` instead of `prefix` | `prefix: /v1beta/openai` (Step 6.2) |
| `gemini-3.5-flash` 404, path `/v1beta/openai/...` | Model retired, or a placeholder key in the cluster | Test the model directly; check key length |
| `eu.anthropic.claude-sonnet-4-6` 403 `AccessDeniedException` | Bedrock identity may not invoke the model | Step 6.3 permissions; Anthropic form |
| Bedrock `does not support the '/v1/chat/completions' API` | Claude not on the OpenAI-compatible API in eu-west-1 | `AWSBedrock` schema (Step 6.3) |
| Token request `AADSTS...` | Client app, secret or consent | Table in Step 8.2 |
| Gateway 401 | Token issuer or audience does not match `gateway-auth.yaml` | Steps 8.4, 8.5 |
| Gateway 403 (not from a provider) | Token has no `AI.Gateway.Invoke` role | Admin consent (Step 8.2) |
| SSO sign-in `AADSTS50105` / `65001` / `7000218` | Person not assigned / no consent / public client flows off | Table in Step 8.3 |
| SSO `--test`: every model `404` with no body | `GATEWAY_URL` ends with `/v1` (calls `/v1/v1/...`) | Remove `/v1` (Step 8.7) |
| `msal is not installed` although pip installed it | Two Pythons (Anaconda `python`, Homebrew `python3`) | `python -m pip install msal openai` (Step 8.7) |
| Grafana shows the user but 0 tokens | New series: the first value per pod, user and model cannot be counted as growth | Make a few more calls; dashboard v2 counts first values too |
| User label missing in metrics | `claimToHeaders` not applied, or Envoy not restarted after the Helm change | Steps 8.4 and 8.8 |

After fixing a backend, wait about 20 seconds, then run `scripts/test.py` again.

</details>

<details><summary>Setup for the debug commands</summary>

`scripts/debug.sh` runs the read-only checks below in one go.

```bash
export AWS_PROFILE=my-profile AWS_REGION=eu-west-1 CLUSTER_NAME=YOUR_EKS_CLUSTER HOST=ai-gateway.example.com
ep() { kubectl "$@" -n envoy-gateway-system -l gateway.envoyproxy.io/owning-gateway-name=ai-gateway; }   # kubectl on the Envoy pods
```

</details>

<details><summary>Identity, DNS, NLB and TLS</summary>

```bash
aws sts get-caller-identity --query Arn --output text   # your user, not an EC2 instance role
kubectl config current-context
dig +short $HOST
curl -sv https://$HOST/v1/models -o /dev/null 2>&1 | grep -E 'subject:|expire date|HTTP/'   # 401 without a token
for TG in $(aws elbv2 describe-target-groups --query "TargetGroups[?contains(TargetGroupName,'envoy')].TargetGroupArn" --output text); do
  aws elbv2 describe-target-health --target-group-arn $TG \
    --query 'TargetHealthDescriptions[].[Target.Id,TargetHealth.State,TargetHealth.Reason]' --output table
done
kubectl run curl-debug --rm -it --restart=Never --image=curlimages/curl -- \
  curl -s -o /dev/null -w '%{http_code}\n' http://ENVOY_POD_IP:19003/ready   # expect 200
```

</details>

<details><summary>Gateway objects</summary>

```bash
ep get pods -o wide
kubectl get gateway,aigatewayroute,httproute -n ai-platform
kubectl describe aigatewayroute ai-gateway-route -n ai-platform | grep -A6 Conditions
kubectl get backend,aiservicebackend,backendsecuritypolicy,backendtlspolicy -n ai-platform
kubectl get aiservicebackend -n ai-platform -o custom-columns=NAME:.metadata.name,SCHEMA:.spec.schema
kubectl get securitypolicy,backendtrafficpolicy,clienttrafficpolicy -n ai-platform
kubectl get aigatewayroute ai-gateway-route -n ai-platform -o jsonpath='{range .spec.rules[*]}{.name}{" -> "}{.backendRefs[0].name}{" / "}{.backendRefs[0].modelNameOverride}{"\n"}{end}'
```

</details>

<details><summary>Logs</summary>

In an access-log line, `:authority` is the provider host, `x-envoy-origin-path` the path sent to it, and `response_code_details: via_upstream` means the provider itself answered. The log is JSON: search for `"response_code":404`, not `404`. The gateway containers have no shell, so read their environment from the pod spec.

```bash
ep logs -c envoy --since=5m --prefix | grep -E '"response_code":(4|5)[0-9][0-9]' | tail -3
ep logs -c envoy --since=30m --prefix | grep REQUEST_ID                 # one request by x-request-id
ep logs -c ai-gateway-extproc --since=10m --prefix | grep -i -E 'error|warn' | tail -5
kubectl logs -n envoy-ai-gateway-system deploy/ai-gateway-controller --since=10m | grep -i error | tail -5
kubectl logs -n envoy-gateway-system deploy/envoy-gateway --since=10m | grep -i error | tail -5
kubectl logs -n envoy-gateway-system deploy/envoy-ratelimit --since=10m | tail -5
kubectl exec -n ai-platform deploy/redis -- redis-cli ping            # PONG
kubectl get pod POD_NAME -n envoy-gateway-system -o yaml | grep -E 'serviceAccountName|AWS_CONTAINER'
```

</details>

<details><summary>Secrets and ESO</summary>

```bash
bash scripts/check-secrets.sh
kubectl get clustersecretstore aws-secrets-manager
kubectl get externalsecret -n ai-platform
kubectl logs -n external-secrets deploy/external-secrets --since=10m | grep ai-gateway/ | tail -3
kubectl annotate externalsecret azure-openai-key-1 gemini-key-1 bedrock-key-1 -n ai-platform force-sync=$(date +%s) --overwrite
kubectl get pod -n external-secrets -l app.kubernetes.io/name=external-secrets -o yaml | grep AWS_CONTAINER_CREDENTIALS_FULL_URI
aws eks list-pod-identity-associations --cluster-name $CLUSTER_NAME --query 'associations[].[namespace,serviceAccount,associationId]' --output table
aws secretsmanager get-secret-value --secret-id ai-gateway/gemini/api-key --query SecretString --output text | jq -c 'keys'   # ["apiKey"]
```

</details>

<details><summary>Entra token and calls through the gateway</summary>

```bash
bash scripts/get-token.sh --test-url https://$HOST
TOKEN=$(bash scripts/get-token.sh --print-token)
curl -s -o /dev/null -w '%{http_code}\n' https://$HOST/v1/models                          # 401: no token
curl -s https://$HOST/v1/models -H "Authorization: Bearer $TOKEN" | jq -r '.data[].id'
for M in gpt-4o gemini-3.5-flash eu.anthropic.claude-sonnet-4-6; do
  printf '%-12s ' $M
  curl -s https://$HOST/v1/chat/completions -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "{\"model\":\"$M\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":20}" \
    | jq -r '.choices[0].message.content // .'
done
```

</details>

<details><summary>Each provider directly, with the key the gateway uses</summary>

If the direct call works and the gateway call fails, the problem is in the gateway objects; if both fail, it is the key, the model or the provider account.

```bash
k() { kubectl get secret "$1" -n ai-platform -o jsonpath='{.data.apiKey}' | base64 -d; }
curl -s "https://YOUR_AZURE_RESOURCE.openai.azure.com/openai/deployments/gpt-4o/chat/completions?api-version=2024-12-01-preview" \
  -H "api-key: $(k azure-openai-key-1)" -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"hi"}],"max_tokens":20}' | jq -r '.choices[0].message.content // .'
curl -s https://generativelanguage.googleapis.com/v1beta/openai/chat/completions \
  -H "Authorization: Bearer $(k gemini-key-1)" -H 'Content-Type: application/json' \
  -d '{"model":"gemini-3.5-flash","messages":[{"role":"user","content":"hi"}]}' | jq -r '.choices[0].message.content // .'
curl -s https://bedrock-runtime.eu-west-1.amazonaws.com/model/eu.anthropic.claude-sonnet-4-6/converse \
  -H "Authorization: Bearer $(k bedrock-key-1)" -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":[{"text":"hi"}]}],"inferenceConfig":{"maxTokens":20}}' \
  | jq -r '.output.message.content[0].text // .'
```

</details>

## Go-live checklist and rollback

Production goes live only when every box below is ticked, and the first application is onboarded alone before any other.

### Rollout order

1. Build everything in a non-production cluster; pass every test in Phase 13.
2. Production: Phases 1–6 with one provider only (Azure), then Phases 7, 8 and 9 together.
3. Add Gemini and Bedrock backends; repeat the per-model tests.
4. Turn on limits (Phase 9) with real numbers; watch 429 rates for two days.
5. Give the first application the role and move a small share of its traffic, then 100 %. Add other applications one at a time.

### Go-live checklist

- [x] Kubernetes 1.32+, chart and CRD versions match the compatibility matrix
- [x] One secret per provider in Secrets Manager, KMS-encrypted, resource policy applied, no key in Git
- [x] All ExternalSecrets `SecretSynced`; Kubernetes Secret access restricted to platform admins
- [x] Certificate issued and auto-renewing; TLS 1.2+ only; no HTTP listener
- [x] NLB serves only port 443, TLS 1.2+ with your ACM certificate
- [x] 3 Envoy replicas in 3 zones; PDB and HPA present
- [ ] Every backend `Accepted`; every model returns 200 from the gateway
- [ ] 401, 403 and 404 negative tests pass for every app
- [ ] People sign in with SSO; unassigned users are refused; per-user limits proven (Step 13.3)
- [ ] Request and token limits proven with test traffic; provider quotas and budget alerts set
- [ ] Provider keys restricted to the cluster's NAT IPs
- [ ] Rotation runbook run once end to end
- [ ] Logs, metrics and alerts live; no prompts, tokens or keys in any log
- [ ] On-call owner, alert routing and this runbook approved

### Rollback

- Everything is in Git: revert the commit and let your GitOps tool (or `kubectl apply`) restore the previous state.
- To stop one model, delete its rule from the AIGatewayRoute. To stop one application, remove its `AI.Gateway.Invoke` role in Entra ID. To stop one person, remove their assignment under Enterprise applications → `ai-gateway-api` → Users and groups. Do not delete shared Backends or BackendSecurityPolicies.
- To stop all traffic for one app quickly, delete its route or remove its app role in Entra ID.
- If the public endpoint is broken, point DNS back to the previous endpoint (keep it running until the new one has passed acceptance).
- Do not revoke IAM roles, delete secrets or regenerate provider keys during a rollback; those break the old path too.
- Keep logs, traces and the failing configuration for the incident review.


## Lessons learned

| Problem | Cause | Fix |
| --- | --- | --- |
| NLB targets unhealthy | Health check on Envoy's metrics port (19001) returns 404 | Check the readiness port 19003, path `/ready`; open it to the VPC CIDR |
| Gemini returns a bare 404 | Agent Router 1.3 ignores `version` for the OpenAI schema and calls `/v1/...` | Use `schema.prefix: /v1beta/openai` |
| Older Gemini model refused | Retired for new projects though still listed | Pick a model that answers a direct test call |
| Claude not available on Bedrock's OpenAI-compatible API in the region | Chat Completions endpoints don't serve it | `AWSBedrock` schema (native Converse) with a Bedrock API key |
| Azure `DeploymentNotFound` | Route used the model name | `modelNameOverride` must be the deployment name |
| External Secrets had no AWS credentials | Pods started before the Pod Identity association | Create the association first, then restart the pods |
| Secret sync fails | Key saved as `api-key` / `apikey` | Exactly `apiKey`, case-sensitive |
| Entra `AADSTS501051` | Client app had no admin-consented app role | Separate client app, application permission, admin consent |
| Groups not offered when assigning people | Group assignment to an app needs Entra ID P1/P2 | Assign users one by one, or with a Microsoft Graph script |
| SSO test: every model 404 with an empty body | Gateway URL already ended in `/v1`, so the call went to `/v1/v1/...` | Base URL without `/v1`; the client adds it |
| `msal is not installed` right after `pip install msal` | `pip` and `python3` were two different Pythons (Anaconda and Homebrew) | `python -m pip install ...`; the wrapper picks a Python that has `msal` |
| Grafana showed the user but 0 tokens | `increase()` cannot count the first value of a brand-new series (new user, model, pod) | Usage panels also count a series' first value |

## Security notes

- Nothing secret is in this repository: all IDs, ARNs and hostnames are placeholders.
- Never commit API keys, client secrets, certificates or kubeconfig files (see `.gitignore`).
- Envoy's service account has no RBAC; it never reads Kubernetes Secrets.
- For production callers prefer certificate or federated credentials over client secrets.
- People use SSO: the sign-in app has no secret, tokens are cached per user with owner-only permissions, and the identity header is stripped from incoming requests so nobody can pose as someone else.

## Sources

- [Agent Router: connecting to AI providers](https://theagentrouter.ai/docs/capabilities/llm-integrations/connect-providers/)
- [Agent Router: API reference](https://theagentrouter.ai/docs/api/)
- [Agent Router: usage-based rate limiting](https://theagentrouter.ai/docs/capabilities/traffic/usage-based-ratelimiting/)
- [AAIF: Envoy AI Gateway becomes Agent Router](https://aaif.io/blog/agent-router-joins-aaif)
- [Amazon Bedrock: OpenAI Chat Completions API](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-chat-completions.html)
- [Google: Gemini API OpenAI compatibility](https://ai.google.dev/gemini-api/docs/openai)
- [Envoy AI Gateway v0.5 release notes: `prefix` replaces `version` for OpenAI-compatible paths](https://aigateway.envoyproxy.io/release-notes/v0.5/)
- [Amazon Bedrock: Chat Completions on the bedrock-mantle endpoint](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-chat-completions-mantle.html)
