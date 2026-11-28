# Runbook: weekly metrics backup to storage2 (BOX-336)

calamansi backs up VictoriaMetrics once a week with `vmbackup`, into
storage2's archive share. Config: `modules/features/observability-archive.nix`.

| What | Where |
| --- | --- |
| Share | `10.40.0.59:<my.observabilityArchiveExport>` (NFSv3), automounted at `/mnt/archive` |
| Backup | `/mnt/archive/vmbackup` (one incremental backup, not a series) |
| Job | `observability-metrics-backup.service`, timer `Sun 03:30` |
| Success stamp | `/var/lib/observability-archive/metrics.last-success` |
| Alert | `ArchiveOrBackupStale{kind="metrics"}`, 8 days after the last success |

## Before the first run

1. On storage2, export the share to calamansi (`10.40.0.61`), read-write. Root
   must be able to write: no `root_squash` to an account without write access.
2. `showmount -e 10.40.0.59` on calamansi lists it. Set
   `my.observabilityArchiveExport` in `hosts/calamansi/configuration.nix` to
   that path and deploy.

## Check the mount

```sh
systemctl status mnt-archive.automount     # active (waiting)
ls /mnt/archive                            # triggers the mount
findmnt /mnt/archive                       # nfs, vers=3
```

Each archive job unmounts the share when it ends (`obs.archiveUnmount`), so
after a run only the autofs entry remains. A share you mounted by hand with
`ls` stays until the next job ends, or `sudo umount /mnt/archive`. There is
no idle timeout: on this host the kernel never expired the mount.

## Run a backup now

```sh
sudo systemctl start observability-metrics-backup
journalctl -u observability-metrics-backup -e
cat /var/lib/observability-archive/metrics.last-success   # recent Unix time
ls /mnt/archive/vmbackup/backup_complete.ignore
```

The freshness check publishes within 15 minutes
(`sudo systemctl start textfile-check-archive-metrics` to do it now). In
Grafana Explore: `time() - archive_last_success_timestamp_seconds`.

## Restore into a scratch VictoriaMetrics

Never restore into the live store. Use a scratch directory and port:

```sh
vm=$(systemctl show victoriametrics -p ExecStart --value | grep -o '/nix/store/[^ ]*/bin' | head -1)
scratch=$(mktemp -d /var/tmp/vmrestore.XXXX)
sudo $vm/vmrestore -src=fs:///mnt/archive/vmbackup -storageDataPath=$scratch
sudo $vm/victoria-metrics -storageDataPath=$scratch -httpListenAddr=127.0.0.1:18428 -retentionPeriod=100y &
curl -s 'http://127.0.0.1:18428/api/v1/query?query=count(up)'          # non-empty
curl -s 'http://127.0.0.1:18428/api/v1/query?query=up[1d]' | head -c 300
kill %1; sudo rm -rf "$scratch"
```

## Prove the stale alert

Pretend the last success was nine days ago, then publish:

```sh
date -d '9 days ago' +%s | sudo tee /var/lib/observability-archive/metrics.last-success
sudo systemctl start textfile-check-archive-metrics
```

`ArchiveOrBackupStale` (warning) fires within a couple of minutes. Restore it
with a real run (`systemctl start observability-metrics-backup`).

## If vmbackup misbehaves on NFS

The ticket's fallback is SMB (`fsType = "cifs"`, credentials via secretspec).
Record what failed and why in BOX-336 before switching.
