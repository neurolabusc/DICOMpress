#!/usr/bin/env python3
"""Convert archived studies in the SMB lab folders to NIfTI + BIDS JSON.

For every `<mount>/<xxxlab>/*.tar.zst` written by archive_study.py's SMB
mirror, this unpacks the archive to a local scratch dir, runs dcm2niix, and
publishes the result to

    <mount>/<xxxlab>/<word>/<3T|7T>/<archive-stem>/

- **Study folder**: the first whitespace- or '^'-separated word of the raw
  StudyDescription (0008,1030) that ends in `_study` (case-insensitive),
  lower-cased, with the `_study` suffix dropped (`COMPASS_study` -> `compass`).
  The timer scan skips archives with no such word (recorded as `skipped`);
  an archive named on the command line goes to `UNSORTED_FOLDER` instead. Siemens writes StudyDescription as `Region^Protocol`, hence
  '^'. Uses the raw tag, not archive_study.sanitize(), because sanitize()
  maps '_' to '-'.
- **Field folder**: MagneticFieldStrength (0018,0087) rounded: ~3 -> `3T`,
  ~7 -> `7T`; anything else or missing -> `unknown-field`.
- **Session folder**: the archive file name minus `.tar.zst`, which already
  carries date-time, name, station, description and ID, so every NIfTI can
  be traced back to its archive.

Runs from a systemd timer (systemd/nifti-convert.*), decoupled from
reception and archiving: a slow dcm2niix run must never delay storescp or
the archive watcher. Enabled only when config.json has a "nifti" block
(it reads the SMB mount point from the "smb" block).

Only archives that landed on the share at or after `convert_from` (config,
an ISO date/time in server local time, compared with the archive's mtime,
which is when the SMB mirror copied it) are scanned. Existing archives are
left alone; `"convert_from": "all"` opts in to a backfill. The key is
required for scanning, so a deploy can't start a backfill by omission.
Archives named on the command line ignore it.

State lives in ~/.config/dicompress/nifti-converted.jsonl, one line per
archive (path, size, mtime, status). A converted archive is never redone.
A failed one alerts Teams once and is skipped on later runs until
`--retry-failed`, the same "needs a human" model as the archive watcher's
leftover archiving.* dirs, so a broken archive can't post an error on every timer run.

Usage:
    convert_nifti.py                 # scan all lab folders (timer entry point)
    convert_nifti.py --dry-run       # show what would be converted, and where
    convert_nifti.py --retry-failed  # scan, re-attempting earlier failures
    convert_nifti.py A.tar.zst ...   # convert specific archives (forces redo)
"""
import argparse
import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
from datetime import datetime, timezone
from pathlib import Path

import pydicom
import zstandard as zstd

# The `dcm2niix` PyPI package (in requirements.txt) bundles the binary in the
# venv, so the version is pinned with everything else. Without it, fall back
# to whatever dcm2niix is on PATH. A "dcm2niix" path in config wins over both.
try:
    import dcm2niix as _dcm2niix_pkg
    DEFAULT_DCM2NIIX = _dcm2niix_pkg.bin
except ImportError:
    DEFAULT_DCM2NIIX = "dcm2niix"

# Same config file, same mode check and malformed-JSON policy as archiving.
from archive_study import CONFIG, CONFIG_PATH
from teams_notifier import check_and_prompt_teams_webhooks, send_teams_alert

NIFTI_CFG = CONFIG.get("nifti")
LEDGER_PATH = CONFIG_PATH.with_name("nifti-converted.jsonl")
LOCK_PATH = CONFIG_PATH.with_name("nifti-converted.lock")

UNSORTED_FOLDER = "unsorted"
UNKNOWN_FIELD = "unknown-field"
# A folder name built from tag values must be one plain path component.
# Inode guard for the extract cap: zero-byte members pass max_extract_gb.
# A large classic-DICOM MR study is ~100k files.
MAX_EXTRACT_FILES = 1_000_000
STUDY_WORD_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*_study$", re.IGNORECASE)


def study_folder(study_description):
    """The <word> of the first `<word>_study` in the description, or None."""
    for word in re.split(r"[\s^]+", str(study_description or "")):
        if STUDY_WORD_RE.match(word):
            return word[: -len("_study")].lower()
    return None


