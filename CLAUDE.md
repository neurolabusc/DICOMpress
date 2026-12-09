# CLAUDE.md — notes for AI assistants working on this repo

## Architecture

Two cooperating processes:

1. `storescp` (DCMTK) listens on AET `PY_STORE_SCP`, port 11112, writing
   incoming DICOMs into `<incoming>/<study>/`: `/var/lib/dicompress/incoming`
   in systemd mode (not `/tmp`, which Ubuntu empties at boot and which would
   take failed `archiving.*` studies with it), `/tmp/dicom_incoming` in cron
   mode.
2. Once a study is complete, `archive_study.py <study-dir>` reads metadata
   from the first DICOM, tar+zstd-compresses the study, deletes the temp
   dir, and optionally mirrors the archive to a remote SSH/SCP target
   and/or a locally-mounted SMB share (each configured independently in
   `config.json`).

How step 2 gets triggered depends on the launch mode:

- **systemd mode** (`systemd/`, production): `storescp.service` runs
  storescp with `--fork` so a stalled peer can't block other scanners.
  DCMTK refuses `--fork` with `--exec-on-eostudy`, so
  `archive-watcher.timer` runs `scripts/archive-watcher.sh` every minute;
  it hands any `st_*` dir quiet for `QUIET_SECONDS` (90) to
  `archive_study.py`, serialised by a flock in `/var/lib/archive-watcher`.
  It first renames the dir to `archiving.<name>.<epoch>`: storescp reuses
  `st_<StudyInstanceUID>`, so without the rename a series arriving
  mid-archive lands in the dir that `archive_study.py` then rmtrees (data
  loss). A leftover `archiving.*` dir means that study's archive run failed
  and needs a human; it's outside `st_*`, so it is never retried in a loop.
  Don't drop the rename.
  Keep `QUIET_SECONDS` > storescp `--dimse-timeout` (60), or a peer that
  pauses mid-association gets its study archived and deleted under it.
  Keep `--sort-on-study-uid` (dir `st_<StudyInstanceUID>`): with `--fork`,
  `--sort-conc-studies` gives each association its own dir (verified), so
  a study sent over several associations would become several archives.
- **cron mode** (`start_storescp.sh`, macOS / single scanner): storescp
  runs single-process and calls `archive_study.py` itself via
  `--exec-on-eostudy` after 5 s of silence.

Either way `archive_study.py` is invoked **once per study** as a fresh
process, so module-level code (config load, BASE_DIR resolution) runs
every time.

## Fallback semantics — note the deliberate asymmetry

- **LOCAL**: archive lands in `BASE_DIR / <PatientID>/` only if that directory
  *already exists*. Otherwise `BASE_DIR / guest/` (auto-created if missing).
  `BASE_DIR` is `~` unless `config.json` overrides via `"base_dir"`.
- **REMOTE (SSH mirror)**: probes `REMOTE_HOME_ROOTS` (`/volume1/home`,
  `/home`, `/Users`) for `<root>/<PatientID>`, falls back to `<root>/guest`.
  Deliberately does NOT use `getent passwd` — Synology and ASUSTOR return
  `/nonexistent` for the system `guest` user, which is *not* the same path
  as `/volume1/home/guest`.
- **REMOTE (SMB mirror)**: routes by **the first word of
  `StudyDescription` (0008,1030)**, NOT by PatientID. If that word
  contains the substring `lab` (case-insensitive), the archive lands in
  `<mount_point>/<first_word_lowercased>/`; otherwise
  `<mount_point>/guest/`. Folder name is always lowercased so casing
  variants converge (`SophieLab` / `sophielab` / `SOPHIELAB` all → 
  `sophielab/`). The folder is auto-created on first use; files written
  `0666` (per-lab visibility lives in server-side share/NTFS ACLs, not
  POSIX). This is intentionally different from local + SSH
  PatientID-based routing — SMB shares are lab-collaboration surfaces,
  not per-user homes. The mount itself is managed outside the script
  (fstab `_netdev,nofail` + `x-systemd.automount`), so the script
  no-ops when the share is offline rather than blocking local archiving.

