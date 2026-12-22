# psyup install / update / uninstall
#
# Toolchain sources (all GitHub):
#   releases  PSYUP_RELEASE_REPO       node, compiler and optional services
#   config    PsyProtocol/psy-genesis  config.json (raw, branch mainnet-beta)

resolve_latest_version() {
    # resolve_latest_version <repo>
    # Follow GitHub's public releases/latest redirect instead of using the
    # REST API. Unauthenticated API requests have a low shared rate limit,
    # while the redirect resolves to .../releases/tag/<tag> without consuming
    # that quota.
    need curl
    local repo=$1
    local latest="https://github.com/${repo}/releases/latest"
    local response status redirect_url tag rc=0
    response=$(curl -fsS --connect-timeout 10 --max-time 30 -o /dev/null \
        -w '%{http_code} %{redirect_url}' "$latest" 2>/dev/null) || rc=$?
    status=${response%% *}
    redirect_url=${response#* }
    if [ "$rc" -ne 0 ]; then
        case "$status" in
            404) warn "$latest returned HTTP 404: no latest release is visible without authentication. Ask the release maintainer to publish or restore the platform archive and SHA256SUMS." ;;
            403|429) warn "$latest returned HTTP $status: access may be restricted or rate-limited. Retry later or ask the release maintainer to confirm public access." ;;
            5??) warn "$latest returned HTTP $status: the release service is unavailable. Retry later." ;;
            *) warn "could not reach $latest (curl exit $rc). Check your network, then retry." ;;
        esac
        return 1
    fi
    case "$redirect_url" in
        https://github.com/"$repo"/releases/tag/*)
            tag=${redirect_url#*/releases/tag/}
            ;;
        *) tag="" ;;
    esac
    [ -n "$tag" ] || return 1
    # Release assets use simple version tags; reject encoded or special tags
    # instead of carrying them into filenames and checksum lookups.
    case "$tag" in *[!A-Za-z0-9._+-]*) return 1 ;; esac
    [ -n "${tag#v}" ] || return 1
    # strip leading v
    printf '%s\n' "${tag#v}"
}

current_version() {
    settings_get active
}

download_file() {
    local url=$1 out=$2
    if [ -t 2 ]; then
        curl -fL --progress-bar "$url" -o "$out"
    else
        curl -fsSL "$url" -o "$out"
    fi
}

# The dispatcher and bootstrap hold the exclusive lock on
# its open directory descriptor until that process exits, including on signals.
lock_toolchain_home() {
    need python3
    mkdir -p "$PSY_HOME"
    exec 9<"$PSY_HOME"
    python3 -B -c '
import fcntl
import sys

try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit("psyup: another PsyUp toolchain operation is running; retry when it finishes")
'
}

compiler_reports_version() {
    local binary=$1 version=$2 reported
    [ -x "$binary" ] && [ -f "$binary" ] || return 1
    reported=$("$binary" --version 2>/dev/null) || return 1
    [ "$reported" = "dargo ${version#v}" ]
}

# Stage exactly one component. The manifest is fetched before the larger
# archive, and kept separate from the other component's identically named file.
fetch_component() {
    local base=$1 prefix=$2 version=$3 triple=$4 tmp=$5
    local tarball="${prefix}-v${version}-${triple}.tar.gz"
    local manifest="$tmp/SHA256SUMS" expected
    mkdir -p "$tmp" || return 1
    curl -fsSL "$base/SHA256SUMS" -o "$manifest" \
        || die "$prefix v$version ($triple): could not download $base/SHA256SUMS; ask the release maintainer to confirm the manifest is published"
    expected=$(awk -v f="$tarball" '$2 == f || $2 == "*"f {print $1}' "$manifest")
    case "$expected" in
        '') die "$prefix v$version ($triple): no checksum entry for $tarball in $base/SHA256SUMS" ;;
        *[!0-9a-fA-F]*) die "$prefix v$version ($triple): invalid or duplicate SHA256 entry for $tarball in $base/SHA256SUMS" ;;
    esac
    [ "${#expected}" -eq 64 ] \
        || die "$prefix v$version ($triple): invalid SHA256 entry for $tarball in $base/SHA256SUMS"
    expected=$(printf '%s' "$expected" | tr 'A-F' 'a-f')

    # stdout is reserved for the verified tarball path.
    say "downloading $tarball" >&2
    download_file "$base/$tarball" "$tmp/$tarball" \
        || die "$prefix v$version ($triple): could not download $base/$tarball; ask the release maintainer to confirm the archive is published"
    sha256_verify "$tmp/$tarball" "$expected"

    printf '%s\n' "$tmp/$tarball"
}