def field_folder(field_strength):
    try:
        tesla = float(field_strength)
    except (TypeError, ValueError):
        return UNKNOWN_FIELD
    # Scanners report nominal-ish values (Siemens 7T: 6.98).
    for nominal in (3, 7):
        if abs(tesla - nominal) < 0.5:
            return f"{nominal}T"
    return UNKNOWN_FIELD


def lab_folders(mount):
    """Same rule as mirror_to_smb: a top-level folder whose name contains 'lab'."""
    return sorted(
        p for p in mount.iterdir()
        if p.is_dir() and "lab" in p.name.lower() and not p.name.startswith(".")
    )


def read_metadata(dicom_dir):
    """Return (StudyDescription, MagneticFieldStrength) from the extracted study.

    Archives can hold non-MR objects (reports, secondary captures) with no
    field strength, so keep reading until one has it.
    """
    study_desc = None
    for f in sorted(p for p in dicom_dir.rglob("*") if p.is_file()):
        try:
            ds = pydicom.dcmread(str(f), stop_before_pixels=True)
        except pydicom.errors.InvalidDicomError:
            continue
        study_desc = study_desc or getattr(ds, "StudyDescription", None)
        field = getattr(ds, "MagneticFieldStrength", None)
        if field not in (None, ""):
            return study_desc, field
    return study_desc, None


def extract_archive(archive, dest):
    """Stream-decompress a .tar.zst into dest. filter='data' refuses absolute
    paths, '..', links out of dest and device files, so a hostile archive on a
    writable share can't write outside the scratch dir."""
    # A small archive on a writable share can expand to fill scratch.
    limit = float(NIFTI_CFG.get("max_extract_gb", 50)) * 1e9
    total = 0
    with open(archive, "rb") as fh:
        with zstd.ZstdDecompressor().stream_reader(fh) as reader:
            with tarfile.open(fileobj=reader, mode="r|") as tar:
                for count, member in enumerate(tar, 1):
                    total += member.size
                    if total > limit:
                        raise RuntimeError(f"extracts to over max_extract_gb ({limit / 1e9:g} GB)")
                    if count > MAX_EXTRACT_FILES:
                        raise RuntimeError(f"more than {MAX_EXTRACT_FILES} members")
                    tar.extract(member, dest, filter="data")


def destination_for(archive, study_desc, field):
    stem = archive.name.removesuffix(".tar.zst")
    # ".tar.zst" would make dest the whole 3T/ dir, and the replace step would
    # then delete every session in it.
    if stem in ("", ".", ".."):
        raise RuntimeError(f"refusing archive name {archive.name!r}")
    return archive.parent / (study_folder(study_desc) or UNSORTED_FOLDER) / field_folder(field) / stem


class NoStudyWord(Exception):
    """StudyDescription has no `<word>_study`; the timer scan skips these."""


