# Deploying the systemd receiver changes, and rolling them back

For the production receiver (Ubuntu 24.04, service account `radmin`, systemd
mode). The receiver already runs `storescp.service` + `archive-watcher.timer`
from an earlier, server-only version of these files, so a rollback means
**restoring the files the server had before the deploy**. Take the snapshot
in step 1 first; without it there is nothing to roll back to.

What a deploy changes on the server:

| File | Change |
|---|---|
| `/etc/systemd/system/storescp.service` | `--sort-on-study-uid` (dirs `st_<StudyInstanceUID>`) instead of `--sort-conc-studies` (`st_<timestamp>`); staging dir `/var/lib/dicompress/incoming` instead of `/tmp/dicom_incoming` (emptied at boot) |
| `/etc/systemd/system/archive-watcher.service` | `StateDirectory=archive-watcher` |
| `/usr/local/bin/archive-watcher.sh` | 90 s quiet period; renames a study to `archiving.<name>.<epoch>` and waits for in-flight writes before archiving; no per-study markers; unit shows `failed` when a study fails; watches `/var/lib/dicompress/incoming` |
| `/etc/systemd/system/nifti-convert.{service,timer}`, `/usr/local/bin/convert_nifti.py` | new, optional |
| `/etc/systemd/system/dicompress-retry-mirrors.{service,timer}` | new; replaces the `*/15 … --retry-mirrors` line in radmin's crontab |
| `/etc/systemd/system/dicompress-nas-backup.{service,timer}`, `/usr/local/bin/nas_backup.py`, NAS mount in `/etc/fstab` | new, optional; add-only backup to a second NAS |
| `/usr/local/bin/archive_study.py` (duplicate detection), `/usr/local/bin/dedupe_index.py`, `~/.config/dicompress/seen/` | re-sent images are discarded; roll back by restoring the old `archive_study.py` from the snapshot (`seen/` is then ignored) |
| venv | `pip install dcm2niix` (new, only used by the converter) |
| `~/.config/dicompress/config.json` | optional new `"nifti"` block |

`archive_study.py` reads metadata from the first file in sorted order (the
same file the converter reads) and gains duplicate detection (README
"Duplicate studies"); `teams_notifier.py` is unchanged.

The health monitor (`monitor/dicom-monitor.sh` → `/usr/local/bin/`) moves
from `/etc/cron.d/dicom-monitor` to a root `dicom-monitor.timer`, and its
addresses move from `/usr/local/etc/dicom-monitor.conf` to `DICOM_MONITOR_*`
lines in `~/.config/dicompress/.env` (README "Optional: health monitor").
`dicom-monitor.service` points `WEBHOOK_ENV_FILE` at that `.env` instead of
loading it with `EnvironmentFile=` (a root unit must not take its environment
from a radmin-writable file); copy the new unit and the new script together.
The snapshot keeps the old script, config and cron file for rollback.

## 1. Snapshot (before deploying)

```bash
B=/var/backups/dicompress-$(date +%Y%m%d-%H%M%S)
sudo mkdir -p "$B"
sudo cp -a /etc/systemd/system/storescp.service \
           /etc/systemd/system/archive-watcher.service \
           /etc/systemd/system/archive-watcher.timer \
           /usr/local/bin/archive-watcher.sh /usr/local/bin/archive_study.py "$B"/
sudo cp -a /usr/local/etc/archive-watcher.conf "$B"/ 2>/dev/null   # if present
sudo cp -a /home/radmin/.config/dicompress/config.json "$B"/
/home/radmin/DICOMpress-venv/bin/pip freeze | sudo tee "$B"/pip-freeze.txt >/dev/null
crontab -l | sudo tee "$B"/crontab.radmin >/dev/null
sudo cp -a /etc/cron.d/dicom-monitor /usr/local/bin/dicom-monitor.sh /usr/local/etc/dicom-monitor.conf "$B"/ 2>/dev/null
ls -l "$B"; echo "$B"          # note this path; rollback needs it
```

## 2. Deploy

Do it while the scanner is idle: restarting storescp ends open associations
after up to 120 s (`TimeoutStopSec`).

