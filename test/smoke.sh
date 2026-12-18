#!/usr/bin/env bash
# Smoke test for psyup. Verifies dispatcher wiring against fake psyc / psy-cli
# stubs and a local boilerplate tarball — no network, no real toolchain.
set -eu

export SHELL=/bin/bash
original_path=$PATH
repo_root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export PSY_HOME="$work/.psy"
export PATH="$work/bin:$PATH"
unset DARGO_STD_PATH PSY_CONFIG_PATH
mkdir -p "$work/bin" "$PSY_HOME"

# 1. dispatcher loads
"$repo_root/psyup" version | grep -q '^psyup '

# 2. help works without ~/.psy
"$repo_root/psyup" help | grep -q 'psyup <command>'

# Runtime commands fail early with an actionable source instruction when the
# install environment exists but has not been loaded into the current shell.
: > "$PSY_HOME/env"
env_out=$(PATH="/usr/bin:/bin" PSY_HOME="$PSY_HOME" PSYUP_LIB="$repo_root/lib" \
    "$repo_root/psyup" claim 2>&1) || true
echo "$env_out" | grep -Fq ". \"$PSY_HOME/env\"" \
    || { echo "FAIL: missing actionable shell-env error"; echo "$env_out"; exit 1; }

# A trailing slash on the PATH entry is equivalent and must not trigger the
# environment-not-loaded diagnostic.
mkdir -p "$PSY_HOME/bin"
env_out=$(PATH="$PSY_HOME/bin/:/usr/bin:/bin" PSY_HOME="$PSY_HOME" PSYUP_LIB="$repo_root/lib" \
    "$repo_root/psyup" claim 2>&1) || true
if echo "$env_out" | grep -q 'environment is not loaded'; then
    echo "FAIL: trailing slash in PSY_HOME/bin caused a false env warning"; echo "$env_out"; exit 1
fi
rm -rf "$PSY_HOME/bin"
rm -f "$PSY_HOME/env"

# Every command library loaded by the dispatcher must be fetched by install.sh.
for f in cmd_install.sh cmd_new.sh cmd_build.sh cmd_deploy.sh cmd_claim_reward.sh cmd_init.sh cmd_worker.sh; do
    grep -q "$f" "$repo_root/install.sh" \
        || { echo "FAIL: install.sh does not fetch dispatcher library $f"; exit 1; }
done

# 3. install fake toolchain that the dispatcher can find (bin/ + lib/psy-std/)
mkdir -p "$PSY_HOME/toolchains/psy-0.0.0/bin" \
         "$PSY_HOME/toolchains/psy-0.0.0/lib/psy-std"
cat > "$PSY_HOME/toolchains/psy-0.0.0/bin/dargo" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "compile" ]; then
    [ "${PSYUP_TEST_COMPILE_FAIL:-0}" != 1 ] || exit 4
    mkdir -p build target && : > build/main.psyc
    package=$(awk -F'"' '/^name[[:space:]]*=/ {print $2; exit}' Dargo.toml)
    printf '{"fixture":"compiled"}\n' > "target/$package.json"
    echo "dargo: built build/main.psyc DARGO_STD_PATH=${DARGO_STD_PATH:-unset} args=$*"
    exit 0
fi
if [ "$1" = "generate-abi" ]; then
    contract="" abiname=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -c|--contract-name) shift; contract=${1:-} ;;
            -c=*|--contract-name=*) contract=${1#*=} ;;
            --abi-name) shift; abiname=${1:-} ;;
            --abi-name=*) abiname=${1#*=} ;;
        esac
        shift || true
    done
    # Real dargo writes target/<abi-name>.abi.json (abi-name defaults to the
    # contract type). Mimic that so build output remains covered independently
    # from deploy; current psy_user_cli reads ABI from the compilation artifact.
    out="${abiname:-$contract}"
    mkdir -p target && : > "target/${out}.abi.json"
    echo "dargo: generated ABI target/${out}.abi.json args=generate-abi -c $contract --abi-name $out"
    exit 0
fi
echo "dargo 0.0.0"
EOF
cat > "$PSY_HOME/toolchains/psy-0.0.0/bin/psy_user_cli" <<'EOF'
#!/usr/bin/env bash

# Top-level --help advertises structured-result support.
if [ "$1" = "--help" ] || [ "$1" = "-h" ]; then
    echo "Usage: psy_user_cli [OPTIONS] <COMMAND>"
    [ -z "${PSY_USER_CLI_NO_RESULT_FILE_HELP:-}" ] && echo "      --result-file <RESULT_FILE>"
    echo "Commands: deploy-contract, wallet, get-user-id, register-user, claim-rewards"
    exit 0
fi

# Pull the global --result-file <path> out of argv so it isn't echoed back.
result_file=""
new=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --result-file) shift; result_file=${1:-} ;;
        --result-file=*) result_file=${1#--result-file=} ;;
        *) new+=("$1") ;;
    esac
    shift || true
done
set -- "${new[@]}"

[ -z "${PSY_USER_CLI_CALL_LOG:-}" ] || printf '%s\n' "$*" >> "$PSY_USER_CLI_CALL_LOG"

echo "psy_user_cli invoked: $* PSY_CONFIG_PATH=${PSY_CONFIG_PATH:-unset} PRIVATE_KEY_ENV=${PRIVATE_KEY:-unset}"

# Write the structured result (--result-file), unless the caller asked us to
# simulate a toolchain that doesn't write one (protocol-error test).
if [ -n "$result_file" ] && [ -z "${PSY_USER_CLI_NO_RESULT:-}" ]; then
    case "$1" in
        deploy-contract)
            printf '{"contract_id":null,"tx_hash":"44684652986c3dc870aa15812544b2b1701a0c16cc2b97281ae6cc9aa4b729de","network":"test","status":"submitted"}\n' > "$result_file" ;;
        wallet)
            if [ "$2" = "create" ] && [ -n "${PSY_USER_CLI_CREATE_HASH:-}" ]; then
                printf '{"public_key_hash":"%s"}\n' "$PSY_USER_CLI_CREATE_HASH" > "$result_file"
                exit 0
            fi
            printf '{"public_key_hash":"0d47fda4480f045506b085ba6921fc86d8cc6feb1b533292db4b1a3af8f89eab","keystore_path":null}\n' > "$result_file" ;;
        get-user-id)
            printf '{"public_key_hash":"0d47fda4480f045506b085ba6921fc86d8cc6feb1b533292db4b1a3af8f89eab","user_id":%s,"status":"%s"}\n' \
                "${PSY_USER_CLI_USER_ID:-42}" "${PSY_USER_CLI_REG_STATUS:-registered}" > "$result_file" ;;
        register-user)
            printf '{"public_key_hash":"0d47fda4480f045506b085ba6921fc86d8cc6feb1b533292db4b1a3af8f89eab","user_id":%s,"transaction_hash":"abc","status":"%s"}\n' \
                "${PSY_USER_CLI_USER_ID:-42}" "${PSY_USER_CLI_REGISTER_STATUS:-${PSY_USER_CLI_REG_STATUS:-registered}}" > "$result_file" ;;
        claim-rewards)
            if [ -n "${PSY_CLAIM_RESULT:-}" ]; then
                printf '%s\n' "$PSY_CLAIM_RESULT" > "$result_file"
            else
                printf '{"status":"%s","transaction_hash":%s,"chain_id":11155111}\n' \
                    "${PSY_CLAIM_STATUS:-confirmed}" "${PSY_CLAIM_HASH:-\"0x0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\"}" > "$result_file"
            fi
            ;;
    esac