def convert(archive, dry_run=False, require_study=False):
    """Convert one archive. Returns the published dir. Raises on failure,
    or NoStudyWord when `require_study` and the description has no
    `<word>_study` (the timer scan; archives named by hand still go to
    `unsorted/`). An existing destination is replaced, never trusted: anyone
    who can write to the share could have created it."""
    scratch_root = NIFTI_CFG.get("work_dir") or None
    with tempfile.TemporaryDirectory(prefix="nifti-", dir=scratch_root) as tmp:
        tmp = Path(tmp)
        dicom_dir, out_dir = tmp / "dicom", tmp / "nifti"
        dicom_dir.mkdir()
        out_dir.mkdir()
        extract_archive(archive, dicom_dir)

        study_desc, field = read_metadata(dicom_dir)
        if require_study and study_folder(study_desc) is None:
            raise NoStudyWord(f"StudyDescription {study_desc!r} has no <word>_study")
        dest = destination_for(archive, study_desc, field)
        if dry_run:
            return dest

        cmd = [
            NIFTI_CFG.get("dcm2niix") or DEFAULT_DCM2NIIX,
            *(NIFTI_CFG.get("args") or ["-z", "y", "-b", "y", "-ba", "y", "-f", "%p_%s"]),
            "-o", str(out_dir), str(dicom_dir),
        ]
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            tail = (result.stderr or result.stdout).strip().splitlines()[-5:]
            raise RuntimeError(f"dcm2niix exit {result.returncode}: {' | '.join(tail)}")
        if not any(out_dir.glob("*.nii*")):
            raise RuntimeError("dcm2niix produced no NIfTI files")
        shutil.rmtree(dicom_dir)  # done with the DICOMs; free local scratch now

        # Atomic publish, same reason as mirror_to_smb's .part rename: a CIFS
        # drop mid-copy must not leave a half-filled session folder that
        # looks finished to anyone browsing the share.
        dest.parent.mkdir(parents=True, exist_ok=True)
        part = dest.with_name(dest.name + ".part")
        if part.exists():
            shutil.rmtree(part)  # left by an earlier interrupted copy
        # Move, not copy: across filesystems shutil.move copies then deletes
        # the local source, so nothing converted stays on the receiver's disk.
        shutil.move(str(out_dir), str(part))
        # rename() can't replace a non-empty dir, so move the old one aside.
        # A .old with no dest is the only copy from a crashed replace: keep it
        # until the new one is in place.
        old = dest.with_name(dest.name + ".old")
        if dest.exists():
            if old.exists():
                shutil.rmtree(old)
            dest.rename(old)
        try:
            part.rename(dest)
        except BaseException:  # incl. SystemExit from the SIGTERM handler
            if old.exists() and not dest.exists():
                old.rename(dest)
            raise
        if old.exists():
            shutil.rmtree(old)
        return dest


def _read_ledger():
    entries = {}
    if LEDGER_PATH.exists():
        for line in LEDGER_PATH.read_text().splitlines():
            if not line.strip():
                continue
            try:
                e = json.loads(line)
            except json.JSONDecodeError as err:
                print(f"Ledger: dropping malformed line {line!r}: {err}")
                continue
            entries[e["archive"]] = e  # later lines win
    return entries


