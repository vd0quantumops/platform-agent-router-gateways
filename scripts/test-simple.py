# test-simple.py - the shortest end-to-end test: one question to each model through the gateway.
# pip install msal openai      (python -m pip install msal openai, with the same python you run this with)
import os
import getpass
import msal
from openai import OpenAI

# ---- fill these in -------------------------------------------------------
TENANT_ID      = ""   # Directory (tenant) ID
APP_ID         = ""   # ai-gateway-test-client -> Application (client) ID
GATEWAY_API_ID = ""   # ai-gateway-api -> Application (client) ID
GATEWAY_URL    = ""   # your gateway domain + /v1, e.g. https://ai-gateway.example.com/v1
MODELS         = ["gpt-4o", "gemini-3.5-flash", "eu.anthropic.claude-sonnet-4-6"]

APP_SECRET = ""       # leave empty: it is then read from $APP_SECRET or asked for (hidden)
# --------------------------------------------------------------------------

# Keep the secret out of the file: never commit it.
APP_SECRET = APP_SECRET or os.environ.get("APP_SECRET") or getpass.getpass("App client secret (Value): ")

auth = msal.ConfidentialClientApplication(
    client_id=APP_ID,
    client_credential=APP_SECRET,
    authority=f"https://login.microsoftonline.com/{TENANT_ID}",
)

def token() -> str:
    result = auth.acquire_token_for_client(scopes=[f"api://{GATEWAY_API_ID}/.default"])
    if "access_token" not in result:
        raise SystemExit(f"Token error: {result.get('error')}: {result.get('error_description')}")
    return result["access_token"]

client = OpenAI(base_url=GATEWAY_URL, api_key=token(), timeout=300)

for model in MODELS:
    try:
        reply = client.chat.completions.create(
            model=model,
            messages=[{"role": "user", "content": "what is kubernetes"}],
            max_tokens=100,
        )
        print(f"{model}: {reply.choices[0].message.content}")
    except Exception as e:
        body = getattr(getattr(e, "response", None), "text", "")
        print(f"{model}: FAILED - {e}\n   body: {body[:500]}")
