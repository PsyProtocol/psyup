"""Exercise install.sh with synthetic release data only; curl has no network path."""
import fcntl
import hashlib
from io import BytesIO
import os
from pathlib import Path
import stat
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parent.parent
NODE = "https://github.com/PsyProtocol/psyup/releases"
COMPILER = "https://github.com/fixture/compiler/releases"
NAMES = ("psy_user_cli", "psy_node_cli", "psy_worker_cli", "psy_dev_cli", "psy_relayer_cli", "psy-mcp-server")
TRIPLE = "aarch64-apple-darwin"
N_ARCHIVE = f"psy-node-v0.1.2-{TRIPLE}.tar.gz"
C_ARCHIVE = f"psy-compiler-v0.1.4-{TRIPLE}.tar.gz"
N_BASE = NODE + "/download/v0.1.2/"
C_BASE = COMPILER + "/download/v0.1.4/"

# This curl double handles only fixture paths; it never calls another program.
CURL = r'''
import os
from pathlib import Path
import sys

args = sys.argv[1:]
url, = (a for a in args if a.startswith("https://"))
out = args[args.index("-o") + 1]
with open(os.environ["REQUESTS"], "a") as log:
    print(url, file=log)

case = os.environ["FIXTURE"]
node = "https://github.com/PsyProtocol/psyup/releases"
compiler = "https://github.com/fixture/compiler/releases"
raw = "https://raw.githubusercontent.com/PsyProtocol/psyup/mainnet-beta/"
config = "https://raw.githubusercontent.com/PsyProtocol/psy-genesis/mainnet-beta/config.json"
fixture = Path(os.environ["RELEASE_FILES"])

def unavailable():
    if "-w" in args and "%{http_code}" in args[args.index("-w") + 1]:
        print("404 ", end="")
    print("curl: (22) The requested URL returned error: 404", file=sys.stderr)
    sys.exit(22)

if url == node + "/latest" or url == compiler + "/latest":
    if case == "latest-missing" and url == node + "/latest":
        unavailable()
    repo = node if url == node + "/latest" else compiler
    prefix = "302 " if "%{http_code}" in args[args.index("-w") + 1] else ""
    print(prefix + repo + "/tag/" + ("v0.1.2" if repo == node else "v0.1.4"), end="")
    sys.exit()
if url.startswith(raw):
    part = url[len(raw):]
    assert part == "psyup" or (part.startswith("lib/") and
                              len(Path(part).parts) == 2 and part.endswith(".sh"))
    body = (Path(os.environ["SOURCE_FILES"]) / part).read_bytes()
elif url == config:
    if case == "config-fallback":
        unavailable()
    body = (b'{"networks":{"other":{}}}' if case == "config-invalid" else
            b'{\n  "defaultNetwork": "localhost",\n  "networks": {"localhost": {}, "testnet": {}}\n}\n')
else:
    prefix, version, label = ((node, "v0.1.2", "node") if url.startswith(node + "/")
                              else (compiler, "v0.1.4", "compiler"))
    base = f"{prefix}/download/{version}/"
    assert url.startswith(base), f"unexpected URL: {url}"
    asset = url[len(base):]
    assert asset in {"SHA256SUMS", f"psy-{label}-{version}-aarch64-apple-darwin.tar.gz"}
    if label == "node":
        if (case == "manifest-missing" and asset == "SHA256SUMS" or
                case == "archive-missing" and asset != "SHA256SUMS"):
            unavailable()
        if asset == "SHA256SUMS" and case == "entry-missing":
            print("0" * 64 + "  other-platform.tar.gz", file=open(out, "w"))
            sys.exit()
        if asset == "SHA256SUMS" and case == "checksum-mismatch":
            print("0" * 64 + "  psy-node-v0.1.2-aarch64-apple-darwin.tar.gz",
                  file=open(out, "w"))
            sys.exit()
        if asset == "SHA256SUMS" and case == "entry-duplicate":
            line = (fixture / label / asset).read_bytes()
            Path(out).write_bytes(line + line)
            sys.exit()
    if label == "compiler" and case == "compiler-manifest-missing" and asset == "SHA256SUMS":
        unavailable()
    if label == "compiler" and case == "compiler-version-mismatch":
        label = "compiler-mismatch"
    body = (fixture / label / asset).read_bytes()
Path(out).write_bytes(body)
'''


