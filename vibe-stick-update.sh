#!/usr/bin/env bash
# ============================================================================
# vibe-stick-update.sh — failsafe rebuild + atomic update of the portable
# Mistral Vibe USB stick.
#
# Rebuilds this exact portable build from the official mistralai/mistral-vibe
# release artifacts (default: vibe 3.2.7, components pinned by SHA-256) and
# atomically replaces the stick files:
#   vibe-cli.exe               Windows x86-64 portable launcher
#   vibe-cli-linux-amd64        Linux x86-64 portable launcher (no .exe suffix:
#                               on vfat showexec mounts, chmod +x after copying
#                               to a Linux disk — the stick run-test is skipped there)
#   cleanup-credentials.exe    Windows credential cleanup
#   cleanup-credentials.sh     Linux/macOS credential cleanup
#   update.sh                  Linux update-to-latest-from-GitHub script
#   update.cmd                 Windows CMD update script (Windows 7 and later)
#   .env                       stick credentials file (examples, inert)
#
# Tested on Arch Linux and Debian. The Windows launcher automatically
# retains a legacy Windows API-key default for older payloads; Mistral Vibe
# 3.2.8 uses OIDC by default. Set VIBE_CLI_PORTABLE_STICK_LOGIN=1 in .env for
# stick-local OIDC tokens and device login. Both launchers load .env at startup.
#
# Usage:
#   ./vibe-stick-update.sh [STICK_DIR] [options]
#     STICK_DIR        stick mount point (default: auto-detect
#                      /run/media/$USER/microslop or /media/$USER/microslop)
#     --version X.Y.Z  build a different vibe release (artifact URLs and
#                      digests are fetched from the official GitHub release
#                      and PyPI metadata; the default 3.2.7 is pinned)
#     --force          overwrite stick files not recognized as this build
#     --allow-dir      allow a non-mountpoint target (testing only)
#     --dry-run        build and verify everything, leave the stick untouched
#     --no-run-test    skip executing the built Linux binary as a smoke test
#     -h, --help       show this help
#
# Requirements: bash, Go >= 1.18, coreutils, util-linux (flock, mountpoint).
#   Arch:        sudo pacman -S go
#   Debian:      sudo apt install golang-go
# Optional: binutils (strip) — without it the Linux binary is ~180 MB larger
#   (functionally identical). Arch: sudo pacman -S binutils
#   Debian: sudo apt install binutils
#
# Failsafes:
#   - every download is SHA-256-verified against the official published
#     digests before use; a mismatch aborts before anything is touched
#   - everything builds in a temp dir, never on the stick (vfat)
#   - the built Linux binary is executed as a smoke test before install
#   - stick files are replaced one by one with checksum-verified copies;
#     .bak rollbacks are kept until every file verifies, and any failure
#     mid-install restores the previous files automatically
#   - unrecognized pre-existing stick files are refused unless --force
#   - a flock lock prevents concurrent runs
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="3.2.7"
STICK=""
FORCE=0
ALLOW_DIR=0
DRY_RUN=0
RUN_TEST=1

usage() {
  awk 'NR > 1 && /^set -euo pipefail/ { exit } NR > 1 && /^#/ { sub(/^# ?/, ""); print }' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --version)   VERSION="${2:?--version needs a value}"; shift 2 ;;
    --version=*) VERSION="${1#*=}"; shift ;;
    --force)      FORCE=1; shift ;;
    --allow-dir)  ALLOW_DIR=1; shift ;;
    --dry-run)    DRY_RUN=1; shift ;;
    --no-run-test) RUN_TEST=0; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*) echo "error: unknown option $1" >&2; exit 2 ;;
    *) if [ -z "$STICK" ]; then STICK="$1"; else echo "error: unexpected argument $1" >&2; exit 2; fi; shift ;;
  esac
done

USER_NAME=$(id -un)
if [ -z "$STICK" ]; then
  for d in "/run/media/$USER_NAME/microslop" "/media/$USER_NAME/microslop"; do
    if [ -d "$d" ]; then STICK="$d"; break; fi
  done
fi
if [ -z "$STICK" ]; then
  echo "error: no stick path given and no known mount found" >&2
  echo "usage: $0 /path/to/stick   (see --help)" >&2
  exit 2
fi
STICK=$(readlink -f "$STICK")
[ -d "$STICK" ] || { echo "error: not a directory: $STICK" >&2; exit 1; }
[ "$STICK" = "/" ] && { echo "error: refusing to use / as the stick" >&2; exit 1; }
[ -w "$STICK" ] || { echo "error: not writable: $STICK (read-only mount?)" >&2; exit 1; }
if ! mountpoint -q "$STICK"; then
  if [ "$ALLOW_DIR" = 1 ]; then
    echo "warning: $STICK is not a mountpoint (proceeding because of --allow-dir)" >&2
  else
    echo "error: $STICK is not a mountpoint — pass --allow-dir only for testing" >&2
    exit 1
  fi
fi

# ---- dependency preflight -------------------------------------------------
MISSING=""
for t in go flock mktemp df mountpoint uname awk sed grep head tail od cp mv rm chmod sync cat readlink stat id; do
  command -v "$t" >/dev/null 2>&1 || MISSING="$MISSING $t"
done
if [ -n "$MISSING" ]; then
  echo "error: missing required tools:$MISSING" >&2
  if [ -r /etc/os-release ]; then . /etc/os-release; fi
  case "${ID:-unknown}" in
    arch|manjaro|endeavouros|artix)
      echo "  Arch: sudo pacman -S go util-linux coreutils gawk grep sed" >&2 ;;
    debian|ubuntu|linuxmint|pop|raspbian)
      echo "  Debian/Ubuntu: sudo apt install golang-go util-linux coreutils gawk grep sed" >&2 ;;
    *)
      echo "  install Go >= 1.18 plus coreutils and util-linux" >&2 ;;
  esac
  exit 1
fi
GOVER=$(go version | awk '{print $3}' | sed 's/^go//')
GMAJOR=${GOVER%%.*}
GREST=${GOVER#*.}
GMINOR=${GREST%%.*}
if [ "$GMAJOR" -lt 1 ] 2>/dev/null || { [ "$GMAJOR" = "1" ] && [ "$GMINOR" -lt 18 ]; }; then
  echo "error: Go >= 1.18 required, found go$GOVER" >&2
  if [ -r /etc/os-release ]; then . /etc/os-release; fi
  case "${ID:-unknown}" in
    arch|manjaro|endeavouros|artix) echo "  Arch: sudo pacman -S go" >&2 ;;
    debian|ubuntu|linuxmint|pop|raspbian) echo "  Debian/Ubuntu: sudo apt install golang-go (or install a newer Go from https://go.dev/dl/)" >&2 ;;
  esac
  exit 1
fi
STRIP=0
if command -v strip >/dev/null 2>&1; then
  STRIP=1
else
  echo "warning: 'strip' not found — the Linux binary will be ~180 MB larger (functionally identical)." >&2
  echo "         install binutils to match the original build size" >&2
fi

# ---- space preflight --------------------------------------------------------
if [ "$STRIP" = 1 ]; then NEED_KB=340000; else NEED_KB=540000; fi
AVAIL_KB=$(df -kP "$STICK" | awk 'NR==2 {print $4}')
if [ -n "$AVAIL_KB" ] && [ "$AVAIL_KB" -lt "$NEED_KB" ]; then
  echo "error: only $AVAIL_KB KB free on $STICK; need about $NEED_KB KB" >&2
  exit 1
fi

# ---- pre-existing stick files (checked before any download) -----------------
echo "==> checking existing stick files"
need_force=0
for f in vibe-cli.exe vibe-cli-linux-amd64; do
  if [ -e "$STICK/$f" ] && [ "$(tail -c 24 "$STICK/$f" 2>/dev/null | head -c 8)" != "VIBECLIP" ]; then
    echo "warning: $STICK/$f exists but is not a portable vibe-cli build" >&2
    need_force=1
  fi
done
if [ -e "$STICK/cleanup-credentials.sh" ] && ! grep -aq "Mistral Vibe credential cleanup" "$STICK/cleanup-credentials.sh"; then
  echo "warning: $STICK/cleanup-credentials.sh is not recognized" >&2
  need_force=1
fi
if [ -e "$STICK/cleanup-credentials.exe" ] && [ "$(head -c 2 "$STICK/cleanup-credentials.exe" 2>/dev/null)" != "MZ" ]; then
  echo "warning: $STICK/cleanup-credentials.exe is not recognized" >&2
  need_force=1
fi
if [ "$need_force" = 1 ] && [ "$FORCE" != 1 ]; then
  echo "error: refusing to overwrite unrecognized files — re-run with --force" >&2
  exit 1
fi

# ---- work dir, lock, exit trap ---------------------------------------------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/vibe-stick-update.XXXXXX")
PHASE=build
FILES="vibe-cli.exe vibe-cli-linux-amd64 cleanup-credentials.exe cleanup-credentials.sh update.sh update.cmd .env"

