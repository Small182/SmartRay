#!/bin/bash
set -euo pipefail
app="$1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
name=vits-piper-uk_UA-ukrainian_tts-medium
curl --fail --location --retry 3 --output "$tmp/model.tar.bz2" "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/$name.tar.bz2"
tar -xjf "$tmp/model.tar.bz2" -C "$tmp"
test -s "$tmp/$name/uk_UA-ukrainian_tts-medium.onnx"
test -s "$tmp/$name/tokens.txt"
mkdir -p "$app/PiperUK"
cp -R "$tmp/$name/." "$app/PiperUK/"
curl --fail --location --retry 3 -o "$app/PiperUK/PIPER-MODEL-CARD.txt" https://huggingface.co/rhasspy/piper-voices/resolve/main/uk/uk_UA/ukrainian_tts/medium/MODEL_CARD
curl --fail --location --retry 3 -o "$app/PiperUK/PIPER-LICENSE.txt" https://huggingface.co/rhasspy/piper-voices/resolve/main/LICENSE
curl --fail --location --retry 3 -o "$app/PiperUK/SHERPA-LICENSE.txt" https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v1.13.8/LICENSE
