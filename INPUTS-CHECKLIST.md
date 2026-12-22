# Inputs to collect before starting

Secret values are never sent by email/chat/ticket: owners type them into Secrets Manager or ACM.

## AWS account and cluster
- [ ] AWS account ID, region (eu-west-1)
- [ ] EKS cluster name, version 1.32+
- [ ] VPC ID, 3 private subnets (nodes), 3 public subnets tagged kubernetes.io/role/elb=1 (NLB)
- [ ] NAT gateway public IPs
- [ ] Break-glass admin IAM role ARN
- [ ] AWS CLI profile for your own user (e.g. my-profile); commands run on an EC2 host otherwise use the instance role
- [ ] S3 bucket for NLB access logs (optional, eu-west-1)
- [ ] CloudTrail log group
- [ ] Non-production cluster for testing

## DNS and certificates
- [ ] Public domain (e.g. ai-gateway.example.com) and Route 53 hosted zone ID
- [ ] ACM certificate: arn:aws:acm:YOUR_REGION:YOUR_AWS_ACCOUNT_ID:certificate/YOUR_CERTIFICATE_ID (eu-west-1) - must cover ai-gateway.example.com
- [ ] DNS contact if DNS is not in Route 53 (ACM validation CNAME + app CNAMEs)

## Microsoft Entra ID
- [ ] Tenant ID
- [ ] Gateway API app registration (ai-gateway-api, v2 tokens) + one app role AI.Gateway.Invoke
- [ ] A SEPARATE client app registration per calling application (e.g. ai-gateway-test-client) + credential type
- [ ] Entra admin who can grant admin consent (needed because Assignment required = Yes)

## Azure OpenAI
- [ ] Subscription, resource group, resource name, region, endpoint hostname
- [ ] Deployment NAMES (Deployments -> Name column; this goes in modelNameOverride, not the model name)
- [ ] Approved API version
- [ ] KEY1 (into Secrets Manager directly; KEY2 stays unused for now)
- [ ] TPM quota per deployment; network mode (IP allow-list or private endpoint)

## Google Gemini
- [ ] GCP project ID with billing; Generative Language API enabled
- [ ] One restricted API key (into Secrets Manager directly)
- [ ] Model ID that answers with your key (check with GET /v1beta/openai/models; older models are retired for new users)
- [ ] Project quota caps; data-terms approval (or Vertex AI decision)

## Amazon Bedrock
- [ ] Inference profile ID (e.g. eu.anthropic.claude-sonnet-4-6); Anthropic use-case form submitted
- [ ] One long-term Bedrock API key (created by an AWS admin), with Bedrock invoke permission and an expiry date
- [ ] (Alternative A only) an admin who can create the IAM role and Pod Identity association
- [ ] Service quotas

## Limits, cost, operations
- [ ] Requests/min for the gateway and tokens/hour per model
- [ ] Monthly budget per provider + alert recipients
- [ ] Data residency rules
- [ ] Monitoring destinations (CloudWatch, Dynatrace)
- [ ] On-call owner, alert channel, change window