on_exit() {
  rc=$?
  trap - EXIT
  if [ "$PHASE" = "installing" ]; then
    echo "error: update incomplete — rolling back stick files" >&2
    for f in $FILES; do
      [ -e "$STICK/.$f.bak" ] && mv -f "$STICK/.$f.bak" "$STICK/$f"
      rm -f "$STICK/.$f.new"
    done
  fi
  if [ "$PHASE" = "done" ]; then
    for f in $FILES; do rm -f "$STICK/.$f.bak"; done
  fi
  rm -rf "$WORK"
  exit "$rc"
}
trap 'on_exit' EXIT

exec 9>"${TMPDIR:-/tmp}/vibe-stick-update.lock"
flock -n 9 || { echo "error: another vibe-stick-update run is in progress" >&2; exit 1; }

# ---- embedded sources (written into the temp dir at runtime) ---------------
SRC="$WORK/src"
mkdir -p "$SRC/launcher" "$SRC/cleanup" "$SRC/pktool"
cat > "$SRC/launcher/main.go" <<'__VIBE_EMBED_01__'
// Command vibe-cli is a portable, single-file launcher for Mistral Vibe.
//
// The executable carries a zip payload appended after the Go binary,
// followed by an 8-byte magic, a uint64 payload offset and a uint64 payload
// size (all little-endian). The payload contains:
//
//	vibe-rs(.exe)            the Rust terminal UI
//	app-server/              the vibe-app-server PyInstaller onedir
//	  vibe-app-server(.exe)
//	  _internal/...
//
// By default the launcher extracts the payload into a per-run cache directory
// on the host disk (the USB stick is usually vfat, where extracted files would
// lose their executable bit), then runs the TUI with VIBE_APP_SERVER_BIN
// pointing at the extracted app-server. The directory is removed when the app
// exits. Set VIBE_CLI_PORTABLE_CLEANUP=0 to keep a per-version cache instead;
// later runs with cleanup disabled skip extraction via a marker file.
//
// Build: see build.sh (go build + pack.py append step).
package main

import (
	"archive/zip"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
)

var (
	// Injected at build time via -ldflags -X.
	version     = "dev"
	payloadHash = ""
)

const (
	footerMagic = "VIBECLIP"
	footerLen   = 8 + 8 + 8 // magic + uint64 offset + uint64 size
	markerName  = ".vibe-cli-extracted"
)

// Environment keys the stock Python launcher clears before exec'ing the Rust
// TUI; stale values must not override the bundled app-server selection.
var strippedEnvKeys = map[string]bool{
	"VIBE_APP_SERVER_CMD":   true,
	"VIBE_APP_SERVER_BIN":   true,
	"VIBE_APP_SERVER_CWD":   true,
	"VIBE_APP_SERVER_BUILD": true,
	"VIBE_REPLAY_BIN":       true,
	"VIBE_REPLAY_FIXTURE":   true,
}

func debugf(format string, args ...any) {
	if os.Getenv("VIBE_CLI_PORTABLE_DEBUG") != "" {
		fmt.Fprintf(os.Stderr, "vibe-cli: "+format+"\n", args...)
	}
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "vibe-cli: %v\n", err)
		os.Exit(1)
	}
}

func run() error {
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("locate own executable: %w", err)
	}
	zr, err := openPayload(exe)
	if err != nil {
		return err
	}

	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	tuiRel := "vibe-rs" + suffix
	appServerRel := filepath.Join("app-server", "vibe-app-server"+suffix)

	cleanup := cleanupOnExit()
	// Preferred extraction roots, most persistent first. The last one is
	// always the temp dir, covering hosts whose home/cache is mounted noexec.
	roots := cacheRoots()
	var startErr error
	for _, root := range roots {
		dirName := cacheDirName()
		if cleanup {
			// A per-run directory prevents one exiting launcher from deleting
			// files still in use by another concurrent launcher.
			dirName = fmt.Sprintf("%s-run-%d", dirName, os.Getpid())
		}
		dir := filepath.Join(root, "vibe-cli", dirName)
		if err := ensureExtracted(zr, dir); err != nil {
			startErr = err
			debugf("extract to %s failed: %v", dir, err)
			continue
		}
		tui := filepath.Join(dir, tuiRel)
		appServer := filepath.Join(dir, appServerRel)
		chmodExec(tui)
		chmodExec(appServer)
		debugf("starting %s (app-server: %s)", tui, appServer)
		code, err := execTUI(tui, appServer, cleanup)
		if cleanup {
			cleanupExtraction(dir)
		}
		if err != nil {
			// The TUI could not be started from this root (e.g. noexec
			// mount); try the next one.
			startErr = err
			debugf("exec from %s failed: %v", dir, err)
			continue
		}
		if code != 0 {
			os.Exit(code)
		}
		return nil
	}
	if startErr == nil {
		startErr = errors.New("no extraction root available")
	}
	return fmt.Errorf("could not start vibe-rs: %w", startErr)
}

// cacheDirName is stable for a given version+payload, so an upgraded stick
// extracts to a fresh directory instead of colliding with an older one.
func cacheDirName() string {
	h := payloadHash
	if len(h) > 16 {
		h = h[:16]
	}
	return "vibe-cli-" + version + "-" + h
}

// cleanupOnExit removes the per-run extraction directory after the TUI exits.
// Set VIBE_CLI_PORTABLE_CLEANUP=0 (or false/no/off) to retain the stable
// per-version cache and its faster subsequent starts.
func cleanupOnExit() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("VIBE_CLI_PORTABLE_CLEANUP"))) {
	case "0", "false", "no", "off":
		return false
	default:
		return true
	}
}

// cleanupExtraction removes only this run's extracted files. The parent
// directory is removed only when empty, so other versions remain untouched.
func cleanupExtraction(dir string) {
	if err := os.RemoveAll(dir); err != nil {
		debugf("could not remove extraction cache %s: %v", dir, err)
		return
	}
	debugf("removed extraction cache %s", dir)
	_ = os.Remove(filepath.Dir(dir))
}

func cacheRoots() []string {
	var roots []string
	add := func(p string) {
		if p == "" {
			return
		}
		for _, r := range roots {
			if r == p {
				return
			}
		}
		roots = append(roots, p)
	}
	if runtime.GOOS == "windows" {
		add(os.Getenv("LOCALAPPDATA"))
	} else {
		if xdg := os.Getenv("XDG_CACHE_HOME"); xdg != "" {
			add(xdg)
		}
		if home, err := os.UserHomeDir(); err == nil {
			add(filepath.Join(home, ".cache"))
		}
	}
	add(os.TempDir())
	return roots
}

// openPayload locates the appended zip payload via the footer at the end of
// the executable and returns a zip reader over it.
func openPayload(exe string) (*zip.Reader, error) {
	f, err := os.Open(exe)
	if err != nil {
		return nil, fmt.Errorf("open own executable: %w", err)
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("stat own executable: %w", err)
	}
	if st.Size() < footerLen {
		f.Close()
		return nil, errors.New("not a portable vibe-cli build: payload footer missing")
	}
	footer := make([]byte, footerLen)
	if _, err := f.ReadAt(footer, st.Size()-footerLen); err != nil {
		f.Close()
		return nil, fmt.Errorf("read payload footer: %w", err)
	}
	if string(footer[:8]) != footerMagic {
		f.Close()
		return nil, errors.New("not a portable vibe-cli build: payload magic missing")
	}
	offset := int64(binary.LittleEndian.Uint64(footer[8:16]))
	size := int64(binary.LittleEndian.Uint64(footer[16:24]))
	if offset < 0 || size <= 0 || offset+size+footerLen != st.Size() {
		f.Close()
		return nil, errors.New("portable vibe-cli payload is corrupt (bad footer values)")
	}
	zr, err := zip.NewReader(io.NewSectionReader(f, offset, size), size)
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("read payload zip: %w", err)
	}
	// f stays open: the section reader references it. The process execs or
	// exits shortly, so this is intentional.
	return zr, nil
}

// ensureExtracted extracts the payload into dir unless a valid marker from a
// previous extraction of the same payload is already present.
func ensureExtracted(zr *zip.Reader, dir string) error {
	marker := filepath.Join(dir, markerName)
	if b, err := os.ReadFile(marker); err == nil && strings.TrimSpace(string(b)) == payloadHash {
		debugf("payload already extracted at %s", dir)
		return nil
	}
	if err := os.RemoveAll(dir); err != nil {
		return fmt.Errorf("clear stale extraction at %s: %w", dir, err)
	}
	if err := os.MkdirAll(filepath.Dir(dir), 0o755); err != nil {
		return err
	}
	tmp := fmt.Sprintf("%s.tmp-%d", dir, os.Getpid())
	if err := os.RemoveAll(tmp); err != nil {
		return err
	}
	debugf("extracting vibe-cli %s to %s", version, dir)
	if err := extractZip(zr, tmp); err != nil {
		os.RemoveAll(tmp)
		return fmt.Errorf("extract payload: %w", err)
	}
	if err := os.WriteFile(filepath.Join(tmp, markerName), []byte(payloadHash+"\n"), 0o644); err != nil {
		os.RemoveAll(tmp)
		return err
	}
	if err := os.Rename(tmp, dir); err != nil {
		// A concurrent first run may have won the race; accept its result
		// when it is valid, otherwise report the failure.
		if b, rerr := os.ReadFile(marker); rerr == nil && strings.TrimSpace(string(b)) == payloadHash {
			os.RemoveAll(tmp)
			return nil
		}
		os.RemoveAll(tmp)
		return fmt.Errorf("commit extraction at %s: %w", dir, err)
	}
	return nil
}