```bash
# An old override would pin the quiet period below storescp's 60 s DIMSE
# timeout and bring back the half-archived-study bug.
grep -n QUIET_SECONDS /usr/local/etc/archive-watcher.conf   # delete the line, or set >= 90
grep -n INCOMING /usr/local/etc/archive-watcher.conf        # delete it: the new default is /var/lib/dicompress/incoming

# From the Mac checkout (the receiver has no git checkout). Copy only what
# deploys: the Mac's venv/ is useless on Linux. A dated dir keeps old copies
# from mixing in.
#   D=DICOMpress-deploy-$(date +%Y%m%d)
#   ssh radmin@<receiver> "mkdir -p $D"
#   cd ~/Developer/DICOMpress && scp -r scripts systemd docs DICOMs radmin@<receiver>:$D/
cd ~/DICOMpress-deploy-YYYYMMDD
sudo install -m 755 scripts/archive-watcher.sh /usr/local/bin/
sudo install -m 644 systemd/storescp.service systemd/archive-watcher.service \
                    systemd/archive-watcher.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl restart storescp.service
# Studies still staged in /tmp: the new watcher doesn't look there. Move them
# once no watcher pass is running (/tmp is emptied at boot).
sudo systemctl stop archive-watcher.timer
sudo flock /var/lib/archive-watcher/.lock \
  sudo -u radmin sh -c 'for d in /tmp/dicom_incoming/st_* /tmp/dicom_incoming/archiving.*; do [ -e "$d" ] && mv -T "$d" "/var/lib/dicompress/incoming/${d##*/}"; done; true'
# Still with no watcher pass running: install duplicate detection and record
# existing archives first, so no re-send slips through before the backfill
# (reads every local archive once; deletes nothing; studies wait in incoming).
sudo install -m 755 scripts/archive_study.py scripts/dedupe_index.py /usr/local/bin/
sudo -u radmin -H /home/radmin/DICOMpress-venv/bin/python3 /usr/local/bin/dedupe_index.py
sudo systemctl start archive-watcher.timer
```

The NIfTI converter is separate; enable it later per README "Optional:
convert lab-folder archives to NIfTI".

Verify: send a study (or `storescu -aec PY_STORE_SCP localhost 11112
DICOMs/MR.dcm` on the receiver), then

```bash
ls /var/lib/dicompress/incoming/         # st_<long UID>, not st_<timestamp>
journalctl -u archive-watcher -f         # "quiet for …s … archiving", then "archived"
```

## 3. Roll back

1. **Stop new work and let a running pass finish.**

   ```bash
   sudo systemctl disable --now nifti-convert.timer dicompress-retry-mirrors.timer dicom-monitor.timer 2>/dev/null
   sudo systemctl stop archive-watcher.timer
   sudo flock /var/lib/archive-watcher/.lock true   # returns once no watcher pass is running
   ```

2. **Restore the snapshot** (`B` = the path printed in step 1).

   ```bash
   B=/var/backups/dicompress-YYYYMMDD-HHMMSS
   sudo install -m 644 "$B"/storescp.service "$B"/archive-watcher.service \
                       "$B"/archive-watcher.timer /etc/systemd/system/
   sudo install -m 755 "$B"/archive-watcher.sh "$B"/archive_study.py /usr/local/bin/
   [ -f "$B"/archive-watcher.conf ] && sudo install -m 644 "$B"/archive-watcher.conf /usr/local/etc/
   sudo systemctl daemon-reload
   sudo systemctl restart storescp.service       # scanner idle, as for the deploy
   # The old units stage in /tmp. Move pending st_* back BEFORE starting the
   # watcher: across filesystems mv copies, and a watcher could archive (and
   # delete) a half-copied study.
   sudo -u radmin sh -c 'for d in /var/lib/dicompress/incoming/st_*; do [ -e "$d" ] && mv -T "$d" "/tmp/dicom_incoming/${d##*/}"; done; true'
   sudo systemctl start archive-watcher.timer
   ```

3. **Pending studies.**
   - `st_<UID>` dirs: moved back in step 2; the old watcher archives them.
   - `archiving.st_*` dirs are studies whose archive run failed under the new
     watcher. The old one ignores them. After fixing the cause, retry one with
     `mv -T /var/lib/dicompress/incoming/archiving.st_X.<epoch> /tmp/dicom_incoming/st_X` (`-T` refuses to nest it if a newer
     `st_X` exists; archive that one first). Across filesystems, `mv` it to a
     name outside `st_*` first, then rename it to `st_X`.

