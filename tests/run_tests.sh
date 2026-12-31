#!/bin/bash

# ==============================================================================
# run_tests.sh — runs backup_ios.sh against fake data in a temporary folder
# Never touches real backups. Needs oxipar or par2.
# Usage: tests/run_tests.sh [path to backup_ios.sh]
# ==============================================================================

# shellcheck disable=SC2329  # helpers are called through check()

set -uo pipefail

SCRIPT="${1:-$(cd "$(dirname "$0")/.." && pwd)/backup_ios.sh}"
T="$(mktemp -d "${TMPDIR:-/tmp}/backup_ios_test.XXXXXX")"
trap 'rm -rf "$T"' EXIT

TODAY=$(date +%Y-%m-%d)
CLOUD="$T/cloud"
DEST="$CLOUD/backup_iphone_$TODAY"
LOCK="$T/tmp/backup_ios.lock"
SOURCE="$T/home/Library/Application Support/MobileSync/Backup/DEVICE"
FAILED=0

mkdir -p "$T/bin" "$T/tmp" "$T/home/Library/Logs" "$SOURCE"
cp "$SCRIPT" "$T/backup_ios.sh"   # a copy, so that a local .env is not loaded
head -c 3000000 /dev/urandom > "$SOURCE/data"

# Stubs: no notifications; tar can be made to fail or hang; df can report a full disk
cat > "$T/bin/osascript" <<'STUB'
#!/bin/bash
exit 0
STUB
cat > "$T/bin/tar" <<'STUB'
#!/bin/bash
[ -n "${TAR_FAIL:-}" ] && exit 1
[ -n "${TAR_HANG:-}" ] && exec sleep "$TAR_HANG"
exec /usr/bin/tar "$@"
STUB
cat > "$T/bin/df" <<'STUB'
#!/bin/bash
[ -n "${FREE_KB:-}" ] || exec /bin/df "$@"
echo "Filesystem 1024-blocks Used Available"
echo "fake 0 0 $FREE_KB"
STUB
# Upload status: FP_PENDING is a pattern of paths still uploading; folders always read
# as uploaded, as on a real Mac. Without FP_SYNCED, the folder is not a synced one.
cat > "$T/bin/fileproviderctl" <<'STUB'
#!/bin/bash
[ -n "${FP_SYNCED:-}" ] || { echo "No item for URL file://$2"; exit 1; }
if [ -f "$2" ] && [ -n "${FP_PENDING:-}" ] && [[ "$2" == *$FP_PENDING* ]]; then
  echo "            isUploaded = 0;"
else
  echo "            isUploaded = 1;"
fi
STUB
chmod +x "$T/bin/"*

export HOME="$T/home" TMPDIR="$T/tmp" CLOUD_DIR="$CLOUD" PATH="$T/bin:$PATH"
export LOG_FILE="$T/log" SPLIT_SIZE=1m KEEP_LAST=5 MAX_BACKUP_AGE_DAYS=7 PAR2_REDUNDANCY=15

# shellcheck disable=SC2120
backup() { /bin/bash "$T/backup_ios.sh" "$@" > "$T/out" 2>&1; }

check() {
  local name="$1"; shift
  if "$@"; then echo "ok    $name"; else echo "FAIL  $name"; FAILED=1; fi
}

