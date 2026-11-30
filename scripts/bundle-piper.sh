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
# This Ukrainian model consumes characters, not eSpeak phonemes.
curl --fail --location --retry 3 -o "$tmp/voice.json" https://huggingface.co/rhasspy/piper-voices/resolve/main/uk/uk_UA/ukrainian_tts/medium/uk_UA-ukrainian_tts-medium.onnx.json
python3 -m venv "$tmp/venv"
"$tmp/venv/bin/python" -m pip install --quiet onnx==1.19.1
"$tmp/venv/bin/python" - "$app/PiperUK" "$tmp/voice.json" <<'PYTHON'
import json, sys
from pathlib import Path
import onnx
root = Path(sys.argv[1])
cfg = json.loads(Path(sys.argv[2]).read_text())
assert cfg["phoneme_type"] == "text"
ids = cfg["phoneme_id_map"]
assert all(len(c) == 1 and len(v) == 1 for c, v in ids.items())
model_path = root / "uk_UA-ukrainian_tts-medium.onnx"
model = onnx.load(str(model_path))
meta = {p.key: p.value for p in model.metadata_props}
print("Original Piper metadata:", meta)
meta.update(frontend="characters", add_blank="1", blank_id=str(ids["_"][0]),
            pad_id=str(ids["_"][0]), bos_id=str(ids["^"][0]),
            eos_id=str(ids["$"][0]), use_eos_bos="1")
onnx.helper.set_model_props(model, meta)
onnx.save(model, str(model_path))
(root / "tokens.txt").write_text("".join(f"{c} {v[0]}\n" for c,v in ids.items()), encoding="utf-8")
print("Patched Piper character frontend")
PYTHON
rm -rf "$app/PiperUK/espeak-ng-data"
curl --fail --location --retry 3 -o "$app/PiperUK/PIPER-MODEL-CARD.txt" https://huggingface.co/rhasspy/piper-voices/resolve/main/uk/uk_UA/ukrainian_tts/medium/MODEL_CARD
curl --fail --location --retry 3 -o "$app/PiperUK/PIPER-REPOSITORY-README.md" https://huggingface.co/rhasspy/piper-voices/resolve/main/README.md
printf '%s\n' 'Voice model repository declares MIT; the model card declares CC0 for its training dataset.' 'https://huggingface.co/rhasspy/piper-voices' 'https://creativecommons.org/publicdomain/zero/1.0/' > "$app/PiperUK/PIPER-LICENSE-NOTICE.txt"
curl --fail --location --retry 3 -o "$app/PiperUK/SHERPA-LICENSE.txt" https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v1.13.8/LICENSE
