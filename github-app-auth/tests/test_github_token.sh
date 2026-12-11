#!/bin/bash
# Tests for bin/github-token.sh — which App installation gets the token.
#
# An App installed on several accounts used to get whichever installation
# /app/installations listed first. These tests pin the selection rules:
# explicit id or owner wins, a single installation is used as-is, and several
# installations with no choice configured is an error, never a guess.
# curl and openssl are stubbed; nothing touches the network.
set -e

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOKEN_SH="$REPO_ROOT/github-app-auth/bin/github-token.sh"
REFRESH_SH="$REPO_ROOT/github-app-auth/bin/refresh-github-env.sh"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

STUB_DIR="$TMP_DIR/stubs"
mkdir -p "$STUB_DIR"
export CURL_LOG="$TMP_DIR/curl.log"
export INSTALLATIONS_JSON="$TMP_DIR/installations.json"

# curl stub: serves $INSTALLATIONS_JSON for the listing and a token for the
# exchange, logging every URL it was asked for.
cat > "$STUB_DIR/curl" <<'EOF'
#!/bin/bash
url="${*: -1}"
printf '%s\n' "$url" >> "$CURL_LOG"
case "$url" in
    */app/installations\?*|*/app/installations)
        cat "$INSTALLATIONS_JSON" ;;
    */access_tokens)
        id="${url%/access_tokens}"; id="${id##*/}"
        printf '{"token":"ghs_fake_%s","expires_at":"2099-01-01T00:00:00Z"}\n' "$id" ;;
    *) echo '{}' ;;
esac
EOF
# openssl stub: the signature content is irrelevant here.
cat > "$STUB_DIR/openssl" <<'EOF'
#!/bin/bash
cat >/dev/null
printf 'fakesig'
EOF
chmod +x "$STUB_DIR/curl" "$STUB_DIR/openssl"
export PATH="$STUB_DIR:$PATH"

export HOME="$TMP_DIR/home"
CONFIG="$HOME/.config/github-app-auth/config"
KEY="$TMP_DIR/key.pem"
: > "$KEY"

pass=0
fail=0
ok() { echo "  SUCCESS: $1"; pass=$((pass + 1)); }
ko() { echo "  FAILURE: $1"; fail=$((fail + 1)); }

TWO='[{"id":111,"account":{"login":"hrorganizer-com"}},{"id":222,"account":{"login":"hrorganizer"}}]'
ONE='[{"id":222,"account":{"login":"hrorganizer"}}]'

# reset <installations-json> [config lines...]
reset() {
    printf '%s\n' "$1" > "$INSTALLATIONS_JSON"
    shift
    : > "$CURL_LOG"
    rm -rf "$HOME"
    mkdir -p "$(dirname "$CONFIG")"
    {
        echo "GITHUB_APP_ID=42"
        echo "GITHUB_APP_PRIVATE_KEY_PATH=$KEY"
        for line in "$@"; do echo "$line"; done
    } > "$CONFIG"
}

# Source the script in a clean subshell; prints the chosen installation id on
# stdout, the script's stderr to $TMP_DIR/err. Extra args are VAR=value pairs
# exported into that subshell first.
run_token() {
    (
        unset GITHUB_APP_ID GITHUB_APP_PRIVATE_KEY_PATH GITHUB_APP_OWNER \
            GITHUB_APP_INSTALLATION_ID GITHUB_INSTALLATION_ID GITHUB_TOKEN
        for kv in "$@"; do export "${kv?}"; done
        # shellcheck source=/dev/null
        source "$TOKEN_SH" || exit 1
        printf '%s' "$GITHUB_INSTALLATION_ID"
    ) 2>"$TMP_DIR/err"
}

no_exchange() { ! grep -q access_tokens "$CURL_LOG"; }

echo "Test 1: single installation, nothing configured -> used as-is"
reset "$ONE"
if out=$(run_token) && [[ "$out" == 222 ]]; then ok "picked 222"; else ko "got '$out': $(cat "$TMP_DIR/err")"; fi

echo "Test 2: several installations, nothing configured -> error, no token"
reset "$TWO"
if out=$(run_token); then
    ko "succeeded with '$out' instead of refusing to guess"
elif grep -q "multiple accounts" "$TMP_DIR/err" && grep -q "hrorganizer-com (id 111)" "$TMP_DIR/err" \
    && grep -q "hrorganizer (id 222)" "$TMP_DIR/err" && no_exchange; then
    ok "refused and listed the choices"
else
    ko "wrong failure: $(cat "$TMP_DIR/err")"
fi

echo "Test 3: GITHUB_APP_OWNER in config picks by login, case-insensitive"
reset "$TWO" "GITHUB_APP_OWNER=HROrganizer"
if out=$(run_token) && [[ "$out" == 222 ]]; then ok "picked 222"; else ko "got '$out': $(cat "$TMP_DIR/err")"; fi