fi
exit 0
EOF
# The other four binaries just exist to verify install symlinks them all.
for b in psy_worker_cli psy_node_cli psy_dev_cli psy_relayer_cli; do
    printf '#!/usr/bin/env bash\necho "%s stub"\n' "$b" \
        > "$PSY_HOME/toolchains/psy-0.0.0/bin/$b"
done
echo "// fake std" > "$PSY_HOME/toolchains/psy-0.0.0/lib/psy-std/std.psy"
chmod +x "$PSY_HOME/toolchains/psy-0.0.0/bin/"*

mkdir -p "$PSY_HOME/bin"
for b in dargo psy_user_cli psy_worker_cli psy_node_cli psy_dev_cli psy_relayer_cli; do
    ln -sf "$PSY_HOME/toolchains/psy-0.0.0/bin/$b" "$PSY_HOME/bin/$b"
done
# Isolate PATH so the smoke test doesn't pick up real `dargo` from cargo bin.
export PATH="$PSY_HOME/bin:/usr/bin:/bin"

cat > "$PSY_HOME/settings.toml" <<EOF
active_node = "0.0.0"
active_compiler = "0.0.0"
default_network = "localhost"
EOF
echo '{}' > "$PSY_HOME/config.json"

# 4. build a local fake multi-template tarball (mirrors PsyProtocol/psy-template
#    layout: top-level dirs are templates), serve via file:// URL.
boiler="$work/boiler/psy-template-main"
mkdir -p "$boiler/dapp/contract/src" "$boiler/contract/src"

# dapp/ template — has both package.json and contract/Dargo.toml
cat > "$boiler/dapp/package.json" <<'EOF'
{ "name": "psy-dapp-template", "version": "0.1.0" }
EOF
cat > "$boiler/dapp/contract/Dargo.toml" <<'EOF'
[package]
name = "token"
type = "bin"
EOF
cat > "$boiler/dapp/contract/src/main.psy" <<'EOF'
use std::prelude::*;

#[contract]
#[derive(Storage)]
pub struct PsyTokenContract {
    pub balance: Felt,
}
EOF

# contract/ template — contract-only
cat > "$boiler/contract/Dargo.toml" <<'EOF'
[package]
name = "hello"
type = "bin"
EOF
echo "// hello psy" > "$boiler/contract/src/main.psy"

( cd "$work/boiler" && tar -czf "$work/boiler.tar.gz" psy-template-main )

# 5a. URL + #subdir extracts only the requested template
cd "$work"
"$repo_root/psyup" new demo --template "file://$work/boiler.tar.gz#dapp"

[ -f demo/package.json ]              || { echo "FAIL: demo/package.json missing"; exit 1; }
[ -f demo/contract/Dargo.toml ]       || { echo "FAIL: demo/contract/Dargo.toml missing"; exit 1; }
[ ! -e demo/contract/src/main.psy ]   && { echo "FAIL: contract sources missing"; exit 1; }
# The other template (contract/) should NOT have come along.
[ ! -d demo/contract/src ] && { echo "FAIL: nested contract dir missing"; exit 1; }
[ ! -f demo/Dargo.toml ]   || { echo "FAIL: extracted the wrong template (got contract/, want dapp/)"; exit 1; }

grep -q '"name": "demo"' demo/package.json \
    || { echo "FAIL: package.json name not rewritten"; cat demo/package.json; exit 1; }
grep -q 'name = "demo"' demo/contract/Dargo.toml \
    || { echo "FAIL: contract/Dargo.toml name not rewritten"; cat demo/contract/Dargo.toml; exit 1; }

# 5b. URL with no subdir → whole archive copied (legacy single-template behavior)
"$repo_root/psyup" new demo2 --template "file://$work/boiler.tar.gz"
[ -d demo2/dapp ] && [ -d demo2/contract ] \
    || { echo "FAIL: bare URL should copy the whole archive"; ls demo2; exit 1; }

# 5c. #contract picks the other subdir
"$repo_root/psyup" new demo3 --template "file://$work/boiler.tar.gz#contract"
[ -f demo3/Dargo.toml ] || { echo "FAIL: #contract should yield a flat contract project"; exit 1; }
grep -q 'name = "demo3"' demo3/Dargo.toml \
    || { echo "FAIL: top-level Dargo.toml name not rewritten"; exit 1; }

# 5d. project names with `-` are sanitized to `_` for Dargo.toml (dargo
#     rejects '-' in CrateName), but kept as-is in package.json (npm allows it).
"$repo_root/psyup" new my-app --template "file://$work/boiler.tar.gz#dapp"
grep -q 'name = "my_app"' my-app/contract/Dargo.toml \
    || { echo "FAIL: hyphen not sanitized in Dargo.toml"; cat my-app/contract/Dargo.toml; exit 1; }
grep -q '"name": "my-app"' my-app/package.json \
    || { echo "FAIL: hyphen should be preserved in package.json"; cat my-app/package.json; exit 1; }

# 6. build — also asserts DARGO_STD_PATH gets auto-exported and
#    --contract-name is auto-detected from #[contract] in main.psy.
cd "$work/demo/contract"
build_out=$("$repo_root/psyup" build)
echo "$build_out" | grep -q 'dargo: built'
echo "$build_out" | grep -q "DARGO_STD_PATH=$PSY_HOME/toolchains/psy-0.0.0/lib/psy-std/std.psy" \
    || { echo "FAIL: DARGO_STD_PATH not exported by cmd_build"; echo "$build_out"; exit 1; }
echo "$build_out" | grep -q 'detected contract: PsyTokenContractRef' \
    || { echo "FAIL: auto-detect of --contract-name"; echo "$build_out"; exit 1; }
echo "$build_out" | grep -q -- '--contract-name=PsyTokenContractRef' \
    || { echo "FAIL: --contract-name not passed to dargo"; echo "$build_out"; exit 1; }
echo "$build_out" | grep -q 'dargo: generated ABI target/demo.abi.json' \
    || { echo "FAIL: ABI generation did not run"; echo "$build_out"; exit 1; }
[ -f build/main.psyc ] || { echo "FAIL: build artifact missing"; exit 1; }
[ -f target/demo.abi.json ] || { echo "FAIL: ABI artifact missing"; exit 1; }

# 6b. user-supplied --contract-name overrides auto-detection
override_out=$("$repo_root/psyup" build --contract-name=CustomRef)
echo "$override_out" | grep -q -- '--contract-name=CustomRef' \
    || { echo "FAIL: user override of --contract-name"; echo "$override_out"; exit 1; }
echo "$override_out" | grep -q 'dargo: generated ABI target/demo.abi.json' \
    || { echo "FAIL: ABI generation did not use package ABI name"; echo "$override_out"; exit 1; }
if echo "$override_out" | grep -q 'detected contract:'; then
    echo "FAIL: should not auto-detect when user passed --contract-name"; exit 1
fi

# 7a. deploy passes through to psy_user_cli with user-supplied args.
# No keystore present here, so identity comes from PRIVATE_KEY env (see 7h for
# the keystore path); the forwarded artifact contains both circuits and ABI.
out=$(PRIVATE_KEY=0xdead "$repo_root/psyup" deploy --contract-path build/main.psyc 2>&1)
echo "$out" | grep -q 'psy_user_cli invoked: deploy-contract --is-deploy' \
    || { echo "FAIL: deploy didn't invoke psy_user_cli correctly"; echo "$out"; exit 1; }
echo "$out" | grep -q "PSY_CONFIG_PATH=$PSY_HOME/config.json" \
    || { echo "FAIL: deploy didn't export PSY_CONFIG_PATH"; echo "$out"; exit 1; }
