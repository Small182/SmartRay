#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build-deps SmartRay/StressData
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
revision=541d33edf89042913006c50968f91fd48a2b71db
base="https://raw.githubusercontent.com/lang-uk/ukrainian-word-stress/$revision"
curl -fsSL --retry 2 "$base/ukrainian_word_stress/data/stress.trie" -o "$tmp/stress.trie"
curl -fsSL --retry 2 "$base/LICENSE" -o SmartRay/StressData/uk-stress-LICENSE.txt
python3 -m venv "$tmp/venv"
"$tmp/venv/bin/python" -m pip install --disable-pip-version-check marisa-trie==1.3.1
"$tmp/venv/bin/python" scripts/convert-stress.py "$tmp/stress.trie" SmartRay/StressData/uk-stress.sqlite
