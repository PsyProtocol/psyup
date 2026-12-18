#!/usr/bin/env bash
# psyup installer — bootstraps ~/.psy and drops the psyup script.
# Usage: curl -fsSL https://raw.githubusercontent.com/PsyProtocol/psyup/mainnet-beta/install.sh | bash
#
# Remote-only bootstrap: always fetches psyup + lib/ from PSYUP_REPO@PSYUP_BRANCH,
# even when run from a local checkout. To test uncommitted changes, run the
# checkout directly instead: PSYUP_LIB="$PWD/lib" ./psyup install
set -eu

PSYUP_REPO="${PSYUP_REPO:-PsyProtocol/psyup}"
PSYUP_RELEASE_REPO="${PSYUP_RELEASE_REPO:-PsyProtocol/psyup}"
PSYUP_BRANCH="${PSYUP_BRANCH:-mainnet-beta}"
PSY_HOME="${PSY_HOME:-$HOME/.psy}"
PSYUP_DEFAULT_NETWORK="${PSYUP_DEFAULT_NETWORK:-localhost}"
PSY_GENESIS_REPO="${PSY_GENESIS_REPO:-PsyProtocol/psy-genesis}"
PSY_GENESIS_BRANCH="${PSY_GENESIS_BRANCH:-mainnet-beta}"
RAW_BASE="https://raw.githubusercontent.com/${PSYUP_REPO}/${PSYUP_BRANCH}"
CONFIG_URL="https://raw.githubusercontent.com/${PSY_GENESIS_REPO}/${PSY_GENESIS_BRANCH}/config.json"

say()  { printf 'psyup: %s\n' "$*"; }
die()  { printf 'psyup: error: %s\n' "$*" >&2; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing required tool: $1"; }
need curl
need uname
need tar
need python3

detect_triple() {
    local os arch
    os=$(uname -s)
    arch=$(uname -m)
    case "$os" in
        Darwin) os=apple-darwin ;;
        Linux)  os=unknown-linux-gnu ;;
        *) die "unsupported OS: $os (only macOS and Linux supported)" ;;
    esac
    case "$arch" in
        x86_64|amd64) arch=x86_64 ;;
        arm64|aarch64) arch=aarch64 ;;
        *) die "unsupported arch: $arch" ;;
    esac
    printf '%s-%s\n' "$arch" "$os"
}

TRIPLE=$(detect_triple)
say "detected platform: $TRIPLE"

# All release and configuration checks run before touching PSY_HOME or shell
# startup. The bootstrap and the CLI share the same archive checks.
bootstrap_tmp=$(mktemp -d "${TMPDIR:-/tmp}/psyup-bootstrap.XXXXXXXX")
preflight_complete=0
cleanup_bootstrap() {
    local status=$?
    rm -rf "$bootstrap_tmp"
    if [ "$status" -ne 0 ] && [ "$preflight_complete" -eq 0 ]; then
        printf 'psyup: bootstrap stopped before changing the install directory or shell startup.\n' >&2
    fi
}
trap cleanup_bootstrap EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fetch() {
    local url="$RAW_BASE/$1"
    say "fetching $1"
    curl -fsSL "$url" -o "$bootstrap_tmp/$1" || die "failed to download $url"
}

modules="common.sh cmd_install.sh cmd_new.sh cmd_build.sh cmd_deploy.sh cmd_claim_reward.sh cmd_init.sh cmd_worker.sh"
mkdir -p "$bootstrap_tmp/lib"
fetch psyup
for f in $modules; do
    fetch "lib/$f"
done

. "$bootstrap_tmp/lib/common.sh"
. "$bootstrap_tmp/lib/cmd_install.sh"
say "checking the PSY toolchain for $TRIPLE..."
resolve_versions
stage_toolchain "$NODE_VERSION" "$COMPILER_VERSION" "$bootstrap_tmp/releases"

using_local_config=0
say "fetching config.json from $PSY_GENESIS_REPO ($PSY_GENESIS_BRANCH)"
if ! curl -fsSL "$CONFIG_URL" -o "$bootstrap_tmp/config.json"; then
    [ -f "$PSY_HOME/config.json" ] || die "failed to download $CONFIG_URL"
    say "using existing $PSY_HOME/config.json"
    cp "$PSY_HOME/config.json" "$bootstrap_tmp/config.json"
    using_local_config=1
fi
PYTHONDONTWRITEBYTECODE=1 validate_network_in_config "$bootstrap_tmp/config.json" "$PSYUP_DEFAULT_NETWORK"

if [ -d "$PSY_HOME" ] && [ -f "$PSY_HOME/bin/psyup" ]; then
    say "psyup is already installed at $PSY_HOME"
    say "updating in 5 seconds (Ctrl+C to abort); any existing keystore will be preserved"
    sleep 5
fi

# Preserve the existing serialization with install/update/uninstall. Keep
# this descriptor open through activation and shell startup persistence.
lock_toolchain_home
if [ "$using_local_config" -eq 1 ]; then
    # An existing installation could have edited its config during preflight.
    # Re-read under the same lock before persisting anything.
    cp "$PSY_HOME/config.json" "$bootstrap_tmp/config.json"
    PYTHONDONTWRITEBYTECODE=1 validate_network_in_config "$bootstrap_tmp/config.json" "$PSYUP_DEFAULT_NETWORK"
fi
preflight_complete=1