echo "$out" | grep -q -- "--contract-path build/main.psyc" \
    || { echo "FAIL: --contract-path passthrough lost"; exit 1; }
if echo "$out" | grep -q -- "--abi-path"; then
    echo "FAIL: deploy must not pass removed --abi-path option"; echo "$out"; exit 1
fi

# 7b. auto-fill --contract-path from target/<pkg>.json; PRIVATE_KEY just env-forwarded
mkdir -p target
echo '{}' > target/token.json
echo '{}' > target/token.abi.json
cat > Dargo.toml <<'EOF'
[package]
name = "token"
type = "bin"
EOF
# Auto selection requires a successful build of this exact package/source set.
"$repo_root/psyup" build >/dev/null
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" deploy 2>&1)
echo "$out" | grep -F -q "selection-kind=automatic source=target/token.json" \
    || { echo "FAIL: automatic selection did not name target/token.json"; echo "$out"; exit 1; }
selected_digest=$(printf '%s\n' "$out" | sed -n 's/.*selection-kind=automatic source=target\/token.json digest=\([0-9a-f][0-9a-f]*\).*/\1/p' | head -1)
actual_digest=$(shasum -a 256 target/token.json | awk '{print $1}')
[ -n "$selected_digest" ] && [ "$selected_digest" = "$actual_digest" ] \
    || { echo "FAIL: automatic selection digest does not match target/token.json"; echo "$out"; exit 1; }
cli_path=$(printf '%s\n' "$out" | sed -n 's/.*psy_user_cli invoked:.*--contract-path \([^ ]*\).*/\1/p' | head -1)
[ -n "$cli_path" ] && [ "$cli_path" != "target/token.json" ] \
    || { echo "FAIL: automatic deploy passed the live artifact path to the CLI"; echo "$out"; exit 1; }
if echo "$out" | grep -q -- "--abi-path"; then
    echo "FAIL: deploy must use ABI embedded in target/token.json"; echo "$out"; exit 1
fi
# PRIVATE_KEY is read natively by psy_user_cli via clap env — psyup should NOT
# rewrite it into a --private-key flag.
if echo "$out" | grep -q -- "--private-key"; then
    echo "FAIL: psyup should leave PRIVATE_KEY env alone, not synthesize --private-key"; exit 1
fi

# A plain build failure leaves the prior JSON on disk, but does not authorize
# default selection of it. Explicit selection is unchanged; a fresh successful
# build restores automatic selection. The fake CLI never sends a transaction.
if PSYUP_TEST_COMPILE_FAIL=1 "$repo_root/psyup" build >/dev/null 2>&1; then
    echo "FAIL: compiler error was swallowed"; exit 1
fi
[ -f target/token.json ] && [ ! -e .psy-build-manifest ] \
    || { echo "FAIL: failed build did not revoke the prior certificate"; exit 1; }
: > "$work/failed-build-cli.log"
if stale_out=$(PSY_USER_CLI_CALL_LOG="$work/failed-build-cli.log" PRIVATE_KEY=fixture "$repo_root/psyup" deploy 2>&1); then
    echo "FAIL: automatic selection accepted an earlier build"; exit 1
fi
echo "$stale_out" | grep -Fq 'automatic deploy blocked' && [ ! -s "$work/failed-build-cli.log" ] \
    || { echo "FAIL: stale selection reached the fake deploy CLI"; exit 1; }
explicit_out=$(PRIVATE_KEY=fixture "$repo_root/psyup" deploy --contract-path=target/token.json 2>&1)
echo "$explicit_out" | grep -Fq 'selection-kind=explicit source=target/token.json' \
    || { echo "FAIL: explicit artifact selection changed"; exit 1; }
"$repo_root/psyup" build >/dev/null
# 7c. user-supplied --contract-path overrides auto-fill
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" deploy --contract-path other.json 2>&1)
echo "$out" | grep -q -- "--contract-path other.json" \
    || { echo "FAIL: user-supplied --contract-path lost"; exit 1; }
if echo "$out" | grep -q "using --contract-path=target/token.json"; then
    echo "FAIL: should not auto-fill --contract-path when user passes it"; exit 1
fi

# 7d. successful deploy reads tx_hash from the result file and writes .psy-deploy
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" deploy 2>&1)
echo "$out" | grep -q '✓ contract_uuid: 44684652986c3dc870aa15812544b2b1701a0c16cc2b97281ae6cc9aa4b729de' \
    || { echo "FAIL: contract_uuid not extracted"; echo "$out"; exit 1; }
[ -f .psy-deploy ] || { echo "FAIL: .psy-deploy not written"; exit 1; }
grep -q '"contract_uuid":"44684652986c3dc870aa15812544b2b1701a0c16cc2b97281ae6cc9aa4b729de"' .psy-deploy \
    || { echo "FAIL: .psy-deploy content wrong"; cat .psy-deploy; exit 1; }
rm -f .psy-deploy

# 7e. missing artifact errors out (no target/, no <pkg>.json, no build/<pkg>.json)
rm -rf target build
rm -f token.json
if "$repo_root/psyup" deploy 2>/dev/null; then
    echo "FAIL: deploy should error when no compiled artifact exists"
    exit 1
fi

# 7f. old psy_user_cli without --result-file support → explicit upgrade error,
#     not a silent fallback to log scraping. (deploy is expected to fail here,
#     so neutralize set -e around the capture.)
out=$(PSY_USER_CLI_NO_RESULT_FILE_HELP=1 PRIVATE_KEY=0xbeef "$repo_root/psyup" deploy --contract-path other.json 2>&1) || true
echo "$out" | grep -q "too old (no --result-file support)" \
    || { echo "FAIL: missing upgrade error for old psy_user_cli"; echo "$out"; exit 1; }

# 7g. psy_user_cli exits 0 but writes no result file → protocol-incompatible error.
out=$(PSY_USER_CLI_NO_RESULT=1 PRIVATE_KEY=0xbeef "$repo_root/psyup" deploy --contract-path other.json 2>&1) || true
echo "$out" | grep -q "protocol incompatible" \
    || { echo "FAIL: missing protocol-incompatible error"; echo "$out"; exit 1; }

# 7h. KEYSTORE_PATH takes priority over PRIVATE_KEY: deploy forwards
#     --keystore-path (password via WALLET_PASSWORD env) and hides PRIVATE_KEY.
mkdir -p "$PSY_HOME/keystore"
: > "$PSY_HOME/keystore/default"
out=$(KEYSTORE_PATH="$PSY_HOME/keystore/default" PRIVATE_KEY=0xbeef WALLET_PASSWORD=pass \
    "$repo_root/psyup" deploy --contract-path other.json 2>&1)
echo "$out" | grep -q 'using keystore:' \
    || { echo "FAIL: deploy should report keystore use"; echo "$out"; exit 1; }
echo "$out" | grep -q -- "--keystore-path" \
    || { echo "FAIL: deploy should forward --keystore-path when keystore present"; echo "$out"; exit 1; }
if echo "$out" | grep -q -- "--private-key"; then
    echo "FAIL: deploy must not forward --private-key in keystore mode"; echo "$out"; exit 1
fi
echo "$out" | grep -q -- "PRIVATE_KEY_ENV=unset" \
    || { echo "FAIL: deploy must hide PRIVATE_KEY env in keystore mode"; echo "$out"; exit 1; }

# A file at the conventional path alone must not select keystore mode.
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" deploy --contract-path other.json 2>&1)
echo "$out" | grep -q 'using PRIVATE_KEY for identity' \
    || { echo "FAIL: deploy should use PRIVATE_KEY when KEYSTORE_PATH is unset"; echo "$out"; exit 1; }
