# Borg Backup (home-ops)

Creates a Home Assistant backup, unpacks it (for good deduplication) and stores it in a borg repository.
Then prunes, compacts and (weekly) checks the repository, removes the HA backup, and reports to Gatus.

Inspired by [bmanojlovic/home-assistant-borg-backup](https://github.com/bmanojlovic/home-assistant-borg-backup)
and its fork [ceskyDJ/home-assistant-borg-backup](https://github.com/ceskyDJ/home-assistant-borg-backup).

## How it runs
Start it from an automation (`hassio.addon_start`). One run:
1. Generates an ed25519 SSH key on first start (kept in the app config folder; survives updates) and prints the
   public key in the log.
2. Opens the repository; runs `borg init --encryption=repokey-blake2` if it is not readable yet.
3. Creates an uncompressed HA backup (full, or partial when `backup_apps`/`backup_folders` are set).
4. Unpacks it, including the inner archives, and runs `borg create`.
5. `borg prune` with the `keep_*` options, then `borg compact`; `borg check` on `check_weekday`.
6. Removes the HA backups this app created (name prefix `borg-`). Only after everything above succeeded.
7. If `gatus_url` is set: pushes success to Gatus. Any failure: the app exits with an error (and, with Gatus set,
   pushes `success=false` with the failed step). A failed Gatus push only logs a warning.

## Options
| Option | Meaning |
|---|---|
| `repository` | Full borg URL, e.g. `ssh://abcd1234@abcd1234.repo.borgbase.com/./repo` |
| `passphrase` | Repository passphrase (required; store it in your password manager) |
| `compression` | borg compression, default `auto,zstd` |
| `backup_apps` | App slugs for a partial backup. Empty together with `backup_folders` = full backup |
| `backup_folders` | Folders for a partial backup (`ssl`, `share`, `media`, `addons/local`) |
| `keep_daily` / `keep_weekly` / `keep_monthly` / `keep_yearly` | Retention; 0 = not used. All 0 = never prune |
| `check_weekday` | Day for `borg check` (1 = Monday ... 7 = Sunday, 0 = never) |
| `gatus_url` | Optional. Gatus external endpoint, e.g. `https://gatus.example/api/v1/endpoints/backups_homeassistant/external`. Not set = no reporting |
| `gatus_token` | Optional. Bearer token of that endpoint |
| `debug` | borg `--debug` output |

## Restore
Repokey mode: the passphrase and the repository are enough. On any machine with borg:
`borg list <repository>`, then `borg extract <repository>::<archive>`. The archive holds the unpacked HA backup
(`ha/backup.json`, `ha/homeassistant/`, one folder per app). To restore through HA, re-pack the folders
(`tar czf <name>.tar.gz -C <folder> .`) and the outer tar, or copy the needed files back by hand.
