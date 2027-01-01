#!/bin/bash
set -euo pipefail

fail() { printf 'zcode packaging: %s\n' "$*" >&2; exit 1; }
note() { printf '[zcode packaging] %s\n' "$*"; }

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
. "$root/upstream.lock"
work="$root/.zcode-work"
source_dir="$work/source/$ZCODE_COMMIT"
case $(uname -s) in
  Darwin) os=darwin ;;
  Linux) os=linux ;;
  MINGW*|MSYS*) os=win32 ;;
  *) fail 'Unsupported build operating system.' ;;
esac
case $(uname -m) in
  arm64|aarch64) arch=arm64 ;;
  x86_64|amd64) arch=x64 ;;
  *) fail 'Unsupported build CPU architecture.' ;;
esac
if [[ $os == win32 ]]; then
  # An emulated Git Bash can report x64 even on a native Windows ARM64 runner.
  case ${ZCODE_PACKAGE_TARGET:-} in
    win32-arm64) arch=arm64 ;;
    win32-x64) arch=x64 ;;
    '')
      if [[ ${PROCESSOR_ARCHITEW6432:-${PROCESSOR_ARCHITECTURE:-}} == ARM64 ]]; then arch=arm64; fi
      ;;
  esac
fi
[[ ${ZCODE_PACKAGE_TARGET:-$os-$arch} == "$os-$arch" ]] \
  || fail "Requested target $ZCODE_PACKAGE_TARGET does not match $os-$arch."
extension=tar.gz
node_platform=$os
keyring_target=$os-$arch
if [[ $os == win32 ]]; then
  extension=zip
  node_platform=win
  keyring_target+=-msvc
  windows_system_dir="$(cygpath -u "${SYSTEMROOT:-C:\Windows}")/System32"
  windows_tar="$windows_system_dir/tar.exe"
elif [[ $os == linux ]]; then
  keyring_target+=-gnu
fi
release_name="zcode-v$ZCODE_VERSION-$os-$arch"
output="$work/artifacts/$release_name.$extension"
tools_dir="$work/tools"
node_dir="$tools_dir/node-$NODE_VERSION-$os-$arch"
pnpm_dir="$tools_dir/pnpm-$PNPM_VERSION-$os"
system_path=/usr/bin:/bin:/usr/sbin:/sbin
write_profile='(version 1) (allow default)
(deny file-write*)
(allow file-write* (subpath (param "WORK")) (literal "/dev/null"))'

usage() {
  printf 'Usage: bash scripts/package.sh {verify-source|build|smoke [archive.tar.gz]|install-test [archive.tar.gz]}\n'
}