rm -rf "$PSY_HOME/keystore"

# Native claim help works before credentials or result-file compatibility.
for help_flag in --help -h; do
    out=$(PSY_CONFIG_PATH= KEYSTORE_PATH= PRIVATE_KEY= WALLET_PASSWORD= \
        PSY_USER_CLI_NO_RESULT_FILE_HELP=1 "$repo_root/psyup" claim "$help_flag" 2>&1)
    echo "$out" | grep -Fq -- "psy_user_cli invoked: claim-rewards $help_flag" \
        || { echo "FAIL: claim help must run before wallet and result-file checks"; echo "$out"; exit 1; }
done
if out=$(KEYSTORE_PATH= PRIVATE_KEY= WALLET_PASSWORD= "$repo_root/psyup" claim -- --help 2>&1); then
    echo "FAIL: claim accepted a positional --help as a help flag"; echo "$out"; exit 1
fi
echo "$out" | grep -Fq 'no wallet configured'

# 7i. claim auto-fills --jobs-file from ./worker.backup and reads
#     the L1 result from the result file.
: > worker.backup
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" claim 2>&1)
echo "$out" | grep -q 'psy_user_cli invoked: claim-rewards' \
    || { echo "FAIL: claim didn't invoke psy_user_cli correctly"; echo "$out"; exit 1; }
echo "$out" | grep -q -- "--jobs-file ./worker.backup" \
    || { echo "FAIL: claim didn't auto-fill --jobs-file"; echo "$out"; exit 1; }
echo "$out" | grep -q '✓ status: confirmed' \
    || { echo "FAIL: claim status not extracted"; echo "$out"; exit 1; }
echo "$out" | grep -q '✓ transaction_hash: 0x0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef' \
    || { echo "FAIL: claim transaction_hash not extracted"; echo "$out"; exit 1; }
echo "$out" | grep -q '✓ chain_id: 11155111' \
    || { echo "FAIL: claim chain_id not extracted"; echo "$out"; exit 1; }
out=$(PRIVATE_KEY=0xbeef PSY_CLAIM_STATUS=proof_only PSY_CLAIM_HASH=null "$repo_root/psyup" claim 2>&1)
echo "$out" | grep -q 'No L1 payout was confirmed' \
    || { echo "FAIL: proof_only outcome not explained"; echo "$out"; exit 1; }
if echo "$out" | grep -q 'transaction_hash:'; then
    echo "FAIL: null transaction hash displayed"; echo "$out"; exit 1
fi
for result in '{}' '{"status":"new_status"}' '{"status":"confirmed","transaction_hash":null}' \
    '{"status":"confirmed","transaction_hash":"invalid"}' \
    '{"status":"proof_only","transaction_hash":"0x0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"}' \
    'not-json'; do
    if out=$(PRIVATE_KEY=0xbeef PSY_CLAIM_RESULT="$result" "$repo_root/psyup" claim 2>&1); then
        echo "FAIL: claim accepted incompatible L1 result: $result"; echo "$out"; exit 1
    fi
    echo "$out" | grep -q 'toolchain output protocol incompatible' \
        || { echo "FAIL: missing actionable claim result diagnostic"; echo "$out"; exit 1; }
    if echo "$out" | grep -q '✓ status:'; then
        echo "FAIL: claim reported a valid status for an incompatible result"; echo "$out"; exit 1
    fi
done
for status in already_claimed not_found; do
    out=$(PRIVATE_KEY=0xbeef PSY_CLAIM_STATUS="$status" PSY_CLAIM_HASH=null "$repo_root/psyup" claim 2>&1)
    echo "$out" | grep -q "✓ status: $status" \
        || { echo "FAIL: claim didn't report $status"; echo "$out"; exit 1; }
    echo "$out" | grep -q 'No L1 payout was confirmed' \
        || { echo "FAIL: $status didn't explain payout result"; echo "$out"; exit 1; }
done
rm -f worker.backup

# 7j. A missing default backup is not passed to claim-rewards.
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" claim 2>&1)
if echo "$out" | grep -q -- "--jobs-file"; then
    echo "FAIL: claim should not auto-fill a missing jobs file"; echo "$out"; exit 1
fi

# 7j2. user-supplied --jobs-file overrides auto-fill.
: > worker.backup
out=$(PRIVATE_KEY=0xbeef "$repo_root/psyup" claim --jobs-file custom.json 2>&1)
echo "$out" | grep -q -- "--jobs-file custom.json" \
    || { echo "FAIL: user-supplied --jobs-file lost"; echo "$out"; exit 1; }
if echo "$out" | grep -q -- "--jobs-file ./worker.backup"; then
    echo "FAIL: claim should not auto-fill --jobs-file when user passes it"; echo "$out"; exit 1
fi
rm -f worker.backup

# 7k. KEYSTORE_PATH takes priority over PRIVATE_KEY for claim: forwards
#     --keystore-path and hides the PRIVATE_KEY environment variable.
mkdir -p "$PSY_HOME/keystore"
: > "$PSY_HOME/keystore/default"
out=$(KEYSTORE_PATH="$PSY_HOME/keystore/default" PRIVATE_KEY=0xbeef WALLET_PASSWORD=pass \
    "$repo_root/psyup" claim --jobs-file other.json 2>&1)
echo "$out" | grep -q 'using keystore:' \
    || { echo "FAIL: claim should report keystore use"; echo "$out"; exit 1; }
echo "$out" | grep -q -- "--keystore-path" \
    || { echo "FAIL: claim should forward --keystore-path when keystore present"; echo "$out"; exit 1; }
if echo "$out" | grep -q -- "--private-key"; then
    echo "FAIL: claim must not forward --private-key in keystore mode"; echo "$out"; exit 1
fi
echo "$out" | grep -q -- "PRIVATE_KEY_ENV=unset" \
    || { echo "FAIL: claim must hide PRIVATE_KEY env in keystore mode"; echo "$out"; exit 1; }
rm -rf "$PSY_HOME/keystore"

# 8. build error when no manifest
cd "$work"
if "$repo_root/psyup" build 2>/dev/null; then
    echo "FAIL: build should error without Dargo.toml"
    exit 1
fi

# 9. Full `psyup install` flow against fake release tarballs in tmp.
echo "--- section 9: install via dist/ tarballs ---"
fake_release="$work/fake-release"
PSYUP_INSTALL_SERVICES=1 PSYUP_FAKE_TOOLCHAIN_DIR="$fake_release" bash "$repo_root/packaging/make-fake-toolchain.sh" 0.9.9 >/dev/null
[ -f "$fake_release/SHA256SUMS" ] || { echo "FAIL: make-fake-toolchain.sh did not produce SHA256SUMS"; exit 1; }

# Use a fresh PSY_HOME so we exercise install from a clean slate.
install_home="$work/.psy-install"
rm -rf "$install_home"
# Note: deliberately no $install_home/lib — the dispatcher falls back to
# repo lib/ when PSY_HOME/lib doesn't exist, which is what we want here.
mkdir -p "$install_home/bin" "$install_home/toolchains"

# Seed env + settings.toml as install.sh would have done.
cat > "$install_home/env" <<'EOF'
export PATH="$HOME/.psy/bin:$PATH"
# DARGO_STD_PATH=__PSYUP_MANAGED__
EOF
cat > "$install_home/settings.toml" <<EOF
active = ""
default_network = "localhost"
EOF
# legacy single-`active` setting: install must migrate it to active_node/compiler