def release(folder, filename, files):
    folder.mkdir(parents=True)
    archive = folder / filename
    with tarfile.open(archive, mode="w:gz") as package:
        for name, (content, mode) in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(content)
            member.mode = mode
            package.addfile(member, BytesIO(content))
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (folder / "SHA256SUMS").write_text(f"{digest}  {filename}\n")


def snapshot(folder):
    result = {}
    for path in folder.rglob("*"):
        mode = stat.S_IMODE(path.lstat().st_mode)
        data = (("link", os.readlink(path)) if path.is_symlink()
                else ("file", path.read_bytes()) if path.is_file()
                else ("directory", None))
        result[str(path.relative_to(folder))] = (mode, data)
    return result


def run(work, case, shell="bash", existing=False, command=None, lock=False):
    location = work / (case + "-" + shell)
    home, scratch = location / "home", location / "scratch"
    home.mkdir(parents=True)
    scratch.mkdir()
    psy_home = home / ".psy"
    startup = {"bash": home / ".bashrc", "zsh": home / ".zshenv",
               "fish": home / ".config/fish/config.fish"}[shell]
    if existing:
        startup.parent.mkdir(parents=True, exist_ok=True)
        startup.write_text("# existing startup\n")
        for path, value in {
            "bin/psyup": "previous dispatcher\n",
            "lib/common.sh": "previous module\n",
            "toolchains/psy-0.1.2/bin/dargo": "previous compiler\n",
            "settings.toml": 'active_node = "0.1.2"\nactive_compiler = "0.1.0"\n',
            "env": "previous env\n",
            "env.fish": "previous fish env\n",
            "config.json": ('{\n  "defaultNetwork": "localhost",\n'
                            '  "networks": {"localhost": {}, "testnet": {}},\n'
                            '  "preserveThis": "local fixture"\n}\n'),
            "keystore/placeholder": "inert fixture, not a key\n",
        }.items():
            target = psy_home / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(value)
        (psy_home / "bin/dargo").symlink_to("../toolchains/psy-0.1.2/bin/dargo")
    elif case == "activation-failure":
        psy_home.mkdir()
        (psy_home / "toolchains").write_text("not a directory")
    before = snapshot(home)
    env = {"HOME": str(home), "TMPDIR": str(scratch), "SHELL": shell,
           "PATH": str(work / "bin") + ":/usr/bin:/bin",
           "PSYUP_DEFAULT_NETWORK": "testnet", "FIXTURE": case,
           "PSY_COMPILER_REPO": "fixture/compiler",
           "SOURCE_FILES": str(ROOT), "RELEASE_FILES": str(work / "dist"),
           "REQUESTS": str(location / "requested")}
    lock_fd = os.open(psy_home, os.O_RDONLY) if lock else None
    try:
        if lock_fd is not None:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if command is None:
            # Public entry point is Bash reading the bootstrap from stdin.
            result = subprocess.run(["/bin/bash"], input=(ROOT / "install.sh").read_text(),
                                    capture_output=True, text=True, timeout=20, env=env, cwd=location)
        else:
            env.update(PSY_HOME=str(psy_home), PSYUP_LIB=str(ROOT / "lib"))
            result = subprocess.run(["/bin/bash", str(ROOT / "psyup"), command],
                                    capture_output=True, text=True, timeout=20, env=env, cwd=location)
    finally:
        if lock_fd is not None:
            os.close(lock_fd)
    requests = (location / "requested").read_text().splitlines()
    return result, requests, (home, psy_home, startup, before, scratch)


def failure(result, data, *messages):
    home, _, _, before, scratch = data
    assert result.returncode != 0, result.stdout
    assert "psyup installed to" not in result.stdout, result.stdout
    assert "added psyup to" not in result.stdout, result.stdout
    assert "installed PSY toolchain" not in result.stdout, result.stdout
    after = snapshot(home)
    assert after == before, ("failed preflight modified the install or startup",
                             sorted(key for key in set(before) | set(after)
                                    if before.get(key) != after.get(key)), result.stdout, result.stderr)
    assert not list(scratch.iterdir()), "temporary release files leaked"
    for message in messages:
        assert message in result.stderr, (message, result.stderr)