# No writes under PSY_HOME: callers supply a disposable, private scratch tree.
stage_toolchain() {
    local node_version=$1 compiler_version=$2 tmp=$3 triple
    triple=$(detect_triple)
    local part_version
    for part_version in "$node_version" "$compiler_version"; do
        case "$part_version" in
            ''|*[!A-Za-z0-9._+-]*) die "invalid release version: $part_version" ;;
        esac
    done

    # PSYUP_RELEASE_URL_* overrides point the downloads at any URL base curl
    # supports (https://, file://, ...). Useful for local dist/ testing.
    local node_base="${PSYUP_RELEASE_URL_NODE:-}"
    local compiler_base="${PSYUP_RELEASE_URL_COMPILER:-}"
    node_base=${node_base:-"https://github.com/$PSY_NODE_REPO/releases/download/v$node_version"}
    compiler_base=${compiler_base:-"https://github.com/$PSY_COMPILER_REPO/releases/download/v$compiler_version"}
    local node_tarball compiler_tarball staged="$tmp/toolchain" b
    node_tarball=$(fetch_component "$node_base" psy-node "$node_version" "$triple" "$tmp/node") || return 1
    compiler_tarball=$(fetch_component "$compiler_base" psy-compiler "$compiler_version" "$triple" "$tmp/compiler") || return 1

    mkdir -p "$staged/bin" "$staged/lib" || return 1
    # Node tarball ships binaries flat at the archive root; the compiler
    # tarball ships bin/ and lib/ at the archive root.
    tar --no-same-owner -xzf "$node_tarball" -C "$staged/bin" \
        || die "failed to extract $(basename "$node_tarball")"
    for b in psy_user_cli psy_node_cli psy_worker_cli psy_dev_cli psy_relayer_cli psy-mcp-server; do
        [ -f "$staged/bin/$b" ] && [ -x "$staged/bin/$b" ] \
            || die "$b missing from node tarball or not executable"
    done
    if [ "${PSYUP_INSTALL_SERVICES:-0}" = 1 ]; then
        local base=${PSYUP_RELEASE_URL_SERVICES:-https://github.com/$PSY_SERVICES_REPO/releases/download/v$node_version}
        local archive
        archive=$(fetch_component "$base" psy-services "$node_version" "$triple" "$tmp/services") || return 1
        mkdir "$tmp/services/files" || return 1
        tar --no-same-owner -xzf "$archive" -C "$tmp/services/files" || die "failed to extract services"
        for b in psy-services psy-indexer; do
            [ -f "$tmp/services/files/$b" ] && [ -x "$tmp/services/files/$b" ] || die "$b missing or not executable"
            mv "$tmp/services/files/$b" "$staged/bin/" || return 1
        done
        if [ -f "$tmp/services/files/LICENSE" ]; then
            mv "$tmp/services/files/LICENSE" "$staged/LICENSE.services" || return 1
        fi
    fi
    tar --no-same-owner -xzf "$compiler_tarball" -C "$staged" \
        || die "failed to extract $(basename "$compiler_tarball")"

    [ -f "$staged/bin/dargo" ] && [ -x "$staged/bin/dargo" ] \
        || die "dargo missing from compiler tarball or not executable"
    [ -f "$staged/lib/psy-std/std.psy" ] || die "psy-std/std.psy missing from compiler tarball"
    compiler_reports_version "$staged/bin/dargo" "$compiler_version" \
        || die "dargo version does not match compiler archive $compiler_version"
}