// extractZip writes the payload zip into dest, preserving unix mode bits and
// rejecting entries that would escape dest.
func extractZip(zr *zip.Reader, dest string) error {
	for _, f := range zr.File {
		name := filepath.Clean(filepath.FromSlash(f.Name))
		if name == "." || filepath.IsAbs(name) || strings.HasPrefix(name, ".."+string(os.PathSeparator)) || name == ".." {
			return fmt.Errorf("unsafe payload entry %q", f.Name)
		}
		target := filepath.Join(dest, name)
		if f.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		mode := f.Mode().Perm()
		if mode == 0 {
			mode = 0o644
		}
		out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
		if err != nil {
			return err
		}
		in, err := f.Open()
		if err != nil {
			out.Close()
			return err
		}
		_, copyErr := io.Copy(out, in)
		closeErr := out.Close()
		in.Close()
		if copyErr != nil {
			return copyErr
		}
		if closeErr != nil {
			return closeErr
		}
	}
	return nil
}

func chmodExec(path string) {
	// Best effort: extraction already preserves modes; this covers zips
	// created without them. Harmless no-op on Windows.
	_ = os.Chmod(path, 0o755)
}

// buildEnv returns the process environment with stale app-server overrides
// removed and VIBE_APP_SERVER_BIN pointed at the extracted app-server.
func buildEnv(appServer string) []string {
	env := make([]string, 0, len(os.Environ())+2)
	hasInvocation := false
	for _, kv := range os.Environ() {
		key := kv
		if i := strings.IndexByte(kv, '='); i >= 0 {
			key = kv[:i]
		}
		if strippedEnvKeys[strings.ToUpper(key)] {
			continue
		}
		if strings.EqualFold(key, "VIBE_INVOCATION_BIN") {
			hasInvocation = true
		}
		env = append(env, kv)
	}
	env = append(env, "VIBE_APP_SERVER_BIN="+appServer)
	if !hasInvocation {
		env = append(env, "VIBE_INVOCATION_BIN="+os.Args[0])
	}
	return env
}

// execTUI runs the Rust TUI. With cleanup enabled (and on Windows), it waits
// for the child so the caller can remove the extraction directory afterward.
// With cleanup disabled on Unix it replaces the current process, preserving
// the original instant-start behavior. A non-nil error means the child could
// not be started at all.
func execTUI(tui, appServer string, cleanup bool) (int, error) {
	env := buildEnv(appServer)
	if runtime.GOOS != "windows" && !cleanup {
		argv := make([]string, 0, len(os.Args))
		argv = append(argv, os.Args[0])
		argv = append(argv, os.Args[1:]...)
		return -1, syscall.Exec(tui, argv, env)
	}
	cmd := exec.Command(tui, os.Args[1:]...)
	cmd.Env = env
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	// Let the child handle Ctrl+C; the parent stays alive to report the exit
	// code and remove the extraction cache instead of dying first.
	err := runTUI(cmd)
	if err == nil {
		return 0, nil
	}
	var exitErr *exec.ExitError
	if errors.As(err, &exitErr) {
		return exitErr.ExitCode(), nil
	}
	return -1, err
}
__VIBE_EMBED_01__
cat > "$SRC/launcher/envfile.go" <<'__VIBE_EMBED_02__'
package main

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// init loads the stick's .env file (next to this executable) into the process
// environment before main runs, so a token saved on the stick logs vibe in
// automatically. Variables already present in the environment win over the
// file (same precedence as python-dotenv's default), so an explicit export
// always beats the stick. Package init order is lexical by file name, so this
// runs before oidc_windows.go and the .env file can override the Windows OIDC
// default too. main.go is intentionally untouched: buildEnv() picks these
// variables up via os.Environ().
func init() {
	loadStickEnvFile()
	if err := configureStickLogin(); err != nil {
		fmt.Fprintf(os.Stderr, "vibe-cli: %v\n", err)
		os.Exit(1)
	}
}

// loadStickEnvFile reads KEY=VALUE lines from the .env file sitting next to
// the launcher executable (override the location with VIBE_PORTABLE_ENV_FILE).
// Blank lines, '#' comments, an optional 'export ' prefix and one layer of
// matching quotes are handled; malformed lines are skipped (with a warning in
// debug mode). Values are never printed.
func loadStickEnvFile() {
	path := os.Getenv("VIBE_PORTABLE_ENV_FILE")
	if path == "" {
		exe, err := os.Executable()
		if err != nil {
			return
		}
		path = filepath.Join(filepath.Dir(exe), ".env")
	}
	f, err := os.Open(path)
	if err != nil {
		return // no stick .env — nothing to load
	}
	defer f.Close()

	loaded := 0
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	lineNo := 0
	for sc.Scan() {
		lineNo++
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		line = strings.TrimPrefix(line, "export ")
		key, value, found := strings.Cut(line, "=")
		if !found {
			warnEnvFile(path, lineNo, "no '=' — line skipped")
			continue
		}
		key = strings.TrimSpace(key)
		value = strings.TrimSpace(value)
		if !validEnvKey(key) {
			warnEnvFile(path, lineNo, "invalid variable name — line skipped")
			continue
		}
		if len(value) >= 2 {
			first, last := value[0], value[len(value)-1]
			if (first == '"' && last == '"') || (first == '\'' && last == '\'') {
				value = value[1 : len(value)-1]
			}
		}
		if _, exists := os.LookupEnv(key); exists {
			continue // explicit environment wins over the stick file
		}
		if err := os.Setenv(key, value); err != nil {
			warnEnvFile(path, lineNo, "could not set variable — line skipped")
			continue
		}
		loaded++
	}
	if loaded > 0 {
		fmt.Fprintf(os.Stderr, "vibe-cli: loaded %d variable(s) from %s\n", loaded, path)
	}
}

// configureStickLogin enables the opt-in, self-contained OIDC mode. The
// default VIBE_HOME is a .vibe directory next to the launcher, so tokens and
// auth state stay on the stick instead of the host. An explicit VIBE_HOME is
// respected, with relative paths resolved from the launcher directory.
func configureStickLogin() error {
	if !stickLoginEnabled() {
		return nil
	}
	exe, err := os.Executable()
	if err != nil {
		return fmt.Errorf("locate launcher for stick login: %w", err)
	}
	home := os.Getenv("VIBE_HOME")
	if home == "" {
		home = filepath.Join(filepath.Dir(exe), ".vibe")
	}
	if !filepath.IsAbs(home) {
		home = filepath.Join(filepath.Dir(exe), home)
	}
	home = filepath.Clean(home)
	if err := os.Setenv("VIBE_HOME", home); err != nil {
		return fmt.Errorf("set VIBE_HOME: %w", err)
	}
	if err := os.MkdirAll(home, 0o700); err != nil {
		return fmt.Errorf("create stick VIBE_HOME %s: %w", home, err)
	}
	_ = os.Chmod(home, 0o700) // best effort on filesystems without POSIX modes
	if err := os.Setenv("VIBE_TOKEN_STORE", "file"); err != nil {
		return fmt.Errorf("set VIBE_TOKEN_STORE: %w", err)
	}
	// 3.2.8 ignores the old OIDC kill-switch for registered issuers. Setting
	// this to 1 also keeps the mode compatible with older portable payloads.
	if err := os.Setenv("VIBE_CLI_OIDC_ENABLED", "1"); err != nil {
		return fmt.Errorf("set VIBE_CLI_OIDC_ENABLED: %w", err)
	}
	if os.Getenv("VIBE_CLI_OIDC_FLOW") == "" {
		if err := os.Setenv("VIBE_CLI_OIDC_FLOW", "device"); err != nil {
			return fmt.Errorf("set VIBE_CLI_OIDC_FLOW: %w", err)
		}
	}
	// Explicit API-key settings otherwise take precedence over OIDC in 3.2.8.
	if err := os.Unsetenv("MISTRAL_API_KEY"); err != nil {
		return fmt.Errorf("clear MISTRAL_API_KEY: %w", err)
	}
	if err := os.Unsetenv("VIBE_AUTH_MECHANISM"); err != nil {
		return fmt.Errorf("clear VIBE_AUTH_MECHANISM: %w", err)
	}
	fmt.Fprintf(os.Stderr, "vibe-cli: stick OIDC login enabled; VIBE_HOME=%s\n", home)
	fmt.Fprintln(os.Stderr, "vibe-cli: warning: file-backed OIDC tokens are not encrypted; protect the USB stick")
	return nil
}

func stickLoginEnabled() bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv("VIBE_CLI_PORTABLE_STICK_LOGIN"))) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

