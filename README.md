# portable-vibe-cli

Automatic portable builds of [Mistral Vibe](https://github.com/mistralai/mistral-vibe) for USB sticks.

## What this repo does

A GitHub Action watches the upstream `mistralai/mistral-vibe` releases (scheduled
every 6 hours, plus manual dispatch and pushes to the build inputs). When Mistral
publishes a new version, the workflow:

1. **syncs this repo** — commits the new version to the `VERSION` pin file,
2. **rebuilds** the portable stick files with `vibe-stick-update.sh`
   (every download SHA-256-verified against the official release digests,
   smoke-tested before packaging),
3. **publishes a GitHub release** `vX.Y.Z` with the binaries.

Manual trigger: **Actions → Build portable vibe-cli release → Run workflow**
(optionally with a specific version).

## Release files

| File | Purpose |
|---|---|
| `vibe-cli.exe` | Windows x86-64 portable launcher (double-click). OIDC sign-in is disabled by default (`VIBE_CLI_OIDC_ENABLED=0`) because the OIDC flow is broken on Windows; vibe uses API-key auth. Set `VIBE_CLI_OIDC_ENABLED=1` to re-enable. |
| `vibe-cli-linux-amd64` | Linux x86-64 portable launcher (glibc >= 2.28). No `.exe` suffix — note: on vfat sticks mounted with `showexec`, extension-less files are not executable, so `chmod +x` after copying to a Linux disk (the update script skips its stick run-test on vfat for this reason). |
| `cleanup-credentials.exe` / `cleanup-credentials.sh` | Remove vibe credentials (OS keyring services `ai.mistral.vibe`, `ai.mistral.vibe.oidc`, legacy `vibe`; `~/.vibe` credential files; extraction cache) from a host after using the stick. |
| `.env` | Stick credentials file, loaded automatically by both launchers at startup. Uncomment `MISTRAL_API_KEY=...` and paste a token to log in without typing. Ships with commented examples only (inert). Explicit shell exports always win over the file. |
| `portable-vibe-cli-X.Y.Z.zip` | All of the above, zipped. |

First run on a machine extracts ~400 MB to the host cache
(`~/.cache/vibe-cli` / `%LOCALAPPDATA%\vibe-cli`); later runs are instant.
The cleanup scripts remove that cache too.

## Local use

```bash
./vibe-stick-update.sh /path/to/mounted/stick   # rebuild + atomically update the stick
./vibe-stick-update.sh --help                   # all options (--version, --force, --dry-run, ...)
```

Requirements: bash, Go >= 1.18, coreutils, util-linux. Optional: binutils (`strip`).
Tested on Arch Linux and Debian. The script fails safely: verified downloads only,
temp-dir builds, smoke test before install, checksum-verified copies with automatic
rollback on failure.

## Licenses

The launcher/cleanup/packing sources embedded in `vibe-stick-update.sh` are original
to this repo. The bundled vibe components are the official `mistralai/mistral-vibe`
release artifacts, licensed under the Apache License 2.0 (see the upstream repository).
