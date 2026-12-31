#!/bin/bash
set -euo pipefail

root=$1
run=$2
source_dir=$3
archive=$4
node_version=$5
zcode_version=$6

printf '[zcode packaging] Install and smoke directory: %s\n' "$run"
mkdir -p "$run/home" "$run/tmp" "$run/workspace" "$run/data"
cp -- "$archive" "$run/release.tar.gz"
cp -- "$source_dir/scripts/zcode-distribution-smoke.mjs" "$run/upstream-smoke.mjs"

# Allow the test its own files and loopback Web server, and exclude the build checkout and caches.
profile='(version 1) (allow default)
(deny file-read-data (require-all
  (require-any (subpath (param "ROOT")) (regex #"/node_modules(/|$)"))
  (require-not (subpath (param "RUN")))))
(deny file-write*)
(allow file-write* (subpath (param "RUN")) (literal "/dev/null" "/dev/ptmx" "/dev/tty")
  (regex #"^/dev/ttys[0-9]+$"))
(deny network*)
(allow network-bind (local ip "localhost:*"))
(allow network-inbound (local ip "localhost:*"))
(allow network-outbound (remote ip "localhost:*"))'

cd -- "$run/workspace"
/usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$run/home" TMPDIR="$run/tmp" \
  XDG_CACHE_HOME="$run/cache" XDG_DATA_HOME="$run/data" ZCODE_DATA_BASE_DIR="$run/data" \
  GIT_CEILING_DIRECTORIES="$run" TERM=xterm-256color \
  /usr/bin/sandbox-exec -D ROOT="$root" -D RUN="$run" -p "$profile" \
  /bin/bash -euo pipefail -c '
    run=$1
    node_version=$2
    zcode_version=$3
    for tool in node npm pnpm; do
      if command -v "$tool" >/dev/null; then
        printf "Unexpected tool on the smoke PATH: %s\n" "$tool" >&2
        exit 1
      fi
    done
    printf "[zcode packaging] node, npm and pnpm are absent from PATH\n"
    tar -xzf "$run/release.tar.gz" -C "$run"
    ssh_tests="$run/zcode/node_modules/ssh2/test"
    if [[ -e $ssh_tests || -L $ssh_tests ]]; then
      printf "Archive includes ssh2 test fixtures. Rebuild with bash scripts/package.sh build.\n" >&2
      exit 1
    fi
    launcher="$run/zcode/bin/zcode"
    node="$run/zcode/runtime/node"
    [[ $("$node" -p "[process.version, process.platform, process.arch].join(\":\")") == "v$node_version:darwin:$4" ]]
    [[ $("$launcher" --version) == "$zcode_version" ]]
    "$launcher" --help > "$run/launcher-help.log"
    grep -Fq '\''Web mode: zcode --web'\'' "$run/launcher-help.log"
    "$node" -e '\''
      const { createRequire } = require("node:module");
      const [server, agent] = process.argv.slice(1).map(createRequire);
      if (typeof server("@napi-rs/keyring").AsyncEntry !== "function" ||
          typeof agent("@napi-rs/keyring").AsyncEntry !== "function") process.exit(1);
      if (typeof server("ssh2").Client !== "function") process.exit(1);
    '\'' "$run/zcode/server/entry-http.js" "$run/zcode/agent/zcode.cjs"
    printf "[zcode packaging] Bundled keyring and SSH runtime imports passed\n"

    # Use ZCode’s managed file option to keep test credentials out of the host Keychain.
    export ZCODE_CREDENTIAL_SECRET_FILE="$run/data/credential-secret"
    "$node" -e '\''
      const { randomBytes } = require("node:crypto");
      const { writeFileSync } = require("node:fs");
      writeFileSync(process.env.ZCODE_CREDENTIAL_SECRET_FILE, randomBytes(32).toString("hex"), { mode: 0o600, flag: "wx" });
    '\''

    # Exercise startup through the user-facing launcher. The upstream smoke also covers native TUI and Web behavior.
    "$launcher" --web --no-open > "$run/launcher-web.log" 2>&1 &
    web_pid=$!
    trap '\''kill "$web_pid" 2>/dev/null || true; wait "$web_pid" 2>/dev/null || true'\'' EXIT
    ready=false
    for ((attempt=0; attempt<80; attempt++)); do
      if ! kill -0 "$web_pid" 2>/dev/null; then break; fi
      url=$(awk '\''$1 == "Local:" { print $2; exit }'\'' "$run/launcher-web.log")
      if [[ $url == http://127.0.0.1:* ]] && curl --silent --fail --max-time 1 "${url}api/server-info" > "$run/server-info.json"; then
        "$node" -e '\''const fs = require("node:fs"); const info = JSON.parse(fs.readFileSync(process.argv[1], "utf8")); if (info.workspaces[0].path !== process.cwd()) process.exit(1);'\'' "$run/server-info.json"
        ready=true
        break
      fi
      sleep 0.25
    done
    if [[ $ready != true ]]; then
      /bin/cat "$run/launcher-web.log" >&2
      exit 1
    fi
    kill -TERM "$web_pid"
    wait "$web_pid"
    trap - EXIT
    printf "[zcode packaging] Launcher version, CLI help, Web startup, workspace and shutdown passed\n"
    "$node" "$run/upstream-smoke.mjs" "$run/release.tar.gz"
  ' smoke "$run" "$node_version" "$zcode_version" "$(uname -m | sed 's/^x86_64$/x64/')"
