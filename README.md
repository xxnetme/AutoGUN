# AutoGUN

MoonLoader / SA-MP Lua script. Current release: **4.4.2**.

## Files

- `AutoGUN.lua` — script with GitHub update check enabled.
- `version.txt` — latest version; keep it in sync with `script_version(...)` and the updater's current-version string.
- `release.json` — release metadata.

## Update behavior

After SA-MP becomes available, the script waits five seconds and checks `version.txt` on this public repository. If a higher version is found, it downloads `AutoGUN.lua` to a temporary file, checks that it looks like a Lua script, replaces the installed file with a backup/rollback path, and asks the user to reload the script or restart the game. No GitHub token is used by clients.

## Publishing a release

1. Update the script's `script_version(...)` and the updater's current-version string in `AutoGUN.lua`.
2. Set the matching version in `version.txt` and `release.json`.
3. Commit and push all files to the `main` branch. The repository must remain public for unauthenticated downloads.

Never include access tokens in the repository, source code, or URLs. Test updates on a copy before distributing them.
