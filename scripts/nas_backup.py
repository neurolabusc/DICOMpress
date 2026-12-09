#!/usr/bin/env python3
"""Back up the SMB mirror's .tar.zst archives to a secondary NAS.

Copies every `*.tar.zst` under the SMB mirror (config "smb".mount_point, the
DataHub share) to a second mounted share (config "nas_backup".mount_point),
keeping the same `<lab>/` and `guest/` layout. Run hourly by
systemd/dicompress-nas-backup.timer; the first run backfills everything.

- **Add-only.** `rsync --ignore-existing`, never `--delete`: removing an
  archive from DataHub (a duplicate cleanup, a lab tidying up) never removes
  it from the backup. Deletions on the NAS are manual.
- **Archives only.** Exactly `<folder>/*.tar.zst`, what the SMB mirror
  writes. NIfTI output, `.part` files, hidden paths (DataHub's `.snapshot/`)
  and lab users' own subfolders are never read or copied.
- **Atomic on the NAS.** rsync writes to a temporary name and renames, so a
  dropped connection never leaves a truncated archive under its real name.
- **Off the receive path.** It reads DataHub, not the receiver's staging
  dir, so a slow or offline NAS can't delay a scanner. If either share is not
  mounted the run does nothing.
- **Alerts on change, not every hour.** The first failed run posts to
  TEAMS_WEBHOOK_ERROR, later failures only log, and the first good run after
  a failure posts a recovery note. A run that copied anything posts one
  summary line to TEAMS_WEBHOOK_LOG.

Usage:
    nas_backup.py              # copy new archives (timer entry point)
    nas_backup.py --dry-run    # list what would be copied
"""
import argparse
import json
import os
import signal
import subprocess
import sys
from pathlib import Path

# Same config file, mode check and malformed-JSON policy as archiving.
from archive_study import CONFIG, CONFIG_PATH
from teams_notifier import check_and_prompt_teams_webhooks, send_teams_alert

BACKUP_CFG = CONFIG.get("nas_backup")
STATE_PATH = CONFIG_PATH.with_name("nas-backup-state.json")
# rsync exit 24: some source files vanished mid-run (an archive renamed into
# place, a .part cleaned up). Harmless here; the next run picks them up.
RSYNC_OK = {0, 24}


def _load_state():
    try:
        return json.loads(STATE_PATH.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return {"status": "ok"}


def _save_state(state):
    tmp = STATE_PATH.with_suffix(".json.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as fh:
        json.dump(state, fh)
    os.replace(tmp, STATE_PATH)


def _report(status, message, dry_run):
    """Post on a change of status only, so an offline NAS doesn't page hourly.
    status is "ok" or a failure kind; a different failure alerts again."""
    print(message)
    if dry_run:
        return
    was = _load_state().get("status")
    if status != "ok" and status != was:
        send_teams_alert(f"NAS backup failing: {message} (alerting once; next alert on recovery or a new failure)", level="error")
    elif status == "ok" and was not in (None, "ok"):
        send_teams_alert(f"NAS backup recovered: {message}", level="log")
    _save_state({"status": status, "detail": message})


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    # A systemd stop mid-transfer: rsync gets the signal too and leaves only
    # its temporary file, which the next run replaces.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    if BACKUP_CFG is None:
        print(f'No "nas_backup" block in {CONFIG_PATH}; backup disabled.')
        return 0
    if not args.dry_run:
        check_and_prompt_teams_webhooks()

    src = (CONFIG.get("smb") or {}).get("mount_point")
    dest = BACKUP_CFG.get("mount_point")
    # Check before Path(): Path("") is ".", and systemd's cwd "/" is a mount.
    for name, mp in (("source (smb.mount_point)", src), ("destination (nas_backup.mount_point)", dest)):
        if not mp or not Path(mp).is_mount():
            _report(f"unmounted:{name}", f"{name} {mp or '(unset)'} is not mounted; nothing copied", args.dry_run)
            return 1

    # Exactly what mirror_to_smb writes: <folder>/<archive>.tar.zst, one level
    # down. Nothing deeper is read, so lab users' own subfolders (some not
    # readable by this account) are never entered, and hidden paths
    # (.snapshot/ on DataHub, .DS_Store) never match.
    cmd = [
        "rsync", "--recursive", "--times", "--ignore-existing",
        "--prune-empty-dirs", "--timeout=600",
        "--exclude=.*",
        "--include=/*/", "--include=/*/*.tar.zst", "--exclude=*",
        "--out-format=%l %n",                # "<bytes> <path>" per copied file
    ]
    if BACKUP_CFG.get("bwlimit_kbps"):
        cmd.append(f"--bwlimit={int(BACKUP_CFG['bwlimit_kbps'])}")
    if args.dry_run:
        cmd.append("--dry-run")
    cmd += [src.rstrip("/") + "/", dest.rstrip("/") + "/"]

    result = subprocess.run(cmd, capture_output=True, text=True)
    copied = [ln.split(" ", 1) for ln in result.stdout.splitlines()
              if ln.endswith(".tar.zst") and ln.split(" ", 1)[0].isdigit()]
    n, gb = len(copied), sum(int(b) for b, _ in copied) / 1e9
    for _, path in copied:
        print(("DRY RUN: would copy " if args.dry_run else "Copied ") + path)

    if result.returncode not in RSYNC_OK:
        tail = (result.stderr or result.stdout).strip().splitlines()[-3:]
        _report(f"rsync:{result.returncode}", f"rsync exit {result.returncode} after {n} archive(s): {' | '.join(tail)}", args.dry_run)
        return 1

    summary = f"{n} archive(s), {gb:.1f} GB {'to copy' if args.dry_run else 'copied'} to {dest}"
    _report("ok", summary, args.dry_run)
    if n and not args.dry_run:
        send_teams_alert(f"NAS backup: {summary}", level="log")
    return 0


if __name__ == "__main__":
    sys.exit(main())
