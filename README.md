# DICOM Receiver & Archiver

Automated DICOM reception with PatientID-based sorting and Zstd compression.
Receives studies via `storescp`, then compresses them into `.tar.zst` archives
organised by PatientID under your home directory.

![Data flow: scanner → storescp → archive_study.py → local archive + optional SSH/SMB mirrors](schematic.png)

## Prerequisites

| Requirement | macOS | Linux (Debian/Ubuntu) |
|---|---|---|
| DCMTK | `brew install dcmtk` | `sudo apt install dcmtk` |
| Python 3 | ships with macOS | `sudo apt install python3 python3-venv` |


## Installation

### Step 1 — Get the project

Clone or download the repository, then `cd` into its root. The rest of this
README assumes commands run from the project root (the directory containing
`scripts/` and `DICOMs/`).

### Step 2 — Create a Python virtual environment

A virtual environment (venv) solves the "wrong pip / wrong python" problem entirely.
Inside a venv, `python` and `pip` are always the *same* interpreter, and
`which python` gives you the exact path you need for the shell script.

```bash
# Create the venv next to the scripts folder (one-time setup)
python3 -m venv ./venv
```

> **Why `python3 -m venv`?**  
> Running `python3 -m venv` uses whichever `python3` is on your PATH to create
> the environment, so you always know which interpreter owns it. Once activated,
> every `pip install` and every `python` call inside that shell session goes to
> the same interpreter — no mismatch possible.

### Step 3 — Activate the venv and install dependencies

```bash
# Activate (do this once per terminal session)
source ./venv/bin/activate

# Your prompt will now show (venv) to confirm it is active.
# Install dependencies — pip here is guaranteed to match python
pip install -r ./scripts/requirements.txt
```

### Step 4 — Auto-configure the shell script

The script needs two absolute paths: the venv's Python and the `storescp`
binary. Both vary by machine — Homebrew on Apple Silicon puts binaries in
`/opt/homebrew/bin/` rather than `/usr/local/bin/`; Linux differs again.
Run both `sed` commands to set them automatically:

```bash
# Capture paths into variables first (avoids nested quote issues)
PYTHON_PATH=$(./venv/bin/python3 -c 'import sys; print(sys.executable)')
STORES_PATH=$(which storescp)

# Optional: confirm the values look correct before patching
echo "Python: $PYTHON_PATH"
echo "storescp: $STORES_PATH"

# Patch the script
sed -i.bak "s|PYTHON_BIN=.*|PYTHON_BIN=\"$PYTHON_PATH\"|" ./scripts/start_storescp.sh
sed -i.bak "s|STORES_BIN=.*|STORES_BIN=\"$STORES_PATH\"|" ./scripts/start_storescp.sh
```

Verify both were set correctly:

```bash
grep -E "PYTHON_BIN|STORES_BIN" ./scripts/start_storescp.sh
# Expected output (paths will differ by machine):
# STORES_BIN="/opt/homebrew/bin/storescp"    # macOS Apple Silicon
# STORES_BIN="/usr/local/bin/storescp"        # macOS Intel
# STORES_BIN="/usr/bin/storescp"              # Linux
# PYTHON_BIN="/Users/alice/dicom-archiver/venv/bin/python3"
```

If `which storescp` returns nothing, DCMTK is not installed — go back to Step 1.

> **Why `sys.executable` instead of `which python`?**  
> `which` depends on whether the venv is activated in the current shell.
> Asking the venv's Python to report `sys.executable` works regardless of
> activation state and is guaranteed to return the correct path.
>
> **Why `-i.bak`?**  
> macOS (BSD sed) and Linux (GNU sed) handle in-place editing slightly
> differently. The `.bak` suffix satisfies both. The resulting
> `start_storescp.sh.bak` is gitignored.
>
> After this step the script is fully self-contained. You do **not** need to
> activate the venv before running it — all paths are absolute.

### Step 5 — Set permissions

```bash
chmod +x ./scripts/*.sh ./scripts/*.py
```

### Step 6 — Copy scripts to a system-wide location

```bash
sudo cp ./scripts/start_storescp.sh /usr/local/bin/
sudo cp ./scripts/archive_study.py  /usr/local/bin/
sudo cp ./scripts/teams_notifier.py /usr/local/bin/   # imported by archive_study.py
```

### Step 7 — Auto-start on reboot

