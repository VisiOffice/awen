#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if command -v python3 >/dev/null 2>&1 && python3 --version >/dev/null 2>&1; then
  PYTHON=python3
elif command -v python >/dev/null 2>&1 && python --version >/dev/null 2>&1; then
  PYTHON=python
else
  echo "Missing dependency: python3 (or python)" >&2
  exit 1
fi

command -v curl >/dev/null || { echo "Missing dependency: curl" >&2; exit 1; }
command -v tar >/dev/null || { echo "Missing dependency: tar" >&2; exit 1; }

pin=()
while IFS= read -r line; do
  pin+=("$line")
done < <("$PYTHON" - <<'PY' | tr -d '\r'
import json, sys
data = json.load(open('awen.lock'))
d = data['dagda']
sys.stdout.buffer.write(f"{d['version']}\n{d['url']}\n{d['sha256']}\n".encode('utf-8'))
PY
)

destination=".tools/dagda-${pin[0]}"
if [[ ! -f "$destination/dagda/core.odin" ]]; then
  mkdir -p .tools
  stage=$(mktemp -d ".tools/dagda-install.XXXXXX")
  trap 'rm -rf "$stage"' EXIT
  archive="$stage/dagda.tar.gz"

  if [[ $# -eq 1 ]]; then
    cp -- "$1" "$archive"
  elif [[ $# -eq 0 ]]; then
    curl --fail --location --retry 3 --connect-timeout 15 "${pin[1]}" --output "$archive"
  else
    echo 'Usage: bash scripts/setup-dagda.sh [existing-release-archive]' >&2
    exit 1
  fi

  "$PYTHON" - "$archive" "${pin[2]}" <<'PY'
import hashlib, sys
archive_path, expected = sys.argv[1], sys.argv[2].strip()
h = hashlib.sha256()
with open(archive_path, 'rb') as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b''):
        h.update(chunk)
actual = h.hexdigest()
if expected and actual != expected:
    print(f"Dagda checksum mismatch (expected {expected}, got {actual}); nothing installed.", file=sys.stderr)
    sys.exit(1)
PY

  mkdir "$stage/unpacked"
  tar -xzf "$archive" --strip-components=1 -C "$stage/unpacked"
  if [[ ! -f "$stage/unpacked/dagda/core.odin" ]]; then
    echo "Expected dagda/core.odin inside verified archive" >&2
    exit 1
  fi

  mv -- "$stage/unpacked" "$destination"
  echo "Installed Dagda ${pin[0]} at $PWD/$destination"
fi

# Dagda v0.19.0 ends selection on every SDL preedit notification. An idle
# IME can send an empty update when the caret moves during a mouse drag.
# Apply to cached installs too. Remove when upgrading to a fixed Dagda.
if [[ "${pin[0]}" == v0.19.0 ]]; then
  "$PYTHON" - "$destination/dagda/sdlhost/text_edit.odin" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
source = path.read_text()
before = "\tcase .TEXT_EDITING:\n\t\ttext_edit_drag_end(te)"
after = """\tcase .TEXT_EDITING:
		if te.dragging && len(ev.edit.text) == 0 && !dagda.is_composing(&te.session) {
			return {consumed = true}
		}
		text_edit_drag_end(te)"""
if after not in source:
    if source.count(before) != 1:
        raise SystemExit("Unexpected Dagda text handler. Review the selection fix in setup-dagda.sh.")
    path.write_text(source.replace(before, after))
PY
fi

# Build Dagda's native helper static libraries on Unix hosts when missing.
if [[ "$(uname -s)" == "Linux" || "$(uname -s)" == "Darwin" ]]; then
  odin_ver=$("$PYTHON" -c 'import json; print(json.load(open("awen.lock"))["odin"]["version"])')
  kb_dir=".tools/odin-${odin_ver}/vendor/kb_text_shape"
  if [[ -d "$kb_dir/src" && ! -f "$kb_dir/lib/kb_text_shape.a" ]]; then
    (cd "$kb_dir/src" && bash build_unix.sh)
  fi
  os_dir="linux"
  [[ "$(uname -s)" == "Darwin" ]] && os_dir="macos"
  if [[ ! -f "$destination/.tools/imgdec/$os_dir/libdagda_imgdec.a" ]]; then
    (cd "$destination" && bash dagda/sdlhost/imgdec/build_unix.sh)
  fi
fi
echo "Dagda ${pin[0]} ready at $PWD/$destination"
