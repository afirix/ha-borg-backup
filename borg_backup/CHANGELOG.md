# Changelog

## 1.0.1
- Find the Supervisor token in all known places; fail with a clear message (variable names only) if missing.

## 1.0.0
- First release: HA backup via Supervisor API (full or partial, uncompressed), unpacked before `borg create`.
- Retention (`borg prune` + `borg compact`), weekly `borg check`.
- Fails loudly: non-zero exit and Gatus `success=false`; HA backup removed only after success.
- ed25519 key in the app config folder; pinned base image; no `ha` CLI.
