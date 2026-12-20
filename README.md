# AutoGUN

MoonLoader / SA-MP Lua script. Current release: **4.4.12**.

## Files

- `AutoGUN.lua` — script with GitHub update check enabled.
- `version.txt` — latest version; keep it in sync with `script_version(...)` and the updater's current-version string.
- `release.json` — release metadata.

## Update behavior

After SA-MP becomes available, the script waits five seconds and checks `version.txt` on this public repository (manual check: `/gunupdate` or the settings button). When a higher version is found it downloads `checksum.txt`, then `AutoGUN.lua` into a temporary file, and installs it only after every check passes:

- CRC32 of the downloaded file matches the checksum manifest;
- file size stays within sane limits;
- it starts with `script_name("AutoGUN")` and the embedded `script_version(...)` matches the manifest.

The installed script is first renamed to `AutoGUN.lua.autogun-backup`; if the swap fails, the backup is restored. After a successful update the script asks you to reload it or restart the game. No GitHub token is used by clients.

## Publishing a release

1. Bump `script_version(...)` and `VERSION` in `AutoGUN.lua`.
2. Set the matching version in `version.txt` and `release.json`.
3. Recompute `checksum.txt` as `<version>|<crc32 of AutoGUN.lua>` — 8 lowercase hex digits.
4. Commit **all** files together and push to `main`; a release whose checksum does not match the script is rejected by clients.
5. Tag the commit `v<version>` and create a matching GitHub release.
6. The repository must remain public for unauthenticated downloads.

Never include access tokens in the repository, source code, or URLs. Test updates on a copy before distributing them.