# Transfer only managed files, never the release scratch directories or any
# data outside this list. Set shell PATH only after activation succeeds.
mkdir -p "$PSY_HOME/bin" "$PSY_HOME/templates" "$PSY_HOME/lib"
chmod +x "$bootstrap_tmp/psyup"
for f in $modules; do
    mv "$bootstrap_tmp/lib/$f" "$PSY_HOME/lib/$f"
done
mv "$bootstrap_tmp/psyup" "$PSY_HOME/bin/psyup"
mv "$bootstrap_tmp/config.json" "$PSY_HOME/config.json"

if [ "$PSY_HOME" = "$HOME/.psy" ]; then
    POSIX_INSTALL_HOME='"$HOME/.psy"'
    FISH_INSTALL_HOME='"$HOME/.psy"'
    POSIX_ENV_LINE='. "$HOME/.psy/env"'
    FISH_ENV_LINE='source "$HOME/.psy/env.fish"'
else
    POSIX_INSTALL_HOME=$(shell_path_literal posix "$PSY_HOME")
    FISH_INSTALL_HOME=$(shell_path_literal fish "$PSY_HOME")
    POSIX_ENV_LINE=". $(shell_path_literal posix "$PSY_HOME/env")"
    FISH_ENV_LINE="source $(shell_path_literal fish "$PSY_HOME/env.fish")"
fi
{
    printf 'export PSY_HOME=%s\n' "$POSIX_INSTALL_HOME"
    cat <<'EOF'
case ":${PATH}:" in
    *:"$PSY_HOME/bin":*) ;;
    *) export PATH="$PSY_HOME/bin:$PATH" ;;
esac
export PSY_CONFIG_PATH="$PSY_HOME/config.json"
EOF
} > "$PSY_HOME/env"

{
    printf 'set -gx PSY_HOME %s\n' "$FISH_INSTALL_HOME"
    printf '%s\n' 'fish_add_path --path "$PSY_HOME/bin"' 'set -gx PSY_CONFIG_PATH "$PSY_HOME/config.json"'
} > "$PSY_HOME/env.fish"

say "installing PSY toolchain..."
activate_toolchain "$NODE_VERSION" "$COMPILER_VERSION" "$bootstrap_tmp/releases/toolchain"

# Detect shell and persist psyup env for future shell sessions.
SHELL_BIN="${SHELL:-sh}"
SHELL_BIN="${SHELL_BIN##*/}"
if [ "$SHELL_BIN" = "fish" ]; then
    FISH_CONFIG="$HOME/.config/fish/config.fish"
    mkdir -p "$HOME/.config/fish"
    if ! grep -Fq "$FISH_ENV_LINE" "$FISH_CONFIG" 2>/dev/null; then
        printf '\n# added by psyup installer\n%s\n' "$FISH_ENV_LINE" >> "$FISH_CONFIG"
        say "added psyup to fish config: $FISH_CONFIG"
    fi
elif [ "$SHELL_BIN" = "zsh" ]; then
    # zsh's initial startup directory can be selected by its parent process.
    zsh_config_dir="${ZDOTDIR:-$HOME}"
    mkdir -p -- "$zsh_config_dir"
    ZSH_ENV="$zsh_config_dir/.zshenv"
    if ! grep -Fq "$POSIX_ENV_LINE" "$ZSH_ENV" 2>/dev/null; then
        printf '\n# added by psyup installer\n%s\n' "$POSIX_ENV_LINE" >> "$ZSH_ENV"
        say "added psyup to zsh config: $ZSH_ENV"
    fi
elif [ "$SHELL_BIN" = "bash" ]; then
    BASH_RC="$HOME/.bashrc"
    # Login Bash sources the first readable file in this order.
    BASH_PROFILE="$HOME/.profile"
    if [ -r "$HOME/.bash_profile" ]; then
        BASH_PROFILE="$HOME/.bash_profile"
    elif [ -r "$HOME/.bash_login" ]; then
        BASH_PROFILE="$HOME/.bash_login"
    fi
    if ! grep -Fq "$POSIX_ENV_LINE" "$BASH_RC" 2>/dev/null; then
        printf '\n# added by psyup installer\n%s\n' "$POSIX_ENV_LINE" >> "$BASH_RC"
        say "added psyup to bash config: $BASH_RC"
    fi
    if ! grep -Fq "$POSIX_ENV_LINE" "$BASH_PROFILE" 2>/dev/null; then
        printf '\n# added by psyup installer\n%s\n' "$POSIX_ENV_LINE" >> "$BASH_PROFILE"
        say "added psyup to bash config: $BASH_PROFILE"
    fi
else
    PROFILE="$HOME/.profile"
    if ! grep -Fq "$POSIX_ENV_LINE" "$PROFILE" 2>/dev/null; then
        printf '\n# added by psyup installer\n%s\n' "$POSIX_ENV_LINE" >> "$PROFILE"
        say "added psyup to shell config: $PROFILE"
    fi
fi

say "psyup installed to $PSY_HOME/bin/psyup"
say ""
say "Please restart your terminal or run:"
say "    sh/bash/zsh: $POSIX_ENV_LINE"
say "    fish:        $FISH_ENV_LINE"
say ""
say "Next steps:"
say "    1. Create a new project:       psyup new my-contract"
say "    2. Create a wallet:            psyup init"
say "    3. Compile the contract:       cd my-contract/contract && psyup build"
