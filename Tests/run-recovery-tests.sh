#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
build=$(mktemp -d)
trap 'rm -rf -- "$build"' EXIT HUP INT TERM
compiler=${SWIFTC:-swiftc}

if ! command -v "$compiler" >/dev/null 2>&1; then
    echo "Swift compiler not found. Use Xcode Command Line Tools or Swift toolchain; optionally set SWIFTC to swiftc." >&2
    exit 1
fi

"$compiler" -swift-version 5 -module-cache-path "$build/ModuleCache" \
    "$root/FreeTurnTunnel/RecoveryController.swift" "$root/Tests/RecoveryRegression.swift" \
    -o "$build/recovery-regression"
"$build/recovery-regression"