The two mirror modes (`ssh` and `smb`) are independently configurable; each
runs only if its block is present in `config.json`, and they can run for
the same study.

## Policies — don't accidentally weaken these

- **Loud-on-bad-config**: malformed `config.json` logs a warning and falls
  back to `CONFIG = {}` (mirror disabled, default `base_dir`). Local archiving
  still works. Don't replace this with a silent swallow that hides typos.
- **Config file mode-check**: `archive_study.py` refuses to load
  `config.json` if its mode has any group-write or world-write bit set
  (`& 0o022`). The check exists because anyone who can write the file
  could redirect the SSH/SMB mirror or change `base_dir`. Same trust
  model as sshd's policy on key files. If a future audit flags this as
  "over-defensive", don't drop it — the threat model is real for shared
  receivers.
- **No silent system-root creation**: `BASE_DIR` is validated at module load.
  A missing directory triggers a warning and fallback to `Path.home()` rather
  than `mkdir -p` materializing `/srv/dicom` from a typo.
- **Path-traversal guard** in `process_study()` is independent of `sanitize()`.
  `sanitize()` strips leading dots and forbidden chars; the guard catches
  mid-string `..`, leading `-`, and empty input. Both are needed — don't
  consolidate them into one.
- **Non-ASCII preservation** in `sanitize()` is intentional. CJK and accented
  patient names round-trip through tar/scp/ext4/APFS/NTFS fine. Don't "fix"
  it to ASCII-only.
- **Two-tier filename delimiters**: archive filenames join items with `_`
  and use `-` for within-item joins (date/time, sanitized whitespace).
  `sanitize()` therefore actively maps literal `_` in DICOM tag values to
  `-`. A future "consistency" change that lets `_` survive sanitize will
  silently break filename parsing on `_` boundaries.
- **`StrictHostKeyChecking=accept-new`** in SSH options pins the host key on
  first contact — fine for cron-launched receivers as long as the user-side
  pubkey-install step is done interactively first.
- **SMB ownership model**: every file the receiver writes through an SMB
  mount appears owned by the mount user (the `uid=…` in fstab). You cannot
  give per-patient POSIX ownership through a single mount — it's a property
  of the SMB protocol, not a bug. Per-user access is enforced via server-side
  share/NTFS ACLs, not POSIX. Don't reintroduce a symlink-to-guest scheme:
  SMB clients (Windows in particular) handle symlinks inconsistently.
- **SMB atomic publish (`.part` rename)**: `mirror_to_smb` writes to
  `<target>.part` then `rename`s to `<target>`. Without this, a CIFS
  disconnect mid-copy would leave a partial `.tar.zst` at the final name
  and any client watching the share (Finder / inotify) would see a
  corrupt file. Same-directory rename is atomic on POSIX and on cifs.
  Don't "simplify" back to a direct `shutil.copy(local_path, target)`.
- **`PREFER_TS = "--promiscuous --prefer-lossless"`** in
  `start_storescp.sh` is the validated default. `--promiscuous` accepts
  unknown SOP classes so the scanner isn't artificially limited;
  `--prefer-lossless` steers TS negotiation toward JPEG Lossless when
  the scanner offers it. **Real-world finding**: Siemens XA scanners
  don't transcode at send time — they pick the accepted context that
  matches the file's on-disk encoding. So `--prefer-lossless` is a
  no-op against most XA studies unless the scanner is configured to
  store compressed. Don't conclude the receiver is "broken" if archives
  arrive uncompressed; that's the scanner side.

## Common gotchas

- `storescu localhost 11112 … +sd ./DICOMs` aborts on macOS because Finder
  leaves `.DS_Store` in the directory. Use a glob: `./DICOMs/*.dcm`.
- The bundled demo (`PatientID=crlab`) lands in `~/guest/` unless `~/crlab/`
  exists first — fallback is by directory existence, not user existence.
- `/etc/init.d/` may be regenerated at boot on appliance OSes (e.g. ASUSTOR
  ADM). For mirror-target setup that needs persistence, use vendor-specific
  hooks like `/usr/local/etc/init.d/*.sh` (sourced by `rcS.pluginsfs` on ADM).
