#!/usr/bin/env bash
#
# archive-watcher.sh -- archive completed studies, outside of storescp.
#
# DCMTK refuses --exec-on-eostudy together with --fork, so a receiver that
# archives per-study is forced into single-process mode: one association at a
# time, and one peer that stops talking blocks every other scanner. That has
# taken reception down twice.
#
# This moves end-of-study detection out of the receiver. storescp then runs
# --fork and never blocks. The rule here is the same one --eostudy-timeout
# implemented: a study directory whose newest file has not changed for
# QUIET_SECONDS is finished, so hand it to the archive script.
#
# Run from a systemd timer every minute. Safe to run concurrently with
# reception; safe to run twice (flock).
#
# A quiet st_* dir is renamed to archiving.<name>.<epoch> before archiving.
# storescp --sort-on-study-uid reuses st_<StudyInstanceUID>, so without the
# rename a series sent while archive_study.py runs would land in the dir it
# is about to rmtree. Renamed, the next association starts a fresh st_ dir.
# The rename also takes the dir out of STUDY_GLOB, so a failed study is never
# retried in a loop: a leftover archiving.* dir is the needs-a-human signal.

set -uo pipefail

CONFIG_FILE="${ARCHIVE_WATCHER_CONF:-/usr/local/etc/archive-watcher.conf}"
# shellcheck disable=SC1090
[ -r "$CONFIG_FILE" ] && . "$CONFIG_FILE"

: "${INCOMING:=/var/lib/dicompress/incoming}"
: "${QUIET_SECONDS:=90}"  # must exceed storescp --dimse-timeout (60), or a paused peer's study is archived mid-transfer
: "${ARCHIVE_CMD:=/home/radmin/DICOMpress-venv/bin/python3 /usr/local/bin/archive_study.py}"
: "${STATE_DIR:=/var/lib/archive-watcher}"
: "${STUDY_GLOB:=st_*}"
: "${MAX_PER_RUN:=4}"
: "${DRY_RUN:=0}"

mkdir -p "$STATE_DIR" || exit 2

log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"; }

# One watcher at a time. Archiving is slow (tar + zstd + SMB copy) and a
# second run must not start on the same directory.
exec 9>"$STATE_DIR/.lock"
if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
  exit 0
fi

[ -d "$INCOMING" ] || exit 0

now=$(date +%s)
# One deadline for the whole pass, well under the unit's TimeoutStartSec
# (1800): a kill there strands a study in archiving.* with no ERROR logged.
# Studies not started by then wait for the next tick, still as st_*.
deadline=$((now + 1200))
done_count=0
failed=0

# Oldest first, so a backlog drains in the order it arrived.
while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  [ -d "$dir" ] || continue
  [ "$done_count" -lt "$MAX_PER_RUN" ] || break
  [ "$(date +%s)" -lt "$deadline" ] || break

  name=$(basename "$dir")
  # Pre-rename scheme left done.<name> markers on failed studies; honour them.
  [ -e "$STATE_DIR/done.$name" ] && continue

  # Newest mtime anywhere under the study directory.
  newest=$(find "$dir" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
  newest=${newest%%.*}
  if [ -z "$newest" ]; then
    # No files at all. An empty directory left behind by a failed transfer;
    # leave it for a human rather than archiving nothing.
    continue
  fi

  age=$(( now - newest ))
  if [ "$age" -lt "$QUIET_SECONDS" ]; then
    continue                      # still receiving
  fi

  nfiles=$(find "$dir" -type f 2>/dev/null | wc -l | tr -d ' ')
  log "study $name quiet for ${age}s, $nfiles object(s) -- archiving"

  if [ "$DRY_RUN" -eq 1 ]; then
    log "DRY_RUN: would run: $ARCHIVE_CMD $dir"
    done_count=$((done_count + 1))
    continue
  fi

  # Again here: the scans above can be slow on a big study.
  [ "$(date +%s)" -lt "$deadline" ] || break
  work="$INCOMING/archiving.$name.$(date +%s)"
  if ! mv "$dir" "$work"; then
    log "ERROR: could not rename $dir to $work; skipping"
    failed=$((failed + 1))
    continue
  fi
  # An association that opened a file between the age check and the rename
  # keeps writing into $work; archiving then would tar a partial object and
  # rmtree the rest. Wait while a file under $work is open (/proc, same uid
  # as storescp) and still growing; one open but idle for QUIET_SECONDS is a
  # dead transfer, left for a human rather than archived half-written, as is
  # one still growing at the pass deadline.
  stalled=""
  while find /proc/[0-9]*/fd -lname "$work/*" -print -quit 2>/dev/null | grep -q .; do
    newest=$(find "$work" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1)
    newest=${newest%%.*}
    if [ $(( $(date +%s) - ${newest:-0} )) -ge "$QUIET_SECONDS" ]; then stalled="idle for ${QUIET_SECONDS}s"; break; fi
    if [ "$(date +%s)" -ge "$deadline" ]; then stalled="still growing at the pass deadline"; break; fi
    sleep 1
  done
  if [ -n "$stalled" ]; then
    log "ERROR: $work has a file open, $stalled -- not archived, left for a human"
    failed=$((failed + 1)); done_count=$((done_count + 1))
    continue
  fi
  $ARCHIVE_CMD "$work"; rc=$?
  if [ "$rc" -eq 0 ] && [ ! -d "$work" ]; then
    log "study $name archived"
  else
    # archive_study.py exits 0 but keeps the dir when it can't read metadata.
    log "ERROR: archive failed for $name (exit $rc) -- left at $work for a human"
    failed=$((failed + 1))
  fi
  done_count=$((done_count + 1))
done <<EOF2
$(find "$INCOMING" -mindepth 1 -maxdepth 1 -type d -name "$STUDY_GLOB" -printf '%T@ %p\n' 2>/dev/null | sort -n | cut -d' ' -f2-)
EOF2

# Nonzero so systemctl --failed shows it; the next tick still runs.
[ "$failed" -eq 0 ]
