#!/usr/bin/env bash
# =============================================================================
# GitHub App Token Generator
# Reads config from environment / ~/.config/github-app-auth/config
# Sets: GITHUB_TOKEN, GITHUB_INSTALLATION_ID, GITHUB_JWT
#
# Required env:
#   GITHUB_APP_ID
#   GITHUB_APP_PRIVATE_KEY_PATH
#
# Installation selection (needed when the App is installed on more than one
# account; env or config file):
#   GITHUB_APP_OWNER            account login to use, e.g. "my-org"
#   GITHUB_APP_INSTALLATION_ID  explicit installation id
# A GITHUB_INSTALLATION_ID line in the config file is accepted as a legacy
# alias for GITHUB_APP_INSTALLATION_ID. GITHUB_INSTALLATION_ID inherited from
# the environment is NOT trusted as input: it is this script's own output
# (persisted to ~/.github_env), so trusting it would pin a previous pick.
#
# Requirements: openssl, python3, curl
# =============================================================================
set -euo pipefail

_gaa_config="$HOME/.config/github-app-auth/config"

# Load config file if env vars are not already set
if [[ -z "${GITHUB_APP_ID:-}" || -z "${GITHUB_APP_PRIVATE_KEY_PATH:-}" ]]; then
    if [[ -f "$_gaa_config" ]]; then
        set -a
        # shellcheck source=/dev/null
        source "$_gaa_config"
        set +a
    fi
fi

# Read one variable as set by the config file alone, in a subshell, so the
# installation selection is honoured even when the block above skipped the
# config, and so an inherited value of the same name can't leak through.
_gaa_config_get() {
    [[ -f "$_gaa_config" ]] || return 0
    (
        unset "$1"
        set +u
        # shellcheck source=/dev/null
        source "$_gaa_config" >/dev/null 2>&1
        printf '%s' "${!1:-}"
    )
}

_gaa_want_id="${GITHUB_APP_INSTALLATION_ID:-$(_gaa_config_get GITHUB_APP_INSTALLATION_ID)}"
if [[ -z "$_gaa_want_id" ]]; then
    _gaa_want_id="$(_gaa_config_get GITHUB_INSTALLATION_ID)"
fi
_gaa_want_owner="${GITHUB_APP_OWNER:-$(_gaa_config_get GITHUB_APP_OWNER)}"

: "${GITHUB_APP_ID:?GITHUB_APP_ID is not set}"
: "${GITHUB_APP_PRIVATE_KEY_PATH:?GITHUB_APP_PRIVATE_KEY_PATH is not set}"

if [[ ! -f "$GITHUB_APP_PRIVATE_KEY_PATH" ]]; then
    echo "ERROR: Private key not found at $GITHUB_APP_PRIVATE_KEY_PATH" >&2
    return 1
fi

# --- Step 1: Build JWT (RS256) using only openssl + python3 stdlib ---
now=$(date +%s)
iat=$((now - 60))
exp=$((now + 600))  # 10 min JWT lifetime

header='{"alg":"RS256","typ":"JWT"}'
payload="{\"iat\":$iat,\"exp\":$exp,\"iss\":$GITHUB_APP_ID}"

b64enc() { python3 -c "import base64,sys; print(base64.urlsafe_b64encode(sys.stdin.buffer.read()).decode().rstrip('='))"; }

b64_header=$(printf '%s' "$header" | b64enc)
b64_payload=$(printf '%s' "$payload" | b64enc)
signing_input="${b64_header}.${b64_payload}"

signature=$(printf '%s' "$signing_input" | openssl dgst -sha256 -sign "$GITHUB_APP_PRIVATE_KEY_PATH" | b64enc)

JWT="${signing_input}.${signature}"

