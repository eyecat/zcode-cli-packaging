#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
. "$root/upstream.lock"
arch=${1:?target architecture required}
run=$(mktemp -d "$root/.zcode-work/installer-smoke.XXXXXXXX")
mkdir -p "$run/empty-path" "$run/home" "$run/data" "$run/tmp" "$run/workspace"
cp "$root/scripts/installed-smoke.mjs" "$run/installed-smoke.mjs"
export ZCODE_CLI_INSTALL_DIR="$run/runtime" ZCODE_CLI_BIN_DIR="$run/bin"
case $(uname -s) in
  MINGW*|MSYS*)
    export ZCODE_CLI_INSTALL_DIR=$(cygpath -am "$ZCODE_CLI_INSTALL_DIR") ZCODE_CLI_BIN_DIR=$(cygpath -am "$ZCODE_CLI_BIN_DIR")
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root/install.ps1" -Version "$ZCODE_VERSION" \
      -AssetDirectory "$root/.zcode-work/artifacts" -NoPathUpdate
    digest=$(tr -d '\r\n' < "$root/.zcode-work/artifacts/zcode-v$ZCODE_VERSION-win32-$arch.zip.sha256")
    runtime="$ZCODE_CLI_INSTALL_DIR/$ZCODE_VERSION-$digest"
    node="$runtime/runtime/node.exe"
    test_path="$(cygpath -u "$ZCODE_CLI_BIN_DIR"):$(cygpath -u "$SYSTEMROOT")/System32"
    if PATH="$test_path" command -v node npm pnpm >/dev/null; then printf 'Unexpected Node or package manager on PATH\n' >&2; exit 1; fi
    cd "$run/workspace"
    env PATH="$test_path" HOME="$run/home" USERPROFILE="$(cygpath -am "$run/home")" \
      LOCALAPPDATA="$(cygpath -am "$run/home")" APPDATA="$(cygpath -am "$run/home")" \
      TMP="$(cygpath -am "$run/tmp")" TEMP="$(cygpath -am "$run/tmp")" \
      ZCODE_DATA_BASE_DIR="$(cygpath -am "$run/data")" TERM=xterm-256color \
      GIT_CEILING_DIRECTORIES="$(cygpath -am "$run")" NODE_PATH= NODE_OPTIONS= \
      "$node" "$run/installed-smoke.mjs" \
      "$runtime" "$ZCODE_VERSION" "$arch" "$NODE_VERSION" "$ZCODE_CLI_BIN_DIR/zcode.cmd"
    ;;
  *)
    case $(uname -s) in Darwin) os=darwin ;; Linux) os=linux ;; *) exit 1 ;; esac
    bash "$root/install.sh" --version "$ZCODE_VERSION" --asset-dir "$root/.zcode-work/artifacts"
    digest=$(cat "$root/.zcode-work/artifacts/zcode-v$ZCODE_VERSION-$os-$arch.tar.gz.sha256")
    runtime="$ZCODE_CLI_INSTALL_DIR/$ZCODE_VERSION-$digest"
    node="$runtime/runtime/node"
    # Ubuntu images ship system Node. Retain only needed shell tools and the installed entry point.
    for program in stty git awk sed grep dirname; do ln -s "$(command -v "$program")" "$run/empty-path/$program"; done
    test_path="$run/bin:$run/empty-path"
    if PATH="$test_path" command -v node npm pnpm >/dev/null; then printf 'Unexpected Node or package manager on PATH\n' >&2; exit 1; fi
    cd "$run/workspace"
    /usr/bin/env -i PATH="$test_path" HOME="$run/home" TMPDIR="$run/tmp" TERM=xterm-256color \
      ZCODE_DATA_BASE_DIR="$run/data" GIT_CEILING_DIRECTORIES="$run" \
      "$node" "$run/installed-smoke.mjs" "$runtime" "$ZCODE_VERSION" "$arch" "$NODE_VERSION" "$ZCODE_CLI_BIN_DIR/zcode"
    ;;
esac