PSY_HOME="$install_home" \
PSYUP_DEFAULT_NETWORK="testnet" \
PSYUP_RELEASE_URL_NODE="file://$fake_release" \
PSYUP_RELEASE_URL_COMPILER="file://$fake_release" \
PSYUP_RELEASE_URL_CONFIG="file://$fake_release/config.json" \
    "$repo_root/psyup" install 0.9.9

# Verify the install landed:
[ -d "$install_home/toolchains/psy-0.9.9/bin" ] \
    || { echo "FAIL: toolchain bin/ not extracted"; ls -R "$install_home" 2>&1 | head; exit 1; }
[ -x "$install_home/toolchains/psy-0.9.9/bin/dargo" ] \
    || { echo "FAIL: dargo stub not present / not executable"; exit 1; }
[ -f "$install_home/toolchains/psy-0.9.9/lib/psy-std/std.psy" ] \
    || { echo "FAIL: psy-std not bundled"; exit 1; }
[ -f "$install_home/config.json" ] \
    || { echo "FAIL: config.json not installed into PSY_HOME"; exit 1; }
for b in dargo psy_user_cli psy_worker_cli psy_node_cli psy_dev_cli psy_relayer_cli; do
    [ -L "$install_home/bin/$b" ] || { echo "FAIL: $b not symlinked into ~/.psy/bin"; exit 1; }
done

# Sanity: an installed stub responds.
"$install_home/bin/dargo" --version | grep -q '0.9.9' \
    || { echo "FAIL: installed dargo stub didn't report 0.9.9"; exit 1; }

# settings.toml should now have active_node = active_compiler = "0.9.9"
grep -q 'active_node = "0.9.9"' "$install_home/settings.toml" \
    || { echo "FAIL: settings.toml active_node not updated"; cat "$install_home/settings.toml"; exit 1; }
grep -q 'active_compiler = "0.9.9"' "$install_home/settings.toml" \
    || { echo "FAIL: settings.toml active_compiler not updated"; cat "$install_home/settings.toml"; exit 1; }
grep -q 'default_network = "testnet"' "$install_home/settings.toml" \
    || { echo "FAIL: settings.toml default_network not updated"; cat "$install_home/settings.toml"; exit 1; }
if grep -q 'rpc_config' "$install_home/settings.toml"; then
    echo "FAIL: settings.toml should not contain rpc_config"; cat "$install_home/settings.toml"; exit 1
fi
grep -q '"defaultNetwork": "testnet"' "$install_home/config.json" \
    || { echo "FAIL: config.json defaultNetwork not updated"; cat "$install_home/config.json"; exit 1; }

# env file should have DARGO_STD_PATH pointing at the installed std
grep -q "DARGO_STD_PATH=.*psy-0.9.9/lib/psy-std/std.psy" "$install_home/env" \
    || { echo "FAIL: ~/.psy/env DARGO_STD_PATH not rewritten"; cat "$install_home/env"; exit 1; }
grep -q "PSY_CONFIG_PATH=\"$install_home/config.json\"" "$install_home/env" \
    || { echo "FAIL: ~/.psy/env PSY_CONFIG_PATH not rewritten"; cat "$install_home/env"; exit 1; }
grep -q "DARGO_STD_PATH \"$install_home/toolchains/psy-0.9.9/lib/psy-std/std.psy\"" "$install_home/env.fish" \
    || { echo "FAIL: ~/.psy/env.fish DARGO_STD_PATH not rewritten"; cat "$install_home/env.fish"; exit 1; }
grep -q "PSY_CONFIG_PATH \"$install_home/config.json\"" "$install_home/env.fish" \
    || { echo "FAIL: ~/.psy/env.fish PSY_CONFIG_PATH not rewritten"; cat "$install_home/env.fish"; exit 1; }

(
    export PSY_HOME="$install_home" PSYUP_RELEASE_URL_NODE="file://$fake_release"
    export PSYUP_RELEASE_URL_COMPILER="file://$fake_release" PSYUP_RELEASE_URL_SERVICES="file://$fake_release"
    test -x "$PSY_HOME/bin/psy-mcp-server"
    test ! -e "$PSY_HOME/bin/psy-services"
    "$repo_root/psyup" install --with-services 0.9.9 >/dev/null
    test -x "$PSY_HOME/bin/psy-services"
    test -x "$PSY_HOME/bin/psy-indexer"
    "$repo_root/psyup" install 0.9.9 >/dev/null
    test ! -L "$PSY_HOME/bin/psy-services"
    test ! -L "$PSY_HOME/bin/psy-indexer"
)

# A checksum-valid, incomplete release must not replace the active version.
triple=$(uname -m | sed 's/^arm64$/aarch64/')
case "$(uname -s)" in
    Darwin) triple="$triple-apple-darwin" ;;
    Linux) triple="$triple-unknown-linux-gnu" ;;
esac
node_asset="psy-node-v0.9.9-$triple.tar.gz"
compiler_asset="psy-compiler-v0.9.9-$triple.tar.gz"
incomplete_release="$work/incomplete-release"
payload="$work/incomplete-payload"
mkdir -p "$incomplete_release" "$payload/node" "$payload/compiler"
cp "$install_home/settings.toml" "$work/settings-before-incomplete.toml"
cp "$install_home/bin/psy_worker_cli" "$work/worker-before-incomplete"
cp "$install_home/bin/dargo" "$work/dargo-before-incomplete"
tar -xzf "$fake_release/$node_asset" -C "$payload/node" psy_user_cli psy_node_cli
tar -czf "$payload/$node_asset" -C "$payload/node" psy_user_cli psy_node_cli
tar -xzf "$fake_release/$compiler_asset" -C "$payload/compiler" bin/dargo
tar -czf "$payload/$compiler_asset" -C "$payload/compiler" bin/dargo
# A traversable directory passes the shell's executable check. dargo must be a file.
mkdir -p "$payload/directory/bin/dargo"
tar -xzf "$fake_release/$compiler_asset" -C "$payload/directory" lib
tar -czf "$payload/directory/$compiler_asset" -C "$payload/directory" bin lib
for broken in "$payload/$node_asset" "$payload/$compiler_asset" "$payload/directory/$compiler_asset"; do
    cp "$fake_release/$node_asset" "$fake_release/$compiler_asset" "$incomplete_release/"
    cp "$broken" "$incomplete_release/"
    (
        cd "$incomplete_release"
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum "$node_asset" "$compiler_asset"
        else
            shasum -a 256 "$node_asset" "$compiler_asset"
        fi > SHA256SUMS
    )
    if out=$(PSY_HOME="$install_home" PSYUP_RELEASE_URL_NODE="file://$incomplete_release" \
        PSYUP_RELEASE_URL_COMPILER="file://$incomplete_release" \
        PSYUP_RELEASE_URL_CONFIG="file://$fake_release/config.json" "$repo_root/psyup" install 0.9.9 2>&1); then
        echo "FAIL: installation accepted an incomplete $broken"; echo "$out"; exit 1
    fi
    case "$broken" in
        "$payload/$node_asset") echo "$out" | grep -Fq 'psy_worker_cli missing from node tarball' ;;
        "$payload/directory/$compiler_asset") echo "$out" | grep -Fq 'dargo missing from compiler tarball' ;;
        "$payload/$compiler_asset") echo "$out" | grep -Fq 'psy-std/std.psy missing from compiler tarball' ;;
    esac
    cmp "$work/settings-before-incomplete.toml" "$install_home/settings.toml"
    cmp "$work/worker-before-incomplete" "$install_home/bin/psy_worker_cli"
    cmp "$work/dargo-before-incomplete" "$install_home/bin/dargo"
    [ -f "$install_home/toolchains/psy-0.9.9/lib/psy-std/std.psy" ]
done