- The script is run as a fresh process per study (by the watcher timer or
  by `--exec-on-eostudy`), so changes to `config.json` or a newly copied
  `archive_study.py` take effect on the next study. No restart of
  `storescp` needed.
- Old archives (pre-flatten) have an `st_<timestamp>/` wrapper directory
  inside the tar; new ones extract files at the archive root. The change
  was deliberate — don't reintroduce the wrapper. Both layouts coexist
  on disk for sites that have been running across the change.
- **SMB mount gotchas** (full detail in [SMB.md](SMB.md)):
  - `dir_mode=02775` in fstab needs the leading zero; `mount.cifs`
    silently parses `dir_mode=2775` as decimal (= octal `05327`,
    `--wx-w-rwx`, owner-no-read), and `ls` returns "Permission denied"
    on the otherwise-mounted share.
  - With `x-systemd.automount` the share doesn't appear in `mount`
    output until first access. That's not a broken mount; touching
    the path (or running the receiver) triggers it.
  - Linux `smbclient` / `mount.cifs` default to domain `WORKGROUP`
    when none is supplied. AD-managed shares fail with
    `NT_STATUS_LOGON_FAILURE` until you pass `-W` / `domain=` in the
    credentials file.

## Deployment state (current production)

Captured here so a future AI assistant clearing context isn't surprised:

- **Receiver host**: Ubuntu 24.04 (codoitrcdatahub-mp15 / `cosomc-mp15dicom`),
  service account `radmin` (group `dicomusers`), venv at
  `/home/radmin/DICOMpress-venv`, scripts deployed at
  `/usr/local/bin/{archive_study.py,teams_notifier.py,archive-watcher.sh}`
  (root-owned, 755). Runs in **systemd mode** (see Architecture): units
  from `systemd/` installed in `/etc/systemd/system/`, logs in the journal
  (`journalctl -u storescp -u archive-watcher`). No DICOMpress job runs
  from cron any more: `--retry-mirrors` runs from
  `dicompress-retry-mirrors.timer` (every 15 min), the NIfTI converter
  from `nifti-convert.timer`, and the NAS backup from
  `dicompress-nas-backup.timer`. radmin's crontab holds only the old `@reboot
  start_storescp.sh` line, commented out on purpose. Every radmin unit takes its
  Teams webhook URLs from the environment
  (`EnvironmentFile=/home/radmin/.config/dicompress/.env`); the root monitor
  reads that file as data instead (below). `base_dir:
  "/home"` in config so archives land at `/home/<PatientID>/`.
- **Health monitor** (`monitor/dicom-monitor.sh`, deployed to
  `/usr/local/bin/`): run as root by `dicom-monitor.timer` every 5 min
  (moved off `/etc/cron.d`). It checks the receiver process/port, restarts storescp
  on a confirmed wedge, and pings the 172-network gateway as a NIC
  keep-alive. It reads its webhook from the same `.env` via
  `WEBHOOK_ENV_FILE` + `WEBHOOK_URL_ENV=TEAMS_WEBHOOK_ERROR`. It finds storescp by
  `pgrep -f storescp` and never reads the staging dir, so watcher or
  storescp flag changes don't affect it; keep it that way. **No site
  addresses in the repo** (it is public): receiver/scanner/gateway/remote
  IPs come only from `DICOM_MONITOR_*` values (env, else the .env), never
  from the script or a committed file; examples use RFC 5737 placeholders.
  The config file (`/usr/local/etc/dicom-monitor.conf`) is optional and
  holds tunables only; `DICOM_MONITOR_*` values override it, but a tunable
  set in the config beats the environment (it is sourced after).
  **The unit runs as root but the .env is radmin's**: it is read as data
  via `WEBHOOK_ENV_FILE` (`read_env_file_var`, never sourced) and addresses
  are regex-validated. Don't go back to `EnvironmentFile=` on it: that let
  radmin set `DICOM_MONITOR_CONF`/`RESTART_COMMAND` and run code as root. `GATEWAY_172` in an old config is
  still read as `GATEWAY`.
- **Active mirror**: SMB only. `/etc/cifs-creds-dicompress` (mode 600,
  root:root) feeds `/etc/fstab`'s mount of `//codoitrcdatahub.ds.sc.edu/rorden_test`
  at `/mnt/dicom-mirror`. `_netdev,nofail,x-systemd.automount` so the
  receiver boots cleanly when the share is unreachable.