func validEnvKey(k string) bool {
	if k == "" {
		return false
	}
	for i, r := range k {
		ok := r == '_' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || i > 0 && r >= '0' && r <= '9'
		if !ok {
			return false
		}
	}
	return true
}

func warnEnvFile(path string, line int, msg string) {
	if os.Getenv("VIBE_CLI_PORTABLE_DEBUG") != "" {
		fmt.Fprintf(os.Stderr, "vibe-cli: %s:%d: %s\n", path, line, msg)
	}
}
__VIBE_EMBED_02__
cat > "$SRC/launcher/oidc_windows.go" <<'__VIBE_EMBED_03__'
//go:build windows

package main

import (
	"fmt"
	"os"
)

// init retains the portable launcher's legacy Windows default for older
// payloads. Mistral Vibe 3.2.8 ignores this kill-switch for registered Mistral
// issuers and uses OIDC by default. Stick login mode sets the variable to 1
// before this init runs for compatibility with older payloads.
//
// Older Vibe versions disable OIDC when the variable is "0", "false", "no" or
// "off"; unset/empty means ENABLED. The 3.2.8 kill-switch is removed and ignored.
func init() {
	if _, exists := os.LookupEnv("VIBE_CLI_OIDC_ENABLED"); exists {
		return
	}
	if err := os.Setenv("VIBE_CLI_OIDC_ENABLED", "0"); err == nil {
		if os.Getenv("VIBE_CLI_PORTABLE_DEBUG") != "" {
			fmt.Fprintln(os.Stderr, "vibe-cli: Windows legacy default: VIBE_CLI_OIDC_ENABLED=0 (older Vibe uses API-key auth; 3.2.8 uses OIDC)")
		}
	}
}
__VIBE_EMBED_03__
cat > "$SRC/launcher/signal_windows.go" <<'__VIBE_EMBED_04__'
//go:build windows

package main

import (
	"os"
	"os/exec"
	"os/signal"
)

// runTUI keeps the launcher alive on Ctrl+C so the child TUI (which shares the
// console and receives the event itself) can shut down cleanly. The parent can
// then report its exit code and clean up its cache.
func runTUI(cmd *exec.Cmd) error {
	signal.Ignore(os.Interrupt)
	return cmd.Run()
}
__VIBE_EMBED_04__
cat > "$SRC/launcher/signal_other.go" <<'__VIBE_EMBED_05__'
//go:build !windows

package main

import (
	"os"
	"os/exec"
	"os/signal"
	"syscall"
)

// runTUI waits for the child while forwarding termination signals to it. The
// parent stays alive to report the exit code and clean up its extraction cache.
// The cleanup-disabled Unix path execs the TUI directly and does not call this
// function.
func runTUI(cmd *exec.Cmd) error {
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Interrupt, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(signals)
	if err := cmd.Start(); err != nil {
		return err
	}
	done := make(chan error, 1)
	go func() {
		done <- cmd.Wait()
	}()
	for {
		select {
		case sig := <-signals:
			_ = cmd.Process.Signal(sig)
		case err := <-done:
			return err
		}
	}
}
__VIBE_EMBED_05__
cat > "$SRC/cleanup/main.go" <<'__VIBE_EMBED_06__'
// Command cleanup-credentials removes Mistral Vibe credentials from the host
// machine after using the portable vibe-cli stick.
//
// Windows: build as cleanup-credentials.exe and double-click it. It clears
// the Windows Credential Manager entries vibe wrote (services ai.mistral.vibe,
// ai.mistral.vibe.oidc and legacy vibe), removes the credential files under
// %VIBE_HOME% (default %USERPROFILE%\.vibe) and deletes the portable
// launcher's extraction cache.
//
// Linux/macOS: use cleanup-credentials.sh instead (this build only removes
// the local files, which is handy for testing the shared logic).
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
)

// Credential files vibe writes under VIBE_HOME (see vibe/core/paths).
var credFiles = []string{
	"auth_mechanism.json",
	"whoami_cache.json",
	"oidc_tokens.json",
	"oidc_tokens.sealed.json",
	"mcp_oauth_tokens.json",
}

var mistralKeyLine = regexp.MustCompile(`(?m)^[ \t]*(export[ \t]+)?MISTRAL_API_KEY[ \t]*=.*(\r?\n)?`)

func main() {
	vibeHome := os.Getenv("VIBE_HOME")
	if vibeHome == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			fmt.Fprintf(os.Stderr, "cannot determine home directory: %v\n", err)
			os.Exit(1)
		}
		vibeHome = filepath.Join(home, ".vibe")
	}

	fmt.Println("== Mistral Vibe credential cleanup ==")
	fmt.Println("VIBE_HOME:", vibeHome)
	fmt.Println()

	cleanKeyring()
	fmt.Println()
	cleanFiles(vibeHome)
	fmt.Println()
	cleanCache()
	fmt.Println()
	fmt.Println("Done. If MISTRAL_API_KEY is set in your shell, unset it manually.")
	fmt.Println("Sessions/logs/config remain in", vibeHome)
	fmt.Println("(delete that folder for a full wipe; note config.toml can contain")
	fmt.Println("MCP server headers you added yourself).")

	pauseIfDoubleClicked()
}

func cleanFiles(vibeHome string) {
	for _, f := range credFiles {
		p := filepath.Join(vibeHome, f)
		if _, err := os.Stat(p); err != nil {
			continue
		}
		if err := os.Remove(p); err != nil {
			fmt.Println("could not remove", p, ":", err)
		} else {
			fmt.Println("removed", p)
		}
	}

	// .env may hold the Mistral API key in plaintext; strip only that line so
	// other providers' keys survive (mirrors `vibe logout` scope).
	envPath := filepath.Join(vibeHome, ".env")
	if b, err := os.ReadFile(envPath); err == nil {
		if mistralKeyLine.Match(b) {
			out := mistralKeyLine.ReplaceAll(b, nil)
			if strings.TrimSpace(string(out)) == "" {
				if err := os.Remove(envPath); err == nil {
					fmt.Println("removed now-empty", envPath)
				}
			} else if err := os.WriteFile(envPath, out, 0o600); err != nil {
				fmt.Println("could not update", envPath, ":", err)
			} else {
				fmt.Println("removed MISTRAL_API_KEY from", envPath)
			}
		}
	}
}

func cleanCache() {
	var dirs []string
	if lad := os.Getenv("LOCALAPPDATA"); lad != "" {
		dirs = append(dirs, filepath.Join(lad, "vibe-cli"))
	}
	dirs = append(dirs, filepath.Join(os.TempDir(), "vibe-cli"))
	if runtime.GOOS != "windows" {
		if xdg := os.Getenv("XDG_CACHE_HOME"); xdg != "" {
			dirs = append(dirs, filepath.Join(xdg, "vibe-cli"))
		}
		if home, err := os.UserHomeDir(); err == nil {
			dirs = append(dirs, filepath.Join(home, ".cache", "vibe-cli"))
		}
	}
	seen := make(map[string]bool)
	for _, d := range dirs {
		if seen[d] {
			continue
		}
		seen[d] = true
		if _, err := os.Stat(d); err != nil {
			continue
		}
		if err := os.RemoveAll(d); err != nil {
			fmt.Println("could not remove extraction cache", d, ":", err)
		} else {
			fmt.Println("removed extraction cache", d)
		}
	}
}
__VIBE_EMBED_06__
cat > "$SRC/cleanup/creds_windows.go" <<'__VIBE_EMBED_07__'
//go:build windows

package main

import (
	"fmt"
	"strings"
	"syscall"
	"unsafe"
)

// Windows Credential Manager cleanup for the generic credentials vibe writes
// through the keyring library (service name as target, or "user@service" on
// collision — see keyring.backends.Windows.WinVaultKeyring).

type filetime struct{ low, high uint32 }

// credential mirrors CREDENTIALW (x64 layout).
type credential struct {
	flags              uint32
	credType           uint32
	targetName         *uint16
	comment            *uint16
	lastWritten        filetime
	credentialBlobSize uint32
	_                  uint32 // padding before the pointer
	credentialBlob     *byte
	persist            uint32
	attributeCount     uint32
	attributes         uintptr
	targetAlias        *uint16
	userName           *uint16
}

const (
	credTypeGeneric             = 1
	credEnumerateAllCredentials = 1
)

// Services vibe stores secrets under (vibe/utils/keyring.py,
// vibe/setup/auth/_oidc_key.py); "vibe" is the legacy API-key service.
var credServices = []string{"ai.mistral.vibe", "ai.mistral.vibe.oidc", "vibe"}

func targetMatches(target string) bool {
	for _, s := range credServices {
		if target == s || strings.HasSuffix(target, "@"+s) {
			return true
		}
	}
	return false
}

func utf16PtrToString(p *uint16) string {
	if p == nil {
		return ""
	}
	n := 0
	for q := p; *q != 0; q = (*uint16)(unsafe.Pointer(uintptr(unsafe.Pointer(q)) + 2)) {
		n++
		if n > 8192 {
			break
		}
	}
	return syscall.UTF16ToString(unsafe.Slice(p, n))
}

