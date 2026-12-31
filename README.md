# ios-cloud-backup

Back up your iPhone to any cloud storage on macOS — Proton Drive, OneDrive, Google Drive, iCloud, Dropbox, or a local NAS.

Each backup is archived, split into 5 GB parts, and protected with PAR2 recovery files. Old backups are automatically rotated, but only once the newer ones are uploaded.

## Requirements

- macOS (uses native tools: `tar`, `split`, `stat`, `osascript`)
- A PAR2 tool — [`oxipar`](https://github.com/luismiguelopes/oxipar) (recommended) or [`par2cmdline`](https://github.com/Parchive/par2cmdline)
- Any cloud storage folder mounted locally

### Installing oxipar

`oxipar` is a single-binary PAR2 tool that creates recovery files 3–10× faster than `par2cmdline`:

```bash
brew install luismiguelopes/oxipar/oxipar
```

Alternatively, `cargo install oxipar`, or download a binary from the [releases page](https://github.com/luismiguelopes/oxipar/releases).

The script uses `oxipar` when it is available and falls back to `par2` (`brew install par2tools`) otherwise, logging a warning. The PAR2 files produced by both tools are compatible, so existing backups can be verified and repaired with either one.

## Quick start

**1. Set your destination** — copy `.env.example` to `.env` and fill in `CLOUD_DIR`:

```bash
cp .env.example .env
```

```
CLOUD_DIR="$HOME/Library/CloudStorage/ProtonDrive-you@example.com-folder/ios_backups"
```

`.env` is local to your machine and never committed. When installed globally to `/usr/local/bin`, place `.env` at `~/.config/backup-ios/.env` instead:

```bash
mkdir -p ~/.config/backup-ios
cp .env.example ~/.config/backup-ios/.env
```

You can also pass `CLOUD_DIR` as an environment variable directly:

```bash
export CLOUD_DIR="$HOME/Library/CloudStorage/ProtonDrive-you@example.com-folder/ios_backups"
```

**2. Run:**

```bash
chmod +x backup_ios.sh
./backup_ios.sh
```

**3. Dry run** (validates everything, writes nothing):

```bash
./backup_ios.sh --dry-run
```

## Configuration

Set variables in `.env` (recommended) or export them as environment variables. All have sensible defaults except `CLOUD_DIR`.

| Variable              | Default | Description |
|-----------------------|---------|-------------|
| `CLOUD_DIR`           | *(required)* | Destination folder in your cloud storage |
| `KEEP_LAST`           | `5` | Number of backups to retain |
| `MAX_BACKUP_AGE_DAYS` | `7` | Warn if the iPhone backup is older than N days |
| `SPLIT_SIZE`          | `5g` | Maximum size per split part |
| `PAR2_REDUNDANCY`     | `15` | PAR2 redundancy percentage |
| `LOG_FILE`            | `~/Library/Logs/backup_ios.log` | Log file path |

## Cloud provider examples

| Provider | `CLOUD_DIR` path |
|---|---|
| Proton Drive | `~/Library/CloudStorage/ProtonDrive-you@example.com-folder/ios_backups` |
| OneDrive | `~/Library/CloudStorage/OneDrive-Personal/ios_backups` |
| Google Drive | `~/Library/CloudStorage/GoogleDrive-you@example.com/My Drive/ios_backups` |
| iCloud Drive | `~/Library/Mobile Documents/com~apple~CloudDocs/ios_backups` |
| Dropbox | `~/Dropbox/ios_backups` |
| Local / NAS | `/Volumes/MyNAS/ios_backups` |

## Global install (optional)

Link the script into `/usr/local/bin` so it runs from anywhere. Run this from the project folder:

```bash
chmod +x backup_ios.sh
sudo mkdir -p /usr/local/bin
sudo ln -sf "$(pwd)/backup_ios.sh" /usr/local/bin/backup-ios
```

Because it is a link rather than a copy, `backup-ios` always runs the script in the project folder: after a `git pull`, the new version is used straight away. Keep the project folder where it is, or re-run the `ln` command after moving it.

If you copy the script with `cp` instead, the copy does not change when the project is updated, so you need to copy it again after every update.

`sudo` is only needed if your user cannot write to `/usr/local/bin`; with Homebrew on an Intel Mac, that folder usually belongs to you.

Then call it directly:

```bash
backup-ios
backup-ios --dry-run
```

To uninstall (this removes only the link, not the project):

```bash
sudo rm /usr/local/bin/backup-ios
```

## Automatic scheduling (launchd)

`install.sh` generates a launchd plist with the correct machine-specific paths and loads it as a user agent (default: every Sunday at 03:00).

```bash
chmod +x install.sh
./install.sh
```

The installer prompts for `CLOUD_DIR` if not already set as an environment variable.

```bash
./install.sh --uninstall        # remove the scheduled agent
```

```bash
launchctl kickstart -k "gui/$(id -u)/local.backup-ios"   # run immediately
```

To change the schedule, edit `SCHEDULE_WEEKDAY`, `SCHEDULE_HOUR`, and `SCHEDULE_MINUTE` at the top of `install.sh` and re-run it.

## Output structure

```
CLOUD_DIR/
└── backup_iphone_YYYY-MM-DD/
    ├── ios_backup_YYYY-MM-DD.part_000
    ├── ios_backup_YYYY-MM-DD.part_001
    ├── ...
    ├── ios_backup_YYYY-MM-DD.par2
    └── ios_backup_YYYY-MM-DD.vol*.par2
```

While a backup is running, its files are in `partial_backup_iphone_YYYY-MM-DD/`. The folder gets its final name only after the PAR2 check passes, so running the script twice on the same day never replaces a good backup with an incomplete one.

A run needs free space for about 1.2× the size of the iPhone backup, as encrypted backups are not compressed.

### Rotation

Backups beyond `KEEP_LAST` are removed only when every file of the backups being kept is confirmed as uploaded. A new backup is normally still uploading when the script ends, so the old one stays and is removed at the start of a later run. Expect one extra backup, both in the cloud and on disk, between runs.

- The upload status comes from macOS (`fileproviderctl`). If it cannot be read for a folder in `~/Library/CloudStorage` or iCloud Drive, nothing is removed and the log says so.
- Folders that are not synced by an app, such as a NAS or an external disk, are rotated straight away.
- Running the script twice on the same day still replaces that day's backup without waiting for the upload.

### Compression

The script checks whether the iPhone backup is encrypted and picks the archive format:

- **Encrypted:** plain `tar`. Encrypted data does not compress, so gzip would only make the run much longer.
- **Not encrypted:** `tar` with gzip.

The log shows which one was used. The restore command is the same for both.

## Recovery

Verify integrity:
```bash
cd backup_iphone_YYYY-MM-DD
oxipar verify ios_backup_YYYY-MM-DD.par2
```

The exit code tells you the state of the set: `0` all parts are intact, `1` damaged but repairable, `2` damaged beyond repair (more blocks lost than the redundancy covers).

Repair if needed — damaged or missing parts are rebuilt in place from the recovery blocks in the `.vol*.par2` files:
```bash
oxipar repair ios_backup_YYYY-MM-DD.par2
```

With 15% redundancy, a set can recover up to roughly 15% of its data. Scattered corruption is usually well within that; a whole missing part is only recoverable if a single part is no more than 15% of the backup. All the `.vol*.par2` files must be in the same folder as the parts.

If you use `par2cmdline` instead, the same commands work with `par2` in place of `oxipar`.

Repair keeps the damaged originals as `*.part_NNN.1`. Delete them once the set verifies cleanly. The restore command below only matches the numbered parts, so it skips these copies either way.

Restore:
```bash
cat ios_backup_YYYY-MM-DD.part_[0-9][0-9][0-9] > ios_backup_YYYY-MM-DD.tar
tar -xf ios_backup_YYYY-MM-DD.tar
```

`tar` detects gzip by itself, so this works for compressed and uncompressed backups, including those made by earlier versions.

## Log

```bash
tail -f ~/Library/Logs/backup_ios.log
```

The log is automatically trimmed to the last 512 KB on each run.

## Verify download

```
40946bf9c7dae3bdfe4aa896cb3b8a2742add0b81a1d4c54bcee99cd8abdaa22  backup_ios.sh
33dda5195df28b4db4f1349fa95d2c70f1c5a30ff6a887ef9b356dd4d4dee97c  install.sh
```

```bash
shasum -a 256 -c <(cat <<'EOF'
40946bf9c7dae3bdfe4aa896cb3b8a2742add0b81a1d4c54bcee99cd8abdaa22  backup_ios.sh
33dda5195df28b4db4f1349fa95d2c70f1c5a30ff6a887ef9b356dd4d4dee97c  install.sh
EOF
)
```

## Tests

```bash
tests/run_tests.sh
```

Runs the script against fake data in a temporary folder; real backups are never touched.

## Changelog

### Unreleased

- Old backups are removed only once the ones being kept are fully uploaded. Until then they stay, and a later run removes them before it starts. This needs room for one more backup than `KEEP_LAST`.

### v1.2.1 — 2026-12-30

- A failed or interrupted run no longer destroys an earlier backup from the same day: the new one replaces it only once complete and verified.
- A run refused because another is in progress no longer removes the lock of the first one.
- Ctrl-C and termination signals now stop the run at once and clean up a single time.
- The free space check now allows for backups that do not compress, plus the configured PAR2 redundancy.
- Encrypted iPhone backups are no longer compressed: gzip saved almost nothing on them and took most of the run. Unencrypted backups still use gzip.
- The archive is piped straight into `split`, which roughly halves the peak disk space needed.
- Added a test script (`tests/run_tests.sh`).

### v1.2.0 — 2026-12-21

- PAR2 files are now created with [`oxipar`](https://github.com/luismiguelopes/oxipar), which is 3–10× faster. The script falls back to `par2` (with a warning in the log) when `oxipar` is not installed. PAR2 sets from both tools are compatible, so existing backups can still be verified and repaired with either one.
- `KEEP_LAST`, `SPLIT_SIZE`, `PAR2_REDUNDANCY` and `MAX_BACKUP_AGE_DAYS` set in `.env` or the environment are now honoured. Before, they were silently ignored. Invalid values stop the run before anything is written.
- The restore command no longer picks up the `*.1` copies that a repair leaves behind.
- `PATH` is extended with the Homebrew and Cargo locations, so scheduled runs under launchd find the PAR2 tool.
- The global install now uses a symlink, so `backup-ios` follows updates to the project folder.
- PAR2 progress is shown when running in a terminal.
- Fixed `.env` lookup for global installs (`~/.config/backup-ios/.env`).

> **Upgrading:** if your `.env` sets `KEEP_LAST`, the next run applies it and may delete older backups. Run `--dry-run` first to see what would be removed.

### v1.1.1 — 2026-05-02

- Configuration can be loaded from a `.env` file (see `.env.example`).

### v1.1.0 — 2026-05-02

- Lock file to prevent concurrent runs; stale locks are removed automatically.
- Log rotation to the last 512 KB on each run.
- Global install docs and SHA256 checksums.

### v1.0.0 — 2026-04-28

- First public release: compress, split, PAR2 protection, rotation of old backups, `--dry-run` and a launchd installer.
