#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build-deps
root="$PWD/.build-deps/supertonic"
rm -rf "$root"
git clone --no-checkout https://github.com/onethreeeseven/supertonic.swift.git "$root"
git -C "$root" checkout --detach e26051d312031b0c1238f6114ab4ce899c31a148
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
archive="$tmp/ort.zip"
if curl --fail --location --connect-timeout 10 --output "$archive" https://download.onnxruntime.ai/pod-archive-onnxruntime-c-1.24.2.zip && echo "f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54  $archive" | shasum -a 256 -c -; then
  cp "$archive" "$root/onnxruntime.zip"
else
  echo "Using Microsoft ONNX Runtime 1.24.2 from official NuGet registry"
  url=https://api.nuget.org/v3-flatcontainer/microsoft.ml.onnxruntime/1.24.2/microsoft.ml.onnxruntime.1.24.2.nupkg
  curl --fail --location --retry 2 --connect-timeout 20 --output "$tmp/ort.nupkg" "$url"
  python3 - "$tmp" "$root" <<'PY'
import io, pathlib, sys, zipfile, plistlib
tmp, root = map(pathlib.Path, sys.argv[1:])
with zipfile.ZipFile(tmp/"ort.nupkg") as z:
    candidates = [x for x in z.namelist() if x.lower().endswith("onnxruntime.xcframework.zip") and "/ios/" in x.lower()]
    assert len(candidates) == 1, candidates
    with zipfile.ZipFile(io.BytesIO(z.read(candidates[0]))) as inner:
        for name in inner.namelist():
            path = pathlib.PurePosixPath(name)
            assert not path.is_absolute() and ".." not in path.parts
        inner.extractall(tmp/"xc")
frameworks = list((tmp/"xc").rglob("onnxruntime.xcframework"))
assert len(frameworks) == 1, frameworks
framework = frameworks[0]
metadata = plistlib.loads((framework/"Info.plist").read_bytes())
assert any(x.get("SupportedPlatform") == "ios" and not x.get("SupportedPlatformVariant") and "arm64" in x.get("SupportedArchitectures",[]) for x in metadata["AvailableLibraries"])
import shutil
shutil.copytree(framework, root/"onnxruntime.xcframework")
print("Prepared official NuGet iOS ARM64 XCFramework")
PY
fi
python3 - "$root" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
p = root/"Package.swift"
s = p.read_text()
old = 'url: "https://download.onnxruntime.ai/pod-archive-onnxruntime-c-1.24.2.zip",\n            checksum: "f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54"'
assert old in s
local = "onnxruntime.zip" if (root/"onnxruntime.zip").is_file() else "onnxruntime.xcframework"
p.write_text(s.replace(old, 'path: "'+local+'"'))
PY

# Only send combining acute accents if the downloaded voice model can encode them.
python3 - "$root" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])/"Sources/Supertonic/TextProcessor.swift"
s = p.read_text()
old = "let normalized = Self.normalize(text)"
new = """let normalized = String(String.UnicodeScalarView(Self.normalize(text).unicodeScalars.filter {
            guard $0.value == 0x301 else { return true }
            let i = Int($0.value)
            return i < indexer.count && indexer[i] >= 0
        }))"""
assert old in s
p.write_text(s.replace(old, new, 1))
PY
