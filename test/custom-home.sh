#!/usr/bin/env bash
# Exercise the bootstrap + installed dispatcher without a network or user profile.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export FIXTURE_REPO="$repo" FIXTURE_RELEASE="$tmp/release"
PSYUP_FAKE_TOOLCHAIN_DIR="$FIXTURE_RELEASE" bash "$repo/packaging/make-fake-toolchain.sh" 0.9.9 >/dev/null
mkdir -p "$tmp/bin"
cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu
url= out=
while [ "$#" -gt 0 ]; do
    case "$1" in -o) shift; out=$1;; -w) shift;; https://*) url=$1;; esac
    shift
done
case "$url" in
    https://github.com/PsyProtocol/psyup/releases/latest) printf '302 %s' "${url%/latest}/tag/v0.9.9"; exit;;
    https://github.com/PsyProtocol/psyup/releases/download/v0.9.9/*) file="$FIXTURE_RELEASE/${url##*/}";;
    https://raw.githubusercontent.com/PsyProtocol/psyup/mainnet-beta/*) file="$FIXTURE_REPO/${url#*/mainnet-beta/}";;
    https://raw.githubusercontent.com/PsyProtocol/psy-genesis/mainnet-beta/config.json) file="$FIXTURE_RELEASE/config.json";;
    *) echo "unmapped fixture URL: $url" >&2; exit 2;;
esac
cp "$file" "$out"
SH
chmod +x "$tmp/bin/curl"
for shell in bash fish; do
    home="$tmp/$shell home"
    target="$home/Sam's \"Psy\" \$team tools"
    mkdir -p "$home"
    env -i PATH="$tmp/bin:/usr/bin:/bin" HOME="$home" PSY_HOME="$target" SHELL="/bin/$shell" \
        FIXTURE_REPO="$repo" FIXTURE_RELEASE="$FIXTURE_RELEASE" bash "$repo/install.sh" > "$tmp/$shell.log"
    [ ! -e "$home/.psy" ]
    if [ "$shell" = bash ]; then
        for sh in sh bash zsh; do
            command -v "$sh" >/dev/null || continue
            env -i PATH=/usr/bin:/bin HOME="$home" EXPECTED="$target" "$sh" -c '
                set -eu; . "$HOME/.profile"
                test "$PSY_HOME" = "$EXPECTED"
                test "$(command -v psyup)" = "$EXPECTED/bin/psyup"
                test "$PSY_CONFIG_PATH" = "$EXPECTED/config.json"
                test -f "$DARGO_STD_PATH"
                psyup version
            '
        done
    else
        fish_config="$home/.config/fish/config.fish"
        line=$(grep '^source ' "$fish_config")
        case "$line" in *'/.psy/env.fish'*) echo "fish still sources the default path" >&2; exit 1;; esac
        grep -Fq -- "$line" "$tmp/fish.log"
        if command -v fish >/dev/null; then
            env -i HOME="$home" PATH=/usr/bin:/bin EXPECTED="$target" "$(command -v fish)" -c '
                test "$PSY_HOME" = "$EXPECTED"; and test (command -s psyup) = "$EXPECTED/bin/psyup"; and test "$PSY_CONFIG_PATH" = "$EXPECTED/config.json"; and test -f "$DARGO_STD_PATH"; and psyup version
            '
        else
            echo "SKIP native fish: not installed; inspected generated profile and bootstrap hint"
        fi
    fi
done
# zsh reads startup files from the exported ZDOTDIR, not necessarily HOME.
if command -v zsh >/dev/null; then
    for kind in existing new; do
        home="$tmp/zsh-$kind home"
        dotdir="$home/shell preferences/zsh"
        mkdir -p "$home"
        printf '# inactive profile\n' > "$home/.zshenv"
        if [ "$kind" = existing ]; then
            mkdir -p "$dotdir"
            printf 'export PREVIOUS_PROFILE=preserved\n' > "$dotdir/.zshenv"
        fi
        env -i PATH="$tmp/bin:/usr/bin:/bin" HOME="$home" SHELL="$(command -v zsh)" \
            ZDOTDIR="$dotdir" FIXTURE_REPO="$repo" FIXTURE_RELEASE="$FIXTURE_RELEASE" \
            bash "$repo/install.sh" > "$tmp/zsh-$kind.log"
        env -i PATH=/usr/bin:/bin HOME="$home" ZDOTDIR="$dotdir" KIND="$kind" "$(command -v zsh)" -lc '
            set -eu
            test "$(command -v psyup)" = "$HOME/.psy/bin/psyup"
            test -f "$DARGO_STD_PATH"
            if [ "$KIND" = existing ]; then test "$PREVIOUS_PROFILE" = preserved; fi
            psyup version
        '
        test "$(cat "$home/.zshenv")" = '# inactive profile'
    done
fi
echo 'OK: isolated custom-home bootstrap'