case ${1:-} in
  verify-source|build) [[ $# == 1 ]] || fail "$(usage)" ;;
  smoke|install-test) [[ $# -le 2 ]] || fail "$(usage)" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
[[ ! -L $work ]] || fail "Expected a local work directory at $work."
mkdir -p "$work"

isolated() {
  local -a guard clean_env
  local home="$work/home" tmp="$work/tmp" cache="$work/cache" env_path="$system_path"
  guard=()
  clean_env=(-i)
  if [[ $os == darwin ]]; then
    guard=(/usr/bin/sandbox-exec -D WORK="$work" -p "$write_profile")
  elif [[ $os == win32 ]]; then
    # Preserve the Windows SDK/toolchain environment, with local build homes and caches.
    clean_env=()
    env_path=$PATH
    home=$(cygpath -am "$home")
    tmp=$(cygpath -am "$tmp")
    cache=$(cygpath -am "$cache")
    export LOCALAPPDATA="$home/AppData/Local" APPDATA="$home/AppData/Roaming" USERPROFILE="$home"
  fi
  /usr/bin/env "${clean_env[@]+${clean_env[@]}}" PATH="$node_dir/bin:$pnpm_dir/bin:$env_path" \
    HOME="$home" TMPDIR="$tmp" TEMP="$tmp" TMP="$tmp" XDG_CACHE_HOME="$cache" \
    XDG_CONFIG_HOME="$work/config" XDG_DATA_HOME="$work/data" XDG_STATE_HOME="$work/state" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    CI=1 HUSKY=0 COPYFILE_DISABLE=1 NODE_COMPILE_CACHE="$cache/node-compile" \
    npm_config_cache="$cache/npm" npm_config_devdir="$cache/node-gyp" \
    npm_config_registry=https://registry.npmjs.org \
    "${guard[@]+${guard[@]}}" "$@"
}

verify_checkout() {
  local actual status
  actual=$(isolated git -C "$source_dir" rev-parse HEAD) || fail 'Run verify-source first.'
  [[ $actual == "$ZCODE_COMMIT" ]] || fail "Cached checkout is $actual, expected $ZCODE_COMMIT."
  status=$(isolated git -C "$source_dir" status --porcelain --untracked-files=all) \
    || fail "Could not check source status in $source_dir."
  [[ -z $status ]] || fail "Unexpected source changes in $source_dir."
  [[ ! -e $source_dir/.env && ! -L $source_dir/.env && ! -e $source_dir/.env.local && ! -L $source_dir/.env.local ]] \
    || fail 'The upstream checkout contains local environment overrides.'
  note "Verified v$ZCODE_VERSION at $actual with no source changes"
}

fetch_source() {
  local actual
  if [[ ! -e $source_dir/.git/HEAD ]] || ! isolated git -C "$source_dir" rev-parse --verify --quiet HEAD >/dev/null; then
    mkdir -p "$source_dir"
    isolated git -C "$source_dir" init --quiet --template=
    note "Fetching ZCode $ZCODE_VERSION at $ZCODE_COMMIT from $ZCODE_REPO"
    isolated git -C "$source_dir" fetch --depth=1 --no-tags "$ZCODE_REPO" "$ZCODE_COMMIT"
    actual=$(isolated git -C "$source_dir" rev-parse 'FETCH_HEAD^{commit}')
    [[ $actual == "$ZCODE_COMMIT" ]] || fail "Public source resolved to $actual, expected $ZCODE_COMMIT."
    isolated git -C "$source_dir" checkout --quiet --detach "$ZCODE_COMMIT"
  fi
  verify_checkout
}

hash_file() {
  local digest
  if [[ $os == darwin ]]; then
    digest=$(/usr/bin/shasum -a "$1" < "$2") || return
  elif [[ $1 == 256 ]]; then
    digest=$(sha256sum < "$2") || return
  else
    digest=$(sha512sum < "$2") || return
  fi
  printf '%s\n' "${digest%% *}"
}

fetch_archive() {
  local url=$1 archive=$2 algorithm=$3 expected=$4 actual
  if [[ ! -f $archive ]]; then
    note "Downloading $url"
    isolated curl --disable --fail --location --silent --show-error --retry 2 \
      --proto '=https' --proto-redir '=https' --output "$archive.part" "$url"
    mv "$archive.part" "$archive"
  fi
  actual=$(hash_file "$algorithm" "$archive")
  [[ $actual == "$expected" ]] || fail "Checksum mismatch for $archive."
  note "Verified SHA-$algorithm for ${archive##*/}"
}

prepare_tools() {
  local node_name="node-v$NODE_VERSION-$node_platform-$arch" pnpm_name="pnpm-$PNPM_VERSION.tgz"
  local hash_var archive
  hash_var=$(printf 'NODE_%s_%s_SHA256' "$os" "$arch" | tr '[:lower:]' '[:upper:]')
  archive="$tools_dir/$node_name.$extension"
  fetch_archive "https://nodejs.org/dist/v$NODE_VERSION/$node_name.$extension" "$archive" 256 "${!hash_var}"
  fetch_archive "https://registry.npmjs.org/pnpm/-/$pnpm_name" "$tools_dir/$pnpm_name" 512 "$PNPM_SHA512"
  mkdir -p "$node_dir/bin" "$pnpm_dir"
  if [[ $os == win32 ]]; then
    "$windows_tar" -xf "$archive" -C "$node_dir/bin" --strip-components 1 "$node_name/node.exe" "$node_name/LICENSE"
  else
    isolated tar -xzf "$archive" -C "$node_dir" --strip-components 1 "$node_name/bin/node" "$node_name/LICENSE"
  fi
  isolated tar -xzf "$tools_dir/$pnpm_name" -C "$pnpm_dir" --strip-components 1
  if [[ $os == win32 ]]; then
    printf '%s\r\n' '@echo off' 'node "%~dp0pnpm.cjs" %*' > "$pnpm_dir/bin/pnpm.cmd"
    printf '%s\n' '#!/bin/sh' 'exec node "$(dirname "$0")/pnpm.cjs" "$@"' > "$pnpm_dir/bin/pnpm"
    chmod +x "$pnpm_dir/bin/pnpm"
  else
    [[ -L $pnpm_dir/bin/pnpm ]] || ln -s pnpm.cjs "$pnpm_dir/bin/pnpm"
  fi
  [[ $(isolated node -p '`${process.version} ${process.platform} ${process.arch}`') == "v$NODE_VERSION $os $arch" ]] \
    || fail 'The local Node binary does not match the runtime pin.'
  [[ $(isolated pnpm --version) == "$PNPM_VERSION" ]] || fail 'The local pnpm does not match the build pin.'
  grep -Fxq "node = \"$NODE_VERSION\"" "$source_dir/mise.toml" || fail 'Node pin differs from upstream mise.toml.'
  grep -Fxq "pnpm = \"$PNPM_VERSION\"" "$source_dir/mise.toml" || fail 'pnpm pin differs from upstream mise.toml.'
  note "Using Node $NODE_VERSION and pnpm $PNPM_VERSION on $os/$arch"
}

build() {
  local stage upstream_archive
  fetch_source
  prepare_tools
  stage=$(mktemp -d "$work/build.XXXXXXXX")
  (
    cd -- "$source_dir"
    [[ $(isolated node -p 'require("./package.json").version') == "$ZCODE_VERSION" ]] \
      || fail 'Public checkout package.json version differs from the source lock.'
    isolated node scripts/check-workspace-freshness.mjs --no-fetch
    # pnpm 10 can race while copying built dependencies into nested hoisted locations.
    note 'Running pnpm install --frozen-lockfile --child-concurrency=1'
    isolated pnpm install --frozen-lockfile --child-concurrency=1 --store-dir "$work/store"
    # The TUI asset collector requires this package's runtime emit, which has no build script.
    note 'Running pnpm exec tsc -b packages/shared --force'
    isolated pnpm exec tsc -b packages/shared --force
    note 'Running pnpm build:zcode --base-url https://example.invalid/zcode/ --out-dir <worktree staging directory>'
    # tsx uses a Unix socket under TMPDIR; a relative path fits macOS's socket limit.
    if [[ $os == win32 ]]; then
      # Upstream calls spawnSync("pnpm") without a Windows shell. Build its three components
      # using the pnpm shim, then use the upstream packager's documented assembly-only mode.
      isolated pnpm --filter '@zcode/cli...' build
      isolated pnpm --filter @zcode/server build
      isolated pnpm --filter @zcode/web build
      # Node resolves archive paths to drive-letter paths. Use Windows bsdtar for
      # upstream's bare tar call because Git Bash's GNU tar treats the drive as a remote host.
      PATH="$windows_system_dir:$PATH" isolated pnpm build:zcode --skip-build \
        --base-url https://example.invalid/zcode/ --out-dir "$stage/upstream"
    else
      isolated /usr/bin/env TMPDIR=. TSX_DISABLE_CACHE=1 \
        pnpm build:zcode --base-url https://example.invalid/zcode/ --out-dir "$stage/upstream"
    fi
  )
  verify_checkout
  upstream_archive="$stage/upstream/releases/$ZCODE_VERSION/zcode-$ZCODE_VERSION.tar.gz"
  [[ -f $upstream_archive ]] || fail "Expected upstream archive at $upstream_archive."
  mkdir -p "$stage/package" "${output%/*}"
  # ssh2 ships its test suite and sample keys alongside the runtime on npm.
  isolated tar -xzf "$upstream_archive" --exclude 'zcode/node_modules/ssh2/test' -C "$stage/package"
  mkdir -p "$stage/package/zcode/runtime" "$stage/package/zcode/node_modules/@napi-rs"
  # Upstream's server archive omits the dynamically imported keyring package.
  isolated cp -RL "$source_dir/node_modules/@napi-rs/keyring" \
    "$source_dir/node_modules/@napi-rs/keyring-$keyring_target" \
    "$stage/package/zcode/node_modules/@napi-rs/"
  if [[ $os == linux ]]; then
    # Replace the mismatched Linux fallback with the native addon built from the same node-pty as its JS.
    local pty_source="$source_dir/node_modules/node-pty"
    local pty_staged="$stage/package/zcode/node_modules/node-pty"
    isolated node -e 'const [source, staged] = process.argv.slice(1).map(require); if (source.version !== staged.version) process.exit(1)' \
      "$pty_source/package.json" "$pty_staged/package.json" || fail 'The Linux PTY source and packaged JS versions differ.'
    isolated node "$source_dir/node_modules/node-gyp/bin/node-gyp.js" rebuild --directory "$pty_source"
    install -d "$stage/package/zcode/node_modules/node-pty/build/Release" \
      "$stage/package/zcode/node_modules/node-pty/prebuilds/linux-$arch"
    install -m 755 "$source_dir/node_modules/node-pty/build/Release/pty.node" \
      "$stage/package/zcode/node_modules/node-pty/build/Release/pty.node"
    install -m 755 "$source_dir/node_modules/node-pty/build/Release/pty.node" \
      "$stage/package/zcode/node_modules/node-pty/prebuilds/linux-$arch/pty.node"
  fi
  if [[ $os == win32 ]]; then
    install -m 755 "$node_dir/bin/node.exe" "$stage/package/zcode/runtime/node.exe"
    install -m 644 "$node_dir/bin/LICENSE" "$stage/package/zcode/runtime/NODE-LICENSE"
    install -m 644 "$root/scripts/zcode-launcher.cmd" "$stage/package/zcode/bin/zcode.cmd"
    "$windows_tar" -a -cf "$stage/$release_name.$extension" -C "$stage/package" zcode
  else
    install -m 755 "$node_dir/bin/node" "$stage/package/zcode/runtime/node"
    install -m 644 "$node_dir/LICENSE" "$stage/package/zcode/runtime/NODE-LICENSE"
    install -m 755 "$root/scripts/zcode-launcher.sh" "$stage/package/zcode/bin/zcode"
    isolated tar -czf "$stage/$release_name.$extension" -C "$stage/package" zcode
  fi
  mv "$stage/$release_name.$extension" "$output"
  hash_file 256 "$output" > "$output.sha256"
  note "Archive ready for smoke testing: $output"
}

case $1 in
  smoke|install-test)
    archive=${2:-$output}
    [[ -f $archive ]] || fail "Archive not found: $archive. Create it with bash scripts/package.sh build."
    verify_checkout
    [[ $os == darwin ]] || fail 'Use the native CI smoke entry point on Linux and Windows (scripts/ci-smoke.sh).'
    run=$(mktemp -d "$work/$1.XXXXXXXX")
    /bin/bash "$root/scripts/smoke.sh" "$root" "$run" "$source_dir" "$archive" "$NODE_VERSION" "$ZCODE_VERSION"
    if [[ $1 == install-test ]]; then
      note "Installation verified: $run/zcode"
      printf 'To launch from your project directory:\n  ZCODE_DATA_BASE_DIR=%q %q\n' \
        "$run/app-data" "$run/zcode/bin/zcode"
      printf 'For local Web mode, add --web --no-open.\n'
    fi
    ;;
  *)
    lock="$work/build.lock"
    mkdir "$lock" 2>/dev/null || fail "Another build may be running (lock: $lock)."
    trap 'rmdir "$lock"' EXIT
    mkdir -p "$work/home" "$work/tmp" "$tools_dir"
    if [[ $1 == build ]]; then build; else fetch_source; fi
    ;;
esac