// enumerateCredentials calls CredEnumerateW, preferring
// CRED_ENUMERATE_ALL_CREDENTIALS (covers enterprise-persisted entries, which
// is what the keyring library writes) and falling back to plain session
// enumeration for environments that reject the flag (e.g. Wine).
func enumerateCredentials(proc *syscall.LazyProc, count *uint32, buf *uintptr) (uintptr, error) {
	var r uintptr
	var err error
	for _, flags := range []uintptr{credEnumerateAllCredentials, 0} {
		r, _, err = proc.Call(0, flags, uintptr(unsafe.Pointer(count)), uintptr(unsafe.Pointer(buf)))
		if r != 0 {
			return r, nil
		}
	}
	return 0, err
}

func cleanKeyring() {
	advapi32 := syscall.NewLazyDLL("advapi32.dll")
	procEnumerate := advapi32.NewProc("CredEnumerateW")
	procDelete := advapi32.NewProc("CredDeleteW")
	procFree := advapi32.NewProc("CredFree")

	var count uint32
	var buf uintptr
	r, callErr := enumerateCredentials(procEnumerate, &count, &buf)
	if r == 0 {
		if errno, ok := callErr.(syscall.Errno); ok && errno == syscall.ERROR_NOT_FOUND {
			fmt.Println("keyring: Windows Credential Manager holds no credentials")
		} else {
			fmt.Println("keyring: could not enumerate Credentials:", callErr)
		}
		return
	}
	defer procFree.Call(buf)

	creds := unsafe.Slice((**credential)(unsafe.Pointer(buf)), count)
	deleted := 0
	for _, c := range creds {
		if c == nil || c.credType != credTypeGeneric {
			continue
		}
		target := utf16PtrToString(c.targetName)
		if !targetMatches(target) {
			continue
		}
		name, err := syscall.UTF16PtrFromString(target)
		if err != nil {
			continue
		}
		r, _, delErr := procDelete.Call(uintptr(unsafe.Pointer(name)), credTypeGeneric, 0)
		if r == 0 {
			fmt.Printf("keyring: FAILED to delete '%s': %v\n", target, delErr)
		} else {
			fmt.Printf("keyring: deleted credential '%s'\n", target)
			deleted++
		}
	}
	if deleted == 0 {
		fmt.Println("keyring: no Mistral Vibe credentials found in Windows Credential Manager")
	}
}
__VIBE_EMBED_07__
cat > "$SRC/cleanup/creds_other.go" <<'__VIBE_EMBED_08__'
//go:build !windows

package main

import "fmt"

func cleanKeyring() {
	fmt.Println("keyring: this build only cleans the Windows Credential Manager.")
	fmt.Println("keyring: on Linux/macOS run cleanup-credentials.sh instead.")
}
__VIBE_EMBED_08__
cat > "$SRC/cleanup/pause_windows.go" <<'__VIBE_EMBED_09__'
//go:build windows

package main

import (
	"bufio"
	"fmt"
	"os"
	"strings"
	"syscall"
	"unsafe"
)

// pauseIfDoubleClicked waits for Enter when the tool was launched by
// double-clicking it in Explorer (parent process explorer.exe), so the output
// does not disappear when the console closes. Run from a terminal it exits
// immediately.
func pauseIfDoubleClicked() {
	if os.Getenv("VIBE_CLEANUP_NO_PAUSE") != "" {
		return
	}
	if !parentIsExplorer() {
		return
	}
	fmt.Println()
	fmt.Print("Press Enter to close...")
	bufio.NewReader(os.Stdin).ReadString('\n')
}

// processEntry32 mirrors PROCESSENTRY32W.
type processEntry32 struct {
	size             uint32
	usage            uint32
	processID        uint32
	defaultHeapID    uintptr
	moduleID         uint32
	threads          uint32
	parentProcessID  uint32
	basePriority     int32
	flags            uint32
	exeFile          [260]uint16
}

const th32csSnapProcess = 0x2

func parentIsExplorer() bool {
	kernel32 := syscall.NewLazyDLL("kernel32.dll")
	snapshot := kernel32.NewProc("CreateToolhelp32Snapshot")
	first := kernel32.NewProc("Process32FirstW")
	next := kernel32.NewProc("Process32NextW")

	h, _, _ := snapshot.Call(th32csSnapProcess, 0)
	if h == 0 || int(h) == -1 {
		return true // unknown: pause to be safe
	}
	defer syscall.CloseHandle(syscall.Handle(h))

	pid := uint32(os.Getpid())
	entry := processEntry32{size: uint32(unsafe.Sizeof(processEntry32{}))}
	haveParent := false
	var parentPID uint32

	r, _, _ := first.Call(h, uintptr(unsafe.Pointer(&entry)))
	for r != 0 {
		if entry.processID == pid {
			parentPID = entry.parentProcessID
			haveParent = true
			break
		}
		entry = processEntry32{size: uint32(unsafe.Sizeof(processEntry32{}))}
		r, _, _ = next.Call(h, uintptr(unsafe.Pointer(&entry)))
	}
	if !haveParent {
		return true
	}

	// Find the parent's image name.
	entry = processEntry32{size: uint32(unsafe.Sizeof(processEntry32{}))}
	r, _, _ = first.Call(h, uintptr(unsafe.Pointer(&entry)))
	for r != 0 {
		if entry.processID == parentPID {
			name := syscall.UTF16ToString(entry.exeFile[:])
			return strings.EqualFold(name, "explorer.exe")
		}
		entry = processEntry32{size: uint32(unsafe.Sizeof(processEntry32{}))}
		r, _, _ = next.Call(h, uintptr(unsafe.Pointer(&entry)))
	}
	return true
}
__VIBE_EMBED_09__
cat > "$SRC/cleanup/pause_other.go" <<'__VIBE_EMBED_10__'
//go:build !windows

package main

func pauseIfDoubleClicked() {}
__VIBE_EMBED_10__
cat > "$SRC/pktool/pktool.go" <<'__VIBE_EMBED_11__'
// pktool — helper for vibe-stick-update.sh. Standard library only.
//
// Subcommands:
//   pktool sha256 <file>                      print hex SHA-256 of file
//   pktool fetch <url> <out>                  download with retries (atomic via .part)
//   pktool unzip <zip> <dest>                 extract preserving unix modes, zip-slip safe
//   pktool pack <srcdir> <out.zip>            deterministic deflate zip (fixed timestamps)
//   pktool append <launcher> <zip> <out>      launcher + zip + VIBECLIP footer
//   pktool digest <version>                   print kind<TAB>url<TAB>sha256 lines resolved
//                                             from official GitHub/PyPI release metadata
package main

import (
	"archive/zip"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const footerMagic = "VIBECLIP"

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: pktool <sha256|fetch|unzip|pack|append|digest> ...")
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "sha256":
		err = cmdSha256(os.Args[2])
	case "fetch":
		err = cmdFetch(os.Args[2], os.Args[3])
	case "unzip":
		err = cmdUnzip(os.Args[2], os.Args[3])
	case "pack":
		err = cmdPack(os.Args[2], os.Args[3])
	case "append":
		err = cmdAppend(os.Args[2], os.Args[3], os.Args[4])
	case "digest":
		err = cmdDigest(os.Args[2])
	default:
		fmt.Fprintln(os.Stderr, "pktool: unknown subcommand", os.Args[1])
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "pktool:", err)
		os.Exit(1)
	}
}

func cmdSha256(path string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return err
	}
	fmt.Println(hex.EncodeToString(h.Sum(nil)))
	return nil
}

var httpClient = &http.Client{Timeout: 30 * time.Minute}

func get(url string) (*http.Response, error) {
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "vibe-stick-update")
	// Authenticated GitHub API calls get a much higher rate limit — used in
	// CI where GITHUB_TOKEN is provided (e.g. GitHub Actions).
	if tok := os.Getenv("GITHUB_TOKEN"); tok != "" && strings.Contains(url, "api.github.com") {
		req.Header.Set("Authorization", "Bearer "+tok)
		req.Header.Set("Accept", "application/vnd.github+json")
	}
	return httpClient.Do(req)
}

func cmdFetch(url, out string) error {
	var lastErr error
	for attempt := 1; attempt <= 4; attempt++ {
		resp, err := get(url)
		if err != nil {
			lastErr = err
			time.Sleep(3 * time.Second)
			continue
		}
		if resp.StatusCode != 200 {
			resp.Body.Close()
			lastErr = fmt.Errorf("HTTP %d for %s", resp.StatusCode, url)
			time.Sleep(3 * time.Second)
			continue
		}
		tmp := out + ".part"
		f, err := os.Create(tmp)
		if err != nil {
			resp.Body.Close()
			return err
		}
		_, copyErr := io.Copy(f, resp.Body)
		closeErr := f.Close()
		resp.Body.Close()
		if copyErr != nil || closeErr != nil {
			os.Remove(tmp)
			lastErr = fmt.Errorf("download failed: %v %v", copyErr, closeErr)
			time.Sleep(3 * time.Second)
			continue
		}
		return os.Rename(tmp, out)
	}
	return fmt.Errorf("fetch %s: %w", url, lastErr)
}

