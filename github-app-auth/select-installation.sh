#!/usr/bin/env bash
# =============================================================================
# Pin which GitHub App installation this host uses. Called by install.sh.
#
# github-token.sh refuses to guess when the App is installed on more than one
# account, so the choice has to be in ~/.config/github-app-auth/config. This
# script writes it there as GITHUB_APP_OWNER=<login>:
#
#   - config already has GITHUB_APP_OWNER / GITHUB_APP_INSTALLATION_ID /
#     GITHUB_INSTALLATION_ID  -> leave it alone
#   - --owner <login> given   -> must be one of the installations; pinned
#   - one installation        -> pinned, so a later second install can't
#                                break the refresh timer
#   - several, interactive    -> numbered prompt
#   - several, no terminal    -> exit 2 with the list and the flag to use
#   - none                    -> warning, nothing pinned
#
# Usage: select-installation.sh [--owner <login>]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$HOME/.config/github-app-auth/config"

OWNER=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --owner) OWNER="${2:-}"; [[ -n "$OWNER" ]] || { echo "ERROR: --owner needs a value" >&2; exit 1; }; shift 2 ;;
        --owner=*) OWNER="${1#--owner=}"; shift ;;
        -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; exit 1 ;;
    esac
done

[[ -f "$CONFIG_FILE" ]] || { echo "ERROR: $CONFIG_FILE not found" >&2; exit 1; }

# Value of one variable as set by the config file alone.
config_get() {
    (
        unset "$1"
        set +u
        # shellcheck source=/dev/null
        source "$CONFIG_FILE" >/dev/null 2>&1
        printf '%s' "${!1:-}"
    )
}

cfg_owner="$(config_get GITHUB_APP_OWNER)"
cfg_id="$(config_get GITHUB_APP_INSTALLATION_ID)"
[[ -n "$cfg_id" ]] || cfg_id="$(config_get GITHUB_INSTALLATION_ID)"

if [[ -n "$cfg_owner" || -n "$cfg_id" ]]; then
    if [[ -n "$OWNER" && -n "$cfg_owner" \
          && "$(tr '[:upper:]' '[:lower:]' <<<"$OWNER")" != "$(tr '[:upper:]' '[:lower:]' <<<"$cfg_owner")" ]]; then
        echo "ERROR: $CONFIG_FILE already pins GITHUB_APP_OWNER=$cfg_owner, not $OWNER." >&2
        echo "       Edit the file by hand if you really mean to switch." >&2
        exit 1
    fi
    echo "Installation already pinned in config (${cfg_owner:+GITHUB_APP_OWNER=$cfg_owner}${cfg_owner:+${cfg_id:+, }}${cfg_id:+installation id $cfg_id})."
    exit 0
fi

# List installations with the App credentials from the config file.
if ! listing=$(
    set -a
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
    set +a
    unset GITHUB_APP_OWNER GITHUB_APP_INSTALLATION_ID GITHUB_INSTALLATION_ID
    export GAA_LIST_INSTALLATIONS=1
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/bin/github-token.sh"
); then
    echo "ERROR: could not list the App's installations (see above)." >&2
    exit 1
fi

ids=(); logins=()
while IFS=$'\t' read -r id login; do
    [[ -n "$id" ]] || continue
    ids+=("$id"); logins+=("$login")
done <<<"$listing"

choices() {
    local i
    for i in "${!logins[@]}"; do echo "  $((i + 1))) ${logins[$i]} (id ${ids[$i]})"; done
}

pick=""
if [[ -n "$OWNER" ]]; then
    want="$(tr '[:upper:]' '[:lower:]' <<<"$OWNER")"
    for i in "${!logins[@]}"; do
        [[ "$(tr '[:upper:]' '[:lower:]' <<<"${logins[$i]}")" == "$want" ]] && pick="${logins[$i]}"
    done
    if [[ -z "$pick" ]]; then
        echo "ERROR: the App is not installed on '$OWNER'. Installations:" >&2
        choices >&2
        exit 1
    fi
elif [[ ${#ids[@]} -eq 0 ]]; then
    echo "WARNING: the App is not installed on any account yet; nothing to pin." >&2
    echo "         Install it on an org/user, then re-run install.sh." >&2
    exit 0
elif [[ ${#ids[@]} -eq 1 ]]; then
    pick="${logins[0]}"
elif [[ -t 0 ]]; then
    echo "The App is installed on several accounts. Which one should this host use?"
    choices
    while [[ -z "$pick" ]]; do
        read -r -p "Number: " n || exit 1
        if [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#logins[@]} )); then
            pick="${logins[$((n - 1))]}"
        fi
    done
else
    echo "ERROR: the App is installed on several accounts and no terminal to ask:" >&2
    choices >&2
    echo "       Re-run with: install.sh --owner <login>" >&2
    exit 2
fi

# The config file is sourced by bash: only ever write a plain GitHub login.
if [[ ! "$pick" =~ ^[A-Za-z0-9-]+$ ]]; then
    echo "ERROR: refusing to write unexpected login '$pick' to $CONFIG_FILE" >&2
    exit 1
fi

# Append, making sure we start on a fresh line. Never rewrite the file.
[[ -s "$CONFIG_FILE" && -n "$(tail -c1 "$CONFIG_FILE")" ]] && echo >> "$CONFIG_FILE"
{
    echo "# Which App installation to use (written by install.sh)"
    echo "GITHUB_APP_OWNER=$pick"
} >> "$CONFIG_FILE"
echo "Pinned GITHUB_APP_OWNER=$pick in $CONFIG_FILE"