def _record(archive, st, status, detail):
    line = json.dumps({
        "archive": str(archive), "size": st.st_size, "mtime": int(st.st_mtime),
        "status": status, "detail": str(detail),
        "at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    })
    fd = os.open(LEDGER_PATH, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    with os.fdopen(fd, "a") as fh:
        fh.write(line + "\n")


def _already_handled(archive, st, ledger, retry_failed):
    e = ledger.get(str(archive))
    if not e:
        return False
    if (e.get("size"), e.get("mtime")) != (st.st_size, int(st.st_mtime)):
        return False  # archive replaced since; convert the new one
    return e.get("status") in ("ok", "skipped") or not retry_failed


def process(archive, dry_run, require_study=False):
    try:
        # Stat before converting: if the archive is replaced mid-run, the
        # ledger keeps the old identity and the next run converts the new one.
        st = archive.stat()
        dest = convert(archive, dry_run=dry_run, require_study=require_study)
    except NoStudyWord as e:
        # Not a failure: recorded so later scans don't unpack it again.
        print(f"{'DRY RUN: would skip' if dry_run else 'Skipped'} {archive.name}: {e}")
        if not dry_run:
            _record(archive, st, "skipped", e)
        return True
    except SystemExit:
        # SIGTERM (TimeoutStartSec or a stop). Ledger it, or a study that
        # always outlives the timeout would be retried first on every run.
        if not dry_run:
            msg = f"NIfTI conversion of {archive} stopped by SIGTERM (timeout or stop)"
            print(msg)
            _record(archive, st, "failed", "stopped by SIGTERM")
            send_teams_alert(msg + " (skipped on later runs until --retry-failed)", level="error")
        raise
    except Exception as e:
        msg = f"NIfTI conversion failed for {archive}: {type(e).__name__}: {e}"
        print(msg)
        if not dry_run:
            try:
                archive.stat()
            except OSError:
                # Share dropped or archive removed mid-run: not the archive's
                # fault, so no ledger entry and no alert; next run retries.
                print("  archive unreachable; not recorded.")
                return False
            _record(archive, st, "failed", e)
            send_teams_alert(msg + " (skipped on later runs until --retry-failed)", level="error")
        return False
    if dry_run:
        print(f"DRY RUN: {archive} -> {dest}")
        return True
    n = len(list(dest.glob("*.nii*")))
    print(f"Converted {archive.name} -> {dest} ({n} NIfTI)")
    _record(archive, st, "ok", dest)
    send_teams_alert(f"Converted: {archive.name} -> {dest} ({n} NIfTI)", level="log")
    return True


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("archives", nargs="*", type=Path)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--retry-failed", action="store_true")
    args = ap.parse_args()
    # Let a systemd stop/timeout unwind, so TemporaryDirectory cleans scratch.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))

    if NIFTI_CFG is None:
        print(f"No \"nifti\" block in {CONFIG_PATH}; conversion disabled.")
        return 0
    if not args.dry_run:
        check_and_prompt_teams_webhooks()

    LEDGER_PATH.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    lock_fd = os.open(LOCK_PATH, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("Another conversion run is in progress; exiting.")
        return 0

    # Check work_dir before touching any archive: a typo or an unmounted path
    # would otherwise fail (and ledger + alert) every archive in turn.
    scratch_root = Path(NIFTI_CFG.get("work_dir") or tempfile.gettempdir())
    if not scratch_root.is_dir():
        print(f'"work_dir" {scratch_root} is not a directory; not converting.')
        return 2
    # We hold the lock, so any scratch dir of ours still here is from a run
    # that was killed (SIGKILL, power loss) before TemporaryDirectory cleanup.
    # Match only tempfile's own names and only our uid: /tmp is shared.
    for stale in scratch_root.glob("nifti-*"):
        if re.fullmatch(r"nifti-[a-z0-9_]{8}", stale.name) and stale.is_dir() \
                and stale.lstat().st_uid == os.getuid():
            print(f"Removing scratch left by an interrupted run: {stale}")
            shutil.rmtree(stale)

    if args.archives:  # explicit list: always (re)convert
        ok = [process(a.resolve(), args.dry_run) for a in args.archives]
        return 0 if all(ok) else 1

    mount_point = (CONFIG.get("smb") or {}).get("mount_point")
    # Check before Path(): Path("") is ".", and systemd's cwd "/" is a mount.
    mount = Path(mount_point) if mount_point else None
    if mount is None or not mount.is_mount():
        # Not an alert: mirror_to_smb already alerts when the share is down.
        print(f"SMB mount {mount_point or '(unset)'} is not mounted; nothing to convert.")
        return 0

    cutoff = NIFTI_CFG.get("convert_from")
    if cutoff is None:
        print(f'No "convert_from" in the "nifti" block of {CONFIG_PATH}; not scanning. '
              'Set it to the deploy time (e.g. "2026-12-04T09:00") to convert only new '
              'archives, or to "all" to backfill.')
        return 2
    if cutoff == "all":
        cutoff_ts = 0
    else:
        try:
            cutoff_ts = datetime.fromisoformat(str(cutoff)).timestamp()
        except ValueError as e:
            print(f'Bad "convert_from" {cutoff!r} in {CONFIG_PATH}: {e}; not scanning.')
            return 2

    ledger = _read_ledger()
    budget = int(NIFTI_CFG.get("max_per_run", 10))
    failures = 0
    for lab in lab_folders(mount):
        for archive in sorted(lab.glob("*.tar.zst")):
            try:
                st = archive.stat()
            except FileNotFoundError:
                continue  # removed from the share since the glob
            if st.st_mtime < cutoff_ts:
                continue  # on the share before convert_from
            # Only studies named `<word>_study` are converted on the timer.
            # sanitize() turns that `_` into `-` in the archive name, so a
            # name without "-study" can't qualify: skip it without unpacking.
            # A name with it is checked properly against the raw tag inside.
            if "-study" not in archive.name.lower():
                continue
            if _already_handled(archive, st, ledger, args.retry_failed):
                continue
            if budget <= 0:
                print("max_per_run reached; the rest wait for the next run.")
                return 1 if failures else 0
            if not mount.is_mount():
                print(f"SMB mount {mount} went away; stopping.")
                return 1
            budget -= 1
            failures += not process(archive, args.dry_run, require_study=True)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