# Start a second install while the first one is downloading its local archive.
mkdir -p "$work/overlap-bin"
cat > "$work/overlap-bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu
if [ ! -e "$PSYUP_TEST_OVERLAP_LOG" ]; then
    : > "$PSYUP_TEST_OVERLAP_LOG"
    if "$PSYUP_TEST_CLI" install 0.9.9 > "$PSYUP_TEST_OVERLAP_LOG" 2>&1; then
        echo "FAIL: both toolchain installs entered the same PSY_HOME" >&2
        exit 1
    fi
fi
exec /usr/bin/curl "$@"
SH
chmod +x "$work/overlap-bin/curl"
PATH="$work/overlap-bin:$PATH" PSY_HOME="$install_home" \
PSYUP_TEST_CLI="$repo_root/psyup" PSYUP_TEST_OVERLAP_LOG="$work/overlap.log" \
PSYUP_RELEASE_URL_NODE="file://$fake_release" PSYUP_RELEASE_URL_COMPILER="file://$fake_release" \
PSYUP_RELEASE_URL_CONFIG="file://$fake_release/config.json" "$repo_root/psyup" install 0.9.9
grep -Fq 'another PsyUp toolchain operation' "$work/overlap.log"
"$install_home/bin/dargo" --version | grep -q '0.9.9'

# 9b. Latest resolution follows the public GitHub redirect and does not touch the rate-limited API.
export PSY_COMPILER_REPO=fixture/compiler
PSYUP_FAKE_TOOLCHAIN_DIR="$fake_release" bash "$repo_root/packaging/make-fake-toolchain.sh" 0.1.0 >/dev/null
fallback_home="$work/.psy-fallback"
fake_path="$work/fake-path"
mkdir -p "$fallback_home/bin" "$fallback_home/toolchains" "$fake_path"
cat > "$fallback_home/env" <<'EOF'
export PATH="$HOME/.psy/bin:$PATH"
# DARGO_STD_PATH=__PSYUP_MANAGED__
EOF
cat > "$fallback_home/settings.toml" <<EOF
active = ""
default_network = "localhost"
EOF
cat > "$fake_path/curl" <<'EOF'
#!/usr/bin/env bash
format=
output=
follow=0
previous=
for arg in "$@"; do
    if [ "$previous" = -w ]; then format=$arg; fi
    if [ "$previous" = -o ]; then output=$arg; fi
    case "$arg" in
        -*L*) follow=1 ;;
        https://api.github.com/*)
        echo 'FAIL: GitHub API must not be used to resolve latest' >&2
        exit 99
        ;;
        https://github.com/*/releases/latest)
        [ "$format" = '%{http_code} %{redirect_url}' ] && [ "$output" = /dev/null ] && [ "$follow" = 0 ] || {
            echo 'FAIL: latest resolver must read redirect_url without following it' >&2
            exit 98
        }
        repo=${arg#https://github.com/}
        repo=${repo%/releases/latest}
        case "$repo" in
            PsyProtocol/psyup) tag=${PSYUP_TEST_NODE_TAG:-v0.1.0} ;;
            fixture/compiler) tag=${PSYUP_TEST_COMPILER_TAG:-v0.1.0} ;;
            *) exit 97 ;;
        esac
        printf '302 https://github.com/%s/releases/tag/%s' "$repo" "$tag"
        exit 0
        ;;
    esac
    previous=$arg
done
exec /usr/bin/curl "$@"
EOF
chmod +x "$fake_path/curl"
fallback_out=$(
    PATH="$fake_path:/usr/bin:/bin" \
    PSY_HOME="$fallback_home" \
    PSYUP_RELEASE_URL_NODE="file://$fake_release" \
    PSYUP_RELEASE_URL_COMPILER="file://$fake_release" \
    PSYUP_RELEASE_URL_CONFIG="file://$fake_release/config.json" \
        "$repo_root/psyup" install latest 2>&1
)
if echo "$fallback_out" | grep -q 'falling back'; then
    echo "FAIL: latest resolution hit fallback instead of redirect"; echo "$fallback_out"; exit 1
fi
grep -q 'active_node = "0.1.0"' "$fallback_home/settings.toml" \
    || { echo "FAIL: redirect-based latest resolution did not install 0.1.0"; cat "$fallback_home/settings.toml"; exit 1; }

