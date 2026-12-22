# test.py - send one question to every model through the gateway, the way an application would.
#
#   python -m pip install msal openai      (with the same python you run this with)
#   python test.py                         (asks for the client secret Value, input hidden)
#
# Fill in the four IDs below once, or set them as environment variables.
import getpass
import os

import msal
from openai import OpenAI

# --------------------------------------------------------------------------
TENANT_ID      = os.environ.get("TENANT_ID",      "YOUR_TENANT_ID")              # Directory (tenant) ID
APP_ID         = os.environ.get("APP_ID",         "YOUR_APP_CLIENT_ID")          # client app , e.g. ai-gateway-test-client
GATEWAY_API_ID = os.environ.get("GATEWAY_API_ID", "YOUR_GATEWAY_API_CLIENT_ID")  # gateway API app
GATEWAY_URL    = os.environ.get("GATEWAY_URL",    "https://ai-gateway.example.com/v1")      # your domain + /v1
MODELS         = os.environ.get("MODELS", "gpt-4o,gemini-3.5-flash,eu.anthropic.claude-sonnet-4-6").split(",")
PROMPT         = os.environ.get("PROMPT", "What is Kubernetes? Answer in two sentences.")
MAX_TOKENS     = int(os.environ.get("MAX_TOKENS", "200"))
# --------------------------------------------------------------------------

for name, value in [("TENANT_ID", TENANT_ID), ("APP_ID", APP_ID), ("GATEWAY_API_ID", GATEWAY_API_ID)]:
    if value.startswith("YOUR_"):
        raise SystemExit(f"Set {name} at the top of this file or as an environment variable.")
if APP_ID == GATEWAY_API_ID:
    raise SystemExit("APP_ID must be the client app, not the gateway API app.")

APP_SECRET = os.environ.get("APP_SECRET") or getpass.getpass("App client secret (Value): ")

auth = msal.ConfidentialClientApplication(
    client_id=APP_ID,
    client_credential=APP_SECRET,   # production: a certificate or federated credential instead
    authority=f"https://login.microsoftonline.com/{TENANT_ID}",
)


def token() -> str:
    # MSAL caches the token and renews it when it is close to expiry.
    result = auth.acquire_token_for_client(scopes=[f"api://{GATEWAY_API_ID}/.default"])
    if "access_token" not in result:
        raise SystemExit(f"Token error: {result.get('error')}: {result.get('error_description')}")
    return result["access_token"]


client = OpenAI(base_url=GATEWAY_URL, api_key=token(), timeout=300)

print(f"Question: {PROMPT}\n")
for model in MODELS:
    try:
        reply = client.chat.completions.create(
            model=model,
            messages=[{"role": "user", "content": PROMPT}],
            max_tokens=MAX_TOKENS,   # o3 / gpt-5.x deployments need max_completion_tokens instead
        )
        usage = reply.usage
        print(f"{model}: {reply.choices[0].message.content.strip()}")
        if usage:
            print(f"   tokens: {usage.prompt_tokens} in, {usage.completion_tokens} out\n")
    except Exception as e:  # show the provider's error body, not just the status code
        body = getattr(getattr(e, "response", None), "text", "")
        print(f"{model}: FAILED - {e}\n   body: {body[:500]}\n")
