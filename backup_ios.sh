#!/bin/bash

# ==============================================================================
# backup_ios.sh — iOS Backup to Cloud Storage
# Archives the latest iPhone backup, splits it into parts, generates PAR2
# recovery files, and stores them in a dated folder on any cloud provider.
# ==============================================================================

set -euo pipefail

# ===== LOCAL CONFIG =====
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
if [ -f "$SCRIPT_DIR/.env" ]; then
  source "$SCRIPT_DIR/.env"
elif [ -f "$HOME/.config/backup-ios/.env" ]; then
  source "$HOME/.config/backup-ios/.env"
fi

# ===== CONFIG =====
BACKUP_BASE="$HOME/Library/Application Support/MobileSync/Backup"

# Destination directory inside your cloud storage.
# Can also be set via the CLOUD_DIR environment variable.
# Examples:
#   Proton Drive:  "$HOME/Library/CloudStorage/ProtonDrive-you@example.com-folder/ios_backups"
#   OneDrive:      "$HOME/Library/CloudStorage/OneDrive-Personal/ios_backups"
#   Google Drive:  "$HOME/Library/CloudStorage/GoogleDrive-you@example.com/My Drive/ios_backups"
#   iCloud Drive:  "$HOME/Library/Mobile Documents/com~apple~CloudDocs/ios_backups"
#   Dropbox:       "$HOME/Dropbox/ios_backups"
#   Local / NAS:   "/Volumes/MyNAS/ios_backups"
CLOUD_DIR="${CLOUD_DIR:-}"

LOG_FILE="${LOG_FILE:-$HOME/Library/Logs/backup_ios.log}"
LOCK_FILE="${TMPDIR:-/tmp}/backup_ios.lock"
# Defaults below can be overridden from .env or the environment
KEEP_LAST="${KEEP_LAST:-5}"                      # number of backups to keep in cloud storage
MAX_BACKUP_AGE_DAYS="${MAX_BACKUP_AGE_DAYS:-7}"  # warn if the iPhone backup is older than N days
SPLIT_SIZE="${SPLIT_SIZE:-5g}"                   # maximum size of each split part
PAR2_REDUNDANCY="${PAR2_REDUNDANCY:-15}"         # PAR2 redundancy percentage

# ===== ARGS =====
DRY_RUN=false
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    *) echo "❌ Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

# ===== HELPERS =====
log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  echo "$msg"
  echo "$msg" >> "$LOG_FILE"
}

notify() {
  local title="$1"
  local message="$2"
  osascript -e "display notification \"$message\" with title \"$title\" sound name \"Glass\"" 2>/dev/null || true
}

rotate_log() {
  [ -f "$LOG_FILE" ] || return 0
  local max=524288  # 512 KB
  local size
  size=$(stat -f "%z" "$LOG_FILE" 2>/dev/null || echo 0)
  if [ "$size" -gt "$max" ]; then
    tail -c "$max" "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
  fi
}

# ===== CLEANUP =====
CLEANUP_DIR=""      # partial folder to remove if the run does not finish
CHILD_PID=""        # long-running step in progress
LOCK_HELD=false     # true only once this process owns the lock
ERROR_REPORTED=false

# Exit after an error that has already been logged and notified
abort() {
  ERROR_REPORTED=true
  exit 1
}

# Run a long step in the background and wait for it: bash only handles signals
# straight away while in 'wait', not while a foreground command is running
run_step() {
  local status=0
  "$@" &
  CHILD_PID=$!
  wait "$CHILD_PID" || status=$?
  CHILD_PID=""
  return "$status"
}

stop_child() {
  [ -n "$CHILD_PID" ] || return 0
  pkill -TERM -P "$CHILD_PID" 2>/dev/null || true
  kill -TERM "$CHILD_PID" 2>/dev/null || true
  wait "$CHILD_PID" 2>/dev/null || true
  CHILD_PID=""
}

# A same-day backup is set aside as previous_* while the new one takes its place.
# If that swap was cut short, put it back; if it completed, remove the old copy.
settle_previous() {
  local prev target
  for prev in "$CLOUD_DIR"/previous_backup_iphone_*; do
    [ -d "$prev" ] || continue
    target="${CLOUD_DIR}/$(basename "$prev" | sed 's/^previous_//')"
    if [ -d "$target" ]; then
      rm -rf "$prev"
    else
      mv "$prev" "$target"
      log "↩️  Previous backup restored: $target"
    fi
  done
}

