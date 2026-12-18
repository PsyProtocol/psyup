# psyup

One-shot installer + project scaffolder for the PSY smart-contract toolchain.
Inspired by `rustup` / `foundryup`.

## End-to-end quickstart

```sh
# 1. Install PsyUp and the checksum-verified toolchain for your platform.
curl -fsSL https://raw.githubusercontent.com/PsyProtocol/psyup/mainnet-beta/install.sh \
  | PSYUP_DEFAULT_NETWORK=testnet bash
# Only after install.sh succeeds, load PATH in this terminal.
. "$HOME/.psy/env"

# 2. Scaffold a new project from the dapp template.
psyup new token-app

# 3. Compile the contract.
cd token-app/contract && psyup build
# Check the generated compilation artifact and ABI.
ls -lh target/token_app.json target/token_app.abi.json

# 4. Deploy.
export PRIVATE_KEY=<your-hex-key>
psyup deploy
# A contract_uuid confirms submission, not that the contract ID is ready.
# The receipt is saved to contract/.psy-deploy (relative to the project root).

# 5. Launch only when the receipt contains a numeric contract ID.
cd ..                                   # back to token-app/
if contract_id=$(python3 -c '
import json, sys
r = json.load(sys.stdin)
n = r["contract_id"]
if type(n) is not int or not 0 <= n < 2**64:
    sys.exit("No numeric contract ID yet. Check the existing submission: "
             + str(r.get("lookup_url") or r["contract_uuid"]))
print(n)
' < contract/.psy-deploy); then
  pnpm install && VITE_PSY_CONTRACT_ID="$contract_id" pnpm dev
fi
```

If the ID is pending, **do not run `psyup deploy` again**. Check the saved
lookup URL, or look up the contract UUID on the same network. Once the
transaction is `included`, use its numeric `result.contract_id` (including
`0`) to launch from `token-app/`: for example, if the ID is `7`, run
`pnpm install && VITE_PSY_CONTRACT_ID=7 pnpm dev`. This leaves any existing
`.env.local` untouched. A contract selected earlier in the browser takes
priority over this value; use a fresh browser profile or select the new ID.