- **SSH mirror feature is in the code/docs but disabled in production**:
  the `"ssh"` block was removed from radmin's `config.json` on the
  receiver. The mechanism is fully retained for other deployments — don't
  delete `mirror_to_ssh`, `_resolve_remote_dir`, or `REMOTE_HOME_ROOTS`
  on the assumption the feature is "unused". Site-specific
  ASUSTOR-target details live in [docs/asustor-mirror.md](docs/asustor-mirror.md).
- **Scanner**: Siemens XA60 (MR), AETitle `SCANNER`, sends to AET
  `PY_STORE_SCP` on port 11112. Real-world studies have
  `StudyDescription` populated when the technologist sets it; some
  non-MR SOP classes leave it empty (those route to `<mount>/guest/`).

## Things to do (if asked) and not to do

- **Avoid** `try / except Exception:` blocks that swallow errors and `return`
  silently — past audits have flagged these and they hide real problems.
- **Avoid** premature abstractions. Three similar lines beats a 5-line
  helper that's only used once. Inline `re.sub` is fine; no need to
  pre-compile patterns for a function called twice per study.
- **Prefer** updating the existing README sections over adding new ones
  for small features — keeps the surface area readable.

## Teams notifications (optional)

- `scripts/convert_nifti.py` — timer-driven dcm2niix of lab-folder archives
  into `<lab>/<word>/<3T|7T>/<archive-stem>/` (`<word>_study` in
  StudyDescription, suffix dropped); imports `CONFIG` from
  `archive_study.py`, so deploy alongside it.
- `scripts/teams_notifier.py` posts Legacy-MessageCard webhooks:
  `TEAMS_WEBHOOK_ERROR` on archive failure, `TEAMS_WEBHOOK_LOG` as a transfer
  log with two entries per archive: `Received:` (posted in `process_study`
  right after the local .tar.zst is written, *before* mirrors run) and
  `Transferred:` (posted by `_mirror_succeeded` on first attempt or retry).
  Keep that order and keep them one-per-archive — the pairing is how an
  operator spots an un-mirrored archive on the log channel. URLs resolve env → `.env` beside the script →
  `~/.config/dicompress/.env`; `check_and_prompt_teams_webhooks()` prompts
  **only when stdin is a TTY** (storescp/cron runs are headless — never add
  an unconditional `input()`). Prompted URLs persist to `.env` mode 600
  (webhook URLs are post-to-channel credentials).
- **Mirror failures must alert.** Every non-success exit from
  `mirror_to_ssh` / `mirror_to_smb` goes through `_mirror_failed()`, which
  prints *and* posts to `TEAMS_WEBHOOK_ERROR`. Both functions return
  `None` (not configured) / `True` / `False`, and `process_study()` stamps
  `; SMB mirror OK|FAILED` onto the console summary. This exists because a
  silent `print(...); return` on the not-mounted path let un-mirrored
  archives go unnoticed in production — don't add a new failure `return`
  in either mirror function that bypasses `_mirror_failed`.
- **Mirror retry queue** (`~/.config/dicompress/pending-mirrors.jsonl`,
  `RETRY_QUEUE_PATH`): `_mirror_failed` appends a JSON line (mirror type,
  archive path, routing key) on a first-attempt failure. `retry_pending_mirrors()`
  drains it at the end of `process_study()` and via `--retry-mirrors`.
  Retries call the mirror functions with `retrying=True`, which makes
  `_mirror_failed` print-only — no re-alert, no re-enqueue — so a share that
  is down for a day doesn't post one Teams error per pending archive per
  study. The pending count rides on every new failure alert instead;
  don't "improve" visibility by alerting on retry failures. The routing key is stored because the study dir (and its DICOM
  metadata) is gone by retry time. The queue file, its temp file and both
  lock files are created 0600 (the dir 0700 if we create it) because entries
  carry StudyDescription/PatientID; `_write_queue` goes through a temp file
  + `os.replace` so a crash can't truncate it. Two `fcntl.flock` locks:
  `queue` is held only across a read-modify-write; `retry` (non-blocking)
  makes retry passes mutually exclusive and is the only lock held during
  transfers, so a stuck SMB copy never blocks another study's enqueue and
  cleanup. Don't collapse them into one lock.