echo "Test 4: GITHUB_APP_INSTALLATION_ID in config"
reset "$TWO" "GITHUB_APP_INSTALLATION_ID=222"
if out=$(run_token) && [[ "$out" == 222 ]] && grep -q "/app/installations/222/access_tokens" "$CURL_LOG"; then
    ok "picked 222"
else
    ko "got '$out': $(cat "$TMP_DIR/err")"
fi

echo "Test 5: legacy GITHUB_INSTALLATION_ID in config is honoured"
reset "$TWO" "GITHUB_INSTALLATION_ID=222"
if out=$(run_token) && [[ "$out" == 222 ]]; then ok "picked 222"; else ko "got '$out': $(cat "$TMP_DIR/err")"; fi

echo "Test 6: inherited GITHUB_INSTALLATION_ID (previous output) is not trusted"
reset "$TWO"
if out=$(run_token GITHUB_INSTALLATION_ID=111); then
    ko "a stale env value pinned installation '$out'"
elif grep -q "multiple accounts" "$TMP_DIR/err"; then
    ok "still refused to guess"
else
    ko "wrong failure: $(cat "$TMP_DIR/err")"
fi

echo "Test 7: config selection applies even when app id/key come from env"
reset "$TWO" "GITHUB_APP_OWNER=hrorganizer"
if out=$(run_token GITHUB_APP_ID=42 GITHUB_APP_PRIVATE_KEY_PATH="$KEY") && [[ "$out" == 222 ]]; then
    ok "picked 222"
else
    ko "got '$out': $(cat "$TMP_DIR/err")"
fi

echo "Test 8: id and owner that disagree -> error"
reset "$TWO" "GITHUB_APP_INSTALLATION_ID=111" "GITHUB_APP_OWNER=hrorganizer"
if out=$(run_token); then
    ko "succeeded with '$out'"
elif grep -q "belongs to hrorganizer-com" "$TMP_DIR/err" && no_exchange; then
    ok "refused the mismatch"
else
    ko "wrong failure: $(cat "$TMP_DIR/err")"
fi

echo "Test 9: unknown id / unknown owner -> error listing the choices"
reset "$TWO" "GITHUB_APP_INSTALLATION_ID=999"
if run_token >/dev/null; then ko "unknown id accepted"
elif grep -q "999 not found" "$TMP_DIR/err" && grep -q "hrorganizer (id 222)" "$TMP_DIR/err"; then ok "unknown id refused"
else ko "wrong failure: $(cat "$TMP_DIR/err")"; fi
reset "$TWO" "GITHUB_APP_OWNER=nope"
if run_token >/dev/null; then ko "unknown owner accepted"
elif grep -q "not installed on nope" "$TMP_DIR/err"; then ok "unknown owner refused"
else ko "wrong failure: $(cat "$TMP_DIR/err")"; fi

echo "Test 10: API error object instead of a list -> clear error"
reset '{"message":"Bad credentials"}'
if run_token >/dev/null; then ko "error response accepted"
elif grep -q "Unexpected response" "$TMP_DIR/err" && grep -q "Bad credentials" "$TMP_DIR/err"; then ok "reported the API error"
else ko "wrong failure: $(cat "$TMP_DIR/err")"; fi

echo "Test 11: no installations at all -> error"
reset '[]'
if run_token >/dev/null; then ko "empty list accepted"
elif grep -q "No GitHub App installation found" "$TMP_DIR/err"; then ok "reported none"
else ko "wrong failure: $(cat "$TMP_DIR/err")"; fi

echo "Test 12: listing asks for 100 per page"
reset "$ONE"
run_token >/dev/null || true
if grep -q "/app/installations?per_page=100" "$CURL_LOG"; then ok "per_page=100"; else ko "listing URL: $(head -1 "$CURL_LOG")"; fi

echo "Test 13: refresh-github-env.sh writes the selected installation"
reset "$TWO" "GITHUB_APP_OWNER=hrorganizer"
if (unset GITHUB_INSTALLATION_ID GITHUB_APP_OWNER GITHUB_APP_INSTALLATION_ID; bash "$REFRESH_SH") 2>"$TMP_DIR/err" \
    && grep -q 'GITHUB_INSTALLATION_ID="222"' "$HOME/.github_env" \
    && grep -q 'GITHUB_TOKEN="ghs_fake_222"' "$HOME/.github_env"; then
    ok "~/.github_env has installation 222"
else
    ko "refresh: $(cat "$TMP_DIR/err")"
fi

echo "Test 14: refresh with several installations and no choice fails, keeps old env file"
reset "$TWO"
printf 'export GITHUB_TOKEN="old"\n' > "$HOME/.github_env"
if (unset GITHUB_INSTALLATION_ID GITHUB_APP_OWNER GITHUB_APP_INSTALLATION_ID; bash "$REFRESH_SH") 2>"$TMP_DIR/err"; then
    ko "refresh succeeded by guessing"
