#!/usr/bin/env python3
"""gateway-login.py - sign in to the AI gateway with your own Entra ID account (SSO).

Usage:
  python gateway-login.py                 # sign in (device code), print who you are
  python gateway-login.py --browser       # sign in with a browser window instead
  python gateway-login.py --check         # decode the token and check every claim
  python gateway-login.py --test          # call every model, print answers and token counts
  python gateway-login.py --print-token   # print only the token (for curl)
  python gateway-login.py --logout        # forget the cached sign-in

In your own Python code (rename the file to gateway_login.py):
  from gateway_login import get_token
  client = OpenAI(base_url=GATEWAY_URL + "/v1", api_key=get_token())
  # long-running code: client.api_key = get_token() before each call

Needs: python -m pip install msal openai
Reads: GATEWAY_TENANT_ID, GATEWAY_API_ID, GATEWAY_CLI_APP_ID, GATEWAY_URL (without /v1)
"""
import base64, json, os, re, stat, sys, time
from pathlib import Path

TENANT_ID  = os.environ.get("GATEWAY_TENANT_ID", "")
CLI_APP_ID = os.environ.get("GATEWAY_CLI_APP_ID", "")
API_ID     = os.environ.get("GATEWAY_API_ID", "")
GATEWAY    = os.environ.get("GATEWAY_URL", "").rstrip("/")
MODELS     = ("gpt-4o", "gemini-3.5-flash", "eu.anthropic.claude-sonnet-4-6")
ROLE       = "AI.Gateway.Invoke"
CACHE      = Path.home() / ".ai-gateway" / "token-cache.json"
GUID       = re.compile(r"^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$")


def _die(msg, hint=""):
    print(f"[FAIL] {msg}", file=sys.stderr)
    if hint:
        print(f"       -> {hint}", file=sys.stderr)
    sys.exit(1)


def _check_settings():
    for name, val, where in (
        ("GATEWAY_TENANT_ID", TENANT_ID, "Entra ID -> Overview -> Tenant ID"),
        ("GATEWAY_CLI_APP_ID", CLI_APP_ID, "App registrations -> ai-gateway-cli -> Application (client) ID"),
        ("GATEWAY_API_ID", API_ID, "App registrations -> ai-gateway-api -> Application (client) ID"),
    ):
        if not GUID.match(val or ""):
            _die(f"{name} is missing or not a GUID: '{val}'", f"set {name}   ({where})")
    if CLI_APP_ID == API_ID:
        _die("GATEWAY_CLI_APP_ID and GATEWAY_API_ID are the same",
             "ai-gateway-cli and ai-gateway-api are two different apps")


def _app():
    try:
        import msal
    except ImportError:
        _die("msal is not installed", "python -m pip install msal")
    cache = msal.SerializableTokenCache()
    if CACHE.exists():
        cache.deserialize(CACHE.read_text())
    app = msal.PublicClientApplication(
        CLI_APP_ID, authority=f"https://login.microsoftonline.com/{TENANT_ID}", token_cache=cache)
    return app, cache


def _save(cache):
    if cache.has_state_changed:
        CACHE.parent.mkdir(mode=0o700, exist_ok=True)
        CACHE.write_text(cache.serialize())
        try:
            os.chmod(CACHE, stat.S_IRUSR | stat.S_IWUSR)   # Mac/Linux: only you can read it
        except OSError:
            pass


def get_token(browser=False):
    """Return a valid access token. Uses the cache; asks you to sign in only when needed."""
    _check_settings()
    scopes = [f"api://{API_ID}/access_as_user"]
    app, cache = _app()
    result = None
    accounts = app.get_accounts()
    if accounts:
        result = app.acquire_token_silent(scopes, account=accounts[0])
    if not result:
        if browser:
            result = app.acquire_token_interactive(scopes, prompt="select_account")
        else:
            flow = app.initiate_device_flow(scopes=scopes)
            if "user_code" not in flow:
                _die(f"device code sign-in failed: {flow.get('error_description', flow)}",
                     "your tenant may block device code; try --browser")
            print(flow["message"], file=sys.stderr)
            result = app.acquire_token_by_device_flow(flow)
    _save(cache)
    if "access_token" not in result:
        err = str(result.get("error_description", result))
        hint = ""
        if "AADSTS50105" in err:
            hint = "you are not assigned to ai-gateway-api (Enterprise apps -> Users and groups)"
        elif "AADSTS65001" in err:
            hint = "ai-gateway-cli -> API permissions -> Grant admin consent"
        elif "AADSTS7000218" in err:
            hint = "ai-gateway-cli -> Authentication -> Allow public client flows = Yes"
        _die(f"sign-in failed: {err}", hint)
    return result["access_token"]


