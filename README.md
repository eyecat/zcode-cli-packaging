# zcode-cli-packaging

Self-contained, zero-patch packaging for ZCode v4.2.0. `upstream.lock` pins the public ZCode source commit, makes the official Node.js 24.14.0 archive verifiable against the Node.js release manifest, and pins pnpm 10.33.2 to its npm registry integrity value.

## Install from GitHub Releases

The commands below require a published release in `eyecat/zcode-cli-packaging` with publicly reachable assets. They download a prebuilt package and check its SHA-256 before installing. The package includes Node and the required ZCode runtime dependencies.

### macOS and Linux

Install the latest release:

```bash
curl --proto '=https' --proto-redir '=https' -fsSL https://github.com/eyecat/zcode-cli-packaging/releases/latest/download/install.sh -o ./zcode-install.sh && bash ./zcode-install.sh
```

Install a specific release:

```bash
curl --proto '=https' --proto-redir '=https' -fsSL https://github.com/eyecat/zcode-cli-packaging/releases/download/4.2.0/install.sh -o ./zcode-install.sh && bash ./zcode-install.sh --version 4.2.0
```

Packages go under `~/.local/share/zcode-cli` and the launcher goes in `~/.local/bin/zcode`. Add `~/.local/bin` to `PATH` if needed. Linux targets glibc. The CI matrix uses Ubuntu 22.04 as its Linux test baseline. Alpine and other musl installations are outside that matrix.

### Windows

Run in Windows PowerShell 5.1 or newer. Install the latest release:

```powershell
Invoke-WebRequest -UseBasicParsing -Uri https://github.com/eyecat/zcode-cli-packaging/releases/latest/download/install.ps1 -OutFile .\zcode-install.ps1 -ErrorAction Stop; powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\zcode-install.ps1
```

Install a specific release:

```powershell
Invoke-WebRequest -UseBasicParsing -Uri https://github.com/eyecat/zcode-cli-packaging/releases/download/4.2.0/install.ps1 -OutFile .\zcode-install.ps1 -ErrorAction Stop; powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\zcode-install.ps1 -Version 4.2.0
```

Packages go under `%LOCALAPPDATA%\ZCode\CLI`, and the installer adds `%LOCALAPPDATA%\ZCode\bin` to your user `PATH`. Open a new terminal to pick up that change. The PowerShell execution policy override applies to the installer process.

Run `zcode` from your project, or `zcode --web --no-open` for local Web mode. Installers keep earlier version directories and switch their launcher after validating the new copy. Running the installer for a previously published version switches back to it. Existing launcher files from other tools are rejected.

## CI and releases

The [GitHub Actions workflow](.github/workflows/packages.yml) builds x64 and arm64 on native macOS, Linux, and Windows runners. Pull requests and manual runs produce workflow artifacts. Pushing a version tag also starts the release job after the build matrix passes. Each target has to pass installer and runtime checks before its upload. CI starts the installed launcher with isolated app data and with system Node and package managers absent from `PATH`. It checks the installed CLI’s version and help output and requires each command to exit successfully within 30 seconds. It also checks native imports and local Web HTTP and WebSocket startup, then stops the Web process. Linux checks that a PTY resize reaches the child process. On Windows the wrapper builds upstream’s CLI, server, and Web components before calling `build:zcode --skip-build` because upstream invokes pnpm by name from Node without a Windows shell.

For CI artifacts downloaded from a workflow run, extract the GitHub artifact ZIP first so the package and its `.sha256` file are side by side. Use `bash install.sh --version 4.2.0 --asset-dir /absolute/path/to/assets` on macOS or Linux, or `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Version 4.2.0 -AssetDirectory C:\path\to\assets` on Windows. This path works without a published release.

To release, merge the packaging changes into `main`, then push a version tag pointing at that merged commit. Use `4.2.0` for the current lock. Tags in the form `v4.2.0` also work. Use one tag per version. The workflow checks the tag against `upstream.lock` and verifies the tagged commit is on `main` before building. Once all six jobs pass, GitHub publishes one release on that tag with the six packages, six SHA-256 files, and both installers. A failed build or smoke test blocks publication.

