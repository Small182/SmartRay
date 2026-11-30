#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build-deps
dest="$PWD/.build-deps/llama.xcframework"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl --fail --location --retry 2 --connect-timeout 20 -o "$tmp/llama.zip" https://github.com/ggml-org/llama.cpp/releases/download/b11960/llama-b11960-xcframework.zip
echo "feba05e0b7cb5e682ae3354abb455bf9723ae2cc95c69e24d073264e6a34d759  $tmp/llama.zip" | shasum -a 256 -c -
ditto -x -k "$tmp/llama.zip" "$tmp/extracted"
framework="$(find "$tmp/extracted" -type d -name llama.xcframework -print -quit)"
test -n "$framework"
test -f "$framework/ios-arm64/llama.framework/Headers/mtmd.h"
rm -rf "$dest"
ditto "$framework" "$dest"