def main():
    with TemporaryDirectory(prefix="psyup-bootstrap-test.") as directory:
        work = Path(directory)
        bins = work / "bin"
        bins.mkdir()
        fixtures = {
            # Keep the test double from writing Python caches into the tested
            # HOME (e.g. Apple's framework Python). The installer uses real curl.
            "curl": "#!" + sys.executable + " -B\n" + CURL,
            "uname": '#!/bin/bash\ncase "$1" in -s) echo Darwin ;; -m) echo arm64 ;; *) exit 1 ;; esac\n',
            "sleep": "#!/bin/bash\nexit 0\n",
        }
        for name, script in fixtures.items():
            file = bins / name
            file.write_text(script)
            file.chmod(0o755)
        inert = (b"#!/bin/sh\nexit 0\n", 0o755)
        release(work / "dist/node", N_ARCHIVE, {name: inert for name in NAMES})
        release(work / "dist/compiler", C_ARCHIVE,
                {"bin/dargo": (b"#!/bin/sh\nprintf 'dargo 0.1.4\\n'\n", 0o755),
                 "lib/psy-std/std.psy": (b"// fixture std\n", 0o644)})
        release(work / "dist/compiler-mismatch", C_ARCHIVE,
                {"bin/dargo": (b"#!/bin/sh\nprintf 'dargo 0.1.3\\n'\n", 0o755),
                 "lib/psy-std/std.psy": (b"// fixture std\n", 0o644)})
        failures = {
            "latest-missing": ("HTTP 404", "no latest release is visible", NODE + "/latest"),
            "manifest-missing": (N_BASE + "SHA256SUMS", "could not download"),
            "entry-missing": ("no checksum entry", N_ARCHIVE),
            "entry-duplicate": ("duplicate SHA256 entry", N_ARCHIVE),
            "archive-missing": (N_BASE + N_ARCHIVE, "404"),
            "checksum-mismatch": ("checksum mismatch", N_ARCHIVE),
            "compiler-manifest-missing": (C_BASE + "SHA256SUMS", "could not download"),
            "config-invalid": ("invalid network 'testnet'",),
            "compiler-version-mismatch": ("dargo version does not match compiler archive 0.1.4",),
        }
        for index, (case, messages) in enumerate(failures.items()):
            shell = ("bash", "zsh", "fish")[index % 3]
            result, requests, data = run(work, case, shell, existing=index % 2 == 1)
            failure(result, data, *messages, "bootstrap stopped before changing")
            if case == "latest-missing":
                assert not any("/download/" in url for url in requests), requests
                assert COMPILER + "/latest" not in requests, requests
            for key in ("manifest-missing", "entry-missing", "entry-duplicate"):
                if case == key:
                    assert N_BASE + N_ARCHIVE not in requests, requests
            print("PASS", case, shell, "existing" if index % 2 == 1 else "clean", flush=True)

        result, requests, data = run(work, "archive-missing", "bash", existing=True, command="update")
        failure(result, data, N_BASE + N_ARCHIVE, "404")
        print("PASS update archive failure preserves existing toolchain", flush=True)

        result, _, data = run(work, "locked", existing=True, lock=True)
        failure(result, data, "another PsyUp toolchain operation", "bootstrap stopped before changing")
        print("PASS bootstrap observes the existing write lock", flush=True)

        result, _, data = run(work, "config-fallback", existing=True)
        assert result.returncode == 0, (result.stdout, result.stderr)
        _, psy_home, _, _, scratch = data
        assert '"preserveThis": "local fixture"' in (psy_home / "config.json").read_text()
        assert '"defaultNetwork": "testnet"' in (psy_home / "config.json").read_text()
        assert not list(scratch.iterdir())
        print("PASS inaccessible genesis preserves the fallback local config", flush=True)

        result, _, data = run(work, "activation-failure")
        _, _, startup, _, scratch = data
        assert result.returncode != 0 and not startup.exists(), (result.stdout, result.stderr)
        assert "psyup installed to" not in result.stdout
        assert not list(scratch.iterdir())
        print("PASS activation failure leaves shell startup unchanged", flush=True)

        for shell in ("bash", "zsh", "fish"):
            result, requests, data = run(work, "success", shell, existing=shell == "fish")
            _, psy_home, startup, _, scratch = data
            assert result.returncode == 0, (result.stdout, result.stderr)
            assert result.stdout.index("installed PSY toolchain") < result.stdout.index("added psyup to")
            assert "psyup installed to" in result.stdout
            assert startup.read_text().count("# added by psyup installer") == 1
            source = 'source "$HOME/.psy/env.fish"' if shell == "fish" else '. "$HOME/.psy/env"'
            assert startup.read_text().count(source) == 1
            assert (psy_home / "bin/dargo").is_symlink()
            assert b"dargo 0.1.4" in (psy_home / "bin/dargo").read_bytes()
            assert (psy_home / "bin/psyup").is_file()
            if shell == "bash":
                fresh = subprocess.run(
                    ["/bin/bash", "--noprofile", "--norc", "-c",
                     '. "$HOME/.bashrc"; command -v psyup; test -f "$DARGO_STD_PATH"; test -f "$PSY_CONFIG_PATH"'],
                    env={"HOME": str(psy_home.parent), "PATH": "/usr/bin:/bin"},
                    check=True, capture_output=True, text=True, timeout=10)
                assert fresh.stdout.strip() == str(psy_home / "bin/psyup"), fresh.stdout
            assert "active_node = \"0.1.2\"" in (psy_home / "settings.toml").read_text()
            assert "active_compiler = \"0.1.4\"" in (psy_home / "settings.toml").read_text()
            assert '"defaultNetwork": "testnet"' in (psy_home / "config.json").read_text()
            if shell == "fish":
                assert (psy_home / "keystore/placeholder").read_text() == "inert fixture, not a key\n"
            assert not list(scratch.iterdir()) and not list((psy_home / "toolchains").glob(".install.*"))
            ordered = [N_BASE + "SHA256SUMS", N_BASE + N_ARCHIVE, C_BASE + "SHA256SUMS", C_BASE + C_ARCHIVE]
            assert [url for url in requests if "/download/" in url] == ordered, requests
            print("PASS", "success", shell, "one request per release component asset", flush=True)

        # Same versions do not imply a usable installation: templates also need
        # the standard library from the active (node-tagged) toolchain directory.
        result, _, (_, home, _, _, scratch) = run(work, "repair-std")
        assert result.returncode == 0, (result.stdout, result.stderr)
        std = home / "toolchains/psy-0.1.2/lib/psy-std/std.psy"
        original = std.read_bytes()
        std.unlink()
        log = home.parent / "repair-requests"
        env = dict(HOME=str(home.parent), PATH=str(work / "bin") + ":/usr/bin:/bin",
                   TMPDIR=str(scratch), FIXTURE="pass", SOURCE_FILES=str(ROOT),
                   PSY_COMPILER_REPO="fixture/compiler",
                   RELEASE_FILES=str(work / "dist"), REQUESTS=str(log))
        for repair in (True, False):
            log.write_text("")
            result = subprocess.run([home / "bin/psyup", "update"], cwd=home.parent, env=env,
                                    capture_output=True, text=True, timeout=20)
            assert result.returncode == 0, (result.stdout, result.stderr)
            assert std.is_file() and std.read_bytes() == original, result.stdout
            downloads = [u for u in log.read_text().splitlines() if "/download/" in u]
            expected = [N_BASE + "SHA256SUMS", N_BASE + N_ARCHIVE, C_BASE + "SHA256SUMS", C_BASE + C_ARCHIVE]
            assert downloads == (expected if repair else []), downloads
            assert ("already up to date" in result.stdout) == (not repair), result.stdout
        print("PASS update repairs missing bundled std; healthy recheck skips downloads")


if __name__ == "__main__":
    main()