For future releases, update `upstream.lock` with the new version and its verified upstream commit before merging and tagging. For anonymous install commands, the GitHub Release assets must be publicly reachable.

## Install and test a local macOS archive

From the packaging worktree, run this against the existing macOS arm64 archive:

```bash
bash scripts/package.sh install-test
```

The command extracts a fresh copy under `.zcode-work/install-test.*/zcode`, runs the installed launcher and upstream smoke checks offline, and prints the launch command after both pass. Paste that command from the project you want to open. It keeps your personal test data under that installation, separate from the smoke test’s disposable app data. Add `--web --no-open` for local Web mode.

An optional archive path follows `install-test`. The default is `.zcode-work/artifacts/zcode-v4.2.0-darwin-arm64.tar.gz`. The test uses the pinned upstream smoke script from the worktree’s cached checkout. Run `bash scripts/package.sh build` first if you need to produce the archive and fetch the pinned source. Earlier archives can include `ssh2` test fixtures and will fail the current smoke check. A fresh build at the pinned revision omits the test directory while keeping the package’s runtime files.

The current source pin produces CLI v4.2.0. Using the same ZCode data directory does not establish compatibility with a newer Desktop release. The isolated smoke test never opens the live Desktop profile.

For manual installation on another Apple Silicon Mac, extract the archive with Finder or `tar -xzf`, keep the whole `zcode` directory together, and run its `bin/zcode` from your project directory. The launcher uses the included `runtime/node`.

## Build and smoke-test

Run from this repository on native Apple Silicon macOS with Apple Command Line Tools and network access to public build inputs. The wrapper fetches ZCode by commit, verifies the detached revision and package version, and uses worktree-local copies of the pinned build tools. It uses the upstream lockfile for the dependency install and then runs the documented `pnpm build:zcode` route with a reserved `.invalid` download URL for local packaging. Build commands run with an isolated home and store. The upstream workspace install runs its own lifecycle scripts and can fetch desktop or native build dependencies.

```bash
bash scripts/package.sh verify-source
bash scripts/package.sh build
bash scripts/package.sh smoke
```

`build` includes source verification and emits `packages/shared/dist` with upstream’s TypeScript command before packaging. The TUI asset collector requires that output. `smoke` accepts an optional archive path and defaults to `.zcode-work/artifacts/zcode-v4.2.0-darwin-arm64.tar.gz`. It runs the extracted launcher with a macOS-only `PATH` and loopback-only networking, then runs upstream’s native TUI and Web smoke test using the extracted Node. The test workspace and application data are separate from both source trees during execution. It starts with a fresh home, uses a private test-only credential storage file, and sends no model prompt. The smoke also checks that both the server and agent can load the bundled macOS Keychain binding.

## Run an extracted archive

After the build and smoke test succeed, extract the archive into a directory of your choice. From the project you want ZCode to open, run the extracted `zcode/bin/zcode` by path.

```bash
# Run these from the packaging repo to extract into an ignored local directory.
mkdir -p .zcode-work/local-v4.2.0
tar -xzf .zcode-work/artifacts/zcode-v4.2.0-darwin-arm64.tar.gz -C .zcode-work/local-v4.2.0
./.zcode-work/local-v4.2.0/zcode/bin/zcode --version
./.zcode-work/local-v4.2.0/zcode/bin/zcode               # TUI
./.zcode-work/local-v4.2.0/zcode/bin/zcode --web --no-open
```

`bin/zcode` uses `runtime/node` from the extracted archive. Keep the directory together when moving it. Set `ZCODE_DATA_BASE_DIR` to use a separate application data location. The layout preserves upstream’s CLI, Web, and native runtime files and includes the bundled Node license.

[Upstream build documentation](https://github.com/zai-org/ZCode/blob/82a618d43999f50b22115cfba5d602ec2c6b9e8b/README.en.md#L167-L194) · [Distribution and smoke-test specification](https://github.com/zai-org/ZCode/blob/82a618d43999f50b22115cfba5d602ec2c6b9e8b/specs/zcode-unified-distribution.md) · [Official Node.js checksums](https://nodejs.org/dist/v24.14.0/SHASUMS256.txt)