func cmdUnzip(zipPath, dest string) error {
	r, err := zip.OpenReader(zipPath)
	if err != nil {
		return err
	}
	defer r.Close()
	for _, f := range r.File {
		name := filepath.Clean(filepath.FromSlash(f.Name))
		if name == "." || filepath.IsAbs(name) || name == ".." ||
			strings.HasPrefix(name, ".."+string(os.PathSeparator)) {
			return fmt.Errorf("unsafe zip entry %q", f.Name)
		}
		target := filepath.Join(dest, name)
		if f.FileInfo().IsDir() {
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
			continue
		}
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		mode := f.Mode().Perm()
		if mode == 0 {
			mode = 0o644
		}
		out, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
		if err != nil {
			return err
		}
		in, err := f.Open()
		if err != nil {
			out.Close()
			return err
		}
		_, copyErr := io.Copy(out, in)
		in.Close()
		closeErr := out.Close()
		if copyErr != nil {
			return copyErr
		}
		if closeErr != nil {
			return closeErr
		}
	}
	return nil
}

type packEntry struct {
	path string
	info os.FileInfo
}

func cmdPack(src, out string) error {
	src = filepath.Clean(src)
	var entries []packEntry
	err := filepath.Walk(src, func(p string, info os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		if p == src {
			return nil
		}
		entries = append(entries, packEntry{p, info})
		return nil
	})
	if err != nil {
		return err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].path < entries[j].path })

	f, err := os.Create(out)
	if err != nil {
		return err
	}
	w := zip.NewWriter(f)
	fixed := time.Date(1980, 1, 1, 0, 0, 0, 0, time.UTC)
	for _, e := range entries {
		rel, err := filepath.Rel(src, e.path)
		if err != nil {
			f.Close()
			return err
		}
		name := filepath.ToSlash(rel)
		if e.info.IsDir() {
			h := &zip.FileHeader{Name: name + "/", Method: zip.Store}
			h.SetMode(os.ModeDir | 0o755)
			h.Modified = fixed
			if _, err := w.CreateHeader(h); err != nil {
				f.Close()
				return err
			}
			continue
		}
		if !e.info.Mode().IsRegular() {
			f.Close()
			return fmt.Errorf("unsupported non-regular payload entry %s", e.path)
		}
		h := &zip.FileHeader{Name: name, Method: zip.Deflate}
		h.SetMode(e.info.Mode().Perm())
		h.Modified = fixed
		wr, err := w.CreateHeader(h)
		if err != nil {
			f.Close()
			return err
		}
		in, err := os.Open(e.path)
		if err != nil {
			f.Close()
			return err
		}
		_, copyErr := io.Copy(wr, in)
		in.Close()
		if copyErr != nil {
			f.Close()
			return copyErr
		}
	}
	if err := w.Close(); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

func cmdAppend(launcher, payloadZip, out string) error {
	lf, err := os.Open(launcher)
	if err != nil {
		return err
	}
	defer lf.Close()
	zf, err := os.Open(payloadZip)
	if err != nil {
		return err
	}
	defer zf.Close()
	of, err := os.Create(out)
	if err != nil {
		return err
	}
	defer of.Close()
	if _, err := io.Copy(of, lf); err != nil {
		return err
	}
	offset, err := of.Seek(0, io.SeekCurrent)
	if err != nil {
		return err
	}
	if _, err := io.Copy(of, zf); err != nil {
		return err
	}
	end, err := of.Seek(0, io.SeekCurrent)
	if err != nil {
		return err
	}
	footer := make([]byte, 24)
	copy(footer[:8], footerMagic)
	binary.LittleEndian.PutUint64(footer[8:16], uint64(offset))
	binary.LittleEndian.PutUint64(footer[16:24], uint64(end-offset))
	_, err = of.Write(footer)
	return err
}

// cmdDigest resolves artifact URLs + SHA-256 digests for a release version
// from the official metadata and prints "kind<TAB>url<TAB>sha256" lines.
func cmdDigest(version string) error {
	var rel struct {
		Assets []struct {
			Name   string `json:"name"`
			URL    string `json:"browser_download_url"`
			Digest string `json:"digest"`
		} `json:"assets"`
	}
	if err := getJSON("https://api.github.com/repos/mistralai/mistral-vibe/releases/tags/v"+version, &rel); err != nil {
		return fmt.Errorf("GitHub release metadata: %w", err)
	}
	found := map[string][2]string{}
	want := map[string]string{
		"appserver-linux":   "vibe-app-server-linux-x86_64-" + version + ".zip",
		"appserver-windows": "vibe-app-server-windows-x86_64-" + version + ".zip",
	}
	for _, a := range rel.Assets {
		for kind, name := range want {
			if a.Name == name {
				found[kind] = [2]string{a.URL, strings.TrimPrefix(a.Digest, "sha256:")}
			}
		}
	}
	var pypi struct {
		URLs []struct {
			Filename string `json:"filename"`
			URL      string `json:"url"`
			Digests  struct {
				SHA256 string `json:"sha256"`
			} `json:"digests"`
		} `json:"urls"`
	}
	if err := getJSON("https://pypi.org/pypi/mistral-vibe/"+version+"/json", &pypi); err != nil {
		return fmt.Errorf("PyPI metadata: %w", err)
	}
	for _, u := range pypi.URLs {
		if !strings.HasPrefix(u.Filename, "mistral_vibe-"+version+"-") {
			continue
		}
		switch {
		case strings.HasSuffix(u.Filename, "-manylinux_2_28_x86_64.whl"):
			found["wheel-linux"] = [2]string{u.URL, u.Digests.SHA256}
		case strings.HasSuffix(u.Filename, "-win_amd64.whl"):
			found["wheel-windows"] = [2]string{u.URL, u.Digests.SHA256}
		}
	}
	for _, kind := range []string{"appserver-linux", "appserver-windows", "wheel-linux", "wheel-windows"} {
		v, ok := found[kind]
		if !ok || v[0] == "" || v[1] == "" {
			return fmt.Errorf("no %s artifact found for vibe %s", kind, version)
		}
		fmt.Printf("%s\t%s\t%s\n", kind, v[0], v[1])
	}
	return nil
}

func getJSON(url string, v interface{}) error {
	resp, err := get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fmt.Errorf("HTTP %d for %s", resp.StatusCode, url)
	}
	return json.NewDecoder(resp.Body).Decode(v)
}
__VIBE_EMBED_11__
cat > "$WORK/cleanup-credentials.sh" <<'__VIBE_EMBED_12__'
#!/usr/bin/env bash
# cleanup-credentials.sh — remove Mistral Vibe credentials from THIS machine
# after using the portable vibe-cli stick.
#
# Run it with:  bash cleanup-credentials.sh
#
# What it removes:
#   1. OS keyring (Linux Secret Service / GNOME Keyring) entries for the
#      services vibe uses:
#        - ai.mistral.vibe       Mistral API key + MCP OAuth tokens
#                                (legacy service name: vibe)
#        - ai.mistral.vibe.oidc  OIDC sign-in tokens + encryption key
#   2. Credential files in $VIBE_HOME (default: ~/.vibe):
#        .env (only the MISTRAL_API_KEY line; other providers' keys are kept)
#        auth_mechanism.json, whoami_cache.json, oidc_tokens.json,
#        oidc_tokens.sealed.json, mcp_oauth_tokens.json
#   3. The portable launcher's extraction cache
#        ($XDG_CACHE_HOME or ~/.cache)/vibe-cli
#
# What it does NOT touch:
#   - MISTRAL_API_KEY exported in your current shell (unset it yourself)
#   - other applications' keyring entries
#   - vibe sessions, logs and config.toml (delete $VIBE_HOME manually for a
#     full removal; note config.toml can contain MCP server headers you added)
set -u

VIBE_HOME_DIR="${VIBE_HOME:-${HOME}/.vibe}"
CACHE_BASE="${XDG_CACHE_HOME:-${HOME}/.cache}"

echo "== Mistral Vibe credential cleanup =="
echo "VIBE_HOME: ${VIBE_HOME_DIR}"
echo

# --- 1. OS keyring ----------------------------------------------------------
if command -v secret-tool >/dev/null 2>&1; then
  # Linux: Secret Service (GNOME Keyring / KWallet via libsecret)
  for svc in ai.mistral.vibe ai.mistral.vibe.oidc vibe; do
    if secret-tool clear service "$svc" 2>/dev/null; then
      echo "keyring: cleared service '${svc}' (or no entries were present)"
    else
      echo "keyring: could not clear '${svc}' (keyring locked or unavailable?)"
    fi
  done
elif [ -x /usr/bin/security ]; then
  # macOS: Keychain (vibe stores via /usr/bin/security add-generic-password)
  for svc in ai.mistral.vibe ai.mistral.vibe.oidc vibe; do
    n=0
    while [ "$n" -lt 50 ] && /usr/bin/security delete-generic-password -s "$svc" >/dev/null 2>&1; do
      n=$((n + 1))
    done
    if [ "$n" -gt 0 ]; then
      echo "keyring: deleted $n Keychain item(s) for service '${svc}'"
    else
      echo "keyring: no Keychain items for '${svc}'"
    fi
  done