activate_toolchain() (
    local node_version=$1 compiler_version=$2 staged=$3 default_network
    default_network=${PSYUP_DEFAULT_NETWORK:-$(settings_get default_network)}
    [ -n "$default_network" ] || default_network=localhost
    local dest="$PSY_HOME/toolchains/psy-${node_version}"
    local incoming
    mkdir -p "$PSY_HOME/toolchains"
    incoming=$(mktemp -d "$PSY_HOME/toolchains/.install.XXXXXX")
    trap 'rm -rf "$incoming"' EXIT
    # Put the staged tree on the target filesystem before moving any previous
    # installation. A failed move restores the previous same-version tree.
    mv "$staged" "$incoming/toolchain"
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        mv "$dest" "$incoming/previous"
    fi
    if ! mv "$incoming/toolchain" "$dest"; then
        if [ -e "$incoming/previous" ] || [ -L "$incoming/previous" ]; then
            if ! mv "$incoming/previous" "$dest"; then
                trap - EXIT
                die "failed to activate $dest; previous toolchain retained at $incoming/previous"
            fi
        fi
        die "failed to activate $dest"
    fi

    # Symlink executables into ~/.psy/bin (skip stray files like LICENSE)
    mkdir -p "$PSY_HOME/bin"
    local b
    for b in psy-services psy-indexer; do
        if [ ! -e "$dest/bin/$b" ] && [ -L "$PSY_HOME/bin/$b" ]; then
            case $(readlink "$PSY_HOME/bin/$b") in
                "$PSY_HOME"/toolchains/psy-*/bin/"$b") rm "$PSY_HOME/bin/$b" ;;
            esac
        fi
    done
    for b in "$dest"/bin/*; do
        [ -f "$b" ] && [ -x "$b" ] || continue
        ln -sf "$b" "$PSY_HOME/bin/$(basename "$b")"
    done

    update_settings "$node_version" "$compiler_version" "$default_network"

    write_env_paths "$dest" "$default_network" "${PSYUP_RELEASE_URL_CONFIG:-}"

    say "installed PSY toolchain (node $node_version, compiler $compiler_version)"
)

install_toolchain() (
    local node_version=$1 compiler_version=$2 tmp
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/psyup-toolchain.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    stage_toolchain "$node_version" "$compiler_version" "$tmp"
    activate_toolchain "$node_version" "$compiler_version" "$tmp/toolchain"
)

# Rewrite managed lines in ~/.psy/env to point at files installed from the
# active toolchain.
write_env_paths() {
    local dest=$1
    local default_network=$2
    local config_url=${3:-}
    local std_path="$dest/lib/psy-std/std.psy"
    local rpc_config="$PSY_HOME/config.json"
    local env_file="$PSY_HOME/env"
    local fish_env_file="$PSY_HOME/env.fish"
    local have_rpc_config=0

    [ -f "$env_file" ] || return 0

    # Runtime config at ~/.psy/config.json is authoritative once present.
    # Do not overwrite it on install/update: a packaged copy can regress
    # network names/endpoints (e.g. reintroduce legacy 'staging').
    if [ ! -f "$rpc_config" ]; then
        local genesis_url="${config_url:-https://raw.githubusercontent.com/${PSY_GENESIS_REPO}/${PSY_GENESIS_BRANCH}/config.json}"
        if download_file "$genesis_url" "$rpc_config"; then
            say "fetched config.json from $PSY_GENESIS_REPO ($PSY_GENESIS_BRANCH)"
        else
            warn "failed to fetch config.json from $genesis_url"
            warn "  deploy will require --rpc-config or PSY_CONFIG_PATH"
        fi
    fi
    if [ -f "$rpc_config" ]; then
        validate_network_in_config "$rpc_config" "$default_network"
        set_config_default_network "$rpc_config" "$default_network"
        have_rpc_config=1
    fi

    local tmpf
    tmpf=$(mktemp)
    local quoted_std quoted_rpc
    quoted_std=$(shell_path_literal posix "$std_path")
    quoted_rpc=$(shell_path_literal posix "$rpc_config")
    # Passing literals via ENVIRON avoids awk interpreting backslashes a second time.
    PSYUP_STD_LITERAL="$quoted_std" PSYUP_RPC_LITERAL="$quoted_rpc" awk -v have_rpc="$have_rpc_config" '
        BEGIN { std = ENVIRON["PSYUP_STD_LITERAL"]; rpc = ENVIRON["PSYUP_RPC_LITERAL"] }
        /^# DARGO_STD_PATH=__PSYUP_MANAGED__/ { seen_std=1; print "export DARGO_STD_PATH=" std; next }
        /^export DARGO_STD_PATH=/ { seen_std=1; print "export DARGO_STD_PATH=" std; next }
        /^# PSY_CONFIG_PATH=__PSYUP_MANAGED__/ {
            seen_rpc=1
            if (have_rpc == 1) print "export PSY_CONFIG_PATH=" rpc
            else print
            next
        }
        /^export PSY_CONFIG_PATH=/ {
            seen_rpc=1
            if (have_rpc == 1) print "export PSY_CONFIG_PATH=" rpc
            else print
            next
        }
        { print }
        END {
            if (seen_std != 1) print "export DARGO_STD_PATH=" std
            if (have_rpc == 1 && seen_rpc != 1) print "export PSY_CONFIG_PATH=" rpc
        }
    ' "$env_file" > "$tmpf" && mv "$tmpf" "$env_file"

    say "DARGO_STD_PATH -> $std_path"
    if [ "$have_rpc_config" -eq 1 ]; then
        say "PSY_CONFIG_PATH -> $rpc_config"
    fi

    {
        printf '# psyup shell integration for fish.\n'
        printf 'set -gx PSY_HOME %s\n' "$(shell_path_literal fish "$PSY_HOME")"
        printf '%s\n' 'fish_add_path --path "$PSY_HOME/bin"'
        printf 'set -gx DARGO_STD_PATH %s\n' "$(shell_path_literal fish "$std_path")"
        if [ "$have_rpc_config" -eq 1 ]; then
            printf 'set -gx PSY_CONFIG_PATH %s\n' "$(shell_path_literal fish "$rpc_config")"
        fi
    } > "$fish_env_file"
}

update_settings() {
    local node_version=$1 compiler_version=$2 default_network=$3 settings="$PSY_HOME/settings.toml"
    local tmpf

    if [ ! -f "$settings" ]; then
        cat > "$settings" <<EOF
# psyup user settings
active_node = "$node_version"
active_compiler = "$compiler_version"
default_network = "$default_network"
EOF
        return 0
    fi

    tmpf=$(mktemp)
    awk -v nv="$node_version" -v cv="$compiler_version" -v n="$default_network" '
        /^active_node[[:space:]]*=/ {
            print "active_node = \"" nv "\""
            seen_node=1
            next
        }
        /^active_compiler[[:space:]]*=/ {
            print "active_compiler = \"" cv "\""
            seen_compiler=1
            next
        }
        /^active[[:space:]]*=/ {
            # migrate legacy single-version setting: replace or drop it
            if (seen_node != 1) {
                print "active_node = \"" nv "\""
                seen_node=1
            }
            next
        }
        /^default_network[[:space:]]*=/ {
            print "default_network = \"" n "\""
            seen_network=1
            next
        }
        { print }
        END {
            if (seen_node != 1) print "active_node = \"" nv "\""
            if (seen_compiler != 1) print "active_compiler = \"" cv "\""
            if (seen_network != 1) print "default_network = \"" n "\""
        }
    ' "$settings" > "$tmpf" && mv "$tmpf" "$settings"
}

set_config_default_network() {
    local config=$1 default_network=$2 tmpf
    tmpf=$(mktemp)
    awk -v n="$default_network" '
        function count_char(s, c,    i, total) {
            total = 0
            for (i = 1; i <= length(s); i++) {
                if (substr(s, i, 1) == c) total++
            }
            return total
        }
        function flush_prev() {
            if (prev != "") {
                print prev
                prev = ""
            }
        }
        /^[[:space:]]*"defaultNetwork"[[:space:]]*:/ {
            comma = ($0 ~ /,[[:space:]]*$/) ? "," : ""
            indent = $0
            sub(/"defaultNetwork".*$/, "", indent)
            flush_prev()
            print indent "\"defaultNetwork\": \"" n "\"" comma
            seen=1
            next
        }
        /^[[:space:]]*}[[:space:]]*$/ && seen != 1 && depth == 1 {
            if (prev != "" && prev !~ /,[[:space:]]*$/) prev = prev ","
            flush_prev()
            print "  \"defaultNetwork\": \"" n "\""
            seen=1
        }
        {
            flush_prev()
            prev = $0
            depth += count_char($0, "{") - count_char($0, "}")
        }
        END { flush_prev() }
    ' "$config" > "$tmpf" && mv "$tmpf" "$config"
}

resolve_versions() {
    NODE_VERSION=$(resolve_latest_version "$PSY_NODE_REPO") ||
        die "failed to resolve latest $PSY_NODE_REPO release; no toolchain was installed or replaced. Use psyup install <version> only if both official component archives and their checksums exist for that version and platform"
    if [ "$PSY_COMPILER_REPO" = "$PSY_NODE_REPO" ]; then
        COMPILER_VERSION=$NODE_VERSION
        return
    fi
    COMPILER_VERSION=$(resolve_latest_version "$PSY_COMPILER_REPO") ||
        die "failed to resolve latest $PSY_COMPILER_REPO release; no toolchain was installed or replaced. Use psyup install <version> only if both official component archives and their checksums exist for that version and platform"
}

cmd_install() {
    lock_toolchain_home
    local version='' arg
    for arg in "$@"; do
        case "$arg" in
            --with-services) PSYUP_INSTALL_SERVICES=1 ;;
            -*) die "unknown install option: $arg" ;;
            *) [ -z "$version" ] || die 'expected one version'; version=${arg#v} ;;
        esac
    done
    if [ -z "$version" ] || [ "$version" = "latest" ]; then
        resolve_versions
    else
        # Single argument pins both components to the same version.
        NODE_VERSION=$version
        COMPILER_VERSION=$version
    fi
    install_toolchain "$NODE_VERSION" "$COMPILER_VERSION"
}

check_update_version() {
    local component=$1 current=$2 latest=$3
    local stable_version='^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$'
    [[ "$latest" =~ $stable_version ]] ||
        die "latest $component release '$latest' is not a stable X.Y.Z version; use psyup install <version> to select a release explicitly"
    [ -n "$current" ] || return 0
    [[ "$current" =~ $stable_version ]] ||
        die "active $component version '$current' cannot be compared with '$latest'; use psyup install <version> to select a release explicitly"

    # Compare whole components without floating-point conversion or overflow.
    LC_ALL=C awk -v current="$current" -v latest="$latest" '
        BEGIN {
            split(current, installed, ".")
            split(latest, offered, ".")
            for (i = 1; i <= 3; i++) {
                if (length(installed[i]) != length(offered[i]))
                    exit (length(installed[i]) > length(offered[i]))
                if ("v" installed[i] != "v" offered[i])
                    exit ("v" installed[i] > "v" offered[i])
            }
        }
    ' || die "latest $component release '$latest' is older than active '$current'; use psyup install <version> to select a release explicitly"
}

cmd_update() {
    lock_toolchain_home
    resolve_versions
    local current_node current_compiler
    current_node=$(settings_get active_node)
    [ -n "$current_node" ] || current_node=$(settings_get active)
    current_compiler=$(settings_get active_compiler)
    [ -n "$current_compiler" ] || current_compiler="$current_node"
    check_update_version node "$current_node" "$NODE_VERSION"
    check_update_version compiler "$current_compiler" "$COMPILER_VERSION"
    if [ -L "$PSY_HOME/bin/psy-services" ]; then
        PSYUP_INSTALL_SERVICES=1
    fi
    # Checking dargo alone misses a partial install: project builds also need
    # the bundled standard library. Toolchain directories use the node version.
    if [ "$current_node" = "$NODE_VERSION" ] && [ "$current_compiler" = "$COMPILER_VERSION" ] &&
        { [ "${PSYUP_INSTALL_SERVICES:-0}" != 1 ] || { [ -x "$PSY_HOME/bin/psy-services" ] && [ -x "$PSY_HOME/bin/psy-indexer" ]; }; } &&
        [ -f "$PSY_HOME/toolchains/psy-${current_node}/lib/psy-std/std.psy" ] &&
        compiler_reports_version "$PSY_HOME/bin/dargo" "$COMPILER_VERSION"; then
        say "already up to date (node $current_node, compiler $current_compiler)"
        return 0
    fi
    say "updating node $current_node -> $NODE_VERSION, compiler $current_compiler -> $COMPILER_VERSION"
    install_toolchain "$NODE_VERSION" "$COMPILER_VERSION"
}

cmd_uninstall() {
    printf 'psyup: this will remove psyup binaries, libs, toolchains, templates, config, and settings under %s, but preserve %s/keystore. continue? [y/N] ' "$PSY_HOME" "$PSY_HOME"
    local reply
    read -r reply
    case "$reply" in
        y|Y|yes|YES) ;;
        *) say "aborted"; return 0 ;;
    esac

    lock_toolchain_home
    local preserved_keystore=0
    if [ -d "$PSY_HOME/keystore" ]; then
        preserved_keystore=1
    fi

    rm -rf \
        "$PSY_HOME/bin" \
        "$PSY_HOME/lib" \
        "$PSY_HOME/toolchains" \
        "$PSY_HOME/templates" \
        "$PSY_HOME/env" \
        "$PSY_HOME/env.fish" \
        "$PSY_HOME/config.json" \
        "$PSY_HOME/settings.toml"

    # Remove the root dir only if nothing preserved remains.
    if [ "$preserved_keystore" -ne 1 ]; then
        rmdir "$PSY_HOME" 2>/dev/null || true
        say "removed $PSY_HOME"
    else
        say "removed psyup files under $PSY_HOME"
        say "preserved keystore at $PSY_HOME/keystore"
    fi
    say "note: you may want to remove the PATH line added by install.sh from your shell rc/config"
}