Open the page, [psy-wallet](https://app-stg.psy-protocol.xyz/wallet) (browser extension),
connect, then mint / transfer / claim. No manual cloning, no source builds,
no chasing dependencies.

### If the installer reports an unavailable release

The bootstrap URL alone is not a complete installation. PsyUp needs a
public PsyUp release with node and compiler archives for your platform
and matching entries in `SHA256SUMS`. The installer prints
the component, release and platform it could not verify and does not fall
back to an older or unrelated package. If the official PsyUp release or an
asset returns 404 without authentication, ask the release maintainer to
restore public access to the intended release, archive and checksum manifest;
a compiler-only or MCP-only download does not replace it.

The bootstrap checks and stages those files before changing the installation
directory or shell startup. Do not run the next quickstart steps unless the
installation succeeds. If the bootstrap script is piped into Bash, enable
`pipefail` in the calling shell or download the script first to detect
bootstrap download failures as well.

## Commands

| Command | What it does |
|---|---|
| `psyup install [version] [--with-services]` | Download the PSY toolchain release for your platform, verify SHA256, symlink into `~/.psy/bin`. Defaults to `latest`. |
| `psyup update` | Re-resolve `latest` and reinstall if newer. |
| `psyup uninstall` | Remove `~/.psy` (asks first). |
| `psyup new <name> [--template <key\|owner/repo\|url>[#subdir]]` | Download a template tarball, rewrite project name in `Dargo.toml` / `package.json`, `git init`. Default template = `dapp`. |
| `psyup build [args...]` | `dargo compile` plus `dargo generate-abi -c <package>.abi`; auto-detects `--contract-name` from `#[contract]` struct for compilation. |
| `psyup deploy [args...]` | `psy_user_cli deploy-contract --is-deploy`. Auto-fills `--rpc-config` and `--contract-path`; the compilation artifact contains the ABI used by `psy_user_cli`. Polls the service for a numeric `contract_id` and saves it to `.psy-deploy`. An unresolved lookup leaves `contract_id` null and records the URL in `lookup_url` when available. |
| `psyup init [--sign-type <type>]` | Create the default wallet at `~/.psy/keystore/default`, register it using `zk` by default (also supports `secp256k1` and `eth-personal-secp256k1`), and print the `KEYSTORE_PATH` export needed by wallet commands. |
| `psyup worker [args...]` | Run the proof miner. Uses `KEYSTORE_PATH` when set, otherwise `PRIVATE_KEY`; writes completed jobs to `./worker.backup` by default. |
| `psyup claim [args...]` | Claim miner rewards. Defaults `--jobs-file` to `./worker.backup` (the worker's default output). |

Reward claims submit an L1 transaction. Use the registered ZK wallet that ran
the worker as the reward owner, and provide a separate EVM signing key with
funds for gas. For example:

```sh
export REWARD_TOKEN=<reward-token-address>
export RECIPIENT=<ethereum-recipient-address>
export L1_RPC_URL=<ethereum-rpc-url>
export L1_PRIVATE_KEY=<evm-signing-key>
psyup claim
```

The selected network in `PSY_CONFIG_PATH` supplies the system prove-proxy;
the registered ZK wallet determines the reward owner. Pass `--jobs-file` to
select a different worker backup and `--proof-cache-dir` to change the proof
cache location. The original backup is preserved. A `confirmed` result reports
the last confirmed L1 transaction; `proof_only` means no L1 payout was confirmed.

Wallet commands select credentials from the environment. `KEYSTORE_PATH` takes
priority over `PRIVATE_KEY`; if it is set, it must point to an existing file.
After creating the default wallet, configure the current shell with:

```sh
psyup init
export KEYSTORE_PATH="$HOME/.psy/keystore/default"
```

To use a raw private key instead, leave `KEYSTORE_PATH` unset:

```sh
unset KEYSTORE_PATH
export PRIVATE_KEY=<your-hex-key>
```


Automatic `psyup deploy` selection requires a fresh `.psy-build-manifest` from a
successful `psyup build` in the contract directory. Editing, adding, or removing
package `.psy` sources, changing `Dargo.toml`/`Dargo.lock`, replacing the compiled
artifact, or attempting a failed build requires another successful build before
automatic deployment. Build outputs (`target/`, `build/`), `.git/`, and
`node_modules/` are excluded from the source snapshot.

Run plain `psyup build` for automatic artifact selection. Compiler options
(including selecting specific methods), unsupported dependencies and source
symlinks are not certified. A help request prints compiler help only. The
check includes the package, standard library, and recognized local path
dependencies; rebuild after changing build inputs.
Explicit `--contract-path <file>` keeps the existing user-selected artifact
behavior and bypasses freshness checks.

## Layout

```
~/.psy/
├── bin/            # psyup + symlinks to active toolchain
├── toolchains/     # versioned by node release: psy-<node-ver>/{bin/, lib/psy-std/}
├── lib/            # psyup's own bash modules (installed by install.sh)
├── templates/      # cache (reserved, not used yet)
├── env             # POSIX shell env: PATH + DARGO_STD_PATH + PSY_CONFIG_PATH
├── env.fish        # fish shell env: PATH + DARGO_STD_PATH + PSY_CONFIG_PATH
├── config.json     # RPC network config consumed by psy_user_cli (--rpc-config)
└── settings.toml   # active node/compiler versions, default network
```

## Repository contract

### Toolchain releases

`psyup install` downloads and checksum-verifies the node and compiler archives
from one [PsyUp release](https://github.com/PsyProtocol/psyup/releases).
Add `--with-services` or set `PSYUP_INSTALL_SERVICES=1` (also supported by
`install.sh`) to install the services pair. `psyup update` keeps that pair;
a plain `psyup install` without the opt-in removes its managed links.

| component | repo | contents |
|---|---|---|
| node binaries | `PsyProtocol/psyup` | `psy_user_cli`, `psy_worker_cli`, `psy_node_cli`, `psy_dev_cli`, `psy_relayer_cli`, `psy-mcp-server` |
| compiler | `PsyProtocol/psyup` | `bin/dargo`, `lib/psy-std/` stdlib |
| optional services | `PsyProtocol/psyup` | `psy-services`, `psy-indexer` |

For a supported tag `vX.Y.Z`, its publisher must provide the platform
archive and the matching checksum file:

```
psy-node-vX.Y.Z-<triple>.tar.gz      # binaries flat at the archive root
psy-compiler-vX.Y.Z-<triple>.tar.gz  # bin/dargo + lib/psy-std/
psy-services-vX.Y.Z-<triple>.tar.gz  # optional binaries at the archive root
release-manifest.json                # tag, network, commits, binaries and asset digests
SHA256SUMS                           # one line per tarball
```

where `<triple>` is one of `aarch64-apple-darwin`, `x86_64-apple-darwin`,
`aarch64-unknown-linux-gnu`, `x86_64-unknown-linux-gnu`.

Set `PSYUP_RELEASE_REPO=owner/repo` for a fork, or override individual sources
with `PSY_NODE_REPO`, `PSY_COMPILER_REPO`, or `PSY_SERVICES_REPO`. For local
archives set `PSYUP_RELEASE_URL_NODE`, `PSYUP_RELEASE_URL_COMPILER`, and optionally
`PSYUP_RELEASE_URL_SERVICES` to the directory URL and specify a version.

The selected archives are merged into one toolchain dir:

```
~/.psy/toolchains/psy-<node-ver>/
├── bin/                  # all node binaries + dargo, symlinked into ~/.psy/bin
└── lib/
    └── psy-std/          # bundled stdlib (std.psy, prelude.psy, ...)
```

`psyup install` symlinks executables in `bin/` into `~/.psy/bin/`, so all
binaries are on PATH after install. A single version argument
(`psyup install 0.1.1`) pins all selected components. `latest` resolves once
unless the compiler uses a different repository. Services follow the node tag.

Maintainers can run the release workflow manually to test source refs and a
build network without publishing. Use a tag matching `dargo --version`.
Publishing requires an existing PsyUp tag and a manual workflow run with an
explicit network and `publish: true`. A tag push does not build or publish.
Published releases cannot be overwritten.

After `psyup install`, `~/.psy/env` is rewritten to export
`DARGO_STD_PATH=<toolchain-root>/lib/psy-std/std.psy` so the compiler can find
the stdlib without falling back to a git clone. `~/.psy/env.fish` is rewritten
with the equivalent fish shell exports. The shell installer sources the matching
env file from your shell rc. It also exports
`PSY_CONFIG_PATH=~/.psy/config.json` for `psy_user_cli`. Runtime config at
`~/.psy/config.json` is authoritative once present: `install.sh` installs it
and `psyup install/update` never overwrites it. `psyup build` also sets
`DARGO_STD_PATH` defensively in case the shell didn't source `~/.psy/env`.
Set `PSYUP_DEFAULT_NETWORK=<name>` before running `install.sh` or
`psyup install` to choose the default network; otherwise it defaults to
`localhost`.
Use `testnet` for the public Psy test network. `sepolia` names an external
Ethereum test chain, not a Psy network key in the current configuration.

### `PsyProtocol/psy-genesis`

`config.json` (the RPC network config consumed by `psy_user_cli`) is fetched
raw from the `mainnet-beta` branch of `PsyProtocol/psy-genesis`:

```
https://raw.githubusercontent.com/PsyProtocol/psy-genesis/mainnet-beta/config.json
```

Override with `PSY_GENESIS_REPO` / `PSY_GENESIS_BRANCH` (install.sh and
`psyup install` both honor them). If the fetch fails and no local copy exists,
`psyup install` continues without it; deploy then requires `--rpc-config` or
`PSY_CONFIG_PATH`.

### `PsyProtocol/psy-template`

Multi-template repo — each top-level directory is one named template.
`psyup new` downloads the repo's `main` tarball and extracts the requested
subdir. Currently only `dapp/` exists; new templates are added by dropping a
new directory at the repo root.

```
psy-template/
└── dapp/                           # default — React + contract starter
    ├── package.json                # top-level frontend manifest
    ├── index.html
    ├── tsconfig.json
    ├── vite.config.ts
    ├── src/                        # React app
    │   ├── App.tsx
    │   ├── main.tsx
    │   ├── components/{ConnectBar,TokenPanel,TxLog}.tsx
    │   ├── hooks/usePsy.ts
    │   ├── lib/{psy,token}.ts
    │   └── config.ts
    └── contract/                   # PSY contract sub-package
        ├── Dargo.toml
        └── src/main.psy
```

Selection:

| invocation | result |
|---|---|
| `psyup new my-app` | default subdir = `$PSYUP_DEFAULT_TEMPLATE` (currently `dapp`) |
| `psyup new my-app --template <key>` | `<key>/` subdir of `PsyProtocol/psy-template` |
| `psyup new my-app --template owner/repo` | that repo's whole `main` archive |
| `psyup new my-app --template owner/repo#sub` | `sub/` subdir of that repo |
| `psyup new my-app --template https://...tar.gz[#sub]` | direct tarball URL (with optional subdir) |

After extraction, `psyup new` rewrites the project name in (where present):
`Dargo.toml`, `contract/Dargo.toml`, and the top-level `package.json`.

## Development

```sh
# run dispatcher from a checkout (no need to install globally)
./psyup help

# end-to-end smoke test — uses fake psyc/psy-cli stubs and a local tarball,
# no network, no real toolchain required
bash test/smoke.sh
# bootstrap at the normal entry point, with local inert release fixtures only
python3 test/bootstrap-install.py
```

## Out of scope (v0.1)

- Windows (only macOS + Linux for now)
- Local test chain / anvil-equivalent
- Wallet & key management (bring your own keyfile)
- `psyup self update` (just re-run `install.sh`)