Two options. **systemd (Linux, recommended)** runs `storescp --fork` so one
stalled scanner can never block the others, and a one-minute timer archives
each study once its directory has been quiet for 90 s (longer than storescp's
60 s DIMSE timeout, so a paused transfer isn't archived half-way). DCMTK refuses
`--fork` together with `--exec-on-eostudy`, which is why end-of-study
detection lives in `archive-watcher.sh` rather than inside storescp.
`start_storescp.sh` is not used in this mode.

```bash
sudo cp ./scripts/archive-watcher.sh /usr/local/bin/
sudo cp ./systemd/storescp.service ./systemd/archive-watcher.service ./systemd/archive-watcher.timer /etc/systemd/system/
# if your service account or venv differs from radmin's: edit User=/Group= and the python path in the
# units, and ARCHIVE_CMD in /usr/local/etc/archive-watcher.conf (see systemd/archive-watcher.conf.example)
sudo systemctl daemon-reload
sudo systemctl enable --now storescp.service archive-watcher.timer
systemctl status storescp.service archive-watcher.timer
journalctl -u storescp -u archive-watcher -f      # live log
```

Watcher knobs (quiet period, staging dir, studies per tick, dry run) can be
overridden in `/usr/local/etc/archive-watcher.conf`; see
`systemd/archive-watcher.conf.example`. Upgrading a receiver that already
runs systemd mode: snapshot, deploy and roll back per
[docs/deploy-rollback.md](docs/deploy-rollback.md).

**cron (macOS, or a single-scanner workstation)** keeps the original
single-process design, where storescp itself calls `archive_study.py` at
end of study:

```bash
(crontab -l 2>/dev/null; echo "@reboot /bin/bash /usr/local/bin/start_storescp.sh") | crontab -
crontab -l   # verify
```

## macOS-specific: Full Disk Access

macOS blocks background processes from writing to your Home folder by default.
Grant access **before** testing:

1. Open **System Settings → Privacy & Security → Full Disk Access**
2. Click **+** and add `/bin/bash`
3. Add `/usr/sbin/cron`
4. Add **Terminal.app** (or whatever terminal emulator you use)


## Testing

**1. Start the receiver manually:**

```bash
/usr/local/bin/start_storescp.sh
```

**2. Send a test study** (from another terminal):

```bash
storescu localhost 11112 -aet SCANNER -aec PY_STORE_SCP ./DICOMs/*.dcm
```

> Don't use `+sd ./DICOMs` here: on macOS Finder leaves `.DS_Store` files in
> the directory and `storescu` aborts trying to parse them. The `*.dcm` glob
> sidesteps that.

**3. Verify output:**

The bundled `DICOMs/MR.dcm` has `PatientID=crlab`. The script falls back to
`~/guest/` whenever `~/<PatientID>/` does not exist locally — so unless you
ran `mkdir ~/crlab` first, the archive lands in `~/guest/`:

```bash
ls -lh ~/guest/                # default landing zone for the bundled demo
ls -lh ~/crlab/                # only if you mkdir'd it first
# expect: 20140310-133834_stc-test_MRC35131_Research-MCBI-TESTING_crlab.tar.zst
# (date and time come from the DICOM tags, not the wall clock; MRC35131 is
# the StationName from the demo, Research-MCBI-TESTING is StudyDescription)
```


## Archive filename format

Each archive is named:

```
YYYYMMDD-hhmmss_<PatientName>[_<StationName>][_<StudyDesc>][_<PatientID>].tar.zst
```

| Segment | DICOM tag | Notes |
|---|---|---|
| `YYYYMMDD-hhmmss` | `StudyDate` (0008,0020) + `StudyTime` (0008,0030) | joined by `-` |
| `<PatientName>` | `PatientName` (0010,0010) | defaults to `unknown` if missing |
| `<StationName>` | `StationName` (0008,1010) | omitted when absent (e.g. `MRC35131`, `AWP66080`) |
| `<StudyDesc>` | `StudyDescription` (0008,1030) | omitted when absent |
| `<PatientID>` | `PatientID` (0010,0020) | omitted when absent or path-traversal-rejected |

**Two-tier delimiters.** Items are separated by `_`; within an item, `-` is
the delimiter (so spaces and any literal `_` in DICOM tag values are
remapped to `-`). This keeps the structure unambiguous to parse on `_`
boundaries, even when patient names or study descriptions contain spaces.

**Inside the archive.** Files are at the root of the tar — `tar -xf foo.tar.zst`
extracts directly into the current directory. Earlier versions of the script
wrapped contents in an `st_<timestamp>/` parent dir; archives written
before that change still have the wrapper.


## Optional: preferred network transfer syntax

`storescp` negotiates a transfer syntax with each sender. By default it
prefers uncompressed; you can ask it to prefer something else via the
`PREFER_TS` variable near the top of `start_storescp.sh`:

```bash
# scripts/start_storescp.sh
PREFER_TS="--prefer-lossless"   # default in this repo — JPEG lossless when offered
# PREFER_TS=""                  # storescp default (uncompressed)
# PREFER_TS="--prefer-j2k-lossless"
# PREFER_TS="--prefer-rle"
# PREFER_TS="--accept-all"
```

The sender still has to *offer* the chosen syntax for it to be selected; if
not, `storescp` falls back to the next acceptable presentation context. See
[storescp(1) on the DCMTK site](https://support.dcmtk.org/docs/storescp.html)
for the full list of `--prefer-*` flags.

> **Why default to `--prefer-lossless`?** Modalities that can offer JPEG
> lossless will negotiate it, cutting transfer size and on-disk size before
> our own zstd pass — without altering pixel data. Receivers that can't offer
> it are unaffected.


## Optional: change the local archive root

By default the script writes archives under the running user's home directory
(`Path.home() / <PatientID>` or `… / guest`). Drop a `base_dir` into
`~/.config/dicompress/config.json` to point somewhere else:

```json
{
  "base_dir": "/home"
}
```

With `"base_dir": "/home"`, archives land in `/home/<PatientID>/` (e.g.
`/home/crlab/…`) or `/home/guest/` instead of under `/home/<user>/`. Useful
when a service account like `mradmin` runs the receiver but the per-lab
folders live at the system root. The path must already exist and be writable
by the running user — if it doesn't, the script logs a warning and falls back
to `Path.home()` (rather than silently creating system paths from a typo).
The script does **not** create the root, only the `guest` fallback inside it.

For the running user to write into pre-existing user folders like `/home/crlab/`,
the same setgid trick used for the SSH mirror works locally: `sudo chgrp <admin-group> /home/crlab && sudo chmod 2775 /home/crlab`.

This setting and the `ssh` / `smb` mirror blocks below can all coexist in the
same config file; each block is independently optional.


## Optional: Microsoft Teams notifications

`archive_study.py` can post to Microsoft Teams via incoming webhooks: an
error alert when a study fails to archive (`TEAMS_WEBHOOK_ERROR`) and a
transfer log (`TEAMS_WEBHOOK_LOG`) with two entries per archive — `Received:`
when the local `.tar.zst` is written and `Transferred:` when it lands on the
SMB (or SSH) mirror. Both are **off by default**
and independently optional — set one, both, or neither. No new Python
dependency (standard-library `urllib` only).

URLs resolve from, in order: the process environment, a `.env` file next to
the script, then `~/.config/dicompress/.env`. To set them up interactively,
run the script once from a terminal — it prompts for any missing URL and
saves your answers to a `.env` file (mode 600) so headless storescp/cron runs
pick them up:

```bash
./venv/bin/python3 ./scripts/archive_study.py
# TEAMS_WEBHOOK_ERROR is not set. Enter Microsoft Teams Webhook URL for Errors (or press Enter to skip):
```

Or write the file yourself:

```bash
cat > ~/.config/dicompress/.env <<'EOF'
TEAMS_WEBHOOK_ERROR=https://example.webhook.office.com/webhookb2/...
TEAMS_WEBHOOK_LOG=https://example.webhook.office.com/webhookb2/...
EOF
chmod 600 ~/.config/dicompress/.env
```

Headless runs never prompt: if a URL is missing, that channel is simply
disabled. Webhook failures (timeouts, bad URL, Teams outage) are logged to
the console and never interrupt archiving or mirroring.

The error channel fires when a study fails to archive **and** when a
configured mirror (SSH or SMB) fails for any reason — share not mounted,
folder not creatable, copy or `scp` error. The local archive is still
written in that case, and the failed mirror is queued for retry (see
"Mirror retry queue" below); the alert names the archive and the current
queue length. On the log channel every archive produces a `Received:` entry
(filename, file count, size, local path) and, once it reaches a mirror, a
`Transferred:` entry naming the destination — so a `Received:` with no
matching `Transferred:` is an archive that has not been mirrored yet. When a
queued archive is eventually mirrored its `Transferred:` entry is tagged
`(retried from queue)`. Both legacy
Office-365 connector URLs (`*.webhook.office.com`, HTTP 200) and
Power-Automate workflow URLs (HTTP 202) are accepted.

> **Note:** transfer-log entries include the archive filename, which embeds the
> PatientName/PatientID DICOM tags. In research deployments these are
> typically study codes rather than real names; if your scanners send real
> patient identifiers, point `TEAMS_WEBHOOK_LOG` only at a channel whose
> membership is appropriate for that, or leave it unset.

## Optional: mirror archives to a remote SSH server

Once a `.tar.zst` is written locally, it can be copied to a matching folder on
a remote server (e.g. a NAS or shared workstation). The mirror is **off by
default** — drop a config file in place to enable it. If the config is absent
or the remote is unreachable, local archiving is unaffected.

### How destination resolution works

For `PatientID = jflab`, the script probes a list of candidate roots on the
remote — `/volume1/home`, `/home`, `/Users` — and uses the first one that
contains a folder named `jflab`. If none of them do, it falls back to a
same-named `guest` folder under those roots. This means the same fallback
semantics apply on both sides — the script does **not** create new home
folders, and it does not depend on `getent passwd` (which on Synology returns
`/nonexistent` for the system `guest` account, distinct from `/volume1/home/guest`).

The probe list is hard-coded near the top of `archive_study.py` as
`REMOTE_HOME_ROOTS`; edit it if your server keeps homes elsewhere.

After SCP completes:
- Files in `~guest/` are chmod-ed to `0666` (everyone read/write).
- Files in user folders (`~jflab/`, `~crlab/`, …) are chmod-ed to `0664`
  (group read/write, others read).

### Step 1 — Configure the connection

Create `~/.config/dicompress/config.json` on the machine that runs
`archive_study.py` (the same user that owns the local archives):

```bash
mkdir -p ~/.config/dicompress
cp ./scripts/config.example.json ~/.config/dicompress/config.json
# then edit host / port / user to match your server
```

Example:

```json
{
  "ssh": {
    "host": "192.0.2.0",
    "port": 22,
    "user": "mradmin"
  }
}
```

The configured user should be an administrator on the remote. To remove the
mirror, delete the file (or the `ssh` section).

### Step 2 — Install a passwordless SSH key

`archive_study.py` runs non-interactively (`BatchMode=yes`), so password and
host-key prompts will fail. Push your local public key to the remote once:

```bash
cat ~/.ssh/id_ed25519.pub | ssh mradmin@192.0.2.0 \
  "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
```

If you don't yet have a key pair, create one with `ssh-keygen -t ed25519`
first. Verify with `ssh -p 22 mradmin@192.0.2.0 true` — it must succeed
without prompting.

### Step 3 — Make user folders writable by the admin

By default, user home folders on the remote are mode `755` and owned by the
user — so the admin account cannot SCP into them. Change the group to
`administrators` and add the setgid bit so files inherit the right group:

```bash
# run on the remote, as the admin user
sudo chgrp administrators ~jflab && sudo chmod 2775 ~jflab
sudo chgrp administrators ~crlab && sudo chmod 2775 ~crlab
# repeat for each lab folder you want to mirror into
```

Verify (note the `s` in the group bits, indicating setgid):

```
drwxrwsr-x  4 crlab  administrators  ...  crlab/
drwxrwsr-x  2 jflab  administrators  ...  jflab/
drwxrwsrwx  2 mradmin users           ...  guest/
```

> On Synology DSM the admin group is named `administrators` (not `administ` —
> that's just how `ls -l` truncates the column). Confirm with `id` or
> `getent group | grep ^admin`.

The `~guest/` folder needs to be world-writable so unknown PatientIDs land
there:

```bash
sudo chmod 2777 ~guest
```


## Optional: mirror archives to an SMB share

An alternative (or addition) to the SSH mirror above: copy each archive
to an SMB / CIFS share mounted on the receiver. Useful when the target
is a Mac / Windows / domain-managed file server rather than a NAS you
can SSH into. Each block in the config file is independently optional;
either one or both can run for the same study.

Briefly, the recipe is:

1. `sudo apt install cifs-utils`
2. Write `/etc/cifs-creds-dicompress` (mode 600) with `username=…`, `password=…`, `domain=…`.
3. Add an `/etc/fstab` line with `_netdev,nofail,x-systemd.automount` so the receiver boots cleanly even if the share is unreachable.
4. Add `"smb": {"mount_point": "/mnt/dicom-mirror"}` to `~/.config/dicompress/config.json`.

**Full setup walk-through, including the gotchas that bit us in real-world
deployment** — credentials format, the `dir_mode=02775` trap, reboot
semantics, troubleshooting — is in [SMB.md](SMB.md).

Folder semantics worth knowing without opening that file:

- The SMB mirror routes by **the first word of `StudyDescription`**
  (`(0008,1030)`), not by PatientID. If that word contains `lab`
  (case-insensitive), the archive lands in
  `<mount>/<first_word_lowercased>/` (e.g. `StudyDescription =
  SophieLab TMS` → `<mount>/sophielab/…`). Otherwise it falls back to
  `<mount>/guest/`. The folder name is always lower-cased so casing
  variants (`SophieLab`, `sophielab`, `SOPHIELAB`) all converge on the
  same folder. The folder is auto-created on first use. The local
  archive and the SSH mirror (if configured) keep their PatientID-based
  routing — this asymmetry is deliberate.
- Files are written `0666` (RW for everyone). Per-lab visibility is
  enforced by server-side share / NTFS ACLs on the SMB server, not via
  POSIX file permissions — which is why everyone-writable is fine in
  this model (users only see their own lab's folder via the share's
  access control).
- Files inside appear owned by the mount user (the `uid=…` in fstab).
  Per-user POSIX ownership cannot be achieved through a single mount —
  again, use server-side ACLs for that.
- If the mount is unreachable when a study completes, the script logs
  `SMB mirror: /mnt/dicom-mirror is not mounted; skipping`, posts to
  `TEAMS_WEBHOOK_ERROR` if configured, and the rest of the pipeline
  (local archive, SSH mirror if any) is unaffected. The skipped archive
  is queued and mirrored automatically once the share is back — see
  "Mirror retry queue" below.

### Mirror retry queue

A mirror that fails (SSH or SMB, any reason) is recorded in
`~/.config/dicompress/pending-mirrors.jsonl` — one JSON line per archive
with the mirror type, the local archive path and the routing key
(StudyDescription for SMB, PatientID for SSH). The queue is drained

- at the end of **every later study run**, after that study's own
  mirrors, so a share that came back since the last scan gets its backlog
  with no extra setup; and
- on demand with `archive_study.py --retry-mirrors`, which is worth
  running on a schedule for sites where studies are infrequent. In systemd
  mode use the bundled timer (every 15 minutes; output in
  `journalctl -u dicompress-retry-mirrors`):

```bash
sudo cp ./systemd/dicompress-retry-mirrors.service ./systemd/dicompress-retry-mirrors.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now dicompress-retry-mirrors.timer
```

  In cron mode, the equivalent is a line in the service user's crontab:
  `*/15 * * * * /path/to/venv/bin/python3 /usr/local/bin/archive_study.py --retry-mirrors >> ~/storescp.log 2>&1`.

Retry failures only print to the log (the original Teams alert already
fired, and re-alerting per study while a share is down would be noise);
every new failure alert carries the pending count. A successful retry
posts that archive's `Transferred: … (retried from queue)` entry to
`TEAMS_WEBHOOK_LOG`. Entries whose local archive has since been deleted, or
whose mirror block was removed from `config.json`, are dropped with a
Teams error so you know to handle that archive by hand. The queue file is
plain text — inspect it with `cat`, or delete a line to abandon a retry.


## Optional: convert lab-folder archives to NIfTI

`scripts/convert_nifti.py` turns each `.tar.zst` that the SMB mirror put in
a lab folder into NIfTI + BIDS JSON sidecars with
[dcm2niix](https://github.com/rordenlab/dcm2niix), sorted by study and
field strength:

```
<mount>/<xxxlab>/<word>/<3T|7T>/<archive name minus .tar.zst>/*.nii.gz, *.json
```

- **Study folder**: the first word of `StudyDescription` (split on spaces
  or `^`) that ends in `_study`, lower-cased and without the `_study`:
  `RordenLab Aphasia_STUDY` and `RordenLab^aphasia_study` both go to
  `aphasia/`. Archives with no
  such word are **skipped** by the timer (recorded as `skipped`, never
  unpacked again); one named on the command line goes to `unsorted/`.
- **Scanner folder**: `MagneticFieldStrength` (0018,0087) ~3 is `3T/`,
  ~7 is `7T/` (Siemens 7T reports 6.98); anything else is `unknown-field/`.
- Only lab folders (name contains `lab`, as for SMB routing) are
  scanned; `guest/` is not. Archives stay where they are.

It runs on its own systemd timer 5 minutes after the previous run ends (so
long runs never stack), separate from
reception and archiving, at low CPU/IO priority. It unpacks each archive to
local scratch (`work_dir`), converts, deletes the DICOMs, then *moves* the
NIfTI/JSON to the share (nothing converted stays on the receiver's disk;
scratch from a killed run is cleared on the next run), publishing with a
`.part` rename so nobody
browsing the share sees a half-written session. Converted archives are
recorded in `~/.config/dicompress/nifti-converted.jsonl` and never redone
(a replaced archive, with a new size or mtime, is converted again). A
failed conversion posts one `TEAMS_WEBHOOK_ERROR` alert and is skipped on
later runs until you fix it and run `convert_nifti.py --retry-failed`;
successes post `Converted: …` to `TEAMS_WEBHOOK_LOG`.

Setup (needs the SMB mirror configured):

```bash
/home/radmin/DICOMpress-venv/bin/pip install -r scripts/requirements.txt   # includes dcm2niix (bundled binary)
sudo cp scripts/convert_nifti.py /usr/local/bin/ && sudo chmod 755 /usr/local/bin/convert_nifti.py
# add to ~/.config/dicompress/config.json (all keys optional):
#   "nifti": {"convert_from": "2026-12-04T09:00", "work_dir": "/var/tmp", "max_per_run": 10}
#   convert_from = deploy time: only archives reaching the share after it are converted
#   ("dcm2niix": "/path/to/dcm2niix" overrides the venv copy, e.g. to test a dev build)
#   ("max_extract_gb": 50 caps an archive's unpacked size in work_dir)
/home/radmin/DICOMpress-venv/bin/python3 /usr/local/bin/convert_nifti.py --dry-run   # preview routing
sudo cp systemd/nifti-convert.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now nifti-convert.timer
journalctl -u nifti-convert -f
```

Only archives that reach the share at or after `convert_from` are converted
(the archive's mtime, i.e. when the SMB mirror copied it); existing archives
are left alone. The key is required: without it the timer converts nothing.
To backfill later, set `"convert_from": "all"` (it then works through the
backlog `max_per_run` per run, one Teams log post per archive). dcm2niix arguments default to `-z y -b y -ba y -f %p_%s` (gzip,
BIDS sidecar, anonymized, `<protocol>_<series>` names); override with
`"args": [...]` in the `nifti` block. To convert specific archives by hand
(always redoes them): `convert_nifti.py /mnt/dicom-mirror/rordenlab/X.tar.zst`.


## Duplicate studies

Scanners re-send studies (automatic sends, retries, manual re-sends). Each
archive is recorded in `~/.config/dicompress/seen/<StudyInstanceUID>/` as the
set of SOP Instance UIDs it holds, with the tags behind the archive's folder
and name (PatientID, StudyDescription, PatientName, StationName, StudyDate,
StudyTime), and `archive_study.py` checks every incoming study against it. A
re-send that changes any of those (e.g. to fix where it is routed or named)
is not a duplicate and is archived again:

- **Every image already archived:** the copy is discarded and
  `Duplicate ignored: … already archived in <archive>` is posted to
  `TEAMS_WEBHOOK_LOG`. Nothing is archived, mirrored, converted or backed up.
- **Some images new:** only the new ones are archived (as a `_a`, `_b`, …
  archive); the `Received:` entry notes how many were skipped and where they
  already are.
- A record counts only while its archive exists, so deleting a bad archive
  lets the next re-send through. Archives are written to a hidden `.part`
  file and appear under their name only when complete.

For archives made before this, and to list duplicates already on disk:

```bash
/home/radmin/DICOMpress-venv/bin/python3 /usr/local/bin/dedupe_index.py   # reads every local archive once
less ~/dedupe-report.tsv
```

The report marks each archive KEEP or REDUNDANT (all its images are in a
KEEP archive of the same study and tags) with the same
file's DataHub and NAS paths (`?` when two local archives share the name). It deletes
nothing; remove redundant copies by hand. Re-running only reads archives
it has not seen; `--report-only` skips reading entirely.

## Optional: back up archives to a second NAS

`scripts/nas_backup.py` copies every `.tar.zst` from the SMB mirror to a
second mounted share, in the same `<lab>/` and `guest/` layout, hourly from
`systemd/dicompress-nas-backup.timer`. It is **add-only**
(`rsync --ignore-existing`, never `--delete`): cleaning up DataHub never
removes a backup, and an archive already on the NAS is never overwritten.
Only archives are copied (no NIfTI output, `.part` files, hidden folders or
lab users' own files). The first run copies everything already on DataHub.
A failed run alerts `TEAMS_WEBHOOK_ERROR` once (then again on recovery,
not every hour); a run that copied archives posts one line to
`TEAMS_WEBHOOK_LOG`.

Mount the NAS share like the SMB mirror (credentials file mode 600,
`_netdev,nofail,x-systemd.automount`), then:

```bash
# ~/.config/dicompress/config.json:  "nas_backup": {"mount_point": "/mnt/nas-backup"}
# optional: "bwlimit_kbps": 50000 to cap the transfer rate
sudo install -m 755 scripts/nas_backup.py /usr/local/bin/
/home/radmin/DICOMpress-venv/bin/python3 /usr/local/bin/nas_backup.py --dry-run | tail -3
sudo cp systemd/dicompress-nas-backup.service systemd/dicompress-nas-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now dicompress-nas-backup.timer
journalctl -u dicompress-nas-backup -f
```

## Optional: health monitor

`monitor/dicom-monitor.sh` checks the receiver every 5 minutes and posts to
Teams on a change of state: C-ECHO to each receiver address, the storescp
process and port, connections stuck in the accept queue or CLOSE-WAIT, a ping
to each local scanner, a remote sender that blocks ICMP (inferred from its
sockets), and a ping to a gateway, which on a dual-homed host also keeps an
idle NIC awake. With `AUTO_RESTART_ENABLED=1` it restarts storescp, but only
on the signature of a wedged receiver, never mid-transfer. It runs as root
from `systemd/dicom-monitor.timer`.

Nothing site-specific lives in the script: addresses come from
`DICOM_MONITOR_*` environment variables, and the webhook URL from
`TEAMS_WEBHOOK_ERROR`, all in the same `.env` the other units load. The
root unit reads that radmin-owned file as data (`WEBHOOK_ENV_FILE`), never
as its environment, and rejects addresses that aren't plain host names or
IPs. Values set in the environment or `.env` override the config file only
for the `DICOM_MONITOR_*` addresses; the config file is optional and only
tunes thresholds.

```bash
sudo install -m 755 monitor/dicom-monitor.sh /usr/local/bin/
# add the DICOM_MONITOR_* lines from monitor/dicom-monitor.env.example to
# ~/.config/dicompress/.env with your own addresses
sudo install -m 644 monitor/dicom-monitor.conf.example /usr/local/etc/dicom-monitor.conf   # optional
sudo cp systemd/dicom-monitor.service systemd/dicom-monitor.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemd-run --wait --collect --pipe -E WEBHOOK_ENV_FILE=/home/radmin/.config/dicompress/.env \
     -E WEBHOOK_URL_ENV=TEAMS_WEBHOOK_ERROR /usr/local/bin/dicom-monitor.sh --test-alert
sudo systemctl enable --now dicom-monitor.timer
sudo /usr/local/bin/dicom-monitor.sh --status     # last state of every check
```

The monitor finds storescp with `pgrep -f storescp` and never reads the
staging directory, so it is unaffected by watcher or storescp flag changes.
`SCP_SINGLE_PROCESS` defaults to 0 (`storescp --fork`); set it to 1 in the
config file for a single-process (cron-mode) receiver.

## Project layout

```
.
├── README.md
├── CLAUDE.md                    # notes for AI assistants working on the repo
├── SMB.md                       # deep dive on the optional SMB mirror destination
├── LICENSE
├── .gitignore                   # ignores venv/, *.bak, .DS_Store
├── schematic.png                # diagram embedded at the top of the README
├── DICOMs/                      # one demo DICOM (PatientID=crlab) for `Testing`
├── monitor/                     # optional health monitor (dicom-monitor.sh + examples)
├── docs/
│   ├── asustor-mirror.md        # ASUSTOR ADM specifics for the SSH-mirror target
│   └── deploy-rollback.md       # systemd-mode upgrade: snapshot, deploy, roll back
├── systemd/                     # Linux service: storescp --fork + archive-watcher timer
│   ├── storescp.service
│   ├── archive-watcher.service
│   ├── archive-watcher.timer
│   ├── archive-watcher.conf.example
│   ├── dicompress-retry-mirrors.service
│   ├── dicompress-retry-mirrors.timer
│   ├── dicompress-nas-backup.service
│   ├── dicompress-nas-backup.timer
│   ├── dicom-monitor.service
│   ├── dicom-monitor.timer
│   ├── nifti-convert.service
│   └── nifti-convert.timer
├── venv/                        # created by you in Step 2 (gitignored)
└── scripts/
    ├── requirements.txt         # pydicom, zstandard, dcm2niix
    ├── start_storescp.sh        # cron mode: launches storescp with --exec-on-eostudy
    ├── archive-watcher.sh       # systemd mode: archives quiet study dirs (run by the timer)
    ├── archive_study.py         # sorts & compresses each completed study
    ├── dedupe_index.py          # records existing archives for duplicate detection; duplicates report
    ├── nas_backup.py            # add-only rsync of DataHub archives to a second NAS (timer)
    ├── convert_nifti.py         # dcm2niix lab-folder archives into <study>/<3T|7T>/ (timer)
    ├── teams_notifier.py        # optional Microsoft Teams webhook alerts
    └── config.example.json      # template for ~/.config/dicompress/config.json
```


## Deployment notes (service account)

The single-user install above (your own login, your own home directory) is
fine for a workstation. For a shared lab receiver you usually want a
dedicated service account that owns the receiver and writes archives into
pre-existing per-lab folders. Two adjustments:

**1. Service-account venv.** Create the venv inside the service user's home
(no system-wide pip install needed):

```bash
sudo useradd -m -s /bin/bash mradmin   # (or use an existing admin account)
sudo -u mradmin python3 -m venv /home/mradmin/DICOMpress-venv
sudo -u mradmin /home/mradmin/DICOMpress-venv/bin/pip install pydicom zstandard
# then point start_storescp.sh's PYTHON_BIN at /home/mradmin/DICOMpress-venv/bin/python3
```

**2. Auto-start under that account.** With systemd, set `User=` / `Group=`
in both units and the venv path in `archive-watcher.sh` (or its conf file)
to the service account, then enable as in Step 7. For the cron variant, add
`@reboot` to the service user's own crontab (not root's):

```bash
sudo -u mradmin crontab -l 2>/dev/null > /tmp/cron
echo "@reboot /bin/bash /usr/local/bin/start_storescp.sh > /home/mradmin/storescp.log 2>&1" >> /tmp/cron
sudo -u mradmin crontab /tmp/cron && rm /tmp/cron
```

**3. Per-lab folder perms (local).** With `"base_dir": "/home"` in
`config.json`, archives land in `/home/<PatientID>/`. The service account
must be able to write there — same setgid trick as the SSH mirror section,
applied locally:

```bash
sudo chgrp <admin-group> /home/crlab && sudo chmod 2775 /home/crlab
# repeat for each lab; <admin-group> is whatever group mradmin belongs to
```

**4. Mirror target on a NAS.** If the mirror target is an ASUSTOR ADM box,
see [docs/asustor-mirror.md](docs/asustor-mirror.md) — `/etc/init.d/` is
regenerated at every boot on ADM, so any persistent customisation has to go
in `/usr/local/etc/init.d/`. That doc also covers the `/home/<lab>/guest`
bind-mount pattern that makes the shared `guest/` folder visible inside
each lab user's Samba home.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `ModuleNotFoundError: pydicom` | Script using wrong Python | Confirm `PYTHON_BIN` in `start_storescp.sh` points to the venv |
| `Permission denied` writing to home dir | macOS Full Disk Access | See macOS section above |
| `storescp: command not found` | DCMTK not installed or not on PATH | Reinstall DCMTK; confirm with `which storescp` |
| cron job doesn't run | cron daemon not running | macOS: `sudo cron` is started on demand. Linux: `systemctl status cron` |
| Studies pile up under `/var/lib/dicompress/incoming` (systemd mode) | `archive-watcher.timer` not running; an `archiving.st_*` dir is a study whose archive run failed | `systemctl status archive-watcher.timer`; `journalctl -u archive-watcher`; fix the cause, then `mv -T /var/lib/dicompress/incoming/archiving.st_X.<epoch> /var/lib/dicompress/incoming/st_X` to retry that study |
| Archive lands in `~/guest/` despite a matching local user folder | `~/<PatientID>/` doesn't exist or wasn't readable when the script ran | Confirm the folder exists; on macOS check Full Disk Access. (Falling through to `~/guest/` is *expected* when no matching folder exists — see the Testing section.) |
| `SSH mirror: could not resolve remote directory …` | Host unreachable, key not installed, or no folder named `<PatientID>` or `guest` under any of `REMOTE_HOME_ROOTS` | Test with `ssh -o BatchMode=yes -p <port> <user>@<host> true`; (re)install pubkey per the SSH section; check `/volume1/home`, `/home`, `/Users` for the expected folder |
| `SSH mirror: scp failed; skipping chmod.` | Network blip, or admin lacks write access to the resolved folder | Re-run the `chgrp administrators && chmod 2775` step on that folder |
| Mirror lands in `~guest/` despite a matching user folder on the remote | The folder lives under a root not in `REMOTE_HOME_ROOTS` | Edit the `REMOTE_HOME_ROOTS` tuple near the top of `archive_study.py` |
| `scp: Permission denied` to a user folder | Folder still owned by user with mode 755 | Run the `chgrp administrators` + `chmod 2775` commands on that folder |
| Studies stop archiving and pile up in the staging dir (`/var/lib/dicompress/incoming`, or `/tmp/dicom_incoming` in cron mode) | `config.json` is malformed; `archive_study.py` logs `Warning: malformed …` and continues without the mirror but you'll only see it in storescp's stderr | Validate: `python3 -m json.tool ~/.config/dicompress/config.json` |
| `Warning: base_dir … is not a directory; falling back to home.` in storescp log | `"base_dir"` in config points at a missing path | Create it (`sudo mkdir -p <path>`) and ensure the running user can write to it; or remove the `base_dir` key |
| `tar -xf foo.tar.zst` dumps files into the current directory instead of a subdir | Archives are now flat (no `st_<timestamp>/` wrapper) | Extract into a fresh dir: `mkdir study && tar -C study -xf foo.tar.zst`. Old archives written before the flatten still have a wrapper. |
| `SMB mirror: /mnt/dicom-mirror is not mounted; skipping.` (also a Teams error alert, if configured) | Share offline, network/firewall, or `_netdev,nofail` triggered at boot | Check `mount \| grep dicom-mirror`; try `sudo mount /mnt/dicom-mirror`; verify the share is reachable: `smbclient -L //FILESERVER -A /etc/cifs-creds-dicompress` |
| `SMB mirror: copy to … failed: [Errno 13] Permission denied` (also a Teams error alert, if configured) | Mount-point ownership mismatch (script runs as `mradmin`, mount has `uid=root`) | Fix the `uid=…` / `gid=…` options in the `/etc/fstab` line and `sudo mount -o remount /mnt/dicom-mirror` |
| All SMB archives land in `<mount>/guest/` despite a real lab name on the scanner | `StudyDescription` (0008,1030) is empty, or its first word doesn't contain "lab" (case-insensitive). Some scanners and non-MR SOP classes don't populate (0008,1030). | Confirm the scanner populates `StudyDescription` with a `*lab*` first word. SMB routes by **StudyDescription, not PatientID** — see [SMB.md](SMB.md). |
| `ls /mnt/dicom-mirror/` returns "Permission denied" even though the mount succeeded | `dir_mode` in fstab written without leading zero (e.g. `dir_mode=2775`); `mount.cifs` parses as decimal → octal `05327` → owner has no read | Change to `dir_mode=02775` in `/etc/fstab`, then `sudo umount /mnt/dicom-mirror && sudo systemctl daemon-reload && sudo mount /mnt/dicom-mirror` |
