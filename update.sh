#!/usr/bin/env bash
# Update portable-vibe-cli files from the latest GitHub release.
set -euo pipefail

REPO="devilAPI/portable-vibe-cli"
BASE="${VIBE_PORTABLE_UPDATE_BASE:-https://github.com/$REPO/releases/latest/download}"
BASE="${BASE%/}"
STICK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/portable-vibe-update.XXXXXX")"

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

if command -v curl >/dev/null 2>&1; then
  download() { curl -fsSL "$1" -o "$2"; }
elif command -v wget >/dev/null 2>&1; then
  download() { wget -q "$1" -O "$2"; }
else
  echo "error: curl or wget is required" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  file_sha256() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  file_sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  echo "error: sha256sum or shasum is required" >&2
  exit 1
fi

download "$BASE/portable-vibe-cli-latest.zip" "$WORK/latest.zip"
download "$BASE/portable-vibe-cli-latest.zip.sha256" "$WORK/latest.sha256"
expected="$(awk '{print tolower($1); exit}' "$WORK/latest.sha256")"
actual="$(file_sha256 "$WORK/latest.zip")"
if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
  echo "error: release ZIP checksum mismatch" >&2
  exit 1
fi

mkdir -p "$WORK/extract"
if command -v unzip >/dev/null 2>&1; then
  unzip -q "$WORK/latest.zip" -d "$WORK/extract"
elif command -v python3 >/dev/null 2>&1; then
  python3 - "$WORK/latest.zip" "$WORK/extract" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    for info in archive.infolist():
        parts = info.filename.replace("\\", "/").split("/")
        if info.filename.startswith(("/", "\\")) or ".." in parts:
            raise SystemExit("unsafe ZIP entry: " + info.filename)
        archive.extract(info, sys.argv[2])
PY
else
  echo "error: unzip or python3 is required to extract the release ZIP" >&2
  exit 1
fi

chmod +x "$WORK/extract/vibe-cli-linux-amd64" \
  "$WORK/extract/cleanup-credentials.sh" "$WORK/extract/update.sh" 2>/dev/null || true

for required in vibe-cli.exe vibe-cli-linux-amd64 update.sh update.cmd; do
  if [ ! -f "$WORK/extract/$required" ]; then
    echo "error: release ZIP is missing $required" >&2
    exit 1
  fi
done

files=(vibe-cli.exe vibe-cli-linux-amd64 cleanup-credentials.exe cleanup-credentials.sh README.md GITHUB.url update.sh update.cmd .env)
mkdir -p "$WORK/backup"
installed=()

rollback() {
  local f
  for f in "${installed[@]}"; do
    if [ -f "$WORK/backup/$f" ]; then
      cp -p "$WORK/backup/$f" "$STICK/.$f.rollback"
      mv -f "$STICK/.$f.rollback" "$STICK/$f"
    else
      rm -f "$STICK/$f"
    fi
    rm -f "$STICK/.$f.new"
  done
}

trap 'rc=$?; trap - EXIT; if [ "$rc" -ne 0 ]; then rollback || true; fi; cleanup; exit "$rc"' EXIT

for f in "${files[@]}"; do
  [ -f "$WORK/extract/$f" ] || continue
  if [ "$f" = ".env" ] && [ -e "$STICK/.env" ]; then
    continue
  fi
  if [ -f "$STICK/$f" ]; then
    cp -p "$STICK/$f" "$WORK/backup/$f"
  fi
  installed+=("$f")
  cp -p "$WORK/extract/$f" "$STICK/.$f.new"
  mv -f "$STICK/.$f.new" "$STICK/$f"
done

printf 'Updated %s from the latest GitHub release.\n' "$STICK"
printf 'Existing .env and .vibe files were preserved.\n'