reset() { rm -rf "$CLOUD" "$LOCK"; : > "$LOG_FILE"; }
only_dest() { [ "$(ls -A "$CLOUD")" = "backup_iphone_$TODAY" ]; }
restores() {
  cat "$DEST"/*.part_[0-9][0-9][0-9] | /usr/bin/tar -xOf - DEVICE/data | cmp -s - "$SOURCE/data"
}
par2_ok() {
  local tool=par2
  command -v oxipar > /dev/null && tool=oxipar
  "$tool" verify -q "$DEST/ios_backup_$TODAY.par2" > /dev/null 2>&1
}
is_gzip() { [ "$(head -c 2 "$DEST/ios_backup_$TODAY.part_000" | xxd -p)" = "1f8b" ]; }
set_encrypted() {
  rm -f "$SOURCE/Manifest.plist"
  plutil -create xml1 "$SOURCE/Manifest.plist" > /dev/null
  plutil -insert IsEncrypted -bool "$1" "$SOURCE/Manifest.plist"
}
fails() { ! "$@"; }
logged_once() { [ "$(grep -c "$1" "$LOG_FILE")" -eq 1 ]; }
wait_for_lock() { for _ in $(seq 50); do [ -s "$LOCK" ] && return 0; sleep 0.1; done; return 1; }

# --- Normal run ---
reset
check "backup succeeds" backup
check "backup restores to the original data" restores
check "PAR2 set verifies in its final folder" par2_ok
check "no working folders left behind" only_dest
check "lock released" [ ! -e "$LOCK" ]

# --- Compression follows the encryption state of the backup ---
check "backup without a manifest is compressed" is_gzip
set_encrypted false
reset
check "unencrypted backup succeeds" backup
check "unencrypted backup is compressed" is_gzip
check "unencrypted backup restores" restores
set_encrypted true
reset
check "encrypted backup succeeds" backup
check "encrypted backup is not compressed" fails is_gzip
check "encrypted backup restores" restores
check "encrypted backup PAR2 set verifies" par2_ok

# --- Same-day run ---
touch "$DEST/old_marker"
export TAR_FAIL=1
check "failing same-day run returns an error" fails backup
unset TAR_FAIL
check "failed run keeps the earlier backup" restores
check "failed run leaves no partial folder" only_dest
check "successful same-day run" backup
check "same-day run replaces the earlier backup" [ ! -e "$DEST/old_marker" ]
check "replaced backup restores" restores
check "replacement leaves only one folder" only_dest

# --- Leftovers of a killed run ---
mv "$DEST" "$CLOUD/previous_backup_iphone_$TODAY"
mkdir "$CLOUD/partial_backup_iphone_2000-01-01"
export TAR_FAIL=1
backup
unset TAR_FAIL
check "backup set aside by a killed run is recovered" restores
check "old partial folder is removed" only_dest

# --- Lock ---
reset
TAR_HANG=20 /bin/bash "$T/backup_ios.sh" > "$T/first" 2>&1 &
FIRST=$!
wait_for_lock
check "second run is refused" fails backup
check "refused run keeps the lock" [ -e "$LOCK" ]
check "third run is refused too" fails backup

# --- Signal, sent to the script only ---
sleep 1
START=$SECONDS
kill -TERM "$FIRST"
wait "$FIRST" 2>/dev/null
STATUS=$?
check "SIGTERM exits with 143" [ "$STATUS" -eq 143 ]
check "SIGTERM stops at once" [ $(( SECONDS - START )) -lt 5 ]
check "cleanup runs exactly once" logged_once "Cleaning up"
check "interrupted run leaves nothing behind" [ -z "$(ls -A "$CLOUD")" ]
check "interrupted run releases the lock" [ ! -e "$LOCK" ]

echo 999999 > "$LOCK"
check "stale lock is replaced" backup

# --- Free space: 3 MB backup needs ~3.4 MB ---
reset
export FREE_KB=3000
check "too little space is refused" fails backup
check "nothing written when space is short" [ ! -e "$CLOUD" ]
export FREE_KB=4000
check "enough space is accepted" backup
unset FREE_KB

# --- Rotation and dry run ---
reset
mkdir -p "$CLOUD/backup_iphone_2000-01-01" "$CLOUD/backup_iphone_2000-01-02"
check "dry run succeeds" backup --dry-run
check "dry run changes nothing" [ "$(find "$CLOUD" -mindepth 1 | wc -l)" -eq 2 ]
export KEEP_LAST=2
check "backup with rotation" backup
check "oldest backup removed" [ ! -e "$CLOUD/backup_iphone_2000-01-01" ]
check "newer backup kept" [ -e "$CLOUD/backup_iphone_2000-01-02" ]

# --- Rotation waits for the upload (KEEP_LAST=2) ---
old_backups() {
  reset
  local day
  for day in "$@"; do
    mkdir -p "$CLOUD/backup_iphone_2000-01-0$day"
    touch "$CLOUD/backup_iphone_2000-01-0$day/ios_backup_2000-01-0$day.part_000"
  done
}
has() { [ -e "$CLOUD/backup_iphone_2000-01-0$1" ]; }
export FP_SYNCED=1

old_backups 1 2
export FP_PENDING="$TODAY.part_002"
check "backup succeeds while its upload is pending" backup
check "nothing removed while one file is uploading" has 1
check "pending upload is logged" logged_once "Upload not confirmed"
unset FP_PENDING
export TAR_FAIL=1
backup
unset TAR_FAIL
check "next run removes the old backup before starting" fails has 1
check "next run keeps the others" has 2

old_backups 1 2
check "backup with finished upload" backup
check "old backup removed once all is uploaded" fails has 1

old_backups 1 2 3
export FP_PENDING="2000-01-02"
export TAR_FAIL=1
backup
check "nothing removed while an older kept backup is uploading" has 1
unset FP_PENDING
backup --dry-run
check "dry run does not finish a pending rotation" has 1
unset TAR_FAIL FP_SYNCED

# Synced location, but macOS gives no status: must not delete
export CLOUD_DIR="$T/home/Library/CloudStorage/Fake/ios_backups"
mkdir -p "$CLOUD_DIR/backup_iphone_2000-01-01" "$CLOUD_DIR/backup_iphone_2000-01-02"
check "backup succeeds with unknown upload status" backup
check "nothing removed when upload status is unknown" [ -e "$CLOUD_DIR/backup_iphone_2000-01-01" ]
export CLOUD_DIR="$CLOUD"

echo
if [ "$FAILED" -eq 0 ]; then echo "All tests passed"; else echo "Some tests failed"; fi
exit "$FAILED"
