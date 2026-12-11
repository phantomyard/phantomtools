#!/usr/bin/env bash
# =============================================================================
# github-app-auth installer
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$SCRIPT_DIR/bin"
SYSTEMD_DIR="$SCRIPT_DIR/systemd"
LOCAL_BIN="$HOME/.local/bin"
USER_SYSTEMD="$HOME/.config/systemd/user"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

die() { echo -e "${RED}ERROR:${NC} $*" >&2; exit 1; }
info() { echo -e "${GREEN}→${NC} $*"; }
warn() { echo -e "${YELLOW}⚠${NC} $*"; }

usage() {
    cat <<EOF
Usage: install.sh [--owner <login>]

  --owner <login>  GitHub org/user whose App installation this host uses.
                   Needed when the App is installed on more than one account
                   and install.sh runs without a terminal. Also read from
                   GITHUB_APP_OWNER in the environment.
EOF
}

# Taken before the config file is sourced, so it can only come from the caller.
OWNER_ARG="${GITHUB_APP_OWNER:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --owner) OWNER_ARG="${2:-}"; [[ -n "$OWNER_ARG" ]] || die "--owner needs a value"; shift 2 ;;
        --owner=*) OWNER_ARG="${1#--owner=}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done

# --- Check prerequisites ---
info "Checking prerequisites..."

if ! command -v openssl &>/dev/null; then die "openssl is required"; fi
if ! command -v python3 &>/dev/null; then die "python3 is required"; fi
if ! command -v curl &>/dev/null; then die "curl is required"; fi

# Credentials are validated separately — install proceeds without them so
# binaries + timer can be put in place before the config is filled in.
CREDS_OK=1
CREDS_REASON=""

CONFIG_FILE="$HOME/.config/github-app-auth/config"

# Ensure the config directory exists so users can create the file immediately
# after install without an intermediate mkdir step.
mkdir -p "$(dirname "$CONFIG_FILE")"

check_credentials() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        CREDS_OK=0
        CREDS_REASON="$CONFIG_FILE not found"
        return
    fi
    # shellcheck source=/dev/null
    set -a; source "$CONFIG_FILE"; set +a
    if [[ -z "${GITHUB_APP_ID:-}" ]]; then
        CREDS_OK=0
        CREDS_REASON="GITHUB_APP_ID not set in $CONFIG_FILE"
        return
    fi
    if [[ -z "${GITHUB_APP_PRIVATE_KEY_PATH:-}" ]]; then
        CREDS_OK=0
        CREDS_REASON="GITHUB_APP_PRIVATE_KEY_PATH not set in $CONFIG_FILE"
        return
    fi
    local _key_path
    _key_path="${GITHUB_APP_PRIVATE_KEY_PATH/#\~/$HOME}"
    if [[ ! -f "$_key_path" ]]; then
        CREDS_OK=0
        CREDS_REASON="Private key not found at $GITHUB_APP_PRIVATE_KEY_PATH"
        return
    fi
}

check_credentials
if [[ $CREDS_OK -eq 0 ]]; then
    warn "Credentials incomplete: $CREDS_REASON"
    warn "Continuing with binary + timer install; token test will be skipped."
fi

# --- Pin the App installation ---
# github-token.sh won't guess when the App is installed on several accounts,
# so record the choice now, before the refresh timer starts.
if [[ $CREDS_OK -eq 1 ]]; then
    info "Selecting App installation..."
    _sel_args=()
    [[ -n "$OWNER_ARG" ]] && _sel_args=(--owner "$OWNER_ARG")
    bash "$SCRIPT_DIR/select-installation.sh" "${_sel_args[@]+"${_sel_args[@]}"}" \
        || die "Could not select an App installation (see above)."
fi

# --- Symlink binaries ---
info "Installing binaries to $LOCAL_BIN..."
mkdir -p "$LOCAL_BIN"