# --- Step 2: Find installation ID ---
installations=$(curl -sS -H "Authorization: Bearer $JWT" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/app/installations?per_page=100")

# Listing mode (used by select-installation.sh at install time): print one
# "<id>\t<login>" line per installation and stop before choosing one.
if [[ -n "${GAA_LIST_INSTALLATIONS:-}" ]]; then
    python3 -c '
import json, sys
raw = sys.stdin.read()
try:
    data = json.loads(raw)
except ValueError:
    data = None
if not isinstance(data, list):
    print("ERROR: Unexpected response from /app/installations: " + raw[:500], file=sys.stderr)
    sys.exit(1)
for i in data:
    print("%s\t%s" % (i.get("id"), (i.get("account") or {}).get("login") or "?"))
' <<<"$installations" || return 1
    return 0
fi

# Never guess: an App installed on several accounts used to get whichever
# installation the API listed first, and that order isn't stable.
if ! INSTALL_ID=$(GAA_WANT_ID="$_gaa_want_id" GAA_WANT_OWNER="$_gaa_want_owner" \
    python3 -c '
import json, os, sys

def fail(msg):
    print("ERROR: " + msg, file=sys.stderr)
    sys.exit(1)

raw = sys.stdin.read()
try:
    data = json.loads(raw)
except ValueError:
    data = None
if not isinstance(data, list):
    fail("Unexpected response from /app/installations: " + raw[:500])

def login(i):
    return str((i.get("account") or {}).get("login") or "?")

def available():
    return ", ".join("%s (id %s)" % (login(i), i.get("id")) for i in data) or "none"

want_id = os.environ.get("GAA_WANT_ID", "").strip()
want_owner = os.environ.get("GAA_WANT_OWNER", "").strip()

if want_id:
    hits = [i for i in data if str(i.get("id")) == want_id]
    if not hits:
        fail("Installation id %s not found for this App. Available: %s" % (want_id, available()))
    pick = hits[0]
    if want_owner and login(pick).lower() != want_owner.lower():
        fail("Installation id %s belongs to %s, not GITHUB_APP_OWNER=%s" % (want_id, login(pick), want_owner))
elif want_owner:
    hits = [i for i in data if login(i).lower() == want_owner.lower()]
    if not hits:
        fail("App is not installed on %s. Available: %s" % (want_owner, available()))
    pick = hits[0]
elif len(data) == 1:
    pick = data[0]
elif not data:
    fail("No GitHub App installation found")
else:
    fail("App is installed on multiple accounts: %s. Set GITHUB_APP_OWNER "
         "(or GITHUB_APP_INSTALLATION_ID) in ~/.config/github-app-auth/config "
         "to choose one." % available())
print(pick["id"])
' <<<"$installations"); then
    return 1
fi

# --- Step 3: Exchange JWT for installation access token ---
token_resp=$(curl -sS -X POST \
    -H "Authorization: Bearer $JWT" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/app/installations/$INSTALL_ID/access_tokens")

if command -v jq >/dev/null 2>&1; then
    TOKEN=$(echo "$token_resp" | jq -r '.token // empty')
    EXPIRES=$(echo "$token_resp" | jq -r '.expires_at // empty')
else
    TOKEN=$(python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('token',''))" <<<"$token_resp")
    EXPIRES=$(python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('expires_at',''))" <<<"$token_resp")
fi

if [[ -z "$TOKEN" ]]; then
    echo "ERROR: Failed to get installation token" >&2
    echo "Response: $token_resp" >&2
    return 1
fi

export GITHUB_TOKEN="$TOKEN"
export GITHUB_INSTALLATION_ID="$INSTALL_ID"
export GITHUB_JWT="$JWT"
# Persist the expiry so consumers (ghapplib, doctor) can detect a stale token
# proactively instead of only discovering it via a 401. May be empty if GitHub
# omitted expires_at; downstream readers treat "unknown" as "can't tell".
export GITHUB_TOKEN_EXPIRES_AT="$EXPIRES"

echo "GitHub token acquired (expires: $EXPIRES)" >&2