elif command -v python3 >/dev/null 2>&1 && python3 -c "import secretstorage" >/dev/null 2>&1; then
  python3 - <<'PYEOF'
import secretstorage

bus = secretstorage.dbus_init()
collection = secretstorage.get_default_collection(bus)
if collection.is_locked():
    collection.unlock()
for service in ("ai.mistral.vibe", "ai.mistral.vibe.oidc", "vibe"):
    items = list(collection.search_items({"service": service}))
    for item in items:
        item.delete()
    print(f"keyring: deleted {len(items)} item(s) for service '{service}'")
PYEOF
else
  echo "keyring: no supported keyring tool found (need 'secret-tool' on Linux,"
  echo "  /usr/bin/security on macOS, or python3 'secretstorage')."
  echo "  Install libsecret and re-run this script"
  echo "    (Debian/Ubuntu: sudo apt install libsecret-tools"
  echo "     Arch:          sudo pacman -S libsecret)"
  echo "  or delete the entries manually:"
  echo "    Linux:   'Passwords and Keys' (Seahorse) — services ai.mistral.vibe,"
  echo "             ai.mistral.vibe.oidc and vibe"
  echo "    macOS:   Keychain Access — same service names"
fi
echo

# --- 2. credential files in VIBE_HOME ---------------------------------------
for f in auth_mechanism.json whoami_cache.json oidc_tokens.json \
         oidc_tokens.sealed.json mcp_oauth_tokens.json; do
  if [ -f "${VIBE_HOME_DIR}/${f}" ]; then
    rm -f "${VIBE_HOME_DIR}/${f}" && echo "removed ${VIBE_HOME_DIR}/${f}"
  fi
done

ENV_FILE="${VIBE_HOME_DIR}/.env"
if [ -f "${ENV_FILE}" ]; then
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?MISTRAL_API_KEY[[:space:]]*=' "${ENV_FILE}"; then
    grep -vE '^[[:space:]]*(export[[:space:]]+)?MISTRAL_API_KEY[[:space:]]*=' "${ENV_FILE}" > "${ENV_FILE}.cleanup-tmp"
    mv "${ENV_FILE}.cleanup-tmp" "${ENV_FILE}"
    chmod 600 "${ENV_FILE}" 2>/dev/null
    echo "removed MISTRAL_API_KEY from ${ENV_FILE}"
  fi
  if [ ! -s "${ENV_FILE}" ]; then
    rm -f "${ENV_FILE}" && echo "removed now-empty ${ENV_FILE}"
  fi
fi
echo

# --- 3. portable extraction cache -------------------------------------------
if [ -d "${CACHE_BASE}/vibe-cli" ]; then
  rm -rf "${CACHE_BASE}/vibe-cli" && echo "removed extraction cache ${CACHE_BASE}/vibe-cli"
fi

echo
echo "Done. If MISTRAL_API_KEY is exported in this shell, unset it manually:"
echo "  unset MISTRAL_API_KEY"
echo "Sessions/logs/config remain in ${VIBE_HOME_DIR} (remove the folder for a full wipe)."
__VIBE_EMBED_12__
cat > "$WORK/.env" <<'__VIBE_EMBED_13__'
# ============================================================================
# Mistral Vibe portable stick - credentials file (.env)
# ============================================================================
# This file sits NEXT TO vibe-cli.exe / vibe-cli-linux-amd64 on the stick.
# The portable launcher loads it automatically at startup and exports the
# variables into vibe - so you can save a token here and log in without
# typing anything on the host machine.
#
# How to use:
#   1. Open this file in a text editor (Windows: Notepad, Linux: any editor).
#   2. Uncomment the line you need and paste your value after the '='.
#   3. Save the file, then start vibe-cli again. That's it.
#
# Rules:
#   - One variable per line:  NAME=value     (no spaces around the '=')
#   - Lines starting with '#' are comments and are ignored.
#   - Quotes are optional:  NAME="value"  and  NAME=value  are the same.
#   - Variables you export in your terminal always WIN over this file.
#   - The loader tells you on startup how many variables it loaded (never
#     the values themselves).
#
# WARNING: this file is PLAIN TEXT on the stick. Anyone holding the stick can
# read it. Do not lend the stick out with a real token saved in it, and run
# cleanup-credentials.exe / cleanup-credentials.sh after using vibe on
# someone else's computer.
#
# ----------------------------------------------------------------------------
# Mistral API key - create one at https://console.mistral.ai/api-keys :
# MISTRAL_API_KEY=paste_your_key_here
#
# Optional: force legacy API-key auth (ignored by stick OIDC mode):
# VIBE_AUTH_MECHANISM=api_key
#
# Optional: persist OIDC login on this stick (off by default). When enabled,
# the launcher uses .vibe next to the launcher for VIBE_HOME, file-backed
# tokens, OIDC, and device flow by default. It clears API-key overrides.
# WARNING: file-backed tokens are not encrypted and may be readable by anyone
# with access to the stick. Keep the stick secure.
# VIBE_CLI_PORTABLE_STICK_LOGIN=1
#
# Optional: keep the extracted app cache after closing Vibe. By default the
# per-run cache is removed on exit; uncomment to retain it for faster repeats:
# VIBE_CLI_PORTABLE_CLEANUP=0
#
# Optional: keep vibe's config/sessions in a custom folder on the host
# instead of the default ~/.vibe (Windows example shown, Linux: /tmp/vibe):
# VIBE_HOME=C:\vibe-home
#
# Optional: load a different env file instead of this one:
# (set VIBE_PORTABLE_ENV_FILE in your terminal before launching)
# ============================================================================
__VIBE_EMBED_13__

# ---- build the helper tool --------------------------------------------------
echo "==> building helper tool"
(cd "$SRC/pktool" && go mod init pktool >/dev/null 2>&1 || true)
(cd "$SRC/pktool" && CGO_ENABLED=0 GOPROXY=off GOTOOLCHAIN=local go build -trimpath -o "$WORK/pktool" .)
PK="$WORK/pktool"

# ---- resolve artifacts (URL + expected SHA-256) -----------------------------
echo "==> resolving artifacts for vibe $VERSION"
DL="$WORK/dl"
mkdir -p "$DL"
if [ "$VERSION" = "3.2.7" ]; then
  # Pinned to the official v3.2.7 release digests (verified at build time).
  URL_APP_LINUX="https://github.com/mistralai/mistral-vibe/releases/download/v3.2.7/vibe-app-server-linux-x86_64-3.2.7.zip"
  SHA_APP_LINUX="cfc5def63f9c29ac0835f213f1cc9bcfc6d280049d91845a3608043f680d8811"
  URL_APP_WIN="https://github.com/mistralai/mistral-vibe/releases/download/v3.2.7/vibe-app-server-windows-x86_64-3.2.7.zip"
  SHA_APP_WIN="ea9021931c27c484e9a59d4697d4ff4ea589ed98358eaceefee6e161306f21ae"
  URL_WHEEL_LINUX="https://files.pythonhosted.org/packages/b0/10/5544429c149521a3ab62bfe51373f73a590dbb10fd32972fdd29c03f76b1/mistral_vibe-3.2.7-cp312-abi3-manylinux_2_28_x86_64.whl"
  SHA_WHEEL_LINUX="b2d997a41dd615ad2a6b49f48cb2d1ce9ef756190b8f591fcb958277a19fe636"
  URL_WHEEL_WIN="https://files.pythonhosted.org/packages/ab/e4/27659ea2f4858033f70fa69e1a0d79f3aa2ebf30c83537a8b2dec924948e/mistral_vibe-3.2.7-cp312-abi3-win_amd64.whl"
  SHA_WHEEL_WIN="61e3ee031ab080356d7b1e0fb856c9f1cf3feb0bfa1e2f32f1c9056e347f299e"
else
  if ! "$PK" digest "$VERSION" > "$WORK/digests.tsv"; then
    echo "error: could not resolve official artifacts for vibe $VERSION" >&2
    exit 1
  fi
  while IFS="$(printf '\t')" read -r kind url sha; do
    case "$kind" in
      appserver-linux)   URL_APP_LINUX="$url";  SHA_APP_LINUX="$sha" ;;
      appserver-windows) URL_APP_WIN="$url";    SHA_APP_WIN="$sha" ;;
      wheel-linux)       URL_WHEEL_LINUX="$url"; SHA_WHEEL_LINUX="$sha" ;;
      wheel-windows)     URL_WHEEL_WIN="$url";  SHA_WHEEL_WIN="$sha" ;;
    esac
  done < "$WORK/digests.tsv"
fi

