#!/usr/bin/env python3
"""Record existing archives for duplicate detection, and report duplicates.

archive_study.py discards re-sent studies by checking each incoming image's
SOP Instance UID against records in ~/.config/dicompress/seen/ (see
SEEN_DIR there). It writes a record for every archive it makes; this script
writes them for archives made before that, so re-sends of older studies are
caught too, and reports the duplicates already on disk.

It reads every local archive under base_dir (one level down:
<base_dir>/<folder>/*.tar.zst) once, taking the StudyInstanceUID from the
first readable DICOM (with the archive key: the tags behind its folder and name)
and the SOP Instance UIDs from the member names. An archive with a member not
named the storescp way is skipped. Archives already recorded are skipped, so
re-running it is cheap. Nothing is deleted.

The report (TSV) lists, per study and archive key, every archive whose images
all appear in archives listed as KEEP: the larger / older copy is kept, re-sends and
subsets are REDUNDANT. Paths of the same file on the SMB mirror (DataHub) and
the NAS backup are included, for manual cleanup there, unless the archive
name is not unique locally (then "?").

Usage:
    dedupe_index.py                      # index new archives, write report
    dedupe_index.py --report-only        # just the report from existing records
    dedupe_index.py --report FILE        # report path (default ~/dedupe-report.tsv)
"""
import argparse
import glob
import io
import sys
import tarfile
from pathlib import Path

import pydicom
import zstandard as zstd

from collections import Counter

from archive_study import (BASE_DIR, CONFIG, SEEN_DIR, STUDY_UID_RE, read_records,
                           record_instances, archive_key, sop_uid)

HEAD_BYTES = 4 << 20  # ample for groups 0002-0020, which is all read_archive parses


def read_archive(path):
    """(StudyInstanceUID or None, archive key, [SOP Instance UIDs or None])."""
    study_uid, key, uids = None, None, []
    with open(path, "rb") as fh, zstd.ZstdDecompressor().stream_reader(fh) as r, \
            tarfile.open(fileobj=r, mode="r|") as tar:
        for m in tar:
            if not m.isfile():
                continue
            uids.append(sop_uid(m.name))
            if study_uid is None:
                head = tar.extractfile(m).read(HEAD_BYTES)
                try:
                    # Stop after group 0020: enhanced MR per-frame sequences
                    # (5200,xxxx) can run past HEAD_BYTES.
                    ds = pydicom.filereader.read_partial(
                        io.BytesIO(head), stop_when=lambda tag, vr, length: tag > 0x0020FFFF,
                        force=True)
                    study_uid = str(getattr(ds, "StudyInstanceUID", "")) or None
                    key = archive_key(ds)
                except Exception as e:  # a non-DICOM member: try the next one
                    print(f"  {m.name}: not readable as DICOM ({type(e).__name__})")
    return study_uid, key, uids


def index_existing():
    # Live records only (read_records' rules): an archive replaced at the same
    # path after its record was written needs indexing again.
    study_dirs = [p for p in SEEN_DIR.iterdir() if p.is_dir()] if SEEN_DIR.is_dir() else []
    done = {str(a) for d in study_dirs for a, _key, _uids in read_records(d.name)}
    archives = sorted(BASE_DIR.glob("*/*.tar.zst"))
    todo = [a for a in archives if str(a) not in done]
    print(f"{len(archives)} local archive(s), {len(todo)} not yet recorded.")
    for i, a in enumerate(todo, 1):
        print(f"[{i}/{len(todo)}] {a}", flush=True)
        try:
            study_uid, key, uids = read_archive(a)
        except (OSError, tarfile.TarError, zstd.ZstdError) as e:
            print(f"  unreadable, skipped: {type(e).__name__}: {e}")
            continue
        if not study_uid or not STUDY_UID_RE.fullmatch(study_uid):
            print(f"  no usable StudyInstanceUID ({study_uid!r}), skipped")
            continue
        if None in uids:
            print("  member not named <modality>.<SOPInstanceUID>, skipped")
            continue
        try:
            record_instances(study_uid, a, key, uids)
        except OSError as e:
            print(f"  record not written: {e}")


def mirror_paths(name, roots):
    """Where a same-named archive sits on each mirror (one level down)."""
    out = []
    for root in roots:
        if root and Path(root).is_dir():
            out += [str(p) for p in Path(root).glob(f"*/{glob.escape(name)}")]
    return ";".join(out)


def report(out_path):
    roots = [(CONFIG.get("smb") or {}).get("mount_point"),
             (CONFIG.get("nas_backup") or {}).get("mount_point")]
    # Mirrors use other folders, so a mirror copy is matched by name alone.
    local_names = Counter(p.name for p in BASE_DIR.glob("*/*.tar.zst"))

    def mirrors(name):
        return mirror_paths(name, roots) if local_names[name] == 1 else "?"

    rows, n_red, bytes_red = [], 0, 0
    groups = {}
    study_dirs = sorted(p for p in SEEN_DIR.iterdir() if p.is_dir()) if SEEN_DIR.is_dir() else []
    for study_dir in study_dirs:
        for a, key, uids in read_records(study_dir.name):
            groups.setdefault((study_dir.name, key), []).append((a, uids))
    for (study, _key), recs in sorted(groups.items()):
        if len(recs) < 2:
            continue
        # Keep the most complete copy first; among equals, the oldest.
        recs.sort(key=lambda r: (-len(r[1]), r[0].stat().st_mtime, r[0].name))
        kept, covered = [], set()
        for a, uids in recs:
            if uids <= covered:
                n_red += 1
                bytes_red += a.stat().st_size
                rows.append(("REDUNDANT", study, str(a), len(uids),
                             ";".join(k.name for k, k_uids in kept if k_uids & uids),
                             mirrors(a.name)))
            else:
                kept.append((a, uids))
                covered |= uids
                rows.append(("KEEP", study, str(a), len(uids), "", mirrors(a.name)))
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