def _claims(token):
    part = token.split(".")[1]
    return json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))


def check(token):
    c = _claims(token)
    problems = 0
    def line(ok, text, hint=""):
        nonlocal problems
        print(f"  [{'OK' if ok else 'FAIL'}] {text}")
        if not ok:
            problems += 1
            if hint:
                print(f"         -> {hint}")
    line(c.get("ver") == "2.0", f"ver = {c.get('ver')}",
         "ai-gateway-api -> Manifest -> requestedAccessTokenVersion: 2")
    line(c.get("iss") == f"https://login.microsoftonline.com/{TENANT_ID}/v2.0", f"iss = {c.get('iss')}")
    line(c.get("aud") in (API_ID, f"api://{API_ID}"), f"aud = {c.get('aud')}")
    line("access_as_user" in str(c.get("scp", "")).split(), f"scp = {c.get('scp')}",
         "ai-gateway-cli -> API permissions -> access_as_user + admin consent")
    line(ROLE in c.get("roles", []), f"roles = {c.get('roles')}",
         "assign yourself with AI.Gateway.Invoke, then --logout and sign in again")
    line(bool(c.get("preferred_username")), f"preferred_username = {c.get('preferred_username')}")
    line(c.get("azp") == CLI_APP_ID, f"azp (client app) = {c.get('azp')}")
    left = int(c.get("exp", 0) - time.time())
    line(left > 0, f"expires in {left // 60} min")
    print("\nAll checks passed." if problems == 0 else f"\n{problems} problem(s) above.")
    return problems == 0


def test(token):
    if not GATEWAY:
        _die("GATEWAY_URL is not set", "set GATEWAY_URL=https://your-gateway-host (without /v1)")
    if GATEWAY.endswith("/v1"):
        _die("GATEWAY_URL ends with /v1", "remove /v1: the script adds it (otherwise every call is a 404)")
    try:
        from openai import OpenAI
    except ImportError:
        _die("openai is not installed", "python -m pip install openai")
    client = OpenAI(base_url=GATEWAY + "/v1", api_key=token, timeout=180)
    system = ("You are a helpful platform engineering assistant. "
              "Answer clearly, use short paragraphs and give one practical example.")
    prompt = ("Explain in about 200 words what an AI gateway is and why a company would put one "
              "in front of Azure OpenAI, Google Gemini and Amazon Bedrock. Cover authentication, "
              "API key handling, rate limits, token costs and monitoring.")
    total_in = total_out = 0
    for model in MODELS:
        try:
            t0 = time.time()
            r = client.chat.completions.create(
                model=model, max_tokens=400,
                messages=[{"role": "system", "content": system},
                          {"role": "user", "content": prompt}])
            u = r.usage
            total_in += u.prompt_tokens
            total_out += u.completion_tokens
            print(f"\n[OK] {model}  ({time.time() - t0:.1f}s, input {u.prompt_tokens}, "
                  f"output {u.completion_tokens}, total {u.total_tokens} tokens)")
            print("-" * 70)
            print(r.choices[0].message.content.strip())
        except Exception as e:
            print(f"\n[FAIL] {model}: {e}")
    print(f"\n== Total: input {total_in}, output {total_out}, all {total_in + total_out} tokens")


if __name__ == "__main__":
    args = set(sys.argv[1:])
    if "-h" in args or "--help" in args:
        print(__doc__); sys.exit(0)
    if "--logout" in args:
        CACHE.unlink(missing_ok=True); print("[OK] signed out"); sys.exit(0)
    tok = get_token(browser="--browser" in args)
    if "--print-token" in args:
        print(tok)
    elif "--check" in args:
        sys.exit(0 if check(tok) else 1)
    elif "--test" in args:
        test(tok)
    else:
        c = _claims(tok)
        print(f"Signed in as {c.get('preferred_username')}  roles={c.get('roles')}")
