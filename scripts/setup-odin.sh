#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

bin_name="odin"
archive_ext="tar.gz"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) platform_key="linux-amd64" ;;
  Linux-aarch64|Linux-arm64) platform_key="linux-arm64" ;;
  Darwin-arm64) platform_key="macos-arm64" ;;
  Darwin-x86_64) platform_key="macos-amd64" ;;
  MINGW*-x86_64|MSYS*-x86_64|CYGWIN*-x86_64)
    platform_key="windows-amd64"
    bin_name="odin.exe"
    archive_ext="zip"
    ;;
  *)
    echo "Unsupported platform $(uname -s)-$(uname -m) for setup-odin.sh." >&2
    exit 1
    ;;
esac

if command -v python3 >/dev/null 2>&1 && python3 --version >/dev/null 2>&1; then
  PYTHON=python3
elif command -v python >/dev/null 2>&1 && python --version >/dev/null 2>&1; then
  PYTHON=python
else
  echo "Missing dependency: python3 (or python)" >&2
  exit 1
fi

command -v curl >/dev/null || { echo "Missing dependency: curl" >&2; exit 1; }
if [[ "$archive_ext" == "tar.gz" ]]; then
  command -v tar >/dev/null || { echo "Missing dependency: tar" >&2; exit 1; }
fi

pin=()
while IFS= read -r line; do
  pin+=("$line")
done < <("$PYTHON" - "$platform_key" "$archive_ext" <<'PY' | tr -d '\r'
import json, sys
key, ext = sys.argv[1], sys.argv[2]
data = json.load(open('awen.lock'))
p = data.get('platforms', {}).get(key)
if p is None:
    version = data['odin']['version']
    url = f"https://github.com/odin-lang/Odin/releases/download/{version}/odin-{key}-{version}.{ext}"
    sha256 = ""
else:
    version = p['version']
    url = p['url']
    sha256 = p.get('sha256', '')
sys.stdout.buffer.write(f"{version}\n{url}\n{sha256}\n".encode('utf-8'))
PY
)

destination=".tools/odin-${pin[0]}"
if [[ -x "$destination/$bin_name" ]]; then
  "$destination/$bin_name" version
  exit 0
fi

mkdir -p .tools
stage=$(mktemp -d ".tools/install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
archive="$stage/odin.$archive_ext"

if [[ $# -eq 1 ]]; then
  cp -- "$1" "$archive"
elif [[ $# -eq 0 ]]; then
  curl --fail --location --retry 3 --connect-timeout 15 "${pin[1]}" --output "$archive"
else
  echo 'Usage: bash scripts/setup-odin.sh [existing-release-archive]' >&2
  exit 1
fi

"$PYTHON" - "$archive" "${pin[2]}" "$platform_key" <<'PY' || {
import hashlib, sys
archive_path, expected, platform_key = sys.argv[1], sys.argv[2].strip(), sys.argv[3]
h = hashlib.sha256()
with open(archive_path, 'rb') as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b''):
        h.update(chunk)
actual = h.hexdigest()
if not expected:
    print(f"Note: {platform_key} sha256 not pinned in awen.lock (got {actual}).", file=sys.stderr)
elif actual != expected:
    print(f"Odin release checksum mismatch (expected {expected}, got {actual}); nothing installed.", file=sys.stderr)
    sys.exit(1)
PY
  exit 1
}

mkdir "$stage/unpacked"
if [[ "$archive_ext" == "zip" ]]; then
  "$PYTHON" -m zipfile -e "$archive" "$stage/unpacked"
else
  tar -xzf "$archive" -C "$stage/unpacked"
fi

compiler=$("$PYTHON" - "$stage/unpacked" "$bin_name" <<'PY' | tr -d '\r'
from pathlib import Path
import sys
unpacked_dir, bin_name = sys.argv[1], sys.argv[2]
candidates = [p for p in Path(unpacked_dir).rglob(bin_name) if p.is_file() and (p.parent / 'core').is_dir()]
if len(candidates) != 1:
    sys.exit(f'Expected one {bin_name} compiler beside its core library in the verified archive')
sys.stdout.buffer.write((candidates[0].parent.as_posix() + '\n').encode('utf-8'))
PY
)

"$compiler/$bin_name" version
mv -- "$compiler" "$destination"
echo "Installed Odin at $PWD/$destination/$bin_name"
echo "Use ./scripts/odin.sh for the pinned compiler."