4. **NIfTI converter** (if it was enabled). Step 1 stopped the timer, not
   a pass already running. Stop that (SIGTERM; the script cleans its
   scratch and exits), wait for the lock, then uninstall:

   ```bash
   sudo systemctl stop nifti-convert.service
   sudo -u radmin flock /home/radmin/.config/dicompress/nifti-converted.lock true   # as radmin: a root-created lock would lock radmin out
   sudo rm -f /etc/systemd/system/nifti-convert.service \
              /etc/systemd/system/nifti-convert.timer /usr/local/bin/convert_nifti.py
   sudo systemctl daemon-reload
   ```

   Remove the `"nifti"` block from `config.json` (or restore `"$B"/config.json`
   if nothing else in it changed since). The `dcm2niix` pip package can stay;
   nothing else imports it.

   **Leftovers from a pass that was killed, not stopped** (e.g. SIGKILL after
   `TimeoutStopSec`):

   ```bash
   ls -d /var/tmp/nifti-* 2>/dev/null       # scratch: safe to delete (the converter also clears it on its next run)
   find /mnt/dicom-mirror -mindepth 4 -maxdepth 4 -type d \( -name '*.part' -o -name '*.old' \)
   ```

   A `*.part` dir is an unfinished copy: delete it. A `X.old` with no `X`
   beside it is the **only** copy of a session that was being replaced:
   `mv X.old X`, don't delete it. (`X.old` with `X` present: delete the `.old`.)

   **Outputs on the share** (`<lab>/<study>/`, `<lab>/unsorted/`) are
   harmless to leave. Don't bulk-delete lab subfolders: lab users write there
   too, and a folder with a study's name may predate the converter. To remove only what
   the converter published, list it from the ledger, review the list, then
   delete (as radmin, the share's mount user):

   ```bash
   L=~/.config/dicompress/nifti-converted.jsonl
   python3 - "$L" > ~/nifti-outputs.txt <<'EOF'
   import json, sys
   last = {}
   for line in open(sys.argv[1]):
       if line.strip():
           e = json.loads(line); last[e["archive"]] = e   # last line per archive wins
   print("\n".join(sorted(e["detail"] for e in last.values() if e["status"] == "ok")))
   EOF
   less ~/nifti-outputs.txt                   # check: only <lab>/<study>/<3T|7T|unknown-field>/<archive-stem>
   xargs -d '\n' rm -rf -- < ~/nifti-outputs.txt
   # then the <3T|7T> and <study> parents of just those paths, if now empty
   # (rmdir refuses non-empty dirs; other empty folders are left alone)
   while IFS= read -r d; do rmdir -- "${d%/*}" "${d%/*/*}" 2>/dev/null; done < ~/nifti-outputs.txt
   mv "$L" "$L.rolled-back-$(date +%Y%m%d)"
   ```

   Move the ledger aside **only if you deleted the outputs**: a re-deploy
   trusts it, and would otherwise skip every archive it lists as converted.
   Session folders lab users have added files to are deleted with the rest,
   so skim the list for any you want to keep.

5. **Cron jobs back** (only if the retry and monitor timers were installed):

   ```bash
   sudo crontab -u radmin "$B"/crontab.radmin                 # restores the */15 --retry-mirrors line
   sudo install -m 644 "$B"/dicom-monitor /etc/cron.d/dicom-monitor
   sudo install -m 755 "$B"/dicom-monitor.sh /usr/local/bin/
   sudo install -m 644 "$B"/dicom-monitor.conf /usr/local/etc/
   sudo rm -f /etc/systemd/system/dicompress-retry-mirrors.{service,timer} \
              /etc/systemd/system/dicom-monitor.{service,timer}
   sudo systemctl daemon-reload
   ```

   Under cron the monitor gets no environment, so its Teams alerts need
   `/etc/default/dicom-monitor` (mode 600) with `DICOM_MONITOR_WEBHOOK_URL=…`.

6. **Verify** as after the deploy, except new dirs are `st_<timestamp>` again.

## Repository rollback

Revert the merge commit (`git revert -m 1 <merge>`) and push. The server
has no git checkout (deploys are copied with scp), so the steps above are
what change production.
