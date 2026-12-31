#!/bin/sh
set -eu

bin=$(CDPATH='' cd -- "$(/usr/bin/dirname -- "$0")" && pwd -P)
exec "$bin/../runtime/node" "$bin/zcode.mjs" "$@"
