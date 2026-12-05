#!/bin/sh
# Runs SwiftPM with every cache, config and temp path inside the repo, so a build or test
# writes nothing to the home folder.   Usage: Scripts/swiftpm.sh build | test | ...
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export TMPDIR="$ROOT/.build/tmp"
# SwiftPM creates ~/.swiftpm and ~/Library/org.swift.swiftpm even when every path flag
# below is given, so it gets its own home inside the repo as well.
export HOME="$ROOT/.build/home"
export CFFIXED_USER_HOME="$HOME"
export CLANG_MODULE_CACHE_PATH="$ROOT/.build/clang-module-cache"
mkdir -p "$TMPDIR" "$HOME"
cmd="$1"; shift
exec swift "$cmd" \
    --package-path "$ROOT" \
    --scratch-path "$ROOT/.build" \
    --cache-path "$ROOT/.build/spm-cache" \
    --config-path "$ROOT/.build/spm-config" \
    --security-path "$ROOT/.build/spm-security" \
    --manifest-cache local \
    "$@"