for bin in "$BIN_DIR"/*; do
    name=$(basename "$bin")
    # Only ever install real wrapper files. Skip directories (e.g. __pycache__,
    # created when the Python wrappers import ghapplib) and transient junk that
    # tooling drops into bin/ — bytecode, editor swap/backup files, macOS
    # metadata. Without this guard the loop tries to symlink __pycache__ into
    # ~/.local/bin and then dies on the next run when it finds it there.
    [[ -f "$bin" ]] || continue
    case "$name" in
        __pycache__|*.pyc|*.pyo|.DS_Store|*~|*.swp|*.swo|*.bak|*.bak*) continue ;;
    esac
    target="$LOCAL_BIN/$name"
    if [[ -L "$target" ]]; then
        # Only reclaim a symlink that already points into this repo's bin dir.
        # A symlink to somewhere else is someone else's tool — refuse to touch it.
        current="$(readlink -f "$target" 2>/dev/null || true)"
        if [[ "$current" == "$(readlink -f "$bin")" || "$current" == "$bin" ]]; then
            rm -f "$target"
        elif [[ -z "$current" ]]; then
            rm -f "$target"  # dangling symlink, safe to replace
        else
            die "refusing to overwrite $target — it links to $current, not this repo. Remove it manually if intended."
        fi
    elif [[ -e "$target" ]]; then
        # A real file (not a symlink) with our name — don't silently clobber it.
        # It may carry in-place edits worth keeping; report-drift surfaces them.
        die "refusing to overwrite $target — it's a regular file, not one of our symlinks. It may hold in-place edits; check with: github-app-auth report-drift github-app-auth/$name — then remove it manually if intended."
    fi
    ln -s "$bin" "$target"
    info "  $name → $target"
done

# --- Remove old conflicting timers/services ---
info "Removing old conflicting systemd units..."
OLD_UNITS=(
    "phantombot-refresh-github-env.timer"
    "phantombot-refresh-github-env.service"
    "phantombot-refresh-github-token.timer"
    "phantombot-refresh-github-token.service"
)

for unit in "${OLD_UNITS[@]}"; do
    if systemctl --user list-unit-files "$unit" &>/dev/null; then
        systemctl --user stop "$unit" 2>/dev/null || true
        systemctl --user disable "$unit" 2>/dev/null || true
        rm -f "$USER_SYSTEMD/$unit"
        info "  Removed old unit: $unit"
    fi
done

# --- Install new systemd timer ---
info "Installing systemd timer..."
mkdir -p "$USER_SYSTEMD"

cp "$SYSTEMD_DIR/github-app-auth-refresh.timer" "$USER_SYSTEMD/"
cp "$SYSTEMD_DIR/github-app-auth-refresh.service" "$USER_SYSTEMD/"

# `systemctl --user` needs XDG_RUNTIME_DIR to find the D-Bus socket. In a
# non-login session (a bot, `sudo su -`) PAM doesn't set it, so derive it from
# /run/user/<uid> when linger is on — same logic as ghapplib/phantombot.
SYSTEMD_USER_OK=1
if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
    _rt="/run/user/$(id -u)"
    if [[ -d "$_rt" ]]; then
        export XDG_RUNTIME_DIR="$_rt"
        export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$_rt/bus}"
    else
        SYSTEMD_USER_OK=0
    fi
fi

if [[ $SYSTEMD_USER_OK -eq 0 ]]; then
    warn "Skipping systemd timer: no user bus ($_rt missing)."
    warn "  Enable linger, then re-run: sudo loginctl enable-linger $(id -un)"
    warn "  Until then the token won't auto-refresh; run 'github-app-auth doctor' to verify."
else
    systemctl --user daemon-reload
    systemctl --user enable github-app-auth-refresh.timer

    if [[ $CREDS_OK -eq 1 ]]; then
        systemctl --user start github-app-auth-refresh.timer
        info "  Timer installed and started: github-app-auth-refresh.timer"
    else
        info "  Timer installed and enabled (not started — fill $CONFIG_FILE first, then:"
        info "    systemctl --user start github-app-auth-refresh.timer)"
    fi
fi

# --- Configure git ---
info "Configuring git..."

# Migration: earlier versions of this installer set credential.helper at the
# global scope, which blew away platform helpers (osxkeychain, manager-core,
# store, …) for ALL remotes. Remove only the entry that pointed at our helper.
if git config --global --get-all credential.helper 2>/dev/null \
        | grep -q "git-credential-github-app"; then
    git config --global --unset-all credential.helper '.*git-credential-github-app.*' \
        2>/dev/null || true
    info "  removed legacy global credential.helper entry"
fi

# URL-scoped: only intercept credentials for github.com. Other hosts keep
# whatever helper the user already had configured.
git config --global --replace-all \
    credential.https://github.com.helper \
    "!$LOCAL_BIN/git-credential-github-app"
info "  git credential.helper set (scoped to https://github.com)"

# --- Test token generation ---
if [[ $CREDS_OK -eq 1 ]]; then
    info "Testing token generation..."
    if ! _tok_err=$("$LOCAL_BIN/refresh-github-env.sh" 2>&1 >/dev/null); then
        echo "$_tok_err" >&2
        die "Token generation failed. Check your App ID, private key, installation, and network."
    fi
    info "  Token generation OK"
else
    info "Skipping token generation test (credentials incomplete)."
fi

# --- Phantombot memory capture (optional) ---
# If this host runs phantombot, leave a breadcrumb in its memory so the agent
# discovers the new capability on its next turn. Silent no-op if phantombot is
# not installed — this tool stays usable on hosts without it.
if command -v phantombot &>/dev/null; then
    info "Capturing capability hint to phantombot memory..."
    phantombot memory capture \
      "github-app-auth installed: I can read/write any repo my GitHub App is installed on. Run \`github-app-auth list\` to discover every wrapper command and what it does. Run \`list-repos-as-app\` to see which repos are accessible (\`--clone-urls\` for HTTPS URLs, \`--json\` for scripting). Standard \`git clone/fetch/pull/push\` work transparently for those repos via the wrapper in ~/.local/bin/git. \`gh\` also works under the App via the wrapper in ~/.local/bin/gh: it injects the App token so \`gh api\`, \`gh issue list\`, \`gh repo view\`, etc. authenticate as the App. To open a pull request, use \`create-pr-as-app \"<title>\"\` (the wrapper refuses \`gh pr create\` with a pointer there rather than forwarding args, since an App token has no user to resolve author/HEAD; needs the App's 'Pull requests: write' permission). \`gh auth …\` passes through untouched so humans can still log in. NORM: never edit the installed copies in ~/.local/bin/ — they are symlinks into this repo; edit the repo and re-run install.sh. If I change wrapper behaviour, open an issue or PR on phantomyard/phantomtools so the change is versioned and shared instead of patching the local install only." \
      --tag lesson --tag decision >/dev/null 2>&1 \
      && info "  hint captured (will surface on next agent turn)" \
      || warn "  phantombot memory capture failed (non-fatal)"
fi

# --- Summary ---
echo ""
echo -e "${GREEN}✓ github-app-auth installed successfully!${NC}"
echo ""
echo "Binaries:      $LOCAL_BIN/"
echo "Systemd timer: github-app-auth-refresh.timer (every 50 min)"
echo "Token file:    ~/.github_env"
echo ""
if [[ $CREDS_OK -eq 1 ]]; then
    echo "Next steps:"
    echo "  - Ensure your GitHub App is installed on the repos you need"
    echo "  - Run 'git push', 'git pull', 'git fetch' — the wrapper handles GitHub repos automatically"
else
    echo -e "${YELLOW}Next steps (credentials still needed):${NC}"
    echo "  1. Create $CONFIG_FILE with:"
    echo "       GITHUB_APP_ID=<your-app-id>"
    echo "       GITHUB_APP_PRIVATE_KEY_PATH=<path-to-private-key.pem>"
    echo "     then re-run install.sh (add --owner <login> if the App is"
    echo "     installed on more than one org) so the installation gets pinned."
    echo "  2. Verify token generation:"
    echo "       $LOCAL_BIN/refresh-github-env.sh"
    echo "  3. Start the refresh timer:"
    echo "       systemctl --user start github-app-auth-refresh.timer"
fi
echo ""
echo "To uninstall:"
echo "  $SCRIPT_DIR/uninstall.sh"
