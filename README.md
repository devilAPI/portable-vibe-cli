# portable-vibe-cli

**Portable [Mistral Vibe](https://github.com/mistralai/mistral-vibe) builds for USB sticks — Windows and Linux.**

[![Latest release](https://img.shields.io/github/v/release/devilAPI/portable-vibe-cli?label=latest%20release&color=blue)](https://github.com/devilAPI/portable-vibe-cli/releases/latest)
[![Build status](https://img.shields.io/github/actions/workflow/status/devilAPI/portable-vibe-cli/build-release.yml?label=build)](https://github.com/devilAPI/portable-vibe-cli/actions/workflows/build-release.yml)
[![License](https://img.shields.io/github/license/devilAPI/portable-vibe-cli)](./LICENSE)

Run Vibe from a USB stick without a traditional installation. This repository automatically builds and publishes portable launchers, credential cleanup tools, and a ready-to-use ZIP whenever upstream Mistral Vibe releases a new version.

## Quick start

1. Download `portable-vibe-cli-X.Y.Z.zip` from the [latest release](https://github.com/devilAPI/portable-vibe-cli/releases/latest).
2. Extract the ZIP to your USB stick.
3. Start the launcher for your platform:
   - **Windows:** run `vibe-cli.exe`.
   - **Linux:** run `./vibe-cli-linux-amd64`. If necessary, run `chmod +x vibe-cli-linux-amd64` first.
4. Sign in with your Mistral account. For a self-contained stick login, enable `VIBE_CLI_PORTABLE_STICK_LOGIN=1` in `.env`, then run `vibe --setup` or `/login` (see below).

> **Cache cleanup:** by default, each launch extracts about 400 MB to a per-run host cache (`~/.cache/vibe-cli` on Linux or `%LOCALAPPDATA%\vibe-cli` on Windows) and removes that directory when the app closes. Set `VIBE_CLI_PORTABLE_CLEANUP=0` to keep the per-version cache for faster subsequent runs. The cleanup scripts can remove retained caches too.

## Features

- Automatic portable builds tracked to upstream Mistral Vibe releases.
- Windows and Linux launchers plus credential cleanup utilities.
- SHA-256 verification for every upstream download.
- Smoke tests and checksum-verified installs with rollback on failure.
- Automatic removal of the extracted app cache when the app closes.
- Optional stick-local OIDC login with device flow (off by default).
- Optional `.env` credentials file loaded automatically by both launchers.

## Release files

| File | Purpose |
|---|---|
| `vibe-cli.exe` | Windows x86-64 portable launcher. Retains a legacy API-key default for older payloads; Mistral Vibe 3.2.8 uses OIDC by default. Enable `VIBE_CLI_PORTABLE_STICK_LOGIN=1` for stick-local OIDC tokens and device flow. |
| `vibe-cli-linux-amd64` | Linux x86-64 portable launcher (glibc >= 2.28). On vfat sticks mounted with `showexec`, extension-less files are not executable, so run `chmod +x` after copying to a Linux disk. |
| `cleanup-credentials.exe` / `cleanup-credentials.sh` | Remove Vibe credentials from the host, including OS keyring services `ai.mistral.vibe`, `ai.mistral.vibe.oidc`, and legacy `vibe`, plus `~/.vibe` credential files and the extraction cache. |
| `update.sh` | Linux script that updates the stick to the latest GitHub release. |
| `update.cmd` | Windows CMD script (Windows 7 and later) that updates the stick to the latest GitHub release. |
| `.env` | Credentials file loaded automatically by both launchers. It ships with commented examples only; explicit shell exports take precedence. |
| `portable-vibe-cli-X.Y.Z.zip` | All of the above plus `README.md` and `GITHUB.url`, with both updaters included, zipped. Recommended download. |
| `portable-vibe-cli-X.Y.Z.zip.sha256` | SHA-256 checksum for the versioned ZIP, used by both updaters. |

> GitHub may rename the `.env` release asset to `default.env` when downloading it individually. Rename it back to `.env`; the ZIP already contains the correct filename.

## Stick-local OIDC login (opt-in)

Mistral Vibe 3.2.8 uses OIDC for Mistral account sign-in. To keep the login on the USB stick instead of relying on a long-lived API key, uncomment `VIBE_CLI_PORTABLE_STICK_LOGIN=1` in the stick's `.env`.

When enabled, the launcher:

- sets `VIBE_HOME` to `.vibe` next to the launcher (or respects an explicit `VIBE_HOME`);
- sets `VIBE_TOKEN_STORE=file` (and `VIBE_CLI_OIDC_ENABLED=1` for older payloads);
- defaults `VIBE_CLI_OIDC_FLOW=device` for headless machines;
- clears `MISTRAL_API_KEY` and `VIBE_AUTH_MECHANISM` so API-key settings do not override OIDC.

Mistral Vibe 3.2.8 ignores the old `VIBE_CLI_OIDC_ENABLED=0` kill-switch for registered Mistral issuers; clearing API-key overrides ensures OIDC is used.

Run `vibe --setup` or `/login` once to authenticate. By default, tokens and auth state remain in the stick's `.vibe` directory. To remove them, run `/logout` from the stick launcher or delete the configured `VIBE_HOME` directory.

> **Security warning:** `VIBE_TOKEN_STORE=file` stores tokens as JSON, not encrypted data. USB filesystems such as vfat may not enforce `0600`/`0700` permissions. Anyone with access to the stick could steal the login. Use this mode only on a stick you control; for shared sticks, use per-host OS keyring sign-in instead.

## Updating from GitHub

The ZIP includes `update.sh` for Linux and `update.cmd` for Windows. They read `VERSION` from the repository's raw `main` branch, then download `portable-vibe-cli-X.Y.Z.zip` and its matching `.sha256` file from the corresponding `vX.Y.Z` release. They verify the checksum and replace the portable files. Existing `.env` and `.vibe` data is preserved.

**Linux:**

```bash
bash update.sh
```

Requirements: `curl` or `wget`, `sha256sum` or `shasum`, and `unzip` or `python3`.

**Windows CMD (Windows 7 and later):**

```bat
cmd /c update.cmd
```

Uses the PowerShell and Windows Shell components included with Windows; PowerShell 5 or later is not required. On Windows 7, install current Windows/.NET security updates so GitHub's TLS 1.2 requirement is supported.

Each release publishes `portable-vibe-cli-X.Y.Z.zip` and `portable-vibe-cli-X.Y.Z.zip.sha256`; the updaters do not use a fixed `latest` archive.

## Credential cleanup

Run `cleanup-credentials.exe` on Windows or `bash cleanup-credentials.sh` on Linux/macOS **after using the stick on a shared, public, or borrowed computer**. It removes Vibe's host keyring entries, login credential files, and extracted app cache from that machine.

It does **not** unset `MISTRAL_API_KEY` exported in your current shell, remove a key saved in the stick's own `.env`, or delete Vibe sessions, logs, and `config.toml`. Delete the stick's `.env` key separately before lending it, unset shell exports manually, and remove `~/.vibe` manually for a full wipe. If you enabled stick-local OIDC, the host cleanup tools also do not remove those stick-local tokens; run `/logout` from the stick launcher or delete the configured `VIBE_HOME` directory as described above.

## How releases work

A GitHub Action watches upstream `mistralai/mistral-vibe` releases every six hours. It can also be triggered manually or by pushes to the build inputs. When a new version is detected, the workflow:

1. **Rebuilds the portable stick files** with `vibe-stick-update.sh`, verifying every download against the official release digests and smoke-testing before packaging.
2. **Publishes a GitHub release** (`vX.Y.Z`) with the binaries, versioned ZIP, and versioned checksum.
3. **Syncs this repo** by committing the new version to `VERSION` only after the release assets are available.

To build a specific version manually, open **Actions → Build portable vibe-cli release → Run workflow** and enter the version.

## Build or update a stick locally

```bash
git clone https://github.com/devilAPI/portable-vibe-cli.git
cd portable-vibe-cli

./vibe-stick-update.sh /path/to/mounted/stick   # rebuild and atomically update the stick
./vibe-stick-update.sh --help                   # options including --version, --force, and --dry-run
```

Requirements: bash, Go >= 1.18, coreutils, and util-linux. Optional: binutils (`strip`). Tested on Arch Linux and Debian.

The build script fails safely: it uses verified downloads, temporary build directories, smoke tests before installation, checksum-verified copies, and automatic rollback on failure.

## Security and privacy

- Upstream artifacts are SHA-256-verified against official release digests before packaging.
- Updaters verify the versioned release ZIP against its published SHA-256 checksum before installing it.
- Release archives are smoke-tested before publication.
- The distributed `.env` contains no credentials; only commented examples are included.
- Cleanup utilities remove Vibe credentials and the local extraction cache from the host.
- Optional stick OIDC mode stores file-backed tokens on the USB stick; they are not encrypted and require careful handling.
- API keys stored on a USB stick should be protected like any other credential.

## License

The original launcher, cleanup, packing, and build sources in this repository are licensed under the [Apache License 2.0](./LICENSE).

The bundled Vibe components are official `mistralai/mistral-vibe` release artifacts, also licensed under Apache License 2.0. See the [upstream repository](https://github.com/mistralai/mistral-vibe) for third-party notices.