- `send_teams_alert()` deliberately catches all exceptions — the notifier
  must never break archiving. This is a sanctioned exception to the
  no-silent-swallow policy below, but it still prints to the console.
- The `__main__` wrapper in `archive_study.py` re-raises after sending the
  error alert so storescp's log keeps the full traceback — don't swallow it.
- Transfer-log entries contain the archive filename (embeds the PatientName/ID
  tags). In the current deployment these are study codes, not real patient
  names, so this is fine — but the README notes the caveat for sites that
  send real identifiers; don't add more tag values to the log payload
  casually.

## Duplicate detection

- `process_study` compares the incoming files' SOP Instance UIDs (from the
  storescp file name `<modality>.<SOPInstanceUID>`, no DICOM parsing) with
  records in `seen/<StudyInstanceUID>/<sha256(archive path)[:32]>.uids` (line 1
  `# <archive path>`, line 2 `# key [<ARCHIVE_KEY_TAGS values>]`: every tag behind the archive's
  folder and name, raw, JSON (sanitize() would make `ABC_DEF` and `ABC-DEF`
  one key),
  then one UID per line, 0600, written atomically). Only
  records with the same key count: a re-send that fixes the tags must
  archive again. (Creating `~/<PatientID>/` after a guest/ archive does not
  change the key, so that re-send is still a duplicate.) A file name not of that form is never "known".
  All known: rmtree + `Duplicate ignored` log post, return. Some known:
  those files are unlinked before the tar, so the archive holds only new
  images. The record is written right after the local archive.
- The tar is written to `.archiving.<pid>.<random>.part` (short: archive
  names can near NAME_MAX; leftovers over a day old are swept) and
  `os.link`ed to a free name (retry on `FileExistsError`; where the
  filesystem has no hard links, an O_EXCL placeholder then `os.replace`). Never write the final name directly: a
  partial file there would match a stale record and swallow a good re-send.
  A failed record write alerts but doesn't stop the mirrors.
- A record counts only while its archive exists with the mtime stamped on
  the record (`os.utime`; not the record's write time, which a NAS clock
  would skew), so a later archive reusing a deleted one's name isn't vouched for;
  deleting a bad archive is the escape hatch. Keep it.
- A StudyInstanceUID that isn't digits/dots (<=64) skips the check rather
  than becoming a path component. Keep `STUDY_UID_RE.fullmatch`.
- This is the only dedupe point: the SMB mirror, converter and NAS backup
  see only what gets archived. `scripts/dedupe_index.py` back-fills records
  from existing local archives and writes a KEEP/REDUNDANT report; it never
  deletes.

## NIfTI conversion (convert_nifti.py)

- Separate timer (`systemd/nifti-convert.*`), not a step in
  `process_study`. dcm2niix on a big study takes minutes; it must never sit
  inside the archive-watcher flock or delay storescp. Don't fold it in.
- Reads archives **back from the SMB lab folders**, not the local copy:
  the lab folder is the routing authority (same `lab` substring rule as
  `mirror_to_smb`). A backfill is possible but opt-in: scanning requires
  `convert_from` (deploy time, or `"all"`). Keep it required; a missing key
  must not mean "convert everything".
