#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
"${SWIFTC:-swiftc}" -swift-version 5 \
  "$root/Shared/ConnectionInput.swift" "$root/Shared/VKSessionInput.swift" "$root/Tests/VKSessionInputRegression.swift" \
  -o "$scratch/vk-session-tests"
"$scratch/vk-session-tests"
