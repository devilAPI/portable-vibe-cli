#!/usr/bin/env bash
# Update portable-vibe-cli files from the version in the repository VERSION file.
set -euo pipefail

REPO="devilAPI/portable-vibe-cli"
BASE="${VIBE_PORTABLE_UPDATE_BASE:-https://github.com/$REPO/releases/download}"
BASE="${BASE%/}"
VERSION_URL="${VIBE_PORTABLE_VERSION_URL:-https://raw.githubusercontent.com/$REPO/refs/heads/main/VERSION}"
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

download "$VERSION_URL" "$WORK/version"
version="$(awk 'NR == 1 { gsub(/[[:space:]]/, ""); print; exit }' "$WORK/version")"
version="${version#v}"
case "$version" in
  ''|*[!0-9.]*)
    echo "error: invalid version in $VERSION_URL" >&2
    exit 1
    ;;
esac

zip_name="portable-vibe-cli-$version.zip"
release_base="$BASE/v$version"
download "$release_base/$zip_name" "$WORK/release.zip"
download "$release_base/$zip_name.sha256" "$WORK/release.sha256"
expected="$(awk '{print tolower($1); exit}' "$WORK/release.sha256")"
actual="$(file_sha256 "$WORK/release.zip")"
if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
  echo "error: release ZIP checksum mismatch" >&2
  exit 1
fi

mkdir -p "$WORK/extract"
if command -v unzip >/dev/null 2>&1; then
  unzip -q "$WORK/release.zip" -d "$WORK/extract"
elif command -v python3 >/dev/null 2>&1; then
  python3 - "$WORK/release.zip" "$WORK/extract" <<'PY'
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

printf 'Updated %s from portable-vibe-cli %s.\n' "$STICK" "$version"
printf 'Existing .env and .vibe files were preserved.\n'