# ===== UPLOAD STATUS AND ROTATION =====
# What macOS knows about a file in a synced cloud folder (empty if nothing)
provider_status() {
  # perl adds the time limit that macOS has no command for
  perl -e 'alarm 20; exec @ARGV' fileproviderctl evaluate "$1" 2>/dev/null || true
}

# True if CLOUD_DIR is uploaded in the background by a sync app. Elsewhere (NAS,
# external disk) files are in their final place as soon as they are written.
is_synced_folder() {
  local real
  real=$(cd "$CLOUD_DIR" 2>/dev/null && pwd -P) || return 1
  case "$real/" in
    */Library/CloudStorage/*|*/Library/Mobile\ Documents/*) return 0 ;;
  esac
  [[ "$(provider_status "$real")" == *"isUploaded = "* ]]
}

# True only if every file of the backup is confirmed as uploaded. The folder's own
# status is no use: it reads as uploaded while its files are still on their way.
backup_uploaded() {
  local file found=false
  for file in "$1"/ios_backup_*; do
    [ -e "$file" ] || continue
    found=true
    [[ "$(provider_status "$file")" == *"isUploaded = 1;"* ]] || return 1
  done
  [ "$found" = true ]
}

list_backups() {
  [ -d "$CLOUD_DIR" ] || return 0  # first run: nothing there yet
  find "$CLOUD_DIR" -mindepth 1 -maxdepth 1 -type d -name "backup_iphone_*" | sort -r
}

# Remove backups beyond KEEP_LAST, but only once all the ones being kept are uploaded.
# Otherwise leave everything alone: the next run tries again before it starts.
rotate_backups() {
  local backups dir
  backups=$(list_backups)
  [ "$(echo "$backups" | grep -c . || true)" -gt "$KEEP_LAST" ] || return 0

  if is_synced_folder; then
    while IFS= read -r dir; do
      if ! backup_uploaded "$dir"; then
        log "☁️  Upload not confirmed yet: $(basename "$dir"). Keeping old backups until a later run."
        return 0
      fi
    done <<< "$(echo "$backups" | head -n "$KEEP_LAST")"
  fi

  while IFS= read -r dir; do
    log "🗑️  Removing old backup: $(basename "$dir")"
    rm -rf "$dir"
  done <<< "$(echo "$backups" | tail -n +"$(( KEEP_LAST + 1 ))")"
}

on_exit() {
  local status=$?
  trap '' INT TERM HUP
  set +e
  stop_child
  if [ "$status" -ne 0 ] && [ "$ERROR_REPORTED" = false ]; then
    if [ "$status" -gt 128 ]; then
      log "❌ Backup interrupted. Cleaning up partial files..."
    else
      log "❌ Backup failed. Cleaning up partial files..."
    fi
    if [ -n "$CLEANUP_DIR" ] && [ -d "$CLEANUP_DIR" ]; then
      rm -rf "$CLEANUP_DIR"
      log "🗑️  Partial folder removed: $CLEANUP_DIR"
    fi
    if [ "$LOCK_HELD" = true ] && [ "$DRY_RUN" = false ] && [ -n "$CLOUD_DIR" ]; then
      settle_previous
    fi
    notify "iOS Backup" "❌ Failed — check log at ~/Library/Logs/backup_ios.log"
  fi
  if [ "$LOCK_HELD" = true ]; then
    rm -f "$LOCK_FILE"
  fi
  exit "$status"
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# ===== START =====
rotate_log
if [ "$DRY_RUN" = true ]; then
  log "====== iOS BACKUP START (DRY-RUN) ======"
else
  log "====== iOS BACKUP START ======"
fi

# ===== LOCK FILE =====
# noclobber makes creating the file fail if it already exists
acquire_lock() {
  ( set -C; echo $$ > "$LOCK_FILE" ) 2>/dev/null
}

if ! acquire_lock; then
  OLD_PID=$(cat "$LOCK_FILE" 2>/dev/null || echo "")
  if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
    log "❌ Another backup is already running (PID $OLD_PID). Exiting."
    abort
  fi
  log "⚠️  Stale lock file found (PID $OLD_PID). Removing."
  rm -f "$LOCK_FILE"
  if ! acquire_lock; then
    log "❌ Could not create lock file: $LOCK_FILE"
    abort
  fi
fi
LOCK_HELD=true

# ===== VALIDATE CONFIG =====
if [ -z "$CLOUD_DIR" ]; then
  log "❌ CLOUD_DIR is not set. Edit the script or set the CLOUD_DIR environment variable."
  log "   Examples:"
  log "     Proton Drive:  \$HOME/Library/CloudStorage/ProtonDrive-you@example.com-folder/ios_backups"
  log "     OneDrive:      \$HOME/Library/CloudStorage/OneDrive-Personal/ios_backups"
  log "     Google Drive:  \$HOME/Library/CloudStorage/GoogleDrive-you@example.com/My Drive/ios_backups"
  log "     iCloud Drive:  \$HOME/Library/Mobile Documents/com~apple~CloudDocs/ios_backups"
  log "     Dropbox:       \$HOME/Dropbox/ios_backups"
  notify "iOS Backup" "❌ CLOUD_DIR not configured — edit backup_ios.sh"
  abort
fi

# Overridable values must be sane: KEEP_LAST=0 would delete every backup, including the new one
CONFIG_ERRORS=()
[[ "$KEEP_LAST" =~ ^[1-9][0-9]*$ ]] \
  || CONFIG_ERRORS+=("KEEP_LAST='$KEEP_LAST' (must be a whole number, 1 or more)")
[[ "$MAX_BACKUP_AGE_DAYS" =~ ^[0-9]+$ ]] \
  || CONFIG_ERRORS+=("MAX_BACKUP_AGE_DAYS='$MAX_BACKUP_AGE_DAYS' (must be a whole number of days)")
[[ "$SPLIT_SIZE" =~ ^[1-9][0-9]*[kKmMgG]?$ ]] \
  || CONFIG_ERRORS+=("SPLIT_SIZE='$SPLIT_SIZE' (must be a size such as 5g, 500m or 100k)")
[[ "$PAR2_REDUNDANCY" =~ ^[1-9][0-9]*$ ]] && [ "$PAR2_REDUNDANCY" -le 100 ] \
  || CONFIG_ERRORS+=("PAR2_REDUNDANCY='$PAR2_REDUNDANCY' (must be a percentage from 1 to 100)")
if [ "${#CONFIG_ERRORS[@]}" -gt 0 ]; then
  log "❌ Invalid configuration (check .env or environment variables):"
  for err in "${CONFIG_ERRORS[@]}"; do
    log "   $err"
  done
  notify "iOS Backup" "❌ Invalid configuration — check log"
  abort
fi

# ===== CHECK DEPENDENCIES =====
# launchd starts jobs with a minimal PATH; add the usual Homebrew and Cargo locations
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin"

# Prefer oxipar (faster, same options and exit codes); fall back to par2cmdline.
# Both produce compatible PAR2 sets, so either can verify or repair any backup.
if command -v oxipar &>/dev/null; then
  PAR2_BIN="oxipar"
elif command -v par2 &>/dev/null; then
  PAR2_BIN="par2"
  log "⚠️  'oxipar' not found — falling back to 'par2'. For faster PAR2 creation: brew install luismiguelopes/oxipar/oxipar"
else
  log "❌ No PAR2 tool found. Install oxipar with: brew install luismiguelopes/oxipar/oxipar"
  log "   (par2cmdline also works: brew install par2tools)"
  notify "iOS Backup" "❌ PAR2 tool not installed — run: brew install luismiguelopes/oxipar/oxipar"
  abort
fi
log "🧰 PAR2 tool: $PAR2_BIN ($(command -v "$PAR2_BIN"))"

# ===== CHECK iOS BACKUP FOLDER =====
if [ ! -d "$BACKUP_BASE" ]; then
  log "❌ iOS backup folder not found: $BACKUP_BASE"
  notify "iOS Backup" "❌ iOS backup folder not found"
  abort
fi

# ===== FIND LATEST BACKUP =====
log "🔍 Looking for the most recent iOS backup..."
LATEST_BACKUP=$(find "$BACKUP_BASE" -mindepth 1 -maxdepth 1 -type d -print0 \
  | xargs -0 stat -f "%m %N" \
  | sort -rn \
  | head -n 1 \
  | cut -d' ' -f2-)

if [ -z "$LATEST_BACKUP" ]; then
  log "❌ No backup found in: $BACKUP_BASE"
  notify "iOS Backup" "❌ No iOS backup found"
  abort
fi

log "📱 Backup found: $(basename "$LATEST_BACKUP")"

# ===== CHOOSE COMPRESSION =====
# Encrypted data does not compress: gzip would take most of the run to save almost nothing.
# If the manifest cannot be read, compress anyway: slower, but never wrong.
if [ "$(plutil -extract IsEncrypted raw "$LATEST_BACKUP/Manifest.plist" 2>/dev/null)" = "true" ]; then
  TAR_FLAGS="-cf"
  COMPRESSION="none (backup is encrypted)"
else
  TAR_FLAGS="-czf"
  COMPRESSION="gzip"
fi
log "🗜️  Compression: $COMPRESSION"

# ===== CHECK BACKUP AGE =====
BACKUP_MOD=$(stat -f "%m" "$LATEST_BACKUP")
NOW=$(date +%s)
AGE_DAYS=$(( (NOW - BACKUP_MOD) / 86400 ))

if [ "$AGE_DAYS" -gt "$MAX_BACKUP_AGE_DAYS" ]; then
  log "⚠️  Warning: backup is ${AGE_DAYS} days old (limit: ${MAX_BACKUP_AGE_DAYS}). Consider connecting your iPhone first."
  notify "iOS Backup" "⚠️  Backup is ${AGE_DAYS} days old — connect your iPhone first?"
fi

# ===== FINISH PENDING ROTATION =====
# Old backups kept by the last run because its upload was not finished.
# Done before the space check, as it may free the space this run needs.
if [ "$DRY_RUN" = false ]; then
  rotate_backups
fi

# ===== CHECK FREE SPACE =====
BACKUP_SIZE=$(du -sk "$LATEST_BACKUP" | awk '{print $1}')  # in KB
FREE_SPACE=$(df -k "$CLOUD_DIR" 2>/dev/null | awk 'NR==2 {print $4}' || df -k "$HOME" | awk 'NR==2 {print $4}')
# Assume no compression gain (encrypted backups are not compressed), plus PAR2 and a 2% margin
NEEDED=$(( BACKUP_SIZE * (102 + PAR2_REDUNDANCY) / 100 ))

log "📊 Backup size: $(( BACKUP_SIZE / 1024 )) MB | Estimated space needed: $(( NEEDED / 1024 )) MB"

if [ "$FREE_SPACE" -lt "$NEEDED" ]; then
  log "❌ Not enough disk space. Free: $(( FREE_SPACE / 1024 )) MB | Needed: $(( NEEDED / 1024 )) MB"
  notify "iOS Backup" "❌ Not enough disk space"
  abort
fi

# ===== DRY-RUN: summary and exit =====
if [ "$DRY_RUN" = true ]; then
  DATE_PREVIEW=$(date +'%Y-%m-%d')
  EXISTING_COUNT=$(list_backups | wc -l | tr -d ' ')
  log "🔍 [DRY-RUN] What would happen:"
  log "   iOS backup      : $(basename "$LATEST_BACKUP") (${AGE_DAYS} day(s) old)"
  log "   Destination     : ${CLOUD_DIR}/backup_iphone_${DATE_PREVIEW}"
  log "   Original size   : $(( BACKUP_SIZE / 1024 )) MB"
  log "   Compression     : ${COMPRESSION}"
  log "   Split           : ${SPLIT_SIZE} parts | PAR2 ${PAR2_REDUNDANCY}% redundancy (${PAR2_BIN})"
  log "   Current backups : ${EXISTING_COUNT} → keep last ${KEEP_LAST}"
  if [ "$EXISTING_COUNT" -ge "$KEEP_LAST" ]; then
    log "   Deletions       : $(( EXISTING_COUNT + 1 - KEEP_LAST )) old backup(s), once the backups being kept are uploaded"
  fi
  log "====== iOS BACKUP END (DRY-RUN) ======"
  notify "iOS Backup" "🔍 Dry-run complete — check log for details"
  exit 0
fi

# ===== CREATE WORKING FOLDER IN CLOUD STORAGE =====
# Work in partial_* and rename at the end, so an existing backup from the same day
# is only replaced by a complete, verified one
DATE=$(date +"%Y-%m-%d")
DEST_DIR="${CLOUD_DIR}/backup_iphone_${DATE}"
WORK_DIR="${CLOUD_DIR}/partial_backup_iphone_${DATE}"
PREVIOUS_DIR="${CLOUD_DIR}/previous_backup_iphone_${DATE}"

# Leftovers from a run that was killed or lost power
settle_previous
for leftover in "$CLOUD_DIR"/partial_backup_iphone_*; do
  [ -d "$leftover" ] || continue
  log "🗑️  Removing leftover partial folder: $(basename "$leftover")"
  rm -rf "$leftover"
done

CLEANUP_DIR="$WORK_DIR"
mkdir -p "$WORK_DIR"
log "📁 Working folder created: $WORK_DIR"

# ===== ARCHIVE AND SPLIT =====
# Piped straight into split, so the full archive never exists next to its parts
BASENAME="ios_backup_${DATE}"

archive_and_split() {
  tar "$TAR_FLAGS" - -C "$(dirname "$LATEST_BACKUP")" "$(basename "$LATEST_BACKUP")" \
    | split -b "$SPLIT_SIZE" -d -a 3 - "${WORK_DIR}/${BASENAME}.part_"
}

log "📦 Archiving and splitting into ${SPLIT_SIZE} parts..."
run_step archive_and_split
PART_COUNT=$(find "$WORK_DIR" -name "${BASENAME}.part_*" | wc -l | tr -d ' ')
log "✅ Archive complete: $(du -sh "$WORK_DIR" | awk '{print $1}') in ${PART_COUNT} parts"

# ===== PAR2 =====
# Show PAR2 progress when running in a terminal; stay quiet otherwise (e.g. launchd)
if [ -t 1 ]; then
  PAR2_QUIET=""
else
  PAR2_QUIET="-q"
fi

log "🧩 Generating PAR2 with ${PAR2_BIN} (${PAR2_REDUNDANCY}% redundancy)..."
run_step "$PAR2_BIN" create -r"$PAR2_REDUNDANCY" -n10 ${PAR2_QUIET:+"$PAR2_QUIET"} "${WORK_DIR}/${BASENAME}.par2" "${WORK_DIR}/${BASENAME}.part_"*
log "✅ PAR2 generated"

# ===== VERIFY PAR2 =====
log "🔎 Verifying PAR2 integrity..."
run_step "$PAR2_BIN" verify ${PAR2_QUIET:+"$PAR2_QUIET"} "${WORK_DIR}/${BASENAME}.par2"
log "✅ PAR2 verified — integrity confirmed"

# ===== MOVE INTO PLACE =====
if [ -d "$DEST_DIR" ]; then
  log "⚠️  Replacing the existing backup from today: $DEST_DIR"
  mv "$DEST_DIR" "$PREVIOUS_DIR"
fi
mv "$WORK_DIR" "$DEST_DIR"
CLEANUP_DIR=""  # the new backup is complete — nothing left to clean up
settle_previous

# ===== CLEAN UP OLD BACKUPS =====
log "🧹 Checking for old backups (keeping last ${KEEP_LAST})..."
rotate_backups

# ===== DONE =====
FINAL_SIZE=$(du -sh "$DEST_DIR" | awk '{print $1}')
log "✅ Backup completed successfully!"
log "   Destination : $DEST_DIR"
log "   Size        : $FINAL_SIZE"
log "   Parts       : $PART_COUNT"
log "====== iOS BACKUP END ======"

notify "iOS Backup" "✅ Done — ${PART_COUNT} parts, ${FINAL_SIZE} in backup_iphone_${DATE}"