- Study routing uses the **raw** `StudyDescription`, not `sanitize()`'d,
  because sanitize maps `_` to `-` and would destroy the `_study` suffix.
  The matched word must pass `STUDY_WORD_RE` (one plain path component);
  keep that guard. The timer converts **only** `_study` archives: names
  without `-study` (sanitize's form of `_study`) are skipped unopened, and a
  name match whose raw tag has no `_study` word is ledgered `skipped`.
  Archives named on the command line still convert, into `unsorted/`.
- `tar.extract(member, filter="data")` (per member, for the `max_extract_gb`
  cap) is the path-traversal guard for archives
  on a share other people can write to. Don't drop the filter.
- Ledger `nifti-converted.jsonl` is append-only, last line per archive
  wins, keyed on path + size + mtime. Failures alert once and are skipped
  until `--retry-failed`; don't make them retry (and re-alert) every tick.
- Publish via `<dest>.part` + rename, same reason as the SMB mirror. The
  products are *moved* (`shutil.move`, i.e. copy + delete across filesystems)
  and the DICOMs deleted first, so nothing converted stays on the receiver's
  disk. Each scan, under the lock, removes `nifti-XXXXXXXX` scratch dirs of
  our uid left by a killed run. Don't go back to `copytree`.
- `nifti-convert.service` has `MemoryHigh=8G` (soft: reclaim + throttle, no
  kill). A 20 GB study peaked at 15.6 GB, mostly page cache, on a 31 GB
  host with ZFS. Don't swap it for `MemoryMax`.
- dcm2niix comes from the `dcm2niix` PyPI wheel in the venv (`dcm2niix.bin`),
  so it upgrades with `pip install -U`; config `"dcm2niix"` overrides, PATH is
  the last resort.

## NAS backup (nas_backup.py)

- Hourly timer (`dicompress-nas-backup.timer`, :20) rsyncs `*.tar.zst`
  from the SMB mirror mount to `nas_backup.mount_point`, same layout.
  Source is DataHub, not the receiver's staging or local archives, so it
  never touches the receive path and gets the `<lab>/` layout for free.
- **Add-only by design**: `--ignore-existing`, never `--delete`, so a
  DataHub cleanup or a same-name archive can't remove or overwrite a
  backup. Don't add `--delete`/`--update`; deletions on the NAS are manual.
- Filters: hidden paths excluded, only `*.tar.zst` included, empty dirs
  pruned (so NIfTI trees don't appear as empty folders). rsync's temp-file
  + rename keeps NAS copies atomic; don't add `--inplace`.
- Alerts on state change only (state in `nas-backup-state.json`), so an
  offline NAS posts once, not hourly. rsync exit 24 (vanished files) is OK.

## Files

- `scripts/archive_study.py` — the Python side, run per study; also
  `--retry-mirrors` for timer/cron/manual draining of the mirror retry queue.
- `scripts/teams_notifier.py` — optional Teams webhook alerts (stdlib only),
  imported by `archive_study.py`; deploy the two files together.
- `scripts/start_storescp.sh` — cron-mode launcher; `PYTHON_BIN`/`STORES_BIN`
  are absolute paths edited at install time.
- `scripts/archive-watcher.sh` + `systemd/*.{service,timer}` — systemd-mode
  launcher, end-of-study watcher, NIfTI converter and retry-mirrors timer
  (production). `archive-watcher.conf.example`
  lists the watcher's overridable knobs.
- `monitor/dicom-monitor.sh` (+ `.env.example`, `.conf.example`) — the
  optional health monitor; addresses and webhook from the environment.
- `scripts/dedupe_index.py` — records existing archives for duplicate
  detection and reports duplicates already on disk (read-only).
- `scripts/nas_backup.py` — add-only rsync of DataHub archives to a second
  NAS (timer); imports `CONFIG` from `archive_study.py`.
- `scripts/config.example.json` — template for `~/.config/dicompress/config.json`.
- `DICOMs/MR.dcm` — single demo DICOM (PatientID=crlab) for the README's
  Testing section.
- `SMB.md` — deep dive on the optional SMB mirror destination (setup,
  reboot semantics, the real-world traps we hit during deployment).
  README has a brief summary; SMB.md is the reference.
- `docs/asustor-mirror.md` — same role for the SSH-mirror-to-ASUSTOR path.
- `docs/deploy-rollback.md` — production upgrade with a pre-deploy snapshot
  and the rollback procedure. Update it when a deploy changes server files.