# 9c. Failed latest resolution must not install an unrelated historical release
# or replace a working toolchain. Cover both components and both entry points.
latest_failed_home="$work/.psy-latest-failed"
fake_failed_path="$work/fake-failed-path"
mkdir -p "$latest_failed_home/bin" "$latest_failed_home/toolchains" "$fake_failed_path"
printf 'existing toolchain\n' > "$latest_failed_home/bin/dargo"
printf 'active_node = "0.9.9"\nactive_compiler = "0.9.9"\n' > "$latest_failed_home/settings.toml"
cp "$latest_failed_home/settings.toml" "$work/settings-before-latest-failure.toml"
cat > "$fake_failed_path/curl" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        https://github.com/*/releases/latest)
            repo=${arg#https://github.com/}
            repo=${repo%/releases/latest}
            [ "$repo" != "$PSYUP_TEST_FAILED_REPO" ] || exit 22
            printf '302 https://github.com/%s/releases/tag/v0.1.0' "$repo"
            exit 0
            ;;
    esac
done
printf 'unexpected download\n' >> "$PSYUP_TEST_DOWNLOAD_LOG"
exit 99
EOF
chmod +x "$fake_failed_path/curl"
for failed_repo in PsyProtocol/psyup fixture/compiler; do
    for command in install update; do
        if latest_failed_out=$(
            PATH="$fake_failed_path:/usr/bin:/bin" \
            PSY_HOME="$latest_failed_home" \
            PSYUP_DEFAULT_VERSION=0.1.0 \
            PSYUP_TEST_FAILED_REPO="$failed_repo" \
            PSYUP_TEST_DOWNLOAD_LOG="$work/unexpected-downloads" \
                "$repo_root/psyup" "$command" 2>&1
        ); then
            echo "FAIL: $command accepted failed latest resolution for $failed_repo"
            exit 1
        fi
        echo "$latest_failed_out" | grep -Fq "failed to resolve latest $failed_repo release" \
            || { echo "FAIL: missing failed release identity"; echo "$latest_failed_out"; exit 1; }
        echo "$latest_failed_out" | grep -Fq 'psyup install <version>' \
            || { echo "FAIL: missing explicit-version recovery instruction"; echo "$latest_failed_out"; exit 1; }
        cmp -s "$work/settings-before-latest-failure.toml" "$latest_failed_home/settings.toml" \
            || { echo "FAIL: failed latest lookup changed active toolchain settings"; exit 1; }
        grep -Fxq 'existing toolchain' "$latest_failed_home/bin/dargo" \
            || { echo "FAIL: failed latest lookup replaced existing executable"; exit 1; }
        [ ! -e "$work/unexpected-downloads" ] \
            || { echo "FAIL: failed latest lookup attempted an asset download"; exit 1; }
    done
done

# A valid redirect can still name an older release. Update must preserve the
# active pair for either component, while explicit install can select an older pair.
cp "$fake_release/SHA256SUMS" "$work/update-checksums"
for version in 0.1.2 0.1.10; do
    PSYUP_FAKE_TOOLCHAIN_DIR="$fake_release" bash "$repo_root/packaging/make-fake-toolchain.sh" "$version" >/dev/null
    cat "$fake_release/SHA256SUMS" >> "$work/update-checksums"
done
cp "$work/update-checksums" "$fake_release/SHA256SUMS"
run_toolchain_command() {
    PATH="$fake_path:/usr/bin:/bin" \
    PSY_HOME="$fallback_home" \
    PSYUP_RELEASE_URL_NODE="file://$fake_release" \
    PSYUP_RELEASE_URL_COMPILER="file://$fake_release" \
    PSYUP_RELEASE_URL_CONFIG="file://$fake_release/config.json" \
        "$repo_root/psyup" "$@"
}
PSYUP_TEST_NODE_TAG=v0.1.2 PSYUP_TEST_COMPILER_TAG=v0.1.2 run_toolchain_command update >/dev/null
PSYUP_TEST_NODE_TAG=v0.1.2 PSYUP_TEST_COMPILER_TAG=v0.1.2 run_toolchain_command update \
    | grep -Fq 'already up to date (node 0.1.2, compiler 0.1.2)'
cp "$fallback_home/settings.toml" "$work/settings-before-downgrade.toml"
worker_before=$(readlink "$fallback_home/bin/psy_worker_cli")
for update_pair in 'v0.1.0 v0.1.10' 'v0.1.10 v0.1.0' 'v0.1.2-rc.1 v0.1.2' 'vnext v0.1.2'; do
    read -r node_tag compiler_tag <<< "$update_pair"
    if update_out=$(PSYUP_TEST_NODE_TAG="$node_tag" PSYUP_TEST_COMPILER_TAG="$compiler_tag" \
        run_toolchain_command update 2>&1); then
        echo "FAIL: update accepted $node_tag / $compiler_tag"
        echo "$update_out"
        exit 1
    fi
    echo "$update_out" | grep -Fq 'psyup install <version>'
    cmp -s "$work/settings-before-downgrade.toml" "$fallback_home/settings.toml"
    [ "$(readlink "$fallback_home/bin/psy_worker_cli")" = "$worker_before" ]
done
PSYUP_TEST_NODE_TAG=v0.1.10 PSYUP_TEST_COMPILER_TAG=v0.1.2 run_toolchain_command update >/dev/null
grep -Fxq 'active_node = "0.1.10"' "$fallback_home/settings.toml"
grep -Fxq 'active_compiler = "0.1.2"' "$fallback_home/settings.toml"
run_toolchain_command install 0.1.0 >/dev/null
grep -Fxq 'active_node = "0.1.0"' "$fallback_home/settings.toml"

# 10. init (offline, stubbed): create wallet → already-registered fast path,
#     reading wallet / get-user-id results via --result-file (no log scraping).
init_home="$work/.psy-init"
mkdir -p "$init_home/bin" "$init_home/toolchains/psy-0.0.0/bin"
cp "$PSY_HOME/toolchains/psy-0.0.0/bin/psy_user_cli" "$init_home/toolchains/psy-0.0.0/bin/psy_user_cli"
chmod +x "$init_home/toolchains/psy-0.0.0/bin/psy_user_cli"
ln -sf "$init_home/toolchains/psy-0.0.0/bin/psy_user_cli" "$init_home/bin/psy_user_cli"
printf '{"defaultNetwork":"test","networks":{"test":{}}}\n' > "$init_home/config.json"
# No keystore present → Case 2 (create). Feed the new-wallet password on stdin;
# get-user-id stub defaults to registered + user_id 42.
init_out=$(printf 'pass\n' | PSY_HOME="$init_home" PATH="$init_home/bin:/usr/bin:/bin" \
    "$repo_root/psyup" init 2>&1) || true
echo "$init_out" | grep -q 'user already registered (user_id: 42)' \
    || { echo "FAIL: init did not reach already-registered path"; echo "$init_out"; exit 1; }
echo "$init_out" | grep -q "export KEYSTORE_PATH=\"$init_home/keystore/default\"" \
    || { echo "FAIL: init did not print KEYSTORE_PATH setup hint"; echo "$init_out"; exit 1; }

# Distinct create/info identities catch polling the secp creation identifier.
# Exercise both new and existing wallets, default zk and explicit sign types.
for sign_type in zk secp256k1 eth-personal-secp256k1; do
    for existing in no yes; do
        mkdir -p "$init_home/keystore"
        if [ "$existing" = yes ]; then
            : > "$init_home/keystore/default"
        else
            rm -f "$init_home/keystore/default"
        fi
        call_log="$work/init-calls"
        : > "$call_log"
        init_args=()
        [ "$sign_type" = zk ] || init_args=(--sign-type "$sign_type")
        init_out=$(printf 'pass\n' | PSY_USER_CLI_CALL_LOG="$call_log" \
            PSY_USER_CLI_CREATE_HASH=creation-only PSY_USER_CLI_REG_STATUS=pending \
            PSY_USER_CLI_REGISTER_STATUS=registered \
            PSY_HOME="$init_home" PATH="$init_home/bin:/usr/bin:/bin" \
            "$repo_root/psyup" init ${init_args[@]+"${init_args[@]}"} 2>&1) || true
        grep -q "wallet info .*--sign-type $sign_type" "$call_log" \
            || { echo "FAIL: init wallet info sign type $sign_type ($existing)"; exit 1; }
        grep -q "register-user .*--sign-type $sign_type" "$call_log" \
            || { echo "FAIL: init registration sign type $sign_type ($existing)"; exit 1; }
        if grep -q 'creation-only' "$call_log"; then
            echo "FAIL: init queried creation identifier"; exit 1
        fi
        grep -q 'get-user-id --pub-key 0d47fda4' "$call_log" \
            || { echo "FAIL: init did not query selected wallet identity"; exit 1; }
    done
done
for bad_args in '--sign-type' '--sign-type=invalid' '--unknown'; do
    if PSY_HOME="$init_home" PATH="$init_home/bin:/usr/bin:/bin" \
        "$repo_root/psyup" init $bad_args </dev/null >/dev/null 2>&1; then
        echo "FAIL: init accepted invalid arguments: $bad_args"
        exit 1
    fi
done

# 11. worker (offline, stubbed): keystore path forwards --keystore-path and the
#     password via env to psy_worker_cli; no --private-key is exported by psyup.
worker_home="$work/.psy-worker"
mkdir -p "$worker_home/bin" "$worker_home/keystore" "$worker_home/toolchains/psy-0.0.0/bin"
cp "$PSY_HOME/toolchains/psy-0.0.0/bin/psy_user_cli" "$worker_home/toolchains/psy-0.0.0/bin/psy_user_cli"
cat > "$worker_home/toolchains/psy-0.0.0/bin/psy_worker_cli" <<'EOF'
#!/usr/bin/env bash
echo "psy_worker_cli invoked: $* PRIVATE_KEY_ENV=${PRIVATE_KEY:-unset}"
EOF
chmod +x "$worker_home/toolchains/psy-0.0.0/bin/"*
ln -sf "$worker_home/toolchains/psy-0.0.0/bin/psy_user_cli"   "$worker_home/bin/psy_user_cli"
ln -sf "$worker_home/toolchains/psy-0.0.0/bin/psy_worker_cli" "$worker_home/bin/psy_worker_cli"
for help_flag in --help -h; do
    worker_out=$(PSY_HOME="$worker_home" PATH="$worker_home/bin:/usr/bin:/bin" \
        PSY_CONFIG_PATH= KEYSTORE_PATH= PRIVATE_KEY= WALLET_PASSWORD= \
        PSY_USER_CLI_NO_RESULT_FILE_HELP=1 "$repo_root/psyup" worker "$help_flag" 2>&1)
    echo "$worker_out" | grep -Fq -- "psy_worker_cli invoked: worker $help_flag" \
        || { echo "FAIL: worker help must run before config and identity lookup"; echo "$worker_out"; exit 1; }
done
worker_out=$(PSY_HOME="$worker_home" PATH="/usr/bin:/bin" "$repo_root/psyup" worker --help 2>&1) && {
    echo "FAIL: worker help succeeded without an installed Worker"; exit 1;
}
echo "$worker_out" | grep -Fq "run 'psyup install' first"
: > "$worker_home/keystore/default"
printf '{"defaultNetwork":"testnet","networks":{"testnet":{"coordinator_configs":[{"rpc_url":["http://127.0.0.1:9110"]}],"realm_configs":[{"rpc_url":"http://127.0.0.1:9111"}]}}}\n' > "$worker_home/config.json"
worker_out=$(KEYSTORE_PATH="$worker_home/keystore/default" PRIVATE_KEY=0xbeef WALLET_PASSWORD=pass \
    PSY_HOME="$worker_home" PATH="$worker_home/bin:/usr/bin:/bin" \
    "$repo_root/psyup" worker 2>&1) || true
echo "$worker_out" | grep -q -- "--keystore-path" \
    || { echo "FAIL: worker should forward --keystore-path"; echo "$worker_out"; exit 1; }
echo "$worker_out" | grep -q -- "--user 42" \
    || { echo "FAIL: worker should pass --user 42"; echo "$worker_out"; exit 1; }
echo "$worker_out" | grep -q -- '--network psy-public-testnet' \
    || { echo "FAIL: testnet config must use the testnet Worker selector"; echo "$worker_out"; exit 1; }
echo "$worker_out" | grep -q -- '--coordinator-api-url http://127.0.0.1:9110'
echo "$worker_out" | grep -q -- '--realm-api-url http://127.0.0.1:9111'
echo "$worker_out" | grep -q -- "--completed-jobs-log-file ./worker.backup" \
    || { echo "FAIL: worker should default completed jobs log to ./worker.backup"; echo "$worker_out"; exit 1; }
if echo "$worker_out" | grep -q -- "--private-key"; then
    echo "FAIL: worker must not forward --private-key in keystore mode"; echo "$worker_out"; exit 1
fi
echo "$worker_out" | grep -q -- "PRIVATE_KEY_ENV=unset" \
    || { echo "FAIL: worker must hide PRIVATE_KEY env in keystore mode"; echo "$worker_out"; exit 1; }

# An explicit completed-jobs log path overrides the default.
worker_out=$(KEYSTORE_PATH="$worker_home/keystore/default" PRIVATE_KEY= WALLET_PASSWORD=pass \
    PSY_HOME="$worker_home" PATH="$worker_home/bin:/usr/bin:/bin" \
    "$repo_root/psyup" worker --completed-jobs-log-file custom.backup 2>&1) || true
echo "$worker_out" | grep -q -- "--completed-jobs-log-file custom.backup" \
    || { echo "FAIL: worker should preserve explicit completed jobs log path"; echo "$worker_out"; exit 1; }
if echo "$worker_out" | grep -q -- "--completed-jobs-log-file ./worker.backup"; then
    echo "FAIL: worker should not add default completed jobs log when explicitly set"; echo "$worker_out"; exit 1
fi

run_worker_with_rpc_config() {
    KEYSTORE_PATH="$worker_home/keystore/default" PRIVATE_KEY= WALLET_PASSWORD=pass \
        PSY_HOME="$worker_home" PATH="$worker_home/bin:/usr/bin:/bin" \
        PSY_CONFIG_PATH="$work/worker-rpc-config.json" "$repo_root/psyup" worker "$@"
}
# Respect the actual selected RPC config and preserve explicit Worker flags.
for selection in 'localhost local-devnet' 'mainnet psy-mainnet'; do
    read -r config_key worker_network <<< "$selection"
    printf '{"defaultNetwork":"%s","networks":{"%s":{}}}\n' "$config_key" "$config_key" > "$work/worker-rpc-config.json"
    worker_out=$(run_worker_with_rpc_config 2>&1)
    echo "$worker_out" | grep -q -- "--network $worker_network"
done
for incompatible_config in '{"defaultNetwork":"unsupported","networks":{"unsupported":{}}}' '{"defaultNetwork":"testnet","networks":{}}'; do
    printf '%s\n' "$incompatible_config" > "$work/worker-rpc-config.json"
    if worker_out=$(run_worker_with_rpc_config 2>&1); then
        echo "FAIL: worker started despite an unsupported defaultNetwork"
        echo "$worker_out"
        exit 1
    fi
    echo "$worker_out" | grep -Fq 'pass --network'
    if echo "$worker_out" | grep -Fq 'resolving user_id'; then
        echo "FAIL: unsupported network reached wallet identity lookup"
        exit 1
    fi
done
printf '{"defaultNetwork":"unsupported","networks":{"unsupported":{}}}\n' > "$work/worker-rpc-config.json"
for explicit in '--network psy-public-testnet' '--network=psy-public-testnet'; do
    read -ra worker_network_args <<< "$explicit"
    worker_out=$(run_worker_with_rpc_config "${worker_network_args[@]}" 2>&1)
    echo "$worker_out" | grep -Fq -- "$explicit"
    if echo "$worker_out" | grep -Fq -- '--network local-devnet'; then
        echo "FAIL: worker added an implicit selector to an explicit one"
        exit 1
    fi
done

# Explicit Worker flags must agree with the RPC config used for identity lookup.
# PSY_CONFIG_PATH overrides worker_home/config.json, which selects testnet.
printf '{"defaultNetwork":"localhost","networks":{"localhost":{"coordinator_configs":[{"rpc_url":"http://127.0.0.1:9220"}],"realm_configs":[{"rpc_url":"http://127.0.0.1:9221"}]},"testnet":{}}}\n' > "$work/worker-rpc-config.json"
for explicit in '--network local-devnet' '--network=local-devnet'; do
    read -ra worker_network_args <<< "$explicit"
    worker_out=$(run_worker_with_rpc_config "${worker_network_args[@]}" 2>&1)
    echo "$worker_out" | grep -Fq -- "$explicit"
    echo "$worker_out" | grep -Fq -- '--coordinator-api-url http://127.0.0.1:9220'
    echo "$worker_out" | grep -Fq '(network: localhost)'
done
for explicit in '--network psy-public-testnet' '--network=psy-public-testnet --coordinator-api-url http://127.0.0.1:9330 --realm-api-url http://127.0.0.1:9331'; do
    read -ra worker_network_args <<< "$explicit"
    if worker_out=$(run_worker_with_rpc_config "${worker_network_args[@]}" 2>&1); then
        echo "FAIL: Worker accepted a selector that disagrees with PSY_CONFIG_PATH"
        echo "$worker_out"
        exit 1
    fi
    echo "$worker_out" | grep -Fq 'PSY_CONFIG_PATH selects local-devnet'
    if echo "$worker_out" | grep -Eq 'resolving user_id|psy_worker_cli invoked'; then
        echo "FAIL: conflicting Worker selector reached identity lookup or launch"
        exit 1
    fi
done
if worker_out=$(run_worker_with_rpc_config --network local-devnet --network=local-devnet 2>&1); then
    echo "FAIL: Worker accepted a duplicate --network"
    echo "$worker_out"
    exit 1
fi
echo "$worker_out" | grep -Fq -- '--network may only be supplied once'
for empty_network in --network --network=; do
    if worker_out=$(run_worker_with_rpc_config "$empty_network" 2>&1); then
        echo "FAIL: Worker accepted --network with no value"
        echo "$worker_out"
        exit 1
    fi
    echo "$worker_out" | grep -Fq -- '--network requires a value'
done

PATH="$original_path" bash "$repo_root/test/custom-home.sh"
echo "OK: all smoke checks passed"