fetch_verify() { # <out-file> <url> <expected-sha256>
  echo "==> downloading $(basename "$1")"
  "$PK" fetch "$2" "$1"
  got=$("$PK" sha256 "$1")
  if [ "$got" != "$3" ]; then
    echo "error: SHA-256 mismatch for $(basename "$1")" >&2
    echo "  expected: $3" >&2
    echo "  got:      $got" >&2
    echo "  refusing to continue — corrupt download or changed release" >&2
    exit 1
  fi
  echo "    sha256 ok"
}
fetch_verify "$DL/appserver-linux.zip"  "$URL_APP_LINUX"  "$SHA_APP_LINUX"
fetch_verify "$DL/appserver-windows.zip" "$URL_APP_WIN"   "$SHA_APP_WIN"
fetch_verify "$DL/wheel-linux.whl"      "$URL_WHEEL_LINUX" "$SHA_WHEEL_LINUX"
fetch_verify "$DL/wheel-windows.whl"    "$URL_WHEEL_WIN"  "$SHA_WHEEL_WIN"

# ---- extract + stage payloads ------------------------------------------------
echo "==> extracting components"
PL="$WORK/payload-linux"
PW="$WORK/payload-windows"
mkdir -p "$PL/app-server" "$PW/app-server" "$WORK/wheel-linux" "$WORK/wheel-windows"
"$PK" unzip "$DL/appserver-linux.zip" "$PL/app-server"
"$PK" unzip "$DL/appserver-windows.zip" "$PW/app-server"
"$PK" unzip "$DL/wheel-linux.whl" "$WORK/wheel-linux"
"$PK" unzip "$DL/wheel-windows.whl" "$WORK/wheel-windows"
cp "$WORK/wheel-linux/vibe/_bin/vibe-rs" "$PL/vibe-rs"
cp "$WORK/wheel-windows/vibe/_bin/vibe-rs.exe" "$PW/vibe-rs.exe"
if [ "$STRIP" = 1 ]; then
  strip --strip-debug "$PL/vibe-rs" 2>/dev/null || echo "warning: strip failed — continuing unstripped" >&2
fi
chmod 755 "$PL/vibe-rs" "$PL/app-server/vibe-app-server" "$PW/vibe-rs.exe" "$PW/app-server/vibe-app-server.exe" 2>/dev/null || true
rm -rf "$WORK/wheel-linux" "$WORK/wheel-windows"

# ---- pack payloads, build launchers, assemble --------------------------------
echo "==> packing payloads"
"$PK" pack "$PL" "$WORK/payload-linux.zip"
"$PK" pack "$PW" "$WORK/payload-windows.zip"
HASH_L=$("$PK" sha256 "$WORK/payload-linux.zip")
HASH_W=$("$PK" sha256 "$WORK/payload-windows.zip")
echo "    linux payload sha256:   $HASH_L"
echo "    windows payload sha256: $HASH_W"

echo "==> building launchers (Go, offline)"
(cd "$SRC/launcher" && go mod init vibe-cli-portable >/dev/null 2>&1 || true)
(cd "$SRC/launcher" && CGO_ENABLED=0 GOPROXY=off GOTOOLCHAIN=local GOOS=linux GOARCH=amd64 \
  go build -trimpath -ldflags "-s -w -X main.version=$VERSION -X main.payloadHash=$HASH_L" -o "$WORK/launcher-linux" .)
(cd "$SRC/launcher" && CGO_ENABLED=0 GOPROXY=off GOTOOLCHAIN=local GOOS=windows GOARCH=amd64 \
  go build -trimpath -ldflags "-s -w -X main.version=$VERSION -X main.payloadHash=$HASH_W" -o "$WORK/launcher-windows.exe" .)

echo "==> assembling single-file binaries"
"$PK" append "$WORK/launcher-linux" "$WORK/payload-linux.zip" "$WORK/vibe-cli-linux-amd64"
"$PK" append "$WORK/launcher-windows.exe" "$WORK/payload-windows.zip" "$WORK/vibe-cli.exe"
cp "$SCRIPT_DIR/update.sh" "$SCRIPT_DIR/update.cmd" "$WORK/"
chmod 755 "$WORK/vibe-cli-linux-amd64" "$WORK/vibe-cli.exe" "$WORK/update.sh" "$WORK/update.cmd"

echo "==> building cleanup tool"
(cd "$SRC/cleanup" && go mod init vibe-cleanup >/dev/null 2>&1 || true)
(cd "$SRC/cleanup" && CGO_ENABLED=0 GOPROXY=off GOTOOLCHAIN=local GOOS=windows GOARCH=amd64 \
  go build -trimpath -ldflags "-s -w" -o "$WORK/cleanup-credentials.exe" .)
chmod 755 "$WORK/cleanup-credentials.exe"

# ---- verify build outputs -----------------------------------------------------
echo "==> verifying build outputs"
[ "$(head -c 4 "$WORK/vibe-cli-linux-amd64" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] \
  || { echo "error: Linux output is not an ELF binary" >&2; exit 1; }
[ "$(head -c 2 "$WORK/vibe-cli.exe")" = "MZ" ] \
  || { echo "error: Windows output is not a PE binary" >&2; exit 1; }
[ "$(head -c 2 "$WORK/cleanup-credentials.exe")" = "MZ" ] \
  || { echo "error: cleanup output is not a PE binary" >&2; exit 1; }
for f in vibe-cli.exe vibe-cli-linux-amd64; do
  [ "$(tail -c 24 "$WORK/$f" | head -c 8)" = "VIBECLIP" ] \
    || { echo "error: $f is missing its payload footer" >&2; exit 1; }
done

if [ "$RUN_TEST" = 1 ] && [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
  echo "==> smoke test: executing the built Linux binary"
  mkdir -p "$WORK/testhome" "$WORK/testcache"
  out=$(env -i HOME="$WORK/testhome" XDG_CACHE_HOME="$WORK/testcache" PATH="/usr/bin:/bin" \
    "$WORK/vibe-cli-linux-amd64" --version 2>"$WORK/test.err" | head -1)
  if [ "$out" != "vibe $VERSION" ]; then
    echo "error: smoke test failed (got: '$out')" >&2
    sed 's/^/  /' "$WORK/test.err" >&2
    exit 1
  fi
  echo "    ok: $out"
  rm -rf "$WORK/testhome" "$WORK/testcache"
else
  echo "==> skipping run test (not Linux/x86_64 or --no-run-test given)"
fi

if [ "$DRY_RUN" = 1 ]; then
  PHASE=done
  echo "==> dry run complete — everything built and verified; stick untouched"
  exit 0
fi

# ---- atomic install with rollback ---------------------------------------------
echo "==> installing to $STICK"
PHASE=installing
for f in $FILES; do
  cp "$WORK/$f" "$STICK/.$f.new"
  sync -f "$STICK" 2>/dev/null || sync
  a=$("$PK" sha256 "$WORK/$f")
  b=$("$PK" sha256 "$STICK/.$f.new")
  if [ "$a" != "$b" ]; then
    echo "error: copy verification failed for $f" >&2
    exit 1
  fi
  [ -e "$STICK/$f" ] && cp -p "$STICK/$f" "$STICK/.$f.bak"
  mv -f "$STICK/.$f.new" "$STICK/$f"
  echo "    updated $f"
done

echo "==> verifying installed files"
for f in $FILES; do
  a=$("$PK" sha256 "$WORK/$f")
  b=$("$PK" sha256 "$STICK/$f")
  [ "$a" = "$b" ] || { echo "error: post-install verification failed for $f" >&2; exit 1; }
done

if [ "$RUN_TEST" = 1 ] && [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
  FSTYPE=$(stat -f -c %T "$STICK" 2>/dev/null || echo unknown)
  if [ "$FSTYPE" = "vfat" ] || [ "$FSTYPE" = "msdos" ]; then
    echo "==> skipping stick run test on $FSTYPE (extension-less binaries are not"
    echo "    executable on showexec mounts; chmod +x after copying to a Linux disk)"
  else
    echo "==> smoke test: executing the installed Linux binary from the stick"
    mkdir -p "$WORK/testhome2" "$WORK/testcache2"
    out=$(env -i HOME="$WORK/testhome2" XDG_CACHE_HOME="$WORK/testcache2" PATH="/usr/bin:/bin" \
      "$STICK/vibe-cli-linux-amd64" --version 2>/dev/null | head -1)
    if [ "$out" != "vibe $VERSION" ]; then
      echo "error: stick run test failed (got: '$out')" >&2
      exit 1
    fi
    echo "    ok: $out"
    rm -rf "$WORK/testhome2" "$WORK/testcache2"
  fi
fi

PHASE=done
sync
echo
echo "==> stick updated successfully:"
for f in $FILES; do
  printf '    %-28s %s bytes\n' "$f" "$(stat -c %s "$STICK/$f")"
done
echo
echo "Safe to unmount. Notes:"
echo "  - Windows: the launcher retains a legacy API-key default for older payloads."
echo "    Mistral Vibe 3.2.8 uses OIDC by default. For stick-local OIDC tokens,"
echo "    set VIBE_CLI_PORTABLE_STICK_LOGIN=1 in the stick's .env."
echo "  - Both launchers load the stick's .env at startup. Stick OIDC mode"
echo "    clears API-key overrides; use /login or vibe --setup to authenticate."
