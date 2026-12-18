#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 \
  "$root/Shared/ConnectionInput.swift" "$root/Shared/ConfigurationImport.swift" \
  "$root/Tests/ConfigurationImportRegression.swift" -o "$scratch/configuration-import-tests"
"$scratch/configuration-import-tests"
