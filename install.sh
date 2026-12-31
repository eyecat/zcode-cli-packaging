#!/usr/bin/env bash
set -euo pipefail

repo=https://github.com/eyecat/zcode-cli-packaging
version=
assets=
install_dir=${ZCODE_CLI_INSTALL_DIR:-$HOME/.local/share/zcode-cli}
bin_dir=${ZCODE_CLI_BIN_DIR:-$HOME/.local/bin}
fail() { printf 'zcode install: %s\n' "$*" >&2; exit 1; }
while [[ $# -gt 0 ]]; do
  case $1 in
    --version) [[ $# -gt 1 ]] || fail 'Missing version.'; version=$2; shift 2 ;;
    --asset-dir) [[ $# -gt 1 ]] || fail 'Missing asset directory.'; assets=$2; shift 2 ;;
    -h|--help) printf 'Usage: bash install.sh [--version X.Y.Z] [--asset-dir DIR]\n'; exit 0 ;;
    *) fail "Unknown argument: $1" ;;
  esac
done
case $(uname -s) in Darwin) os=darwin ;; Linux) os=linux ;; *) fail 'Use the installer for your operating system.' ;; esac
case $(uname -m) in arm64|aarch64) arch=arm64 ;; x86_64) arch=x64 ;; *) fail 'Unsupported CPU architecture.' ;; esac
if [[ $os == linux ]]; then
  getconf GNU_LIBC_VERSION >/dev/null 2>&1 || fail 'This Linux package requires glibc.'
fi
curl_https() { curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' "$@"; }
if [[ -z $version ]]; then
  [[ -z $assets ]] || fail '--asset-dir requires --version.'
  latest=$(curl_https --head --output /dev/null --write-out '%{url_effective}' "$repo/releases/latest")
  [[ $latest == "$repo/releases/tag/"* ]] || fail 'Could not resolve the latest GitHub release.'
  version=${latest##*/}
fi
tag=$version
version=${tag#v}
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Expected a release version such as 4.2.0.'
asset="zcode-v$version-$os-$arch.tar.gz"
[[ $install_dir == /* && $bin_dir == /* ]] || fail 'Installation directories must be absolute.'
umask 022
mkdir -p "$install_dir" "$bin_dir"
install_dir=$(cd -- "$install_dir" && pwd -P)
bin_dir=$(cd -- "$bin_dir" && pwd -P)
launcher="$bin_dir/zcode"
lock="$install_dir/.install-lock"
mkdir "$lock" 2>/dev/null || fail "Another install may be running ($lock)."
stage= shim=
trap 'if [[ -n $stage ]]; then rm -rf -- "$stage"; fi; if [[ -n $shim ]]; then rm -f -- "$shim"; fi; rmdir -- "$lock"' EXIT
if [[ -e $launcher || -L $launcher ]]; then
  [[ -f $launcher && ! -L $launcher ]] || fail "Existing launcher preserved: $launcher"
  if ! grep -Fxq '# zcode-cli-packaging launcher' "$launcher"; then
    # Recognize the original two-line user-local launcher from this project.
    legacy=false
    for old in "$install_dir"/[0-9]*; do
      [[ -x $old/bin/zcode ]] || continue
      if cmp -s "$launcher" <(printf '#!/bin/sh\nexec "%s/bin/zcode" "$@"\n' "$old"); then legacy=true; break; fi
    done
    [[ $legacy == true ]] || fail "Existing launcher preserved: $launcher"
  fi
fi
stage=$(mktemp -d "$install_dir/.stage.XXXXXXXX")
if [[ -n $assets ]]; then
  cp -- "$assets/$asset" "$assets/$asset.sha256" "$stage/"
else
  base="$repo/releases/download/$tag"
  curl_https --output "$stage/$asset" "$base/$asset"
  curl_https --output "$stage/$asset.sha256" "$base/$asset.sha256"
fi
expected=$(cat "$stage/$asset.sha256")
[[ $expected =~ ^[0-9a-f]{64}$ ]] || fail 'Release checksum file is invalid.'
if command -v sha256sum >/dev/null; then actual=$(sha256sum < "$stage/$asset"); else actual=$(shasum -a 256 < "$stage/$asset"); fi
[[ ${actual%% *} == "$expected" ]] || fail 'Archive checksum mismatch.'
# A rebuild can coexist with a previously installed copy of the same version.
destination="$install_dir/$version-$expected"
if [[ -e $destination || -L $destination ]]; then
  [[ ! -L $destination && -f $destination/.release-sha256 ]] &&
    cmp -s "$destination/.release-sha256" "$stage/$asset.sha256" || fail "Existing version directory preserved: $destination"
  candidate=$destination
else
  tar -xzf "$stage/$asset" -C "$stage"
  candidate="$stage/zcode"
fi
[[ -x $candidate/runtime/node && -x $candidate/bin/zcode ]] || fail 'Archive is missing its bundled runtime or launcher.'
[[ $("$candidate/bin/zcode" --version) == "$version" ]] || fail 'Installed launcher reported the wrong version.'
"$candidate/bin/zcode" --web --help >/dev/null
if [[ $candidate != "$destination" ]]; then
  cp -- "$stage/$asset.sha256" "$candidate/.release-sha256"
  mv -- "$candidate" "$destination"
fi
shim=$(mktemp "$bin_dir/.zcode.XXXXXXXX")
printf '#!/bin/bash\n# zcode-cli-packaging launcher\nexec %q "$@"\n' "$destination/bin/zcode" > "$shim"
chmod 755 "$shim"
mv -f -- "$shim" "$launcher"
printf 'Installed ZCode %s at %s\n' "$version" "$launcher"
case ":$PATH:" in *":$bin_dir:"*) ;; *) printf 'Add %s to PATH or run %s directly.\n' "$bin_dir" "$launcher" ;; esac