elif grep -q 'GITHUB_TOKEN="old"' "$HOME/.github_env"; then
    ok "failed loudly, env file untouched"
else
    ko "env file was rewritten"
fi

SELECT_SH="$REPO_ROOT/github-app-auth/select-installation.sh"
# Run select-installation.sh without a terminal; stdout+stderr to $TMP_DIR/err.
run_select() {
    (
        unset GITHUB_APP_ID GITHUB_APP_PRIVATE_KEY_PATH GITHUB_APP_OWNER \
            GITHUB_APP_INSTALLATION_ID GITHUB_INSTALLATION_ID
        bash "$SELECT_SH" "$@" </dev/null
    ) >"$TMP_DIR/err" 2>&1
}
pinned() { grep -qx "GITHUB_APP_OWNER=$1" "$CONFIG"; }
owner_lines() { grep -c '^GITHUB_APP_OWNER=' "$CONFIG" || true; }

echo "Test 15: install pins the only installation"
reset "$ONE"
if run_select && pinned hrorganizer && no_exchange; then ok "pinned hrorganizer"; else ko "$(cat "$TMP_DIR/err"; cat "$CONFIG")"; fi

echo "Test 16: install with several installations and no terminal -> exit 2, config untouched"
reset "$TWO"
run_select && rc=0 || rc=$?
if [[ $rc -eq 2 ]] && [[ $(owner_lines) -eq 0 ]] && grep -q "hrorganizer-com (id 111)" "$TMP_DIR/err" \
    && grep -q -- "--owner" "$TMP_DIR/err"; then
    ok "refused, listed choices, pointed at --owner"
else
    ko "rc=$rc: $(cat "$TMP_DIR/err")"
fi

echo "Test 17: --owner picks one, written with the canonical login"
reset "$TWO"
if run_select --owner HRORGANIZER && pinned hrorganizer && [[ $(owner_lines) -eq 1 ]]; then
    ok "pinned hrorganizer"
else
    ko "$(cat "$TMP_DIR/err"; cat "$CONFIG")"
fi
if out=$(run_token) && [[ "$out" == 222 ]]; then ok "token script then uses 222"; else ko "got '$out': $(cat "$TMP_DIR/err")"; fi

echo "Test 18: --owner not among the installations -> error, config untouched"
reset "$TWO"
if run_select --owner nope; then ko "unknown owner accepted"
elif [[ $(owner_lines) -eq 0 ]] && grep -q "not installed on 'nope'" "$TMP_DIR/err"; then ok "refused"
else ko "$(cat "$TMP_DIR/err")"; fi

echo "Test 19: already pinned -> left alone (re-running install.sh is idempotent)"
reset "$TWO" "GITHUB_APP_OWNER=hrorganizer"
if run_select && [[ $(owner_lines) -eq 1 ]] && [[ ! -s "$CURL_LOG" ]]; then ok "no change, no API call"; else ko "$(cat "$TMP_DIR/err")"; fi
reset "$TWO" "GITHUB_INSTALLATION_ID=222"
if run_select && [[ $(owner_lines) -eq 0 ]]; then ok "legacy id respected"; else ko "$(cat "$TMP_DIR/err")"; fi

echo "Test 20: --owner conflicting with the pinned owner -> error, file unchanged"
reset "$TWO" "GITHUB_APP_OWNER=hrorganizer"
cp "$CONFIG" "$TMP_DIR/before"
if run_select --owner hrorganizer-com; then ko "silently switched owner"
elif cmp -s "$CONFIG" "$TMP_DIR/before" && grep -q "already pins" "$TMP_DIR/err"; then ok "refused"
else ko "$(cat "$TMP_DIR/err")"; fi

echo "Test 21: config without trailing newline still gets a clean line"
reset "$ONE"
printf 'FOO=bar' >> "$CONFIG"
if run_select && grep -qx "FOO=bar" "$CONFIG" && pinned hrorganizer; then ok "appended on a new line"; else ko "$(cat "$CONFIG")"; fi

echo "Test 22: no installations -> warning, nothing pinned, exit 0"
reset '[]'
if run_select && [[ $(owner_lines) -eq 0 ]] && grep -q "not installed on any account" "$TMP_DIR/err"; then ok "warned"; else ko "$(cat "$TMP_DIR/err")"; fi

echo "Test 23: API error while listing -> error, nothing pinned"
reset '{"message":"Bad credentials"}'
if run_select; then ko "accepted an error response"
elif [[ $(owner_lines) -eq 0 ]] && grep -q "Bad credentials" "$TMP_DIR/err"; then ok "reported"
else ko "$(cat "$TMP_DIR/err")"; fi

echo
echo "Results: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
