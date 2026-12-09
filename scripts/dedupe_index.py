#!/usr/bin/env python3
"""Record existing archives for duplicate detection, and report duplicates.

archive_study.py discards re-sent studies by checking each incoming image's
SOP Instance UID against records in ~/.config/dicompress/seen/ (see
SEEN_DIR there). It writes a record for every archive it makes; this script
writes them for archives made before that, so re-sends of older studies are
caught too, and reports the duplicates already on disk.

It reads every local archive under base_dir (one level down:
<base_dir>/<folder>/*.tar.zst) once, taking the StudyInstanceUID from the
first readable DICOM and the SOP Instance UIDs from the member names. Archives
already recorded are skipped, so re-running it is cheap. Nothing is deleted.

The report (TSV) lists, per study, every archive whose images all appear in
archives listed as KEEP: the larger / older copy is kept, re-sends and
subsets are REDUNDANT. Paths of the same file on the SMB mirror (DataHub) and
the NAS backup are included, for manual cleanup there.

Usage:
    dedupe_index.py                      # index new archives, write report
    dedupe_index.py --report-only        # just the report from existing records
    dedupe_index.py --report FILE        # report path (default ~/dedupe-report.tsv)
"""
import argparse
import io
import sys
import tarfile
from pathlib import Path

import pydicom
import zstandard as zstd

from archive_study import (BASE_DIR, CONFIG, SEEN_DIR, STUDY_UID_RE,
                           record_instances, sop_uid)

HEAD_BYTES = 4 << 20  # enough for any DICOM header; pixel data comes last


def recorded_archives():
    """Archive paths that already have a record."""
    done = set()
    for rec in SEEN_DIR.glob("*/*.uids"):
        with open(rec) as fh:
            first = fh.readline().rstrip("\n")
        if first.startswith("# "):
            done.add(first[2:])
    return done


def read_archive(path):
    """(StudyInstanceUID or None, [SOP Instance UIDs]) for one archive."""
    study_uid, uids = None, []
    with open(path, "rb") as fh, zstd.ZstdDecompressor().stream_reader(fh) as r, \
            tarfile.open(fileobj=r, mode="r|") as tar:
        for m in tar:
            if not m.isfile():
                continue
            uids.append(sop_uid(m.name))
            if study_uid is None:
                head = tar.extractfile(m).read(HEAD_BYTES)
                try:
                    ds = pydicom.dcmread(io.BytesIO(head), stop_before_pixels=True, force=True)
                    study_uid = str(getattr(ds, "StudyInstanceUID", "")) or None
                except Exception as e:  # a non-DICOM member: try the next one
                    print(f"  {m.name}: not readable as DICOM ({type(e).__name__})")
    return study_uid, uids


def index_existing():
    done = recorded_archives()
    archives = sorted(BASE_DIR.glob("*/*.tar.zst"))
    todo = [a for a in archives if str(a) not in done]
    print(f"{len(archives)} local archive(s), {len(todo)} not yet recorded.")
    for i, a in enumerate(todo, 1):
        print(f"[{i}/{len(todo)}] {a}", flush=True)
        try:
            study_uid, uids = read_archive(a)
        except (OSError, tarfile.TarError, zstd.ZstdError) as e:
            print(f"  unreadable, skipped: {type(e).__name__}: {e}")
            continue
        if not study_uid or not STUDY_UID_RE.fullmatch(study_uid):
            print(f"  no usable StudyInstanceUID ({study_uid!r}), skipped")
            continue
        record_instances(study_uid, a, uids)


def mirror_paths(name, roots):
    """Where a same-named archive sits on each mirror (one level down)."""
    out = []
    for root in roots:
        if root and Path(root).is_dir():
            out += [str(p) for p in Path(root).glob(f"*/{name}")]
    return ";".join(out)


def report(out_path):
    roots = [(CONFIG.get("smb") or {}).get("mount_point"),
             (CONFIG.get("nas_backup") or {}).get("mount_point")]
    rows, n_red, bytes_red = [], 0, 0
    for study_dir in sorted(p for p in SEEN_DIR.iterdir() if p.is_dir()):
        recs = []
        for rec in study_dir.glob("*.uids"):
            lines = rec.read_text().splitlines()
            if not lines or not lines[0].startswith("# "):
                continue
            a = Path(lines[0][2:])
            if a.is_file():
                recs.append((a, set(lines[1:])))
        if len(recs) < 2:
            continue
        # Keep the most complete copy first; among equals, the oldest.
        recs.sort(key=lambda r: (-len(r[1]), r[0].stat().st_mtime, r[0].name))
        kept, covered = [], set()
        for a, uids in recs:
            if uids <= covered:
                n_red += 1
                bytes_red += a.stat().st_size
                rows.append(("REDUNDANT", study_dir.name, str(a), len(uids),
                             ";".join(k.name for k in kept), mirror_paths(a.name, roots)))
            else:
                kept.append(a)
                covered |= uids
                rows.append(("KEEP", study_dir.name, str(a), len(uids), "",
                             mirror_paths(a.name, roots)))
    with open(out_path, "w") as fh:
        fh.write("action\tstudy_uid\tlocal_archive\timages\tcovered_by\tmirror_copies\n")
        for r in rows:
            fh.write("\t".join(map(str, r)) + "\n")
    print(f"{n_red} redundant archive(s), {bytes_red / 1e9:.1f} GB locally; report: {out_path}")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--report-only", action="store_true")
    ap.add_argument("--report", type=Path, default=Path.home() / "dedupe-report.tsv")
    args = ap.parse_args()
    if not args.report_only:
        index_existing()
    report(args.report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
